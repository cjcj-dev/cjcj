package cjcj::driver

import std.collection.*
import std.fs.{Directory as FSDirectory, removeIfExists}
import std.sync.AtomicInt64
import std.time.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::utils.Semaphore

private func WithTempJobDir(body: (String) -> Unit): Unit {
    let root = FSDirectory.createTemp(".").toString()
    let options = DriverOptions()
    options.tempFolderPath = root
    let manager = TempFileManager.Instance()
    try {
        @Assert(manager.Init(options, false), true)
        body(root)
    } finally {
        manager.DeleteTempFiles()
        let _ = removeIfExists(root, recursive: true)
    }
}

@When[os == "Linux"]
@Test
class JobWaitTest {
    @TestCase
    func BlockingWaitIsIdempotentAndDecodesExitAndSignalCodes(): Unit {
        WithTempJobDir { _ =>
            let env = HashMap<String, String>()
            let slots = Semaphore.Get().GetCount()

            let okTool = Tool("/bin/true", ToolType.BACKEND, env)
            let okFuture = okTool.Execute(false)
            try {
                @Expect(okFuture.Wait(), ToolFutureState.SUCCESS)
                @Expect(okFuture.exitCode, 0)
                // Subsequent GetState/Wait calls must return the cached terminal result, never ECHILD.
                @Expect(okFuture.GetState(), ToolFutureState.SUCCESS)
                @Expect(okFuture.Wait(), ToolFutureState.SUCCESS)
                @Expect(okFuture.exitCode, 0)
            } finally {
                Semaphore.Get().Release()
            }

            let failTool = Tool("/bin/sh", ToolType.BACKEND, env)
            failTool.AppendArg("-c")
            failTool.AppendArg("exit 42")
            let failFuture = failTool.Execute(false)
            try {
                @Expect(failFuture.Wait(), ToolFutureState.FAILED)
                @Expect(failFuture.exitCode, 42)
                @Expect(failFuture.GetState(), ToolFutureState.FAILED)
                @Expect(failFuture.exitCode, 42)
            } finally {
                Semaphore.Get().Release()
            }

            let sigTool = Tool("/bin/sh", ToolType.BACKEND, env)
            sigTool.AppendArg("-c")
            sigTool.AppendArg("kill -TERM $$")
            let sigFuture = sigTool.Execute(false)
            try {
                @Expect(sigFuture.Wait(), ToolFutureState.FAILED)
                @Expect(sigFuture.exitCode, 143)
                @Expect(sigFuture.GetState(), ToolFutureState.FAILED)
                @Expect(sigFuture.exitCode, 143)
            } finally {
                Semaphore.Get().Release()
            }

            @Expect(Semaphore.Get().GetCount(), slots)
        }
    }

    @TestCase
    func MultiChildEventDrivenWaitWakesOnFastChildWithoutWaitingForSlowPeers(): Unit {
        WithTempJobDir { root =>
            let env = HashMap<String, String>()
            let savedSlots = Semaphore.Get().GetCount()
            if (savedSlots < 4) {
                Semaphore.Get().SetCount(4)
            }
            try {
                let start = MonoTime.now()
                let fastSuccessorMs = AtomicInt64(-1)

                let slow1 = Tool("/bin/sleep", ToolType.BACKEND, env)
                slow1.AppendArg("0.45")
                let slow2 = Tool("/bin/sleep", ToolType.BACKEND, env)
                slow2.AppendArg("0.45")
                let fast = Tool("/bin/true", ToolType.BACKEND, env)
                let marker = FileUtil.JoinPath(root, "fast_done")
                let fastSuccessor = Tool("RecordFastDone", env, { =>
                    fastSuccessorMs.store((MonoTime.now() - start).toMilliseconds())
                    FileUtil.WriteToFile(marker, "ok")
                    return true
                })
                fast.successors.add(fastSuccessor)

                let batch = ToolBatch()
                batch.add(slow1)
                batch.add(slow2)
                batch.add(fast)

                @Expect(Job().ExecuteBatch(batch, false), true)
                let totalMs = (MonoTime.now() - start).toMilliseconds()
                let elapsed = fastSuccessorMs.load()
                @Expect(FileUtil.FileExist(marker), true)
                @Assert(elapsed >= 0)
                // Fast child's successor must run well before the 450ms slow siblings finish.
                @Expect(elapsed < 250, true)
                @Expect(totalMs >= 400, true)
            } finally {
                Semaphore.Get().SetCount(savedSlots)
            }
        }
    }

