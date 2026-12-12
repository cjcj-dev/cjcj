package cjcj::chir

import std.collection.*

func ArenaOptAttr(low: UInt64, high: UInt64, attr: Attribute): Bool {
    ArenaHasAttr((low, high), attr)
}

func ArenaOptKind(types: ChirTypeReader, id: ChirTypeId, kind: TypeKind): Bool {
    id != ARENA_INVALID_ID && types.ReadType(id).kind == UInt8(TypeKindIndex(kind))
}

func ArenaOptStripRefs(types: ChirTypeReader, id: ChirTypeId): ChirTypeId {
    var base = id
    while (ArenaOptKind(types, base, TypeKind.TYPE_REFTYPE)) { base = types.TypeArgument(base, 0) }
    return base
}

func ArenaOptDispatch(kind: ExprKind): Bool {
    kind == ExprKind.INVOKE || kind == ExprKind.TRY_INVOKE ||
        kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC
}

public class ArenaCallGraph {
    // Most function ids are bodiless declarations or call nothing, so a slot only
    // receives a list once its function has an edge to keep. `edges` stays empty
    // for a direct-only graph.
    private let edges: Array<Option<ArrayList<FuncId>>>
    private let directEdges: Array<Option<ArrayList<FuncId>>>
    private let order = ArrayList<Array<FuncId>>()
    private let directOrder = ArrayList<Array<FuncId>>()
    private let components: Array<UInt32>
    private let recursive: Array<Bool>
    private let directRecursive: Array<Bool>
    private let directCalls: Array<UInt32>

    public init(pkg: ChirArenaPackage, directOnly!: Bool = false, jobs!: Int64 = 1) {
        let count = Int64(pkg.typeArena.FunctionCount())
        components = Array<UInt32>(count, repeat: ARENA_INVALID_ID)
        recursive = Array<Bool>(count, repeat: false)
        directRecursive = Array<Bool>(count, repeat: false)
        directCalls = Array<UInt32>(count, repeat: 0)
        directEdges = Array<Option<ArrayList<FuncId>>>(count, repeat: None)
        edges = Array<Option<ArrayList<FuncId>>>(if (directOnly) { 0 } else { count }, repeat: None)
        if (directOnly) {
            BuildDirectEdges(pkg, jobs)
        } else {
            BuildFullEdges(pkg)
            BuildComponents(edges, components, order, recursive)
        }
        BuildComponents(directEdges, Array<UInt32>(count, repeat: ARENA_INVALID_ID), directOrder, directRecursive)
    }

    private func BuildDirectEdges(pkg: ChirArenaPackage, jobs: Int64): Unit {
        let counts = Array<HashMap<FuncId, UInt32>>(min(jobs, directEdges.size), { _ => HashMap<FuncId, UInt32>() })
        pkg.typeArena.WithReadOnlyTypes({ =>
            ArenaForEachFunctionWorker(pkg, jobs, { worker =>
                let calls = counts[worker]
                { id: FuncId, body: ChirFuncArena =>
                    let seen = HashSet<FuncId>()
                    let outgoing = ArrayList<FuncId>()
                    for (expr in 0..body.ExprCount()) {
                        if (body.IsDeleted(expr)) { continue }
                        let kind = ArenaKind(body, expr)
                        if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { continue }
                        let value = body.Operand(expr, 0)
                        if (ArenaValueTag(value) != ARENA_FUNCTION) { continue }
                        let target = body.ReadValue(value).meta
                        calls[target] = (calls.get(target) ?? 0u32) + 1
                        if (seen.add(target)) { outgoing.add(target) }
                    }
                    if (!outgoing.isEmpty()) { directEdges[Int64(id)] = Some(outgoing) }
                }
            })
        })
        for (worker in counts) {
            for ((id, n) in worker) { directCalls[Int64(id)] += n }
        }
    }

    private func BuildFullEdges(pkg: ChirArenaPackage): Unit {
        let count = directEdges.size
        let vtables = ArenaDispatchTables(pkg.typeArena)
        let seen = Array<FuncId>(count, repeat: ARENA_INVALID_ID)
        let directSeen = Array<FuncId>(count, repeat: ARENA_INVALID_ID)
        for (i in 0..count) {
            let caller = UInt32(i)
            let body = pkg.GetBody(caller) ?? continue
            let outgoing = ArrayList<FuncId>()
            let directOutgoing = ArrayList<FuncId>()
            for (expr in 0..body.ExprCount()) {
                if (body.IsDeleted(expr)) { continue }
                let kind = ArenaExprKind(body.ReadExpr(expr).kind)
                if (kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) {
                    let value = body.Operand(expr, 0)
                    if (ArenaValueTag(value) != ARENA_FUNCTION) { continue }
                    let target = body.ReadValue(value).meta
                    directCalls[Int64(target)]++
                    AddEdge(outgoing, seen, caller, target)
                    AddEdge(directOutgoing, directSeen, caller, target)
                } else if (ArenaOptDispatch(kind)) {
                    for (target in vtables.PossibleTargets(body, expr)) {
                        AddEdge(outgoing, seen, caller, target)
                    }
                } else if (kind == ExprKind.SPAWN || kind == ExprKind.TRY_SPAWN) {
                    let target = ArenaSpawnClosure(body, body.Payload(expr))
                    if (target != ARENA_INVALID_ID) { AddEdge(outgoing, seen, caller, target) }
                    let value = body.Operand(expr, 0)
                    if (ArenaValueTag(value) == ARENA_FUNCTION) {
                        AddEdge(outgoing, seen, caller, body.ReadValue(value).meta)
                    }
                }
            }
            if (!outgoing.isEmpty()) { edges[i] = Some(outgoing) }
            if (!directOutgoing.isEmpty()) { directEdges[i] = Some(directOutgoing) }
        }
    }

