package cjcj::frontend

import cjcj::incremental_compilation.CachedMangleMap
import std.sync.Mutex

public interface CodeGenBackend {
    func EmitPackageBitcode(instance: CompilerInstance, enableIncrement: Bool,
        cachedMangleMap: CachedMangleMap, multiPackage: Bool): Bool
    func InitInProcessLLVMBackend(argv: Array<String>): (Bool, String)
    // Query registered LLVM targets for a triple without hardcoding architecture lists.
    func HasTargetForTriple(triple: String): Bool {
        return !triple.startsWith("wasm")
    }
    func HasClosedInterfaceTables(path: String): Bool { return false }
    // The open status and optional source name distinguish I/O from parse errors.
    func ReadBitcodeModuleInfo(bcPath: String): (Bool, String, Option<String>)
    func ReadBitcodeExportableSymbols(bcPath: String): (Bool, String, Option<String>, Array<String>) {
        let (opened, message, sourceName) = ReadBitcodeModuleInfo(bcPath)
        return (opened, message, sourceName, [])
    }
}

// Serialize writers for the full override, but allow compiler workers to read
// the active backend while the invoking thread waits for them.
private let overrideLock = Mutex()
private let backendLock = Mutex()
private var registeredBackend: Option<CodeGenBackend> = None

public func RegisterCodeGenBackend(backend: CodeGenBackend): Unit {
    synchronized(overrideLock) {
        synchronized(backendLock) { registeredBackend = Some(backend) }
    }
}

public func WithCodeGenBackend<T>(backend: Option<CodeGenBackend>, body: () -> T): T {
    return synchronized(overrideLock) {
        let previous = synchronized(backendLock) {
            let saved = registeredBackend
            registeredBackend = backend
            saved
        }
        try {
            body()
        } finally {
            synchronized(backendLock) { registeredBackend = previous }
        }
    }
}

public func TryGetCodeGenBackend(): Option<CodeGenBackend> {
    return synchronized(backendLock) { registeredBackend }
}

public func GetCodeGenBackend(): CodeGenBackend {
    return synchronized(backendLock) {
        registeredBackend ?? throw IllegalStateException("no CodeGenBackend registered")
    }
}
