package cjcj::frontend

import cjcj::ast.{ASTKind, Annotation, Attribute, Decl, Expr, LambdaExpr, Node, Package, Ty, VisitAction, Walker}
import cjcj::mangle.BaseMangler as RealBaseMangler
import cjcj::mangle.ManglerContext as RealManglerContext
import cjcj::utils.{TaskQueue, TaskResult}
import std.collection.*

private struct ManglingDeclKey <: Hashable & Equatable<ManglingDeclKey> {
    let packageName: String
    let declaration: Decl

    init(packageName: String, declaration: Decl) {
        this.packageName = packageName
        this.declaration = declaration
    }

    public operator func ==(other: ManglingDeclKey): Bool {
        return packageName == other.packageName && refEq(declaration, other.declaration)
    }

    @OverflowWrapping
    public func hashCode(): Int64 {
        return packageName.hashCode() * 31 + declaration.hashCode()
    }
}

private class PendingMangledDecl {
    public let astDecl: Decl
    public let mangledName: String

    public init(astDecl: Decl, mangledName: String) {
        this.astDecl = astDecl
        this.mangledName = mangledName
    }
}

func ManglePackageDecls(instance: CompilerInstance, mangler: RealBaseMangler): Unit {
    instance.PrepareManglerContexts(mangler)
    for ((_, ctx) in mangler.manglerCtxTable) { ctx.Freeze() }
    mangler.lambdaCounter = Int64(instance.cachedInfo.lambdaCounter)
    let options = instance.invocation.globalOptions
    let parallelNum = if (options.disableManglingConcurrency) { 1 } else { Int64(options.GetJobs()) }
    instance.DoMangling(mangler, parallelNum, instance.CollectManglingDecls())
}

func ManglerPackageGroups(instance: CompilerInstance): HashMap<String, ArrayList<Package>> {
    let groups = HashMap<String, ArrayList<Package>>()
    let packages = ArrayList<Package>(instance.srcPkgs)
    let seen = HashSet<Int64>()
    packages.add(all: instance.importManager.getOrThrow().GetAllImportedPackages())
    for (pkg in packages where seen.add(pkg.objectId)) {
        let name = RealManglerContext.ReduceUnitTestPackageName(pkg.fullPackageName)
        if (let Some(group) <- groups.get(name)) {
            group.add(pkg)
        } else {
            groups[name] = ArrayList<Package>([pkg])
        }
    }
    return groups
}

