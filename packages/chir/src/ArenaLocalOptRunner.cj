package cjcj::chir

import std.collection.ArrayList
import std.sync.AtomicInt64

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

// Static `i += workers` striping, kept for callers whose deferred work reuses
// per-worker state after the parallel phase. ArenaDevirtualization's deferred
// `resume` closures run serially once the type arena is writable again and keep
// using the subtype memo of the worker that deferred them, so which functions
// share a memo must stay a fixed function of (jobs, function count).
func ArenaForEachFunctionWorkerStriped(pkg: ChirArenaPackage, jobs: Int64,
    worker: (Int64) -> ((FuncId, ChirFuncArena) -> Unit)): Unit {
    ArenaRequire(jobs > 0, "expected positive arena worker count")
    let bodies = pkg.SnapshotBodies()
    let count = bodies.size
    let workers = min(jobs, count)
    let run = { start: Int64 =>
        let visit = worker(start)
        var i = start
        while (i < count) {
            if (let Some(body) <- bodies[i]) { visit(UInt32(i), body) }
            i += workers
        }
    }
    if (workers == 0) { return }
    if (workers == 1) { run(0); return }
    let tasks = Array<Future<Unit>>(workers, { i => spawn { run(i) } })
    var failure: Option<Exception> = None
    for (task in tasks) {
        try { task.get() } catch (e: Exception) { if (failure.isNone()) { failure = Some(e) } }
    }
    if (let Some(e) <- failure) { throw e }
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

public class ArenaLocalOptRunner {
    public static func RunOnPackage(pkg: ChirArenaPackage, jobs: Int64, loads!: Bool = true,
        getOrThrow!: Bool = true, allocates!: Bool = true, debugLoads!: Bool = false): Int64 {
        return pkg.typeArena.WithReadOnlyTypes({ =>
            RunArenaLocalPass(pkg, jobs, { body =>
                let fn = pkg.typeArena.ReadFunction(body.FunctionId())
                var count = 0
                if (!ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.SKIP_ANALYSIS)) {
                    if (loads) { count += ArenaRedundantLoadElimination.Run(body, isDebug: debugLoads) }
                    if (getOrThrow) { count += ArenaRedundantGetOrThrowElimination.Run(body) }
                }
                if (allocates) { count += ArenaUselessAllocateElimination.Run(body) }
                count
            })
        })
    }
}
