package cjcj::codegen

import std.collection.*
import cjcj::chir.*
import cjcj::option.{ArchType, OSType, TripleInfo}

// Use the same target decision for signature classification and argument conversion.
struct CTargetABI {
    let sysV: Bool
    let windows: Bool
    let wasm: Bool
    let arm32: Bool
    let apple: Bool

    init(target: TripleInfo) {
        wasm = target.IsWasm()
        windows = target.arch == ArchType.X86_64 && target.os == OSType.WINDOWS
        arm32 = target.IsArm32()
        let arm64 = target.arch == ArchType.AARCH64 || target.arch == ArchType.ARM64
        apple = arm64 && (target.os == OSType.DARWIN || target.os == OSType.IOS)
        sysV = !windows && !wasm && !arm32 && !apple && !(arm64 && target.os == OSType.LINUX)
    }

    func CreateCFFI(module: CGModule): CGCFFI {
        if (sysV) { return LinuxAmd64CJNativeCGCFFI(module) }
        if (windows) { return WindowsAmd64CJNativeCGCFFI(module) }
        if (wasm) { return Wasm32CJNativeCGCFFI(module) }
        return LinuxAarch64CJNativeCGCFFI(module)
    }
}

// The C ABI classifies source fields against their actual LLVM offsets.
// Explicit alignment wrappers and tail padding occupy storage but consume no
// registers of their own.
class ArenaCGCFunctionType {
    let layouts: ArenaCGTypeLayouts
    private let abi: CTargetABI
    let ctx: LLVMContextHandle
    let processKinds = ArrayList<ProcessKind>()
    let paramClasses = ArrayList<(Int64, ABIArgInfo)>()
    var returnClass: Option<ABIArgInfo> = None
    private let byVal = ArrayList<(UInt32, LLVMTypeRef, UInt64)>()
    private let integers = ArrayList<(UInt32, ArenaCGTypeUse)>()
    private var integerRegs = 6
    private var floatRegs = 8
    private var indirectResult: Option<ArenaCGTypeLayout> = None

    init(layouts: ArenaCGTypeLayouts) {
        this.layouts = layouts
        ctx = layouts.ctx
        abi = layouts.cABI
    }

