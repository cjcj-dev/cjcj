package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.OverflowStrategy

func ArenaAnnotationBits(body: ChirBodyReader, span: ArenaSpan, kind: UInt8): UInt64 {
    for (i in 0u32..span.len) {
        let annotation = body.ReadAnnotation(span, i)
        if (annotation.kind == kind && annotation.present) { return annotation.bits }
    }
    return 0
}

private func ArenaDeadIfUnused(body: ChirBodyReader, expr: ExprId): Bool {
    let kind = ArenaExprKind(body.ReadExpr(expr).kind)
    match (kind) {
        case ExprKind.CONSTANT | ExprKind.TUPLE | ExprKind.FIELD | ExprKind.VARRAY | ExprKind.LAMBDA |
            ExprKind.GET_ELEMENT_REF | ExprKind.NOT | ExprKind.BITNOT |
            ExprKind.BITAND | ExprKind.BITOR | ExprKind.BITXOR | ExprKind.AND | ExprKind.OR |
            ExprKind.LT | ExprKind.LE | ExprKind.GT | ExprKind.GE | ExprKind.EQUAL | ExprKind.NOTEQUAL => true
        case ExprKind.LOAD =>
            // Field and external addresses may require a volatile or weak runtime read.
            let def = body.ReadValue(body.Operand(expr, 0)).defExpr
            if (def == ARENA_INVALID_ID) { return false }
            let producer = ArenaExprKind(body.ReadExpr(def).kind)
            producer == ExprKind.ALLOCATE || producer == ExprKind.TRY_ALLOCATE
        case ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.EXP | ExprKind.NEG =>
            let strategy = ArenaStrategy(body, expr)
            strategy == OverflowStrategy.WRAPPING || strategy == OverflowStrategy.SATURATING ||
                ArenaAnnotationBits(body, body.ExprAnnotations(expr), CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO) != 0
        case ExprKind.DIV | ExprKind.MOD =>
            ArenaAnnotationBits(body, body.ExprAnnotations(expr), CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO) != 0
        case ExprKind.NUMERIC_CAST =>
            // A Rune conversion can check the Unicode range independently of NEVER_OVERFLOW_INFO.
            let result = body.ReadExpr(expr).result
            result != ARENA_INVALID_ID &&
                ArenaAnnotationBits(body, body.ExprAnnotations(expr), CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO) != 0 &&
                !IsRune(body.Types(), body.ReadValue(result).typeId)
        case _ => false
    }
}

private class ArenaLiveCode {
    let body: ChirFuncArena
    let blocks: Array<UInt64>
    let groups: Array<UInt64>
    let values: Array<UInt64>
    let instructions: Array<UInt64>
    private let queue: Array<BlockId>
    private let definitions: Array<ExprId>
    private var queued: Int64 = 0
    private var marked: Int64 = 0

    init(body: ChirFuncArena) {
        this.body = body
        blocks = Array<UInt64>(ArenaWords(body.BlockCount()), repeat: 0)
        groups = Array<UInt64>(ArenaWords(body.GroupCount()), repeat: 0)
        values = Array<UInt64>(ArenaWords(body.ValueCount()), repeat: 0)
        instructions = Array<UInt64>(ArenaWords(body.ExprCount()), repeat: 0)
        queue = Array<BlockId>(Int64(body.BlockCount()), repeat: 0)
        definitions = Array<ExprId>(Int64(body.ExprCount()), repeat: 0)
    }

    private func Block(id: BlockId): Unit {
        if (id == ARENA_INVALID_ID || ArenaBit(blocks, id)) { return }
        ArenaSetBit(blocks, id, true)
        queue[queued] = id
        queued++
    }

    private func Expr(id: ExprId): Unit {
        if (id == ARENA_INVALID_ID || ArenaBit(instructions, id)) { return }
        ArenaSetBit(instructions, id, true)
        definitions[marked] = id
        marked++
        Block(body.ReadLink(id).parent)
    }

    private func Group(id: GroupId): Unit {
        if (id == ARENA_INVALID_ID || ArenaBit(groups, id)) { return }
        ArenaSetBit(groups, id, true)
        let row = body.ReadGroup(id)
        Expr(row.ownerExpr)
        Block(row.entry)
        Value(row.returnValue)
    }

    private func Value(id: ValId): Unit {
        if (id == ARENA_INVALID_ID || ArenaBit(values, ArenaValueIndex(id))) { return }
        ArenaSetBit(values, ArenaValueIndex(id), true)
        let row = body.ReadValue(id)
        if (ArenaValueTag(id) == ARENA_BLOCK) { Block(row.meta) }
        else if (ArenaValueTag(id) == ARENA_GROUP) { Group(row.meta) }
        else { Expr(row.defExpr) }
    }

    func Mark(): Unit {
        Group(body.RootGroup())
        // Default helpers are referenced by parameter metadata outside operand lists.
        for (i in 0u32..body.ValueCount()) {
            let id = body.ValueIdAt(i)
            if (ArenaValueTag(id) == ARENA_PARAMETER) { Value(body.ParameterDefaultValue(id)) }
        }
        var b: Int64 = 0
        var e: Int64 = 0
        while (b < queued || e < marked) {
            while (b < queued) {
                let block = body.ReadBlock(queue[b])
                b++
                Group(block.group)
                var expr = block.firstExpr
                while (expr != ARENA_INVALID_ID) {
                    if (!ArenaDeadIfUnused(body, expr)) { Expr(expr) }
                    expr = body.ReadLink(expr).next
                }
            }
            while (e < marked) {
                let expr = definitions[e]
                e++
                for (i in 0u32..body.OperandCount(expr)) { Value(body.Operand(expr, i)) }
                let children = body.OwnedGroups(expr)
                for (i in 0u32..children.len) { Group(body.IdAt(children, i)) }
                if (ArenaExprKind(body.ReadExpr(expr).kind) == ExprKind.LAMBDA) {
                    Expr(ArenaLambdaPayload(body, body.Payload(expr)).genericDecl)
                }
            }
        }
    }

