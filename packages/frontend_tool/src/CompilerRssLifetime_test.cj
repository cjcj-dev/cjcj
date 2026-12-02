package cjcj::frontend_tool

import cjcj::frontend.{CHIRPackage, CompileStage, CompilerInvocation, DiagnosticEngine}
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

@Test
class CompilerRssLifetimeTest {
    @TestCase
    func codegenRejectsMissingOrMismatchedRealChirPackages(): Unit {
        for (clearRealPackages in [true, false]) {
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
                    @Assert(data.GetAllCHIRPackages().size, 1)
                    @Assert(data.GetAllRealCHIRPackages().size, 1)
                    @Assert(data.GetAllRealCHIRPackages()[0].GetName(), "rss_actual")
                    data.AppendNewPackage(CHIRPackage("rss_pending"))
                    if (clearRealPackages) {
                        data.ClearRealPackages()
                    } else {
                        data.GetAllCHIRPackages()[0].name = "rss_expected"
                    }

                    let bitcodeDir = root + "/bitcode"
                    FSDirectory.create(bitcodeDir)
                    options.saveTemps = true
                    options.tempFolderPath = bitcodeDir
                    @Assert(TempFileManager.Instance().Init(options, false))
                    @Expect(instance.RunCodegen(), false)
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
