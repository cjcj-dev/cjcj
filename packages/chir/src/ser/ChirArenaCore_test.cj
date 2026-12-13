package cjcj::chir.ser

import cjcj::chir.*
import std.collection.*
import std.env.{getVariable, setVariable, removeVariable}
import std.unittest.*
import std.unittest.testmacro.*

private class CoreBody {
    let arena: ChirFuncArena
    let group: GroupId
    let entry: BlockId

    init(types: ChirTypeArena) {
        arena = ChirFuncArena(types)
        group = arena.CreateGroup()
        entry = arena.CreateBlock(group)
        arena.SetRootGroup(group)
        arena.SetGroupEntry(group, entry)
    }
}

private class CoreCloneLandingPadFixture {
    let src: CoreBody
    let caller: CoreBody
    let ty: ChirTypeId
    let constId: ConstId
    let host: ValId
    let capture: ValId
    let actual: ValId
    let seed: ValId
    let landing: BlockId

    init() {
        let ctx = CHIRContext()
        let types = ChirTypeArena()
        ty = types.ImportType(ctx.GetInt64Ty())
        var row = ConstSlot()
        row.typeId = ty
        row.kind = UInt8(LiteralKindIndex(LiteralKind.INT))
        row.bits = 19
        constId = types.InternConstant(row)
        src = CoreBody(types)
        let source = src.arena
        host = source.CreateValue(ARENA_PARAMETER, ty, meta: 0)
        source.SetGroupParameters(src.group, [host])
        let literal = source.CreateValue(ARENA_LITERAL, ty, meta: constId)
        source.AppendExpr(src.entry, ExprKind.CONSTANT, [literal])
        source.AppendExpr(src.entry, ExprKind.CONSTANT, [literal])
        capture = source.CreateValue(ARENA_LOCAL, ty)
        let child = source.CreateGroup()
        let childEntry = source.CreateBlock(child)
        source.SetGroupEntry(child, childEntry)
        source.AppendExpr(childEntry, ExprKind.EXIT, [capture])
        let absent = UInt64(ARENA_INVALID_ID)
        let lambda = source.AppendExpr(src.entry, ExprKind.LAMBDA, [],
            payload: [absent, absent, absent, 0u64, ArenaSpan().Pack(), UInt64(host), absent])
        source.SetOwnedGroups(lambda, [child])
        source.AppendExpr(src.entry, ExprKind.EXIT, [])
        ChirArenaVerifier.Verify(source)

        caller = CoreBody(types)
        let dst = caller.arena
        actual = dst.CreateValue(ARENA_LOCAL, ty)
        seed = dst.CreateValue(ARENA_LITERAL, ty, meta: constId)
        dst.AppendExpr(caller.entry, ExprKind.CONSTANT, [seed], result: actual)
        let ok = dst.CreateBlock(caller.group)
        landing = dst.CreateBlock(caller.group)
        dst.SetCatchTypes(landing, [ty])
        let callee = dst.CreateValue(ARENA_FUNCTION, ty, meta: types.AddFunction(FuncSlot()))
        dst.AppendExpr(caller.entry, ExprKind.TRY_APPLY, [callee, dst.ReadBlock(ok).value, dst.ReadBlock(landing).value],
            payload: [ArenaSpan().Pack(), absent, 0u64])
        dst.AppendExpr(ok, ExprKind.EXIT, [])
    }
}

private class CoreImportFixture {
    let ctx = CHIRContext()
    let builder: CHIRBuilder
    let pkg: Package
    let global: GlobalVar
    let modal: Function
    let heap: Function

    init() {
        builder = CHIRBuilder(ctx)
        pkg = builder.CreatePackage("arena.core")
        let intTy = ctx.GetInt64Ty()
        let unit = ctx.GetUnitTy()
        global = builder.CreateGlobalVar(ctx.GetRefTy(intTy), "cell", packageName: pkg.GetName())
        let empty = ArrayList<Type>()
        let modalSig = ctx.GetFuncTy(empty, unit, modal: ModalInfo(CHIRMode.MUST))
        let heapSig = ctx.GetFuncTy(empty, unit)
        modal = builder.CreateFunction(modalSig, "modal", rawMangledName: "shared", packageName: pkg.GetName())
        heap = builder.CreateFunction(heapSig, "heap", rawMangledName: "shared", packageName: pkg.GetName())
        pkg.SetPackageInitFunc(modal)
        pkg.SetPackageLiteralInitFunc(heap)
        for (fn in [modal, heap]) {
            let block = MakeBody(fn)
            block.AppendTerminator(builder.CreateExit(None, block))
        }
        for (i in 0..16) {
            let fn = builder.CreateFunction(heapSig, "caller${i}", packageName: pkg.GetName())
            let block = MakeBody(fn)
            let loc = DebugLocation("caller${i}.cj", UInt32(i), Position(7, 3), Position(7, 12))
            let constant = builder.CreateConstant(intTy, IntLiteral(i + 100), block)
            constant.SetDebugLocation(loc)
            block.AppendExpression(constant)
            block.AppendExpression(builder.CreateStore(constant.GetResult().getOrThrow(), global, block))
            block.AppendExpression(builder.CreateApply(unit, modal, FuncCallContext(), block))
            block.AppendExpression(builder.CreateApply(unit, heap, FuncCallContext(), block))
            block.AppendExpression(builder.CreateApply(unit, modal, FuncCallContext(), block))
            block.AppendTerminator(builder.CreateExit(None, block))
        }
        builder.MergeAllocatedInstance()
    }

