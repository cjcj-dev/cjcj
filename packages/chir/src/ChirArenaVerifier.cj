package cjcj::chir

import std.collection.*
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}

public class ChirArenaVerifier {
    public static func Verify(arena: ChirBodyReader): Unit {
        let state = ChirArenaVerification(arena)
        state.Run()
    }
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
        ArenaRequire(groups.size == Int64(arena.GroupCount()), "unreachable arena group")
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
        ArenaRequire(group.ownerExpr == owner && !visitedGroups[i], "invalid, shared or cyclic arena group")
        visitedGroups[i] = true
        groups.add(id)
    }

    private func VerifyGroup(id: GroupId): Unit {
        let row = arena.ReadGroup(id)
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
        VerifyShape(id, kind, first, count - first, payload, children)
        for (i in 0..Int64(children.len)) { QueueGroup(arena.IdAt(children, UInt32(i)), id) }
    }

    private func VerifyShape(id: ExprId, kind: ExprKind, operands: UInt32, successors: UInt32,
        payload: ArenaSpan, children: ArenaSpan): Unit {
        match (kind) {
            case ExprKind.GOTO =>
                ArenaRequire(operands == 0 && payload.len == 0, "invalid GOTO shape")
            case ExprKind.EXIT =>
                ArenaRequire(operands <= 1 && payload.len == 0, "invalid EXIT shape")
            case ExprKind.RAISE_EXCEPTION =>
                ArenaRequire(operands == 1 && payload.len == 0, "invalid RAISE_EXCEPTION shape")
            case ExprKind.BRANCH =>
                ArenaRequire(operands == 1, "BRANCH requires a condition")
                ArenaRequire(payload.len == 1 && IsSourceExpr(arena.WordAt(payload, 0)), "invalid BRANCH payload")
            case ExprKind.MULTIBRANCH =>
                ArenaRequire(operands == 1 && payload.len == successors &&
                    IsSourceExpr(arena.WordAt(payload, 0)), "invalid MULTIBRANCH selector or case payload")
            case ExprKind.TRY_APPLY | ExprKind.APPLY =>
                ArenaRequire(operands >= 1 && payload.len == 3, "invalid APPLY shape")
                VerifyTypeList(arena.WordAt(payload, 0))
                VerifyOptionalType(arena.WordAt(payload, 1))
                let superCall = arena.WordAt(payload, 2)
                ArenaRequire(superCall <= 1 && (kind == ExprKind.APPLY || superCall == 0), "invalid APPLY super-call bit")
            case ExprKind.TRY_INVOKE | ExprKind.TRY_INVOKESTATIC | ExprKind.INVOKE | ExprKind.INVOKESTATIC =>
                ArenaRequire(operands >= 2 && payload.len == 5 &&
                    ArenaValueTag(arena.Operand(id, 0)) == ARENA_FUNCTION, "invalid INVOKE shape")
                VerifyTypeList(arena.WordAt(payload, 0))
                VerifyOptionalType(arena.WordAt(payload, 1))
                VerifyOverflow(arena.WordAt(payload, 2))
                let hasOffset = arena.WordAt(payload, 3)
                ArenaRequire(hasOffset <= 1 && (hasOffset == 1 || arena.WordAt(payload, 4) == 0),
                    "invalid INVOKE virtual offset")
            case ExprKind.TRY_NEG | ExprKind.TRY_NUMERIC_CAST =>
                ArenaRequire(operands == 1 && payload.len == 1, "invalid unary TRY shape")
                VerifyOverflow(arena.WordAt(payload, 0))
            case ExprKind.TRY_ADD | ExprKind.TRY_SUB | ExprKind.TRY_MUL | ExprKind.TRY_DIV | ExprKind.TRY_MOD |
                ExprKind.TRY_EXP | ExprKind.TRY_LSHIFT | ExprKind.TRY_RSHIFT =>
                ArenaRequire(operands == 2 && payload.len == 1, "invalid binary TRY shape")
                VerifyOverflow(arena.WordAt(payload, 0))
            case ExprKind.TRY_ALLOCATE | ExprKind.TRY_RAW_ARRAY_ALLOCATE =>
                let expected = if (kind == ExprKind.TRY_ALLOCATE) { 0u32 } else { 1u32 }
                ArenaRequire(operands == expected && payload.len == 1, "invalid allocation TRY shape")
                arena.Types().ReadType(PayloadId(arena.WordAt(payload, 0)))
                ()
            case ExprKind.TRY_INTRINSIC =>
                ArenaRequire(payload.len == 2, "invalid TRY_INTRINSIC payload")
                VerifyTypeList(arena.WordAt(payload, 0))
                let intrinsic = arena.WordAt(payload, 1)
                ArenaRequire(intrinsic <= UInt64(UInt16.Max), "invalid arena intrinsic")
                ArenaIntrinsicKind(UInt16(intrinsic))
                ()
            case ExprKind.TRY_SPAWN =>
                ArenaRequire(operands >= 1 && operands <= 2 && payload.len == 1, "invalid TRY_SPAWN shape")
                let fn = PayloadId(arena.WordAt(payload, 0))
                if (fn != ARENA_INVALID_ID) { arena.Types().ReadFunction(fn) }
            case ExprKind.CONSTANT =>
                ArenaRequire(operands == 1 && payload.len == 0 &&
                    ArenaValueTag(arena.Operand(id, 0)) == ARENA_LITERAL, "invalid CONSTANT shape")
            case ExprKind.DEBUGEXPR =>
                ArenaRequire(operands == 1 && payload.len == 1, "invalid DEBUG shape")
                VerifyOptionalString(arena.WordAt(payload, 0))
            case ExprKind.LAMBDA =>
                ArenaRequire(children.len == 1 && payload.len == 9, "invalid LAMBDA shape")
                VerifyLambdaPayload(payload)
            case ExprKind.FORIN_RANGE | ExprKind.FORIN_ITER | ExprKind.FORIN_CLOSED_RANGE =>
                ArenaRequire(operands == 2 && children.len == 3 && payload.len == 0, "invalid FORIN shape")
            case ExprKind.EXCLAVE =>
                ArenaRequire(operands == 0 && children.len == 1 && payload.len == 0, "invalid EXCLAVE shape")
            case _ => ()
        }
        ArenaRequire(children.len == 0 || kind == ExprKind.LAMBDA || kind == ExprKind.EXCLAVE ||
            kind == ExprKind.FORIN_RANGE || kind == ExprKind.FORIN_ITER || kind == ExprKind.FORIN_CLOSED_RANGE,
            "unexpected owned arena groups")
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
        let params = ArenaSpan.Unpack(arena.WordAt(payload, 7))
        for (i in 0..Int64(params.len)) {
            VerifyTaggedPayloadValue(arena.IdAt(params, UInt32(i)), ARENA_PARAMETER)
        }
        let result = PayloadId(arena.WordAt(payload, 8))
        if (result != ARENA_INVALID_ID) { VerifyTaggedPayloadValue(result, ARENA_LOCAL) }
    }

    private func VerifyValue(index: UInt32): Unit {
        let id = arena.ValueIdAt(index)
        let row = arena.ReadValue(id)
        if (row.typeId != ARENA_INVALID_ID) { arena.Types().ReadType(row.typeId) }
        if (row.defExpr != ARENA_INVALID_ID) {
            ArenaRequire(ArenaValueTag(id) == ARENA_LOCAL && !arena.IsDeleted(row.defExpr) &&
                arena.ReadExpr(row.defExpr).result == id, "invalid arena value definition")
        }
        match (ArenaValueTag(id)) {
            case 1 =>
                let helper = arena.ParameterDefaultValue(id)
                if (helper != ARENA_INVALID_ID) { arena.ReadValue(helper) }
            case 2 =>
                arena.Types().ReadConstant(row.meta)
                ()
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