    func Sweep(): Int64 {
        var removed: Int64 = 0
        // Removing the last use schedules its dead producer. Reuse the mark
        // stack now that liveness is final, including for cross-block chains.
        let users = Array<UInt32>(Int64(body.ValueCount()), { i => body.ReadValue(body.ValueIdAt(UInt32(i))).userLen })
        marked = 0
        for (i in 0u32..body.ExprCount()) {
            if (body.IsDeleted(i) || ArenaBit(instructions, i)) { continue }
            if (body.OwnedGroups(i).len != 0) { body.SetOwnedGroups(i, []) }
            let result = body.ReadExpr(i).result
            if (result == ARENA_INVALID_ID || users[Int64(ArenaValueIndex(result))] == 0) {
                definitions[marked] = i
                marked++
            }
        }
        var head: Int64 = 0
        while (head < marked) {
            let id = definitions[head]
            head++
            for (i in 0u32..body.FirstSuccessor(id)) {
                let operand = body.Operand(id, i)
                let index = Int64(ArenaValueIndex(operand))
                users[index]--
                let def = body.ReadValue(operand).defExpr
                if (users[index] == 0 && def != ARENA_INVALID_ID && !ArenaBit(instructions, def)) {
                    definitions[marked] = def
                    marked++
                }
            }
            body.RemoveExpr(id)
            removed++
        }
        // Only dead definition cycles and their operands can remain. Disconnect
        // their internal uses before removing the rows.
        for (i in 0u32..body.ExprCount()) {
            if (body.IsDeleted(i) || ArenaBit(instructions, i)) { continue }
            let result = body.ReadExpr(i).result
            if (result != ARENA_INVALID_ID && body.ReadValue(result).userLen != 0) {
                let placeholder = body.CreateValue(ARENA_LOCAL, body.ReadValue(result).typeId)
                body.ReplaceUses(result, placeholder)
            }
        }
        for (i in 0u32..body.ExprCount()) {
            if (!body.IsDeleted(i) && !ArenaBit(instructions, i)) {
                body.RemoveExpr(i)
                removed++
            }
        }
        for (i in 0u32..body.BlockCount()) {
            if (body.ReadBlock(i).group != ARENA_INVALID_ID && !ArenaBit(blocks, i)) {
                body.RemoveBlock(i)
                removed++
            }
        }
        for (i in 0u32..body.GroupCount()) {
            if ((body.ReadGroup(i).flags & ARENA_GROUP_FLAG_DELETED) == 0 && !ArenaBit(groups, i)) {
                body.RemoveGroup(i)
                removed++
            }
        }
        return removed
    }
}

public class ArenaCFGSimplify {
    public static func RunDCE(body: ChirFuncArena): Int64 {
        let live = ArenaLiveCode(body)
        live.Mark()
        let count = live.Sweep()
        if (ChirArenaVerifier.ShouldVerifyByDefault()) { ChirArenaVerifier.Verify(body) }
        return count
    }

    public static func RunMergeBlocks(body: ChirFuncArena): Int64 {
        var merged: Int64 = 0
        for (pred in 0u32..body.BlockCount()) {
            while (true) {
                let term = body.ReadBlock(pred).lastExpr
                if (term == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(term).kind) != ExprKind.GOTO) { break }
                let target = ArenaTarget(body, term, 0)
                let row = body.ReadBlock(target)
                let group = body.ReadGroup(row.group)
                let attr = AttributeInfoBits(body.ReadValue(row.value).attrBits)
                let result = body.ReadExpr(term).result
                if (target == pred || row.predLen != 1 || target == group.entry || row.flags != 0 ||
                    attr.Test(Attribute.UNREACHABLE) || attr.Test(Attribute.MATCH_PATTERN) ||
                    (result != ARENA_INVALID_ID && (result == group.returnValue || body.ReadValue(result).userLen != 0))) { break }
                PreserveSkipCheck(body, pred, term, row.value)
                body.RemoveExpr(term)
                var expr = row.firstExpr
                while (expr != ARENA_INVALID_ID) {
                    let next = body.ReadLink(expr).next
                    body.MoveExpr(expr, pred)
                    expr = next
                }
                body.RemoveBlock(target)
                merged++
            }
        }
        if (ChirArenaVerifier.ShouldVerifyByDefault()) { ChirArenaVerifier.Verify(body) }
        return merged
    }
    static func PreserveSkipCheck(body: ChirFuncArena, pred: BlockId, term: ExprId, target: ValId): Unit {
        let value = body.ReadBlock(pred).value
        let span = body.ValueAnnotations(value)
        let tag = CHIRFB_ANNOTATION_SKIP_CHECK
        if (ArenaAnnotationBits(body, span, tag) != 0) { return }
        var bits = ArenaAnnotationBits(body, body.ExprAnnotations(term), tag)
        if (bits == 0) { bits = ArenaAnnotationBits(body, body.ValueAnnotations(target), tag) }
        if (bits == 0) { return }
        var index = span.len
        for (i in 0u32..span.len) {
            if (body.ReadAnnotation(span, i).kind == tag) { index = i; break }
        }
        let count = Int64(span.len) + (if (index == span.len) { 1 } else { 0 })
        let position = Int64(index)
        let replacement = ArenaAnnotationSlot(tag, bits)
        body.SetValueAnnotations(value, Array<ArenaAnnotationSlot>(count, { i =>
            if (i == position) { replacement } else { body.ReadAnnotation(span, UInt32(i)) }
        }))
    }

}
