package cjcj::chir

import std.collection.*
import std.sync.Mutex
import std.sort.*
import cjcj::basic.DiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine

private struct ConstraintExpressionKey <: Hashable & Equatable<ConstraintExpressionKey> {
    private let owner: Int64
    private let expression: Int64

    init(fn: Function, expr: Expression, arenaExpr: Option<ExprId>) {
        // The function declaration is shared by the owner and every inline importer.
        if (let Some(id) <- arenaExpr) {
            owner = fn.nodeId
            expression = Int64(id)
        } else {
            owner = 0
            expression = expr.nodeId
        }
    }

    public operator func ==(other: ConstraintExpressionKey): Bool {
        return owner == other.owner && expression == other.expression
    }

    public func hashCode(): Int64 { return owner.hashCode() ^ expression.hashCode() }
}

private class ConstraintReport {
    public let fn: Function
    public let root: Function
    public let expr: Option<Expression>
    public let operation: String
    public let arenaExpr: Option<ExprId>

    public init(fn: Function, root: Function, expr: Option<Expression>, operation: String, arenaExpr: Option<ExprId>) {
        this.fn = fn
        this.root = root
        this.expr = expr
        this.operation = operation
        this.arenaExpr = arenaExpr
    }
}

private func CompareConstraintReport(left: ConstraintReport, right: ConstraintReport): Ordering {
    let leftFn = left.fn.GetIdentifier()
    let rightFn = right.fn.GetIdentifier()
    if (leftFn < rightFn) { return Ordering.LT }
    if (leftFn > rightFn) { return Ordering.GT }
    let leftPos = if (let Some(expr) <- left.expr) { GetDebugPos(expr)[1].begin } else { GetDebugPos(left.fn)[1].begin }
    let rightPos = if (let Some(expr) <- right.expr) { GetDebugPos(expr)[1].begin } else { GetDebugPos(right.fn)[1].begin }
    if (leftPos.fileID < rightPos.fileID) { return Ordering.LT }
    if (leftPos.fileID > rightPos.fileID) { return Ordering.GT }
    if (leftPos.line < rightPos.line) { return Ordering.LT }
    if (leftPos.line > rightPos.line) { return Ordering.GT }
    if (leftPos.column < rightPos.column) { return Ordering.LT }
    if (leftPos.column > rightPos.column) { return Ordering.GT }
    if (left.operation < right.operation) { return Ordering.LT }
    if (left.operation > right.operation) { return Ordering.GT }
    return Ordering.EQ
}

public class NoHeapAllocChecker {
    private let diag: BasicDiagnosticEngine
    private let constrainedRoots: HashMap<Int64, Function> = HashMap<Int64, Function>()
    private let paths: HashMap<Int64, String> = HashMap<Int64, String>()
    private let visited: HashSet<Int64> = HashSet<Int64>()
    private let reportedExpressions = HashSet<ConstraintExpressionKey>()
    private let reportedFunctions: HashSet<Int64> = HashSet<Int64>()
    // Module generation workers report concurrently; constrainedRoots and paths are frozen by RunOnPackage.
    private let reportMutex: Mutex = Mutex()
    private var deferReports: Bool = false
    private let pendingReports: ArrayList<ConstraintReport> = ArrayList<ConstraintReport>()

    public init(diag: BasicDiagnosticEngine) {
        this.diag = diag
    }

    public func RunOnPackage(pkg: Package): Unit {
        constrainedRoots.clear()
        paths.clear()
        reportedExpressions.clear()
        reportedFunctions.clear()
        var hasNoHeapAlloc = false
        for (fn in pkg.GetGlobalFuncsWithBody()) {
            if (fn.TestAttr(Attribute.NO_HEAP_ALLOC)) {
                hasNoHeapAlloc = true
                break
            }
        }
        if (!hasNoHeapAlloc) {
            return
        }
        let callGraph = CallGraph(pkg)
        for (root in callGraph.GetFunctionNodes()) {
            if (let Some(fn) <- root.GetFunction()) {
                if (fn.TestAttr(Attribute.NO_HEAP_ALLOC)) {
                    CheckStaticCallClosure(root)
                }
            }
        }
    }

    private func CheckStaticCallClosure(root: CallGraphNode): Unit {
        visited.clear()
        let rootFn = root.GetFunction().getOrThrow()
        VisitCallGraphNode(rootFn, root, FunctionName(rootFn))
    }

