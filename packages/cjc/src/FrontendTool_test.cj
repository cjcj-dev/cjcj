package cjc

import cjcj::frontend.{CodeGenBackend, CompilerInstance, WithCodeGenBackend}
import cjcj::frontend_tool.ExecuteFrontendWithResult
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.TempFileManager
import std.collection.HashMap
import std.env.getVariable
import std.fs.{Directory, File, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

private class NoInitCodeGenBackend <: CodeGenBackend {
    private let inner = LLVMCodeGenBackend()
    var initCalls: Int64 = 0

    public func EmitPackageBitcode(instance: CompilerInstance, enableIncrement: Bool,
        cachedMangleMap: CachedMangleMap, multiPackage: Bool): Bool {
        return inner.EmitPackageBitcode(instance, enableIncrement, cachedMangleMap, multiPackage)
    }

    public func InitInProcessLLVMBackend(_: Array<String>): (Bool, String) {
        initCalls++
        return (false, "standalone frontend must not initialize in-process LLVM backend")
    }

    public func ReadBitcodeModuleInfo(bcPath: String): (Bool, String, Option<String>) {
        return inner.ReadBitcodeModuleInfo(bcPath)
    }
}

@Test
class FrontendToolTest {
    @TestCase
    func standaloneO2DoesNotInitializeInProcessLLVMBackend(): Unit {
        let backend = NoInitCodeGenBackend()
        WithCodeGenBackend<Unit>(Some(backend), { => CheckStandaloneFrontend(backend) })
    }

    private func CheckStandaloneFrontend(backend: NoInitCodeGenBackend): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let sdk = getVariable("CANGJIE_HOME").getOrThrow()
            let exe = sdk + "/bin/cjc-frontend"
            let input = root + "/main.cj"
            File.writeTo(input, "main(): Int64 { 0 }\n".toArray())
            let args = [exe, "-O2", input, "-o", root + "/main.bc"]
            let env = HashMap<String, String>()
            env["CANGJIE_HOME"] = sdk
            @Assert(ExecuteFrontendWithResult(exe, args, env).exitCode, 0)
            @Expect(backend.initCalls, 0)
        } finally {
            TempFileManager.Instance().DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