    public func Callees(id: FuncId): Array<FuncId> {
        let slot = if (edges.isEmpty()) { directEdges[Int64(id)] } else { edges[Int64(id)] }
        match (slot) {
            case Some(callees) => callees.toArray()
            case None => Array<FuncId>()
        }
    }
    public func BottomUpSCCs(): Array<Array<FuncId>> {
        Array<Array<FuncId>>(order.size, { i => order[i].clone() })
    }
    public func DirectBottomUpSCCs(): Array<Array<FuncId>> {
        Array<Array<FuncId>>(directOrder.size, { i => directOrder[i].clone() })
    }
    public func Component(id: FuncId): UInt32 { components[Int64(id)] }
    public func IsRecursive(id: FuncId): Bool { recursive[Int64(id)] }
    public func IsDirectRecursive(id: FuncId): Bool {
        let i = Int64(id)
        i < directRecursive.size && directRecursive[i]
    }
    public func DirectCallCount(id: FuncId): UInt32 { directCalls[Int64(id)] }

    private func AddEdge(outgoing: ArrayList<FuncId>, seen: Array<FuncId>, caller: FuncId, target: FuncId): Unit {
        if (seen[Int64(target)] != caller) {
            seen[Int64(target)] = caller
            outgoing.add(target)
        }
    }

    // The DFS stack stores the next outgoing edge, so deep call chains do not
    // consume the native stack. Emitted components are already in callee order.
    private func BuildComponents(graphEdges: Array<Option<ArrayList<FuncId>>>, compOut: Array<UInt32>,
        orderOut: ArrayList<Array<FuncId>>, recOut: Array<Bool>): Unit {
        let count = graphEdges.size
        let index = Array<Int64>(count, repeat: -1)
        let low = Array<Int64>(count, repeat: -1)
        let nextEdge = Array<Int64>(count, repeat: 0)
        let dfs = ArrayList<FuncId>()
        let active = ArrayList<FuncId>()
        var serial = 0i64
        for (root in 0..count) {
            if (index[root] != -1) { continue }
            dfs.add(UInt32(root))
            while (!dfs.isEmpty()) {
                let node = dfs[dfs.size - 1]
                let i = Int64(node)
                if (index[i] == -1) {
                    index[i] = serial
                    low[i] = serial
                    serial++
                    active.add(node)
                }
                if ((let Some(callees) <- graphEdges[i]) && nextEdge[i] < callees.size) {
                    let child = callees[nextEdge[i]]
                    nextEdge[i]++
                    let j = Int64(child)
                    if (index[j] == -1) { dfs.add(child) }
                    else if (compOut[j] == ARENA_INVALID_ID) { low[i] = min(low[i], index[j]) }
                    continue
                }
                dfs.remove(at: dfs.size - 1)
                if (!dfs.isEmpty()) {
                    let parent = Int64(dfs[dfs.size - 1])
                    low[parent] = min(low[parent], low[i])
                }
                if (low[i] != index[i]) { continue }
                let members = ArrayList<FuncId>()
                var member = ARENA_INVALID_ID
                while (member != node) {
                    member = active.remove(at: active.size - 1)
                    compOut[Int64(member)] = UInt32(orderOut.size)
                    members.add(member)
                }
                var cycle = members.size > 1
                if (!cycle) {
                    if (let Some(callees) <- graphEdges[i]) { cycle = callees.contains(node) }
                }
                for (id in members) { recOut[Int64(id)] = cycle }
                orderOut.add(members.toArray())
            }
        }
    }
}

// Incremental optimization dependencies, recorded as callee -> affected caller.
public class ArenaOptEffectMap {
    private let effects = HashMap<FuncId, HashSet<FuncId>>()

    public func Record(source: FuncId, affected: FuncId): Unit {
        if (let Some(callers) <- effects.get(source)) { callers.add(affected) }
        else { effects[source] = HashSet<FuncId>([affected]) }
    }

    public func Merge(other: ArenaOptEffectMap): Unit {
        if (refEq(this, other)) { return }
        for ((source, callers) in other.effects) {
            for (caller in callers) { Record(source, caller) }
        }
    }

    public func AffectedBy(source: FuncId): Array<FuncId> {
        let seen = HashSet<FuncId>([source])
        let pending = ArrayList<FuncId>([source])
        var i = 0i64
        while (i < pending.size) {
            if (let Some(callers) <- effects.get(pending[i])) {
                for (caller in callers) {
                    if (seen.add(caller)) { pending.add(caller) }
                }
            }
            i++
        }
        pending.remove(at: 0)
        return pending.toArray()
    }
}
