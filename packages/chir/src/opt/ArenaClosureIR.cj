package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*

extend ArenaClosureConversionPass {
    func Users(body: ChirBodyReader, value: ValId): Array<ExprId> {
        let seen = HashSet<ExprId>()
        let result = ArrayList<ExprId>()
        for (i in 0..body.ReadValue(value).userLen) {
            let user = body.User(value, i)
            if (seen.contains(user)) { continue }
            seen.add(user)
            result.add(user)
        }
        return result.toArray()
    }

    func ReplaceOperands(body: ChirFuncArena, expr: ExprId, from: ValId, to: ValId, start!: UInt32 = 0): Unit {
        for (i in start..body.FirstSuccessor(expr)) {
            if (body.Operand(expr, i) == from) { body.ReplaceOperand(expr, i, to) }
        }
    }

    func ValueType(body: ChirBodyReader, value: ValId): ChirTypeId { body.ReadValue(value).typeId }

    func FuncRef(body: ChirFuncArena, id: FuncId): ValId {
        return body.CreateValue(ARENA_FUNCTION, types.ReadFunction(id).signature, meta: id)
    }

    func Operands(body: ChirBodyReader, expr: ExprId, start!: UInt32 = 0): Array<ValId> {
        return Array<ValId>(Int64(body.OperandCount(expr) - start), { i => body.Operand(expr, start + UInt32(i)) })
    }

    func Words(body: ChirBodyReader, expr: ExprId): Array<UInt64> {
        let span = body.Payload(expr)
        return Array<UInt64>(Int64(span.len), { i => body.WordAt(span, UInt32(i)) })
    }

    func Word(body: ChirBodyReader, expr: ExprId, index: UInt32): UInt64 {
        body.WordAt(body.Payload(expr), index)
    }

    func Insert(body: ChirFuncArena, block: BlockId, before: ExprId, kind: ExprKind, operands: Array<ValId>,
        ty!: ChirTypeId = ARENA_INVALID_ID, payload!: Array<UInt64> = [], loc!: UInt64 = 0,
        valueMeta!: UInt32 = ARENA_INVALID_ID): ValId {
        EnsureUnfrozen(body)
        let resultType = if (ty == ARENA_INVALID_ID &&
            (kind == ExprKind.STORE || kind == ExprKind.STORE_ELEMENT_REF)) { unit } else { ty }
        let result = if (resultType == ARENA_INVALID_ID) { ARENA_INVALID_ID }
            else { body.CreateValue(ARENA_LOCAL, resultType, meta: valueMeta) }
        if (before == ARENA_INVALID_ID) {
            body.AppendExpr(block, kind, operands, result: result, payload: payload, loc: loc)
        } else {
            body.InsertBefore(before, kind, operands, result: result, payload: payload, loc: loc)
        }
        return result
    }

    func Rewrite(body: ChirFuncArena, expr: ExprId, kind: ExprKind, operands: Array<ValId>,
        payload: Array<UInt64>): ExprId {
        EnsureUnfrozen(body)
        let row = body.ReadExpr(expr)
        let link = body.ReadLink(expr)
        let (low, high) = body.ExprAttributes(expr)
        let span = body.ExprAnnotations(expr)
        let annotations = Array<ArenaAnnotationSlot>(Int64(span.len), { i => body.ReadAnnotation(span, UInt32(i)) })
        let result = if (row.result == ARENA_INVALID_ID) { ARENA_INVALID_ID } else {
            let old = row.result
            let replacement = body.CreateValue(ARENA_LOCAL, ValueType(body, old), meta: body.ReadValue(old).meta)
            let (name, source) = body.ValueNames(old)
            let (attrs, extraAttrs) = body.ValueAttributes(old)
            body.SetValueMetadata(replacement, ValueType(body, old), attrs, extraAttrs,
                name: name, sourceName: source, loc: body.ValueLocation(old))
            let extra = body.ValueAnnotations(old)
            if (extra.len != 0) {
                body.SetValueAnnotations(replacement,
                    Array<ArenaAnnotationSlot>(Int64(extra.len), { i => body.ReadAnnotation(extra, UInt32(i)) }))
            }
            let group = body.ReadBlock(link.parent).group
            let groupRow = body.ReadGroup(group)
            if (groupRow.returnValue == old) {
                body.SetGroupParameters(group, Ids(body, ArenaSpan(start: groupRow.paramStart, len: groupRow.paramLen)),
                    returnValue: replacement)
            }
            body.ReplaceUses(old, replacement)
            replacement
        }
        body.RemoveExpr(expr)
        let replacement = if (link.next == ARENA_INVALID_ID) {
            body.AppendExpr(link.parent, kind, operands, result: result, payload: payload, loc: row.packedLoc)
        } else { body.InsertBefore(link.next, kind, operands, result: result, payload: payload, loc: row.packedLoc) }
        if (low != 0 || high != 0) { body.SetExprAttributes(replacement, low, high) }
        if (annotations.size != 0) { body.SetExprAnnotations(replacement, annotations) }
        return replacement
    }

    func Groups(body: ChirBodyReader, group: GroupId, all: ArrayList<GroupId>): Unit {
        all.add(group)
        for (expr in Expressions(body, group)) {
            for (child in Ids(body, body.OwnedGroups(expr))) { Groups(body, child, all) }
        }
    }

    func Blocks(body: ChirBodyReader, group: GroupId): Array<BlockId> {
        let row = body.ReadGroup(group)
        return Ids(body, ArenaSpan(start: row.blockStart, len: row.blockLen))
    }

    func Expressions(body: ChirBodyReader, group: GroupId): Array<ExprId> {
        let result = ArrayList<ExprId>()
        for (block in Blocks(body, group)) {
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                result.add(expr)
                expr = body.ReadLink(expr).next
            }
        }
        return result.toArray()
    }

    func NewBody(fn: FuncId): (ChirFuncArena, GroupId, BlockId) {
        let body = ChirFuncArena(types, functionId: fn)
        let root = body.CreateGroup()
        body.SetRootGroup(root)
        let entry = body.CreateBlock(root)
        body.SetGroupEntry(root, entry)
        return (body, root, entry)
    }
}
