package cjcj::macro_pkg

import cjcj::basic.{DiagSeverityIndex, Errorln}
@When[os == "Windows"]
import cjcj::utils.{ConcurrencyBudget, FileUtil}
import std.collection.*

let MACRO_SRV_NAME: String = "LSPMacroServer"

@When[os == "Windows"]
@C
struct SecurityAttributes {
    var nLength: UInt32
    var securityDescriptor: CPointer<Unit>
    var inheritHandle: Int32

    init() {
        nLength = UInt32(sizeOf<SecurityAttributes>())
        securityDescriptor = CPointer<Unit>()
        inheritHandle = 1
    }
}

@When[os == "Windows"]
@C
struct StartupInfo {
    var cb: UInt32
    var reserved: CPointer<UInt16>
    var desktop: CPointer<UInt16>
    var title: CPointer<UInt16>
    var x: UInt32
    var y: UInt32
    var xSize: UInt32
    var ySize: UInt32
    var xCountChars: UInt32
    var yCountChars: UInt32
    var fillAttribute: UInt32
    var flags: UInt32
    var showWindow: UInt16
    var reserved2Size: UInt16
    var reserved2: CPointer<UInt8>
    var stdInput: CPointer<Unit>
    var stdOutput: CPointer<Unit>
    var stdError: CPointer<Unit>

    init() {
        cb = UInt32(sizeOf<StartupInfo>())
        reserved = CPointer<UInt16>()
        desktop = CPointer<UInt16>()
        title = CPointer<UInt16>()
        x = 0u32
        y = 0u32
        xSize = 0u32
        ySize = 0u32
        xCountChars = 0u32
        yCountChars = 0u32
        fillAttribute = 0u32
        flags = 0u32
        showWindow = 0u16
        reserved2Size = 0u16
        reserved2 = CPointer<UInt8>()
        stdInput = CPointer<Unit>()
        stdOutput = CPointer<Unit>()
        stdError = CPointer<Unit>()
    }
}

@When[os == "Windows"]
@C
struct ProcessInformation {
    var process: CPointer<Unit>
    var thread: CPointer<Unit>
    var processId: UInt32
    var threadId: UInt32

    init() {
        process = CPointer<Unit>()
        thread = CPointer<Unit>()
        processId = 0u32
        threadId = 0u32
    }
}

@When[os == "Windows"]
@C
struct JobObjectBasicLimitInformation {
    var perProcessUserTimeLimit: Int64
    var perJobUserTimeLimit: Int64
    var limitFlags: UInt32
    var minimumWorkingSetSize: UIntNative
    var maximumWorkingSetSize: UIntNative
    var activeProcessLimit: UInt32
    var affinity: UIntNative
    var priorityClass: UInt32
    var schedulingClass: UInt32

    init() {
        perProcessUserTimeLimit = 0
        perJobUserTimeLimit = 0
        limitFlags = 0u32
        minimumWorkingSetSize = UIntNative(0)
        maximumWorkingSetSize = UIntNative(0)
        activeProcessLimit = 0u32
        affinity = UIntNative(0)
        priorityClass = 0u32
        schedulingClass = 0u32
    }
}

@When[os == "Windows"]
@C
struct IoCounters {
    var readOperationCount: UInt64
    var writeOperationCount: UInt64
    var otherOperationCount: UInt64
    var readTransferCount: UInt64
    var writeTransferCount: UInt64
    var otherTransferCount: UInt64

    init() {
        readOperationCount = 0u64
        writeOperationCount = 0u64
        otherOperationCount = 0u64
        readTransferCount = 0u64
        writeTransferCount = 0u64
        otherTransferCount = 0u64
    }
}

@When[os == "Windows"]
@C
struct JobObjectExtendedLimitInformation {
    var basicLimitInformation: JobObjectBasicLimitInformation
    var ioInfo: IoCounters
    var processMemoryLimit: UIntNative
    var jobMemoryLimit: UIntNative
    var peakProcessMemoryUsed: UIntNative
    var peakJobMemoryUsed: UIntNative

    init() {
        basicLimitInformation = JobObjectBasicLimitInformation()
        ioInfo = IoCounters()
        processMemoryLimit = UIntNative(0)
        jobMemoryLimit = UIntNative(0)
        peakProcessMemoryUsed = UIntNative(0)
        peakJobMemoryUsed = UIntNative(0)
    }
}

