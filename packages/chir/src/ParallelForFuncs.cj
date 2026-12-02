package cjcj::chir

import std.env.getVariable

import std.collection.*
import std.core.Box as CoreBox
import std.sync.{AtomicBool, AtomicInt64}
import cjcj::utils.{TaskQueue, TaskResult}

private class FunctionPassSlot<T> {
    var result: Option<T> = None
    var allocations: Option<ArrayList<Value>> = None
    var publish: Option<() -> Unit> = None
}

// A Cangjie thread owns the log for its active callback. Values register once
// under their user mutex, so the join only has to visit lists that changed.
let orderedPassUsers = ThreadLocal<ArrayList<Value>>()

func WithOrderedUsers<T>(changed: ArrayList<Value>, pass: () -> T): T {
    let outer = orderedPassUsers.get()
    orderedPassUsers.set(Some(changed))
    try { return pass() } finally { orderedPassUsers.set(outer) }
}

private func FunctionOrder(funcs: ArrayList<Function>): HashMap<Int64, Int64> {
    let owners = HashMap<Int64, Int64>()
    for (i in 0..funcs.size) {
        let id = funcs[i].nodeId
        if (owners.contains(id)) { throw IllegalArgumentException("duplicate CHIR function owner") }
        owners[id] = i
    }
    return owners
}

// Each task owns its builder. Each input owns its output slot, even when the
// concurrency budget runs several tasks on one thread. Never publish on failure.
public func ParallelForFuncs<T>(funcs: ArrayList<Function>, builder: CHIRBuilder, jobs: Int64,
    pass: (Function, CHIRBuilder) -> T, orderGlobalUsers!: Bool = false): ArrayList<T> {
    let owners = FunctionOrder(funcs)
    let completed = ArrayList<T>(funcs.size)
    if (jobs <= 1 || funcs.size <= 1) {
        for (fn in funcs) { completed.add(pass(fn, builder)) }
        return completed
    }
    let slots = Array<FunctionPassSlot<T>>(funcs.size, { _ => FunctionPassSlot<T>() })
    let logs = Array<ArrayList<Value>>(if (jobs < funcs.size) { jobs } else { funcs.size }, { _ => ArrayList<Value>() })
    let publishArmed = AtomicBool(false)
    let owner = Thread.currentThread.id
    let newWorker = builder.FunctionWorkerFactory({ => publishArmed.load() && Thread.currentThread.id == owner })
    try {
        builder.context.WithFunctionWorkers({ =>
            RunPassWorkers(funcs.size, jobs, { w =>
                let local = newWorker(w)
                { i: Int64 =>
                    local.SetCompileTimeValueMark(builder.GetCompileTimeValueMark())
                    slots[i].result = Some(if (orderGlobalUsers) {
                        WithOrderedUsers<T>(logs[w], { => pass(funcs[i], local) })
                    } else { pass(funcs[i], local) })
                    if (orderGlobalUsers && !local.GetUnpublishedValues().isEmpty()) {
                        slots[i].allocations = Some(local.GetUnpublishedValues())
                    }
                    slots[i].publish = local.FinishFunction()
                }
            })
        })
        for (i in 0..funcs.size) {
            if (let Some(values) <- slots[i].allocations) {
                for (value in values) {
                    if (value.IsFunc()) { owners[value.nodeId] = i }
                }
            }
        }
        for (changed in logs) {
            for (v in changed) { v.OrderNewUsers(v.passUserPrefix, owners) }
        }
        publishArmed.store(true)
        for (slot in slots) {
            if (let Some(publish) <- slot.publish) { publish() }
            completed.add(slot.result.getOrThrow())
        }
    } finally {
        for (changed in logs) { for (v in changed) { v.passUserPrefix = -1 } }
    }
    return completed
}

// Results.VisitWith also simulates instance-variable initializer bodies. A
// propagation pass can therefore rewrite the initializer from its caller.
public func ParallelForPropagation<T>(funcs: ArrayList<Function>, builder: CHIRBuilder, jobs: Int64,
    pass: (Function, CHIRBuilder) -> T): ArrayList<T> {
    let _ = FunctionOrder(funcs)
    let callers = HashSet<Int64>()
    let callsInit = MapPassInputs<Function, Bool>(funcs, jobs, { fn =>
        let found = CoreBox<Bool>(false)
        Visitor.Visit(fn, { expr: Expression =>
            if (TryGetInstanceVarInitFromApply(expr).isSome()) {
                found.value = true
                return VisitResult.STOP
            }
            VisitResult.CONTINUE
        })
        found.value
    })
    for (i in 0..funcs.size) { if (callsInit[i]) { callers.add(funcs[i].nodeId) } }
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

// Runs a function-local pass over funcs. A task may only write the body it was given and global-user
// lists (AddUserOnly/RemoveUserOnly lock those); all results are drained before the first failure is rethrown.
func RunFunctionLocalPass<T>(funcs: Collection<Function>, threadNum: Int64, pass: (Function) -> T,
    passName!: String = "function-local"): ArrayList<T> {
    let taskQueue = TaskQueue(threadNum)
    let results = ArrayList<TaskResult<T>>()
    let trace = (getVariable("CJCJ_BACKEND_CONCURRENCY_TRACE") ?? "") == "1"
    for (fn in funcs) {
        results.add(taskQueue.AddTask<T>({ =>
            if (trace) {
                let worker = Thread.currentThread.id
                eprintln("CHIR_FUNCTION_TASK begin pass=${passName} function=${fn.GetIdentifier()} worker=${worker}")
                try { return pass(fn) } finally {
                    eprintln("CHIR_FUNCTION_TASK end pass=${passName} function=${fn.GetIdentifier()} worker=${worker}")
                }
            }
            return pass(fn)
        }, priority: UInt64(fn.GetBody().getOrThrow().GetBlocksRef().size)))
    }
    taskQueue.RunAndWaitForAllTasksCompleted()
    let completed = ArrayList<T>()
    var firstFailure: Option<Exception> = None
    for (result in results) {
        try {
            completed.add(result.get())
        } catch (e: Exception) {
            if (firstFailure.isNone()) { firstFailure = Some(e) }
        }
    }
    if (let Some(e) <- firstFailure) { throw e }
    return completed
}
