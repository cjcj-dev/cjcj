package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import std.sort.*
import cjcj::utils.CJC_ASSERT

private let EXTENSION_DEFS_NAME: String = "NonExternalExtensionDefs"
private let EXTERNAL_EXTENSION_DEFS_NAME: String = "ExternalExtensionDefs"

public func GenerateInterfaceExtensionDefs(cgMod: CGModule): Unit {
    for (def in cgMod.GetCGContext().GetSubCHIRPackage().chirCustomDefs) {
        if (!ShouldCollectExtensionDef(cgMod, def)) {
            continue
        }
        CGExtensionDef(cgMod, def).Emit()
    }
    EmitNonExternalExtensionDefsTable(cgMod)
    EmitExternalExtensionDefsTable(cgMod)
}

private func ShouldCollectExtensionDef(cgMod: CGModule, def: ArenaDefinition): Bool {
    let _ = cgMod
    if (let Some(classDef) <- (def.AsClassDef())) {
        return !IsCoreObjectDef(classDef) && !classDef.decls.pkg.IsAutoEnvClass(classDef.id)
    }
    if (let Some(extendDef) <- (def.AsExtendDef())) {
        return ShouldCollectExtendDef(extendDef)
    }
    return true
}

private func ShouldCollectExtendDef(extendDef: ArenaDefinition): Bool {
    if (let Some(extendedType) <- extendDef.GetExtendedType()) {
        if (!extendedType.IsNominal()) {
            return true
        }
        if (let Some(customTy) <- (extendedType.AsCustomType())) {
            return customTy.GetCustomTypeDef().TestAttr(Attribute.IMPORTED)
        }
    }
    return false
}

private class InnerTiInfo {
    public let value: LLVMValueRef
    public let isTypeInfo: Bool

    public init(value: LLVMValueRef, isTypeInfo: Bool) {
        this.value = value
        this.isTypeInfo = isTypeInfo
    }
}

private class CGExtensionDef {
    private let cgMod: CGModule
    private let symbols: ArenaCGDeclarations
    private let chirDef: ArenaDefinition
    private let targetType: ArenaTypeRef
    private let isForExternalType: Bool
    private let typeMangle: String
    private var extendDefName: String = ""
    private var whereCondFn: LLVMValueRef = LLVMNullValue()
    private let genericParamsMap: HashMap<ChirTypeId, (IRBuilder2) -> LLVMValueRef> =
        HashMap<ChirTypeId, (IRBuilder2) -> LLVMValueRef>()
    private let innerTypeMap: HashMap<ChirTypeId, InnerTiInfo> = HashMap<ChirTypeId, InnerTiInfo>()
    private let gtAccessPathMap: HashMap<ChirTypeId, ArrayList<Int64>> = HashMap<ChirTypeId, ArrayList<Int64>>()
    private let generatedGenerics: HashMap<String, ArrayList<LLVMValueRef>> =
        HashMap<String, ArrayList<LLVMValueRef>>()
    private let pendingUpperBoundChecks = ArrayList<(LLVMValueRef, ArenaTypeRef)>()
    private let extendInterfaces: ArrayList<MTableInterfaceInfo> = ArrayList<MTableInterfaceInfo>()

    public init(cgMod: CGModule, chirDef: ArenaDefinition) {
        this.cgMod = cgMod
        symbols = cgMod.GetCGContext().GetCGPkgContext().arenaDeclarations
        this.chirDef = chirDef
        targetType = RequireExtensionTargetType(chirDef)
        isForExternalType = IsExternalDefinedType(targetType)
        typeMangle = ArenaQualifiedName(targetType)
    }

    public func Emit(): (Int64, ArrayList<MTableInterfaceInfo>) {
        var extensionDefsNum: Int64 = 0
        if (!chirDef.TestAttr(Attribute.IMPORTED) && !chirDef.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
            CollectGenericParamIndicesMap()
            let orderedInheritedTypes = ArrayList<ArenaTypeRef>()
            if (let Some(classDef) <- (chirDef.AsClassDef())) {
                orderedInheritedTypes.add(RequireClassType(classDef))
            }
            GetOrderedParentTypesRecusively(chirDef, orderedInheritedTypes, cgMod.GetCGContext().declarations)
            for (inheritedType in orderedInheritedTypes) {
                if (inheritedType.IsAny()) {
                    continue
                }
                if (CreateExtensionDefForType(inheritedType)) {
                    extensionDefsNum++
                    if (inheritedType.GetClassDef().IsInterface()) {
                        extendInterfaces.add(MTableInterfaceInfo(inheritedType,
                            if (chirDef.IsExtend()) { Some(targetType) } else { None }))
                    }
                }
            }
        }
        for (extendDef in chirDef.GetExtends()) {
            let rst = CGExtensionDef(cgMod, extendDef).Emit()
            extensionDefsNum += rst[0]
            for (interfaceInfo in rst[1]) {
                extendInterfaces.add(interfaceInfo)
            }
        }
        if (!isForExternalType && extensionDefsNum != 0) {
            let totalExtensionDefsNum = cgMod.GetNonExternalExtensionDefsNum()
            CJC_ASSERT(totalExtensionDefsNum >= extensionDefsNum)
            let startIdxOfNonExternalExtensionDef = totalExtensionDefsNum - extensionDefsNum
            let targetDefType = if (targetType.IsNominal()) {
                targetType.GetCustomTypeDef().GetType().getOrThrow()
            } else {
                targetType
            }
            cgMod.RegisterExtensionDefStart(targetDefType, startIdxOfNonExternalExtensionDef)
            cgMod.RegisterExtensionDefInterfaces(targetDefType, extendInterfaces)
            if (let Some(customTy) <- (targetDefType.AsCustomType()) && customTy.GetCustomTypeDef().IsGenericDef()) {
                cgMod.GetArenaLLVMDeclarations().RequestTypeTemplate(cgMod.ArenaTypeId(targetDefType))
            }
        }
        return (extensionDefsNum, extendInterfaces)
    }

