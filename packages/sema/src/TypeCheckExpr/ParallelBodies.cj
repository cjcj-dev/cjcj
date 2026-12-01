package cjcj::sema.TypeCheckExpr

import std.collection.*
import std.env.getVariable
import std.sort.*
import std.sync.AtomicInt64
import cjcj::ast.*
import cjcj::basic.Diagnostic
import cjcj::basic.DiagnosticEngine
import cjcj::basic.DiagKindRefactor
import cjcj::sema.*
import cjcj::utils.{TaskQueue, TaskResult}

internal class BodyWork {
    let decl: FuncDecl
    let slot: Int64
    let owned = HashSet<Int64>()
    var serial = false
    var delta: Option<BodyDelta> = None
    var restore: Option<(ASTContext) -> Unit> = None

    init(decl: FuncDecl, slot: Int64) {
        this.decl = decl
        this.slot = slot
    }
}

internal class BodyDelta {
    let diags: Array<Diagnostic>
    let trashBin: ArrayList<(File, Node)>
    let contextEdits: (ASTContext) -> Unit
    let typeUsage: (TypeManager) -> Unit
    let threadId: Int64

    init(diags: Array<Diagnostic>, trashBin: ArrayList<(File, Node)>,
        contextEdits: (ASTContext) -> Unit, typeUsage: (TypeManager) -> Unit) {
        this.diags = diags
        this.trashBin = trashBin
        this.contextEdits = contextEdits
        this.typeUsage = typeUsage
        threadId = Thread.currentThread.id
    }
}

internal class PackageBodyPlan {
    let work = ArrayList<BodyWork>()
    let replay = ArrayList<() -> Unit>()
    let buffer: DiagnosticEngine
    let diagnostics: DiagnosticEngine
    let trashBin = ArrayList<(File, Node)>()

    init(diagnostics: DiagnosticEngine) {
        this.diagnostics = diagnostics
        buffer = diagnostics.ForkForBody()
    }

    func AddReplay(action: () -> Unit): Unit {
        FlushDiagnostics()
        replay.add(action)
    }

    func FlushDiagnostics(): Unit {
        let emissions = buffer.TakeBodyEmissions()
        let trash = trashBin.toArray()
        trashBin.clear()
        if (!emissions.isEmpty() || !trash.isEmpty()) {
            replay.add({ =>
                for ((file, node) in trash) { AddToFileTrash(file, node) }
                for (diag in emissions) { diagnostics.HandleDiagnostic(diag) }
            })
        }
    }
}

public func CanScheduleBody(fd: FuncDecl): Bool {
    let fb = fd.funcBody ?? return false
    if (fb.body.isNone() || (fb.retType.isNone() && !fd.TestAttr(Attribute.CONSTRUCTOR)) || fd.symbol.isNone() ||
        !Ty.IsTyCorrect(fd.GetTy()) || fd.GetTy().getOrThrow().HasQuestTy() ||
        fd.ownerFunc.isSome() || fd.IsFinalizer() || !fd.annotations.isEmpty() || fd.annotationsArray.isSome() ||
        fd.TestAnyAttr(Attribute.ENUM_CONSTRUCTOR, Attribute.IS_CHECK_VISITED, Attribute.MAIN_ENTRY) ||
        fd.TestAnyAttr(Attribute.IMPORTED, Attribute.IS_BROKEN, Attribute.HAS_BROKEN) ||
        fd.TestAnyAttr(Attribute.FOREIGN, Attribute.C) ||
        fb.TestAttr(Attribute.IS_BROKEN)) {
        return false
    }
    for (params in fb.paramLists) {
        for (param in params.params) {
            // Annotation checking can consume its syntax before a worker defers.
            if (!param.annotations.isEmpty()) { return false }
            if (param.assignment.isSome() || !Ty.IsTyCorrect(param.GetTy())) { return false }
        }
    }
    return true
}

// If two roots share syntax, neither can be checked while the other worker
// might read or write it. Default values and other serial roots are checked
// before this pass, so cached or visited declarations also stay on the caller.
private func FindBodyOwners(ctx: ASTContext, work: ArrayList<BodyWork>): Unit {
    let owners = HashMap<Int64, BodyWork>()
    for (item in work) {
        if (!CanScheduleBody(item.decl)) {
            item.serial = true
            continue
        }
        WalkBodySyntax(item.decl, { node: Node =>
            item.owned.add(node.objectId)
            if (let Some(other) <- owners.get(node.objectId)) {
                other.serial = true
                item.serial = true
            } else {
                owners[node.objectId] = item
            }
            if (node.TestAttr(Attribute.IS_BROKEN) || ctx.HasTargetTy(node) ||
                ctx.typeCheckCache.contains(node)) {
                item.serial = true
            }
        })
    }
}

