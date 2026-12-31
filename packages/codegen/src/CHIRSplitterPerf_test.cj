package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.{Attribute, ChirArenaPackage, FuncKind}
import cjcj::option.{ArchType, CGUOptTier, GlobalOptions, MaybeUInt64, OSType, OptimizationLevel, OutputMode, TripleInfo}
import std.collection.{ArrayList, HashSet}
import std.unittest.*
import std.unittest.testmacro.*

private class SplitterPerfFixture {
    let c = CGFixture("splitter_perf")
    prop pkg: ChirArenaPackage { get() { c.pkg } }

    func FunctionBody(name: String, padding: Int64): (ArenaFunction, CGBlock) {
        let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>(), c.GetUnitTy()), name, packageName: pkg.name)
        let group = CGGroup(fn)
        let block = group.Block()
        let ty = c.GetInt64Ty()
        for (i in 0..padding) {
            block.Constant(ty, UInt64(i))
        }
        return (fn, block)
    }

    func Exit(block: CGBlock): Unit { block.Exit() }

    func Split(jobs: UInt64, adaptive!: Bool = true): ArrayList<SubCHIRPackage> {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.outputMode = OutputMode.STATIC_LIB
        options.optimizationLevel = OptimizationLevel.O2
        options.jobs = MaybeUInt64(jobs)
        options.adaptiveOptimizedAPC = adaptive
        if (!adaptive) { options.aggressiveParallelCompile = MaybeUInt64(jobs) }
        return SplitWithOptions(options)
    }

    func SplitUnoptimized(jobs: UInt64, adaptive!: Bool = true): ArrayList<SubCHIRPackage> {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.outputMode = OutputMode.STATIC_LIB
        options.optimizationLevel = OptimizationLevel.O0
        options.jobs = MaybeUInt64(jobs)
        options.aggressiveParallelCompile = MaybeUInt64(4u64)
        options.adaptiveUnoptimizedAPC = adaptive
        return SplitWithOptions(options)
    }

    func SplitWithOptions(options: GlobalOptions): ArrayList<SubCHIRPackage> {
        let ctx = TestCodeGenContext(FrozenPackage(pkg), options, false, DiagnosticEngine())
        try {
            return CHIRSplitter(ctx).SplitCHIRPackage()
        } finally { ctx.Clear() }
    }
}

@Test
class CHIRSplitterPerfTest {
    private func Fixture(count: Int64, padding: Int64): SplitterPerfFixture {
        let f = SplitterPerfFixture()
        for (i in 0..count) {
            let (_, block) = f.FunctionBody("f_${i}", padding)
            f.Exit(block)
        }
        return f
    }

    @TestCase func smallFunctionCountStaysInOneModule(): Unit {
        let f = Fixture(63, 100)
        let parts = f.Split(8)
        @Expect(parts.size, 1)
        @Expect(parts[0].chirFuncs.size, 63)
    }

    @TestCase func lowOptimizationDefaultSplitUsesBodyCountLimit(): Unit {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.outputMode = OutputMode.STATIC_LIB
        options.jobs = MaybeUInt64(4u64)
        options.aggressiveParallelCompile = MaybeUInt64(4u64)
        options.limitDefaultAPCForSmallPackages = true
        let small = Fixture(63, 0).SplitWithOptions(options)
        @Assert(small.size, 1)
        @Expect(small[0].chirFuncs.size, 63)
        @Expect(Fixture(64, 0).SplitWithOptions(options).size, 4)
    }

    @TestCase func smallExpressionCountStaysInOneModule(): Unit {
        // Each body includes an exit expression. 79 * 25 = 1975 after
        // discounting the largest body, while 79 * 26 = 2054.
        @Expect(Fixture(80, 24).Split(8).size, 1)
    }

    @TestCase func workAboveExpressionFloorStillSplits(): Unit {
        @Expect(Fixture(80, 25).Split(8).size, 2)
    }

    @TestCase func mediumO2PackageDoesNotDegradeToOneModule(): Unit {
        // Mirrors f_random -O2 (~456 bodies, ~5,500 remaining expressions), which previously fell
        // below the 6,000 hard cutoff and degraded to 1 serial module.
        let parts = Fixture(456, 11).Split(16)
        @Expect(parts.size, 4)
        let names = HashSet<String>()
        for (part in parts) {
            @Expect(part.chirFuncs.isEmpty(), false)
            for (fn in part.chirFuncs) {
                let name = fn.GetIdentifierWithoutPrefix()
                @Expect(names.contains(name), false)
                names.add(name)
            }
        }
        @Expect(names.size, 456)
    }

