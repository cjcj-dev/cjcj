package cjcj::sema.Desugar

import std.collection.*
import std.sync.AtomicBool
import cjcj::ast.*
import cjcj::sema.Interop.{CapabilityEnabled, CheckArkTSWriteOnlyCompoundTarget}
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::mangle.BaseMangler
import cjcj::option.GlobalOptions
import cjcj::sema.*
import cjcj::sema.Desugar.AfterTypeCheck.*
import cjcj::sema.NativeFFI.Java.JavaInteropManager
import cjcj::sema.NativeFFI.ObjC.InteropContext
import cjcj::sema.NativeFFI.ObjC.Desugar as DesugarObjC
import cjcj::modules.SemaImportManager
import cjcj::utils.{TaskQueue, TaskResult}

public func UpdatePosForMacroExpandedNodes(pkgs: ArrayList<Package>): Unit {
    let visit = { curNode: Node =>
        if (let None <- curNode.curMacroCall) {
            return VisitAction.WALK_CHILDREN
        }
        curNode.begin = curNode.GetDebugPos(curNode.begin)
        curNode.end = curNode.GetDebugPos(curNode.end)
        VisitAction.WALK_CHILDREN
    }
    for (pkg in pkgs) {
        let walker = Walker(pkg, visitPre: visit)
        walker.Walk()
    }
}

private func CheckCompoundPropertyRead(expr: Expr, diag: BasicDiagnosticEngine): Unit {
    if (expr.desugarExpr.isSome() || !Ty.IsTyCorrect(expr.GetTy())) { return }
    let lhs: Option<Expr> = match (expr) {
        case assign: AssignExpr where assign.isCompound || assign.TestAttr(Attribute.SIDE_EFFECT) => assign.leftValue
        case update: IncOrDecExpr => update.expr
        case _ => None
    }
    if (let Some(target) <- lhs && Ty.IsTyCorrect(target.GetTy()) && let Some(decl) <- target.GetTarget() &&
        let Some(property) <- (decl as PropDecl) && property.isVar) {
        CheckArkTSWriteOnlyCompoundTarget(target, diag)
    }
}

public func DesugarCheckedProperties(typeManager: TypeManager, root: Node, diag: BasicDiagnosticEngine): Unit {
    if (CapabilityEnabled()) {
        Walker(root, visitPre: { node =>
            if (node.TestAnyAttr(Attribute.HAS_BROKEN, Attribute.IS_BROKEN)) { return VisitAction.SKIP_CHILDREN }
            if (node is AssignExpr || node is IncOrDecExpr) { CheckCompoundPropertyRead((node as Expr).getOrThrow(), diag) }
            VisitAction.WALK_CHILDREN
        }).Walk()
    }
    DesugarForPropDecl(typeManager, root)
}

