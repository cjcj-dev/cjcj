package cjcj::frontend_tool

import cjcj::chir.{ChirArenaPackage, ChirTypeArena}
import cjcj::frontend.{CodeGenBackend, CompileStage, CompilerInstance, CompilerInvocation, DiagnosticEngine,
    WithCodeGenBackend}
import cjcj::incremental_compilation.CachedMangleMap
import std.collection.ArrayList
import cjcj::option.{OutputMode, TempFileManager}
import std.env.getVariable
import std.fs.Directory as FSDirectory
import std.fs.File as FSFile
import std.fs.removeIfExists
import std.unittest.*
import std.unittest.testmacro.*

private class RssCodegenTestInstance <: DefaultCompilerInstance {
    init(invocation: CompilerInvocation) {
        super(invocation, DiagnosticEngine())
    }

    func RunCodegen(): Bool {
        return CodegenAllPackages(false)
    }
}

private class RssBackend <: CodeGenBackend {
    let names = ArrayList<String>()
    let failAt: String

    init(failAt: String) { this.failAt = failAt }

    public func EmitPackageBitcode(instance: CompilerInstance, _: Bool, _: CachedMangleMap, multiPackage: Bool): Bool {
        @Expect(multiPackage)
        let data = instance.chirData.getOrThrow()
        let pkg = data.GetCurrentArenaPackage().getOrThrow()
        @Expect(refEq(pkg, data.GetAllArenaPackages()[0]))
        names.add(pkg.name)
        if (pkg.name == failAt) { return false }
        instance.ReleaseGeneratedCHIR(pkg.name)
        return true
    }

    public func InitInProcessLLVMBackend(_: Array<String>): (Bool, String) {
        throw IllegalStateException("unexpected initialization")
    }

    public func ReadBitcodeModuleInfo(_: String): (Bool, String, Option<String>) {
        throw IllegalStateException("unexpected bitcode input")
    }
}

@Test
class CompilerRssLifetimeTest {
    @TestCase
    func codegenReleasesCurrentAndPendingArenasOnFailure(): Unit {
        for (failAt in ["rss_actual", "rss_pending"]) {
            let root = FSDirectory.createTemp(".").toString()
            try {
                let input = root + "/input.cj"
                FSFile.writeTo(input, ("package rss_actual\n" +
                    "public func first(x: Int64): Int64 { x + 1 }\n").toArray())
                let invocation = CompilerInvocation()
                let options = invocation.globalOptions
                options.cangjieHome = getVariable("CANGJIE_HOME").getOrThrow()
                options.executablePath = options.cangjieHome + "/bin/cjc"
                options.srcFiles.add(input)
                options.output = root + "/result.a"
                options.outputMode = OutputMode.STATIC_LIB
                options.SetCompilationCachedPath()
                options.UpdateCachedDirName("rss_actual")
                try (instance = RssCodegenTestInstance(invocation)) {
                    @Assert(instance.core.Compile(stage: CompileStage.CHIR))
                    let data = instance.core.chirData.getOrThrow()
                    @Assert(data.GetAllArenaPackages().size, 1)
                    @Assert(data.GetCurrentArenaPackage().getOrThrow().name, "rss_actual")
                    let pending = ChirArenaPackage(ChirTypeArena(), name: "rss_pending")
                    data.GetAllArenaPackages().add(pending)
                    data.SetCurrentArenaPackage(Some(pending))

                    let bitcodeDir = root + "/bitcode"
                    FSDirectory.create(bitcodeDir)
                    options.saveTemps = true
                    options.tempFolderPath = bitcodeDir
                    @Assert(TempFileManager.Instance().Init(options, false))
                    let backend = RssBackend(failAt)
                    WithCodeGenBackend<Unit>(Some(backend), { => @Expect(instance.RunCodegen(), false) })
                    let expected = if (failAt == "rss_actual") { ["rss_actual"] } else { ["rss_actual", "rss_pending"] }
                    @Expect(backend.names.toArray(), expected)
                    @Expect(data.GetAllArenaPackages().isEmpty())
                    @Expect(data.GetCurrentArenaPackage().isNone())
                    @Expect(instance.core.chirData.isNone())
                    @Expect(options.frontendOutputFiles.size, 0)
                    var artifactCount = 0
                    for (_ in FSDirectory.readFrom(bitcodeDir)) { artifactCount++ }
                    @Expect(artifactCount, 0)
                }
            } finally {
                let _ = removeIfExists(root, recursive: true)
            }
        }
    }
}