    @TestCase func adaptiveUnoptimizedSplitsSmallToOneAndScalesLargePastFour(): Unit {
        // Tiny -O0 package stays in 1 module instead of over-splitting into 4.
        @Expect(Fixture(32, 20).SplitUnoptimized(16).size, 1)
        @Expect(Fixture(80, 24).SplitUnoptimized(16).size, 1)
        // Medium -O0 packages scale gradually: 2, 3, 4.
        @Expect(Fixture(80, 25).SplitUnoptimized(16).size, 2)
        @Expect(Fixture(96, 42).SplitUnoptimized(16).size, 3)
        @Expect(Fixture(128, 47).SplitUnoptimized(16).size, 4)
        // Large -O0 packages scale past the old fixed 4-module cap up to 8, 12, 16.
        @Expect(Fixture(256, 47).SplitUnoptimized(16).size, 8)
        @Expect(Fixture(512, 47).SplitUnoptimized(16).size, 12)
        @Expect(Fixture(1024, 47).SplitUnoptimized(24).size, 16)
        // Respects explicit -j cap and single-thread (-j 1) mode.
        @Expect(Fixture(512, 47).SplitUnoptimized(6).size, 6)
        @Expect(Fixture(512, 47).SplitUnoptimized(1).size, 1)
        // Non-adaptive -O0 (e.g., incremental or explicit --apc=4) keeps configured count.
        @Expect(Fixture(32, 20).SplitUnoptimized(16, adaptive: false).size, 4)
        // Darwin non-incremental --output-type=obj stays single-module even when adaptive is enabled.
        let darwinObj = GlobalOptions()
        darwinObj.target = TripleInfo()
        darwinObj.target.arch = ArchType.AARCH64
        darwinObj.target.os = OSType.DARWIN
        darwinObj.outputMode = OutputMode.OBJ
        darwinObj.optimizationLevel = OptimizationLevel.O0
        darwinObj.jobs = MaybeUInt64(16u64)
        darwinObj.adaptiveUnoptimizedAPC = true
        @Expect(Fixture(512, 47).SplitWithOptions(darwinObj).size, 1)
    }

    @TestCase func adaptiveUnoptimizedProducesDeterministicLayouts(): Unit {
        let first = OwnerLayout(Fixture(256, 47).SplitUnoptimized(16))
        let second = OwnerLayout(Fixture(256, 47).SplitUnoptimized(16))
        @Expect(first.size, 256)
        @Expect(second.size, first.size)
        for (i in 0..first.size) {
            if (i < second.size) { @Expect(second[i], first[i]) }
        }
    }

    @TestCase func largePackageKeepsParallelWidthAndUniqueOwners(): Unit {
        let parts = Fixture(384, 32).Split(16)
        @Expect(parts.size, 12)
        let names = HashSet<String>()
        for (part in parts) {
            @Expect(part.chirFuncs.isEmpty(), false)
            for (fn in part.chirFuncs) {
                let name = fn.GetIdentifierWithoutPrefix()
                @Expect(names.contains(name), false)
                names.add(name)
            }
        }
        @Expect(names.size, 384)
    }

    @TestCase func explicitSplitCountStillAppliesToSmallPackages(): Unit {
        @Expect(Fixture(4, 8).Split(2, adaptive: false).size, 2)
    }

    @TestCase func equalLengthCallHeavyBodiesAreDistributedAcrossModules(): Unit {
        let f = SplitterPerfFixture()
        let target = f.c.CreateFunction(f.c.GetFuncTy(ArrayList<ArenaTypeRef>(), f.c.GetUnitTy()), "target")
        // Identifier-order round robin would put both call-heavy bodies in one module.
        for (name in ["a", "b", "c", "d"]) {
            let calls = name == "a" || name == "c"
            let (_, block) = f.FunctionBody(name, if (calls) { 0 } else { 32 })
            if (calls) {
                for (_ in 0..32) { block.Apply(f.c.GetUnitTy(), target) }
            }
            f.Exit(block)
        }
        let parts = f.Split(2, adaptive: false)
        @Assert(parts.size, 2)
        for (part in parts) {
            @Expect(part.exprNumInChirFuncs, 66)
            @Expect(part.chirFuncs.filter({ fn =>
                let name = fn.GetIdentifierWithoutPrefix()
                name == "a" || name == "c"
            }).size, 1)
        }
        @Expect(parts[0].backendCost, parts[1].backendCost)
        @Expect(parts[0].backendCost > parts[0].exprNumInChirFuncs + 32)
    }