    private func CreateExtensionDefForType(inheritedType: ArenaTypeRef): Bool {
        let methods = symbols.VirtualMethods(chirDef.id, inheritedType.id)
        let funcTableSize = methods.len
        if (funcTableSize == 0 && inheritedType.GetClassDef().IsInterface() &&
            inheritedType == targetType) {
            return false
        }
        extendDefName = typeMangle + "_ed_" + ArenaQualifiedName(inheritedType)
        let content = GetEmptyExtensionDefContent(cgMod, targetType)
        let iFn = GenerateInterfaceFn(inheritedType)
        content[5] = iFn[0]
        content[1] = unsafe {
            LLVMConstInt(LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw), if (iFn[1]) { 1u64 } else { 0u64 }, 0)
        }
        content[2] = unsafe {
            LLVMConstInt(LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw),
                ExtensionDefFlag(targetType, inheritedType,
                    IsDirectSuperTypeOf(inheritedType, targetType, cgMod.GetCGContext().declarations)), 0)
        }
        content[6] = GenerateWhereConditionFn()
        content[7] = GenerateFuncTableForType(methods, inheritedType)
        content[3] = unsafe {
            LLVMConstInt(LLVMInt16TypeInContext(cgMod.GetLLVMContext().raw), UInt64(funcTableSize), 0)
        }
        // The loader can synthesize subclass tables for open and conditional
        // extensions. Only certify targets whose tables are emitted here.
        let target = targetType.StripAllRefs()
        let closedTarget = inheritedType.GetClassDef().IsInterface() && !isForExternalType &&
            target.GetTypeArgs().isEmpty() && (!target.IsClass() || !target.GetClassDef().CanBeInherited()) &&
            !chirDef.IsGenericDef()
        return CreateExtensionDefForType(cgMod, extendDefName, content, inheritedType, isForExternalType, closedTarget)
    }

    private func GenerateInterfaceFn(inheritedType: ArenaTypeRef): (LLVMValueRef, Bool) {
        CJC_ASSERT(!inheritedType.IsGeneric())
        let i8PtrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw), 0u32) }
        if (!cgMod.GetArenaCGType(inheritedType).IsDynamicGI()) {
            return (TypeInfoAsI8Ptr(cgMod, inheritedType, i8PtrTy), true)
        }
        let context = cgMod.GetLLVMContext().raw
        let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(cgMod.GetLLVMContext())
        let params = ArrayList<LLVMTypeRef>()
        params.add(unsafe { LLVMInt32TypeInContext(context) })
        params.add(unsafe { LLVMPointerType(typeInfoPtrType, 0u32) })
        let fnType = BuildLLVMFunctionType(i8PtrTy, params)
        let fnName = extendDefName + "_iFn"
        let fn = cgMod.GetOrInsertFunction(fnName, fnType)
        if (unsafe { LLVMIsDeclaration(fn) } != 0) {
            unsafe { LLVMSetLinkage(fn, LLVMLinkageValue(LLVMLinkage.Private)) }
            AddFnAttr(fn, "native-interface-fn")
            unsafe { LLVMSetUnnamedAddress(fn, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr)) }
            let entry = IRBuilder2(cgMod)
            let block = entry.CreateEntryBasicBlock(fn, "entry")
            entry.SetInsertPoint(block)
            innerTypeMap[targetType.id] = InnerTiInfo(unsafe { LLVMGetParam(fn, 1u32) }, false)
            let ti = entry.CreateTypeInfo(inheritedType.StripAllRefs(), genericParamsMap, canChangeBB: false)
            innerTypeMap.clear()
            entry.CreateRet(entry.CreateBitCast(ti, i8PtrTy))
            entry.close()
        }
        return (unsafe { LLVMConstBitCast(fn, i8PtrTy) }, false)
    }

    private func GenerateWhereConditionFn(): LLVMValueRef {
        if (!whereCondFn.isNull()) {
            return whereCondFn
        }
        let i8PtrTy = unsafe { LLVMPointerType(LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw), 0u32) }
        if (!cgMod.GetArenaCGType(targetType).IsDynamicGI() || !NeedGenerateFnForGenericType()) {
            return unsafe { LLVMConstNull(i8PtrTy) }
        }
        let context = cgMod.GetLLVMContext().raw
        let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(cgMod.GetLLVMContext())
        let params = ArrayList<LLVMTypeRef>()
        params.add(unsafe { LLVMInt32TypeInContext(context) })
        params.add(unsafe { LLVMPointerType(typeInfoPtrType, 0u32) })
        let fnType = BuildLLVMFunctionType(unsafe { LLVMInt1TypeInContext(context) }, params)
        let fnName = extendDefName + "_cs"
        let fn = cgMod.GetOrInsertFunction(fnName, fnType)
        if (unsafe { LLVMIsDeclaration(fn) } != 0) {
            unsafe { LLVMSetLinkage(fn, LLVMLinkageValue(LLVMLinkage.Private)) }
            AddFnAttr(fn, "native-interface-fn")
            unsafe { LLVMSetUnnamedAddress(fn, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr)) }
            let entry = IRBuilder2(cgMod)
            let block = entry.CreateEntryBasicBlock(fn, "entry")
            entry.SetInsertPoint(block)
            let typeInfos = unsafe { LLVMGetParam(fn, 1u32) }
            innerTypeMap[targetType.id] = InnerTiInfo(typeInfos, false)
            var retVal = CreateCompareArgs(entry, typeInfos, DeRef(targetType), prefix: "")
            // A bound can use parameters nested in later arguments. Their
            // type argument arrays are valid only after all template checks.
            for ((argTypeInfo, upperBound) in pendingUpperBoundChecks) {
                HandleShortcutBranch(entry, retVal, "upper_bound")
                let upperBoundTypeInfo = entry.CreateTypeInfo(upperBound, genericParamsMap, canChangeBB: false)
                retVal = entry.CallIntrinsicIsSubtype(ArrayList<LLVMValueRef>([argTypeInfo, upperBoundTypeInfo]))
            }
            pendingUpperBoundChecks.clear()
            retVal = CheckGenericParams(entry, retVal)
            entry.CreateRet(retVal)
            innerTypeMap.clear()
            entry.close()
        }
        whereCondFn = unsafe { LLVMConstBitCast(fn, i8PtrTy) }
        return whereCondFn
    }

    private func NeedGenerateFnForGenericType(): Bool {
        let genericTypes = ArrayList<ArenaTypeRef>()
        for (gt in chirDef.GetGenericTypeParams()) {
            if (!gt.GetUpperBounds().isEmpty()) {
                return true
            }
            genericTypes.add(gt)
        }
        // Upper bounds require runtime checks. Without upper bounds, distinct generic parameters impose no
        // constraint on the target type arguments, regardless of their declaration order. A type extension
        // with repeated parameters (e.g. D<W, W>) or any type argument that is not a bare generic parameter
        // still needs a predicate.
        let typeArgs = targetType.GetTypeArgs()
        let typeArgIds = ArrayList<ChirTypeId>()
        var isAllTypeArgsGeneric = true
        for (typeArg in typeArgs) {
            if (!typeArg.IsGeneric()) {
                isAllTypeArgsGeneric = false
                break
            }
            typeArgIds.add(typeArg.id)
        }
        let isAllTypeArgsGenericDistinct = isAllTypeArgsGeneric && !HasRepeatedTypeArgIds(typeArgIds)
        return !isAllTypeArgsGenericDistinct && chirDef.IsExtend() &&
            !IsSameTypeArgs(genericTypes, targetType.GetTypeArgs())
    }

    private func CreateTypeComparison(irBuilder: IRBuilder2, typeInfo: LLVMValueRef, staticType: ArenaTypeRef,
        prefix: String): LLVMValueRef {
        let derefType = DeRef(staticType)
        let cgType = cgMod.GetArenaCGType(derefType)
        if (cgType.IsConcrete()) {
            return irBuilder.CreateICmp(LLVMIntPredicate.EQ, typeInfo, cgType.GetTypeInfo())
        }
        if (cgType.IsStaticGI()) {
            return irBuilder.CallIntrinsicIsTypeEqualTo(ArrayList<LLVMValueRef>([typeInfo, cgType.GetTypeInfo()]))
        }
        if (staticType.IsGeneric()) {
            let gt = staticType
            let gtName = gt.ToString()
            if (!generatedGenerics.contains(gtName)) {
                generatedGenerics[gtName] = ArrayList<LLVMValueRef>()
            }
            generatedGenerics[gtName].add(typeInfo)
            for (upper in gt.GetUpperBounds()) {
                let upperDerefType = DeRef(upper)
                if (!upperDerefType.IsCType()) {
                    pendingUpperBoundChecks.add((typeInfo, upperDerefType))
                }
            }
            return irBuilder.GetTrue()
        }
        let typeInfoType = ArenaCGType.GetOrCreateTypeInfoType(cgMod.GetLLVMContext())
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw), 0u32) }
        let realTypeTemplatePtr = irBuilder.CreateStructGEP(typeInfoType, typeInfo, UInt32(TypeInfoLayout.sourceGenericIndex))
        let realTypeTemplate = irBuilder.CreateLoad(i8PtrType, realTypeTemplatePtr, name: prefix + "_tt")
        let typeCmp = irBuilder.CreateICmp(LLVMIntPredicate.EQ, realTypeTemplate, GetTargetType(cgMod, derefType))
        HandleShortcutBranch(irBuilder, typeCmp, prefix + "_tt")
        // The argument array is only valid on the matching template edge.
        let typeInfosPtr = irBuilder.CreateStructGEP(typeInfoType, typeInfo, UInt32(TypeInfoLayout.typeArgsIndex))
        let typeInfosRaw = irBuilder.CreateLoad(i8PtrType, typeInfosPtr)
        let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(cgMod.GetLLVMContext())
        let typeInfos = irBuilder.CreateBitCast(typeInfosRaw, unsafe { LLVMPointerType(typeInfoPtrType, 0u32) })
        if (derefType.IsFunc() || derefType.IsAutoEnvGenericBase() || derefType.IsTuple()) {
            CheckTypeArgNum(irBuilder, typeInfo, typeInfos, derefType, prefix)
        }
        return CreateCompareArgs(irBuilder, typeInfos, derefType, prefix: prefix)
    }

    private func CreateCompareArgs(irBuilder: IRBuilder2, typeInfos: LLVMValueRef, typeWithArgs: ArenaTypeRef,
        prefix!: String = ""): LLVMValueRef {
        let typeArgs = typeWithArgs.GetTypeArgs()
        CJC_ASSERT(!typeArgs.isEmpty())
        var retVal = LLVMNullValue()
        var idx: Int64 = 0
        while (idx < typeArgs.size) {
            let idxStr = prefix + "_" + idx.toString()
            if (idx != 0) {
                HandleShortcutBranch(irBuilder, retVal, idxStr)
            }
            let ti = LoadRuntimeTypeArgInfo(irBuilder, typeWithArgs, typeInfos, idx, idxStr)
            let chirType = typeArgs[idx]
            innerTypeMap[chirType.id] = InnerTiInfo(ti, true)
            retVal = CreateTypeComparison(irBuilder, ti, chirType, idxStr)
            idx++
        }
        return retVal
    }

    private func CheckGenericParams(irBuilder: IRBuilder2, retVal: LLVMValueRef): LLVMValueRef {
        let removedKeys = ArrayList<String>()
        for ((key, values) in generatedGenerics) {
            if (values.size <= 1) {
                removedKeys.add(key)
            }
        }
        for (key in removedKeys) {
            generatedGenerics.remove(key)
        }
        if (generatedGenerics.isEmpty()) {
            return retVal
        }
        let keys = ArrayList<String>()
        for (key in generatedGenerics.keys()) {
            keys.add(key)
        }
        sort(keys, by: { left: String, right: String =>
            if (left < right) {
                Ordering.LT
            } else if (left > right) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        }, stable: true)
        var newRet = retVal
        for (key in keys) {
            let values = generatedGenerics[key]
            CJC_ASSERT(!values.isEmpty())
            var idx: Int64 = 0
            while (idx + 1 < values.size) {
                HandleShortcutBranch(irBuilder, newRet, "type_cs")
                newRet = irBuilder.CallIntrinsicIsTypeEqualTo(ArrayList<LLVMValueRef>([values[idx], values[idx + 1]]))
                idx++
            }
        }
        CJC_ASSERT(newRet.toUIntNative() != retVal.toUIntNative())
        return newRet
    }

    private func FoundGenericTypeAndCollectPath(srcType: ArenaTypeRef, gt: ArenaTypeRef, path: ArrayList<Int64>): Bool {
        if (srcType == gt) {
            return true
        }
        let typeArgs = DeRef(srcType).GetTypeArgs()
        var idx: Int64 = 0
        while (idx < typeArgs.size) {
            path.add(idx)
            if (FoundGenericTypeAndCollectPath(typeArgs[idx], gt, path)) {
                return true
            }
            path.remove(at: path.size - 1)
            idx++
        }
        return false
    }

    private func GetTypeInfoWithPath(irBuilder: IRBuilder2, chirTy: ArenaTypeRef, entryTypeArgs: LLVMValueRef,
        remainPath: ArrayList<Int64>, innerTypeMap: HashMap<ChirTypeId, InnerTiInfo>): LLVMValueRef {
        var curType = chirTy
        var typeArgs = entryTypeArgs
        var pathIdx: Int64 = 0
        while (pathIdx < remainPath.size) {
            let idx = remainPath[pathIdx]
            let nextType = DeRef(curType).GetTypeArgs()[idx]
            let curTi = LoadRuntimeTypeArgInfo(irBuilder, curType, typeArgs, idx, "path")
            innerTypeMap[nextType.id] = InnerTiInfo(curTi, true)
            curType = nextType
            if (pathIdx + 1 < remainPath.size) {
                typeArgs = irBuilder.GetTypeArgsFromTypeInfo(curTi)
            }
            pathIdx++
        }
        return innerTypeMap[curType.id].value
    }

    private func GetTypeInfoOfGeneric(irBuilder: IRBuilder2, gt: ArenaTypeRef): LLVMValueRef {
        let accessPath = gtAccessPathMap[gt.id]
        let candidateTypes = ArrayList<ArenaTypeRef>()
        let candidateStarts = ArrayList<Int64>()
        var currentType = targetType
        candidateTypes.add(currentType)
        candidateStarts.add(0)
        var pathIdx: Int64 = 0
        while (pathIdx < accessPath.size) {
            let argType = DeRef(currentType).GetTypeArgs()[accessPath[pathIdx]]
            candidateTypes.add(argType)
            candidateStarts.add(pathIdx + 1)
            currentType = DeRef(argType)
            pathIdx++
        }
        var candidateIdx = candidateTypes.size - 1
        while (candidateIdx >= 0) {
            let typeArg = candidateTypes[candidateIdx]
            if (innerTypeMap.contains(typeArg.id)) {
                let found = innerTypeMap[typeArg.id]
                let typeArgs = if (found.isTypeInfo) {
                    irBuilder.GetTypeArgsFromTypeInfo(found.value)
                } else {
                    found.value
                }
                let remainPath = ArrayList<Int64>()
                var remainIdx = candidateStarts[candidateIdx]
                while (remainIdx < accessPath.size) {
                    remainPath.add(accessPath[remainIdx])
                    remainIdx++
                }
                return GetTypeInfoWithPath(irBuilder, typeArg, typeArgs, remainPath, innerTypeMap)
            }
            candidateIdx--
        }
        throw IllegalStateException("failed to load generic type info for extended type: " + targetType.ToString())
    }

    private func CollectGenericParamIndicesMap(): Unit {
        for (gt in chirDef.GetGenericTypeParams()) {
            let path = ArrayList<Int64>()
            if (!FoundGenericTypeAndCollectPath(targetType, gt, path)) {
                throw IllegalStateException("generic type of extend def is not found in target type")
            }
            gtAccessPathMap[gt.id] = path
        }
        for (gt2 in chirDef.GetGenericTypeParams()) {
            genericParamsMap[gt2.id] = { irBuilder: IRBuilder2 => GetTypeInfoOfGeneric(irBuilder, gt2) }
        }
    }

    private func GenerateOuterTi(method: ArenaFunction, parentType: ArenaTypeRef): LLVMValueRef {
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw), 0u32) }
        if (method.IsPureAbstract()) {
            return SentinelI8Ptr(cgMod, i8PtrType)
        }
        if (parentType.GetTypeArgs().isEmpty()) {
            return SentinelI8Ptr(cgMod, i8PtrType)
        }
        return TypeInfoAsI8Ptr(cgMod, parentType, i8PtrType)
    }

    private func GenerateOuterTiFn(method: ArenaFunction, parentType: ArenaTypeRef): LLVMValueRef {
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw), 0u32) }
        if (method.IsPureAbstract()) {
            // The runtime calls any non-null entry of a generic target as a function.
            return unsafe { LLVMConstNull(i8PtrType) }
        }
        let typeInfoPtrType = ArenaCGType.GetOrCreateTypeInfoPtrType(cgMod.GetLLVMContext())
        let params = ArrayList<LLVMTypeRef>()
        params.add(typeInfoPtrType)
        let fnType = BuildLLVMFunctionType(typeInfoPtrType, params)
        let fnName = extendDefName + "_" + method.GetIdentifierWithoutPrefix() + "_GetOuterTiFn"
        let fn = cgMod.GetOrInsertFunction(fnName, fnType)
        if (unsafe { LLVMIsDeclaration(fn) } != 0) {
            unsafe { LLVMSetLinkage(fn, LLVMLinkageValue(LLVMLinkage.Private)) }
            AddFnAttr(fn, "native-interface-fn")
            unsafe { LLVMSetUnnamedAddress(fn, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr)) }
            let entry = IRBuilder2(cgMod)
            let block = entry.CreateEntryBasicBlock(fn, "entry")
            entry.SetInsertPoint(block)
            innerTypeMap[targetType.id] = InnerTiInfo(unsafe { LLVMGetParam(fn, 0u32) }, true)
            let outerTi = entry.CreateTypeInfo(parentType, genericParamsMap,
                canChangeBB: false)
            innerTypeMap.clear()
            entry.CreateRet(entry.CreateBitCast(outerTi, typeInfoPtrType))
            entry.close()
        }
        return unsafe { LLVMConstBitCast(fn, i8PtrType) }
    }

    private func GenerateFuncTableForType(methods: ArenaSpan, inheritedType: ArenaTypeRef): LLVMValueRef {
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw), 0u32) }
        if (methods.len == 0) {
            return unsafe { LLVMConstNull(i8PtrType) }
        }
        let funcTableSize = methods.len
        let tableType = unsafe { LLVMArrayType(i8PtrType, UInt32(funcTableSize * 2)) }
        let table = GetOrInsertCodeGenGlobal(cgMod, extendDefName + ".ft", tableType)
        if (unsafe { LLVMIsDeclaration(table) } != 0) {
            let values = ArrayList<LLVMValueRef>()
            let outerTypes = ArrayList<LLVMValueRef>(Int64(funcTableSize))
            for (i in 0..funcTableSize) {
                let slot = symbols.VirtualMethodAt(methods, i)
                let method = symbols.FunctionReference(slot.implementation, ARENA_INVALID_ID)
                if (!method.IsPureAbstract()) {
                    values.add(unsafe {
                        LLVMConstBitCast(cgMod.GetOrInsertCGFunction(method).GetRawFunction(), i8PtrType)
                    })
                } else {
                    values.add(unsafe { LLVMConstNull(i8PtrType) })
                }
                let parent = symbols.TypeAt(slot.parent).StripAllRefs()
                outerTypes.add(if (targetType.GetTypeArgs().isEmpty()) {
                    GenerateOuterTi(method, parent)
                } else {
                    GenerateOuterTiFn(method, parent)
                })
            }
            values.add(all: outerTypes)
            unsafe {
                LLVMSetInitializer(table, ConstArray(i8PtrType, values))
                LLVMSetLinkage(table, LLVMLinkageValue(LLVMLinkage.Private))
            }
            addAttribute(table, CJED_FUNC_TABLE_ATTR)
            if (NeedsWPDTypeMetadata(inheritedType)) {
                AttachWPDTypeMetadata(cgMod.GetLLVMContext(), table, WPDClassVTableTypeId(inheritedType))
                if (NeedsWPDVCallVisibilityMetadata(table)) {
                    AttachWPDVCallVisibilityMetadata(cgMod.GetLLVMContext(), table)
                }
            }
        }
        return unsafe { LLVMConstBitCast(table, i8PtrType) }
    }

    // Tier-3 WPD (docs/design/thinlto_wpd_devirtualization.md 3.2, 3.4): only
    // class slot tables carry `!type`, only under LTO, and never for tables of
    // externally defined types. Interface tables (`_CJT.mt.*`) are phase 3.
    // Generic intro types are skipped until the erased type id is settled, so
    // they stay out of any whole-program devirtualization (fail closed).
    private func NeedsWPDTypeMetadata(inheritedType: ArenaTypeRef): Bool {
        return cgMod.GetCGContext().GetCompileOptions().IsLTOEnabled() && !isForExternalType &&
            !inheritedType.GetClassDef().IsInterface() && inheritedType.GetTypeArgs().isEmpty()
    }

    // Keep vcall visibility fail-closed.  Private tables are the normal
    // ExtensionDef representation.  The linkage check also protects against a
    // declaration supplied by an imported or externally visible table reusing
    // this name.  Public type tests remain valid for private tables because the
    // LLVM linker tightens this metadata only after whole-program visibility is
    // proven for the final executable link.
    private func NeedsWPDVCallVisibilityMetadata(table: LLVMValueRef): Bool {
        let options = cgMod.GetCGContext().GetCompileOptions()
        if (!options.ShouldEmitWPDVisibilityMetadata()) {
            return false
        }
        return IsWPDVCallVisibilitySafe(table)
    }
}

