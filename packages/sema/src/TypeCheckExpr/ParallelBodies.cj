package cjcj::sema.TypeCheckExpr

import std.collection.*
import std.convert.*
import std.env.getVariable
import std.sort.*
import std.sync.{Condition, Mutex}
import cjcj::ast.*
import cjcj::basic.Diagnostic
import cjcj::basic.DiagnosticEngine
import cjcj::basic.DiagKindRefactor
import cjcj::sema.*
import cjcj::utils.{TaskQueue, TaskResult}

// Node counts are in descending order. The mutex covers both the claim
// and its budget charge, and is released before cloning or checking a body.
protected class BodyNodeBudget {
    private let sizes: Array<Int64>
    private let budget: Int64
    private let smallBodyLimit: Int64
    private let mutex = Mutex()
    private let completed: Condition
    private var head: Int64 = 0
    private var tail: Int64
    private var inFlightNodes: Int64 = 0

    protected init(sizes: Array<Int64>, budget: Int64, width: Int64) {
        this.sizes = sizes
        this.budget = budget
        smallBodyLimit = budget / width
        tail = sizes.size - 1
        synchronized(mutex) { completed = mutex.condition() }
    }

    protected func Claim(): Option<Int64> {
        synchronized(mutex) {
            while (head <= tail) {
                let remaining = budget - inFlightNodes
                if (inFlightNodes == 0 || sizes[head] <= remaining) {
                    let index = head
                    head++
                    inFlightNodes += sizes[index]
                    return Some(index)
                }
                // Give idle workers cheap tail work even when a single
                // oversized body fills the budget. Larger tail bodies wait.
                if (sizes[tail] <= remaining || sizes[tail] <= smallBodyLimit) {
                    let index = tail
                    tail--
                    inFlightNodes += sizes[index]
                    return Some(index)
                }
                completed.wait()
            }
            return None
        }
    }

    protected func Release(index: Int64): Unit {
        synchronized(mutex) {
            inFlightNodes -= sizes[index]
            completed.notifyAll()
        }
    }
}

private func GetBodyNodeBudget(largest: Int64, median: Int64, width: Int64): Int64 {
    let setting = getVariable("CJCJ_PAR_SEMA_NODE_BUDGET") ?? ""
    if (!setting.isEmpty()) {
        let nodes = try { Int64.parse(setting) } catch (_: IllegalArgumentException) { 0 }
        if (nodes > 0) { return nodes }
    }
    let scaled = 4 * median * width
    return if (largest > scaled) { largest } else { scaled }
}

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
        fd.ownerFunc.isSome() || fd.IsFinalizer() || fd.HasNonEmptyAnnotations() || fd.annotationsArray.isSome() ||
        fd.TestAnyAttr(Attribute.ENUM_CONSTRUCTOR, Attribute.IS_CHECK_VISITED, Attribute.MAIN_ENTRY) ||
        fd.TestAnyAttr(Attribute.IMPORTED, Attribute.IS_BROKEN, Attribute.HAS_BROKEN) ||
        fd.TestAnyAttr(Attribute.FOREIGN, Attribute.C) ||
        fb.TestAttr(Attribute.IS_BROKEN)) {
        return false
    }
    for (params in fb.paramLists) {
        for (param in params.params) {
            // Annotation checking can consume its syntax before a worker defers.
            if (param.HasNonEmptyAnnotations()) { return false }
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
            VisitAction.WALK_CHILDREN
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
        let sizes = Array<Int64>(order.size, { index => order[index].owned.size })
        let median = sizes[sizes.size / 2]
        let budget = GetBodyNodeBudget(sizes[0], median, width)
        let scheduler = BodyNodeBudget(sizes, budget, width)
        if (getVariable("CJCJ_TRACE_PAR_SEMA") == Some("1")) {
            eprintln("parallel_sema largest_body_nodes=${sizes[0]} median_body_nodes=${median} node_budget=${budget} width=${width}")
        }
        let queue = TaskQueue(width)
        let results = ArrayList<TaskResult<Unit>>()
        for (ordinal in 0..width) {
            results.add(queue.AddTask<Unit>({ =>
                var workerCtx = ctx.ForkForBodyOverlay()
                var buffer = plan.diagnostics.ForkForBody()
                var worker = NewBodyWorker(UInt64(ordinal), buffer)
                while (let Some(index) <- scheduler.Claim()) {
                    let checked = try {
                        worker.CheckBodyTask(workerCtx, order[index], buffer)
                    } finally {
                        scheduler.Release(index)
                    }
                    if (!checked) {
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
        // Only serial fallback retains the snapshot closure. The successful
        // delta carries the worker's edits and never captures restore.
        item.delta = Some(BodyDelta(diags, trash, ctx.TakeBodyEdits(), impl.typeManager.TakeBodyUsage()))
        return true
    }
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
        VisitAction.WALK_CHILDREN
    })
    let snapshot = (ASTCloner.Clone(originalBlock, { from: Node, copy: Node =>
        copy.symbol = from.symbol
        if (let Some(symbol) <- from.symbol) { bindings.add((from, copy, symbol, symbol.target)) }
    }) as Block).getOrThrow()
    let copies = ArrayList<Node>(attrs.size)
    WalkBodySyntax(snapshot, { node =>
        copies.add(node)
        VisitAction.WALK_CHILDREN
    })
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
        ctx.AssignOwnedSubtreeNodeIds(original)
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