    @TestCase func deletedExpressionsDoNotInflateModuleLoad(): Unit {
        let f = SplitterPerfFixture()
        let (fn, block) = f.FunctionBody("with_tombstone", 2)
        f.Exit(block)
        @Expect(f.Split(1)[0].exprNumInChirFuncs, 3)

        let arena = f.pkg
        let body = arena.GetBody(fn.id).getOrThrow()
        let entry = body.ReadGroup(body.RootGroup()).entry
        let deleted = body.ReadBlock(entry).firstExpr
        body.Unfreeze()
        body.RemoveExpr(deleted)
        body.Freeze(verify: true)
        @Assert(body.ExprCount(), 3u32)
        @Assert(body.IsDeleted(deleted), true)

        let parts = f.Split(1)
        @Assert(parts.size, 1)
        @Expect(parts[0].exprNumInChirFuncs, 2)
    }

    private func CheckGenericParentImport(closed: Bool): Unit {
        let f = SplitterPerfFixture()
        let def = f.c.CreateClassDef(f.pkg.name, "Container")
        let element = f.c.GetGenericTy("Element")
        def.AddGenericTypeParam(element)
        let arg: ArenaTypeRef = if (closed) { f.c.GetInt64Ty() } else { element }
        def.SetType(f.c.GetClassTy(def, ArrayList<ArenaTypeRef>([arg])))
        let (method, methodEntry) = f.FunctionBody("method", 2)
        method.SetOwner(def)
        method.EnableAttr(Attribute.STATIC)
        method.EnableAttr(Attribute.GENERIC_INSTANTIATED)
        method.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        f.Exit(methodEntry)
        for (i in 0..2) {
            let (_, block) = f.FunctionBody("caller_${i}", 300)
            block.Apply(f.c.GetUnitTy(), method)
            f.Exit(block)
        }
        let parts = f.Split(2, adaptive: false)
        var owners = 0
        var copies = 0
        for (part in parts) {
            if (part.OwnsFunction(method)) { owners++ }
            for (fn in part.chirImportedInlineFuncs where fn.GetIdentifier() == method.GetIdentifier()) {
                @Expect(part.OwnsFunction(fn), false)
                copies++
            }
        }
        @Expect(owners, 1)
        @Expect(copies, if (closed) { 1 } else { 0 })
    }

    @TestCase func closedGenericParentAllowsCrossModuleInlineBody(): Unit { CheckGenericParentImport(true) }
    @TestCase func openGenericParentKeepsBodyInOwner(): Unit { CheckGenericParentImport(false) }

    private func CheckCoalescedCallImports(fillerCount: Int64): Unit {
        let f = Fixture(fillerCount, 0)
        let (canonical, canonicalEntry) = f.FunctionBody("canonical", 2)
        canonical.SetRawMangledName("shared")
        f.Exit(canonicalEntry)
        let (specialized, specializedEntry) = f.FunctionBody("specialized", 2)
        specialized.SetRawMangledName("shared")
        f.Exit(specializedEntry)
        let matching = canonical.Alias("specialized")
        let missing = canonical.Alias("missing")
        let callers = ArrayList<ArenaFunction>()
        for (i in 0..2) {
            let (caller, block) = f.FunctionBody("alias_caller_${i}", 300)
            callers.add(caller)
            block.Apply(f.c.GetUnitTy(), matching)
            block.Apply(f.c.GetUnitTy(), missing)
            f.Exit(block)
        }

        let arena = FrozenPackage(f.pkg)
        let types = arena.typeArena
        let canonicalId = canonical.id
        @Assert(specialized.id != canonicalId)
        let body = arena.GetBody(callers[0].id).getOrThrow()
        let entry = body.ReadGroup(body.RootGroup()).entry
        var expr = body.ReadBlock(entry).firstExpr
        for (_ in 0..300) { expr = body.ReadLink(expr).next }
        for (reference in [matching, missing]) {
            let operand = body.Operand(expr, 0)
            @Assert(body.ReadValue(operand).meta, canonicalId)
            let (name, _) = body.ValueNames(operand)
            @Assert(types.ReadString(name), reference.GetIdentifier())
            expr = body.ReadLink(expr).next
        }

        let parts = f.Split(2, adaptive: false)
        @Assert(parts.size, 2)
        for (part in parts) {
            @Assert(part.OwnsFunction(callers[0]) != part.OwnsFunction(callers[1]))
            @Expect(part.chirImportedInlineFuncs.size, if (part.OwnsFunction(specialized)) { 0 } else { 1 })
            for (fn in part.chirImportedInlineFuncs) { @Expect(fn.GetIdentifier(), specialized.GetIdentifier()) }
        }
    }

