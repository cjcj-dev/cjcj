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
    let actionPrefix: String
    let isFallbackCallSite: Bool

    init(fn: FuncId, expr: Option<ExprId>, operation: String, location: DebugLocation,
        actionPrefix!: String = "", isFallbackCallSite!: Bool = false) {
        this.fn = fn
        this.expr = expr
        this.operation = operation
        this.location = location
        this.actionPrefix = actionPrefix
        this.isFallbackCallSite = isFallbackCallSite
    }
}

private func IsVerifiedStdCoreLeaf(types: ChirTypeReader, calleeRow: FuncSlot): Bool {
    if (calleeRow.packageName == ARENA_INVALID_ID || types.ReadString(calleeRow.packageName) != "std.core") {
        return false
    }
    let srcName = if (calleeRow.sourceName != ARENA_INVALID_ID) {
        types.ReadString(calleeRow.sourceName)
    } else {
        ""
    }
    if (calleeRow.owner == ARENA_INVALID_ID) {
        return srcName == "sizeOf" || srcName == "alignOf" || srcName == "zeroValue"
    }
    let ownerDef = types.ReadDefinition(calleeRow.owner)
    if (ownerDef.kind == UInt8(CustomDefKindIndex(CustomDefKind.TYPE_CLASS)) &&
        calleeRow.kind == UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) &&
        ownerDef.sourceName != ARENA_INVALID_ID && types.ReadString(ownerDef.sourceName) == "Object") {
        return true
    }
    if (ownerDef.kind == UInt8(CustomDefKindIndex(CustomDefKind.TYPE_EXTEND)) &&
        IsCPointer(types, StripAllRefs(types, ownerDef.extendedType))) {
        return srcName == "isNull" || srcName == "isNotNull" || srcName == "toUIntNative" ||
            srcName == "read" || srcName == "write" || srcName == "+" || srcName == "-"
    }
    return false
}

private func IsAllowedExternalCallee(pkg: ChirArenaPackage, calleeId: FuncId, recursiveAttr: Attribute): Bool {
    let types = pkg.typeArena
    let calleeRow = types.ReadFunction(calleeId)
    if ((calleeRow.attrHigh & ArenaAttr(recursiveAttr)) != 0) {
        return true
    }
    if ((calleeRow.attrBits & ArenaAttr(Attribute.FOREIGN)) != 0 ||
        (calleeRow.attrHigh & ArenaAttr(Attribute.FAST_NATIVE)) != 0) {
        return true
    }
    return IsVerifiedStdCoreLeaf(types, calleeRow)
}

