package cjcj::chir.ser

import cjcj::chir.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private class BodyBuilderFixture {
    let ctx = CHIRContext()
    let types = ChirTypeArena()
    let fid: FuncId
    let pool: ArenaLocalInternPool
    let body: ChirFuncArena
    let group: GroupId
    let entry: BlockId
    let b: ArenaBodyBuilder

    init() {
        fid = types.AddFunction(FuncSlot())
        pool = ArenaLocalInternPool(types)
        body = ChirFuncArena(types, functionId: fid)
        b = ArenaBodyBuilder(body, types, pool)
        // Start with an entirely committed body so each test can isolate a single storage site.
        group = body.CreateGroup()
        entry = body.CreateBlock(group)
        body.SetRootGroup(group)
        body.SetGroupEntry(group, entry)
    }

    func Commit(): ProvisionalIdMaps {
        let ids = pool.CommitTo(types)
        body.PatchProvisionalIds(ids)
        return ids
    }

    func Child(): GroupId {
        let child = b.CreateBlockGroup()
        let block = b.CreateBlock(child)
        body.SetGroupEntry(child, block)
        b.CreateExit(None, block)
        return child
    }

    func Word(expr: ExprId, i: UInt32): UInt64 { body.WordAt(body.Payload(expr), i) }
    func SpanId(expr: ExprId, i: UInt32): UInt32 { body.IdAt(ArenaSpan.Unpack(Word(expr, i)), 0) }
}

private func ExpectProvisionalRejection(body: ChirFuncArena): Unit {
    let checked = try { ChirArenaVerifier.Verify(body); "" } catch (e: IllegalArgumentException) { e.message }
    @Expect(checked, "uncommitted provisional IDs in arena body")
    let frozen = try { body.Freeze(verify: true); "" } catch (e: IllegalArgumentException) { e.message }
    @Expect(frozen, checked)
}

@Test
class ArenaBodyBuilderTest {
    @TestCase
    func resumedInitializerContinuesAfterSparseLocalNames(): Unit {
        let f = BodyBuilderFixture()
        let ty = f.types.GetInt64Ty()
        let existing = f.body.CreateValue(ARENA_LOCAL, ty)
        f.body.SetValueMetadata(existing, ty, 0, 0, name: f.types.InternString("%42"))
        let resumed = ArenaBodyBuilder(f.body, f.types, f.pool)
        let local = resumed.CreateLocalVar(ty)
        let (name, _) = f.body.ValueNames(local.id)
        @Expect(f.pool.ReadString(name), "%43")
    }

    @TestCase
    func individualStorageDomainsFailVerificationBeforePatch(): Unit {
        for (site in 0..10) {
            let f = BodyBuilderFixture()
            let ty = f.types.ImportType(f.ctx.GetInt64Ty())
            let value = f.body.CreateValue(ARENA_LOCAL, ty)
            let groupValue = f.body.ReadGroup(f.group).value
            let expr = f.body.AppendExpr(f.entry, ExprKind.GET_EXCEPTION, [], result: value)
            f.types.WithReadOnlyTypes({ =>
                let t = f.pool.ImportType(f.ctx.GetRefTy(f.ctx.GetInt64Ty()))
                let s = f.pool.InternString("worker")
                let c = f.pool.ImportConstant(IntLiteral(17), f.ctx.GetInt64Ty())
                let annotation = [ArenaAnnotationSlot(CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE, UInt64(t))]
                match (site) {
                    case 0 => f.body.UpdateValueType(value, t)
                    case 1 => f.body.CreateValue(ARENA_LITERAL, ty, meta: c); ()
                    case 2 => f.body.SetValueMetadata(value, ty, 0, 0, sourceName: s)
                    case 3 => f.body.SetValueMetadata(groupValue, ARENA_INVALID_ID, 0, 0, name: s)
                    case 4 => f.body.SetCatchTypes(f.entry, [t])
                    case 5 => f.body.SetExprAnnotations(expr, annotation)
                    case 6 => f.body.SetValueAnnotations(value, annotation)
                    case 7 => f.body.AppendExpr(f.entry, ExprKind.DEBUGEXPR, [value], payload: [UInt64(s)]); ()
                    case 8 =>
                        f.body.AppendExpr(f.entry, ExprKind.FIELD_BY_NAME, [value], payload: [f.body.StoreIds([s]).Pack()])
                        ()
                    case _ =>
                        let loc = DebugLocation("worker", 3, Position(1, 1), Position(1, 5))
                        f.body.SetExprLocation(expr, f.body.EncodeLocationWithPath(loc, s))
                }
            })
            @Expect(f.body.hasProvisionalIds)
            ExpectProvisionalRejection(f.body)
            f.Commit()
            @Expect(!f.body.hasProvisionalIds)
            f.body.Freeze(verify: true)
            f.body.PatchProvisionalIds(ProvisionalIdMaps([], [], constants: []))
        }
    }

