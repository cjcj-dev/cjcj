package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::basic.Linkage as BasicLinkage
import cjcj::option.GlobalOptions
import cjcj::option.ArchType
import cjcj::option.EnvironmentType
import cjcj::option.OptimizationLevel
import cjcj::option.OSType
import cjcj::option.TripleInfo
import cjcj::utils.CJC_ASSERT

private let CJ_PERSONALITY_FUNC_NAME: String = "__cj_personality_v0$"

public func SetCangjieGC(rawFunction: LLVMValueRef): Unit {
    if (rawFunction.isNull()) {
        return
    }
    unsafe { LLVMSetGC(rawFunction, CANGJIE_GC_CSTRING) }
    // Cangjie stackmaps and StackGrow require fixed RBP-relative frames.
    AddFnStringAttr(rawFunction, "frame-pointer", attrValue: "all")
    // Disallow dynamic stack realignment (e.g. `andq $-32, %rsp` for AVX YMM/ZMM spills).
    AddFnStringAttr(rawFunction, "no-realign-stack")
}

/**
 * A CHIR function that returns Nothing cannot return normally. When it is also
 * NO_INLINE it is a throw boundary, unless it is foreign and keeps its declared
 * C contract. Such functions receive the cold/noreturn recipe used by callers
 * to model their exceptional exits.
 */
public func IsColdNoReturnSignature(noInline: Bool, isForeign: Bool, returnType: Option<ArenaTypeRef>): Bool {
    if (!noInline || isForeign) {
        return false
    }
    if (let Some(ty) <- returnType) {
        return ty.IsNothing()
    }
    return false
}

func SetCFFIStub(wrapperKind: UInt8, isWrapper: Bool, rawFunction: LLVMValueRef): Unit {
    CJC_ASSERT(!rawFunction.isNull())
    if (wrapperKind == CFFI_WRAPPER_PKG_WRAPPER) {
        AddFnAttr(rawFunction, "pkg_c_wrapper")
    } else if (wrapperKind == CFFI_WRAPPER_PUBLIC_STUB || isWrapper) {
        AddFnAttr(rawFunction, CJSTUB_ATTR)
    } else {
        AddFnAttr(rawFunction, C2CJ_ATTR)
    }
}

private func StripBitCastValue(value: LLVMValueRef): LLVMValueRef {
    var current = value
    while (!current.isNull() && !unsafe { LLVMIsABitCastInst(current) }.isNull()) {
        current = unsafe { LLVMGetOperand(current, 0u32) }
    }
    return current
}

private func CalleeNameOfCall(value: LLVMValueRef): String {
    if (value.isNull()) {
        return ""
    }
    let isCall = unsafe { LLVMSelfhostIsCallInst(value) } != 0
    let isInvoke = unsafe { LLVMSelfhostIsInvokeInst(value) } != 0
    if (!isCall && !isInvoke) {
        return ""
    }
    let callee = StripBitCastValue(unsafe { LLVMGetCalledValue(value) })
    if (callee.isNull()) {
        return ""
    }
    return LLVMCStringToString(unsafe { LLVMGetValueName(callee) }) ?? ""
}

// True for the direct result of the object/array allocation intrinsics: a fresh,
// non-null managed object whose allocation covers at least one object header.
func IsFreshHeapAllocation(value: LLVMValueRef): Bool {
    if (value.isNull() || unsafe { LLVMIsAInstruction(value) }.isNull()) {
        return false
    }
    let calleeName = CalleeNameOfCall(StripBitCastValue(value))
    return calleeName.startsWith("llvm.cj.malloc.object") || calleeName.startsWith("llvm.cj.malloc.array")
}

public func CGValueFromProducer(rawVal: LLVMValueRef, cgType: ArenaCGType, isSRetArg!: Bool = false): CGValue {
    return cgType.GetCGModule().ValueFromProducer(rawVal, cgType, isSRetArg)
}

public open class CGValue {
    private var rawVal: LLVMValueRef
    private var cgType: Option<ArenaCGType>
    private var sRetArg: Bool

    public init() {
        rawVal = LLVMNullValue()
        cgType = None
        sRetArg = false
    }

    public init(rawVal: LLVMValueRef, cgType: Option<ArenaCGType>, isSRetArg!: Bool = false) {
        this.rawVal = rawVal
        this.cgType = cgType
        sRetArg = isSRetArg
    }

    public open func GetRawValue(): LLVMValueRef { return rawVal }
    public func GetCGType(): Option<ArenaCGType> { return cgType }
    public func GetLLVMType(): LLVMTypeRef {
        if (let Some(valueType) <- cgType) {
            return valueType.GetLLVMType()
        }
        return LLVMNullType()
    }
    public func IsSRetArg(): Bool { return sRetArg }
}

public class MTableInterfaceInfo {
    public let interfaceTy: ArenaTypeRef
    public let candidateTy: Option<ArenaTypeRef>
    public let origin: Option<DefId>

    public init(interfaceTy: ArenaTypeRef, candidateTy: Option<ArenaTypeRef>, origin!: Option<DefId> = None) {
        this.interfaceTy = interfaceTy
        this.candidateTy = candidateTy
        this.origin = origin
    }
}

public class CGModule {
    private let cgCtx: CGContext
    private var module: Option<LLVMModuleHandle> = None
    // LLVM 23 keeps CJ store strength on StoreInst but omits it from bitcode.
    var needsSerializableBarriers: Bool = false
    prop declarationTypes: ChirTypeArena { get() { cgCtx.GetCGPkgContext().arenaDeclarations.pkg.typeArena } }

    func ArenaTypeId(ty: ArenaTypeRef): ChirTypeId { ty.id }

    func BodyType(id: ChirTypeId): ArenaTypeRef { cgCtx.declarations.TypeAt(id) }

    public func GetArenaCGType(chirTy: ArenaTypeRef, addrSpace!: UInt32 = 0): ArenaCGType {
        ResolveType(ArenaTypeId(chirTy), addrSpace: addrSpace)
    }

    public func ResolveType(id: ChirTypeId, addrSpace!: UInt32 = 0): ArenaCGType {
        let layouts = GetArenaTypeLayouts()
        let row = layouts.declarations.TypeRow(id)
        if (row.typeKind == TypeKind.TYPE_CLASS && row.argLen == 0 && layouts.declarations.pkg.IsAutoEnvClass(row.defId)) {
            let ty = ArenaCGTypeUse(layouts.declarations, id)
            if (ty.IsAutoEnvBase() && let Some(parent) <- ty.Super()) { return ResolveType(parent.id) }
        }
        let space = if (row.typeKind == TypeKind.TYPE_REFTYPE) { addrSpace } else { 0u32 }
        let layout = if (space == 0) { layouts.TryGetLayout(id) }
            else { layouts.ReferenceLayout(ArenaCGTypeUse(layouts.declarations, id), space) }
        let resolved = layout ?? throw IllegalStateException("missing arena layout for type ${id}")
        return ArenaCGType(this, id, resolved, space)
    }

    private var arenaLLVMDecls: Option<ArenaCGModuleDeclarations> = None
    private var arenaTypeLayouts: Option<ArenaCGTypeLayouts> = None
    private var cachedTargetData: Option<LLVMTargetDataHandle> = None
    private var cachedUnitTypeValue: LLVMValueRef = LLVMNullValue()
    private let functions: HashMap<UIntNative, CGFunction> = HashMap<UIntNative, CGFunction>()
    private let globalVariables: HashMap<String, CGValue> = HashMap<String, CGValue>()
    private var arenaBody: Option<ArenaEmitState> = None
    private let importedArenaBodies = HashMap<FuncId, ChirFuncArena>()
    private let localValueMapping: HashMap<ArenaSymbol, CGValue> = HashMap<ArenaSymbol, CGValue>()
    // Mirrors CodeGen/CGModule.h:309-310.
    private let linkNameUsedInMeta: HashSet<String> = HashSet<String>()
    // Some entry of linkNameUsedInMeta has an embedded NUL byte. Reset with every clear of the set.
    private var linkNameUsedInMetaHasNul: Bool = false
    private let externalExtensionDefs: ArrayList<LLVMValueRef> = ArrayList<LLVMValueRef>()
    private let nonExternalExtensionDefs: ArrayList<LLVMValueRef> = ArrayList<LLVMValueRef>()
    private let extensionDefStartIndices: HashMap<String, Int64> = HashMap<String, Int64>()
    private let extensionMatches = HashMap<String, Array<Bool>>()
    private let extensionDefInterfaces: HashMap<String, ArrayList<MTableInterfaceInfo>> =
        HashMap<String, ArrayList<MTableInterfaceInfo>>()
    private let cSignatures = HashMap<ChirTypeId, ArenaCGFunctionSignature>()
    private let coldRaiseHelpers = HashMap<String, LLVMValueRef>()
    private let overflowIntrinsics = HashMap<UInt64, (LLVMValueRef, LLVMTypeRef)>()
    private let expectIntrinsics = HashMap<UInt32, (LLVMValueRef, LLVMTypeRef)>()
    private let overflowExceptionHelpers = HashMap<String, (LLVMValueRef, LLVMTypeRef)>()
    private let arithmeticExceptionHelpers = HashMap<String, (LLVMValueRef, LLVMTypeRef)>()
    private let ghostCFuncArgValues: ArrayList<CGValue> = ArrayList<CGValue>()
    private var diBuilder: Option<DIBuilder> = None

