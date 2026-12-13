package cjcj::chir.opt

import cjcj::chir.*
import std.collection.{ArrayList, HashSet}

// Entry-block construction executes once, before all projections, even when
// the projections themselves are inside loops. Keep the allocation and fill
// of managed storage (and their exceptions) intact.
func ArenaForwardPrivateFields(body: ChirFuncArena): Int64 {
    let entry = body.ReadGroup(body.RootGroup()).entry
    if (entry == ARENA_INVALID_ID || body.ReadBlock(entry).predLen != 0) { return 0 }
    var expr = body.ReadBlock(entry).firstExpr
    let loads = ArrayList<ExprId>(0)
    let fills = ArrayList<ExprId>(0)
    while (expr != ARENA_INVALID_ID) {
        let kind = ArenaKind(body, expr)
        if (kind == ExprKind.LOAD && body.OperandCount(expr) == 1) {
            let slot = body.ReadValue(body.Operand(expr, 0)).defExpr
            if (slot != ARENA_INVALID_ID && ArenaKind(body, slot) == ExprKind.ALLOCATE &&
                ArenaOptKind(body.Types(), ArenaPayloadType(body, slot), TypeKind.TYPE_STRUCT)) {
                loads.add(expr)
            }
        } else if (kind == ExprKind.RAW_ARRAY_INIT_BY_VALUE) {
            fills.add(expr)
        }
        expr = body.ReadLink(expr).next
    }
    if (loads.isEmpty() && fills.isEmpty()) { return 0 }
    let protectedValues = ArenaOptProtectedValues(body)
    var changed = 0i64
    for (load in loads) {
        if (PromoteFields(body, load, protectedValues)) { changed++ }
    }
    for (fill in fills) { changed += ForwardFill(body, fill, protectedValues) }
    return changed
}

private func CanForward(types: ChirTypeReader, ty: ChirTypeId): Bool {
    if (ArenaIsScalarType(types, ty)) { return true }
    if (!ArenaOptKind(types, ty, TypeKind.TYPE_REFTYPE)) { return false }
    let base = types.TypeArgument(ty, 0)
    return ArenaOptKind(types, base, TypeKind.TYPE_CLASS) || ArenaOptKind(types, base, TypeKind.TYPE_RAWARRAY)
}

private func Discardable(body: ChirFuncArena, expr: ExprId, protectedValues: HashSet<ValId>): Bool {
    let value = body.ReadExpr(expr).result
    return value == ARENA_INVALID_ID || (body.ReadValue(value).userLen == 0 && !protectedValues.contains(value))
}

// Account for every use of the slot between allocation and load. Any
// outstanding use is an escape, a later write or another snapshot.
private func CollectInitializer(body: ChirFuncArena, slot: ValId, load: ExprId, fields: Array<ValId>,
    protectedValues: HashSet<ValId>): Bool {
    var uses = 1u32
    var expr = body.ReadLink(body.ReadValue(slot).defExpr).next
    // Bound the scan even in very large basic blocks.
    for (_ in 0..64) {
        if (expr == load || expr == ARENA_INVALID_ID) { break }
        let kind = ArenaKind(body, expr)
        if (kind == ExprKind.STORE_ELEMENT_REF && body.Operand(expr, 1) == slot) {
            let path = body.Payload(expr)
            if (path.len != 1 || body.Operand(expr, 0) == slot || !Discardable(body, expr, protectedValues)) {
                return false
            }
            let index = body.WordAt(path, 0)
            if (index >= UInt64(fields.size)) { return false }
            fields[Int64(index)] = body.Operand(expr, 0)
            uses++
        } else if (kind == ExprKind.DEBUGEXPR && body.OperandCount(expr) == 1 &&
            body.Operand(expr, 0) == slot && Discardable(body, expr, protectedValues)) {
            uses++
        }
        expr = body.ReadLink(expr).next
    }
    return expr == load && uses == body.ReadValue(slot).userLen
}