    func MakeBody(fn: Function): Block {
        let group = builder.CreateBlockGroup(fn)
        fn.InitBody(group)
        let block = builder.CreateBlock(group)
        group.SetEntryBlock(block)
        return block
    }
}

private func CoreWireBytes(pkg: ChirArenaPackage): Array<UInt8> {
    let data = ChirArenaSerializer.Serialize(pkg.ToWirePackage())
    try {
        return Array<UInt8>(data.size, { i => unsafe { data.GetBufferPointer().read(i) } })
    } finally {
        data.close()
    }
}

@Test
class ChirArenaCoreTest {
    private func ExpectUses(pkg: ChirArenaPackage, users: ArrayList<Expression>, uses: ArrayList<(FuncId, ExprId)>): Unit {
        @Assert(uses.size, users.size)
        for (i in 0..users.size) {
            let user = users[i]
            let owner = user.GetTopLevelFunc().getOrThrow()
            let expressions = owner.GetEntryBlock().getOrThrow().GetExpressionsRef()
            let (fn, expr) = uses[i]
            @Expect(fn, pkg.FindFunctionId(owner).getOrThrow())
            @Expect(expressions[Int64(expr)].nodeId, user.nodeId)
        }
    }

    @TestCase
    func parallelImportMatchesSerialDeterministicallyAndDetachesLegacy(): Unit {
        let fixture = CoreImportFixture()
        let pkg = fixture.pkg
        let serial = ChirArenaPackage.BuildFromLegacyPackageParallel(pkg, 1)
        let full = ChirArenaPackage.BuildFromLegacyPackageParallel(pkg, 16)
        let legacy = pkg.GetGlobalFuncsWithBody()
        let groups = Array<BlockGroup>(legacy.size, { i => legacy[i].GetBody().getOrThrow() })
        let modal = serial.FindFunctionId(fixture.modal).getOrThrow()
        let heap = serial.FindFunctionId(fixture.heap).getOrThrow()
        let global = serial.globals[0]
        @Assert(modal != heap)
        @Expect(serial.initFunc, modal)
        @Expect(serial.literalInit, heap)
        @Expect(serial.typeArena.ReadFunction(modal).linkageName, serial.typeArena.ReadFunction(heap).linkageName)
        @Expect(serial.typeArena.ReadFunction(modal).signature != serial.typeArena.ReadFunction(heap).signature)
        serial.RebuildGlobalUses()
        ExpectUses(serial, fixture.modal.GetUsers(), serial.funcUses.get(modal) ?? ArrayList<(FuncId, ExprId)>())
        ExpectUses(serial, fixture.heap.GetUsers(), serial.funcUses.get(heap) ?? ArrayList<(FuncId, ExprId)>())
        ExpectUses(serial, fixture.global.GetUsers(), serial.globalUses.get(global) ?? ArrayList<(FuncId, ExprId)>())
        let before = fixture.ctx.GetAllocatedExpressions().size
        let parallel = ChirArenaPackage.BuildFromLegacyPackageParallel(pkg, 8, detachLegacy: true,
            context: Some(fixture.ctx))
        parallel.RebuildGlobalUses(jobs: 8)
        @Assert(before > 0)
        @Expect(fixture.ctx.GetAllocatedExpressions().isEmpty())
        @Expect(parallel.typeArena.TypeCount(), serial.typeArena.TypeCount())
        @Expect(parallel.typeArena.FunctionCount(), serial.typeArena.FunctionCount())
        @Expect(parallel.initFunc, modal)
        @Expect(parallel.literalInit, heap)
        @Expect(parallel.globals.toArray() == serial.globals.toArray())
        @Expect(parallel.funcUses.get(modal).getOrThrow().size, 32)
        @Expect(parallel.funcUses.get(heap).getOrThrow().size, 16)
        for ((actual, expected) in [(parallel.funcUses[modal], serial.funcUses[modal]),
            (parallel.funcUses[heap], serial.funcUses[heap]), (parallel.globalUses[global], serial.globalUses[global])]) {
            @Assert(actual.size, expected.size)
            for (i in 0..actual.size) {
                @Expect(actual[i][0], expected[i][0])
                @Expect(actual[i][1], expected[i][1])
            }
        }
        @Expect(parallel.globalUses.get(global).getOrThrow().size, 16)
        for (fn in legacy) {
            let id = serial.FindFunctionId(fn).getOrThrow()
            @Expect(parallel.FindFunctionId(fn), Some(id))
            @Expect(full.FindFunctionId(fn), Some(id))
            let body = parallel.GetBody(id).getOrThrow()
            let expected = serial.GetBody(id).getOrThrow()
            @Expect(body.FunctionId(), id)
            @Expect(body.ExprCount(), expected.ExprCount())
            @Expect(body.ValueCount(), expected.ValueCount())
            for (i in 0..body.ValueCount()) {
                let value = body.ValueIdAt(i)
                let row = body.ReadValue(value)
                let prev = expected.ReadValue(value)
                @Expect(row.typeId, prev.typeId)
                @Expect(row.meta, prev.meta)
                let (name, sourceName) = body.ValueNames(value)
                let (prevName, prevSourceName) = expected.ValueNames(value)
                @Expect(name, prevName)
                @Expect(sourceName, prevSourceName)
                @Expect(row.userLen, prev.userLen)
                for (j in 0..row.userLen) { @Expect(body.User(value, j), expected.User(value, j)) }
            }
            ChirArenaVerifier.Verify(body)
            @Expect(fn.GetBody().isNone())
        }
        for (group in groups) { @Expect(group.GetBlocksRef().isEmpty()) }
        @Expect(fixture.modal.GetUsersCount(), 0)
        @Expect(fixture.heap.GetUsersCount(), 0)
        @Expect(fixture.global.GetUsersCount(), 0)
        let wire = CoreWireBytes(serial)
        @Expect(CoreWireBytes(full) == wire)
        @Expect(CoreWireBytes(parallel) == wire)
        let last = parallel.FindFunctionId(legacy[legacy.size - 1]).getOrThrow()
        parallel.DetachBody(last)
        parallel.RebuildGlobalUses()
        @Expect(!parallel.HasBody(last))
        @Expect(parallel.funcUses.get(modal).getOrThrow().size, 30)
    }