/**
 * Returns true when the same CHIR type id occurs more than once. A repeated generic type argument
 * (e.g. `extend<W> D<W, W>`) constrains the runtime type arguments to be equal, so the extension
 * where-condition must be generated even though every type argument is generic.
 */
func HasRepeatedTypeArgIds(ids: ArrayList<ChirTypeId>): Bool {
    let seen = HashSet<ChirTypeId>()
    for (id in ids) {
        if (!seen.add(id)) {
            return true
        }
    }
    return false
}

/**
 * Runtime TypeInfo of a function type stores [return type, parameter types...], while CHIR stores
 * [parameter types..., return type]. The last CHIR argument therefore maps to runtime slot 0.
 */
func GetRuntimeFuncTypeArgIndex(chirArgIdx: Int64, chirArgNum: Int64): Int64 {
    CJC_ASSERT(chirArgIdx >= 0 && chirArgIdx < chirArgNum)
    return if (chirArgIdx + 1 == chirArgNum) { 0 } else { chirArgIdx + 1 }
}

/**
 * Load the runtime TypeInfo of the `chirArgIdx`-th CHIR type argument of `parentType`.
 * `typeArgs` is the runtime type-args array of `parentType`.
 *
 * A closure class TypeInfo only records the function TypeInfo at typeArgs[0], so the CHIR arguments
 * of a closure type are stored one level deeper, in the type args of that function TypeInfo.
 */
