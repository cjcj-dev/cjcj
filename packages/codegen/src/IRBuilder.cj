package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::option.{MockMode, OptimizationLevel, enumIndex}
import cjcj::utils.{CJC_ASSERT, InternalError}

internal let MALLOC_ARRAY_INTRINSIC_NAME: String = "llvm.cj.malloc.array"
internal let MALLOC_ARRAY_GENERIC_INTRINSIC_NAME: String = "llvm.cj.malloc.array.generic"
internal let ALLOCA_GENERIC_INTRINSIC_NAME: String = "llvm.cj.alloca.generic"
private let GCREAD_GENERIC_PAYLOAD_INTRINSIC_NAME: String = "llvm.cj.gcread.generic.payload"
internal let MALLOC_OBJECT_INTRINSIC_NAME: String = "llvm.cj.malloc.object"
internal let SEQ_CST_AS_INT32: Int64 = 5
internal let BUILDER_LLVM_INTEGER_TYPE_KIND: Int32 = 8
private let LLVM_FUNCTION_TYPE_KIND: Int32 = 9
internal let BUILDER_LLVM_STRUCT_TYPE_KIND: Int32 = 10
internal let BUILDER_LLVM_ARRAY_TYPE_KIND: Int32 = 11
internal let BUILDER_LLVM_POINTER_TYPE_KIND: Int32 = 12
internal let BUILDER_LLVM_VECTOR_TYPE_KIND: Int32 = 13
internal let BUILDER_LLVM_BFLOAT_TYPE_KIND: Int32 = 18
internal let BUILDER_LLVM_SCALABLE_VECTOR_TYPE_KIND: Int32 = 17

private func IsLoadExprForAllocatedGenericRef(chirExpression: ArenaExpr): Bool {
    if (chirExpression.Kind() != ExprKind.LOAD) {
        return false
    }
    let loadExpression = chirExpression
    let location = loadExpression.Operand(0)
    if (!location.IsLocalVar() || !IsGenericRef(location.GetType().getOrThrow())) {
        return false
    }
    let locationExpr = location.AsLocalVar().getOrThrow().DefExpr().getOrThrow()
    let locationExprKind = locationExpr.Kind()
    return locationExprKind == ExprKind.ALLOCATE || locationExprKind == ExprKind.TRY_ALLOCATE
}

// Keep the fixed names used by instruction helpers for the process lifetime.
private let instructionNames = CacheInstructionNames()

private func CacheInstructionNames(): HashMap<String, CString> {
    let names = HashMap<String, CString>()
    for (name in ["bitcast", "trunc", "zext", "sext", "zextortrunc", "sextortrunc",
        "fptrunc", "fpext", "fptoui", "fptosi", "uitofp", "sitofp", "ptrtoint", "inttoptr", "ptrcast",
        "addrspacecast", "landingpad", "catchpad", "cleanuppad", "catchswitch", "sret", "call",
        "and", "or", "xor", "shl", "ashr", "lshr",
        "add", "sub", "mul", "div", "mod", "exp", "neg",
        "Add", "Sub", "Mul", "Div", "Mod",
        "add.overflow", "sub.overflow", "mul.overflow", "neg.overflow",
        "normal", "overflow", "entry", "normalDest", "if.then", "if.end", "while", "while.then", "while.end",
        "home", "home.field",
        "typed.copy.leaf", "typed.copy.src.field", "typed.copy.dst.field",
        "typed.copy.src.element", "typed.copy.dst.element",
        "unbox.payload", "unbox.value", "gep", "ele.ptr", "store.elem.addr", "call.callee",
        "enum.val", "enum.field.ptr", "ti.uuid", "ti.kind", "ti.align",
        "icmpeq", "icmpsgt", "val.is-zero", "vec2", "ti.arg", "ti"]) {
        names[name] = unsafe { LibC.mallocCString(name) }
    }
    return names
}

struct InstructionName <: Resource {
    let value: CString
    private let owned: Option<CStringResource>

    init(name: String) {
        if (name.isEmpty()) {
            value = EMPTY_CSTRING
            owned = None
        } else if (let Some(cached) <- instructionNames.get(name)) {
            value = cached
            owned = None
        } else {
            let resource = unsafe { LibC.mallocCString(name) }.asResource()
            value = resource.value
            owned = Some(resource)
        }
    }

    public func isClosed(): Bool { return owned?.isClosed() ?? false }
    public func close(): Unit {
        if (let Some(resource) <- owned) {
            resource.close()
        }
    }
}

struct LLVMOperandScratch {
    private var data = CPointer<CPointer<Unit>>()
    private var capacity: Int64 = 0

    private mut func EnsureCapacity(count: Int64): Unit {
        if (count <= capacity) {
            return
        }
        let doubled = capacity * 2
        let minimum = if (doubled < 8) { 8 } else { doubled }
        let nextCapacity = if (count > minimum) { count } else { minimum }
        let next = unsafe { LibC.malloc<CPointer<Unit>>(count: nextCapacity) }
        if (next.isNull()) {
            throw IllegalStateException("unable to allocate LLVM operand scratch buffer")
        }
        if (!data.isNull()) {
            unsafe { LibC.free(data) }
        }
        data = next
        capacity = nextCapacity
    }

    mut func Copy<T>(operands: ArrayList<CPointer<T>>): CPointer<CPointer<T>> where T <: CType {
        let count = operands.size
        if (count == 0) {
            return CPointer<CPointer<T>>()
        }
        EnsureCapacity(count)
        // Each copy overwrites the shared pointer slots with one kind of LLVM handle.
        let slots = CPointer<CPointer<T>>(data)
        for (i in 0..count) {
            unsafe { (slots + i).write(operands[i]) }
        }
        return slots
    }

    mut func Copy2<T>(first: CPointer<T>, second: CPointer<T>): CPointer<CPointer<T>> where T <: CType {
        EnsureCapacity(2)
        let slots = CPointer<CPointer<T>>(data)
        unsafe {
            slots.write(first)
            (slots + 1).write(second)
        }
        return slots
    }

    mut func Release(): Unit {
        if (!data.isNull()) {
            unsafe { LibC.free(data) }
            data = CPointer<CPointer<Unit>>()
            capacity = 0
        }
    }
}

