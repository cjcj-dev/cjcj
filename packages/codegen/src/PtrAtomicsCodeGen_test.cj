package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{ARENA_LOCAL, Attribute, ChirArenaPackage, DebugLocation, ExprKind, IntrinsicKind, Position}
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, OSType, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private let ptrAtomicsFixtureName = "ptr_atomics_codegen_test"

private func PtrAtomicsLoc(line: UInt32): DebugLocation {
    return DebugLocation("/fixture/ptr_atomics.cj", 1u32, Position(line, 1u32), Position(line, 20u32),
        scopeInfo: ArrayList<Int64>([0, 1]))
}

private func EmitPtrAtomicsIR(pkg: ChirArenaPackage, functions: Array<ArenaFunction>,
    diag!: Option<DiagnosticEngine> = None, arch!: ArchType = ArchType.X86_64): String {
    let arena = FrozenPackage(pkg)
    let options = GlobalOptions()
    options.target = TripleInfo()
    options.target.arch = arch
    if (arch == ArchType.WASM32) { options.target.os = OSType.WASI }
    options.optimizationLevel = OptimizationLevel.O0
    let engine = diag ?? DiagnosticEngine()
    let context = TestCodeGenContext(arena, options, false, engine)
    let part = SubCHIRPackage(1)
    for (fn in context.arenaDeclarations.GetGlobalFunctions()) {
        if (GetExecutableArenaBody(arena, fn).isSome()) { part.AddFunction(fn) }
    }
    let mod = CGModule(part, context)
    try {
        for (fn in functions) {
            EmitFunctionIR(mod, fn)
        }
        let llvm = mod.GetLLVMModule().getOrThrow()
        let verified = VerifyModule(llvm)
        if (!verified.ok) { throw IllegalStateException(verified.message) }
        return llvm.PrintToString()
    } finally {
        mod.Clear()
        context.Clear()
    }
}

private func EmitTupleField(entry: CGBlock, ty: ArenaTypeRef, base: CGOperand, idx: UInt64): CGOperand {
    let body = entry.group.body
    let value = body.CreateValue(ARENA_LOCAL, ty.id)
    let expr = body.AppendExpr(entry.id, ExprKind.FIELD, [base.value], result: value, payload: [idx])
    return CGOperand(body, value, expr: expr)
}