@When[os == "Windows"]
foreign {
    func WaitForSingleObject(handle: CPointer<Unit>, milliseconds: UInt32): UInt32
    func CreateJobObjectA(attributes: CPointer<SecurityAttributes>, name: CString): CPointer<Unit>
    func SetInformationJobObject(job: CPointer<Unit>, informationClass: Int32,
        information: CPointer<JobObjectExtendedLimitInformation>, informationLength: UInt32): Int32
    func AssignProcessToJobObject(job: CPointer<Unit>, process: CPointer<Unit>): Int32
    func GetStdHandle(stdHandle: UInt32): CPointer<Unit>
    func CreatePipe(readPipe: CPointer<CPointer<Unit>>, writePipe: CPointer<CPointer<Unit>>,
        attributes: CPointer<SecurityAttributes>, size: UInt32): Int32
    func SetHandleInformation(handle: CPointer<Unit>, mask: UInt32, flags: UInt32): Int32
    func MultiByteToWideChar(codePage: UInt32, flags: UInt32, input: CString, inputLength: Int32,
        output: CPointer<UInt16>, outputLength: Int32): Int32
    func CreateProcessW(applicationName: CPointer<UInt16>, commandLine: CPointer<UInt16>,
        processAttributes: CPointer<SecurityAttributes>, threadAttributes: CPointer<SecurityAttributes>,
        inheritHandles: Int32, creationFlags: UInt32, environment: CPointer<Unit>, currentDirectory: CPointer<UInt16>,
        startupInfo: CPointer<StartupInfo>, processInformation: CPointer<ProcessInformation>): Int32
}

@When[os == "Windows"]
private func WaitProcessExit(process: CPointer<Unit>): Unit {
    if (unsafe { WaitForSingleObject(process, UInt32.Max) } == UInt32.Max) {
        let err = unsafe { GetLastError() }
        Errorln("Getting child process exit code: " + err.toString())
    }
    MacroProcMsger.GetInstance().macroSrvRun.store(false)
}

@When[os == "Windows"]
private func CreateJobObjectForMacroSrv(): Unit {
    let job = unsafe { CreateJobObjectA(CPointer<SecurityAttributes>(), CString(CPointer<UInt8>())) }
    if (job.isNull()) {
        Errorln("Create job object for macro srv fail!")
        return
    }
    try (information = LibC.malloc<JobObjectExtendedLimitInformation>().asResource()) {
        var value = JobObjectExtendedLimitInformation()
        value.basicLimitInformation.limitFlags = 0x00002000u32
        unsafe { information.value.write(value) }
        if (unsafe { SetInformationJobObject(job, 9, information.value,
            UInt32(sizeOf<JobObjectExtendedLimitInformation>())) } == 0) {
            Errorln("Could not SetInformationJobObject for macro srv")
            return
        }
    }
    if (unsafe { AssignProcessToJobObject(job, MacroProcMsger.GetInstance().hProcess) } == 0) {
        Errorln("Assign process to JobObject fail!")
    }
}

// The command is UTF-8, but the ANSI Win32 calls decode it with the active code page. Returns a
// NUL-terminated UTF-16 copy that the caller frees, or null when conversion or allocation fails.
@When[os == "Windows"]
private func Utf8ToWideString(text: String): CPointer<UInt16> {
    var wide = CPointer<UInt16>()
    try (utf8 = unsafe { LibC.mallocCString(text) }.asResource()) {
        if (utf8.value.isNull()) { return wide }
        let count = unsafe { MultiByteToWideChar(65001u32, 8u32, utf8.value, -1, CPointer<UInt16>(), 0) }
        if (count <= 0) { return wide }
        wide = LibC.malloc<UInt16>(count: Int64(count))
        if (!wide.isNull() && unsafe { MultiByteToWideChar(65001u32, 8u32, utf8.value, -1, wide, count) } != count) {
            unsafe { LibC.free(wide) }
            wide = CPointer<UInt16>()
        }
    }
    return wide
}

@When[os == "Windows"]
private func RedirectStdOutForMarcoSrv(si: CPointer<StartupInfo>): Unit {
    let parentErr = unsafe { GetStdHandle(0xfffffff4u32) }
    unsafe {
        var value = si.read()
        value.stdOutput = parentErr
        value.stdError = parentErr
        value.flags = 0x00000100u32
        si.write(value)
    }
}

