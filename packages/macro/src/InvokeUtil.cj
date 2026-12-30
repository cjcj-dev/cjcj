package cjcj::macro_pkg

import cjcj::basic.{Errorln, Warningln}
import cjcj::utils.FileUtil
import std.collection.*
import std.convert.*
import std.sync.*
import std.time.*

@When[os == "Linux" || os == "macOS" || os == "iOS"]
foreign {
    func close(fd: Int32): Int32
    func read(fd: Int32, buf: CPointer<UInt8>, count: UIntNative): IntNative
    func write(fd: Int32, buf: CPointer<UInt8>, count: UIntNative): IntNative
}

@When[os == "JS"]
private func close(_: Int32): Int32 { -1i32 }
@When[os == "JS"]
private func read(_: Int32, _: CPointer<UInt8>, _: UIntNative): IntNative { -1 }
@When[os == "JS"]
private func write(_: Int32, _: CPointer<UInt8>, _: UIntNative): IntNative { -1 }
@When[os == "JS"]
internal func GetPosixPipeErrno(): Int32 { 0i32 }

@When[os == "Linux"]
foreign {
    func __errno_location(): CPointer<Int32>
}

@When[os == "macOS" || os == "iOS"]
foreign {
    func __error(): CPointer<Int32>
}

@When[os == "Linux"]
internal func GetPosixPipeErrno(): Int32 {
    return unsafe { __errno_location().read() }
}

@When[os == "macOS" || os == "iOS"]
internal func GetPosixPipeErrno(): Int32 {
    return unsafe { __error().read() }
}

@When[os == "Windows"]
foreign {
    func CloseHandle(handle: CPointer<Unit>): Int32
    func WriteFile(handle: CPointer<Unit>, buffer: CPointer<UInt8>, bytesToWrite: UInt32,
        bytesWritten: CPointer<UInt32>, overlapped: CPointer<Unit>): Int32
    func ReadFile(handle: CPointer<Unit>, buffer: CPointer<UInt8>, bytesToRead: UInt32,
        bytesRead: CPointer<UInt32>, overlapped: CPointer<Unit>): Int32
    func PeekNamedPipe(handle: CPointer<Unit>, buffer: CPointer<UInt8>, bufferSize: UInt32,
        bytesRead: CPointer<UInt32>, totalBytesAvail: CPointer<UInt32>, bytesLeftThisMessage: CPointer<UInt32>): Int32
    func GetLastError(): UInt32
}

@When[os == "Linux"]
private let DLOPEN_MODE: Int32 = 0x101

@When[os == "macOS" || os == "iOS"]
private let DLOPEN_MODE: Int32 = 0x9

@When[os == "JS"]
private let DLOPEN_MODE: Int32 = 0

@When[os != "Windows" && os != "JS"]
foreign {
    func dlopen(filename: CString, flag: Int32): CPointer<Unit>
    func dlsym(handle: CPointer<Unit>, symbol: CString): CPointer<Unit>
    func dlclose(handle: CPointer<Unit>): Int32
    func realpath(path: CString, resolvedPath: CString): CString
    func dlerror(): CString
    func free(ptr: CString): Unit
}

@When[os == "JS"]
foreign {
    func free(ptr: CString): Unit
}
@When[os == "JS"]
private func dlopen(_: CString, _: Int32): CPointer<Unit> { CPointer<Unit>() }
@When[os == "JS"]
private func dlsym(_: CPointer<Unit>, _: CString): CPointer<Unit> { CPointer<Unit>() }
@When[os == "JS"]
private func dlclose(_: CPointer<Unit>): Int32 { 0i32 }
@When[os == "JS"]
private func realpath(_: CString, _: CString): CString { CString(CPointer<UInt8>()) }
@When[os == "JS"]
private func dlerror(): CString { CString(CPointer<UInt8>()) }

// glibc: LM_ID_NEWLM=-1, RTLD_NOW=2, RTLD_DI_LMID=1.
// dlmopen rejects RTLD_GLOBAL outside the base namespace (invalid mode).
// A second libcangjie-runtime.so must not be dlopen'd into the base namespace:
// Loader.cpp:18 uses dlopen(RTLD_NOW|RTLD_GLOBAL), and the first SONAME wins.
@When[os == "Linux"]
private let LM_ID_NEWLM: Int64 = -1

@When[os == "Linux"]
private let RTLD_DI_LMID: Int32 = 1

@When[os == "Linux"]
private let RTLD_NOW_LOCAL: Int32 = 0x2

@When[os == "Linux"]
foreign {
    func dlmopen(lmid: IntNative, filename: CString, flag: Int32): CPointer<Unit>
    func dlinfo(handle: CPointer<Unit>, request: Int32, info: CPointer<Int64>): Int32
}

@When[os == "Windows"]
foreign {
    func LoadLibraryA(filename: CString): CPointer<Unit>
    func GetModuleHandleA(filename: CString): CPointer<Unit>
    func GetProcAddress(handle: CPointer<Unit>, symbol: CString): CPointer<Unit>
    func FreeLibrary(handle: CPointer<Unit>): Int32
    func free(ptr: CString): Unit
}

@C
struct RuntimeHeapParamC {
    let regionSize: UIntNative
    let heapSize: UIntNative
    let exemptionThreshold: Float64
    let heapUtilization: Float64
    let heapGrowth: Float64
    let heapSizeSet: Bool
    let softHeapSize: UIntNative
    let softHeapSizeSet: Bool

    init(regionSize: UIntNative, heapSize: UIntNative, exemptionThreshold: Float64, heapUtilization: Float64,
        heapGrowth: Float64, heapSizeSet: Bool, softHeapSize: UIntNative, softHeapSizeSet: Bool) {
        this.regionSize = regionSize
        this.heapSize = heapSize
        this.exemptionThreshold = exemptionThreshold
        this.heapUtilization = heapUtilization
        this.heapGrowth = heapGrowth
        this.heapSizeSet = heapSizeSet
        this.softHeapSize = softHeapSize
        this.softHeapSizeSet = softHeapSizeSet
    }
}

@C
struct RuntimeGCParamC {
    let gcThreshold: UIntNative
    let garbageThreshold: Float64
    let gcInterval: UInt64
    let backupGCInterval: UInt64
    let parallelGCThreads: UInt32
    let concGCThreads: UInt32
    let youngGCThreads: UInt32
    let oldGCThreads: UInt32
    let parallelGCThreadsSet: Bool
    let concGCThreadsSet: Bool
    let youngGCThreadsSet: Bool
    let oldGCThreadsSet: Bool
    let staticGCThreads: Bool
    let maxTenuringThreshold: UInt32
    let zTenuringThreshold: Int32
    let maxTenuringThresholdSet: Bool
    let zTenuringThresholdSet: Bool

    init(gcThreshold: UIntNative, garbageThreshold: Float64, gcInterval: UInt64,
        backupGCInterval: UInt64, parallelGCThreads: UInt32, concGCThreads: UInt32,
        youngGCThreads: UInt32, oldGCThreads: UInt32, parallelGCThreadsSet: Bool,
        concGCThreadsSet: Bool, youngGCThreadsSet: Bool, oldGCThreadsSet: Bool,
        staticGCThreads: Bool, maxTenuringThreshold: UInt32, zTenuringThreshold: Int32,
        maxTenuringThresholdSet: Bool, zTenuringThresholdSet: Bool) {
        this.gcThreshold = gcThreshold
        this.garbageThreshold = garbageThreshold
        this.gcInterval = gcInterval
        this.backupGCInterval = backupGCInterval
        this.parallelGCThreads = parallelGCThreads
        this.concGCThreads = concGCThreads
        this.youngGCThreads = youngGCThreads
        this.oldGCThreads = oldGCThreads
        this.parallelGCThreadsSet = parallelGCThreadsSet
        this.concGCThreadsSet = concGCThreadsSet
        this.youngGCThreadsSet = youngGCThreadsSet
        this.oldGCThreadsSet = oldGCThreadsSet
        this.staticGCThreads = staticGCThreads
        this.maxTenuringThreshold = maxTenuringThreshold
        this.zTenuringThreshold = zTenuringThreshold
        this.maxTenuringThresholdSet = maxTenuringThresholdSet
        this.zTenuringThresholdSet = zTenuringThresholdSet
    }
}

@C
struct RuntimeLogParamC {
    let logLevel: Int32

    init(logLevel: Int32) {
        this.logLevel = logLevel
    }
}

@C
struct RuntimeConcurrencyParamC {
    let thStackSize: UIntNative
    let coStackSize: UIntNative
    let processorNum: UInt32

    init(thStackSize: UIntNative, coStackSize: UIntNative, processorNum: UInt32) {
        this.thStackSize = thStackSize
        this.coStackSize = coStackSize
        this.processorNum = processorNum
    }
}

@C
struct RuntimeConfigParamC {
    let heapParam: RuntimeHeapParamC
    let gcParam: RuntimeGCParamC
    let logParam: RuntimeLogParamC
    let coParam: RuntimeConcurrencyParamC

    init(heapParam: RuntimeHeapParamC, gcParam: RuntimeGCParamC, logParam: RuntimeLogParamC,
        coParam: RuntimeConcurrencyParamC) {
        this.heapParam = heapParam
        this.gcParam = gcParam
        this.logParam = logParam
        this.coParam = coParam
    }
}

