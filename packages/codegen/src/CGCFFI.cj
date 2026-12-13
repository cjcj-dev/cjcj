package cjcj::codegen

import std.collection.*
import cjcj::chir.FuncType
import cjcj::chir.StructType
import cjcj::chir.Type
import cjcj::chir.TypeKind
import cjcj::utils.CJC_ASSERT

private let LLVM_VOID_TYPE_KIND: Int32 = 0
private let LLVM_FLOAT_TYPE_KIND: Int32 = 2
private let LLVM_DOUBLE_TYPE_KIND: Int32 = 3
private let LLVM_INTEGER_TYPE_KIND: Int32 = 8
private let LLVM_STRUCT_TYPE_KIND: Int32 = 10
private let LLVM_ARRAY_TYPE_KIND: Int32 = 11
private let LLVM_POINTER_TYPE_KIND: Int32 = 12

public enum ProcessKind {
    | NO_PROCESS
    | SKIP
    | DIRECT
    | INDIRECT
    | EXPAND
}

private func ProcessKindIndex(kind: ProcessKind): Int64 {
    return match (kind) {
        case ProcessKind.NO_PROCESS => 0
        case ProcessKind.SKIP => 1
        case ProcessKind.DIRECT => 2
        case ProcessKind.INDIRECT => 3
        case ProcessKind.EXPAND => 4
    }
}

extend ProcessKind <: Equatable<ProcessKind> {
    public operator func ==(right: ProcessKind): Bool { return ProcessKindIndex(this) == ProcessKindIndex(right) }
    public operator func !=(right: ProcessKind): Bool { return !(this == right) }
}


// A C aggregate occupies zero (indirect), one or two register types.
public struct ABIArgInfo {
    private let low: LLVMTypeRef
    private let high: LLVMTypeRef

    private init(low: LLVMTypeRef, high: LLVMTypeRef) {
        this.low = low
        this.high = high
    }

    public static func GetIndirect(): ABIArgInfo { ABIArgInfo(LLVMNullType(), LLVMNullType()) }
    public static func GetDirect(ty: LLVMTypeRef): ABIArgInfo { ABIArgInfo(ty, LLVMNullType()) }
    public static func GetExpand(low: LLVMTypeRef, high: LLVMTypeRef): ABIArgInfo { ABIArgInfo(low, high) }

    public func IsDirect(): Bool { !low.isNull() && high.isNull() }
    public func IsIndirect(): Bool { low.isNull() }
    public func IsExpand(): Bool { !high.isNull() }
    public func ArgNums(): Int64 { if (IsIndirect()) { 0 } else if (IsDirect()) { 1 } else { 2 } }

    public operator func [](idx: Int64): LLVMTypeRef {
        CJC_ASSERT(idx >= 0 && idx < ArgNums())
        return if (idx == 0) { low } else { high }
    }
}

public class LLVMFuncArgIt {
    private let llvmFunc: LLVMValueRef
    public var idx: UInt32

    public init(llvmFunc: LLVMValueRef, idx: UInt32) {
        this.llvmFunc = llvmFunc
        this.idx = idx
    }

    public func GetValue(): LLVMValueRef {
        return unsafe { LLVMGetParam(llvmFunc, idx) }
    }

    public func GetType(): LLVMTypeRef {
        return unsafe { LLVMTypeOf(GetValue()) }
    }

    public func Increment(): Unit {
        idx++
    }
}

private struct CFuncInfo {
    let llvmFunctionType: LLVMTypeRef
    let abi: ArenaCGCFunctionType

    init(raw: LLVMTypeRef, abi: ArenaCGCFunctionType) {
        llvmFunctionType = raw
        this.abi = abi
    }
}

// Declaration, argument conversion and call emission share one arena signature.
// Parameter coercions can differ from the return coercion for the same struct.
public abstract class CGCFFI {
    protected let cgMod: CGModule
    protected let paramClasses = HashMap<Int64, ABIArgInfo>()
    private let cfuncMap = HashMap<Int64, CFuncInfo>()

    public init(cgMod: CGModule) {
        this.cgMod = cgMod
    }

    func ReleaseArenaSignatures(): Unit {
        cfuncMap.clear()
    }