public class IRBuilder2 <: Resource {
    internal let cgMod: CGModule
    internal let builder: LLVMBuilderHandle
    internal let nameAddressTemporaries: Bool
    internal var chirExpr: Option<ArenaExpr> = None
    // Outer TypeInfo already produced by a fused interface lookup
    // (llvm.cj.get.mtable.func.outertype) for one Invoke/TryInvoke. It is
    // consumed once, by CreateOuterTypeInfo for that same CHIR expression.
    internal var fusedOuterTypeInfo: Option<(ArenaExpr, LLVMValueRef)> = None
    internal var cgFunction: Option<CGFunction> = None
    private var closed: Bool = false
    // LLVM copies the arrays synchronously. Between Copy and the native call, helpers must
    // not emit more IR through this builder. PHIs need a second array for incoming blocks.
    internal var operands = LLVMOperandScratch()
    internal var incomingBlocks = LLVMOperandScratch()

    public init(cgMod: CGModule) {
        this.cgMod = cgMod
        let options = cgMod.GetCGContext().GetCompileOptions()
        nameAddressTemporaries = options.enableCompileDebug || enumIndex(options.optimizationLevel) < enumIndex(OptimizationLevel.O2)
        builder = LLVMBuilderHandle.Create(cgMod.GetLLVMContext())
        if (options.fastMathMode) {
            unsafe { LLVMSelfhostBuilderSetFastMath(builder.raw) }
        }
    }

    public init(cgMod: CGModule, theBB: LLVMBasicBlockRef) {
        this.cgMod = cgMod
        let options = cgMod.GetCGContext().GetCompileOptions()
        nameAddressTemporaries = options.enableCompileDebug || enumIndex(options.optimizationLevel) < enumIndex(OptimizationLevel.O2)
        builder = LLVMBuilderHandle.Create(cgMod.GetLLVMContext())
        unsafe { LLVMPositionBuilderAtEnd(builder.raw, theBB) }
        if (options.fastMathMode) {
            unsafe { LLVMSelfhostBuilderSetFastMath(builder.raw) }
        }
    }

    // The arena body already selected the CGFunction, including its with-TI wrapper.
    func SetArenaExpression(expr: ArenaExpr): Unit {
        chirExpr = Some(expr)
        expr.state.prepForVirtualCallBB = LLVMNullBasicBlock()
    }

    public func SetInsertCGFunction(cgFunc: CGFunction): Unit {
        cgFunction = cgFunc
    }

    public func GetInsertCGFunction(): Option<CGFunction> { return cgFunction }
    public func GetCGModule(): CGModule { return cgMod }
    public func GetCGContext(): CGContext { return cgMod.GetCGContext() }
    public func GetLLVMContext(): LLVMContextHandle { return cgMod.GetLLVMContext() }
    public func GetBuilder(): LLVMBuilderHandle { return builder }

    // The single emission choke point for Local Mode symbols (CGPkgContext.GetLocalLoweringChecker). It runs
    // before LLVMLookupIntrinsicID or the runtime declaration, so an unsupported target never sees the name.
    public func GuardLocalLowering(symbol: String): Unit {
        if (!IsLocalLoweringSymbol(symbol)) { return }
        let context = GetCGContext()
        let checker = context.GetCGPkgContext().GetLocalLoweringChecker()
        if (checker.IsSupported()) { return }
        let chirFunction = cgFunction.flatMap({ fn => fn.GetOriginal() as ArenaFunction })
        let name = if (let Some(fn) <- chirFunction) {
            if (fn.GetSrcCodeIdentifier().isEmpty()) { fn.GetIdentifier() } else { fn.GetSrcCodeIdentifier() }
        } else { "<module>" }
        checker.CheckAt(symbol, name, chirExpr.map({ e => e.GetDebugLocation() }),
            chirExpr.map({ e => e.WarningLocation() }), { =>
                let loc = chirFunction.map({ fn => ArenaFunctionWarningLocation(fn.decls.pkg, fn.id) })
                ToRangeIfNotZero(loc ?? INVALID_LOCATION)
            })
    }

    public func CheckNoHeapAlloc(operation: String): Unit {
        let context = GetCGContext().GetCGPkgContext()
        let checker = context.arenaNoHeapAllocChecker
        if (!checker.HasConstraints()) { return }
        let currentFunction = cgFunction ?? return
        let chirFunction = (currentFunction.GetOriginal() as ArenaFunction) ?? return
        let id = chirFunction.id
        checker.CheckFunction(id, chirExpr.map({ e => e.id }), operation, body: cgMod.GetFrozenBody(chirFunction))
    }

    public func CheckNoWriteBarrierRec(): Unit {
        let context = GetCGContext().GetCGPkgContext()
        let checker = context.arenaNoWriteBarrierRecChecker
        if (!checker.HasConstraints()) { return }
        let currentFunction = cgFunction ?? return
        let chirFunction = (currentFunction.GetOriginal() as ArenaFunction) ?? return
        let id = chirFunction.id
        checker.CheckFunction(id, chirExpr.map({ e => e.id }), body: cgMod.GetFrozenBody(chirFunction))
    }

    public func CheckNoReadBarrierRec(): Unit {
        let context = GetCGContext().GetCGPkgContext()
        let checker = context.arenaNoWriteBarrierRecChecker
        if (!checker.HasConstraints()) { return }
        let currentFunction = cgFunction ?? return
        let chirFunction = (currentFunction.GetOriginal() as ArenaFunction) ?? return
        let id = chirFunction.id
        checker.CheckReadBarrier(id, chirExpr.map({ e => e.id }), body: cgMod.GetFrozenBody(chirFunction))
    }

    public func GetPtrSize(): UInt64 {
        return if (GetCGContext().GetCompileOptions().target.Is32BitPointer()) { 4u64 } else { 8u64 }
    }

    internal func GetSizeT(value: UInt64): LLVMValueRef {
        return unsafe { LLVMConstInt(GetSizetLLVMType(), value, 0) }
    }

