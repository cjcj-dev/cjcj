package cjcj::chir.tests

import cjcj::chir.*
import cjcj::chir.opt.{ArenaDevirtualization, ArenaInterval, ArenaRangeAnalysis, ArenaRangePropagation,
    ArenaSetMemRegion, OptPackageFixture}
import std.collection.*
import cjcj::basic.{DiagCategory, DiagnosticEngine, DiagKindRefactor}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class BackportCHIR1129Test {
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
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("varray_bounds")
        let element = context.GetInt64Ty()
        let array = context.GetVArrayTy(element, 4u64)
        let fn = builder.CreateFunction(context.GetFuncTy(ArrayList<Type>([array]), context.GetUnitTy()), "probe")
        let arg = builder.CreateParameter(array, DebugLocation(), fn)
        let body = FixtureGroup(builder, fn)
        let entry = body.Block()
        body.SetEntryBlock(entry)
        let normal = body.Block()
        let exceptional = body.Block()
        let indexValue = entry.Constant(element, IntLiteral(index))
        let call = FixtureIntrinsic(kind: IntrinsicKind.VARRAY_GET,
            args: ArrayList<FixtureOperand>([arg, indexValue]))
        let probe = entry.TryIntrinsic(element, call, normal, exceptional)
        probe.SetDebugLocation(DebugLocation("varray_bounds.cj", 1u32, Position(1u32, 1u32), Position(1u32, 2u32)))
        normal.Exit()
        exceptional.Exit()

        let diag = DiagnosticEngine()
        diag.SetIsEmitter(false)
        let arena = FixturePackage(pkg, metadata: false)
        @Assert(arena.FindFunctionId(fn).isSome())
        ArenaRangePropagation.RunOnPackage(arena, 1, diag: Some(diag))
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
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("exclave_fixture")
        let hostType = context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy())
        let host = builder.CreateFunction(hostType, "host")
        let group = FixtureGroup(builder, host)
        let block = group.Block()
        group.SetEntryBlock(block)
        let cls = builder.CreateClassDef("exclave_fixture", "Value")
        let ty = context.GetClassTy(cls, ArrayList<Type>(), modal: ModalInfo(CHIRMode.MUST))
        cls.SetType(ty)
        let allocTy = context.GetFuncTy(ArrayList<Type>(), ty)
        let alloc = builder.CreateFunction(allocTy, "new_local")
        let nested = FixtureGroup(builder, host)
        let lambda = block.Lambda(nested, hostType, hostType, isLocalFunc: true)
        if (exclave) { lambda.Edit({ body, id => body.SetExprAttributes(id, ArenaAttr(Attribute.EXCLAVE), 0) }) }
        block.Exit()
        let nestedBlock = nested.Block()
        nested.SetEntryBlock(nestedBlock)
        nestedBlock.Apply(ty, alloc)
        nestedBlock.Exit()

        let (arena, nestedEntry) = LowerRegions(pkg, host, nestedBlock)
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
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("nested_enum_fixture")
        let hostType = context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy())
        let host = builder.CreateFunction(hostType, "host")
        let hostBody = FixtureGroup(builder, host)
        let hostEntry = hostBody.Block()
        hostBody.SetEntryBlock(hostEntry)
        let exclaveBody = FixtureGroup(builder, host)
        hostEntry.Term({ e, at => e.b.CreateExclave(exclaveBody.id, at) })
        let exclaveEntry = exclaveBody.Block()
        exclaveBody.SetEntryBlock(exclaveEntry)

        let enumDef = builder.CreateEnumDef("nested_enum_fixture", "Payload")
        let enumTy = context.GetEnumTy(enumDef, ArrayList<Type>(), modal: ModalInfo(CHIRMode.MUST))
        enumDef.SetType(enumTy)
        pkg.AddEnum(enumDef)
        let payload = ArrayList<Type>([context.GetInt64Ty()])
        enumDef.AddCtor(EnumCtorInfo("Value", payload, funcType: Some(context.GetFuncTy(payload, enumTy))))
        let lambdaTy = context.GetFuncTy(ArrayList<Type>([enumTy]), enumTy)
        let lambdaBody = FixtureGroup(builder, host)
        exclaveEntry.Lambda(lambdaBody, lambdaTy, lambdaTy, isLocalFunc: true)
        exclaveEntry.Exit()

        let lambdaEntry = lambdaBody.Block()
        lambdaBody.SetEntryBlock(lambdaEntry)
        let arg = lambdaBody.ParameterOf(enumTy, DebugLocation())
        let result = lambdaEntry.Allocate(context.GetRefTy(enumTy), enumTy)
        let slot = result
        slot.ReturnSlot()
        lambdaEntry.Store(arg, slot)
        lambdaEntry.Exit()

        let (arena, entry) = LowerRegions(pkg, host, lambdaEntry)
        let block = arena.ReadBlock(entry)
        @Expect(ArenaKind(arena, block.firstExpr), ExprKind.START_REGION)
        @Expect(ArenaKind(arena, arena.ReadLink(block.lastExpr).prev), ExprKind.END_REGION)
    }

    private func LowerRegions(pkg: Package, host: Function, nested: FixtureBlock): (ChirFuncArena, BlockId) {
        let arena = FixturePackage(pkg, metadata: false)
        let id = arena.FindFunctionId(host).getOrThrow()
        ArenaSetMemRegion().RunOnPackage(arena)
        return (arena.GetBody(id).getOrThrow(), nested.id)
    }
}