    func RememberArenaSignature(ty: FuncType, abi: ArenaCGCFunctionType, raw: LLVMTypeRef): Unit {
        if (cfuncMap.contains(ty.objectId)) { return }
        for ((index, info) in abi.paramClasses) {
            paramClasses[ty.GetParamType(index).objectId] = info
        }
        cfuncMap[ty.objectId] = CFuncInfo(raw, abi)
    }

    private func FindCFuncInfo(ty: FuncType): Option<CFuncInfo> {
        if (let Some(info) <- cfuncMap.get(ty.objectId)) { return info }
        CJC_ASSERT(ty.IsCFunc())
        let layouts = cgMod.GetArenaLLVMDeclarations().layouts
        let source = ArenaCGTypeUse(layouts.declarations, cgMod.ArenaTypeId(ty))
        let signature = ArenaCGFunctionSignature(layouts, source)
        // An enclosing record can still be under construction. Retry after completion.
        if (!signature.Build()) { return None }
        RememberArenaSignature(ty, signature.cABI.getOrThrow(), signature.LLVMType())
        return cfuncMap[ty.objectId]
    }

    public func GetCFuncType(ty: FuncType): LLVMTypeRef {
        let info = FindCFuncInfo(ty) ?? return LLVMNullType()
        return info.llvmFunctionType
    }

    public func AddFunctionAttr(ty: FuncType, fn: LLVMValueRef): Unit {
        let info = FindCFuncInfo(ty) ?? return
        let ret = ArenaCGTypeUse(info.abi.layouts.declarations, cgMod.ArenaTypeId(ty.GetReturnType()))
        info.abi.SetAttributes(fn, ret)
    }

    public func ProcessInvocation(chirFuncTy: FuncType, args: ArrayList<CGValue>, builder: IRBuilder2): Bool {
        let info = FindCFuncInfo(chirFuncTy) ?? return false
        let kinds = info.abi.processKinds
        var argIdx = 0
        for (i in 0..kinds.size) {
            let kind = kinds[i]
            if (kind == ProcessKind.SKIP) { continue }
            if (kind != ProcessKind.NO_PROCESS) {
                let paramTy = (chirFuncTy.GetParamType(i) as StructType).getOrThrow()
                ProcessInvocationArg(paramTy, kind, argIdx, args, builder)
            }
            argIdx += if (kind == ProcessKind.EXPAND) { 2 } else { 1 }
        }
        let result = info.abi.returnClass ?? return false
        return !result.IsIndirect()
    }

    protected func ProcessInvocationArg(ty: StructType, kind: ProcessKind, argIdx: Int64,
        args: ArrayList<CGValue>, builder: IRBuilder2): Unit

    public func ProcessRetValue(retType: LLVMTypeRef, sourceType: LLVMTypeRef, value: LLVMValueRef,
        builder: IRBuilder2): LLVMValueRef

    public open func ProcessCallRet(chirRetTy: Type, ret: LLVMValueRef, sret: LLVMValueRef,
        builder: IRBuilder2): LLVMValueRef {
        let retType = unsafe { LLVMTypeOf(ret) }
        let place = builder.CreateEntryAlloca(retType, name: "cffi")
        builder.CreateStore(ret, place)
        let cgMod = builder.GetCGModule()
        let actualSize = GetTypeSize(cgMod, chirRetTy)
        builder.CreateMemCpy(sret, UInt32(GetTypeAlignment(cgMod, chirRetTy)), place,
            UInt32(GetTypeAlignment(cgMod, retType)), SizeValue(builder, min(actualSize, GetTypeSize(cgMod, retType))))
        return sret
    }

    public func NeedProcessParam(chirFuncTy: FuncType, idx: Int64): Bool {
        let found = match (FindCFuncInfo(chirFuncTy)) {
            case Some(foundInfo) => foundInfo
            case None => return false
        }
        CJC_ASSERT(idx >= 0 && idx < chirFuncTy.GetNumOfParams())
        let paramTy = chirFuncTy.GetParamType(idx)
        if (paramTy.IsVArray()) {
            return true
        }
        let kinds = found.abi.processKinds
        return idx < kinds.size && (kinds[idx] == ProcessKind.DIRECT || kinds[idx] == ProcessKind.EXPAND)
    }

    public func IsIndirectParam(chirFuncTy: FuncType, idx: Int64): Bool {
        return FindCFuncInfo(chirFuncTy).getOrThrow().abi.processKinds[idx] == ProcessKind.INDIRECT
    }