    @TestCase
    func rebuildGlobalUsesCapturesSpawnExecuteClosureAndAnnotations(): Unit {
        let fixture = CoreImportFixture()
        let b = fixture.builder
        let ctx = fixture.ctx
        let unit = ctx.GetUnitTy()
        let sig = ctx.GetFuncTy(ArrayList<Type>(), unit)
        let owner = b.CreateFunction(sig, "spawn_owner")
        let entry = fixture.MakeBody(owner)
        let group = owner.GetBody().getOrThrow()
        let success = b.CreateBlock(group)
        let error = b.CreateBlock(group)
        let spawned = b.CreateFunction(sig, "execute_spawn")
        let tried = b.CreateFunction(sig, "execute_try_spawn")
        let wrapped = b.CreateFunction(sig, "annotation_method")
        for (fn in [spawned, tried, wrapped]) {
            let block = fixture.MakeBody(fn)
            block.AppendTerminator(b.CreateExit(None, block))
        }
        let factory = b.CreateGlobalVar(ctx.GetRefTy(ctx.GetInt64Ty()), "annotation_global")
        let object = b.CreateConstant(ctx.GetInt64Ty(), IntLiteral(7), entry)
        entry.AppendExpression(object)
        let spawnExpr = b.CreateSpawn(unit, object.GetResult().getOrThrow(), entry)
        spawnExpr.SetExecuteClosure(spawned)
        spawnExpr.Set<WrappedRawMethod, Option<Function>>(Some(wrapped))
        spawnExpr.Set<AnnoFactoryInfo, ArrayList<GlobalVar>>(ArrayList<GlobalVar>([factory]))
        entry.AppendExpression(spawnExpr)
        let tryExpr = b.CreateTrySpawn(unit, object.GetResult().getOrThrow(), success, error, entry)
        tryExpr.SetExecuteClosure(tried)
        entry.AppendTerminator(tryExpr)
        for (block in [success, error]) { block.AppendTerminator(b.CreateExit(None, block)) }
        b.MergeAllocatedInstance()

        let pkg = ChirArenaPackage.BuildFromLegacyPackageParallel(fixture.pkg, 8)
        let ownerId = pkg.FindFunctionId(owner).getOrThrow()
        let body = pkg.GetBody(ownerId).getOrThrow()
        ChirArenaVerifier.Verify(body)
        pkg.RebuildGlobalUses()
        for ((fn, expr) in [(spawned, 1u32), (tried, 2u32), (wrapped, 1u32)]) {
            @Expect(fn.GetUsersCount(), 0)
            let id = pkg.FindFunctionId(fn).getOrThrow()
            let uses = pkg.funcUses.get(id) ?? ArrayList<(FuncId, ExprId)>()
            @Assert(uses.size, 1)
            @Expect(uses[0][0], ownerId)
            @Expect(uses[0][1], expr)
        }
        @Expect(factory.GetUsersCount(), 0)
        let factoryId = pkg.typeArena.ImportGlobal(factory)
        let uses = pkg.globalUses.get(factoryId) ?? ArrayList<(FuncId, ExprId)>()
        @Assert(uses.size, 1)
        @Expect(uses[0][0], ownerId)
        @Expect(uses[0][1], 1u32)
    }

    @TestCase
    func parallelImportFailureLeavesLegacyBodiesIntact(): Unit {
        let fixture = CoreImportFixture()
        let pkg = fixture.pkg
        let funcs = pkg.GetGlobalFuncsWithBody()
        let groups = Array<BlockGroup>(funcs.size, { i => funcs[i].GetBody().getOrThrow() })
        let blocks = Array<Block>(funcs.size, { i => funcs[i].GetEntryBlock().getOrThrow() })
        let exprCounts = Array<Int64>(funcs.size, { i => blocks[i].GetExpressionsRef().size })
        let broken = blocks[blocks.size - 1].GetExpressionsRef()[4]
        // Prepare succeeds, but the worker sees two operands and only one legacy user.
        fixture.modal.RemoveUserOnly(broken)
        let nodes = fixture.ctx.GetAllocatedExpressions().size
        let users = fixture.modal.GetUsersCount()
        for (workers in [1i64, 8i64]) {
            @Expect(ArgumentError({ =>
                ChirArenaPackage.BuildFromLegacyPackageParallel(pkg, workers, detachLegacy: true,
                    context: Some(fixture.ctx))
                ()
            }), "legacy arena user count differs")
            @Expect(pkg.GetGlobalFuncsWithBody().size, funcs.size)
            @Expect(fixture.ctx.GetAllocatedExpressions().size, nodes)
            @Expect(fixture.modal.GetUsersCount(), users)
            for (i in 0..funcs.size) {
                @Expect(refEq(funcs[i].GetBody().getOrThrow(), groups[i]))
                @Expect(refEq(groups[i].GetEntryBlock().getOrThrow(), blocks[i]))
                @Expect(blocks[i].GetExpressionsRef().size, exprCounts[i])
            }
        }
        fixture.modal.AddUserOnly(broken)
        let retry = ChirArenaPackage.BuildFromLegacyPackageParallel(pkg, 8, detachLegacy: true,
            context: Some(fixture.ctx))
        @Expect(retry.HasBody(retry.FindFunctionId(fixture.modal).getOrThrow()))
        @Expect(pkg.GetGlobalFuncsWithBody().isEmpty())
    }

