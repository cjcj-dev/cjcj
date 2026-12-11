package cjcj::codegen

import std.collection.*
import cjcj::chir.FuncSlot
import cjcj::chir.Attribute
import cjcj::chir.FuncType
import cjcj::chir.Function
import cjcj::chir.GenericType
import cjcj::chir.Type
import cjcj::utils.CJC_ASSERT

private class GenericParamIndex {
    public let chirGenericTy: GenericType
    public let llvmParamIndex: Int64

    public init(chirGenericTy: GenericType, llvmParamIndex: Int64) {
        this.chirGenericTy = chirGenericTy
        this.llvmParamIndex = llvmParamIndex
    }
}

public class CGFunctionType <: CGType {
    private var hasSRet: Bool = false
    private var hasBasePtr: Bool = false
    private var llvmFunctionType: Option<LLVMTypeRef> = None
    private let realParamIndices: ArrayList<Int64> = ArrayList<Int64>()
    private let structParamNeedsBasePtr: HashMap<Int64, Int64> = HashMap<Int64, Int64>()
    private let genericParamIndicesMap: ArrayList<GenericParamIndex> = ArrayList<GenericParamIndex>()
    private var methodTypeInfoIndex: Option<Int64> = None
    private var staticMethodTypeInfoIndex: Option<Int64> = None
    private let chirFunc: Option<Function>
    private let allowBasePtr: Bool
    private let methodType: Bool
    private let staticMethodType: Bool
    private let forWrapper: Bool
    private let forWithTIWrapper: Bool
    private let constructorType: Bool
    private let headeredReceiverWrapper: Bool
    private let instantiatedParamTypes: ArrayList<Type> = ArrayList<Type>()
    public let closureParamIndices: ArrayList<LLVMMetadataRef> = ArrayList<LLVMMetadataRef>()

    public init(cgMod: CGModule, cgCtx: CGContext, chirType: FuncType, extraInfo: TypeExtraInfo,
        headeredReceiverWrapper!: Bool = false) {
        super(cgMod, cgCtx, chirType, cgTypeKind: CGTypeKind.CG_FUNCTION)
        CJC_ASSERT(chirType.IsFunc())
        CJC_ASSERT(!extraInfo.forWrapper)
        chirFunc = None
        allowBasePtr = true
        methodType = extraInfo.isMethod
        staticMethodType = extraInfo.isStaticMethod
        forWrapper = false
        forWithTIWrapper = false
        constructorType = false
        this.headeredReceiverWrapper = headeredReceiverWrapper
        for (ty in extraInfo.instantiatedParamTypes) {
            instantiatedParamTypes.add(ty)
        }
    }

    public init(cgMod: CGModule, cgCtx: CGContext, chirFunc: Function, extraInfo: TypeExtraInfo) {
        super(cgMod, cgCtx, if (let Some(overrideSrcFuncType) <- chirFunc.GetOverrideSrcFuncType()) {
            overrideSrcFuncType
        } else {
            chirFunc.GetType().getOrThrow()
        }, cgTypeKind: CGTypeKind.CG_FUNCTION)
        this.chirFunc = chirFunc
        forWithTIWrapper = extraInfo.forWithTIWrapper
        // The with-TI entry has no receiver base pointer. Other ref-struct
        // parameters keep their existing payload/base pairs in our ABI.
        allowBasePtr = extraInfo.allowBasePtr
        methodType = chirFunc.GetParentCustomTypeDef().isSome()
        staticMethodType = chirFunc.TestAttr(Attribute.STATIC)
        forWrapper = extraInfo.forWrapper
        constructorType = chirFunc.IsConstructor()
        headeredReceiverWrapper = false
        for (genericTy in chirFunc.GetGenericTypeParams()) {
            instantiatedParamTypes.add(genericTy)
        }
    }

    // A by-value dynamic receiver crosses the body ABI as a complete headered
    // copy. Reference receivers retain their existing payload/base pair.
    public func HasStructReceiver(): Bool {
        if (headeredReceiverWrapper) { return true }
        if (let Some(fn) <- chirFunc) {
            return !fn.TestAttr(Attribute.STATIC) && fn.GetWrappedRawMethod().isNone() && IsStructOrExtendMethod(fn) &&
                !(chirType as FuncType).getOrThrow().GetParamTypes().isEmpty()
        }
        return false
    }

    public func HasHeaderedValueReceiver(): Bool {
        if (headeredReceiverWrapper) { return true }
        if (!HasStructReceiver()) { return false }
        let ty = (chirType as FuncType).getOrThrow().GetParamTypes()[0]
        return !ty.IsRef() && ty.IsStruct() && CGType.GetOrCreate(cgMod, ty).GetSize().isNone()
    }