    public func GetLoweredParamCount(chirFuncTy: FuncType, idx: Int64): Int64 {
        let info = FindCFuncInfo(chirFuncTy).getOrThrow()
        return match (info.abi.processKinds[idx]) {
            case ProcessKind.SKIP => 0
            case ProcessKind.EXPAND => 2
            case _ => 1
        }
    }

    public open func ProcessParam(chirParamTy: Type, arg: LLVMFuncArgIt, place: LLVMValueRef,
        builder: IRBuilder2): Unit {
        if (!chirParamTy.IsStruct()) {
            return
        }
        let argInfo = match (paramClasses.get(chirParamTy.objectId)) {
            case Some(found) => found
            case None => return
        }
        if (argInfo.IsDirect()) {
            let argType = arg.GetType()
            let alloca = builder.CreateEntryAlloca(argType)
            builder.CreateStore(arg.GetValue(), alloca)
            builder.CreateMemCpy(place, UInt32(GetTypeAlignment(cgMod, chirParamTy)), alloca,
                UInt32(GetTypeAlignment(cgMod, argType)), SizeValue(builder, GetTypeSize(cgMod, chirParamTy)))
        }
        CJC_ASSERT(!argInfo.IsExpand())
    }
}

public class LinuxAmd64CJNativeCGCFFI <: CGCFFI {
    public init(cgMod: CGModule) {
        super(cgMod)
    }

    public override func ProcessParam(chirParamTy: Type, arg: LLVMFuncArgIt, place: LLVMValueRef,
        builder: IRBuilder2): Unit {
        if (!chirParamTy.IsStruct()) {
            return
        }
        let info = match (paramClasses.get(chirParamTy.objectId)) {
            case Some(found) => found
            case None => return
        }
        if (info.IsDirect()) {
            let castPlace = builder.CreateBitCast(place, unsafe { LLVMPointerType(arg.GetType(), 0u32) })
            builder.CreateStore(arg.GetValue(), castPlace)
        } else if (info.IsExpand()) {
            let arg1 = arg.GetValue()
            arg.Increment()
            let arg2 = arg.GetValue()
            let destTy = LiteralStruct(cgMod.GetLLVMContext(), [info[0], info[1]])
            let alloca = builder.CreateEntryAlloca(destTy)
            let part0 = builder.CreateStructGEP(destTy, alloca, 0u32)
            builder.CreateStore(arg1, part0)
            let part1 = builder.CreateStructGEP(destTy, alloca, 1u32)
            builder.CreateStore(arg2, part1)
            builder.CreateMemCpy(place, UInt32(GetTypeAlignment(cgMod, chirParamTy)), alloca,
                UInt32(GetTypeAlignment(cgMod, destTy)), SizeValue(builder, min(GetTypeSize(cgMod, chirParamTy), GetTypeSize(cgMod, destTy))))
        }
    }

    public override func ProcessRetValue(retType: LLVMTypeRef, sourceType: LLVMTypeRef, value: LLVMValueRef,
        builder: IRBuilder2): LLVMValueRef {
        CJC_ASSERT(!isVoidTy(retType))
        if (isStructTy(retType) && unsafe { LLVMIsLiteralStruct(retType) } != 0) {
            let tmpVal = builder.CreateBitCast(value, unsafe { LLVMPointerType(retType, 0u32) })
            return builder.CreateLoad(retType, tmpVal, EMPTY_CSTRING)
        }
        var castRes = value
        if (!isStructTy(retType) && isStructTy(sourceType)) {
            castRes = builder.CreateBitCast(value, unsafe { LLVMPointerType(retType, 0u32) })
        }
        return builder.CreateLoad(retType, castRes, EMPTY_CSTRING)
    }

