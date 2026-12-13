package cjcj::chir

import std.collection.ArrayList
import std.sync.AtomicInt64

class ArenaLocalEdits {
    let arena: ChirFuncArena

    init(arena: ChirFuncArena) {
        this.arena = arena
    }

    func Replace(from: ValId, to: ValId): Unit {
        arena.ReplaceUses(from, to)
    }

    func UpdateStaticReceiver(from: ValId, callee: ValId): Unit {
        if (ArenaValueTag(callee) != ARENA_FUNCTION) { return }
        let types = arena.Types()
        let method = types.ReadFunction(arena.ReadValue(callee).meta)
        if (method.owner == ARENA_INVALID_ID || !ArenaOptAttr(method.attrBits, method.attrHigh, Attribute.STATIC)) { return }
        let ty = types.ReadDefinition(method.owner).typeId
        ArenaRequire(ty != ARENA_INVALID_ID, "static member function is missing its receiver type")
        for (i in 0..Int64(arena.ReadValue(from).userLen)) {
            let user = arena.User(from, UInt32(i))
            let kind = ArenaKind(arena, user)
            if ((kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) && arena.Operand(user, 0) == from) {
                arena.SetApplyThisType(user, ty)
            }
        }
    }

    func Remove(expr: ExprId): Unit {
        arena.RemoveExpr(expr)
    }

    func RemoveTry(expr: ExprId, preserveLocation: Bool): Unit {
        let block = arena.ReadLink(expr).parent
        let target = arena.Operand(expr, arena.FirstSuccessor(expr))
        let loc = if (preserveLocation) { arena.ReadExpr(expr).packedLoc } else { 0u64 }
        Remove(expr)
        let _ = arena.AppendExpr(block, ExprKind.GOTO, [target], loc: loc)
    }
}

func ArenaIndexOfValue(id: ValId): Int64 { Int64(ArenaValueIndex(id)) }

func ArenaKind(arena: ChirFuncArena, expr: ExprId): ExprKind { ArenaExprKind(arena.ReadExpr(expr).kind) }

func ArenaHasAttr(bits: (UInt64, UInt64), attr: Attribute): Bool {
    let index = AttributeIndex(attr)
    let word = if (index < 64) { bits[0] } else { bits[1] }
    return (word & (1u64 << UInt64(index % 64))) != 0
}

func ArenaBlockAt(arena: ChirFuncArena, group: GroupSlot, index: UInt32): BlockId {
    arena.IdAt(ArenaSpan(start: group.blockStart, len: group.blockLen), index)
}

// A worker owns each mutable function for the entire callback. Sparse declaration
// directories and detached bodies are valid. Join every worker even on failure.
func ArenaForEachFunction(pkg: ChirArenaPackage, jobs: Int64, visit: (FuncId, ChirFuncArena) -> Unit): Unit {
    ArenaForEachFunctionWorker(pkg, jobs, { _ => visit })
}

func ArenaForEachFunctionWorker(pkg: ChirArenaPackage, jobs: Int64,
    worker: (Int64) -> ((FuncId, ChirFuncArena) -> Unit)): Unit {
    ArenaRequire(jobs > 0, "expected positive arena worker count")
    let bodies = pkg.SnapshotBodies()
    ArenaRunSlotWorkers(bodies.size, jobs, { w =>
        let visit = worker(w)
        { i: Int64 => if (let Some(body) <- bodies[i]) { visit(UInt32(i), body) } }
    })
}

// Dynamic slot claiming. Function sizes in one package differ by orders of
// magnitude, so a static `i += workers` stride left whole workers idle behind
// one heavy stripe. Each slot is still visited exactly once, by exactly one
// worker, and worker ids stay in 0..min(jobs, count): callers that index
// per-worker scratch by worker id (ArenaCallGraph direct-call counts) or keep
// per-worker memo caches consulted only inside the parallel phase
// (ArenaTypeSummaries) see the same contract as before. Results are written to per-slot storage by callers,
// so output is independent of which worker claims a slot.
func ArenaRunSlotWorkers(count: Int64, jobs: Int64, worker: (Int64) -> ((Int64) -> Unit)): Unit {
    let workers = min(jobs, count)
    if (workers <= 0) { return }
    if (workers == 1) {
        let visit = worker(0)
        for (i in 0..count) { visit(i) }
        return
    }
    let perWorker = count / workers / 4
    let chunk = if (perWorker < 1) { 1 } else if (perWorker > 16) { 16 } else { perWorker }
    let next = AtomicInt64(0)
    let tasks = Array<Future<Unit>>(workers, { w =>
        spawn {
            let visit = worker(w)
            while (true) {
                let begin = next.fetchAdd(chunk)
                if (begin >= count) { break }
                let end = min(begin + chunk, count)
                for (i in begin..end) { visit(i) }
            }
        }
    })
    var failure: Option<Exception> = None
    for (task in tasks) {
        try { task.get() } catch (e: Exception) { if (failure.isNone()) { failure = Some(e) } }
    }
    if (let Some(e) <- failure) { throw e }
}

func MapPassInputs<I, O>(items: ArrayList<I>, jobs: Int64, visit: (I) -> O): ArrayList<O> {
    let result = ArrayList<O>(items.size)
    if (jobs <= 1 || items.size <= 1) {
        for (item in items) { result.add(visit(item)) }
    } else {
        let slots = Array<Option<O>>(items.size, repeat: None)
        ArenaRunSlotWorkers(items.size, jobs, { _ => { i: Int64 => slots[i] = Some(visit(items[i])) } })
        for (slot in slots) { result.add(slot.getOrThrow()) }
    }
    return result
}

