package cjcj::chir

import std.collection.*
import std.sync.AtomicInt64
import cjcj::utils.{TaskQueue, TaskResult}

private class FunctionPassSlot<T> {
    var result: Option<T> = None
    var allocations: Option<ArrayList<Value>> = None
    var publish: Option<() -> Unit> = None
}

// Each task owns its builder. Each input owns its output slot, even when the
// concurrency budget runs several tasks on one thread. Never publish on failure.
public func ParallelForFuncs<T>(funcs: ArrayList<Function>, builder: CHIRBuilder, jobs: Int64,
    pass: (Function, CHIRBuilder) -> T, orderGlobalUsers!: Bool = false): ArrayList<T> {
    let completed = ArrayList<T>(funcs.size)
    if (jobs <= 1 || funcs.size <= 1) {
        for (fn in funcs) { completed.add(pass(fn, builder)) }
        return completed
    }
    let slots = Array<FunctionPassSlot<T>>(funcs.size, { _ => FunctionPassSlot<T>() })
    let pkg = builder.context.GetCurPackage()
    let globals = ArrayList<GlobalValue>()
    if (orderGlobalUsers && (let Some(current) <- pkg)) {
        for (fn in current.GetGlobalFunctionsRef()) { globals.add(fn) }
        for (gv in current.GetGlobalVarsRef()) { globals.add(gv) }
        for (global in globals) { global.passUserPrefix = global.GetUsersCount() }
    }
    try {
        RunPassWorkers(funcs.size, jobs, { w =>
            let local = CHIRBuilder(builder.context, threadIdx: w, deferPackagePublication: true)
            { i: Int64 =>
                local.SetCompileTimeValueMark(builder.GetCompileTimeValueMark())
                slots[i].result = Some(pass(funcs[i], local))
                if (orderGlobalUsers && !local.GetUnpublishedValues().isEmpty()) {
                    slots[i].allocations = Some(local.GetUnpublishedValues())
                }
                slots[i].publish = local.FinishFunction()
            }
        })
        if (!globals.isEmpty()) {
            let owners = HashMap<Int64, Int64>()
            for (i in 0..funcs.size) {
                owners[funcs[i].nodeId] = i
                if (let Some(values) <- slots[i].allocations) {
                    for (value in values) {
                        if (value.IsFunc()) { owners[value.nodeId] = i }
                    }
                }
            }
            for (global in globals) { global.OrderNewUsers(global.passUserPrefix, owners) }
        }
        for (slot in slots) {
            if (let Some(publish) <- slot.publish) { publish() }
            completed.add(slot.result.getOrThrow())
        }
    } finally {
        for (global in globals) { global.passUserPrefix = -1 }
    }
    return completed
}

// Results.VisitWith also simulates instance-variable initializer bodies. A
// propagation pass can therefore rewrite the initializer from its caller.
public func ParallelForPropagation<T>(funcs: ArrayList<Function>, builder: CHIRBuilder, jobs: Int64,
    pass: (Function, CHIRBuilder) -> T): ArrayList<T> {
    let callers = HashSet<Int64>()
    for (fn in funcs) {
        if (!fn.IsInstanceVarInit()) { continue }
        for (user in fn.GetUsersRef()) {
            if (TryGetInstanceVarInitFromApply(user).isSome()) {
                if (let Some(owner) <- user.GetTopLevelFunc()) { callers.add(owner.nodeId) }
            }
        }
    }
    if (callers.isEmpty()) { return ParallelForFuncs<T>(funcs, builder, jobs, pass, orderGlobalUsers: true) }
    let runs = ArrayList<T>(funcs.size)
    let independent = ArrayList<Function>()
    let flush = { =>
        runs.add(all: ParallelForFuncs<T>(independent, builder, jobs, pass, orderGlobalUsers: true))
        independent.clear()
    }
    for (fn in funcs) {
        if (callers.contains(fn.nodeId)) {
            flush()
            runs.add(pass(fn, builder))
        } else {
            independent.add(fn)
        }
    }
    flush()
    return runs
}

private func RunPassWorkers(count: Int64, jobs: Int64, worker: (Int64) -> ((Int64) -> Unit)): Unit {
    let width = if (jobs < count) { jobs } else { count }
    let perWorker = count / width / 4
    let chunk = if (perWorker < 1) { 1 } else if (perWorker > 8) { 8 } else { perWorker }
    let next = AtomicInt64(0)
    let queue = TaskQueue(width)
    let tasks = ArrayList<TaskResult<Unit>>()
    for (w in 0..width) {
        tasks.add(queue.AddTask<Unit>({ =>
            let process = worker(w)
            while (true) {
                let begin = next.fetchAdd(chunk)
                if (begin >= count) { break }
                let end = if (chunk < count - begin) { begin + chunk } else { count }
                for (i in begin..end) { process(i) }
            }
        }))
    }
    queue.RunAndWaitForAllTasksCompleted()
    for (task in tasks) { task.get() }
}

func MapPassInputs<I, O>(items: ArrayList<I>, jobs: Int64, visit: (I) -> O): ArrayList<O> {
    let result = ArrayList<O>(items.size)
    if (jobs <= 1 || items.size <= 1) {
        for (item in items) { result.add(visit(item)) }
    } else {
        let slots = Array<Option<O>>(items.size, repeat: None)
        RunPassWorkers(items.size, jobs, { _ => { i: Int64 => slots[i] = Some(visit(items[i])) } })
        for (slot in slots) { result.add(slot.getOrThrow()) }
    }
    return result
}