    protected override func ProcessInvocationArg(chirParamTy: StructType, kind: ProcessKind, argIdx: Int64,
        args: ArrayList<CGValue>, builder: IRBuilder2): Unit {
        if (kind == ProcessKind.INDIRECT) {
            return
        }
        let info = paramClasses[chirParamTy.objectId]
        if (kind == ProcessKind.DIRECT) {
            CJC_ASSERT(info.IsDirect())
            let rawArg = args[argIdx].GetRawValue()
            let argRawType = unsafe { LLVMTypeOf(rawArg) }
            let addrSpace = unsafe { LLVMGetPointerAddressSpace(argRawType) }
            let cast = builder.CreateBitCast(rawArg, unsafe { LLVMPointerType(info[0], addrSpace) })
            args[argIdx] = cgMod.CreateGhostCFuncArgValue(builder.CreateLoad(info[0], cast),
                GetCGType(cgMod, info[0]))
            return
        }
        CJC_ASSERT(info.IsExpand())
        let tmpTy = LiteralStruct(cgMod.GetLLVMContext(), [info[0], info[1]])
        let alloca = builder.CreateEntryAlloca(tmpTy, name: "arg.copy")
        builder.CreateMemCpy(alloca, UInt32(GetTypeAlignment(cgMod, tmpTy)), args[argIdx].GetRawValue(),
            UInt32(GetTypeAlignment(cgMod, chirParamTy)),
            SizeValue(builder, min(GetTypeSize(cgMod, chirParamTy), GetTypeSize(cgMod, tmpTy))))
        let argPtr1 = builder.CreateStructGEP(tmpTy, alloca, 0u32)
        let argPtr2 = builder.CreateStructGEP(tmpTy, alloca, 1u32)
        InsertCGValue(args, argIdx, cgMod.CreateGhostCFuncArgValue(builder.CreateLoad(info[0], argPtr1),
            GetCGType(cgMod, info[0])))
        args[argIdx + 1] = cgMod.CreateGhostCFuncArgValue(builder.CreateLoad(info[1], argPtr2),
            GetCGType(cgMod, info[1]))
    }
}

public class LinuxAarch64CJNativeCGCFFI <: CGCFFI {
    public init(cgMod: CGModule) {
        super(cgMod)
    }

    public override func ProcessRetValue(retType: LLVMTypeRef, sourceType: LLVMTypeRef, value: LLVMValueRef,
        builder: IRBuilder2): LLVMValueRef {
        CJC_ASSERT(!isVoidTy(retType))
        return LoadAarch64Coercion(retType, value, GetTypeSize(cgMod, sourceType), builder)
    }

    private func LoadAarch64Coercion(coercionType: LLVMTypeRef, source: LLVMValueRef,
        sourceSize: UInt64, builder: IRBuilder2): LLVMValueRef {
        // AAPCS64 rounds the register container, not the source allocation.
        // Preserve the in-memory byte order (including on big-endian targets)
        // and never load the extra register bytes from the source object.
        let coercionSize = GetTypeSize(cgMod, coercionType)
        var address = source
        if (sourceSize < coercionSize) {
            address = builder.CreateEntryAlloca(coercionType, name: "cffi.coerce")
            builder.CreateStore(unsafe { LLVMConstNull(coercionType) }, address)
            builder.CreateMemCpy(address, UInt32(GetTypeAlignment(cgMod, coercionType)), source,
                builder.GetAddressAlignment(source), SizeValue(builder, sourceSize))
        } else {
            let addressSpace = unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(source)) }
            address = builder.CreateBitCast(source, unsafe { LLVMPointerType(coercionType, addressSpace) })
        }
        return builder.CreateLoad(coercionType, address, EMPTY_CSTRING)
    }

    protected override func ProcessInvocationArg(chirParamTy: StructType, kind: ProcessKind, argIdx: Int64,
        args: ArrayList<CGValue>, builder: IRBuilder2): Unit {
        if (kind == ProcessKind.INDIRECT) {
            return
        }
        if (kind != ProcessKind.DIRECT) {
            CJC_ASSERT(false)
            return
        }
        let info = paramClasses[chirParamTy.objectId]
        CJC_ASSERT(info.IsDirect())
        CJC_ASSERT(argIdx < args.size)
        let arg = args[argIdx]
        let actualSize = GetTypeSize(cgMod, chirParamTy)
        CJC_ASSERT(isIntegerTy(info[0]) || isArrayTy(info[0]))
        let coerced = LoadAarch64Coercion(info[0], arg.GetRawValue(), actualSize, builder)
        args[argIdx] = cgMod.CreateGhostCFuncArgValue(coerced, GetCGType(cgMod, info[0]))
    }
}

public class WindowsAmd64CJNativeCGCFFI <: CGCFFI {
    public init(cgMod: CGModule) {
        super(cgMod)
    }