public func PerformDesugarAfterTypeCheck(typeManager: TypeManager, importManager: SemaImportManager,
    mangler: BaseMangler, pkg: Package,
    context!: Option<ASTContext> = None, options!: GlobalOptions = GlobalOptions(),
    synthesizer!: Option<(ASTContext, SynPos, Node) -> Ty> = None,
    callChecker!: Option<(ASTContext, Ty, CallExpr) -> Bool> = None,
    diag!: Option<BasicDiagnosticEngine> = None): Unit {
    let diagValue = diag.getOrThrow()
    let javaInteropManager = JavaInteropManager(importManager, typeManager, diagValue, mangler,
        options.outputJavaGenDir, options.output, options.target.ToFullTripleString())
    javaInteropManager.CheckImplRedefinition(pkg)
    for (file in pkg.files) {
        javaInteropManager.CheckTypes(file)
    }
    javaInteropManager.DesugarPackage(pkg,
        { node: Node => DesugarCheckedProperties(typeManager, node, diagValue) })
    DesugarObjC(InteropContext(pkg, typeManager, importManager, diagValue, mangler, options.output,
        options.outputObjCGenDir, options.target.os,
        { node: Node => DesugarCheckedProperties(typeManager, node, diagValue) }))
    let jobs = if (options.codegenDebugMode) { 1 } else { Int64(options.GetJobs()) }
    let parts: Option<ArrayList<Package>> = if (typeManager.CanForkForBody()) { BuildDisjointPackagePartitions(pkg, jobs) } else { None }
    if (let Some(groups) <- parts) {
        RunDesugarWorkers(groups, typeManager, { part, _ => DesugarDeclsForPackage(part, options.enableCoverage) })
    } else {
        DesugarDeclsForPackage(pkg, options.enableCoverage)
    }
    let visit = { tm: TypeManager, node: Node =>
        match (node.astKind) {
            case ASTKind.FOR_IN_EXPR =>
                if (let Some(forInExpr) <- (node as ForInExpr)) {
                    if (forInExpr.inExpression.isSome()) {
                        ReArrangeForInExpr(tm, forInExpr, context: context, synthesizer: synthesizer,
                            diag: diag)
                    }
                }
            case ASTKind.LIT_CONST_EXPR =>
                if (let Some(litConstExpr) <- (node as LitConstExpr)) {
                    if (litConstExpr.siExpr.isSome() && Ty.IsTyCorrect(litConstExpr.GetTy())) {
                        DesugarStrInterpolationExpr(tm, pkg, litConstExpr, context: context)
                    }
                }
            case ASTKind.FUNC_PARAM =>
                if (let Some(param) <- (node as FuncParam)) {
                    PostProcessFuncParam(param, options)
                }
            case ASTKind.RANGE_EXPR =>
                if (let Some(rangeExpr) <- (node as RangeExpr)) {
                    DesugarRangeExpr(tm, rangeExpr)
                }
            case ASTKind.CALL_EXPR =>
                if (let Some(callExpr) <- (node as CallExpr)) {
                    DesugarIntrinsicCallExpr(callExpr)
                    if (let Some(ctx) <- context) {
                        if (let Some(synthesize) <- synthesizer) {
                            DesugarTokenCallExpr(ctx, callExpr, synthesize)
                        }
                    }
                }
            case ASTKind.BINARY_EXPR =>
                if (let Some(binaryExpr) <- (node as BinaryExpr)) {
                    DesugarBinaryExpr(binaryExpr)
                    if (binaryExpr.op == TokenKind.COALESCING) {
                        DesugarForCoalescing(tm, binaryExpr)
                    }
                }
            case ASTKind.IS_EXPR =>
                if (let Some(isExpr) <- (node as IsExpr)) {
                    DesugarIsExpr(tm, isExpr)
                }
            case ASTKind.AS_EXPR =>
                if (let Some(asExpr) <- (node as AsExpr)) {
                    DesugarAsExpr(tm, asExpr)
                }
            case ASTKind.ARRAY_LIT =>
                if (let Some(arrayLit) <- (node as ArrayLit)) {
                    AddArrayLitConstructor(arrayLit)
                }
            case ASTKind.IF_EXPR =>
                if (let Some(ifExpr) <- (node as IfExpr)) {
                    DesugarIfExpr(tm, ifExpr)
                }
            case ASTKind.SPAWN_EXPR =>
                if (let Some(spawnExpr) <- (node as SpawnExpr)) {
                    DesugarSpawnExpr(tm, spawnExpr)
                }
            case ASTKind.TRY_EXPR =>
                if (let Some(tryExpr) <- (node as TryExpr)) {
                    if (!tryExpr.resourceSpec.isEmpty()) {
                        DesugarTryWithResourcesExpr(tm, pkg, tryExpr, context: context, synthesizer: synthesizer)
                    }
                    if (!tryExpr.handlers.isEmpty()) {
                        DesugarTryToFrame(tm, importManager, context.getOrThrow(), pkg, tryExpr,
                            { pos: SynPos, node: Node => synthesizer.getOrThrow()(context.getOrThrow(), pos, node) },
                            { target: Ty, call: CallExpr => callChecker.getOrThrow()(context.getOrThrow(), target, call) })
                    }
                }
            case ASTKind.PERFORM_EXPR =>
                if (let Some(performExpr) <- (node as PerformExpr)) {
                    DesugarPerformExpr(tm, importManager, pkg, performExpr,
                        { target: Ty, call: CallExpr => callChecker.getOrThrow()(context.getOrThrow(), target, call) })
                }
            case ASTKind.RESUME_EXPR =>
                if (let Some(resumeExpr) <- (node as ResumeExpr)) {
                    DesugarResumeExpr(tm, importManager, pkg, resumeExpr,
                        { target: Ty, call: CallExpr => callChecker.getOrThrow()(context.getOrThrow(), target, call) })
                }
            case _ => ()
        }
        VisitAction.WALK_CHILDREN
    }
    let id = GetNextWalkerID()
    let walker = Walker(pkg, id, visitPre: { node => visit(typeManager, node) })
    if (parts.isNone() || !pkg.genericInstantiatedDecls.isEmpty() || pkg.files.size < 2) {
        walker.Walk()
        return
    }

    // The checker callbacks own shared inference and diagnostic state. Leave
    // their entire subtrees for a single source-ordered walk after the join.
    let deferred = Array<ArrayList<Node>>(pkg.files.size, { _ => ArrayList<Node>() })
    let indices = HashMap<Int64, Int64>()
    for (i in 0..pkg.files.size) { indices[pkg.files[i].objectId] = i }
    RunDesugarWorkers(parts.getOrThrow(), typeManager, { part, worker =>
        for (file in part.files) {
            let pending = deferred[indices[file.objectId]]
            Walker(file, id, visitPre: { node =>
                if (NeedsSerialDesugar(node)) {
                    pending.add(node)
                    return VisitAction.SKIP_CHILDREN
                }
                visit(worker, node)
            }).Walk()
        }
    })
    for (pending in deferred) {
        for (node in pending) {
            node.visitedByWalkerID = 0u32
            walker.WalkNode(node)
        }
    }
    for (decl in pkg.srcImportedNonGenericDecls) { walker.WalkNode(decl) }
}