@Test
public class PtrAtomicsCodeGenTest {
    @TestCase
    public func StdSyncPrimitiveAtomicsEmitByteAlignmentAndRequestedOrderings(): Unit {
        let c = CGFixture(ptrAtomicsFixtureName)
        let pkg = c.pkg
        let i32 = c.GetInt32Ty()
        let i64 = c.GetInt64Ty()
        let boolTy = c.GetBoolTy()
        let unit = c.GetUnitTy()

        let atomic64 = c.CreateClassDef(ptrAtomicsFixtureName, "AtomicI64Box")
        pkg.definitions.add(atomic64.id)
        atomic64.AddField("value", i64)
        let atomic64Ty = c.GetClassTy(atomic64, ArrayList<ArenaTypeRef>())
        atomic64.SetType(atomic64Ty)
        let atomic64Ref = c.GetRefTy(atomic64Ty)

        let atomic32 = c.CreateClassDef(ptrAtomicsFixtureName, "AtomicI32Box")
        pkg.definitions.add(atomic32.id)
        atomic32.AddField("value", i32)
        let atomic32Ty = c.GetClassTy(atomic32, ArrayList<ArenaTypeRef>())
        atomic32.SetType(atomic32Ty)
        let atomic32Ref = c.GetRefTy(atomic32Ty)

        let fn = c.CreateFunction(
            c.GetFuncTy(ArrayList<ArenaTypeRef>([atomic64Ref, atomic32Ref, i64, i32]), i64),
            "std_sync_atomic_order_and_align", packageName: ptrAtomicsFixtureName)
        let box64 = fn.Param(atomic64Ref, PtrAtomicsLoc(1))
        let box32 = fn.Param(atomic32Ref, PtrAtomicsLoc(1))
        let val64 = fn.Param(i64, PtrAtomicsLoc(1))
        let val32 = fn.Param(i32, PtrAtomicsLoc(1))

        let group = CGGroup(fn)
        let entry = group.Block()
        let slot = entry.Allocate(c.GetRefTy(i64), i64)
        slot.ReturnSlot()

        // C11 orderings: 0=Relaxed, 2=Acquire, 3=Release, 4=AcqRel, 5=SeqCst
        let ordRelaxed = entry.Constant(i32, 0u64)
        let ordAcquire = entry.Constant(i32, 2u64)
        let ordRelease = entry.Constant(i32, 3u64)
        let ordAcqRel = entry.Constant(i32, 4u64)
        let ordSeqCst = entry.Constant(i32, 5u64)

        let l64 = entry.Intrinsic(i64, IntrinsicKind.ATOMIC_LOAD, args: [box64, ordAcquire], inst: [atomic64Ty, i64])
        entry.Intrinsic(unit, IntrinsicKind.ATOMIC_STORE, args: [box64, val64, ordRelease], inst: [atomic64Ty, i64])
        let l32 = entry.Intrinsic(i32, IntrinsicKind.ATOMIC_LOAD, args: [box32, ordRelaxed], inst: [atomic32Ty, i32])
        entry.Intrinsic(unit, IntrinsicKind.ATOMIC_STORE, args: [box32, val32, ordSeqCst], inst: [atomic32Ty, i32])
        let _ = entry.Intrinsic(i64, IntrinsicKind.ATOMIC_FETCH_ADD, args: [box64, val64, ordAcqRel],
            inst: [atomic64Ty, i64])
        let _ = entry.Intrinsic(boolTy, IntrinsicKind.ATOMIC_COMPARE_AND_SWAP,
            args: [box32, l32, val32, ordAcqRel, ordAcquire], inst: [atomic32Ty, i32])
        entry.Store(l64, slot)
        entry.Exit()

        let ir = EmitPtrAtomicsIR(pkg, [fn])
        let body = ir.split("@std_sync_atomic_order_and_align(")[1].split("\n}")[0]

        // Bug 1 regression guard: MUST emit byte alignment (align 8 / align 4), NEVER bit-width (align 64 / align 32)!
        @Expect(body.contains("load atomic i64, ptr addrspace(1) %atomic.field acquire, align 8"), true)
        @Expect(body.contains("store atomic i64 %2, ptr addrspace(1) %atomic.field2 release, align 8"), true)
        @Expect(body.contains("load atomic i32, ptr addrspace(1) %atomic.field4 monotonic, align 4"), true)
        @Expect(body.contains("store atomic i32 %3, ptr addrspace(1) %atomic.field6 seq_cst, align 4"), true)
        @Expect(body.contains("align 64"), false)
        @Expect(body.contains("align 32"), false)

        // Bug 2 regression guard: MUST respect passed C11 orderings, NOT hardcode seq_cst!
        @Expect(body.contains("atomicrmw add ptr addrspace(1) %atomic.field8, i64 %2 acq_rel, align 8"), true)
        @Expect(body.contains("cmpxchg ptr addrspace(1) %atomic.field10, i32"), true)
        @Expect(body.contains("acq_rel acquire, align 4"), true)
    }

    @TestCase
    public func RawPointerAtomicsEmitAllOrderingsByteAlignWeakAndTupleCas(): Unit {
        let c = CGFixture(ptrAtomicsFixtureName)
        let pkg = c.pkg
        let i32 = c.GetInt32Ty()
        let u64 = c.GetUInt64Ty()
        let u32 = c.GetUInt32Ty()
        let u8 = c.GetUInt8Ty()
        let boolTy = c.GetBoolTy()
        let unit = c.GetUnitTy()
        let ptrU64 = c.GetCPointerTy(u64)
        let ptrU32 = c.GetCPointerTy(u32)
        let ptrBool = c.GetCPointerTy(boolTy)
        let ptrPtr = c.GetCPointerTy(c.GetCPointerTy(u8))
        let casPairTy = c.GetTupleTy(ArrayList<ArenaTypeRef>([u64, boolTy]))

        let fn = c.CreateFunction(
            c.GetFuncTy(ArrayList<ArenaTypeRef>([ptrU64, ptrU32, ptrBool, ptrPtr, u64, u32]), u64),
            "raw_ptr_atomics_all", packageName: ptrAtomicsFixtureName)
        fn.EnableAttr(Attribute.NO_HEAP_ALLOC)
        fn.EnableAttr(Attribute.NO_STACK_GROW)
        fn.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)

        let p64 = fn.Param(ptrU64, PtrAtomicsLoc(10))
        let p32 = fn.Param(ptrU32, PtrAtomicsLoc(10))
        let pBool = fn.Param(ptrBool, PtrAtomicsLoc(10))
        let pPtr = fn.Param(ptrPtr, PtrAtomicsLoc(10))
        let v64 = fn.Param(u64, PtrAtomicsLoc(10))
        let v32 = fn.Param(u32, PtrAtomicsLoc(10))