    public override func ProcessRetValue(retType: LLVMTypeRef, sourceType: LLVMTypeRef, value: LLVMValueRef,
        builder: IRBuilder2): LLVMValueRef {
        CJC_ASSERT(!isVoidTy(retType))
        var castRes = value
        if (!isStructTy(retType) && isStructTy(sourceType)) {
            castRes = builder.CreateBitCast(value, unsafe { LLVMPointerType(retType, 0u32) })
        }
        return builder.CreateLoad(retType, castRes)
    }

    protected override func ProcessInvocationArg(chirParamTy: StructType, kind: ProcessKind, argIdx: Int64,
        args: ArrayList<CGValue>, builder: IRBuilder2): Unit {
        let info = paramClasses[chirParamTy.objectId]
        if (kind == ProcessKind.DIRECT) {
            CJC_ASSERT(info.IsDirect())
            let rawArg = args[argIdx].GetRawValue()
            let addrSpace = unsafe { LLVMGetPointerAddressSpace(unsafe { LLVMTypeOf(rawArg) }) }
            let arg = builder.CreateBitCast(rawArg, unsafe { LLVMPointerType(info[0], addrSpace) })
            args[argIdx] = cgMod.CreateGhostCFuncArgValue(builder.CreateLoad(info[0], arg),
                GetCGType(cgMod, info[0]))
        } else if (kind == ProcessKind.INDIRECT) {
            CJC_ASSERT(info.IsIndirect())
            let arg = args[argIdx]
            let argCGType = arg.GetCGType().getOrThrow()
            let copy = builder.CreateEntryAlloca(argCGType.GetPointeeCGType().getOrThrow(), name: "arg.copy")
            let align = UInt32(GetTypeAlignment(cgMod, arg.GetLLVMType()))
            builder.CreateMemCpy(copy, align, arg.GetRawValue(), align, SizeValue(builder, GetTypeSize(cgMod, chirParamTy)))
            args[argIdx] = cgMod.CreateGhostCFuncArgValue(copy, argCGType)
        } else {
            CJC_ASSERT(false)
        }
    }
}

public class Wasm32CJNativeCGCFFI <: CGCFFI {
    public init(cgMod: CGModule) {
        super(cgMod)
    }

    public override func ProcessParam(_: Type, arg: LLVMFuncArgIt, place: LLVMValueRef, builder: IRBuilder2): Unit {
        builder.CreateStore(arg.GetValue(), ScalarAddress(place, arg.GetType(), builder))
    }

    protected override func ProcessInvocationArg(chirParamTy: StructType, kind: ProcessKind, argIdx: Int64,
        args: ArrayList<CGValue>, builder: IRBuilder2): Unit {
        if (kind == ProcessKind.DIRECT) {
            let scalar = paramClasses[chirParamTy.objectId][0]
            let value = builder.CreateLoad(scalar, ScalarAddress(args[argIdx].GetRawValue(), scalar, builder))
            // Keep the aggregate's CHIR type so call emission applies scalar
            // extension only to parameters declared as scalars.
            args[argIdx] = cgMod.CreateGhostCFuncArgValue(value, CGType.GetOrCreate(cgMod, chirParamTy))
        }
    }

    public override func ProcessRetValue(retType: LLVMTypeRef, _: LLVMTypeRef, value: LLVMValueRef,
        builder: IRBuilder2): LLVMValueRef {
        return builder.CreateLoad(retType, ScalarAddress(value, retType, builder))
    }

    public override func ProcessCallRet(_: Type, ret: LLVMValueRef, sret: LLVMValueRef,
        builder: IRBuilder2): LLVMValueRef {
        builder.CreateStore(ret, ScalarAddress(sret, unsafe { LLVMTypeOf(ret) }, builder))
        return sret
    }

    private func ScalarAddress(address: LLVMValueRef, scalar: LLVMTypeRef, builder: IRBuilder2): LLVMValueRef {
        let space = unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(address)) }
        return builder.CreateBitCast(address, unsafe { LLVMPointerType(scalar, space) })
    }
}

