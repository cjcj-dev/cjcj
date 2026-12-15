package cjcj::driver

import std.collection.*
import cjcj::basic.Errorln
import cjcj::utils.{ConcurrencyBudget, ProfileRecorder, Semaphore}

// Mirrors Driver/Job.cpp:30-69, using blocking OS waits instead of 200us polling.
// Failures are reported through Errorln with the failed tool's command string, as the C++ driver does
// with Errorf; the numeric task id only keys the checklist.
private func RecordFinishedTool(command: Int64, state: ToolFutureState, future: ToolFuture,
    tools: HashMap<Int64, Tool>, finishedCommands: ArrayList<Int64>, succeeded: ArrayList<Int64>): Bool {
    if (state == ToolFutureState.FAILED) {
        if (!ConcurrencyBudget.Get().IsEnabled()) {
            Semaphore.Get().Release()
        }
        let tool = tools[command]
        let commandString = tool.GetCommandString()
        Errorln("${commandString}: command failed with exit code ${future.exitCode} (use -V to see invocation)")
        finishedCommands.add(command)
        return false
    }
    if (state == ToolFutureState.SUCCESS) {
        if (!ConcurrencyBudget.Get().IsEnabled()) {
            Semaphore.Get().Release()
        }
        finishedCommands.add(command)
        succeeded.add(command)
    }
    return true
}

private func CheckExecuteResult(checklist: TreeMap<Int64, ToolFuture>, tools: HashMap<Int64, Tool>,
    _: Job, returnIfAnyToolFinished!: Bool = false, succeeded!: ArrayList<Int64> = ArrayList<Int64>()): Bool {
    var success = true
    while (!checklist.isEmpty()) {
        let totalTasks = checklist.size
        let finishedCommands = ArrayList<Int64>()
        if (totalTasks == 1) {
            for ((command, future) in checklist) {
                let state = future.Wait()
                if (!RecordFinishedTool(command, state, future, tools, finishedCommands, succeeded)) {
                    success = false
                }
            }
        } else {
            for ((command, future) in checklist) {
                let state = future.TryGetState()
                if (!RecordFinishedTool(command, state, future, tools, finishedCommands, succeeded)) {
                    success = false
                }
            }
        }
        for (command in finishedCommands) {
            checklist.remove(command)
        }
        if (returnIfAnyToolFinished && totalTasks != checklist.size) {
            return success
        }
        if (!checklist.isEmpty() && finishedCommands.isEmpty()) {
            WaitForAnyToolFuture(checklist)
        }
    }
    return success
}

public class Job {
    private var backend: Option<Backend> = None
    private var verbose: Bool = false

    public init() {}

    public func Assemble(driverOptions: DriverOptions, driver: Driver): Bool {
        if (driverOptions.backend != BackendType.CJNATIVE) {
            eprintln("error: Toolchain: Unsupported backend")
            return false
        }
        let nextBackend = CJNATIVEBackend(this, driverOptions, driver)
        if (!nextBackend.Generate()) {
            return false
        }
        backend = nextBackend
        verbose = driverOptions.enableVerbose
        return true
    }

    public func Execute(): Bool {
        if (let None <- backend) {
            return false
        }
        let commandList = (backend.getOrThrow()).GetBackendCmds()
        for (cmdBatch in commandList) {
            if (cmdBatch.isEmpty()) {
                continue
            }
            var stage = FileUtil.GetFileName(cmdBatch[0].GetName())
            if (!cmdBatch[0].successors.isEmpty()) {
                stage += "+" + FileUtil.GetFileName(cmdBatch[0].successors[0].GetName())
            }
            try (recorder = ProfileRecorder("Main Stage", "Execute " + stage)) {
                if (!ExecuteBatch(cmdBatch, verbose)) { return false }
            }
        }
        return true
    }

    func ExecuteBatch(cmdBatch: ToolBatch, verbose: Bool): Bool {
        // Numeric task identities retain every child even if two command strings are identical.
        let childWorkers = TreeMap<Int64, ToolFuture>()
        let pending = ArrayList<Tool>(cmdBatch)
        let runningTools = HashMap<Int64, Tool>()
        let succeeded = ArrayList<Int64>()
        var next: Int64 = 0
        var taskId: Int64 = 0
        var success = true
        try {
            while (true) {
                // Publish ready successors before checking for an empty running set. The last
                // opt may have completed while admission was waiting for a token.
                for (completed in succeeded) {
                    for (successor in runningTools[completed].successors) {
                        pending.add(successor, at: next)
                    }
                    runningTools.remove(completed)
                }
                succeeded.clear()
                if (!success || (next == pending.size && childWorkers.isEmpty())) {
                    break
                }
                if (next == pending.size) {
                    success = CheckExecuteResult(childWorkers, runningTools, this, returnIfAnyToolFinished: true,
                        succeeded: succeeded)
                    continue
                }
                let budget = ConcurrencyBudget.Get()
                let lease = budget.TryAcquire()
                if ((budget.IsEnabled() && lease.isNone()) ||
                    (!budget.IsEnabled() && Semaphore.Get().GetCount() == 0)) {
                    if (childWorkers.isEmpty()) {
                        eprintln("error: no execution slot is available for a driver command")
                        success = false
                        break
                    }
                    success = CheckExecuteResult(childWorkers, runningTools, this, returnIfAnyToolFinished: true,
                        succeeded: succeeded)
                    continue
                }
                let command = pending[next]
                next++
                let future = if (budget.IsEnabled()) {
                    command.ExecuteWithLease(verbose, lease.getOrThrow())
                } else {
                    command.Execute(verbose)
                }
                if (!future.spawnErrorMessage.isEmpty()) {
                    // The failed spawn already returned its admission; only live children need draining.
                    Errorln("${command.GetCommandString()}: command failed (${future.spawnErrorMessage})")
                    success = false
                    break
                }
                childWorkers[taskId] = future
                runningTools[taskId] = command
                taskId++
            }
        } finally {
            // On every exit, including a spawn error or exception, join all children before
            // temporary-file cleanup and return every acquired token exactly once.
            success = CheckExecuteResult(childWorkers, runningTools, this) && success
        }
        return success
    }
}