    public func IsReceiverWrapper(): Bool { return forWrapper || forWithTIWrapper || headeredReceiverWrapper }
    public func ReceiverNeedsValueCopy(): Bool { return HasHeaderedValueReceiver() && !IsReceiverWrapper() }
    public func GetReceiverWrapperType(): CGFunctionType {
        if (let Some(fn) <- chirFunc) {
            return (CGType.GetOrCreateWithNode(cgMod, fn,
                allowBasePtr: true, forWrapper: true) as CGFunctionType).getOrThrow()
        }
        return this
    }
    public func GetReceiverIndex(): Int64 { return if (HasSRet()) { 1 } else { 0 } }
    public func ReceiverHasBasePtr(): Bool {
        Complete()
        // A CHIR mut-interface adapter still receives a payload/base pair.
        // HasStructReceiver excludes it for value-copy/wrapper generation only;
        // using that predicate here loses the backend's derived-root relation.
        if (let Some(fn) <- chirFunc) {
            return !fn.TestAttr(Attribute.STATIC) && IsStructOrExtendMethod(fn) &&
                structParamNeedsBasePtr.contains(GetReceiverIndex())
        }
        return false
    }

    public func HasSRet(): Bool { Complete(); return hasSRet }
    public func HasBasePtr(): Bool { Complete(); return hasBasePtr }
    public func IsMethodType(): Bool { return methodType }
    public func IsStaticMethodType(): Bool { return staticMethodType }
    public func IsConstructorType(): Bool { return constructorType }
    public func GetRealArgIndices(): ArrayList<Int64> { Complete(); return realParamIndices }
    public func GetStructParamNeedsBasePtrIndices(): HashMap<Int64, Int64> {
        Complete()
        let out = HashMap<Int64, Int64>()
        for ((argIdx, containedIdx) in structParamNeedsBasePtr) {
            out[argIdx] = containedIdx
        }
        return out
    }
    public func GetGenericParamIndex(genericTy: Type): Option<Int64> {
        Complete()
        for (item in genericParamIndicesMap) {
            if (genericTy == item.chirGenericTy) {
                return Some(item.llvmParamIndex)
            }
        }
        return None
    }
    public func GetGenericParamIndicesMap(): ArrayList<(GenericType, Int64)> {
        Complete()
        let out = ArrayList<(GenericType, Int64)>()
        for (item in genericParamIndicesMap) {
            out.add((item.chirGenericTy, item.llvmParamIndex))
        }
        return out
    }
    public func GetMethodTypeInfoIndex(): Option<Int64> { Complete(); return methodTypeInfoIndex }
    public func GetOuterTypeInfoIndex(): Option<Int64> { Complete(); return methodTypeInfoIndex }
    public func GetStaticMethodTypeInfoIndex(): Option<Int64> { Complete(); return staticMethodTypeInfoIndex }
    public func GetThisTypeInfoIndex(): Option<Int64> { Complete(); return staticMethodTypeInfoIndex }
    public func GetParamType(idx: Int64): CGType {
        let types = GetContainedTypes()
        CJC_ASSERT(idx + 1 < types.size)
        return types[idx + 1]
    }

    func SetAggregateParamAttributes(fn: LLVMValueRef, omitReceiverBase!: Bool = false): Unit {
        let params = (chirType as FuncType).getOrThrow().GetParamTypes()
        let indices = GetRealArgIndices()
        for (i in 0..params.size) {
            let storage = CGType.GetOrCreate(cgMod, params[i])
            if (let Some(size) <- storage.GetSize()) {
                let idx = indices[i] - (if (omitReceiverBase && i > 0) { 1 } else { 0 })
                AddAggregateParamAttribute(fn, UInt32(idx), storage.GetLLVMType(), size: size)
            }
        }
    }