// Freeze every source function's parameter declaration before workers start.
// Candidate filtering can then read signatures without mutating a callee AST.
private func FreezePackageFuncParams(ctx: ASTContext, pkg: Package): Unit {
    ctx.AssignPackageNodeIds(pkg, visit: { node: Node =>
        if (let Some(fd) <- (node as FuncDecl)) {
            if (!fd.TestAttr(Attribute.IMPORTED)) {
                if (let Some(body) <- fd.funcBody) {
                    for (paramList in body.paramLists) {
                        for (param in paramList.params) {
                            InitializeFuncParamTy(param)
                        }
                    }
                }
            }
        }
    })
}

extend TypeChecker {
    internal func CheckPackageBodies(ctx: ASTContext, pkg: Package, decls: ArrayList<Decl>): Unit {
        let jobs = impl.ci.map({ ci => Int64(ci.globalOptions.GetJobs()) }) ?? 1
        let trace = (getVariable("CJCJ_TRACE_PAR_SEMA") ?? "") == "1"
        if (jobs <= 1 || decls.isEmpty() || impl.importManager.isNone() || impl.ci.isNone() ||
            impl.ci.getOrThrow().sourcePackages.size > 1 || localModeEnabled || pkg.TestAttr(Attribute.IMPORTED) ||
            !impl.typeManager.CanForkForBody() || !impl.diag.getOrThrow().GetEnableDiagnose() ||
            impl.diag.getOrThrow().IsCheckRangeErrorCodeRatherICE()) {
            if (!pkg.TestAttr(Attribute.IMPORTED)) { ctx.AssignPackageNodeIds(pkg) }
            for (decl in decls) { TypeCheckTopLevelDecl(ctx, decl) }
            if (trace) { TracePackageBodies(pkg, 0, 0, 0) }
            return
        }

        let plan = PackageBodyPlan(impl.diag.getOrThrow())
        let planner = TypeChecker(this, impl.typeManager, plan.buffer)
        planner.bodyPlan = Some(plan)
        SetBodyTrashBuffer(Some(plan.trashBin))
        try {
            planner.PreparePackageEnumLookups(ctx, pkg)
            FreezePackageFuncParams(ctx, pkg)
            for (decl in decls) {
                if (!planner.ScheduleBody(ctx, decl)) { planner.TypeCheckTopLevelDecl(ctx, decl) }
            }
            plan.FlushDiagnostics()
        } finally {
            SetBodyTrashBuffer(None)
        }
        FindBodyOwners(ctx, plan.work)
        RunPackageBodyWorkers(ctx, plan, jobs)
        let (checked, deferred, threadCount) = if (trace) {
            let threads = HashSet<Int64>()
            var checked = 0
            var deferred = 0
            for (item in plan.work) {
                if (let Some(delta) <- item.delta) {
                    checked++
                    threads.add(delta.threadId)
                } else if (!item.serial) {
                    deferred++
                }
            }
            (checked, deferred, threads.size)
        } else { (0, 0, 0) }
        for (action in plan.replay) { action() }
        if (trace) { TracePackageBodies(pkg, checked, deferred, threadCount) }
    }

    private func TracePackageBodies(pkg: Package, checked: Int64, deferred: Int64, threads: Int64): Unit {
        let total = [0]
        let _ = Walker(pkg, localVisits: true, visitPre: { node: Node =>
            if ((let Some(fd) <- (node as FuncDecl)) && !fd.TestAttr(Attribute.IMPORTED) &&
                fd.ownerFunc.isNone() && (let Some(fb) <- fd.funcBody) && fb.body.isSome()) {
                total[0]++
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
        eprintln("parallel_sema package=${pkg.fullPackageName} total_bodies=${total[0]} " +
            "worker_bodies=${checked} deferred_bodies=${deferred} distinct_threads=${threads}")
    }

    internal func ScheduleBody(ctx: ASTContext, decl: Decl): Bool {
        let plan = bodyPlan ?? return false
        if (currentFuncBody.isSome()) { return false }
        let fd = (decl as FuncDecl) ?? return false
        if (!CanScheduleBody(fd)) { return false }
        if (fd.TestAttr(Attribute.CONSTRUCTOR)) { PrepareParallelConstructor(fd) }
        let item = BodyWork(fd, plan.work.size)
        plan.work.add(item)
        plan.AddReplay({ =>
            if (let Some(delta) <- item.delta) {
                item.decl.EnableAttr(Attribute.IS_CHECK_VISITED)
                delta.contextEdits(ctx)
                item.delta = None
                for ((file, node) in delta.trashBin) { AddToFileTrash(file, node) }
                delta.typeUsage(impl.typeManager)
                for (diag in delta.diags) { plan.diagnostics.HandleDiagnostic(diag) }
            } else {
                if (let Some(restore) <- item.restore) { restore(ctx) }
                let buffer = impl.diag.getOrThrow()
                TypeCheckTopLevelDecl(ctx, item.decl)
                for (diag in buffer.TakeBodyEmissions()) { plan.diagnostics.HandleDiagnostic(diag) }
            }
        })
        return true
    }

    internal func SynthesizeBodyMember(ctx: ASTContext, decl: Decl): Ty {
        if (ScheduleBody(ctx, decl)) { return decl.GetTy().getOrThrow() }
        return SynthesizeDecl(ctx, decl)
    }

    internal func AfterPackageBodies(action: () -> Unit): Unit {
        if (let Some(plan) <- bodyPlan) {
            plan.AddReplay({ =>
                action()
                for (diag in plan.buffer.TakeBodyEmissions()) { plan.diagnostics.HandleDiagnostic(diag) }
            })
        } else {
            action()
        }
    }

    private func RunPackageBodyWorkers(ctx: ASTContext, plan: PackageBodyPlan, jobs: Int64): Unit {
        let order = ArrayList<BodyWork>()
        for (item in plan.work) {
            if (!item.serial) { order.add(item) }
        }
        if (order.isEmpty() || !impl.typeManager.CanForkForBody()) { return }
        sort(order, by: { left: BodyWork, right: BodyWork =>
            if (left.owned.size > right.owned.size || (left.owned.size == right.owned.size && left.slot < right.slot)) {
                Ordering.LT
            } else {
                Ordering.GT
            }
        })
        let width = if (order.size < jobs) { order.size } else { jobs }
        let cursor = AtomicInt64(0)
        let queue = TaskQueue(width)
        let results = ArrayList<TaskResult<Unit>>()
        for (ordinal in 0..width) {
            results.add(queue.AddTask<Unit>({ =>
                var workerCtx = ctx.ForkForBodyOverlay()
                var buffer = plan.diagnostics.ForkForBody()
                var worker = NewBodyWorker(UInt64(ordinal), buffer)
                while (true) {
                    let index = cursor.fetchAdd(1)
                    if (index >= order.size) { break }
                    if (!worker.CheckBodyTask(workerCtx, order[index], buffer)) {
                        // A defer may unwind an incomplete overload or inference session.
                        workerCtx = ctx.ForkForBodyOverlay()
                        buffer = plan.diagnostics.ForkForBody()
                        worker = NewBodyWorker(UInt64(ordinal), buffer)
                    }
                }
            }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        for (result in results) { result.get() }
    }

    private func NewBodyWorker(ordinal: UInt64, buffer: DiagnosticEngine): TypeChecker {
        let tm = impl.typeManager.ForkForBodyLight(ordinal)
        tm.enumConstructorsFrozen = true
        return TypeChecker(this, tm, buffer)
    }

    private func CheckBodyTask(ctx: ASTContext, item: BodyWork, buffer: DiagnosticEngine): Bool {
        let restore = SnapshotBody(item.decl) ?? return true
        let trash = ArrayList<(File, Node)>()
        SetBodyTrashBuffer(Some(trash))
        currentBodyOwnedNodes = Some(item.owned)
        currentWorkDecl = Some(item.decl)
        impl.typeManager.BeginBodySlot(item.slot)
        try {
            TypeCheckTopLevelDecl(ctx, item.decl)
        } catch (_: DeferBodyToSerialException) {
            item.restore = Some(restore)
        } finally {
            SetBodyTrashBuffer(None)
            currentBodyOwnedNodes = None
            currentWorkDecl = None
            bodyRootStarted = false
            currentFuncBody = None
        }
        if (item.restore.isSome()) { return false }
        let diags = buffer.TakeBodyEmissions()
        for (diag in diags) {
            if (diag.isRefactor && diag.rKind == DiagKindRefactor.sema_wrong_number_of_arguments) {
                // Rebuild the exact diagnostic only if it survived overload speculation.
                item.restore = Some(restore)
                return false
            }
        }
        item.delta = Some(BodyDelta(diags, trash, ctx.TakeBodyEdits(), impl.typeManager.TakeBodyUsage()))
        return true
    }
}

private func WalkBodyChild<T>(walker: Walker, child: Option<T>): Unit where T <: Node {
    if (let Some(node) <- child) { let _ = walker.WalkNode(node) }
}

// Walker already visits direct clones such as while/try blocks and IfAvailable
// arguments. Add syntax Clone.cj copies that the normal semantic walk can skip.
private func WalkExtraBodyChildren(walker: Walker, node: Node): VisitAction {
    if (let Some(decl) <- (node as Decl)) {
        match (node.astKind) {
            case ASTKind.FUNC_DECL | ASTKind.MACRO_DECL | ASTKind.PRIMARY_CTOR_DECL | ASTKind.PROP_DECL |
                ASTKind.VAR_DECL | ASTKind.CLASS_DECL | ASTKind.STRUCT_DECL | ASTKind.INTERFACE_DECL => ()
            case _ => for (modifier in decl.modifiers) { let _ = walker.WalkNode(modifier) }
        }
        match (node.astKind) {
            case ASTKind.CLASS_DECL | ASTKind.STRUCT_DECL | ASTKind.INTERFACE_DECL | ASTKind.ENUM_DECL |
                ASTKind.EXTEND_DECL | ASTKind.TYPE_ALIAS_DECL | ASTKind.BUILTIN_DECL => ()
            case _ => WalkBodyChild(walker, decl.generic)
        }
    }
    match (node.astKind) {
        case ASTKind.OPTION_TYPE =>
            let option = (node as OptionType).getOrThrow()
            WalkBodyChild(walker, option.desugarType)
            WalkBodyChild(walker, option.componentType)
            return VisitAction.SKIP_CHILDREN
        case ASTKind.CALL_EXPR =>
            let call = (node as CallExpr).getOrThrow()
            if (call.desugarArgs.isSome()) {
                for (arg in call.args) { let _ = walker.WalkNode(arg) }
                for (arg in call.defaultArgs) { let _ = walker.WalkNode(arg) }
            }
        case ASTKind.IF_EXPR =>
            let cond = (node as IfExpr).getOrThrow()
            if (!cond.hasElse) { WalkBodyChild(walker, cond.elseBody) }
        case ASTKind.LIT_CONST_EXPR =>
            let lit = (node as LitConstExpr).getOrThrow()
            if (lit.desugarExpr.isSome()) { WalkBodyChild(walker, lit.siExpr) }
        case ASTKind.RETURN_EXPR =>
            let ret = (node as ReturnExpr).getOrThrow()
            if (ret.desugarExpr.isSome()) { WalkBodyChild(walker, ret.expr) }
        case ASTKind.OPTIONAL_CHAIN_EXPR =>
            let chain = (node as OptionalChainExpr).getOrThrow()
            if (chain.desugarExpr.isSome()) { WalkBodyChild(walker, chain.expr) }
        case ASTKind.SYNCHRONIZED_EXPR =>
            let sync = (node as SynchronizedExpr).getOrThrow()
            if (sync.desugarExpr.isSome()) { WalkBodyChild(walker, sync.body) }
        case ASTKind.TRY_EXPR =>
            let attempt = (node as TryExpr).getOrThrow()
            if (attempt.desugarExpr.isSome()) {
                for (handler in attempt.handlers) {
                    WalkBodyChild(walker, handler.commandPattern)
                    WalkBodyChild(walker, handler.block)
                    WalkBodyChild(walker, handler.desugaredLambda)
                }
            }
        case ASTKind.MATCH_EXPR =>
            let matchExpr = (node as MatchExpr).getOrThrow()
            if (matchExpr.matchMode) {
                for (other in matchExpr.matchCaseOthers) { let _ = walker.WalkNode(other) }
            } else {
                WalkBodyChild(walker, matchExpr.selector)
                for (branch in matchExpr.matchCases) { let _ = walker.WalkNode(branch) }
            }
        case ASTKind.VAR_PATTERN => WalkBodyChild(walker, (node as VarPattern).getOrThrow().desugarExpr)
        case ASTKind.TYPE_PATTERN =>
            let pattern = (node as TypePattern).getOrThrow()
            WalkBodyChild(walker, pattern.desugarExpr)
            WalkBodyChild(walker, pattern.desugarVarPattern)
        case ASTKind.FUNC_PARAM_LIST => WalkBodyChild(walker, (node as FuncParamList).getOrThrow().thisParam)
        case ASTKind.FUNC_PARAM => WalkBodyChild(walker, (node as FuncParam).getOrThrow().initializer)
        case ASTKind.PROP_DECL => WalkBodyChild(walker, (node as PropDecl).getOrThrow().initializer)
        case ASTKind.ENUM_DECL => WalkBodyChild(walker, (node as EnumDecl).getOrThrow().bodyScope)
        case ASTKind.EXTEND_DECL => WalkBodyChild(walker, (node as ExtendDecl).getOrThrow().bodyScope)
        case ASTKind.CLASS_DECL | ASTKind.INTERFACE_DECL =>
            for (decl in (node as ClassLikeDecl).getOrThrow().subDecls) { let _ = walker.WalkNode(decl) }
        case ASTKind.ANNOTATION => WalkBodyChild(walker, (node as Annotation).getOrThrow().condExpr)
        case ASTKind.MACRO_EXPAND_EXPR =>
            let macroExpr = (node as MacroExpandExpr).getOrThrow()
            for (annotation in macroExpr.annotations) { let _ = walker.WalkNode(annotation) }
            for (modifier in macroExpr.modifiers) { let _ = walker.WalkNode(modifier) }
        case _ => ()
    }
    return VisitAction.WALK_CHILDREN
}

private func WalkBodySyntax(root: Node, visit: (Node) -> Unit): Unit {
    let active: Array<Option<Walker>> = [None]
    let walker = Walker(root, localVisits: true, visitPre: { node: Node =>
        visit(node)
        WalkExtraBodyChildren(active[0].getOrThrow(), node)
    })
    active[0] = Some(walker)
    let _ = walker.Walk()
    active[0] = None
}

// Keep the function body, parameter, and generic declaration identities. On
// fallback only the mutable inner block is replaced after all workers join.
private func SnapshotBody(decl: FuncDecl): Option<(ASTContext) -> Unit> {
    let original = decl.funcBody.getOrThrow()
    let originalBlock = original.body.getOrThrow()
    let declAttrs = decl.GetAttrs()
    let bodyAttrs = original.GetAttrs()
    let declTy = decl.GetTy().getOrThrow()
    let bodyTy = original.GetTy().getOrThrow()
    let retType = original.retType
    let retTy = retType.map({ node => node.GetTy().getOrThrow() })
    let captures = original.capturedVars.toArray()
    let captureKind = original.captureKind
    let constructorCall = decl.constructorCall
    let bindings = ArrayList<(Node, Node, Symbol, Option<Decl>)>()
    let attrs = ArrayList<AttributePack>()
    let kinds = ArrayList<UInt8>()
    WalkBodySyntax(originalBlock, { node =>
        attrs.add(node.GetAttrs())
        kinds.add(node.astKindIndex)
    })
    let snapshot = (ASTCloner.Clone(originalBlock, { from: Node, copy: Node =>
        copy.symbol = from.symbol
        if (let Some(symbol) <- from.symbol) { bindings.add((from, copy, symbol, symbol.target)) }
    }) as Block).getOrThrow()
    let copies = ArrayList<Node>(attrs.size)
    WalkBodySyntax(snapshot, { node => copies.add(node) })
    // Leave the original body for serial checking if cloning changed its shape.
    if (copies.size != attrs.size) { return None }
    for (i in 0..copies.size) {
        if (copies[i].astKindIndex != kinds[i]) { return None }
    }
    for (i in 0..copies.size) { copies[i].CopyAttrs(attrs[i]) }
    return Some({ ctx: ASTContext =>
        decl.CopyAttrs(declAttrs)
        original.CopyAttrs(bodyAttrs)
        decl.SetTy(declTy)
        original.SetTy(bodyTy)
        original.retType = retType
        if ((let Some(node) <- retType) && (let Some(ty) <- retTy)) { node.SetTy(ty) }
        original.capturedVars.clear()
        original.capturedVars.add(all: captures)
        original.captureKind = captureKind
        decl.constructorCall = constructorCall
        original.body = Some(snapshot)
        ctx.AssignSubtreeNodeIds(snapshot)
        let restoredDecls = HashMap<Node, Decl>()
        for ((old, replacement, _, _) in bindings) {
            if (let Some(local) <- (replacement as Decl)) { restoredDecls[old] = local }
        }
        for ((old, replacement, symbol, target) in bindings) {
            ctx.RestoreBodyBinding(old, replacement)
            symbol.target = target.map({ value => restoredDecls.get(value) ?? value })
        }
    })
}