@When[os == "Windows"]
private func CloseSrvPipe(): Unit {
    let msger = MacroProcMsger.GetInstance()
    if (!msger.hChildWrite.isNull()) {
        if (unsafe { CloseHandle(msger.hChildWrite) } != 0) {
            msger.hChildWrite = CPointer<Unit>()
        } else {
            Errorln("CloseHandle hChildWrite error")
        }
    }
    if (!msger.hChildRead.isNull()) {
        if (unsafe { CloseHandle(msger.hChildRead) } != 0) {
            msger.hChildRead = CPointer<Unit>()
        } else {
            Errorln("CloseHandle hChildRead error")
        }
    }
}

@When[os == "Windows"]
private func CreateMacroMsgPipe(): Bool {
    let msger = MacroProcMsger.GetInstance()
    try (attributes = LibC.malloc<SecurityAttributes>().asResource(),
        parentRead = LibC.malloc<CPointer<Unit>>().asResource(),
        childWrite = LibC.malloc<CPointer<Unit>>().asResource(),
        childRead = LibC.malloc<CPointer<Unit>>().asResource(),
        parentWrite = LibC.malloc<CPointer<Unit>>().asResource()) {
        unsafe { attributes.value.write(SecurityAttributes()) }
        if (unsafe { CreatePipe(parentRead.value, childWrite.value, attributes.value, 0u32) } == 0) {
            Errorln("Create macro srv pipe fail!")
            return false
        }
        msger.hParentRead = unsafe { parentRead.value.read() }
        msger.hChildWrite = unsafe { childWrite.value.read() }
        if (unsafe { SetHandleInformation(msger.hParentRead, 1u32, 0u32) } == 0) {
            let err = unsafe { GetLastError() }
            CloseSrvPipe()
            msger.CloseClientResource()
            Errorln("SetHandleInformation hParentRead failed with error " + err.toString())
            return false
        }
        if (unsafe { CreatePipe(childRead.value, parentWrite.value, attributes.value, 0u32) } == 0) {
            CloseSrvPipe()
            msger.CloseClientResource()
            Errorln("Create macro srv pipe fail!")
            return false
        }
        msger.hChildRead = unsafe { childRead.value.read() }
        msger.hParentWrite = unsafe { parentWrite.value.read() }
        if (unsafe { SetHandleInformation(msger.hParentWrite, 1u32, 0u32) } == 0) {
            let err = unsafe { GetLastError() }
            CloseSrvPipe()
            msger.CloseClientResource()
            Errorln("SetHandleInformation hParentWrite failed with error " + err.toString())
            return false
        }
    }
    return true
}

@When[os == "Windows"]
private func GetMacroSrvCmd(enableParallelMacro: Bool, cjcPath: String): String {
    var cmd = "\"" + FileUtil.JoinPath(FileUtil.GetDirPath(cjcPath), "..\\tools\\bin\\" + MACRO_SRV_NAME + ".exe") + "\""
    cmd += " " + MacroProcMsger.GetInstance().hChildRead.toUIntNative().toString()
    cmd += " " + MacroProcMsger.GetInstance().hChildWrite.toUIntNative().toString()
    cmd += if (enableParallelMacro) { " 1" } else { " 0" }
    cmd += " \"" + cjcPath + "\""
    return cmd
}

func IsResultForMacCall(id: String, pos: Position, mi: MacroInvocation): Bool {
    if (id != mi.macroCallDiagInfo.identifier) {
        return false
    }
    if (pos != mi.macroCallDiagInfo.identifierPos) {
        return false
    }
    if (pos.fileID != mi.macroCallDiagInfo.identifierPos.fileID) {
        return false
    }
    return true
}

public func SendMacroDefTaskToServer(macroLibs: ArrayList<String>): Bool {
    @When[os == "Linux" || os == "macOS" || os == "iOS"]
    let msg = workerLibrariesFrame(macroLibs)
    @When[os == "Windows" || os == "JS"]
    let msg = ArrayList<UInt8>()
    @When[os == "Windows" || os == "JS"]
    let _ = MacroEvalMsgSerializer().SerializeDeflibMsg(macroLibs, msg)
    return MacroProcMsger.GetInstance().SendMsgToSrv(msg)
}

public func SendExitStgTaskToServer(): Unit {
    @When[os == "Linux" || os == "macOS" || os == "iOS"]
    let msg = workerExitFrame(false)
    @When[os == "Windows" || os == "JS"]
    let msg = ArrayList<UInt8>()
    @When[os == "Windows" || os == "JS"]
    let _ = MacroEvalMsgSerializer().SerializeExitMsg(msg, flag: false)
    let _ = MacroProcMsger.GetInstance().SendMsgToSrv(msg)
}

public func WaitMacroDefResultFromServer(): Unit {
    let msg = ArrayList<UInt8>()
    let _ = MacroProcMsger.GetInstance().ReadMsgFromSrv(msg)
}

