package cjcj::chir

import std.collection.*
import std.env.getVariable
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}

private let verifyByDefault: Bool = getVariable("CJCJ_CHIR_ARENA_VERIFY") == Some("1")

public class ChirArenaVerifier {
    public static func ShouldVerifyByDefault(): Bool {
        verifyByDefault
    }

    public static func Verify(arena: ChirBodyReader): Unit {
        if (let Some(body) <- (arena as ChirFuncArena)) {
            ArenaRequire(!body.hasProvisionalIds, "uncommitted provisional IDs in arena body")
        }
        let state = ChirArenaVerification(arena)
        state.Run()
    }
}

func VerifyArenaParameterDefault(arena: ChirBodyReader, helper: ValId): Unit {
    if (helper == ARENA_INVALID_ID) { return }
    let def = arena.ReadValue(helper).defExpr
    let tag = ArenaValueTag(helper)
    // Before closure conversion, a local function's default helper is a lambda result.
    ArenaRequire(tag == ARENA_FUNCTION || (tag == ARENA_LOCAL && def < arena.ExprCount() &&
        !arena.IsDeleted(def) && ArenaExprKind(arena.ReadExpr(def).kind) == ExprKind.LAMBDA),
        "arena parameter default must be a function or a live lambda result")
}

// All scratch indexes are rebuilt from forward rows and links. Only the final
// comparison reads the arena's incremental user and predecessor indexes.
private class ChirArenaVerification {
    private let arena: ChirBodyReader
    private let visitedExprs: Array<Bool>
    private let visitedBlocks: Array<Bool>
    private let visitedGroups: Array<Bool>
    private let groups = ArrayList<GroupId>()
    private let expectedUsers = HashMap<UInt64, UInt32>()
    private let expectedPreds = HashSet<UInt64>()

    init(arena: ChirBodyReader) {
        this.arena = arena
        visitedExprs = Array<Bool>(Int64(arena.ExprCount()), repeat: false)
        visitedBlocks = Array<Bool>(Int64(arena.BlockCount()), repeat: false)
        visitedGroups = Array<Bool>(Int64(arena.GroupCount()), repeat: false)
    }

    func Run(): Unit {
        let root = arena.RootGroup()
        if (root != ARENA_INVALID_ID) { QueueGroup(root, ARENA_INVALID_ID) }
        var i: Int64 = 0
        while (i < groups.size) {
            VerifyGroup(groups[i])
            i++
        }
        for (i in 0..visitedGroups.size) {
            let row = arena.ReadGroup(UInt32(i))
            if ((row.flags & ARENA_GROUP_FLAG_DELETED) != 0) {
                ArenaRequire(!visitedGroups[i] && row.ownerExpr == ARENA_INVALID_ID && row.blockLen == 0 &&
                    row.entry == ARENA_INVALID_ID && row.paramLen == 0 && row.returnValue == ARENA_INVALID_ID &&
                    arena.ReadValue(row.value).userLen == 0, "deleted arena group still connected")
            } else {
                ArenaRequire(visitedGroups[i], "unreachable arena group")
            }
        }
        for (i in 0..visitedBlocks.size) {
            let id = UInt32(i)
            let row = arena.ReadBlock(id)
            if (row.group == ARENA_INVALID_ID) {
                ArenaRequire(!visitedBlocks[i] && row.firstExpr == ARENA_INVALID_ID &&
                    row.lastExpr == ARENA_INVALID_ID && row.exprCount == 0 && row.predLen == 0 &&
                    row.flags == 0 && arena.CatchTypes(id).len == 0 && arena.ReadValue(row.value).userLen == 0,
                    "detached arena block still connected")
                continue
            }
            ArenaRequire(visitedBlocks[i], "arena block missing from its group")
            for (j in 0..Int64(row.predLen)) {
                let key = Pair(id, arena.Predecessor(id, UInt32(j)))
                ArenaRequire(expectedPreds.contains(key), "unexpected or duplicate arena predecessor")
                expectedPreds.remove(key)
            }
        }
        ArenaRequire(expectedPreds.isEmpty(), "missing arena predecessor")
        for (i in 0..visitedExprs.size) {
            let id = UInt32(i)
            if (arena.IsDeleted(id)) {
                let link = arena.ReadLink(id)
                ArenaRequire(!visitedExprs[i] && link.parent == ARENA_INVALID_ID && link.prev == ARENA_INVALID_ID &&
                    link.next == ARENA_INVALID_ID && arena.ReadExpr(id).result == ARENA_INVALID_ID,
                    "deleted arena expression still attached")
            } else {
                ArenaRequire(visitedExprs[i], "unattached arena expression")
            }
        }
        for (i in 0..Int64(arena.ValueCount())) { VerifyValue(UInt32(i)) }
        ArenaRequire(expectedUsers.isEmpty(), "missing arena operand occurrence")
    }

