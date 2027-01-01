package cjcj::sema.TypeCheckExpr

import std.collection.*
import std.sort.*
import std.sync.{Condition, Mutex}
import cjcj::ast.*
import cjcj::basic.Diagnostic
import cjcj::basic.DiagnosticEngine
import cjcj::basic.DiagKindRefactor
import cjcj::sema.*
import cjcj::utils.{TaskQueue, TaskResult}

// Node counts are in descending order. The mutex covers both the claim
// and its budget charge, and is released before checking a body.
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
    let scaled = 4 * median * width
    return if (largest > scaled) { largest } else { scaled }
}

private class BodySemaObserver {
    let beforeWorkers: (Package, ASTContext, Array<Int32>) -> Unit
    let beforeApply: (Int64, Int64) -> Unit
    let deferAfterCheck: (FuncDecl) -> Bool

    init(beforeWorkers: (Package, ASTContext, Array<Int32>) -> Unit,
        beforeApply: (Int64, Int64) -> Unit, deferAfterCheck!: (FuncDecl) -> Bool = { _ => false }) {
        this.deferAfterCheck = deferAfterCheck
        this.beforeWorkers = beforeWorkers
        this.beforeApply = beforeApply
    }
}

private let bodySemaObserver = ThreadLocal<BodySemaObserver>()

@When[test]
public func WithBodySemaObserver<T>(run: () -> T, beforeWorkers: (Package, ASTContext, Array<Int32>) -> Unit,
    beforeApply: (Int64, Int64) -> Unit, deferAfterCheck!: (FuncDecl) -> Bool = { _ => false }): T {
    let observer = BodySemaObserver(beforeWorkers, beforeApply, deferAfterCheck: deferAfterCheck)
    let previous = bodySemaObserver.get()
    bodySemaObserver.set(Some(observer))
    try { return run() } finally { bodySemaObserver.set(previous) }
}

internal class BodyWork {
    let decl: FuncDecl
    let slot: Int64
    let preparedBlock: Option<Block>
    var baseId = -1
    var count = 0
    var serial = false
    var delta: Option<BodyTypeckDelta> = None
    var checked: Option<BodyReplay> = None

    init(decl: FuncDecl, slot: Int64, preparedBlock!: Option<Block> = None) {
        this.preparedBlock = preparedBlock
        this.decl = decl
        this.slot = slot
    }
}

internal class BodyReplay {
    let diags: Array<Diagnostic>
    let trashBin: ArrayList<(File, Node)>
    let contextEdits: (ASTContext) -> Unit
    let typeUsage: (TypeManager) -> Unit

    init(diags: Array<Diagnostic>, trashBin: ArrayList<(File, Node)>,
        contextEdits: (ASTContext) -> Unit, typeUsage: (TypeManager) -> Unit) {
        this.diags = diags
        this.trashBin = trashBin
        this.contextEdits = contextEdits
        this.typeUsage = typeUsage
    }
}

internal class PackageBodyPlan {
    let work = ArrayList<BodyWork>()
    var preparingDefaults: Option<FuncDecl> = None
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
    return CanPlanBody(fd, false)
}

private func CanPlanBody(fd: FuncDecl, allowDefaults: Bool): Bool {
    let fb = fd.funcBody ?? return false
    if (fb.body.isNone() || (fb.retType.isNone() && !fd.TestAttr(Attribute.CONSTRUCTOR)) || fd.symbol.isNone() ||
        !Ty.IsTyCorrect(fd.GetTy()) || fd.GetTy().getOrThrow().HasQuestTy() ||
        fd.ownerFunc.isSome() || fd.IsFinalizer() || fd.HasNonEmptyAnnotations() || fd.annotationsArray.isSome() ||
        fd.TestAnyAttr(Attribute.ENUM_CONSTRUCTOR, Attribute.IS_CHECK_VISITED, Attribute.MAIN_ENTRY) ||
        fd.TestAnyAttr(Attribute.IMPORTED, Attribute.IS_BROKEN, Attribute.HAS_BROKEN) ||
        IsExternalForeign(fd) || fd.TestAttr(Attribute.C) ||
        fb.TestAttr(Attribute.IS_BROKEN)) {
        return false
    }
    for (params in fb.paramLists) {
        for (param in params.params) {
            // Annotation checking can consume its syntax before a worker defers.
            if (param.HasNonEmptyAnnotations()) { return false }
            if ((!allowDefaults && param.assignment.isSome()) || !Ty.IsTyCorrect(param.GetTy())) { return false }
        }
    }
    return true
}