    @TestCase func coalescedCallsImportTheirLocalSymbol(): Unit { CheckCoalescedCallImports(0) }
    @TestCase func parallelCoalescedCallsImportTheirLocalSymbol(): Unit { CheckCoalescedCallImports(60) }

    // One "index:name" entry per owned body, in list order.
    private func OwnerLayout(parts: ArrayList<SubCHIRPackage>): ArrayList<String> {
        let layout = ArrayList<String>()
        for (part in parts) {
            for (fn in part.chirFuncs) {
                layout.add("${part.subCHIRPackageIdx}:${fn.GetIdentifierWithoutPrefix()}")
            }
        }
        return layout
    }

    @TestCase func identicalPackagesGetIdenticalOwnerLayouts(): Unit {
        let first = OwnerLayout(Fixture(384, 32).Split(16))
        let second = OwnerLayout(Fixture(384, 32).Split(16))
        @Expect(first.size, 384)
        @Expect(second.size, first.size)
        for (i in 0..first.size) {
            if (i < second.size) { @Expect(second[i], first[i]) }
        }
    }

    @TestCase func boundedWeightedOpCeilingExpandsShardsForCallHeavyPackages(): Unit {
        // 96 bodies with 60 direct calls each: raw expr count ~5,800 (tier would normally pick 3 shards),
        // but weighted backend ops (~96 * (61 + 4 + 60*4) ~= 29,280) exceeds CGU_MAX_WEIGHTED_OPS=6144
        // and expands shards up to ceil(restWeightedOps / 6144) = 5 to prevent straggler tails.
        let f = SplitterPerfFixture()
        let extTarget = f.c.CreateFunction(f.c.GetFuncTy(ArrayList<ArenaTypeRef>(), f.c.GetUnitTy()), "ext_target")
        for (i in 0..96) {
            let (_, block) = f.FunctionBody("heavy_${i}", 0)
            for (_ in 0..60) { block.Apply(f.c.GetUnitTy(), extTarget) }
            f.Exit(block)
        }
        let parts = f.Split(16)
        @Expect(parts.size >= 5, true)
        @Expect(parts.size <= 16, true)
    }

    @TestCase func adaptivePlacementSpillsBeyondWorkerCountAndIsolatesHugeBodies(): Unit {
        let f = Fixture(96, 160)
        let (huge, block) = f.FunctionBody("huge", 3500)
        f.Exit(block)
        let parts = f.Split(2)
        @Expect(parts.size > 2)
        var bodies = 0
        for (part in parts) {
            @Expect(part.splitNum, parts.size)
            bodies += part.chirFuncs.size
            if (part.OwnsFunction(huge)) {
                @Expect(part.backendCost > 6144)
                @Expect(part.chirFuncs.size, 1)
            } else {
                @Expect(part.backendCost <= 6144)
            }
        }
        @Expect(bodies, 97)
        @Expect(Fixture(96, 160).Split(2, adaptive: false).size, 2)
    }

    // A competing outgoing edge wins ordinary affinity. Only a dominant
    // incoming edge should take precedence over it.
    private func Anchored(calls: Int64, minorCalls: Int64, loop: Bool, local: Bool): Bool {
        let f = SplitterPerfFixture()
        let (other, otherBody) = f.FunctionBody("other", 130)
        f.Exit(otherBody)
        let (helper, body) = f.FunctionBody("helper", 0)
        if (local) { helper.SetLinkTypeInfo(BasicLinkage.INTERNAL) }
        for (_ in 0..20) { body.Apply(f.c.GetUnitTy(), other) }
        f.Exit(body)
        let (caller, entry) = f.FunctionBody("caller", 105)
        let hot = if (loop) { entry.group.Block() } else { entry }
        if (loop) { entry.Jump(hot) }
        for (_ in 0..calls) { hot.Apply(f.c.GetUnitTy(), helper) }
        if (loop) { hot.Jump(hot) } else { f.Exit(hot) }
        let (_, minor) = f.FunctionBody("minor", 240)
        for (_ in 0..minorCalls) { minor.Apply(f.c.GetUnitTy(), helper) }
        f.Exit(minor)
        for (part in f.Split(4, adaptive: false) where part.OwnsFunction(helper)) {
            return part.OwnsFunction(caller)
        }
        throw IllegalStateException("missing helper")
    }

