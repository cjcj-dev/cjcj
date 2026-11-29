package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{ArchType, GlobalOptions, MaybeUInt64, OptimizationLevel, TripleInfo}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class PerfWave1CodeGenTest {
    private func NewModule(builder: CHIRBuilder, pkgName!: String = "perf_wave1_cg"): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        let diag = DiagnosticEngine()
        let data = CHIRData(builder.context, builder.CreatePackage(pkgName))
        return CGModule(SubCHIRPackage(1), CGPkgContext(data, options, false, NoHeapAllocChecker(diag),
            NoWriteBarrierRecChecker(diag), CachedMangleMap()))
    }

    private func TwoParamFunction(result: LLVMTypeRef, p0: LLVMTypeRef, p1: LLVMTypeRef): LLVMTypeRef {
        var functionType = LLVMNullType()
        try (storage = LibC.malloc<LLVMTypeRef>(count: 2).asResource()) {
            functionType = unsafe {
                storage.value.write(p0)
                (storage.value + 1).write(p1)
                LLVMFunctionType(result, storage.value, 2u32, 0)
            }
        }
        return functionType
    }

    private func ThreeParamFunction(result: LLVMTypeRef, p0: LLVMTypeRef, p1: LLVMTypeRef,
        p2: LLVMTypeRef): LLVMTypeRef {
        var functionType = LLVMNullType()
        try (storage = LibC.malloc<LLVMTypeRef>(count: 3).asResource()) {
            functionType = unsafe {
                storage.value.write(p0)
                (storage.value + 1).write(p1)
                (storage.value + 2).write(p2)
                LLVMFunctionType(result, storage.value, 3u32, 0)
            }
        }
        return functionType
    }

    private func ZeroParamFunction(result: LLVMTypeRef): LLVMTypeRef {
        return unsafe { LLVMFunctionType(result, CPointer<LLVMTypeRef>(), 0u32, 0) }
    }

    private func MakeSyntheticPackage(funcCount: Int64, exprsPerFunc: Int64): Package {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("adaptive_apc_test")
        let fnTy = context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy())
        let intTy = context.GetInt64Ty()
        for (f in 0..funcCount) {
            let fn = builder.CreateFunction(fnTy, "fn_${f}")
            let body = builder.CreateBlockGroup(fn)
            fn.InitBody(body)
            let entry = builder.CreateBlock(body)
            body.SetEntryBlock(entry)
            for (e in 0..exprsPerFunc) {
                let c = builder.CreateConstant(intTy, IntLiteral(intTy, UInt64(e)), entry)
                entry.AppendNonTerminatorExpression(c)
            }
            entry.AppendTerminator(builder.CreateExit(None, entry))
        }
        return pkg
    }

    @TestCase
    public func isConstantArrayElementsSerializesLinearly(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let _ = builder.CreatePackage("const_arr_test")
        let fn = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy()), "f")
        let body = builder.CreateBlockGroup(fn)
        fn.InitBody(body)
        let entry = builder.CreateBlock(body)
        body.SetEntryBlock(entry)
        let intTy = context.GetInt64Ty()

        let elems = ArrayList<Value>(2048)
        for (i in 0..2048) {
            let c = builder.CreateConstant(intTy, IntLiteral(intTy, UInt64(i)), entry)
            entry.AppendNonTerminatorExpression(c)
            elems.add(c.GetResult().getOrThrow())
        }
        let (isConst, serialized) = IsConstantArrayElements(elems)
        @Expect(isConst, true)
        @Expect(serialized.startsWith("{0Int64}{1Int64}{2Int64}{3Int64}"), true)
        @Expect(serialized.endsWith("{2046Int64}{2047Int64}"), true)

        // Non-constant element must fail closed immediately.
        let param = builder.CreateParameter(intTy, DebugLocation(), fn)
        elems.add(param)
        let (isConstWithParam, _) = IsConstantArrayElements(elems)
        @Expect(isConstWithParam, false)
    }

    @TestCase
    public func createStringLiteralDedupsWithoutMapCopy(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let module = NewModule(builder, pkgName: "str_dedup_test")
        try (ir = IRBuilder2(module)) {
            let g1 = ir.CreateStringLiteral("alpha_literal")
            let g2 = ir.CreateStringLiteral("alpha_literal")
            let g3 = ir.CreateStringLiteral("beta_literal")
            @Expect(g1.toUIntNative(), g2.toUIntNative())
            @Expect(g1.toUIntNative() != g3.toUIntNative(), true)
            @Expect(module.GetCGContext().GetCJStringsRef().size, 2)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func adaptiveSplitNumPolicyHonorsAmdahlAndThresholds(): Unit {
        let opts = GlobalOptions()
        opts.optimizationLevel = OptimizationLevel.O2
        opts.adaptiveOptimizedAPC = true
        opts.jobs = MaybeUInt64(8u64)

        // Small package stays single-module (1) to avoid ld -r overhead.
        let smallPkg = MakeSyntheticPackage(16, 40)
        @Expect(CHIRSplitter.ComputeAdaptiveSplitNum(opts, smallPkg), 1)

        // Amdahl-dominated package: 1 giant function (20000 exprs) + 70 tiny functions (10 exprs each).
        // bodyFuncCount = 71 (>= 64) and totalExprs = 20700 (>= 6000), yet parallelizableExprs = 700 (< 6000) -> stays 1.
        let amdahlPkg = MakeSyntheticPackage(70, 10)
        let amdahlBuilder = CHIRBuilder(CHIRContext())
        let giantFn = amdahlBuilder.CreateFunction(
            amdahlBuilder.context.GetFuncTy(ArrayList<Type>(), amdahlBuilder.context.GetUnitTy()), "giant_fn")
        let giantBody = amdahlBuilder.CreateBlockGroup(giantFn)
        giantFn.InitBody(giantBody)
        let giantEntry = amdahlBuilder.CreateBlock(giantBody)
        giantBody.SetEntryBlock(giantEntry)
        let giantIntTy = amdahlBuilder.context.GetInt64Ty()
        for (e in 0..20000) {
            let c = amdahlBuilder.CreateConstant(giantIntTy, IntLiteral(giantIntTy, UInt64(e)), giantEntry)
            giantEntry.AppendNonTerminatorExpression(c)
        }
        giantEntry.AppendTerminator(amdahlBuilder.CreateExit(None, giantEntry))
        amdahlPkg.AddGlobalFunc(giantFn)
        @Expect(CHIRSplitter.ComputeAdaptiveSplitNum(opts, amdahlPkg), 1)

        // Monolithic giant-function relative-share guard: 1 giant function (50000 exprs) + 70 helpers (100 exprs each).
        // parallelizableExprs = 7000 (>= 6000) and bodyFuncCount = 71 (>= 64), yet share = 7000 / 57000 = 12.3% (< 15%) -> stays 1.
        let monoPkg = MakeSyntheticPackage(70, 100)
        let monoBuilder = CHIRBuilder(CHIRContext())
        let monoFn = monoBuilder.CreateFunction(
            monoBuilder.context.GetFuncTy(ArrayList<Type>(), monoBuilder.context.GetUnitTy()), "monolithic_fn")
        let monoBody = monoBuilder.CreateBlockGroup(monoFn)
        monoFn.InitBody(monoBody)
        let monoEntry = monoBuilder.CreateBlock(monoBody)
        monoBody.SetEntryBlock(monoEntry)
        let monoIntTy = monoBuilder.context.GetInt64Ty()
        for (e in 0..50000) {
            let c = monoBuilder.CreateConstant(monoIntTy, IntLiteral(monoIntTy, UInt64(e)), monoEntry)
            monoEntry.AppendNonTerminatorExpression(c)
        }
        monoEntry.AppendTerminator(monoBuilder.CreateExit(None, monoEntry))
        monoPkg.AddGlobalFunc(monoFn)
        @Expect(CHIRSplitter.ComputeAdaptiveSplitNum(opts, monoPkg), 1)

        // Large multi-function package splits to 4 modules (160 funcs, 16000 exprs).
        let mediumLargePkg = MakeSyntheticPackage(160, 100)
        @Expect(CHIRSplitter.ComputeAdaptiveSplitNum(opts, mediumLargePkg), 4)

        // Very large multi-function package splits to 8 modules when jobs >= 8.
        let veryLargePkg = MakeSyntheticPackage(300, 120)
        @Expect(CHIRSplitter.ComputeAdaptiveSplitNum(opts, veryLargePkg), 8)

        // Respects jobs cap.
        opts.jobs = MaybeUInt64(3u64)
        @Expect(CHIRSplitter.ComputeAdaptiveSplitNum(opts, veryLargePkg), 3)

        // Disabled when adaptiveOptimizedAPC is false.
        opts.adaptiveOptimizedAPC = false
        @Expect(CHIRSplitter.ComputeAdaptiveSplitNum(opts, veryLargePkg), 1)
    }

    @TestCase
    public func heapSlotMetadataIsProvenForClassAndRawArrayAndFailClosedOtherwise(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let module = NewModule(builder, pkgName: "heap_slot_md_test")
        try (ir = IRBuilder2(module)) {
            let classDef = builder.CreateClassDef("heap_slot_md_test", "HeapNode")
            let classTy = context.GetClassTy(classDef, ArrayList<Type>())
            classDef.SetType(classTy)
            let classRefTy = context.GetRefTy(classTy)
            classDef.AddInstanceVar(MemberVarInfo("next", classRefTy))

            let modalClassTy = context.GetClassTy(classDef, ArrayList<Type>(), modal: ModalInfo(CHIRMode.MUST))
            let modalClassRefTy = context.GetRefTy(modalClassTy)

            let ifaceDef = builder.CreateClassDef("heap_slot_md_test", "IfaceNode", isClass: false)
            let ifaceTy = context.GetClassTy(ifaceDef, ArrayList<Type>())
            ifaceDef.SetType(ifaceTy)
            ifaceDef.AddInstanceVar(MemberVarInfo("next", classRefTy))
            let ifaceRefTy = context.GetRefTy(ifaceTy)

            let structDef = builder.CreateStructDef("heap_slot_md_test", "PlainBox")
            let structTy = context.GetStructTy(structDef, ArrayList<Type>())
            structDef.SetType(structTy)
            structDef.AddInstanceVar(MemberVarInfo("item", classRefTy))

            let enumDef = builder.CreateEnumDef("heap_slot_md_test", "TagEnum")
            let enumTy = context.GetEnumTy(enumDef, ArrayList<Type>())
            let genericTy = context.GetGenericTy("T")

            let heapArrTy = context.GetRawArrayTy(classRefTy)
            let localArrTy = context.GetRawArrayTy(classRefTy, modal: ModalInfo(CHIRMode.MUST))
            let maybeLocalArrTy = context.GetRawArrayTy(classRefTy, modal: ModalInfo(CHIRMode.MAYBE))

            // Type-level positive & fail-closed checks.
            @Expect(ir.IsStaticHeapClassOrRawArrayType(classTy), true)
            @Expect(ir.IsStaticHeapClassOrRawArrayType(classRefTy), true)
            @Expect(ir.IsStaticHeapClassOrRawArrayType(heapArrTy), true)
            @Expect(ir.IsStaticHeapClassOrRawArrayType(structTy), false)
            @Expect(ir.IsStaticHeapClassOrRawArrayType(ifaceTy), false)
            @Expect(ir.IsStaticHeapClassOrRawArrayType(ifaceRefTy), false)
            @Expect(ir.IsStaticHeapClassOrRawArrayType(enumTy), false)
            @Expect(ir.IsStaticHeapClassOrRawArrayType(genericTy), false)
            @Expect(ir.IsStaticHeapClassOrRawArrayType(modalClassTy), false)
            @Expect(ir.IsStaticHeapClassOrRawArrayType(localArrTy), false)
            @Expect(ir.IsStaticHeapClassOrRawArrayType(maybeLocalArrTy), false)

            let llvmCtx = module.GetLLVMContext().raw
            let refLLVM = CGType.GetRefType(module.GetLLVMContext())
            let i8Ty = unsafe { LLVMInt8TypeInContext(llvmCtx) }
            let i1Ty = unsafe { LLVMInt1TypeInContext(llvmCtx) }
            let i64Ty = unsafe { LLVMInt64TypeInContext(llvmCtx) }
            let i8Ptr0 = unsafe { LLVMPointerType(i8Ty, 0u32) }
            let i64Ptr1 = unsafe { LLVMPointerType(i64Ty, 1u32) }
            let voidLLVM = unsafe { LLVMVoidTypeInContext(llvmCtx) }
            let nullI8Ptr0 = unsafe { LLVMConstNull(i8Ptr0) }

            let classFnTy = TwoParamFunction(voidLLVM, refLLVM, refLLVM)
            let condFnTy = ThreeParamFunction(voidLLVM, i1Ty, refLLVM, refLLVM)
            let opaqueCallee = module.GetOrInsertFunction("opaque_unknown_ptr", ZeroParamFunction(refLLVM))

            // 1) Positive: ClassType heap param read & write + bitcast round-trip MUST emit !cj.heap.slot !{}.
            let classFn = module.GetOrInsertFunction("class_field_rw", classFnTy)
            SetCangjieGC(classFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(classFn, "entry"))
            let objParam = unsafe { LLVMGetParam(classFn, 0u32) }
            let valParam = unsafe { LLVMGetParam(classFn, 1u32) }
            let objCast = ir.CreateBitCast(ir.CreateBitCast(objParam, i64Ptr1, name: "obj.c1"), refLLVM, name: "obj.c2")
            let objCG = CGValue(objCast, CGType.GetOrCreate(module, classRefTy))
            let fieldCG = ir.CreateGEP(objCG, ArrayList<UInt64>([0u64]), name: "node.next")
            let loadedNext = ir.CallGCReadRef(objCast, fieldCG.GetRawValue())
            let _ = ir.CallGCWrite(valParam, objCast, fieldCG.GetRawValue(), GCWriteStrength.STRONG)
            // Chained gcread.ref result is also a proven managed heap base.
            let nextCG = CGValue(loadedNext, CGType.GetOrCreate(module, classRefTy))
            let nextFieldCG = ir.CreateGEP(nextCG, ArrayList<UInt64>([0u64]), name: "next.next")
            let _ = ir.CallGCReadRef(loadedNext, nextFieldCG.GetRawValue())
            let _ = ir.CreateRetVoid()

            // 2) Positive: Heap RawArrayType element read & write MUST emit !cj.heap.slot !{}.
            let arrFn = module.GetOrInsertFunction("raw_array_rw", classFnTy)
            SetCangjieGC(arrFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(arrFn, "entry"))
            let arrParam = unsafe { LLVMGetParam(arrFn, 0u32) }
            let elemVal = CGValue(unsafe { LLVMGetParam(arrFn, 1u32) }, CGType.GetOrCreate(module, classRefTy))
            let _ = ir.CallArrayIntrinsicGet(heapArrTy, arrParam, ir.GetInt64(0), false)
            let _ = ir.CallArrayIntrinsicSet(heapArrTy, arrParam, ir.GetInt64(0), elemVal, false)
            let _ = ir.CreateRetVoid()

            // 3) Positive: Direct call @llvm.cj.malloc.object + invoke @llvm.cj.malloc.array.
            let mallocFn = module.GetOrInsertFunction("heap_malloc_call_and_invoke", classFnTy)
            SetCangjieGC(mallocFn)
            module.SetExceptionIntrinsicPersonality(mallocFn)
            let mallocEntry = ir.CreateEntryBasicBlock(mallocFn, "entry")
            let mallocUnwind = ir.CreateBasicBlockAtEnd(mallocFn, "unwind")
            ir.SetInsertPoint(mallocEntry)
            let mallocObj = ir.CreateIntrinsicCallNoInvoke(MALLOC_OBJECT_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "heap.obj")
            let mallocObjCG = CGValue(mallocObj, CGType.GetOrCreate(module, classRefTy))
            let mallocField = ir.CreateGEP(mallocObjCG, ArrayList<UInt64>([0u64]), name: "mobj.next")
            let _ = ir.CallGCWrite(unsafe { LLVMGetParam(mallocFn, 1u32) }, mallocObj, mallocField.GetRawValue(),
                GCWriteStrength.STRONG)
            var invokedArr = LLVMNullValue()
            try (unwindScope = CodeGenUnwindBlockScope(module, mallocUnwind)) {
                invokedArr = ir.CreateIntrinsicCall(MALLOC_ARRAY_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                    ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt64(4), ir.GetInt64(8)]), name: "heap.arr.inv")
            }
            let invElemVal = CGValue(unsafe { LLVMGetParam(mallocFn, 1u32) }, CGType.GetOrCreate(module, classRefTy))
            let _ = ir.CallArrayIntrinsicGet(heapArrTy, invokedArr, ir.GetInt64(0), false)
            let _ = ir.CallArrayIntrinsicSet(heapArrTy, invokedArr, ir.GetInt64(0), invElemVal, false)
            let _ = ir.CreateRetVoid()
            ir.SetInsertPoint(mallocUnwind)
            let mallocLp = ir.CreateLandingPad(0u32, name: "lp")
            ir.SetLandingPadCleanup(mallocLp, true)
            let _ = ir.CreateResume(mallocLp)

            // 4) Positive: Pure-heap select and pure-heap phi (ALL arms positively proven).
            let pureJoinFn = module.GetOrInsertFunction("pure_heap_select_and_phi", condFnTy)
            SetCangjieGC(pureJoinFn)
            let pjEntry = ir.CreateEntryBasicBlock(pureJoinFn, "entry")
            let pjLeft = ir.CreateBasicBlockAtEnd(pureJoinFn, "left")
            let pjRight = ir.CreateBasicBlockAtEnd(pureJoinFn, "right")
            let pjMerge = ir.CreateBasicBlockAtEnd(pureJoinFn, "merge")
            ir.SetInsertPoint(pjEntry)
            let pjCond = unsafe { LLVMGetParam(pureJoinFn, 0u32) }
            let pjObjA = unsafe { LLVMGetParam(pureJoinFn, 1u32) }
            let pjObjB = unsafe { LLVMGetParam(pureJoinFn, 2u32) }
            let pureSel = ir.CreateSelect(pjCond, pjObjA, pjObjB, name: "pure.sel")
            let pureSelField = ir.CreateGEP(CGValue(pureSel, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "pure.sel.next")
            let _ = ir.CallGCReadRef(pureSel, pureSelField.GetRawValue())
            let _ = ir.CreateCondBr(pjCond, pjLeft, pjRight)
            ir.SetInsertPoint(pjLeft)
            let _ = ir.CreateBr(pjMerge)
            ir.SetInsertPoint(pjRight)
            let _ = ir.CreateBr(pjMerge)
            ir.SetInsertPoint(pjMerge)
            let purePhi = ir.CreatePHI(refLLVM, name: "pure.phi")
            ir.AddIncoming(purePhi, ArrayList<LLVMValueRef>([pjObjA, pjObjB]),
                ArrayList<LLVMBasicBlockRef>([pjLeft, pjRight]))
            let purePhiField = ir.CreateGEP(CGValue(purePhi, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "pure.phi.next")
            let _ = ir.CallGCReadRef(purePhi, purePhiField.GetRawValue())
            let _ = ir.CreateRetVoid()

            // 5) Negative (fail-closed): Mixed AS1 select (heap + addrspacecast(alloca)) + bitcast attempt.
            let mixedSelFn = module.GetOrInsertFunction("mixed_select_fail_closed", condFnTy)
            SetCangjieGC(mixedSelFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(mixedSelFn, "entry"))
            let msCond = unsafe { LLVMGetParam(mixedSelFn, 0u32) }
            let msHeap = unsafe { LLVMGetParam(mixedSelFn, 1u32) }
            let msVal = unsafe { LLVMGetParam(mixedSelFn, 2u32) }
            let msAlloca = ir.CreateEntryAlloca(i8Ty, name: "stack.obj")
            let msStackAs1 = ir.CreateAddrSpaceCast(msAlloca, refLLVM, name: "stack.as1")
            let mixedSel = ir.CreateSelect(msCond, msHeap, msStackAs1, name: "mixed.sel")
            let mixedSelCast = ir.CreateBitCast(ir.CreateBitCast(mixedSel, i64Ptr1, name: "ms.c1"), refLLVM,
                name: "ms.c2")
            let msField = ir.CreateGEP(CGValue(mixedSelCast, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "mixed.sel.next")
            let _ = ir.CallGCReadRef(mixedSelCast, msField.GetRawValue())
            let _ = ir.CallGCWrite(msVal, mixedSelCast, msField.GetRawValue(), GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            // 6) Negative (fail-closed): Mixed AS1 phi (heap + addrspacecast(alloca)).
            let mixedPhiFn = module.GetOrInsertFunction("mixed_phi_fail_closed", condFnTy)
            SetCangjieGC(mixedPhiFn)
            let mpEntry = ir.CreateEntryBasicBlock(mixedPhiFn, "entry")
            let mpLeft = ir.CreateBasicBlockAtEnd(mixedPhiFn, "left")
            let mpRight = ir.CreateBasicBlockAtEnd(mixedPhiFn, "right")
            let mpMerge = ir.CreateBasicBlockAtEnd(mixedPhiFn, "merge")
            ir.SetInsertPoint(mpEntry)
            let mpCond = unsafe { LLVMGetParam(mixedPhiFn, 0u32) }
            let mpHeap = unsafe { LLVMGetParam(mixedPhiFn, 1u32) }
            let mpVal = unsafe { LLVMGetParam(mixedPhiFn, 2u32) }
            let mpAlloca = ir.CreateEntryAlloca(i8Ty, name: "phi.stack")
            let mpStackAs1 = ir.CreateAddrSpaceCast(mpAlloca, refLLVM, name: "phi.stack.as1")
            let _ = ir.CreateCondBr(mpCond, mpLeft, mpRight)
            ir.SetInsertPoint(mpLeft)
            let _ = ir.CreateBr(mpMerge)
            ir.SetInsertPoint(mpRight)
            let _ = ir.CreateBr(mpMerge)
            ir.SetInsertPoint(mpMerge)
            let mixedPhi = ir.CreatePHI(refLLVM, name: "mixed.phi")
            ir.AddIncoming(mixedPhi, ArrayList<LLVMValueRef>([mpHeap, mpStackAs1]),
                ArrayList<LLVMBasicBlockRef>([mpLeft, mpRight]))
            let mpField = ir.CreateGEP(CGValue(mixedPhi, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "mixed.phi.next")
            let _ = ir.CallGCReadRef(mixedPhi, mpField.GetRawValue())
            let _ = ir.CallGCWrite(mpVal, mixedPhi, mpField.GetRawValue(), GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            // 7) Negative (fail-closed): Direct alloca/addrspacecast, constant null, inttoptr, opaque call, global.
            let nonHeapOriginsFn = module.GetOrInsertFunction("non_heap_origins_fail_closed", classFnTy)
            SetCangjieGC(nonHeapOriginsFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(nonHeapOriginsFn, "entry"))
            let nhVal = unsafe { LLVMGetParam(nonHeapOriginsFn, 1u32) }
            let directAlloca = ir.CreateAddrSpaceCast(ir.CreateEntryAlloca(i8Ty, name: "dir.alloca"), refLLVM,
                name: "dir.alloca.as1")
            let nullRef = unsafe { LLVMConstNull(refLLVM) }
            let intPtrRef = ir.CreateIntToPtr(ir.GetInt64(4096), refLLVM, name: "inttoptr.as1")
            let opaqueRef = ir.CreateCall(opaqueCallee, ZeroParamFunction(refLLVM), ArrayList<LLVMValueRef>(),
                name: "opaque.ref")
            var globalRaw = LLVMNullValue()
            try (gName = unsafe { LibC.mallocCString("global_storage_obj") }.asResource()) {
                globalRaw = unsafe { LLVMAddGlobal(module.GetLLVMModule().getOrThrow().raw, i8Ty, gName.value) }
            }
            let globalAs1 = ir.CreateAddrSpaceCast(globalRaw, refLLVM, name: "global.as1")
            for (badBase in ArrayList<LLVMValueRef>([directAlloca, nullRef, intPtrRef, opaqueRef, globalAs1])) {
                let badField = ir.CreateGEP(CGValue(badBase, CGType.GetOrCreate(module, classRefTy)),
                    ArrayList<UInt64>([0u64]), name: "bad.next")
                let _ = ir.CallGCReadRef(badBase, badField.GetRawValue())
                let _ = ir.CallGCWrite(nhVal, badBase, badField.GetRawValue(), GCWriteStrength.STRONG)
            }
            let _ = ir.CreateRetVoid()

            // 8) Negative (fail-closed): Local-region call & invoke allocs (even if cast/treated as Class/RawArray).
            let localAllocFn = module.GetOrInsertFunction("local_alloc_call_and_invoke_fail_closed", classFnTy)
            SetCangjieGC(localAllocFn)
            module.SetExceptionIntrinsicPersonality(localAllocFn)
            let laEntry = ir.CreateEntryBasicBlock(localAllocFn, "entry")
            let laUnwind = ir.CreateBasicBlockAtEnd(localAllocFn, "unwind")
            ir.SetInsertPoint(laEntry)
            let localObj = ir.CreateIntrinsicCallNoInvoke("llvm.cj.malloc.local.object", ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "local.obj")
            let localObjField = ir.CreateGEP(CGValue(localObj, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "local.obj.next")
            let _ = ir.CallGCReadRef(localObj, localObjField.GetRawValue())
            var localInvArr = LLVMNullValue()
            try (unwindScope = CodeGenUnwindBlockScope(module, laUnwind)) {
                localInvArr = ir.CreateIntrinsicCall("llvm.cj.malloc.local.array", ArrayList<LLVMTypeRef>(),
                    ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt64(4), ir.GetInt64(8)]), name: "local.arr.inv")
            }
            let laElemVal = CGValue(unsafe { LLVMGetParam(localAllocFn, 1u32) }, CGType.GetOrCreate(module, classRefTy))
            let _ = ir.CallArrayIntrinsicGet(heapArrTy, localInvArr, ir.GetInt64(0), false)
            let _ = ir.CallArrayIntrinsicSet(heapArrTy, localInvArr, ir.GetInt64(0), laElemVal, false)
            let _ = ir.CreateRetVoid()
            ir.SetInsertPoint(laUnwind)
            let laLp = ir.CreateLandingPad(0u32, name: "lp")
            ir.SetLandingPadCleanup(laLp, true)
            let _ = ir.CreateResume(laLp)

            // 9) Negative (fail-closed): StructType, Interface, Modal ClassType, Modal RawArrayType, headerless this.
            let structFn = module.GetOrInsertFunction("struct_field_fail_closed", classFnTy)
            SetCangjieGC(structFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(structFn, "entry"))
            let structPtr = unsafe { LLVMGetParam(structFn, 0u32) }
            let structVal = unsafe { LLVMGetParam(structFn, 1u32) }
            let structCG = CGValue(structPtr, CGType.GetOrCreate(module, context.GetRefTy(structTy)))
            let structFieldCG = ir.CreateGEP(structCG, ArrayList<UInt64>([0u64]), name: "box.item")
            let _ = ir.CallGCReadRef(structPtr, structFieldCG.GetRawValue())
            let _ = ir.CallGCWrite(structVal, structPtr, structFieldCG.GetRawValue(), GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            let ifaceFn = module.GetOrInsertFunction("interface_field_fail_closed", classFnTy)
            SetCangjieGC(ifaceFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(ifaceFn, "entry"))
            let ifacePtr = unsafe { LLVMGetParam(ifaceFn, 0u32) }
            let ifaceVal = unsafe { LLVMGetParam(ifaceFn, 1u32) }
            let ifaceField = ir.CreateGEP(CGValue(ifacePtr, CGType.GetOrCreate(module, ifaceRefTy)),
                ArrayList<UInt64>([0u64]), name: "iface.next")
            let _ = ir.CallGCReadRef(ifacePtr, ifaceField.GetRawValue())
            let _ = ir.CallGCWrite(ifaceVal, ifacePtr, ifaceField.GetRawValue(), GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            let modalClassFn = module.GetOrInsertFunction("modal_class_fail_closed", classFnTy)
            SetCangjieGC(modalClassFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(modalClassFn, "entry"))
            let modalPtr = unsafe { LLVMGetParam(modalClassFn, 0u32) }
            let modalVal = unsafe { LLVMGetParam(modalClassFn, 1u32) }
            let modalField = ir.CreateGEP(CGValue(modalPtr, CGType.GetOrCreate(module, modalClassRefTy)),
                ArrayList<UInt64>([0u64]), name: "modal.next")
            let _ = ir.CallGCReadRef(modalPtr, modalField.GetRawValue())
            let _ = ir.CallGCWrite(modalVal, modalPtr, modalField.GetRawValue(), GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            let localArrFn = module.GetOrInsertFunction("local_array_fail_closed", classFnTy)
            SetCangjieGC(localArrFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(localArrFn, "entry"))
            let localArrParam = unsafe { LLVMGetParam(localArrFn, 0u32) }
            let localElemVal = CGValue(unsafe { LLVMGetParam(localArrFn, 1u32) }, CGType.GetOrCreate(module, classRefTy))
            let _ = ir.CallArrayIntrinsicGet(localArrTy, localArrParam, ir.GetInt64(0), false)
            let _ = ir.CallArrayIntrinsicSet(localArrTy, localArrParam, ir.GetInt64(0), localElemVal, false)
            let _ = ir.CallArrayIntrinsicGet(maybeLocalArrTy, localArrParam, ir.GetInt64(0), false)
            let _ = ir.CallArrayIntrinsicSet(maybeLocalArrTy, localArrParam, ir.GetInt64(0), localElemVal, false)
            let _ = ir.CreateRetVoid()

            let headerlessFn = module.GetOrInsertFunction("headerless_this_fail_closed", classFnTy)
            SetCangjieGC(headerlessFn)
            AddFnStringAttr(headerlessFn, THIS_PARAM_HAS_BP)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(headerlessFn, "entry"))
            let hdrThis = unsafe { LLVMGetParam(headerlessFn, 0u32) }
            let hdrVal = unsafe { LLVMGetParam(headerlessFn, 1u32) }
            let hdrField = ir.CreateGEP(CGValue(hdrThis, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "hdr.next")
            let _ = ir.CallGCReadRef(hdrThis, hdrField.GetRawValue())
            let _ = ir.CallGCWrite(hdrVal, hdrThis, hdrField.GetRawValue(), GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            let irText = module.GetLLVMModule().getOrThrow().PrintToString()

            // Positive expectations.
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "class_field_rw"), "!cj.heap.slot"), 3)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "raw_array_rw"), "!cj.heap.slot"), 2)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "heap_malloc_call_and_invoke"), "!cj.heap.slot"), 3)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "pure_heap_select_and_phi"), "!cj.heap.slot"), 2)

            // Negative fail-closed expectations (EVERY single one MUST be 0).
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "mixed_select_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "mixed_phi_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "non_heap_origins_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "local_alloc_call_and_invoke_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "struct_field_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "interface_field_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "modal_class_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "local_array_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "headerless_this_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func indirectNamedCalleeAndSRetHeaderlessThisFailClosed(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let module = NewModule(builder, pkgName: "heap_slot_indirect_sret_test")
        try (ir = IRBuilder2(module)) {
            let classDef = builder.CreateClassDef("heap_slot_indirect_sret_test", "HeapNode")
            let classTy = context.GetClassTy(classDef, ArrayList<Type>())
            classDef.SetType(classTy)
            let classRefTy = context.GetRefTy(classTy)
            classDef.AddInstanceVar(MemberVarInfo("next", classRefTy))
            let heapArrTy = context.GetRawArrayTy(classRefTy)

            let llvmCtx = module.GetLLVMContext().raw
            let refLLVM = CGType.GetRefType(module.GetLLVMContext())
            let i8Ty = unsafe { LLVMInt8TypeInContext(llvmCtx) }
            let i32Ty = unsafe { LLVMInt32TypeInContext(llvmCtx) }
            let i64Ty = unsafe { LLVMInt64TypeInContext(llvmCtx) }
            let i8Ptr0 = unsafe { LLVMPointerType(i8Ty, 0u32) }
            let voidLLVM = unsafe { LLVMVoidTypeInContext(llvmCtx) }
            let nullI8Ptr0 = unsafe { LLVMConstNull(i8Ptr0) }

            // 1) Negative: Indirect call & invoke through local SSA function pointers named identically to
            // heap allocation intrinsics (`llvm.cj.malloc.object` / `llvm.cj.malloc.array`) MUST fail closed.
            let mallocObjCalleeTy = TwoParamFunction(refLLVM, i8Ptr0, i32Ty)
            let mallocObjFnPtrTy = unsafe { LLVMPointerType(mallocObjCalleeTy, 0u32) }
            let mallocArrCalleeTy = ThreeParamFunction(refLLVM, i8Ptr0, i64Ty, i64Ty)
            let mallocArrFnPtrTy = unsafe { LLVMPointerType(mallocArrCalleeTy, 0u32) }

            let indCallFn = module.GetOrInsertFunction("indirect_named_callee_fail_closed",
                ThreeParamFunction(voidLLVM, mallocObjFnPtrTy, mallocArrFnPtrTy, refLLVM))
            SetCangjieGC(indCallFn)
            module.SetExceptionIntrinsicPersonality(indCallFn)
            let indEntry = ir.CreateEntryBasicBlock(indCallFn, "entry")
            let indUnwind = ir.CreateBasicBlockAtEnd(indCallFn, "unwind")
            let indNormal = ir.CreateBasicBlockAtEnd(indCallFn, "normal")
            ir.SetInsertPoint(indEntry)
            let objCalleeParam = unsafe { LLVMGetParam(indCallFn, 0u32) }
            let arrCalleeParam = unsafe { LLVMGetParam(indCallFn, 1u32) }
            let indValParam = unsafe { LLVMGetParam(indCallFn, 2u32) }
            try (objName = unsafe { LibC.mallocCString(MALLOC_OBJECT_INTRINSIC_NAME) }.asResource(),
                arrName = unsafe { LibC.mallocCString(MALLOC_ARRAY_INTRINSIC_NAME) }.asResource()) {
                unsafe {
                    LLVMSetValueName2(objCalleeParam, objName.value, UIntNative(MALLOC_OBJECT_INTRINSIC_NAME.size))
                    LLVMSetValueName2(arrCalleeParam, arrName.value, UIntNative(MALLOC_ARRAY_INTRINSIC_NAME.size))
                }
            }
            let indObj = ir.CreateCall(objCalleeParam, mallocObjCalleeTy,
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "ind.obj")
            let indObjField = ir.CreateGEP(CGValue(indObj, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "ind.obj.next")
            let _ = ir.CallGCReadRef(indObj, indObjField.GetRawValue())
            let _ = ir.CallGCWrite(indValParam, indObj, indObjField.GetRawValue(), GCWriteStrength.STRONG)

            let indArr = ir.CreateInvoke(arrCalleeParam, mallocArrCalleeTy, indNormal, indUnwind,
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt64(4), ir.GetInt64(8)]), name: "ind.arr")
            ir.SetInsertPoint(indNormal)
            let indElemVal = CGValue(indValParam, CGType.GetOrCreate(module, classRefTy))
            let _ = ir.CallArrayIntrinsicGet(heapArrTy, indArr, ir.GetInt64(0), false)
            let _ = ir.CallArrayIntrinsicSet(heapArrTy, indArr, ir.GetInt64(0), indElemVal, false)
            let _ = ir.CreateRetVoid()
            ir.SetInsertPoint(indUnwind)
            let indLp = ir.CreateLandingPad(0u32, name: "lp")
            ir.SetLandingPadCleanup(indLp, true)
            let _ = ir.CreateResume(indLp)

            // 2) Negative + positive control: Function with `sret` at param 0 + headerless `this` at ABI
            // receiver index 1 (`hasWithTIWrapper`): param 1 MUST fail closed, while regular ClassType
            // param 2 MUST still be proven as a managed heap base.
            let sretFn = module.GetOrInsertFunction("sret_headerless_this_fail_closed",
                ThreeParamFunction(voidLLVM, i8Ptr0, refLLVM, refLLVM))
            SetCangjieGC(sretFn)
            AddSRetAttribute(sretFn, i8Ty)
            AddFnStringAttr(sretFn, HAS_WITH_TI_WRAPPER_ATTR)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(sretFn, "entry"))
            let sretThis = unsafe { LLVMGetParam(sretFn, 1u32) }
            let sretOtherObj = unsafe { LLVMGetParam(sretFn, 2u32) }
            let sretThisField = ir.CreateGEP(CGValue(sretThis, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "sret.this.next")
            let _ = ir.CallGCReadRef(sretThis, sretThisField.GetRawValue())
            let _ = ir.CallGCWrite(sretOtherObj, sretThis, sretThisField.GetRawValue(), GCWriteStrength.STRONG)

            // Positive sibling control on non-receiver param 2 (1 proven read).
            let sretOtherField = ir.CreateGEP(CGValue(sretOtherObj, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "sret.other.next")
            let _ = ir.CallGCReadRef(sretOtherObj, sretOtherField.GetRawValue())
            let _ = ir.CreateRetVoid()

            let irText = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "indirect_named_callee_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "sret_headerless_this_fail_closed"), "!cj.heap.slot"), 1)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func coldBranchWeightsAndColdAttrEmittedOnChecks(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let module = NewModule(builder, pkgName: "cold_weights_test")
        try (ir = IRBuilder2(module)) {
            let i64Ty = unsafe { LLVMInt64TypeInContext(module.GetLLVMContext().raw) }
            let voidTy = unsafe { LLVMVoidTypeInContext(module.GetLLVMContext().raw) }
            let fnTy = TwoParamFunction(voidTy, i64Ty, i64Ty)
            let fn = module.GetOrInsertFunction("check_cold_branch", fnTy)
            let entry = ir.CreateEntryBasicBlock(fn, "entry")
            let throwBB = ir.CreateBasicBlockAtEnd(fn, "throw")
            let okBB = ir.CreateBasicBlockAtEnd(fn, "ok")
            ir.SetInsertPoint(entry)
            let cmp = ir.CreateICmp(LLVMIntPredicate.SLT, unsafe { LLVMGetParam(fn, 0u32) },
                unsafe { LLVMGetParam(fn, 1u32) }, name: "is.oob")
            let br = ir.CreateCondBr(cmp, throwBB, okBB)
            ir.AttachColdBranchWeights(br, true)
            ir.SetInsertPoint(throwBB)
            ir.CreateOverflowOrArithmeticException("test overflow", isOverflow: true)
            ir.SetInsertPoint(okBB)
            let _ = ir.CreateRetVoid()

            let irText = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(irText.contains("!prof"), true)
            @Expect(irText.contains("!\"branch_weights\", i32 1, i32 2000"), true)
            // Parse the exact `define ... @rt$CreateOverflowException_msg.cold...() #<N>` attribute group ID
            // and verify `cold`, `noinline`, and `noreturn` appear as exact tokens inside `attributes #<N> = { ... }`.
            let coldAttrTokens = ExtractDefineAttributeTokens(irText, "rt$CreateOverflowException_msg.cold.")
            @Assert(coldAttrTokens.contains("cold"), true)
            @Assert(coldAttrTokens.contains("noinline"), true)
            @Assert(coldAttrTokens.contains("noreturn"), true)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    private func ExtractDefineAttributeTokens(moduleIR: String, funcPrefix: String): HashSet<String> {
        let tokens = HashSet<String>()
        var attrGroupId = ""
        for (line in moduleIR.split("\n")) {
            if (line.startsWith("define ") && line.contains(funcPrefix)) {
                if (let Some(hashIdx) <- line.lastIndexOf("#")) {
                    let afterHash = line[(hashIdx + 1)..]
                    var digits = ""
                    for (ch in afterHash.runes()) {
                        if (ch >= r'0' && ch <= r'9') {
                            digits += ch.toString()
                        } else {
                            break
                        }
                    }
                    if (!digits.isEmpty()) {
                        attrGroupId = digits
                        break
                    }
                }
            }
        }
        if (attrGroupId.isEmpty()) {
            return tokens
        }
        let attrPrefix = "attributes #" + attrGroupId + " = {"
        for (line in moduleIR.split("\n")) {
            if (line.startsWith(attrPrefix)) {
                let rest = line[attrPrefix.size..]
                let body = if (let Some(closeIdx) <- rest.indexOf("}")) {
                    rest[0..closeIdx]
                } else {
                    rest
                }
                for (tok in body.split(" ")) {
                    if (!tok.isEmpty()) {
                        tokens.add(tok)
                    }
                }
                break
            }
        }
        return tokens
    }

    private func ExtractFunctionIR(moduleIR: String, funcName: String): String {
        let marker = "@" + funcName + "("
        if (let Some(start) <- moduleIR.indexOf(marker)) {
            let tail = moduleIR[start..]
            if (let Some(endRel) <- tail.indexOf("\n}\n")) {
                return tail[0..(endRel + 3)]
            }
            return tail
        }
        return ""
    }

    private func CountOccurrences(haystack: String, needle: String): Int64 {
        var count: Int64 = 0
        var pos: Int64 = 0
        while (pos < haystack.size) {
            let sub = haystack[pos..]
            if (let Some(idx) <- sub.indexOf(needle)) {
                count++
                pos += idx + needle.size
            } else {
                break
            }
        }
        return count
    }
}
