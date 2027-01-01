package cjcj::chir.tests

import cjcj::chir.*
import cjcj::chir.opt.{ArenaDevirtualization, ArenaInterval, ArenaRangeAnalysis, ArenaRangePropagation,
    ArenaSetMemRegion, OptPackageFixture}
import cjcj::basic.{DiagCategory, DiagnosticEngine, DiagKindRefactor}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class RangeAndRegionAnalysisTest {
    @TestCase
    func joinDropsARelationMissingFromOnePredecessor(): Unit {
        CheckOneSidedRelation(true)
        CheckOneSidedRelation(false)
    }

    private func CheckOneSidedRelation(guardOnTrue: Bool): Unit {
        let f = OptPackageFixture()
        let word = f.Ty(TypeKind.TYPE_UINT64)
        let fn = f.Fn("one_sided_relation", params: [word, word, f.bool])
        let body = fn.body
        let less = fn.Value(f.bool)
        body.AppendExpr(fn.entry, ExprKind.LT, [fn.params[0], fn.params[1]], result: less, payload: [0u64])
        let guard = fn.Block()
        let unconstrained = fn.Block()
        let constrained = fn.Block()
        let join = fn.Block()
        let done = fn.Block()
        let (onTrue, onFalse) = if (guardOnTrue) { (guard, unconstrained) } else { (unconstrained, guard) }
        body.AppendExpr(fn.entry, ExprKind.BRANCH,
            [fn.params[2], fn.Target(onTrue), fn.Target(onFalse)], payload: [0u64])
        body.AppendExpr(guard, ExprKind.BRANCH, [less, fn.Target(constrained), fn.Target(done)], payload: [0u64])
        let trueEdge = fn.Jump(constrained, join)
        let bypass = fn.Jump(unconstrained, join)
        let observe = fn.Exit(join)
        fn.Exit(done)
        fn.Verify()

        let analysis = ArenaRangeAnalysis(body)
        let seen = [false, false, false]
        analysis.Visit({ expr =>
            if (expr == trueEdge) {
                seen[0] = true
                @Expect(analysis.Range(less).lo, 1u64)
                @Expect(analysis.Range(less).hi, 1u64)
            }
            if (expr == bypass || expr == observe) {
                seen[if (expr == bypass) { 1 } else { 2 }] = true
                @Expect(analysis.Range(less).lo, 0u64)
                @Expect(analysis.Range(less).hi, 1u64)
            }
        })
        @Expect(seen, [true, true, true])
    }

    private func JoinedBounds(constrainedLoop: Bool): ArenaInterval {
        let f = OptPackageFixture()
        let word = f.Ty(TypeKind.TYPE_UINT64)
        let fn = f.Fn("range_join", params: [word, f.bool])
        let body = fn.body
        let x = fn.params[0]
        let upper = fn.Value(f.bool)
        let limit = body.CreateValue(ARENA_LITERAL, word,
            meta: ArenaScalarConstant(f.types, word, LiteralKind.INT, 10))
        body.AppendExpr(fn.entry, ExprKind.LT, [x, limit], result: upper, payload: [0u64])
        let low = fn.Block()
        let done = fn.Block()
        let join = fn.Block()
        let split = fn.Block()
        let repeated = fn.Block()
        body.AppendExpr(fn.entry, ExprKind.BRANCH, [upper, fn.Target(low), fn.Target(done)], payload: [0u64])
        let lower = fn.Value(f.bool)
        let minimum = body.CreateValue(ARENA_LITERAL, word,
            meta: ArenaScalarConstant(f.types, word, LiteralKind.INT, 4))
        body.AppendExpr(low, ExprKind.GE, [x, minimum], result: lower, payload: [0u64])
        body.AppendExpr(low, ExprKind.BRANCH, [lower, fn.Target(split), fn.Target(done)], payload: [0u64])
        body.AppendExpr(split, ExprKind.BRANCH, [fn.params[1], fn.Target(join), fn.Target(repeated)], payload: [0u64])
        fn.Jump(repeated, join)
        let observe = if (constrainedLoop) {
            body.AppendExpr(join, ExprKind.BRANCH, [fn.params[1], fn.Target(repeated), fn.Target(done)], payload: [0u64])
        } else {
            fn.Exit(join)
        }
        fn.Exit(done)
        fn.Verify()
        let flow = ArenaRangeAnalysis(body)
        let actual = [ArenaInterval(0, UInt64.Max)]
        flow.Visit({ e => if (e == observe) { actual[0] = flow.Range(x) } })
        return actual[0]
    }

    @TestCase
    func joinPreservesNumericBoundsAcrossIndependentPredecessors(): Unit {
        let actual = JoinedBounds(false)
        @Expect(actual.lo, 4u64)
        @Expect(actual.hi, 9u64)
    }

    @TestCase
    func joinConvergesWithIdenticalNumericBounds(): Unit {
        let actual = JoinedBounds(true)
        @Expect(actual.lo, 4u64)
        @Expect(actual.hi, 9u64)
    }

    private func VArrayBoundsErrors(index: Int64): Int64 {
        let f = OptPackageFixture()
        let array = f.types.GetVArrayTy(f.int, 4u64)
        let fn = f.Fn("probe", params: [array])
        let normal = fn.Block()
        let exceptional = fn.Block()
        let pool = ArenaLocalInternPool(f.types)
        let builder = ArenaBodyBuilder(fn.body, f.types, pool)
        let indexValue = builder.CreateIntConstant(f.int, index, fn.entry)
        let probe = builder.CreateTryIntrinsic(f.int, IntrinsicKind.VARRAY_GET,
            [IrVal(fn.params[0], array), indexValue], [], normal, exceptional, fn.entry)
        let loc = DebugLocation("varray_bounds.cj", 1u32, Position(1u32, 1u32), Position(1u32, 2u32))
        fn.body.SetExprLocation(builder.DefExpr(probe), builder.Encode(loc))
        fn.Exit(normal)
        fn.Exit(exceptional)
        fn.body.PatchProvisionalIds(pool.CommitTo(f.types))
        ChirArenaVerifier.Verify(fn.body)

        let diag = DiagnosticEngine()
        diag.SetIsEmitter(false)
        @Assert(f.pkg.HasBody(fn.id))
        ArenaRangePropagation.RunOnPackage(f.pkg, 1, diag: Some(diag))
        var errors = 0
        for (diagnostic in diag.GetCategoryDiagnostic(DiagCategory.CHIR)) {
            if (diagnostic.rKind == DiagKindRefactor.chir_idx_out_of_bounds) { errors++ }
        }
        return errors
    }

    @TestCase
    func throwingVArrayReadStillReportsUnreachableIndex(): Unit {
        @Expect(VArrayBoundsErrors(4), 1)
    }

    @TestCase
    func throwingVArrayReadAcceptsHighestValidIndex(): Unit {
        @Expect(VArrayBoundsErrors(3), 0)
    }

    @TestCase
    func invokeStaticSpecializationSeparatesReceivers(): Unit {
        let f = OptPackageFixture()
        let parent = f.Nominal("Dispatch", interfaceDef: true)
        let first = f.Nominal("First", parents: [parent])
        let second = f.Nominal("Second", parents: [parent])
        let attr = 1u64 << AttributeIndex(Attribute.STATIC)
        let slot = f.Decl("run", [], f.int, owner: f.types.ReadType(parent).defId, attrs: attr)
        let a = f.Decl("run", [], f.int, owner: f.types.ReadType(first).defId, attrs: attr)
        let b = f.Decl("run", [], f.int, owner: f.types.ReadType(second).defId, attrs: attr)
        f.Table(first, parent, slot, a, attrs: attr)
        f.Table(second, parent, slot, b, attrs: attr)
        let caller = f.Fn("dispatch")
        let results = Array<ValId>(2, { _ => caller.Value(f.int) })
        for ((i, receiver) in [(0, first), (1, second)]) {
            let rtti = caller.Value(f.int)
            caller.body.AppendExpr(caller.entry, ExprKind.GET_RTTI_STATIC, [], result: rtti, payload: [UInt64(receiver)])
            caller.Invoke(slot, rtti, parent, results[i], staticCall: true)
        }
        caller.Exit(caller.entry)
        @Assert(ArenaDevirtualization.RunOnPackage(f.pkg), 2)
        for ((i, target) in [(0, a), (1, b)]) {
            let call = caller.body.ReadValue(results[i]).defExpr
            @Expect(ArenaKind(caller.body, call), ExprKind.APPLY)
            @Expect(caller.body.ReadValue(caller.body.Operand(call, 0)).meta, target)
        }
        caller.Verify()
    }

    private func lambdaOpensRegion(exclave: Bool): Bool {
        let f = OptPackageFixture()
        let host = f.Fn("host")
        let hostType = f.types.ReadFunction(host.id).signature
        let ty = f.types.WithModal(f.Nominal("LocalClass"), 2)
        let alloc = f.Decl("new_local", [], ty)
        let arena = host.body
        let pool = ArenaLocalInternPool(f.types)
        let builder = ArenaBodyBuilder(arena, f.types, pool)
        let nested = builder.CreateBlockGroup()
        let lambda = builder.CreateLambda(hostType, hostType, nested, host.entry, isLocalFunc: true)
        if (exclave) { arena.SetExprAttributes(builder.DefExpr(lambda), ArenaAttr(Attribute.EXCLAVE), 0) }
        host.Exit(host.entry)
        let nestedEntry = builder.CreateBlock(nested)
        arena.SetGroupEntry(nested, nestedEntry)
        host.Apply(nestedEntry, alloc, result: host.Value(ty))
        host.Exit(nestedEntry)
        arena.PatchProvisionalIds(pool.CommitTo(f.types))
        ArenaSetMemRegion().RunOnPackage(f.pkg)
        var expr = arena.ReadBlock(nestedEntry).firstExpr
        while (expr != ARENA_INVALID_ID) {
            if (ArenaKind(arena, expr) == ExprKind.START_REGION) { return true }
            expr = arena.ReadLink(expr).next
        }
        return false
    }

    @TestCase
    func exclaveLambdaUsesTheCallersRegion(): Unit {
        @Expect(lambdaOpensRegion(true), false)
    }

    @TestCase
    func ordinaryLambdaOwnsItsRegion(): Unit {
        @Expect(lambdaOpensRegion(false), true)
    }

    @TestCase
    func ordinaryLambdaReturningLocalEnumInsideExclaveOwnsRegion(): Unit {
        let f = OptPackageFixture()
        var def = DefSlot()
        def.kind = UInt8(CustomDefKindIndex(CustomDefKind.TYPE_ENUM))
        def.name = f.types.InternString("Payload")
        def.sourceName = def.name
        def.packageName = f.types.InternString(f.pkg.name)
        def.isExhaustive = true
        let id = f.types.ReserveDefinition(def)
        let enumTy = f.types.WithModal(f.types.GetEnumTy(id, []), 2)
        def.typeId = enumTy
        var ctor = ArenaEnumConstructorSlot()
        ctor.name = f.types.InternString("Item")
        ctor.payloadTypes = f.types.StoreDeclarationIds([f.int])
        ctor.signature = f.types.GetFuncTy([f.int], enumTy)
        def.constructors = f.types.StoreDeclarationIds([f.types.AddEnumConstructor(ctor)])
        f.types.SetDefinition(id, def)
        f.pkg.definitions.add(id)

        let host = f.Fn("host")
        let arena = host.body
        let lambdaTy = f.types.GetFuncTy([enumTy], enumTy)
        let pool = ArenaLocalInternPool(f.types)
        let builder = ArenaBodyBuilder(arena, f.types, pool)
        let exclave = builder.CreateBlockGroup()
        builder.CreateExclave(exclave, host.entry)
        let exclaveEntry = builder.CreateBlock(exclave)
        arena.SetGroupEntry(exclave, exclaveEntry)
        let lambda = builder.CreateBlockGroup()
        builder.CreateLambda(lambdaTy, lambdaTy, lambda, exclaveEntry, isLocalFunc: true)
        host.Exit(exclaveEntry)

        let entry = builder.CreateBlock(lambda)
        arena.SetGroupEntry(lambda, entry)
        let arg = builder.CreateParameter(enumTy, DebugLocation(), lambda)
        let slot = builder.CreateAllocate(pool.GetRefTy(enumTy), enumTy, entry)
        arena.SetGroupParameters(lambda, [arg.id], returnValue: slot.id)
        builder.CreateStore(arg, slot, entry)
        host.Exit(entry)
        arena.PatchProvisionalIds(pool.CommitTo(f.types))
        ArenaSetMemRegion().RunOnPackage(f.pkg)
        let block = arena.ReadBlock(entry)
        @Expect(ArenaKind(arena, block.firstExpr), ExprKind.START_REGION)
        @Expect(ArenaKind(arena, arena.ReadLink(block.lastExpr).prev), ExprKind.END_REGION)
    }
}
