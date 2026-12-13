package cjcj::frontend_tool

import cjcj::frontend.{CodeGenBackend, CompilerInstance, CompilerInvocation, DiagnosticEngine, GlobalOptions,
    WithCodeGenBackend}
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{ArchType, OptimizationLevel, ShouldOptimizeFrontendLoops}
import std.unittest.*
import std.unittest.testmacro.*

private class RecordingBackend <: CodeGenBackend {
    var emission: Option<(CompilerInstance, Bool, CachedMangleMap, Bool)> = None

    public func EmitPackageBitcode(instance: CompilerInstance, enableIncrement: Bool,
        cachedMangleMap: CachedMangleMap, multiPackage: Bool): Bool {
        emission = Some((instance, enableIncrement, cachedMangleMap, multiPackage))
        return false
    }

    public func InitInProcessLLVMBackend(_: Array<String>): (Bool, String) {
        throw IllegalStateException("unexpected initialization")
    }

    public func ReadBitcodeModuleInfo(_: String): (Bool, String, Option<String>) {
        throw IllegalStateException("unexpected bitcode input")
    }
}

@Test
class FrontendToolTest {
    @TestCase
    func codegenForwardsIncrementalStateAndBackendFailure(): Unit {
        let invocation = CompilerInvocation()
        let cache = CachedMangleMap()
        try (diag = DiagnosticEngine(), instance = DefaultCompilerInstance(invocation, diag)) {
            let backend = RecordingBackend()
            WithCodeGenBackend<Unit>(Some(backend), { =>
                let message = try {
                    WithCodeGenBackend<Bool>(None, { =>
                        invocation.globalOptions.disableCodeGen = true
                        @Expect(instance.CodegenOnePackage(false))
                        invocation.globalOptions.disableCodeGen = false
                        instance.CodegenOnePackage(false)
                    })
                    ""
                } catch (e: IllegalStateException) {
                    e.message
                }
                @Expect(message, "no CodeGenBackend registered")
                // The throwing inner scope must restore the recording backend.
                @Expect(!instance.CodegenOnePackage(true, cachedMangleMap: cache, multiPackage: true))
            })
            let (core, incremental, forwarded, multiPackage) = backend.emission.getOrThrow()
            @Expect(refEq(core, instance.core))
            @Expect(incremental)
            @Expect(refEq(forwarded, cache))
            @Expect(multiPackage)
        }
    }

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
}
