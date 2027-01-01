package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import std.sort.*
import cjcj::basic.Linkage as CHIRLinkage
import cjcj::option.GlobalOptions
import cjcj::utils.{ProfileRecorder, TaskQueue, TaskResult}

// Per-body prologue, linkage and function metadata, in simple-expression units.
let FUNCTION_COST: Int64 = 4

open class FunctionSplitItem {
    let exprNum: Int64
    let fn: ArenaFunction
    var backendCost: Int64

    init(exprNum: Int64, fn: ArenaFunction) {
        this.exprNum = exprNum
        backendCost = exprNum + FUNCTION_COST
        this.fn = fn
    }
}

private let CGU_COALESCE_MAX_WOPS: Int64 = 4096
private let CGU_DOM_CALLER_NUM: Int64 = 3
private let CGU_DOM_CALLER_DEN: Int64 = 4
private let CGU_DOM_COLOCATE_MAX_EXPRS: Int64 = 160
private let CGU_DOM_MAX_HOPS: Int64 = 8

class SplitGraphNode <: FunctionSplitItem {
    let body: ChirFuncArena
    let name: String
    let symbol: StrId
    let parentDef: Option<Int64>
    let calls = HashMap<Int64, Int64>()
    let affinity = HashMap<Int64, Int64>()
    var eligible: Bool
    let internalHelper: Bool
    let coldOrGlue: Bool
    var loopCalled: Bool = false
    var owner: Int64 = -1

    init(exprNum: Int64, fn: ArenaFunction, body: ChirFuncArena, pkg: CGPkgContext) {
        super(exprNum, fn)
        this.body = body
        let decls = pkg.arenaDeclarations
        let id = body.FunctionId()
        let row = decls.types.ReadFunction(id)
        name = fn.GetIdentifierWithoutPrefix()
        symbol = decls.pkg.typeArena.strings.Lookup(fn.GetIdentifier()) ?? row.name
        parentDef = if (row.owner == ARENA_INVALID_ID) { None } else { Some(Int64(row.owner)) }
        let linkage = decls.pkg.FunctionLinkTypeInfo(id)
        let wrapped = decls.pkg.WrappedRawMethod(id).isSome()
        internalHelper = linkage == CHIRLinkage.INTERNAL && !fn.TestAttr(Attribute.IMPORTED) &&
            !fn.TestAttr(Attribute.NO_INLINE) && !fn.TestAttr(Attribute.FOREIGN)
        eligible = exprNum >= 1 && exprNum <= 96 && InlineCandidate(decls, row, linkage, wrapped)
        coldOrGlue = IsColdOrGlueCHIRFunc(decls, fn)
    }
}

private func InlineCandidate(decls: ArenaCGDeclarations, row: FuncSlot, linkage: CHIRLinkage, wrapped: Bool): Bool {
    let attr = { a: Attribute => ArenaDeclAttr(row.attrBits, row.attrHigh, a) }
    let kind = { k: FuncKind => row.kind == UInt8(FuncKindIndex(k)) }
    if (attr(Attribute.IMPORTED) && !attr(Attribute.GENERIC_INSTANTIATED) &&
        linkage != CHIRLinkage.INTERNAL && linkage != CHIRLinkage.LINKONCE_ODR && linkage != CHIRLinkage.WEAK_ODR) {
        return false
    }
    let ctor = kind(FuncKind.CLASS_CONSTRUCTOR) || kind(FuncKind.STRUCT_CONSTRUCTOR)
    let primal = kind(FuncKind.PRIMAL_CLASS_CONSTRUCTOR) || kind(FuncKind.PRIMAL_STRUCT_CONSTRUCTOR)
    if (kind(FuncKind.GLOBALVAR_INIT) || kind(FuncKind.INSTANCEVAR_INIT) ||
        (ctor && decls.Name(row.sourceName) == "static.init") || attr(Attribute.INITIALIZER) ||
        kind(FuncKind.MAIN_ENTRY) || kind(FuncKind.MACRO_FUNC) || kind(FuncKind.ANNOFACTORY_FUNC) ||
        attr(Attribute.NO_INLINE) || attr(Attribute.FOREIGN) || attr(Attribute.NON_RECOMPILE) ||
        attr(Attribute.GENERIC) || (decls.TypeRow(row.signature).flags & 2) != 0 ||
        row.isCFFIWrapper || row.genericParams.len != 0 || wrapped) {
        return false
    }
    let canCopy = !primal && !(ctor && !attr(Attribute.STATIC))
    if (row.owner == ARENA_INVALID_ID) { return canCopy }
    let def = decls.types.ReadDefinition(row.owner)
    let outer = if (def.extendedType == ARENA_INVALID_ID) { def.typeId } else { def.extendedType }
    if (outer != ARENA_INVALID_ID) {
        let ty = ArenaCGTypeUse(decls, outer)
        if (ty.kind == TypeKind.TYPE_STRUCT && ty.IsDynamic()) { return false }
    }
    if (def.genericParams.len == 0) { return true }
    return canCopy && attr(Attribute.GENERIC_INSTANTIATED) && def.typeId != ARENA_INVALID_ID &&
        !ArenaCGTypeUse(decls, def.typeId).ContainsGeneric() && !ArenaCGTypeUse(decls, row.signature).ContainsGeneric()
}