    public func GetSizetLLVMType(): LLVMTypeRef {
        return if (GetCGContext().GetCompileOptions().target.Is32BitPointer()) {
            unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }
        } else {
            unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        }
    }

    public func GetTypeKindFromType(ty: ArenaTypeRef): TypeKind {
        var typeKind = ty.GetTypeKind()
        let isArm32 = GetCGContext().GetCompileOptions().target.Is32BitPointer()
        if (typeKind == TypeKind.TYPE_UINT_NATIVE) {
            typeKind = if (isArm32) { TypeKind.TYPE_UINT32 } else { TypeKind.TYPE_UINT64 }
        } else if (typeKind == TypeKind.TYPE_INT_NATIVE) {
            typeKind = if (isArm32) { TypeKind.TYPE_INT32 } else { TypeKind.TYPE_INT64 }
        }
        return typeKind
    }

    public func GetPayloadOffset(): UInt64 {
        let target = GetCGContext().GetCompileOptions().target
        // The Wasm runtime traces fields after an eight-byte object header. Its array length
        // is at +8 and its first element at +16 even on wasm32.
        return if (target.IsWasm()) {
            RuntimeLayout.ObjectHeaderSize
        } else if (target.Is32BitPointer()) {
            GetPtrSize() + 4u64
        } else {
            RuntimeLayout.ObjectHeaderSize
        }
    }

    public func close(): Unit {
        operands.Release()
        incomingBlocks.Release()
        if (closed) {
            return
        }
        builder.close()
        closed = true
    }

    public func isClosed(): Bool {
        return closed
    }

    public func GetTrue(): LLVMValueRef {
        return unsafe { LLVMConstInt(LLVMInt1TypeInContext(GetLLVMContext().raw), 1u64, 0) }
    }

    public func GetFalse(): LLVMValueRef {
        return unsafe { LLVMConstInt(LLVMInt1TypeInContext(GetLLVMContext().raw), 0u64, 0) }
    }

    public func GetInt32(value: Int64): LLVMValueRef {
        return unsafe { LLVMConstInt(LLVMInt32TypeInContext(GetLLVMContext().raw), SignedInt64Bits(value), 1) }
    }

    public func GetInt64(value: Int64): LLVMValueRef {
        return unsafe { LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), SignedInt64Bits(value), 1) }
    }
}

