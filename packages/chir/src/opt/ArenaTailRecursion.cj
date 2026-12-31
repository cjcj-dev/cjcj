package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.OverflowStrategy
import std.collection.*

// Converts a deliberately small, fully tail-positioned subset of direct
// recursion to a CFG back-edge.  Keeping the matcher narrow is important here
// because a recursive call is also an observable allocation and safepoint.
// The rewrite therefore refuses handlers, nested groups, checked arithmetic,
// and calls whose result has more than the one use described below.
public class ArenaTailRecursion {
    public static func RunOnPackage(pkg: ChirArenaPackage, jobs: Int64): Int64 {
        RunArenaLocalPass(pkg, jobs, { body => Rewrite(body) })
    }
}

private struct TailSite {
    let call: ExprId
    let store: ExprId
    let combine: ExprId
    let combineStore: ExprId
    let op: ExprKind

    init(call: ExprId, store: ExprId, combine: ExprId, combineStore: ExprId,
        op: ExprKind) {
        this.call = call
        this.store = store
        this.combine = combine
        this.combineStore = combineStore
        this.op = op
    }
}

private func SameFunction(body: ChirFuncArena, expr: ExprId): Bool {
    let row = body.ReadExpr(expr)
    let callee = row.op0
    ArenaValueTag(callee) == ARENA_FUNCTION && body.ReadValue(callee).meta == body.FunctionId()
}

private func PureAccumulatorOperand(body: ChirFuncArena, value: ValId, call: ExprId): Bool {
    let tag = ArenaValueTag(value)
    if (tag == ARENA_PARAMETER || tag == ARENA_LITERAL) { return true }
    if (tag != ARENA_LOCAL) { return false }
    let def = body.ReadValue(value).defExpr
    if (def == ARENA_INVALID_ID || body.ReadLink(def).parent != body.ReadLink(call).parent) { return false }
    return ArenaKind(body, def) == ExprKind.CONSTANT
}

private func IdentityBits(kind: ExprKind): UInt64 {
    match (kind) {
        case ExprKind.MUL => 1u64
        case ExprKind.BITAND => UInt64.Max
        case _ => 0u64
    }
}

private func ReturnStore(body: ChirFuncArena, expr: ExprId, slot: ValId): Bool {
    ArenaKind(body, expr) == ExprKind.STORE && body.Operand(expr, 1) == slot
}

// Whether `from` is followed by `to` in the same block, with nothing in between that has an effect.
// The rewrite drops the call and moves the work after it to the loop, so any other expression would be reordered.
private func OnlyInertBetween(body: ChirFuncArena, from: ExprId, to: ExprId, constants!: Bool): Bool {
    if (body.ReadLink(from).parent != body.ReadLink(to).parent) { return false }
    var expr = body.ReadLink(from).next
    while (expr != ARENA_INVALID_ID && expr != to) {
        let kind = ArenaKind(body, expr)
        if (kind != ExprKind.DEBUGEXPR && !(constants && kind == ExprKind.CONSTANT)) { return false }
        expr = body.ReadLink(expr).next
    }
    return expr == to
}

private func ExitsAfter(body: ChirFuncArena, store: ExprId): Bool {
    let term = body.ReadBlock(body.ReadLink(store).parent).lastExpr
    ArenaKind(body, term) == ExprKind.EXIT && OnlyInertBetween(body, store, term, constants: true)
}

private func FindSite(body: ChirFuncArena, call: ExprId, returnSlot: ValId): Option<TailSite> {
    if (body.ReadExpr(call).result == ARENA_INVALID_ID) { return None }
    let result = body.ReadExpr(call).result
    if (body.ReadValue(result).userLen != 1) { return None }
    let user = body.User(result, 0)
    if (!ReturnStore(body, user, returnSlot)) {
        if (ArenaKind(body, user) != ExprKind.ADD && ArenaKind(body, user) != ExprKind.MUL &&
            ArenaKind(body, user) != ExprKind.BITAND && ArenaKind(body, user) != ExprKind.BITOR &&
            ArenaKind(body, user) != ExprKind.BITXOR) { return None }
        let combine = user
        let operation = ArenaKind(body, combine)
        let overflow = ArenaOverflow(body, combine)
        if ((operation == ExprKind.ADD || operation == ExprKind.MUL) && overflow != OverflowStrategy.WRAPPING) {
            return None
        }
        if ((operation == ExprKind.BITAND || operation == ExprKind.BITOR || operation == ExprKind.BITXOR) &&
            overflow != OverflowStrategy.NA && overflow != OverflowStrategy.WRAPPING) { return None }
        // Float arithmetic also carries the wrapping strategy, but it is not associative.
        if (!IsInteger(body.Types(), body.ReadValue(result).typeId) ||
            !IsInteger(body.Types(), body.ReadValue(body.ReadExpr(combine).result).typeId)) { return None }
        let lhs = body.Operand(combine, 0)
        let rhs = body.Operand(combine, 1)
        let other = if (lhs == result) { rhs } else if (rhs == result) { lhs } else { return None }
        if (!PureAccumulatorOperand(body, other, call)) { return None }
        if (body.ReadValue(body.ReadExpr(combine).result).userLen != 1) { return None }
        let combinedStore = body.User(body.ReadExpr(combine).result, 0)
        if (!ReturnStore(body, combinedStore, returnSlot)) { return None }
        if (!OnlyInertBetween(body, call, combine, constants: true) ||
            !OnlyInertBetween(body, combine, combinedStore, constants: false) ||
            !ExitsAfter(body, combinedStore)) { return None }
        return Some(TailSite(call, combinedStore, combine, combinedStore, ArenaKind(body, combine)))
    }
    if (!OnlyInertBetween(body, call, user, constants: false) || !ExitsAfter(body, user)) { return None }
    return Some(TailSite(call, user, ARENA_INVALID_ID, ARENA_INVALID_ID, ExprKind.INVALID))
}