    public init(subCHIRPackage: SubCHIRPackage, cgPkgCtx: CGPkgContext,
        llvmContext!: LLVMContextHandle = LLVMContextHandle.Create()) {
        cgCtx = CGContext(subCHIRPackage, cgPkgCtx, llvmContext: llvmContext)
        try {
        let moduleName = "${subCHIRPackage.subCHIRPackageIdx}-" + cgPkgCtx.GetCurrentPkgName()
        let moduleHandle = LLVMModuleHandle.Create(moduleName, cgCtx.GetLLVMContext())
        module = moduleHandle
        InitModuleFlags(moduleHandle)
        moduleHandle.SetDataLayout(CGModule.GetDataLayoutString(
            cgCtx.GetCompileOptions().target, isLTO: cgCtx.GetCompileOptions().IsLTOEnabled()))
        moduleHandle.SetTargetTriple(CGModule.GetTargetTripleString(cgCtx.GetCompileOptions().target))
        InitDebugInfo()
        let arena = cgPkgCtx.arenaDeclarations.pkg
        for (fn in subCHIRPackage.chirImportedInlineFuncs) {
            let owner = fn.id
            importedArenaBodies[owner] = GetExecutableArenaBody(arena, fn).getOrThrow()
        }
        } catch (e: Exception) {
            try { Clear() } catch (_: Exception) { () }
            throw e
        }
    }

    func ValueFromProducer(rawVal: LLVMValueRef, cgType: ArenaCGType, isSRetArg: Bool): CGValue {
        return CGValue(rawVal, cgType, isSRetArg: isSRetArg)
    }

    public func TryGetArenaTypeLayout(id: ChirTypeId): Option<ArenaCGTypeLayout> {
        return GetArenaTypeLayouts().TryGetLayout(id)
    }

    public func GetArenaLLVMDeclarations(): ArenaCGModuleDeclarations {
        if (let Some(emitter) <- arenaLLVMDecls) { return emitter }
        let emitter = ArenaCGModuleDeclarations(GetArenaTypeLayouts(), module.getOrThrow(), cgCtx.GetCompileOptions(),
            parallel: cgCtx.IsCGParallelEnabled(), escapes: cgCtx.GetCGPkgContext().arenaEscapeAnalysis)
        emitter.extensionStarts = extensionDefStartIndices
        emitter.extensionMatches = extensionMatches
        arenaLLVMDecls = emitter
        return emitter
    }

    private func ClearIntrinsicCaches(): Unit {
        coldRaiseHelpers.clear()
        overflowIntrinsics.clear()
        expectIntrinsics.clear()
        overflowExceptionHelpers.clear()
        arithmeticExceptionHelpers.clear()
    }

    func ReleaseArenaCaches(): Unit {
        // C ABI signatures also retain the per-module layout resolver.
        cSignatures.clear()
        ClearIntrinsicCaches()
        arenaLLVMDecls = None
        arenaTypeLayouts = None
    }

    func GetColdRaiseHelper(key: String): Option<LLVMValueRef> {
        return coldRaiseHelpers.get(key)
    }

    func CacheColdRaiseHelper(key: String, helper: LLVMValueRef): Unit {
        coldRaiseHelpers[key] = helper
    }

    func GetCachedOverflowIntrinsic(key: UInt64): Option<(LLVMValueRef, LLVMTypeRef)> {
        return overflowIntrinsics.get(key)
    }

    func CacheOverflowIntrinsic(key: UInt64, entry: (LLVMValueRef, LLVMTypeRef)): Unit {
        overflowIntrinsics[key] = entry
    }

    func GetCachedExpectIntrinsic(bitWidth: UInt32): Option<(LLVMValueRef, LLVMTypeRef)> {
        return expectIntrinsics.get(bitWidth)
    }

    func CacheExpectIntrinsic(bitWidth: UInt32, entry: (LLVMValueRef, LLVMTypeRef)): Unit {
        expectIntrinsics[bitWidth] = entry
    }

    func GetCachedExceptionHelper(isOverflow: Bool, ident: String): Option<(LLVMValueRef, LLVMTypeRef)> {
        return if (isOverflow) { overflowExceptionHelpers.get(ident) } else { arithmeticExceptionHelpers.get(ident) }
    }

    func CacheExceptionHelper(isOverflow: Bool, ident: String, entry: (LLVMValueRef, LLVMTypeRef)): Unit {
        if (isOverflow) {
            overflowExceptionHelpers[ident] = entry
        } else {
            arithmeticExceptionHelpers[ident] = entry
        }
    }

    func GetArenaTypeLayouts(): ArenaCGTypeLayouts {
        if (let Some(layouts) <- arenaTypeLayouts) { return layouts }
        let layouts = ArenaCGTypeLayouts(cgCtx.declarations, GetLLVMContext(),
            GetModuleTargetData(), cgCtx.GetCompileOptions().target, owner: cgCtx)
        arenaTypeLayouts = layouts
        return layouts
    }

    public func GetCGContext(): CGContext { return cgCtx }
    public func GetLLVMContext(): LLVMContextHandle { return cgCtx.GetLLVMContext() }

    func RememberCSignature(sig: ArenaCGFunctionSignature): Unit {
        cSignatures[sig.signature.id] = sig
    }

    func GetCSignature(id: ChirTypeId): Option<ArenaCGFunctionSignature> {
        if (let Some(sig) <- cSignatures.get(id)) { return sig }
        let layouts = GetArenaTypeLayouts()
        let sig = ArenaCGFunctionSignature(layouts, ArenaCGTypeUse(layouts.declarations, id))
        CJC_ASSERT(sig.cFunc)
        // An enclosing record may still be under construction. Retry after completion.
        if (!sig.Build()) { return None }
        RememberCSignature(sig)
        return sig
    }

    func GetCABI(id: ChirTypeId): ArenaCGCFunctionType {
        return GetCSignature(id).getOrThrow().cABI.getOrThrow()
    }

    public func CreateGhostCFuncArgValue(llvmValue: LLVMValueRef, ty: ArenaCGType): CGValue {
        let value = CGValue(llvmValue, ty)
        ghostCFuncArgValues.add(value)
        return value
    }

    func HasPendingTypeInfos(): Bool { arenaLLVMDecls?.HasPendingTypeInfos() ?? false }

    public func GenTypeInfo(): Unit {
        arenaLLVMDecls?.DrainTypeInfos(diBuilder: diBuilder)
    }

    public func GenTypeTemplate(): Unit {
        arenaLLVMDecls?.DrainTypeTemplates(diBuilder: diBuilder)
    }

    public func OwnsCustomTypeDef(def: ArenaDefinition): Bool {
        return cgCtx.GetSubCHIRPackage().OwnsCustomDef(def)
    }

    public func OwnsTypeTemplateName(name: String): Bool {
        return cgCtx.GetSubCHIRPackage().OwnsTypeTemplateName(name)
    }

    public func GetLLVMModule(): Option<LLVMModuleHandle> {
        return module
    }