    private func Pair(first: UInt32, second: UInt32): UInt64 {
        (UInt64(first) << 32) | UInt64(second)
    }

    private func QueueGroup(id: GroupId, owner: ExprId): Unit {
        let group = arena.ReadGroup(id)
        let i = Int64(id)
        ArenaRequire((group.flags & ARENA_GROUP_FLAG_DELETED) == 0 && group.ownerExpr == owner && !visitedGroups[i],
            "invalid, shared or cyclic arena group")
        visitedGroups[i] = true
        groups.add(id)
    }

    private func VerifyGroup(id: GroupId): Unit {
        let row = arena.ReadGroup(id)
        VerifyOptionalString(UInt64(row.name))
        ArenaRequire(ArenaValueTag(row.value) == ARENA_GROUP && arena.ReadValue(row.value).meta == id,
            "group value backlink differs")
        let blocks = ArenaSpan(start: row.blockStart, len: row.blockLen)
        var foundEntry = row.entry == ARENA_INVALID_ID
        for (i in 0..Int64(blocks.len)) {
            let block = arena.IdAt(blocks, UInt32(i))
            VerifyBlock(block, id)
            foundEntry = foundEntry || row.entry == block
        }
        ArenaRequire(foundEntry, "arena entry is outside its group")
        let params = ArenaSpan(start: row.paramStart, len: row.paramLen)
        let seenParams = HashSet<ValId>()
        for (i in 0..Int64(params.len)) {
            let value = arena.IdAt(params, UInt32(i))
            arena.ReadValue(value)
            ArenaRequire(ArenaValueTag(value) == ARENA_PARAMETER && !seenParams.contains(value),
                "invalid or duplicate arena parameter")
            seenParams.add(value)
        }
        if (row.returnValue != ARENA_INVALID_ID) {
            arena.ReadValue(row.returnValue)
            ArenaRequire(ArenaValueTag(row.returnValue) == ARENA_LOCAL, "arena return slot is not local")
        }
    }

    private func VerifyBlock(id: BlockId, group: GroupId): Unit {
        let row = arena.ReadBlock(id)
        let i = Int64(id)
        ArenaRequire(row.group == group && !visitedBlocks[i], "invalid arena block ownership")
        visitedBlocks[i] = true
        ArenaRequire(ArenaValueTag(row.value) == ARENA_BLOCK && arena.ReadValue(row.value).meta == id,
            "block value backlink differs")
        let catches = arena.CatchTypes(id)
        ArenaRequire(catches.len == 0 || (row.flags & ARENA_LANDING_PAD) != 0, "catch list on an ordinary block")
        for (i in 0..Int64(catches.len)) { arena.Types().ReadType(arena.IdAt(catches, UInt32(i))) }

        var current = row.firstExpr
        var previous = ARENA_INVALID_ID
        var count: UInt32 = 0
        while (current != ARENA_INVALID_ID) {
            let link = arena.ReadLink(current)
            ArenaRequire(!visitedExprs[Int64(current)] && link.parent == id && link.prev == previous,
                "invalid arena expression links")
            visitedExprs[Int64(current)] = true
            VerifyExpr(current, id, group)
            ArenaRequire(!arena.IsTerminator(current) || link.next == ARENA_INVALID_ID,
                "arena terminator is not last")
            previous = current
            current = link.next
            count++
        }
        ArenaRequire(previous == row.lastExpr && count == row.exprCount, "arena block layout differs")
    }