private func FindSites(body: ChirFuncArena, returnSlot: ValId): Option<ArrayList<TailSite>> {
    let sites = ArrayList<TailSite>()
    for (expr in 0..body.ExprCount()) {
        if (body.IsDeleted(expr)) { continue }
        let kind = ArenaKind(body, expr)
        if ((kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) || !SameFunction(body, expr)) { continue }
        // Every recursive call must be rewritable, including its control flow.
        if (kind == ExprKind.TRY_APPLY) { return None }
        let site = FindSite(body, expr, returnSlot) ?? return None
        sites.add(site)
    }
    return Some(sites)
}

private func HasOnlySlotUses(body: ChirFuncArena, slot: ValId, allowLoads!: Bool): Bool {
    for (i in 0..body.ReadValue(slot).userLen) {
        let use = body.User(slot, i)
        let kind = ArenaKind(body, use)
        if (kind == ExprKind.DEBUGEXPR || (allowLoads && kind == ExprKind.LOAD)) { continue }
        if (!ReturnStore(body, use, slot) || body.Operand(use, 0) == slot) { return false }
    }
    true
}

private func Rewrite(body: ChirFuncArena): Int64 {
    let root = body.RootGroup()
    if (root == ARENA_INVALID_ID || body.GroupCount() != 1) { return 0 }
    let group = body.ReadGroup(root)
    if (group.entry == ARENA_INVALID_ID || group.returnValue == ARENA_INVALID_ID) { return 0 }
    let entry = group.entry
    let fn = body.Types().ReadFunction(body.FunctionId())
    if (fn.genericParams.len != 0 || ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.IMPORTED)) { return 0 }
    let sites = FindSites(body, group.returnValue) ?? return 0
    if (sites.isEmpty()) { return 0 }
    let accumulator = sites.any({ s => s.combine != ARENA_INVALID_ID })
    if (accumulator && !sites.all({ s => s.combine != ARENA_INVALID_ID && s.op == sites[0].op })) { return 0 }
    // Base stores receive the accumulator. Reloading or aliasing the result could apply it twice.
    if (accumulator && !HasOnlySlotUses(body, group.returnValue, allowLoads: false)) { return 0 }
    let params = Array<ValId>(Int64(group.paramLen), { i => body.IdAt(ArenaSpan(start: group.paramStart,
        len: group.paramLen), UInt32(i)) })
    // Reject RefType parameters that change across recursive calls: ALLOCATE of
    // a RefType creates an AS0 pointer slot that cannot legally hold an AS1
    // managed reference (e.g. a `mut` struct receiver). Invariant parameters
    // (such as an unchanged `this`) need no slot at all.
    let needsSlot = Array<Bool>(params.size, { _ => false })
    for (site in sites) {
        let argCount = Int64(body.FirstSuccessor(site.call) - 1)
        if (argCount != params.size) { return 0 }
        for (i in 0..params.size) {
            if (body.Operand(site.call, UInt32(i) + 1) != params[i]) {
                needsSlot[i] = true
            }
        }
    }
    for (i in 0..params.size) {
        if (needsSlot[i] && ArenaOptKind(body.Types(), body.ReadValue(params[i]).typeId, TypeKind.TYPE_REFTYPE)) {
            return 0
        }
    }
    let originalUses = ArrayList<(ValId, ExprId)>()
    for (i in 0..params.size) {
        if (!needsSlot[i]) { continue }
        let param = params[i]
        for (u in 0..body.ReadValue(param).userLen) { originalUses.add((param, body.User(param, u))) }
    }

    body.Unfreeze()
    let header = body.CreateBlock(root)
    var expr = body.ReadBlock(entry).firstExpr
    while (expr != ARENA_INVALID_ID) {
        let next = body.ReadLink(expr).next
        // Reuse local storage, but preserve per-iteration object allocation and escaping addresses.
        if (ArenaKind(body, expr) != ExprKind.ALLOCATE || IsClass(body.Types(), ArenaPayloadType(body, expr)) ||
            !HasOnlySlotUses(body, body.ReadExpr(expr).result, allowLoads: true)) {
            body.MoveExpr(expr, header)
        }
        expr = next
    }
    let types = (body.Types() as ChirTypeArena).getOrThrow()
    let slots = Array<ValId>(Int64(params.size), { i =>
        if (!needsSlot[i]) { return ARENA_INVALID_ID }
        body.CreateValue(ARENA_LOCAL, ArenaOptRef(types, body.ReadValue(params[i]).typeId))
    })
    for (i in 0..params.size) {
        if (!needsSlot[i]) { continue }
        body.AppendExpr(entry, ExprKind.ALLOCATE, [], result: slots[i], payload: [UInt64(body.ReadValue(params[i]).typeId)])
        body.AppendExpr(entry, ExprKind.STORE, [params[i], slots[i]])
    }
    var accumulatorSlot = ARENA_INVALID_ID
    let combinePayload = if (accumulator) { ArenaOptWords(body, sites[0].combine) } else { Array<UInt64>() }
    if (accumulator) {
        let resultType = body.ReadValue(body.ReadExpr(sites[0].call).result).typeId
        accumulatorSlot = body.CreateValue(ARENA_LOCAL, ArenaOptRef(types, resultType))
        body.AppendExpr(entry, ExprKind.ALLOCATE, [], result: accumulatorSlot, payload: [UInt64(resultType)])
        let identity = ArenaOptLiteral(body, resultType, LiteralKind.INT, bits: IdentityBits(sites[0].op))
        let initial = body.CreateValue(ARENA_LOCAL, resultType)
        body.AppendExpr(entry, ExprKind.CONSTANT, [identity], result: initial)
        body.AppendExpr(entry, ExprKind.STORE, [initial, accumulatorSlot])
    }
    body.AppendExpr(entry, ExprKind.GOTO, [body.ReadBlock(header).value])

    let loaded = Array<ValId>(params.size, { i =>
        if (!needsSlot[i]) { return params[i] }
        let value = body.CreateValue(ARENA_LOCAL, body.ReadValue(params[i]).typeId)
        body.InsertBefore(body.ReadBlock(header).firstExpr, ExprKind.LOAD, [slots[i]], result: value)
        value
    })
    for ((param, use) in originalUses) {
        if (body.IsDeleted(use)) { continue }
        for (i in 0..body.OperandCount(use)) {
            if (body.Operand(use, i) == param) { body.ReplaceOperand(use, UInt32(i), loaded[params.indexOf(param).getOrThrow()]) }
        }
    }

    for (site in sites) {
        let call = site.call
        let block = body.ReadLink(call).parent
        if (site.combine != ARENA_INVALID_ID) {
            let result = body.ReadExpr(call).result
            let resultType = body.ReadValue(result).typeId
            // Read the operand after the parameter uses were rewritten: it is the value of this iteration.
            let lhs = body.Operand(site.combine, 0)
            let other = if (lhs == result) { body.Operand(site.combine, 1) } else { lhs }
            // A constant operand may be defined between the call and the combine.
            let accLoad = body.CreateValue(ARENA_LOCAL, resultType)
            body.InsertBefore(site.combine, ExprKind.LOAD, [accumulatorSlot], result: accLoad)
            let combined = body.CreateValue(ARENA_LOCAL, resultType)
            body.InsertBefore(site.combine, site.op, [accLoad, other], result: combined,
                payload: ArenaOptWords(body, site.combine))
            body.InsertBefore(site.combine, ExprKind.STORE, [combined, accumulatorSlot])
            body.RemoveExpr(site.combineStore)
            body.RemoveExpr(site.combine)
        } else {
            body.RemoveExpr(site.store)
        }
        let argCount = body.FirstSuccessor(call) - 1
        for (i in 0..argCount) {
            if (!needsSlot[Int64(i)]) { continue }
            body.InsertBefore(call, ExprKind.STORE, [body.Operand(call, UInt32(i) + 1), slots[Int64(i)]])
        }
        body.RemoveExpr(call)
        let term = body.ReadBlock(block).lastExpr
        if (ArenaKind(body, term) != ExprKind.EXIT) { return 0 }
        body.RedirectExit(term, header)
    }
    if (accumulator) {
        let baseStores = ArrayList<ExprId>()
        for (expr in 0..body.ExprCount()) {
            if (!body.IsDeleted(expr) && ReturnStore(body, expr, group.returnValue)) { baseStores.add(expr) }
        }
        for (store in baseStores) {
            let source = body.Operand(store, 0)
            let accLoad = body.CreateValue(ARENA_LOCAL, body.ReadValue(source).typeId)
            body.InsertBefore(store, ExprKind.LOAD, [accumulatorSlot], result: accLoad)
            let combined = body.CreateValue(ARENA_LOCAL, body.ReadValue(source).typeId)
            body.InsertBefore(store, sites[0].op, [accLoad, source], result: combined,
                payload: combinePayload)
            body.ReplaceOperand(store, 0, combined)
        }
    }
    return Int64(sites.size)
}
