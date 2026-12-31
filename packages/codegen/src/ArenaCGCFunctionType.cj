package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::utils.CJC_ASSERT
import cjcj::option.{ArchType, OSType, TripleInfo}

private let LLVM_FLOAT_TYPE_KIND: Int32 = 2
private let LLVM_DOUBLE_TYPE_KIND: Int32 = 3
private let LLVM_INTEGER_TYPE_KIND: Int32 = 8
private let LLVM_STRUCT_TYPE_KIND: Int32 = 10
private let LLVM_ARRAY_TYPE_KIND: Int32 = 11
private let LLVM_POINTER_TYPE_KIND: Int32 = 12

func SupportsSmallAggregateRegisterABI(target: TripleInfo): Bool {
    match (target.arch) {
        case ArchType.X86_64 => target.os == OSType.LINUX || target.os == OSType.DARWIN
        case ArchType.AARCH64 | ArchType.ARM64 =>
            target.os == OSType.LINUX || target.os == OSType.DARWIN || target.os == OSType.IOS
        case _ => false
    }
}

func IsSmallRegisterAggregate(ty: ArenaCGTypeUse, layout: ArenaCGTypeLayout): Bool {
    let size = layout.knownSize ?? return false
    let raw = layout.valueType
    if (size <= 0 || size > 16 || !isStructTy(raw) || unsafe { LLVMIsPackedStruct(raw) } != 0) { return false }
    match (ty.kind) {
        case TypeKind.TYPE_STRUCT =>
            let def = ty.decls.types.ReadDefinition(ty.row.defId)
            if (def.isCStruct || def.hasAlignment || ty.IsDynamic() || !ty.Fields().all(IsRegisterScalar)) {
                return false
            }
        case TypeKind.TYPE_TUPLE =>
            for (i in 0..ty.row.argLen) {
                if (!IsRegisterScalar(ty.Arg(i))) { return false }
            }
        case TypeKind.TYPE_ENUM =>
            if (layout.enumKind != CGEnumTypeKind.EXHAUSTIVE_ASSOCIATED_OPTION_LIKE_NONREF ||
                !(layout.associated.map(IsRegisterScalar) ?? false)) { return false }
        case _ => return false
    }
    // The return lowering sees each LLVM leaf separately. A small storage size
    // alone cannot bound the number of registers, and pointers might be GC roots.
    let fields = GetStructElements(raw)
    return !fields.isEmpty() && fields.size <= 2 && fields.all({ field =>
        let kind = unsafe { LLVMGetTypeKind(field) }
        kind == LLVM_FLOAT_TYPE_KIND || kind == LLVM_DOUBLE_TYPE_KIND ||
            (kind == LLVM_INTEGER_TYPE_KIND && unsafe { LLVMGetIntTypeWidth(field) } <= 64u32)
    })
}

private func IsRegisterScalar(ty: ArenaCGTypeUse): Bool {
    // Some address-only CHIR types use an i8 placeholder in LLVM layouts.
    return ty.row.kind >= UInt8(TypeKindIndex(TypeKind.TYPE_INT8)) &&
        ty.row.kind <= UInt8(TypeKindIndex(TypeKind.TYPE_BOOLEAN))
}

// Use the same target decision for signature classification and argument conversion.
struct CTargetABI {
    let sysV: Bool
    let windows: Bool
    let wasm: Bool
    let arm32: Bool
    let aarch64: Bool
    let apple: Bool

    init(target: TripleInfo) {
        wasm = target.IsWasm()
        windows = target.arch == ArchType.X86_64 && target.os == OSType.WINDOWS
        arm32 = target.IsArm32()
        let arm64 = target.arch == ArchType.AARCH64 || target.arch == ArchType.ARM64
        apple = arm64 && (target.os == OSType.DARWIN || target.os == OSType.IOS)
        aarch64 = arm64 && !apple
        sysV = !windows && !wasm && !arm32 && !apple && !aarch64
    }