private class ArenaStaticCallConstraints {
    private let diag: BasicDiagnosticEngine
    private var pkg: Option<ChirArenaPackage> = None
    private let roots = HashMap<FuncId, (FuncId, String)>()
    private let edges = HashMap<FuncId, ArrayList<FuncId>>()
    private let staticCallSites = HashMap<FuncId, ArrayList<ArenaConstraintReport>>()
    private let cycles = ArrayList<String>()
    private let reported = HashMap<FuncId, HashSet<ExprId>>()
    private let reportMutex = Mutex()
    private let pending = ArrayList<ArenaConstraintReport>()
    private let staticPending = ArrayList<ArenaConstraintReport>()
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
        staticCallSites.clear()
        cycles.clear()
        reported.clear()
        pending.clear()
        staticPending.clear()
        let types = pkg.typeArena
        let recursive = ArenaAttr(recursiveAttr)
        let local = if (writeBarrier) { ArenaAttr(Attribute.NO_WRITE_BARRIER) } else { 0u64 }
        let attrsById = Array<UInt64>(Int64(types.FunctionCount()), repeat: 0)
        types.WithReadOnlyTypes({ =>
            ArenaForEachFunction(pkg, pkg.passJobs, { id, body =>
                if (body.RootGroup() != ARENA_INVALID_ID) {
                    attrsById[Int64(id)] = types.ReadFunction(id).attrHigh & (recursive | local)
                }
            })
        })
        // DFS order determines the first diagnostic path to shared callees.
        let scannedRecursiveFuncs = HashSet<FuncId>()
        for (i in 0..attrsById.size where attrsById[i] != 0) {
            let id = UInt32(i)
            let attrs = attrsById[i]
            if ((attrs & recursive) != 0) {
                Visit(pkg, id, id, ArenaConstraintName(types, id), HashSet<FuncId>(), HashSet<FuncId>(),
                    scannedRecursiveFuncs)
            } else if ((attrs & local) != 0) {
                roots[id] = (id, ArenaConstraintName(types, id))
            }
        }
    }

    func HasConstraints(): Bool { !roots.isEmpty() }

    private func InspectBodyCalls(pkg: ChirArenaPackage, id: FuncId): (ArrayList<FuncId>, ArrayList<ArenaConstraintReport>) {
        if (let Some(cachedEdges) <- edges.get(id) && let Some(cachedSites) <- staticCallSites.get(id)) {
            return (cachedEdges, cachedSites)
        }
        let callees = ArrayList<FuncId>()
        let violations = ArrayList<ArenaConstraintReport>()
        if (let Some(body) <- pkg.GetBody(id)) {
            CollectCalleesAndViolations(pkg, id, body, body.RootGroup(), callees, violations)
        }
        edges[id] = callees
        staticCallSites[id] = violations
        return (callees, violations)
    }

    private func CollectCalleesAndViolations(pkg: ChirArenaPackage, fnId: FuncId, body: ChirBodyReader,
        group: GroupId, result: ArrayList<FuncId>, violations: ArrayList<ArenaConstraintReport>): Unit {
        if (group == ARENA_INVALID_ID) { return }
        let types = pkg.typeArena
        for (block in ArenaGroupBlocks(body, group)) {
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let row = body.ReadExpr(expr)
                let kind = ArenaExprKind(row.kind)
                if (kind == ExprKind.INVOKE || kind == ExprKind.INVOKESTATIC ||
                    kind == ExprKind.TRY_INVOKE || kind == ExprKind.TRY_INVOKESTATIC) {
                    let loc = SiteLocation(body, expr, row.packedLoc)
                    violations.add(ArenaConstraintReport(fnId, Some(expr), ExprKindName(kind), loc,
                        actionPrefix: "contains indirect call "))
                } else if (kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) {
                    let callee = body.Operand(expr, 0)
                    if (ArenaValueTag(callee) == ARENA_FUNCTION) {
                        let calleeId = body.ReadValue(callee).meta
                        let hasBody = match (pkg.GetBody(calleeId)) {
                            case Some(calleeBody) => calleeBody.RootGroup() != ARENA_INVALID_ID
                            case None => false
                        }
                        if (hasBody) {
                            result.add(calleeId)
                        } else if (!IsAllowedExternalCallee(pkg, calleeId, recursiveAttr)) {
                            let loc = SiteLocation(body, expr, row.packedLoc)
                            violations.add(ArenaConstraintReport(fnId, Some(expr),
                                ArenaConstraintName(types, calleeId), loc,
                                actionPrefix: "calls unannotated external function ",
                                isFallbackCallSite: true))
                        }
                    } else {
                        let calleeTy = body.ReadValue(callee).typeId
                        if (!IsCFunc(types, calleeTy) && !IsCFunc(types, StripAllRefs(types, calleeTy))) {
                            let loc = SiteLocation(body, expr, row.packedLoc)
                            violations.add(ArenaConstraintReport(fnId, Some(expr), ExprKindName(kind), loc,
                                actionPrefix: "contains indirect call "))
                        }
                    }
                }
                let groups = body.OwnedGroups(expr)
                for (i in 0..groups.len) {
                    CollectCalleesAndViolations(pkg, fnId, body, body.IdAt(groups, i), result, violations)
                }
                expr = body.ReadLink(expr).next
            }
        }
    }

    private func Visit(pkg: ChirArenaPackage, id: FuncId, root: FuncId, path: String,
        visited: HashSet<FuncId>, active: HashSet<FuncId>, scannedRecursiveFuncs: HashSet<FuncId>): Unit {
        if (!visited.add(id)) { return }
        active.add(id)
        if (!roots.contains(id)) { roots[id] = (root, path) }
        let (callees, violations) = InspectBodyCalls(pkg, id)
        if (scannedRecursiveFuncs.add(id)) {
            for (v in violations) { staticPending.add(v) }
        }
        for (callee in callees) {
            let body = pkg.GetBody(callee) ?? continue
            if (body.RootGroup() == ARENA_INVALID_ID) { continue }
            let childPath = path + " -> " + ArenaConstraintName(pkg.typeArena, callee)
            if (writeBarrier && active.contains(callee)) {
                if (!cycles.contains(childPath)) { cycles.add(childPath) }
            } else {
                Visit(pkg, callee, root, childPath, visited, active, scannedRecursiveFuncs)
            }
        }
        active.remove(id)
    }

    // Code generation supplies the operations it actually emits. CHIR alone
    // cannot distinguish a stack reference or optimized store at every site.
    func CheckFunction(fn: FuncId, expr: Option<ExprId>, operation: String, body: Option<ChirFuncArena>,
        actionPrefix!: String = ""): Unit {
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
            let report = ArenaConstraintReport(fn, expr, action, location, actionPrefix: actionPrefix)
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
            if (pending.isEmpty() && staticPending.isEmpty()) { return }
            try {
                if (!staticPending.isEmpty()) {
                    let concreteExprs = HashMap<FuncId, HashSet<ExprId>>()
                    let concreteRanges = HashMap<FuncId, ArrayList<BasicRange>>()
                    for (item in pending) {
                        if (let Some(eid) <- item.expr) {
                            let set = concreteExprs.get(item.fn) ?? HashSet<ExprId>()
                            if (set.isEmpty()) { concreteExprs[item.fn] = set }
                            set.add(eid)
                        }
                        if (let Some(r) <- RuntimeConstraintRange(item.location)) {
                            let list = concreteRanges.get(item.fn) ?? ArrayList<BasicRange>()
                            if (list.isEmpty()) { concreteRanges[item.fn] = list }
                            list.add(r)
                        }
                    }
                    for (site in staticPending) {
                        var covered = false
                        if (site.isFallbackCallSite) {
                            if (let Some(eid) <- site.expr &&
                                (concreteExprs.get(site.fn).map({ s => s.contains(eid) }) ?? false)) {
                                covered = true
                            }
                            if (!covered && let Some(r) <- RuntimeConstraintRange(site.location)) {
                                if (let Some(list) <- concreteRanges.get(site.fn)) {
                                    if (list.any({ existing => existing == r })) {
                                        covered = true
                                    }
                                }
                            }
                        }
                        if (!covered) {
                            pending.add(site)
                        }
                    }
                }
                if (pending.isEmpty()) { return }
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
                staticPending.clear()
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
        let prefix = if (!site.actionPrefix.isEmpty()) {
            site.actionPrefix
        } else if (writeBarrier) {
            "emitted write barrier while lowering "
        } else {
            "emitted heap allocation "
        }
        let message = "static call closure " + prefix + "'" + site.operation + "'"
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

    public func CheckReadBarrier(id: FuncId, expr: Option<ExprId>, body!: Option<ChirFuncArena> = None): Unit {
        checks.CheckFunction(id, expr, "codegen-generated", body, actionPrefix: "emitted read barrier while lowering ")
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
    "llvm.cj.maybe.local.write.struct",
    "llvm.cj.demode.write.ref"
]

public func IsLocalLoweringSymbol(name: String): Bool {
    for (symbol in LOCAL_LOWERING_SYMBOLS) {
        if (symbol == name) { return true }
    }
    return false
}

public const LOCAL_LOWERING_TARGET_MESSAGE: String = "local mode lowering is not supported on WebAssembly targets"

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