    public func GenerateTypeNameConstantString(typeMangledName: String, isWeakODR: Bool,
        qualifiedName!: String = ""): LLVMValueRef {
        let context = GetLLVMContext().raw
        let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(context), 0u32) }
        let moduleHandle = module ?? return unsafe { LLVMConstNull(i8PtrType) }
        return LLVMTypeNameString(moduleHandle, GetLLVMContext(), typeMangledName, isWeakODR, qualifiedName)
    }

    private func GeneratePrivateUnnamedAddrConstant(name: String, constVal: LLVMValueRef): LLVMValueRef {
        let moduleHandle = module ?? return LLVMNullValue()
        let constantType = unsafe { LLVMTypeOf(constVal) }
        var result = LLVMNullValue()
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            result = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
            if (result.isNull()) {
                result = unsafe { LLVMAddGlobal(moduleHandle.raw, constantType, nameCString.value) }
            }
        }
        if (!unsafe { LLVMGetInitializer(result) }.isNull()) { return result }
        unsafe {
            LLVMSetGlobalConstant(result, 1)
            LLVMSetUnnamedAddress(result, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr))
            LLVMSetAlignment(result, GetPrefTypeAlignment(constantType))
            LLVMSetInitializer(result, constVal)
        }
        AddLinkageTypeMetadata(result, LLVMLinkage.Private, false)
        return result
    }

    public func GetOrCreateGlobalVariable(constVal: LLVMValueRef, gvContent: String, isTuple: Bool): LLVMValueRef {
        let baseName = if (isTuple) { GetConstantTupleName(gvContent) } else { GetConstantArrayName(gvContent) }
        var name = baseName
        var collisionId: UIntNative = 1
        while (true) {
            let moduleHandle = module ?? return LLVMNullValue()
            var namedValue = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
                namedValue = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
                if (namedValue.isNull()) {
                    namedValue = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
                }
                if (namedValue.isNull()) {
                    namedValue = unsafe {
                        LLVMGetNamedGlobalAlias(moduleHandle.raw, nameCString.value, UIntNative(name.size))
                    }
                }
                if (namedValue.isNull()) {
                    namedValue = unsafe {
                        LLVMGetNamedGlobalIFunc(moduleHandle.raw, nameCString.value, UIntNative(name.size))
                    }
                }
            }
            if (namedValue.isNull()) {
                return GeneratePrivateUnnamedAddrConstant(name, constVal)
            }
            if (!unsafe { LLVMIsAGlobalVariable(namedValue) }.isNull()) {
                let initializer = unsafe { LLVMGetInitializer(namedValue) }
                if (!initializer.isNull() && initializer.toUIntNative() == constVal.toUIntNative()) {
                    return namedValue
                }
            }
            name = baseName + "." + collisionId.toString()
            collisionId++
        }
        return LLVMNullValue()
    }

    func EnumConstructorParams(ty: ArenaTypeRef, index: Int64): ArrayList<ArenaTypeRef> {
        return ty.GetConstructorInfos(cgCtx.declarations)[index].funcType.getOrThrow().GetParamTypes()
    }

    func EnumConstructorFactory(ty: ArenaTypeRef, index: Int64): String {
        let def = cgCtx.declarations.DefinitionOf(ty.id)
        let id = declarationTypes.DeclarationIdAt(def.constructors, UInt32(index))
        return cgCtx.declarations.pkg.ConstructorAnnotationFactory(id)
    }

    public func GetEnumCaseClassName(chirEnumType: ArenaTypeRef, ctorIndex: Int64): String {
        return ArenaCGTypeUse(GetArenaTypeLayouts().declarations, ArenaTypeId(chirEnumType)).EnumCaseName(ctorIndex)
    }

    public func GetOrCreateEnumCtorTIOrTT(chirEnumType: ArenaTypeRef, ctorIndex: Int64): LLVMValueRef {
        let isTT = GetArenaCGType(chirEnumType).IsDynamicGI()
        let className = GetEnumCaseClassName(chirEnumType, ctorIndex) + if (isTT) { ".tt" } else { ".ti" }
        let globalType = if (isTT) {
            ArenaCGType.GetOrCreateTypeTemplateType(cgCtx.GetLLVMContext())
        } else {
            ArenaCGType.GetOrCreateTypeInfoType(cgCtx.GetLLVMContext())
        }
        if (let Some(moduleHandle) <- module) {
            var global = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(className) }.asResource()) {
                global = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, nameCString.value) }
                if (global.isNull()) {
                    global = unsafe { LLVMAddGlobal(moduleHandle.raw, globalType, nameCString.value) }
                    EnumCtorTIOrTTGenerator(this, chirEnumType, ctorIndex).Emit()
                }
            }
            return global
        }
        return LLVMNullValue()
    }

    public func ReleaseLLVMModule(): Option<LLVMModuleHandle> {
        FinalizeDebugInfo()
        let released = module
        module = None
        arenaTypeLayouts = None
        cachedTargetData = None
        cachedUnitTypeValue = LLVMNullValue()
        ClearIntrinsicCaches()
        if (let Some(moduleHandle) <- released) {
            moduleHandle.EnableContextDisposalOnClose()
        }
        return released
    }

    public func ResetLLVMModule(newModule: LLVMModuleHandle): Unit {
        FinalizeDebugInfo()
        if (let Some(oldModule) <- module) {
            oldModule.close()
        }
        module = newModule
        arenaLLVMDecls = None
        arenaTypeLayouts = None
        cachedTargetData = None
        cachedUnitTypeValue = LLVMNullValue()
        ClearIntrinsicCaches()
        cgCtx.ResetModuleState()
    }

    public func Clear(): Unit {
        arenaTypeLayouts = None
        cachedTargetData = None
        cachedUnitTypeValue = LLVMNullValue()
        ClearIntrinsicCaches()
        var failure: Option<Exception> = None
        try {
            FinalizeDebugInfo()
        } catch (e: Exception) {
            failure = Some(e)
        }
        try {
        if (let Some(moduleHandle) <- module) {
            moduleHandle.close()
            module = None
        }
        functions.clear()
        globalVariables.clear()
        localValueMapping.clear()
        importedArenaBodies.clear()
        linkNameUsedInMeta.clear()
        linkNameUsedInMetaHasNul = false
        externalExtensionDefs.clear()
        nonExternalExtensionDefs.clear()
        extensionDefStartIndices.clear()
        extensionMatches.clear()
        extensionDefInterfaces.clear()
        cSignatures.clear()
        ghostCFuncArgValues.clear()
        cgCtx.Clear()
        } catch (e: Exception) {
            if (failure.isNone()) { failure = Some(e) }
        } finally {
            try {
                cgCtx.GetLLVMContext().close()
            } catch (e: Exception) {
                if (failure.isNone()) { failure = Some(e) }
            }
        }
        if (let Some(e) <- failure) { throw e }
    }

    public func GetOrInsertCGFunction(chirValue: ArenaSymbol, forWrapper!: Bool = false,
        forWithTIWrapper!: Bool = false): CGFunction {
        if (let Some(mapped) <- localValueMapping.get(chirValue)) {
            return (mapped as CGFunction).getOrThrow()
        }
        let fn = (chirValue as ArenaFunction).getOrThrow()
        let id = fn.id
        let row = fn.row
        let name = fn.name
        let declared = fn.GetFuncType().getOrThrow()
        let source = if (declared.IsCFunc()) { declared } else { fn.GetOverrideSrcFuncType() ?? declared }
        let (raw, sig) = GetArenaLLVMDeclarations().DeclareFunction(id, row, name, forWrapper, forWithTIWrapper,
            source: source) ??
            throw IllegalStateException("missing arena function signature for " + fn.GetIdentifier())
        let function = CGFunction(raw, sig, fn, this)
        AddGenericParamMappings(raw, function, fn, sig)
        functions[raw.toUIntNative()] = function
        localValueMapping[fn] = function
        return function
    }

    private func AddGenericParamMappings(rawFunction: LLVMValueRef, cgFunc: CGFunction, fn: ArenaFunction,
        signature: ArenaCGFunctionSignature): Unit {
        let generics = fn.GetGenericTypeParams()
        let indices = signature.GetGenericParamIndices()
        // A coalesced import can bind fewer generics than its directory entry.
        for (i in 0..min(indices.size, generics.size)) {
            let typeInfoParam = unsafe { LLVMGetParam(rawFunction, UInt32(indices[i])) }
            AddGenericParamMapping(cgFunc, generics[i], { _: IRBuilder2 => typeInfoParam })
        }
        if (let Some(outerInfoIndex) <- signature.GetOuterTypeInfoIndex()) {
            if (fn.IsInExtend()) {
                let extendDef = fn.GetParentCustomTypeDef().getOrThrow()
                let outerTypeInfo = unsafe { LLVMGetParam(rawFunction, UInt32(outerInfoIndex)) }
                AddExtendGenericParamMappings(cgFunc, extendDef, outerTypeInfo)
            }
            AddOuterGenericParamMappings(rawFunction, cgFunc, fn, outerInfoIndex)
        }
    }

    private func AddGenericParamMapping(cgFunc: CGFunction, genericTy: ArenaTypeRef,
        provider: (IRBuilder2) -> LLVMValueRef): Unit {
        if (cgFunc.genericParamsMap.contains(genericTy.id)) {
            return
        }
        cgFunc.genericParamsMap[genericTy.id] = provider
        cgFunc.genericParamsNameMap[genericTy.ToString()] = provider
        cgFunc.genericParamsNameMap[genericTy.GetIdentifier()] = provider
        cgFunc.genericParamsNameMap[genericTy.GetSrcCodeIdentifier()] = provider
    }

    private func AddOuterGenericParamMappings(rawFunction: LLVMValueRef, cgFunc: CGFunction, fn: ArenaFunction,
        outerInfoIndex: Int64): Unit {
        let parentDef = fn.GetParentCustomTypeDef() ?? return
        let outerTypeInfo = unsafe { LLVMGetParam(rawFunction, UInt32(outerInfoIndex)) }
        try (nameCString = unsafe { LibC.mallocCString("outerTI") }.asResource()) {
            unsafe { LLVMSetValueName2(outerTypeInfo, nameCString.value, UIntNative("outerTI".size)) }
        }
        let extendDefOpt = parentDef.AsExtendDef()
        let parentTy = if (let Some(extendDef) <- extendDefOpt) {
            extendDef.GetExtendedType()
        } else {
            parentDef.GetType()
        }
        if (!parentDef.GetGenericTypeParams().isEmpty()) {
            if (let Some(parentTyValue) <- parentTy) {
                if (!cgFunc.genericParamsMap.contains(parentTyValue.id)) {
                    cgFunc.genericParamsMap[parentTyValue.id] = { _: IRBuilder2 => outerTypeInfo }
                    cgFunc.genericParamsNameMap[parentTyValue.ToString()] = { _: IRBuilder2 => outerTypeInfo }
                }
            }
        }
        var idx: Int64 = 0
        for (genericTy in parentDef.GetGenericTypeParams()) {
            let capturedIdx = idx
            if (!cgFunc.genericParamsMap.contains(genericTy.id)) {
                AddGenericParamMapping(cgFunc, genericTy, {
                    irBuilder: IRBuilder2 =>
                    if (let Some(parentTyValue) <- parentTy && capturedIdx < DeRef(parentTyValue).GetTypeArgs().size) {
                        LoadRuntimeTypeArgFromTypeInfo(irBuilder, parentTyValue, outerTypeInfo, capturedIdx,
                            prefix: "outer")
                    } else {
                        irBuilder.GetTypeInfoFromTypeInfoArgs(outerTypeInfo, capturedIdx)
                    }
                })
            }
            idx++
        }
    }

    private func AddExtendGenericParamMappings(cgFunc: CGFunction, extendDef: ArenaDefinition,
        outerTypeInfo: LLVMValueRef): Unit {
        let extendedTy = extendDef.GetExtendedType() ??
            throw IllegalStateException("extend function has no extended type: " + extendDef.GetIdentifier())
        for (genericTy in extendDef.GetGenericTypeParams()) {
            let path = ArrayList<Int64>()
            if (!CollectGenericTypeInfoPath(extendedTy, genericTy, path)) {
                throw IllegalStateException("extend generic type is not reachable from extended type: " +
                    genericTy.ToString())
            }
            let capturedPath = CopyTypeInfoPath(path)
            AddGenericParamMapping(cgFunc, genericTy, {
                irBuilder: IRBuilder2 =>
                if (capturedPath.isEmpty()) {
                    outerTypeInfo
                } else {
                    LoadTypeInfoWithPath(irBuilder, extendedTy, outerTypeInfo, capturedPath)
                }
            })
        }
    }

    private func CollectGenericTypeInfoPath(srcTy: ArenaTypeRef, genericTy: ArenaTypeRef, path: ArrayList<Int64>): Bool {
        let baseTy = srcTy.StripAllRefs()
        if (baseTy == genericTy) {
            return true
        }
        let typeArgs = baseTy.GetTypeArgs()
        for (idx in 0..typeArgs.size) {
            path.add(idx)
            if (CollectGenericTypeInfoPath(typeArgs[idx], genericTy, path)) {
                return true
            }
            path.remove(at: path.size - 1)
        }
        return false
    }

    private func CopyTypeInfoPath(path: ArrayList<Int64>): ArrayList<Int64> {
        let out = ArrayList<Int64>()
        for (idx in path) {
            out.add(idx)
        }
        return out
    }

    private func LoadTypeInfoWithPath(irBuilder: IRBuilder2, rootType: ArenaTypeRef, rootTypeInfo: LLVMValueRef,
        path: ArrayList<Int64>): LLVMValueRef {
        var currentType = DeRef(rootType)
        var currentTypeInfo = rootTypeInfo
        for (idx in path) {
            currentTypeInfo = LoadRuntimeTypeArgFromTypeInfo(irBuilder, currentType, currentTypeInfo, idx,
                prefix: "outer")
            currentType = DeRef(currentType.GetTypeArgs()[idx])
        }
        return currentTypeInfo
    }

    public func GetOrInsertFunction(funcName: String, functionType: LLVMTypeRef): LLVMValueRef {
        if (let Some(moduleHandle) <- module) {
            var result = LLVMNullValue()
            try (nameCString = unsafe { LibC.mallocCString(funcName) }.asResource()) {
                result = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
                if (result.isNull()) {
                    result = unsafe { LLVMAddFunction(moduleHandle.raw, nameCString.value, functionType) }
                }
            }
            return result
        }
        return LLVMNullValue()
    }

    public func GetExceptionIntrinsicPersonality(): LLVMValueRef {
        let returnType = unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }
        let functionType = unsafe { LLVMFunctionType(returnType, CPointer<LLVMTypeRef>(), 0u32, 1) }
        if (cgCtx.GetCompileOptions().target.IsMacOS()) {
            return GetOrInsertFunction(CJ_PERSONALITY_FUNC_NAME, functionType)
        }
        if (let Some(moduleHandle) <- module) {
            var result = LLVMNullValue()
            var created = false
            try (nameCString = unsafe { LibC.mallocCString(CJ_PERSONALITY_FUNC_NAME) }.asResource()) {
                result = unsafe { LLVMGetNamedFunction(moduleHandle.raw, nameCString.value) }
                if (result.isNull()) {
                    result = unsafe { LLVMAddFunction(moduleHandle.raw, nameCString.value, functionType) }
                    created = true
                }
            }
            if (created && !result.isNull()) {
                AddLinkageTypeMetadata(result, LLVMLinkage.Private, false)
                try (entryBuilder = IRBuilder2(this)) {
                    let entryBlock = entryBuilder.CreateEntryBasicBlock(result, "entry")
                    try (personalityBuilder = IRBuilder2(this, entryBlock)) {
                        _ = personalityBuilder.CreateRet(unsafe { LLVMConstInt(returnType, 0u64, 0) })
                    }
                }
            }
            return result
        }
        return LLVMNullValue()
    }

    public func SetExceptionIntrinsicPersonality(rawFunction: LLVMValueRef): Unit {
        if (rawFunction.isNull()) {
            return
        }
        let personality = GetExceptionIntrinsicPersonality()
        if (!personality.isNull()) {
            unsafe { LLVMSetPersonalityFn(rawFunction, personality) }
        }
    }

    public func HasPersonalityFunction(rawFunction: LLVMValueRef): Bool {
        return !rawFunction.isNull() && unsafe { LLVMHasPersonalityFn(rawFunction) } != 0
    }

    public func GetPersonalityFunction(rawFunction: LLVMValueRef): LLVMValueRef {
        if (rawFunction.isNull() || !HasPersonalityFunction(rawFunction)) {
            return LLVMNullValue()
        }
        return unsafe { LLVMGetPersonalityFn(rawFunction) }
    }

    private func HasFunctionBody(fn: ArenaFunction): Bool {
        let context = cgCtx.GetCGPkgContext()
        // A split module can declare a definition after its owner releases the body.
        let id = fn.id
        return context.IsArenaDefinition(id) || GetFrozenBody(fn).isSome()
    }

    private func MaybeAttachExceptionPersonality(rawFunction: LLVMValueRef, fn: ArenaFunction): Unit {
        if (rawFunction.isNull() || fn.TestAttr(Attribute.FOREIGN) || fn.TestAttr(Attribute.IMPORTED) ||
            fn.IsCFFIWrapper()) { return }
        let freestanding = cgCtx.GetCompileOptions().freestanding
        if (let Some(body) <- ActiveArenaBody(fn)) {
            if (freestanding && !body.hasLandingPad) { return }
            // Landing pads require the personality. Keep the legacy personality
            // on ordinary definitions too, even when they have no handlers.
            let reader = body.reader
            if (!reader.Types().ReadFunction(reader.FunctionId()).defined && !body.hasLandingPad) { return }
        } else if (freestanding || !HasFunctionBody(fn)) { return }
        SetExceptionIntrinsicPersonality(rawFunction)
    }

    public func GetOrInsertGlobalVariable(chirGV: ArenaGlobal): CGValue {
        if (let Some(mappedValue) <- localValueMapping.get(chirGV)) {
            return mappedValue
        }
        let name = GetCodeGenGlobalName(chirGV)
        let chirType = if (let Some(valueType) <- chirGV.GetType()) {
            valueType
        } else {
            throw IllegalArgumentException("global variable has no CHIR type: " + name)
        }
        let cgType = GetArenaCGType(chirType)
        let rawGlobal = GetArenaLLVMDeclarations().DeclareGlobal(chirGV.id, chirGV.row, chirGV.name) ??
            throw IllegalStateException("missing arena global layout for " + name)
        let cgValue = CGValue(rawGlobal, cgType)
        globalVariables[name] = cgValue
        localValueMapping[chirGV] = cgValue
        return cgValue
    }

    func GetFrozenBody(fn: ArenaFunction): Option<ChirFuncArena> {
        let symbols = cgCtx.GetCGPkgContext().arenaDeclarations
        let id = fn.id
        if (let Some(body) <- importedArenaBodies.get(id)) { return body }
        return GetExecutableArenaBody(symbols.pkg, fn)
    }

    func ReleaseBorrowedArenaBody(owner: FuncId): Unit { importedArenaBodies.remove(owner) }

    func WithArenaBody<T>(fn: ArenaFunction, reader: ChirFuncArena, emit: (ArenaEmitState) -> T): T {
        let previous = arenaBody
        if (let Some(active) <- previous && active.function.id == fn.id) { return emit(active) }
        let body = ArenaEmitState(reader, fn, cgCtx.declarations)
        arenaBody = Some(body)
        try {
            return emit(body)
        } finally {
            arenaBody = previous
        }
    }

    private func ActiveArenaBody(fn: ArenaFunction): Option<ArenaEmitState> {
        if (let Some(body) <- arenaBody && body.function.id == fn.id) { return body }
        return None
    }

    func GetCodeGenBody(fn: ArenaFunction): ArenaEmitState { ActiveArenaBody(fn).getOrThrow() }
    func GetCodeGenReturnValue(fn: ArenaFunction): Option<ArenaVal> { GetCodeGenBody(fn).ReturnValue() }
    func GetCodeGenParameter(fn: ArenaFunction, index: Int64): ArenaVal { GetCodeGenBody(fn).ParameterAt(index) }
    func GetCodeGenParamCount(fn: ArenaFunction): Int64 {
        if (let Some(body) <- ActiveArenaBody(fn)) { return Int64(body.Root().paramLen) }
        return fn.GetFuncType().getOrThrow().GetParamTypes().size
    }

    func GetMappedValue(value: ArenaVal): Option<CGValue> { value.state.mappedValues[value.Index()] }
    func SetValuesToLoad(value: ArenaVal, ty: LLVMTypeRef, raw: LLVMValueRef): Unit {
        value.state.SetValueToLoad(value.Index(), (ty, raw))
    }
    func GetValuesToLoad(value: ArenaVal): Option<(LLVMTypeRef, LLVMValueRef)> {
        value.state.ValueToLoad(value.Index())
    }
    func SetBoxedValuesToLoad(value: ArenaVal, ty: LLVMTypeRef, raw: LLVMValueRef): Unit {
        value.state.SetBoxedValueToLoad(value.Index(), (ty, raw))
    }
    func GetBoxedValuesToLoad(value: ArenaVal): Option<(LLVMTypeRef, LLVMValueRef)> {
        value.state.BoxedValueToLoad(value.Index())
    }
    func SetOrUpdateMappedCGValue(value: ArenaVal, mapped: CGValue): Unit {
        value.state.mappedValues[value.Index()] = Some(mapped)
    }
    func GetMappedCGValue(value: ArenaVal): CGValue {
        if (let Some(mapped) <- GetMappedValue(value)) { return mapped }
        let mapped: CGValue = if (let Some(fn) <- value.AsFunction()) { GetOrInsertCGFunction(fn) }
            else if (let Some(global) <- value.AsGlobal()) { GetOrInsertGlobalVariable(global) }
            else { throw IllegalStateException("CHIR value does not dominate all uses") }
        SetOrUpdateMappedCGValue(value, mapped)
        return mapped
    }

    func GetCGTypeForExpressionResult(id: ChirTypeId, ownerExpr: ArenaExpr): ArenaCGType {
        let result = ResolveType(id)
        if (ownerExpr.Kind() == ExprKind.TUPLE && ShouldUseRefCGTypeForTupleExpressionResult(result)) {
            return GetArenaCGType(cgCtx.declarations.GetRefTy(result.GetOriginal()))
        }
        return result
    }

    func SetOrUpdateMappedBB(block: BlockId, raw: LLVMBasicBlockRef): Unit {
        arenaBody.getOrThrow().mappedBlocks[Int64(block)] = if (raw.isNull()) { None } else { Some(raw) }
    }

    func GetMappedBB(block: BlockId): Option<LLVMBasicBlockRef> { arenaBody.getOrThrow().mappedBlocks[Int64(block)] }

    func CreateOrGetMappedBB(irBuilder: IRBuilder2, functionValue: LLVMValueRef, block: BlockId): LLVMBasicBlockRef {
        if (let Some(mapped) <- GetMappedBB(block)) { return mapped }
        let body = arenaBody.getOrThrow()
        let name = body.ValueAt(body.reader.ReadBlock(block).value).GetIdentifierWithoutPrefix()
        let raw = irBuilder.CreateBasicBlockAtEnd(functionValue, PREFIX_FOR_BB_NAME + name)
        SetOrUpdateMappedBB(block, raw)
        return raw
    }

    public func MapFunctionParameters(chirFunc: ArenaFunction, cgFunc: CGFunction): Unit {
        let rawFunction = cgFunc.GetRawFunction()
        MaybeAttachExceptionPersonality(rawFunction, chirFunc)
        if (let Some(chirTy) <- chirFunc.GetType()) {
            if (let Some(funcTy) <- (chirTy.AsFuncType())) {
                if (funcTy.IsCFunc()) {
                    MapCFuncParameters(chirFunc, cgFunc, funcTy)
                    return
                }
            }
        }
        var idx: Int64 = 0
        while (idx < GetCodeGenParamCount(chirFunc)) {
            let param = GetCodeGenParameter(chirFunc, idx)
            let rawArg = cgFunc.GetArgByIndexFromCHIR(idx)
            var mappedArg = rawArg
            let signature = cgFunc.signature
            if (signature.HasDirectAggregateParam(idx)) {
                let storage = signature.GetParamType(this, idx)
                if (CanUseRegisterAggregateValue(param, this)) {
                    SetOrUpdateMappedCGValue(param, CGValue(rawArg, storage))
                } else {
                    let entry = GetCodeGenBody(chirFunc).Root().entry
                    try (builder = IRBuilder2(this)) {
                        builder.SetInsertCGFunction(cgFunc)
                        builder.SetInsertPoint(CreateOrGetMappedBB(builder, rawFunction, entry))
                        let slot = builder.CreateEntryAlloca(storage, name: "arg.addr")
                        builder.CreateStore(rawArg, slot)
                        FixedCGTypeOfFuncArg(this, param, slot)
                    }
                }
                idx++
                continue
            }
            if (idx == 0) {
                let withTIBody = HasAttributeAtIndex(cgFunc.GetRawFunction(), UInt32.Max,
                    THIS_PARAM_HAS_TI_ATTR)
                if (signature.ReceiverNeedsValueCopy() || (withTIBody && signature.HasHeaderedValueReceiver())) {
                    let entry = GetCodeGenBody(chirFunc).Root().entry
                    try (builder = IRBuilder2(this)) {
                        builder.SetInsertCGFunction(cgFunc)
                        let block = CreateOrGetMappedBB(builder, cgFunc.GetRawFunction(), entry)
                        builder.SetInsertPoint(block)
                        if (withTIBody) {
                            // Preserve the copying entry's value semantics, including
                            // escaped methods. Keep the TI so this copy is a GC root.
                            mappedArg = builder.CreateReceiverCopyFromHeader(rawArg,
                                DeRef(signature.GetParamType(this, 0).GetOriginal()))
                        } else {
                            let payload = builder.GetPayloadFromObject(rawArg)
                            let payloadType = signature.GetParamType(this, 0).GetLLVMType()
                            mappedArg = builder.CreateBitCast(payload, payloadType, name: "this.copy.payload")
                        }
                    }
                }
            }
            let paramCGType = FixedCGTypeOfFuncArg(this, param, mappedArg)
            let rawArgIdx = signature.GetRealArgIndices()[idx]
            if (chirFunc.IsConstructor() && idx == 0) {
                AddParamAttr(cgFunc.GetRawFunction(), UInt32(rawArgIdx), "noalias")
            }
            // A reference-typed struct or VArray parameter (the receiver of a `mut` function) is
            // the caller's own storage. It can also be a global or an object field that the body
            // accesses directly, so only by-value parameters may be `noalias`.
            if (!param.GetType().getOrThrow().IsRef() &&
                (paramCGType.IsStructPtrType() || paramCGType.IsVArrayPtrType())) {
                AddParamAttr(cgFunc.GetRawFunction(), UInt32(rawArgIdx), "noalias")
            }
            idx++
        }
    }

    private func MapCFuncParameters(chirFunc: ArenaFunction, cgFunc: CGFunction, chirFuncTy: ArenaTypeRef): Unit {
        if (GetCodeGenParamCount(chirFunc) == 0) {
            return
        }
        let abi = GetCABI(ArenaTypeId(chirFuncTy))
        let raw = cgFunc.GetRawFunction()
        let arg = LLVMFuncArgIt(raw, if (HasAttributeAtIndex(raw, 1u32, "sret")) { 1u32 } else { 0u32 })
        var builder: Option<IRBuilder2> = None
        for (index in 0..GetCodeGenParamCount(chirFunc)) {
            let param = GetCodeGenParameter(chirFunc, index)
            let skip = abi.GetLoweredParamCount(index) == 0
            var value = LLVMNullValue()
            if (skip || abi.NeedProcessParam(index)) {
                let localBuilder = InitCFuncParamBuilder(builder, chirFunc, cgFunc)
                builder = localBuilder
                let ty = ResolveType(param.TypeId())
                value = if (skip) { localBuilder.CreateEntryAlloca(ty) }
                    else { abi.ProcessParam(index, ty, arg, localBuilder) }
            } else { value = arg.GetValue() }
            if (!skip) { arg.Increment() }
            FixedCGTypeOfFuncArg(this, param, value)
        }
        if (let Some(localBuilder) <- builder) {
            localBuilder.close()
        }
    }

    private func InitCFuncParamBuilder(builder: Option<IRBuilder2>, chirFunc: ArenaFunction,
        cgFunc: CGFunction): IRBuilder2 {
        if (let Some(existing) <- builder) {
            return existing
        }
        let created = IRBuilder2(this)
        created.SetInsertCGFunction(cgFunc)
        let body = GetCodeGenBody(chirFunc)
        let chirEntryBB = body.Root().entry
        let name = body.ValueAt(body.reader.ReadBlock(chirEntryBB).value).GetIdentifierWithoutPrefix()
        let entryBB = created.CreateBasicBlockAtEnd(cgFunc.GetRawFunction(), "entry:" + name)
        created.SetInsertPoint(entryBB)
        SetOrUpdateMappedBB(chirEntryBB, entryBB)
        return created
    }

    public func EraseUselessInstsAndDeclarations(): Unit {
        EraseUselessInstsAndDeclarationsImpl(this)
    }

    public func EraseUselessGVAndFunctions(): Unit {
        EraseUselessGVAndFunctionsImpl(this)
    }

    public func Opt(): Unit {
        for ((_, cgFunction) in functions) {
            cgFunction.Opt()
        }
    }

    public func Verify(): Bool {
        if (let Some(moduleHandle) <- module) {
            let verifyResult = VerifyModule(moduleHandle)
            if (!verifyResult.message.isEmpty()) {
                eprintln(verifyResult.message)
            }
            return verifyResult.ok
        }
        return false
    }

    private func InitModuleFlags(moduleHandle: LLVMModuleHandle): Unit {
        AddUInt32ModuleFlag(moduleHandle.raw, "CJBC", 1u64)
        AddUInt32ModuleFlag(moduleHandle.raw, "Cangjie_OPT", 0u64)
        if (HasDirectRuntimeABI(cgCtx.GetCompileOptions())) {
            AddUInt32ModuleFlag(moduleHandle.raw, "CJ.CangjieRuntimeABI", 1u64)
        }
        if (HasLiveRuntimeABI(cgCtx.GetCompileOptions())) {
            AddUInt32ModuleFlag(moduleHandle.raw, "CJ.NativeRuntimeABI", 1u64)
        }
        let options = cgCtx.GetCompileOptions()
        let optimizedElfTarget = options.target.os == OSType.LINUX &&
            (options.target.arch == ArchType.X86_64 || options.target.arch == ArchType.AARCH64) &&
            (options.optimizationLevel == OptimizationLevel.O2 ||
                options.optimizationLevel == OptimizationLevel.O3)
        // LLVM's runtime-library lowering uses this flag to select GOT-relative
        // calls instead of a PLT stub on ELF x86_64/AArch64. Keep it restricted
        // to the optimized targets where the runtime ABI has been validated.
        if (optimizedElfTarget) {
            AddUInt32ModuleFlag(moduleHandle.raw, "RtLibUseGOT", 1u64)
        }
        // CJRuntimeLowering consumes the class lookup's !IntroType metadata
        // and inserts llvm.public.type.test + llvm.assume before the ThinLTO
        // summary is built.  Keep the marker in the module as an audit trail
        // and make the feature opt-in with the same predicate as the driver.
        if (cgCtx.GetCompileOptions().ShouldEmitWPDTypeTests()) {
            AddUInt32ModuleFlag(moduleHandle.raw, "CJ.WPD", 1u64)
        }
        if (cgCtx.GetCompileOptions().target.IsMacOS()) {
            AddStringModuleFlag(moduleHandle.raw, "Cangjie_PACKAGE_ID",
                CGModule.NormalizePackageIdentifier(cgCtx.GetCurrentPkgName()))
        }
    }

    public func InitDebugInfo(): Unit {
        if (!cgCtx.IsLineInfoEnabled() && !cgCtx.GetCGPkgContext().IsIncrementEnabled() &&
            !cgCtx.GetCompileOptions().enIncrementalCompilation) {
            // GlobalVariableGenerator calls CreateGlobalVar unconditionally. Keep its
            // no-op receiver, without constructing any native LLVM debug state.
            diBuilder = DIBuilder.disabled
            return
        }
        if (let Some(moduleHandle) <- module) {
            AddUInt32ModuleFlag(moduleHandle.raw, "Debug Info Version",
                UInt64(unsafe { LLVMDebugMetadataVersion() }))
            AddUInt32ModuleFlag(moduleHandle.raw, "Dwarf Version", DWARF_VERSION)
            let builder = DIBuilder(this)
            builder.CreateCompileUnit(moduleHandle.name)
            builder.CreateNameSpace(cgCtx.GetCurrentPkgName())
            diBuilder = builder
        }
    }

    public func GetDIBuilder(): Option<DIBuilder> { return diBuilder }

    public func FinalizeDebugInfo(): Unit {
        if (let Some(builder) <- diBuilder) {
            builder.Finalize()
            diBuilder = None
        }
    }

    private func AddStringModuleFlag(moduleRef: LLVMModuleRef, key: String, value: String): Unit {
        try (keyCString = unsafe { LibC.mallocCString(key) }.asResource(),
            valueCString = unsafe { LibC.mallocCString(value) }.asResource()) {
            let metadata = unsafe {
                LLVMMDStringInContext2(GetLLVMContext().raw, valueCString.value, UIntNative(value.size))
            }
            unsafe {
                LLVMAddModuleFlag(moduleRef, LLVM_MODULE_FLAG_WARNING, keyCString.value,
                    UIntNative(key.size), metadata)
            }
        }
    }

    private func AddUInt32ModuleFlag(moduleRef: LLVMModuleRef, key: String, value: UInt64): Unit {
        let metadata = CreateUInt32Metadata(GetLLVMContext(), value)
        try (keyCString = unsafe { LibC.mallocCString(key) }.asResource()) {
            unsafe {
                LLVMAddModuleFlag(moduleRef, LLVM_MODULE_FLAG_WARNING, keyCString.value,
                    UIntNative(key.size), metadata)
            }
        }
    }

    public func GenerateUnitTypeValue(): LLVMValueRef {
        if (!cachedUnitTypeValue.isNull()) {
            return cachedUnitTypeValue
        }
        let unitType = ArenaCGType.GetUnitType(GetLLVMContext())
        if (let Some(moduleHandle) <- module) {
            var unitValue = LLVMNullValue()
            try (unitName = unsafe { LibC.mallocCString(UNIT_VAL_STR) }.asResource()) {
                unitValue = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, unitName.value) }
                if (unitValue.isNull()) {
                    unitValue = unsafe { LLVMAddGlobal(moduleHandle.raw, unitType, unitName.value) }
                    addAttribute(unitValue, CJGLOBAL_VALUE_ATTR)
                    unsafe { LLVMSetInitializer(unitValue, LLVMGetUndef(unitType)) }
                    // Local linkage must keep default visibility, otherwise the MinGW debug verifier asserts; only
                    // the WeakODR definition is hidden (upstream CGModule.cpp, cangjie_compiler !2301).
                    if (cgCtx.GetCompileOptions().target.IsMinGW()) {
                        AddLinkageTypeMetadata(unitValue, LLVMLinkage.Private, false)
                    } else {
                        AddLinkageTypeMetadata(unitValue, LLVMLinkage.WeakODR, false)
                        unsafe { LLVMSetVisibility(unitValue, 1) } // LLVMHiddenVisibility
                    }
                }
            }
            cachedUnitTypeValue = unitValue
            return unitValue
        }
        return unsafe { LLVMConstNull(unitType) }
    }

    public func GetModuleTargetData(): LLVMTargetDataHandle {
        if (let Some(cached) <- cachedTargetData) {
            return cached
        }
        if (let Some(moduleHandle) <- module) {
            let td = LLVMTargetDataHandle.FromModule(moduleHandle)
            cachedTargetData = Some(td)
            return td
        }
        return LLVMTargetDataHandle(LLVMNullTargetData(), owned: false)
    }

    public func GetPointerSize(addressSpace!: UInt32 = 0u32): UInt32 {
        return GetModuleTargetData().GetPointerSize(addressSpace: addressSpace)
    }

    public func GetIntPtrType(addressSpace!: UInt32 = 0u32): LLVMTypeRef {
        return GetModuleTargetData().GetIntPtrType(GetLLVMContext(), addressSpace: addressSpace)
    }

    public func GetTypeSize(codeGenType: LLVMTypeRef): UInt64 {
        return GetModuleTargetData().GetTypeAllocSize(codeGenType)
    }

    public func GetTypeSizeInBits(codeGenType: LLVMTypeRef): UInt64 {
        return GetModuleTargetData().GetTypeSizeInBits(codeGenType)
    }

    public func GetTypeStoreSize(codeGenType: LLVMTypeRef): UInt64 {
        return GetModuleTargetData().GetTypeStoreSize(codeGenType)
    }

    public func GetABITypeAlignment(codeGenType: LLVMTypeRef): UInt32 {
        return GetModuleTargetData().GetABITypeAlignment(codeGenType)
    }

    public func GetCallFrameTypeAlignment(codeGenType: LLVMTypeRef): UInt32 {
        return GetModuleTargetData().GetCallFrameTypeAlignment(codeGenType)
    }

    public func GetPrefTypeAlignment(codeGenType: LLVMTypeRef): UInt32 {
        return GetModuleTargetData().GetPrefTypeAlignment(codeGenType)
    }

    public func GetPreferredAlignmentOfGlobal(globalVar: LLVMValueRef): UInt32 {
        return GetModuleTargetData().GetPreferredAlignmentOfGlobal(globalVar)
    }

    public func GetElementContainingOffset(structTy: LLVMTypeRef, offset: UInt64): UInt32 {
        return GetModuleTargetData().GetElementContainingOffset(structTy, offset)
    }

    public func GetOffsetOfElement(structTy: LLVMTypeRef, element: UInt32): UInt64 {
        return GetModuleTargetData().GetOffsetOfElement(structTy, element)
    }

    public func ClearLinkNameUsedInMeta(): Unit {
        linkNameUsedInMeta.clear()
        linkNameUsedInMetaHasNul = false
    }
    public func GetLinkNamesUsedInMeta(): HashSet<String> {
        if (linkNameUsedInMeta.isEmpty()) {
            CollectLinkNameUsedInMeta()
        }
        return linkNameUsedInMeta
    }

    // Same result as strcmp of the NUL-terminated `linkageName` against every entry
    // (an entry compares up to its first NUL byte). Every entry is valid UTF-8, since
    // LLVMGetMDStringValue builds it with String.fromUtf8. Without NUL entries, a
    // match therefore means byte equality with a valid UTF-8 name, which is one hash
    // lookup. Names that are not valid UTF-8, or NUL entries, use the strcmp scan.
    public func IsLinkNameUsedInMetaCString(linkageName: CString): Bool {
        let names = GetLinkNamesUsedInMeta()
        if (linkageName.isNull()) {
            return false
        }
        let converted: Option<String> = if (linkNameUsedInMetaHasNul) {
            None
        } else {
            CGContext.CheckedString(linkageName)
        }
        return CGContext.ContainsCString(names, linkNameUsedInMetaHasNul, linkageName, converted)
    }

    // The collected link names and whether one of them has a NUL byte, for a caller that keeps
    // the result while it adds no module metadata. GetLinkNamesUsedInMeta collects again on
    // every query while the set is empty; holding this result collects an empty set once.
    public func GetLinkNamesUsedInMetaWithNulState(): (HashSet<String>, Bool) {
        let names = GetLinkNamesUsedInMeta()
        return (names, linkNameUsedInMetaHasNul)
    }

    private func CollectLinkNameUsedInMeta(): Unit {
        let moduleHandle = GetLLVMModule() ?? return
        let metaTypes: Array<String> = [
            METADATA_PKG,
            METADATA_TYPES,
            METADATA_TYPETEMPLATES,
            METADATA_PRIMITIVE_TYPES,
            METADATA_PRIMITIVE_TYPETEMPLATES,
            METADATA_GLOBAL_VAR,
            METADATA_FUNCTIONS]
        for (metaType in metaTypes) {
            CollectLinkNameUsedInMeta(LLVMGetNamedMetadataOperandValues(moduleHandle, metaType))
        }
    }

    private func CollectLinkNameUsedInMeta(operands: ArrayList<LLVMValueRef>): Unit {
        let visited = HashSet<UIntNative>()
        let queue = ArrayList<LLVMValueRef>()
        for (operand in operands) {
            if (!operand.isNull()) {
                visited.add(operand.toUIntNative())
                queue.add(operand)
            }
        }
        var idx: Int64 = 0
        while (idx < queue.size) {
            let front = queue[idx]
            idx++
            if (let Some(metaString) <- LLVMGetMDStringValue(front)) {
                linkNameUsedInMeta.add(metaString)
                if (metaString.indexOf(0u8).isSome()) {
                    linkNameUsedInMetaHasNul = true
                }
                continue
            }
            for (operand in LLVMGetMDNodeOperands(front)) {
                if (!operand.isNull() && !visited.contains(operand.toUIntNative())) {
                    visited.add(operand.toUIntNative())
                    queue.add(operand)
                }
            }
        }
    }
    public func AddNonExternalExtensionDef(extensionDef: LLVMValueRef): Unit { nonExternalExtensionDefs.add(extensionDef) }
    public func AddExternalExtensionDef(extensionDef: LLVMValueRef): Unit { externalExtensionDefs.add(extensionDef) }
    public func GetNonExternalExtensionDefs(): ArrayList<LLVMValueRef> { return nonExternalExtensionDefs }
    public func GetExternalExtensionDefs(): ArrayList<LLVMValueRef> { return externalExtensionDefs }
    public func GetNonExternalExtensionDefsNum(): Int64 { return nonExternalExtensionDefs.size }

    private func ExtensionType(ty: ArenaTypeRef): ArenaCGTypeUse {
        ArenaCGTypeUse(GetArenaTypeLayouts().declarations, ArenaTypeId(ty))
    }

    public func RegisterExtensionDefStart(chirTy: ArenaTypeRef, startIdx: Int64): Unit {
        extensionDefStartIndices[ExtensionType(chirTy).StripRefs().RuntimeName()] = startIdx
    }

    public func GetExtensionDefStart(chirTy: ArenaTypeRef): Option<Int64> {
        return extensionDefStartIndices.get(ExtensionType(chirTy).StripRefs().RuntimeName())
    }

    public func RegisterExtensionDefInterfaces(chirTy: ArenaTypeRef, interfaces: ArrayList<MTableInterfaceInfo>): Unit {
        let copied = ArrayList<MTableInterfaceInfo>()
        for (interfaceInfo in interfaces) {
            copied.add(interfaceInfo)
        }
        let actual = ExtensionType(chirTy)
        let key = actual.StripRefs().RuntimeName()
        extensionDefInterfaces[key] = copied
        extensionMatches[key] = Array<Bool>(interfaces.size, { i =>
            if (let Some(ext) <- interfaces[i].origin) {
                // Substituting a bound can create types while the package arena is read-only.
                return ArenaApplicableExtension(actual.decls.interner, actual.id, ext)
            }
            actual.row.argLen == 0 || (interfaces[i].candidateTy.map({ ty =>
                actual.Matches(ExtensionType(ty))
            }) ?? true)
        })
    }

    public func GetExtensionDefInterfaces(chirTy: ArenaTypeRef): ArrayList<MTableInterfaceInfo> {
        let out = ArrayList<MTableInterfaceInfo>()
        if (let Some(interfaces) <- extensionDefInterfaces.get(ExtensionType(chirTy).StripRefs().RuntimeName())) {
            for (interfaceInfo in interfaces) {
                out.add(interfaceInfo)
            }
        }
        return out
    }

    public static func GetDataLayoutString(target: TripleInfo, isLTO!: Bool = false): String {
        let _ = isLTO
        if (target.IsMacOS() && (target.arch == ArchType.AARCH64 || target.arch == ArchType.ARM64)) {
            return "e-m:o-i64:64-i128:128-n32:64-S128"
        }
        if (target.IsMacOS() && target.arch == ArchType.X86_64) {
            return "e-m:o-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
        }
        if (target.arch == ArchType.ARM32) {
            return "e-m:e-p:32:32-Fi8-i64:64-v128:64:128-a:0:32-n32-S64"
        }
        if (target.IsWasm()) {
            // WebAssemblyTargetMachine.cpp computeDataLayout (wasm32, ELF-style mangling).
            return "e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-n32:64-S128-ni:1:10:20"
        }
        if (target.IsMinGW()) {
            return "e-m:w-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"
        }
        if (target.arch == ArchType.AARCH64 || target.arch == ArchType.ARM64) {
            return "e-m:e-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128"
        }
        return "e-m:e-i64:64-i128:128-f80:128-n8:16:32:64-S128"
    }

    public static func GetTargetTripleString(target: TripleInfo): String {
        if (target.os == OSType.IOS) {
            return target.GetEffectiveTripleString()
        }
        if (target.IsMacOS()) {
            if (target.arch == ArchType.AARCH64 || target.arch == ArchType.ARM64) {
                return "arm64-apple-macosx12.0.0"
            }
            return target.ArchToString() + "-apple-macosx12.0.0"
        }
        if (target.arch == ArchType.AARCH64 && target.env == EnvironmentType.OHOS) {
            return target.ArchToString() + "-unknown-linux-ohos"
        }
        if (target.env == EnvironmentType.ANDROID) {
            return target.GetEffectiveTripleString()
        }
        if (target.arch == ArchType.ARM32) {
            return "armv7a-linux-gnu"
        }
        if (target.IsWasm()) {
            return target.ToTripleString()
        }
        // Preserve LLVM's native vendor spelling only for the host target.
        if (target.Equal(TripleInfo())) {
            let defaultTriple = LLVMGetDefaultTargetTripleString()
            if (!defaultTriple.isEmpty()) { return defaultTriple }
        }
        return target.GetEffectiveTripleString()
    }

    private static func NormalizePackageIdentifier(pkgName: String): String {
        let out = ArrayList<UInt8>()
        for (byte in pkgName.toArray()) {
            if (byte == b'/') {
                out.add(b'.')
            } else {
                out.add(byte)
            }
        }
        return String.fromUtf8(out.toArray())
    }

    private func ShouldUseRefCGTypeForTupleExpressionResult(value: ArenaCGType): Bool {
        let base = value.StripRefs()
        return base.kind == TypeKind.TYPE_STRUCT || base.kind == TypeKind.TYPE_TUPLE ||
            base.IsOptionLikeNonRef() || base.IsOptionLikeStructNiche() ||
            base.IsAllAssociatedValuesAreNonRef() || base.IsZeroSizeEnum()
    }
}


