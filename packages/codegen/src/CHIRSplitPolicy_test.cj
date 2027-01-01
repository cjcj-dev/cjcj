package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.{ARENA_INVALID_ID, Attribute, ChirArenaPackage, FuncKind}
import cjcj::option.{ArchType, GlobalOptions, LTOMode, MaybeUInt64, OptimizationLevel, OutputMode, TripleInfo}
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class CHIRSplitPolicyTest {
    private func MakeSyntheticPackage(funcCount: Int64, exprsPerFunc: Int64, context!: ArenaCGDeclarations = CGFixture("adaptive_apc_test")): ChirArenaPackage {
        let pkg = context.pkg
        let fnTy = context.GetFuncTy(ArrayList<ArenaTypeRef>(), context.GetUnitTy())
        let intTy = context.GetInt64Ty()
        for (f in 0..funcCount) {
            let fn = context.CreateFunction(fnTy, "fn_${f}")
            let body = CGGroup(fn)
            let entry = body.Block()
            for (e in 0..exprsPerFunc) {
                entry.Constant(intTy, UInt64(e))
            }
            entry.Exit()
        }
        return pkg
    }

    private func AddLargeFunction(pkg: ChirArenaPackage, count: Int64): Unit {
        let context = ArenaCGDeclarations(pkg)
        let fn = context.CreateFunction(context.GetFuncTy(ArrayList<ArenaTypeRef>(), context.GetUnitTy()), "giant_fn")
        let entry = CGGroup(fn).Block()
        let ty = context.GetInt64Ty()
        for (i in 0..count) { entry.Constant(ty, UInt64(i)) }
        entry.Exit()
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
        // The remaining work is below the 2000-expression floor and <15% of total expressions.
        let amdahlPkg = MakeSyntheticPackage(70, 10)
        AddLargeFunction(amdahlPkg, 20000)
        @Expect(TestAdaptiveSplitNum(opts, amdahlPkg), 1)

        // Monolithic giant-function relative-share guard: 1 giant function (50000 exprs) + 70 helpers (100 exprs each).
        // Even with remaining work above 2000, a <15% remaining share keeps the package in one module.
        let monoPkg = MakeSyntheticPackage(70, 100)
        AddLargeFunction(monoPkg, 50000)
        @Expect(TestAdaptiveSplitNum(opts, monoPkg), 1)
        let manyHelpers = MakeSyntheticPackage(130, 50)
        AddLargeFunction(manyHelpers, 50000)
        @Expect(TestAdaptiveSplitNum(opts, manyHelpers), 1)

        // Each synthetic body also has one exit expression.
        // Floor: >=64 body funcs, >=2000 remaining exprs, and >=15% remaining share.
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(63, 100)), 1)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(64, 30)), 1)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(64, 31)), 2)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(96, 31)), 3)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(128, 31)), 4)
        // Medium -O2 package with ~5,500 remaining exprs (f_random shape) splits to 4 instead of 1.
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(456, 11)), 4)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(192, 31)), 6)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(256, 31)), 8)

        // Large multi-function package splits to 4 modules (160 funcs, 16000 exprs).
        let mediumLargePkg = MakeSyntheticPackage(160, 100)
        @Expect(TestAdaptiveSplitNum(opts, mediumLargePkg), 4)

        // Very large multi-function package splits to 8 modules when jobs >= 8.
        let veryLargePkg = MakeSyntheticPackage(300, 120)
        @Expect(TestAdaptiveSplitNum(opts, veryLargePkg), 8)

        opts.jobs = MaybeUInt64(32u64)
        @Expect(TestAdaptiveSplitNum(opts, veryLargePkg), 8)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(384, 31)), 12)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(512, 47)), 16)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(1024, 50)), 24)

        // Respects jobs cap.
        opts.jobs = MaybeUInt64(3u64)
        @Expect(TestAdaptiveSplitNum(opts, veryLargePkg), 3)

        // Disabled when both adaptive flags are false.
        opts.adaptiveOptimizedAPC = false
        opts.adaptiveUnoptimizedAPC = false
        @Expect(TestAdaptiveSplitNum(opts, veryLargePkg), 1)

        // Unoptimized adaptive mode (-O0/-O1): small stays 1, Amdahl stays 1, large scales to 16.
        opts.optimizationLevel = OptimizationLevel.O0
        opts.adaptiveUnoptimizedAPC = true
        opts.jobs = MaybeUInt64(32u64)
        @Expect(TestAdaptiveSplitNum(opts, smallPkg), 1)
        @Expect(TestAdaptiveSplitNum(opts, monoPkg), 1)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(64, 30)), 1)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(64, 31)), 2)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(96, 42)), 3)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(128, 47)), 4)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(256, 47)), 8)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(512, 47)), 12)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(1024, 47)), 16)
        opts.jobs = MaybeUInt64(4u64)
        @Expect(TestAdaptiveSplitNum(opts, MakeSyntheticPackage(1024, 47)), 4)
    }

    @TestCase
    public func adaptiveSplitAssignmentIsIndependentOfPreviousPackageWidth(): Unit {
        let context = CGFixture("perf_wave1_cg")
        let pkg = MakeSyntheticPackage(99, 80, context: context)
        let opts = GlobalOptions()
        opts.adaptiveOptimizedAPC = true
        opts.jobs = MaybeUInt64(32u64)
        let diag = DiagnosticEngine()
        let ctx = TestCodeGenContext(FrozenPackage(pkg), opts, false, diag)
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

    private func SplitContext(b: ArenaCGDeclarations, opts: GlobalOptions): CGPkgContext {
        let diag = DiagnosticEngine()
        return TestCodeGenContext(FrozenPackage(b.pkg), opts, false,
            diag)
    }

    private func SplitFunction(b: ArenaCGDeclarations, name: String, padding: Int64): ArenaFunction {
        let fn = b.CreateFunction(b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetUnitTy()), name,
            packageName: "split_test")
        let body = CGGroup(fn)
        let entry = body.Block()
        let ty = b.GetInt64Ty()
        for (i in 0..padding) {
            entry.Constant(ty, UInt64(i))
        }
        return fn
    }

    private func Call(b: ArenaCGDeclarations, block: CGBlock, callee: ArenaFunction): Unit {
        block.Apply(b.GetUnitTy(), callee)
    }

    @TestCase
    public func callGraphAwareSplitCoLocatesLoopHotCalleeDeterministically(): Unit {
        let snapshot = { reverse: Bool =>
            let b = CGFixture("split_test")
            let caller = SplitFunction(b, "caller", 159)
            let a = SplitFunction(b, if (reverse) { "hot" } else { "cold" }, 76)
            let z = SplitFunction(b, if (reverse) { "cold" } else { "hot" }, 76)
            let hot = if (reverse) { a } else { z }
            let cold = if (reverse) { z } else { a }
            for (fn in [a, z]) { CGGroup(fn).Entry().Exit() }
            let entry = CGGroup(caller).Entry()
            Call(b, entry, cold)
            Call(b, entry, cold)
            let loopBlock = entry.group.Block()
            entry.Jump(loopBlock)
            Call(b, loopBlock, hot)
            loopBlock.Jump(loopBlock)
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
    private func ImportFixture(width: Int64): (ArenaCGDeclarations, ArenaFunction, ArrayList<ArenaFunction>) {
        let b = CGFixture("split_test")
        let leaf = SplitFunction(b, "leaf", 2)
        leaf.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        CGGroup(leaf).Entry().Exit()
        let callers = ArrayList<ArenaFunction>()
        for (i in 0..width) {
            let caller = SplitFunction(b, "caller_" + i.toString(), 300)
            Call(b, CGGroup(caller).Entry(), leaf)
            callers.add(caller)
        }
        return (b, leaf, callers)
    }

    private func FixturePackageInit(b: ArenaCGDeclarations): ArenaFunction {
        let initFn = SplitFunction(b, "_CGP10split_testiiHv", 0)
        initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initFn.SetType(b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetVoidTy())) // Lowered package initializers return void without an sret slot.
        CGGroup(initFn).Entry().Exit()
        b.pkg.typeArena.SetPackageInitFuncIds(initFn.id, ARENA_INVALID_ID)
        return initFn
    }

    private func EmitFixture(b: ArenaCGDeclarations, opts: GlobalOptions, expectReleased!: Option<ArenaFunction> = None): ArrayList<LLVMModuleHandle> {
        // ChirArenaPackage reset generation expects the implicit std.core declaration.
        let anyDef = b.CreateClassDef("std.core", "Any", "Any", isClass: false)
        let anyTy = b.GetClassTy(anyDef, ArrayList<ArenaTypeRef>())
        anyDef.SetType(anyTy)
        let ptr = b.GetCPointerTy(b.GetUnitTy())
        let args = ArrayList<ArenaTypeRef>([b.GetRefTy(anyTy), b.GetCPointerTy(b.GetUInt8Ty()), ptr, ptr])
        let report = b.CreateFunction(b.GetFuncTy(args, b.GetInt32Ty()), "reportResetFailureV1",
            srcCodeIdentifier: "reportResetFailureV1", packageName: "std.core")
        report.EnableAttr(Attribute.IMPORTED)
        FixturePackageInit(b)
        let pkg = b.pkg
        let arena = FrozenPackage(pkg)
        let bodyId = expectReleased.map({ fn => fn.id })
        if (let Some(id) <- bodyId) { @Assert(arena.HasBody(id)) }
        let modules = TestGenPackageModules(arena, opts, false,
            DiagnosticEngine())
        if (let Some(id) <- bodyId) { @Expect(!arena.HasBody(id)) }
        return modules
    }

    @TestCase
    public func importedGenericChainEmitsVerifiedOptimizationBodies(): Unit {
        let b = CGFixture("split_test")
        let outer = SplitFunction(b, "upstream_instance", 85)
        outer.EnableAttr(Attribute.IMPORTED)
        outer.EnableAttr(Attribute.GENERIC_INSTANTIATED)
        let middle = SplitFunction(b, "middle", 36)
        middle.EnableAttr(Attribute.IMPORTED)
        middle.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        let leaf = SplitFunction(b, "frozen_leaf", 25)
        leaf.EnableAttr(Attribute.IMPORTED)
        leaf.SetLinkTypeInfo(BasicLinkage.WEAK_ODR)
        Call(b, CGGroup(outer).Entry(), middle)
        Call(b, CGGroup(middle).Entry(), leaf)
        for (fn in [outer, middle, leaf]) { CGGroup(fn).Entry().Exit() }
        for (i in 0..4) {
            let caller = SplitFunction(b, "caller_" + i.toString(), 320)
            Call(b, CGGroup(caller).Entry(), outer)
            CGGroup(caller).Entry().Exit()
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
        let b = CGFixture("split_test")
        let first = SplitFunction(b, "first", 350)
        let filler = SplitFunction(b, "unrelated", 310)
        let second = SplitFunction(b, "second", 300)
        let shared = SplitFunction(b, "shared", 74)
        shared.EnableAttr(Attribute.GENERIC_INSTANTIATED)
        for (caller in [first, second]) { Call(b, CGGroup(caller).Entry(), shared) }
        for (fn in [first, second, filler, shared]) { CGGroup(fn).Entry().Exit() }
        let parts = CHIRSplitter(SplitContext(b, SplitOptions(2u64))).SplitCHIRPackage()
        @Expect(parts[0].OwnsFunction(first) && parts[0].OwnsFunction(second), true)
        @Expect(parts[1].OwnsFunction(filler), true)
    }

    @TestCase
    public func streamingOrderRanksWorkAndKeepsInitWithItsOwner(): Unit {
        for (reverse in [false, true]) {
            let b = CGFixture("split_test")
            let initFn = SplitFunction(b, "init", 0)
            b.pkg.typeArena.SetPackageInitFuncIds(initFn.id, ARENA_INVALID_ID)
            CGGroup(initFn).Entry().Exit()
            let parent = b.CreateStructDef("split_test", "Record")
            parent.SetType(b.GetStructTy(parent, ArrayList<ArenaTypeRef>()))
            let ctor = SplitFunction(b, "new_record", 60)
            ctor.SetFuncKind(FuncKind.STRUCT_CONSTRUCTOR)
            ctor.SetOwner(parent)
            CGGroup(ctor).Entry().Exit()
            for (size in if (reverse) { [320, 350] } else { [350, 320] }) {
                let fn = SplitFunction(b, "f" + size.toString(), size)
                Call(b, CGGroup(fn).Entry(), ctor)
                CGGroup(fn).Entry().Exit()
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
            @Expect(parts[0].importedExprNum, 61i64)
        }
    }

    @TestCase
    public func graphSplitKeepsOneOwnerForSameNameNodes(): Unit {
        let b = CGFixture("split_test")
        for (size in [350, 300]) {
            let fn = SplitFunction(b, "same_name", size)
            CGGroup(fn).Entry().Exit()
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
        let b = CGFixture("split_test")
        let leaf = SplitFunction(b, "odr_leaf", 0)
        leaf.SetLinkTypeInfo(BasicLinkage.LINKONCE_ODR)
        CGGroup(leaf).Entry().Exit()
        let caller = SplitFunction(b, "odr_caller", 0)
        Call(b, CGGroup(caller).Entry(), leaf)
        CGGroup(caller).Entry().Exit()

        // Fix the partition boundary: no local uses in the owner, both a direct call
        // and an escaping function pointer in the module that borrows its body.
        let initFn = FixturePackageInit(b)
        let ctx = SplitContext(b, SplitOptions(2u64))
        let owner = SubCHIRPackage(2, index: 0)
        let consumer = SubCHIRPackage(2, index: 1)
        owner.AddFunction(initFn)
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
        CGGroup(outlined).Entry().Exit()
        for (fn in callers) {
            Call(b, CGGroup(fn).Entry(), outlined)
            CGGroup(fn).Entry().Exit()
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
        Call(b, CGGroup(recursive).Entry(), recursive)
        let dispatched = SplitFunction(b, "dispatched", 0)
        let block = CGGroup(dispatched).Entry()
        let intTy = b.GetInt64Ty()
        let receiver = block.Constant(intTy, 17)
        block.Invoke(b.GetUnitTy(), dispatched, receiver, intTy)
        let generic = SplitFunction(b, "generic", 0)
        generic.AddGenericTypeParam(b.GetGenericTy("T"))
        let param = b.GetGenericTy("Element")
        let args = ArrayList<ArenaTypeRef>([param])
        let genericStruct = b.CreateStructDef("split_test", "Container")
        let genericClass = b.CreateClassDef("split_test", "Node")
        let genericEnum = b.CreateEnumDef("split_test", "Choice")
        genericStruct.SetType(b.GetStructTy(genericStruct, args))
        genericClass.SetType(b.GetClassTy(genericClass, args))
        genericEnum.SetType(b.GetEnumTy(genericEnum, args))
        let withLambda = SplitFunction(b, "with_lambda", 0)
        let ty = leaf.GetFuncType().getOrThrow()
        let nested = CGGroup(withLambda, nested: true)
        CGGroup(withLambda).Entry().Lambda(nested, ty)
        nested.Block().Exit()
        let excluded = ArrayList<ArenaFunction>([noInline, recursive, dispatched, generic, withLambda])
        let genericParents: Array<ArenaDefinition> = [genericStruct, genericClass, genericEnum]
        for (parent in genericParents) {
            parent.EnableAttr(Attribute.GENERIC)
            parent.AddGenericTypeParam(param)
            let method = SplitFunction(b, parent.GetIdentifier() + "_method", 0)
            method.SetOwner(parent)
            excluded.add(method)
        }
        for (fn in excluded) { CGGroup(fn).Entry().Exit() }
        for (caller in callers) {
            for (fn in excluded) { Call(b, CGGroup(caller).Entry(), fn) }
            CGGroup(caller).Entry().Exit()
        }
        let ctx = SplitContext(b, opts)
        let parts = CHIRSplitter(ctx).SplitCHIRPackage()
        var imports: Int64 = 0
        for (part in parts) {
            for (fn in part.chirImportedInlineFuncs) {
                @Expect(fn.GetIdentifier(), leaf.GetIdentifier())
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
        for (fn in workers) { CGGroup(fn).Entry().Exit() }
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
}

private func TestAdaptiveSplitNum(options: GlobalOptions, pkg: ChirArenaPackage): Int64 {
    let arena = FrozenPackage(pkg)
    return CHIRSplitter.ComputeAdaptiveSplitNum(options, ArenaCGDeclarations(arena), arena)
}
