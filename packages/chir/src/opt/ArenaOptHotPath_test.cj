package cjcj::chir.opt

import cjcj::chir.*
import std.collection.HashSet
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaOptHotPathTest {
    private func DeclareNominal(ir: OptIR, kind: CustomDefKind, name: String, fields: Array<ChirTypeId>,
        superClass!: ChirTypeId = ARENA_INVALID_ID): (DefId, ChirTypeId) {
        let def = ir.Nominal(kind, ir.pkg.name, name, source: name)
        let ty = if (kind == CustomDefKind.TYPE_CLASS) {
            ir.types.GetClassTy(def, [])
        } else {
            ir.types.GetStructTy(def, [])
        }
        ir.SetNominalType(def, ty)
        if (superClass != ARENA_INVALID_ID) {
            var row = ir.types.ReadDefinition(def)
            row.superClass = superClass
            ir.types.SetDefinition(def, row)
        }
        for (i in 0..fields.size) { ir.Field(def, "f" + i.toString(), fields[i]) }
        return (def, ty)
    }

    @TestCase
    func sroaRewritesNestedInheritedFieldsAcrossDiamond(): Unit {
        let ir = OptIR("sroa_hotpath")
        let i64 = ir.types.GetInt64Ty()
        let boolTy = ir.types.GetBoolTy()
        let (_, innerTy) = DeclareNominal(ir, CustomDefKind.TYPE_STRUCT, "Inner", [i64, i64])
        let (_, baseTy) = DeclareNominal(ir, CustomDefKind.TYPE_CLASS, "Base", [i64])
        let (_, leafTy) = DeclareNominal(ir, CustomDefKind.TYPE_CLASS, "Leaf", [innerTy, i64], superClass: baseTy)
        let leafRef = ir.types.GetRefTy(leafTy)
        let innerRef = ir.types.GetRefTy(innerTy)
        let i64Ref = ir.types.GetRefTy(i64)

        let fn = ir.Declare(ir.types.GetFuncTy([boolTy, i64], i64), "nestedDiamond")
        let group = fn.Group()
        let entry = group.Block()
        let thenB = group.Block()
        let elseB = group.Block()
        let joinB = group.Block()

        let obj = entry.Allocate(leafRef, leafTy)
        let zero = entry.Int(i64, 0)
        entry.emit.CreateStoreElementRef(fn.Param(1), obj, [0], entry.id)
        entry.emit.CreateStoreElementRef(zero, obj, [1, 0], entry.id)
        entry.emit.CreateStoreElementRef(fn.Param(1), obj, [1, 1], entry.id)
        entry.emit.CreateStoreElementRef(zero, obj, [2], entry.id)
        entry.Branch(fn.Param(0), thenB, elseB)

        let innerAddr = thenB.emit.CreateGetElementRef(innerRef, obj, [1], thenB.id)
        let fieldAddr = thenB.emit.CreateGetElementRef(i64Ref, innerAddr, [0], thenB.id)
        thenB.Store(fn.Param(1), fieldAddr)
        thenB.Jump(joinB)

        elseB.emit.CreateStoreElementRef(fn.Param(1), obj, [2], elseB.id)
        elseB.Jump(joinB)

        let r0 = joinB.emit.CreateField(i64, obj, [0], joinB.id)
        let r1 = joinB.emit.CreateField(i64, obj, [1, 0], joinB.id)
        let r2 = joinB.emit.CreateField(i64, obj, [2], joinB.id)
        let s1 = joinB.emit.CreateBinaryExpression(ExprKind.ADD, i64, r0, r1, joinB.id)
        let s2 = joinB.emit.CreateBinaryExpression(ExprKind.ADD, i64, s1, r2, joinB.id)
        joinB.Exit(value: Some(s2))

        let pkg = ir.Finish()
        let rewritten = ArenaScalarReplacement.RunOnPackage(pkg)
        @Expect(rewritten, 1)
        ChirArenaVerifier.Verify(fn.body)
        // Original Leaf class allocation must be eliminated and replaced by scalar slots.
        var leafAllocs = 0i64
        for (expr in 0..fn.body.ExprCount() where !fn.body.IsDeleted(expr) && ArenaKind(fn.body, expr) == ExprKind.ALLOCATE) {
            if (ArenaPayloadType(fn.body, expr) == leafTy) { leafAllocs++ }
        }
        @Expect(leafAllocs, 0)
    }

    @TestCase
    func sroaRejectsOverlappingSubpathAndWholeSubstructNotTopMember(): Unit {
        let ir = OptIR("sroa_overlap_neg")
        let i64 = ir.types.GetInt64Ty()
        let boolTy = ir.types.GetBoolTy()
        let (_, deepTy) = DeclareNominal(ir, CustomDefKind.TYPE_STRUCT, "Deep", [i64, i64])
        let (_, midTy) = DeclareNominal(ir, CustomDefKind.TYPE_STRUCT, "Mid", [deepTy, i64])
        let (_, rootTy) = DeclareNominal(ir, CustomDefKind.TYPE_CLASS, "Root", [midTy])
        let rootRef = ir.types.GetRefTy(rootTy)

        let fn = ir.Declare(ir.types.GetFuncTy([boolTy, deepTy, i64], i64), "overlappingNested")
        let group = fn.Group()
        let entry = group.Block()
        let thenB = group.Block()
        let elseB = group.Block()
        let joinB = group.Block()

        let obj = entry.Allocate(rootRef, rootTy)
        // Write path [0, 0] (Mid.deep) and sub-path [0, 0, 1] (Mid.deep.f1), while top member [0] is never accessed whole.
        entry.emit.CreateStoreElementRef(fn.Param(1), obj, [0, 0], entry.id)
        entry.Branch(fn.Param(0), thenB, elseB)

        thenB.emit.CreateStoreElementRef(fn.Param(2), obj, [0, 0, 1], thenB.id)
        thenB.Jump(joinB)

        elseB.Jump(joinB)

        let read = joinB.emit.CreateField(i64, obj, [0, 0, 1], joinB.id)
        joinB.Exit(value: Some(read))

        let pkg = ir.Finish()
        let rewritten = ArenaScalarReplacement.RunOnPackage(pkg)
        @Expect(rewritten, 0)
        ChirArenaVerifier.Verify(fn.body)
    }

    @TestCase
    func sroaRejectsNonDominatingAllocationBypassedOnAlternateEdge(): Unit {
        let ir = OptIR("sroa_bypass_neg")
        let i64 = ir.types.GetInt64Ty()
        let boolTy = ir.types.GetBoolTy()
        let (_, boxTy) = DeclareNominal(ir, CustomDefKind.TYPE_CLASS, "Boxed", [i64])
        let boxRef = ir.types.GetRefTy(boxTy)

        let fn = ir.Declare(ir.types.GetFuncTy([boolTy, i64], i64), "bypassedAlloc")
        let group = fn.Group()
        let entry = group.Block()
        let allocB = group.Block()
        let altB = group.Block()
        let joinB = group.Block()

        entry.Branch(fn.Param(0), allocB, altB)

        let obj = allocB.Allocate(boxRef, boxTy)
        allocB.emit.CreateStoreElementRef(fn.Param(1), obj, [0], allocB.id)
        allocB.Jump(joinB)

        altB.Jump(joinB)

        // Use in joinB is reachable via altB bypassing allocB; SROA must reject it.
        let read = joinB.emit.CreateField(i64, obj, [0], joinB.id)
        joinB.Exit(value: Some(read))

        let pkg = ir.Finish()
        let rewritten = ArenaScalarReplacement.RunOnPackage(pkg)
        @Expect(rewritten, 0)
    }

    @TestCase
    func escapeAnalysisPreservesPrecisionAcrossScalarsAndFieldWrites(): Unit {
        let ir = OptIR("escape_hotpath")
        let i64 = ir.types.GetInt64Ty()
        let (_, pairTy) = DeclareNominal(ir, CustomDefKind.TYPE_CLASS, "Pair", [i64, i64])
        let pairRef = ir.types.GetRefTy(pairTy)
        let (_, holderTy) = DeclareNominal(ir, CustomDefKind.TYPE_CLASS, "Holder", [pairRef, pairRef])
        let holderRef = ir.types.GetRefTy(holderTy)

        let fn = ir.Declare(ir.types.GetFuncTy([i64, holderRef], i64), "mixedEscape")
        let entry = fn.Group().Block()
        var acc = fn.Param(0)
        for (i in 0..32) {
            let k = entry.Int(i64, i)
            acc = entry.emit.CreateBinaryExpression(ExprKind.ADD, i64, acc, k, entry.id)
        }
        let localPair = entry.Allocate(pairRef, pairTy)
        entry.emit.CreateStoreElementRef(acc, localPair, [0], entry.id)
        let argEscapedPair = entry.Allocate(pairRef, pairTy)
        entry.emit.CreateStoreElementRef(argEscapedPair, fn.Param(1), [0], entry.id)
        let read = entry.emit.CreateField(i64, localPair, [0], entry.id)
        entry.Exit(value: Some(read))

        let pkg = ir.Finish()
        let analysis = ArenaEscapeAnalysis.AnalyzePackage(pkg)
        @Expect(analysis.EscapeState(fn.id, localPair.id), ArenaEscapeState.NoEscape)
        @Expect(analysis.EscapeState(fn.id, argEscapedPair.id), ArenaEscapeState.ArgEscape)
        let summary = analysis.FunctionFacts(fn.id).getOrThrow().summary
        @Expect(summary.IsNonCapturing(0), true)
    }

    @TestCase
    func typeNarrowingMemoizedHierarchyFoldsAndRejectsDisjointAndUnrooted(): Unit {
        let t = TypeFactFixture()
        let unrooted = t.f.Nominal("ExternalBase")
        let fn = t.f.Fn("memoHierarchy", params: [t.Ref(t.object), t.Ref(unrooted)])
        let x = fn.params[0]
        let u = fn.params[1]
        let (yes, no) = (fn.Block(), fn.Block())
        t.Fork(fn, fn.entry, t.Is(fn, fn.entry, x, t.leaf), yes, no)
        // Multiple repeated queries against same hierarchy pair exercise memoized Subtype/RootedAtObject.
        let isBase1 = t.Is(fn, yes, x, t.base)
        let isBase2 = t.Is(fn, yes, x, t.base)
        let isOther = t.Is(fn, yes, x, t.other)
        let isUnrooted = t.Is(fn, yes, u, t.other)
        fn.Exit(yes)
        fn.Exit(no)

        let changed = t.Narrow(fn)
        @Expect(changed >= 3, true)
        @Expect(t.Answer(fn, isBase1), "yes")
        @Expect(t.Answer(fn, isBase2), "yes")
        @Expect(t.Answer(fn, isOther), "no")
        // Unrooted class hierarchy must not be falsely proven disjoint.
        @Expect(t.Answer(fn, isUnrooted), "?")
    }

    @TestCase
    func effectMapAffectedByHandlesDagCyclesAndIsolatedNodes(): Unit {
        let map = ArenaOptEffectMap()
        map.Record(1u32, 2u32)
        map.Record(2u32, 3u32)
        map.Record(2u32, 4u32)
        map.Record(3u32, 1u32) // cycle back to source

        let affected = map.AffectedBy(1u32)
        @Expect(affected.size, 3)
        let set = HashSet<FuncId>(affected)
        @Expect(set.contains(2u32), true)
        @Expect(set.contains(3u32), true)
        @Expect(set.contains(4u32), true)
        @Expect(set.contains(1u32), false)

        // Isolated source has no affected callers.
        @Expect(map.AffectedBy(99u32).size, 0)
    }
}