    func ReturnType(ty: ArenaCGTypeUse, layout: ArenaCGTypeLayout, params: ArrayList<LLVMTypeRef>): LLVMTypeRef {
        let voidTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }
        if (ty.kind == TypeKind.TYPE_UNIT || ty.kind == TypeKind.TYPE_NOTHING) { return voidTy }
        if (ty.kind != TypeKind.TYPE_STRUCT) { return layout.valueType }
        if (layout.size == 0 && !abi.windows) { return voidTy }
        let info = Classify(ty, layout, false)
        returnClass = info
        if (info.IsIndirect()) {
            params.add(unsafe { LLVMPointerType(layout.valueType, 0) })
            indirectResult = Some(layout)
            integerRegs--
            return voidTy
        }
        if (info.IsDirect()) { return info[0] }
        return LiteralStruct(ctx, [info[0], info[1]])
    }

    func AddParam(ty: ArenaCGTypeUse, layout: ArenaCGTypeLayout, args: ArrayList<LLVMTypeRef>): Unit {
        if (layout.size == 0 && !abi.windows) { processKinds.add(ProcessKind.SKIP); return }
        let index = UInt32(args.size)
        if (ty.kind != TypeKind.TYPE_STRUCT) {
            let raw = if (ty.kind == TypeKind.TYPE_VARRAY) { unsafe { LLVMPointerType(LLVMInt8TypeInContext(ctx.raw), 0) } }
                else { layout.valueType }
            processKinds.add(ProcessKind.NO_PROCESS)
            args.add(raw)
            let kind = unsafe { LLVMGetTypeKind(raw) }
            if (kind == 8 || kind == 12) {
                integerRegs = max(0, integerRegs - 1)
                if (kind == 8) { integers.add((index, ty)) }
            } else { floatRegs = max(0, floatRegs - 1) }
            return
        }
        let info = Classify(ty, layout, true)
        paramClasses.add((processKinds.size, info))
        var gpr = 0
        var sse = 0
        for (i in 0..info.ArgNums()) {
            let kind = unsafe { LLVMGetTypeKind(info[i]) }
            if (kind == 8 || kind == 12) { gpr++ } else { sse++ }
        }
        if (info.IsIndirect() || (abi.sysV && (gpr > integerRegs || sse > floatRegs))) {
            processKinds.add(ProcessKind.INDIRECT)
            args.add(unsafe { LLVMPointerType(layout.valueType, 0) })
            if (abi.sysV || abi.wasm) { byVal.add((index, layout.valueType, UInt64(layout.alignment))) }
            return
        }
        if (abi.sysV) {
            integerRegs -= gpr
            floatRegs -= sse
        }
        processKinds.add(if (info.IsDirect()) { ProcessKind.DIRECT } else { ProcessKind.EXPAND })
        for (i in 0..info.ArgNums()) { args.add(info[i]) }
    }

    private func Classify(ty: ArenaCGTypeUse, layout: ArenaCGTypeLayout, param: Bool): ABIArgInfo {
        let size = layouts.data.GetTypeAllocSize(layout.valueType)
        if (abi.sysV) {
            if (size > 16) { return ABIArgInfo.GetIndirect() }
            let leaves = ArrayList<(UInt64, LLVMTypeRef)>()
            if (!CollectLeaves(ty, layout, 0, leaves) || leaves.isEmpty()) { return ABIArgInfo.GetIndirect() }
            let low = RegisterType(leaves, 0, size)
            if (size <= 8 || leaves[leaves.size - 1][0] < 8) { return ABIArgInfo.GetDirect(low) }
            return ABIArgInfo.GetExpand(low, RegisterType(leaves, 8, size))
        }
        if (abi.windows) {
            if (size != 1 && size != 2 && size != 4 && size != 8) { return ABIArgInfo.GetIndirect() }
            return ABIArgInfo.GetDirect(IntType(size))
        }
        if (abi.wasm) {
            return ClassifyWasmAggregate(layouts.data, layout.valueType, UInt64(layout.size), UInt64(layout.alignment))
        }
        if (abi.arm32) {
            if (!param) {
                return if (size > 4) { ABIArgInfo.GetIndirect() } else { ABIArgInfo.GetDirect(IntType(4)) }
            }
            let align = if (layouts.data.GetABITypeAlignment(layout.valueType) <= 4) { 4u64 } else { 8u64 }
            return ABIArgInfo.GetDirect(unsafe { LLVMArrayType(IntType(align), UInt32(AlignedUpTo(size, align) / align)) })
        }
        if (let Some((base, count)) <- Homogeneous(layout.valueType)) {
            return ABIArgInfo.GetDirect(if (abi.apple && !param) { layout.valueType } else { unsafe { LLVMArrayType(base, count) } })
        }
        if (abi.apple && !param && size < 8) { return ABIArgInfo.GetDirect(IntType(size)) }
        if (size > 16) { return ABIArgInfo.GetIndirect() }
        if (size > 8 && layouts.data.GetABITypeAlignment(layout.valueType) < 16) {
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
                let location = offset + layouts.data.GetOffsetOfElement(layout.valueType, UInt32(i))
                if (!CollectLeaves(fields[i], layouts.Resolve(fields[i]).getOrThrow(), location, leaves)) { return false }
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
        var floats = 0
        var lastByte = offset
        var first = LLVMNullType()
        for ((start, raw) in leaves where start >= offset && start < offset + 8) {
            if (start == offset) { first = raw }
            count++
            let kind = unsafe { LLVMGetTypeKind(raw) }
            integer = integer || kind == 8 || kind == 12
            if (kind == 2) { floats++ }
            lastByte = start + layouts.data.GetTypeAllocSize(raw)
        }
        if (integer) {
            if (count == 1 && !first.isNull()) { return first }
            return IntType(min(8u64, size - offset))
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
            if (size == 0) { continue }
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
            if (abi.windows) { AddNoAliasAttribute(fn) }
        }
        for ((idx, ty, align) in byVal) { AddByValAttribute(fn, idx, ty, align: align) }
        if (abi.sysV || abi.windows) {
            let fnTy = unsafe { LLVMGlobalGetValueType(fn) }
            if (IsBool(unsafe { LLVMGetReturnType(fnTy) })) { AddRetAttr(fn, "zeroext") }
            for (idx in 0..unsafe { LLVMCountParams(fn) }) {
                if (IsBool(unsafe { LLVMTypeOf(LLVMGetParam(fn, idx)) })) { AddParamAttr(fn, idx, "zeroext") }
            }
        } else if (abi.wasm) {
            AddWasmScalarExtension(fn, 0, ret.kind)
            for ((idx, ty) in integers) { AddWasmScalarExtension(fn, idx + 1, ty.kind) }
        } else if (abi.apple) {
            for ((idx, ty) in integers) {
                if (!IsInteger(ty)) { continue }
                AddParamAttr(fn, idx, "noundef")
                if (unsafe { LLVMGetIntTypeWidth(LLVMTypeOf(LLVMGetParam(fn, idx))) } < 32) {
                    AddParamAttr(fn, idx, Extension(ty))
                }
            }
            if (IsInteger(ret)) {
                if (unsafe { LLVMGetIntTypeWidth(LLVMGetReturnType(LLVMGlobalGetValueType(fn))) } >= 32) { return }
                AddRetAttr(fn, Extension(ret))
            }
        }
        AddFnAttr(fn, CFUNC_ATTR)
    }

    private func IsBool(raw: LLVMTypeRef): Bool {
        unsafe { LLVMGetTypeKind(raw) } == 8 && unsafe { LLVMGetIntTypeWidth(raw) } == 1
    }

    private func IsInteger(ty: ArenaCGTypeUse): Bool {
        (ty.row.kind > 0 && ty.row.kind <= UInt8(TypeKindIndex(TypeKind.TYPE_UINT_NATIVE))) || ty.kind == TypeKind.TYPE_BOOLEAN
    }

    private func Extension(ty: ArenaCGTypeUse): String {
        if (ty.row.kind <= UInt8(TypeKindIndex(TypeKind.TYPE_INT_NATIVE))) { "signext" } else { "zeroext" }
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