        let group = CGGroup(fn)
        let entry = group.Block()
        let slot = entry.Allocate(c.GetRefTy(u64), u64)
        slot.ReturnSlot()

        let ordRelaxed = entry.Constant(i32, 0u64)
        let ordAcquire = entry.Constant(i32, 2u64)
        let ordRelease = entry.Constant(i32, 3u64)
        let ordAcqRel = entry.Constant(i32, 4u64)
        let ordSeqCst = entry.Constant(i32, 5u64)
        let bTrue = entry.BoolConstant(true)
        let bFalse = entry.BoolConstant(false)

        // Load / Store across widths and orderings
        let l64 = entry.Intrinsic(u64, IntrinsicKind.PTR_ATOMIC_LOAD, args: [p64, ordAcquire], inst: [u64])
        entry.Intrinsic(unit, IntrinsicKind.PTR_ATOMIC_STORE, args: [p64, v64, ordRelease], inst: [u64])
        let _ = entry.Intrinsic(u32, IntrinsicKind.PTR_ATOMIC_LOAD, args: [p32, ordRelaxed], inst: [u32])
        entry.Intrinsic(unit, IntrinsicKind.PTR_ATOMIC_STORE, args: [p32, v32, ordSeqCst], inst: [u32])

        // All RMW ops
        let _ = entry.Intrinsic(u64, IntrinsicKind.PTR_ATOMIC_SWAP, args: [p64, v64, ordAcqRel], inst: [u64])
        let _ = entry.Intrinsic(u64, IntrinsicKind.PTR_ATOMIC_FETCH_ADD, args: [p64, v64, ordRelaxed], inst: [u64])
        let _ = entry.Intrinsic(u64, IntrinsicKind.PTR_ATOMIC_FETCH_SUB, args: [p64, v64, ordAcquire], inst: [u64])
        let _ = entry.Intrinsic(u32, IntrinsicKind.PTR_ATOMIC_FETCH_AND, args: [p32, v32, ordRelease], inst: [u32])
        let _ = entry.Intrinsic(u32, IntrinsicKind.PTR_ATOMIC_FETCH_OR, args: [p32, v32, ordAcqRel], inst: [u32])
        let _ = entry.Intrinsic(u32, IntrinsicKind.PTR_ATOMIC_FETCH_XOR, args: [p32, v32, ordSeqCst], inst: [u32])

        // Strong CAS, Weak CAS, Strong CAS returning (T, Bool), Weak CAS returning (T, Bool)
        let _ = entry.Intrinsic(boolTy, IntrinsicKind.PTR_ATOMIC_CAS,
            args: [p64, l64, v64, ordAcqRel, ordAcquire], inst: [u64])
        let _ = entry.Intrinsic(boolTy, IntrinsicKind.PTR_ATOMIC_CAS_WEAK,
            args: [p32, v32, v32, ordRelease, ordRelaxed], inst: [u32])
        let pairStrong = entry.Intrinsic(casPairTy, IntrinsicKind.PTR_ATOMIC_CAS_VAL,
            args: [p64, l64, v64, ordSeqCst, ordAcquire], inst: [u64])
        let pairWeak = entry.Intrinsic(casPairTy, IntrinsicKind.PTR_ATOMIC_CAS_WEAK_VAL,
            args: [p64, l64, v64, ordAcqRel, ordRelaxed], inst: [u64])
        let oldStrong = EmitTupleField(entry, u64, pairStrong, 0u64)
        let _ = EmitTupleField(entry, boolTy, pairWeak, 1u64)

        // CPointer<Bool> atomics (must widen i1 -> i8 with align 1 to satisfy LLVM atomic verifier)
        let _ = entry.Intrinsic(boolTy, IntrinsicKind.PTR_ATOMIC_LOAD, args: [pBool, ordAcquire], inst: [boolTy])
        entry.Intrinsic(unit, IntrinsicKind.PTR_ATOMIC_STORE, args: [pBool, bTrue, ordRelease], inst: [boolTy])
        let _ = entry.Intrinsic(boolTy, IntrinsicKind.PTR_ATOMIC_CAS,
            args: [pBool, bFalse, bTrue, ordAcqRel, ordAcquire], inst: [boolTy])

