package cjcj::frontend

import cjcj::incremental_compilation.CachedMangleMap
import std.sync.Mutex

public interface CodeGenBackend {
    func EmitPackageBitcode(instance: CompilerInstance, enableIncrement: Bool,
        cachedMangleMap: CachedMangleMap, multiPackage: Bool): Bool
    func InitInProcessLLVMBackend(argv: Array<String>): (Bool, String)
    // The open status and optional source name distinguish I/O from parse errors.
    func ReadBitcodeModuleInfo(bcPath: String): (Bool, String, Option<String>)
}

private let backendLock = Mutex()
private var registeredBackend: Option<CodeGenBackend> = None

public func RegisterCodeGenBackend(backend: CodeGenBackend): Unit {
    synchronized(backendLock) { registeredBackend = Some(backend) }
}

public func GetCodeGenBackend(): CodeGenBackend {
    return synchronized(backendLock) {
        registeredBackend ?? throw IllegalStateException("no CodeGenBackend registered")
    }
}
