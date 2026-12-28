package cjcj::macro_pkg

import std.collection.*
import std.env.{getVariable, setVariable, removeVariable}
import std.fs.File as FSFile
import std.unittest.*
import std.unittest.testmacro.*

private let pureTestMacro = ["test.Expand"]

private func expectStats(stats: (Int64, Int64, Int64), hits: Int64, misses: Int64, size: Int64): Unit {
    @Expect(stats[0], hits)
    @Expect(stats[1], misses)
    @Expect(stats[2], size)
}

private func completeExpansion(call: MacroCall): Unit {
    call.RequireInvocation().newTokens.add(Token(TokenKind.IDENTIFIER, "expanded"))
    call.status = MacroEvalStatus.SUCCESS
    call.isDataReady = true
}

@When[(os == "Linux" || os == "macOS") && (arch == "x86_64" || arch == "aarch64")]
@Test
class MacroExpansionCacheTest {
    @TestCase
    func snapshotsAndExactKeys(): Unit {
        withWorker({ _, root =>
            let host = WorkerTestHost()
            let path = root + "/macro.so"
            FSFile.writeTo(path, "first".toArray())
            let cache = MacroExpansionCache(2)
            let call = host.Call(path)
            @Expect(cache.Lookup(call, false, Array<String>()), false)
            @Expect(cache.Lookup(call, false, pureTestMacro), false)
            completeExpansion(call)
            cache.Store(call)
            call.RequireInvocation().newTokens.clear()
            let hit = host.Call(path)
            @Assert(cache.Lookup(hit, false, pureTestMacro))
            @Expect(hit.RequireInvocation().newTokens[0].Value(), "expanded")
            @Expect(hit.status, MacroEvalStatus.SUCCESS)
            @Expect(hit.isDataReady, true)
            let edits = [host.Call(path), host.Call(path), host.Call(path), host.Call(path)]
            edits[0].RequireInvocation().args[0] = Token(TokenKind.IDENTIFIER, "y", host.pos + 8, host.pos + 9)
            edits[1].RequireInvocation().attrs.add(Token(TokenKind.IDENTIFIER, "extra"))
            edits[2].RequireInvocation().args[0] = Token(TokenKind.IDENTIFIER, "x", host.pos + 9, host.pos + 10)
            edits[3].RequireInvocation().hasAttr = true
            for (edit in edits) { @Expect(cache.Lookup(edit, false, pureTestMacro), false) }
            @Expect(cache.Lookup(host.Call(path), true, pureTestMacro), false)
            expectStats(cache.Stats(), 1, 6, 1)
            for (edit in edits) {
                completeExpansion(edit)
                cache.Store(edit)
            }
            @Expect(cache.Stats()[2], 2)
            @Expect(cache.Lookup(host.Call(path), false, pureTestMacro), false)
        })
    }

    @TestCase
    func libraryReplacementAndClearInvalidateInFlightResults(): Unit {
        withWorker({ _, root =>
            let path = root + "/macro.so"
            let host = WorkerTestHost()
            let cache = MacroExpansionCache(4)
            FSFile.writeTo(path, "first".toArray())
            for (next in ["other", "longer"]) {
                let call = host.Call(path)
                @Expect(cache.Lookup(call, true, pureTestMacro), false)
                completeExpansion(call)
                cache.Store(call)
                @Assert(cache.Lookup(host.Call(path), true, pureTestMacro))
                sleep(Duration.millisecond * 5)
                FSFile.writeTo(path, next.toArray())
                @Expect(cache.Lookup(host.Call(path), true, pureTestMacro), false)
                @Expect(cache.Lookup(host.Call(path), false, pureTestMacro), false)
                @Expect(cache.Lookup(call, true, pureTestMacro), false)
            }
            let pending = host.Call(path)
            @Expect(cache.Lookup(pending, true, pureTestMacro), false)
            cache.Clear()
            completeExpansion(pending)
            cache.Store(pending)
            expectStats(cache.Stats(), 0, 0, 0)
        })
    }