private type RuntimeInitFunc = CFunc<(CPointer<RuntimeConfigParamC>) -> Int32>
private type RuntimeFiniFunc = CFunc<() -> Int32>
private type RuntimeTaskResultFunc = CFunc<(CPointer<Unit>, CPointer<CPointer<Unit>>) -> Int32>

private let CJ_RUNTIME_INIT: String = "InitCJRuntime"
private let CJ_RUNTIME_FINI: String = "FiniCJRuntime"
private let CJ_NEW_TASK_FROM_C: String = "RunCJTask"
private let CJ_RELEASE_HANDLE_FROM_C: String = "ReleaseHandle"
private let CJ_GET_TASK_RET: String = "GetTaskRet"
private let CJ_PACKAGE_INIT_BEGIN: String = "CJ_MCC_PackageInitBegin"
@When[os == "Windows"]
private let CJ_HEAP_SIZE: String = "CJHEAPSIZE"
@When[os != "Windows"]
private let CJ_HEAP_SIZE: String = "cjHeapSize"
@When[os == "Windows"]
private let CJ_STACK_SIZE: String = "CJSTACKSIZE"
@When[os != "Windows"]
private let CJ_STACK_SIZE: String = "cjStackSize"
private let UNIT_LEN: Int64 = 2
private let KB_SIZE: UIntNative = 1024
private let MB_SIZE: UIntNative = 1024 * 1024
private let MIN_HEAP_SIZE: UIntNative = 4 * 1024
private let MIN_STACK_SIZE: UIntNative = 64
private let MAX_STACK_SIZE: UIntNative = 1024 * 1024

// InitCJRuntime interprets zero heap sizes/budgets using its platform defaults.
// CangjieRuntimeApi.cpp config initialization is the heap default-value contract.
// Thread and coroutine stacks are KB and match InvokeUtil.h:50-51, not the
// process default that a zero stack selects.
public let REGION_SIZE: UIntNative = 64
public let HEAP_SIZE: UIntNative = 0
public let HEAP_SIZE_SET: Bool = false
public let SOFT_HEAP_SIZE: UIntNative = 0
public let SOFT_HEAP_SIZE_SET: Bool = false
public let EXEMPTION_THRESHOLD: Float64 = 0.8
public let HEAP_UTILIZATION: Float64 = 0.8
public let HEAP_GROWTH: Float64 = 0.15
public let GC_THRESHOLD: UIntNative = 0
public let GARBAGE_THRESHOLD: Float64 = 0.5
public let GC_INTERVAL: UInt64 = 150
public let BACKUP_GC_INTERVAL: UInt64 = 0
// R ee7cd Cangjie.h GCParam: keep worker counts and their origin bits in
// declaration order. ZGC zArguments.cpp:56-83 distinguishes a default zero
// budget from an explicitly supplied one; macro configuration leaves both
// the counts and origin bits unset so the runtime performs its normal selection.
// Zero worker budgets and unset thresholds select runtime ergonomics.
public let PARALLEL_GC_THREADS: UInt32 = 0
public let CONC_GC_THREADS: UInt32 = 0
public let YOUNG_GC_THREADS: UInt32 = 0
public let OLD_GC_THREADS: UInt32 = 0
public let PARALLEL_GC_THREADS_SET: Bool = false
public let CONC_GC_THREADS_SET: Bool = false
public let YOUNG_GC_THREADS_SET: Bool = false
public let OLD_GC_THREADS_SET: Bool = false
public let STATIC_GC_THREADS: Bool = false
public let MAX_TENURING_THRESHOLD: UInt32 = 15
public let Z_TENURING_THRESHOLD: Int32 = -1
public let MAX_TENURING_THRESHOLD_SET: Bool = false
public let Z_TENURING_THRESHOLD_SET: Bool = false
public let STACK_SIZE: UIntNative = 64 * 1024
public let CO_STACK_SIZE: UIntNative = 4 * 1024
public let PROCESSOR_NUM: UInt32 = 0u32
public let HEAP_INITIAL_SIZE: UIntNative = 64 * 1024

public class RuntimeHandle {
    var libraryVersion = ""
    public var path: String = ""
    public var symbol: String = ""
    public var opened: Bool = false
    public var runtimeManaged: Bool = false
    public var retain: Bool = false
    public var raw: CPointer<Unit> = CPointer<Unit>()
    public var symbolRaw: CPointer<Unit> = CPointer<Unit>()

    public init() {}

    public init(path: String, raw!: CPointer<Unit> = CPointer<Unit>()) {
        this.path = path
        this.raw = raw
        opened = !raw.isNull()
    }
}

private let openedLibHandlesLock: Mutex = Mutex()
private let openedLibHandles: ArrayList<RuntimeHandle> = ArrayList<RuntimeHandle>()

@When[os != "Windows"]
private func getNativeSymbol(handle: CPointer<Unit>, name: CString): CPointer<Unit> {
    return unsafe { dlsym(handle, name) }
}

@When[os == "Windows"]
private func getNativeSymbol(handle: CPointer<Unit>, name: CString): CPointer<Unit> {
    return unsafe { GetProcAddress(handle, name) }
}

@When[os != "Windows"]
private func closeNativeLibrary(handle: CPointer<Unit>): Int64 {
    return Int64(unsafe { dlclose(handle) })
}

@When[os == "Windows" || test]
internal func NormalizeWindowsFreeLibraryResult(res: Int32): Int64 {
    if (res != 0) {
        return 0
    }
    return -1
}

@When[os == "Windows"]
private func closeNativeLibrary(handle: CPointer<Unit>): Int64 {
    return NormalizeWindowsFreeLibraryResult(unsafe { FreeLibrary(handle) })
}

private func getRuntimeEnv(envs: ArrayList<(String, String)>, key: String): Option<String> {
    for ((name, value) in envs) {
        if (name == key) {
            return Some(value)
        }
    }
    return None
}

private func lowerAscii(value: String): String {
    let builder = StringBuilder()
    for (byte in value.toArray()) {
        if (byte >= b'A' && byte <= b'Z') {
            builder.append(String.fromUtf8([byte - b'A' + b'a']))
        } else {
            builder.append(String.fromUtf8([byte]))
        }
    }
    return builder.toString()
}

private func GetSizeFromEnv(raw: String): Option<UIntNative> {
    let value = lowerAscii(raw.replace(" ", ""))
    if (value.size <= UNIT_LEN) {
        return None
    }
    let unit = value[(value.size - UNIT_LEN)..]
    if (unit != "kb" && unit != "mb" && unit != "gb") {
        return None
    }
    let numberPart = value[0..(value.size - UNIT_LEN)]
    let parsed = try {
        Int32.parse(numberPart)
    } catch (e: Exception) {
        return None
    }
    if (parsed <= 0) {
        return Some(0)
    }
    let base = UIntNative(parsed)
    if (unit == "kb") {
        return Some(base)
    }
    if (unit == "mb") {
        return Some(base * KB_SIZE)
    }
    return Some(base * MB_SIZE)
}

private func GetHeapSizeFromEnv(envs: ArrayList<(String, String)>): UIntNative {
    if (let Some(raw) <- getRuntimeEnv(envs, CJ_HEAP_SIZE)) {
        if (let Some(size) <- GetSizeFromEnv(raw)) {
            if (size >= MIN_HEAP_SIZE) {
                return size
            }
            Warningln("unsupported cjHeapSize for macro, must >= 4MB, using runtime default size")
            return HEAP_SIZE
        }
        Warningln("unsupported cjHeapSize for macro, using runtime default size")
    }
    return HEAP_SIZE
}

private func GetStackSizeFromEnv(envs: ArrayList<(String, String)>): UIntNative {
    if (let Some(raw) <- getRuntimeEnv(envs, CJ_STACK_SIZE)) {
        if (let Some(size) <- GetSizeFromEnv(raw)) {
            if (size >= MIN_STACK_SIZE && size <= MAX_STACK_SIZE) {
                return size
            }
            Warningln("unsupported cjStackSize for macro, the valid range is [64KB, 1GB], using runtime default size")
            return CO_STACK_SIZE
        }
        Warningln("unsupported cjStackSize for macro, using runtime default size")
    }
    return CO_STACK_SIZE
}

private func makeRuntimeConfig(envs: ArrayList<(String, String)>): RuntimeConfigParamC {
    let heapSize = GetHeapSizeFromEnv(envs)
    // Environment soft values are parsed in bytes by GCArguments before the
    // zArguments.cpp:40-52 origin split; do not round them through the KB API.
    return RuntimeConfigParamC(
        RuntimeHeapParamC(REGION_SIZE, heapSize, EXEMPTION_THRESHOLD, HEAP_UTILIZATION, HEAP_GROWTH,
            getRuntimeEnv(envs, CJ_HEAP_SIZE).isSome() || HEAP_SIZE_SET, SOFT_HEAP_SIZE, SOFT_HEAP_SIZE_SET),
        RuntimeGCParamC(GC_THRESHOLD, GARBAGE_THRESHOLD, GC_INTERVAL, BACKUP_GC_INTERVAL,
            PARALLEL_GC_THREADS, CONC_GC_THREADS, YOUNG_GC_THREADS, OLD_GC_THREADS,
            PARALLEL_GC_THREADS_SET, CONC_GC_THREADS_SET, YOUNG_GC_THREADS_SET, OLD_GC_THREADS_SET, STATIC_GC_THREADS,
            MAX_TENURING_THRESHOLD, Z_TENURING_THRESHOLD, MAX_TENURING_THRESHOLD_SET, Z_TENURING_THRESHOLD_SET),
        RuntimeLogParamC(5),
        RuntimeConcurrencyParamC(STACK_SIZE, GetStackSizeFromEnv(envs), PROCESSOR_NUM))
}

