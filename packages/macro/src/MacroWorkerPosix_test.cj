package cjcj::macro_pkg

import cjcj::basic.DiagCategory
import cjcj::flatbuffers.{FlatBufferBuilder, FlatBufferOffset}
import std.collection.*
import std.env.{getVariable, setVariable, removeVariable}
import std.fs.{Directory, removeIfExists}
import std.fs.File as FSFile
import std.time.MonoTime
import std.unittest.*
import std.unittest.testmacro.*

@When[os == "Linux" || os == "macOS"]
foreign func chmod(path: CString, mode: UInt32): Int32

class WorkerTestHost <: MacroHost {
    let diag = DiagnosticEngine()
    let options = CompilerGlobalOptions()
    let sm = SourceManager()
    let pos: Position

    init() {
        pos = Position(sm.AddSource("worker.cj", "@Expand(x)"), 1, 1)
        diag.SetSourceManager(sm)
        diag.SetDiagnoseStatus(true)
    }
    public func GetDiag(): DiagnosticEngine { diag }
    public func GetGlobalOptions(): CompilerGlobalOptions { options }
    public func GetRuntimeLibPath(): String { "" }
    public prop importManager: MacroHostImportManager {
        get() { throw IllegalStateException("worker test does not use imports") }
    }
    public func GetSourceManager(): SourceManager { sm }

    func Call(path: String): MacroCall {
        let node = MacroExpandExpr()
        node.begin = pos
        node.end = pos + 10
        let info = node.invocation.macroCallDiagInfo
        info.identifier = "Expand"
        info.fullName = "Expand"
        info.identifierPos = pos + 1
        node.invocation.args.add(Token(TokenKind.IDENTIFIER, "x", pos + 8, pos + 9))
        let call = MacroCall(node)
        call.ci = Some(this)
        call.libPath = path
        call.libraryVersion = macroLibraryVersion(path)
        call.packageName = "test"
        call.methodName = "macroCall_c_Expand_test"
        call.status = MacroEvalStatus.READY
        return call
    }
}

@When[os == "Linux" || os == "macOS"]
func withWorker(body: (MacroProcMsger, String) -> Unit): Unit {
    let msger = MacroProcMsger.GetInstance()
    let root = Directory.createTemp(getVariable("TMPDIR") ?? ".").toString()
    try {
        body(msger, root)
    } finally {
        msger.CloseMacroSrv()
        let _ = removeIfExists(root, recursive: true)
    }
}

@When[os == "Linux" || os == "macOS"]
func testWorker(root: String, script: String, name!: String = "worker"): String {
    let path = root + "/" + name
    FSFile.writeTo(path, ("#!/bin/sh\n" + script + "\n").toArray())
    try (name = unsafe { LibC.mallocCString(path) }.asResource()) {
        if (unsafe { chmod(name.value, 448u32) } != 0) { throw IllegalStateException("chmod") }
    }
    return path
}

@When[os == "Linux" || os == "macOS"]
private func openDescriptors(): Int64 {
    var count: Int64 = 0
    for (i in 0..1024) {
        if (unsafe { fcntl(Int32(i), 1) } >= 0) { count++ }
    }
    return count
}