private func LoadRuntimeTypeArgInfo(irBuilder: IRBuilder2, parentType: ArenaTypeRef, typeArgs: LLVMValueRef,
    chirArgIdx: Int64, prefix: String): LLVMValueRef {
    let derefType = DeRef(parentType)
    let argNum = derefType.GetTypeArgs().size
    CJC_ASSERT(chirArgIdx < argNum)
    if (derefType.IsAutoEnvGenericBase()) {
        let funcTi = irBuilder.GetTypeInfoFromTiArray(typeArgs, 0, name: prefix + "_fnTi")
        let funcTypeArgs = irBuilder.GetTypeArgsFromTypeInfo(funcTi)
        return irBuilder.GetTypeInfoFromTiArray(funcTypeArgs, GetRuntimeFuncTypeArgIndex(chirArgIdx, argNum),
            name: prefix + "_ti")
    }
    if (derefType.IsFunc()) {
        return irBuilder.GetTypeInfoFromTiArray(typeArgs, GetRuntimeFuncTypeArgIndex(chirArgIdx, argNum),
            name: prefix + "_ti")
    }
    return irBuilder.GetTypeInfoFromTiArray(typeArgs, chirArgIdx, name: prefix + "_ti")
}

/**
 * The source-generic comparison only proves that the runtime type uses the same type template, it does
 * not prove that the number of type arguments is the same: tuples of different arities share Tuple.tt,
 * and function types of different arities share Closure.tt/CFunc.tt. Validate the runtime type-args
 * count before indexing the type-args array, otherwise a mismatched arity reads past the array or
 * wrongly satisfies the extension where-condition.
 */