// Relative to a simple expression. Calls add statepoints, exceptional edges
// add landing pads, and reference stores can require a write barrier. Keep raw
// counts separate for adaptive split thresholds and inline growth budgets.
private func BackendExprExtra(kind: ExprKind): Int64 {
    match (kind) {
        case ExprKind.TRY_INVOKE | ExprKind.TRY_INVOKESTATIC | ExprKind.TRY_APPLY |
            ExprKind.TRY_ALLOCATE | ExprKind.TRY_RAW_ARRAY_ALLOCATE | ExprKind.TRY_SPAWN => 8
        case ExprKind.INVOKE | ExprKind.INVOKESTATIC | ExprKind.BOX | ExprKind.RAW_ARRAY_ALLOCATE |
            ExprKind.SPAWN => 6
        case ExprKind.APPLY | ExprKind.TRY_INTRINSIC | ExprKind.RAISE_EXCEPTION => 4
        case ExprKind.ALLOCATE | ExprKind.GET_RTTI | ExprKind.GET_RTTI_STATIC | ExprKind.INSTANCEOF |
            ExprKind.CAST_TO_GENERIC | ExprKind.CAST_TO_CONCRETE | ExprKind.INTRINSIC => 2
        case ExprKind.STORE | ExprKind.STORE_ELEMENT_REF | ExprKind.STORE_ELEMENT_BY_NAME => 1
        case _ => 0
    }
}

// Pinned, incremental and source-import bodies bypass the call graph scan.
func BodyBackendCost(body: ChirFuncArena, count: Int64): Int64 {
    var cost = count + FUNCTION_COST
    for (block in 0..body.BlockCount()) {
        var expr = body.ReadBlock(block).firstExpr
        while (expr != ARENA_INVALID_ID) {
            cost += BackendExprExtra(ArenaExprKind(body.ReadExpr(expr).kind))
            expr = body.ReadLink(expr).next
        }
    }
    return cost
}

private class BlockVisit<T> {
    let block: T
    let successors: ArrayList<T>
    var next: Int64 = 0

    init(block: T, successors: ArrayList<T>) {
        this.block = block
        this.successors = successors
    }
}