    private func VerifyExpr(id: ExprId, block: BlockId, group: GroupId): Unit {
        let row = arena.ReadExpr(id)
        let kind = ArenaExprKind(row.kind)
        ArenaRequire(kind != ExprKind.INVALID && !arena.IsDeleted(id) &&
            (row.flags & (ARENA_ATTACHED | ARENA_CONNECTED)) == (ARENA_ATTACHED | ARENA_CONNECTED),
            "arena expression has an invalid opcode or state")
        ArenaRequire(arena.IsTerminator(id) == (ExprKindMajor(kind) == ExprMajorKind.TERMINATOR),
            "arena terminator classification differs")

        let first = arena.FirstSuccessor(id)
        let count = arena.OperandCount(id)
        ArenaRequire(first <= count && ArenaOpcodeAllowsSuccessors(row.kind, count - first),
            "invalid arena successor suffix")
        ArenaRequire(UInt32(row.inlineCount) == min(2u32, count), "invalid inline arena operand count")
        let wide = count >= UInt32(UInt16.Max)
        ArenaRequire(((row.flags & ARENA_WIDE) != 0) == wide &&
            row.firstSuccessor == UInt16(min(UInt32(UInt16.Max), first)) &&
            ((row.extraOpLen == UInt16.Max) == wide), "invalid wide arena operand encoding")

        for (i in 0..Int64(count)) {
            let operand = arena.Operand(id, UInt32(i))
            let value = arena.ReadValue(operand)
            let key = Pair(operand, id)
            expectedUsers[key] = (expectedUsers.get(key) ?? 0u32) + 1
            let successor = UInt32(i) >= first
            ArenaRequire(successor == (ArenaValueTag(operand) == ARENA_BLOCK), "arena operand in wrong domain")
            if (successor) {
                let target = arena.ReadBlock(value.meta)
                ArenaRequire(target.group == group && target.value == operand, "invalid arena CFG target")
                expectedPreds.add(Pair(value.meta, block))
            }
        }
        if (row.result != ARENA_INVALID_ID) {
            ArenaRequire(ArenaValueTag(row.result) == ARENA_LOCAL && arena.ReadValue(row.result).defExpr == id,
                "arena result definition differs")
        }
        let children = arena.OwnedGroups(id)
        let payload = arena.Payload(id)
        if (payload.len != 0) { arena.WordAt(payload, payload.len - 1) }
        VerifyCommittedAnnotations(arena.ExprAnnotations(id))
        VerifyShape(id, kind, first, count - first, payload, children)
        for (i in 0..Int64(children.len)) { QueueGroup(arena.IdAt(children, UInt32(i)), id) }
    }

