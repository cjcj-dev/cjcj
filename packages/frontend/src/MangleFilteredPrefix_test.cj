package cjcj::frontend

import cjcj::ast.*
import cjcj::option.{MaybeUInt64, OptimizationLevel, OutputMode}
import std.collection.ArrayList
import std.env.getVariable
import std.fs.Directory as FSDirectory
import std.fs.File as FSFile
import std.fs.removeIfExists
import std.unittest.*
import std.unittest.testmacro.*

// Precision-red for the lazy mangle prefix filter in CompilerInstance.DoNewMangling: the O(depth)
// getMangleFilteredPrefix must run only for nodes whose mangling reads it (Decl / LambdaExpr).
// Forcing the old eager behaviour (MangleNeedsFilteredPrefix returning true) turns
// skipsNonConsumingNodes red, while consumingNodesStillFiltered stays green.
@Test
class MangleFilteredPrefixTest {
    @TestCase
    func consumingNodesStillFiltered(): Unit {
        @Expect(MangleNeedsFilteredPrefix(FuncDecl()), true)
        @Expect(MangleNeedsFilteredPrefix(LambdaExpr()), true)
        @Expect(MangleNeedsFilteredPrefix(ClassDecl()), true)
    }

    @TestCase
    func skipsNonConsumingNodes(): Unit {
        @Expect(MangleNeedsFilteredPrefix(Block()), false)
        @Expect(MangleNeedsFilteredPrefix(ReturnExpr()), false)
        @Expect(MangleNeedsFilteredPrefix(RefExpr()), false)
    }
}

private class MangleWalkCount {
    var consuming: Int64 = 0
    var total: Int64 = 0
}

// Independent oracle: replays DoNewMangling's traversal (same Walker, same skip rules) over the same root set as
// ManglingHelpFunction, counting every visited node and the visited nodes whose mangling reads the filtered prefix.
private func CountMangleWalk(decl: Decl, count: MangleWalkCount): Unit {
    let pre = { node: Node =>
        count.total++
        if ((node is Decl) || (node is LambdaExpr)) { count.consuming++ }
        if (let Some(d) <- (node as Decl)) {
            if (d.astKind == ASTKind.MAIN_DECL || d.astKind == ASTKind.MACRO_DECL) {
                VisitAction.WALK_CHILDREN
            } else if (!Ty.IsTyCorrect(d.GetTy())) {
                VisitAction.SKIP_CHILDREN
            } else {
                VisitAction.WALK_CHILDREN
            }
        } else if (let Some(l) <- (node as LambdaExpr)) {
            if (l.TestAttr(Attribute.GENERIC) || !Ty.IsTyCorrect(l.GetTy())) {
                VisitAction.SKIP_CHILDREN
            } else {
                VisitAction.WALK_CHILDREN
            }
        } else if (node is Annotation) {
            VisitAction.SKIP_CHILDREN
        } else {
            VisitAction.WALK_CHILDREN
        }
    }
    let post = { _: Node => VisitAction.KEEP_DECISION }
    Walker(decl, visitPre: pre, visitPost: post).Walk()
}

private func MangleRoots(instance: CompilerInstance): ArrayList<(String, Decl)> {
    let roots = ArrayList<(String, Decl)>()
    let add = { decl: Decl, pkgName: String =>
        if (decl.TestAttr(Attribute.IMPORTED) && !decl.isUsedImports) {
            return
        }
        for (root in roots) {
            if (root[0] == pkgName && refEq(root[1], decl)) {
                return
            }
        }
        roots.add((pkgName, decl))
    }
    for (pkg in instance.GetPackages()) {
        for (file in pkg.files) {
            for (decl in file.decls) { add(decl, pkg.fullPackageName) }
        }
        for (decl in pkg.genericInstantiatedDecls) { add(decl, pkg.fullPackageName) }
    }
    for (pkg in instance.importManager.getOrThrow().GetAllImportedPackages()) {
        if (!pkg.TestAttr(Attribute.IMPORTED)) {
            continue
        }
        for (file in pkg.files) {
            for (decl in file.decls) { add(decl, pkg.fullPackageName) }
            for (decl in file.exportedInternalDecls) { add(decl, pkg.fullPackageName) }
        }
        for (decl in pkg.genericInstantiatedDecls) {
            if (decl.IsNominalDecl()) { add(decl, pkg.fullPackageName) }
        }
    }
    return roots
}

private func FindTopDecl(instance: CompilerInstance, name: String): Option<Decl> {
    for (pkg in instance.GetSourcePackages()) {
        for (file in pkg.files) {
            for (decl in file.decls) {
                if (decl.identifier.Val() == name) { return Some(decl) }
            }
        }
    }
    return None
}

