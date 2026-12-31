package cjcj::frontend_tool

import cjcj::frontend.{CodeGenBackend, CompilerInstance, CompilerInvocation, DiagnosticEngine, GlobalOptions,
    WithCodeGenBackend}
import cjcj::incremental_compilation.{CachedMangleMap, CompilationCache}
import cjcj::option.{ArchType, OptimizationLevel, OSType, ShouldOptimizeFrontendLoops, TempFileManager}
import std.fs.{Directory, File, removeIfExists}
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
    func incrementalFallbackDisablesBackendReuseToo(): Unit {
        let opts = GlobalOptions()
        opts.enIncrementalCompilation = true
        opts.target.arch = ArchType.WASM32
        opts.target.os = OSType.JS
        ConfigureIncrementalCompilation(opts)
        @Expect(!opts.enIncrementalCompilation)
        opts.target.arch = ArchType.X86_64
        opts.target.os = OSType.LINUX
        opts.freestanding = true
        opts.enIncrementalCompilation = true
        ConfigureIncrementalCompilation(opts)
        @Expect(!opts.enIncrementalCompilation)
        opts.freestanding = false
        opts.enIncrementalCompilation = true
        ConfigureIncrementalCompilation(opts)
        @Expect(NeedCreateIncrementalCompilerInstance(opts))
    }

    @TestCase
    func noChangeRequiresEveryCachedObjectToBeReadableAndNonempty(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let opts = GlobalOptions()
            opts.compilationCachedDir = root
            let cache = CompilationCache()
            cache.bitcodeFilesName.add("first")
            cache.bitcodeFilesName.add("second")
            File.writeTo(opts.GetHashedObjFileName("first") + ".o", [1u8])
            let second = opts.GetHashedObjFileName("second") + ".o"
            @Expect(!CheckCachedObjFile(opts, cache))
            File.writeTo(second, Array<UInt8>())
            @Expect(!CheckCachedObjFile(opts, cache))
            File.writeTo(second, [0u8])
            @Expect(CheckCachedObjFile(opts, cache))
            let _ = removeIfExists(second)
            Directory.create(second)
            @Expect(!CheckCachedObjFile(opts, cache))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func noChangeRequiresAnIdenticalPublishedInterface(): Unit {
        let root = Directory.createTemp(".").toString()
        try {
            let opts = GlobalOptions()
            opts.output = root + "/libaudit.a"
            opts.SetCompilationCachedPath()
            opts.saveTemps = true
            opts.tempFolderPath = root
            @Assert(TempFileManager.Instance().Init(opts, false))
            let cached = opts.GenerateCachedPathName("audit", ".cjo")
            let published = root + "/audit.cjo"
            File.writeTo(cached, "new".toArray())
            @Expect(!PublishedCjoMatchesCache(opts, "audit"))
            File.writeTo(published, "old".toArray())
            @Expect(!PublishedCjoMatchesCache(opts, "audit"))
            File.writeTo(published, "new".toArray())
            @Expect(PublishedCjoMatchesCache(opts, "audit"))
            File.writeTo(cached, "n".toArray())
            @Expect(!PublishedCjoMatchesCache(opts, "audit"))
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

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