func LoadWorkerLibraries(files: ArrayList<String>): Unit {
    let msger = MacroProcMsger.GetInstance()
    for (file in files) { let _ = msger.RecordWorkerLibrary(file) }
    let msg = ArrayList<UInt8>()
    if (!SendMacroDefTaskToServer(files) || !msger.ReadMsgFromSrv(msg)) {
        let _ = msger.AbortWorker("macro worker failed to load libraries")
        return
    }
    try {
        let response = String.fromUtf8(msg.toArray())
        if (response != "RespondFindDef ") {
            let _ = msger.AbortWorker("macro worker could not load library: " + response)
        }
    } catch (_: Exception) {
        let _ = msger.AbortWorker("invalid macro worker library response")
    }
}

private func failWorkerCalls(calls: ArrayList<MacroCall>, reason: String): Bool {
    let msger = MacroProcMsger.GetInstance()
    let _ = msger.AbortWorker(reason)
    for (call in calls) {
        if (!call.isDataReady) {
            call.workerFailure = msger.workerError
            call.status = MacroEvalStatus.FAIL
            call.RequireInvocation().newTokens.clear()
        }
    }
    return false
}

public func SendMacroCallTaskToServer(call: MacroCall): Bool {
    call.isDataReady = false
    call.hasSend = false
    return SendMacroCallsTaskToServer(ArrayList<MacroCall>([call]))
}

public func WaitMacroCallEvalResultFromServer(call: MacroCall): Unit {
    let _ = WaitMacroCallsEvalResultFromServer(ArrayList<MacroCall>([call]))
}

@When[os == "JS"]
func CreateMacroSrvProcess(_: MacroEvaluation): Unit {
    ()
}

@When[os == "Windows"]
func CreateMacroSrvProcess(evaluation: MacroEvaluation): Unit {
        synchronized(MacroProcMsger.GetInstance().mutex) {
            let msger = MacroProcMsger.GetInstance()
            if (msger.macroSrvRun.load()) {
                return
            }
            msger.CloseClientResource()
            if (!CreateMacroMsgPipe()) {
                return
            }
            msger.pipeError.store(false)
            try (startupInfo = LibC.malloc<StartupInfo>().asResource(),
                processInformation = LibC.malloc<ProcessInformation>().asResource()) {
                unsafe {
                    startupInfo.value.write(StartupInfo())
                    processInformation.value.write(ProcessInformation())
                }
                RedirectStdOutForMarcoSrv(startupInfo.value)
                let command = GetMacroSrvCmd(evaluation.enableParallelMacro,
                    evaluation.ci.GetGlobalOptions().executablePath)
                try (commandLine = Utf8ToWideString(command).asResource()) {
                    if (commandLine.value.isNull() || unsafe { CreateProcessW(CPointer<UInt16>(), commandLine.value,
                        CPointer<SecurityAttributes>(), CPointer<SecurityAttributes>(), 1, 0u32, CPointer<Unit>(),
                        CPointer<UInt16>(), startupInfo.value, processInformation.value) } == 0) {
                        CloseSrvPipe()
                        msger.CloseClientResource()
                        Errorln("Create " + MACRO_SRV_NAME + " fail!")
                        return
                    }
                }
                msger.macroSrvRun.store(true)
                let pi = unsafe { processInformation.value.read() }
                let process = pi.process
                let thread = pi.thread
                let _ = ConcurrencyBudget.Get().SpawnUnbudgeted({ => WaitProcessExit(process) })
                msger.hProcess = process
                msger.hThread = thread
                CreateJobObjectForMacroSrv()
                CloseSrvPipe()
            }
        }
    }

extend MacroEvaluation {
    public func SendMacroDefTask(macroLibs: ArrayList<String>): Bool {
        return SendMacroDefTaskToServer(macroLibs)
    }

    public func SendExitStgTask(): Unit {
        SendExitStgTaskToServer()
    }

    public func WaitMacroDefResult(): Unit {
        WaitMacroDefResultFromServer()
    }

    public func SendMacroCallTask(call: MacroCall): Bool {
        return SendMacroCallTaskToServer(call)
    }

    public func WaitMacroCallEvalResult(call: MacroCall): Unit {
        WaitMacroCallEvalResultFromServer(call)
    }

    public func SendMacroCallsTask(calls: ArrayList<MacroCall>): Bool {
        return SendMacroCallsTaskToServer(calls)
    }

    public func WaitMacroCallsEvalResult(calls: ArrayList<MacroCall>): Bool {
        return WaitMacroCallsEvalResultFromServer(calls)
    }

    public func DeserializeMacroCallsResult(calls: ArrayList<MacroCall>, msgList: ArrayList<ArrayList<UInt8>>): Bool {
        return DeserializeMacroCallsResultFromServer(calls, msgList)
    }

}


