package cjcj::chir

import cjcj::basic.{Diagnostic, DiagKindRefactor, Range as BasicRange}

import std.collection.*
import std.sort.sort
import std.sync.Mutex
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine

private func ArenaConstraintName(types: ChirTypeReader, fn: FuncId): String {
    let row = types.ReadFunction(fn)
    if (row.sourceName != ARENA_INVALID_ID) {
        let name = types.ReadString(row.sourceName)
        if (!name.isEmpty()) { return name }
    }
    return types.ReadString(row.name)
}

private struct ArenaConstraintReport {
    let fn: FuncId
    let expr: Option<ExprId>
    let operation: String
    let location: DebugLocation

    init(fn: FuncId, expr: Option<ExprId>, operation: String, location: DebugLocation) {
        this.fn = fn
        this.expr = expr
        this.operation = operation
        this.location = location
    }
}

private class ArenaStaticCallConstraints {
    private let diag: BasicDiagnosticEngine
    private var pkg: Option<ChirArenaPackage> = None
    private let roots = HashMap<FuncId, (FuncId, String)>()
    private let edges = HashMap<FuncId, ArrayList<FuncId>>()
    private let cycles = ArrayList<String>()
    private let reported = HashMap<FuncId, HashSet<ExprId>>()
    private let reportMutex = Mutex()
    private let pending = ArrayList<ArenaConstraintReport>()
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

    func HasConstraints(): Bool { !roots.isEmpty() }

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
    func CheckFunction(fn: FuncId, expr: Option<ExprId>, operation: String, body: Option<ChirFuncArena>): Unit {
        synchronized(reportMutex) {
            if (!roots.contains(fn)) { return }
            let current = pkg.getOrThrow()
            var location = ArenaFunctionWarningLocation(current, fn)
            var action = operation
            // CodeGen can detach the body before the deferred reports are flushed.
            let reader = if (body.isSome()) { body } else { current.GetBody(fn) }
            if (let Some(id) <- expr && let Some(active) <- reader) {
                let row = active.ReadExpr(id)
                location = SiteLocation(active, id, row.packedLoc)
                if (writeBarrier) { action = ExprKindName(ArenaExprKind(row.kind)) }
            }
            let report = ArenaConstraintReport(fn, expr, action, location)
            if (deferred) { pending.add(report) } else { Report(report) }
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
            try {
                let current = pkg.getOrThrow()
                let types = current.typeArena
                sort(pending, by: { a: ArenaConstraintReport, b: ArenaConstraintReport =>
                    let left = types.ReadString(types.ReadFunction(a.fn).name)
                    let right = types.ReadString(types.ReadFunction(b.fn).name)
                    if (left < right) { return Ordering.LT }
                    if (left > right) { return Ordering.GT }
                    let apos = ToRangeIfNotZero(a.location)[1].begin
                    let bpos = ToRangeIfNotZero(b.location)[1].begin
                    if (apos.fileID < bpos.fileID) { return Ordering.LT }
                    if (apos.fileID > bpos.fileID) { return Ordering.GT }
                    if (apos.line < bpos.line) { return Ordering.LT }
                    if (apos.line > bpos.line) { return Ordering.GT }
                    if (apos.column < bpos.column) { return Ordering.LT }
                    if (apos.column > bpos.column) { return Ordering.GT }
                    if (a.operation < b.operation) { return Ordering.LT }
                    if (a.operation > b.operation) { return Ordering.GT }
                    if (a.fn < b.fn) { return Ordering.LT }
                    if (a.fn > b.fn) { return Ordering.GT }
                    if ((a.expr ?? ARENA_INVALID_ID) < (b.expr ?? ARENA_INVALID_ID)) { return Ordering.LT }
                    if ((a.expr ?? ARENA_INVALID_ID) > (b.expr ?? ARENA_INVALID_ID)) { return Ordering.GT }
                    return Ordering.EQ
                }, stable: true)
                for (report in pending) { Report(report) }
            } finally {
                pending.clear()
            }
        }
    }

    private func SiteLocation(body: ChirBodyReader, expr: ExprId, packedLoc: UInt64): DebugLocation {
        let annotations = body.ExprAnnotations(expr)
        for (i in 0..annotations.len) {
            let row = body.ReadAnnotation(annotations, i)
            if (row.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING && row.present && row.bits != 0) {
                let warning = body.DecodeLocation(row.bits)
                if (RuntimeConstraintRange(warning).isSome()) { return warning }
            }
        }
        return body.DecodeLocation(packedLoc)
    }