extend IRBuilder2 {
    internal func BuildPlainLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name: String): LLVMValueRef {
        if (name.isEmpty()) {
            return CreateLoad(elementType, addr, EMPTY_CSTRING)
        }
        return BuildNamedLoad(elementType, addr, name)
    }

    private func BuildNamedLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name: String): LLVMValueRef {
        var result = LLVMNullValue()
        try (nameCString = InstructionName(name)) {
            result = CreateLoad(elementType, addr, nameCString.value)
        }
        return result
    }

    // A native byte payload is copied directly. A native reference slot
    // contains the managed pointer to pass to generic assignment.
    private func IsNativeBytePayload(address: LLVMValueRef, elementType: LLVMTypeRef): Bool {
        if (GetPointerAddressSpace(address) != Some(0u32)) { return false }
        let storageType = if (!unsafe { LLVMIsAAllocaInst(address) }.isNull()) {
            unsafe { LLVMGetAllocatedType(address) }
        } else if (!unsafe { LLVMIsAGlobalVariable(address) }.isNull()) {
            unsafe { LLVMGlobalGetValueType(address) }
        } else {
            let gepType = unsafe { LLVMSelfhostGetGEPResultElementType(address) }
            if (gepType.isNull()) { elementType } else { gepType }
        }
        return storageType.toUIntNative() == unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }.toUIntNative()
    }

    public func CreateLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name!: String = "",
        chirType!: Option<ArenaTypeRef> = None): LLVMValueRef {
        let elementKind = unsafe { LLVMGetTypeKind(elementType) }
        let isAggregate = elementKind == BUILDER_LLVM_STRUCT_TYPE_KIND || elementKind == BUILDER_LLVM_ARRAY_TYPE_KIND
        let global = unsafe { LLVMIsAGlobalVariable(LLVMSelfhostStripInBoundsOffsets(addr)) }
        if (!global.isNull()) {
            if (unsafe { LLVMIsGlobalConstant(global) } != 0) {
                return CreateReadOnlyGlobalLoad(elementType, addr, name, isAggregate)
            }
            if (IsTypeContainsRef(elementType)) {
                return CreateStaticReferenceLoad(elementType, addr, isAggregate, chirType: chirType)
            }
        }
        if (isAggregate) {
            return CreateAggregateLoad(elementType, addr, elementKind, chirType: chirType)
        }
        if (elementKind == LLVM_FUNCTION_TYPE_KIND) {
            return addr
        }
        if (let Some(expr) <- chirExpr) {
            if (let Some(loaded) <- TryCreateContextualLoad(elementType, addr, name, expr)) {
                return loaded
            }
        }
        if (elementKind == BUILDER_LLVM_POINTER_TYPE_KIND &&
            elementType.toUIntNative() == ArenaCGType.GetRefType(GetLLVMContext()).toUIntNative()) {
            return CreateReferenceLoad(elementType, addr, name)
        }
        return BuildPlainLoad(elementType, addr, name)
    }

    // Package visibility keeps the special-case frames out of CreateLoad in optimized builds.
    internal func CreateReadOnlyGlobalLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name: String,
        isAggregate: Bool): LLVMValueRef {
        // Immutable literal storage contains linker addresses in the plain ABI.
        if (isAggregate) {
            let tempVal = CreateEntryAlloca(elementType)
            CopyNativeAggregate(elementType, addr, tempVal)
            return tempVal
        }
        let loaded = BuildPlainLoad(elementType, addr, name)
        if (elementType.toUIntNative() == ArenaCGType.GetRefType(GetLLVMContext()).toUIntNative()) {
            TrackBasePtr(loaded, loaded)
        }
        return loaded
    }

    internal func CurrentLoadResultType(): Option<ArenaTypeRef> {
        return chirExpr.flatMap { expr => expr.ResultType() }
    }

    internal func ResolveLoadType(chirType: Option<ArenaTypeRef>): Option<ArenaTypeRef> {
        if (chirType.isSome()) { return chirType }
        return CurrentLoadResultType()
    }

    internal func CreateStaticReferenceLoad(elementType: LLVMTypeRef, addr: LLVMValueRef,
        isAggregate: Bool, chirType!: Option<ArenaTypeRef> = None): LLVMValueRef {
        if (!isAggregate) {
            return CallGCReadStaticRef(addr)
        }
        let tempVal = CreateEntryAlloca(elementType)
        let size = GetSizeT(cgMod.GetTypeSize(elementType))
        let resolvedType = ResolveLoadType(chirType)
        let untrustedRef = resolvedType.map({ t => IsUntrustedRefCHIRType(t) }) ?? false
        CallGCReadStaticAgg(elementType, ArrayList<LLVMValueRef>([tempVal, addr, size]), untrustedRef: untrustedRef)
        return tempVal
    }

    internal func CreateAggregateLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, elementKind: Int32,
        chirType!: Option<ArenaTypeRef> = None): LLVMValueRef {
        if (elementKind == BUILDER_LLVM_STRUCT_TYPE_KIND) {
            let structName = LLVMCStringToString(unsafe { LLVMGetStructName(elementType) }) ?? ""
            if (structName == UNIT_TYPE_STR) {
                return cgMod.GenerateUnitTypeValue()
            }
        }
        let tempVal = CreateEntryAlloca(elementType)
        let sizeInBytes = cgMod.GetTypeSize(elementType)
        let size = GetSizeT(sizeInBytes)
        let resolvedType = ResolveLoadType(chirType)
        if (let Some(baseObject) <- GetTrackedManagedBase(addr)) {
            if (TryLoadManagedView(elementType, addr, baseObject, tempVal, chirType: resolvedType)) {
                return tempVal
            } else if (IsTypeContainsRef(elementType)) {
                let untrustedRef = resolvedType.map({ t => IsUntrustedRefCHIRType(t) }) ?? false
                CallGCReadAgg(elementType, ArrayList<LLVMValueRef>([tempVal, baseObject, addr, size]),
                    untrustedRef: untrustedRef)
            } else {
                CopyNoRefOrMemCpy(elementType, tempVal, addr, size)
            }
            return tempVal
        }
        let isCTypeAggregate = IsCurrentLoadCTypeAggregate()
        let sourceAddressSpace = GetPointerAddressSpace(addr) ?? 0u32
        let containsRef = IsTypeContainsRef(elementType)
        if (containsRef || isCTypeAggregate) {
            if (containsRef && !isCTypeAggregate && sourceAddressSpace == 1u32) {
                InternalError("non-CType reference aggregate load has addrspace(1) source without managed base")
                return LLVMNullValue()
            }
            let expectedSourceType = unsafe { LLVMPointerType(elementType, sourceAddressSpace) }
            let typedSource = if (unsafe { LLVMTypeOf(addr) }.toUIntNative() ==
                expectedSourceType.toUIntNative()) {
                addr
            } else {
                CreateBitCast(addr, expectedSourceType, name: "typed.copy.source")
            }
            CopyNativeAggregate(elementType, typedSource, tempVal)
        } else if (sizeInBytes != 0u64) {
            // Typed no-ref copy: keeps the element layout visible to the verifier.
            CopyNoRefOrMemCpy(elementType, tempVal, addr, size)
        }
        return tempVal
    }

    func TryLoadManagedView(layout: LLVMTypeRef, source: LLVMValueRef, owner: LLVMValueRef,
        destination: LLVMValueRef, chirType!: Option<ArenaTypeRef> = None): Bool {
        let options = GetCGContext().GetCompileOptions()
        // The field check below assumes 64-bit words; the LLVM barrier split
        // (CJBarrierSplit.cpp:454) skips 32-bit pointer targets as well.
        if (options.target.IsWasm() || options.target.Is32BitPointer() ||
            (options.optimizationLevel != OptimizationLevel.O2 && options.optimizationLevel != OptimizationLevel.O3) ||
            unsafe { LLVMGetTypeKind(layout) } != BUILDER_LLVM_STRUCT_TYPE_KIND ||
            unsafe { LLVMIsPackedStruct(layout) } != 0 ||
            unsafe { LLVMCountStructElementTypes(layout) } != 3u32 ||
            GetPointerAddressSpace(source) != Some(1u32)) {
            return false
        }
        let refTy = ArenaCGType.GetRefType(GetLLVMContext())
        let resolvedType = ResolveLoadType(chirType)
        let isArrayView = resolvedType.map({ ty => DeRef(ty).IsStructArray() }) ?? false
        let indexTy = if (let Some(ty) <- resolvedType) {
            let stripped = DeRef(ty)
            if (stripped.IsStructArray()) {
                unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
            } else if (stripped.IsString()) {
                unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }
            } else {
                return false
            }
        } else {
            return false
        }
        if (unsafe { LLVMStructGetTypeAtIndex(layout, 0u32) }.toUIntNative() != refTy.toUIntNative() ||
            unsafe { LLVMStructGetTypeAtIndex(layout, 1u32) }.toUIntNative() != indexTy.toUIntNative() ||
            unsafe { LLVMStructGetTypeAtIndex(layout, 2u32) }.toUIntNative() != indexTy.toUIntNative()) {
            return false
        }
        // Preserve the field types for alias analysis before LLVM splits
        // aggregate barriers. Keep the scalar read barrier on the backing array.
        let backing = CallGCReadRef(owner, CreateStructGEP(layout, source, 0u32))
        CreateStore(backing, CreateStructGEP(layout, destination, 0u32))
        for (index in 1u32..3u32) {
            let fieldAddress = CreateStructGEP(layout, source, index)
            let value = BuildPlainLoad(indexTy, fieldAddress, "")
            if (isArrayView && index == 2u32) {
                TryAttachStructArrayLengthRange(value, fieldAddress)
            }
            CreateStore(value, CreateStructGEP(layout, destination, index))
        }
        return true
    }

    internal func TryCreateContextualLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name: String,
        expr: ArenaExpr): Option<LLVMValueRef> {
        let kind = expr.Kind()
        if (kind != ExprKind.INTRINSIC && kind != ExprKind.LOAD && kind != ExprKind.FIELD) {
            return None
        }
        return TryCreateGenericLoad(elementType, addr, name, expr)
    }

    internal func TryCreateGenericLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name: String,
        expr: ArenaExpr): Option<LLVMValueRef> {
        let elemCHIRType = expr.Result().getOrThrow().GetType().getOrThrow()
        let baseElemTy = DeRef(elemCHIRType)
        if (baseElemTy.IsGeneric()) {
            if (IsLoadExprForAllocatedGenericRef(expr)) {
                return Some(BuildPlainLoad(elementType, addr, name))
            }
            let blocks = CreateAndInsertBasicBlocks(ArrayList<String>(
                ["handle_load_ref", "handle_load_non_ref", "load_exit"]))
            if (blocks.size == 3) {
                let typeInfo = CreateTypeInfo(baseElemTy)
                CreateCondBr(CreateTypeInfoIsReferenceCall(baseElemTy), blocks[0], blocks[1])
                SetInsertPoint(blocks[0])
                let refVal = if (IsPlainLocalReferenceAddress(addr)) {
                    // The runtime generic-kind branch changes the value
                    // type, not the ownership of the argument/local slot.
                    let refType = ArenaCGType.GetRefType(GetLLVMContext())
                    let slotType = unsafe { LLVMPointerType(refType, GetPointerAddressSpace(addr) ?? 0u32) }
                    let loaded = BuildPlainLoad(refType, CreateBitCast(addr, slotType), "generic.plain.root")
                    TrackBasePtr(loaded, loaded)
                    loaded
                } else if (let Some(baseObject) <- GetTrackedManagedBase(addr)) {
                    CallGCRead(ArrayList<LLVMValueRef>([baseObject, addr]))
                } else {
                    CallGCReadStaticRef(addr)
                }
                CreateBr(blocks[2])
                SetInsertPoint(blocks[1])
                let typeInfoSize = GetLayoutSize_32(baseElemTy)
                let valueVal = CallIntrinsicAllocaGeneric(ArrayList<LLVMValueRef>([typeInfo, typeInfoSize]), isLocal: elemCHIRType.IsLocalRegion())
                if (let Some(baseObject) <- GetTrackedManagedBase(addr)) {
                    CallGCReadGeneric(valueVal, baseObject, addr, typeInfoSize)
                } else {
                    if (IsNativeBytePayload(addr, elementType)) {
                        CallGCWriteGenericPayload(valueVal, addr, typeInfoSize)
                    } else {
                        let i8PtrTy1 = unsafe {
                            LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32)
                        }
                        CallIntrinsicAssignGeneric(ArrayList<LLVMValueRef>(
                            [valueVal, BuildPlainLoad(i8PtrTy1, addr, ""), typeInfo]), isLocal: elemCHIRType.IsLocalRegion())
                    }
                }
                CreateBr(blocks[2])
                SetInsertPoint(blocks[2])
                let phi = CreatePHI(elementType)
                AddIncoming(phi, ArrayList<LLVMValueRef>([refVal, valueVal]),
                    ArrayList<LLVMBasicBlockRef>([blocks[0], blocks[1]]))
                return Some(phi)
            }
        } else if (cgMod.GetArenaCGType(elemCHIRType).GetSize().isNone()) {
            let typeInfoOfElement = CreateTypeInfo(elemCHIRType)
            let typeInfoSize = GetSizeFromTypeInfo(typeInfoOfElement)
            let valueVal = CallIntrinsicAllocaGeneric(ArrayList<LLVMValueRef>(
                [typeInfoOfElement, typeInfoSize]), isLocal: elemCHIRType.IsLocalRegion())
            if (let Some(baseObject) <- GetTrackedManagedBase(addr)) {
                CallGCReadGeneric(valueVal, baseObject, addr, typeInfoSize)
            } else {
                if (IsNativeBytePayload(addr, elementType)) {
                    CallGCWriteGenericPayload(valueVal, addr, typeInfoSize)
                } else {
                    let i8PtrTy1 = unsafe { LLVMPointerType(LLVMInt8TypeInContext(GetLLVMContext().raw), 1u32) }
                    CallIntrinsicAssignGeneric(ArrayList<LLVMValueRef>(
                        [valueVal, BuildPlainLoad(i8PtrTy1, addr, ""), typeInfoOfElement]), isLocal: elemCHIRType.IsLocalRegion())
                }
            }
            return Some(valueVal)
        }
        return None
    }

    internal func CreateReferenceLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name: String): LLVMValueRef {
        if (IsPlainLocalReferenceAddress(addr)) {
            let loaded = BuildPlainLoad(elementType, addr, name)
            TrackBasePtr(loaded, GetTrackedBasePtr(loaded) ?? loaded)
            return loaded
        }
        if (let Some(baseObject) <- GetTrackedManagedBase(addr)) {
            return CallGCRead(ArrayList<LLVMValueRef>([baseObject, addr]))
        }
        // C++ CJNativeIRBuilder.cpp:765-784 identifies Allocate-backed local loads;
        // TerminatorExprDispatcher.cpp:49-66 also returns through a plain slot load.
        var isUntaggedLocalRefLoad = false
        if (let Some(currentExpr) <- chirExpr) {
            let expression = currentExpr
            if (expression.Kind() == ExprKind.EXIT &&
                !unsafe { LLVMIsAAllocaInst(addr) }.isNull()) {
                isUntaggedLocalRefLoad = true
            } else if (let Some(loadExpr) <- expression.OfKind(ExprKind.LOAD)) {
                if (let Some(localVar) <- loadExpr.Operand(0).AsLocalVar()) {
                    if (let Some(locationExpr) <- localVar.DefExpr()) {
                        let locationExprKind = locationExpr.Kind()
                        isUntaggedLocalRefLoad = locationExprKind == ExprKind.ALLOCATE ||
                            locationExprKind == ExprKind.TRY_ALLOCATE
                    }
                }
            }
        }
        if (!isUntaggedLocalRefLoad) {
            return CallGCReadStaticRef(addr)
        }
        let loaded = BuildPlainLoad(elementType, addr, name)
        // Local reference slots contain plain addresses. Heap/static field
        // values go through their GC read intrinsics, whose lowering owns uncolor.
        // Preserve the base fact formerly attached to the redundant ptrmask result.
        let base = GetTrackedBasePtr(loaded) ?? loaded
        TrackBasePtr(loaded, base)
        return loaded
    }

    public func CreateLoad(elementType: LLVMTypeRef, addr: LLVMValueRef, name: CString): LLVMValueRef {
        if ((GetPointerAddressSpace(addr) ?? 0u32) == 1u32 && IsTypeContainsRef(elementType)) {
            CheckNoReadBarrierRec()
        }
        let result = unsafe { LLVMBuildLoad2(builder.raw, elementType, addr, name) }
        SetMemoryAlignment(result, addr)
        return result
    }

    public func CreateLoad(cgVal: CGValue, name!: String = ""): LLVMValueRef {
        let pointerCGType = cgVal.GetCGType().getOrThrow()
        let elementCGType = pointerCGType.GetPointeeCGType().getOrThrow()
        let elementType = elementCGType.GetLLVMType()
        let originalType = elementCGType.GetOriginal()
        if (elementCGType.GetSize().isNone() && !originalType.IsGeneric()) {
            let typeInfo = CreateTypeInfo(originalType)
            let payloadSize = GetLayoutSize32(originalType, elementCGType)
            let tempVal = CallIntrinsicAllocaGeneric(ArrayList<LLVMValueRef>([typeInfo, payloadSize]), isLocal: originalType.IsLocalRegion())
            let raw = cgVal.GetRawValue()
            let addrSpace = GetPointerAddressSpace(raw) ?? 0u32
            if (let Some(basePtr) <- GetTrackedManagedBase(raw)) {
                CJC_ASSERT(addrSpace == 1u32)
                CallGCReadGeneric(tempVal, basePtr, raw, payloadSize)
            } else if (addrSpace == 1u32) {
                CallIntrinsicAssignGeneric(ArrayList<LLVMValueRef>([tempVal, raw, typeInfo]), isLocal: originalType.IsLocalRegion())
            } else {
                CallGCWriteGenericPayload(tempVal, raw, payloadSize)
            }
            return tempVal
        }
        let loaded = CreateLoad(elementType, cgVal.GetRawValue(), name: name, chirType: Some(originalType))
        if (originalType.IsEnum()) {
            LLVMSetInstructionMetadata(GetLLVMContext(), loaded, "untrusted_ref",
                GetCGContext().GetEmptyMDTuple())
        } else {
            TryAttachClassFieldDerefMetadata(loaded, cgVal.GetRawValue(), originalType)
            TryAttachClassFinalFieldMetadata(loaded, cgVal.GetRawValue(), originalType)
            TryAttachStructArrayLengthRange(loaded, cgVal.GetRawValue())
            TryAttachArrayListSizeRange(loaded)
        }
        return loaded
    }

    // Tag gcread.ref of concrete non-Option class fields on non-generic ObjLayout
    // structs with !cj.deref !{i64 N}. The in-process LLVM backend promotes this
    // to !dereferenceable + !align right after CJGCInstrReplace so LICM can hoist
    // conditional class-field dereferences out of loops, and strips load-only
    // metadata before CJGCInstrRestore.
    private func TryAttachClassFieldDerefMetadata(loaded: LLVMValueRef, slotAddress: LLVMValueRef,
        originalType: ArenaTypeRef): Unit {
        let options = GetCGContext().GetCompileOptions()
        let target = options.target
        if (target.IsWasm() || target.Is32BitPointer() ||
            options.mock == MockMode.ON || options.enableCompileTest || options.exportForTest) {
            return
        }
        if (loaded.isNull() ||
            (DirectCalleeName(loaded) != "llvm.cj.gcread.ref" && !IsManagedAS1RefLoadInst(loaded))) { return }
        if (originalType.IsEnum() || originalType.IsGeneric()) { return }
        let stripped = originalType.StripAllRefs()
        if (!stripped.IsClass() || stripped.IsAutoEnv()) { return }
        let classDef = stripped.GetClassDef()
        if (classDef.IsInterface() ||
            classDef.TestAttr(Attribute.JAVA_FOREIGN) || classDef.TestAttr(Attribute.JAVA_EXPORT) ||
            classDef.TestAttr(Attribute.OBJ_C_FOREIGN) || classDef.TestAttr(Attribute.OBJ_C_EXPORT)) {
            return
        }
        if (let Some(expr) <- chirExpr) {
            let fn = expr.TopLevelFunc()
            let fnKind = fn.GetFuncKind()
            if (fn.TestAttr(Attribute.GENERIC) || fn.TestAttr(Attribute.GENERIC_INSTANTIATED) ||
                fnKind == FuncKind.CLASS_CONSTRUCTOR || fnKind == FuncKind.PRIMAL_CLASS_CONSTRUCTOR ||
                fnKind == FuncKind.STRUCT_CONSTRUCTOR || fnKind == FuncKind.PRIMAL_STRUCT_CONSTRUCTOR ||
                fnKind == FuncKind.FINALIZER) {
                return
            }
            if (!IsDirectNonGenericClassFieldAccess(expr)) {
                return
            }
        } else {
            return
        }
        // Require a direct 2-index field GEP (`gep %ObjLayout.X, %obj, 0, fieldIdx`)
        // so fields nested inside embedded structs (which may hold zeroValue<S>())
        // are never tagged.
        if (slotAddress.isNull() || unsafe { LLVMIsAGetElementPtrInst(slotAddress) }.isNull() ||
            unsafe { LLVMGetNumOperands(slotAddress) } != 3) {
            return
        }
        let payload = cgMod.GetArenaCGType(stripped).GetSize() ?? 0
        if (payload <= 0) { return }
        let derefBytes = RuntimeLayout.ObjectHeaderSize + UInt64(payload)
        let bytesVal = unsafe { LLVMConstInt(LLVMInt64TypeInContext(GetLLVMContext().raw), derefBytes, 0) }
        let md = LLVMCreateMDTuple(GetLLVMContext(), LLVMValueToMetadata(bytesVal))
        LLVMSetInstructionMetadata(GetLLVMContext(), loaded, "cj.deref", md)
    }

    // Tag plain scalar loads of immutable (`let` / `const`) direct fields on heap
    // class instances outside constructors and finalizers with `!cj.final !{}`.
    // Reference fields (addrspace(1) GC pointers) are intentionally excluded so
    // ZGC load barriers and safepoint relocation invariants are never altered.
    private func TryAttachClassFinalFieldMetadata(loaded: LLVMValueRef, slotAddress: LLVMValueRef,
        originalType: ArenaTypeRef): Unit {
        let options = GetCGContext().GetCompileOptions()
        if (options.mock == MockMode.ON || options.enableCompileTest || options.exportForTest) {
            return
        }
        if (loaded.isNull() || unsafe { LLVMIsALoadInst(loaded) }.isNull()) { return }
        if (unsafe { LLVMGetVolatile(loaded) } != 0 || unsafe { LLVMGetOrdering(loaded) } != 0) { return }
        if (!(originalType.IsInteger() || originalType.IsFloat() ||
            originalType.IsBoolean() || originalType.IsRune())) {
            return
        }
        let loadedTy = unsafe { LLVMTypeOf(loaded) }
        if (loadedTy.isNull()) { return }
        let loadedKind = unsafe { LLVMGetTypeKind(loadedTy) }
        // LLVMTypeKind: Half=1, Float=2, Double=3, Integer=8, BFloat=18
        if (loadedKind != BUILDER_LLVM_INTEGER_TYPE_KIND &&
            loadedKind != 1 && loadedKind != 2 && loadedKind != 3 && loadedKind != 18) {
            return
        }
        if (slotAddress.isNull() || GetPointerAddressSpace(slotAddress) != Some(1u32) ||
            unsafe { LLVMIsAGetElementPtrInst(slotAddress) }.isNull()) {
            return
        }
        let expr = chirExpr ?? return ()
        let fn = expr.TopLevelFunc()
        let fnKind = fn.GetFuncKind()
        if (fnKind == FuncKind.CLASS_CONSTRUCTOR || fnKind == FuncKind.PRIMAL_CLASS_CONSTRUCTOR ||
            fnKind == FuncKind.STRUCT_CONSTRUCTOR || fnKind == FuncKind.PRIMAL_STRUCT_CONSTRUCTOR ||
            fnKind == FuncKind.FINALIZER) {
            return
        }
        let (baseVal, path) = if (expr.Kind() == ExprKind.LOAD) {
            let localVar = expr.Operand(0).AsLocalVar() ?? return ()
            let defExpr = localVar.DefExpr() ?? return ()
            if (defExpr.Kind() != ExprKind.GET_ELEMENT_REF) { return }
            (defExpr.Operand(0), defExpr.IndexPath())
        } else if (expr.Kind() == ExprKind.FIELD) {
            (expr.Operand(0), expr.IndexPath())
        } else {
            return
        }
        if (path.size != 1) { return }
        let baseTy = (baseVal.GetType() ?? return ()).StripAllRefs()
        if (!baseTy.IsClass() || baseTy.IsAutoEnv()) { return }
        let classDef = baseTy.GetClassDef()
        if (classDef.IsInterface() ||
            classDef.TestAttr(Attribute.JAVA_FOREIGN) || classDef.TestAttr(Attribute.JAVA_EXPORT) ||
            classDef.TestAttr(Attribute.OBJ_C_FOREIGN) || classDef.TestAttr(Attribute.OBJ_C_EXPORT)) {
            return
        }
        let fieldIndex = Int64(path[0])
        let allFields = classDef.GetAllInstanceVars()
        if (fieldIndex < 0 || fieldIndex >= allFields.size) { return }
        let field = allFields[fieldIndex]
        if (!field.TestAttr(Attribute.READONLY) && !field.TestAttr(Attribute.CONST)) { return }
        LLVMSetInstructionMetadata(GetLLVMContext(), loaded, "cj.final", GetCGContext().GetEmptyMDTuple())
    }

    // ArrayList<T>.mySize is always a nonnegative Int64 (`[0, Int64.Max]`),
    // including zero-initialized storage before init completes.
    private func TryAttachArrayListSizeRange(loaded: LLVMValueRef): Unit {
        if (loaded.isNull() || unsafe { LLVMIsALoadInst(loaded) }.isNull()) { return }
        let i64Type = unsafe { LLVMInt64TypeInContext(GetLLVMContext().raw) }
        if (unsafe { LLVMTypeOf(loaded) }.toUIntNative() != i64Type.toUIntNative()) { return }
        let expr = chirExpr ?? return ()
        let (baseVal, path) = if (expr.Kind() == ExprKind.LOAD) {
            let localVar = expr.Operand(0).AsLocalVar() ?? return ()
            let defExpr = localVar.DefExpr() ?? return ()
            if (defExpr.Kind() != ExprKind.GET_ELEMENT_REF) { return }
            (defExpr.Operand(0), defExpr.IndexPath())
        } else {
            return
        }
        if (path.size != 1) { return }
        let baseTy = (baseVal.GetType() ?? return ()).StripAllRefs()
        if (!baseTy.IsClass() || baseTy.IsAutoEnv()) { return }
        let classDef = baseTy.GetClassDef()
        if (classDef.GetPackageName() != "std.collection" || classDef.GetSrcCodeIdentifier() != "ArrayList") {
            return
        }
        let fieldIndex = Int64(path[0])
        let allFields = classDef.GetAllInstanceVars()
        if (fieldIndex < 0 || fieldIndex >= allFields.size) { return }
        if (allFields[fieldIndex].name != "mySize") { return }
        LLVMSetInstructionMetadata(GetLLVMContext(), loaded, "range", GetCGContext().GetArrayLengthRange())
    }

    private func IsDirectNonGenericClassFieldAccess(expr: ArenaExpr): Bool {
        let (baseVal, pathLen) = if (expr.Kind() == ExprKind.LOAD) {
            let localVar = expr.Operand(0).AsLocalVar() ?? return false
            let defExpr = localVar.DefExpr() ?? return false
            if (defExpr.Kind() != ExprKind.GET_ELEMENT_REF) { return false }
            (defExpr.Operand(0), defExpr.IndexPath().size)
        } else if (expr.Kind() == ExprKind.FIELD) {
            (expr.Operand(0), expr.IndexPath().size)
        } else {
            return false
        }
        if (pathLen != 1) { return false }
        let baseTy = (baseVal.GetType() ?? return false).StripAllRefs()
        return baseTy.IsClass() && !baseTy.IsAutoEnv() && baseTy.GetTypeArgs().isEmpty() &&
            baseTy.GetClassDef().GetGenericTypeParams().isEmpty() && !baseTy.GetClassDef().IsInterface()
    }

    private func IsCurrentLoadCTypeAggregate(): Bool {
        if (let Some(currentExpr) <- chirExpr) {
            if (let Some(result) <- currentExpr.Result()) {
                if (let Some(resultType) <- result.GetType()) {
                    return DeRef(resultType).SatisfyCType()
                }
            }
        }
        return false
    }

    internal func SetInsertPointToAllocas(currentFunction: LLVMValueRef): Unit {
        var entryBlock = unsafe { LLVMGetEntryBasicBlock(currentFunction) }
        if (!IsBasicBlockNamedAllocas(entryBlock)) {
            let allocaBlock = CreateEntryBasicBlock(currentFunction, "allocas")
            SetInsertPoint(allocaBlock)
            let savedLocation = unsafe { LLVMGetCurrentDebugLocation2(builder.raw) }
            unsafe { LLVMSetCurrentDebugLocation2(builder.raw, LLVMNullMetadata()) }
            CreateBr(entryBlock)
            unsafe { LLVMSetCurrentDebugLocation2(builder.raw, savedLocation) }
            entryBlock = allocaBlock
        }
        let terminator = unsafe { LLVMGetBasicBlockTerminator(entryBlock) }
        CJC_ASSERT(!terminator.isNull())
        SetInsertPointBefore(terminator)
    }

    internal func RestoreInsertPoint(block: LLVMBasicBlockRef, insertPoint: LLVMValueRef): Unit {
        if (insertPoint.isNull()) {
            unsafe { LLVMPositionBuilderAtEnd(builder.raw, block) }
        } else {
            unsafe { LLVMPositionBuilderBefore(builder.raw, insertPoint) }
        }
    }

    public func SetInsertPoint(block: LLVMBasicBlockRef): Unit {
        if (block.isNull()) {
            ClearInsertionPoint()
            return
        }
        unsafe { LLVMPositionBuilderAtEnd(builder.raw, block) }
    }

    public func SetInsertPoint(block: LLVMBasicBlockRef, insertPoint: LLVMValueRef): Unit {
        RestoreInsertPoint(block, insertPoint)
    }

    // Position for a phi in a block that already has instructions. Debug
    // records belong to the instruction they precede, and a phi may not follow
    // them, so SetInsertPointBefore is only valid here when inst is a phi.
    public func SetInsertPointForPHI(block: LLVMBasicBlockRef): Unit {
        let first = unsafe { LLVMGetFirstInstruction(block) }
        if (first.isNull()) {
            SetInsertPoint(block)
        } else {
            unsafe { LLVMPositionBuilderBeforeInstrAndDbgRecords(builder.raw, first) }
        }
    }

    public func GetInsertBlock(): LLVMBasicBlockRef {
        return unsafe { LLVMGetInsertBlock(builder.raw) }
    }

    public func GetInsertFunction(): LLVMValueRef {
        let block = GetInsertBlock()
        if (block.isNull()) {
            return LLVMNullValue()
        }
        return unsafe { LLVMGetBasicBlockParent(block) }
    }

    public func SetInsertPointBefore(inst: LLVMValueRef): Unit {
        if (inst.isNull()) {
            ClearInsertionPoint()
            return
        }
        unsafe { LLVMPositionBuilderBefore(builder.raw, inst) }
    }

    public func SetInsertPointForPreparingTypeInfo(): Unit {
        let currentBlock = GetInsertBlock()
        if (currentBlock.isNull()) {
            return
        }
        let currentFunction = unsafe { LLVMGetBasicBlockParent(currentBlock) }
        if (currentFunction.isNull()) {
            return
        }
        let firstBlock = unsafe { LLVMGetFirstBasicBlock(currentFunction) }
        if (firstBlock.isNull()) {
            return
        }
        let prepBlock = if (IsBasicBlockNamed(firstBlock, "prepTi")) {
            firstBlock
        } else if (IsBasicBlockNamed(firstBlock, "allocas")) {
            FindOrCreatePrepTiAfterAllocas(currentFunction, firstBlock)
        } else {
            let created = CreateEntryBasicBlock(currentFunction, "prepTi")
            SetInsertPoint(created)
            CreateBr(firstBlock)
            created
        }
        let terminator = unsafe { LLVMGetBasicBlockTerminator(prepBlock) }
        if (terminator.isNull()) {
            SetInsertPoint(prepBlock)
        } else {
            SetInsertPointBefore(terminator)
        }
    }

    public func ClearInsertionPoint(): Unit {
        unsafe { LLVMClearInsertionPosition(builder.raw) }
    }

    public func CallGCReadGenericPayload(dest: LLVMValueRef, object: LLVMValueRef,
        size: LLVMValueRef): LLVMValueRef {
        if ((GetPointerAddressSpace(dest) ?? 1u32) != 0u32) {
            InternalError("generic payload destination must be an addrspace(0) pointer")
            return LLVMNullValue()
        }
        if ((GetPointerAddressSpace(object) ?? 0u32) != 1u32) {
            InternalError("generic payload object must be an addrspace(1) pointer")
            return LLVMNullValue()
        }
        let i8Type = unsafe { LLVMInt8TypeInContext(GetLLVMContext().raw) }
        let destType = unsafe { LLVMPointerType(i8Type, 0u32) }
        let objectType = unsafe { LLVMPointerType(i8Type, 1u32) }
        let sizeType = unsafe { LLVMInt32TypeInContext(GetLLVMContext().raw) }
        let functionType = MakeFunctionType(unsafe { LLVMVoidTypeInContext(GetLLVMContext().raw) },
            ArrayList<LLVMTypeRef>([destType, objectType, sizeType]))
        let function = cgMod.GetOrInsertFunction(GCREAD_GENERIC_PAYLOAD_INTRINSIC_NAME, functionType)
        let args = ArrayList<LLVMValueRef>()
        args.add(CreatePointerCast(dest, destType, name: "gcread.generic.payload.dest"))
        args.add(CreatePointerCast(object, objectType, name: "gcread.generic.payload.object"))
        args.add(CreateZExtOrTrunc(size, sizeType, name: "gcread.generic.payload.size"))
        CheckNoReadBarrierRec()
        return CreateCall(function, functionType, args)
    }

    private func IsBasicBlockNamedAllocas(block: LLVMBasicBlockRef): Bool {
        if (block.isNull()) {
            return false
        }
        let blockName = unsafe { LLVMGetBasicBlockName(block) }
        if (blockName.isNull()) {
            return false
        }
        return unsafe { strcmp(blockName, ALLOCAS_CSTRING) } == 0
    }

    private func IsBasicBlockNamed(block: LLVMBasicBlockRef, name: String): Bool {
        if (block.isNull()) {
            return false
        }
        let blockName = unsafe { LLVMGetBasicBlockName(block) }
        if (blockName.isNull()) {
            return false
        }
        var result = false
        try (nameCString = unsafe { LibC.mallocCString(name) }.asResource()) {
            result = unsafe { strcmp(blockName, nameCString.value) } == 0
        }
        return result
    }

    private func FindOrCreatePrepTiAfterAllocas(parentFunction: LLVMValueRef,
        allocasBlock: LLVMBasicBlockRef): LLVMBasicBlockRef {
        let nextBlock = unsafe { LLVMGetNextBasicBlock(allocasBlock) }
        if (!nextBlock.isNull() && IsBasicBlockNamed(nextBlock, "prepTi")) {
            return nextBlock
        }
        let oldEntry = if (nextBlock.isNull()) {
            unsafe { LLVMGetEntryBasicBlock(parentFunction) }
        } else {
            nextBlock
        }
        let created = CreateEntryBasicBlock(parentFunction, "prepTi")
        unsafe { LLVMMoveBasicBlockAfter(created, allocasBlock) }
        let terminator = unsafe { LLVMGetBasicBlockTerminator(allocasBlock) }
        CJC_ASSERT(!terminator.isNull())
        unsafe { LLVMSetSuccessor(terminator, 0u32, created) }
        SetInsertPoint(created)
        if (!oldEntry.isNull()) {
            CreateBr(oldEntry)
        }
        return created
    }
}
