package cjcj::chir

import std.collection.*
import std.sort.sort
import std.sync.Mutex
import cjcj::basic.DiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine

private func ArenaConstraintName(types: ChirTypeReader, fn: FuncId): String {
    let row = types.ReadFunction(fn)
    if (row.sourceName != ARENA_INVALID_ID) {
        let name = types.ReadString(row.sourceName)
        if (!name.isEmpty()) { return name }
    }
    return types.ReadString(row.name)
}

private class ArenaStaticCallConstraints {
    private let diag: BasicDiagnosticEngine
    private var pkg: Option<ChirArenaPackage> = None
    private let roots = HashMap<FuncId, (FuncId, String)>()
    private let edges = HashMap<FuncId, ArrayList<FuncId>>()
    private let cycles = ArrayList<String>()
    private let reported = HashMap<FuncId, HashSet<ExprId>>()
    private let reportMutex = Mutex()
    private let pending = ArrayList<(FuncId, Option<ExprId>, String)>()
    private var deferred = false
    private let recursiveAttr: Attribute
    private let writeBarrier: Bool

    init(diag: BasicDiagnosticEngine, recursiveAttr: Attribute, writeBarrier: Bool) {
        this.diag = diag
        this.recursiveAttr = recursiveAttr
        this.writeBarrier = writeBarrier
    }

    func RunOnPackage(pkg: ChirArenaPackage): Unit {
        this.pkg = Some(pkg)
        roots.clear()
        edges.clear()
        cycles.clear()
        reported.clear()
        let bodies = ArenaBodies(pkg)
        let types = pkg.typeArena
        let recursive = ArenaAttr(recursiveAttr)
        let local = if (writeBarrier) { ArenaAttr(Attribute.NO_WRITE_BARRIER) } else { 0u64 }
        if (!bodies.any({ body => (types.ReadFunction(body.FunctionId()).attrHigh & (recursive | local)) != 0 })) {
            return
        }
        for (body in bodies) {
            let id = body.FunctionId()
            let attrs = types.ReadFunction(id).attrHigh
            if ((attrs & recursive) != 0) {
                Visit(pkg, id, id, ArenaConstraintName(types, id), HashSet<FuncId>(), HashSet<FuncId>())
            } else if ((attrs & local) != 0) {
                roots[id] = (id, ArenaConstraintName(types, id))
            }
        }
    }

    private func DirectCallees(pkg: ChirArenaPackage, id: FuncId): ArrayList<FuncId> {
        if (let Some(cached) <- edges.get(id)) { return cached }
        let result = ArrayList<FuncId>()
        if (let Some(body) <- pkg.GetBody(id)) { CollectCallees(body, body.RootGroup(), result) }
        edges[id] = result
        return result
    }