// Assign each body one source-ordered interval. A hole or a shared node
// makes the affected root ineligible for a worker.
internal func FindBodyOwners(ctx: ASTContext, pkg: Package, work: ArrayList<BodyWork>): (Array<Int32>, Array<Node>) {
    if (work.isEmpty()) { return ([], []) }
    let nodes = Array<Node>(ctx.GetAssignedNodeCount(), repeat: pkg)
    let ownerSlotByNodeId = Array<Int32>(nodes.size, repeat: PackageSemaTable.SERIAL_SLOT)
    for (item in work) {
        if (item.preparedBlock.isNone() && !CanScheduleBody(item.decl)) {
            item.serial = true
            continue
        }
        let slot = Int32(item.slot)
        let root: Node = if (let Some(block) <- item.preparedBlock) { block } else { item.decl }
        WalkBodySyntax(root, { node: Node =>
            let id = ctx.GetNodeId(node).raw
            if (id == NodeId.INVALID.raw) {
                item.serial = true
                return VisitAction.WALK_CHILDREN
            }
            let index = Int64(id)
            let previous = ownerSlotByNodeId[index]
            if (previous == slot) { return VisitAction.WALK_CHILDREN }
            if (previous >= 0) {
                work[Int64(previous)].serial = true
                item.serial = true
            } else {
                nodes[index] = node
                ownerSlotByNodeId[index] = slot
            }
            if (item.baseId < 0) { item.baseId = index }
            if (index != item.baseId + item.count || node.IsMacroCallNode() || node.curMacroCall.isSome() ||
                node.IsNominalDecl() || node is Annotation || node.TestAttr(Attribute.IS_BROKEN) ||
                ctx.HasTargetTy(node) || ctx.typeCheckCache.contains(node)) {
                item.serial = true
            }
            item.count++
            VisitAction.WALK_CHILDREN
        }, localVisits: false)
    }
    // Each candidate walk above covers its entire subtree, including shared
    // syntax. Fill the rest of the ID layout without descending into it again.
    WalkBodySyntax(pkg, { node: Node =>
        let id = ctx.GetNodeId(node).raw
        if (id == NodeId.INVALID.raw || ownerSlotByNodeId[Int64(id)] >= 0) { return VisitAction.SKIP_CHILDREN }
        nodes[Int64(id)] = node
        VisitAction.WALK_CHILDREN
    }, localVisits: false)
    for (id in 0..ownerSlotByNodeId.size) {
        let slot = ownerSlotByNodeId[id]
        if (slot >= 0 && work[Int64(slot)].serial) { ownerSlotByNodeId[id] = PackageSemaTable.SERIAL_SLOT }
    }
    return (ownerSlotByNodeId, nodes)
}