    private func Report(site: ArenaConstraintReport): Unit {
        let current = pkg ?? return
        let fn = site.fn
        let (root, path) = roots.get(fn) ?? return
        let seen = reported.get(fn) ?? HashSet<ExprId>()
        if (seen.isEmpty()) { reported[fn] = seen }
        if (!seen.add(site.expr ?? ARENA_INVALID_ID)) { return }
        let types = current.typeArena
        let fnPos = RuntimeConstraintRange(ArenaFunctionWarningLocation(current, fn))
        let rootPos = RuntimeConstraintRange(ArenaFunctionWarningLocation(current, root))
        let exprPos = RuntimeConstraintRange(site.location)
        let annotation = if (!writeBarrier) { "NoHeapAlloc" }
            else if ((types.ReadFunction(root).attrHigh & ArenaAttr(recursiveAttr)) != 0) { "NoWriteBarrierRec" }
            else { "NoWriteBarrier" }
        let action = if (writeBarrier) { "write barrier while lowering " } else { "heap allocation " }
        let message = "static call closure emitted " + action + "'" + site.operation + "'"
        EmitRuntimeConstraintDiagnostic(diag, annotation, message, ArenaConstraintName(types, root), path, cycles,
            exprPos, fnPos, rootPos)
    }
}

public class ArenaNoHeapAllocChecker {
    private let checks: ArenaStaticCallConstraints

    public init(diag: BasicDiagnosticEngine) {
        checks = ArenaStaticCallConstraints(diag, Attribute.NO_HEAP_ALLOC, false)
    }

    public func RunOnPackage(pkg: ChirArenaPackage): Unit { checks.RunOnPackage(pkg) }

    public func HasConstraints(): Bool { checks.HasConstraints() }

    public func BeginDeferredReports(): Unit { checks.BeginDeferredReports() }

    public func FlushDeferredReports(): Unit { checks.FlushDeferredReports() }

    public func CheckFunction(id: FuncId, expr: Option<ExprId>, operation: String,
        body!: Option<ChirFuncArena> = None): Unit {
        checks.CheckFunction(id, expr, operation, body)
    }
}

public class ArenaNoWriteBarrierRecChecker {
    private let checks: ArenaStaticCallConstraints

    public init(diag: BasicDiagnosticEngine) {
        checks = ArenaStaticCallConstraints(diag, Attribute.NO_WRITE_BARRIER_REC, true)
    }

    public func RunOnPackage(pkg: ChirArenaPackage): Unit { checks.RunOnPackage(pkg) }

    public func HasConstraints(): Bool { checks.HasConstraints() }

    public func BeginDeferredReports(): Unit { checks.BeginDeferredReports() }

    public func FlushDeferredReports(): Unit { checks.FlushDeferredReports() }

    public func CheckFunction(id: FuncId, expr: Option<ExprId>, body!: Option<ChirFuncArena> = None): Unit {
        checks.CheckFunction(id, expr, "codegen-generated", body)
    }
}

public func ArenaFunctionWarningLocation(current: ChirArenaPackage, fn: FuncId): DebugLocation {
    if (let Some(extra) <- current.wireMetadata.funcs.get(fn)) {
        for (i in 0..extra.annotations.len) {
            let row = current.wireMetadata.annotations[extra.annotations.start + i]
            if (row.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING && row.present && row.bits != 0) {
                let warning = current.typeArena.DecodeFunctionLocation(row.bits)
                if (RuntimeConstraintRange(warning).isSome()) { return warning }
            }
        }
    }
    return ArenaFunctionDebugLocation(current, fn)
}

func RuntimeConstraintRange(loc: DebugLocation): Option<BasicRange> {
    let (valid, range) = ToRangeIfNotZero(loc)
    if (valid && range.begin.line > 0 && range.end >= range.begin) { return Some(range) }
    return None
}

func EmitRuntimeConstraintDiagnostic(diag: BasicDiagnosticEngine, annotation: String, message: String,
    rootName: String, path: String, cycles: ArrayList<String>, exprPos: Option<BasicRange>,
    fnPos: Option<BasicRange>, rootPos: Option<BasicRange>): Unit {
    let kind = DiagKindRefactor.chir_annotation_not_applicable
    let reportRange = if (exprPos.isSome()) { exprPos } else if (fnPos.isSome()) { fnPos } else { rootPos }
    if (let Some(range) <- reportRange) {
        let report = diag.DiagnoseRefactor(kind, range, arguments: [annotation, message])
        report.AddNote(rootPos ?? range, "@" + annotation + " root is '" + rootName + "'")
        report.AddNote(fnPos ?? range, "static call path: " + path)
        for (cycle in cycles) { report.AddNote("recursive static-call cycle: " + cycle) }
        report.Emit()
        return
    }
    diag.Diagnose(Diagnostic(true, BasicRange(), kind,
        arguments: [annotation, message + " (static call path: " + path + ")"])).Emit()
}