    private func VerifyShape(id: ExprId, kind: ExprKind, operands: UInt32, successors: UInt32,
        payload: ArenaSpan, children: ArenaSpan): Unit {
        let validArity = match (kind) {
            case ExprKind.INVALID => false
            case ExprKind.GOTO | ExprKind.EXCLAVE | ExprKind.ALLOCATE | ExprKind.TRY_ALLOCATE |
                ExprKind.GET_EXCEPTION | ExprKind.GET_RTTI_STATIC | ExprKind.START_REGION | ExprKind.END_REGION =>
                operands == 0
            case ExprKind.BRANCH | ExprKind.MULTIBRANCH | ExprKind.RAISE_EXCEPTION | ExprKind.NEG | ExprKind.NOT |
                ExprKind.BITNOT | ExprKind.TRY_NEG | ExprKind.NUMERIC_CAST | ExprKind.TRY_NUMERIC_CAST | ExprKind.LOAD |
                ExprKind.GET_ELEMENT_REF | ExprKind.GET_ELEMENT_BY_NAME | ExprKind.CONSTANT | ExprKind.DEBUGEXPR |
                ExprKind.FIELD | ExprKind.FIELD_BY_NAME | ExprKind.INSTANCEOF | ExprKind.CLASS_STATIC_CAST |
                ExprKind.RAW_ARRAY_ALLOCATE | ExprKind.TRY_RAW_ARRAY_ALLOCATE | ExprKind.GET_INSTANTIATE_VALUE |
                ExprKind.BOX | ExprKind.UNBOX_TO_VALUE | ExprKind.CAST_TO_GENERIC | ExprKind.CAST_TO_CONCRETE |
                ExprKind.UNBOX_TO_REF | ExprKind.GET_RTTI => operands == 1
            case ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.DIV | ExprKind.MOD | ExprKind.EXP |
                ExprKind.LSHIFT | ExprKind.RSHIFT | ExprKind.BITAND | ExprKind.BITOR | ExprKind.BITXOR |
                ExprKind.LT | ExprKind.GT | ExprKind.LE | ExprKind.GE | ExprKind.EQUAL | ExprKind.NOTEQUAL |
                ExprKind.AND | ExprKind.OR | ExprKind.TRY_ADD | ExprKind.TRY_SUB | ExprKind.TRY_MUL |
                ExprKind.TRY_DIV | ExprKind.TRY_MOD | ExprKind.TRY_EXP | ExprKind.TRY_LSHIFT | ExprKind.TRY_RSHIFT |
                ExprKind.STORE | ExprKind.STORE_ELEMENT_REF | ExprKind.STORE_ELEMENT_BY_NAME |
                ExprKind.FORIN_RANGE | ExprKind.FORIN_ITER | ExprKind.FORIN_CLOSED_RANGE => operands == 2
            case ExprKind.RAW_ARRAY_INIT_BY_VALUE | ExprKind.VARRAY_BUILDER => operands == 3
            case ExprKind.EXIT => operands <= 1
            case ExprKind.SPAWN | ExprKind.TRY_SPAWN => operands == 1 || operands == 2
            case ExprKind.APPLY | ExprKind.TRY_APPLY | ExprKind.RAW_ARRAY_LITERAL_INIT | ExprKind.TUPLE => operands >= 1
            case ExprKind.INVOKE | ExprKind.INVOKESTATIC | ExprKind.TRY_INVOKE | ExprKind.TRY_INVOKESTATIC =>
                operands >= 2 && ArenaValueTag(arena.Operand(id, 0)) == ARENA_FUNCTION
            // The legacy wire constructor also accepts explicit lambda operands.
            case ExprKind.VARRAY | ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC | ExprKind.LAMBDA | ExprKind.INLINE_ASM => true
        }
        ArenaRequire(validArity, if (kind == ExprKind.BRANCH) { "BRANCH requires a condition" }
            else { "invalid arena opcode operands" })
        let childCount = match (kind) {
            case ExprKind.FORIN_RANGE | ExprKind.FORIN_ITER | ExprKind.FORIN_CLOSED_RANGE => 3u32
            case ExprKind.LAMBDA | ExprKind.EXCLAVE => 1u32
            case _ => 0u32
        }
        ArenaRequire(children.len == childCount, "invalid arena opcode owned groups")
        if (kind == ExprKind.CONSTANT) {
            ArenaRequire(ArenaValueTag(arena.Operand(id, 0)) == ARENA_LITERAL, "invalid CONSTANT operand")
        }

        match (ArenaOpcodePayload(kind)) {
            case ArenaPayloadFormat.Empty =>
                ArenaRequire(payload.len == 0, "unexpected arena opcode payload")
            case ArenaPayloadFormat.Overflow =>
                ArenaRequire(payload.len == 1, "invalid arena overflow payload")
                VerifyOverflow(arena.WordAt(payload, 0))
            case ArenaPayloadFormat.Type =>
                ArenaRequire(payload.len == 1, "invalid arena type payload")
                arena.Types().ReadType(PayloadId(arena.WordAt(payload, 0)))
                ()
            case ArenaPayloadFormat.IndexPath =>
                ArenaRequire(payload.len > 0, "missing arena index path")
            case ArenaPayloadFormat.NamePath =>
                ArenaRequire(payload.len == 1, "invalid arena name path payload")
                let names = ArenaSpan.Unpack(arena.WordAt(payload, 0))
                ArenaRequire(names.len > 0, "missing arena name path")
                for (i in 0..names.len) { arena.Types().ReadString(arena.IdAt(names, i)) }
            case ArenaPayloadFormat.Branch =>
                ArenaRequire(payload.len == 1 && IsSourceExpr(arena.WordAt(payload, 0)), "invalid BRANCH payload")
            case ArenaPayloadFormat.Switch =>
                ArenaRequire(successors >= 2 && payload.len == successors &&
                    IsSourceExpr(arena.WordAt(payload, 0)), "invalid MULTIBRANCH selector or case payload")
            case ArenaPayloadFormat.Apply =>
                ArenaRequire(payload.len == 3, "invalid APPLY payload")
                VerifyTypeList(arena.WordAt(payload, 0))
                VerifyOptionalType(arena.WordAt(payload, 1))
                let superCall = arena.WordAt(payload, 2)
                ArenaRequire(superCall <= 1 && (kind == ExprKind.APPLY || superCall == 0), "invalid APPLY super-call bit")
            case ArenaPayloadFormat.Dispatch =>
                ArenaRequire(payload.len == 5, "invalid INVOKE payload")
                VerifyTypeList(arena.WordAt(payload, 0))
                VerifyOptionalType(arena.WordAt(payload, 1))
                VerifyOverflow(arena.WordAt(payload, 2))
                let hasOffset = arena.WordAt(payload, 3)
                ArenaRequire(hasOffset <= 1 && (hasOffset == 1 || arena.WordAt(payload, 4) == 0),
                    "invalid INVOKE virtual offset")
            case ArenaPayloadFormat.Intrinsic =>
                ArenaRequire(payload.len == 2, "invalid arena intrinsic payload")
                let typeArgs = arena.WordAt(payload, 0)
                VerifyTypeList(typeArgs)
                let ordinal = arena.WordAt(payload, 1)
                ArenaRequire(ordinal <= UInt64(UInt16.Max), "invalid arena intrinsic")
                let intrinsic = ArenaIntrinsicKind(UInt16(ordinal))
                if (kind == ExprKind.INTRINSIC || kind == ExprKind.TRY_INTRINSIC) {
                    match (intrinsic) {
                        case IntrinsicKind.INOUT_PARAM =>
                            ArenaRequire(operands == 1, "INOUT_PARAM requires one operand")
                        case IntrinsicKind.SIZE_OF | IntrinsicKind.ALIGN_OF =>
                            ArenaRequire(operands == 0 && ArenaSpan.Unpack(typeArgs).len == 1,
                                "SIZE_OF and ALIGN_OF require one type argument and no operands")
                        case _ => ()
                    }
                }
            case ArenaPayloadFormat.Spawn =>
                ArenaRequire(payload.len == 2, "invalid SPAWN payload")
                let fn = PayloadId(arena.WordAt(payload, 0))
                let identifier = arena.WordAt(payload, 1)
                ArenaRequire(fn != ARENA_INVALID_ID || identifier == UInt64(ARENA_INVALID_ID),
                    "unexpected SPAWN execute-closure identifier")
                if (fn != ARENA_INVALID_ID) { arena.Types().ReadFunction(fn) }
                VerifyOptionalString(identifier)
            case ArenaPayloadFormat.Instantiation =>
                ArenaRequire(payload.len == 1, "invalid arena instantiation payload")
                VerifyTypeList(arena.WordAt(payload, 0))
            case ArenaPayloadFormat.Debug =>
                ArenaRequire(payload.len == 1, "invalid DEBUG payload")
                VerifyOptionalString(arena.WordAt(payload, 0))
            case ArenaPayloadFormat.InlineAsm =>
                ArenaRequire(payload.len == 3, "invalid INLINE_ASM payload")
                VerifyOptionalString(arena.WordAt(payload, 0))
                VerifyOptionalString(arena.WordAt(payload, 1))
            case ArenaPayloadFormat.Lambda =>
                ArenaRequire(payload.len == 7, "invalid LAMBDA payload")
                VerifyLambdaPayload(payload)
        }
    }