    private func CollectCallees(body: ChirBodyReader, group: GroupId, result: ArrayList<FuncId>): Unit {
        if (group == ARENA_INVALID_ID) { return }
        for (block in ArenaGroupBlocks(body, group)) {
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let kind = ArenaExprKind(body.ReadExpr(expr).kind)
                if (kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) {
                    let callee = body.Operand(expr, 0)
                    if (ArenaValueTag(callee) == ARENA_FUNCTION) { result.add(body.ReadValue(callee).meta) }
                }
                let groups = body.OwnedGroups(expr)
                for (i in 0..groups.len) { CollectCallees(body, body.IdAt(groups, i), result) }
                expr = body.ReadLink(expr).next
            }
        }
    }

    private func Visit(pkg: ChirArenaPackage, id: FuncId, root: FuncId, path: String,
        visited: HashSet<FuncId>, active: HashSet<FuncId>): Unit {
        if (!visited.add(id)) { return }
        active.add(id)
        if (!roots.contains(id)) { roots[id] = (root, path) }
        for (callee in DirectCallees(pkg, id)) {
            let body = pkg.GetBody(callee) ?? continue
            if (body.RootGroup() == ARENA_INVALID_ID) { continue }
            let childPath = path + " -> " + ArenaConstraintName(pkg.typeArena, callee)
            if (writeBarrier && active.contains(callee)) {
                if (!cycles.contains(childPath)) { cycles.add(childPath) }
            } else {
                Visit(pkg, callee, root, childPath, visited, active)
            }
        }
        active.remove(id)
    }

    // Code generation supplies the operations it actually emits. CHIR alone
    // cannot distinguish a stack reference or optimized store at every site.
    func CheckFunction(fn: FuncId, expr: Option<ExprId>, operation: String): Unit {
        synchronized(reportMutex) {
            if (!roots.contains(fn)) { return }
            if (deferred) { pending.add((fn, expr, operation)) } else { Report(fn, expr, operation) }
        }
    }

    func BeginDeferredReports(): Unit {
        synchronized(reportMutex) {
            deferred = true
            pending.clear()
        }
    }

    func FlushDeferredReports(): Unit {
        synchronized(reportMutex) {
            deferred = false
            if (pending.isEmpty()) { return }
            let current = pkg.getOrThrow()
            let types = current.typeArena
            sort(pending, by: { a: (FuncId, Option<ExprId>, String), b: (FuncId, Option<ExprId>, String) =>
                let left = types.ReadString(types.ReadFunction(a[0]).name)
                let right = types.ReadString(types.ReadFunction(b[0]).name)
                if (left < right) { return Ordering.LT }
                if (left > right) { return Ordering.GT }
                let apos = ToRangeIfNotZero(SiteLocation(current, a[0], a[1]))[1].begin
                let bpos = ToRangeIfNotZero(SiteLocation(current, b[0], b[1]))[1].begin
                if (apos.fileID < bpos.fileID) { return Ordering.LT }
                if (apos.fileID > bpos.fileID) { return Ordering.GT }
                if (apos.line < bpos.line) { return Ordering.LT }
                if (apos.line > bpos.line) { return Ordering.GT }
                if (apos.column < bpos.column) { return Ordering.LT }
                if (apos.column > bpos.column) { return Ordering.GT }
                if (a[2] < b[2]) { return Ordering.LT }
                if (a[2] > b[2]) { return Ordering.GT }
                if (a[0] < b[0]) { return Ordering.LT }
                if (a[0] > b[0]) { return Ordering.GT }
                if ((a[1] ?? ARENA_INVALID_ID) < (b[1] ?? ARENA_INVALID_ID)) { return Ordering.LT }
                if ((a[1] ?? ARENA_INVALID_ID) > (b[1] ?? ARENA_INVALID_ID)) { return Ordering.GT }
                return Ordering.EQ
            }, stable: true)
            for ((fn, expr, op) in pending) { Report(fn, expr, op) }
            pending.clear()
        }
    }

    private func SiteLocation(current: ChirArenaPackage, fn: FuncId, expr: Option<ExprId>): DebugLocation {
        return if ((let Some(id) <- expr) && (let Some(body) <- current.GetBody(fn))) {
            let annotations = body.ExprAnnotations(id)
            for (i in 0..annotations.len) {
                let row = body.ReadAnnotation(annotations, i)
                if (row.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING && row.present && row.bits != 0) {
                    let warning = body.DecodeLocation(row.bits)
                    if (ToRangeIfNotZero(warning)[0]) { return warning }
                }
            }
            body.DecodeLocation(body.ReadExpr(id).packedLoc)
        } else {
            if (let Some(extra) <- current.wireMetadata.funcs.get(fn)) {
                for (i in 0..extra.annotations.len) {
                    let row = current.wireMetadata.annotations[extra.annotations.start + i]
                    if (row.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING && row.present && row.bits != 0) {
                        let warning = current.typeArena.DecodeFunctionLocation(row.bits)
                        if (ToRangeIfNotZero(warning)[0]) { return warning }
                    }
                }
            }
            ArenaFunctionDebugLocation(current, fn)
        }
    }

    private func Report(fn: FuncId, expr: Option<ExprId>, operation: String): Unit {
        let current = pkg ?? return
        let (root, path) = roots.get(fn) ?? return
        let seen = reported.get(fn) ?? HashSet<ExprId>()
        if (seen.isEmpty()) { reported[fn] = seen }
        if (!seen.add(expr ?? ARENA_INVALID_ID)) { return }
        let types = current.typeArena
        let fnPos = ToRangeIfNotZero(SiteLocation(current, fn, None))
        let rootPos = ToRangeIfNotZero(SiteLocation(current, root, None))
        let exprPos = ToRangeIfNotZero(SiteLocation(current, fn, expr))
        let reportRange = if (exprPos[0]) { exprPos[1] } else { fnPos[1] }
        let annotation = if (!writeBarrier) { "NoHeapAlloc" }
            else if ((types.ReadFunction(root).attrHigh & ArenaAttr(recursiveAttr)) != 0) { "NoWriteBarrierRec" }
            else { "NoWriteBarrier" }
        let action = if (writeBarrier) { "write barrier while lowering " } else { "heap allocation " }
        let report = diag.DiagnoseRefactor(DiagKindRefactor.chir_annotation_not_applicable, reportRange,
            arguments: [annotation, "static call closure emitted " + action + "'" + operation + "'"])
        report.AddNote(if (rootPos[0]) { rootPos[1] } else { reportRange },
            "@" + annotation + " root is '" + ArenaConstraintName(types, root) + "'")
        report.AddNote(if (fnPos[0]) { fnPos[1] } else { reportRange }, "static call path: " + path)
        for (cycle in cycles) { report.AddNote("recursive static-call cycle: " + cycle) }
        report.Emit()
    }
}

public class ArenaNoHeapAllocChecker {
    private let checks: ArenaStaticCallConstraints

    public init(diag: BasicDiagnosticEngine) {
        checks = ArenaStaticCallConstraints(diag, Attribute.NO_HEAP_ALLOC, false)
    }

    public func RunOnPackage(pkg: ChirArenaPackage): Unit { checks.RunOnPackage(pkg) }

    public func BeginDeferredReports(): Unit { checks.BeginDeferredReports() }

    public func FlushDeferredReports(): Unit { checks.FlushDeferredReports() }

    public func CheckFunction(id: FuncId, expr: Option<ExprId>, operation: String): Unit {
        checks.CheckFunction(id, expr, operation)
    }
}

public class ArenaNoWriteBarrierRecChecker {
    private let checks: ArenaStaticCallConstraints
    private var pkg: Option<ChirArenaPackage> = None

    public init(diag: BasicDiagnosticEngine) {
        checks = ArenaStaticCallConstraints(diag, Attribute.NO_WRITE_BARRIER_REC, true)
    }

    public func RunOnPackage(pkg: ChirArenaPackage): Unit {
        this.pkg = Some(pkg)
        checks.RunOnPackage(pkg)
    }

    public func BeginDeferredReports(): Unit { checks.BeginDeferredReports() }

    public func FlushDeferredReports(): Unit { checks.FlushDeferredReports() }

    public func CheckFunction(id: FuncId, expr: Option<ExprId>): Unit {
        let operation = if ((let Some(body) <- pkg.flatMap({ p => p.GetBody(id) })) && (let Some(site) <- expr)) {
            ExprKindName(ArenaExprKind(body.ReadExpr(site).kind))
        } else { "codegen-generated" }
        checks.CheckFunction(id, expr, operation)
    }
}