extend CompilerInstance {
    internal func PrepareManglerContexts(baseMangler: RealBaseMangler): Unit {
        let jobs = Int64(invocation.globalOptions.GetJobs())
        let parallel = jobs > 1 && !invocation.globalOptions.disableManglingConcurrency
        let groups = ManglerPackageGroups(this)
        for (group in groups.values()) { baseMangler.PrepareContextForPackage(group[0], localVisits: parallel) }
        if (!parallel || groups.size <= 1) {
            for ((name, group) in groups) {
                let ctx = baseMangler.manglerCtxTable[name]
                for (pkg in group) { baseMangler.CollectLocalDecls(ctx, pkg) }
            }
            return
        }
        let tasks = TaskQueue(jobs)
        let results = ArrayList<TaskResult<Unit>>(groups.size)
        for ((name, group) in groups) {
            let ctx = baseMangler.manglerCtxTable[name]
            results.add(tasks.AddTask<Unit>({ =>
                // A package and its $test counterpart share context ordinals.
                for (pkg in group) { baseMangler.CollectLocalDecls(ctx, pkg) }
            }))
        }
        tasks.RunInBackground()
        tasks.WaitForAllTasksCompleted()
        for (result in results) { result.get() }
    }

    internal func CollectManglingDecls(): ArrayList<(String, Decl)> {
        let topDecls = ArrayList<(String, Decl)>()
        let seen = HashSet<ManglingDeclKey>()
        let deduplicatedEmplace = { decl: Decl, pkgName: String =>
            if (decl.TestAttr(Attribute.IMPORTED) && !decl.isUsedImports) {
                return
            }
            if (seen.add(ManglingDeclKey(pkgName, decl))) {
                topDecls.add((pkgName, decl))
            }
        }

        for (pkg in GetPackages()) {
            for (file in pkg.files) {
                for (decl in file.decls) {
                    deduplicatedEmplace(decl, pkg.fullPackageName)
                }
            }
            for (decl in pkg.genericInstantiatedDecls) {
                deduplicatedEmplace(decl, pkg.fullPackageName)
            }
        }
        for (pkg in importManager.getOrThrow().GetAllImportedPackages()) {
            if (!pkg.TestAttr(Attribute.IMPORTED)) {
                continue
            }
            for (file in pkg.files) {
                for (decl in file.decls) {
                    deduplicatedEmplace(decl, pkg.fullPackageName)
                }
                for (decl in file.exportedInternalDecls) {
                    deduplicatedEmplace(decl, pkg.fullPackageName)
                }
            }
            for (decl in pkg.genericInstantiatedDecls) {
                if (decl.IsNominalDecl()) {
                    deduplicatedEmplace(decl, pkg.fullPackageName)
                }
            }
        }
        return topDecls
    }

    private func DoNewMangling(
        baseMangler: RealBaseMangler,
        decls: ArrayList<(String, Decl)>,
        start: Int64,
        end: Int64
    ): (ArrayList<PendingMangledDecl>, Int64) {
        let mangledDecls = ArrayList<PendingMangledDecl>()
        let prefix = ArrayList<Node>()
        let prefixCalls = [0i64]
        for (idx in start..end) {
            let (pkgName, decl) = decls[idx]
            let pre = { node: Node =>
                // Only the Decl (Mangle) and LambdaExpr (MangleLambda) branches below read the filtered
                // prefix, so skip the O(depth) filter + ArrayList allocation for every other visited node.
                // `prefix` is a placeholder in that case and is never read.
                let filteredPrefix = if (MangleNeedsFilteredPrefix(node)) {
                    prefixCalls[0]++
                    getMangleFilteredPrefix(prefix)
                } else {
                    prefix
                }
                let action = if (let Some(curDecl) <- (node as Decl)) {
                    curDecl.fullPackageName = pkgName
                    if (curDecl.astKind == ASTKind.MAIN_DECL) {
                        VisitAction.WALK_CHILDREN
                    } else if (curDecl.astKind == ASTKind.MACRO_DECL) {
                        if (let Some(desugarDecl) <- curDecl.GetDesugarDecl()) {
                            let desugarMangledName = baseMangler.Mangle(desugarDecl)
                            desugarDecl.mangledName = desugarMangledName
                        }
                        VisitAction.WALK_CHILDREN
                    } else if (!Ty.IsTyCorrect(curDecl.GetTy())) {
                        VisitAction.SKIP_CHILDREN
                    } else {
                        let mangledName = baseMangler.Mangle(curDecl, filteredPrefix)
                        curDecl.mangledName = mangledName
                        mangledDecls.add(PendingMangledDecl(curDecl, mangledName))
                        VisitAction.WALK_CHILDREN
                    }
                } else if (let Some(lambda) <- (node as LambdaExpr)) {
                    if (lambda.TestAttr(Attribute.GENERIC) || !Ty.IsTyCorrect(lambda.GetTy())) {
                        VisitAction.SKIP_CHILDREN
                    } else {
                        let mangledName = baseMangler.MangleLambda(lambda, filteredPrefix)
                        lambda.mangledName = mangledName
                        VisitAction.WALK_CHILDREN
                    }
                } else if (node is Annotation) {
                    VisitAction.SKIP_CHILDREN
                } else {
                    VisitAction.WALK_CHILDREN
                }
                prefix.add(node)
                action
            }
            let post = { _: Node =>
                prefix.remove(at: prefix.size - 1)
                VisitAction.KEEP_DECISION
            }
            Walker(decl, visitPre: pre, visitPost: post).Walk()
        }
        return (mangledDecls, prefixCalls[0])
    }

    internal func DoMangling(
        baseMangler: RealBaseMangler,
        parallelNum: Int64,
        topDecls: ArrayList<(String, Decl)>
    ): Unit {
        let mergeMangledDecls = { pendingDecls: ArrayList<PendingMangledDecl> =>
            for (pending in pendingDecls) {
                mangledName2DeclMap[pending.mangledName] = pending.astDecl
            }
        }
        if (parallelNum == 1) {
            let (pending, prefixCalls) = DoNewMangling(baseMangler, topDecls, 0, topDecls.size)
            mergeMangledDecls(pending)
            mangleFilteredPrefixCalls.fetchAdd(prefixCalls)
            return
        }

        let batchSize: Int64 = 30
        let tasksNum = (topDecls.size + batchSize - 1) / batchSize
        let taskQueue = TaskQueue(parallelNum)
        let taskResults = ArrayList<TaskResult<(ArrayList<PendingMangledDecl>, Int64)>>()
        for (batch in 0..tasksNum) {
            let taskStart = batch * batchSize
            let batchEnd = taskStart + batchSize
            let taskEnd = if (batchEnd < topDecls.size) { batchEnd } else { topDecls.size }
            taskResults.add(taskQueue.AddTask<(ArrayList<PendingMangledDecl>, Int64)>({ =>
                DoNewMangling(baseMangler, topDecls, taskStart, taskEnd)
            }))
        }
        taskQueue.RunInBackground()
        taskQueue.WaitForAllTasksCompleted()
        let completed = ArrayList<ArrayList<PendingMangledDecl>>()
        var firstFailure: Option<Exception> = None
        var prefixCalls: Int64 = 0
        for (result in taskResults) {
            try {
                let (pending, calls) = result.get()
                completed.add(pending)
                prefixCalls += calls
            } catch (e: Exception) {
                if (let None <- firstFailure) { firstFailure = Some(e) }
            }
        }
        if (let Some(e) <- firstFailure) { throw e }
        for (pending in completed) { mergeMangledDecls(pending) }
        mangleFilteredPrefixCalls.fetchAdd(prefixCalls)
    }

    private func getMangleFilteredPrefix(prefix: ArrayList<Node>): ArrayList<Node> {
        let filteredPrefix = ArrayList<Node>()
        for (node in prefix) {
            if (!filteredPrefix.isEmpty() && (let Some(expr) <- (filteredPrefix[filteredPrefix.size - 1] as Expr)) &&
                (let Some(desugar) <- expr.desugarExpr) && refEq(desugar, node)) {
                filteredPrefix.remove(at: filteredPrefix.size - 1)
            }
            filteredPrefix.add(node)
        }
        filteredPrefix
    }
}

// DoNewMangling consumes the filtered walk prefix only for Decl nodes (BaseMangler.Mangle) and LambdaExpr
// nodes (BaseMangler.MangleLambda); every other node kind (exprs, patterns, types, annotations, ...) never
// reads it, so the prefix is filtered lazily for those two kinds only.
func MangleNeedsFilteredPrefix(node: Node): Bool {
    return (node is Decl) || (node is LambdaExpr)
}
