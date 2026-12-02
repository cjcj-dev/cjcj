package cjcj::chir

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

    private func MakeBody(fn: Function): Block {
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
        let before = fixture.ctx.GetAllNodesNum()
        let parallel = ChirArenaPackage.BuildFromLegacyPackageParallel(pkg, 8, detachLegacy: true,
            context: Some(fixture.ctx))
        parallel.RebuildGlobalUses()
        @Expect(fixture.ctx.GetAllNodesNum() * 100 <= before * 40)
        @Expect(parallel.typeArena.TypeCount(), serial.typeArena.TypeCount())
        @Expect(parallel.typeArena.FunctionCount(), serial.typeArena.FunctionCount())
        @Expect(parallel.initFunc, modal)
        @Expect(parallel.literalInit, heap)
        @Expect(parallel.globals.toArray() == serial.globals.toArray())
        @Expect(parallel.funcUses.get(modal).getOrThrow().size, 32)
        @Expect(parallel.funcUses.get(heap).getOrThrow().size, 16)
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
    func freezeVerifierGatedByDefaultAndEnabledByEnv(): Unit {
        let variable = "CJCJ_CHIR_ARENA_VERIFY"
        let previous = getVariable(variable)
        let broken = CoreBody(ChirTypeArena())
        broken.arena.CreateGroup()
        try {
            removeVariable(variable)
            @Expect(!ChirArenaVerifier.ShouldVerifyByDefault())
            broken.arena.Freeze()
            @Expect(refEq((broken.arena.Freeze(verify: true) as ChirFuncArena).getOrThrow(), broken.arena))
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
        return try {
            verify()
            false
        } catch (e: IllegalArgumentException) {
            e.message == "unreachable arena group"
        }
    }
}
