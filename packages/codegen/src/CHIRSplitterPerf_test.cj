package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, MaybeUInt64, OptimizationLevel, OutputMode, TripleInfo}
import std.collection.{ArrayList, HashSet}
import std.unittest.*
import std.unittest.testmacro.*

private class SplitterPerfFixture {
    let c = CHIRContext()
    let b: CHIRBuilder
    let pkg: Package

    init() {
        b = CHIRBuilder(c)
        pkg = b.CreatePackage("splitter_perf")
    }

    func FunctionBody(name: String, padding: Int64): (Function, Block) {
        let fn = b.CreateFunction(c.GetFuncTy(ArrayList<Type>(), c.GetUnitTy()), name, packageName: pkg.GetName())
        fn.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
        let group = b.CreateBlockGroup(fn)
        fn.InitBody(group)
        let block = b.CreateBlock(group)
        group.SetEntryBlock(block)
        let ty = c.GetInt64Ty()
        for (i in 0..padding) {
            block.AppendNonTerminatorExpression(b.CreateConstant(ty, IntLiteral(i), block))
        }
        return (fn, block)
    }

    func Exit(block: Block): Unit { block.AppendTerminator(b.CreateExit(None, block)) }

    func Split(jobs: UInt64, adaptive!: Bool = true,
        arenaPackage!: Option<ChirArenaPackage> = None): ArrayList<SubCHIRPackage> {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.outputMode = OutputMode.STATIC_LIB
        options.optimizationLevel = OptimizationLevel.O2
        options.jobs = MaybeUInt64(jobs)
        options.adaptiveOptimizedAPC = adaptive
        if (!adaptive) { options.aggressiveParallelCompile = MaybeUInt64(jobs) }
        return SplitWithOptions(options, arenaPackage: arenaPackage)
    }

    func SplitWithOptions(options: GlobalOptions,
        arenaPackage!: Option<ChirArenaPackage> = None): ArrayList<SubCHIRPackage> {
        let ctx = TestCodeGenContext(CHIRData(c, pkg), options, false, DiagnosticEngine(), arenaPackage: arenaPackage)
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
        // Each body includes an exit expression. 79 * 75 = 5925 after
        // discounting the largest body, while 79 * 76 = 6004.
        @Expect(Fixture(80, 74).Split(8).size, 1)
    }

    @TestCase func workAboveExpressionFloorStillSplits(): Unit {
        @Expect(Fixture(80, 75).Split(8).size, 2)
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

    @TestCase func deletedExpressionsDoNotInflateModuleLoad(): Unit {
        let f = SplitterPerfFixture()
        let (fn, block) = f.FunctionBody("with_tombstone", 2)
        f.Exit(block)
        @Expect(f.Split(1)[0].exprNumInChirFuncs, 3)

        let arena = ChirArenaPackage.BuildFromLegacyPackageParallel(f.pkg, 1)
        let body = arena.GetBody(arena.FindFunctionId(fn).getOrThrow()).getOrThrow()
        let entry = body.ReadGroup(body.RootGroup()).entry
        let deleted = body.ReadBlock(entry).firstExpr
        body.RemoveExpr(deleted)
        body.Freeze(verify: true)
        @Assert(body.ExprCount(), 3u32)
        @Assert(body.IsDeleted(deleted), true)

        let parts = f.Split(1, arenaPackage: Some(arena))
        @Assert(parts.size, 1)
        @Expect(parts[0].exprNumInChirFuncs, 2)
    }

    private func CheckGenericParentImport(closed: Bool): Unit {
        let f = SplitterPerfFixture()
        let def = f.b.CreateClassDef(f.pkg.GetName(), "Container")
        let element = f.c.GetGenericTy("Element")
        def.AddGenericTypeParam(element)
        let arg: Type = if (closed) { f.c.GetInt64Ty() } else { element }
        def.SetType(f.c.GetClassTy(def, ArrayList<Type>([arg])))
        let (method, methodEntry) = f.FunctionBody("method", 2)
        method.SetOuterDeclaredOrExtendedDef(def)
        method.EnableAttr(Attribute.STATIC)
        method.EnableAttr(Attribute.GENERIC_INSTANTIATED)
        method.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        f.Exit(methodEntry)
        for (i in 0..2) {
            let (_, block) = f.FunctionBody("caller_${i}", 300)
            block.AppendNonTerminatorExpression(f.b.CreateApply(f.c.GetUnitTy(), method, FuncCallContext(), block))
            f.Exit(block)
        }
        let parts = f.Split(2, adaptive: false)
        var owners = 0
        var copies = 0
        for (part in parts) {
            if (part.OwnsFunction(method)) { owners++ }
            for (fn in part.chirImportedInlineFuncs where fn.nodeId == method.nodeId) {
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
        let signature = canonical.GetFuncType().getOrThrow()
        let matching = f.b.CreateFunction(signature, "specialized", rawMangledName: "shared", packageName: f.pkg.GetName())
        let missing = f.b.CreateFunction(signature, "missing", rawMangledName: "shared", packageName: f.pkg.GetName())
        matching.EnableAttr(Attribute.IMPORTED)
        missing.EnableAttr(Attribute.IMPORTED)

        let callers = ArrayList<Function>()
        for (i in 0..2) {
            let (caller, block) = f.FunctionBody("alias_caller_${i}", 300)
            callers.add(caller)
            block.AppendNonTerminatorExpression(f.b.CreateApply(f.c.GetUnitTy(), matching, FuncCallContext(), block))
            block.AppendNonTerminatorExpression(f.b.CreateApply(f.c.GetUnitTy(), missing, FuncCallContext(), block))
            f.Exit(block)
        }

        let arena = ChirArenaPackage.BuildFromLegacyPackage(f.pkg)
        let types = arena.typeArena
        let canonicalId = arena.FindFunctionId(canonical).getOrThrow()
        @Assert(arena.FindFunctionId(specialized).getOrThrow() != canonicalId)
        let body = arena.GetBody(arena.FindFunctionId(callers[0]).getOrThrow()).getOrThrow()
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

        let parts = f.Split(2, adaptive: false, arenaPackage: Some(arena))
        @Assert(parts.size, 2)
        for (part in parts) {
            @Assert(part.OwnsFunction(callers[0]) != part.OwnsFunction(callers[1]))
            @Expect(part.chirImportedInlineFuncs.size, if (part.OwnsFunction(specialized)) { 0 } else { 1 })
            for (fn in part.chirImportedInlineFuncs) { @Expect(fn.nodeId, specialized.nodeId) }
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
}
