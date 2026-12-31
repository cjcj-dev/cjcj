package cjcj::chir.opt

import cjcj::chir.*

// Dominator trees of every CFG group in one body. Each group is its own tree and
// blocks unreachable from their group entry belong to none, so a query across
// groups or about dead code answers false.
class ArenaDominators {
    private let body: ChirBodyReader
    private let order: ArenaBlockOrder
    private let parents: Array<UInt32>
    private let enter: Array<Int64>
    private let sizes: Array<Int64>

    init(body: ChirBodyReader) {
        this.body = body
        order = ArenaBlockOrder(body)
        let count = order.OrderCount()
        parents = Array<UInt32>(count, repeat: ARENA_INVALID_ID)
        enter = Array<Int64>(count, repeat: 0)
        sizes = Array<Int64>(count, repeat: 1)
        Solve(count)
        Number(count)
    }

    func OrderCount(): Int64 { order.OrderCount() }
    func BlockAt(rank: Int64): BlockId { order.BlockAt(rank) }
    func Reachable(block: BlockId): Bool { order.Rank(block) != ARENA_INVALID_ID }
    func Rank(block: BlockId): UInt32 { order.Rank(block) }

    func IsEntry(block: BlockId): Bool { body.ReadGroup(body.ReadBlock(block).group).entry == block }

    // Reflexive: a reachable block dominates itself.
    func Dominates(above: BlockId, below: BlockId): Bool {
        let a = order.Rank(above)
        let b = order.Rank(below)
        if (a == ARENA_INVALID_ID || b == ARENA_INVALID_ID) { return false }
        let start = enter[Int64(a)]
        let at = enter[Int64(b)]
        return start <= at && at < start + sizes[Int64(a)]
    }

    // Whether everything below `to` was entered through the edge from -> to. A
    // critical edge has other forward predecessors and never qualifies. Back edges
    // are harmless: their sources already lie below `to`.
    func EdgeDominates(from: BlockId, to: BlockId): Bool {
        if (!Reachable(from) || !Reachable(to)) { return false }
        if (IsEntry(to) || body.ReadBlock(to).flags != 0) { return false }
        var edges = 0
        for (i in 0..body.ReadBlock(to).predLen) {
            let pred = body.Predecessor(to, i)
            if (pred == from) {
                edges++
            } else if (!Dominates(to, pred)) { return false }
        }
        return edges == 1
    }

    // Cooper, Harvey and Kennedy: iterate intersections in reverse postorder.
    private func Solve(count: Int64): Unit {
        for (r in 0..count) {
            if (IsEntry(order.BlockAt(r))) { parents[r] = UInt32(r) }
        }
        var changed = true
        while (changed) {
            changed = false
            for (r in 0..count) {
                let block = order.BlockAt(r)
                if (IsEntry(block)) { continue }
                var next = ARENA_INVALID_ID
                for (i in 0..body.ReadBlock(block).predLen) {
                    let pred = order.Rank(body.Predecessor(block, i))
                    if (pred == ARENA_INVALID_ID || parents[Int64(pred)] == ARENA_INVALID_ID) { continue }
                    next = if (next == ARENA_INVALID_ID) { pred } else { Meet(next, pred) }
                }
                if (parents[r] != next) {
                    parents[r] = next
                    changed = true
                }
            }
        }
    }

    private func Meet(left: UInt32, right: UInt32): UInt32 {
        var a = left
        var b = right
        while (a != b) {
            while (a > b) { a = parents[Int64(a)] }
            while (b > a) { b = parents[Int64(b)] }
        }
        return a
    }

    // Preorder intervals. A parent always precedes its children in the order.
    private func Number(count: Int64): Unit {
        for (i in 0..count) {
            let r = count - 1 - i
            let parent = Int64(parents[r])
            if (parent != r) { sizes[parent] += sizes[r] }
        }
        let next = Array<Int64>(count, repeat: 0)
        var root = 0i64
        for (r in 0..count) {
            let parent = Int64(parents[r])
            if (parent == r) {
                enter[r] = root
                root += sizes[r]
            } else {
                enter[r] = next[parent]
                next[parent] += sizes[r]
            }
            next[r] = enter[r] + 1
        }
    }
}

// Ref<Class>: the value is the object itself, not a slot or a value type.
func ArenaObjectReference(types: ChirTypeReader, id: ChirTypeId): Bool {
    ArenaOptKind(types, id, TypeKind.TYPE_REFTYPE) &&
        ArenaOptKind(types, types.TypeArgument(id, 0), TypeKind.TYPE_CLASS)
}

// CLASS_STATIC_CAST between object references changes only the static view, so
// every view shares the dynamic type of the reference the chain starts from.
func ArenaObjectRoot(body: ChirBodyReader, value: ValId): ValId {
    let types = body.Types()
    var current = value
    for (_ in 0..body.ExprCount()) {
        if (ArenaValueTag(current) != ARENA_LOCAL) { break }
        let row = body.ReadValue(current)
        if (row.defExpr == ARENA_INVALID_ID || !ArenaObjectReference(types, row.typeId)) { break }
        let def = body.ReadExpr(row.defExpr)
        if (ArenaExprKind(def.kind) != ExprKind.CLASS_STATIC_CAST ||
            !ArenaObjectReference(types, body.ReadValue(def.op0).typeId)) { break }
        current = def.op0
    }
    return current
}