    @TestCase
    func cloneGroupIntoPreservesCFGAndRemapsCapturesAndArgs(): Unit {
        let ctx = CHIRContext()
        let types = ChirTypeArena()
        let intTy = types.ImportType(ctx.GetInt64Ty())
        let substituted = types.ImportType(ctx.GetUInt64Ty())
        let src = CoreBody(types)
        let outer = src.arena
        let argument = outer.CreateValue(ARENA_PARAMETER, intTy, meta: 0)
        outer.SetGroupParameters(src.group, [argument])
        let field = outer.CreateValue(ARENA_LOCAL, types.invalidType)
        outer.UpdateValueType(field, intTy)
        let refExpr = outer.AppendExpr(src.entry, ExprKind.GET_ELEMENT_REF, [argument], result: field)
        outer.SetExprPayload(refExpr, [1u64, 4u64])
        let location = DebugLocation("clone.cj", 7, Position(2, 3), Position(4, 5))
        outer.SetExprLocation(refExpr, outer.EncodeLocation(location))
        var row = ConstSlot()
        row.typeId = intTy
        row.kind = UInt8(LiteralKindIndex(LiteralKind.INT))
        row.bits = 42
        let literal = outer.CreateValue(ARENA_LITERAL, intTy, meta: types.InternConstant(row))
        let local = outer.CreateValue(ARENA_LOCAL, intTy)
        outer.AppendExpr(src.entry, ExprKind.CONSTANT, [literal], result: local)

        let child = outer.CreateGroup()
        let childEntry = outer.CreateBlock(child)
        outer.SetGroupEntry(child, childEntry)
        outer.AppendExpr(childEntry, ExprKind.EXIT, [field])
        let lambda = outer.AppendExpr(src.entry, ExprKind.LAMBDA, [],
            payload: [UInt64(ARENA_INVALID_ID), UInt64(ARENA_INVALID_ID), UInt64(ARENA_INVALID_ID), 0u64,
                ArenaSpan().Pack(), UInt64(ARENA_INVALID_ID), UInt64(ARENA_INVALID_ID)])
        outer.SetOwnedGroups(lambda, [child])
        let detached = outer.DetachOwnedGroups(lambda)
        @Expect(outer.ReadGroup(child).ownerExpr, ARENA_INVALID_ID)
        outer.SetOwnedGroups(lambda, detached)

        let left = outer.CreateBlock(src.group)
        let right = outer.CreateBlock(src.group)
        let join = outer.CreateBlock(src.group)
        let ok = outer.CreateBlock(src.group)
        let error = outer.CreateBlock(src.group)
        outer.SetCatchTypes(error, [intTy])
        outer.SetBlockAttributes(error, 4, 8)
        outer.AppendExpr(src.entry, ExprKind.MULTIBRANCH, [local, outer.ReadBlock(left).value, outer.ReadBlock(right).value],
            payload: [UInt64(SourceExprIndex(SourceExpr.OTHER)), 42u64])
        for (side in [left, right]) { outer.AppendExpr(side, ExprKind.GOTO, [outer.ReadBlock(join).value]) }
        let callee = outer.CreateValue(ARENA_FUNCTION, intTy, meta: types.AddFunction(FuncSlot()))
        outer.AppendExpr(join, ExprKind.TRY_APPLY, [callee, argument, outer.ReadBlock(ok).value, outer.ReadBlock(error).value],
            payload: [outer.StoreIds([intTy]).Pack(), UInt64(intTy), 0u64])
        outer.AppendExpr(ok, ExprKind.EXIT, [])
        outer.AppendExpr(error, ExprKind.EXIT, [])
        ChirArenaVerifier.Verify(outer)

        let caller = CoreBody(types)
        let dst = caller.arena
        let actual = dst.CreateValue(ARENA_PARAMETER, substituted, meta: 0)
        dst.SetGroupParameters(caller.group, [actual])
        let priorLiteral = dst.CreateValue(ARENA_LITERAL, intTy, meta: types.InternConstant(row))
        dst.AppendExpr(caller.entry, ExprKind.CONSTANT, [priorLiteral])
        // Pad the caller so raw source value IDs cannot accidentally alias the copies.
        for (_ in 0..10) { dst.CreateValue(ARENA_LOCAL, intTy) }
        let args = HashMap<UInt32, ValId>()
        args[argument] = actual
        let typeMap = HashMap<UInt32, ChirTypeId>()
        typeMap[intTy] = substituted
        let entry = ChirArenaClone.CloneGroupInto(outer, src.group, dst, caller.entry, args, typeMap: Some(typeMap))
        ChirArenaVerifier.Verify(dst)
        @Expect(entry, caller.entry)
        let first = dst.ReadLink(dst.ReadBlock(entry).firstExpr).next
        @Expect(dst.Operand(first, 0), actual)
        @Expect(dst.WordAt(dst.Payload(first), 1), 4u64)
        @Expect(dst.DecodeLocation(dst.ReadExpr(first).packedLoc) == location)
        @Expect(dst.ReadValue(dst.ReadExpr(first).result).typeId, substituted)
        let cloneLiteral = dst.Operand(dst.ReadLink(first).next, 0)
        @Expect(cloneLiteral != literal && cloneLiteral != priorLiteral)
        @Expect(dst.ReadValue(cloneLiteral).typeId, substituted)
        @Expect(types.ReadConstant(dst.ReadValue(cloneLiteral).meta).typeId, substituted)
        @Expect(dst.ReadValue(priorLiteral).userLen, 1u32)

        let branch = dst.ReadBlock(entry).lastExpr
        @Expect(dst.WordAt(dst.Payload(branch), 1), 42u64)
        let clonedLeft = dst.ReadValue(dst.Operand(branch, 1)).meta
        let clonedJoin = dst.ReadValue(dst.Operand(dst.ReadBlock(clonedLeft).lastExpr, 0)).meta
        @Expect(dst.ReadBlock(clonedJoin).predLen, 2u32)
        let call = dst.ReadBlock(clonedJoin).lastExpr
        @Expect(ArenaExprKind(dst.ReadExpr(call).kind), ExprKind.TRY_APPLY)
        @Expect(dst.Operand(call, 1), actual)
        let landing = dst.ReadValue(dst.Operand(call, 3)).meta
        @Expect(dst.ReadBlock(landing).flags & ARENA_LANDING_PAD, ARENA_LANDING_PAD)
        @Expect(dst.IdAt(dst.CatchTypes(landing), 0), substituted)
        let (low, high) = dst.ValueAttributes(dst.ReadBlock(landing).value)
        @Expect(low, 4u64)
        @Expect(high, 8u64)
        @Expect(dst.IdAt(ArenaSpan.Unpack(dst.WordAt(dst.Payload(call), 0)), 0), substituted)
        let clonedLambda = dst.ReadLink(dst.ReadLink(first).next).next
        let nested = dst.IdAt(dst.OwnedGroups(clonedLambda), 0)
        let nestedExit = dst.ReadBlock(dst.ReadGroup(nested).entry).lastExpr
        @Expect(dst.Operand(nestedExit, 0), dst.ReadExpr(first).result)

        let lifted = CoreBody(types)
        let captures = HashMap<UInt32, ValId>()
        let replacement = lifted.arena.CreateValue(ARENA_PARAMETER, intTy, meta: 0)
        lifted.arena.SetGroupParameters(lifted.group, [replacement])
        captures[field] = replacement
        let liftedEntry: Option<BlockId> = try {
            Some(ChirArenaClone.CloneGroupInto(outer, child, lifted.arena, lifted.entry, captures))
        } catch (e: IllegalArgumentException) { None }
        @Assert(liftedEntry.isSome())
        let liftEntry = liftedEntry.getOrThrow()
        ChirArenaVerifier.Verify(lifted.arena)
        @Expect(lifted.arena.ValueCount(), 3u32)
        @Expect(lifted.arena.Operand(lifted.arena.ReadBlock(liftEntry).lastExpr, 0), replacement)
    }