public func SendMacroCallsTaskToServer(calls: ArrayList<MacroCall>): Bool {
    let needSendCalls = ArrayList<MacroCall>()
    for (call in calls) {
        if (!call.hasSend) {
            needSendCalls.add(call)
            call.hasSend = true
        }
    }
    @When[os == "Linux" || os == "macOS" || os == "iOS"]
    let msg = workerCallsFrame(needSendCalls)
    @When[os == "Windows" || os == "JS"]
    let msg = ArrayList<UInt8>()
    @When[os == "Windows" || os == "JS"]
    let _ = MacroEvalMsgSerializer().SerializeMultiCallsMsg(needSendCalls, msg)
    if (!MacroProcMsger.GetInstance().SendMsgToSrv(msg)) {
        return failWorkerCalls(calls, "failed to send request to macro worker")
    }
    return true
}

public func WaitMacroCallsEvalResultFromServer(calls: ArrayList<MacroCall>): Bool {
    var foundEvalmc = false
    for (call in calls) {
        if (!call.isDataReady) {
            foundEvalmc = true
            break
        }
    }
    if (!foundEvalmc) {
        return true
    }
    let msgList = ArrayList<ArrayList<UInt8>>()
    if (!MacroProcMsger.GetInstance().ReadAllMsgFromSrv(msgList)) {
        return failWorkerCalls(calls, "macro worker exited before returning a result")
    }
    try {
        if (DeserializeMacroCallsResultFromServer(calls, msgList)) { return true }
    } catch (_: Exception) {
        return failWorkerCalls(calls, "malformed macro worker response")
    } catch (_: Error) {
        return failWorkerCalls(calls, "invalid macro worker response")
    }
    return failWorkerCalls(calls, "unexpected macro worker response")
}

public func DeserializeMacroCallsResultFromServer(calls: ArrayList<MacroCall>, msgList: ArrayList<ArrayList<UInt8>>): Bool {
    for (msg in msgList) {
        if (!isTextFrame(msg)) {
            if (!installSdkResult(calls, msg)) { return false }
            continue
        }
        if (MacroEvalMsgSerializer.GetMacroMsgContenType(msg) != MacroMsgContent.MACRO_RESULT) { return false }
        let id = Box<String>("")
        let pos = Box<Position>(INVALID_POSITION)
        MacroEvalMsgSerializer.DeSerializeIdInfoFromResult(id, pos, msg)
        var findFlag = false
        for (call in calls) {
            let invocation = call.RequireInvocation()
            if (!IsResultForMacCall(id.value, pos.value, invocation)) {
                continue
            }
            if (call.isDataReady) {
                Errorln("duplicate macro result " + id.value + pos.value.ToString())
                return false
            }
            findFlag = true
            MacroEvalMsgSerializer.DeSerializeTksFromResult(invocation.newTokens, msg)
            call.status = MacroEvalMsgSerializer.DeSerializeStatusFromResult(msg)
            if (call.status != MacroEvalStatus.INIT && call.status != MacroEvalStatus.SUCCESS &&
                call.status != MacroEvalStatus.FAIL && call.status != MacroEvalStatus.EVAL) { return false }
            if (!call.cacheKey.isEmpty() && !MacroEvalMsgSerializer.IsContextFreeResult(msg)) {
                call.usedContext = true
            }
            MacroEvalMsgSerializer.DeSerializeItemsFromResult(call.items, msg)
            MacroEvalMsgSerializer.DeSerializeAssertParentsFromResult(call.assertParents, msg)
            let diags = ArrayList<Diagnostic>()
            MacroEvalMsgSerializer.DeSerializeDiagsFromResult(diags, msg)
            for (diag in diags) {
                call.DiagReport(DiagSeverityIndex(diag.diagSeverity), MakeRange(diag.start, diag.end),
                    diag.errorMessage, diag.mainHint.str)
            }
            call.isDataReady = true
            for (parentName in call.assertParents) {
                call.ReportParentFailure(parentName)
            }
            break
        }
        if (!findFlag) {
            Errorln("DeserializeMacroCallsResult not find macCall for result " + id.value + pos.value.ToString())
            return false
        }
    }
    return true
}