private func GetCGType(cgMod: CGModule, llvmTy: LLVMTypeRef): CGType {
    let chirContext = cgMod.GetCGContext().GetCHIRBuilder().context
    if (isIntegerTy(llvmTy, 1u32)) {
        return CGType.GetOrCreate(cgMod, chirContext.GetBoolTy())
    }
    if (isIntegerTy(llvmTy, 8u32)) {
        return CGType.GetOrCreate(cgMod, chirContext.GetInt8Ty())
    }
    if (isIntegerTy(llvmTy, 16u32)) {
        return CGType.GetOrCreate(cgMod, chirContext.GetInt16Ty())
    }
    if (isIntegerTy(llvmTy, 32u32)) {
        return CGType.GetOrCreate(cgMod, chirContext.GetInt32Ty())
    }
    if (isIntegerTy(llvmTy, 64u32)) {
        return CGType.GetOrCreate(cgMod, chirContext.GetInt64Ty())
    }
    if (isFloatTy(llvmTy)) {
        return CGType.GetOrCreate(cgMod, chirContext.GetFloat32Ty())
    }
    if (isDoubleTy(llvmTy)) {
        return CGType.GetOrCreate(cgMod, chirContext.GetFloat64Ty())
    }
    return CGType.GetOrCreate(cgMod, chirContext.GetInt8Ty())
}

private func SizeValue(builder: IRBuilder2, size: UInt64): LLVMValueRef {
    return unsafe { LLVMConstInt(LLVMInt64TypeInContext(builder.GetLLVMContext().raw), size, 0) }
}

private func InsertCGValue(args: ArrayList<CGValue>, idx: Int64, value: CGValue): Unit {
    CJC_ASSERT(idx >= 0 && idx <= args.size)
    if (idx == args.size) {
        args.add(value)
        return
    }
    args.add(args[args.size - 1])
    var moveIdx = args.size - 1
    while (moveIdx > idx) {
        args[moveIdx] = args[moveIdx - 1]
        moveIdx--
    }
    args[idx] = value
}

private func isVoidTy(llvmType: LLVMTypeRef): Bool {
    return !llvmType.isNull() && unsafe { LLVMGetTypeKind(llvmType) } == LLVM_VOID_TYPE_KIND
}

private func isIntegerTy(llvmType: LLVMTypeRef): Bool {
    return !llvmType.isNull() && unsafe { LLVMGetTypeKind(llvmType) } == LLVM_INTEGER_TYPE_KIND
}

private func isIntegerTy(llvmType: LLVMTypeRef, bits: UInt32): Bool {
    return isIntegerTy(llvmType) && unsafe { LLVMGetIntTypeWidth(llvmType) } == bits
}

private func isPointerTy(llvmType: LLVMTypeRef): Bool {
    return !llvmType.isNull() && unsafe { LLVMGetTypeKind(llvmType) } == LLVM_POINTER_TYPE_KIND
}

private func isIntOrPtrTy(llvmType: LLVMTypeRef): Bool {
    return isIntegerTy(llvmType) || isPointerTy(llvmType)
}

private func isStructTy(llvmType: LLVMTypeRef): Bool {
    return !llvmType.isNull() && unsafe { LLVMGetTypeKind(llvmType) } == LLVM_STRUCT_TYPE_KIND
}

private func isArrayTy(llvmType: LLVMTypeRef): Bool {
    return !llvmType.isNull() && unsafe { LLVMGetTypeKind(llvmType) } == LLVM_ARRAY_TYPE_KIND
}

private func isFloatTy(llvmType: LLVMTypeRef): Bool {
    return !llvmType.isNull() && unsafe { LLVMGetTypeKind(llvmType) } == LLVM_FLOAT_TYPE_KIND
}

private func isDoubleTy(llvmType: LLVMTypeRef): Bool {
    return !llvmType.isNull() && unsafe { LLVMGetTypeKind(llvmType) } == LLVM_DOUBLE_TYPE_KIND
}

func GetStructElements(llvmType: LLVMTypeRef): ArrayList<LLVMTypeRef> {
    let out = ArrayList<LLVMTypeRef>()
    let count = unsafe { LLVMCountStructElementTypes(llvmType) }
    if (count == 0u32) {
        return out
    }
    try (elements = LibC.malloc<LLVMTypeRef>(count: Int64(count)).asResource()) {
        unsafe { LLVMGetStructElementTypes(llvmType, elements.value) }
        var idx: UInt32 = 0u32
        while (idx < count) {
            out.add(unsafe { (elements.value + Int64(idx)).read() })
            idx++
        }
    }
    return out
}