    @TestCase
    func cloneGroupIntoPreservesLandingPadIsolatesLiteralsRemapsLambdaHostAndValidatesCapturesFirst(): Unit {
        let fixture = CoreCloneLandingPadFixture()
        let src = fixture.src
        let source = src.arena
        let caller = fixture.caller
        let dst = caller.arena
        let landing = fixture.landing
        let ty = fixture.ty
        let actual = fixture.actual
        let args = HashMap<UInt32, ValId>()
        args[fixture.host] = actual
        let sizes = [dst.GroupCount(), dst.BlockCount(), dst.ValueCount(), dst.ExprCount()]
        @Expect(ArgumentError({ => ChirArenaClone.CloneGroupInto(source, src.group, dst, landing, args); () }),
            "arena clone is missing an argument or capture mapping")
        @Expect([dst.GroupCount(), dst.BlockCount(), dst.ValueCount(), dst.ExprCount()] == sizes)
        @Expect(dst.ReadBlock(landing).exprCount, 0u32)
        @Expect(dst.ReadBlock(landing).flags & ARENA_LANDING_PAD, ARENA_LANDING_PAD)
        @Expect(dst.IdAt(dst.CatchTypes(landing), 0), ty)
        ChirArenaVerifier.Verify(dst)

        args[fixture.capture] = actual
        @Expect(ChirArenaClone.CloneGroupInto(source, src.group, dst, landing, args), landing)
        ChirArenaVerifier.Verify(dst)
        @Expect(dst.Predecessor(landing, 0), caller.entry)
        @Expect(dst.ReadBlock(landing).flags & ARENA_LANDING_PAD, ARENA_LANDING_PAD)
        @Expect(dst.IdAt(dst.CatchTypes(landing), 0), ty)
        let first = dst.ReadBlock(landing).firstExpr
        let second = dst.ReadLink(first).next
        let a = dst.Operand(first, 0)
        let b = dst.Operand(second, 0)
        @Expect(a != b && a != fixture.seed && b != fixture.seed)
        @Expect(dst.ReadValue(a).userLen, 1u32)
        @Expect(dst.ReadValue(b).userLen, 1u32)
        @Expect(dst.ReadValue(a).meta, fixture.constId)
        @Expect(dst.ReadValue(b).meta, fixture.constId)
        let clone = dst.ReadLink(second).next
        @Expect(dst.WordAt(dst.Payload(clone), 5), UInt64(ARENA_INVALID_ID))
        let nested = dst.IdAt(dst.OwnedGroups(clone), 0)
        let nestedExit = dst.ReadBlock(dst.ReadGroup(nested).entry).lastExpr
        @Expect(dst.Operand(nestedExit, 0), actual)
    }