    private func VisitCallGraphNode(root: Function, node: CallGraphNode, path: String): Unit {
        if (visited.contains(node.id)) {
            return
        }
        visited.add(node.id)
        if (let Some(nodeFn) <- node.GetFunction()) {
            if (!constrainedRoots.contains(nodeFn.nodeId)) {
                constrainedRoots[nodeFn.nodeId] = root
                paths[nodeFn.nodeId] = path
            }
        }
        for (edge in node.GetCalledEdges()) {
            if (edge.GetKind() != CallGraphEdgeKind.DIRECT) {
                continue
            }
            let child = edge.GetNode()
            if (let Some(childFn) <- child.GetFunction()) {
                VisitCallGraphNode(root, child, path + " -> " + FunctionName(childFn))
            }
        }
    }

    public func CheckFunction(fn: Function, expr: Option<Expression>, operation: String,
        arenaExpr!: Option<ExprId> = None): Unit {
        synchronized(reportMutex) {
            if (let Some(root) <- constrainedRoots.get(fn.nodeId)) {
                if (deferReports) { pendingReports.add(ConstraintReport(fn, root, expr, operation, arenaExpr)) }
                else { ReportFunction(fn, root, expr, operation, arenaExpr) }
            }
        }
    }

    // The driver opens/closes this phase only outside the worker lifetime. Unit callers retain
    // immediate reporting; both serial and parallel codegen use the same deterministic flush.
    public func BeginDeferredReports(): Unit {
        deferReports = true
        pendingReports.clear()
    }

    public func FlushDeferredReports(): Unit {
        deferReports = false
        try {
            sort(pendingReports, by: CompareConstraintReport, stable: true)
            for (report in pendingReports) {
                ReportFunction(report.fn, report.root, report.expr, report.operation, report.arenaExpr)
            }
        } finally {
            pendingReports.clear()
        }
    }

    private func ReportFunction(fn: Function, root: Function, expr: Option<Expression>, operation: String,
        arenaExpr: Option<ExprId>): Unit {
        var reportPos = GetDebugPos(fn)
        if (let Some(currentExpr) <- expr) {
            if (!reportedExpressions.add(ConstraintExpressionKey(fn, currentExpr, arenaExpr))) { return }
            let exprPos = GetDebugPos(currentExpr)
            if (exprPos[0]) {
                reportPos = exprPos
            }
        } else {
            if (reportedFunctions.contains(fn.nodeId)) {
                return
            }
            reportedFunctions.add(fn.nodeId)
        }
        let fnPos = GetDebugPos(fn)
        let rootPos = GetDebugPos(root)
        let reportRange = if (reportPos[0]) { reportPos[1] } else { fnPos[1] }
        let builder = diag.DiagnoseRefactor(DiagKindRefactor.chir_annotation_not_applicable,
            reportRange,
            arguments: ["NoHeapAlloc", "static call closure emitted heap allocation '" + operation + "'"])
        builder.AddNote(if (rootPos[0]) { rootPos[1] } else { reportRange },
            "@NoHeapAlloc root is '" + FunctionName(root) + "'")
        builder.AddNote(if (fnPos[0]) { fnPos[1] } else { reportRange },
            "static call path: " + (paths.get(fn.nodeId) ?? FunctionName(fn)))
        builder.Emit()
    }
}

public class NoWriteBarrierRecChecker {
    private let diag: BasicDiagnosticEngine
    private let constrainedRoots: HashMap<Int64, Function> = HashMap<Int64, Function>()
    private let paths: HashMap<Int64, String> = HashMap<Int64, String>()
    private let visited: HashSet<Int64> = HashSet<Int64>()
    private let active: HashSet<Int64> = HashSet<Int64>()
    private let cycles: ArrayList<String> = ArrayList<String>()
    private let reportedExpressions = HashSet<ConstraintExpressionKey>()
    private let reportedFunctions: HashSet<Int64> = HashSet<Int64>()
    // Module generation workers report concurrently; constrainedRoots and paths are frozen by RunOnPackage.
    private let reportMutex: Mutex = Mutex()
    private var deferReports: Bool = false
    private let pendingReports: ArrayList<ConstraintReport> = ArrayList<ConstraintReport>()

    public init(diag: BasicDiagnosticEngine) {
        this.diag = diag
    }

    public func RunOnPackage(pkg: Package): Unit {
        constrainedRoots.clear()
        paths.clear()
        cycles.clear()
        reportedExpressions.clear()
        reportedFunctions.clear()
        var hasNoWriteBarrier = false
        for (fn in pkg.GetGlobalFuncsWithBody()) {
            if (fn.TestAttr(Attribute.NO_WRITE_BARRIER) || fn.TestAttr(Attribute.NO_WRITE_BARRIER_REC)) {
                hasNoWriteBarrier = true
                break
            }
        }
        if (!hasNoWriteBarrier) {
            return
        }
        let callGraph = CallGraph(pkg)
        for (root in callGraph.GetFunctionNodes()) {
            if (let Some(fn) <- root.GetFunction()) {
                if (fn.TestAttr(Attribute.NO_WRITE_BARRIER_REC)) {
                    CheckStaticCallClosure(root)
                } else if (fn.TestAttr(Attribute.NO_WRITE_BARRIER)) {
                    constrainedRoots[fn.nodeId] = fn
                    paths[fn.nodeId] = FunctionName(fn)
                }
            }
        }
    }