// Process outer headers first. Reverse walks stop at the header or an already
// marked loop block, so nested loops do not require rescanning their bodies.
private func ComputeLoopBlockIds<T>(entry: T, key: (T) -> Int64, successors: (T) -> ArrayList<T>,
    predecessors: (T) -> ArrayList<T>): HashSet<Int64> {
    let hot = HashSet<Int64>()
    let order = ArrayList<T>([entry])
    let first = HashMap<Int64, Int64>()
    let past = HashMap<Int64, Int64>()
    first[key(entry)] = 0
    let active = HashSet<Int64>([key(entry)])
    let stack = ArrayList<BlockVisit<T>>([BlockVisit<T>(entry, successors(entry))])
    let latches = HashMap<Int64, ArrayList<T>>()
    while (!stack.isEmpty()) {
        let top = stack[stack.size - 1]
        if (top.next == top.successors.size) {
            past[key(top.block)] = order.size
            active.remove(key(top.block))
            stack.remove(at: stack.size - 1)
            continue
        }
        let succ = top.successors[top.next]
        top.next++
        let id = key(succ)
        if (!first.contains(id)) {
            first[id] = order.size
            active.add(id)
            order.add(succ)
            stack.add(BlockVisit<T>(succ, successors(succ)))
        } else if (active.contains(id)) {
            if (!latches.contains(id)) { latches[id] = ArrayList<T>() }
            latches[id].add(top.block)
        }
    }
    for (header in order) {
        let id = key(header)
        if (let Some(tails) <- latches.get(id)) {
            hot.add(id)
            var cursor: Int64 = 0
            while (cursor < tails.size) {
                let block = tails[cursor]
                let blockId = key(block)
                cursor++
                // An extra entry into an irreducible cycle can lead outside
                // the DFS subtree. Its preheader must stay cold.
                let pos = first.get(blockId) ?? -1
                if (pos >= first[id] && pos < past[id] && hot.add(blockId)) {
                    tails.add(all: predecessors(block))
                }
            }
        }
    }
    return hot
}

func SplitMin(a: Int64, b: Int64): Int64 { return if (a < b) { a } else { b } }
func SplitMax(a: Int64, b: Int64): Int64 { return if (a > b) { a } else { b } }

private let LOOP_CALL_WEIGHT: Int64 = 8
private let BASE_CALL_WEIGHT: Int64 = 1
private type SplitEdge = (Int64, Int64, Int64) // score, caller index, callee index

class SplitCallGraph {
    let items: ArrayList<SplitGraphNode>
    let roots: Array<Int64>
    let sizes: Array<Int64>
    private var rest: Int64 = 0
    private let ids: HashMap<FuncId, Int64>
    private let symbols: HashMap<StrId, Int64>

    init(items: ArrayList<SplitGraphNode>, declarations: ArenaCGDeclarations, options: GlobalOptions) {
        this.items = items
        roots = Array<Int64>(items.size, { i => i })
        sizes = Array<Int64>(items.size, repeat: 0)
        ids = HashMap<FuncId, Int64>(items.size)
        symbols = HashMap<StrId, Int64>(items.size)
        // A locally emitted specialization can retain the source package
        // name of its generic declaration.
        for (i in 0..items.size) {
            let item = items[i]
            ids[item.body.FunctionId()] = i
            if (item.symbol != ARENA_INVALID_ID) {
                // An explicit arena ID can still distinguish duplicate definitions.
                symbols[item.symbol] = if (symbols.contains(item.symbol)) { -1 } else { i }
            }
        }
        let jobs = Int64(options.GetJobs())
        if (items.size < 64 || jobs <= 1 || options.disableCodegenConcurrency || options.codegenDebugMode) {
            for (i in 0..items.size) {
                ScanArena(i, items[i].body, declarations)
            }
        } else {
            ScanArenasParallel(declarations, jobs)
        }
        var largest: Int64 = 0
        for (i in 0..items.size) {
            // CFG processing and register allocation make large, branchy bodies
            // disproportionately expensive at -O2. Weight the indivisible work
            // before clustering, keeping raw counts for inline import budgets.
            if (options.adaptiveOptimizedAPC) {
                let item = items[i]
                let blocks = Int64(item.body.ReadGroup(item.body.RootGroup()).blockLen)
                item.backendCost += 3 * SplitMax(0, blocks - 1) +
                    SplitMax(0, item.exprNum - 256) + SplitMax(0, item.exprNum - 1024)
            }
            sizes[i] = items[i].backendCost
            rest += sizes[i]
            largest = SplitMax(largest, sizes[i])
        }
        rest -= largest
        for (item in items where item.exprNum > 80 && !item.loopCalled && !item.fn.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
            item.eligible = false
        }
    }

    private func ResolveTarget(reader: ChirFuncArena, callee: ValId, declarations: ArenaCGDeclarations): Option<Int64> {
        let id = reader.ReadValue(callee).meta
        let (name, _) = reader.ValueNames(callee)
        let symbol = if (name == ARENA_INVALID_ID) { declarations.types.ReadFunction(id).name } else { name }
        if (let Some(v) <- ids.get(id) && items[v].symbol == symbol) { return Some(v) }
        // A coalesced reference can name a different linker symbol. Only a
        // unique local body for that symbol can satisfy the call.
        if (let Some(v) <- symbols.get(symbol) && v >= 0) { return Some(v) }
        return None
    }

