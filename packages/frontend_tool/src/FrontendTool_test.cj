package cjcj::frontend_tool

import cjcj::codegen.ShouldOptimizeFrontendLoops
import cjcj::frontend.{GlobalOptions, InitInProcessLLVMBackend}
import cjcj::option.{ArchType, OptimizationLevel, TempFileManager}
import std.collection.HashMap
import std.env.getVariable
import std.fs.{Directory, File, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class FrontendToolTest {
    @TestCase
    func frontendLoopOptions(): Unit {
        let opts = GlobalOptions()
        opts.target.arch = ArchType.X86_64
        for (level in [OptimizationLevel.O0, OptimizationLevel.O1]) {
            opts.optimizationLevel = level
            @Expect(!ShouldOptimizeFrontendLoops(opts))
        }
        for (level in [OptimizationLevel.O2, OptimizationLevel.O3]) {
            opts.optimizationLevel = level
            @Expect(ShouldOptimizeFrontendLoops(opts))
            opts.disableBackendOpt = true
            @Expect(!ShouldOptimizeFrontendLoops(opts))
            opts.disableBackendOpt = false
        }
        for (arch in [ArchType.WASM32, ArchType.ARM32]) {
            opts.target.arch = arch
            @Expect(!ShouldOptimizeFrontendLoops(opts))
        }
    }

    @TestCase
    func standaloneO2InitializesCangjiePipeline(): Unit {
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
            let (accepted, _) = InitInProcessLLVMBackend(["cjc-frontend"])
            @Assert(!accepted)
            let (ok, _) = InitInProcessLLVMBackend(["cjc-frontend", "--cangjie-pipeline"])
            @Expect(ok)
        } finally {
            TempFileManager.Instance().DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