    func BindDeclaredSignature(sig: ArenaCGFunctionSignature, raw: LLVMTypeRef): Unit {
        llvmFunctionType = raw
        llvmType = if (sig.cFunc) { unsafe { LLVMPointerType(raw, 0) } } else { CGType.GetRefType(cgCtx.GetLLVMContext()) }
        let layout = GetOrCreateNamedStructType(cgCtx.GetLLVMContext(), "Func.Type")
        if (unsafe { LLVMIsOpaqueStruct(layout) } != 0) {
            let ptr = unsafe { LLVMPointerType(LLVMInt8TypeInContext(cgCtx.GetLLVMContext().raw), 0) }
            SetStructTypeBody(layout, ArrayList<LLVMTypeRef>([ptr]))
        }
        layoutType = layout
        CalculateSizeAndAlign()
        hasSRet = !sig.sret.isNull()
        if (!sig.cFunc) {
            for (idx in sig.realArgs) { realParamIndices.add(Int64(idx)) }
            for ((idx, contained) in sig.baseParams) { structParamNeedsBasePtr[Int64(idx)] = Int64(contained) }
            hasBasePtr = !sig.baseParams.isEmpty()
            var i = instantiatedParamTypes.size
            if (let Some(fn) <- chirFunc) {
                i = 0
                for (param in fn.GetGenericTypeParamsRef()) {
                    genericParamIndicesMap.add(GenericParamIndex(param, Int64(sig.names[i][0])))
                    i++
                }
            }
            if (methodType) { methodTypeInfoIndex = Int64(sig.names[i][0]); i++ }
            if (staticMethodType) { staticMethodTypeInfoIndex = Int64(sig.names[i][0]) }
        }
    }

    public func GetLLVMFunctionType(): LLVMTypeRef {
        Complete()
        if (let Some(raw) <- llvmFunctionType) { return raw }
        if (let Some(funcTy) <- (chirType as FuncType)) {
            if (funcTy.IsCFunc()) {
                return cgMod.GetCGCFFI().GetCFuncType(funcTy)
            }
        }
        return GetLLVMType()
    }

    private func TryBindArenaCallSignature(): Bool {
        let layouts = cgMod.GetArenaLLVMDeclarations().layouts
        let source = ArenaCGTypeUse(layouts.declarations, cgMod.ArenaTypeId(chirType))
        let id = chirFunc.flatMap({ fn => cgMod.declarationTypes.BoundFunction(fn) })
        let row = id.map({ fid => layouts.declarations.types.ReadFunction(fid) }) ?? FuncSlot()
        let wrapped = chirFunc.map({ fn => fn.GetWrappedRawMethod().isSome() }) ?? false
        let sig = ArenaCGFunctionSignature(layouts, source, decl: row, wrapped: wrapped,
            wrapperEntry: IsReceiverWrapper(), allowBasePtr: allowBasePtr, headeredReceiver: headeredReceiverWrapper)
        if (!sig.Build()) { return false }
        if (id.isNone() && !sig.cFunc) {
            for (_ in instantiatedParamTypes) { sig.AddTypeInfo("") }
            if (methodType) { sig.AddTypeInfo("outerTI") }
            if (staticMethodType) { sig.AddTypeInfo("thisTI") }
        }
        let raw = sig.LLVMType()
        BindDeclaredSignature(sig, raw)
        if (let Some(abi) <- sig.cABI && let Some(adapter) <- (cgMod.GetCGCFFI() as LinuxCJNativeCGCFFI)) {
            adapter.RememberArenaSignature((chirType as FuncType).getOrThrow(), abi, raw)
        }
        return true
    }

