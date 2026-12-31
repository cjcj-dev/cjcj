package cjcj::frontend

import cjcj::ast.{Decl, Package, PackageSpec, StructDecl, StructTy, VarDecl}
import cjcj::ast.File as AstFile
import cjcj::incremental_compilation.{SemaUsage, TopLevelDeclCache}
import cjcj::mangle.ManglerContext
import cjcj::option.MaybeUInt64
import std.collection.ArrayList
import std.fs.{Directory, File, Path, exists, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CompilerRssLifetimeTest {
    @TestCase
    func largeAstTablesAreEmptyBeforeDestroyReturns(): Unit {
        let invocation = CompilerInvocation()
        invocation.globalOptions.jobs = MaybeUInt64(3u64)
        let instance = CompilerInstance(invocation, DiagnosticEngine())
        let decl = VarDecl()
        for (i in 0..2048) {
            let key = "decl_${i}"
            instance.rawMangleName2DeclMap[key] = decl
            instance.mangledName2DeclMap[key] = decl
            instance.astCacheInfo[key] = TopLevelDeclCache()
        }
        instance.DestroyASTResources()
        @Expect(instance.rawMangleName2DeclMap.isEmpty())
        @Expect(instance.mangledName2DeclMap.isEmpty())
        @Expect(instance.astCacheInfo.isEmpty())
        instance.JoinDestroyASTResources()
    }

    @TestCase
    func largeChirTablesAreReleasedUnlessNeededForIncrementalPublication(): Unit {
        for (incremental in [false, true]) {
            let invocation = CompilerInvocation()
            invocation.globalOptions.enIncrementalCompilation = incremental
            invocation.globalOptions.jobs = MaybeUInt64(3u64)
            let instance = CompilerInstance(invocation, DiagnosticEngine())
            for (i in 0..2048) {
                instance.chirInfo.varInitDepMap["var_${i}"] = "init"
                instance.chirInfo.curVirtFuncWrapDep["func_${i}"] = "wrapper"
            }
            instance.FreeCHIRData()
            instance.FreeCHIRData()
            @Expect(instance.chirData.isNone())
            @Expect(instance.chirInfo.varInitDepMap.isEmpty(), !incremental)
            @Expect(instance.chirInfo.curVirtFuncWrapDep.isEmpty(), !incremental)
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

    @TestCase
    func cachedAstIsStagedUniquelyAndPublishedAtomically(): Unit {
        let root = Directory.createTemp(".").toString()
        func newInstance(): CompilerInstance {
            let invocation = CompilerInvocation()
            invocation.globalOptions.enIncrementalCompilation = true
            invocation.globalOptions.compilePackage = true
            invocation.globalOptions.compilationCachedPath = root
            let instance = CompilerInstance(invocation, DiagnosticEngine())
            // A package without any file is never cached.
            let file = AstFile()
            file.packageSpec = PackageSpec()
            let pkg = Package("staged")
            pkg.files.add(file)
            instance.srcPkgs.add(pkg)
            return instance
        }
        try {
            // Two invocations which share a cache path never share a staging file.
            let (okA, stagedA, finalA) = newInstance().StageCachedInfoToDisk({=> })
            let (okB, stagedB, finalB) = newInstance().StageCachedInfoToDisk({=> })
            @Assert(okA && okB, true)
            @Expect(finalA, finalB)
            @Expect(stagedA != stagedB, true)
            @Expect(exists(stagedA) && exists(stagedB), true)
            @Expect(exists(finalA), false)
            // The standalone path replaces the final file and leaves no temporary file.
            File.writeTo(finalA, "old".toArray())
            let cacheDir = Path(finalA).parent
            func fileCount(): Int64 { Directory.readFrom(cacheDir).size }
            let before = fileCount()
            @Expect(newInstance().UpdateAndWriteCachedInfoToDisk({=> }), true)
            @Expect(File.readFrom(finalA) == File.readFrom(stagedA), true)
            @Expect(fileCount(), before)
            // A failed publish reports the failure and also leaves no temporary file.
            let _ = removeIfExists(finalA)
            Directory.create(finalA)
            @Expect(newInstance().UpdateAndWriteCachedInfoToDisk({=> }), false)
            @Expect(fileCount(), before)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