    @TestCase
    func cloneGroupIntoRejectsBlockCaptureMappingWithoutMutatingDestination(): Unit {
        let fixture = CoreCloneLandingPadFixture()
        let src = fixture.src
        let dst = fixture.caller.arena
        let landing = fixture.landing
        let args = HashMap<UInt32, ValId>()
        args[fixture.host] = fixture.actual
        args[fixture.capture] = dst.ReadBlock(landing).value
        let sizes = [dst.GroupCount(), dst.BlockCount(), dst.ValueCount()]
        @Expect(!ArgumentError({ => ChirArenaClone.CloneGroupInto(src.arena, src.group, dst, landing, args); () }).isEmpty())
        @Expect([dst.GroupCount(), dst.BlockCount(), dst.ValueCount()] == sizes)
        @Expect(dst.ReadBlock(landing).exprCount, 0u32)
    }

    @TestCase
    func updateValueTypeKeepsLiteralConstSlotSyncedAndRejectsBadLocation(): Unit {
        let ctx = CHIRContext()
        let types = ChirTypeArena()
        let int32 = types.ImportType(ctx.GetInt32Ty())
        let int64 = types.ImportType(ctx.GetInt64Ty())
        var row = ConstSlot()
        row.typeId = int32
        row.kind = UInt8(LiteralKindIndex(LiteralKind.INT))
        row.bits = 42
        let original = types.InternConstant(row)
        let body = CoreBody(types)
        let arena = body.arena
        let literal = arena.CreateValue(ARENA_LITERAL, int32, meta: original)
        let expr = arena.AppendExpr(body.entry, ExprKind.CONSTANT, [literal])
        arena.UpdateValueType(literal, int64)
        let updated = arena.ReadValue(literal)
        @Expect(updated.typeId, int64)
        @Expect(types.ReadConstant(updated.meta).typeId, int64)
        @Expect(types.ReadConstant(updated.meta).bits, row.bits)
        @Expect(types.ReadConstant(original).typeId, int32)
        arena.SetValueMetadata(literal, int32, 0, 0)
        @Expect(arena.ReadValue(literal).meta, original)

        let loc = DebugLocation("arena.cj", 3, Position(4, 5), Position(8, 9))
        let encoded = arena.EncodeLocation(loc)
        arena.SetExprLocation(expr, encoded)
        for (invalid in [3u64 << 62, 1u64, 1u64 << 62, 2u64 << 62 | 1u64, 2u64 << 62 | 1u64 << 32]) {
            @Expect(!ArgumentError({ => arena.SetExprLocation(expr, invalid) }).isEmpty())
            @Expect(arena.ReadExpr(expr).packedLoc, encoded)
        }
        @Expect(arena.DecodeLocation(arena.ReadExpr(expr).packedLoc) == loc)
        ChirArenaVerifier.Verify(arena)
        arena.CreateValue(ARENA_LITERAL, int64, meta: original)
        @Expect(ArgumentError({ => ChirArenaVerifier.Verify(arena) }), "arena literal value and constant types differ")
    }

    @TestCase
    func wireCatalogPreservesExplicitOrderAndSignatureDisambiguatesSameRawName(): Unit {
        let fixture = CoreImportFixture()
        let pkg = ChirArenaPackage.BuildFromLegacyPackageParallel(fixture.pkg, 1)
        let types = pkg.typeArena
        let modal = pkg.FindFunctionId(fixture.modal).getOrThrow()
        let heap = pkg.FindFunctionId(fixture.heap).getOrThrow()
        let decl = fixture.builder.CreateFunction(fixture.heap.GetFuncType().getOrThrow(), "heap_external",
            rawMangledName: "shared", packageName: fixture.pkg.GetName())
        @Expect(types.ImportFunctionDecl(decl), heap)
        @Expect(heap != modal)

        let g0 = types.AddGlobal(GlobalSlot())
        types.AddGlobal(GlobalSlot())
        let g2 = types.AddGlobal(GlobalSlot())
        let d0 = types.ReserveDefinition(DefSlot())
        types.ReserveDefinition(DefSlot())
        let d2 = types.ReserveDefinition(DefSlot())
        let wire = ChirArenaWirePackage("explicit", types,
            [pkg.GetBody(heap).getOrThrow(), pkg.GetBody(modal).getOrThrow()],
            globals: [g2, g0], definitions: [d2, d0])
        let projected = ChirArenaPackage.BuildFromWirePackage(wire).ToWirePackage()
        @Assert(projected.functions.size, 2)
        @Expect(projected.functions[0].FunctionId(), heap)
        @Expect(projected.functions[1].FunctionId(), modal)
        @Expect(projected.globals == [g2, g0])
        @Expect(projected.definitions == [d2, d0])
    }

    @TestCase
    func wireImportedPackageExportsFunctionAddedViaAddFunctionBody(): Unit {
        let types = ChirTypeArena()
        types.AddFunction(FuncSlot())
        let f0 = types.AddFunction(FuncSlot())
        let body0 = ChirFuncArena(types, functionId: f0)
        let pkg = ChirArenaPackage.BuildFromWirePackage(ChirArenaWirePackage("explicit", types, [body0]))
        let f1 = types.AddFunction(FuncSlot())
        let body1 = ChirFuncArena(types, functionId: f1)
        pkg.AddFunctionBody(f1, body1)

        let exported = pkg.ToWirePackage().functions
        @Assert(exported.size, 2)
        @Expect(exported[0].FunctionId(), f0)
        @Expect(exported[1].FunctionId(), f1)
        @Expect(refEq(exported[1], body1))
    }