private func CheckTypeArgNum(irBuilder: IRBuilder2, typeInfo: LLVMValueRef, typeArgs: LLVMValueRef,
    chirType: ArenaTypeRef, prefix: String): Unit {
    let derefType = DeRef(chirType)
    CJC_ASSERT(derefType.IsFunc() || derefType.IsAutoEnvGenericBase() || derefType.IsTuple())
    // A closure class TypeInfo exposes its type arguments through the function TypeInfo.
    let typeArgOwner = if (derefType.IsAutoEnvGenericBase()) {
        irBuilder.GetTypeInfoFromTiArray(typeArgs, 0, name: prefix + "_fnTi")
    } else {
        typeInfo
    }
    let llvmCtx = irBuilder.GetLLVMContext()
    let typeInfoType = ArenaCGType.GetOrCreateTypeInfoType(llvmCtx)
    let i8Ty = unsafe { LLVMInt8TypeInContext(llvmCtx.raw) }
    let argNumPtr = irBuilder.CreateStructGEP(typeInfoType, typeArgOwner, UInt32(TypeInfoLayout.typeArgsNumIndex))
    let runtimeArgNum = irBuilder.CreateLoad(i8Ty, argNumPtr, name: prefix + "_argNum")
    let expectedArgNum = unsafe { LLVMConstInt(i8Ty, UInt64(derefType.GetTypeArgs().size), 0) }
    HandleShortcutBranch(irBuilder, irBuilder.CreateICmp(LLVMIntPredicate.EQ, runtimeArgNum, expectedArgNum),
        prefix + "_arity")
}