    private func IsSourceExpr(word: UInt64): Bool { word <= UInt64(SourceExprIndex(SourceExpr.OTHER)) }

    private func PayloadId(word: UInt64): UInt32 {
        ArenaRequire(word <= UInt64(ARENA_INVALID_ID), "invalid arena payload ID")
        return UInt32(word)
    }

    private func VerifyTypeList(word: UInt64): Unit {
        let span = ArenaSpan.Unpack(word)
        for (i in 0..Int64(span.len)) { arena.Types().ReadType(arena.IdAt(span, UInt32(i))) }
    }

    private func VerifyOptionalType(word: UInt64): Unit {
        let ty = PayloadId(word)
        if (ty != ARENA_INVALID_ID) { arena.Types().ReadType(ty) }
    }

    private func VerifyOptionalString(word: UInt64): Unit {
        let str = PayloadId(word)
        if (str != ARENA_INVALID_ID) { arena.Types().ReadString(str) }
    }

    private func VerifyOverflow(word: UInt64): Unit {
        ArenaRequire(word < UInt64(OverflowStrategyIndex(OverflowStrategy.OVERFLOW_STRATEGY_END)),
            "invalid arena overflow strategy")
    }

    private func VerifyTaggedPayloadValue(id: ValId, tag: UInt8): Unit {
        ArenaRequire(ArenaValueTag(id) == tag, "invalid arena payload value tag")
        arena.ReadValue(id)
    }