    @TestCase
    func patchesPayloadsMetadataLocationsAndOnlyTypedWords(): Unit {
        let f = BodyBuilderFixture()
        let body = f.body
        let base = f.types.ImportType(f.ctx.GetInt64Ty())
        let callee = body.CreateValue(ARENA_FUNCTION, base, meta: f.fid)
        let absent = UInt64(ARENA_INVALID_ID)
        let local = body.CreateValue(ARENA_LOCAL, base)
        let compact = DebugLocation("/work/a", 8, Position(1, 2), Position(1, 6))
        let full = DebugLocation("/work/b", 8, Position(1, 2), Position(2, 6), scopeInfo: ArrayList<Int64>([2, 4]))
        let child = body.CreateGroup()
        let emitted = ArrayList<ExprId>()
        let literal = f.types.WithReadOnlyTypes({ =>
            let refTy = f.pool.ImportType(f.ctx.GetRefTy(f.ctx.GetInt64Ty()))
            let sig = f.pool.ImportType(f.ctx.GetFuncTy(ArrayList<Type>(), f.ctx.GetUnitTy()))
            let name = f.pool.InternString("field")
            let other = f.pool.InternString("source")
            let c = f.pool.ImportConstant(StringLiteral("field"), f.ctx.GetInt64Ty())
            let lit = body.CreateValue(ARENA_LITERAL, base, meta: c)
            let typeList = body.StoreIds([refTy]).Pack()
            let nameList = body.StoreIds([name, other]).Pack()
            let one = f.b.Encode(compact)
            let two = f.b.Encode(full)
            @Expect(f.b.Decode(one), compact)
            @Expect(f.b.Decode(two), full)
            body.SetValueMetadata(body.ReadGroup(child).value, ARENA_INVALID_ID, 0, 0, name: name, sourceName: other, loc: two)
            body.SetValueMetadata(local, refTy, 0, 0, name: other, sourceName: name, loc: one)
            body.SetCatchTypes(f.entry, [refTy])
            emitted.add(body.AppendExpr(f.entry, ExprKind.ALLOCATE, [], payload: [UInt64(refTy)]))
            emitted.add(body.AppendExpr(f.entry, ExprKind.APPLY, [callee], payload: [typeList, absent, 1u64]))
            body.SetApplyThisType(emitted[1], refTy)
            emitted.add(body.AppendExpr(f.entry, ExprKind.INVOKE, [callee, local],
                payload: [typeList, UInt64(refTy), 0u64, 1u64, UInt64(ARENA_PROVISIONAL_BIT)]))
            emitted.add(body.AppendExpr(f.entry, ExprKind.INTRINSIC, [], payload: [typeList,
                UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.SIZE_OF))]))
            emitted.add(body.AppendExpr(f.entry, ExprKind.GET_INSTANTIATE_VALUE, [local], payload: [typeList]))
            emitted.add(body.AppendExpr(f.entry, ExprKind.FIELD_BY_NAME, [local], payload: [nameList]))
            emitted.add(body.AppendExpr(f.entry, ExprKind.DEBUGEXPR, [local], payload: [absent]))
            body.SetExprPayload(emitted[6], [UInt64(other)])
            emitted.add(body.AppendExpr(f.entry, ExprKind.SPAWN, [local], payload: [UInt64(f.fid), UInt64(name)]))
            emitted.add(body.AppendExpr(f.entry, ExprKind.LAMBDA, [],
                payload: [UInt64(sig), UInt64(name), UInt64(other), 3u64, typeList, absent, absent]))
            body.SetOwnedGroups(emitted[8], [child])
            body.SetExprAnnotations(emitted[8], [ArenaAnnotationSlot(CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE, UInt64(sig)),
                ArenaAnnotationSlot(CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, two)])
            body.SetValueAnnotations(local, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE, UInt64(sig)),
                ArenaAnnotationSlot(CHIRFB_ANNOTATION_MATCH_CASE_ID, UInt64(ARENA_PROVISIONAL_BIT))])
            lit
        })
        ExpectProvisionalRejection(body)
        f.Commit()
        let ty = f.types.ImportType(f.ctx.GetRefTy(f.ctx.GetInt64Ty()))
        let sig = f.types.ImportType(f.ctx.GetFuncTy(ArrayList<Type>(), f.ctx.GetUnitTy()))
        let name = f.types.strings.Intern("field")
        let other = f.types.strings.Intern("source")
        @Expect(f.Word(emitted[0], 0), UInt64(ty))
        for (i in [1, 2, 3, 4]) { @Expect(f.SpanId(emitted[i], 0), ty) }
        for (i in [1, 2]) { @Expect(f.Word(emitted[i], 1), UInt64(ty)) }
        @Expect(f.Word(emitted[2], 4), UInt64(ARENA_PROVISIONAL_BIT))
        @Expect(f.SpanId(emitted[5], 0), name)
        @Expect(body.IdAt(ArenaSpan.Unpack(f.Word(emitted[5], 0)), 1), other)
        @Expect(f.Word(emitted[6], 0), UInt64(other))
        @Expect(f.Word(emitted[7], 0), UInt64(f.fid))
        @Expect(f.Word(emitted[7], 1), UInt64(name))
        @Expect(f.Word(emitted[8], 0), UInt64(sig))
        @Expect(f.Word(emitted[8], 1), UInt64(name))
        @Expect(f.Word(emitted[8], 2), UInt64(other))
        @Expect(f.Word(emitted[8], 3), 3u64)
        @Expect(f.SpanId(emitted[8], 4), ty)
        @Expect(f.Word(emitted[8], 5), absent)
        @Expect(body.IdAt(body.CatchTypes(f.entry), 0), ty)
        @Expect(body.ReadGroup(child).name, name)
        @Expect(body.ValueNames(local)[0], other)
        @Expect(body.ValueNames(local)[1], name)
        @Expect(body.DecodeLocation(body.ValueLocation(local)), compact)
        @Expect(body.DecodeLocation(body.ReadGroup(child).loc), full)
        let a = body.ExprAnnotations(emitted[8])
        @Expect(body.ReadAnnotation(a, 0).bits, UInt64(sig))
        @Expect(body.DecodeLocation(body.ReadAnnotation(a, 1).bits), full)
        @Expect(body.ReadAnnotation(body.ValueAnnotations(local), 0).bits, UInt64(sig))
        @Expect(body.ReadAnnotation(body.ValueAnnotations(local), 1).bits, UInt64(ARENA_PROVISIONAL_BIT))
        @Expect(f.types.ReadConstant(body.ReadValue(literal).meta).bits, UInt64(name))
        body.Freeze(verify: true)
    }

    @TestCase
    func readThroughStructuralTypesBindersLiteralsAndNames(): Unit {
        let f = BodyBuilderFixture()
        let other = CHIRContext()
        let existing = f.types.ImportType(other.GetRefTy(other.GetInt64Ty()))
        let names = ArenaBodyNames(f.types)
        let b = ArenaBodyBuilder(f.body, f.types, f.pool, names: names)
        let intTy = f.ctx.GetInt64Ty()
        let prepared = f.types.strings.Intern("present")
        var row = ConstSlot()
        row.kind = UInt8(LiteralKindIndex(LiteralKind.INT))
        row.typeId = f.types.ImportType(intTy)
        row.bits = 23
        let number = f.types.InternConstant(row)
        let generic = f.ctx.GetGenericTy("T")
        generic.SetUpperBounds(ArrayList<Type>([f.ctx.GetRefTy(generic)]))
        let count = f.types.TypeCount()
        let id = f.types.WithReadOnlyTypes({ =>
            @Expect(f.pool.ImportType(f.ctx.GetRefTy(intTy)), existing)
            @Expect(f.pool.InternString("present"), prepared)
            @Expect(f.pool.ImportConstant(IntLiteral(23), intTy), number)
            let derived = f.pool.ImportType(f.ctx.GetRefTy(f.ctx.GetBoolTy()))
            @Expect(ArenaIsProvisionalId(derived))
            @Expect(f.pool.ImportType(other.GetRefTy(other.GetBoolTy())), derived)
            @Expect(b.body.ValueNames(b.CreateLocalVar(f.pool.ImportType(intTy)).id)[0], names.locals[0])
            @Expect(b.body.ValueNames(b.body.ReadBlock(b.CreateBlock(f.group)).value)[0], names.blocks[1])
            let g = f.pool.ImportType(generic)
            @Expect(f.pool.ImportType(generic), g)
            @Expect(f.pool.TypeArgument(f.pool.TypeAuxiliary(g, 0), 0), g)
            @Expect(f.pool.ReadString(f.pool.ReadType(g).nameId), "T")
            @Expect(f.types.TypeCount(), count)
            g
        })
        let remap = f.Commit()
        let g = remap.typeMap[ArenaProvisionalIndex(id)]
        @Expect(f.types.TypeArgument(f.types.TypeAuxiliary(g, 0), 0), g)
        @Expect(f.types.ReadString(f.types.ReadType(g).nameId), "T")
        @Expect(!ArenaIsProvisionalId(ARENA_INVALID_ID))
    }

    @TestCase
    func typedEditsCastsControlFlowAndNestedConstLambda(): Unit {
        let f = BodyBuilderFixture()
        let b = f.b
        let intTy = f.pool.GetInt64Ty()
        let sig = f.pool.GetFuncTy([], intTy)
        f.types.WithReadOnlyTypes({ =>
            b.inConstFunc = true
            let lambda = b.CreateLambda(sig, sig, f.Child(), f.entry, isLocalFunc: true)
            @Expect(f.Word(b.DefExpr(lambda), 3), 3u64)
            let lambdaParam = b.CreateParameter(intTy, INVALID_LOCATION, lambda)
            let lambdaParams = f.body.LambdaParameters(b.DefExpr(lambda))
            @Assert(lambdaParams.len, 1u32)
            @Expect(f.body.IdAt(lambdaParams, 0), lambdaParam.id)
            let one = b.CreateIntConstant(intTy, 1, f.entry)
            let sum = b.CreateBinaryExpression(ExprKind.ADD, intTy, one, one, f.entry)
            @Expect(b.UserCount(one), 2u32)
            @Expect(b.UserAt(one, 1), b.DefExpr(sum))
            let cast = ArenaTypeCastOrBoxIfNeeded(sum, f.pool.GetInt32Ty(), b, f.entry, needCheck: false)
            @Expect(ArenaExprKind(f.body.ReadExpr(b.DefExpr(cast)).kind), ExprKind.NUMERIC_CAST)
            @Expect(f.body.ReadAnnotation(f.body.ExprAnnotations(b.DefExpr(cast)), 0).bits, 0u64)
            @Expect(ArenaTypeCastOrBoxIfNeeded(sum, intTy, b, f.entry).id, sum.id)
            let boxedTy = f.pool.GetRefTy(f.pool.GetBoxTy(intTy))
            let box = ArenaTypeCastOrBoxIfNeeded(sum, boxedTy, b, f.entry)
            @Expect(ArenaExprKind(f.body.ReadExpr(b.DefExpr(box)).kind), ExprKind.BOX)
            let unbox = ArenaTypeCastOrBoxIfNeeded(box, intTy, b, f.entry)
            @Expect(ArenaExprKind(f.body.ReadExpr(b.DefExpr(unbox)).kind), ExprKind.UNBOX_TO_VALUE)
            let generic = f.pool.InternGenericType("X", "X")
            let transformed = ArenaTypeCastOrBoxIfNeeded(sum, generic, b, f.entry)
            @Expect(ArenaExprKind(f.body.ReadExpr(b.DefExpr(transformed)).kind), ExprKind.CAST_TO_GENERIC)
            let concrete = ArenaTypeCastOrBoxIfNeeded(transformed, intTy, b, f.entry)
            @Expect(ArenaExprKind(f.body.ReadExpr(b.DefExpr(concrete)).kind), ExprKind.CAST_TO_CONCRETE)
            let end = b.CreateBlock(f.group)
            let dead = b.CreateBlock(f.group)
            let jump = b.CreateGoTo(end, f.entry)
            let inserted = b.InsertBefore(jump, ExprKind.LOAD, intTy, [one])
            @Expect(f.body.ReadLink(jump).prev, b.DefExpr(inserted))
            b.InsertBefore(b.DefExpr(inserted), b.DefExpr(concrete))
            @Expect(f.body.ReadLink(b.DefExpr(inserted)).prev, b.DefExpr(concrete))
            b.RemoveExpr(b.DefExpr(inserted))
            @Expect(b.UserCount(one), 2u32)
            @Expect(b.PredCount(end), 1u32)
            @Expect(b.PredAt(end, 0), f.entry)
            @Expect(b.IsBlockReachable(f.entry, end))
            @Expect(!b.IsBlockReachable(end, f.entry))
            @Expect(!b.IsBlockReachable(f.entry, dead))
            @Expect(b.GroupBlockRange(f.group).len, 3u32)
            b.CreateExit(Some(sum), end)
            let exit = b.CreateExit(None, dead)
            b.maybeUnreachable.add((dead, exit))
            @Expect(b.maybeUnreachable[0][1], exit)
            @Expect(!b.hasForIn)
        })
        f.Commit()
        f.body.Freeze(verify: true)
    }

    @TestCase
    func flattenEachLoopWithWorkerLocalBooleanType(): Unit {
        for (variant in 0..3) {
            let f = BodyBuilderFixture()
            let b = f.b
            f.types.WithReadOnlyTypes({ =>
                b.inConstFunc = true
                let v = b.CreateLocalVar(f.pool.GetInt64Ty())
                let cond = b.CreateLocalVar(f.pool.GetRefTy(f.pool.GetBoolTy()))
                let groups = [f.Child(), f.Child(), f.Child()]
                let unit = f.pool.GetUnitTy()
                let loop = match (variant) {
                    case 0 => b.CreateForInRange(unit, v, cond, groups, f.entry)
                    case 1 => b.CreateForInIter(unit, v, cond, groups, f.entry)
                    case _ => b.CreateForInClosedRange(unit, v, cond, groups, f.entry)
                }
                let entries = groups.map({ group => f.body.ReadGroup(group).entry })
                let exits = entries.map({ block => f.body.ReadBlock(block).lastExpr })
                let expr = b.DefExpr(loop)
                b.CreateExit(None, f.entry)
                @Expect(b.hasForIn)
                b.FlattenForIn()
                @Expect(!b.hasForIn)
                @Expect(f.body.IsDeleted(expr))
                for (i in 0..entries.size) {
                    @Expect(f.body.ReadBlock(entries[i]).group, f.group)
                    @Expect(f.body.ReadBlock(entries[i]).lastExpr, exits[i])
                    @Expect(ArenaExprKind(f.body.ReadExpr(exits[i]).kind), ExprKind.GOTO)
                }
                for (block in ArenaGroupBlocks(f.body, f.group)) {
                    if (block != f.entry) {
                        @Expect(f.body.ValueAttributes(f.body.ReadBlock(block).value)[0] & ArenaAttr(Attribute.CONST),
                            ArenaAttr(Attribute.CONST))
                    }
                }
                let n = f.body.ExprCount()
                b.FlattenForIn()
                @Expect(n, f.body.ExprCount())
            })
            f.Commit()
            f.body.Freeze(verify: true)
        }
    }
    @TestCase
    func factoriesEmitVerifierCompatibleOperandAndSuccessorLayouts(): Unit {
        let f = BodyBuilderFixture()
        let b = f.b
        let body = f.body
        let ty = f.pool.GetInt64Ty()
        let rt = f.pool.GetRefTy(ty)
        let unit = f.pool.GetUnitTy()
        let block = f.entry
        let sig = f.pool.GetFuncTy([ty], ty)
        f.types.WithReadOnlyTypes({ =>
            let param = b.CreateParameter(ty, INVALID_LOCATION, f.group)
            body.SetGroupParameters(f.group, [param.id])
            let next = b.CreateParameter(ty, INVALID_LOCATION, f.group)
            @Expect(body.ReadValue(next.id).meta, 1u32)
            @Expect(body.ReadGroup(f.group).paramLen, 2u32)
            let refVal = b.CreateAllocate(rt, ty, block)
            let method = IrVal(body.CreateValue(ARENA_FUNCTION, sig, meta: f.fid), sig)
            let call = ArenaCallContext(args: [param], instTypeArgs: [rt], thisType: rt)
            let invoke = ArenaInvokeContext(method, refVal, call, offset: 9)
            let neg = b.CreateUnaryExpression(ExprKind.NEG, ty, param, block)
            b.CreateLoad(ty, refVal, block)
            b.CreateStore(neg, refVal, block)
            b.CreateField(ty, param, [1u64], block)
            b.CreateFieldByName(ty, param, ["x"], block)
            b.CreateGetElementRef(rt, refVal, [3u64], block)
            b.CreateGetElementByName(rt, refVal, ["x"], block)
            b.CreateStoreElementRef(param, refVal, [3u64], block)
            b.CreateStoreElementByName(param, refVal, ["x"], block)
            b.CreateGetRTTI(rt, param, block)
            b.CreateGetRTTIStatic(rt, ty, block)
            b.CreateInstanceOf(f.pool.GetBoolTy(), param, ty, block)
            b.CreateClassStaticCast(ty, param, block)
            b.CreateUnBoxToRef(rt, refVal, block)
            b.CreateGetException(rt, block)
            b.CreateTuple(f.pool.GetTupleTy([ty]), [param], block)
            b.CreateVArray(ty, [param], block)
            b.CreateVArrayBuilder(ty, param, neg, method, block)
            b.CreateRawArrayAllocate(rt, ty, param, block)
            b.CreateRawArrayLiteralInit(unit, refVal, [param], block)
            b.CreateRawArrayInitByValue(unit, refVal, param, neg, block)
            b.CreateGetInstantiateValue(sig, method, [ty], block)
            b.CreateIntrinsic(ty, IntrinsicKind.SIZE_OF, [], [ty], block)
            b.CreateApply(ty, method, call, block)
            b.CreateInvoke(ty, invoke, block)
            b.CreateInvokeStatic(ty, invoke, block)
            b.CreateSpawn(rt, method, block)
            b.CreateSpawn(rt, method, param, block)
            let handler = b.CreateBlock(f.group)
            let ok = b.CreateBlock(f.group)
            let start = { => b.CreateBlock(f.group) }
            let guards = [
                b.CreateTryAllocate(rt, ty, ok, handler, start()),
                b.CreateTryRawArrayAllocate(rt, ty, param, ok, handler, start()),
                b.CreateTryIntrinsic(ty, IntrinsicKind.ALIGN_OF, [], [ty], ok, handler, start()),
                b.CreateTryApply(ty, method, call, ok, handler, start()),
                b.CreateTryInvoke(ty, invoke, ok, handler, start()),
                b.CreateTryInvokeStatic(ty, invoke, ok, handler, start()),
                b.CreateTryBinaryExpression(ty, ExprKind.ADD, param, neg, ok, handler, start()),
                b.CreateTryUnaryExpression(ty, ExprKind.NEG, param, ok, handler, start()),
                b.CreateTryNumericCast(ty, param, ok, handler, start()),
                b.CreateTrySpawn(rt, method, ok, handler, start()),
                b.CreateTrySpawn(rt, method, param, ok, handler, start())
            ]
            for (guard in guards) {
                let expr = b.DefExpr(guard)
                let first = body.FirstSuccessor(expr)
                @Expect(body.IsTerminator(expr))
                @Expect(body.Operand(expr, first), body.ReadBlock(ok).value)
                @Expect(body.Operand(expr, first + 1), body.ReadBlock(handler).value)
            }
            b.CreateMultiBranch(param, handler, [UInt64(ARENA_PROVISIONAL_BIT)], [ok], block)
            b.CreateBranch(param, ok, handler, start())
            b.CreateRaiseException(param, handler, start())
            b.CreateRaiseException(param, handler)
            b.CreateExclave(f.Child(), ok)
        })
        f.Commit()
        f.body.Freeze(verify: true)
    }

    @TestCase
    func typedSpansSurviveEditsAndSharedOffsetsRespectTheirDomains(): Unit {
        let f = BodyBuilderFixture()
        let body = f.body
        // Arrange for identical provisional indices to map to different committed IDs.
        for (i in 0..10) { f.types.strings.Intern("prepared${i}") }
        let t = f.pool.ImportType(f.ctx.GetBoolTy())
        let s = f.pool.InternString("name")
        @Assert(t, s)
        let value = body.CreateValue(ARENA_LOCAL, t)
        let spans = body.StoreIds([t])
        let inst = body.AppendExpr(f.entry, ExprKind.GET_INSTANTIATE_VALUE, [value], payload: [spans.Pack()])
        let field = body.AppendExpr(f.entry, ExprKind.FIELD_BY_NAME, [value], payload: [spans.Pack()])
        body.SetCatchTypes(f.entry, [t])
        let retired = body.CatchTypes(f.entry)
        body.SetCatchTypes(f.entry, [])
        let unattached = body.StoreStringIds([s])
        let map = f.Commit()
        @Expect(f.SpanId(inst, 0), map.typeMap[0])
        @Expect(f.SpanId(field, 0), map.strMap[0])
        @Expect(body.IdAt(unattached, 0), map.strMap[0])
        @Expect(body.IdAt(retired, 0), map.typeMap[0])
        body.Freeze(verify: true)
    }

    @TestCase
    func receiverRewriteResolvesProvisionalClassHierarchyAfterCommit(): Unit {
        let f = BodyBuilderFixture()
        let decls = CHIRBuilder(f.ctx)
        let first = decls.CreateClassDef("lookup", "First")
        let second = decls.CreateClassDef("lookup", "Second")
        f.types.ImportDefinition(first)
        f.types.ImportDefinition(second)
        let a = f.ctx.GetRefTy(f.ctx.GetClassTy(first, ArrayList<Type>()))
        let b = f.ctx.GetRefTy(f.ctx.GetClassTy(second, ArrayList<Type>()))
        let expr = f.types.WithReadOnlyTypes({ =>
            let x = f.b.CreateLocalVar(f.pool.ImportType(a))
            let y = f.b.CreateLocalVar(f.pool.ImportType(b))
            let fn = f.body.CreateValue(ARENA_FUNCTION, f.types.invalidType, meta: f.fid)
            let receiver = f.pool.ImportType(a)
            @Assert(ArenaIsProvisionalId(receiver))
            let e = f.body.AppendExpr(f.entry, ExprKind.INVOKE, [fn, x.id],
                payload: [0u64, UInt64(receiver), 0u64, 0u64, 0u64])
            f.body.ReplaceOperand(e, 1, y.id)
            e
        })
        f.Commit()
        @Expect(f.Word(expr, 1), UInt64(f.types.ImportType(b)))
        f.body.Freeze(verify: true)
    }

    @TestCase
    func retypeLiteralAndLookUpFrozenDeclarations(): Unit {
        let f = BodyBuilderFixture()
        let decls = CHIRBuilder(f.ctx)
        let pkg = decls.CreatePackage("lookup")
        let sig = f.ctx.GetFuncTy(ArrayList<Type>(), f.ctx.GetUnitTy())
        let fn = decls.CreateFunction(sig, "run", packageName: pkg.GetName())
        let global = decls.CreateGlobalVar(f.ctx.GetInt64Ty(), "global", packageName: pkg.GetName())
        let def = decls.CreateStructDef(pkg.GetName(), "Record")
        f.types.ImportPackageDecls(pkg)
        let fid = f.types.ImportFunctionDecl(fn)
        let gid = f.types.ImportGlobal(global)
        let did = f.types.ImportDefinition(def)
        let lit = f.types.WithReadOnlyTypes({ =>
            @Expect(f.pool.LookupFunction(fn), fid)
            @Expect(f.pool.LookupGlobal(global), gid)
            @Expect(f.pool.LookupDefinition(def), did)
            let ty = f.ctx.GetInt32Ty()
            let constant = f.pool.ImportConstant(IntLiteral(11), ty)
            let lit = f.body.CreateValue(ARENA_LITERAL, f.pool.ImportType(ty), meta: constant)
            f.body.UpdateValueType(lit, f.pool.ImportType(f.ctx.GetInt16Ty()))
            lit
        })
        f.Commit()
        let data = f.types.ReadConstant(f.body.ReadValue(lit).meta)
        @Expect(data.bits, 11u64)
        @Expect(data.typeId, f.types.ImportType(f.ctx.GetInt16Ty()))
        f.body.Freeze(verify: true)
    }

}

