package cjc

import cjcj::frontend.{CompileStage, CompilerInstance, CompilerInvocation, DiagnosticEngine, GetCodeGenBackend,
    WithCodeGenBackend}
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{MaybeUInt64, OptimizationLevel, OutputMode, TempFileManager}
import cjcj::utils.FileUtil
import std.collection.ArrayList
import std.env.getVariable
import std.fs.Directory as FSDirectory
import std.fs.File as FSFile
import std.fs.removeIfExists
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CompilerRssLifetimeTest {
    @TestCase
    func freeChirDataIsIdempotentAndReleasesChirBeforeBitcodeSave(): Unit {
        WithCodeGenBackend<Unit>(Some(LLVMCodeGenBackend()), { => CheckChirLifetime() })
    }

    private func CheckChirLifetime(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        try {
            let input = root + "/input.cj"
            FSFile.writeTo(input, ("package rss_lifetime\n" +
                "public func first(x: Int64): Int64 { x + 1 }\n" +
                "public func second(x: Int64): Int64 { x * 2 }\n").toArray())
            let invocation = CompilerInvocation()
            let options = invocation.globalOptions
            options.cangjieHome = getVariable("CANGJIE_HOME").getOrThrow()
            options.executablePath = options.cangjieHome + "/bin/cjc"
            options.srcFiles.add(input)
            options.output = root + "/result.a"
            options.outputMode = OutputMode.STATIC_LIB
            options.optimizationLevel = OptimizationLevel.O2
            options.jobs = MaybeUInt64(2u64)
            options.aggressiveParallelCompile = MaybeUInt64(2u64)
            options.SetCompilationCachedPath()
            options.UpdateCachedDirName("rss_lifetime")
            let instance = CompilerInstance(invocation, DiagnosticEngine())
            instance.buildTrie = false
            @Assert(instance.Compile(stage: CompileStage.CHIR))
            @Assert(instance.chirData.isSome())
            // Keep the subsequent bitcode writes in this fixture's directory.
            options.saveTemps = true
            options.tempFolderPath = root
            @Assert(TempFileManager.Instance().Init(options, false))
            let callbacks = ArrayList<Bool>()
            options.bitcodeReady = Some({ file =>
                callbacks.add(instance.chirData.isNone())
                FileUtil.FileExist(file.filePath)
            })
            @Assert(GetCodeGenBackend().EmitPackageBitcode(instance, false, CachedMangleMap(), false))
            @Assert(callbacks.size, 2)
            @Expect(callbacks.toArray(), [true, true])
            instance.FreeCHIRData()
            instance.FreeCHIRData()
            @Expect(instance.chirData.isNone())
        } finally {
            TempFileManager.Instance().DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
