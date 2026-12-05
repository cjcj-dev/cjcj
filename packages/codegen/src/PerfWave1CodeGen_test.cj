package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, LTOMode, MaybeUInt64, OptimizationLevel, OutputMode, TripleInfo}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
@Test

public class PerfWave1CodeGenTest {
    private func FixtureState(builder: CHIRBuilder, fn: Function): ArenaEmitState {
        let pkg = builder.context.GetCurPackage().getOrThrow()
        let arena = ChirArenaPackage.BuildFromLegacyPackage(pkg)
        let reader = arena.GetBody(arena.FindFunctionId(fn).getOrThrow()).getOrThrow()
        return ArenaEmitState(reader, fn, ArenaCodeGenSymbols(arena, pkg, builder.context))
    }

    private func NewModule(builder: CHIRBuilder, pkgName!: String = "perf_wave1_cg"): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        let diag = DiagnosticEngine()
        let data = CHIRData(builder.context, builder.CreatePackage(pkgName))
        return CGModule(SubCHIRPackage(1), TestCodeGenContext(data, options, false, diag))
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

    private func MakeSyntheticPackage(funcCount: Int64, exprsPerFunc: Int64, context!: CHIRContext = CHIRContext()): Package {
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
        entry.AppendExpression(builder.CreateTuple(context.GetUnitTy(), elems, entry))
        let param = builder.CreateParameter(intTy, DebugLocation(), fn)
        elems.add(param)
        entry.AppendExpression(builder.CreateTuple(context.GetUnitTy(), elems, entry))
        entry.AppendTerminator(builder.CreateExit(None, entry))
        let state = FixtureState(builder, fn)
        let exit = state.ExpressionAt(state.reader.ReadBlock(state.Root().entry).lastExpr)
        let mixed = state.ExpressionAt(exit.Prev())
        let constants = state.ExpressionAt(mixed.Prev())
        let (isConst, serialized) = IsConstantArrayElements(constants.Operands(0))
        @Expect(isConst, true)
        @Expect(serialized.startsWith("{0Int64}{1Int64}{2Int64}{3Int64}"), true)
        @Expect(serialized.endsWith("{2046Int64}{2047Int64}"), true)

        // Non-constant element must fail closed immediately.
        let (isConstWithParam, _) = IsConstantArrayElements(mixed.Operands(0))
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
        @Expect(TestAdaptiveSplitNum(opts, smallPkg), 1)

        // Amdahl-dominated package: 1 giant function (20000 exprs) + 70 tiny functions (10 exprs each).
        // The remaining work is below the 6000-expression floor.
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
        @Expect(TestAdaptiveSplitNum(opts, amdahlPkg), 1)

        // Monolithic giant-function relative-share guard: 1 giant function (50000 exprs) + 70 helpers (100 exprs each).
        // Even with remaining work above 6000, a <15% remaining share keeps the package in one module.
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
        @Expect(TestAdaptiveSplitNum(opts, monoPkg), 1)
        let manyHelpers = MakeSyntheticPackage(130, 50)
        manyHelpers.AddGlobalFunc(monoFn)
        @Expect(TestAdaptiveSplitNum(opts, manyHelpers), 1)

        // Each synthetic body also has one exit expression.
        // Floor: >=64 body funcs, >=6000 remaining exprs, and >=15% remaining share.
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(63, 100)), 1)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(64, 94)), 1)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(64, 95)), 2)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(96, 63)), 3)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(128, 47)), 4)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(256, 47)), 4)

        // Large multi-function package splits to 4 modules (160 funcs, 16000 exprs).
        let mediumLargePkg = MakeSyntheticPackage(160, 100)
        @Expect(TestAdaptiveSplitNum(opts, mediumLargePkg), 4)

        // Very large multi-function package splits to 8 modules when jobs >= 8.
        let veryLargePkg = MakeSyntheticPackage(300, 120)
        @Expect(TestAdaptiveSplitNum(opts, veryLargePkg), 8)

        opts.jobs = MaybeUInt64(32u64)
        @Expect(TestAdaptiveSplitNum(opts, veryLargePkg), 8)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(384, 31)), 12)

        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(1024, 50)), 24)

        // Respects jobs cap.
        opts.jobs = MaybeUInt64(3u64)
        @Expect(TestAdaptiveSplitNum(opts, veryLargePkg), 3)

        // Disabled when adaptiveOptimizedAPC is false.
        opts.adaptiveOptimizedAPC = false
        @Expect(TestAdaptiveSplitNum(opts, veryLargePkg), 1)
    }

    @TestCase
    public func adaptiveSplitAssignmentIsIndependentOfPreviousPackageWidth(): Unit {
        let context = CHIRContext()
        let pkg = MakeSyntheticPackage(99, 80, context: context)
        let opts = GlobalOptions()
        opts.adaptiveOptimizedAPC = true
        opts.jobs = MaybeUInt64(32u64)
        let diag = DiagnosticEngine()
        let ctx = TestCodeGenContext(CHIRData(context, pkg), opts, false, diag)
        let snapshot = { =>
            let parts = CHIRSplitter(ctx).SplitCHIRPackage()
            @Expect(parts.size, 3)
            let names = ArrayList<String>()
            for (part in parts) {
                @Expect(part.chirFuncs.size, 33)
                for (fn in part.chirFuncs) {
                    names.add(part.subCHIRPackageIdx.toString() + ":" + fn.GetIdentifierWithoutPrefix())
                }
            }
            names.toArray()
        }
        let first = snapshot()
        opts.jobs = MaybeUInt64(1u64)
        @Expect(CHIRSplitter(ctx).SplitCHIRPackage().size, 1)
        opts.jobs = MaybeUInt64(32u64)
        @Expect(first, snapshot())
    }

    private func SplitOptions(width: UInt64): GlobalOptions {
        let opts = GlobalOptions()
        opts.target = TripleInfo()
        opts.target.arch = ArchType.X86_64
        opts.outputMode = OutputMode.STATIC_LIB
        opts.aggressiveParallelCompile = MaybeUInt64(width)
        opts.jobs = MaybeUInt64(width)
        opts.optimizationLevel = OptimizationLevel.O2
        return opts
    }

    private func SplitContext(b: CHIRBuilder, opts: GlobalOptions): CGPkgContext {
        let diag = DiagnosticEngine()
        return TestCodeGenContext(CHIRData(b.context, b.context.GetCurPackage().getOrThrow()), opts, false,
            diag)
    }

    private func SplitFunction(b: CHIRBuilder, name: String, padding: Int64): Function {
        let fn = b.CreateFunction(b.context.GetFuncTy(ArrayList<Type>(), b.context.GetUnitTy()), name,
            packageName: "split_test")
        fn.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
        let body = b.CreateBlockGroup(fn)
        fn.InitBody(body)
        let entry = b.CreateBlock(body)
        body.SetEntryBlock(entry)
        let ty = b.context.GetInt64Ty()
        for (i in 0..padding) {
            entry.AppendNonTerminatorExpression(b.CreateConstant(ty, IntLiteral(ty, UInt64(i)), entry))
        }
        return fn
    }

    private func Entry(fn: Function): Block { return fn.GetBody().getOrThrow().GetEntryBlock().getOrThrow() }

    private func Call(b: CHIRBuilder, block: Block, callee: Function): Unit {
        block.AppendNonTerminatorExpression(b.CreateApply(b.context.GetUnitTy(), callee, FuncCallContext(), block))
    }

    @TestCase
    public func callGraphAwareSplitCoLocatesLoopHotCalleeDeterministically(): Unit {
        let snapshot = { reverse: Bool =>
            let b = CHIRBuilder(CHIRContext())
            b.CreatePackage("split_test")
            let caller = SplitFunction(b, "caller", 159)
            let a = SplitFunction(b, if (reverse) { "hot" } else { "cold" }, 76)
            let z = SplitFunction(b, if (reverse) { "cold" } else { "hot" }, 76)
            let hot = if (reverse) { a } else { z }
            let cold = if (reverse) { z } else { a }
            for (fn in [a, z]) { Entry(fn).AppendTerminator(b.CreateExit(None, Entry(fn))) }
            let entry = Entry(caller)
            Call(b, entry, cold)
            Call(b, entry, cold)
            let loopBlock = b.CreateBlock(caller.GetBody().getOrThrow())
            entry.AppendTerminator(b.CreateGoTo(loopBlock, entry))
            Call(b, loopBlock, hot)
            loopBlock.AppendTerminator(b.CreateGoTo(loopBlock, loopBlock))
            let parts = CHIRSplitter(SplitContext(b, SplitOptions(2u64))).SplitCHIRPackage()
            @Expect(parts.size, 2)
            @Expect(parts[0].OwnsFunction(caller) != parts[1].OwnsFunction(caller), true)
            for (part in parts where part.OwnsFunction(caller)) {
                @Expect(part.OwnsFunction(hot), true)
                @Expect(part.OwnsFunction(cold), false)
            }
            parts[0].OwnsFunction(caller)
        }
        @Expect(snapshot(false), snapshot(true))
    }

    // Each caller exceeds the cluster cap. The shared leaf can have only one
    // owner; all other callers must see an optimization-only definition.
    private func ImportFixture(width: Int64): (CHIRBuilder, Function, ArrayList<Function>) {
        let b = CHIRBuilder(CHIRContext())
        b.CreatePackage("split_test")
        let leaf = SplitFunction(b, "leaf", 2)
        leaf.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        Entry(leaf).AppendTerminator(b.CreateExit(None, Entry(leaf)))
        let callers = ArrayList<Function>()
        for (i in 0..width) {
            let caller = SplitFunction(b, "caller_" + i.toString(), 300)
            Call(b, Entry(caller), leaf)
            callers.add(caller)
        }
        return (b, leaf, callers)
    }

    private func FixturePackageInit(b: CHIRBuilder): Function {
        let initFn = SplitFunction(b, "_CGP10split_testiiHv", 0)
        initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initFn.ReplaceReturnValue(None, b) // Lowered package initializers return void without an sret slot.
        Entry(initFn).AppendTerminator(b.CreateExit(None, Entry(initFn)))
        b.context.GetCurPackage().getOrThrow().SetPackageInitFunc(initFn)
        return initFn
    }

    private func EmitFixture(b: CHIRBuilder, opts: GlobalOptions, expectReleased!: Option<Function> = None): ArrayList<LLVMModuleHandle> {
        // Package reset generation expects the implicit std.core declaration.
        let c = b.context
        let anyDef = b.CreateClassDef("std.core", "Any", "Any", isClass: false)
        let anyTy = c.GetClassTy(anyDef, ArrayList<Type>())
        anyDef.SetType(anyTy)
        let ptr = c.GetCPointerTy(c.GetUnitTy())
        let args = ArrayList<Type>([c.GetRefTy(anyTy), c.GetCPointerTy(c.GetUInt8Ty()), ptr, ptr])
        let report = b.CreateFunction(c.GetFuncTy(args, c.GetInt32Ty()), "reportResetFailureV1",
            srcCodeIdentifier: "reportResetFailureV1", packageName: "std.core")
        report.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
        report.EnableAttr(Attribute.IMPORTED)
        FixturePackageInit(b)
        let pkg = b.context.GetCurPackage().getOrThrow()
        let arena = ChirArenaPackage.BuildFromLegacyPackage(pkg)
        let bodyId = expectReleased.map({ fn => arena.FindFunctionId(fn).getOrThrow() })
        if (let Some(id) <- bodyId) { @Assert(arena.HasBody(id)) }
        let modules = TestGenPackageModules(CHIRData(b.context, pkg), opts, false,
            DiagnosticEngine(), arenaPackage: Some(arena))
        if (let Some(id) <- bodyId) { @Expect(!arena.HasBody(id)) }
        return modules
    }

    @TestCase
    public func importedGenericChainEmitsVerifiedOptimizationBodies(): Unit {
        let b = CHIRBuilder(CHIRContext())
        b.CreatePackage("split_test")
        let outer = SplitFunction(b, "upstream_instance", 85)
        outer.EnableAttr(Attribute.IMPORTED)
        outer.EnableAttr(Attribute.GENERIC_INSTANTIATED)
        let middle = SplitFunction(b, "middle", 36)
        middle.EnableAttr(Attribute.IMPORTED)
        middle.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        let leaf = SplitFunction(b, "frozen_leaf", 25)
        leaf.EnableAttr(Attribute.IMPORTED)
        leaf.SetLinkTypeInfo(BasicLinkage.WEAK_ODR)
        Call(b, Entry(outer), middle)
        Call(b, Entry(middle), leaf)
        for (fn in [outer, middle, leaf]) { Entry(fn).AppendTerminator(b.CreateExit(None, Entry(fn))) }
        for (i in 0..4) {
            let caller = SplitFunction(b, "caller_" + i.toString(), 320)
            Call(b, Entry(caller), outer)
            Entry(caller).AppendTerminator(b.CreateExit(None, Entry(caller)))
        }
        let mods = EmitFixture(b, SplitOptions(4u64))
        try {
            var completeChains: Int64 = 0
            for (mod in mods) {
                let checked = VerifyModule(mod)
                if (!checked.ok) { eprintln(checked.message) }
                @Assert(checked.ok)
                var copies: Int64 = 0
                for (fn in [outer, middle, leaf]) {
                    try (name = unsafe { LibC.mallocCString(fn.GetIdentifierWithoutPrefix()) }.asResource()) {
                        let raw = unsafe { LLVMGetNamedFunction(mod.raw, name.value) }
                        if (!raw.isNull() && unsafe { LLVMIsDeclaration(raw) } == 0 &&
                            unsafe { LLVMGetLinkage(raw) } == LLVMLinkageValue(LLVMLinkage.AvailableExternally)) {
                            copies++
                        }
                    }
                }
                if (copies == 3) { completeChains++ }
            }
            @Expect(completeChains > 0, true)
        } finally { ClearPackageModules(mods) }
    }

    @TestCase
    public func sharedGenericOverlapChoosesTheHeavierFeasiblePartition(): Unit {
        let b = CHIRBuilder(CHIRContext())
        b.CreatePackage("split_test")
        let first = SplitFunction(b, "first", 350)
        let filler = SplitFunction(b, "unrelated", 310)
        let second = SplitFunction(b, "second", 300)
        let shared = SplitFunction(b, "shared", 74)
        shared.EnableAttr(Attribute.GENERIC_INSTANTIATED)
        for (caller in [first, second]) { Call(b, Entry(caller), shared) }
        for (fn in [first, second, filler, shared]) { Entry(fn).AppendTerminator(b.CreateExit(None, Entry(fn))) }
        let parts = CHIRSplitter(SplitContext(b, SplitOptions(2u64))).SplitCHIRPackage()
        @Expect(parts[0].OwnsFunction(first) && parts[0].OwnsFunction(second), true)
        @Expect(parts[1].OwnsFunction(filler), true)
    }

    @TestCase
    public func streamingOrderRanksWorkAndKeepsInitWithItsOwner(): Unit {
        for (reverse in [false, true]) {
            let b = CHIRBuilder(CHIRContext())
            b.CreatePackage("split_test")
            let initFn = SplitFunction(b, "init", 0)
            b.context.GetCurPackage().getOrThrow().SetPackageInitFunc(initFn)
            Entry(initFn).AppendTerminator(b.CreateExit(None, Entry(initFn)))
            let parent = b.CreateStructDef("split_test", "Record")
            parent.SetType(b.context.GetStructTy(parent, ArrayList<Type>()))
            let ctor = SplitFunction(b, "new_record", 60)
            ctor.SetFuncKind(FuncKind.STRUCT_CONSTRUCTOR)
            ctor.SetOuterDeclaredOrExtendedDef(parent)
            Entry(ctor).AppendTerminator(b.CreateExit(None, Entry(ctor)))
            for (size in if (reverse) { [320, 350] } else { [350, 320] }) {
                let fn = SplitFunction(b, "f" + size.toString(), size)
                Call(b, Entry(fn), ctor)
                Entry(fn).AppendTerminator(b.CreateExit(None, Entry(fn)))
            }
            let parts = CHIRSplitter(SplitContext(b, SplitOptions(2u64))).SplitCHIRPackage()
            for (i in 0..parts.size) {
                @Expect(parts[i].subCHIRPackageIdx, i)
                @Expect(parts[i].mainModule, parts[i].OwnsFunction(initFn))
            }
            @Expect(parts[0].exprNumInChirFuncs + parts[0].importedExprNum >
                parts[1].exprNumInChirFuncs + parts[1].importedExprNum, true)
            // The initializer and constructor are owned by the second partition.
            // Ranking by owned expressions alone would put it first.
            @Expect(parts[1].OwnsFunction(initFn) && parts[1].OwnsFunction(ctor), true)
            @Expect(parts[0].exprNumInChirFuncs < parts[1].exprNumInChirFuncs, true)
            @Expect(parts[0].importedExprNum, ctor.GetExpressionsNum())
        }
    }

    @TestCase
    public func graphSplitKeepsOneOwnerForSameNameNodes(): Unit {
        let b = CHIRBuilder(CHIRContext())
        b.CreatePackage("split_test")
        for (size in [350, 300]) {
            let fn = SplitFunction(b, "same_name", size)
            Entry(fn).AppendTerminator(b.CreateExit(None, Entry(fn)))
        }
        let parts = CHIRSplitter(SplitContext(b, SplitOptions(2u64))).SplitCHIRPackage()
        @Assert(parts.size == 2)
        var owners: Int64 = 0
        for (part in parts) {
            for (fn in part.chirFuncs where fn.GetIdentifierWithoutPrefix() == "same_name") { owners++ }
        }
        @Expect(owners, 1)
    }

    @TestCase
    public func addressTakenLinkOnceOwnerSurvivesPartitionOptimization(): Unit {
        let b = CHIRBuilder(CHIRContext())
        b.CreatePackage("split_test")
        let leaf = SplitFunction(b, "odr_leaf", 0)
        leaf.SetLinkTypeInfo(BasicLinkage.LINKONCE_ODR)
        Entry(leaf).AppendTerminator(b.CreateExit(None, Entry(leaf)))
        let caller = SplitFunction(b, "odr_caller", 0)
        Call(b, Entry(caller), leaf)
        Entry(caller).AppendTerminator(b.CreateExit(None, Entry(caller)))

        // Fix the partition boundary: no local uses in the owner, both a direct call
        // and an escaping function pointer in the module that borrows its body.
        let ctx = SplitContext(b, SplitOptions(2u64))
        let owner = SubCHIRPackage(2, index: 0)
        let consumer = SubCHIRPackage(2, index: 1)
        owner.AddFunction(FixturePackageInit(b))
        owner.AddFunction(leaf)
        consumer.AddFunction(caller)
        consumer.AddImportedInlineFunc(leaf)
        try {
            let ownerCG = CGModule(owner, ctx)
            ctx.AddCGModule(ownerCG)
            let cg = CGModule(consumer, ctx)
            ctx.AddCGModule(cg)
            let imported = cg.GetOrInsertCGFunction(leaf).GetRawFunction()
            let slot = GetOrInsertCodeGenGlobal(cg, "escaped_leaf", unsafe { LLVMTypeOf(imported) })
            unsafe { LLVMSetInitializer(slot, imported) }
            // Codegen can set LLVM global linkage directly, without CHIR metadata.
            let byteTy = unsafe { LLVMInt8TypeInContext(ownerCG.GetLLVMContext().raw) }
            let data = GetOrInsertCodeGenGlobal(ownerCG, "odr_data", byteTy)
            let unused = GetOrInsertCodeGenGlobal(ownerCG, "odr_unused", byteTy)
            for (gv in [data, unused]) {
                unsafe {
                    LLVMSetInitializer(gv, LLVMConstNull(byteTy))
                    LLVMSetLinkage(gv, LLVMLinkageValue(LLVMLinkage.LinkOnceODR))
                }
            }
            let decl = GetOrInsertCodeGenGlobal(cg, "odr_data", unsafe { LLVMInt8TypeInContext(cg.GetLLVMContext().raw) })
            let dataSlot = GetOrInsertCodeGenGlobal(cg, "escaped_data", unsafe { LLVMTypeOf(decl) })
            unsafe { LLVMSetInitializer(dataSlot, decl) }
            GenSubCHIRPackages(ctx)
            @Expect(unsafe { LLVMGetLinkage(data) }, LLVMLinkageValue(LLVMLinkage.WeakODR))
            @Expect(unsafe { LLVMGetLinkage(unused) }, LLVMLinkageValue(LLVMLinkage.LinkOnceODR))
            let mods = ctx.ReleaseLLVMModules()
            try (name = unsafe { LibC.mallocCString("odr_leaf") }.asResource()) {
                for (i in 0..mods.size) {
                    let mod = mods[i]
                    let raw = unsafe { LLVMGetNamedFunction(mod.raw, name.value) }
                    @Assert(!raw.isNull())
                    @Assert(unsafe { LLVMIsDeclaration(raw) } == 0)
                    let expected = if (i == 0) { LLVMLinkage.WeakODR } else { LLVMLinkage.AvailableExternally }
                    @Expect(unsafe { LLVMGetLinkage(raw) }, LLVMLinkageValue(expected))
                    @Expect(unsafe { LLVMGetFirstUse(raw) }.isNull(), i == 0)
                    @Assert(VerifyModule(mod).ok)
                    @Assert(RunLLVMPasses(mod, "default<O2>").ok)
                    let after = unsafe { LLVMGetNamedFunction(mod.raw, name.value) }
                    @Assert(!after.isNull())
                    @Expect(unsafe { LLVMIsDeclaration(after) } != 0, i == 1)
                    if (i == 1) { @Expect(unsafe { LLVMGetInitializer(slot) }.toUIntNative(), after.toUIntNative()) }
                }
            } finally { ClearPackageModules(mods) }
        } finally { ctx.Clear() }
    }

    @TestCase
    public func availableExternallyImportPreservesOwnerExternalLinkageAndLocalizesInternalSymbols(): Unit {
        let (b, _, callers) = ImportFixture(2)
        // CHIR's throw outliner emits an objcopy-safe block name.
        let outlined = SplitFunction(b, "helper.throw.split_test.block.3", 0)
        outlined.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        outlined.EnableAttr(Attribute.NO_INLINE)
        outlined.EnableAttr(Attribute.COMPILER_ADD)
        outlined.EnableAttr(Attribute.NO_REFLECT_INFO)
        Entry(outlined).AppendTerminator(b.CreateExit(None, Entry(outlined)))
        for (fn in callers) {
            Call(b, Entry(fn), outlined)
            Entry(fn).AppendTerminator(b.CreateExit(None, Entry(fn)))
        }
        let opts = SplitOptions(2u64)
        let mods = EmitFixture(b, opts)
        try {
            var owners: Int64 = 0
            var imports: Int64 = 0
            for (mod in mods) {
                try (name = unsafe { LibC.mallocCString("leaf") }.asResource()) {
                    let raw = unsafe { LLVMGetNamedFunction(mod.raw, name.value) }
                    @Assert(!raw.isNull())
                    @Expect(unsafe { LLVMIsDeclaration(raw) }, 0)
                    let linkage = unsafe { LLVMGetLinkage(raw) }
                    if (linkage == LLVMLinkageValue(LLVMLinkage.AvailableExternally)) { imports++ }
                    if (linkage == LLVMLinkageValue(LLVMLinkage.External)) { owners++ }
                }
            }
            @Expect(owners, 1)
            @Expect(imports, 1)
            @Expect(opts.symbolsNeedLocalized.contains("leaf"), true)
            @Expect(opts.symbolsNeedLocalized.contains("helper.throw.split_test.block.3"), true)
            @Expect(opts.symbolsNeedLocalized.contains("helper.throw.split_test.#3"), false)
        } finally { ClearPackageModules(mods) }
    }

    @TestCase
    public func availableExternallyImportFailClosedExclusionsAndParallelEmissionSafety(): Unit {
        let (b, leaf, callers) = ImportFixture(4)
        let opts = SplitOptions(4u64)
        let noInline = SplitFunction(b, "no_inline", 0)
        noInline.EnableAttr(Attribute.NO_INLINE)
        let recursive = SplitFunction(b, "recursive", 0)
        Call(b, Entry(recursive), recursive)
        let dispatched = SplitFunction(b, "dispatched", 0)
        let block = Entry(dispatched)
        let intTy = b.context.GetInt64Ty()
        let receiver = b.CreateConstant(intTy, IntLiteral(17), block)
        block.AppendNonTerminatorExpression(receiver)
        block.AppendNonTerminatorExpression(b.CreateInvoke(b.context.GetUnitTy(), InvokeCallContext(dispatched,
            receiver.GetResult().getOrThrow(), FuncCallContext(thisType: Some(intTy))), block))
        let generic = SplitFunction(b, "generic", 0)
        generic.AddGenericTypeParam(b.context.GetGenericTy("T"))
        let param = b.context.GetGenericTy("Element")
        let args = ArrayList<Type>([param])
        let genericStruct = b.CreateStructDef("split_test", "Container")
        let genericClass = b.CreateClassDef("split_test", "Node")
        let genericEnum = b.CreateEnumDef("split_test", "Choice")
        genericStruct.SetType(b.context.GetStructTy(genericStruct, args))
        genericClass.SetType(b.context.GetClassTy(genericClass, args))
        genericEnum.SetType(b.context.GetEnumTy(genericEnum, args))
        let withLambda = SplitFunction(b, "with_lambda", 0)
        let ty = leaf.GetFuncType().getOrThrow()
        let lambda = b.CreateLambda(ty, ty, Entry(withLambda))
        lambda.InitBody(b.CreateBlockGroup("lambda_body"))
        Entry(withLambda).AppendNonTerminatorExpression(lambda)
        let excluded = ArrayList<Function>([noInline, recursive, dispatched, generic, withLambda])
        let genericParents: Array<CustomTypeDef> = [genericStruct, genericClass, genericEnum]
        for (parent in genericParents) {
            parent.EnableAttr(Attribute.GENERIC)
            let method = SplitFunction(b, parent.GetIdentifier() + "_method", 0)
            method.SetOuterDeclaredOrExtendedDef(parent)
            excluded.add(method)
        }
        for (fn in excluded) { Entry(fn).AppendTerminator(b.CreateExit(None, Entry(fn))) }
        for (caller in callers) {
            for (fn in excluded) { Call(b, Entry(caller), fn) }
            Entry(caller).AppendTerminator(b.CreateExit(None, Entry(caller)))
        }
        let ctx = SplitContext(b, opts)
        let parts = CHIRSplitter(ctx).SplitCHIRPackage()
        var imports: Int64 = 0
        for (part in parts) {
            for (fn in part.chirImportedInlineFuncs) {
                @Expect(fn.nodeId, leaf.nodeId)
                @Expect(part.OwnsFunction(fn), false)
                imports++
            }
        }
        @Expect(imports, 3)
        let exclusions: Array<(GlobalOptions) -> Unit> = [
            { o => o.disableBackendOpt = true }, { o => o.enableCoverage = true },
            { o => o.optimizationLevel = OptimizationLevel.O1 }, { o => o.enableCompileDebug = true },
            { o => o.enIncrementalCompilation = true }, { o => o.ltoMod = LTOMode.THIN_LTO },
            { o => o.target.arch = ArchType.WASM32 }
        ]
        for (exclude in exclusions) {
            let disabled = SplitOptions(4u64)
            exclude(disabled)
            for (part in CHIRSplitter(SplitContext(b, disabled)).SplitCHIRPackage()) {
                @Expect(part.chirImportedInlineFuncs.isEmpty(), true)
            }
        }
        // Emit production-ready CHIR (lambda lowering normally precedes CodeGen).
        let (ready, shared, workers) = ImportFixture(4)
        for (fn in workers) { Entry(fn).AppendTerminator(ready.CreateExit(None, Entry(fn))) }
        let mods = EmitFixture(ready, SplitOptions(4u64), expectReleased: Some(shared))
        try {
            @Expect(mods.size, 4)
            for (mod in mods) {
                let checked = VerifyModule(mod)
                if (!checked.ok) { eprintln(checked.message) }
                @Expect(checked.ok, true)
                @Expect(mod.PrintToString().contains("@leaf("), true)
            }
        } finally { ClearPackageModules(mods) }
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

            var staticRootGlobal = LLVMNullValue()
            try (sName = unsafe { LibC.mallocCString("static_heap_root") }.asResource()) {
                staticRootGlobal = unsafe { LLVMAddGlobal(module.GetLLVMModule().getOrThrow().raw, refLLVM, sName.value) }
            }

            // 1) Positive: Direct call @llvm.cj.malloc.object (+ bitcast round-trip), invoke @llvm.cj.malloc.array,
            // and direct call @llvm.cj.malloc.array.generic MUST emit !cj.heap.slot !{}.
            let mallocFn = module.GetOrInsertFunction("heap_malloc_call_and_invoke", classFnTy)
            SetCangjieGC(mallocFn)
            module.SetExceptionIntrinsicPersonality(mallocFn)
            let mallocEntry = ir.CreateEntryBasicBlock(mallocFn, "entry")
            let mallocUnwind = ir.CreateBasicBlockAtEnd(mallocFn, "unwind")
            ir.SetInsertPoint(mallocEntry)
            let mallocObj = ir.CreateIntrinsicCallNoInvoke(MALLOC_OBJECT_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "heap.obj")
            let mallocObjCast = ir.CreateBitCast(ir.CreateBitCast(mallocObj, i64Ptr1, name: "mobj.c1"), refLLVM,
                name: "mobj.c2")
            let mallocObjCG = CGValue(mallocObjCast, CGType.GetOrCreate(module, classRefTy))
            let mallocField = ir.CreateGEP(mallocObjCG, ArrayList<UInt64>([0u64]), name: "mobj.next")
            let _ = ir.CallGCReadRef(mallocObjCast, mallocField.GetRawValue())
            let _ = ir.CallGCWrite(unsafe { LLVMGetParam(mallocFn, 1u32) }, mallocObjCast, mallocField.GetRawValue(),
                GCWriteStrength.STRONG)
            var invokedArr = LLVMNullValue()
            try (unwindScope = CodeGenUnwindBlockScope(module, mallocUnwind)) {
                invokedArr = ir.CreateIntrinsicCall(MALLOC_ARRAY_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                    ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt64(4), ir.GetInt64(8)]), name: "heap.arr.inv")
            }
            let invElemVal = CGValue(unsafe { LLVMGetParam(mallocFn, 1u32) }, CGType.GetOrCreate(module, classRefTy))
            let _ = ir.CallArrayIntrinsicGet(heapArrTy, invokedArr, ir.GetInt64(0), false)
            let _ = ir.CallArrayIntrinsicSet(heapArrTy, invokedArr, ir.GetInt64(0), invElemVal, false)
            let genericArr = ir.CreateIntrinsicCallNoInvoke(MALLOC_ARRAY_GENERIC_INTRINSIC_NAME,
                ArrayList<LLVMTypeRef>(), ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt64(4)]),
                name: "heap.arr.gen")
            let _ = ir.CallArrayIntrinsicGet(heapArrTy, genericArr, ir.GetInt64(0), false)
            let _ = ir.CallArrayIntrinsicSet(heapArrTy, genericArr, ir.GetInt64(0), invElemVal, false)
            let _ = ir.CreateRetVoid()
            ir.SetInsertPoint(mallocUnwind)
            let mallocLp = ir.CreateLandingPad(0u32, name: "lp")
            ir.SetLandingPadCleanup(mallocLp, true)
            let _ = ir.CreateResume(mallocLp)

            // 2) Positive: Global escaped roots (`gcread.static.ref` / `gcread.weakref`) direct field rw
            // AND chained `gcread.ref` rooted in `gcread.static.ref` MUST emit !cj.heap.slot !{}.
            let globalRootFn = module.GetOrInsertFunction("global_root_and_chained_gcread", classFnTy)
            SetCangjieGC(globalRootFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(globalRootFn, "entry"))
            let grVal = unsafe { LLVMGetParam(globalRootFn, 1u32) }
            let staticObj = ir.CallGCReadStaticRef(staticRootGlobal)
            let staticObjField = ir.CreateGEP(CGValue(staticObj, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "static.next")
            let childFromStatic = ir.CallGCReadRef(staticObj, staticObjField.GetRawValue())
            let _ = ir.CallGCWrite(grVal, staticObj, staticObjField.GetRawValue(), GCWriteStrength.STRONG)
            let childField = ir.CreateGEP(CGValue(childFromStatic, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "child.next")
            let grandChild = ir.CallGCReadRef(childFromStatic, childField.GetRawValue())
            let _ = ir.CallGCWrite(grVal, childFromStatic, childField.GetRawValue(), GCWriteStrength.STRONG)
            let grandChildField = ir.CreateGEP(CGValue(grandChild, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "grandchild.next")
            let _ = ir.CallGCReadRef(grandChild, grandChildField.GetRawValue())

            let weakObj = ir.CallGCReadWeakRef(ArrayList<LLVMValueRef>([staticObj, staticObjField.GetRawValue()]))
            let weakObjField = ir.CreateGEP(CGValue(weakObj, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "weak.next")
            let _ = ir.CallGCReadRef(weakObj, weakObjField.GetRawValue())
            let _ = ir.CallGCWrite(grVal, weakObj, weakObjField.GetRawValue(), GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            // 3) Positive: Pure-heap select and pure-heap phi (ALL arms positively proven via MALLOC/gcread.static)
            // plus chained gcread.ref through a pure global-root select.
            let pureJoinFn = module.GetOrInsertFunction("pure_heap_select_and_phi", condFnTy)
            SetCangjieGC(pureJoinFn)
            let pjEntry = ir.CreateEntryBasicBlock(pureJoinFn, "entry")
            let pjLeft = ir.CreateBasicBlockAtEnd(pureJoinFn, "left")
            let pjRight = ir.CreateBasicBlockAtEnd(pureJoinFn, "right")
            let pjMerge = ir.CreateBasicBlockAtEnd(pureJoinFn, "merge")
            ir.SetInsertPoint(pjEntry)
            let pjCond = unsafe { LLVMGetParam(pureJoinFn, 0u32) }
            let pjMallocA = ir.CreateIntrinsicCallNoInvoke(MALLOC_OBJECT_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "pj.malloc.a")
            let pjMallocB = ir.CreateIntrinsicCallNoInvoke(MALLOC_OBJECT_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "pj.malloc.b")
            let pureSel = ir.CreateSelect(pjCond, pjMallocA, pjMallocB, name: "pure.sel")
            let pureSelField = ir.CreateGEP(CGValue(pureSel, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "pure.sel.next")
            let _ = ir.CallGCReadRef(pureSel, pureSelField.GetRawValue())

            let pjStaticA = ir.CallGCReadStaticRef(staticRootGlobal)
            let pjStaticAWeakField = ir.CreateGEP(CGValue(pjStaticA, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "pj.static.weak.slot")
            let pjWeakB = ir.CallGCReadWeakRef(ArrayList<LLVMValueRef>([pjStaticA, pjStaticAWeakField.GetRawValue()]))
            let pureGlobalSel = ir.CreateSelect(pjCond, pjStaticA, pjWeakB, name: "pure.global.sel")
            let pureGlobalSelField = ir.CreateGEP(CGValue(pureGlobalSel, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "pure.global.sel.next")
            let chainedFromGlobalSel = ir.CallGCReadRef(pureGlobalSel, pureGlobalSelField.GetRawValue())
            let chainedFromGlobalSelField = ir.CreateGEP(
                CGValue(chainedFromGlobalSel, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "pure.global.chained.next")
            let _ = ir.CallGCReadRef(chainedFromGlobalSel, chainedFromGlobalSelField.GetRawValue())

            let _ = ir.CreateCondBr(pjCond, pjLeft, pjRight)
            ir.SetInsertPoint(pjLeft)
            let _ = ir.CreateBr(pjMerge)
            ir.SetInsertPoint(pjRight)
            let _ = ir.CreateBr(pjMerge)
            ir.SetInsertPoint(pjMerge)
            let purePhi = ir.CreatePHI(refLLVM, name: "pure.phi")
            ir.AddIncoming(purePhi, ArrayList<LLVMValueRef>([pjMallocA, pjStaticA]),
                ArrayList<LLVMBasicBlockRef>([pjLeft, pjRight]))
            let purePhiField = ir.CreateGEP(CGValue(purePhi, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "pure.phi.next")
            let _ = ir.CallGCReadRef(purePhi, purePhiField.GetRawValue())
            let _ = ir.CreateRetVoid()

            // 4) Negative (fail-closed): Mixed AS1 select (proven MALLOC + addrspacecast(alloca)) + bitcast attempt.
            let mixedSelFn = module.GetOrInsertFunction("mixed_select_fail_closed", condFnTy)
            SetCangjieGC(mixedSelFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(mixedSelFn, "entry"))
            let msCond = unsafe { LLVMGetParam(mixedSelFn, 0u32) }
            let msHeap = ir.CreateIntrinsicCallNoInvoke(MALLOC_OBJECT_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "ms.heap")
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

            // 5) Negative (fail-closed): Mixed AS1 phi (proven MALLOC + addrspacecast(alloca)).
            let mixedPhiFn = module.GetOrInsertFunction("mixed_phi_fail_closed", condFnTy)
            SetCangjieGC(mixedPhiFn)
            let mpEntry = ir.CreateEntryBasicBlock(mixedPhiFn, "entry")
            let mpLeft = ir.CreateBasicBlockAtEnd(mixedPhiFn, "left")
            let mpRight = ir.CreateBasicBlockAtEnd(mixedPhiFn, "right")
            let mpMerge = ir.CreateBasicBlockAtEnd(mixedPhiFn, "merge")
            ir.SetInsertPoint(mpEntry)
            let mpCond = unsafe { LLVMGetParam(mixedPhiFn, 0u32) }
            let mpHeap = ir.CreateIntrinsicCallNoInvoke(MALLOC_OBJECT_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "mp.heap")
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

            // 6) Negative (fail-closed): Direct alloca/addrspacecast, constant null, inttoptr, opaque call, global.
            let nonHeapOriginsFn = module.GetOrInsertFunction("non_heap_origins_fail_closed", classFnTy)
            SetCangjieGC(nonHeapOriginsFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(nonHeapOriginsFn, "entry"))
            let nhVal = unsafe { LLVMGetParam(nonHeapOriginsFn, 1u32) }
            let directAlloca = ir.CreateAddrSpaceCast(ir.CreateEntryAlloca(i8Ty, name: "dir.alloca"), refLLVM,
                name: "dir.alloca.as1")
            let nullRef = unsafe { LLVMConstNull(refLLVM) }
            // Supply a deliberately untracked IR constant to the provenance classifier.
            let intPtrRef = unsafe { LLVMConstIntToPtr(ir.GetInt64(4096), refLLVM) }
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

            // 7) Negative (fail-closed): Local-region call & invoke allocs (even if cast/treated as Class/RawArray).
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

            // 8) Negative (fail-closed): StructType, Interface, Modal ClassType, Modal RawArrayType
            // (using proven MALLOC bases so type-level fail-closed guards are tested independently of Argument).
            let structFn = module.GetOrInsertFunction("struct_field_fail_closed", classFnTy)
            SetCangjieGC(structFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(structFn, "entry"))
            let structPtr = ir.CreateIntrinsicCallNoInvoke(MALLOC_OBJECT_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "struct.base")
            let structVal = unsafe { LLVMGetParam(structFn, 1u32) }
            let structCG = CGValue(structPtr, CGType.GetOrCreate(module, context.GetRefTy(structTy)))
            let structFieldCG = ir.CreateGEP(structCG, ArrayList<UInt64>([0u64]), name: "box.item")
            let _ = ir.CallGCReadRef(structPtr, structFieldCG.GetRawValue())
            let _ = ir.CallGCWrite(structVal, structPtr, structFieldCG.GetRawValue(), GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            let ifaceFn = module.GetOrInsertFunction("interface_field_fail_closed", classFnTy)
            SetCangjieGC(ifaceFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(ifaceFn, "entry"))
            let ifacePtr = ir.CreateIntrinsicCallNoInvoke(MALLOC_OBJECT_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "iface.base")
            let ifaceVal = unsafe { LLVMGetParam(ifaceFn, 1u32) }
            let ifaceField = ir.CreateGEP(CGValue(ifacePtr, CGType.GetOrCreate(module, ifaceRefTy)),
                ArrayList<UInt64>([0u64]), name: "iface.next")
            let _ = ir.CallGCReadRef(ifacePtr, ifaceField.GetRawValue())
            let _ = ir.CallGCWrite(ifaceVal, ifacePtr, ifaceField.GetRawValue(), GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            let modalClassFn = module.GetOrInsertFunction("modal_class_fail_closed", classFnTy)
            SetCangjieGC(modalClassFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(modalClassFn, "entry"))
            let modalPtr = ir.CreateIntrinsicCallNoInvoke(MALLOC_OBJECT_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "modal.base")
            let modalVal = unsafe { LLVMGetParam(modalClassFn, 1u32) }
            let modalField = ir.CreateGEP(CGValue(modalPtr, CGType.GetOrCreate(module, modalClassRefTy)),
                ArrayList<UInt64>([0u64]), name: "modal.next")
            let _ = ir.CallGCReadRef(modalPtr, modalField.GetRawValue())
            let _ = ir.CallGCWrite(modalVal, modalPtr, modalField.GetRawValue(), GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            let localArrFn = module.GetOrInsertFunction("local_array_fail_closed", classFnTy)
            SetCangjieGC(localArrFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(localArrFn, "entry"))
            let localArrBase = ir.CreateIntrinsicCallNoInvoke(MALLOC_ARRAY_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt64(4), ir.GetInt64(8)]), name: "modal.arr.base")
            let localElemVal = CGValue(unsafe { LLVMGetParam(localArrFn, 1u32) }, CGType.GetOrCreate(module, classRefTy))
            let _ = ir.CallArrayIntrinsicGet(localArrTy, localArrBase, ir.GetInt64(0), false)
            let _ = ir.CallArrayIntrinsicSet(localArrTy, localArrBase, ir.GetInt64(0), localElemVal, false)
            let _ = ir.CallArrayIntrinsicGet(maybeLocalArrTy, localArrBase, ir.GetInt64(0), false)
            let _ = ir.CallArrayIntrinsicSet(maybeLocalArrTy, localArrBase, ir.GetInt64(0), localElemVal, false)
            let _ = ir.CreateRetVoid()

            let irText = module.GetLLVMModule().getOrThrow().PrintToString()

            // Positive expectations.
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "heap_malloc_call_and_invoke"), "!cj.heap.slot"), 6)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "global_root_and_chained_gcread"), "!cj.heap.slot"), 7)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "pure_heap_select_and_phi"), "!cj.heap.slot"), 4)

            // Negative fail-closed expectations (EVERY single one MUST be 0).
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "mixed_select_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "mixed_phi_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "non_heap_origins_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "local_alloc_call_and_invoke_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "struct_field_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "interface_field_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "modal_class_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "local_array_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func argumentParamsFailClosedForPeaAndLocalEscape(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let module = NewModule(builder, pkgName: "heap_slot_arg_fail_closed_test")
        try (ir = IRBuilder2(module)) {
            let classDef = builder.CreateClassDef("heap_slot_arg_fail_closed_test", "HeapNode")
            let classTy = context.GetClassTy(classDef, ArrayList<Type>())
            classDef.SetType(classTy)
            let classRefTy = context.GetRefTy(classTy)
            classDef.AddInstanceVar(MemberVarInfo("next", classRefTy))
            let heapArrTy = context.GetRawArrayTy(classRefTy)

            let llvmCtx = module.GetLLVMContext().raw
            let refLLVM = CGType.GetRefType(module.GetLLVMContext())
            let i8Ty = unsafe { LLVMInt8TypeInContext(llvmCtx) }
            let i64Ty = unsafe { LLVMInt64TypeInContext(llvmCtx) }
            let i8Ptr0 = unsafe { LLVMPointerType(i8Ty, 0u32) }
            let i64Ptr1 = unsafe { LLVMPointerType(i64Ty, 1u32) }
            let voidLLVM = unsafe { LLVMVoidTypeInContext(llvmCtx) }
            let classFnTy = TwoParamFunction(voidLLVM, refLLVM, refLLVM)

            // 1) Negative (fail-closed): ClassType parameter (simulating PEA stack-promoted closure `$Auto_Env`
            // or `@local!` passed across function boundary) + bitcast round-trip MUST NOT emit !cj.heap.slot.
            let classParamFn = module.GetOrInsertFunction("class_param_fail_closed", classFnTy)
            SetCangjieGC(classParamFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(classParamFn, "entry"))
            let objParam = unsafe { LLVMGetParam(classParamFn, 0u32) }
            let valParam = unsafe { LLVMGetParam(classParamFn, 1u32) }
            let objCast = ir.CreateBitCast(ir.CreateBitCast(objParam, i64Ptr1, name: "obj.c1"), refLLVM, name: "obj.c2")
            @Expect(ir.IsProvenManagedHeapBase(objParam), false)
            @Expect(ir.IsProvenManagedHeapBase(objCast), false)
            let fieldCG = ir.CreateGEP(CGValue(objCast, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "node.next")
            let _ = ir.CallGCReadRef(objCast, fieldCG.GetRawValue())
            let _ = ir.CallGCWrite(valParam, objCast, fieldCG.GetRawValue(), GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            // 2) Negative (fail-closed): RawArrayType parameter MUST NOT emit !cj.heap.slot.
            let arrParamFn = module.GetOrInsertFunction("raw_array_param_fail_closed", classFnTy)
            SetCangjieGC(arrParamFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(arrParamFn, "entry"))
            let arrParam = unsafe { LLVMGetParam(arrParamFn, 0u32) }
            let elemVal = CGValue(unsafe { LLVMGetParam(arrParamFn, 1u32) }, CGType.GetOrCreate(module, classRefTy))
            let _ = ir.CallArrayIntrinsicGet(heapArrTy, arrParam, ir.GetInt64(0), false)
            let _ = ir.CallArrayIntrinsicSet(heapArrTy, arrParam, ir.GetInt64(0), elemVal, false)
            let _ = ir.CreateRetVoid()

            // 3) Negative (fail-closed): Headerless `this` parameter (`THIS_PARAM_HAS_BP`).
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

            // 4) Negative (fail-closed): `sret` + headerless `this` receiver param 1 AND regular ClassType param 2
            // MUST BOTH fail closed (0 `!cj.heap.slot` total).
            let sretFn = module.GetOrInsertFunction("sret_and_non_receiver_params_fail_closed",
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
            let sretOtherField = ir.CreateGEP(CGValue(sretOtherObj, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "sret.other.next")
            let _ = ir.CallGCReadRef(sretOtherObj, sretOtherField.GetRawValue())
            let _ = ir.CreateRetVoid()

            let irText = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "class_param_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "raw_array_param_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "headerless_this_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "sret_and_non_receiver_params_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func gcreadRefFromUnprovenOrLocalMallocBaseFailClosed(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let module = NewModule(builder, pkgName: "heap_slot_gcread_chain_fail_closed_test")
        try (ir = IRBuilder2(module)) {
            let classDef = builder.CreateClassDef("heap_slot_gcread_chain_fail_closed_test", "HeapNode")
            let classTy = context.GetClassTy(classDef, ArrayList<Type>())
            classDef.SetType(classTy)
            let classRefTy = context.GetRefTy(classTy)
            classDef.AddInstanceVar(MemberVarInfo("next", classRefTy))

            let llvmCtx = module.GetLLVMContext().raw
            let refLLVM = CGType.GetRefType(module.GetLLVMContext())
            let i8Ty = unsafe { LLVMInt8TypeInContext(llvmCtx) }
            let i1Ty = unsafe { LLVMInt1TypeInContext(llvmCtx) }
            let i8Ptr0 = unsafe { LLVMPointerType(i8Ty, 0u32) }
            let voidLLVM = unsafe { LLVMVoidTypeInContext(llvmCtx) }
            let nullI8Ptr0 = unsafe { LLVMConstNull(i8Ptr0) }
            let classFnTy = TwoParamFunction(voidLLVM, refLLVM, refLLVM)
            let condFnTy = ThreeParamFunction(voidLLVM, i1Ty, refLLVM, refLLVM)

            var staticRootGlobal = LLVMNullValue()
            try (sName = unsafe { LibC.mallocCString("static_chain_root") }.asResource()) {
                staticRootGlobal = unsafe { LLVMAddGlobal(module.GetLLVMModule().getOrThrow().raw, refLLVM, sName.value) }
            }

            // 1) Negative (@local! -> @local!): gcread.ref from local-region alloc MUST NOT be proven managed heap.
            let localChainFn = module.GetOrInsertFunction("gcread_from_local_alloc_fail_closed", classFnTy)
            SetCangjieGC(localChainFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(localChainFn, "entry"))
            let localObj = ir.CreateIntrinsicCallNoInvoke("llvm.cj.malloc.local.object", ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "local.outer")
            let localField = ir.CreateGEP(CGValue(localObj, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "local.outer.next")
            let localNested = ir.CallGCReadRef(localObj, localField.GetRawValue())
            @Expect(ir.IsProvenManagedHeapBase(localNested), false)
            let localNestedField = ir.CreateGEP(CGValue(localNested, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "local.nested.next")
            let _ = ir.CallGCReadRef(localNested, localNestedField.GetRawValue())
            let _ = ir.CallGCWrite(unsafe { LLVMGetParam(localChainFn, 1u32) }, localNested,
                localNestedField.GetRawValue(), GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            // 2) Negative (Argument -> gcread.ref): object loaded via gcread.ref from a function Argument
            // MUST NOT be proven managed heap (checked on the loaded object itself and its own slot accesses,
            // orthogonal to whether the outer Argument itself failed closed).
            let paramChainFn = module.GetOrInsertFunction("gcread_from_param_nested_fail_closed", classFnTy)
            SetCangjieGC(paramChainFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(paramChainFn, "entry"))
            let paramObj = unsafe { LLVMGetParam(paramChainFn, 0u32) }
            let paramVal = unsafe { LLVMGetParam(paramChainFn, 1u32) }
            let paramField = ir.CreateGEP(CGValue(paramObj, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "param.outer.next")
            let nestedFromParam = ir.CallGCReadRef(paramObj, paramField.GetRawValue())
            @Expect(ir.IsProvenManagedHeapBase(nestedFromParam), false)
            let nestedFromParamField = ir.CreateGEP(CGValue(nestedFromParam, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "param.nested.slot")
            let _ = ir.CallGCReadRef(nestedFromParam, nestedFromParamField.GetRawValue())
            let _ = ir.CallGCWrite(paramVal, nestedFromParam, nestedFromParamField.GetRawValue(),
                GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            // 3) Negative (Nested double-PEA guard): object loaded via gcread.ref from a same-function
            // MALLOC_OBJECT MUST NOT be proven managed heap! Direct field read on `outer` emits 1 `!cj.heap.slot`
            // (guarded in-function by CJBarrierLowering.cpp:925 hasProvenNonHeapDestination), while accesses on
            // `inner` emit 0 `!cj.heap.slot` (total == 1, NOT 3).
            let nestedMallocFn = module.GetOrInsertFunction("gcread_from_malloc_object_nested_pea_fail_closed",
                classFnTy)
            SetCangjieGC(nestedMallocFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(nestedMallocFn, "entry"))
            let outerMalloc = ir.CreateIntrinsicCallNoInvoke(MALLOC_OBJECT_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "outer.malloc")
            let outerField = ir.CreateGEP(CGValue(outerMalloc, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "outer.next")
            let innerFromMalloc = ir.CallGCReadRef(outerMalloc, outerField.GetRawValue())
            @Expect(ir.IsProvenManagedHeapBase(innerFromMalloc), false)
            let innerField = ir.CreateGEP(CGValue(innerFromMalloc, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "inner.next")
            let _ = ir.CallGCReadRef(innerFromMalloc, innerField.GetRawValue())
            let _ = ir.CallGCWrite(unsafe { LLVMGetParam(nestedMallocFn, 1u32) }, innerFromMalloc,
                innerField.GetRawValue(), GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            // 4) Negative (Mixed Tier A + Tier B select feeding gcread.ref): select(gcread.static, MALLOC_OBJECT)
            // is valid for direct access (1 `!cj.heap.slot`), but chaining gcread.ref off it MUST fail closed (0).
            let mixedTierFn = module.GetOrInsertFunction("gcread_from_mixed_static_malloc_select_fail_closed",
                condFnTy)
            SetCangjieGC(mixedTierFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(mixedTierFn, "entry"))
            let mtCond = unsafe { LLVMGetParam(mixedTierFn, 0u32) }
            let mtStatic = ir.CallGCReadStaticRef(staticRootGlobal)
            let mtMalloc = ir.CreateIntrinsicCallNoInvoke(MALLOC_OBJECT_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "mt.malloc")
            let mtSel = ir.CreateSelect(mtCond, mtStatic, mtMalloc, name: "mt.sel")
            let mtSelField = ir.CreateGEP(CGValue(mtSel, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "mt.sel.next")
            let mtLoaded = ir.CallGCReadRef(mtSel, mtSelField.GetRawValue())
            @Expect(ir.IsProvenManagedHeapBase(mtLoaded), false)
            let mtLoadedField = ir.CreateGEP(CGValue(mtLoaded, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "mt.loaded.next")
            let _ = ir.CallGCReadRef(mtLoaded, mtLoadedField.GetRawValue())
            let _ = ir.CreateRetVoid()

            // 5) Negative (Mismatched owner + local slot in gcread.ref): proven static owner (op0) paired with
            // a local-region slot pointer (op1) MUST fail closed.
            let mismatchReadFn = module.GetOrInsertFunction("gcread_mismatched_owner_slot_fail_closed", classFnTy)
            SetCangjieGC(mismatchReadFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(mismatchReadFn, "entry"))
            let staticOwner = ir.CallGCReadStaticRef(staticRootGlobal)
            let mismatchLocal = ir.CreateIntrinsicCallNoInvoke("llvm.cj.malloc.local.object", ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "mismatch.local")
            let mismatchLocalSlot = ir.CreateGEP(CGValue(mismatchLocal, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "mismatch.local.slot")
            let badReadFromLocalSlot = ir.CallGCReadRef(staticOwner, mismatchLocalSlot.GetRawValue())
            @Expect(ir.IsProvenManagedHeapBase(badReadFromLocalSlot), false)
            let badReadField = ir.CreateGEP(CGValue(badReadFromLocalSlot, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "bad.read.next")
            let _ = ir.CallGCReadRef(badReadFromLocalSlot, badReadField.GetRawValue())
            let _ = ir.CallGCWrite(unsafe { LLVMGetParam(mismatchReadFn, 1u32) }, badReadFromLocalSlot,
                badReadField.GetRawValue(), GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            let irText = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "gcread_from_local_alloc_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "gcread_from_malloc_object_nested_pea_fail_closed"), "!cj.heap.slot"), 1)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "gcread_from_mixed_static_malloc_select_fail_closed"), "!cj.heap.slot"), 1)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "gcread_mismatched_owner_slot_fail_closed"), "!cj.heap.slot"), 0)

            // Verify specifically that the nested accesses on `nestedFromParam` exist (positive control)
            // and do not carry `!cj.heap.slot`.
            let paramChainIR = ExtractFunctionIR(irText, "gcread_from_param_nested_fail_closed")
            var nestedSlotCandidateCount: Int64 = 0
            var nestedSlotMetadataCount: Int64 = 0
            for (line in paramChainIR.split("\n")) {
                if ((line.contains("@llvm.cj.gcread.ref(") || line.contains("@llvm.cj.gcwrite.ref(")) &&
                    line.contains("%gcread.ref,")) {
                    nestedSlotCandidateCount++
                    if (line.contains("!cj.heap.slot")) {
                        nestedSlotMetadataCount++
                    }
                }
            }
            @Expect(nestedSlotCandidateCount, 2)
            @Expect(nestedSlotMetadataCount, 0)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func tierASlotOriginAndWeakRefFailClosed(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let module = NewModule(builder, pkgName: "heap_slot_tier_a_slot_origin_test")
        try (ir = IRBuilder2(module)) {
            let classDef = builder.CreateClassDef("heap_slot_tier_a_slot_origin_test", "HeapNode")
            let classTy = context.GetClassTy(classDef, ArrayList<Type>())
            classDef.SetType(classTy)
            let classRefTy = context.GetRefTy(classTy)
            classDef.AddInstanceVar(MemberVarInfo("next", classRefTy))

            let llvmCtx = module.GetLLVMContext().raw
            let refLLVM = CGType.GetRefType(module.GetLLVMContext())
            let i8Ty = unsafe { LLVMInt8TypeInContext(llvmCtx) }
            let i8Ptr0 = unsafe { LLVMPointerType(i8Ty, 0u32) }
            let voidLLVM = unsafe { LLVMVoidTypeInContext(llvmCtx) }
            let nullI8Ptr0 = unsafe { LLVMConstNull(i8Ptr0) }

            var staticRootGlobal = LLVMNullValue()
            try (sName = unsafe { LibC.mallocCString("tier_a_static_root") }.asResource()) {
                staticRootGlobal = unsafe { LLVMAddGlobal(module.GetLLVMModule().getOrThrow().raw, refLLVM, sName.value) }
            }

            // 1) Negative: `gcread.static.ref` on non-GlobalVariable AS0 pointers (alloca slot & AS0 parameter
            // fallback like IRBuilder.cj:1249) MUST fail closed.
            let badStaticFn = module.GetOrInsertFunction("gcread_static_non_global_slot_fail_closed",
                TwoParamFunction(voidLLVM, i8Ptr0, refLLVM))
            SetCangjieGC(badStaticFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(badStaticFn, "entry"))
            let allocaSlot = ir.CreateEntryAlloca(refLLVM, name: "stack.static.slot")
            let paramSlot = unsafe { LLVMGetParam(badStaticFn, 0u32) }
            let valParam = unsafe { LLVMGetParam(badStaticFn, 1u32) }
            let fromAllocaStatic = ir.CallGCReadStaticRef(allocaSlot)
            let fromParamStatic = ir.CallGCReadStaticRef(paramSlot)
            @Expect(ir.IsProvenManagedHeapBase(fromAllocaStatic), false)
            @Expect(ir.IsProvenManagedHeapBase(fromParamStatic), false)
            for (badObj in ArrayList<LLVMValueRef>([fromAllocaStatic, fromParamStatic])) {
                let badField = ir.CreateGEP(CGValue(badObj, CGType.GetOrCreate(module, classRefTy)),
                    ArrayList<UInt64>([0u64]), name: "bad.static.next")
                let _ = ir.CallGCReadRef(badObj, badField.GetRawValue())
                let _ = ir.CallGCWrite(valParam, badObj, badField.GetRawValue(), GCWriteStrength.STRONG)
            }
            let _ = ir.CreateRetVoid()

            // 2) Negative: `gcread.weakref` with mismatched static owner + same-function MALLOC slot
            // MUST fail closed.
            let badWeakFn = module.GetOrInsertFunction("gcread_weak_mismatched_slot_fail_closed",
                TwoParamFunction(voidLLVM, refLLVM, refLLVM))
            SetCangjieGC(badWeakFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(badWeakFn, "entry"))
            let wkStaticOwner = ir.CallGCReadStaticRef(staticRootGlobal)
            let wkMallocObj = ir.CreateIntrinsicCallNoInvoke(MALLOC_OBJECT_INTRINSIC_NAME, ArrayList<LLVMTypeRef>(),
                ArrayList<LLVMValueRef>([nullI8Ptr0, ir.GetInt32(24)]), name: "wk.malloc")
            let wkMallocSlot = ir.CreateGEP(CGValue(wkMallocObj, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "wk.malloc.slot")
            let badWeakObj = ir.CallGCReadWeakRef(ArrayList<LLVMValueRef>([wkStaticOwner, wkMallocSlot.GetRawValue()]))
            @Expect(ir.IsProvenManagedHeapBase(badWeakObj), false)
            let badWeakField = ir.CreateGEP(CGValue(badWeakObj, CGType.GetOrCreate(module, classRefTy)),
                ArrayList<UInt64>([0u64]), name: "bad.weak.next")
            let _ = ir.CallGCReadRef(badWeakObj, badWeakField.GetRawValue())
            let _ = ir.CallGCWrite(unsafe { LLVMGetParam(badWeakFn, 1u32) }, badWeakObj,
                badWeakField.GetRawValue(), GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            let irText = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "gcread_static_non_global_slot_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "gcread_weak_mismatched_slot_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func weakReferentLoadViaHandleLoadExprCarriesHeapSlot(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let module = NewModule(builder, pkgName: "heap_slot_weak_referent_test")
        try (ir = IRBuilder2(module)) {
            let nodeDef = builder.CreateClassDef("heap_slot_weak_referent_test", "HeapNode")
            let nodeTy = context.GetClassTy(nodeDef, ArrayList<Type>())
            nodeDef.SetType(nodeTy)
            let nodeRefTy = context.GetRefTy(nodeTy)
            nodeDef.AddInstanceVar(MemberVarInfo("next", nodeRefTy))
            // Real std.core Reference._value referent field (GCWriteStrength.cj:71-76).
            let referenceDef = builder.CreateClassDef("std.core", "Reference", "Reference")
            let referenceTy = context.GetClassTy(referenceDef, ArrayList<Type>())
            referenceDef.SetType(referenceTy)
            let referenceRefTy = context.GetRefTy(referenceTy)
            referenceDef.AddInstanceVar(MemberVarInfo("_value", nodeRefTy))

            // CHIR: %ger = GetElementRef(%ref, [0]) ; %v = Load(%ger)
            let chirFn = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([referenceRefTy]), context.GetUnitTy()),
                "_CNweakReferentLoad", srcCodeIdentifier: "weakReferentLoad", packageName: "heap_slot_weak_referent_test")
            let body = builder.CreateBlockGroup(chirFn)
            chirFn.InitBody(body)
            let block = builder.CreateBlock(body)
            body.SetEntryBlock(block)
            let param = builder.CreateParameter(referenceRefTy, DebugLocation(), chirFn)
            let ger = builder.CreateGetElementRef(context.GetRefTy(nodeRefTy), param, ArrayList<UInt64>([0u64]), block)
            block.AppendExpression(ger)
            let load = builder.CreateLoad(nodeRefTy, ger.GetResult().getOrThrow(), block)
            block.AppendExpression(load)
            block.AppendTerminator(builder.CreateExit(None, block))
            let state = FixtureState(builder, chirFn)
            let loadExpr = state.ExpressionAt(state.reader.ReadLink(state.reader.ReadBlock(state.Root().entry).firstExpr).next)
            @Expect(IsWeakReferentLoad(ir, loadExpr.Operand(0), loadExpr), true)

            let llvmCtx = module.GetLLVMContext().raw
            let refLLVM = CGType.GetRefType(module.GetLLVMContext())
            let voidLLVM = unsafe { LLVMVoidTypeInContext(llvmCtx) }
            var staticRootGlobal = LLVMNullValue()
            try (sName = unsafe { LibC.mallocCString("weak_referent_static_root") }.asResource()) {
                staticRootGlobal = unsafe { LLVMAddGlobal(module.GetLLVMModule().getOrThrow().raw, refLLVM, sName.value) }
            }

            // Positive: static-rooted Reference owner -> production HandleLoadExpr weak read of Reference._value
            // -> field read/write on the weak-read result MUST carry !cj.heap.slot !{}.
            let weakFn = module.GetOrInsertFunction("weak_referent_load_heap_slot",
                TwoParamFunction(voidLLVM, refLLVM, refLLVM))
            SetCangjieGC(weakFn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(weakFn, "entry"))
            let owner = ir.CallGCReadStaticRef(staticRootGlobal)
            @Expect(ir.IsProvenManagedHeapBase(owner), true)
            let referentSlot = ir.CreateGEP(CGValue(owner, CGType.GetOrCreate(module, referenceRefTy)),
                ArrayList<UInt64>([0u64]), name: "ref.referent.slot")
            module.SetOrUpdateMappedCGValue(loadExpr.Operand(0),
                CGValue(referentSlot.GetRawValue(), CGType.GetOrCreate(module, context.GetRefTy(nodeRefTy))))
            let weakObj = HandleLoadExpr(ir, loadExpr)
            @Expect(ir.IsProvenManagedHeapBase(weakObj), true)
            let weakField = ir.CreateGEP(CGValue(weakObj, CGType.GetOrCreate(module, nodeRefTy)),
                ArrayList<UInt64>([0u64]), name: "weak.next")
            let _ = ir.CallGCReadRef(weakObj, weakField.GetRawValue())
            let _ = ir.CallGCWrite(unsafe { LLVMGetParam(weakFn, 1u32) }, weakObj, weakField.GetRawValue(),
                GCWriteStrength.STRONG)
            let _ = ir.CreateRetVoid()

            let irText = module.GetLLVMModule().getOrThrow().PrintToString()
            let fnIR = ExtractFunctionIR(irText, "weak_referent_load_heap_slot")
            @Expect(CountOccurrences(fnIR, "@llvm.cj.gcread.weakref("), 1)
            @Expect(CountOccurrences(fnIR, "@llvm.cj.gcread.static.ref("), 1)
            @Expect(CountOccurrences(fnIR, "@llvm.cj.gcread.ref("), 1)
            @Expect(CountOccurrences(fnIR, "@llvm.cj.gcwrite"), 1)
            @Expect(CountOccurrences(fnIR, "!cj.heap.slot"), 2)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func indirectNamedCalleeFailClosed(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let module = NewModule(builder, pkgName: "heap_slot_indirect_test")
        try (ir = IRBuilder2(module)) {
            let classDef = builder.CreateClassDef("heap_slot_indirect_test", "HeapNode")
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

            // Negative: Indirect call & invoke through local SSA function pointers named identically to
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

            let irText = module.GetLLVMModule().getOrThrow().PrintToString()
            @Expect(CountOccurrences(ExtractFunctionIR(irText, "indirect_named_callee_fail_closed"), "!cj.heap.slot"), 0)
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func boxedDebugFieldStoreKeepsManagedAddressSpace(): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let module = NewModule(builder, pkgName: "boxed_debug_store_test")
        try (ir = IRBuilder2(module)) {
            let int = context.GetInt64Ty()
            let aggregate = context.GetTupleTy(ArrayList<Type>([int]))
            let signature = context.GetFuncTy(ArrayList<Type>([aggregate, int]), context.GetUnitTy())
            let chirFn = builder.CreateFunction(signature, "store")
            let destination = builder.CreateParameter(aggregate, INVALID_LOCATION, chirFn)
            let value = builder.CreateParameter(int, INVALID_LOCATION, chirFn)
            let group = builder.CreateBlockGroup(chirFn)
            chirFn.InitBody(group)
            let block = builder.CreateBlock(group)
            group.SetEntryBlock(block)
            block.AppendExpression(builder.CreateStoreElementRef(value, destination, ArrayList<UInt64>([0u64]), block))
            block.AppendTerminator(builder.CreateExit(None, block))
            let state = FixtureState(builder, chirFn)
            let store = state.ExpressionAt(state.reader.ReadBlock(state.Root().entry).firstExpr)

            let ctx = module.GetLLVMContext().raw
            let boxedType = CGType.GetRefType(module.GetLLVMContext())
            let voidTy = unsafe { LLVMVoidTypeInContext(ctx) }
            let i64Ty = unsafe { LLVMInt64TypeInContext(ctx) }
            let fn = module.GetOrInsertFunction("store", TwoParamFunction(voidTy, boxedType, i64Ty))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let box = unsafe { LLVMGetParam(fn, 0u32) }
            let layout = CGType.GetOrCreate(module, aggregate).GetLLVMType()
            module.SetBoxedValuesToLoad(store.Operand(1), unsafe { LLVMPointerType(layout, 0u32) }, box)
            ir.CreateLoadInstForParameter(store)
            let address = module.GetMappedCGValue(store.Operand(1)).GetRawValue()
            ir.CreateRetVoid()

            @Expect(unsafe { LLVMGetPointerAddressSpace(LLVMTypeOf(address)) }, 1u32)
            @Expect(module.GetCGContext().GetBasePtrOf(address).map({ base => base.toUIntNative() }),
                Some(box.toUIntNative()))
            @Expect(module.Verify(), true)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func coldBranchWeightsRequireConditionalBranch(): Unit {
        let module = NewModule(CHIRBuilder(CHIRContext()), pkgName: "cold_weights_guard_test")
        try (ir = IRBuilder2(module)) {
            let voidTy = unsafe { LLVMVoidTypeInContext(module.GetLLVMContext().raw) }
            let fn = module.GetOrInsertFunction("unconditional", ZeroParamFunction(voidTy))
            let entry = ir.CreateEntryBasicBlock(fn, "entry")
            let exit = ir.CreateBasicBlockAtEnd(fn, "exit")
            ir.SetInsertPoint(entry)
            let br = ir.CreateBr(exit)
            ir.AttachColdBranchWeights(br, true)
            ir.SetInsertPoint(exit)
            let ret = ir.CreateRetVoid()
            ir.AttachColdBranchWeights(ret, false)

            @Expect(LLVMGetInstructionMetadata(module.GetLLVMContext(), br, "prof").isNone())
            @Expect(LLVMGetInstructionMetadata(module.GetLLVMContext(), ret, "prof").isNone())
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

    @TestCase
    public func checkedArrayIndexUsesOneComparisonAndSkipsProvenConstant(): Unit {
        let c = CHIRContext()
        let b = CHIRBuilder(c)
        let module = NewModule(b)
        try (ir = IRBuilder2(module)) {
            let name = "_CNat25IndexOutOfBoundsException6<init>Hv"
            let def = b.CreateClassDef("perf_wave1_cg", "IndexOutOfBoundsException")
            let ty = c.GetClassTy(def, ArrayList<Type>())
            def.SetType(ty)
            let ref = c.GetRefTy(ty)
            let _ = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([ref]), ref), name)
            let refTy = CGType.GetRefType(ir.GetLLVMContext())
            let _ = module.GetOrInsertFunction(name, TwoParamFunction(refTy, refTy,
                CGType.GetOrCreateTypeInfoPtrType(ir.GetLLVMContext())))
            let voidTy = unsafe { LLVMVoidTypeInContext(ir.GetLLVMContext().raw) }
            let i32 = unsafe { LLVMInt32TypeInContext(ir.GetLLVMContext().raw) }
            let fn = module.GetOrInsertFunction("checked_array", TwoParamFunction(voidTy, refTy, i32))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            ir.CallArrayIntrinsicIndexCheck(unsafe { LLVMGetParam(fn, 0u32) }, unsafe { LLVMGetParam(fn, 1u32) })
            ir.CreateRetVoid()
            let access = module.GetOrInsertFunction("checked_address", TwoParamFunction(voidTy, refTy, i32))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(access, "entry"))
            let _ = ir.GetArrayElementAddr(c.GetRawArrayTy(c.GetInt64Ty()), unsafe { LLVMGetParam(access, 0u32) },
                unsafe { LLVMGetParam(access, 1u32) }, true)
            ir.CreateRetVoid()
            let valid = module.GetOrInsertFunction("valid_constant", ZeroParamFunction(voidTy))
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(valid, "entry"))
            ir.CallIntrinsicIndexCheck(ir.GetInt64(4), ir.GetInt64(3))
            ir.CreateRetVoid()
            for ((length, index) in [(4i64, -1i64), (4i64, 4i64), (0i64, 0i64), (-1i64, 0i64)]) {
                let invalid = module.GetOrInsertFunction("invalid_${length}_${index}", ZeroParamFunction(voidTy))
                let entry = ir.CreateEntryBasicBlock(invalid, "entry")
                ir.SetInsertPoint(entry)
                ir.CallIntrinsicIndexCheck(ir.GetInt64(length), ir.GetInt64(index))
                ir.CreateRetVoid()
                let branch = unsafe { LLVMGetBasicBlockTerminator(entry) }
                @Assert(unsafe { LLVMGetNumSuccessors(branch) }, 2u32)
                @Expect(unsafe { LLVMConstIntGetZExtValue(LLVMGetOperand(branch, 0u32)) }, 1u64)
            }
            @Assert(module.Verify())
            let text = module.GetLLVMModule().getOrThrow().PrintToString()
            let checked = ExtractFunctionIR(text, "checked_array")
            let pointerSpelling = if (unsafe { LLVMPointerTypeIsOpaque(refTy) } != 0) { "ptr" } else { "i8*" }
            @Expect(CountOccurrences(ExtractFunctionIR(text, "checked_address"), "getelementptr ${pointerSpelling}, "), 1)
            @Expect(CountOccurrences(checked, "icmp "), 1)
            @Expect(checked.contains("icmp uge i64"))
            @Expect(checked.contains("!range"))
            @Expect(checked.contains("!invariant.load"))
            @Expect(text.contains("!{i64 0, i64 -9223372036854775808}"))
            @Expect(checked.contains("sext i32"))
            @Expect(checked.contains("!prof"))
            @Expect(checked.contains("@llvm.cj.throw.exception"))
            @Expect(unsafe { LLVMCountBasicBlocks(valid) }, 1u32)
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    public func arrayFillUsesAnSSAIndexAndPreservesReferenceBarrier(): Unit {
        let c = CHIRContext()
        let module = NewModule(CHIRBuilder(c))
        try (ir = IRBuilder2(module)) {
            let def = module.GetCGContext().GetCHIRBuilder().CreateClassDef("perf_wave1_cg", "FillNode")
            let ty = c.GetClassTy(def, ArrayList<Type>())
            def.SetType(ty)
            let obj = c.GetRefTy(ty)
            let i64 = unsafe { LLVMInt64TypeInContext(ir.GetLLVMContext().raw) }
            let ref = CGType.GetRefType(ir.GetLLVMContext())
            let voidTy = unsafe { LLVMVoidTypeInContext(ir.GetLLVMContext().raw) }
            for ((name, elemTy, raw) in [("fill_int", c.GetInt64Ty(), i64), ("fill_ref", obj, ref)]) {
                let fn = module.GetOrInsertFunction(name, ThreeParamFunction(voidTy, ref, i64, raw))
                SetCangjieGC(fn)
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
                ir.CallArrayInit(unsafe { LLVMGetParam(fn, 0u32) }, unsafe { LLVMGetParam(fn, 1u32) },
                    unsafe { LLVMGetParam(fn, 2u32) }, c.GetRawArrayTy(elemTy))
                ir.CreateRetVoid()
            }
            @Assert(module.Verify())
            let text = module.GetLLVMModule().getOrThrow().PrintToString()
            for (name in ["fill_int", "fill_ref"]) {
                let body = ExtractFunctionIR(text, name)
                @Expect(CountOccurrences(body, "phi i64"), 1)
                @Expect(CountOccurrences(body, "alloca i64"), 0)
                @Expect(CountOccurrences(body, "!cj.heap.slot"), 0)
            }
            @Expect(ExtractFunctionIR(text, "fill_ref").contains("@llvm.cj.gcwrite.ref"))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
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

private func TestAdaptiveSplitNum(options: GlobalOptions, pkg: Package): Int64 {
    return CHIRSplitter.ComputeAdaptiveSplitNum(options, pkg, ChirArenaPackage.BuildFromLegacyPackage(pkg))
}