    protected override func GenLLVMType(): LLVMTypeRef {
        if (cgMod.useArenaDeclarations) {
            if (TryBindArenaCallSignature()) { return llvmType.getOrThrow() }
            cgMod.legacyLayoutCount++
        }
        let funcTy = (chirType as FuncType).getOrThrow()
        let int8Ty = unsafe { LLVMInt8TypeInContext(cgCtx.GetLLVMContext().raw) }
        let int8PtrTy = unsafe { LLVMPointerType(int8Ty, 0u32) }
        let funcLayout = GetOrCreateNamedStructType(cgCtx.GetLLVMContext(), "Func.Type")
        if (unsafe { LLVMCountStructElementTypes(funcLayout) } == 0u32) {
            let body = ArrayList<LLVMTypeRef>()
            body.add(int8PtrTy)
            SetStructTypeBody(funcLayout, body)
        }
        layoutType = funcLayout
        if (funcTy.IsCFunc()) {
            incompleteCFunc = true
            llvmType = unsafe {
                LLVMPointerType(LLVMStructTypeInContext(cgCtx.GetLLVMContext().raw, CPointer<LLVMTypeRef>(), 0u32, 0),
                    0u32)
            }
            let rawCFuncType = cgMod.GetCGCFFI().GetCFuncType(funcTy)
            if (!rawCFuncType.isNull()) {
                incompleteCFunc = false
                llvmFunctionType = rawCFuncType
                llvmType = unsafe { LLVMPointerType(rawCFuncType, 0u32) }
            }
            return llvmType.getOrThrow()
        }
        let retCGType = CGType.GetOrCreate(cgMod, funcTy.GetReturnType())
        let retTy = funcTy.GetReturnType()
        var retLLVMType = retCGType.GetLLVMType()
        let retLLVMTypeKind = unsafe { LLVMGetTypeKind(retLLVMType) }
        if (retLLVMTypeKind == 10 || retLLVMTypeKind == 11 || retCGType.GetSize().isNone()) {
            hasSRet = true
            retLLVMType = unsafe { LLVMVoidTypeInContext(cgCtx.GetLLVMContext().raw) }
        }
        let paramLLVMTypes = ArrayList<LLVMTypeRef>()
        var realArgIdx: Int64 = 0
        if (hasSRet) {
            let sretAddrspace = if (retCGType.GetSize().isNone() && !retTy.IsGeneric()) { 1u32 } else { 0u32 }
            paramLLVMTypes.add(unsafe { LLVMPointerType(retCGType.GetLLVMType(), sretAddrspace) })
            realArgIdx++
        }
        realParamIndices.clear()
        structParamNeedsBasePtr.clear()
        genericParamIndicesMap.clear()
        var containedCGTypeIndex: Int64 = 1
        for (paramTy in funcTy.GetParamTypes()) {
            let paramCGType = CGType.GetOrCreate(cgMod, paramTy)
            realParamIndices.add(realArgIdx)
            let derefParamTy = paramTy.StripAllRefs()
            let isReceiver = containedCGTypeIndex == 1 && HasStructReceiver()
            if (isReceiver && (HasHeaderedValueReceiver() ||
                ((forWrapper || forWithTIWrapper) && CGType.GetOrCreate(cgMod, derefParamTy).GetSize().isNone()))) {
                paramLLVMTypes.add(CGType.GetRefType(cgCtx.GetLLVMContext()))
            } else if (paramTy.IsRef() && (derefParamTy.IsStruct() || derefParamTy.IsTuple())) {
                let derefParamCGType = CGType.GetOrCreate(cgMod, derefParamTy)
                paramLLVMTypes.add(unsafe { LLVMPointerType(derefParamCGType.GetLLVMType(), 1u32) })
                if (allowBasePtr && !(isReceiver && (forWrapper || forWithTIWrapper))) {
                    paramLLVMTypes.add(CGType.GetRefType(cgCtx.GetLLVMContext()))
                    structParamNeedsBasePtr[realArgIdx] = containedCGTypeIndex
                    realArgIdx++
                    hasBasePtr = true
                }
            } else if (paramTy.IsStruct() || paramTy.IsTuple() ||
                (paramCGType.GetSize().isNone() && !paramTy.IsGeneric())) {
                let addrspace = if (IsFirstStructOrExtendThisParam(containedCGTypeIndex)) {
                    0u32
                } else if (paramCGType.GetSize().isSome()) {
                    0u32
                } else {
                    1u32
                }
                paramLLVMTypes.add(unsafe { LLVMPointerType(paramCGType.GetLLVMType(), addrspace) })
            } else if (paramCGType.IsStructType() || paramCGType.IsVArrayType()) {
                paramLLVMTypes.add(unsafe { LLVMPointerType(paramCGType.GetLLVMType(), 0u32) })
            } else {
                paramLLVMTypes.add(paramCGType.GetLLVMType())
            }
            containedCGTypeIndex++
            realArgIdx++
        }
        if (let Some(fn) <- chirFunc) {
            for (chirGenericTy in fn.GetGenericTypeParams()) {
                genericParamIndicesMap.add(GenericParamIndex(chirGenericTy, realArgIdx))
                paramLLVMTypes.add(CGType.GetOrCreateTypeInfoPtrType(cgCtx.GetLLVMContext()))
                realArgIdx++
            }
        } else {
            for (_ in instantiatedParamTypes) {
                paramLLVMTypes.add(CGType.GetOrCreateTypeInfoPtrType(cgCtx.GetLLVMContext()))
                realArgIdx++
            }
        }
        if (methodType) {
            methodTypeInfoIndex = Some(realArgIdx)
            paramLLVMTypes.add(CGType.GetOrCreateTypeInfoPtrType(cgCtx.GetLLVMContext()))
            realArgIdx++
        }
        if (staticMethodType) {
            staticMethodTypeInfoIndex = Some(realArgIdx)
            paramLLVMTypes.add(CGType.GetOrCreateTypeInfoPtrType(cgCtx.GetLLVMContext()))
            realArgIdx++
        }
        llvmFunctionType = CGType.GetCodeGenFunctionType(cgCtx.GetLLVMContext(), retLLVMType, paramLLVMTypes,
            variadic: funcTy.HasVarArg())
        if (let Some(rawFunctionType) <- llvmFunctionType) {
            if (!funcTy.IsCFunc()) {
                return CGType.GetRefType(cgCtx.GetLLVMContext())
            }
            return unsafe { LLVMPointerType(rawFunctionType, 0u32) }
        }
        return LLVMNullType()
    }