    private func VerifyLambdaPayload(payload: ArenaSpan): Unit {
        let signature = PayloadId(arena.WordAt(payload, 0))
        if (signature != ARENA_INVALID_ID) {
            ArenaRequire(arena.Types().ReadType(signature).kind == UInt8(TypeKindIndex(TypeKind.TYPE_FUNC)),
                "invalid LAMBDA signature")
        }
        VerifyOptionalString(arena.WordAt(payload, 1))
        VerifyOptionalString(arena.WordAt(payload, 2))
        ArenaRequire(arena.WordAt(payload, 3) <= 3, "invalid LAMBDA flags")
        VerifyTypeList(arena.WordAt(payload, 4))
        let host = PayloadId(arena.WordAt(payload, 5))
        if (host != ARENA_INVALID_ID) { VerifyTaggedPayloadValue(host, ARENA_PARAMETER) }
        let decl = PayloadId(arena.WordAt(payload, 6))
        if (decl != ARENA_INVALID_ID) {
            ArenaRequire(!arena.IsDeleted(decl) && ArenaExprKind(arena.ReadExpr(decl).kind) == ExprKind.LAMBDA,
                "invalid LAMBDA generic declaration")
        }
    }

    private func VerifyCommittedAnnotations(span: ArenaSpan): Unit {
        for (i in 0..span.len) {
            let row = arena.ReadAnnotation(span, i)
            if (row.kind == CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE) { VerifyOptionalType(row.bits) }
        }
    }

    private func VerifyValue(index: UInt32): Unit {
        let id = arena.ValueIdAt(index)
        let row = arena.ReadValue(id)
        let (name, source) = arena.ValueNames(id)
        VerifyOptionalString(UInt64(name))
        VerifyOptionalString(UInt64(source))
        VerifyCommittedAnnotations(arena.ValueAnnotations(id))
        if (row.typeId != ARENA_INVALID_ID) { arena.Types().ReadType(row.typeId) }
        if (row.defExpr != ARENA_INVALID_ID) {
            ArenaRequire(ArenaValueTag(id) == ARENA_LOCAL && !arena.IsDeleted(row.defExpr) &&
                arena.ReadExpr(row.defExpr).result == id, "invalid arena value definition")
        }
        match (ArenaValueTag(id)) {
            case 1 =>
                VerifyArenaParameterDefault(arena, arena.ParameterDefaultValue(id))
            case 2 =>
                ArenaRequire(row.typeId == arena.Types().ReadConstant(row.meta).typeId,
                    "arena literal value and constant types differ")
            case 3 =>
                arena.Types().ReadGlobal(row.meta)
                ()
            case 4 =>
                arena.Types().ReadFunction(row.meta)
                ()
            case 5 =>
                ArenaRequire(arena.ReadBlock(row.meta).value == id, "invalid block value")
            case 6 =>
                ArenaRequire(arena.ReadGroup(row.meta).value == id, "invalid group value")
            case 0 => ()
            case _ => throw IllegalArgumentException("reserved arena value tag")
        }
        ArenaRequire((row.userLen == 0) == (row.singleUser == ARENA_INVALID_ID), "invalid first arena user")
        for (i in 0..Int64(row.userLen)) {
            let key = Pair(id, arena.User(id, UInt32(i)))
            let count = expectedUsers.get(key) ?? 0u32
            ArenaRequire(count > 0, "unexpected arena operand occurrence")
            if (count == 1) { expectedUsers.remove(key) }
            else { expectedUsers[key] = count - 1 }
        }
    }
}
