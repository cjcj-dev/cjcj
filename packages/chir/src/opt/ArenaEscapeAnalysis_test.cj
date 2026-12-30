package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.REF_PACKAGE_NAME
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaEscapeAnalysisTest {
    @TestCase
    func LatticeLaws(): Unit {
        let bottom = ArenaEscapeState.NoEscape
        let middle = ArenaEscapeState.ArgEscape
        let top = ArenaEscapeState.GlobalEscape
        let states = [bottom, middle, top]
        for (i in 0..states.size) {
            let a = states[i]
            @Expect(a.Join(a), a)
            @Expect(a.Join(bottom), a)
            @Expect(a.Join(top), top)
            for (j in 0..states.size) {
                let b = states[j]
                let joined = a.Join(b)
                let joinIndex = if (joined.IsNoEscape()) { 0 } else if (joined.IsGlobalEscape()) { 2 } else { 1 }
                @Expect(joined, b.Join(a))
                @Expect(a.Join(states[min(i, j)]), a)
                @Expect(states[min(i, joinIndex)], a)
                for (c in states) { @Expect(a.Join(b.Join(c)), a.Join(b).Join(c)) }
            }
        }
        @Expect(bottom.IsNoEscape())
        @Expect(!middle.IsNoEscape() && !middle.IsGlobalEscape())
        @Expect(top.IsGlobalEscape())
    }

    @TestCase
    func LocalReadWriteLeavesAllocationAndIRIntact(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let fn = ir.Declare(ir.types.GetFuncTy([], ty), "readWrite")
        let entry = fn.Group().Block()
        let slot = entry.Allocate(ir.types.GetRefTy(ty), ty)
        entry.Store(entry.Int(ty, 7), slot)
        entry.Exit(value: Some(entry.Load(ty, slot)))
        let pkg = ir.Finish()
        ChirArenaVerifier.Verify(fn.body)
        let epoch = fn.body.MutationEpoch()

        let facts = ArenaEscapeAnalysis.AnalyzeFunction(fn.body)
        @Expect(facts.EscapeState(slot.id), ArenaEscapeState.NoEscape)
        @Expect(facts.NonEscapingAllocations().size, 1)
        @Expect(facts.NonEscapingAllocations()[0], slot.id)
        @Expect(facts.RejectedCandidates().size, 0)
        @Expect(ArenaEscapeAnalysis.AnalyzePackage(pkg).EscapeState(fn.id, slot.id), ArenaEscapeState.NoEscape)
        @Expect(fn.body.MutationEpoch(), epoch)
    }

    @TestCase
    func ReferenceLoadCanEscapeWithoutEscapingItsSlot(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let ref = ir.types.GetRefTy(ty)
        let fn = ir.Declare(ir.types.GetFuncTy([], ref), "returnLoad")
        let entry = fn.Group().Block()
        let value = entry.Allocate(ref, ty)
        let slot = entry.Allocate(ir.types.GetRefTy(ref), ref)
        entry.Store(value, slot)
        entry.Exit(value: Some(entry.Load(ref, slot)))
        ir.Finish()
        ChirArenaVerifier.Verify(fn.body)

        let facts = ArenaEscapeAnalysis.AnalyzeFunction(fn.body)
        @Expect(facts.EscapeState(value.id), ArenaEscapeState.ArgEscape)
        @Expect(!facts.RegionEscape(value.id))
        @Expect(facts.EscapeState(slot.id), ArenaEscapeState.NoEscape)
        let rejected = facts.RejectedCandidates()
        @Assert(rejected.size, 1)
        @Expect(rejected[0].functionId, fn.id)
        @Expect(rejected[0].expr, fn.emit.DefExpr(value))
        @Expect(rejected[0].value, value.id)
        @Expect(match (rejected[0].reason) {
            case ArenaEscapeReason.CallerVisible => true
            case _ => false
        })
    }

    @TestCase
    func DenseAliasWritesWidenRatherThanTrustingPartialFacts(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let ref = ir.types.GetRefTy(ty)
        let slotType = ir.types.GetRefTy(ref)
        let fn = ir.Declare(ir.types.GetFuncTy([], ir.types.GetUnitTy()), "denseAliasWrites")
        let entry = fn.Group().Block()
        let slot = entry.Allocate(slotType, ref)
        for (_ in 0..272) {
            entry.Store(entry.Allocate(ref, ty), slot)
        }
        let aliases = entry.Load(ref, slot)
        for (_ in 0..272) {
            entry.Store(aliases, entry.Allocate(slotType, ref))
        }
        entry.Exit()
        ir.Finish()
        ChirArenaVerifier.Verify(fn.body)

        let facts = ArenaEscapeAnalysis.AnalyzeFunction(fn.body)
        @Expect(facts.summary.widened)
        @Expect(facts.EscapeState(slot.id), ArenaEscapeState.GlobalEscape)
        @Expect(facts.NonEscapingAllocations().isEmpty())
        @Expect(match (facts.RejectedCandidates()[0].reason) {
            case ArenaEscapeReason.AnalysisLimit => true
            case _ => false
        })
    }

    @TestCase
    func GlobalStoreThroughProjectionAndCast(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let ref = ir.types.GetRefTy(ty)
        let tuple = ir.types.GetTupleTy([ref])
        let global = ir.Global(ir.types.GetRefTy(tuple), "sink")
        let fn = ir.Declare(ir.types.GetFuncTy([], ir.types.GetUnitTy()), "writeGlobalField")
        let entry = fn.Group().Block()
        let value = entry.Allocate(ref, ty)
        let cast = entry.emit.CreateCastToConcrete(ref, value, entry.id)
        let field = entry.emit.CreateGetElementRef(ir.types.GetRefTy(ref), fn.Global(global), [0], entry.id)
        entry.Store(cast, field)
        entry.Exit()
        ir.Finish()
        ChirArenaVerifier.Verify(fn.body)

        let facts = ArenaEscapeAnalysis.AnalyzeFunction(fn.body)
        @Expect(facts.EscapeState(value.id), ArenaEscapeState.GlobalEscape)
        @Expect(facts.EscapeState(field.id), ArenaEscapeState.GlobalEscape)
        @Expect(facts.NonEscapingAllocations().size, 0)
    }

    @TestCase
    func ParameterFieldStoreIsCallerVisibleAndHasAnEffect(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let ref = ir.types.GetRefTy(ty)
        let tuple = ir.types.GetTupleTy([ty, ref])
        let tupleRef = ir.types.GetRefTy(tuple)
        let unit = ir.types.GetUnitTy()
        let sink = ir.Global(ir.types.GetRefTy(tupleRef), "sink")
        let writer = ir.Declare(ir.types.GetFuncTy([ref, tupleRef], unit), "writeField")
        let write = writer.Group().Block()
        write.emit.CreateStoreElementRef(writer.Param(0), writer.Param(1), [1], write.id)
        write.Exit()

        let caller = ir.Declare(ir.types.GetFuncTy([tupleRef], unit), "callWriter")
        let entry = caller.Group().Block()
        let local = entry.Allocate(ref, ty)
        let visible = entry.Allocate(ref, ty)
        let escaping = entry.Allocate(ref, ty)
        let container = entry.Allocate(tupleRef, tuple)
        entry.Apply(unit, writer, args: [local, container])
        entry.Apply(unit, writer, args: [visible, caller.Param(0)])
        entry.emit.CreateStoreElementRef(escaping, caller.Param(0), [1], entry.id)
        entry.Exit()

        let leaking = ir.Declare(ir.types.GetFuncTy([tupleRef], unit), "leakFieldOwner")
        let leak = leaking.Group().Block()
        let published = leak.Allocate(ref, ty)
        leak.emit.CreateStoreElementRef(published, leaking.Param(0), [1], leak.id)
        leak.Store(leaking.Param(0), sink)
        leak.Exit()
        let pkg = ir.Finish()
        for (fn in [writer, caller, leaking]) { ChirArenaVerifier.Verify(fn.body) }

        let facts = ArenaEscapeAnalysis.AnalyzePackage(pkg)
        let summary = facts.FunctionFacts(writer.id).getOrThrow().summary
        @Expect(summary.FlowsToParameterField(0, 1, field: 1))
        @Expect(!summary.FlowsToParameterField(0, 1, field: 0))
        @Expect(!summary.EscapesToHeap(0))
        @Expect(facts.EscapeState(caller.id, local.id), ArenaEscapeState.NoEscape)
        @Expect(facts.EscapeState(caller.id, visible.id), ArenaEscapeState.ArgEscape)
        @Expect(facts.EscapeState(caller.id, escaping.id), ArenaEscapeState.ArgEscape)
        @Expect(facts.EscapeState(leaking.id, published.id), ArenaEscapeState.GlobalEscape)
    }

    @TestCase
    func AggregateFieldAndBoxCarryContainedReferences(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let ref = ir.types.GetRefTy(ty)
        let tuple = ir.types.GetTupleTy([ref])
        let boxed = ir.types.GetBoxTy(ty)
        let fn = ir.Declare(ir.types.GetFuncTy([], ref), "returnProjection")
        let entry = fn.Group().Block()
        let value = entry.Allocate(ref, ty)
        let unusedBox = entry.emit.CreateBox(boxed, entry.Int(ty, 3), entry.id)
        let record = entry.emit.CreateTuple(tuple, [value], entry.id)
        let field = entry.emit.CreateField(ref, record, [0], entry.id)
        entry.Exit(value: Some(field))
        ir.Finish()
        ChirArenaVerifier.Verify(fn.body)

        let facts = ArenaEscapeAnalysis.AnalyzeFunction(fn.body)
        @Expect(facts.EscapeState(value.id), ArenaEscapeState.ArgEscape)
        @Expect(facts.EscapeState(unusedBox.id), ArenaEscapeState.NoEscape)
    }

    @TestCase
    func ClosureCaptureEscapes(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let unit = ir.types.GetUnitTy()
        let signature = ir.types.GetFuncTy([], unit)
        let fn = ir.Declare(signature, "makeClosure")
        let entry = fn.Group().Block()
        let capture = entry.Allocate(ir.types.GetRefTy(ty), ty)
        let nested = fn.Group()
        let lambdaBody = nested.Block()
        entry.emit.CreateLambda(signature, signature, nested.id, entry.id)
        lambdaBody.Load(ty, capture)
        lambdaBody.Exit()
        entry.Exit()
        ir.Finish()
        ChirArenaVerifier.Verify(fn.body)

        let facts = ArenaEscapeAnalysis.AnalyzeFunction(fn.body)
        @Expect(facts.EscapeState(capture.id), ArenaEscapeState.GlobalEscape)
    }

    @TestCase
    func OpaqueVirtualForeignSpawnAndReflectionEscape(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let ref = ir.types.GetRefTy(ty)
        let unit = ir.types.GetUnitTy()
        let signature = ir.types.GetFuncTy([ref], unit)
        let opaque = ir.Declare(signature, "bodiless")
        // A body alone gives no assurance about a foreign call.
        let foreignFn = ir.Declare(ir.types.GetFuncTy([ref], unit, isCFunc: true), "foreign")
        foreignFn.EnableAttr(Attribute.FOREIGN)
        foreignFn.Group().Block().Exit()
        let method = ir.Declare(signature, "virtual")
        method.Group().Block().Exit()
        let fn = ir.Declare(ir.types.GetFuncTy([], unit), "boundaries")
        let entry = fn.Group().Block()
        let a = entry.Allocate(ref, ty)
        let b = entry.Allocate(ref, ty)
        let c = entry.Allocate(ref, ty)
        let d = entry.Allocate(ref, ty)
        let e = entry.Allocate(ref, ty)
        let f = entry.Allocate(ref, ty)
        entry.Apply(unit, opaque, args: [a])
        entry.Apply(unit, foreignFn, args: [b])
        entry.emit.CreateInvoke(unit, ArenaInvokeContext(fn.Ref(method), c, ArenaCallContext()), entry.id)
        entry.emit.CreateSpawn(unit, fn.Ref(method), d, entry.id)
        entry.emit.CreateGetRTTI(ir.types.GetCPointerTy(ty), e, entry.id)
        entry.emit.CreateIntrinsic(ir.types.GetCPointerTy(ty), IntrinsicKind.INOUT_PARAM, [f], [], entry.id)
        entry.Exit()
        let pkg = ir.Finish()
        ChirArenaVerifier.Verify(fn.body)

        let facts = ArenaEscapeAnalysis.AnalyzePackage(pkg)
        for (value in [a, b, c, d, f]) {
            @Expect(facts.EscapeState(fn.id, value.id), ArenaEscapeState.GlobalEscape)
        }
        // Reading the TypeInfo header publishes nothing.
        @Expect(facts.EscapeState(fn.id, e.id), ArenaEscapeState.NoEscape)
    }

    @TestCase
    func ExclaveExportsExplicitResultAndImplicitReturnSlotContents(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let ref = ir.types.GetRefTy(ty)
        let explicit = ir.Declare(ir.types.GetFuncTy([], ref), "explicitExclaveReturn")
        let outside = explicit.Group().Block()
        let child = explicit.Group()
        let inside = child.Block()
        let result = inside.Allocate(ref, ty)
        outside.emit.CreateExclave(child.id, outside.id)
        inside.Exit(value: Some(result))

        let implicit = ir.Declare(ir.types.GetFuncTy([], ref), "implicitExclaveReturn")
        let root = implicit.Group()
        let entry = root.Block()
        let slot = entry.Allocate(ir.types.GetRefTy(ref), ref)
        root.ReturnSlot(slot)
        let nested = implicit.Group()
        let body = nested.Block()
        let stored = body.Allocate(ref, ty)
        body.Store(stored, slot)
        body.Exit()
        entry.emit.CreateExclave(nested.id, entry.id)
        ir.Finish()

        for ((fn, value) in [(explicit, result), (implicit, stored)]) {
            ChirArenaVerifier.Verify(fn.body)
            let facts = ArenaEscapeAnalysis.AnalyzeFunction(fn.body)
            @Expect(facts.EscapeState(value.id), ArenaEscapeState.ArgEscape)
            @Expect(facts.RegionEscape(value.id))
            @Expect(facts.LocalMode(value.id), CHIRMode.NONE)
        }
    }

    @TestCase
    func LocalProvenanceControlsCallerRegionPlacement(): Unit {
        let ir = OptIR("escape")
        let def = ir.Nominal(CustomDefKind.TYPE_CLASS, "escape", "Node", source: "Node")
        let ordinary = ir.types.GetClassTy(def, [])
        ir.SetNominalType(def, ordinary)
        let local = ir.types.WithModal(ordinary, 2u8)
        let maybe = ir.types.WithModal(ordinary, 1u8)
        let unit = ir.types.GetUnitTy()

        let inFrame = ir.Declare(ir.types.GetFuncTy([ir.types.GetRefTy(local)], unit), "localFrame")
        let entry = inFrame.Group().Block()
        inFrame.body.AppendExpr(entry.id, ExprKind.START_REGION, [])
        let scratch = entry.Allocate(ir.types.GetRefTy(local), local)
        inFrame.body.AppendExpr(entry.id, ExprKind.END_REGION, [])
        let unmarked = entry.Allocate(ir.types.GetRefTy(local), local)
        entry.Exit()

        let exclave = ir.Declare(ir.types.GetFuncTy([], unit), "exclave")
        exclave.EnableAttr(Attribute.EXCLAVE)
        let body = exclave.Group().Block()
        let heap = body.Allocate(ir.types.GetRefTy(ordinary), ordinary)
        let owned = body.Allocate(ir.types.GetRefTy(local), local)
        let conditional = body.Allocate(ir.types.GetRefTy(maybe), maybe)
        body.Exit()
        ir.Finish()
        ChirArenaVerifier.Verify(exclave.body)

        let localFacts = ArenaEscapeAnalysis.AnalyzeFunction(inFrame.body)
        @Expect(localFacts.LocalMode(inFrame.Param(0).id), CHIRMode.MUST)
        @Expect(localFacts.LocalMode(scratch.id), CHIRMode.MUST)
        @Expect(localFacts.EscapeState(scratch.id), ArenaEscapeState.NoEscape)
        @Expect(!localFacts.RegionEscape(scratch.id))
        @Expect(localFacts.EscapeState(unmarked.id), ArenaEscapeState.ArgEscape)
        @Expect(localFacts.RegionEscape(unmarked.id))

        let facts = ArenaEscapeAnalysis.AnalyzeFunction(exclave.body)
        @Expect(facts.LocalMode(heap.id), CHIRMode.NONE)
        @Expect(facts.LocalMode(owned.id), CHIRMode.MUST)
        @Expect(facts.LocalMode(conditional.id), CHIRMode.MAYBE)
        @Expect(facts.EscapeState(heap.id), ArenaEscapeState.NoEscape)
        @Expect(!facts.RegionEscape(heap.id))
        for (value in [owned, conditional]) {
            @Expect(facts.EscapeState(value.id), ArenaEscapeState.ArgEscape)
            @Expect(facts.RegionEscape(value.id))
        }
    }

    @TestCase
    func ExclaveStorageRetainsParameterWithoutReturningIt(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let ref = ir.types.GetRefTy(ty)
        let unit = ir.types.GetUnitTy()
        let tuple = ir.types.WithModal(ir.types.GetTupleTy([ref]), 2u8)
        let writer = ir.Declare(ir.types.GetFuncTy([ref], unit), "exclaveWriter")
        writer.EnableAttr(Attribute.EXCLAVE)
        let body = writer.Group().Block()
        let owner = body.Allocate(ir.types.GetRefTy(tuple), tuple)
        body.emit.CreateStoreElementRef(writer.Param(0), owner, [0], body.id)
        body.Exit()

        let caller = ir.Declare(ir.types.GetFuncTy([], unit), "callExclaveWriter")
        let entry = caller.Group().Block()
        let value = entry.Allocate(ref, ty)
        entry.Apply(unit, writer, args: [value])
        entry.Exit()
        let pkg = ir.Finish()
        for (fn in [writer, caller]) { ChirArenaVerifier.Verify(fn.body) }

        let analysis = ArenaEscapeAnalysis.AnalyzePackage(pkg)
        let writerFacts = analysis.FunctionFacts(writer.id).getOrThrow()
        @Expect(writerFacts.summary.FlowsToCallerRegion(0))
        @Expect(!writerFacts.summary.FlowsToReturn(0))
        @Expect(!writerFacts.summary.EscapesToHeap(0))
        let callerFacts = analysis.FunctionFacts(caller.id).getOrThrow()
        @Expect(callerFacts.EscapeState(value.id), ArenaEscapeState.ArgEscape)
        @Expect(callerFacts.RegionEscape(value.id))
    }

    @TestCase
    func RejectsFinalizableWeakAndDynamicAllocations(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let unit = ir.types.GetUnitTy()
        let final = ir.Nominal(CustomDefKind.TYPE_CLASS, "escape", "Final", source: "Final")
        let finalTy = ir.types.GetClassTy(final, [])
        ir.SetNominalType(final, finalTy)
        let finalize = ir.Declare(ir.types.GetFuncTy([], unit), "finalize")
        finalize.SetFuncKind(FuncKind.FINALIZER)
        finalize.SetOwner(final)
        ir.types.AddDefMethod(final, finalize.id)
        let derived = ir.Nominal(CustomDefKind.TYPE_CLASS, "escape", "Derived", source: "Derived")
        let derivedTy = ir.types.GetClassTy(derived, [])
        ir.SetNominalType(derived, derivedTy)
        var row = ir.types.ReadDefinition(derived)
        row.superClass = finalTy
        ir.types.SetDefinition(derived, row)
        let weak = ir.Nominal(CustomDefKind.TYPE_CLASS, REF_PACKAGE_NAME, "WeakRef", source: "WeakRef")
        let weakTy = ir.types.GetClassTy(weak, [])
        let array = ir.types.GetRawArrayTy(ty, 1)
        let generic = ir.types.InternGenericType("T", "T")
        let fn = ir.Declare(ir.types.GetFuncTy([ty], unit), "allocationKinds", generics: [generic])
        let entry = fn.Group().Block()
        let a = entry.Allocate(ir.types.GetRefTy(finalTy), finalTy)
        let b = entry.Allocate(ir.types.GetRefTy(derivedTy), derivedTy)
        let c = entry.Allocate(ir.types.GetRefTy(weakTy), weakTy)
        let d = entry.Allocate(ir.types.GetRefTy(generic), generic)
        let e = entry.emit.CreateRawArrayAllocate(ir.types.GetRefTy(array), ty, fn.Param(0), entry.id)
        let f = entry.emit.CreateRawArrayAllocate(ir.types.GetRefTy(array), ty, entry.Int(ty, 4), entry.id)
        entry.Exit()
        ir.Finish()
        ChirArenaVerifier.Verify(fn.body)

        let facts = ArenaEscapeAnalysis.AnalyzeFunction(fn.body)
        for (value in [a, b, c, d]) { @Expect(facts.EscapeState(value.id), ArenaEscapeState.GlobalEscape) }
        @Expect(facts.EscapeState(e.id), ArenaEscapeState.NoEscape)
        @Expect(facts.EscapeState(f.id), ArenaEscapeState.NoEscape)
        let rejected = facts.RejectedCandidates()
        @Assert(rejected.size, 5)
        @Expect(match (rejected[0].reason) {
            case ArenaEscapeReason.WeakOrFinalizable => true
            case _ => false
        })
        @Expect(match (rejected[3].reason) {
            case ArenaEscapeReason.DynamicLayout => true
            case _ => false
        })
    }

    @TestCase
    func PublishingOneFieldPreservesSiblingAndOwner(): Unit {
        let ir = OptIR("escape")
        let int = ir.types.GetInt64Ty()
        let ref = ir.types.GetRefTy(int)
        let def = ir.Nominal(CustomDefKind.TYPE_CLASS, "escape", "Pair")
        let ty = ir.types.GetClassTy(def, [])
        ir.SetNominalType(def, ty)
        ir.Field(def, "first", ref)
        ir.Field(def, "second", ref)
        let sink = ir.Global(ir.types.GetRefTy(ref), "sink")
        let fn = ir.Declare(ir.types.GetFuncTy([], ir.types.GetUnitTy()), "publishField")
        let block = fn.Group().Block()
        let owner = block.Allocate(ir.types.GetRefTy(ty), ty)
        let first = block.Allocate(ref, int)
        let second = block.Allocate(ref, int)
        block.emit.CreateStoreElementRef(first, owner, [0], block.id)
        let address = block.emit.CreateGetElementRef(ir.types.GetRefTy(ref), owner, [1], block.id)
        block.Store(second, address)
        let read = block.Load(ref, address)
        block.Load(int, read)
        block.Store(block.emit.CreateField(ref, owner, [0], block.id), sink)
        block.Exit()
        ir.Finish()
        fn.Verify()

        let facts = ArenaEscapeAnalysis.AnalyzeFunction(fn.body)
        @Expect(facts.EscapeState(first.id), ArenaEscapeState.GlobalEscape)
        for (v in [owner, second, read]) { @Expect(facts.EscapeState(v.id), ArenaEscapeState.NoEscape) }
    }

    @TestCase
    func UnknownIndexAndWideLayoutMergeFieldContents(): Unit {
        for ((count, named) in [(2, true), (17, false)]) {
            let ir = OptIR("escape")
            let int = ir.types.GetInt64Ty()
            let ref = ir.types.GetRefTy(int)
            let def = ir.Nominal(CustomDefKind.TYPE_STRUCT, "escape", "Record")
            let ty = ir.types.GetStructTy(def, [])
            ir.SetNominalType(def, ty)
            for (i in 0..count) { ir.Field(def, "field" + i.toString(), ref) }
            let sink = ir.Global(ir.types.GetRefTy(ref), "sink")
            let fn = ir.Declare(ir.types.GetFuncTy([], ir.types.GetUnitTy()), "imprecise")
            let block = fn.Group().Block()
            let owner = block.Allocate(ir.types.GetRefTy(ty), ty)
            let stored = block.Allocate(ref, int)
            if (named) {
                block.emit.CreateStoreElementByName(stored, owner, ["field0"], block.id)
            } else {
                block.emit.CreateStoreElementRef(stored, owner, [0], block.id)
            }
            block.Store(block.emit.CreateField(ref, owner, [1], block.id), sink)
            block.Exit()
            ir.Finish()
            fn.Verify()
            let facts = ArenaEscapeAnalysis.AnalyzeFunction(fn.body)
            @Expect(facts.EscapeState(stored.id), ArenaEscapeState.GlobalEscape)
            @Expect(facts.EscapeState(owner.id), ArenaEscapeState.NoEscape)
        }
    }

    @TestCase
    func ReadonlyInspectionsKeepAllocationsLocalAndCastsKeepAliases(): Unit {
        let ir = OptIR("escape")
        let int = ir.types.GetInt64Ty()
        let bool = ir.types.GetBoolTy()
        let def = ir.Nominal(CustomDefKind.TYPE_CLASS, "escape", "Node")
        let ty = ir.types.GetClassTy(def, [])
        ir.SetNominalType(def, ty)
        let ref = ir.types.GetRefTy(ty)
        let array = ir.types.GetRefTy(ir.types.GetRawArrayTy(int, 1))
        let fn = ir.Declare(ir.types.GetFuncTy([int], ir.types.GetUnitTy()), "inspect")
        let sink = ir.Global(ir.types.GetRefTy(ref), "sink")
        let block = fn.Group().Block()
        let object = block.Allocate(ref, ty)
        let escaping = block.Allocate(ref, ty)
        let cast = block.emit.CreateClassStaticCast(ref, object, block.id)
        block.emit.CreateInstanceOf(bool, cast, ty, block.id)
        block.Binary(ExprKind.EQUAL, bool, cast, object)
        let numericCast = block.emit.CreateNumericCast(ref, cast, block.id)
        block.emit.CreateInstanceOf(bool, numericCast, ty, block.id)
        block.Store(block.emit.CreateNumericCast(ref, escaping, block.id), sink)
        let raw = block.emit.CreateRawArrayAllocate(array, int, fn.Param(0), block.id)
        let size = block.emit.CreateIntrinsic(int, IntrinsicKind.ARRAY_SIZE, [raw], [int], block.id)
        block.Binary(ExprKind.ADD, int, size, fn.Param(0))
        block.Exit()
        ir.Finish()
        fn.Verify()

        let facts = ArenaEscapeAnalysis.AnalyzeFunction(fn.body)
        for (v in [object, cast, numericCast, raw]) { @Expect(facts.EscapeState(v.id), ArenaEscapeState.NoEscape) }
        @Expect(facts.EscapeState(escaping.id), ArenaEscapeState.GlobalEscape)
    }

    @TestCase
    func DirectReadAndHeapSummariesDistinguishArguments(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let tuple = ir.types.GetTupleTy([ty])
        let ref = ir.types.GetRefTy(tuple)
        let unit = ir.types.GetUnitTy()
        let sink = ir.Global(ir.types.GetRefTy(ref), "sink")
        let reader = ir.Declare(ir.types.GetFuncTy([ref], ty), "readField")
        let read = reader.Group().Block()
        let field = read.emit.CreateGetElementRef(ir.types.GetRefTy(ty), reader.Param(0), [0], read.id)
        read.Exit(value: Some(read.Load(ty, field)))

        let publisher = ir.Declare(ir.types.GetFuncTy([ref], unit), "publish")
        let publish = publisher.Group().Block()
        publish.Store(publisher.Param(0), sink)
        publish.Exit()

        let caller = ir.Declare(ir.types.GetFuncTy([], unit), "callBoth")
        let group = caller.Group()
        let entry = group.Block()
        let ok = group.Block()
        let afterRead = group.Block()
        let error = group.Block()
        let local = entry.emit.CreateTryAllocate(ref, tuple, ok.id, error.id, entry.id)
        ok.TryApply(ty, reader, ArenaCallContext(args: [local]), afterRead, error)
        let escaping = afterRead.Allocate(ref, tuple)
        afterRead.Apply(unit, publisher, args: [escaping])
        afterRead.Exit()
        error.Exit()
        let pkg = ir.Finish()
        for (fn in [reader, publisher, caller]) { ChirArenaVerifier.Verify(fn.body) }

        let facts = ArenaEscapeAnalysis.AnalyzePackage(pkg)
        let reads = facts.FunctionFacts(reader.id).getOrThrow()
        @Expect(reads.EscapeState(reader.Param(0).id), ArenaEscapeState.ArgEscape)
        @Expect(!reads.summary.EscapesToHeap(0))
        @Expect(!reads.summary.FlowsToReturn(0))
        @Expect(facts.FunctionFacts(publisher.id).getOrThrow().summary.EscapesToHeap(0))
        @Expect(facts.EscapeState(caller.id, local.id), ArenaEscapeState.NoEscape)
        @Expect(facts.EscapeState(caller.id, escaping.id), ArenaEscapeState.GlobalEscape)
        @Expect(ArenaEscapeAnalysis.AnalyzeFunction(caller.body).EscapeState(local.id), ArenaEscapeState.GlobalEscape)
    }

    @TestCase
    func ReturnedParameterEscapesOnlyWhenCallResultEscapes(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let ref = ir.types.GetRefTy(ty)
        let unit = ir.types.GetUnitTy()
        let identity = ir.Declare(ir.types.GetFuncTy([ref], ref), "identity")
        let group = identity.Group()
        let block = group.Block()
        let slot = block.Allocate(ir.types.GetRefTy(ref), ref)
        group.ReturnSlot(slot)
        block.Store(identity.Param(0), slot)
        block.Exit()

        let caller = ir.Declare(ir.types.GetFuncTy([], unit), "useResult")
        let entry = caller.Group().Block()
        let sink = ir.Global(ir.types.GetRefTy(ref), "sink")
        let local = entry.Allocate(ref, ty)
        let escaping = entry.Allocate(ref, ty)
        entry.Apply(ref, identity, args: [local])
        entry.Store(entry.Apply(ref, identity, args: [escaping]), sink)
        entry.Exit()
        let pkg = ir.Finish()
        let facts = ArenaEscapeAnalysis.AnalyzePackage(pkg)
        @Expect(facts.FunctionFacts(identity.id).getOrThrow().summary.FlowsToReturn(0))
        @Expect(facts.EscapeState(caller.id, local.id), ArenaEscapeState.NoEscape)
        @Expect(facts.EscapeState(caller.id, escaping.id), ArenaEscapeState.GlobalEscape)
    }

    @TestCase
    func ReceiverReturningConstructorPreservesAlias(): Unit {
        let ir = OptIR("escape")
        let def = ir.Nominal(CustomDefKind.TYPE_CLASS, "escape", "Node", source: "Node")
        let ty = ir.types.GetClassTy(def, [])
        ir.SetNominalType(def, ty)
        let ref = ir.types.GetRefTy(ty)
        let unit = ir.types.GetUnitTy()
        let ctor = ir.Declare(ir.types.GetFuncTy([ref], ref), "init")
        ctor.SetFuncKind(FuncKind.CLASS_CONSTRUCTOR)
        ctor.SetOwner(def)
        ctor.Group().Block().Exit()

        let caller = ir.Declare(ir.types.GetFuncTy([], unit), "makeNode")
        let block = caller.Group().Block()
        let sink = ir.Global(ir.types.GetRefTy(ref), "sink")
        let value = block.Allocate(ref, ty)
        block.Store(block.Apply(ref, ctor, args: [value]), sink)
        block.Exit()
        let facts = ArenaEscapeAnalysis.AnalyzePackage(ir.Finish())
        @Expect(facts.FunctionFacts(ctor.id).getOrThrow().summary.FlowsToReturn(0))
        @Expect(facts.EscapeState(caller.id, value.id), ArenaEscapeState.GlobalEscape)
    }

    @TestCase
    func RecursiveComponentConvergesWithoutWideningUnrelatedParameter(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let ref = ir.types.GetRefTy(ty)
        let unit = ir.types.GetUnitTy()
        let signature = ir.types.GetFuncTy([ref, ref, ir.types.GetBoolTy()], unit)
        let sink = ir.Global(ir.types.GetRefTy(ref), "sink")
        let a = ir.Declare(signature, "first")
        let b = ir.Declare(signature, "second")
        let first = a.Group().Block()
        first.Apply(unit, b, args: [a.Param(0), a.Param(1), a.Param(2)])
        first.Exit()

        let group = b.Group()
        let second = group.Block()
        let base = group.Block()
        let recur = group.Block()
        second.Branch(b.Param(2), base, recur)
        base.Store(b.Param(0), sink)
        base.Load(ty, b.Param(1))
        base.Exit()
        recur.Apply(unit, a, args: [b.Param(0), b.Param(1), b.Param(2)])
        recur.Exit()

        let caller = ir.Declare(ir.types.GetFuncTy([], unit), "outer")
        let entry = caller.Group().Block()
        let leaks = entry.Allocate(ref, ty)
        let local = entry.Allocate(ref, ty)
        entry.Apply(unit, a, args: [leaks, local, entry.BoolConst(true)])
        entry.Exit()
        let pkg = ir.Finish()
        let facts = ArenaEscapeAnalysis.AnalyzePackage(pkg)
        for (fn in [a, b]) {
            let summary = facts.FunctionFacts(fn.id).getOrThrow().summary
            @Expect(!summary.widened)
            @Expect(summary.EscapesToHeap(0))
            @Expect(!summary.EscapesToHeap(1))
        }
        @Expect(facts.EscapeState(caller.id, leaks.id), ArenaEscapeState.GlobalEscape)
        @Expect(facts.EscapeState(caller.id, local.id), ArenaEscapeState.NoEscape)
    }

    @TestCase
    func RecursiveComponentWidensAtIterationLimit(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let ref = ir.types.GetRefTy(ty)
        let unit = ir.types.GetUnitTy()
        let signature = ir.types.GetFuncTy([ref], unit)
        let sink = ir.Global(ir.types.GetRefTy(ref), "sink")
        let cycle = Array<OptFn>(18, { i => ir.Declare(signature, "cycle" + i.toString()) })
        for (i in 0..cycle.size) {
            let fn = cycle[i]
            let block = fn.Group().Block()
            if (i == 0) { block.Store(fn.Param(0), sink) }
            block.Apply(unit, cycle[(i + 1) % cycle.size], args: [fn.Param(0)])
            block.Exit()
        }
        let caller = ir.Declare(ir.types.GetFuncTy([], unit), "callCycle")
        let entry = caller.Group().Block()
        let local = entry.Allocate(ref, ty)
        entry.Apply(unit, cycle[0], args: [local])
        entry.Exit()
        let pkg = ir.Finish()
        for (jobs in [1i64, 8i64]) {
            let facts = ArenaEscapeAnalysis.AnalyzePackage(pkg, jobs: jobs)
            for (fn in cycle) { @Expect(facts.FunctionFacts(fn.id).getOrThrow().summary.widened) }
            @Expect(facts.EscapeState(caller.id, local.id), ArenaEscapeState.GlobalEscape)
        }
    }

    @TestCase
    func RttiGuardKeepsReceiverLocal(): Unit {
        let ir = OptIR("escape")
        let bool = ir.types.GetBoolTy()
        let unit = ir.types.GetUnitTy()
        let def = ir.Nominal(CustomDefKind.TYPE_CLASS, "escape", "Guarded")
        let ty = ir.types.GetClassTy(def, [])
        ir.SetNominalType(def, ty)
        let ref = ir.types.GetRefTy(ty)
        let info = ir.types.GetCPointerTy(ir.types.GetInt64Ty())
        let sink = ir.Global(ir.types.GetRefTy(ref), "sink")
        // The guard ArenaDevirtualization emits: GET_RTTI(receiver) == GET_RTTI_STATIC(T).
        let checker = ir.Declare(ir.types.GetFuncTy([ref], bool), "isGuarded")
        let check = checker.Group().Block()
        let actual = check.emit.CreateGetRTTI(info, checker.Param(0), check.id)
        let expected = check.emit.CreateGetRTTIStatic(info, ty, check.id)
        check.Exit(value: Some(check.Binary(ExprKind.EQUAL, bool, actual, expected)))

        let caller = ir.Declare(ir.types.GetFuncTy([], unit), "guarded")
        let entry = caller.Group().Block()
        let probe = entry.Allocate(ref, ty)
        entry.emit.CreateGetRTTI(info, probe, entry.id)
        let local = entry.Allocate(ref, ty)
        entry.Apply(bool, checker, args: [local])
        let escaping = entry.Allocate(ref, ty)
        entry.emit.CreateGetRTTI(info, escaping, entry.id)
        entry.Store(escaping, sink)
        entry.Exit()
        let pkg = ir.Finish()
        for (fn in [checker, caller]) { ChirArenaVerifier.Verify(fn.body) }

        let own = ArenaEscapeAnalysis.AnalyzeFunction(caller.body)
        @Expect(own.EscapeState(probe.id), ArenaEscapeState.NoEscape)
        @Expect(own.EscapeState(escaping.id), ArenaEscapeState.GlobalEscape)
        for (jobs in [1, 4]) {
            let facts = ArenaEscapeAnalysis.AnalyzePackage(pkg, jobs: jobs)
            @Expect(facts.FunctionFacts(checker.id).getOrThrow().summary.IsNonCapturing(0))
            @Expect(facts.EscapeState(caller.id, probe.id), ArenaEscapeState.NoEscape)
            @Expect(facts.EscapeState(caller.id, local.id), ArenaEscapeState.NoEscape)
            @Expect(facts.EscapeState(caller.id, escaping.id), ArenaEscapeState.GlobalEscape)
        }
        // SROA must not drop an allocation whose header is still read.
        @Expect(ArenaScalarReplacement.Run(caller.body), 0)
        ChirArenaVerifier.Verify(caller.body)
    }

    @TestCase
    func ArrayElementAccessKeepsLocalArraysLocal(): Unit {
        let ir = OptIR("escape")
        let int = ir.types.GetInt64Ty()
        let bool = ir.types.GetBoolTy()
        let unit = ir.types.GetUnitTy()
        let def = ir.Nominal(CustomDefKind.TYPE_CLASS, "escape", "Node")
        let ty = ir.types.GetClassTy(def, [])
        ir.SetNominalType(def, ty)
        let ref = ir.types.GetRefTy(ty)
        let ints = ir.types.GetRefTy(ir.types.GetRawArrayTy(int, 1))
        let nodes = ir.types.GetRefTy(ir.types.GetRawArrayTy(ref, 1))
        let fn = ir.Declare(ir.types.GetFuncTy([int], int), "elements")
        let block = fn.Group().Block()
        let index = fn.Param(0)
        let numbers = block.emit.CreateRawArrayAllocate(ints, int, index, block.id)
        block.emit.CreateIntrinsic(unit, IntrinsicKind.ARRAY_SET, [numbers, index, block.Int(int, 7)], [int], block.id)
        let number = block.emit.CreateIntrinsic(int, IntrinsicKind.ARRAY_GET_UNCHECKED, [numbers, index], [int], block.id)
        let objects = block.emit.CreateRawArrayAllocate(nodes, ref, index, block.id)
        let object = block.Allocate(ref, ty)
        block.emit.CreateIntrinsic(unit, IntrinsicKind.ARRAY_SET_UNCHECKED, [objects, index, object], [ref], block.id)
        let loaded = block.emit.CreateIntrinsic(ref, IntrinsicKind.ARRAY_GET, [objects, index], [ref], block.id)
        block.emit.CreateInstanceOf(bool, loaded, ty, block.id)
        let element = block.emit.CreateIntrinsic(ir.types.GetRefTy(ref), IntrinsicKind.ARRAY_GET_REF_UNCHECKED,
            [objects, index], [ref], block.id)
        let viaRef = block.Load(ref, element)
        block.emit.CreateInstanceOf(bool, viaRef, ty, block.id)
        block.Exit(value: Some(number))
        ir.Finish()
        fn.Verify()

        let facts = ArenaEscapeAnalysis.AnalyzeFunction(fn.body)
        for (v in [numbers, objects, object, loaded, element, viaRef]) {
            @Expect(facts.EscapeState(v.id), ArenaEscapeState.NoEscape)
        }
        // The array still refers to the object, so it must stay a real allocation.
        @Expect(ArenaScalarReplacement.Run(fn.body), 0)
        fn.Verify()
    }

    @TestCase
    func ArrayElementFlowsPublishStoredObjects(): Unit {
        let ir = OptIR("escape")
        let int = ir.types.GetInt64Ty()
        let unit = ir.types.GetUnitTy()
        let def = ir.Nominal(CustomDefKind.TYPE_CLASS, "escape", "Node")
        let ty = ir.types.GetClassTy(def, [])
        ir.SetNominalType(def, ty)
        let ref = ir.types.GetRefTy(ty)
        let nodes = ir.types.GetRefTy(ir.types.GetRawArrayTy(ref, 1))
        let arrays = ir.Global(ir.types.GetRefTy(nodes), "arrays")
        let objects = ir.Global(ir.types.GetRefTy(ref), "objects")
        let fn = ir.Declare(ir.types.GetFuncTy([int, nodes], unit), "publish")
        let block = fn.Group().Block()
        let index = fn.Param(0)
        // Publishing the array after the store also publishes its element.
        let escaping = block.emit.CreateRawArrayAllocate(nodes, ref, index, block.id)
        let stored = block.Allocate(ref, ty)
        block.emit.CreateIntrinsic(unit, IntrinsicKind.ARRAY_SET, [escaping, index, stored], [ref], block.id)
        block.Store(escaping, arrays)
        // Publishing a loaded element publishes whatever was stored.
        let local = block.emit.CreateRawArrayAllocate(nodes, ref, index, block.id)
        let read = block.Allocate(ref, ty)
        block.emit.CreateIntrinsic(unit, IntrinsicKind.ARRAY_SET_UNCHECKED, [local, index, read], [ref], block.id)
        let loaded = block.emit.CreateIntrinsic(ref, IntrinsicKind.ARRAY_GET, [local, index], [ref], block.id)
        block.Store(loaded, objects)
        // A store through an element address reaches the same contents.
        let viaRef = block.Allocate(ref, ty)
        let element = block.emit.CreateIntrinsic(ir.types.GetRefTy(ref), IntrinsicKind.ARRAY_GET_REF_UNCHECKED,
            [escaping, index], [ref], block.id)
        block.Store(viaRef, element)
        // Storing into a caller's array retains the object beyond the call.
        let retained = block.Allocate(ref, ty)
        block.emit.CreateIntrinsic(unit, IntrinsicKind.ARRAY_SET, [fn.Param(1), index, retained], [ref], block.id)
        block.Exit()
        ir.Finish()
        fn.Verify()

        let facts = ArenaEscapeAnalysis.AnalyzeFunction(fn.body)
        for (v in [escaping, stored, read, loaded, viaRef]) {
            @Expect(facts.EscapeState(v.id), ArenaEscapeState.GlobalEscape)
        }
        @Expect(!facts.EscapeState(retained.id).IsNoEscape())
        @Expect(!facts.NonEscapingAllocations().contains(retained.id))
    }

    @TestCase
    func FrameRegionFollowsControlFlow(): Unit {
        let ir = OptIR("escape")
        let def = ir.Nominal(CustomDefKind.TYPE_CLASS, "escape", "Node", source: "Node")
        let ordinary = ir.types.GetClassTy(def, [])
        ir.SetNominalType(def, ordinary)
        let local = ir.types.WithModal(ordinary, 2u8)
        let ref = ir.types.GetRefTy(local)
        let fn = ir.Declare(ir.types.GetFuncTy([ir.types.GetBoolTy()], ir.types.GetUnitTy()), "regions")
        let group = fn.Group()
        let entry = group.Block()
        let opened = group.Block()
        let late = group.Block()
        let closing = group.Block()
        let closed = group.Block()
        let merge = group.Block()
        fn.body.AppendExpr(entry.id, ExprKind.START_REGION, [])
        entry.Jump(opened)
        // The marker sits in a predecessor block.
        let first = opened.Allocate(ref, local)
        opened.Branch(fn.Param(0), late, closing)
        let open = late.Allocate(ref, local)
        late.Jump(merge)
        fn.body.AppendExpr(closing.id, ExprKind.END_REGION, [])
        closing.Jump(closed)
        let after = closed.Allocate(ref, local)
        closed.Jump(merge)
        // Paths that disagree leave the merge outside the frame region.
        let joined = merge.Allocate(ref, local)
        merge.Exit()
        ir.Finish()
        fn.Verify()

        let facts = ArenaEscapeAnalysis.AnalyzeFunction(fn.body)
        for (v in [first, open]) {
            @Expect(facts.EscapeState(v.id), ArenaEscapeState.NoEscape)
            @Expect(!facts.RegionEscape(v.id))
        }
        for (v in [after, joined]) {
            @Expect(facts.EscapeState(v.id), ArenaEscapeState.ArgEscape)
            @Expect(facts.RegionEscape(v.id))
        }
    }

    @TestCase
    func ParallelPackageAnalysisMatchesSequential(): Unit {
        let ir = OptIR("escape")
        let ty = ir.types.GetInt64Ty()
        let ref = ir.types.GetRefTy(ty)
        let unit = ir.types.GetUnitTy()
        let sink = ir.Global(ir.types.GetRefTy(ref), "sink")
        let signature = ir.types.GetFuncTy([ref, ref], ref)
        // Enough independent leaves to take the parallel path at level 0.
        let leaves = Array<OptFn>(12, { i => ir.Declare(signature, "leaf" + i.toString()) })
        for (i in 0..leaves.size) {
            let fn = leaves[i]
            let block = fn.Group().Block()
            if (i % 3 == 0) {
                block.Store(fn.Param(0), sink)
            } else if (i % 3 == 1) {
                block.Load(ty, fn.Param(1))
            }
            block.Exit(value: Some(fn.Param(if (i % 3 == 2) { 1 } else { 0 })))
        }
        let a = ir.Declare(signature, "cycleA")
        let b = ir.Declare(signature, "cycleB")
        let blockA = a.Group().Block()
        blockA.Exit(value: Some(blockA.Apply(ref, b, args: [a.Param(1), a.Param(0)])))
        let blockB = b.Group().Block()
        blockB.Store(b.Param(1), sink)
        blockB.Exit(value: Some(blockB.Apply(ref, a, args: [b.Param(0), b.Param(1)])))

        let callers = ArrayList<OptFn>()
        let locals = ArrayList<(OptFn, IrVal)>()
        for (i in 0..leaves.size) {
            let caller = ir.Declare(ir.types.GetFuncTy([], unit), "caller" + i.toString())
            let entry = caller.Group().Block()
            let first = entry.Allocate(ref, ty)
            let second = entry.Allocate(ref, ty)
            let target = if (i % 4 == 3) { a } else { leaves[(i + 1) % leaves.size] }
            let result = entry.Apply(ref, target, args: [first, second])
            if (i % 2 == 0) { entry.Store(result, sink) }
            entry.Exit()
            callers.add(caller)
            for (v in [first, second, result]) { locals.add((caller, v)) }
        }
        let pkg = ir.Finish()

        let sequential = ArenaEscapeAnalysis.AnalyzePackage(pkg)
        let parallel = ArenaEscapeAnalysis.AnalyzePackage(pkg, jobs: 8)
        let all = ArrayList<OptFn>(leaves)
        all.add(a)
        all.add(b)
        all.add(all: callers)
        for (fn in all) {
            let left = sequential.FunctionFacts(fn.id).getOrThrow().summary
            let right = parallel.FunctionFacts(fn.id).getOrThrow().summary
            @Expect(left.widened == right.widened)
            @Expect(left.ParameterCount(), right.ParameterCount())
            for (p in 0..left.ParameterCount()) {
                @Expect(left.EscapesToHeap(p) == right.EscapesToHeap(p))
                @Expect(left.FlowsToReturn(p) == right.FlowsToReturn(p))
                @Expect(left.FlowsToCallerRegion(p) == right.FlowsToCallerRegion(p))
                @Expect(left.IsNonCapturing(p) == right.IsNonCapturing(p))
            }
        }
        var escaping = 0
        for ((fn, v) in locals) {
            let state = sequential.EscapeState(fn.id, v.id)
            @Expect(parallel.EscapeState(fn.id, v.id), state)
            if (state == ArenaEscapeState.GlobalEscape) { escaping++ }
        }
        // The fixture must exercise both outcomes to be a meaningful comparison.
        @Expect(escaping > 0 && escaping < locals.size)
    }

    @TestCase
    func NestedStructLoadAndFieldProjectionsPreserveInnerObjectCapture(): Unit {
        let ir = OptIR("escape")
        let int = ir.types.GetInt64Ty()
        let bool = ir.types.GetBoolTy()

        let defD = ir.Nominal(CustomDefKind.TYPE_CLASS, "escape", "D")
        let tyD = ir.types.GetClassTy(defD, [])
        ir.SetNominalType(defD, tyD)
        ir.Field(defD, "v", int)
        let refD = ir.types.GetRefTy(tyD)

        let defC = ir.Nominal(CustomDefKind.TYPE_CLASS, "escape", "C")
        let tyC = ir.types.GetClassTy(defC, [])
        ir.SetNominalType(defC, tyC)
        ir.Field(defC, "x", refD)
        let refC = ir.types.GetRefTy(tyC)

        let defS = ir.Nominal(CustomDefKind.TYPE_STRUCT, "escape", "S")
        let tyS = ir.types.GetStructTy(defS, [])
        ir.SetNominalType(defS, tyS)
        ir.Field(defS, "f", refC)
        ir.Field(defS, "pad", int)
        let refS = ir.types.GetRefTy(tyS)

        let defT = ir.Nominal(CustomDefKind.TYPE_STRUCT, "escape", "T")
        let tyT = ir.types.GetStructTy(defT, [])
        ir.SetNominalType(defT, tyT)
        ir.Field(defT, "s", tyS)
        ir.Field(defT, "pad", int)
        let refT = ir.types.GetRefTy(tyT)

        let fn = ir.Declare(ir.types.GetFuncTy([refD, bool], refC), "leakNested")
        let entry = fn.Group().Block()
        let m = entry.Allocate(refD, tyD)
        let o = entry.Allocate(refC, tyC)
        entry.emit.CreateStoreElementRef(m, o, [0], entry.id)
        let ss = entry.Allocate(refS, tyS)
        entry.emit.CreateStoreElementRef(o, ss, [0], entry.id)
        let vs = entry.Load(tyS, ss)
        let ts = entry.Allocate(refT, tyT)
        entry.emit.CreateStoreElementRef(vs, ts, [0], entry.id)
        let v = entry.Load(tyT, ts)
        let w = entry.emit.CreateField(tyS, v, [0], entry.id)
        let r = entry.emit.CreateField(refC, w, [0], entry.id)
        entry.emit.CreateStoreElementRef(fn.Param(0), r, [0], entry.id)
        entry.Exit(value: Some(o))

        // Single-struct load + field projection stored to a global must also mark o GlobalEscape.
        let sink = ir.Global(ir.types.GetRefTy(refC), "sink")
        let publish = ir.Declare(ir.types.GetFuncTy([], ir.types.GetUnitTy()), "publishViaStruct")
        let pb = publish.Group().Block()
        let om = pb.Allocate(refD, tyD)
        let oo = pb.Allocate(refC, tyC)
        pb.emit.CreateStoreElementRef(om, oo, [0], pb.id)
        let ps = pb.Allocate(refS, tyS)
        pb.emit.CreateStoreElementRef(oo, ps, [0], pb.id)
        let pvs = pb.Load(tyS, ps)
        let pr = pb.emit.CreateField(refC, pvs, [0], pb.id)
        pb.Store(pr, sink)
        pb.Exit()

        ir.Finish()
        fn.Verify()
        publish.Verify()

        let facts = ArenaEscapeAnalysis.AnalyzeFunction(fn.body)
        @Expect(facts.summary.FlowsToReturn(0))
        @Expect(!facts.summary.IsNonCapturing(0))

        let pubFacts = ArenaEscapeAnalysis.AnalyzeFunction(publish.body)
        @Expect(pubFacts.EscapeState(oo.id), ArenaEscapeState.GlobalEscape)
    }
}