    protected override func GenContainedCGTypes(): Unit {
        let funcTy = (chirType as FuncType).getOrThrow()
        var containedCGTypeIndex: Int64 = 0
        containedCGTypes.add(GetFixedCGType(funcTy.GetReturnType(), containedCGTypeIndex))
        containedCGTypeIndex++
        for (paramTy in funcTy.GetParamTypes()) {
            containedCGTypes.add(GetFixedCGType(paramTy, containedCGTypeIndex))
            containedCGTypeIndex++
        }
        if (let Some(fn) <- chirFunc) {
            for (_ in fn.GetGenericTypeParams()) {
                containedCGTypes.add(CGTIType(cgMod))
            }
            if (fn.GetOuterDeclaredOrExtendedDef().isSome()) {
                containedCGTypes.add(CGTIType(cgMod))
            }
            if (staticMethodType) {
                containedCGTypes.add(CGTIType(cgMod))
            }
        }
    }

    protected override func CalculateSizeAndAlign(): Unit {
        let rawType = llvmType.getOrThrow()
        size = Int64(cgMod.GetTypeSize(rawType))
        align = Int64(cgMod.GetABITypeAlignment(rawType))
    }

    private func GetFixedCGType(paramTy: Type, containedCGTypeIndex: Int64): CGType {
        let paramCGType = CGType.GetOrCreate(cgMod, paramTy)
        let derefParamTy = paramTy.StripAllRefs()
        if (paramTy.IsRef() && derefParamTy.IsStruct()) {
            return CGType.GetOrCreate(cgMod, paramTy, extraInfo: TypeExtraInfo(1u32))
        } else if (paramTy.IsStruct() || paramTy.IsTuple() || (paramCGType.GetSize().isNone() && !paramTy.IsGeneric())) {
            let refType = cgCtx.GetCHIRBuilder().context.GetRefTy(paramTy)
            if (containedCGTypeIndex == 1 && HasHeaderedValueReceiver()) {
                return CGType.GetOrCreate(cgMod, refType, extraInfo: TypeExtraInfo(1u32))
            }
            if (IsFirstStructOrExtendThisParamForContained(containedCGTypeIndex)) {
                return CGType.GetOrCreate(cgMod, refType)
            }
            let addrspace = if (paramCGType.GetSize().isSome()) { 0u32 } else { 1u32 }
            return CGType.GetOrCreate(cgMod, refType, extraInfo: TypeExtraInfo(addrspace))
        } else if (paramCGType.IsStructType() || paramCGType.IsVArrayType()) {
            return CGType.GetOrCreate(cgMod, cgCtx.GetCHIRBuilder().context.GetRefTy(paramTy),
                extraInfo: TypeExtraInfo(0u32))
        } else if (paramCGType.IsStructPtrType() || IsVArrayPtrType(paramCGType)) {
            return CGType.GetOrCreate(cgMod, paramTy, extraInfo: TypeExtraInfo(1u32))
        }
        return CGType.GetOrCreate(cgMod, paramTy)
    }

    private func IsVArrayPtrType(cgType: CGType): Bool {
        if (!cgType.IsPointerType()) {
            return false
        }
        let contained = cgType.GetContainedTypes()
        return !contained.isEmpty() && contained[0].IsVArrayType()
    }

    private func IsFirstStructOrExtendThisParam(containedCGTypeIndex: Int64): Bool {
        if (forWrapper || forWithTIWrapper || containedCGTypeIndex != 1 || chirFunc.isNone()) {
            return false
        }
        let fn = chirFunc.getOrThrow()
        return !fn.TestAttr(Attribute.STATIC) && IsStructOrExtendMethod(fn)
    }

    private func IsFirstStructOrExtendThisParamForContained(containedCGTypeIndex: Int64): Bool {
        if (forWrapper || forWithTIWrapper || containedCGTypeIndex != 1 || chirFunc.isNone()) {
            return false
        }
        return IsStructOrExtendMethod(chirFunc.getOrThrow())
    }

}