@When[os == "Linux" || os == "macOS"]
@Test
class MacroWorkerPosixTest {
    @TestCase
    func sdkFramesPreserveNestedArgumentsAndRejectTruncation(): Unit {
        let host = WorkerTestHost()
        let call = host.Call("lib.so")
        let inv = call.RequireInvocation()
        inv.hasAttr = true
        inv.macroCallDiagInfo.fullName = "test.Expand"
        var attr = Token(TokenKind.STRING_LITERAL, "hello", host.pos, host.pos + 7)
        attr.isSingleQuote = true
        inv.attrs.add(attr)
        call.parentNames.add("Outer")
        let child = host.Call("child.so")
        child.SetIntItemMacroContext("n", 7)
        child.SetTokensItemMacroContext("tokens", inv.args)
        call.children.add(child)
        let msg = workerCallsFrame(ArrayList<MacroCall>([call]))
        let multi = checkedWorkerFrame(msg).content_as_multiCalls().getOrThrow()
        let decoded = readWorkerCalls(multi.calls().getOrThrow())[0]
        @Expect(decoded.GetFullName(), "test.Expand")
        @Expect(decoded.libPath, "lib.so")
        @Expect(decoded.RequireInvocation().attrs[0].isSingleQuote, true)
        @Expect(decoded.RequireInvocation().args[0].Value(), "x")
        @Expect(decoded.parentNames[0], "Outer")
        @Expect(decoded.childMessages[0].items[0].iValue, 7)
        @Expect(decoded.childMessages[0].items[1].tValue[0].Value(), "x")
        @Expect(checkedWorkerFrame(workerExitFrame(true)).content_as_exitTask().getOrThrow().flag(), true)
        @Expect(checkedWorkerFrame(workerExitFrame(false)).content_as_exitTask().getOrThrow().flag(), false)
        let libs = checkedWorkerFrame(workerLibrariesFrame(ArrayList<String>(["lib.so"])))
        @Expect(readWorkerStrings(libs.content_as_defLib().getOrThrow().paths().getOrThrow())[0], "lib.so")

        let builder = FlatBufferBuilder()
        let pos = MacroMsgFormat_Position.Position(UInt32(host.pos.fileID), 1i32, 2i32)
        let id = CreateIdInfo(builder, builder.CreateString("Expand"), pos)
        let empty = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>())
        let result = CreateMacroResult(builder, id, 3u8, empty, empty, empty, empty)
        let frame = ArrayList<UInt8>(FinishMacroMsgBuffer(builder, CreateMacroMsg(builder, MsgContent_macroResult, result)))
        let target = host.Call("lib.so")
        @Assert(installSdkResult(ArrayList<MacroCall>([target]), frame))
        @Expect(target.isDataReady, true)
        @Expect(independentExpansion(target), false)
        var rejected = false
        try {
            let _ = checkedWorkerFrame(ArrayList<UInt8>([1u8, 2u8, 3u8]))
        } catch (_: IllegalArgumentException) {
            rejected = true
        }
        @Expect(rejected, true)
    }

    @TestCase
    func launchRoundTripAndEofLeaveNoDescriptors(): Unit {
        withWorker({ msger, root =>
            let path = testWorker(root, "cat < /dev/fd/$1 > /dev/fd/$2 && echo done > \"$4\"")
            let before = openDescriptors()
            @Expect(msger.Launch(root + "/missing", "", false), false)
            @Expect(openDescriptors(), before)
            for (i in 0..3) {
                let done = root + "/done" + i.toString()
                @Assert(msger.Launch(path, done, false))
                unsafe {
                    @Expect(msger.pipefdP2C.read(), -1i32)
                    @Expect(msger.pipefdC2P.read(1), -1i32)
                    @Expect(fcntl(msger.pipefdP2C.read(1), 1), 1i32)
                    @Expect(fcntl(msger.pipefdC2P.read(), 1), 1i32)
                }
                let payload = ArrayList<UInt8>("macro".toArray())
                let result = ArrayList<UInt8>()
                @Assert(msger.SendMsgToSrv(payload))
                @Assert(msger.ReadMsgFromSrv(result))
                @Expect(String.fromUtf8(result.toArray()), "macro")
                msger.CloseMacroSrv()
                @Expect(String.fromUtf8(FSFile.readFrom(done)), "done\n")
                @Expect(openDescriptors(), before)
            }
        })
    }

    @TestCase
    func stageReusesLiveWorkerAndRestartsAfterLibraryEdit(): Unit {
        withWorker({ msger, root =>
            Directory.create(root + "/bin")
            Directory.create(root + "/tools/bin", recursive: true)
            let _ = testWorker(root + "/tools/bin", "exec cat < /dev/fd/$1 > /dev/null", name: MACRO_SRV_NAME)
            let host = WorkerTestHost()
            host.options.executablePath = root + "/bin/cjc"
            let eval = MacroEvaluation(host, MacroCollector(), true)
            eval.Evaluate()
            let pid = msger.worker.pid
            @Assert(pid > 0)
            let path = root + "/test.so"
            FSFile.writeTo(path, "foo".toArray())
            @Assert(!msger.RecordWorkerLibrary(path).isEmpty())
            eval.Evaluate()
            @Expect(msger.worker.pid, pid)
            FSFile.writeTo(path, "updated".toArray())
            eval.Evaluate()
            @Expect(msger.worker.pid > 0 && msger.worker.pid != pid, true)
        })
    }

    @TestCase
    func signalAndBrokenPipeDiagnoseAtCallAndRecover(): Unit {
        withWorker({ msger, root =>
            let host = WorkerTestHost()
            let eval = MacroEvaluation(host, MacroCollector(), true)
            let path = testWorker(root, "kill -KILL $$")
            @Assert(msger.Launch(path, "", false))
            let call = host.Call(path)
            eval.pMacroCalls.add(call)
            eval.EvalMacroCallsOnSingleThread()
            @Expect(call.status, MacroEvalStatus.FAIL)
            @Expect(msger.macroSrvRun.load(), false)
            let diagnostics = host.diag.GetCategoryDiagnostic(DiagCategory.PARSE)
            @Assert(diagnostics.size == 1)
            @Expect(diagnostics[0].GetBegin(), host.pos)
            @Expect(diagnostics[0].GetErrorMessage().contains("@Expand"), true)
            @Expect(diagnostics[0].GetErrorMessage().contains("worker"), true)
            @Assert(msger.Launch(path, "", false))
            let start = MonoTime.now()
            while (!msger.worker.Exited() && (MonoTime.now() - start).toMilliseconds() < 2000) {
                sleep(Duration.millisecond)
            }
            @Assert(msger.worker.Exited())
            @Expect(msger.SendMsgToSrv(ArrayList<UInt8>([1u8])), false)
            @Expect(msger.workerError.contains("broken pipe"), true)
            @Assert(msger.Launch(testWorker(root, "exec cat < /dev/fd/$1 > /dev/fd/$2"), "", true))
            @Assert(msger.SendMsgToSrv(ArrayList<UInt8>([42u8])))
            let reply = ArrayList<UInt8>()
            @Assert(msger.ReadMsgFromSrv(reply))
            @Expect(reply[0], 42u8)
        })
    }

    @TestCase
    func partialHeaderAndBlockedWriterShareBoundedDeadline(): Unit {
        withWorker({ msger, root =>
            let path = testWorker(root, "printf '\\001' > /dev/fd/$2\nexec sleep 30")
            let key = "CJCJ_MACRO_TIMEOUT_MS"
            let previous = getVariable(key)
            try {
                setVariable(key, "100")
                for (reading in [true, false]) {
                    @Assert(msger.Launch(path, "", false))
                    @Expect(msger.worker.timeoutMs, 100)
                    let start = MonoTime.now()
                    if (reading) {
                        let host = WorkerTestHost()
                        let eval = MacroEvaluation(host, MacroCollector(), true)
                        eval.pMacroCalls.add(host.Call(path))
                        eval.EvalMacroCallsOnMultiThread()
                        let diagnostics = host.diag.GetCategoryDiagnostic(DiagCategory.PARSE)
                        @Assert(diagnostics.size == 1)
                        @Expect(diagnostics[0].GetBegin(), host.pos)
                        @Expect(diagnostics[0].GetErrorMessage().contains("100 ms"), true)
                    } else {
                        let large = ArrayList<UInt8>(Array<UInt8>(2097152, repeat: 1u8))
                        @Expect(msger.SendMsgToSrv(large), false)
                    }
                    @Expect((MonoTime.now() - start).toMilliseconds() < 3000, true)
                    @Expect(msger.workerError.contains("timed out"), true)
                    @Expect(msger.macroSrvRun.load(), false)
                    @Expect(msger.worker.pid, -1i32)
                }
            } finally {
                if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
            }
        })
    }
}
