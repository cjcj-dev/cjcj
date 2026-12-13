package cjcj::chir

import std.collection.*
import std.sort.sort

// Preserve creation order within every ID domain. In particular, expression
// order can differ from block traversal order after moves and inlining.
class ArenaCompaction {
    let values: Array<ValId>
    let blocks: Array<BlockId>
    let groups: Array<GroupId>
    let exprs: Array<ExprId>
    var valueCount = 0u32
    var blockCount = 0u32
    var groupCount = 0u32
    var exprCount = 0u32

    init(body: ChirFuncArena) {
        values = Array<ValId>(Int64(body.ValueCount()), repeat: ARENA_INVALID_ID)
        blocks = Array<BlockId>(Int64(body.BlockCount()), repeat: ARENA_INVALID_ID)
        groups = Array<GroupId>(Int64(body.GroupCount()), repeat: ARENA_INVALID_ID)
        exprs = Array<ExprId>(Int64(body.ExprCount()), repeat: ARENA_INVALID_ID)
        for (id in 0..body.GroupCount()) {
            let row = body.ReadGroup(id)
            if ((row.flags & ARENA_GROUP_FLAG_DELETED) != 0) { continue }
            groups[Int64(id)] = groupCount
            groupCount++
            Keep(row.value)
            Keep(row.returnValue)
            let params = ArenaSpan(start: row.paramStart, len: row.paramLen)
            for (i in 0..params.len) { Keep(body.IdAt(params, i)) }
        }
        for (id in 0..body.BlockCount()) {
            let row = body.ReadBlock(id)
            if (row.group == ARENA_INVALID_ID) { continue }
            blocks[Int64(id)] = blockCount
            blockCount++
            Keep(row.value)
        }
        for (id in 0..body.ExprCount()) {
            if (body.IsDeleted(id)) { continue }
            exprs[Int64(id)] = exprCount
            exprCount++
            let row = body.ReadExpr(id)
            Keep(row.result)
            if (ArenaExprKind(row.kind) == ExprKind.LAMBDA) {
                Keep(ArenaLambdaPayload(body, body.Payload(id)).defaultHost)
            }
        }
        // Defaults and lambda hosts are not operand uses.
        for (i in 0..body.ValueCount()) {
            let id = body.ValueIdAt(i)
            if (body.ReadValue(id).userLen != 0) { Keep(id) }
            if (ArenaValueTag(id) == ARENA_PARAMETER && values[Int64(i)] != ARENA_INVALID_ID) {
                Keep(body.ParameterDefaultValue(id))
            }
        }
        for (i in 0..values.size) {
            if (values[i] == ARENA_INVALID_ID) { continue }
            values[i] = (values[i] & 0xE000_0000u32) | valueCount
            valueCount++
        }
    }

    private func Keep(id: ValId): Unit {
        if (id != ARENA_INVALID_ID) { values[Int64(ArenaValueIndex(id))] = id }
    }

    func Value(id: ValId): ValId {
        if (id == ARENA_INVALID_ID) { return id }
        let result = values[Int64(ArenaValueIndex(id))]
        ArenaRequire(ArenaValueTag(result) == ArenaValueTag(id), "missing live arena value")
        return result
    }

    func Expr(id: ExprId): ExprId {
        if (id == ARENA_INVALID_ID) { return id }
        let result = exprs[Int64(id)]
        ArenaRequire(result != ARENA_INVALID_ID, "reference to deleted arena expression")
        return result
    }

    func Block(id: BlockId): BlockId {
        if (id == ARENA_INVALID_ID) { return id }
        let result = blocks[Int64(id)]
        ArenaRequire(result != ARENA_INVALID_ID, "reference to detached arena block")
        return result
    }

    func Group(id: GroupId): GroupId {
        if (id == ARENA_INVALID_ID) { return id }
        let result = groups[Int64(id)]
        ArenaRequire(result != ARENA_INVALID_ID, "reference to deleted arena group")
        return result
    }
}

// Re-key each side table once at the join barrier, including references from
// default helpers in other functions. The source keys can overlap the targets.
private func RemapValueKeys<T>(table: HashMap<UInt64, T>, plans: Array<Option<ArenaCompaction>>): Unit {
    if (table.isEmpty()) { return }
    let changed = HashMap<UInt64, T>()
    for (key in table.keys().toArray()) {
        let id = Int64(key >> 32)
        if (id >= plans.size) { continue }
        let plan = plans[id] ?? continue
        let index = Int64(key & 0x1FFF_FFFFu64)
        if (index < plan.values.size && plan.values[index] != ARENA_INVALID_ID) {
            changed[(key & 0xFFFF_FFFF_0000_0000u64) | UInt64(plan.values[index])] = table[key]
        }
        table.remove(key)
    }
    for ((key, entry) in changed) { table[key] = entry }
}

private func RemapBlockKeys(pkg: ChirArenaPackage, plans: Array<Option<ArenaCompaction>>): Unit {
    let orders = pkg.wireMetadata.predecessorOrder
    // The maps preserve order within each domain, so processing old blocks in
    // ascending order cannot overwrite a block that still needs remapping.
    if (orders.isEmpty() && pkg.maybeUnreachable.isEmpty()) { return }
    let keys = HashSet<UInt64>(orders.keys().toArray())
    for (key in pkg.maybeUnreachable.keys()) { keys.add(key) }
    let sorted = keys.toArray()
    sort(sorted)
    for (key in sorted) {
        let id = Int64(key >> 32)
        if (id >= plans.size) { continue }
        let plan = plans[id] ?? continue
        let block = Int64(key & 0xFFFF_FFFFu64)
        let mapped = if (block < plan.blocks.size) { plan.blocks[block] } else { ARENA_INVALID_ID }
        let dest = (key & 0xFFFF_FFFF_0000_0000u64) | UInt64(mapped)
        if (let Some(order) <- orders.get(key)) {
            orders.remove(key)
            if (mapped != ARENA_INVALID_ID && order.all({ b => Int64(b) < plan.blocks.size &&
                plan.blocks[Int64(b)] != ARENA_INVALID_ID })) {
                orders[dest] = order.map({ b => plan.Block(b) })
            }
        }
        if (let Some(term) <- pkg.maybeUnreachable.get(key)) {
            pkg.maybeUnreachable.remove(key)
            if (mapped != ARENA_INVALID_ID && Int64(term) < plan.exprs.size && plan.exprs[Int64(term)] != ARENA_INVALID_ID) {
                pkg.maybeUnreachable[dest] = plan.Expr(term)
            }
        }
    }
}

extend ChirArenaPackage {
    public func CompactBodies(jobs: Int64): Unit {
        let plans = Array<Option<ArenaCompaction>>(Int64(typeArena.FunctionCount()), repeat: None)
        let verify = ChirArenaVerifier.ShouldVerifyByDefault()
        typeArena.WithReadOnlyTypes({ =>
            ArenaForEachFunction(this, jobs, { id, body =>
                plans[Int64(id)] = body.CompactRows(verify)
            })
        })
        if (!plans.any({ plan => plan.isSome() })) { return }
        MarkGlobalUsesDirty()
        let meta = wireMetadata
        RemapValueKeys(meta.params, plans)
        RemapValueKeys(meta.localLocations, plans)
        RemapBlockKeys(this, plans)
        for (helper in meta.funcs.keys().toArray()) {
            var extra = meta.funcs[helper]
            if (Int64(extra.hostFunc) >= plans.size) { continue }
            let plan = plans[Int64(extra.hostFunc)] ?? continue
            extra.hostParam = plan.Value(extra.hostParam)
            meta.funcs[helper] = extra
        }
    }
}