@When[os == "JS"]
public func OpenSymbolTable(libPath: String, dlopenMode!: Int32 = DLOPEN_MODE): RuntimeHandle {
    let _ = dlopenMode
    return RuntimeHandle(libPath)
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
public func OpenSymbolTable(libPath: String, dlopenMode!: Int32 = DLOPEN_MODE): RuntimeHandle {
    var result = RuntimeHandle()
    try (path = unsafe { LibC.mallocCString(libPath) }.asResource()) {
        let realpathRes = unsafe { realpath(path.value, CString(CPointer<UInt8>())) }
        if (realpathRes.isNull()) {
            Errorln("could not get realpath of library: " + libPath)
            return result
        }
        let rawHandle = unsafe { dlopen(realpathRes, dlopenMode) }
        unsafe { free(realpathRes) }
        let handle = RuntimeHandle(libPath, raw: rawHandle)
        if (!handle.opened) {
            Errorln("could not load the dynamic library: " + libPath)
            Errorln("error info is: " + unsafe { dlerror() }.toString())
        }
        result = handle
    } catch (e: Exception) {
        result = RuntimeHandle()
    }
    return result
}

@When[os == "Windows"]
public func OpenSymbolTable(libPath: String): RuntimeHandle {
    var result = RuntimeHandle()
    try (path = unsafe { LibC.mallocCString(libPath) }.asResource()) {
        let handle = RuntimeHandle(libPath, raw: unsafe { LoadLibraryA(path.value) })
        if (!handle.opened) {
            Errorln("could not load the dynamic library: " + libPath)
        }
        result = handle
    } catch (e: Exception) {
        result = RuntimeHandle()
    }
    return result
}

@When[os == "Windows" || os == "JS"]
public func OpenSymbolTableSafely(path: String): RuntimeHandle {
    let handle = OpenSymbolTable(path)
    if (handle.opened) {
        SetOpenedLibHandles(handle)
    }
    return handle
}

@When[os == "Linux" || os == "macOS" || os == "iOS"]
public func OpenSymbolTableSafely(path: String): RuntimeHandle {
    let handle = OpenSymbolTable(path, dlopenMode: 0x2 | 0x0)
    if (handle.opened) {
        SetOpenedLibHandles(handle)
    }
    return handle
}

// Load into an existing link map. dlmopen does not publish the SONAME into the
// base namespace, so NEEDED libcangjie-runtime.so binds to the copy already in
// that map (PackageInit.cpp:68-92 only sees files registered there).
@When[os == "Linux"]
private func OpenInLinkMap(libPath: String, lmid: Int64): RuntimeHandle {
    var result = RuntimeHandle()
    try (path = unsafe { LibC.mallocCString(libPath) }.asResource()) {
        let realpathRes = unsafe { realpath(path.value, CString(CPointer<UInt8>())) }
        if (realpathRes.isNull()) {
            Errorln("could not get realpath of library: " + libPath)
            return result
        }
        let rawHandle = unsafe { dlmopen(IntNative(lmid), realpathRes, RTLD_NOW_LOCAL) }
        unsafe { free(realpathRes) }
        let handle = RuntimeHandle(libPath, raw: rawHandle)
        if (!handle.opened) {
            Errorln("could not load the dynamic library: " + libPath)
            Errorln("error info is: " + unsafe { dlerror() }.toString())
        }
        result = handle
    } catch (e: Exception) {
        result = RuntimeHandle()
    }
    return result
}

@When[os == "Linux"]
private func ReadLinkMapId(raw: CPointer<Unit>): Option<Int64> {
    if (raw.isNull()) {
        return None
    }
    var result = None<Int64>
    try (slot = LibC.malloc<Int64>().asResource()) {
        if (!slot.value.isNull()) {
            unsafe {
                slot.value.write(0)
                if (dlinfo(raw, RTLD_DI_LMID, slot.value) == 0) {
                    result = Some(slot.value.read())
                }
            }
        }
    } catch (e: Exception) {
        result = None<Int64>
    }
    return result
}

@When[os == "Linux"]
private func OpenMacroInNamespace(path: String): Option<RuntimeHandle> {
    if (!RuntimeInit.GetInstance().HasLinkMap()) {
        return None<RuntimeHandle>
    }
    let handle = OpenInLinkMap(path, RuntimeInit.GetInstance().LinkMapId())
    if (handle.opened) {
        // The isolated map has its own libcangjie-std-ast.  Register the
        // selfhost MacroCall adapters on this handle before exposing the
        // macro entry point; otherwise CJ_CheckParentContext falls through
        // to the legacy C++ MacroCall* interpretation of the id cell.
        if (let Some(message) <- RegisterMacroHostDispatchInNamespace(handle)) {
            Errorln(message)
            let _ = CloseSymbolTable(handle)
            return Some(RuntimeHandle(path))
        }
        handle.retain = true
    }
    return Some(handle)
}

@When[os != "Linux"]
private func OpenMacroInNamespace(path: String): Option<RuntimeHandle> {
    return None<RuntimeHandle>
}

// A precompiled macro keeps the RPATH chosen by its producer. Reject a stale
// SDK binding before native image initialization, for imported, explicit, and
// server-loaded macros alike. The normal repair is recompilation/relinking.
@When[os == "Linux"]
foreign func CJSelfhostCheckMacroRuntimeBinding(image: CString, runtimeDirectory: CString): Int32

@When[os == "Linux"]
private func HasCurrentMacroRuntimeBinding(path: String): Bool {
    if (let Some(runtimeDirectory) <- RuntimeInit.GetInstance().GetRuntimeDirectory()) {
        try (image = unsafe { LibC.mallocCString(path) }.asResource(),
            directory = unsafe { LibC.mallocCString(runtimeDirectory) }.asResource()) {
            if (!image.value.isNull() && !directory.value.isNull()) {
                return unsafe { CJSelfhostCheckMacroRuntimeBinding(image.value, directory.value) } == 0
            }
        } catch (_: Exception) {
            return false
        }
    }
    return false
}

@When[os != "Linux"]
private func HasCurrentMacroRuntimeBinding(path: String): Bool { return true }

// Cangjie images register runtime metadata. Pair the runtime loader's path
// handle with FindCJSymbol/UnloadCJLibrary, rather than bypassing it with dlclose.
public func OpenMacroLibrary(selectedPath: String): RuntimeHandle {
    // A selected bare name refers to the file in cwd. Give the loader a path
    // so it does not search for that name again. Preserve explicit paths:
    // their spelling can determine where the loader expands $ORIGIN.
    @When[os == "Linux" || os == "macOS" || os == "iOS"]
    let path = if (!selectedPath.isEmpty() && !selectedPath.contains("/")) { "./" + selectedPath } else { selectedPath }
    @When[os == "Windows" || os == "JS"]
    let path = selectedPath
    if (!HasCurrentMacroRuntimeBinding(path)) {
        Errorln("macro runtime binding is missing or belongs to another SDK; rebuild or relink macro with the current SDK: " + selectedPath)
        return RuntimeHandle(selectedPath)
    }
    // The runtime owns one entry per image. Serialize lookup, load, and
    // registration under openedLibHandlesLock so concurrent callers reuse the
    // same handle instead of mapping the image twice.
    synchronized(openedLibHandlesLock) {
        for (opened in openedLibHandles) {
            if (opened.opened && opened.path == path && (opened.runtimeManaged || opened.retain)) {
                return opened
            }
        }
        let version = macroLibraryVersion(path)
        if (let Some(handle) <- OpenMacroInNamespace(path)) {
            handle.libraryVersion = version
            if (handle.opened) {
                openedLibHandles.add(handle)
            }
            return handle
        }
        let handle = RuntimeHandle(path)
        handle.libraryVersion = version
        let load = GetTaskRuntimeMethodPointer("LoadCJLibrary")
        if (load.isNull()) {
            return handle
        }
        try (libraryName = unsafe { LibC.mallocCString(path) }.asResource()) {
            handle.opened = unsafe { CFunc<(CString) -> Int32>(load)(libraryName.value) } == 0
            handle.runtimeManaged = handle.opened
        } catch (e: Exception) {
            handle.opened = false
        }
        if (handle.opened) {
            openedLibHandles.add(handle)
        }
        return handle
    }
}

public func GetMethod(handle: RuntimeHandle, name: String): Option<String> {
    let pointer = GetMethodPointer(handle, name)
    if (pointer.isNull()) {
        return None
    }
    handle.symbolRaw = pointer
    return Some(name)
}

@When[os == "JS"]
public func GetMethodPointer(_: RuntimeHandle, _: String): CPointer<Unit> {
    return CPointer<Unit>()
}

@When[os != "JS"]
public func GetMethodPointer(handle: RuntimeHandle, name: String): CPointer<Unit> {
    if (!handle.opened || (!handle.runtimeManaged && handle.raw.isNull()) || name.isEmpty()) {
        return CPointer<Unit>()
    }
    var result = CPointer<Unit>()
    try (symbolName = unsafe { LibC.mallocCString(name) }.asResource()) {
        var symbol = CPointer<Unit>()
        if (handle.runtimeManaged) {
            let find = GetTaskRuntimeMethodPointer("FindCJSymbol")
            if (!find.isNull()) {
                try (libraryName = unsafe { LibC.mallocCString(handle.path) }.asResource()) {
                    symbol = unsafe {
                        CFunc<(CString, CString) -> CPointer<Unit>>(find)(libraryName.value, symbolName.value)
                    }
                }
            }
        } else {
            symbol = getNativeSymbol(handle.raw, symbolName.value)
        }
        result = symbol
    } catch (e: Exception) {
        result = CPointer<Unit>()
    }
    return result
}

// PackageInitBegin consults the image that resolved the call
// (PackageInit.cpp:242-252). LoadCJLibrary must register in that same image,
// and RunCJTask must attach the thread there. Upstream resolves both from the
// single opened handle (InvokeUtilCJNative.cpp:192-194).
@When[os == "JS"]
public func GetTaskRuntimeMethodPointer(_: String): CPointer<Unit> {
    return CPointer<Unit>()
}

@When[os != "JS"]
public func GetTaskRuntimeMethodPointer(name: String): CPointer<Unit> {
    let runtime = RuntimeInit.GetInstance()
    if (runtime.taskOnOpenedRuntime) {
        if (let Some(opened) <- runtime.GetHandle()) {
            let method = GetMethodPointer(opened, name)
            if (!method.isNull()) {
                return method
            }
        }
        return CPointer<Unit>()
    }
    return GetHostRuntimeMethodPointer(name)
}

// The Cangjie host has already initialized its runtime before main. Resolve
// fallback tasks against that mapping, not a second runtime beside the compiler.
@When[os != "Windows"]
private func GetHostRuntimeMethodPointer(name: String): CPointer<Unit> {
    let host = RuntimeHandle("", raw: unsafe { dlopen(CString(CPointer<UInt8>()), 0x1) })
    let method = GetMethodPointer(host, name)
    let _ = CloseSymbolTable(host)
    return method
}

// hostHasAdmission must be sampled before OpenSymbolTable. dlopen(NULL) after a
// RTLD_GLOBAL open sees the pin and would treat it as the process image.
internal func HostExportsPackageInitAdmission(): Bool {
    return !GetHostRuntimeMethodPointer(CJ_PACKAGE_INIT_BEGIN).isNull()
}

private func AdmissionOnlyInOpenedImage(hostHasAdmission: Bool, opened: RuntimeHandle): Bool {
    if (hostHasAdmission) {
        return false
    }
    return !GetMethodPointer(opened, CJ_PACKAGE_INIT_BEGIN).isNull()
}

@When[os == "Windows"]
private func GetHostRuntimeMethodPointer(name: String): CPointer<Unit> {
    var method = CPointer<Unit>()
    try (moduleName = unsafe { LibC.mallocCString("libcangjie-runtime.dll") }.asResource()) {
        // GetModuleHandle borrows the startup module; do not FreeLibrary it.
        let host = RuntimeHandle("", raw: unsafe { GetModuleHandleA(moduleName.value) })
        method = GetMethodPointer(host, name)
    } catch (e: Exception) {
        method = CPointer<Unit>()
    }
    return method
}

public func CloseSymbolTable(handle: RuntimeHandle): Int64 {
    if (!handle.opened) {
        return 0
    }
    // A live admission image and the libraries mapped into its link namespace
    // stay mapped until process exit. dlclose would run their fini against a
    // still-initialized runtime.
    if (handle.retain) {
        return 0
    }
    var ret: Int64 = 0
    if (handle.runtimeManaged) {
        let unload = GetTaskRuntimeMethodPointer("UnloadCJLibrary")
        if (unload.isNull()) {
            return -1
        }
        try (libraryName = unsafe { LibC.mallocCString(handle.path) }.asResource()) {
            ret = Int64(unsafe { CFunc<(CString) -> Int32>(unload)(libraryName.value) })
        } catch (e: Exception) {
            return -1
        }
    } else if (!handle.raw.isNull()) {
        ret = closeNativeLibrary(handle.raw)
    }
    if (ret != 0) {
        return ret
    }
    handle.opened = false
    handle.raw = CPointer<Unit>()
    handle.symbolRaw = CPointer<Unit>()
    return ret
}

public func PrepareRuntime(handle: RuntimeHandle, initArgs: ArrayList<(String, String)>): Bool {
    let callInit = CallRuntime(handle, CJ_RUNTIME_INIT, initArgs)
    if (callInit != 0) {
        Errorln("macro expansion failed because of runtime initiate failed. ")
        return false
    }
    return true
}

public func FinishRuntime(handle: RuntimeHandle): Unit {
    let method = GetMethodPointer(handle, CJ_RUNTIME_FINI)
    if (method.isNull()) {
        throw IllegalStateException("macro runtime missing FiniCJRuntime")
    }
    let status = unsafe { RuntimeFiniFunc(method)() }
    if (status != 0) {
        throw IllegalStateException("macro runtime FiniCJRuntime failed: " + status.toString())
    }
}

public func CallRuntime(handle: RuntimeHandle, method: String, envs: ArrayList<(String, String)>): Int64 {
    let methodPtr = GetMethodPointer(handle, method)
    if (methodPtr.isNull()) {
        Errorln("could not find runtime method: " + method)
        return 1
    }
    let initFunc = RuntimeInitFunc(methodPtr)
    var result: Int64 = 1
    try (param = LibC.malloc<RuntimeConfigParamC>().asResource()) {
        if (param.value.isNull()) {
            result = 1
        } else {
            unsafe {
                param.value.write(makeRuntimeConfig(envs))
                result = Int64(initFunc(param.value))
            }
        }
    } catch (e: Exception) {
        result = 1
    }
    return result
}

public func FreeNativeBuffer(buffer: CPointer<UInt8>): Unit {
    if (!buffer.isNull()) {
        unsafe { free(CString(buffer)) }
    }
}

public func GetOpenedLibHandles(): ArrayList<RuntimeHandle> {
    return synchronized(openedLibHandlesLock) {
        openedLibHandles.clone()
    }
}

public func SetOpenedLibHandles(handle: RuntimeHandle): Unit {
    synchronized(openedLibHandlesLock) {
        for (entry in openedLibHandles) { if (refEq(entry, handle)) { return } }
        openedLibHandles.add(handle)
    }
}

public func ClearOpenedLibHandles(): Unit {
    synchronized(openedLibHandlesLock) {
        openedLibHandles.clear()
    }
}

public class RuntimeInit {
    private static let instance: RuntimeInit = RuntimeInit(true)
    private var initRuntime: Bool = false
    private var handle: Option<RuntimeHandle> = None
    // A borrowed host intentionally has no retained native handle. Keep the
    // selected SDK identity separately; it is not runtime ownership or readiness.
    private var runtimeDirectory: Option<String> = None
    private var runtimeMethodFunc: CPointer<Unit> = CPointer<Unit>()
    private var runtimeReleaseFunc: CPointer<Unit> = CPointer<Unit>()
    private var runtimeTaskResultFunc: CPointer<Unit> = CPointer<Unit>()
    private let lifecycleMutex = Mutex()
    private let tasksFinished: Condition
    private var outstandingTasks: Int64 = 0
    private var taskFailure: Option<Exception> = None
    private var ownsInitializedRuntime: Bool = false
    private var closing: Bool = false
    private var closed: Bool = false
    private var closeFailure: Option<Exception> = None
    public var taskOnOpenedRuntime: Bool = false
    private var hasLinkMap: Bool = false
    private var hostCleanerSetter = CPointer<Unit>()
    private var targetCleanerSetter = CPointer<Unit>()
    private var hostCleanerRegistrar = CPointer<Unit>()
    private var linkMapId: Int64 = 0

    public init() {
        synchronized(lifecycleMutex) { tasksFinished = lifecycleMutex.condition() }
    }

    private init(_: Bool) {
        synchronized(lifecycleMutex) { tasksFinished = lifecycleMutex.condition() }
    }

    public static func GetInstance(): RuntimeInit {
        return RuntimeInit.instance
    }

    public func HasLinkMap(): Bool {
        return hasLinkMap
    }

    public func HostCleanerSetter(): CPointer<Unit> { return hostCleanerSetter }

    private func PrepareTargetCleanerOwner(): Unit {
        if (!targetCleanerSetter.isNull()) {
            let status = unsafe { CFunc<(CPointer<Unit>) -> Int32>(targetCleanerSetter)(hostCleanerRegistrar) }
            if (status != 0) {
                throw IllegalStateException("isolated target cleaner registrar conflict before runtime entry: " +
                    status.toString())
            }
        }
    }

    public func LinkMapId(): Int64 {
        return linkMapId
    }

    // Process image has no CJ_MCC_PackageInitBegin. Open that image in a new
    // link map so the macro's MRT_LibraryOnLoad and N2C bind there
    // (Cjstart.S .init_array, PackageInit.cpp:241-252). LoadCJLibrary cannot
    // do this: Loader.cpp:18 dlopens into the base namespace.
    @When[os == "Linux"]
    private func BindAdmissionNamespace(runtimeLibPath: String, initArgs: ArrayList<(String, String)>): Option<Bool> {
        let opened = OpenInLinkMap(runtimeLibPath, LM_ID_NEWLM)
        if (!opened.opened) {
            return Some(false)
        }
        handle = Some(opened)
        if (GetMethodPointer(opened, CJ_PACKAGE_INIT_BEGIN).isNull()) {
            let _ = CloseSymbolTable(opened)
            handle = None
            return None<Bool>
        }
        // Both directions must name the libc which owns this physical
        // carrier before entering either runtime's first cleaner producer.
        hostCleanerSetter = GetHostRuntimeMethodPointer("CJ_MRT_SetForeignThreadCleanerRegistrarV1")
        targetCleanerSetter = GetMethodPointer(opened, "CJ_MRT_SetForeignThreadCleanerRegistrarV1")
        hostCleanerRegistrar = GetHostRuntimeMethodPointer("__cxa_thread_atexit_impl")
        if (hostCleanerSetter.isNull() || targetCleanerSetter.isNull() || hostCleanerRegistrar.isNull()) {
            Errorln("isolated macro requires CJ_MRT_SetForeignThreadCleanerRegistrarV1 in both runtimes")
            return Some(false)
        }
        PrepareTargetCleanerOwner()
        if (!PrepareRuntime(opened, initArgs)) {
            return Some(false)
        }
        // LM_ID_NEWLM identifies an independent image owned by this instance.
        // Remember the obligation before any subsequent symbol/layout failure.
        ownsInitializedRuntime = true
        opened.retain = true
        let lmid = match (ReadLinkMapId(opened.raw)) {
            case Some(id) => id
            case None => return Some(false)
        }
        runtimeMethodFunc = GetMethodPointer(opened, CJ_NEW_TASK_FROM_C)
        runtimeReleaseFunc = GetMethodPointer(opened, CJ_RELEASE_HANDLE_FROM_C)
        runtimeTaskResultFunc = GetMethodPointer(opened, CJ_GET_TASK_RET)
        if (runtimeMethodFunc.isNull() || runtimeReleaseFunc.isNull() || runtimeTaskResultFunc.isNull()) {
            var errorInfo = if (runtimeTaskResultFunc.isNull()) { CJ_GET_TASK_RET } else { CJ_RELEASE_HANDLE_FROM_C }
            if (runtimeMethodFunc.isNull()) {
                errorInfo = CJ_NEW_TASK_FROM_C
            }
            Errorln("could not find the create task method: " + errorInfo)
            return Some(false)
        }
        opened.retain = true
        hasLinkMap = true
        linkMapId = lmid
        taskOnOpenedRuntime = true
        initRuntime = true
        return Some(true)
    }

    @When[os == "Linux"]
    private func MaybeBindAdmissionNamespace(hostHasAdmission: Bool, runtimeLibPath: String,
        initArgs: ArrayList<(String, String)>): Option<Bool> {
        if (hostHasAdmission) {
            return None<Bool>
        }
        return BindAdmissionNamespace(runtimeLibPath, initArgs)
    }

    @When[os != "Linux"]
    private func MaybeBindAdmissionNamespace(hostHasAdmission: Bool, runtimeLibPath: String,
        initArgs: ArrayList<(String, String)>): Option<Bool> {
        return None<Bool>
    }

    public func InitRuntime(runtimeLibPath: String, initArgs!: ArrayList<(String, String)> = ArrayList<(String, String)>()): Bool {
        synchronized(lifecycleMutex) {
            if (closing) {
                throw IllegalStateException("macro runtime cannot initialize after close started")
            }
            if (ownsInitializedRuntime && !initRuntime) {
                throw IllegalStateException("macro runtime initialization previously failed after acquiring ownership")
            }
            let ready = InitRuntimeLocked(runtimeLibPath, initArgs)
            if (ready && runtimeDirectory.isNone()) {
                runtimeDirectory = Some(FileUtil.GetDirPath(runtimeLibPath))
            }
            return ready
        }
    }

    private func InitRuntimeLocked(runtimeLibPath: String, initArgs: ArrayList<(String, String)>): Bool {
        if (!initRuntime) {
            // Sample the process image before any second runtime is opened.
            let hostHasAdmission = HostExportsPackageInitAdmission()
            if (hostHasAdmission) {
                // Process host already exports the admission entry. Borrow it directly
                // without loading/unloading a second copy of libcangjie-runtime (on
                // Windows, LoadLibraryA on a different path maps a second DLL instance
                // and executes its DllMain/ctors under LdrpLoaderLock).
                handle = None
                runtimeMethodFunc = GetHostRuntimeMethodPointer(CJ_NEW_TASK_FROM_C)
                runtimeReleaseFunc = GetHostRuntimeMethodPointer(CJ_RELEASE_HANDLE_FROM_C)
                runtimeTaskResultFunc = GetHostRuntimeMethodPointer(CJ_GET_TASK_RET)
                if (runtimeMethodFunc.isNull() || runtimeReleaseFunc.isNull() || runtimeTaskResultFunc.isNull()) {
                    var errorInfo = if (runtimeTaskResultFunc.isNull()) { CJ_GET_TASK_RET } else { CJ_RELEASE_HANDLE_FROM_C }
                    if (runtimeMethodFunc.isNull()) {
                        errorInfo = CJ_NEW_TASK_FROM_C
                    }
                    Errorln("could not find the create task method: " + errorInfo)
                    return false
                }
                taskOnOpenedRuntime = false
                initRuntime = true
                return true
            }
            if (let Some(bound) <- MaybeBindAdmissionNamespace(hostHasAdmission, runtimeLibPath, initArgs)) {
                return bound
            }
            let opened = OpenSymbolTable(runtimeLibPath)
            if (!opened.opened) {
                return false
            }
            handle = Some(opened)
            if (AdmissionOnlyInOpenedImage(hostHasAdmission, opened)) {
                // Process image does not export CJ_MCC_PackageInitBegin; the opened
                // image does. Generated code binds the admission entry there
                // (InvokeUtil.h:80 RTLD_GLOBAL). That image must be the one
                // InitCJRuntime / RunCJTask / LoadCJLibrary use
                // (InvokeUtilCJNative.cpp:171-194). The process host stays for the
                // compiler itself; it is not the admission image.
                if (!PrepareRuntime(opened, initArgs)) {
                    return false
                }
                ownsInitializedRuntime = true
                opened.retain = true
                runtimeMethodFunc = GetMethodPointer(opened, CJ_NEW_TASK_FROM_C)
                runtimeReleaseFunc = GetMethodPointer(opened, CJ_RELEASE_HANDLE_FROM_C)
                runtimeTaskResultFunc = GetMethodPointer(opened, CJ_GET_TASK_RET)
                if (runtimeMethodFunc.isNull() || runtimeReleaseFunc.isNull() || runtimeTaskResultFunc.isNull()) {
                    var errorInfo = if (runtimeTaskResultFunc.isNull()) { CJ_GET_TASK_RET } else { CJ_RELEASE_HANDLE_FROM_C }
                    if (runtimeMethodFunc.isNull()) {
                        errorInfo = CJ_NEW_TASK_FROM_C
                    }
                    Errorln("could not find the create task method: " + errorInfo)
                    return false
                }
                taskOnOpenedRuntime = true
                initRuntime = true
            } else {
                // Same image as the process host, or the host already exports the
                // admission entry. Do not init a second copy
                // (CangjieRuntimeApi.cpp:181-184) and do not leave a different
                // image in the global scope.
                let _ = CloseSymbolTable(opened)
                handle = None
                runtimeMethodFunc = GetHostRuntimeMethodPointer(CJ_NEW_TASK_FROM_C)
                runtimeReleaseFunc = GetHostRuntimeMethodPointer(CJ_RELEASE_HANDLE_FROM_C)
                runtimeTaskResultFunc = GetHostRuntimeMethodPointer(CJ_GET_TASK_RET)
                if (runtimeMethodFunc.isNull() || runtimeReleaseFunc.isNull() || runtimeTaskResultFunc.isNull()) {
                    var errorInfo = if (runtimeTaskResultFunc.isNull()) { CJ_GET_TASK_RET } else { CJ_RELEASE_HANDLE_FROM_C }
                    if (runtimeMethodFunc.isNull()) {
                        errorInfo = CJ_NEW_TASK_FROM_C
                    }
                    Errorln("could not find the create task method: " + errorInfo)
                    return false
                }
                taskOnOpenedRuntime = false
                initRuntime = true
            }
        }
        return true
    }

    // Submission is serialized with close. The caller owns the returned future
    // and must retain its callback arguments until CompleteTask succeeds.
    public func SubmitTask(callback: CPointer<Unit>, argument: CPointer<Unit>, hostCallback!: Bool = true): CPointer<Unit> {
        synchronized(lifecycleMutex) {
            if (closing || !initRuntime) {
                throw IllegalStateException("macro task submitted to an unavailable runtime")
            }
            PrepareTargetCleanerOwner()
            let task = SubmitTaskToRuntime(callback, argument, hostCallback)
            if (task.isNull()) {
                throw IllegalStateException("macro runtime RunCJTask failed")
            }
            outstandingTasks++
            return task
        }
    }

    @When[os == "Linux"]
    private func SubmitTaskToRuntime(callback: CPointer<Unit>, argument: CPointer<Unit>, hostCallback: Bool): CPointer<Unit> {
        if (hasLinkMap && hostCallback) {
            return SubmitNamespaceHostTask(runtimeMethodFunc, callback, argument)
        }
        return unsafe { InvokeNewTaskFromC(runtimeMethodFunc)(callback, argument) }
    }
    @When[os != "Linux"]
    private func SubmitTaskToRuntime(callback: CPointer<Unit>, argument: CPointer<Unit>, hostCallback: Bool): CPointer<Unit> {
        return unsafe { InvokeNewTaskFromC(runtimeMethodFunc)(callback, argument) }
    }

    public func CompleteTask(task: CPointer<Unit>): CPointer<Unit> {
        // No MacroInvoke/table/lifecycle lock is held while R waits for the
        // callback and UserFuncExecutor to finish. A null task result is valid.
        var taskResult = CPointer<Unit>()
        try {
            try (result = LibC.malloc<CPointer<Unit>>().asResource()) {
                if (result.value.isNull()) {
                    throw IllegalStateException("cannot allocate macro task result slot")
                }
                let status = unsafe { RuntimeTaskResultFunc(runtimeTaskResultFunc)(task, result.value) }
                if (status != 0) {
                    throw IllegalStateException("macro runtime GetTaskRet failed: " + status.toString())
                }
                taskResult = unsafe { result.value.read() }
                unsafe { ReleaseHandleFromC(runtimeReleaseFunc)(task) }
            }
        } catch (e: Exception) {
            synchronized(lifecycleMutex) {
                if (taskFailure.isNone()) { taskFailure = Some(e) }
                tasksFinished.notifyAll()
            }
            // The future and callback arguments remain live. Close must not
            // terminate this runtime or mistake a failed wait for completion.
            throw e
        }
        synchronized(lifecycleMutex) {
            outstandingTasks--
            tasksFinished.notifyAll()
        }
        return taskResult
    }

    public func CloseRuntime(): Unit {
        synchronized(lifecycleMutex) {
            // A second closer waits for the first owner's result; it must not
            // enter Fini while the first is waiting for outstanding callbacks.
            while (closing && !closed && closeFailure.isNone()) {
                tasksFinished.wait()
            }
            if (let Some(e) <- closeFailure) { throw e }
            if (closed) { return }
            closing = true
            try {
                while (outstandingTasks != 0 && taskFailure.isNone()) {
                    tasksFinished.wait()
                }
                if (let Some(e) <- taskFailure) { throw e }
                if (ownsInitializedRuntime) {
                    // Only this instance's successfully initialized independent
                    // runtime is finished; never the borrowed process host.
                    PrepareTargetCleanerOwner()
                    FinishRuntime(handle.getOrThrow())
                    ownsInitializedRuntime = false
                }
            } catch (e: Exception) {
                closeFailure = Some(e)
                tasksFinished.notifyAll()
                // Fini may already have set its finished flag before failing.
                // Keep the first failure and live image; never call it again.
                throw e
            }
            closed = true
            tasksFinished.notifyAll()
            initRuntime = false
            runtimeMethodFunc = CPointer<Unit>()
            runtimeReleaseFunc = CPointer<Unit>()
            runtimeTaskResultFunc = CPointer<Unit>()
            taskOnOpenedRuntime = false
            hasLinkMap = false
            linkMapId = 0
            // Keep registered macro images mapped through host shutdown. Fini
            // ends our R's threads; it is not permission to dlclose host metadata.
        }
    }

    public func GetHandle(): Option<RuntimeHandle> {
        return handle
    }

    public func GetRuntimeDirectory(): Option<String> {
        synchronized(lifecycleMutex) {
            if (!initRuntime || closing) { return None<String> }
            return runtimeDirectory
        }
    }

}

public class MacroProcMsger {
    private static let instance: MacroProcMsger = MacroProcMsger(true)
    public let macroSrvRun: AtomicBool = AtomicBool(false)
    public let pipeError: AtomicBool = AtomicBool(false)
    public let mutex: Mutex = Mutex()
    @When[os == "Windows"]
    public var hParentRead: CPointer<Unit> = CPointer<Unit>()
    @When[os == "Windows"]
    public var hParentWrite: CPointer<Unit> = CPointer<Unit>()
    @When[os == "Windows"]
    public var hChildRead: CPointer<Unit> = CPointer<Unit>()
    @When[os == "Windows"]
    public var hChildWrite: CPointer<Unit> = CPointer<Unit>()
    @When[os == "Windows"]
    public var hProcess: CPointer<Unit> = CPointer<Unit>()
    @When[os == "Windows"]
    public var hThread: CPointer<Unit> = CPointer<Unit>()
    @When[os != "Windows"]
    public let pipefdP2C: CPointer<Int32> = LibC.malloc<Int32>(count: 2)
    @When[os != "Windows"]
    public let pipefdC2P: CPointer<Int32> = LibC.malloc<Int32>(count: 2)
    private let msgSliceLen: Int64 = 4096

    @When[os == "Windows"]
    public init() {}

    @When[os != "Windows"]
    public init() {
        unsafe {
            pipefdP2C.write(-1)
            (pipefdP2C + 1).write(-1)
            pipefdC2P.write(-1)
            (pipefdC2P + 1).write(-1)
        }
    }

    @When[os == "Windows"]
    private init(_: Bool) {}

    @When[os != "Windows"]
    private init(_: Bool) {
        unsafe {
            pipefdP2C.write(-1)
            (pipefdP2C + 1).write(-1)
            pipefdC2P.write(-1)
            (pipefdC2P + 1).write(-1)
        }
    }

    public static func GetInstance(): MacroProcMsger {
        return MacroProcMsger.instance
    }

    @When[os == "Windows"]
    public func SetSrvPipeHandle(hRead: CPointer<Unit>, hWrite: CPointer<Unit>): Unit {
        hChildRead = hRead
        hChildWrite = hWrite
    }

    @When[os != "Windows"]
    public func SetSrvPipeHandle(hRead: Int32, hWrite: Int32): Unit {
        unsafe {
            // A tool launched by a macro must not keep the server pipes alive.
            @When[os == "Linux" || os == "macOS" || os == "iOS"]
            let _ = fcntl(hRead, 2, 1i32)
            @When[os == "Linux" || os == "macOS" || os == "iOS"]
            let _ = fcntl(hWrite, 2, 1i32)
            pipefdP2C.write(hRead)
            (pipefdC2P + 1).write(hWrite)
        }
    }

    let sessionMutex = Mutex()
    @When[os == "Windows" || os == "JS"]
    internal func AbortWorker(reason: String): Bool {
        workerError = reason
        pipeError.store(true)
        return false
    }

    @When[os == "Windows" || os == "JS"]
    func RecordWorkerLibrary(_: String): String { "" }

    @When[os == "Linux" || os == "macOS" || os == "iOS"]
    func RecordWorkerLibrary(path: String): String {
        if (path.isEmpty() || pipeError.load()) { return "" }
        let stamp = macroLibraryVersion(path)
        if (let Some(previous) <- worker.libraries.get(path)) {
            if (previous != stamp) {
                let _ = AbortWorker("macro library changed during evaluation: " + path)
                return ""
            }
        }
        worker.libraries[path] = stamp
        return stamp
    }

    var workerError = ""
    @When[os == "Linux" || os == "macOS" || os == "iOS"]
    let worker = PosixMacroWorker()

    @When[os == "Linux" || os == "macOS" || os == "iOS"]
    internal func AbortWorker(reason: String): Bool {
        if (workerError.isEmpty()) { workerError = reason }
        pipeError.store(true)
        macroSrvRun.store(false)
        CloseClientResource()
        worker.Stop()
        return false
    }

    @When[os == "Linux" || os == "macOS" || os == "iOS"]
    internal func Launch(path: String, compiler: String, parallel: Bool): Bool {
        CloseClientResource()
        worker.Stop()
        workerError = ""
        try {
            worker.pid = launchWorker(this, path, compiler, parallel)
            worker.compiler = compiler
            worker.parallel = parallel
            worker.timeoutMs = macroTimeoutMs()
            pipeError.store(false)
            macroSrvRun.store(true)
            return true
        } catch (e: Exception) {
            return AbortWorker(e.message)
        } finally {
            closeChannel(pipefdP2C)
            closeChannel(unsafe { pipefdC2P + 1 })
        }
    }

    @When[os == "Linux" || os == "macOS" || os == "iOS"]
    public func CloseMacroSrv(): Unit {
        synchronized(sessionMutex) {
            if (macroSrvRun.load() && !pipeError.load() && !worker.Exited()) {
                worker.timeoutMs = min(worker.timeoutMs, 200)
                let _ = SendMsgToSrv(workerExitFrame(true))
            }
            closeChannel(unsafe { pipefdP2C + 1 })
            let start = MonoTime.now()
            while (!worker.Exited() && (MonoTime.now() - start).toMilliseconds() < 200) {
                sleep(Duration.millisecond * 2)
            }
            CloseClientResource()
            worker.Stop()
            macroSrvRun.store(false)
        }
    }

    @When[os == "Linux" || os == "macOS" || os == "iOS"]
    internal func TransferWorkerBytes(fd: Int32, buf: CPointer<UInt8>, size: UIntNative, reading: Bool): Bool {
        if (fd < 0) { return AbortWorker("macro worker is unavailable") }
        var offset: Int64 = 0
        try (slot = LibC.malloc<MacroPollFd>().asResource()) {
            if (slot.value.isNull()) { return AbortWorker("cannot allocate macro worker poll descriptor") }
            unsafe { slot.value.write(MacroPollFd(fd, reading)) }
            while (offset < Int64(size)) {
                let left = worker.timeoutMs - (MonoTime.now() - worker.start).toMilliseconds()
                if (left <= 0) { return AbortWorker("macro worker timed out after " + worker.timeoutMs.toString() + " ms") }
                let rc = unsafe { poll(slot.value, 1, Int32(min(left, 100))) }
                if (rc == 0) {
                    if (worker.Exited()) { return AbortWorker("macro worker exited unexpectedly") }
                    continue
                }
                if (rc < 0) {
                    if (GetPosixPipeErrno() == 4) { continue }
                    return AbortWorker("macro worker pipe poll failed")
                }
                let ptr = unsafe { buf + offset }
                let remaining = size - UIntNative(offset)
                let n = if (reading) { unsafe { read(fd, ptr, remaining) } } else { unsafe { write(fd, ptr, remaining) } }
                if (n < 0) {
                    let err = GetPosixPipeErrno()
                    if (err == 4 || err == PIPE_EAGAIN) { continue }
                    if (err == 32) { return AbortWorker("broken pipe to macro worker") }
                    return AbortWorker("macro worker pipe failed with errno " + err.toString())
                }
                if (n == 0) { return AbortWorker("unexpected EOF from macro worker") }
                offset += Int64(n)
            }
        }
        return true
    }

    @When[os == "Windows" || os == "JS"]
    public func CloseMacroSrv(): Unit {
        if (macroSrvRun.load()) {
            let msg = ArrayList<UInt8>()
            MacroEvalMsgSerializer().SerializeExitMsg(msg)
            if (SendMsgToSrv(msg)) {
                let start = MonoTime.now()
                var elapsedSeconds: Int64 = 0
                let waitTime: Int64 = 5
                while (macroSrvRun.load() && elapsedSeconds < waitTime) {
                    elapsedSeconds = (MonoTime.now() - start).toSeconds()
                }
                if (elapsedSeconds >= waitTime) {
                    Errorln("wait macro srv exit time out 5")
                }
            } else {
                Errorln("error Send Exit Task")
            }
        }
        CloseClientResource()
    }

    public func SendMsgToSrv(msg: ArrayList<UInt8>): Bool {
        if (msg.isEmpty()) {
            return false
        }
        if (pipeError.load()) {
            return false
        }
        @When[os == "Linux" || os == "macOS" || os == "iOS"]
        let _ = worker.StartRequest()
        let sumSize = UIntNative(msg.size)
        let rest = msg.size % msgSliceLen
        let msgNum = if (rest == 0) { msg.size / msgSliceLen } else { msg.size / msgSliceLen + 1 }
        let lastSize = if (rest == 0) { msgSliceLen } else { rest }
        try (sizePtr = LibC.malloc<UIntNative>().asResource()) {
            if (sizePtr.value.isNull()) { return AbortWorker("cannot allocate macro worker request header") }
            unsafe { sizePtr.value.write(sumSize) }
            if (!WriteToSrvPipe(CPointer<UInt8>(sizePtr.value), UIntNative(sizeOf<UIntNative>()))) {
                pipeError.store(true)
                return false
            }
        }
        try (msgPtr = LibC.malloc<UInt8>(count: msg.size).asResource()) {
            if (msgPtr.value.isNull()) { return AbortWorker("cannot allocate macro worker request") }
            var idx: Int64 = 0
            unsafe {
                while (idx < msg.size) {
                    (msgPtr.value + idx).write(msg[idx])
                    idx++
                }
            }
            var slice: Int64 = 0
            while (slice < msgNum) {
                let curNum = if (slice == msgNum - 1) { lastSize } else { msgSliceLen }
                let slicePtr = unsafe { msgPtr.value + slice * msgSliceLen }
                if (!WriteToSrvPipe(slicePtr, UIntNative(curNum))) {
                    pipeError.store(true)
                    return false
                }
                slice++
            }
        }
        return true
    }

    public func ReadMsgFromSrv(msg: ArrayList<UInt8>): Bool {
        msg.clear()
        if (pipeError.load()) {
            return false
        }
        var msgSize: UIntNative = 0
        try (sizePtr = LibC.malloc<UIntNative>().asResource()) {
            if (sizePtr.value.isNull()) { return AbortWorker("cannot allocate macro worker response header") }
            if (!ReadFromSrvPipe(CPointer<UInt8>(sizePtr.value), UIntNative(sizeOf<UIntNative>()))) {
                pipeError.store(true)
                return false
            }
            msgSize = unsafe { sizePtr.value.read() }
        }
        if (msgSize == 0 || msgSize > 256 * 1024 * 1024) {
            return AbortWorker("invalid macro worker frame length")
        }
        let size = Int64(msgSize)
        let rest = size % msgSliceLen
        let msgNum = if (rest == 0) { size / msgSliceLen } else { size / msgSliceLen + 1 }
        let lastSize = if (rest == 0) { msgSliceLen } else { rest }
        try (msgPtr = LibC.malloc<UInt8>(count: size).asResource()) {
            if (msgPtr.value.isNull()) { return AbortWorker("cannot allocate macro worker response") }
            var slice: Int64 = 0
            while (slice < msgNum) {
                let curNum = if (slice == msgNum - 1) { lastSize } else { msgSliceLen }
                let slicePtr = unsafe { msgPtr.value + slice * msgSliceLen }
                if (!ReadFromSrvPipe(slicePtr, UIntNative(curNum))) {
                    pipeError.store(true)
                    return false
                }
                slice++
            }
            var idx: Int64 = 0
            unsafe {
                while (idx < size) {
                    msg.add((msgPtr.value + idx).read())
                    idx++
                }
            }
        }
        return true
    }

    @When[os == "Windows"]
    public func ReadAllMsgFromSrv(msgVec: ArrayList<ArrayList<UInt8>>): Bool {
        msgVec.clear()
        let msg = ArrayList<UInt8>()
        var errFlag = true
        while (ReadMsgFromSrv(msg)) {
            let value = ArrayList<UInt8>()
            for (byte in msg) {
                value.add(byte)
            }
            msgVec.add(value)
            try (totalBytesAvail = LibC.malloc<UInt32>().asResource()) {
                if (unsafe { PeekNamedPipe(hParentRead, CPointer<UInt8>(), 0u32, CPointer<UInt32>(),
                    totalBytesAvail.value, CPointer<UInt32>()) } == 0) {
                    let err = unsafe { GetLastError() }
                    Errorln("PeekNamedPipe failed with error " + err.toString())
                    return false
                }
                if (unsafe { totalBytesAvail.value.read() } == 0u32) {
                    return true
                }
            }
        }
        return !errFlag
    }

    @When[os != "Windows"]
    public func ReadAllMsgFromSrv(msgVec: ArrayList<ArrayList<UInt8>>): Bool {
        msgVec.clear()
        let msg = ArrayList<UInt8>()
        // One complete frame per result. The batch owner knows how many are
        // outstanding. Readability alone can also mean EOF or a partial frame.
        if (!ReadMsgFromSrv(msg)) { return false }
        msgVec.add(msg)
        return true
    }

    @When[os == "Windows"]
    public func CloseClientResource(): Unit {
        if (!hParentRead.isNull()) {
            if (unsafe { CloseHandle(hParentRead) } != 0) {
                hParentRead = CPointer<Unit>()
            } else {
                Errorln("CloseHandle hParentRead error")
            }
        }
        if (!hParentWrite.isNull()) {
            if (unsafe { CloseHandle(hParentWrite) } != 0) {
                hParentWrite = CPointer<Unit>()
            } else {
                Errorln("CloseHandle hParentWrite error")
            }
        }
        if (!hProcess.isNull()) {
            if (unsafe { CloseHandle(hProcess) } != 0) {
                hProcess = CPointer<Unit>()
            } else {
                Errorln("CloseHandle hProcess error")
            }
        }
        if (!hThread.isNull()) {
            if (unsafe { CloseHandle(hThread) } != 0) {
                hThread = CPointer<Unit>()
            } else {
                Errorln("CloseHandle hThread error")
            }
        }
    }

    @When[os != "Windows"]
    public func CloseClientResource(): Unit {
        unsafe {
            if ((pipefdP2C + 1).read() != -1) {
                let _ = close((pipefdP2C + 1).read())
                (pipefdP2C + 1).write(-1)
            }
            if (pipefdC2P.read() != -1) {
                let _ = close(pipefdC2P.read())
                pipefdC2P.write(-1)
            }
        }
    }

    public func SendMsgToClient(msg: ArrayList<UInt8>): Bool {
        if (msg.isEmpty()) {
            return false
        }
        let sumSize = UIntNative(msg.size)
        let rest = msg.size % msgSliceLen
        let msgNum = if (rest == 0) { msg.size / msgSliceLen } else { msg.size / msgSliceLen + 1 }
        let lastSize = if (rest == 0) { msgSliceLen } else { rest }
        try (sizePtr = LibC.malloc<UIntNative>().asResource()) {
            unsafe { sizePtr.value.write(sumSize) }
            if (!WriteToClientPipe(CPointer<UInt8>(sizePtr.value), UIntNative(sizeOf<UIntNative>()))) {
                return false
            }
        }
        try (msgPtr = LibC.malloc<UInt8>(count: msg.size).asResource()) {
            var idx: Int64 = 0
            unsafe {
                while (idx < msg.size) {
                    (msgPtr.value + idx).write(msg[idx])
                    idx++
                }
            }
            var slice: Int64 = 0
            while (slice < msgNum) {
                let curNum = if (slice == msgNum - 1) { lastSize } else { msgSliceLen }
                let slicePtr = unsafe { msgPtr.value + slice * msgSliceLen }
                if (!WriteToClientPipe(slicePtr, UIntNative(curNum))) {
                    return false
                }
                slice++
            }
        }
        return true
    }

    public func ReadMsgFromClient(msg: ArrayList<UInt8>): Bool {
        msg.clear()
        var msgSize: UIntNative = 0
        try (sizePtr = LibC.malloc<UIntNative>().asResource()) {
            if (!ReadFromClientPipe(CPointer<UInt8>(sizePtr.value), UIntNative(sizeOf<UIntNative>()))) {
                return false
            }
            msgSize = unsafe { sizePtr.value.read() }
        }
        if (msgSize == 0) {
            Errorln("Msg size error, size: 0")
            return false
        }
        let size = Int64(msgSize)
        let rest = size % msgSliceLen
        let msgNum = if (rest == 0) { size / msgSliceLen } else { size / msgSliceLen + 1 }
        let lastSize = if (rest == 0) { msgSliceLen } else { rest }
        try (msgPtr = LibC.malloc<UInt8>(count: size).asResource()) {
            var slice: Int64 = 0
            while (slice < msgNum) {
                let curNum = if (slice == msgNum - 1) { lastSize } else { msgSliceLen }
                let slicePtr = unsafe { msgPtr.value + slice * msgSliceLen }
                if (!ReadFromClientPipe(slicePtr, UIntNative(curNum))) {
                    return false
                }
                slice++
            }
            var idx: Int64 = 0
            unsafe {
                while (idx < size) {
                    msg.add((msgPtr.value + idx).read())
                    idx++
                }
            }
        }
        return true
    }

    internal static func TransferAllWindowsPipe(
        buf: CPointer<UInt8>,
        size: UIntNative,
        transfer: (CPointer<UInt8>, UInt32, CPointer<UInt32>) -> Int32
    ): Bool {
        if (size == 0) {
            return true
        }
        try (transferred = LibC.malloc<UInt32>().asResource()) {
            if (transferred.value.isNull()) {
                return false
            }
            var curBuf = buf
            var remaining = size
            while (remaining > 0) {
                let chunk: UInt32 = if (remaining > UIntNative(0x7fffffffu32)) {
                    0x7fffffffu32
                } else {
                    UInt32(remaining)
                }
                unsafe { transferred.value.write(0u32) }
                if (transfer(curBuf, chunk, transferred.value) == 0) {
                    return false
                }
                let n = UIntNative(unsafe { transferred.value.read() })
                if (n == 0 || n > UIntNative(chunk)) {
                    return false
                }
                remaining -= n
                curBuf = unsafe { curBuf + Int64(n) }
            }
        }
        return true
    }

    internal static func FormatWindowsPipeIOError(op: String, apiFailed: Bool, errCode: UInt32): String {
        if (apiFailed) {
            return op + " failed with error " + errCode.toString()
        }
        return op + " failed: short or invalid pipe transfer"
    }

    internal static func FormatPosixPipeIOError(op: String, err: Int32, isEof: Bool): String {
        if (isEof) {
            return op + ": unexpected EOF"
        }
        if (err != 0i32) {
            return op + " failed with errno " + err.toString()
        }
        return op + " failed: short or invalid pipe transfer"
    }

    internal static func TransferAllPosixPipe(
        buf: CPointer<UInt8>,
        size: UIntNative,
        isRead: Bool,
        transfer: (CPointer<UInt8>, UIntNative) -> IntNative,
        getErrno: () -> Int32
    ): (Bool, Int32, Bool) {
        if (size == 0) {
            return (true, 0i32, false)
        }
        var curBuf = buf
        var remaining = size
        while (remaining > 0) {
            let res = transfer(curBuf, remaining)
            if (res < 0) {
                let err = getErrno()
                return (false, err, false)
            }
            if (res == 0) {
                return (false, 0i32, isRead)
            }
            let n = UIntNative(res)
            if (n > remaining) {
                return (false, 0i32, false)
            }
            remaining -= n
            curBuf = unsafe { curBuf + Int64(res) }
        }
        return (true, 0i32, false)
    }

    @When[os == "Windows"]
    private static func WriteAllWindowsPipe(handle: CPointer<Unit>, buf: CPointer<UInt8>, size: UIntNative, op: String): Bool {
        let savedErr = [0u32]
        let apiFailed = [false]
        let ok = TransferAllWindowsPipe(buf, size, { curBuf, chunk, written =>
            let res = unsafe { WriteFile(handle, curBuf, chunk, written, CPointer<Unit>()) }
            if (res == 0) {
                savedErr[0] = unsafe { GetLastError() }
                apiFailed[0] = true
            }
            return res
        })
        if (!ok) {
            Errorln(FormatWindowsPipeIOError(op, apiFailed[0], savedErr[0]))
        }
        return ok
    }

    @When[os == "Windows"]
    private static func ReadAllWindowsPipe(handle: CPointer<Unit>, buf: CPointer<UInt8>, size: UIntNative, op: String): Bool {
        let savedErr = [0u32]
        let apiFailed = [false]
        let ok = TransferAllWindowsPipe(buf, size, { curBuf, chunk, readBytes =>
            let res = unsafe { ReadFile(handle, curBuf, chunk, readBytes, CPointer<Unit>()) }
            if (res == 0) {
                savedErr[0] = unsafe { GetLastError() }
                apiFailed[0] = true
            }
            return res
        })
        if (!ok) {
            Errorln(FormatWindowsPipeIOError(op, apiFailed[0], savedErr[0]))
        }
        return ok
    }

    @When[os == "Windows"]
    private func WriteToSrvPipe(buf: CPointer<UInt8>, size: UIntNative): Bool {
        return WriteAllWindowsPipe(hParentWrite, buf, size, "WriteToSrvPipe")
    }

    @When[os == "JS"]
    private func WriteToSrvPipe(_: CPointer<UInt8>, _: UIntNative): Bool { false }

    @When[os == "Linux" || os == "macOS" || os == "iOS"]
    private func WriteToSrvPipe(buf: CPointer<UInt8>, size: UIntNative): Bool {
        return this.TransferWorkerBytes(unsafe { (pipefdP2C + 1).read() }, buf, size, false)
    }

    @When[os == "Windows"]
    private func ReadFromSrvPipe(buf: CPointer<UInt8>, size: UIntNative): Bool {
        return ReadAllWindowsPipe(hParentRead, buf, size, "ReadFromSrvPipe")
    }

    @When[os == "JS"]
    private func ReadFromSrvPipe(_: CPointer<UInt8>, _: UIntNative): Bool { false }

    @When[os == "Linux" || os == "macOS" || os == "iOS"]
    private func ReadFromSrvPipe(buf: CPointer<UInt8>, size: UIntNative): Bool {
        return this.TransferWorkerBytes(unsafe { pipefdC2P.read() }, buf, size, true)
    }

    @When[os == "Windows"]
    private func WriteToClientPipe(buf: CPointer<UInt8>, size: UIntNative): Bool {
        return WriteAllWindowsPipe(hChildWrite, buf, size, "WriteToClientPipe")
    }

    @When[os != "Windows"]
    private func WriteToClientPipe(buf: CPointer<UInt8>, size: UIntNative): Bool {
        let fd = unsafe { (pipefdC2P + 1).read() }
        let (ok, err, isEof) = TransferAllPosixPipe(buf, size, false, { curBuf, rem =>
            unsafe { write(fd, curBuf, rem) }
        }, { => GetPosixPipeErrno() })
        if (!ok) {
            Errorln(FormatPosixPipeIOError("WriteToClientPipe", err, isEof))
        }
        return ok
    }

    @When[os == "Windows"]
    private func ReadFromClientPipe(buf: CPointer<UInt8>, size: UIntNative): Bool {
        return ReadAllWindowsPipe(hChildRead, buf, size, "ReadFromClientPipe")
    }

    @When[os != "Windows"]
    private func ReadFromClientPipe(buf: CPointer<UInt8>, size: UIntNative): Bool {
        let fd = unsafe { pipefdP2C.read() }
        let (ok, err, isEof) = TransferAllPosixPipe(buf, size, true, { curBuf, rem =>
            unsafe { read(fd, curBuf, rem) }
        }, { => GetPosixPipeErrno() })
        if (!ok) {
            Errorln(FormatPosixPipeIOError("ReadFromClientPipe", err, isEof))
        }
        return ok
    }

}
