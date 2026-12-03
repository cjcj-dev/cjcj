package cjcj::chir

import std.collection.ArrayList

// A worker owns each mutable function for the entire callback. Sparse declaration
// directories and detached bodies are valid. Join every worker even on failure.
func ArenaForEachFunction(pkg: ChirArenaPackage, jobs: Int64, visit: (FuncId, ChirFuncArena) -> Unit): Unit {
    ArenaForEachFunctionWorker(pkg, jobs, { _ => visit })
}

func ArenaForEachFunctionWorker(pkg: ChirArenaPackage, jobs: Int64,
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

// These passes only drop CFG edges. A saved CR01 predecessor permutation
// remains valid exactly while its block retains the same predecessor count.
func RunArenaLocalPass(pkg: ChirArenaPackage, jobs: Int64, run: (ChirFuncArena) -> Int64): Int64 {
    let changes = Array<Int64>(Int64(pkg.typeArena.FunctionCount()), repeat: 0)
    try {
        ArenaForEachFunction(pkg, jobs, { id, body => changes[Int64(id)] = run(body) })
    } catch (e: Exception) {
        pkg.MarkGlobalUsesDirty()
        throw e
    } finally {
        let order = pkg.wireMetadata.predecessorOrder
        let stale = ArrayList<UInt64>()
        for ((key, saved) in order) {
            if (let Some(body) <- pkg.GetBody(UInt32(key >> 32))) {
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