extend TypeChecker {
    // Reuse the function index queried by PreCheckFuncRedefinition. Freeze
    // signatures before scheduling so candidate filtering sees the same types.
    private func FreezePackageFuncParams(ctx: ASTContext): Unit {
        for (sym in impl.GetSymsByASTKind(ctx, ASTKind.FUNC_DECL)) {
            if ((let Some(node) <- sym.node) && (let Some(fd) <- (node as FuncDecl)) &&
                !fd.TestAttr(Attribute.IMPORTED) && (let Some(body) <- fd.funcBody)) {
                for (paramList in body.paramLists) {
                    for (param in paramList.params) { InitializeFuncParamTy(param) }
                }
            }
        }
    }

    internal func CheckPackageBodies(ctx: ASTContext, pkg: Package, decls: ArrayList<Decl>): Unit {
        let jobs = impl.ci.map({ ci => Int64(ci.globalOptions.GetJobs()) }) ?? 1
        if (jobs <= 1 || decls.isEmpty() || impl.importManager.isNone() || impl.ci.isNone() ||
            impl.ci.getOrThrow().sourcePackages.size > 1 || pkg.TestAttr(Attribute.IMPORTED) ||
            !impl.typeManager.CanForkForBody() || !impl.diag.getOrThrow().GetEnableDiagnose() ||
            impl.diag.getOrThrow().IsCheckRangeErrorCodeRatherICE()) {
            if (!pkg.TestAttr(Attribute.IMPORTED)) { ctx.AssignPackageNodeIds(pkg) }
            for (decl in decls) { TypeCheckTopLevelDecl(ctx, decl) }
            impl.CheckPendingConstructorCalls()
            return
        }

        let plan = PackageBodyPlan(impl.diag.getOrThrow())
        let planner = TypeChecker(this, impl.typeManager, plan.buffer)
        planner.bodyPlan = Some(plan)
        SetBodyTrashBuffer(Some(plan.trashBin))
        try {
            planner.PreparePackageEnumLookups(ctx, pkg)
            FreezePackageFuncParams(ctx)
            for (decl in decls) {
                if (!planner.ScheduleBody(ctx, decl)) {
                    planner.TypeCheckTopLevelDecl(ctx, decl)
                }
            }
            planner.AfterPackageBodies({ => planner.impl.CheckPendingConstructorCalls() })
            plan.FlushDiagnostics()
        } finally {
            SetBodyTrashBuffer(None)
        }
        // The planner may attach constructor return types and other syntax.
        // Seed IDs after it has finished so those nodes are inside the slice.
        ctx.AssignPackageNodeIds(pkg)
        let (ownerSlotByNodeId, nodes) = FindBodyOwners(ctx, pkg, plan.work)
        let observer = bodySemaObserver.get()
        if (let Some(probe) <- observer) { probe.beforeWorkers(pkg, ctx, ownerSlotByNodeId) }
        if (!nodes.isEmpty()) {
            let table = ctx.AttachPackageSemaTable(nodes, ownerSlotByNodeId, Int32(plan.work.size))
            RunPackageBodyWorkers(ctx, plan, table, nodes, ownerSlotByNodeId, jobs,
                observer.map { probe => probe.deferAfterCheck })
        }
        if (let Some(probe) <- observer) {
            var checked = 0
            var deferred = 0
            for (item in plan.work) {
                if (item.checked.isSome()) {
                    checked++
                } else if (!item.serial) {
                    deferred++
                }
            }
            probe.beforeApply(checked, deferred)
        }
        // Persistent facts are visible after join. Publish the remaining syntax
        // edits before replaying diagnostics, context edits and serial bodies.
        for (item in plan.work) {
            if (let Some(delta) <- item.delta) {
                delta.ApplyToAST()
                item.delta = None
            }
        }
        for (action in plan.replay) { action() }
        if (!nodes.isEmpty()) {
            ctx.DetachPackageSemaTable(nodes)
        }
    }

    internal func ScheduleBody(ctx: ASTContext, decl: Decl, member!: Bool = false): Bool {
        let plan = bodyPlan ?? return false
        if (currentFuncBody.isSome()) { return false }
        let fd = (decl as FuncDecl) ?? return false
        if (!CanScheduleBody(fd)) {
            // Callers clone default arguments. Publish their checked syntax and
            // generated helpers serially, then schedule only the executable block.
            if (!fd.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.OPERATOR, Attribute.ARKTS_HAS_THIS) &&
                CanPlanBody(fd, true)) {
                plan.preparingDefaults = Some(fd)
                try {
                    if (member) {
                        let _ = SynthesizeDecl(ctx, fd)
                    } else {
                        TypeCheckTopLevelDecl(ctx, fd)
                    }
                } finally {
                    plan.preparingDefaults = None
                }
                return true
            }
            // Leave inferred returns unresolved so an earlier caller can trigger
            // synthesis and its diagnostics at the call site during serial replay.
            if (!plan.work.isEmpty() && (let Some(body) <- fd.funcBody) && body.body.isSome() &&
                body.retType.isNone() && !fd.TestAttr(Attribute.CONSTRUCTOR) && NeedSynOnUsed(fd)) {
                AfterPackageBodies({ => TypeCheckTopLevelDecl(ctx, fd) })
                return true
            }
            return false
        }
        if (fd.TestAttr(Attribute.CONSTRUCTOR)) { PrepareParallelConstructor(fd) }
        EnqueueBody(ctx, plan, BodyWork(fd, plan.work.size))
        return true
    }

    internal func SchedulePreparedBlock(ctx: ASTContext, fb: FuncBody): Bool {
        let plan = bodyPlan ?? return false
        let fd = plan.preparingDefaults ?? return false
        if (!refEq(fd.funcBody.getOrThrow(), fb) || !impl.typeManager.CanForkForBody() ||
            !Ty.IsTyCorrect(fb.GetTy()) || fb.GetTy().getOrThrow().HasQuestTy() ||
            !Ty.IsTyCorrect(fb.retType.getOrThrow().GetTy()) ||
            fb.retType.getOrThrow().GetTy().getOrThrow().HasQuestTy()) { return false }
        EnqueueBody(ctx, plan, BodyWork(fd, plan.work.size, preparedBlock: fb.body))
        return true
    }

    private func EnqueueBody(ctx: ASTContext, plan: PackageBodyPlan, item: BodyWork): Unit {
        plan.work.add(item)
        plan.AddReplay({ =>
            if (let Some(replay) <- item.checked) {
                item.decl.EnableAttr(Attribute.IS_CHECK_VISITED)
                replay.contextEdits(ctx)
                item.checked = None
                for ((file, node) in replay.trashBin) { AddToFileTrash(file, node) }
                replay.typeUsage(impl.typeManager)
                for (diag in replay.diags) { plan.diagnostics.HandleDiagnostic(diag) }
            } else {
                let buffer = impl.diag.getOrThrow()
                CheckPlannedBody(ctx, item)
                for (diag in buffer.TakeBodyEmissions()) { plan.diagnostics.HandleDiagnostic(diag) }
            }
        })
    }

    private func CheckPlannedBody(ctx: ASTContext, item: BodyWork): Unit {
        if (item.preparedBlock.isNone()) {
            TypeCheckTopLevelDecl(ctx, item.decl)
            return
        }
        let scope = BeginTyVarScope(impl.typeManager)
        let previous = currentFuncBody
        let fb = item.decl.funcBody.getOrThrow()
        currentFuncBody = Some(fb)
        try {
            let _ = CheckBodyRetType(ctx, fb)
        } finally {
            currentFuncBody = previous
            EndTyVarScope(scope)
        }
    }

    internal func SynthesizeBodyMember(ctx: ASTContext, decl: Decl): Ty {
        if (ScheduleBody(ctx, decl, member: true)) { return tyOrInvalid(decl) }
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

    private func RunPackageBodyWorkers(ctx: ASTContext, plan: PackageBodyPlan, table: PackageSemaTable,
        nodes: Array<Node>, ownerSlotByNodeId: Array<Int32>, jobs: Int64,
        deferAfterCheck: Option<(FuncDecl) -> Bool>): Unit {
        let order = ArrayList<BodyWork>()
        for (item in plan.work) {
            if (!item.serial) { order.add(item) }
        }
        if (order.isEmpty() || !impl.typeManager.CanForkForBody()) { return }
        sort(order, by: { left: BodyWork, right: BodyWork =>
            if (left.count > right.count || (left.count == right.count && left.slot < right.slot)) {
                Ordering.LT
            } else {
                Ordering.GT
            }
        })
        let cappedJobs = if (jobs > 24) { 24 } else { jobs }
        let width = if (order.size < cappedJobs) { order.size } else { cappedJobs }
        let sizes = Array<Int64>(order.size, { index => order[index].count })
        let median = sizes[sizes.size / 2]
        let budget = GetBodyNodeBudget(sizes[0], median, width)
        let scheduler = BodyNodeBudget(sizes, budget, width)
        let queue = TaskQueue(width)
        let results = ArrayList<TaskResult<Unit>>()
        for (ordinal in 0..width) {
            results.add(queue.AddTask<Unit>({ =>
                var workerCtx = ctx.ForkForBodyOverlay()
                var buffer = plan.diagnostics.ForkForBody()
                var worker = NewBodyWorker(UInt64(ordinal), buffer)
                let walkerScratch = BodyWalkerScratch()
                while (let Some(index) <- scheduler.Claim()) {
                    var checked = false
                    try {
                        let item = order[index]
                        let slot = Int32(item.slot)
                        try (guard = table.BeginSlotWrite(slot)) {
                            try {
                                checked = worker.CheckBodyTask(workerCtx, item, ownerSlotByNodeId, buffer,
                                    walkerScratch, deferAfterCheck)
                            } finally {
                                if (!checked) {
                                    table.ClearRange(slot, item.baseId, item.count, nodes, nodeOffset: item.baseId)
                                }
                            }
                        }
                    } finally {
                        scheduler.Release(index)
                    }
                    if (!checked) {
                        // A defer may unwind an incomplete overload or inference session;
                        // allocate a fresh worker so zero state can leak across bodies.
                        worker.impl.typeManager.ReleaseWorkerCaches()
                        workerCtx.ReleaseTypeCheckCache()
                        workerCtx.searcher.InvalidateCache()
                        workerCtx = ctx.ForkForBodyOverlay()
                        buffer = plan.diagnostics.ForkForBody()
                        worker = NewBodyWorker(UInt64(ordinal), buffer)
                    } else {
                        workerCtx.searcher.TrimCacheIfLarge(limit: 256)
                    }
                }
                worker.impl.typeManager.ReleaseWorkerCaches()
                workerCtx.ReleaseTypeCheckCache()
                workerCtx.searcher.InvalidateCache()
            }))
        }
        table.RunBodyWorkers({ =>
            queue.RunAndWaitForAllTasksCompleted()
            for (result in results) { result.get() }
        })
    }

    private func NewBodyWorker(ordinal: UInt64, buffer: DiagnosticEngine): TypeChecker {
        let tm = impl.typeManager.ForkForBodyLight(ordinal)
        tm.enumConstructorsFrozen = true
        return TypeChecker(this, tm, buffer)
    }

    private func CheckBodyTask(ctx: ASTContext, item: BodyWork, ownerSlotByNodeId: Array<Int32>,
        buffer: DiagnosticEngine, walkerScratch: BodyWalkerScratch,
        deferAfterCheck: Option<(FuncDecl) -> Bool>): Bool {
        let ast = BodyTypeckResults(item.decl, item.baseId, item.count, Int32(item.slot), ownerSlotByNodeId,
            walkerScratch: walkerScratch)
        let trash = ArrayList<(File, Node)>()
        SetBodyTrashBuffer(Some(trash))
        currentBodyResults = Some(ast)
        currentWorkDecl = Some(item.decl)
        impl.typeManager.BeginBodySlot(item.slot)
        try {
            ast.Run<Unit>({ => CheckPlannedBody(ctx, item) })
        } catch (_: DeferBodyToSerialException | ForeignBodyWriteException | BodySemaCloneException) {
            return false
        } finally {
            SetBodyTrashBuffer(None)
            currentBodyResults = None
            currentWorkDecl = None
            bodyRootStarted = false
            currentFuncBody = None
        }
        let diags = buffer.TakeBodyEmissions()
        for (diag in diags) {
            if (diag.isRefactor && diag.rKind == DiagKindRefactor.sema_wrong_number_of_arguments) {
                // Rebuild the exact diagnostic only if it survived overload speculation.
                return false
            }
        }
        if (let Some(deferBody) <- deferAfterCheck) {
            if (deferBody(item.decl)) { return false }
        }
        item.delta = ast.SealColdEdits()
        item.checked = Some(BodyReplay(diags, trash, ctx.TakeBodyEdits(replayTypeCheckCache: false), impl.typeManager.TakeBodyUsage()))
        return true
    }
}
