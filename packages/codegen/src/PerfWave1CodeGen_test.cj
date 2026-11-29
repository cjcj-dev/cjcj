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

            let structDef = builder.CreateStructDef("heap_slot_md_test", "PlainBox")
            let structTy = context.GetStructTy(structDef, ArrayList<Type>())
            structDef.SetType(structTy)
            structDef.AddInstanceVar(MemberVarInfo("item", classRefTy))

            let heapArrTy = context.GetRawArrayTy(classRefTy)
            let localArrTy = context.GetRawArrayTy(classRefTy, modal: ModalInfo(CHIRMode.MUST))

            let refLLVM = CGType.GetRefType(module.GetLLVMContext())
            let voidLLVM = unsafe { LLVMVoidTypeInContext(module.GetLLVMContext().raw) }

            // 1) Positive: ClassType heap field read & write MUST emit !cj.heap.slot !{}.
            let classFnTy = TwoParamFunction(voidLLVM, refLLVM, refLLVM)
            let classFn = module.GetOrInsertFunction("class_field_rw", classFnTy)
            SetCangjieGC(classFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(classFn, "entry"))
            let objParam = unsafe { LLVMGetParam(classFn, 0u32) }
            let valParam = unsafe { LLVMGetParam(classFn, 1u32) }
            let objCG = CGValue(objParam, CGType.GetOrCreate(module, classRefTy))
            let fieldCG = ir.CreateGEP(objCG, ArrayList<UInt64>([0u64]), name: "node.next")
            let _ = ir.CallGCReadRef(objParam, fieldCG.GetRawValue())
            let _ = ir.CallGCWrite(valParam, objParam, fieldCG.GetRawValue(), GCWriteStrength.STRONG)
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

            // 3) Negative (fail-closed): StructType AS1 field MUST NOT emit !cj.heap.slot.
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

            // 4) Negative (fail-closed): Local-region RawArray MUST NOT emit !cj.heap.slot.
            let localArrFn = module.GetOrInsertFunction("local_array_fail_closed", classFnTy)
            SetCangjieGC(localArrFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(localArrFn, "entry"))
            let localArrParam = unsafe { LLVMGetParam(localArrFn, 0u32) }
            let localElemVal = CGValue(unsafe { LLVMGetParam(localArrFn, 1u32) }, CGType.GetOrCreate(module, classRefTy))
            let _ = ir.CallArrayIntrinsicGet(localArrTy, localArrParam, ir.GetInt64(0), false)
            let _ = ir.CallArrayIntrinsicSet(localArrTy, localArrParam, ir.GetInt64(0), localElemVal, false)
            let _ = ir.CreateRetVoid()

            let irText = module.GetLLVMModule().getOrThrow().PrintToString()
            let classIR = ExtractFunctionIR(irText, "class_field_rw")
            let arrIR = ExtractFunctionIR(irText, "raw_array_rw")
            let structIR = ExtractFunctionIR(irText, "struct_field_fail_closed")
            let localArrIR = ExtractFunctionIR(irText, "local_array_fail_closed")

            @Expect(CountOccurrences(classIR, "!cj.heap.slot"), 2)
            @Expect(CountOccurrences(arrIR, "!cj.heap.slot"), 2)
            @Expect(CountOccurrences(structIR, "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(localArrIR, "!cj.heap.slot"), 0)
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
            @Expect(irText.contains("cold noinline noreturn") || irText.contains("cold"), true)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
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