    // Single source of truth for C ABI narrow scalar extension attributes across
    // declarations, direct C calls, and indirect C call wrappers. Keeps singleton
    // structs/records separate by classifying strictly on scalar TypeKind.
    internal func NarrowScalarExtAttr(kind: TypeKind): Option<String> {
        if (apple || wasm || sysV) {
            return match (kind) {
                case TypeKind.TYPE_INT8 | TypeKind.TYPE_INT16 => Some("signext")
                case TypeKind.TYPE_BOOLEAN | TypeKind.TYPE_UINT8 | TypeKind.TYPE_UINT16 => Some("zeroext")
                case _ => None
            }
        }
        if (windows) {
            return match (kind) {
                case TypeKind.TYPE_BOOLEAN => Some("zeroext")
                case _ => None
            }
        }
        return None
    }

    internal func NeedsIntegerParamNoUndef(kind: TypeKind): Bool {
        if (!apple) { return false }
        let idx = UInt8(TypeKindIndex(kind))
        return (idx > 0 && idx <= UInt8(TypeKindIndex(TypeKind.TYPE_UINT_NATIVE))) || kind == TypeKind.TYPE_BOOLEAN
    }
}

private enum ProcessKind {
    | NO_PROCESS
    | SKIP
    | VARRAY
    | DIRECT(LLVMTypeRef, Int64)
    | INDIRECT(Int64)
    | EXPAND(ABIArgInfo, Int64)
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

// The C ABI classifies source fields against their actual LLVM offsets.
// Explicit alignment wrappers and tail padding occupy storage but consume no
// registers of their own.
class ArenaCGCFunctionType {
    let layouts: ArenaCGTypeLayouts
    let target: CTargetABI
    let ctx: LLVMContextHandle
    // Each source position owns its coercion, including register exhaustion.
    private let processKinds = ArrayList<ProcessKind>()
    private var directResultSize: Option<Int64> = None
    private let byVal = ArrayList<(UInt32, LLVMTypeRef, UInt64)>()
    private let alignStacks = ArrayList<(UInt32, UInt64)>()
    private let integers = ArrayList<(UInt32, ArenaCGTypeUse)>()
    private var integerRegs = 6
    private var floatRegs = 8
    private var indirectResult: Option<ArenaCGTypeLayout> = None

    init(layouts: ArenaCGTypeLayouts) {
        this.layouts = layouts
        ctx = layouts.ctx
        target = layouts.cABI
    }

    func ReturnType(ty: ArenaCGTypeUse, layout: ArenaCGTypeLayout, params: ArrayList<LLVMTypeRef>): LLVMTypeRef {
        let voidTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }
        if (ty.kind == TypeKind.TYPE_UNIT || ty.kind == TypeKind.TYPE_NOTHING) { return voidTy }
        if (ty.kind != TypeKind.TYPE_STRUCT) { return layout.valueType }
        if (layout.size == 0 && !target.windows) { return voidTy }
        let info = Classify(ty, layout, false)
        if (info.IsIndirect()) {
            params.add(unsafe { LLVMPointerType(layout.valueType, 0) })
            indirectResult = Some(layout)
            integerRegs--
            return voidTy
        }
        directResultSize = layout.size
        if (info.IsDirect()) { return info[0] }
        return LiteralStruct(ctx, [info[0], info[1]])
    }