// These passes only drop CFG edges. A saved CR01 predecessor permutation
// remains valid exactly while its block retains the same predecessor count.
func RunArenaLocalPass(pkg: ChirArenaPackage, jobs: Int64, run: (ChirFuncArena) -> Int64): Int64 {
    let changes = Array<Int64>(Int64(pkg.typeArena.FunctionCount()), repeat: 0)
    try {
        ArenaForEachFunction(pkg, jobs, { id, body =>
            let i = Int64(id)
            changes[i] = -1
            changes[i] = run(body)
        })
    } catch (e: Exception) {
        pkg.MarkGlobalUsesDirty()
        throw e
    } finally {
        let order = pkg.wireMetadata.predecessorOrder
        let stale = ArrayList<UInt64>(0)
        for ((key, saved) in order) {
            let id = UInt32(key >> 32)
            if (Int64(id) >= changes.size || changes[Int64(id)] == 0) { continue }
            if (let Some(body) <- pkg.GetBody(id)) {
                let block = UInt32(key & 0xffffffff)
                if (saved.size != Int64(body.ReadBlock(block).predLen)) { stale.add(key) }
            }
        }
        for (key in stale) { order.remove(key) }
    }
    var count = 0
    for (n in changes) { count += n }
    if (count != 0) { pkg.MarkGlobalUsesDirty() }
    return count
}

func ArenaAttr(attr: Attribute): UInt64 { 1u64 << UInt64(AttributeIndex(attr) % 64) }

func ArenaTypeIs(types: ChirTypeReader, id: ChirTypeId, kind: TypeKind): Bool {
    return id != ARENA_INVALID_ID && types.ReadType(id).kind == UInt8(TypeKindIndex(kind))
}

func ArenaFuncResult(types: ChirTypeReader, signature: ChirTypeId): ChirTypeId {
    return types.TypeArgument(signature, types.ReadType(signature).argLen - 1)
}

func ArenaOptAttr(low: UInt64, high: UInt64, attr: Attribute): Bool {
    ArenaHasAttr((low, high), attr)
}

func ArenaOptKind(types: ChirTypeReader, id: ChirTypeId, kind: TypeKind): Bool {
    id != ARENA_INVALID_ID && types.ReadType(id).kind == UInt8(TypeKindIndex(kind))
}

func ArenaOptParameters(body: ChirBodyReader, group: GroupSlot): Array<ValId> {
    Array<ValId>(Int64(group.paramLen), { i =>
        body.IdAt(ArenaSpan(start: group.paramStart, len: group.paramLen), UInt32(i))
    })
}

// The matching allocation must reach the fill with its zeroed payload intact.
public func ArenaIsFreshArrayFill(body: ChirBodyReader, initialization: ExprId, array: ValId, length: ValId): Bool {
    FreshArrayFill(body, initialization, array, length, ARENA_INVALID_ID)
}

func FreshArrayFill(body: ChirBodyReader, initialization: ExprId, array: ValId, length: ValId,
    constantLambda: ExprId): Bool {
    if (ArenaValueTag(array) != ARENA_LOCAL) { return false }
    let alloc = body.ReadValue(array).defExpr
    if (alloc == ARENA_INVALID_ID) { return false }
    let source = body.ReadLink(alloc).parent
    let target = body.ReadLink(initialization).parent
    var expr = match (ArenaExprKind(body.ReadExpr(alloc).kind)) {
        case ExprKind.RAW_ARRAY_ALLOCATE =>
            if (source != target) { return false }
            body.ReadLink(alloc).next
        case ExprKind.TRY_RAW_ARRAY_ALLOCATE =>
            let normal = body.Operand(alloc, body.FirstSuccessor(alloc))
            let block = body.ReadBlock(target)
            if (source == target || normal != block.value || block.predLen != 1) { return false }
            block.firstExpr
        case _ => return false
    }
    if (body.Operand(alloc, 0) != length) { return false }
    while (expr != ARENA_INVALID_ID && expr != initialization) {
        if (expr != constantLambda && body.OwnedGroups(expr).len != 0) { return false }
        for (i in 0..body.OperandCount(expr)) {
            if (body.Operand(expr, i) == array) { return false }
        }
        expr = body.ReadLink(expr).next
    }
    return expr == initialization
}

func ArenaAnnotationBits(body: ChirFuncArena, span: ArenaSpan, kind: UInt8, fallback: UInt64): UInt64 {
    for (i in 0..span.len) {
        let row = body.ReadAnnotation(span, i)
        if (row.kind == kind && row.present) { return row.bits }
    }
    return fallback
}

// Rewrites the expression's annotation rows as "every row of another kind, in order, then (kind, bits)".
// The span is read once (each ExprAnnotations call is a sparse-table lookup) and the result is sized
// exactly, so no intermediate ArrayList is grown and copied.
func ArenaSetExprAnnotation(body: ChirFuncArena, e: ExprId, kind: UInt8, bits: UInt64): Unit {
    let span = body.ExprAnnotations(e)
    var kept = 0
    for (i in 0..span.len) {
        if (body.ReadAnnotation(span, i).kind != kind) { kept++ }
    }
    let rows = Array<ArenaAnnotationSlot>(kept + 1, repeat: ArenaAnnotationSlot(kind, bits))
    var slot = 0
    for (i in 0..span.len) {
        let row = body.ReadAnnotation(span, i)
        if (row.kind != kind) {
            rows[slot] = row
            slot++
        }
    }
    body.SetExprAnnotations(e, rows)
}
