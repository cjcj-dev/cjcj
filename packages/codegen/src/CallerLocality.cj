package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import std.sort.*

private func CompareCallerLocalityFunctions(left: ArenaFunction, right: ArenaFunction): Ordering {
    let byName = if (left.GetIdentifierWithoutPrefix() < right.GetIdentifierWithoutPrefix()) {
        Ordering.LT
    } else if (left.GetIdentifierWithoutPrefix() > right.GetIdentifierWithoutPrefix()) {
        Ordering.GT
    } else {
        Ordering.EQ
    }
    if (byName != Ordering.EQ) { return byName }
    return left.id.compare(right.id)
}

private func SortedCallerLocalityFunctions(functions: ArrayList<ArenaFunction>): ArrayList<ArenaFunction> {
    let sorted = functions.clone()
    if (sorted.size > 1) {
        sort(sorted, by: { left: ArenaFunction, right: ArenaFunction =>
            CompareCallerLocalityFunctions(left, right)
        }, stable: true)
    }
    return sorted
}

private func IsCallerLocalityRoot(fn: ArenaFunction, incoming: HashSet<FuncId>): Bool {
    return (fn.TestAttr(Attribute.PUBLIC) || fn.TestAttr(Attribute.INITIALIZER)) || !incoming.contains(fn.id)
}

// Returns the deterministic caller-first DFS order for one split module. The input is
// intentionally left untouched so CHIR splitter ownership and cache order stay stable.
internal func CallerLocalityFunctionOrder(functions: ArrayList<ArenaFunction>, pkg: ChirArenaPackage): ArrayList<ArenaFunction> {
    if (functions.size <= 2) { return functions }

    let sorted = SortedCallerLocalityFunctions(functions)
    let byId = HashMap<FuncId, ArenaFunction>()
    let callees = HashMap<FuncId, ArrayList<FuncId>>()
    let incoming = HashSet<FuncId>()
    for (fn in sorted) {
        byId[fn.id] = fn
        callees[fn.id] = ArrayList<FuncId>()
    }

    for (fn in sorted) {
        let body = GetExecutableArenaBody(pkg, fn) ?? continue
        let directCallees = callees[fn.id]
        for (expr in 0..body.ExprCount() where !body.IsDeleted(expr)) {
            if (ArenaExprKind(body.ReadExpr(expr).kind) != ExprKind.APPLY) { continue }
            let calleeValue = body.Operand(expr, 0)
            if (ArenaValueTag(calleeValue) != ARENA_FUNCTION) { continue }
            let calleeId = body.ReadValue(calleeValue).meta
            if (byId.get(calleeId).isNone()) { continue }
            let (name, _) = body.ValueNames(calleeValue)
            if (name != ARENA_INVALID_ID && name != body.Types().ReadFunction(calleeId).name) { continue }
            directCallees.add(calleeId)
            incoming.add(calleeId)
        }
    }

    let roots = ArrayList<FuncId>()
    for (fn in sorted) {
        if (IsCallerLocalityRoot(fn, incoming)) { roots.add(fn.id) }
    }

    let visited = HashSet<FuncId>()
    let result = ArrayList<ArenaFunction>(functions.size)
    let follow = { first: FuncId =>
        let stack = ArrayList<FuncId>()
        stack.add(first)
        while (!stack.isEmpty()) {
            let id = stack.remove(at: stack.size - 1)
            if (!visited.add(id)) { continue }
            let fn = byId.get(id) ?? continue
            result.add(fn)
            let next = callees.get(id) ?? continue
            var index = next.size
            while (index > 0) {
                index--
                stack.add(next[index])
            }
        }
    }
    for (root in roots) { follow(root) }
    for (fn in sorted) {
        if (!visited.contains(fn.id)) { follow(fn.id) }
    }
    return result
}