        // CPointer<CPointer<UInt8>> pointer-width atomics (align 8 on x86_64)
        let curPtr = entry.Intrinsic(c.GetCPointerTy(u8), IntrinsicKind.PTR_ATOMIC_LOAD,
            args: [pPtr, ordAcquire], inst: [c.GetCPointerTy(u8)])
        let _ = entry.Intrinsic(boolTy, IntrinsicKind.PTR_ATOMIC_CAS,
            args: [pPtr, curPtr, curPtr, ordAcqRel, ordAcquire], inst: [c.GetCPointerTy(u8)])

        entry.Store(oldStrong, slot)
        entry.Exit()

        let diag = DiagnosticEngine()
        let ir = EmitPtrAtomicsIR(pkg, [fn], diag: Some(diag))
        @Expect(diag.GetErrorCount(), 0)
        let body = ir.split("@raw_ptr_atomics_all(")[1].split("\n}")[0]

        // Zero heap allocations and zero bit-width alignments
        @Expect(body.contains("llvm.cj.malloc"), false)
        @Expect(body.contains("align 64"), false)
        @Expect(body.contains("align 32"), false)

        // Exact loads/stores
        @Expect(body.contains("load atomic i64, ptr %0 acquire, align 8"), true)
        @Expect(body.contains("store atomic i64 %4, ptr %0 release, align 8"), true)
        @Expect(body.contains("load atomic i32, ptr %1 monotonic, align 4"), true)
        @Expect(body.contains("store atomic i32 %5, ptr %1 seq_cst, align 4"), true)

        // Exact RMW ops with all 5 distinct orderings
        @Expect(body.contains("atomicrmw xchg ptr %0, i64 %4 acq_rel, align 8"), true)
        @Expect(body.contains("atomicrmw add ptr %0, i64 %4 monotonic, align 8"), true)
        @Expect(body.contains("atomicrmw sub ptr %0, i64 %4 acquire, align 8"), true)
        @Expect(body.contains("atomicrmw and ptr %1, i32 %5 release, align 4"), true)
        @Expect(body.contains("atomicrmw or ptr %1, i32 %5 acq_rel, align 4"), true)
        @Expect(body.contains("atomicrmw xor ptr %1, i32 %5 seq_cst, align 4"), true)

        // Strong & weak cmpxchg with distinct success/failure orderings
        @Expect(body.contains("cmpxchg ptr %0, i64"), true)
        @Expect(body.contains("acq_rel acquire, align 8"), true)
        @Expect(body.contains("cmpxchg weak ptr %1, i32 %5, i32 %5 release monotonic, align 4"), true)
        @Expect(body.contains("seq_cst acquire, align 8"), true)
        @Expect(body.contains("cmpxchg weak ptr %0, i64"), true)
        @Expect(body.contains("acq_rel monotonic, align 8"), true)

