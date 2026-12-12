package cjcj::frontend

import cjcj::ast.{Decl, Package, StructDecl, StructTy, VarDecl}
import cjcj::incremental_compilation.{CachedMangleMap, SemaUsage, TopLevelDeclCache}
import cjcj::mangle.ManglerContext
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
            @Assert(EmitLLVMSimilarBytecode(instance, false, CachedMangleMap()))
            @Assert(callbacks.size, 2)
            @Expect(callbacks.toArray(), [true, true])
            instance.FreeCHIRData()
            instance.FreeCHIRData()
            @Expect(instance.chirData.isNone())
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func destroyAstResourcesReleasesDeadRootsAndPreservesSourceAndGuardedModes(): Unit {
        for ((incremental, cjdb) in [(false, false), (true, false), (false, true)]) {
            let invocation = CompilerInvocation()
            invocation.globalOptions.enIncrementalCompilation = incremental
            invocation.globalOptions.cjdbMode = cjdb
            let instance = CompilerInstance(invocation, DiagnosticEngine())
            let fileId = instance.sm.AddSource("lifetime.cj", "let value = 0\n")
            let decl = VarDecl()
            instance.currentPkg = Some(Package())
            instance.chirInfo.ccTys.add(StructTy("Fixture", StructDecl(), []))
            instance.bufferCache["lifetime.cj"] = SrcCodeCacheInfo("let value = 0")
            instance.astCacheInfo["value"] = TopLevelDeclCache()
            instance.cachedInfo.semaInfo.usages[decl] = SemaUsage()
            instance.cachedInfo.varAndFuncDep.add((decl, ArrayList<Decl>()))
            instance.mangler.manglerCtxTable["fixture"] = ManglerContext()

            instance.DestroyASTResources()
            instance.DestroyASTResources()

            let retained = incremental || cjdb
            @Expect(instance.currentPkg.isSome(), retained)
            @Expect(!instance.chirInfo.ccTys.isEmpty(), retained)
            @Expect(!instance.bufferCache.isEmpty(), retained)
            @Expect(!instance.astCacheInfo.isEmpty(), retained)
            @Expect(!instance.cachedInfo.semaInfo.usages.isEmpty(), retained)
            @Expect(!instance.cachedInfo.varAndFuncDep.isEmpty(), retained)
            @Expect(!instance.mangler.manglerCtxTable.isEmpty(), retained)
            @Expect(instance.sm.GetSource(fileId).path, "lifetime.cj")
            @Expect(instance.sm.GetSource(fileId).buffer, "let value = 0\n")
        }
    }
}