func GetOrInsertFunctionDeclaration(moduleHandle: LLVMModuleHandle, name: String, ty: LLVMTypeRef): LLVMValueRef {
    var result = LLVMNullValue()
    try (symbol = unsafe { LibC.mallocCString(name) }.asResource()) {
        result = unsafe { LLVMGetNamedFunction(moduleHandle.raw, symbol.value) }
        if (result.isNull()) { result = unsafe { LLVMAddFunction(moduleHandle.raw, symbol.value, ty) } }
    }
    return result
}

func GetOrInsertLLVMGlobal(moduleHandle: LLVMModuleHandle, name: String, ty: LLVMTypeRef): LLVMValueRef {
    var result = LLVMNullValue()
    try (symbol = unsafe { LibC.mallocCString(name) }.asResource()) {
        result = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, symbol.value) }
        if (result.isNull()) { result = unsafe { LLVMAddGlobal(moduleHandle.raw, ty, symbol.value) } }
    }
    return result
}

func SetGlobalDeclAttributes(raw: LLVMValueRef, linkage: BasicLinkage, local: Bool, parallel: Bool,
    options: GlobalOptions, nonRecompile: Bool): Unit {
    if (local) { AddLinkageTypeMetadata(raw, CHIRLinkage2LLVMLinkage(linkage), parallel) }
    addAttribute(raw, CJGLOBAL_VALUE_ATTR)
    if (options.EnableAsan() || options.EnableHwAsan()) { addAttribute(raw, "address_sanitize_global") }
    if (nonRecompile) { addAttribute(raw, "nonRecompile") }
}

