package cjcj::chir.opt

import cjcj::chir.*
import std.collection.{HashMap, HashSet}
import cjcj::utils.OverflowStrategy

// Partial inlining for divide-and-conquer recursion. Test the base case
// after argument evaluation and keep the original call on the recursive edge.
func ArenaInlineRecursiveBaseCase(body: ChirFuncArena, fn: FuncSlot): Int64 {
    let types = body.Types()
    let root = body.RootGroup()
    if (root == ARENA_INVALID_ID || body.GroupCount() != 1 || fn.genericParams.len != 0 ||
        fn.genericDecl != ARENA_INVALID_ID || ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.IMPORTED) ||
        ArenaIsGenericOrThisType(types, fn.signature)) { return 0 }
    let group = body.ReadGroup(root)
    if (group.entry == ARENA_INVALID_ID || group.returnValue == ARENA_INVALID_ID ||
        types.ReadType(fn.signature).argLen != group.paramLen + 1) { return 0 }
    let ret = ArenaFuncResult(types, fn.signature)
    let unit = ArenaOptKind(types, ret, TypeKind.TYPE_UNIT)
    let params = ArenaOptParameters(body, group)
    if (!unit) {
        if (fn.owner != ARENA_INVALID_ID || fn.kind != UInt8(FuncKindIndex(FuncKind.DEFAULT)) ||
            fn.linkage == UInt8(CHIRFB_LINKAGE_EXTERNAL_WEAK) || ArenaNumber(types.ReadType(ret).kind).width <= 1 ||
            params.size > 8) { return 0 }
        for (p in params) { if (ArenaNumberFor(body, p).width <= 1) { return 0 } }
    }
    let compare = BaseCaseComparison(body, group, ret) ?? return 0
    let left = body.Operand(compare, 0)
    let right = body.Operand(compare, 1)
    let index = params.indexOf(left) ?? return 0
    let other = params.indexOf(right)
    if (ArenaValueTag(right) == ARENA_PARAMETER && other.isNone()) { return 0 }
    let branch = body.ReadBlock(group.entry).lastExpr
    let base = body.ReadValue(body.Operand(branch, 1)).meta
    if (unit) {
        if (other.isSome() || !TrivialUnitExit(body, base, group.returnValue)) { return 0 }
    } else if (!SimpleIntegerExit(body, base, group.returnValue, params)) { return 0 }
    let protectedValues = ArenaOptProtectedValues(body)
    var changed = 0i64
    for (call in 0..body.ExprCount()) {
        if (body.IsDeleted(call) || ArenaKind(body, call) != ExprKind.APPLY ||
            body.OperandCount(call) != group.paramLen + 1) { continue }
        let target = body.Operand(call, 0)
        if (ArenaValueTag(target) != ARENA_FUNCTION || body.ReadValue(target).meta != body.FunctionId()) { continue }
        let result = body.ReadExpr(call).result
        if (result == ARENA_INVALID_ID || protectedValues.contains(result)) { continue }
        let value = body.ReadValue(result)
        if (value.typeId != ret || (value.userLen == 0) != unit) { continue }
        let lhs = body.Operand(call, UInt32(index) + 1)
        let rhs = if (let Some(i) <- other) { body.Operand(call, UInt32(i) + 1) } else { right }
        if (lhs == left && rhs == right) { continue }
        if (unit) {
            if (body.ReadValue(lhs).typeId != body.ReadValue(left).typeId) { continue }
        } else if (!ExactIntegerArguments(body, call, params)) { continue }
        GuardRecursiveCall(body, call, compare, lhs, rhs, if (unit) { ARENA_INVALID_ID } else { base }, params)
        changed++
        // Each integer site adds three blocks, including the result merge.
        if (!unit && changed == 8) { break }
    }
    return changed
}