    @TestCase
    func sparseValueMetadataDropsZerosAndKeepsNumberedNames(): Unit {
        let types = ChirTypeArena()
        let f = CoreBody(types)
        let body = f.arena
        let pool = ArenaLocalInternPool(types)
        let ctx = CHIRContext()
        let b = ArenaBodyBuilder(body, types, pool, ctx, names: ArenaBodyNames(types))
        let loc = b.Encode(DebugLocation("test.cj", 3u32, Position(1, 2), Position(1, 3)))
        let local = b.CreateLocalVar(ctx.GetInt64Ty()).id
        let ty = body.ReadValue(local).typeId
        let named = body.ValueNames(local)[0]
        body.SetValueMetadata(local, ty, 0, 0, name: named, loc: loc)
        let block = b.CreateBlock(f.group)
        for (_ in 0..32) { b.CreateLocalVar(ctx.GetInt64Ty()) }
        body.PatchProvisionalIds(pool.CommitTo(types))
        @Expect(body.SparseMetadataCounts()[0], 0)
        @Expect(body.SparseMetadataCounts()[1], 1)
        @Expect(types.ReadString(body.ValueNames(local)[0]), "%0")
        @Expect(types.ReadString(body.ValueNames(body.ReadBlock(block).value)[0]), "#1")
        let committed = body.ReadValue(local).typeId
        body.SetValueMetadata(local, committed, 0, 0, name: named)
        @Expect(body.SparseMetadataCounts()[0], 0)
        @Expect(body.SparseMetadataCounts()[1], 0)
        body.SetValueMetadata(local, committed, 0, 0, name: named, sourceName: types.strings.Intern("alias"), loc: loc)
        @Expect(body.SparseMetadataCounts()[0], 1)
        @Expect(body.SparseMetadataCounts()[1], 1)
        body.RemoveExpr(body.AppendExpr(f.entry, ExprKind.GET_EXCEPTION, [], result: local))
        // RemoveExpr preserves result metadata for ArenaOptRewrite rebinding; Compact reclaims unreferenced values.
        @Expect(body.SparseMetadataCounts()[0], 1)
        @Expect(body.SparseMetadataCounts()[1], 1)
        body.AppendExpr(f.entry, ExprKind.EXIT, [])
        @Assert(body.Compact())
        @Expect(body.SparseMetadataCounts()[0], 0)
        @Expect(body.SparseMetadataCounts()[1], 0)
    }

    @TestCase
    func compactPreservesOrderedUsesAndEditableSpans(): Unit {
        let types = ChirTypeArena()
        let f = CoreBody(types)
        let body = f.arena
        let ty = types.ImportType(CHIRContext().GetInt64Ty())
        let dead = body.CreateBlock(f.group)
        let target = body.CreateBlock(f.group)
        body.RemoveBlock(dead)
        body.RemoveGroup(body.CreateGroup())
        let old = body.CreateValue(ARENA_LOCAL, ty)
        body.RemoveExpr(body.AppendExpr(f.entry, ExprKind.GET_EXCEPTION, [], result: old))
        let param = body.CreateValue(ARENA_PARAMETER, ty, meta: 0)
        body.SetGroupParameters(f.group, [param])
        let result = body.CreateValue(ARENA_LOCAL, ty)
        body.AppendExpr(f.entry, ExprKind.TUPLE, [param, param, param, param], result: result)
        body.AppendExpr(f.entry, ExprKind.GOTO, [body.ReadBlock(target).value])
        body.SetCatchTypes(target, [ty])
        body.AppendExpr(target, ExprKind.EXIT, [result])
        ChirArenaVerifier.Verify(body)
        @Assert(body.Compact())
        @Expect(body.BlockCount(), 2u32)
        @Expect(body.GroupCount(), 1u32)
        @Expect(body.ExprCount(), 3u32)
        @Expect(body.Predecessor(1, 0), 0u32)
        @Expect(body.IdAt(body.CatchTypes(1), 0), ty)
        let value = body.Operand(0, 3)
        @Expect(body.ReadValue(value).userLen, 4u32)
        @Expect(body.User(value, 3), 0u32)
        let added = body.CreateBlock(0)
        body.AppendExpr(added, ExprKind.GOTO, [body.ReadBlock(1).value])
        body.AppendGroupParameter(0, body.CreateValue(ARENA_PARAMETER, ty, meta: 1))
        body.InsertBefore(1, ExprKind.TUPLE, [value, value])
        ChirArenaVerifier.Verify(body)
        @Expect(body.ReadValue(value).userLen, 6u32)
        @Expect(body.Predecessor(1, 1), added)
        body.CreateGroup()
        @Expect(VerificationFails({ => ChirArenaVerifier.Verify(body) }))
    }

    @TestCase
    func compactReclaimsAbandonedPayloadsAndRejectsInvalidMutation(): Unit {
        let f = CoreBody(ChirTypeArena())
        let body = f.arena
        let value = body.CreateValue(ARENA_LOCAL, ARENA_INVALID_ID)
        let expr = body.AppendExpr(f.entry, ExprKind.FIELD, [value], payload: [1u64])
        for (i in 0..32) { body.SetExprPayload(expr, [UInt64(i)]) }
        body.AppendExpr(f.entry, ExprKind.EXIT, [])
        @Assert(body.Compact())
        @Expect(body.WordAt(body.Payload(0), 0), 31u64)
        @Expect(!body.Compact())
        body.SetExprPayload(0, [])
        let epoch = body.MutationEpoch()
        @Expect(!ArgumentError({ => body.Compact(); () }).isEmpty())
        @Expect(body.MutationEpoch(), epoch)
        body.SetExprPayload(0, [42u64])
        ChirArenaVerifier.Verify(body)
    }