private func HandleShortcutBranch(irBuilder: IRBuilder2, condition: LLVMValueRef, prefix: String): Unit {
    let blocks = irBuilder.CreateAndInsertBasicBlocks(ArrayList<String>(
        [GenNameForBB(prefix + "_true"), GenNameForBB(prefix + "_false")]))
    CJC_ASSERT(blocks.size == 2)
    irBuilder.CreateCondBr(condition, blocks[0], blocks[1])
    irBuilder.SetInsertPoint(blocks[1])
    irBuilder.CreateRet(irBuilder.GetFalse())
    irBuilder.SetInsertPoint(blocks[0])
}

private func GetTargetType(cgMod: CGModule, chirTy: ArenaTypeRef): LLVMValueRef {
    let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(cgMod.GetLLVMContext().raw), 0u32) }
    let cgType = cgMod.GetArenaCGType(chirTy)
    let res = if (cgType.IsDynamicGI()) { cgType.GetTypeTemplate() } else { cgType.GetTypeInfo() }
    return unsafe { LLVMConstBitCast(res, i8PtrType) }
}

private func GetEmptyExtensionDefContent(cgMod: CGModule, targetType: ArenaTypeRef): ArrayList<LLVMValueRef> {
    let context = cgMod.GetLLVMContext().raw
    let i8Type = unsafe { LLVMInt8TypeInContext(context) }
    let i16Type = unsafe { LLVMInt16TypeInContext(context) }
    let i32Type = unsafe { LLVMInt32TypeInContext(context) }
    let i8PtrType = unsafe { LLVMPointerType(i8Type, 0u32) }
    let defConstants = ArrayList<LLVMValueRef>()
    defConstants.add(unsafe {
        LLVMConstInt(i32Type,
            if (cgMod.GetArenaCGType(targetType).IsDynamicGI()) { UInt64(targetType.GetTypeArgs().size) } else { 0u64 },
            0)
    })
    defConstants.add(unsafe { LLVMConstNull(i8Type) })
    defConstants.add(unsafe { LLVMConstNull(i8Type) })
    defConstants.add(unsafe { LLVMConstNull(i16Type) })
    defConstants.add(GetTargetType(cgMod, targetType))
    defConstants.add(unsafe { LLVMConstNull(i8PtrType) })
    defConstants.add(unsafe { LLVMConstNull(i8PtrType) })
    defConstants.add(unsafe { LLVMConstNull(i8PtrType) })
    return defConstants
}