    @TestCase func internalAnchoringUsesInclusiveLoopWeightedThreshold(): Unit {
        @Expect(Anchored(3, 1, false, true))
        @Expect(!Anchored(2, 1, false, true))
        @Expect(!Anchored(3, 1, false, false))
        @Expect(Anchored(1, 2, true, true))
        @Expect(!Anchored(1, 3, true, true))
    }

    @TestCase func dominantCallerCanExceedAffinityBudgetButNotClusterLimit(): Unit {
        for (padding in [400, 4090]) {
            let f = SplitterPerfFixture()
            let (helper, body) = f.FunctionBody("helper", 12)
            helper.SetLinkTypeInfo(BasicLinkage.INTERNAL)
            f.Exit(body)
            let (caller, entry) = f.FunctionBody("caller", padding)
            entry.Apply(f.c.GetUnitTy(), helper)
            f.Exit(entry)
            let parts = f.Split(2, adaptive: false)
            @Expect(parts[0].OwnsFunction(caller))
            @Expect(parts[0].OwnsFunction(helper), padding == 400)
        }
    }

    @TestCase func dominantChainsStopAfterEightHops(): Unit {
        // The entire chain fits the cluster cost budget. Its first nine
        // nodes exceed affinity slack so the tenth gets a separate CGU.
        let f = SplitterPerfFixture()
        let chain = ArrayList<ArenaFunction>()
        for (i in 0..10) {
            let (fn, _) = f.FunctionBody("node_${i}", 10)
            fn.SetLinkTypeInfo(BasicLinkage.INTERNAL)
            chain.add(fn)
        }
        for (i in 0..10) {
            let block = CGGroup(chain[i]).Entry()
            if (i < 9) { block.Apply(f.c.GetUnitTy(), chain[i + 1]) }
            f.Exit(block)
        }
        let parts = f.Split(2, adaptive: false)
        @Assert(parts.size, 2)
        @Expect(parts[0].chirFuncs.size, 9)
        @Expect(parts[1].OwnsFunction(chain[9]))
    }

    @TestCase func dominantCallerCoLocatesHelperIntoSameCGU(): Unit {
        let f = SplitterPerfFixture()
        let (helper, hBlock) = f.FunctionBody("dom_helper", 12)
        helper.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        f.Exit(hBlock)
        let (domCaller, cBlock) = f.FunctionBody("dom_caller", 80)
        for (_ in 0..4) { cBlock.Apply(f.c.GetUnitTy(), helper) }
        f.Exit(cBlock)
        let (minorCaller, mBlock) = f.FunctionBody("minor_caller", 80)
        mBlock.Apply(f.c.GetUnitTy(), helper)
        f.Exit(mBlock)
        for (i in 0..6) {
            let (_, blk) = f.FunctionBody("filler_${i}", 80)
            f.Exit(blk)
        }
        let parts = f.Split(4, adaptive: false)
        var helperOwner = -1
        var callerOwner = -1
        for (part in parts) {
            if (part.OwnsFunction(helper)) { helperOwner = part.subCHIRPackageIdx }
            if (part.OwnsFunction(domCaller)) { callerOwner = part.subCHIRPackageIdx }
        }
        @Assert(helperOwner >= 0)
        @Expect(helperOwner, callerOwner)
    }

    @TestCase func coldInitIsolationProducesMetadataOnlyCGUAlongsideHotCGUs(): Unit {
        let f = SplitterPerfFixture()
        let (pkgInit, initBlk) = f.FunctionBody("pkg_init_fn", 4)
        pkgInit.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        f.pkg.typeArena.SetPackageInitFuncIds(pkgInit.id, 0xFFFF_FFFFu32)
        f.Exit(initBlk)
        for (i in 0..4) {
            let (gvInit, blk) = f.FunctionBody("gv_init_${i}", 8)
            gvInit.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            f.Exit(blk)
        }
        for (i in 0..16) {
            let (_, blk) = f.FunctionBody("hot_fn_${i}", 60)
            f.Exit(blk)
        }
        let parts = f.Split(8, adaptive: false)
        @Assert(parts.size, 8)
        var metaCount = 0
        var hotCount = 0
        for (part in parts) {
            if (part.optTier == CGUOptTier.MetadataOnly) { metaCount++ }
            else if (part.optTier == CGUOptTier.Hot) { hotCount++ }
        }
        @Expect(metaCount, 1)
        @Expect(hotCount, 7)
    }
}
