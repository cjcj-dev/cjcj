package cjcj::chir

// A worker owns each mutable function for the entire callback. Sparse declaration
// directories and detached bodies are valid. Join every worker even on failure.
func ArenaForEachFunction(pkg: ChirArenaPackage, jobs: Int64, visit: (FuncId, ChirFuncArena) -> Unit): Unit {
    ArenaRequire(jobs > 0, "expected positive arena worker count")
    let count = Int64(pkg.typeArena.FunctionCount())
    let workers = min(jobs, count)
    let run = { start: Int64 =>
        var i = start
        while (i < count) {
            let id = FuncId(i)
            if (let Some(body) <- pkg.GetBody(id)) { visit(id, body) }
            i += workers
        }
    }
    if (workers <= 1) { run(0); return }
    let tasks = Array<Future<Unit>>(workers, { i => spawn { run(i) } })
    var failure: Option<Exception> = None
    for (task in tasks) {
        try { task.get() } catch (e: Exception) { if (failure.isNone()) { failure = Some(e) } }
    }
    if (let Some(e) <- failure) { throw e }
}

public class ArenaLocalOptRunner {
    public static func RunOnPackage(pkg: ChirArenaPackage, jobs: Int64, loads!: Bool = true,
        getOrThrow!: Bool = true, allocates!: Bool = true): Int64 {
        let changes = Array<Int64>(Int64(pkg.typeArena.FunctionCount()), repeat: 0)
        ArenaForEachFunction(pkg, jobs, { id, body =>
            let fn = pkg.typeArena.ReadFunction(id)
            var count = 0
            if (!ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.SKIP_ANALYSIS)) {
                if (loads) { count += ArenaRedundantLoadElimination.Run(body) }
                if (getOrThrow) { count += ArenaRedundantGetOrThrowElimination.Run(body) }
            }
            if (allocates) { count += ArenaUselessAllocateElimination.Run(body) }
            changes[Int64(id)] = count
        })
        var count = 0
        for (n in changes) { count += n }
        if (count != 0) { pkg.RebuildGlobalUses() }
        return count
    }
}