// Every LLVM symbol CodeGen can request only while lowering Local Mode. Each name is selected in
// IRBuilder/OtherExprDispatcher from the same predicate that SetMemRegion used to place the region:
// region boundaries (START_REGION/END_REGION), Type.IsLocalRegion()/IsMustLocalRegion() allocations and
// generic copies, and ModalWrite MAYBE_LOCAL/DEMODE barriers. Ordinary heap code never requests them.
public let LOCAL_LOWERING_SYMBOLS: Array<String> = [
    "CJ_MCC_StartLocalRegion",
    "CJ_MCC_EndLocalRegion",
    "llvm.cj.malloc.local.object",
    "llvm.cj.malloc.local.array",
    "llvm.cj.malloc.local.array.generic",
    "llvm.cj.alloca.local.generic",
    "llvm.cj.assign.local.generic",
    "llvm.cj.maybe.local.write.ref",
    "llvm.cj.maybe.local.write.generic",
    "llvm.cj.demode.write.ref"
]

public func IsLocalLoweringSymbol(name: String): Bool {
    for (symbol in LOCAL_LOWERING_SYMBOLS) {
        if (symbol == name) { return true }
    }
    return false
}

public const LOCAL_LOWERING_TARGET_MESSAGE: String = "local mode lowering is only supported on Linux x86_64 GNU targets"

// Thrown from the emission point so no unsupported symbol ever reaches LLVMLookupIntrinsicID.
public class LocalLoweringUnsupportedException <: Exception {
    public init(symbol: String) {
        super(LOCAL_LOWERING_TARGET_MESSAGE + ": codegen requested '" + symbol + "'")
    }
}

public class LocalLoweringReport {
    public let functionName: String
    public let symbol: String
    public let position: (Bool, BasicRange)

    public init(functionName: String, symbol: String, position: (Bool, BasicRange)) {
        this.functionName = functionName
        this.symbol = symbol
        this.position = position
    }

    public func Message(): String {
        return LOCAL_LOWERING_TARGET_MESSAGE + ": '" + functionName + "' needs '" + symbol + "'"
    }
}

private func CompareLocalLoweringReport(left: LocalLoweringReport, right: LocalLoweringReport): Ordering {
    let l = left.position[1].begin
    let r = right.position[1].begin
    if (l.fileID != r.fileID) { return if (l.fileID < r.fileID) { Ordering.LT } else { Ordering.GT } }
    if (l.line != r.line) { return if (l.line < r.line) { Ordering.LT } else { Ordering.GT } }
    if (l.column != r.column) { return if (l.column < r.column) { Ordering.LT } else { Ordering.GT } }
    if (left.functionName != right.functionName) {
        return if (left.functionName < right.functionName) { Ordering.LT } else { Ordering.GT }
    }
    if (left.symbol != right.symbol) { return if (left.symbol < right.symbol) { Ordering.LT } else { Ordering.GT } }
    return Ordering.EQ
}

// Target capability gate consulted by CodeGen at the exact point a Local Mode symbol is requested.
// It therefore covers exactly the declarations, instantiations and imported bodies that CHIR handed
// to CodeGen, with no AST-side approximation of SetMemRegion or FaithfulAST2CHIR selection.
public class LocalLoweringTargetChecker {
    private let supported: Bool
    private let reportMutex: Mutex = Mutex()
    private let reports: ArrayList<LocalLoweringReport> = ArrayList<LocalLoweringReport>()

    public init(supported: Bool) {
        this.supported = supported
    }

    public func IsSupported(): Bool { return supported }

    public func Check(symbol: String, fn: Option<Function>, location: Option<DebugLocation>,
        warning!: Option<DebugLocation> = None): Unit {
        if (supported || !IsLocalLoweringSymbol(symbol)) { return }
        let name = if (let Some(f) <- fn) {
            if (f.GetSrcCodeIdentifier().isEmpty()) { f.GetIdentifier() } else { f.GetSrcCodeIdentifier() }
        } else { "<module>" }
        CheckAt(symbol, name, location, warning, { => fn.map({ f => GetDebugPos(f) }) ?? (false, BasicRange()) })
    }

    public func CheckAt(symbol: String, name: String, location: Option<DebugLocation>,
        warning: Option<DebugLocation>, fallback: () -> (Bool, BasicRange)): Unit {
        if (supported || !IsLocalLoweringSymbol(symbol)) { return }
        var position = (false, BasicRange())
        if (let Some(loc) <- warning) { position = ToRangeIfNotZero(loc) }
        if (!position[0] && let Some(loc) <- location) { position = ToRangeIfNotZero(loc) }
        if (!position[0]) { position = fallback() }
        synchronized(reportMutex) {
            reports.add(LocalLoweringReport(name, symbol, position))
        }
        throw LocalLoweringUnsupportedException(symbol)
    }

    public func GetReports(): ArrayList<LocalLoweringReport> {
        let sorted = synchronized(reportMutex) { ArrayList<LocalLoweringReport>(reports) }
        sort(sorted, by: CompareLocalLoweringReport, stable: true)
        return sorted
    }
}