private func CreateExtensionDefForType(cgMod: CGModule, extensionDefName: String,
    content: ArrayList<LLVMValueRef>, inheritedType: ArenaTypeRef, isForExternalType: Bool, closedTarget: Bool): Bool {
    let extensionDefType = ArenaCGType.GetOrCreateExtensionDefType(cgMod.GetLLVMContext())
    let extensionDef = GetOrInsertCodeGenGlobal(cgMod, extensionDefName, extensionDefType)
    CJC_ASSERT(!extensionDef.isNull())
    if (unsafe { LLVMIsDeclaration(extensionDef) } == 0) {
        return false
    }
    unsafe {
        LLVMSetInitializer(extensionDef, ConstNamedStruct(extensionDefType, content))
        LLVMSetLinkage(extensionDef, LLVMLinkageValue(LLVMLinkage.Private))
    }
    addAttribute(extensionDef, GC_MTABLE_ATTR)
    let ctx = cgMod.GetLLVMContext()
    LLVMSetGlobalMetadata(ctx, extensionDef, "inheritedType", LLVMCreateMDTuple(ctx, UnwindGenericRelateType(ctx, inheritedType)))
    if (closedTarget && cgMod.GetCGContext().GetCompileOptions().ShouldEmitWPDTypeTests()) {
        LLVMSetGlobalMetadata(ctx, extensionDef, "cj.closed.target", LLVMCreateMDTuple(ctx, ArrayList<LLVMMetadataRef>()))
    }
    if (isForExternalType) {
        cgMod.AddExternalExtensionDef(extensionDef)
    } else {
        cgMod.AddNonExternalExtensionDef(extensionDef)
    }
    return true
}

private func GetOrderedParentTypesRecusively(classType: ArenaTypeRef, parents: ArrayList<ArenaTypeRef>,
    builder: ArenaCGDeclarations): Unit {
    if (let Some(superClass) <- classType.GetSuperClassTy(builder: builder)) {
        let copied = parents.clone()
        parents.clear()
        parents.add(superClass)
        for (parent in copied) {
            parents.add(parent)
        }
        GetOrderedParentTypesRecusively(superClass, parents, builder)
    }
    let classDef = classType.GetClassDef()
    let res = classDef.GetType().getOrThrow().CalculateGenericTyMapping(classType)
    CJC_ASSERT(res[0])
    // A subclass also inherits the interface extensions declared on its parent classes.
    // Extensions with generic constraints are intentionally left out of this traversal.
    for (extendDef in classDef.GetExtends()) {
        if (extendDef.GetGenericTypeParams().any({ param => !param.GetUpperBounds().isEmpty() })) {
            continue
        }
        let extendedType = extendDef.GetExtendedType() ?? continue
        let (matched, mapping) = extendedType.CalculateGenericTyMapping(classType)
        if (!matched) {
            continue
        }
        for (interfaceTy in extendDef.GetImplementedInterfaceTys()) {
            AddOrderedParentType(SubstituteArenaType(interfaceTy, mapping, builder), parents, builder)
        }
    }
    for (interfaceTy in classDef.GetImplementedInterfaceTys()) {
        AddOrderedParentType(SubstituteArenaType(interfaceTy, res[1], builder), parents, builder)
    }
}

private func AddOrderedParentType(parentType: ArenaTypeRef, parents: ArrayList<ArenaTypeRef>,
    builder: ArenaCGDeclarations): Unit {
    if (parents.any({ existing => existing == parentType })) {
        return
    }
    parents.add(parentType)
    GetOrderedParentTypesRecusively(parentType, parents, builder)
}

private func GetOrderedParentTypesRecusively(def: ArenaDefinition, parents: ArrayList<ArenaTypeRef>,
    builder: ArenaCGDeclarations): Unit {
    if (let Some(classDef) <- (def.AsClassDef())) {
        if (let Some(superClass) <- classDef.GetSuperClassTy()) {
            let copied = parents.clone()
            parents.clear()
            parents.add(superClass)
            for (parent in copied) {
                parents.add(parent)
            }
            GetOrderedParentTypesRecusively(superClass, parents, builder)
        }
    }
    for (interfaceTy in def.GetImplementedInterfaceTys()) {
        var found = false
        for (parentType in parents) {
            if (parentType == interfaceTy) {
                found = true
                break
            }
        }
        if (found) {
            continue
        }
        parents.add(interfaceTy)
        if (def.TestAttr(Attribute.COMPILER_ADD) && def.IsExtend()) {
            continue
        }
        GetOrderedParentTypesRecusively(interfaceTy, parents, builder)
    }
}

private func IsSameTypeArgs(left: ArrayList<ArenaTypeRef>, right: ArrayList<ArenaTypeRef>): Bool {
    if (left.size != right.size) {
        return false
    }
    var idx: Int64 = 0
    while (idx < left.size) {
        if (left[idx] != right[idx]) {
            return false
        }
        idx++
    }
    return true
}

private func IsDirectSuperTypeOf(inheritedType: ArenaTypeRef, targetType: ArenaTypeRef, builder: ArenaCGDeclarations): Bool {
    let subType = targetType.StripAllRefs()
    if (let Some(builtinTy) <- (subType.AsBuiltinType())) {
        for (superTy in builtinTy.GetSuperTypes(builder)) {
            if (superTy == inheritedType) {
                return true
            }
        }
    } else if (let Some(customTy) <- (subType.AsCustomType())) {
        for (superTy in customTy.GetImplementedInterfaceTys(builder)) {
            if (superTy == inheritedType) {
                return true
            }
        }
        if (let Some(classTy) <- (customTy.AsClassType())) {
            if (let Some(superClassTy) <- classTy.GetSuperClassTy(builder: builder)) {
                if (superClassTy == inheritedType) {
                    return true
                }
            }
        }
    }
    return false
}

private func ExtensionDefFlag(targetType: ArenaTypeRef, inheritedType: ArenaTypeRef, direct: Bool): UInt64 {
    var flag: UInt64 = 0b00000001u64
    if (direct) {
        flag |= 0b10000000u64
    }
    if (IsSameRootPackage(TargetPackageName(targetType), inheritedType.GetClassDef().GetPackageName())) {
        flag |= 0b00000110u64
    }
    return flag
}

private func IsCoreObjectDef(def: ArenaDefinition): Bool {
    return def.GetPackageName() == "std.core" && def.GetSrcCodeIdentifier() == "Object"
}

private func SentinelI8Ptr(cgMod: CGModule, i8PtrType: LLVMTypeRef): LLVMValueRef {
    let i64Type = unsafe { LLVMInt64TypeInContext(cgMod.GetLLVMContext().raw) }
    return unsafe { LLVMConstIntToPtr(LLVMConstInt(i64Type, 1u64, 0), i8PtrType) }
}