        // Bool i8 atomic storage & pointer atomic
        @Expect(body.contains("load atomic i8, ptr %2 acquire, align 1"), true)
        @Expect(body.contains("store atomic i8 1, ptr %2 release, align 1"), true)
        @Expect(body.contains("cmpxchg ptr %2, i8 0, i8 1 acq_rel acquire, align 1"), true)
        @Expect(body.contains("load atomic ptr, ptr %3 acquire, align 8"), true)
        @Expect(body.contains("cmpxchg ptr %3, ptr"), true)
    }

    @TestCase
    public func wasmPointerArithmeticAndAtomicsUseOneTargetWord(): Unit {
        let c = CGFixture(ptrAtomicsFixtureName)
        let ptr = c.GetCPointerTy(c.GetInt32Ty())
        let cell = c.GetCPointerTy(ptr)
        let index = c.GetInt64Ty()
        let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([cell, index]), ptr),
            "pointer_arithmetic", packageName: ptrAtomicsFixtureName)
        let base = fn.Param(cell, PtrAtomicsLoc(10))
        let offset = fn.Param(index, PtrAtomicsLoc(10))
        let entry = CGGroup(fn).Block()
        let slot = entry.Allocate(c.GetRefTy(ptr), ptr)
        slot.ReturnSlot()
        let next = entry.Intrinsic(cell, IntrinsicKind.CPOINTER_ADD, args: [base, offset], inst: [ptr])
        let order = entry.Constant(c.GetInt32Ty(), 2u64)
        let loaded = entry.Intrinsic(ptr, IntrinsicKind.PTR_ATOMIC_LOAD, args: [next, order], inst: [ptr])
        entry.Store(loaded, slot)
        entry.Exit()
        let text = EmitPtrAtomicsIR(c.pkg, [fn], arch: ArchType.WASM32)
        @Expect(text.contains("ptrtoint ptr %0 to i32"))
        @Expect(text.contains("trunc i64 %1 to i32"))
        @Expect(text.contains("mul i32"))
        @Expect(text.contains("inttoptr i32"))
        @Expect(text.contains("acquire, align 4"))
    }

    @TestCase
    public func wasmGenericAndAlignedPointerAccessUsesNativeOffsets(): Unit {
        let c = CGFixture(ptrAtomicsFixtureName)
        let t = c.GetGenericTy("T")
        let generic = c.GetCPointerTy(t)
        let pair = c.GetVArrayTy(c.GetInt32Ty(), 2u64)
        let pairs = c.GetCPointerTy(pair)
        let index = c.GetInt64Ty()
        let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([generic, pairs, index]), c.GetVoidTy()),
            "pointer_copy", packageName: c.pkg.name, genericTypeParams: ArrayList<ArenaTypeRef>([t]))
        let base = fn.Param(generic, PtrAtomicsLoc(10))
        let aligned = fn.Param(pairs, PtrAtomicsLoc(10))
        let offset = fn.Param(index, PtrAtomicsLoc(10))
        let entry = CGGroup(fn).Block()
        entry.Intrinsic(c.GetUIntNativeTy(), IntrinsicKind.ALIGN_OF, inst: [t])
        let item = entry.Intrinsic(t, IntrinsicKind.CPOINTER_READ, args: [base, offset], inst: [t])
        entry.Intrinsic(c.GetUnitTy(), IntrinsicKind.CPOINTER_WRITE, args: [base, offset, item], inst: [t])
        let value = entry.Intrinsic(pair, IntrinsicKind.PTR_READ_ALIGNED, args: [aligned, offset], inst: [pair])
        entry.Intrinsic(c.GetUnitTy(), IntrinsicKind.PTR_WRITE_ALIGNED, args: [aligned, offset, value], inst: [pair])
        entry.Exit()
        let text = EmitPtrAtomicsIR(c.pkg, [fn], arch: ArchType.WASM32)
        @Expect(text.contains("phi i32 [ 4, %get_ref_align"))
        @Expect(text.contains("ptr.read.offset = mul i32"))
        @Expect(text.contains("ptr.write.offset = mul i32"))
        @Expect(text.contains("@llvm.memcpy.p0.p0.i32("))
        @Expect(!text.contains("@llvm.memcpy.p0.p0.i64("))
    }

    @TestCase
    public func wasmGenericAtomicOptionBoxesOneReference(): Unit {
        let c = CGFixture(ptrAtomicsFixtureName)
        let t = c.GetGenericTy("T")
        let opt = c.CreateEnumDef(c.pkg.name, "Maybe")
        opt.AddGenericTypeParam(t)
        opt.EnableAttr(Attribute.GENERIC)
        let maybe = c.GetEnumTy(opt, ArrayList<ArenaTypeRef>([t]))
        opt.SetType(maybe)
        opt.AddCtor("Some", ArrayList<ArenaTypeRef>([t]))
        opt.AddCtor("None", ArrayList<ArenaTypeRef>())
        c.pkg.definitions.add(opt.id)
        let box = c.CreateClassDef(c.pkg.name, "AtomicBox")
        let boxTy = c.GetClassTy(box, ArrayList<ArenaTypeRef>())
        box.SetType(boxTy)
        box.AddField("value", maybe)
        c.pkg.definitions.add(box.id)
        let ref = c.GetRefTy(boxTy)
        let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([ref]), c.GetVoidTy()),
            "load_option", packageName: c.pkg.name, genericTypeParams: ArrayList<ArenaTypeRef>([t]))
        let obj = fn.Param(ref, PtrAtomicsLoc(10))
        let entry = CGGroup(fn).Block()
        let order = entry.Constant(c.GetInt32Ty(), 2u64)
        entry.Intrinsic(maybe, IntrinsicKind.ATOMIC_LOAD, args: [obj, order], inst: [boxTy, maybe])
        entry.Exit()
        let text = EmitPtrAtomicsIR(c.pkg, [fn], arch: ArchType.WASM32)
        @Expect(text.split("\n").any({ line => line.contains("call ptr addrspace(1) @llvm.cj.alloca.generic(") &&
            line.contains(", i32 4)") }))
    }

    @TestCase
    public func FencesVolatileAlignedReadWriteAndPtrFromAddrEmitExactIR(): Unit {
        let c = CGFixture(ptrAtomicsFixtureName)
        let pkg = c.pkg
        let i32 = c.GetInt32Ty()
        let i64 = c.GetInt64Ty()
        let u64 = c.GetUInt64Ty()
        let u32 = c.GetUInt32Ty()
        let uNative = c.GetUIntNativeTy()
        let unit = c.GetUnitTy()
        let ptrU64 = c.GetCPointerTy(u64)
        let ptrU32 = c.GetCPointerTy(u32)

        let fn = c.CreateFunction(
            c.GetFuncTy(ArrayList<ArenaTypeRef>([uNative, ptrU32, u64, u32]), u64),
            "raw_fences_volatile_aligned_from_addr", packageName: ptrAtomicsFixtureName)
        fn.EnableAttr(Attribute.NO_HEAP_ALLOC)
        fn.EnableAttr(Attribute.NO_STACK_GROW)
        fn.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)

        let rawAddr = fn.Param(uNative, PtrAtomicsLoc(30))
        let p32 = fn.Param(ptrU32, PtrAtomicsLoc(30))
        let v64 = fn.Param(u64, PtrAtomicsLoc(30))
        let v32 = fn.Param(u32, PtrAtomicsLoc(30))

        let group = CGGroup(fn)
        let entry = group.Block()
        let slot = entry.Allocate(c.GetRefTy(u64), u64)
        slot.ReturnSlot()

        let ordRelaxed = entry.Constant(i32, 0u64)
        let ordAcquire = entry.Constant(i32, 2u64)
        let ordRelease = entry.Constant(i32, 3u64)
        let ordAcqRel = entry.Constant(i32, 4u64)
        let ordSeqCst = entry.Constant(i32, 5u64)
        let idx = entry.Constant(i64, 2u64)

        // ptrFromAddr -> inttoptr
        let p64 = entry.Intrinsic(ptrU64, IntrinsicKind.PTR_FROM_ADDR, args: [rawAddr], inst: [u64])

        // Fences (including relaxed no-op)
        entry.Intrinsic(unit, IntrinsicKind.ATOMIC_FENCE, args: [ordRelaxed])
        entry.Intrinsic(unit, IntrinsicKind.ATOMIC_FENCE, args: [ordAcquire])
        entry.Intrinsic(unit, IntrinsicKind.ATOMIC_FENCE, args: [ordRelease])
        entry.Intrinsic(unit, IntrinsicKind.ATOMIC_FENCE, args: [ordAcqRel])
        entry.Intrinsic(unit, IntrinsicKind.ATOMIC_FENCE, args: [ordSeqCst])
        entry.Intrinsic(unit, IntrinsicKind.COMPILER_FENCE, args: [ordRelaxed])
        entry.Intrinsic(unit, IntrinsicKind.COMPILER_FENCE, args: [ordSeqCst])
        entry.Intrinsic(unit, IntrinsicKind.COMPILER_FENCE, args: [ordAcqRel])

        // Volatile read/write
        let vr = entry.Intrinsic(u64, IntrinsicKind.PTR_VOLATILE_READ, args: [p64], inst: [u64])
        entry.Intrinsic(unit, IntrinsicKind.PTR_VOLATILE_WRITE, args: [p64, v64], inst: [u64])

        // Aligned read/write
        let ar64 = entry.Intrinsic(u64, IntrinsicKind.PTR_READ_ALIGNED, args: [p64, idx], inst: [u64])
        entry.Intrinsic(unit, IntrinsicKind.PTR_WRITE_ALIGNED, args: [p64, idx, vr], inst: [u64])
        let _ = entry.Intrinsic(u32, IntrinsicKind.PTR_READ_ALIGNED, args: [p32, idx], inst: [u32])
        entry.Intrinsic(unit, IntrinsicKind.PTR_WRITE_ALIGNED, args: [p32, idx, v32], inst: [u32])

        entry.Store(ar64, slot)
        entry.Exit()

        let diag = DiagnosticEngine()
        let ir = EmitPtrAtomicsIR(pkg, [fn], diag: Some(diag))
        @Expect(diag.GetErrorCount(), 0)
        let body = ir.split("@raw_fences_volatile_aligned_from_addr(")[1].split("\n}")[0]

        @Expect(body.contains("llvm.cj.malloc"), false)
        @Expect(body.contains("inttoptr i64 %0 to ptr"), true)
        @Expect(body.contains("fence acquire"), true)
        @Expect(body.contains("fence release"), true)
        @Expect(body.contains("fence acq_rel"), true)
        @Expect(body.contains("fence seq_cst"), true)
        @Expect(body.contains("fence syncscope(\"singlethread\") seq_cst"), true)
        @Expect(body.contains("fence syncscope(\"singlethread\") acq_rel"), true)
        @Expect(body.contains("fence monotonic"), false)
        @Expect(body.contains("load volatile i64, ptr %ptr.from.addr, align 8"), true)
        @Expect(body.contains("store volatile i64 %2, ptr %ptr.from.addr, align 8"), true)
        @Expect(body.contains("load i64, ptr %ptr.aligned.read.addr, align 8"), true)
        @Expect(body.contains("store i64 %ptr.vread, ptr %ptr.aligned.write.addr, align 8"), true)
        @Expect(body.contains("load i32, ptr %ptr.aligned.read.addr1, align 4"), true)
        @Expect(body.contains("store i32 %3, ptr %ptr.aligned.write.addr3, align 4"), true)
    }

    @TestCase
    public func ReferenceAtomicsDecodeMemoryOrderEnumAndConstantOrderings(): Unit {
        let c = CGFixture(ptrAtomicsFixtureName)
        let pkg = c.pkg
        let i32 = c.GetInt32Ty()
        let boolTy = c.GetBoolTy()
        let unit = c.GetUnitTy()

        // Single-variant empty enum mirroring std.sync.MemoryOrder (%enum.Empty passed by ptr)
        let memOrderDef = c.CreateEnumDef(ptrAtomicsFixtureName, "MemoryOrder")
        pkg.definitions.add(memOrderDef.id)
        let memOrderTy = c.GetEnumTy(memOrderDef, ArrayList<ArenaTypeRef>())
        memOrderDef.SetType(memOrderTy)
        memOrderDef.AddCtor("Default", ArrayList<ArenaTypeRef>())

        // Target reference class
        let targetDef = c.CreateClassDef(ptrAtomicsFixtureName, "RefTarget")
        pkg.definitions.add(targetDef.id)
        let targetTy = c.GetClassTy(targetDef, ArrayList<ArenaTypeRef>())
        targetDef.SetType(targetTy)
        let targetRef = c.GetRefTy(targetTy)

        // Option<RefTarget> (niche reference enum mirroring AtomicOptionReference<T>)
        let optDef = c.CreateEnumDef(ptrAtomicsFixtureName, "OptionRefTarget")
        pkg.definitions.add(optDef.id)
        let optTy = c.GetEnumTy(optDef, ArrayList<ArenaTypeRef>())
        optDef.SetType(optTy)
        optDef.AddCtor("Some", ArrayList<ArenaTypeRef>([targetRef]))
        optDef.AddCtor("None", ArrayList<ArenaTypeRef>())

        // AtomicReference<RefTarget> container
        let atomicRefDef = c.CreateClassDef(ptrAtomicsFixtureName, "AtomicRefBox")
        pkg.definitions.add(atomicRefDef.id)
        atomicRefDef.AddField("value", targetRef)
        let atomicRefTy = c.GetClassTy(atomicRefDef, ArrayList<ArenaTypeRef>())
        atomicRefDef.SetType(atomicRefTy)
        let atomicRefPtr = c.GetRefTy(atomicRefTy)

        // AtomicOptionReference<RefTarget> container
        let atomicOptDef = c.CreateClassDef(ptrAtomicsFixtureName, "AtomicOptRefBox")
        pkg.definitions.add(atomicOptDef.id)
        atomicOptDef.AddField("value", optTy)
        let atomicOptTy = c.GetClassTy(atomicOptDef, ArrayList<ArenaTypeRef>())
        atomicOptDef.SetType(atomicOptTy)
        let atomicOptPtr = c.GetRefTy(atomicOptTy)

        let fn = c.CreateFunction(
            c.GetFuncTy(
                ArrayList<ArenaTypeRef>([atomicRefPtr, atomicOptPtr, targetRef, optTy, memOrderTy]),
                targetRef),
            "std_sync_ref_atomics_memory_order", packageName: ptrAtomicsFixtureName)
        let refBox = fn.Param(atomicRefPtr, PtrAtomicsLoc(50))
        let optBox = fn.Param(atomicOptPtr, PtrAtomicsLoc(50))
        let refVal = fn.Param(targetRef, PtrAtomicsLoc(50))
        let optVal = fn.Param(optTy, PtrAtomicsLoc(50))
        let memOrder = fn.Param(memOrderTy, PtrAtomicsLoc(50))

        let group = CGGroup(fn)
        let entry = group.Block()
        let slot = entry.Allocate(c.GetRefTy(targetRef), targetRef)
        slot.ReturnSlot()

        // 1. AtomicReference with MemoryOrder (%enum.Empty ptr arg) across load/store/swap/cas
        let loadedRef = entry.Intrinsic(targetRef, IntrinsicKind.ATOMIC_LOAD,
            args: [refBox, memOrder], inst: [atomicRefTy, targetRef])
        entry.Intrinsic(unit, IntrinsicKind.ATOMIC_STORE,
            args: [refBox, refVal, memOrder], inst: [atomicRefTy, targetRef])
        let swappedRef = entry.Intrinsic(targetRef, IntrinsicKind.ATOMIC_SWAP,
            args: [refBox, refVal, memOrder], inst: [atomicRefTy, targetRef])
        let _ = entry.Intrinsic(boolTy, IntrinsicKind.ATOMIC_COMPARE_AND_SWAP,
            args: [refBox, loadedRef, swappedRef, memOrder, memOrder], inst: [atomicRefTy, targetRef])

        // 2. AtomicOptionReference with MemoryOrder (%enum.Empty ptr arg) across load/store/swap/cas
        let loadedOpt = entry.Intrinsic(optTy, IntrinsicKind.ATOMIC_LOAD,
            args: [optBox, memOrder], inst: [atomicOptTy, optTy])
        entry.Intrinsic(unit, IntrinsicKind.ATOMIC_STORE,
            args: [optBox, optVal, memOrder], inst: [atomicOptTy, optTy])
        let swappedOpt = entry.Intrinsic(optTy, IntrinsicKind.ATOMIC_SWAP,
            args: [optBox, optVal, memOrder], inst: [atomicOptTy, optTy])
        let _ = entry.Intrinsic(boolTy, IntrinsicKind.ATOMIC_COMPARE_AND_SWAP,
            args: [optBox, loadedOpt, swappedOpt, memOrder, memOrder], inst: [atomicOptTy, optTy])

        // 3. Explicit constant integer orderings must be preserved (not hardcoded to seq_cst)
        let ordAcquire = entry.Constant(i32, 2u64)
        let ordRelease = entry.Constant(i32, 3u64)
        let ordAcqRel = entry.Constant(i32, 4u64)
        let _ = entry.Intrinsic(targetRef, IntrinsicKind.ATOMIC_LOAD,
            args: [refBox, ordAcquire], inst: [atomicRefTy, targetRef])
        entry.Intrinsic(unit, IntrinsicKind.ATOMIC_STORE,
            args: [refBox, refVal, ordRelease], inst: [atomicRefTy, targetRef])
        let _ = entry.Intrinsic(boolTy, IntrinsicKind.ATOMIC_COMPARE_AND_SWAP,
            args: [refBox, loadedRef, refVal, ordAcqRel, ordAcquire], inst: [atomicRefTy, targetRef])

        entry.Store(loadedRef, slot)
        entry.Exit()

        let diag = DiagnosticEngine()
        let ir = EmitPtrAtomicsIR(pkg, [fn], diag: Some(diag))
        @Expect(diag.GetErrorCount(), 0)
        let body = ir.split("@std_sync_ref_atomics_memory_order(")[1].split("\n}")[0]

        // All MemoryOrder (%enum.Empty ptr) calls must decode to i32 5 (SEQ_CST) and pass VerifyModule
        @Expect(body.contains("call ptr addrspace(1) @llvm.cj.atomic.load(ptr addrspace(1) %0, ptr addrspace(1) %atomic.field, i32 5)"), true)
        @Expect(body.contains("call void @llvm.cj.atomic.store(ptr addrspace(1) %2, ptr addrspace(1) %0, ptr addrspace(1) %atomic.field"), true)
        @Expect(body.contains("call ptr addrspace(1) @llvm.cj.atomic.swap(ptr addrspace(1) %2, ptr addrspace(1) %0, ptr addrspace(1) %atomic.field"), true)
        @Expect(body.contains("call i1 @llvm.cj.atomic.compare.swap("), true)
        @Expect(body.contains(", i32 5, i32 5)"), true)

        // Explicit constant integer orderings must be preserved verbatim
        @Expect(body.contains("call ptr addrspace(1) @llvm.cj.atomic.load(ptr addrspace(1) %0, ptr addrspace(1) %atomic.field"), true)
        @Expect(body.contains(", i32 2)"), true)
        @Expect(body.contains(", i32 3)"), true)
        @Expect(body.contains(", i32 4, i32 2)"), true)
    }
}
