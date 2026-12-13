package cjcj::chir

// Partial inlining for divide-and-conquer recursion. Copy only a pure entry
// comparison to the call site. On the base path an unused Unit call can be
// skipped without duplicating any of the recursive body.
func ArenaInlineRecursiveBaseCase(body: ChirFuncArena, fn: FuncSlot): Int64 {
    let types = body.Types()
    let root = body.RootGroup()
    if (root == ARENA_INVALID_ID || body.GroupCount() != 1 || fn.genericParams.len != 0 ||
        fn.genericDecl != ARENA_INVALID_ID || ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.IMPORTED) ||
        ArenaIsGenericOrThisType(types, fn.signature)) { return 0 }
    let group = body.ReadGroup(root)
    if (group.entry == ARENA_INVALID_ID || group.returnValue == ARENA_INVALID_ID ||
        types.ReadType(fn.signature).argLen != group.paramLen + 1 ||
        !ArenaOptKind(types, types.TypeArgument(fn.signature, group.paramLen), TypeKind.TYPE_UNIT)) { return 0 }
    let compare = BaseCaseComparison(body, group) ?? return 0
    let param = body.Operand(compare, 0)
    let index = ArenaOptParameters(body, group).indexOf(param) ?? return 0
    let protectedValues = ArenaOptProtectedValues(body)
    var changed = 0i64
    for (call in 0..body.ExprCount()) {
        if (body.IsDeleted(call) || ArenaKind(body, call) != ExprKind.APPLY ||
            body.OperandCount(call) != group.paramLen + 1) { continue }
        let target = body.Operand(call, 0)
        if (ArenaValueTag(target) != ARENA_FUNCTION || body.ReadValue(target).meta != body.FunctionId()) { continue }
        let result = body.ReadExpr(call).result
        if (result == ARENA_INVALID_ID || body.ReadValue(result).userLen != 0 || protectedValues.contains(result)) {
            continue
        }
        let arg = body.Operand(call, UInt32(index) + 1)
        if (body.ReadValue(arg).typeId != body.ReadValue(param).typeId || arg == param) { continue }
        GuardRecursiveCall(body, call, compare, arg)
        changed++
    }
    return changed
}

private func BaseCaseComparison(body: ChirFuncArena, group: GroupSlot): Option<ExprId> {
    let entry = body.ReadBlock(group.entry)
    let branch = entry.lastExpr
    if (entry.predLen != 0 || branch == ARENA_INVALID_ID || ArenaKind(body, branch) != ExprKind.BRANCH) { return None }
    let condition = body.Operand(branch, 0)
    let compare = body.ReadValue(condition).defExpr
    if (compare == ARENA_INVALID_ID || !ArenaCompare(ArenaKind(body, compare))) { return None }
    let param = body.Operand(compare, 0)
    let limit = body.Operand(compare, 1)
    let constant = body.ReadValue(limit).defExpr
    if (constant == ARENA_INVALID_ID || ArenaKind(body, constant) != ExprKind.CONSTANT ||
        ArenaNumberFor(body, param).width == 0 || body.ReadValue(param).typeId != body.ReadValue(limit).typeId) {
        return None
    }
    let ret = body.ReadValue(group.returnValue).defExpr
    if (ret == ARENA_INVALID_ID || ArenaKind(body, ret) != ExprKind.ALLOCATE ||
        !ArenaOptKind(body.Types(), ArenaPayloadType(body, ret), TypeKind.TYPE_UNIT)) { return None }
    var expr = entry.firstExpr
    while (expr != branch) {
        if (expr != ret && expr != constant && expr != compare && ArenaKind(body, expr) != ExprKind.DEBUGEXPR) {
            return None
        }
        expr = body.ReadLink(expr).next
    }
    let base = body.ReadValue(body.Operand(branch, 1)).meta
    if (!TrivialUnitExit(body, base, group.returnValue)) { return None }
    return Some(compare)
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

private func GuardRecursiveCall(body: ChirFuncArena, call: ExprId, compare: ExprId, arg: ValId): Unit {
    body.Unfreeze()
    let block = body.ReadLink(call).parent
    let recurse = body.CreateBlock(body.RootGroup())
    let join = body.CreateBlock(body.RootGroup())
    let loc = body.ReadExpr(call).packedLoc
    // Leave evaluation of every argument in the original block.
    while (body.ReadLink(call).next != ARENA_INVALID_ID) { body.MoveExpr(body.ReadLink(call).next, join) }
    body.MoveExpr(call, recurse)
    body.AppendExpr(recurse, ExprKind.GOTO, [body.ReadBlock(join).value], loc: loc)
    let test = body.CreateValue(ARENA_LOCAL, body.ReadValue(body.ReadExpr(compare).result).typeId)
    body.AppendExpr(block, ArenaKind(body, compare), [arg, body.Operand(compare, 1)], result: test,
        payload: ArenaOptWords(body, compare), loc: loc)
    body.AppendExpr(block, ExprKind.BRANCH, [test, body.ReadBlock(join).value, body.ReadBlock(recurse).value],
        payload: [0u64], loc: loc)
}
