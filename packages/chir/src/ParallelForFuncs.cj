package cjcj::chir

import std.collection.*
import std.env.getVariable
import std.sync.AtomicInt64
import cjcj::utils.{TaskQueue, TaskResult}

func RunPassWorkers(count: Int64, jobs: Int64, worker: (Int64) -> ((Int64) -> Unit)): Unit {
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