private func NeedsSerialDesugar(node: Node): Bool {
    match (node.astKind) {
        case ASTKind.FOR_IN_EXPR | ASTKind.TRY_EXPR | ASTKind.PERFORM_EXPR | ASTKind.RESUME_EXPR => true
        // Interpolation and string iteration both allocate numbered $tmp
        // declarations. Their names are serialized in exported bodies.
        case ASTKind.LIT_CONST_EXPR =>
            if (let Some(lit) <- (node as LitConstExpr)) { lit.siExpr.isSome() } else { false }
        case ASTKind.CALL_EXPR =>
            if (let Some(call) <- (node as CallExpr)) { IsStdAstTokenCall(call) } else { false }
        case _ => false
    }
}

// Fork on the coordinator because finishing pending import merges mutates
// the parent. Only the canonical type store is shared by worker factories.
internal func RunDesugarWorkers(parts: ArrayList<Package>, tm: TypeManager,
    run: (Package, TypeManager) -> Unit): Unit {
    let queue = TaskQueue(parts.size)
    let results = ArrayList<TaskResult<Unit>>(parts.size)
    for (i in 0..parts.size) {
        let worker = tm.ForkForBodyLight(UInt64(i))
        results.add(queue.AddTask<Unit>({ => run(parts[i], worker) }))
    }
    queue.RunAndWaitForAllTasksCompleted()
    for (result in results) { result.get() }
}

public func CheckDesugarInvariants(pkg: Package, diag: BasicDiagnosticEngine, tm: TypeManager,
    jobs: Int64, check: (Package, BasicDiagnosticEngine, TypeManager) -> Bool): Unit {
    if (tm.CanForkForBody() && (let Some(parts) <- BuildDisjointPackagePartitions(pkg, jobs))) {
        let invalid = AtomicBool(false)
        RunDesugarWorkers(parts, tm, { part, worker =>
            if (!check(part, diag.ForkForBody(), worker)) { invalid.store(true) }
        })
        if (!invalid.load()) { return }
    }
    // Obtain the original diagnostic order and enclosing ranges on failure.
    let _ = check(pkg, diag, tm)
}