private func BuilderWire(jobs: Int64): (Array<UInt8>, Array<UInt32>) {
    let types = ChirTypeArena()
    let ctx = CHIRContext()
    let decls = CHIRBuilder(ctx)
    let pkg = decls.CreatePackage("workers")
    let sig = ctx.GetFuncTy(ArrayList<Type>(), ctx.GetInt64Ty())
    let chunks = ArrayList<Int64>()
    let functions = ArrayList<FuncId>()
    let chunkSize = 32 / jobs
    for (i in 0..jobs) { chunks.add(i) }
    for (i in 0..32) {
        let fn = decls.CreateFunction(sig, "func${i}", packageName: pkg.GetName())
        functions.add(types.ImportFunctionDecl(fn))
    }
    let bodies = Array<ChirFuncArena>(functions.size, { i => ChirFuncArena(types, functionId: functions[i]) })
    let pools = types.WithReadOnlyTypes({ =>
        MapPassInputs<Int64, ArenaLocalInternPool>(chunks, jobs, { chunk =>
            let pool = ArenaLocalInternPool(types)
            let ty = pool.GetInt64Ty()
            for (i in (chunk * chunkSize)..((chunk + 1) * chunkSize)) {
                let derived = pool.GetVArrayTy(ty, UInt64(1 + i % 5))
                let body = bodies[i]
                let b = ArenaBodyBuilder(body, types, pool)
                let group = b.CreateBlockGroup()
                body.SetRootGroup(group)
                let block = b.CreateBlock(group)
                body.SetGroupEntry(group, block)
                let number = b.CreateIntConstant(ty, i % 7, block)
                for (j in 0..2) {
                    let lit = body.CreateValue(ARENA_LITERAL, ty,
                        meta: pool.InternIntConstant(ty, i + j))
                    body.UpdateValueType(lit, pool.GetInt32Ty())
                    body.UpdateValueType(lit, pool.GetInt16Ty())
                }
                let name = "worker${i % 4}"
                let debug = b.CreateDebug(pool.GetUnitTy(), number, name, block)
                body.SetExprLocation(b.DefExpr(debug), b.Encode(DebugLocation(name, UInt32(i + 1), Position(1, 1), Position(1, 3))))
                b.CreateAllocate(pool.GetRefTy(derived), derived, block)
                let slot = b.CreateAllocate(pool.GetRefTy(ty), ty, block)
                body.SetGroupParameters(group, [], returnValue: slot.id)
                b.CreateStore(number, slot, block)
                b.CreateExit(None, block)
            }
            pool
        })
    })
    let remaps = Array<ProvisionalIdMaps>(pools.size, { i => pools[i].CommitTo(types) })
    let orderedIds = ArrayList<UInt32>()
    for (chunk in chunks) {
        let ids = remaps[chunk]
        for (i in (chunk * chunkSize)..((chunk + 1) * chunkSize)) {
            let body = bodies[i]
            body.PatchProvisionalIds(ids)
            body.Freeze(verify: true)
            for (index in 0..body.ValueCount()) {
                let id = body.ValueIdAt(index)
                let row = body.ReadValue(id)
                orderedIds.add(row.typeId)
                orderedIds.add(body.ValueNames(id)[0])
                if (ArenaValueTag(id) == ARENA_LITERAL) { orderedIds.add(row.meta) }
            }
            for (expr in 0..body.ExprCount()) {
                let words = body.Payload(expr)
                if (words.len != 0) { orderedIds.add(UInt32(body.WordAt(words, 0))) }
            }
        }
    }
    let wire = ChirArenaSerializer.Serialize(ChirArenaWirePackage(pkg.GetName(), types, bodies))
    try {
        return (Array<UInt8>(wire.size, { i => unsafe { wire.GetBufferPointer().read(i) } }), orderedIds.toArray())
    } finally { wire.close() }
}

@Test
class ArenaBodyBuilderWireTest {
    @TestCase
    func oneAndEightWorkersProduceIdenticalGlobalIdsAndWire(): Unit {
        let (serial, serialIds) = BuilderWire(1)
        let (parallel, parallelIds) = BuilderWire(8)
        @Expect(!serial.isEmpty() && !serialIds.isEmpty())
        @Expect(serialIds == parallelIds)
        @Expect(serial == parallel)
    }
}