private func FirstLambda(root: Node): Option<LambdaExpr> {
    let found = ArrayList<LambdaExpr>()
    let pre = { node: Node =>
        if (let Some(l) <- (node as LambdaExpr)) { found.add(l) }
        VisitAction.WALK_CHILDREN
    }
    Walker(root, visitPre: pre).Walk()
    return if (found.isEmpty()) { None } else { Some(found[0]) }
}

// Production-entry precision-red for the lazy mangle prefix filter (CompilerInstance.DoNewMangling): compiles a
// real source package through Compile(stage: MANGLING) -> PerformMangling and checks that getMangleFilteredPrefix
// ran exactly once per visited Decl/LambdaExpr node, i.e. strictly fewer times than the number of visited nodes.
// Reverting only the call-site branch to the unconditional getMangleFilteredPrefix(prefix) (predicate kept) makes
// the call count equal the visited-node count and turns filterCallsMatchConsumingNodes red; the mangled-name
// control assertions stay green.
private func TestTempDir(): String {
    for (key in ["TMPDIR", "TEMP", "TMP"]) {
        if (let Some(value) <- getVariable(key)) {
            if (!value.isEmpty()) { return value }
        }
    }
    return "/tmp"
}

@Test
class MangleFilteredPrefixEntryTest {
    @TestCase
    func filterCallsMatchConsumingNodes(): Unit {
        let root = FSDirectory.createTemp(TestTempDir()).toString()
        var passed = false
        try {
            let path = root + "/input.cj"
            FSFile.writeTo(path, """
                package manglefixture
                class Box {
                    var v: Int64 = 0
                    func get(): Int64 {
                        return v
                    }
                }
                func apply(f: (Int64) -> Int64, x: Int64): Int64 {
                    return f(x)
                }
                func run(): Int64 {
                    let b = Box()
                    let g = { y: Int64 => y + b.get() }
                    return apply(g, 1)
                }
                main(): Int64 {
                    return run()
                }
                """.toArray())
            let invocation = CompilerInvocation()
            let opts = invocation.globalOptions
            opts.cangjieHome = getVariable("CANGJIE_HOME").getOrThrow()
            opts.executablePath = opts.cangjieHome + "/bin/cjc"
            opts.srcFiles.add(path)
            opts.output = root + "/result.a"
            opts.outputMode = OutputMode.STATIC_LIB
            opts.optimizationLevel = OptimizationLevel.O2
            opts.disableCodeGen = true
            opts.jobs = MaybeUInt64(8u64)
            opts.SetCompilationCachedPath()
            opts.UpdateCachedDirName("mangle-filtered-prefix")
            let diag = DiagnosticEngine()
            let instance = CompilerInstance(invocation, diag)
            instance.buildTrie = false
            @Assert(instance.mangleFilteredPrefixCalls.load(), 0)
            @Assert(instance.Compile(stage: CompileStage.MANGLING))
            @Expect(diag.GetErrorCount(), 0u64)

            // Control: the production entry really mangled the consuming nodes of the fixture.
            let box = FindTopDecl(instance, "Box").getOrThrow()
            let run = FindTopDecl(instance, "run").getOrThrow()
            let apply = FindTopDecl(instance, "apply").getOrThrow()
            let lambda = FirstLambda(run).getOrThrow()
            println("MANGLE_ENTRY_NAME Box ${box.mangledName}")
            println("MANGLE_ENTRY_NAME apply ${apply.mangledName}")
            println("MANGLE_ENTRY_NAME run ${run.mangledName}")
            println("MANGLE_ENTRY_NAME lambda ${lambda.mangledName}")
            @Expect(box.mangledName.startsWith("_C") && box.mangledName.contains("3Box"))
            @Expect(apply.mangledName.startsWith("_C") && apply.mangledName.contains("5apply"))
            @Expect(run.mangledName.startsWith("_C") && run.mangledName.contains("3run"))
            @Expect(lambda.mangledName.startsWith("_C") && lambda.mangledName.contains("3run"))

            let count = MangleWalkCount()
            for (r in MangleRoots(instance)) { CountMangleWalk(r[1], count) }
            let calls = instance.mangleFilteredPrefixCalls.load()
            println("MANGLE_ENTRY_COUNT calls=${calls} consuming=${count.consuming} visited=${count.total}")
            // Control: the walk visits non-consuming nodes (Block, ReturnExpr, RefExpr, CallExpr, ...).
            @Expect(count.consuming > 0)
            @Expect(count.consuming < count.total)
            // Target: one filter per consuming node only.
            @Expect(calls, count.consuming)
            passed = true
        } finally {
            if (passed) { let _ = removeIfExists(root, recursive: true) }
            else { println("PRESERVED_MANGLE_ENTRY ${root}") }
        }
    }
}