    func AddParam(ty: ArenaCGTypeUse, layout: ArenaCGTypeLayout, args: ArrayList<LLVMTypeRef>): Unit {
        if (ty.kind == TypeKind.TYPE_UNIT || ty.kind == TypeKind.TYPE_NOTHING || (layout.size == 0 && !target.windows)) {
            processKinds.add(ProcessKind.SKIP)
            return
        }
        let index = UInt32(args.size)
        if (ty.kind != TypeKind.TYPE_STRUCT) {
            let raw = if (ty.kind == TypeKind.TYPE_VARRAY) { unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx.raw), 0) } }
                else { layout.valueType }
            processKinds.add(if (ty.kind == TypeKind.TYPE_VARRAY) { ProcessKind.VARRAY } else { ProcessKind.NO_PROCESS })
            args.add(raw)
            let kind = unsafe { LLVMGetTypeKind(raw) }
            if (kind == 8 || kind == 12) {
                let gprs = if (kind == 8 && unsafe { LLVMGetIntTypeWidth(raw) } > 64u32) { 2 } else { 1 }
                integerRegs = max(0, integerRegs - gprs)
                if (kind == 8) { integers.add((index, ty)) }
            } else { floatRegs = max(0, floatRegs - 1) }
            return
        }
        let info = Classify(ty, layout, true)
        var gpr = 0
        var sse = 0
        for (i in 0..info.ArgNums()) {
            let kind = unsafe { LLVMGetTypeKind(info[i]) }
            if (kind == 8 || kind == 12) {
                gpr += if (kind == 8 && unsafe { LLVMGetIntTypeWidth(info[i]) } > 64u32) { 2 } else { 1 }
            } else { sse++ }
        }
        if (info.IsIndirect() || (target.sysV && (gpr > integerRegs || sse > floatRegs))) {
            processKinds.add(ProcessKind.INDIRECT(layout.size))
            args.add(unsafe { LLVMPointerType(layout.valueType, 0) })
            if (target.sysV || target.wasm) { byVal.add((index, layout.valueType, UInt64(layout.alignment))) }
            return
        }
        if (target.sysV) {
            integerRegs -= gpr
            floatRegs -= sse
        }
        if (target.aarch64 && !target.apple && info.IsDirect() && layout.alignment > 8 &&
            Homogeneous(layout.valueType).isSome()) {
            alignStacks.add((index, 8u64))
        }
        processKinds.add(if (info.IsDirect()) { ProcessKind.DIRECT(info[0], layout.size) }
            else { ProcessKind.EXPAND(info, layout.size) })
        for (i in 0..info.ArgNums()) { args.add(info[i]) }
    }

    func HasIndirectResult(): Bool { indirectResult.isSome() }

    func GetLoweredParamCount(index: Int64): Int64 {
        match (processKinds[index]) {
            case ProcessKind.SKIP => 0
            case ProcessKind.EXPAND(_, _) => 2
            case _ => 1
        }
    }

    func IsIndirectParam(index: Int64): Bool {
        match (processKinds[index]) {
            case ProcessKind.INDIRECT(_) => true
            case _ => false
        }
    }

    func NeedProcessParam(index: Int64): Bool {
        match (processKinds[index]) {
            case ProcessKind.VARRAY | ProcessKind.DIRECT(_, _) | ProcessKind.EXPAND(_, _) => true
            case _ => false
        }
    }

    func ProcessParam(index: Int64, ty: ArenaCGType, arg: LLVMFuncArgIt, builder: IRBuilder2): LLVMValueRef {
        match (processKinds[index]) {
            case ProcessKind.VARRAY => return ScalarAddress(arg.GetValue(), ty.GetLLVMType(), builder)
            case ProcessKind.DIRECT(_, size) =>
                let place = builder.CreateEntryAlloca(ty)
                if ((target.sysV || target.wasm) &&
                    Int64(layouts.data.GetTypeAllocSize(arg.GetType())) <= size) {
                    builder.CreateStore(arg.GetValue(), ScalarAddress(place, arg.GetType(), builder))
                } else {
                    StoreCoercion(arg.GetValue(), place, size, builder)
                }
                return place
            case ProcessKind.EXPAND(info, size) =>
                let place = builder.CreateEntryAlloca(ty)
                let pair = LiteralStruct(ctx, [info[0], info[1]])
                let tmp = builder.CreateEntryAlloca(pair)
                builder.CreateStore(arg.GetValue(), builder.CreateStructGEP(pair, tmp, 0))
                arg.Increment()
                builder.CreateStore(arg.GetValue(), builder.CreateStructGEP(pair, tmp, 1))
                CopyStorage(place, tmp, min(size, Int64(layouts.data.GetTypeAllocSize(pair))), builder)
                return place
            case _ => return arg.GetValue()
        }
    }

    func ProcessInvocation(args: ArrayList<CGValue>, builder: IRBuilder2): Bool {
        let module = builder.GetCGModule()
        var idx = 0
        for (kind in processKinds) {
            match (kind) {
                case ProcessKind.SKIP => continue
                case ProcessKind.DIRECT(raw, size) =>
                    let arg = args[idx]
                    let value = LoadCoercion(raw, arg.GetRawValue(), size, builder)
                    // Preserve original TYPE_STRUCT on all targets so coerced @C structs never receive
                    // scalar integer noundef/signext/zeroext call-site attributes (padding UB / ABI mismatch).
                    let ty = arg.GetCGType().getOrThrow().StripRefs()
                    args[idx] = module.CreateGhostCFuncArgValue(value, ty)
                case ProcessKind.INDIRECT(size) =>
                    if (!target.sysV && !target.wasm) {
                        let arg = args[idx]
                        let ty = arg.GetCGType().getOrThrow()
                        let pointee = if (ty.kind == TypeKind.TYPE_REFTYPE) {
                            ty.GetPointeeCGType().getOrThrow()
                        } else {
                            ty
                        }
                        let copy = builder.CreateEntryAlloca(pointee, name: "arg.copy")
                        CopyStorage(copy, arg.GetRawValue(), size, builder)
                        args[idx] = module.CreateGhostCFuncArgValue(copy, ty)
                    }
                case ProcessKind.EXPAND(info, size) =>
                    let origTy = args[idx].GetCGType().getOrThrow().StripRefs()
                    let pair = LiteralStruct(ctx, [info[0], info[1]])
                    let tmp = builder.CreateEntryAlloca(pair, name: "arg.copy")
                    CopyStorage(tmp, args[idx].GetRawValue(), min(size, Int64(layouts.data.GetTypeAllocSize(pair))), builder)
                    let low = builder.CreateLoad(info[0], builder.CreateStructGEP(pair, tmp, 0))
                    let high = builder.CreateLoad(info[1], builder.CreateStructGEP(pair, tmp, 1))
                    args[idx] = module.CreateGhostCFuncArgValue(low, origTy)
                    idx++
                    args.add(module.CreateGhostCFuncArgValue(high, origTy), at: idx)
                case _ => ()
            }
            idx++
        }
        return directResultSize.isSome()
    }

    func ProcessRetValue(retType: LLVMTypeRef, sourceType: LLVMTypeRef, value: LLVMValueRef,
        builder: IRBuilder2): LLVMValueRef {
        return LoadCoercion(retType, value, Int64(layouts.data.GetTypeAllocSize(sourceType)), builder)
    }

    func ProcessCallRet(ret: LLVMValueRef, place: LLVMValueRef, builder: IRBuilder2): LLVMValueRef {
        if (target.wasm) {
            builder.CreateStore(ret, ScalarAddress(place, unsafe { LLVMTypeOf(ret) }, builder))
        } else {
            StoreCoercion(ret, place, directResultSize.getOrThrow(), builder)
        }
        return place
    }

    private func ScalarAddress(address: LLVMValueRef, raw: LLVMTypeRef, builder: IRBuilder2): LLVMValueRef {
        let space = unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(address)) }
        return builder.CreateBitCast(address, unsafe { LLVMPointerType(raw, space) })
    }

    private func CopyStorage(dest: LLVMValueRef, src: LLVMValueRef, size: Int64, builder: IRBuilder2): Unit {
        builder.CreateMemCpy(dest, builder.GetAddressAlignment(dest), src, builder.GetAddressAlignment(src),
            builder.GetSizeT(UInt64(size)))
    }

    private func StoreCoercion(value: LLVMValueRef, place: LLVMValueRef, size: Int64, builder: IRBuilder2): Unit {
        let raw = unsafe { LLVMTypeOf(value) }
        let tmp = builder.CreateEntryAlloca(raw, name: "cffi")
        builder.CreateStore(value, tmp)
        CopyStorage(place, tmp, min(size, Int64(layouts.data.GetTypeAllocSize(raw))), builder)
    }

    private func LoadCoercion(raw: LLVMTypeRef, source: LLVMValueRef, size: Int64, builder: IRBuilder2): LLVMValueRef {
        // ARM register containers may be wider than the source allocation.
        // Copy only the source bytes, preserving their in-memory byte order.
        if (size < Int64(layouts.data.GetTypeAllocSize(raw))) {
            let tmp = builder.CreateEntryAlloca(raw, name: "cffi.coerce")
            builder.CreateStore(unsafe { LLVMConstNull(raw) }, tmp)
            CopyStorage(tmp, source, size, builder)
            return builder.CreateLoad(raw, tmp, EMPTY_CSTRING)
        }
        return builder.CreateLoad(raw, ScalarAddress(source, raw, builder), EMPTY_CSTRING)
    }

    private func Classify(ty: ArenaCGTypeUse, layout: ArenaCGTypeLayout, param: Bool): ABIArgInfo {
        let size = layouts.data.GetTypeAllocSize(layout.valueType)
        if (target.sysV) {
            if (size > 16) { return ABIArgInfo.GetIndirect() }
            let leaves = ArrayList<(UInt64, LLVMTypeRef)>()
            if (!CollectLeaves(ty, layout, 0, leaves) || leaves.isEmpty()) { return ABIArgInfo.GetIndirect() }
            var low = RegisterType(leaves, 0, size)
            if (size <= 8 || leaves[leaves.size - 1][0] < 8) { return ABIArgInfo.GetDirect(low) }
            let high = RegisterType(leaves, 8, size)
            // Keep the second eightbyte at offset 8 inside the literal pair struct
            // (matching Clang's GetX86_64ByValArgumentPair).
            let lowSize = layouts.data.GetTypeAllocSize(low)
            let highAlign = UInt64(layouts.data.GetABITypeAlignment(high))
            if (AlignedUpTo(lowSize, highAlign) != 8) {
                let lowKind = unsafe { LLVMGetTypeKind(low) }
                low = if (isFloatTy(low) || lowKind == 1 || lowKind == 17) {
                    unsafe { LLVMDoubleTypeInContext(ctx.raw) }
                } else {
                    IntType(8)
                }
            }
            return ABIArgInfo.GetExpand(low, high)
        }
        if (target.windows) {
            if (size != 1 && size != 2 && size != 4 && size != 8) { return ABIArgInfo.GetIndirect() }
            return ABIArgInfo.GetDirect(IntType(size))
        }
        if (target.wasm) {
            return ClassifyWasmAggregate(layouts.data, layout.valueType, UInt64(layout.size), UInt64(layout.alignment))
        }
        if (target.arm32) {
            if (!param) {
                return if (size > 4) { ABIArgInfo.GetIndirect() } else { ABIArgInfo.GetDirect(IntType(4)) }
            }
            let align = if (layouts.data.GetABITypeAlignment(layout.valueType) <= 4) { 4u64 } else { 8u64 }
            return ABIArgInfo.GetDirect(unsafe { LLVMArrayType(IntType(align), UInt32(AlignedUpTo(size, align) / align)) })
        }
        if (let Some((base, count)) <- Homogeneous(layout.valueType)) {
            return ABIArgInfo.GetDirect(if (target.apple && !param) { layout.valueType } else { unsafe { LLVMArrayType(base, count) } })
        }
        if (target.apple && !param && size < 8) { return ABIArgInfo.GetDirect(IntType(size)) }
        if (size > 16) { return ABIArgInfo.GetIndirect() }
        // DarwinPCS and AArch64 return classification honor the declared record alignment, which the LLVM
        // struct type of an @C[align: N] record does not carry. AAPCS64 parameter classification only
        // considers the unadjusted alignment of the members (Clang AArch64.cpp:499-506, 621-630).
        let alignment = if (target.apple || !param) {
            UInt64(layout.alignment)
        } else {
            UInt64(layouts.data.GetABITypeAlignment(layout.valueType))
        }
        if (size > 8 && alignment < 16) {
            return ABIArgInfo.GetDirect(unsafe { LLVMArrayType(IntType(8), 2) })
        }
        return ABIArgInfo.GetDirect(IntType(AlignedUpTo(size, 8)))
    }

    private func IntType(bytes: UInt64): LLVMTypeRef { unsafe { LLVMIntTypeInContext(ctx.raw, UInt32(bytes * 8)) } }

    private func CollectLeaves(ty: ArenaCGTypeUse, layout: ArenaCGTypeLayout, offset: UInt64,
        leaves: ArrayList<(UInt64, LLVMTypeRef)>): Bool {
        if (layout.size == 0) { return true }
        if (offset % UInt64(layout.alignment) != 0) { return false }
        if (ty.kind == TypeKind.TYPE_STRUCT) {
            let fields = ty.Fields()
            for (i in 0..fields.size) {
                let physical = UInt32(i)
                let field = fields[Int64(layout.LogicalFieldIndex(physical))]
                let location = offset + layouts.data.GetOffsetOfElement(layout.valueType, physical)
                if (!CollectLeaves(field, layouts.Resolve(field).getOrThrow(), location, leaves)) { return false }
            }
        } else if (ty.kind == TypeKind.TYPE_VARRAY) {
            let element = ty.Arg(0)
            let storage = layouts.Resolve(element).getOrThrow()
            for (i in 0..ty.row.auxBits) {
                if (!CollectLeaves(element, storage, offset + i * UInt64(storage.size), leaves)) { return false }
            }
        } else { leaves.add((offset, layout.valueType)) }
        return true
    }

    private func RegisterType(leaves: ArrayList<(UInt64, LLVMTypeRef)>, offset: UInt64, size: UInt64): LLVMTypeRef {
        var count = 0
        var integer = false
        var halfs = 0
        var floats = 0
        var lastByte = offset
        var first = LLVMNullType()
        for ((start, raw) in leaves where start >= offset && start < offset + 8) {
            if (start == offset) { first = raw }
            count++
            let kind = unsafe { LLVMGetTypeKind(raw) }
            integer = integer || kind == 8 || kind == 12
            if (kind == 1) { halfs++ }
            if (kind == 2) { floats++ }
            lastByte = start + layouts.data.GetTypeAllocSize(raw)
        }
        if (integer) {
            if (count == 1 && !first.isNull()) {
                // Coerce a lone Bool leaf to i8 (matching Clang) so bits 1..7 are
                // defined in the ABI register without relying on i1 zeroext.
                if (isIntegerTy(first) && unsafe { LLVMGetIntTypeWidth(first) } == 1u32) {
                    return IntType(1)
                }
                return first
            }
            return IntType(min(8u64, size - offset))
        }
        if (halfs > 0) {
            let halfTy = unsafe { LLVMHalfTypeInContext(ctx.raw) }
            if (lastByte <= offset + 2) { return halfTy }
            if (lastByte <= offset + 4) { return unsafe { LLVMVectorType(halfTy, 2) } }
            return unsafe { LLVMVectorType(halfTy, 4) }
        }
        if (lastByte <= offset + 4) { return unsafe { LLVMFloatTypeInContext(ctx.raw) } }
        if (floats == 2) { return unsafe { LLVMVectorType(LLVMFloatTypeInContext(ctx.raw), 2) } }
        return unsafe { LLVMDoubleTypeInContext(ctx.raw) }
    }

    private func Homogeneous(raw: LLVMTypeRef): Option<(LLVMTypeRef, UInt32)> {
        let kind = unsafe { LLVMGetTypeKind(raw) }
        if (kind == 1 || kind == 2 || kind == 3) { return (raw, 1u32) }
        if (kind == 11) {
            let n = unsafe { LLVMGetArrayLength(raw) }
            if (n == 0 || n > 4) { return None }
            let (base, elements) = Homogeneous(unsafe { LLVMGetElementType(raw) }) ?? return None
            if (n * elements > 4) { return None }
            return (base, n * elements)
        }
        if (kind != 10) { return None }
        var base = LLVMNullType()
        var count = 0u32
        var total = 0u64
        for (i in 0..unsafe { LLVMCountStructElementTypes(raw) }) {
            let field = unsafe { LLVMStructGetTypeAtIndex(raw, i) }
            let size = layouts.data.GetTypeAllocSize(field)
            if (size == 0) {
                // Zero-sized array fields (e.g. VArray<T, $0>) disqualify HFA in AAPCS64,
                // matching Clang's isHomogeneousAggregate (only empty records are skipped).
                // Synthetic [0 x <N x i8>] alignment markers from AlignedStructFieldType
                // use a vector element type and must not disqualify HFA.
                if (unsafe { LLVMGetTypeKind(field) } == 11) {
                    let elem = unsafe { LLVMGetElementType(field) }
                    if (unsafe { LLVMGetTypeKind(elem) } == 13) { continue }
                    return None
                }
                continue
            }
            if (layouts.data.GetOffsetOfElement(raw, i) != total) { return None }
            let (member, n) = Homogeneous(field) ?? return None
            if (!base.isNull() && base.toUIntNative() != member.toUIntNative()) { return None }
            base = member
            count += n
            total += size
            if (count > 4) { return None }
        }
        if (count == 0 || total != layouts.data.GetTypeAllocSize(raw)) { return None }
        return (base, count)
    }

    func SetAttributes(fn: LLVMValueRef, ret: ArenaCGTypeUse): Unit {
        if (let Some(layout) <- indirectResult) {
            AddSRetAttribute(fn, layout.valueType)
            AddAlignAttributeAtIndex(fn, 1, UInt64(layout.alignment))
            if (target.windows) { AddNoAliasAttribute(fn) }
        }
        for ((idx, ty, align) in byVal) { AddByValAttribute(fn, idx, ty, align: align) }
        for ((idx, align) in alignStacks) { AddAlignStackAttributeAtIndex(fn, idx + 1u32, align) }
        if (let Some(ext) <- target.NarrowScalarExtAttr(ret.kind)) {
            AddRetAttr(fn, ext)
        }
        for ((idx, ty) in integers) {
            if (target.NeedsIntegerParamNoUndef(ty.kind)) {
                AddParamAttr(fn, idx, "noundef")
            }
            if (let Some(ext) <- target.NarrowScalarExtAttr(ty.kind)) {
                AddParamAttr(fn, idx, ext)
            }
        }
        AddFnAttr(fn, CFUNC_ATTR)
    }
}

