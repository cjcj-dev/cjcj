package cjc

import cjcj::frontend.{GetCodeGenBackend, WithCodeGenBackend}
import cjcj::frontend_tool.ExecuteFrontendWithResult
import cjcj::option.TempFileManager
import std.collection.HashMap
import std.env.getVariable
import std.fs.{Directory, File, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class FrontendToolTest {
    @TestCase
    func standaloneO2InitializesCangjiePipeline(): Unit {
        WithCodeGenBackend<Unit>(Some(LLVMCodeGenBackend()), { => CheckStandalonePipeline() })
    }

    private func CheckStandalonePipeline(): Unit {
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

            // LLVM freezes argv on first use. Probe the wrong argv first so the
            // test cannot initialize the expected pipeline on the tool's behalf.
            let (accepted, _) = GetCodeGenBackend().InitInProcessLLVMBackend(["cjc-frontend"])
            @Assert(!accepted)
            let (ok, _) = GetCodeGenBackend().InitInProcessLLVMBackend(["cjc-frontend", "--cangjie-pipeline"])
            @Expect(ok)
        } finally {
            TempFileManager.Instance().DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