    private func CheckStaticCallClosure(root: CallGraphNode): Unit {
        visited.clear()
        active.clear()
        let rootFn = root.GetFunction().getOrThrow()
        VisitCallGraphNode(rootFn, root, FunctionName(rootFn))
    }

    private func VisitCallGraphNode(root: Function, node: CallGraphNode, path: String): Unit {
        if (visited.contains(node.id)) {
            return
        }
        visited.add(node.id)
        active.add(node.id)
        if (let Some(nodeFn) <- node.GetFunction()) {
            if (!constrainedRoots.contains(nodeFn.nodeId)) {
                constrainedRoots[nodeFn.nodeId] = root
                paths[nodeFn.nodeId] = path
            }
        }
        for (edge in node.GetCalledEdges()) {
            if (edge.GetKind() != CallGraphEdgeKind.DIRECT) {
                continue
            }
            let child = edge.GetNode()
            if (let Some(childFn) <- child.GetFunction()) {
                let childPath = path + " -> " + FunctionName(childFn)
                if (active.contains(child.id)) {
                    if (!cycles.contains(childPath)) {
                        cycles.add(childPath)
                    }
                } else {
                    VisitCallGraphNode(root, child, childPath)
                }
            }
        }
        active.remove(node.id)
    }

    public func CheckFunction(fn: Function, expr: Option<Expression>, arenaExpr!: Option<ExprId> = None): Unit {
        synchronized(reportMutex) {
            if (let Some(root) <- constrainedRoots.get(fn.nodeId)) {
                if (deferReports) {
                    let operation = if (let Some(e) <- expr) { ExprKindName(e.GetExprKind()) } else { "codegen-generated" }
                    pendingReports.add(ConstraintReport(fn, root, expr, operation, arenaExpr))
                } else { ReportFunction(fn, root, expr, arenaExpr) }
            }
        }
    }

    // The driver opens/closes this phase only outside the worker lifetime. Unit callers retain
    // immediate reporting; both serial and parallel codegen use the same deterministic flush.
    public func BeginDeferredReports(): Unit {
        deferReports = true
        pendingReports.clear()
    }

    public func FlushDeferredReports(): Unit {
        deferReports = false
        try {
            sort(pendingReports, by: CompareConstraintReport, stable: true)
            for (report in pendingReports) { ReportFunction(report.fn, report.root, report.expr, report.arenaExpr) }
        } finally {
            pendingReports.clear()
        }
    }

    private func ReportFunction(fn: Function, root: Function, expr: Option<Expression>,
        arenaExpr: Option<ExprId>): Unit {
        var operation = "codegen-generated"
        var reportPos = GetDebugPos(fn)
        if (let Some(currentExpr) <- expr) {
            if (!reportedExpressions.add(ConstraintExpressionKey(fn, currentExpr, arenaExpr))) { return }
            operation = ExprKindName(currentExpr.GetExprKind())
            let exprPos = GetDebugPos(currentExpr)
            if (exprPos[0]) {
                reportPos = exprPos
            }
        } else {
            if (reportedFunctions.contains(fn.nodeId)) {
                return
            }
            reportedFunctions.add(fn.nodeId)
        }
        let fnPos = GetDebugPos(fn)
        let rootPos = GetDebugPos(root)
        let annotationName = if (root.TestAttr(Attribute.NO_WRITE_BARRIER_REC)) {
            "NoWriteBarrierRec"
        } else {
            "NoWriteBarrier"
        }
        let reportRange = if (reportPos[0]) { reportPos[1] } else { fnPos[1] }
        let builder = diag.DiagnoseRefactor(DiagKindRefactor.chir_annotation_not_applicable,
            reportRange,
            arguments: [annotationName, "static call closure emitted write barrier while lowering '" +
                operation + "'"])
        builder.AddNote(if (rootPos[0]) { rootPos[1] } else { reportRange },
            "@" + annotationName + " root is '" + FunctionName(root) + "'")
        builder.AddNote(if (fnPos[0]) { fnPos[1] } else { reportRange },
            "static call path: " + (paths.get(fn.nodeId) ?? FunctionName(fn)))
        for (cycle in cycles) {
            builder.AddNote("recursive static-call cycle: " + cycle)
        }
        builder.Emit()
    }
}

private func FunctionName(fn: Function): String {
    return if (fn.GetSrcCodeIdentifier().isEmpty()) { fn.GetIdentifier() } else { fn.GetSrcCodeIdentifier() }
}