private func BaseCaseComparison(body: ChirFuncArena, group: GroupSlot, resultType: ChirTypeId): Option<ExprId> {
    let entry = body.ReadBlock(group.entry)
    let branch = entry.lastExpr
    if (entry.predLen != 0 || branch == ARENA_INVALID_ID || ArenaKind(body, branch) != ExprKind.BRANCH) { return None }
    let condition = body.Operand(branch, 0)
    let compare = body.ReadValue(condition).defExpr
    if (compare == ARENA_INVALID_ID || body.ReadLink(compare).parent != group.entry ||
        !ArenaCompare(ArenaKind(body, compare))) { return None }
    let param = body.Operand(compare, 0)
    let limit = body.Operand(compare, 1)
    let constant = body.ReadValue(limit).defExpr
    if (ArenaValueTag(limit) != ARENA_PARAMETER && (constant == ARENA_INVALID_ID ||
        body.ReadLink(constant).parent != group.entry || ArenaKind(body, constant) != ExprKind.CONSTANT)) {
        return None
    }
    if (ArenaNumberFor(body, param).width == 0 || body.ReadValue(param).typeId != body.ReadValue(limit).typeId) {
        return None
    }
    let ret = body.ReadValue(group.returnValue).defExpr
    if (ret == ARENA_INVALID_ID || ArenaKind(body, ret) != ExprKind.ALLOCATE ||
        body.ReadLink(ret).parent != group.entry || ArenaPayloadType(body, ret) != resultType) { return None }
    var expr = entry.firstExpr
    while (expr != branch) {
        if (expr != ret && expr != constant && expr != compare && ArenaKind(body, expr) != ExprKind.DEBUGEXPR) {
            return None
        }
        expr = body.ReadLink(expr).next
    }
    return Some(compare)
}

private func ExactIntegerArguments(body: ChirFuncArena, call: ExprId, params: Array<ValId>): Bool {
    for (i in 0..params.size) {
        let arg = body.Operand(call, UInt32(i) + 1)
        if (ArenaValueTag(arg) > ARENA_LITERAL || body.ReadValue(arg).typeId != body.ReadValue(params[i]).typeId) {
            return false
        }
    }
    return true
}

// Accept only straight-line integer expressions over parameters and literals.
// In particular, never copy a load, a call or a potentially throwing operation.
private func SimpleIntegerExit(body: ChirFuncArena, base: BlockId, slot: ValId, params: Array<ValId>): Bool {
    let block = body.ReadBlock(base)
    if (block.exprCount > 6 || (block.flags & ARENA_LANDING_PAD) != 0) { return false }
    let available = HashSet<ValId>(params)
    var expr = block.firstExpr
    while (expr != ARENA_INVALID_ID) {
        let next = body.ReadLink(expr).next
        match (ArenaKind(body, expr)) {
            case ExprKind.CONSTANT =>
                let operand = body.Operand(expr, 0)
                if (ArenaValueTag(operand) != ARENA_LITERAL) { return false }
                let literal = body.Types().ReadConstant(body.ReadValue(operand).meta)
                if (literal.kind != UInt8(LiteralKindIndex(LiteralKind.INT))) { return false }
            case ExprKind.ADD | ExprKind.SUB | ExprKind.MUL =>
                if (ArenaOverflow(body, expr) != OverflowStrategy.WRAPPING ||
                    !available.contains(body.Operand(expr, 0)) || !available.contains(body.Operand(expr, 1))) {
                    return false
                }
            case ExprKind.STORE =>
                return body.Operand(expr, 1) == slot && available.contains(body.Operand(expr, 0)) &&
                    next != ARENA_INVALID_ID && ArenaKind(body, next) == ExprKind.EXIT && body.OperandCount(next) == 0
            case _ => return false
        }
        let result = body.ReadExpr(expr).result
        if (ArenaNumberFor(body, result).width <= 1) { return false }
        available.add(result)
        expr = next
    }
    return false
}