private func PromoteFields(body: ChirFuncArena, load: ExprId, protectedValues: HashSet<ValId>): Bool {
    let slot = body.Operand(load, 0)
    let value = body.ReadExpr(load).result
    if (value == ARENA_INVALID_ID || protectedValues.contains(slot) || protectedValues.contains(value)) { return false }
    let allocation = body.ReadValue(slot).defExpr
    let ty = ArenaPayloadType(body, allocation)
    let def = body.Types().ReadType(ty).defId
    if (def == ARENA_INVALID_ID || body.ReadValue(value).typeId != ty) { return false }
    let record = body.Types().ReadDefinition(def)
    if (record.isCStruct || record.members.len == 0 || record.members.len > 16) { return false }
    let fields = Array<ValId>(Int64(record.members.len), repeat: ARENA_INVALID_ID)
    if (!CollectInitializer(body, slot, load, fields, protectedValues)) { return false }
    for (i in 0..body.ReadValue(value).userLen) {
        let user = body.User(value, i)
        if (body.ReadBlock(body.ReadLink(user).parent).group != body.RootGroup()) { return false }
        if (ArenaKind(body, user) == ExprKind.DEBUGEXPR && Discardable(body, user, protectedValues)) { continue }
        if (ArenaKind(body, user) != ExprKind.FIELD || body.Payload(user).len != 1) { return false }
        let index = body.WordAt(body.Payload(user), 0)
        let result = body.ReadExpr(user).result
        if (index >= UInt64(fields.size) || result == ARENA_INVALID_ID || protectedValues.contains(result)) { return false }
        let source = fields[Int64(index)]
        let fieldType = body.ReadValue(result).typeId
        if (source == ARENA_INVALID_ID || body.ReadValue(source).typeId != fieldType ||
            !CanForward(body.Types(), fieldType)) { return false }
    }
    while (body.ReadValue(value).userLen != 0) {
        let user = body.User(value, 0)
        if (ArenaKind(body, user) == ExprKind.FIELD) {
            let index = Int64(body.WordAt(body.Payload(user), 0))
            body.ReplaceUses(body.ReadExpr(user).result, fields[index])
        }
        body.RemoveExpr(user)
    }
    body.RemoveExpr(load)
    while (body.ReadValue(slot).userLen != 0) { body.RemoveExpr(body.User(slot, 0)) }
    body.RemoveExpr(allocation)
    return true
}

private func ForwardFill(body: ChirFuncArena, fill: ExprId, protectedValues: HashSet<ValId>): Int64 {
    let raw = body.Operand(fill, 0)
    let element = body.Operand(fill, 2)
    let ty = body.ReadValue(element).typeId
    if (protectedValues.contains(raw) || !Discardable(body, fill, protectedValues) || !CanForward(body.Types(), ty) ||
        !ArenaIsFreshArrayFill(body, fill, raw, body.Operand(fill, 1))) { return 0 }
    // The bounds branch belongs to the caller and remains in place. Any
    // reference, write, second fill or escape invalidates the entire proof.
    let reads = ArrayList<ExprId>(0)
    for (i in 0..body.ReadValue(raw).userLen) {
        let user = body.User(raw, i)
        if (user == fill) { continue }
        if (body.ReadBlock(body.ReadLink(user).parent).group != body.RootGroup() ||
            ArenaKind(body, user) != ExprKind.INTRINSIC || body.OperandCount(user) != 2 ||
            ArenaPayloadIntrinsic(body, user) != IntrinsicKind.ARRAY_GET_UNCHECKED ||
            body.Operand(user, 0) != raw) { return 0 }
        let result = body.ReadExpr(user).result
        if (result == ARENA_INVALID_ID || body.ReadValue(result).typeId != ty || protectedValues.contains(result)) {
            return 0
        }
        reads.add(user)
    }
    for (read in reads) {
        body.ReplaceUses(body.ReadExpr(read).result, element)
        body.RemoveExpr(read)
    }
    return reads.size
}