func LLVMTypeNameString(moduleHandle: LLVMModuleHandle, ctx: LLVMContextHandle, typeMangledName: String,
    isWeakODR: Bool, qualifiedName: String): LLVMValueRef {
    let context = ctx.raw
    let i8PtrType = unsafe { LLVMPointerType(LLVMInt8TypeInContext(context), 0u32) }
    let value = if (!qualifiedName.isEmpty()) { qualifiedName } else { typeMangledName }
    var strConstant = LLVMNullValue()
    try (valueCString = unsafe { LibC.mallocCString(value) }.asResource()) {
        strConstant = unsafe { LLVMConstStringInContext(context, valueCString.value, UInt32(value.size), 0) }
    }
    let globalName = typeMangledName + ".name"
    let klassName = GetOrInsertLLVMGlobal(moduleHandle, globalName, unsafe { LLVMTypeOf(strConstant) })
    unsafe {
        LLVMSetInitializer(klassName, strConstant)
        LLVMSetAlignment(klassName, 1u32)
        LLVMSetGlobalConstant(klassName, 1)
        LLVMSetUnnamedAddress(klassName, LLVMUnnamedAddrValue(LLVMUnnamedAddr.GlobalUnnamedAddr))
    }
    addAttribute(klassName, CJTYPE_NAME_ATTR)
    AddLinkageTypeMetadata(klassName, if (isWeakODR) { LLVMLinkage.WeakODR } else { LLVMLinkage.Private }, false)
    return unsafe { LLVMConstBitCast(klassName, i8PtrType) }
}