private func TrivialUnitExit(body: ChirFuncArena, block: BlockId, slot: ValId): Bool {
    var expr = body.ReadBlock(block).firstExpr
    while (expr != ARENA_INVALID_ID) {
        match (ArenaKind(body, expr)) {
            case ExprKind.DEBUGEXPR => ()
            case ExprKind.CONSTANT =>
                let value = body.ReadExpr(expr).result
                if (value == ARENA_INVALID_ID || !ArenaOptKind(body.Types(), body.ReadValue(value).typeId,
                    TypeKind.TYPE_UNIT)) { return false }
            case ExprKind.STORE => if (body.Operand(expr, 1) != slot) { return false }
            case ExprKind.EXIT => return true
            case _ => return false
        }
        expr = body.ReadLink(expr).next
    }
    return false
}

private func GuardRecursiveCall(body: ChirFuncArena, call: ExprId, compare: ExprId, lhs: ValId, rhs: ValId,
    base: BlockId, params: Array<ValId>): Unit {
    body.Unfreeze()
    let block = body.ReadLink(call).parent
    let recurse = body.CreateBlock(body.RootGroup())
    let join = body.CreateBlock(body.RootGroup())
    let loc = body.ReadExpr(call).packedLoc
    // Leave evaluation of every argument in the original block.
    while (body.ReadLink(call).next != ARENA_INVALID_ID) { body.MoveExpr(body.ReadLink(call).next, join) }
    body.MoveExpr(call, recurse)
    var fast = join
    if (base != ARENA_INVALID_ID) {
        fast = body.CreateBlock(body.RootGroup())
        let group = body.ReadGroup(body.RootGroup())
        let result = body.ReadExpr(call).result
        let ty = body.ReadValue(result).typeId
        // Each site has a private merge slot. Both predecessors initialize it
        // before any use, including when a later call consumes this result.
        let slot = body.CreateValue(ARENA_LOCAL, body.ReadValue(group.returnValue).typeId)
        body.InsertBefore(body.ReadBlock(group.entry).lastExpr, ExprKind.ALLOCATE, [], result: slot,
            payload: [UInt64(ty)], loc: loc)
        let value = CopyIntegerBase(body, call, base, fast, params)
        body.AppendExpr(fast, ExprKind.STORE, [value, slot], loc: loc)
        body.AppendExpr(fast, ExprKind.GOTO, [body.ReadBlock(join).value], loc: loc)
        let merged = body.CreateValue(ARENA_LOCAL, ty)
        body.InsertBefore(body.ReadBlock(join).firstExpr, ExprKind.LOAD, [slot], result: merged, loc: loc)
        body.ReplaceUses(result, merged)
        body.AppendExpr(recurse, ExprKind.STORE, [result, slot], loc: loc)
    }
    body.AppendExpr(recurse, ExprKind.GOTO, [body.ReadBlock(join).value], loc: loc)
    let test = body.CreateValue(ARENA_LOCAL, body.ReadValue(body.ReadExpr(compare).result).typeId)
    body.AppendExpr(block, ArenaKind(body, compare), [lhs, rhs], result: test,
        payload: ArenaOptWords(body, compare), loc: loc)
    body.AppendExpr(block, ExprKind.BRANCH, [test, body.ReadBlock(fast).value, body.ReadBlock(recurse).value],
        payload: [0u64], loc: loc)
}

private func CopyIntegerBase(body: ChirFuncArena, call: ExprId, base: BlockId, fast: BlockId,
    params: Array<ValId>): ValId {
    let values = HashMap<ValId, ValId>()
    for (i in 0..params.size) { values[params[i]] = body.Operand(call, UInt32(i) + 1) }
    var expr = body.ReadBlock(base).firstExpr
    while (ArenaKind(body, expr) != ExprKind.STORE) {
        let kind = ArenaKind(body, expr)
        let operands = if (kind == ExprKind.CONSTANT) { [body.Operand(expr, 0)] }
            else { [values[body.Operand(expr, 0)], values[body.Operand(expr, 1)]] }
        let original = body.ReadExpr(expr).result
        let copy = body.CreateValue(ARENA_LOCAL, body.ReadValue(original).typeId)
        body.AppendExpr(fast, kind, operands, result: copy, payload: ArenaOptWords(body, expr),
            loc: body.ReadExpr(call).packedLoc)
        values[original] = copy
        expr = body.ReadLink(expr).next
    }
    return values[body.Operand(expr, 0)]
}