    private func ScanArenasParallel(declarations: ArenaCGDeclarations, jobs: Int64): Unit {
        let count = items.size
        let maxWorkers = SplitMin(jobs, (count + 15) / 16)
        let width = if (maxWorkers > 0) { maxWorkers } else { 1 }
        let outAffinity = Array<Option<HashMap<Int64, Int64>>>(count, repeat: None)
        let outLoopCalled = Array<Option<ArrayList<Int64>>>(count, repeat: None)
        let targetChunks = SplitMin(count, width * 4)
        let chunkSize = (count + targetChunks - 1) / targetChunks
        let queue = TaskQueue(width)
        let results = ArrayList<TaskResult<Unit>>()
        var start: Int64 = 0
        while (start < count) {
            let chunkStart = start
            let chunkEnd = SplitMin(start + chunkSize, count)
            var chunkExprs: Int64 = 0
            for (u in chunkStart..chunkEnd) { chunkExprs += items[u].exprNum }
            results.add(queue.AddTask<Unit>({ =>
                for (u in chunkStart..chunkEnd) {
                    let (aff, loopTargets) = ScanArenaDetached(u, items[u].body, declarations)
                    if (!aff.isEmpty()) { outAffinity[u] = Some(aff) }
                    if (!loopTargets.isEmpty()) { outLoopCalled[u] = Some(loopTargets) }
                }
            }, priority: UInt64(chunkExprs)))
            start = chunkEnd
        }
        queue.RunAndWaitForAllTasksCompleted()
        var firstFailure: Option<Exception> = None
        for (result in results) {
            try {
                result.get()
            } catch (e: Exception) {
                if (firstFailure.isNone()) { firstFailure = Some(e) }
            }
        }
        if (let Some(e) <- firstFailure) { throw e }
        // Deterministic merge in node-index order so symmetric affinity and loopCalled
        // match the serial scan identically.
        for (u in 0..count) {
            if (let Some(aff) <- outAffinity[u]) {
                let item = items[u]
                for ((v, w) in aff) {
                    item.affinity[v] = (item.affinity.get(v) ?? 0) + w
                    items[v].affinity[u] = (items[v].affinity.get(u) ?? 0) + w
                }
            }
            if (let Some(targets) <- outLoopCalled[u]) {
                for (v in targets) {
                    items[v].loopCalled = true
                }
            }
        }
    }