    @TestCase
    func MixedProcessAndThreadFutureBatchWakesPromptlyInBothDirections(): Unit {
        WithTempJobDir { _ =>
            let env = HashMap<String, String>()
            let savedSlots = Semaphore.Get().GetCount()
            if (savedSlots < 4) {
                Semaphore.Get().SetCount(4)
            }
            try {
                // Direction 1: slow external process + fast ThreadFuture.
                let start1 = MonoTime.now()
                let fastThreadSuccMs = AtomicInt64(-1)
                let slowProc = Tool("/bin/sleep", ToolType.BACKEND, env)
                slowProc.AppendArg("0.4")
                let fastThread = Tool("FastInternal", env, { =>
                    sleep(20 * Duration.millisecond)
                    return true
                })
                fastThread.successors.add(Tool("FastInternalSucc", env, { =>
                    fastThreadSuccMs.store((MonoTime.now() - start1).toMilliseconds())
                    return true
                }))
                let batch1 = ToolBatch()
                batch1.add(slowProc)
                batch1.add(fastThread)
                @Expect(Job().ExecuteBatch(batch1, false), true)
                let elapsed1 = fastThreadSuccMs.load()
                @Assert(elapsed1 >= 0)
                @Expect(elapsed1 < 250, true)

                // Direction 2: slow ThreadFuture + fast external process.
                let start2 = MonoTime.now()
                let fastProcSuccMs = AtomicInt64(-1)
                let slowThread = Tool("SlowInternal", env, { =>
                    sleep(400 * Duration.millisecond)
                    return true
                })
                let fastProc = Tool("/bin/true", ToolType.BACKEND, env)
                fastProc.successors.add(Tool("FastProcSucc", env, { =>
                    fastProcSuccMs.store((MonoTime.now() - start2).toMilliseconds())
                    return true
                }))
                let batch2 = ToolBatch()
                batch2.add(slowThread)
                batch2.add(fastProc)
                @Expect(Job().ExecuteBatch(batch2, false), true)
                let elapsed2 = fastProcSuccMs.load()
                @Assert(elapsed2 >= 0)
                @Expect(elapsed2 < 250, true)

                // Pure ThreadFuture batch: slow ThreadFuture + fast ThreadFuture.
                let start3 = MonoTime.now()
                let pureFastSuccMs = AtomicInt64(-1)
                let slowOnly = Tool("SlowOnly", env, { =>
                    sleep(350 * Duration.millisecond)
                    return true
                })
                let fastOnly = Tool("FastOnly", env, { =>
                    sleep(15 * Duration.millisecond)
                    return true
                })
                fastOnly.successors.add(Tool("PureFastSucc", env, { =>
                    pureFastSuccMs.store((MonoTime.now() - start3).toMilliseconds())
                    return true
                }))
                let batch3 = ToolBatch()
                batch3.add(slowOnly)
                batch3.add(fastOnly)
                @Expect(Job().ExecuteBatch(batch3, false), true)
                let elapsed3 = pureFastSuccMs.load()
                @Assert(elapsed3 >= 0)
                @Expect(elapsed3 < 200, true)
            } finally {
                Semaphore.Get().SetCount(savedSlots)
            }
        }
    }

    @TestCase
    func ConcurrentExecuteBatchCallsDoNotStealEachOthersChildren(): Unit {
        WithTempJobDir { _ =>
            let env = HashMap<String, String>()
            let savedSlots = Semaphore.Get().GetCount()
            if (savedSlots < 8) {
                Semaphore.Get().SetCount(8)
            }
            try {
                let f1 = spawn {
                    let b = ToolBatch()
                    for (_ in 0..3) {
                        let t = Tool("/bin/sleep", ToolType.BACKEND, env)
                        t.AppendArg("0.05")
                        b.add(t)
                    }
                    return Job().ExecuteBatch(b, false)
                }
                let f2 = spawn {
                    let b = ToolBatch()
                    let ok = Tool("/bin/sleep", ToolType.BACKEND, env)
                    ok.AppendArg("0.05")
                    let fail = Tool("/bin/sh", ToolType.BACKEND, env)
                    fail.AppendArg("-c")
                    fail.AppendArg("exit 7")
                    b.add(ok)
                    b.add(fail)
                    return Job().ExecuteBatch(b, false)
                }
                @Expect(f1.get(), true)
                @Expect(f2.get(), false)
            } finally {
                Semaphore.Get().SetCount(savedSlots)
            }
        }
    }
}