    @TestCase
    func removeExprPreservesReboundResultMetadata(): Unit {
        let types = ChirTypeArena()
        let f = CoreBody(types)
        let body = f.arena
        let i64Ty = types.ImportType(CHIRContext().GetInt64Ty())
        let result = body.CreateValue(ARENA_LOCAL, i64Ty)
        let customName = types.strings.Intern("keep_name")
        let sourceName = types.strings.Intern("src_var")
        let loc = body.EncodeLocation(DebugLocation("a.cj", 1u32, Position(10, 2), Position(10, 9)))
        body.SetValueMetadata(result, i64Ty, 0, 0, name: customName, sourceName: sourceName, loc: loc)
        let first = body.AppendExpr(f.entry, ExprKind.GET_EXCEPTION, [], result: result, loc: loc)
        body.RemoveExpr(first)
        @Expect(body.ValueLocation(result), loc)
        body.AppendExpr(f.entry, ExprKind.GET_EXCEPTION, [], result: result, loc: loc)
        let (gotName, gotSource) = body.ValueNames(result)
        @Expect(gotName, customName)
        @Expect(gotSource, sourceName)
        @Expect(body.ValueLocation(result), loc)
    }

    @TestCase
    func releaseWireMetadataPreservesConstrainedFunctionLocations(): Unit {
        for (constrained in [false, true]) {
            let pkg = ChirArenaPackage(ChirTypeArena())
            let types = pkg.typeArena
            let ctx = CHIRContext()
            let sig = types.ImportType(ctx.GetFuncTy(ArrayList<Type>(), ctx.GetUnitTy()))
            var fnRow = FuncSlot()
            fnRow.name = types.strings.Intern("f")
            fnRow.signature = sig
            if (constrained) { fnRow.attrHigh = ArenaAttr(Attribute.NO_HEAP_ALLOC) }
            let id = types.AddFunction(fnRow)
            let body = ChirFuncArena(types, functionId: id)
            let group = body.CreateGroup()
            let entry = body.CreateBlock(group)
            body.SetRootGroup(group)
            body.SetGroupEntry(group, entry)
            body.AppendExpr(entry, ExprKind.EXIT, [])
            pkg.AddFunctionBody(id, body)
            pkg.wireMetadata.captureWire = false
            let fnLoc = DebugLocation("f.cj", 1u32, Position(7, 1), Position(9, 2))
            let warnLoc = DebugLocation("f.cj", 1u32, Position(8, 3), Position(8, 12))
            var extra = WireDeclExtra()
            extra.loc = types.EncodeFunctionLocation(fnLoc)
            extra.annotations = pkg.wireMetadata.annotations.Append([
                ArenaAnnotationSlot(CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING,
                    types.EncodeFunctionLocation(warnLoc)),
                ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO, 1u64)
            ])
            pkg.wireMetadata.funcs[id] = extra
            pkg.ReleaseWireMetadataForCodeGen()
            let kept = pkg.wireMetadata.funcs.get(id).getOrThrow()
            @Expect(kept.loc != 0, constrained)
            var hasWarningLoc = false
            var hasLink = false
            for (i in 0..kept.annotations.len) {
                let entry = pkg.wireMetadata.annotations[kept.annotations.start + i]
                if (entry.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING) { hasWarningLoc = true }
                if (entry.kind == CHIRFB_ANNOTATION_LINK_TYPE_INFO) { hasLink = true }
            }
            @Expect(hasWarningLoc, constrained)
            @Expect(hasLink, true)
        }
    }

    @TestCase
    func freezeVerifyTrueStillVerifiesPreviouslyFrozenInvalidArena(): Unit {
        let variable = "CJCJ_CHIR_ARENA_VERIFY"
        let previous = getVariable(variable)
        let broken = CoreBody(ChirTypeArena())
        broken.arena.CreateGroup()
        try {
            removeVariable(variable)
            broken.arena.Freeze()
            @Expect(ArgumentError({ => broken.arena.Freeze(verify: true); () }), "unreachable arena group")
        } finally {
            if (let Some(value) <- previous) { setVariable(variable, value) } else { removeVariable(variable) }
        }
    }

    @TestCase
    func freezeVerifierGatedByDefaultAndEnabledByEnv(): Unit {
        let variable = "CJCJ_CHIR_ARENA_VERIFY"
        let previous = getVariable(variable)
        let broken = CoreBody(ChirTypeArena())
        broken.arena.CreateGroup()
        try {
            removeVariable(variable)
            @Expect(!ChirArenaVerifier.ShouldVerifyByDefault())
            broken.arena.Freeze()
            broken.arena.Unfreeze()
            @Expect(VerificationFails({ => broken.arena.Freeze(verify: true); () }))
            @Expect(VerificationFails({ => ChirArenaVerifier.Verify(broken.arena) }))
            setVariable(variable, "1")
            @Expect(ChirArenaVerifier.ShouldVerifyByDefault())
            @Expect(VerificationFails({ => broken.arena.Freeze(); () }))
        } finally {
            if (let Some(value) <- previous) { setVariable(variable, value) } else { removeVariable(variable) }
        }
    }

    private func VerificationFails(verify: () -> Unit): Bool {
        ArgumentError(verify) == "unreachable arena group"
    }

    private func ArgumentError(action: () -> Unit): String {
        return try { action(); "" } catch (e: IllegalArgumentException) { e.message }
    }
}
