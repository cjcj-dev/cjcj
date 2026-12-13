package cjcj::frontend

import cjcj::ast.{Decl, Package, StructDecl, StructTy, VarDecl}
import cjcj::incremental_compilation.{SemaUsage, TopLevelDeclCache}
import cjcj::mangle.ManglerContext
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CompilerRssLifetimeTest {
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