private func TypeInfoAsI8Ptr(cgMod: CGModule, ty: ArenaTypeRef, i8PtrType: LLVMTypeRef): LLVMValueRef {
    return unsafe { LLVMConstBitCast(cgMod.GetArenaCGType(ty.StripAllRefs()).GetTypeInfo(), i8PtrType) }
}

private func RequireClassType(def: ArenaDefinition): ArenaTypeRef {
    if (let Some(ty) <- def.GetType()) {
        if (let Some(classTy) <- (ty.AsClassType())) {
            return classTy
        }
    }
    throw IllegalStateException("class-like def has no class type: " + def.GetIdentifier())
}

private func RequireCustomType(def: ArenaDefinition): ArenaTypeRef {
    if (let Some(ty) <- def.GetType()) {
        return ty
    }
    throw IllegalStateException("custom def has no type: " + def.GetIdentifier())
}

private func RequireExtensionTargetType(def: ArenaDefinition): ArenaTypeRef {
    if (let Some(extendDef) <- (def.AsExtendDef())) {
        if (let Some(extendedType) <- extendDef.GetExtendedType()) {
            return extendedType
        }
    }
    return RequireCustomType(def)
}

private func TargetPackageName(targetType: ArenaTypeRef): String {
    if (let Some(customTy) <- (targetType.StripAllRefs().AsCustomType())) {
        return customTy.GetCustomTypeDef().GetPackageName()
    }
    return ""
}

private func BuildLLVMFunctionType(returnType: LLVMTypeRef, paramTypes: ArrayList<LLVMTypeRef>): LLVMTypeRef {
    if (paramTypes.isEmpty()) {
        return unsafe { LLVMFunctionType(returnType, CPointer<LLVMTypeRef>(), 0u32, 0) }
    }
    var result = LLVMNullType()
    try (paramPtr = LibC.malloc<LLVMTypeRef>(count: paramTypes.size).asResource()) {
        var idx: Int64 = 0
        while (idx < paramTypes.size) {
            unsafe { (paramPtr.value + idx).write(paramTypes[idx]) }
            idx++
        }
        result = unsafe { LLVMFunctionType(returnType, paramPtr.value, UInt32(paramTypes.size), 0) }
    }
    return result
}

private func EmitNonExternalExtensionDefsTable(cgMod: CGModule): Unit {
    let defs = cgMod.GetNonExternalExtensionDefs()
    if (defs.isEmpty()) {
        return
    }
    let extensionDefPtrType = ArenaCGType.GetOrCreateExtensionDefPtrType(cgMod.GetLLVMContext())
    let values = ArrayList<LLVMValueRef>()
    for (def in defs) {
        values.add(def)
    }
    values.add(unsafe { LLVMConstNull(extensionDefPtrType) })
    let arrayType = unsafe { LLVMArrayType(extensionDefPtrType, UInt32(values.size)) }
    let table = GetOrInsertCodeGenGlobal(cgMod, EXTENSION_DEFS_NAME, arrayType)
    unsafe {
        LLVMSetInitializer(table, ConstArray(extensionDefPtrType, values))
        LLVMSetLinkage(table, LLVMLinkageValue(LLVMLinkage.Private))
        LLVMSetGlobalConstant(table, 0)
    }
    addAttribute(table, "InnerTypeExtensions")
    cgMod.GetCGContext().AddLLVMUsedVars(EXTENSION_DEFS_NAME)
}

private func EmitExternalExtensionDefsTable(cgMod: CGModule): Unit {
    let defs = cgMod.GetExternalExtensionDefs()
    if (defs.isEmpty()) {
        return
    }
    let extensionDefPtrType = ArenaCGType.GetOrCreateExtensionDefPtrType(cgMod.GetLLVMContext())
    let values = ArrayList<LLVMValueRef>()
    for (def in defs) {
        values.add(def)
    }
    let arrayType = unsafe { LLVMArrayType(extensionDefPtrType, UInt32(values.size)) }
    let table = GetOrInsertCodeGenGlobal(cgMod, EXTERNAL_EXTENSION_DEFS_NAME, arrayType)
    unsafe {
        LLVMSetInitializer(table, ConstArray(extensionDefPtrType, values))
        LLVMSetLinkage(table, LLVMLinkageValue(LLVMLinkage.Private))
        LLVMSetGlobalConstant(table, 0)
    }
    addAttribute(table, "OuterTypeExtensions")
    cgMod.GetCGContext().AddLLVMUsedVars(EXTERNAL_EXTENSION_DEFS_NAME)
}

private func ConstNamedStruct(structType: LLVMTypeRef, values: ArrayList<LLVMValueRef>): LLVMValueRef {
    if (values.isEmpty()) {
        return unsafe { LLVMConstNamedStruct(structType, CPointer<LLVMValueRef>(), 0u32) }
    }
    var result = LLVMNullValue()
    try (valuePtr = LibC.malloc<LLVMValueRef>(count: values.size).asResource()) {
        var idx: Int64 = 0
        while (idx < values.size) {
            unsafe { (valuePtr.value + idx).write(values[idx]) }
            idx++
        }
        result = unsafe { LLVMConstNamedStruct(structType, valuePtr.value, UInt32(values.size)) }
    }
    return result
}

private func ConstArray(elementType: LLVMTypeRef, values: ArrayList<LLVMValueRef>): LLVMValueRef {
    if (values.isEmpty()) {
        return unsafe { LLVMConstArray(elementType, CPointer<LLVMValueRef>(), 0u32) }
    }
    var result = LLVMNullValue()
    try (valuePtr = LibC.malloc<LLVMValueRef>(count: values.size).asResource()) {
        var idx: Int64 = 0
        while (idx < values.size) {
            unsafe { (valuePtr.value + idx).write(values[idx]) }
            idx++
        }
        result = unsafe { LLVMConstArray(elementType, valuePtr.value, UInt32(values.size)) }
    }
    return result
}