func LiteralStruct(ctx: LLVMContextHandle, fields: Array<LLVMTypeRef>): LLVMTypeRef {
    var raw = LLVMNullType()
    try (ptr = LibC.malloc<LLVMTypeRef>(count: fields.size).asResource()) {
        for (i in 0..fields.size) { unsafe { (ptr.value + i).write(fields[i]) } }
        raw = unsafe { LLVMStructTypeInContext(ctx.raw, ptr.value, UInt32(fields.size), 0) }
    }
    return raw
}

func IsZeroSizedTypeInC(module: CGModule, id: ChirTypeId): Bool {
    let layouts = module.GetArenaLLVMDeclarations().layouts
    let value = ArenaCGTypeUse(layouts.declarations, id)
    let ty = value.StripRefs()
    // WasmJS acquire/deref hooks pass a managed pointer even when the class has no fields.
    if (layouts.target.os == OSType.JS && value.kind == TypeKind.TYPE_REFTYPE && ty.kind == TypeKind.TYPE_CLASS) {
        return false
    }
    if (ty.kind == TypeKind.TYPE_UNIT || ty.kind == TypeKind.TYPE_NOTHING) { return true }
    if (layouts.cABI.windows) { return false }
    let layout = layouts.Resolve(ty) ?? return false
    return layout.knownSize == Some(0i64)
}

private func isIntegerTy(llvmType: LLVMTypeRef): Bool {
    return !llvmType.isNull() && unsafe { LLVMGetTypeKind(llvmType) } == LLVM_INTEGER_TYPE_KIND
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
        return unsafe { LLVMGetPointerAddressSpace(left) == LLVMGetPointerAddressSpace(right) }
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
    let alignKind = GetAttributeKind("align")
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

public func AddAlignStackAttributeAtIndex(value: LLVMValueRef, idx: UInt32, align: UInt64): Unit {
    if (value.isNull()) {
        return
    }
    let kind = GetAttributeKind("alignstack")
    if (kind == 0u32) {
        return
    }
    let attrContext = unsafe { LLVMGetTypeContext(LLVMTypeOf(value)) }
    if (attrContext.isNull()) {
        return
    }
    let attr = unsafe { LLVMCreateEnumAttribute(attrContext, kind, align) }
    if (!unsafe { LLVMIsAFunction(value) }.isNull()) {
        unsafe { LLVMAddAttributeAtIndex(value, idx, attr) }
    } else {
        unsafe { LLVMAddCallSiteAttribute(value, idx, attr) }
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