    @TestCase
    func contextReadsWritesDiagnosticsAndNestingBypass(): Unit {
        withWorker({ _, root =>
            let path = root + "/macro.so"
            let host = WorkerTestHost()
            let cache = MacroExpansionCache(4)
            FSFile.writeTo(path, "macro".toArray())
            for (i in 0..6) {
                let call = host.Call(path)
                @Expect(cache.Lookup(call, false, pureTestMacro), false)
                call.deferReports = true
                match (i) {
                    case 0 => let _ = call.CheckParentContext("missing", false)
                    case 1 => let _ = call.GetChildMessagesFromMacroContext("missing")
                    case 2 => call.SetStringItemMacroContext("k", "v")
                    case 3 => call.DiagReport(1, MakeRange(host.pos, host.pos + 1), "warning", "")
                    case 4 => let _ = call.CheckParentContext("missing", true)
                    case _ => call.DiagReport(2, MakeRange(host.pos, host.pos + 1), "ignored", "")
                }
                completeExpansion(call)
                cache.Store(call)
                let msg = ArrayList<UInt8>()
                @Assert(MacroEvalMsgSerializer().SerializeMacroCallResultMsg(call, msg))
                @Expect(MacroEvalMsgSerializer.IsContextFreeResult(msg), false)
            }
            expectStats(cache.Stats(), 0, 6, 0)
            let plain = host.Call(path)
            @Expect(cache.Lookup(plain, false, pureTestMacro), false)
            completeExpansion(plain)
            cache.Store(plain)
            for (i in 0..4) {
                let nested = host.Call(path)
                match (i) {
                    case 0 => nested.parentMacroCall = Some(plain)
                    case 1 => nested.children.add(plain)
                    case 2 => nested.parentNames.add("Outer")
                    case _ => nested.childMessages.add(ChildMessage())
                }
                @Expect(cache.Lookup(nested, false, pureTestMacro), false)
            }
            expectStats(cache.Stats(), 0, 7, 1)
        })
    }

    @TestCase
    func concurrentHitsKeepIndependentTokenLists(): Unit {
        withWorker({ _, root =>
            let path = root + "/macro.so"
            let host = WorkerTestHost()
            FSFile.writeTo(path, "macro".toArray())
            let cache = MacroExpansionCache(4)
            let initial = host.Call(path)
            @Expect(cache.Lookup(initial, false, pureTestMacro), false)
            completeExpansion(initial)
            cache.Store(initial)
            let tasks = ArrayList<Future<Bool>>()
            for (_ in 0..8) {
                tasks.add(spawn {
                    var ok = true
                    for (_ in 0..32) {
                        let call = host.Call(path)
                        ok = cache.Lookup(call, false, pureTestMacro) && call.RequireInvocation().newTokens.size == 1 && ok
                        call.RequireInvocation().newTokens.clear()
                    }
                    ok
                })
            }
            for (task in tasks) { @Expect(task.get(), true) }
            expectStats(cache.Stats(), 256, 1, 1)
        })
    }

    @TestCase
    func serialWorkerResultServesParallelHitOnlyWithExplicitAttestation(): Unit {
        withWorker({ msger, root =>
            let host = WorkerTestHost()
            let path = root + "/macro.so"
            let worker = testWorker(root, "cat \"$4\" > /dev/fd/$2\nexec cat < /dev/fd/$1 > /dev/null")
            FSFile.writeTo(path, "macro".toArray())
            let key = "CJCJ_MACRO_PURE"
            let previous = getVariable(key)
            try {
                setVariable(key, "test.Expand")
                for (context in [false, true]) {
                    ClearMacroExpansionCache()
                    let result = host.Call(path)
                    completeExpansion(result)
                    if (context) { let _ = result.CheckParentContext("missing", false) }
                    let msg = ArrayList<UInt8>()
                    @Assert(MacroEvalMsgSerializer().SerializeMacroCallResultMsg(result, msg))
                    let frame = ArrayList<UInt8>()
                    for (i in 0..Int64(sizeOf<UIntNative>())) { frame.add(UInt8((msg.size >> (8 * i)) & 255)) }
                    frame.add(all: msg)
                    FSFile.writeTo(root + "/frame", frame.toArray())
                    @Assert(msger.Launch(worker, root + "/frame", false))
                    let eval = MacroEvaluation(host, MacroCollector(), true)
                    let first = host.Call(path)
                    eval.pMacroCalls.add(first)
                    eval.EvalMacroCallsOnSingleThread()
                    @Expect(first.status, MacroEvalStatus.SUCCESS)
                    if (context) {
                        expectStats(MacroExpansionCacheStats(), 0, 1, 0)
                    } else {
                        msger.worker.timeoutMs = 200
                        let second = host.Call(path)
                        eval.pMacroCalls.clear()
                        eval.pMacroCalls.add(second)
                        eval.EvalMacroCallsOnMultiThread()
                        @Expect(second.status, MacroEvalStatus.SUCCESS)
                        expectStats(MacroExpansionCacheStats(), 1, 1, 1)
                    }
                    msger.CloseMacroSrv()
                }
            } finally {
                ClearMacroExpansionCache()
                if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
            }
        })
    }
}