    private func ScanArenaDetached(u: Int64, reader: ChirFuncArena,
        declarations: ArenaCGDeclarations): (HashMap<Int64, Int64>, ArrayList<Int64>) {
        let localAffinity = HashMap<Int64, Int64>()
        let loopTargets = ArrayList<Int64>()
        let item = items[u]
        let root = reader.ReadGroup(reader.RootGroup())
        let blocks = ArenaSpan(start: root.blockStart, len: root.blockLen)
        let loops = if (root.entry != ARENA_INVALID_ID) {
            ComputeLoopBlockIds<BlockId>(root.entry, { block => Int64(block) },
                { block => ArenaBlockSuccessors(reader, block) }, { block =>
                    let count = Int64(reader.ReadBlock(block).predLen)
                    let predecessors = ArrayList<BlockId>(count)
                    for (i in 0..count) { predecessors.add(reader.Predecessor(block, UInt32(i))) }
                    predecessors
                })
        } else { HashSet<Int64>() }
        for (i in 0..Int64(blocks.len)) {
            let block = reader.IdAt(blocks, UInt32(i))
            let weight = if (loops.contains(Int64(block))) { LOOP_CALL_WEIGHT } else { BASE_CALL_WEIGHT }
            var expr = reader.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let kind = ArenaExprKind(reader.ReadExpr(expr).kind)
                items[u].backendCost += BackendExprExtra(kind)
                let direct = kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY
                if (direct || kind == ExprKind.GET_INSTANTIATE_VALUE || kind == ExprKind.INVOKE ||
                    kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKE || kind == ExprKind.TRY_INVOKESTATIC) {
                    let callee = reader.Operand(expr, 0)
                    if (ArenaValueTag(callee) == ARENA_FUNCTION && let Some(v) <- ResolveTarget(reader, callee, declarations)) {
                        if (u == v) {
                            if (kind != ExprKind.GET_INSTANTIATE_VALUE) { item.eligible = false }
                        } else {
                            let w = if (direct) { weight } else { BASE_CALL_WEIGHT }
                            if (direct) {
                                item.calls[v] = (item.calls.get(v) ?? 0) + w
                                if (weight == LOOP_CALL_WEIGHT) { loopTargets.add(v) }
                            }
                            localAffinity[v] = (localAffinity.get(v) ?? 0) + w
                        }
                    }
                } else if (kind == ExprKind.LAMBDA || kind == ExprKind.SPAWN ||
                    kind == ExprKind.START_REGION || kind == ExprKind.END_REGION) {
                    item.eligible = false
                }
                expr = reader.ReadLink(expr).next
            }
        }
        return (localAffinity, loopTargets)
    }

    private func ScanArena(u: Int64, reader: ChirFuncArena, declarations: ArenaCGDeclarations): Unit {
        let root = reader.ReadGroup(reader.RootGroup())
        let blocks = ArenaSpan(start: root.blockStart, len: root.blockLen)
        let loops = if (root.entry != ARENA_INVALID_ID) {
            ComputeLoopBlockIds<BlockId>(root.entry, { block => Int64(block) },
                { block => ArenaBlockSuccessors(reader, block) }, { block =>
                    let count = Int64(reader.ReadBlock(block).predLen)
                    let predecessors = ArrayList<BlockId>(count)
                    for (i in 0..count) { predecessors.add(reader.Predecessor(block, UInt32(i))) }
                    predecessors
                })
        } else { HashSet<Int64>() }
        for (i in 0..Int64(blocks.len)) {
            let block = reader.IdAt(blocks, UInt32(i))
            let weight = if (loops.contains(Int64(block))) { LOOP_CALL_WEIGHT } else { BASE_CALL_WEIGHT }
            var expr = reader.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let kind = ArenaExprKind(reader.ReadExpr(expr).kind)
                items[u].backendCost += BackendExprExtra(kind)
                let direct = kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY
                if (direct || kind == ExprKind.GET_INSTANTIATE_VALUE || kind == ExprKind.INVOKE ||
                    kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKE || kind == ExprKind.TRY_INVOKESTATIC) {
                    let callee = reader.Operand(expr, 0)
                    if (ArenaValueTag(callee) == ARENA_FUNCTION && let Some(v) <- ResolveTarget(reader, callee, declarations)) {
                        RecordEdge(u, v, kind, direct, weight)
                    }
                } else if (kind == ExprKind.LAMBDA || kind == ExprKind.SPAWN ||
                    kind == ExprKind.START_REGION || kind == ExprKind.END_REGION) {
                    items[u].eligible = false
                }
                expr = reader.ReadLink(expr).next
            }
        }
    }

    private func RecordEdge(u: Int64, v: Int64, kind: ExprKind, direct: Bool, weight: Int64): Unit {
        let item = items[u]
        if (u == v) {
            // A virtual call can dispatch back to this method too.
            if (kind != ExprKind.GET_INSTANTIATE_VALUE) { item.eligible = false }
            return
        }
        let w = if (direct) { weight } else { BASE_CALL_WEIGHT }
        if (direct) {
            item.calls[v] = (item.calls.get(v) ?? 0) + w
            if (weight == LOOP_CALL_WEIGHT) { items[v].loopCalled = true }
        }
        item.affinity[v] = (item.affinity.get(v) ?? 0) + w
        items[v].affinity[u] = (items[v].affinity.get(u) ?? 0) + w
    }

    private func Root(i: Int64): Int64 {
        var r = i
        while (r != roots[r]) {
            roots[r] = roots[roots[r]]
            r = roots[r]
        }
        return r
    }

    private func Coalesce(cap: Int64): Unit {
        let boundedCap = SplitMin(CGU_COALESCE_MAX_WOPS, cap)
        // Phase 1: Dominant-caller helper co-location (Blood-inspired 75% threshold).
        // Anchor small helpers to their dominant direct caller so they share one CGU
        // and inline directly without cross-CGU available_externally duplication.
        let totalIn = Array<Int64>(items.size, repeat: 0)
        let domCaller = Array<Int64>(items.size, repeat: -1)
        let domWeight = Array<Int64>(items.size, repeat: 0)
        for (u in 0..items.size) {
            for ((v, w) in items[u].calls) {
                totalIn[v] += w
                if (w > domWeight[v] || (w == domWeight[v] && (domCaller[v] < 0 || u < domCaller[v]))) {
                    domWeight[v] = w
                    domCaller[v] = u
                }
            }
        }
        let domEdges = ArrayList<SplitEdge>()
        for (v in 0..items.size) {
            let u = domCaller[v]
            if (u >= 0 && u != v && items[v].internalHelper && items[v].exprNum <= CGU_DOM_COLOCATE_MAX_EXPRS &&
                items[u].coldOrGlue == items[v].coldOrGlue &&
                domWeight[v] * CGU_DOM_CALLER_DEN >= totalIn[v] * CGU_DOM_CALLER_NUM) {
                domEdges.add((domWeight[v], u, v))
            } else {
                domCaller[v] = -1
            }
        }
        sort(domEdges, by: { a: SplitEdge, b: SplitEdge =>
            if (a[0] != b[0]) { b[0].compare(a[0]) } else if (a[1] != b[1]) { a[1].compare(b[1]) }
            else { a[2].compare(b[2]) }
        })
        // Union-find roots are chosen by index, so they cannot tell us how
        // deeply nested a helper is. Keep the directed forest separately.
        // Edges arrive by weight, possibly joining two existing subtrees.
        let parents = Array<Int64>(items.size, repeat: -1)
        let heights = Array<Int64>(items.size, repeat: 0)
        for ((_, u, v) in domEdges) {
            let a = Root(u)
            let b = Root(v)
            // A caller may itself exceed the general affinity budget. Allow
            // its helpers to follow it up to the hard cluster limit.
            if (a == b || sizes[a] + sizes[b] > CGU_COALESCE_MAX_WOPS) { continue }
            var ancestor = u
            var depth = 1
            while (parents[ancestor] >= 0) {
                ancestor = parents[ancestor]
                depth++
            }
            if (depth + heights[b] > CGU_DOM_MAX_HOPS) { continue }
            parents[v] = u
            let root = SplitMin(a, b)
            heights[root] = SplitMax(heights[a], depth + heights[b])
            roots[SplitMax(a, b)] = root
            sizes[root] += sizes[SplitMax(a, b)]
        }

        // Phase 2: General call-affinity coalescing under the bounded weighted-op ceiling.
        let edges = ArrayList<SplitEdge>()
        for (u in 0..items.size) {
            for ((v, weight) in items[u].affinity where u < v && items[u].coldOrGlue == items[v].coldOrGlue) {
                // Do not retry a dominant edge rejected by the depth or cost limit.
                if (domCaller[v] == u || domCaller[u] == v) { continue }
                var score = weight
                if (SplitMin(items[u].exprNum, items[v].exprNum) <= 80) { score += 10 }
                if (items[u].parentDef.isSome() && items[u].parentDef == items[v].parentDef) { score += 2 }
                edges.add((score, u, v))
            }
        }
        sort(edges, by: { a: SplitEdge, b: SplitEdge =>
            if (a[0] != b[0]) { b[0].compare(a[0]) } else if (a[1] != b[1]) { a[1].compare(b[1]) }
            else { a[2].compare(b[2]) }
        })
        for ((_, u, v) in edges) {
            let a = Root(u)
            let b = Root(v)
            if (a != b && sizes[a] + sizes[b] <= boundedCap) {
                roots[SplitMax(a, b)] = SplitMin(a, b)
                sizes[SplitMin(a, b)] += sizes[SplitMax(a, b)]
            }
        }
    }

    // Each owned root contributes once per reachable callee, using its strongest
    // path. Limit the path, not a global visited set: a shorter second path
    // can reach a descendant that would exceed the first path's size bound.
    private func CollectRefs(u: Int64, parentWeight: Int64, remaining: Int64, depth: Int64,
        path: HashSet<Int64>, best: HashMap<Int64, Int64>): Unit {
        for ((v, edge) in items[u].calls where items[v].eligible && !path.contains(v)) {
            let cost = items[v].exprNum
            if (cost > remaining) { continue }
            let weight = if (depth == 1) { edge * 4 } else { SplitMin(parentWeight / 2, edge * 4) }
            best[v] = SplitMax(best.get(v) ?? 0, weight)
            if (depth < 3 && remaining > cost) {
                path.add(v)
                CollectRefs(v, weight, remaining - cost, depth + 1, path, best)
                path.remove(v)
            }
        }
    }

    func Assign(parts: ArrayList<SubCHIRPackage>, cache: HashMap<String, Int64>,
        importsEnabled: Bool, adaptive: Bool): ArrayList<HashMap<Int64, Int64>> {
        // Keep several movable clusters per module. The small-package floor
        // allows a 256-expression cluster plus four function headers.
        Coalesce(SplitMax(256 + 4 * FUNCTION_COST, rest / (parts.size * 4)))
        let members = HashMap<Int64, ArrayList<Int64>>()
        let clusters = ArrayList<Int64>()
        for (u in 0..items.size) {
            let r = Root(u)
            if (u == r) {
                members[r] = ArrayList<Int64>()
                clusters.add(r)
            }
            members[r].add(u)
        }
        sort(clusters, by: { a: Int64, b: Int64 =>
            if (sizes[a] != sizes[b]) { sizes[b].compare(sizes[a]) } else { a.compare(b) }
        })
        let slack = SplitMax(128, rest / (parts.size * 40))
        // Isolate cold/init clusters into the mainModule (package-init) bucket when either
        // we have >= 8 partitions (mirroring Blood's k >= 8 rule) or cold/init work is at
        // least one shard's share of total work. Avoiding a dedicated cold bucket when cold
        // work is tiny on small k (e.g. k == 4) prevents starving hot parallel workers.
        var coldBucket: Int64 = -1
        if (parts.size >= 4) {
            var coldCount: Int64 = 0
            var hotCount: Int64 = 0
            var coldCost: Int64 = 0
            var hotCost: Int64 = 0
            for (u in 0..items.size) {
                if (items[u].coldOrGlue) { coldCount++; coldCost += items[u].backendCost }
                else { hotCount++; hotCost += items[u].backendCost }
            }
            let totalCost = coldCost + hotCost
            let worthDedicatedBucket = parts.size >= 8 || coldCost * parts.size >= totalCost
            if (worthDedicatedBucket && coldCount >= 2 && hotCount >= parts.size - 1 && coldCost <= hotCost) {
                for (p in 0..parts.size) {
                    if (parts[p].mainModule) { coldBucket = p; break }
                }
            }
        }
        let partRefs = ArrayList<HashMap<Int64, Int64>>(parts.size)
        for (_ in parts) { partRefs.add(HashMap<Int64, Int64>()) }
        for (r in clusters) {
            let clusterRefs = HashMap<Int64, Int64>()
            let weights = Array<Int64>(parts.size + 1, repeat: 0)
            var clusterAllCold = true
            for (u in members[r]) {
                if (!items[u].coldOrGlue) { clusterAllCold = false }
                if (importsEnabled && !items[u].calls.isEmpty()) {
                    let refs = HashMap<Int64, Int64>()
                    CollectRefs(u, 0, 160, 1, HashSet<Int64>([u]), refs)
                    for ((v, weight) in refs) { clusterRefs[v] = (clusterRefs.get(v) ?? 0) + weight }
                }
                for ((v, weight) in items[u].affinity where items[v].owner >= 0) {
                    weights[items[v].owner] += weight
                }
            }
            var best: Int64 = 0
            if (coldBucket >= 0 && clusterAllCold &&
                parts[coldBucket].backendCost + sizes[r] <= CGU_MAX_WEIGHTED_OPS) {
                best = coldBucket
            } else {
                var initBest = false
                for (p in 0..parts.size) {
                    if (coldBucket >= 0 && !clusterAllCold && p == coldBucket) { continue }
                    if (!initBest || parts[p].backendCost < parts[best].backendCost) {
                        best = p
                        initBest = true
                    }
                }
                // Work limits apply to placement too, including the affinity
                // slack. Reclaim a reserved cold bucket before spilling. Jobs
                // bound concurrent workers, not the number of queued modules.
                let remaining = CGU_MAX_WEIGHTED_OPS - sizes[r]
                if (parts[best].backendCost > remaining && coldBucket >= 0 &&
                    parts[coldBucket].backendCost < parts[best].backendCost) {
                    best = coldBucket
                    coldBucket = -1
                }
                if (adaptive && parts[best].backendCost > 0 && parts[best].backendCost > remaining &&
                    parts.size < CGU_ADAPTIVE_MAX_SHARDS) {
                    best = parts.size
                    parts.add(SubCHIRPackage(best + 1, index: best))
                    partRefs.add(HashMap<Int64, Int64>())
                }
                // An indivisible large body or a fixed shard count can make
                // the ceiling impossible. In that case use the lightest part.
                let limit = SplitMin(remaining, parts[best].backendCost + slack)
                for (p in 0..parts.size where parts[p].backendCost <= limit) {
                    if (coldBucket >= 0 && !clusterAllCold && p == coldBucket) { continue }
                    for (v in clusterRefs.keys() where partRefs[p].contains(v)) { weights[p] += items[v].exprNum }
                }
                for (p in 0..parts.size where parts[p].backendCost <= limit) {
                    if (coldBucket >= 0 && !clusterAllCold && p == coldBucket) { continue }
                    if (weights[p] > weights[best] || (weights[p] == weights[best] &&
                        (parts[p].backendCost < parts[best].backendCost ||
                        (parts[p].backendCost == parts[best].backendCost && p < best)))) { best = p }
                }
            }
            for ((v, weight) in clusterRefs) { partRefs[best][v] = (partRefs[best].get(v) ?? 0) + weight }
            for (u in members[r]) {
                let item = items[u]
                if (let Some(owner) <- cache.get(item.name)) {
                    // This symbol already has a body; don't emit or import the discarded node.
                    item.owner = owner
                    item.eligible = false
                    continue
                }
                item.owner = best
                cache[item.name] = best
                if (parts[best].AddFunction(item.fn)) { parts[best].ChargeBody(item.exprNum, item.backendCost) }
            }
        }
        return partRefs
    }

    func SelectImports(parts: ArrayList<SubCHIRPackage>, ctx: CGPkgContext, refs: ArrayList<HashMap<Int64, Int64>>): Unit {
        var genericCopies: Int64 = 0
        var ordinaryCopies: Int64 = 0
        for (part in parts) {
            let p = part.subCHIRPackageIdx
            let weights = refs[p]
            let candidates = ArrayList<Int64>()
            for (v in weights.keys() where items[v].eligible && items[v].owner != p) { candidates.add(v) }
            sort(candidates, by: { a: Int64, b: Int64 =>
                if (weights[a] != weights[b]) { weights[b].compare(weights[a]) }
                else if (items[a].exprNum != items[b].exprNum) { items[a].exprNum.compare(items[b].exprNum) }
                else { a.compare(b) }
            })
            var budget = SplitMin(1500, SplitMax(400, part.exprNumInChirFuncs / 4))
            if (parts.size >= 16) { budget = SplitMin(budget, SplitMax(192, part.exprNumInChirFuncs / 12)) }
            for (v in candidates where items[v].exprNum <= budget &&
                items[v].backendCost + part.backendCost <= CGU_MAX_WEIGHTED_OPS) {
                if (part.AddImportedInlineFunc(items[v].fn)) {
                    if (items[v].fn.TestAttr(Attribute.GENERIC_INSTANTIATED)) { genericCopies++ } else { ordinaryCopies++ }
                    part.ChargeBody(items[v].exprNum, items[v].backendCost, imported: true)
                    budget -= items[v].exprNum
                }
            }
        }
        if (ctx.GetGlobalOptions().enableTimer) {
            ProfileRecorder.RecordCodeInfo("CHIR imported generic instances", genericCopies)
            ProfileRecorder.RecordCodeInfo("CHIR imported ordinary bodies", ordinaryCopies)
        }
    }
}