func SameLLVMType(left: LLVMTypeRef, right: LLVMTypeRef): Bool {
    if (left.isNull() || right.isNull()) {
        return left.isNull() && right.isNull()
    }
    if (unsafe { LLVMGetTypeKind(left) } != unsafe { LLVMGetTypeKind(right) }) {
        return false
    }
    if (isIntegerTy(left)) {
        return unsafe { LLVMGetIntTypeWidth(left) } == unsafe { LLVMGetIntTypeWidth(right) }
    }
    if (isPointerTy(left)) {
        if (unsafe { LLVMGetPointerAddressSpace(left) != LLVMGetPointerAddressSpace(right) }) { return false }
        if (unsafe { LLVMPointerTypeIsOpaque(left) != 0 || LLVMPointerTypeIsOpaque(right) != 0 }) {
            return unsafe { LLVMPointerTypeIsOpaque(left) == LLVMPointerTypeIsOpaque(right) }
        }
        return SameLLVMType(unsafe { LLVMGetElementType(left) }, unsafe { LLVMGetElementType(right) })
    }
    if (isArrayTy(left)) {
        return unsafe { LLVMGetArrayLength(left) } == unsafe { LLVMGetArrayLength(right) } &&
            SameLLVMType(unsafe { LLVMGetElementType(left) }, unsafe { LLVMGetElementType(right) })
    }
    return left.toUIntNative() == right.toUIntNative()
}

public func AddAlignAttributeAtIndex(value: LLVMValueRef, idx: UInt32, align: UInt64): Unit {
    if (value.isNull()) {
        return
    }
    var alignKind: UInt32 = 0u32
    try (attrCString = unsafe { LibC.mallocCString("align") }.asResource()) {
        alignKind = unsafe { LLVMGetEnumAttributeKindForName(attrCString.value, UIntNative(5)) }
    }
    if (alignKind == 0u32) {
        return
    }
    let attrContext = unsafe { LLVMGetTypeContext(LLVMTypeOf(value)) }
    if (attrContext.isNull()) {
        return
    }
    let attr = unsafe { LLVMCreateEnumAttribute(attrContext, alignKind, align) }
    if (!unsafe { LLVMIsAFunction(value) }.isNull()) {
        unsafe { LLVMAddAttributeAtIndex(value, idx, attr) }
    } else {
        unsafe { LLVMAddCallSiteAttribute(value, idx, attr) }
    }
}

func AddWasmScalarExtension(fn: LLVMValueRef, index: UInt32, kind: TypeKind): Unit {
    match (kind) {
        case TypeKind.TYPE_INT8 | TypeKind.TYPE_INT16 => AddAttributeAtIndex(fn, index, "signext")
        case TypeKind.TYPE_BOOLEAN | TypeKind.TYPE_UINT8 | TypeKind.TYPE_UINT16 =>
            AddAttributeAtIndex(fn, index, "zeroext")
        case _ => ()
    }
}

func ClassifyWasmAggregate(data: LLVMTargetDataHandle, raw: LLVMTypeRef, size: UInt64, alignment: UInt64): ABIArgInfo {
    let scalar = FindWasmSingletonScalar(data, raw)
    if (!scalar.isNull() && size == data.GetTypeAllocSize(scalar) && alignment <= UInt64(data.GetABITypeAlignment(scalar))) {
        return ABIArgInfo.GetDirect(scalar)
    }
    return ABIArgInfo.GetIndirect()
}

private func FindWasmSingletonScalar(data: LLVMTargetDataHandle, ty: LLVMTypeRef): LLVMTypeRef {
    if (isStructTy(ty)) {
        var scalar = LLVMNullType()
        for (field in GetStructElements(ty)) {
            if (data.GetTypeAllocSize(field) == 0u64) {
                continue
            }
            if (!scalar.isNull()) {
                return LLVMNullType()
            }
            scalar = FindWasmSingletonScalar(data, field)
            if (scalar.isNull()) {
                return scalar
            }
        }
        return scalar
    }
    if (isArrayTy(ty) && unsafe { LLVMGetArrayLength(ty) } == 1u32) {
        return FindWasmSingletonScalar(data, unsafe { LLVMGetElementType(ty) })
    }
    return if (isIntOrPtrTy(ty) || isFloatTy(ty) || isDoubleTy(ty)) { ty } else { LLVMNullType() }
}
