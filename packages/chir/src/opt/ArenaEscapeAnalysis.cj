package cjcj::chir.opt

import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.*
import cjcj::basic.OptRemarks
import cjcj::utils.{CORE_PACKAGE_NAME, REF_PACKAGE_NAME, REFLECT_PACKAGE_NAME, STD_LIB_WEAK_REF}
import std.collection.*

public enum ArenaEscapeState <: Equatable<ArenaEscapeState> {
    | NoEscape | ArgEscape | GlobalEscape

    public func Join(other: ArenaEscapeState): ArenaEscapeState {
        if (IsGlobalEscape() || other.IsGlobalEscape()) { return GlobalEscape }
        if (IsNoEscape()) { return other }
        return this
    }

    public func IsNoEscape(): Bool {
        match (this) {
            case NoEscape => true
            case _ => false
        }
    }

    public func IsGlobalEscape(): Bool {
        match (this) {
            case GlobalEscape => true
            case _ => false
        }
    }

    public operator func ==(other: ArenaEscapeState): Bool {
        IsNoEscape() == other.IsNoEscape() && IsGlobalEscape() == other.IsGlobalEscape()
    }

    public operator func !=(other: ArenaEscapeState): Bool { !(this == other) }
}

public enum ArenaEscapeReason {
    | CallerVisible | CallerRegion | GlobalStorage | CalleeHeap | OpaqueCall | Spawn | Exception
    | Reflection | ClosureCapture | WeakOrFinalizable | DynamicLayout | UnsupportedExpression | AnalysisLimit

    func RemarkCode(): String {
        match (this) {
            case CallerVisible => "caller-visible"
            case CallerRegion => "caller-region"
            case GlobalStorage => "global-storage"
            case CalleeHeap => "callee-heap"
            case OpaqueCall => "opaque-call"
            case Spawn => "spawn"
            case Exception => "exception"
            case Reflection => "reflection"
            case ClosureCapture => "closure-capture"
            case WeakOrFinalizable => "weak-or-finalizable"
            case DynamicLayout => "dynamic-layout"
            case UnsupportedExpression => "unsupported-expression"
            case AnalysisLimit => "analysis-limit"
        }
    }
}

public struct ArenaRejectedAllocation {
    public let functionId: FuncId
    public let expr: ExprId
    public let value: ValId
    public let state: ArenaEscapeState
    public let reason: ArenaEscapeReason

    init(functionId: FuncId, expr: ExprId, value: ValId, state: ArenaEscapeState, reason: ArenaEscapeReason) {
        this.functionId = functionId
        this.expr = expr
        this.value = value
        this.state = state
        this.reason = reason
    }
}

private func EscapeAttrMask(attrs: Array<Attribute>): (UInt64, UInt64) {
    var lo = 0u64
    var hi = 0u64
    for (attr in attrs) {
        let index = AttributeIndex(attr)
        let bit = 1u64 << UInt64(index % 64)
        if (index < 64) { lo |= bit } else { hi |= bit }
    }
    return (lo, hi)
}

private let ESCAPE_FOREIGN_ATTR_MASK: (UInt64, UInt64) = EscapeAttrMask([
    Attribute.FOREIGN, Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT,
    Attribute.OBJ_C_FOREIGN, Attribute.OBJ_C_EXPORT
])

private let ESCAPE_CLOSED_EXCLUDE_MASK: (UInt64, UInt64) = EscapeAttrMask([
    Attribute.IMPORTED, Attribute.FOREIGN, Attribute.JAVA_FOREIGN, Attribute.OBJ_C_FOREIGN,
    Attribute.PROTECTED, Attribute.VIRTUAL, Attribute.ABSTRACT, Attribute.OVERRIDE,
    Attribute.REDEF, Attribute.EXCLAVE
])

// A projected location records its first enclosing field. ARENA_INVALID_ID
// means the whole destination, including effects through an imprecise path.
private func EscapePlace(root: UInt32, field!: UInt32 = ARENA_INVALID_ID): UInt64 {
    (UInt64(root) << 32) | UInt64(field)
}
private func EscapeRoot(place: UInt64): UInt32 { UInt32(place >> 32) }
private func EscapeField(place: UInt64): UInt32 { UInt32(place & 0xFFFF_FFFFu64) }
private const ESCAPE_UNKNOWN: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64
private const ESCAPE_GRAPH_ITERATIONS: Int64 = 64
private const ESCAPE_GRAPH_INSERT_ATTEMPTS: Int64 = 65_536
private const ESCAPE_SCC_ITERATIONS: Int64 = 16
// Below this many independent functions per level, spawning costs more than it saves.
private const ESCAPE_LAYOUT_DEPTH: Int64 = 16
private const ESCAPE_FIELD_LIMIT: UInt32 = 16
private const ESCAPE_ANY_PROJECTION: UInt32 = ESCAPE_FIELD_LIMIT

// Source-parameter effects. A heap effect includes references reachable from
// the parameter. Field effects are relative to the callee's formal parameters.
public class ArenaEscapeSummary {
    private let heap: Array<Bool>
    private let returned: Array<Bool>
    private let callerStorage: Array<Bool>
    private let fields: Array<HashSet<UInt64>>
    public let widened: Bool
    // Only a complete, side-effect-free getter may be replaced by a load.
    // Non-capture alone permits mutation, identity tests and arbitrary effects.
    var getter: Option<(Int64, ChirTypeId, UInt64)> = None
    var scalarReader: Option<(Int64, ChirTypeId)> = None

    init(count: Int64, widened!: Bool = false) {
        this.widened = widened
        heap = Array<Bool>(count, repeat: widened)
        returned = Array<Bool>(count, repeat: widened)
        callerStorage = Array<Bool>(count, repeat: widened)
        fields = Array<HashSet<UInt64>>(count, { _ => HashSet<UInt64>() })
    }

    public func ParameterCount(): Int64 { heap.size }
    public func EscapesToHeap(parameter: Int64): Bool { heap[parameter] }
    public func FlowsToReturn(parameter: Int64): Bool { returned[parameter] }
    // Storage in the caller's region can retain an argument even when the
    // call has no reference-valued result.
    public func FlowsToCallerRegion(parameter: Int64): Bool { callerStorage[parameter] }
    public func IsNonCapturing(parameter: Int64): Bool {
        !widened && !heap[parameter] && !returned[parameter] && !callerStorage[parameter] &&
            fields[parameter].isEmpty()
    }
    public func FlowsToParameterField(source: Int64, destination: Int64, field!: UInt32 = ARENA_INVALID_ID): Bool {
        let effects = fields[source]
        effects.contains(EscapePlace(UInt32(destination))) ||
            effects.contains(EscapePlace(UInt32(destination), field: field))
    }

    func FieldEffects(source: Int64): HashSet<UInt64> { fields[source] }

    func Record(parameter: Int64, leaks: Bool, returns: Bool, retainsInRegion: Bool,
        writes: Option<HashSet<UInt64>>): Unit {
        heap[parameter] = leaks
        returned[parameter] = returns
        callerStorage[parameter] = retainsInRegion
        if (let Some(set) <- writes) {
            for (place in set) { fields[parameter].add(place) }
        }
    }

    func SameEffects(other: ArenaEscapeSummary): Bool {
        if (widened != other.widened || heap.size != other.heap.size) { return false }
        for (i in 0..heap.size) {
            if (heap[i] != other.heap[i] || returned[i] != other.returned[i] ||
                callerStorage[i] != other.callerStorage[i] || fields[i].size != other.fields[i].size) { return false }
            for (place in fields[i] where !other.fields[i].contains(place)) { return false }
        }
        return true
    }
}

// ValIds are body-local. The package table indexes these snapshots by FuncId.
public class ArenaEscapeFunctionFacts {
    private let values: Array<ValId>
    private let states: Array<ArenaEscapeState>
    private let modes: Array<CHIRMode>
    private let regions: Array<Bool>
    private let candidates: Array<ValId>
    private let rejected: Array<ArenaRejectedAllocation>
    public let summary: ArenaEscapeSummary

    init(values: Array<ValId>, states: Array<ArenaEscapeState>, modes: Array<CHIRMode>, regions: Array<Bool>,
        candidates: Array<ValId>, rejected: Array<ArenaRejectedAllocation>, summary: ArenaEscapeSummary) {
        this.values = values
        this.states = states
        this.modes = modes
        this.regions = regions
        this.candidates = candidates
        this.rejected = rejected
        this.summary = summary
    }

    private func Index(value: ValId): Option<Int64> {
        let index = Int64(ArenaValueIndex(value))
        if (index >= values.size || values[index] != value) { return None }
        return Some(index)
    }

    public func EscapeState(value: ValId): ArenaEscapeState {
        states[Index(value) ?? return ArenaEscapeState.GlobalEscape]
    }

    public func LocalMode(value: ValId): CHIRMode { modes[Index(value) ?? return CHIRMode.NONE] }
    public func RegionEscape(value: ValId): Bool { regions[Index(value) ?? return false] }
    public func NonEscapingAllocations(): Array<ValId> { candidates.clone() }
    public func RejectedCandidates(): Array<ArenaRejectedAllocation> { rejected.clone() }

    // Report the CHIR placement decision, before any later scalar replacement or lowering.
    func ReportEscape(body: ChirFuncArena): Unit {
        if (candidates.isEmpty() && rejected.isEmpty()) { return }
        let name = ArenaRemarkName(body.Types(), body.FunctionId())
        for (value in candidates) {
            let local = !RegionEscape(value) && LocalMode(value) == CHIRMode.NONE
            OptRemarks.Record("escape", local, name, if (local) { "stack-promoted" } else { "region-managed" },
                "allocation=${body.ReadValue(value).defExpr}")
        }
        for (item in rejected) {
            let reason = if (item.state.IsNoEscape()) { "unsupported-layout" } else { "escaped" }
            OptRemarks.Record("escape", false, name, reason, "allocation=${item.expr} cause=${item.reason.RemarkCode()}")
        }
    }
}

// Recompute these facts after IR changes. The snapshots use the IDs of the
// analyzed bodies and contain no references that can edit those bodies.
public class ArenaEscapeAnalysis {
    private let functions = HashMap<FuncId, ArenaEscapeFunctionFacts>()
    private init() {}

    public static func AnalyzeFunction(body: ChirFuncArena): ArenaEscapeFunctionFacts {
        let facts = ArenaEscapeGraph(body, HashMap<FuncId, ArenaEscapeSummary>()).Run()
        if (OptRemarks.IsEnabled()) { facts.ReportEscape(body) }
        return facts
    }

    // With jobs > 1, components are scheduled by call depth. A function's facts
    // depend only on its body and the summaries of its direct callees, which all
    // sit at lower levels, so the result matches the sequential bottom-up walk.
    // Workers share `summaries` read-only and results are published in
    // component order. Within a recursive component each round reads only
    // the previous round, with a barrier before publishing the next summaries.
    public static func AnalyzePackage(pkg: ChirArenaPackage, closedOnly!: Bool = false,
        closedExecutableFunctions!: Option<HashSet<FuncId>> = None, jobs!: Int64 = 1): ArenaEscapeAnalysis {
        let analysis = ArenaEscapeAnalysis()
        let workers = if (jobs < 1) { 1 } else { jobs }
        let calls = ArenaCallGraph(pkg, directOnly: true, jobs: workers)
        let summaries = HashMap<FuncId, ArenaEscapeSummary>()
        let components = calls.DirectBottomUpSCCs()
        let included = { id: FuncId =>
            !closedOnly || IsClosed(pkg, id, closedExecutableFunctions?.contains(id) ?? false)
        }
        // The SCC walk already places external callees before their callers.
        // Internal edges still have level -1 while assigning a component.
        let levels = Array<Int64>(Int64(pkg.FunctionCount()), repeat: -1)
        let componentOf = Array<Int64>(levels.size, repeat: -1)
        let buckets = ArrayList<ArrayList<ChirFuncArena>>()
        let bodies = pkg.SnapshotBodies()
        for (i in 0..components.size) {
            let component = components[i]
            var level = 0i64
            for (id in component) {
                for (callee in calls.Callees(id)) { level = max(level, levels[Int64(callee)] + 1) }
            }
            if (level == buckets.size) { buckets.add(ArrayList<ChirFuncArena>()) }
            for (id in component) {
                let index = Int64(id)
                levels[index] = level
                componentOf[index] = i
                if (index < bodies.size && (let Some(body) <- bodies[index]) && included(id)) {
                    buckets[level].add(body)
                }
            }
        }
        for (bucket in buckets) {
            analysis.AnalyzeLevel(calls, bucket, componentOf, summaries, workers)
        }
        // Only the converged (or widened) summaries are observable.
        if (OptRemarks.IsEnabled()) {
            for ((id, facts) in analysis.functions) { facts.ReportEscape(bodies[Int64(id)].getOrThrow()) }
        }
        return analysis
    }

    private func AnalyzeLevel(calls: ArenaCallGraph, bodies: ArrayList<ChirFuncArena>, componentOf: Array<Int64>,
        summaries: HashMap<FuncId, ArenaEscapeSummary>, workers: Int64): Unit {
        let recursive = ArrayList<ChirFuncArena>()
        for (body in bodies) {
            let id = body.FunctionId()
            if (calls.IsDirectRecursive(id)) {
                summaries[id] = ArenaEscapeSummary(Int64(EscapeParameters(body).size))
                recursive.add(body)
            }
        }

        // Batch independent cycles with the non-recursive callers. Each
        // round reads the previous summaries until all workers have joined.
        var pending = bodies
        for (round in 0..ESCAPE_SCC_ITERATIONS) {
            let next = MapPassInputs<ChirFuncArena, ArenaEscapeFunctionFacts>(pending, workers, { body =>
                ArenaEscapeGraph(body, summaries).Run()
            })
            let changed = HashSet<FuncId>()
            for (i in 0..pending.size) {
                let id = pending[i].FunctionId()
                let facts = next[i]
                if (calls.IsDirectRecursive(id) && !facts.summary.SameEffects(summaries[id])) { changed.add(id) }
                functions[id] = facts
                summaries[id] = facts.summary
            }
            if (changed.isEmpty()) { return }
            if (round + 1 == ESCAPE_SCC_ITERATIONS) {
                // Widen the entire non-converged component, including any
                // members skipped because their own inputs had stabilized.
                let widen = HashSet<Int64>()
                for (id in changed) { widen.add(componentOf[Int64(id)]) }
                for (body in recursive where widen.contains(componentOf[Int64(body.FunctionId())])) {
                    let facts = ArenaEscapeGraph(body, summaries).Run(widen: true)
                    functions[body.FunctionId()] = facts
                    summaries[body.FunctionId()] = facts.summary
                }
                return
            }
            // An unchanged input summary cannot change a caller's facts.
            pending = ArrayList<ChirFuncArena>()
            for (body in recursive) {
                if (calls.Callees(body.FunctionId()).any({ id => changed.contains(id) })) { pending.add(body) }
            }
            if (pending.isEmpty()) { return }
        }
    }

    private static func IsClosed(pkg: ChirArenaPackage, id: FuncId, closedExecutableFunction: Bool): Bool {
        let types = pkg.typeArena
        let row = types.ReadFunction(id)
        if (!row.defined || row.packageName == ARENA_INVALID_ID || types.ReadString(row.packageName) != pkg.name ||
            pkg.FunctionLinkTypeInfo(id) != BasicLinkage.INTERNAL || row.isCFFIWrapper ||
            row.signature == ARENA_INVALID_ID || IsCFunc(types, row.signature) ||
            (row.sourceSignature != ARENA_INVALID_ID && row.sourceSignature != row.signature) ||
            pkg.WrappedRawMethod(id).isSome()) { return false }
        if (row.owner != ARENA_INVALID_ID && types.ReadDefinition(row.owner).isInterface) { return false }
        let attrs = (row.attrBits, row.attrHigh)
        if (ArenaHasAttr(attrs, Attribute.PUBLIC) && !closedExecutableFunction) { return false }
        return ((attrs[0] & ESCAPE_CLOSED_EXCLUDE_MASK[0]) | (attrs[1] & ESCAPE_CLOSED_EXCLUDE_MASK[1])) == 0
    }

    public func FunctionFacts(id: FuncId): Option<ArenaEscapeFunctionFacts> { functions.get(id) }

    public func EscapeState(id: FuncId, value: ValId): ArenaEscapeState {
        FunctionFacts(id).map({ facts => facts.EscapeState(value) }) ?? ArenaEscapeState.GlobalEscape
    }

    public func NonEscapingAllocations(id: FuncId): Array<ValId> {
        FunctionFacts(id).map({ facts => facts.NonEscapingAllocations() }) ?? []
    }

    public func RejectedCandidates(id: FuncId): Array<ArenaRejectedAllocation> {
        FunctionFacts(id).map({ facts => facts.RejectedCandidates() }) ?? []
    }
}

private func EscapeParameters(body: ChirFuncArena): Array<ValId> {
    let root = body.RootGroup()
    if (root == ARENA_INVALID_ID) { return [] }
    return ArenaOptParameters(body, body.ReadGroup(root))
}

private func EscapeLocalMode(types: ChirTypeReader, ty: ChirTypeId): CHIRMode {
    var base = ty
    while (ArenaTypeIs(types, base, TypeKind.TYPE_REFTYPE) || ArenaTypeIs(types, base, TypeKind.TYPE_BOXTYPE)) {
        base = types.TypeArgument(base, 0)
    }
    if (base == ARENA_INVALID_ID) { return CHIRMode.NONE }
    return match (types.ReadType(base).modal) {
        case 1 => CHIRMode.MAYBE
        case 2 => CHIRMode.MUST
        case _ => CHIRMode.NONE
    }
}

private func EscapePlainValue(types: ChirTypeReader, ty: ChirTypeId): Bool {
    ArenaIsScalarType(types, ty) || ArenaTypeIs(types, ty, TypeKind.TYPE_UNIT) ||
        ArenaTypeIs(types, ty, TypeKind.TYPE_NOTHING) || ArenaTypeIs(types, ty, TypeKind.TYPE_VOID)
}

private func EscapeManagedRef(types: ChirTypeReader, ty: ChirTypeId): Bool {
    let base = StripRef(types, ty)
    IsClass(types, base) || IsRawArray(types, base) || IsBox(types, base)
}

// Inline value aggregates hold their fields directly rather than behind an
// extra memory indirection, so projecting a field from one preserves its
// contained origins without dereferencing through an inner object.
private func EscapeInlineAggregate(types: ChirTypeReader, ty: ChirTypeId): Bool {
    IsStruct(types, ty) || IsTuple(types, ty) || IsVArray(types, ty) || IsEnum(types, ty)
}

func ArenaArrayConstant(body: ChirBodyReader, value: ValId): Option<UInt64> {
    let slot = ArenaConstOf(body, value) ?? return None
    if (slot.kind != UInt8(LiteralKindIndex(LiteralKind.INT)) || slot.bits > UInt64(Int32.Max)) { return None }
    return Some(slot.bits)
}

func ArenaForeignLayout(def: DefSlot): Bool {
    let attrs = (def.attrBits, def.attrHigh)
    def.isInterface || def.isCStruct ||
        ((attrs[0] & ESCAPE_FOREIGN_ATTR_MASK[0]) | (attrs[1] & ESCAPE_FOREIGN_ATTR_MASK[1])) != 0
}

private class ArenaEscapeLocation {
    var origins: Option<HashSet<UInt64>> = None
    // Whole-object writes and imprecise projections can alias any field.
    var contents: Option<HashSet<UInt64>> = None
    var fieldContents: Option<HashMap<UInt32, HashSet<UInt64>>> = None
    var fields: Option<HashSet<UInt64>> = None
    var heap: Option<ArenaEscapeReason> = None
    var returned = false
    var region = false
    var callerStorage = false
    var unknownWrites = false

    func EnsureOrigins(): HashSet<UInt64> {
        if (let Some(s) <- origins) { return s }
        let s = HashSet<UInt64>()
        origins = Some(s)
        return s
    }

    func EnsureContents(): HashSet<UInt64> {
        if (let Some(s) <- contents) { return s }
        let s = HashSet<UInt64>()
        contents = Some(s)
        return s
    }

    func EnsureFields(): HashSet<UInt64> {
        if (let Some(s) <- fields) { return s }
        let s = HashSet<UInt64>()
        fields = Some(s)
        return s
    }

    func HasFieldEffects(): Bool {
        match (fields) {
            case Some(s) => !s.isEmpty()
            case None => false
        }
    }
}

private class ArenaEscapeGraph {
    private let body: ChirFuncArena
    private let types: ChirTypeReader
    private let summaries: HashMap<FuncId, ArenaEscapeSummary>
    private let values: Array<ValId>
    private let modes: Array<CHIRMode>
    private let tracked: Array<Bool>
    private let locations: Array<Option<ArenaEscapeLocation>>
    private let params: Array<ValId>
    private let paramIndex: Array<Int32>
    private let groupScopes: Array<(GroupId, Bool)>
    private let activeExprs = ArrayList<ExprId>()
    private let allocations = ArrayList<ExprId>()
    private let rejectedLayouts = HashMap<ExprId, ArenaEscapeReason>()
    private let callerContents = HashSet<UInt64>()
    private let layoutFields = HashMap<ChirTypeId, UInt32>()
    private let rootReturn: ValId
    private let exclaveFunction: Bool
    private let returnsReceiver: Bool
    private var changed = false
    private var insertAttemptsLeft = ESCAPE_GRAPH_INSERT_ATTEMPTS
    private var frameRegions: Option<Array<Bool>> = None

    init(body: ChirFuncArena, summaries: HashMap<FuncId, ArenaEscapeSummary>) {
        this.body = body
        this.summaries = summaries
        let reader = body.Types()
        types = reader
        let count = Int64(body.ValueCount())
        values = Array<ValId>(count, { i => body.ValueIdAt(UInt32(i)) })
        modes = values.map({ value => EscapeLocalMode(reader, body.ReadValue(value).typeId) })
        tracked = values.map({ value => !EscapePlainValue(reader, body.ReadValue(value).typeId) })
        locations = Array<Option<ArenaEscapeLocation>>(count, repeat: None)
        params = EscapeParameters(body)
        paramIndex = Array<Int32>(count, repeat: -1i32)
        let root = body.RootGroup()
        rootReturn = if (root == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { body.ReadGroup(root).returnValue }
        let id = body.FunctionId()
        let decl = if (id == ARENA_INVALID_ID) { FuncSlot() } else { reader.ReadFunction(id) }
        let fnExclave = (decl.attrBits & ArenaAttr(Attribute.EXCLAVE)) != 0
        exclaveFunction = fnExclave
        returnsReceiver = id != ARENA_INVALID_ID && ArenaOptConstructorReturnsReceiver(reader, decl)
        groupScopes = Array<(GroupId, Bool)>(Int64(body.GroupCount()), { gIdx =>
            var g = UInt32(gIdx)
            var inExclave = false
            while (true) {
                let owner = body.ReadGroup(g).ownerExpr
                if (owner == ARENA_INVALID_ID) { return (g, inExclave || fnExclave) }
                match (ArenaKind(body, owner)) {
                    case ExprKind.LAMBDA =>
                        return (g, inExclave || ArenaHasAttr(body.ExprAttributes(owner), Attribute.EXCLAVE))
                    case ExprKind.EXCLAVE => inExclave = true
                    case _ => ()
                }
                g = body.ReadBlock(body.ReadLink(owner).parent).group
            }
            (g, inExclave)
        })
    }

    func Run(widen!: Bool = false): ArenaEscapeFunctionFacts {
        Seed()
        var converged = false
        if (!widen) {
            for (_ in 0..ESCAPE_GRAPH_ITERATIONS) {
                changed = false
                for (expr in activeExprs) {
                    Visit(expr)
                    if (insertAttemptsLeft == 0) { return Snapshot(true) }
                }
                SeedReturns()
                Propagate()
                if (insertAttemptsLeft == 0) { return Snapshot(true) }
                if (!changed) {
                    converged = true
                    break
                }
            }
        }
        return Snapshot(!converged)
    }

    private func Location(value: ValId): ArenaEscapeLocation {
        let idx = Int64(ArenaValueIndex(value))
        if (let Some(loc) <- locations[idx]) { return loc }
        let created = ArenaEscapeLocation()
        locations[idx] = Some(created)
        return created
    }
    private func LocationOpt(value: ValId): Option<ArenaEscapeLocation> { locations[Int64(ArenaValueIndex(value))] }
    private func OriginsOpt(value: ValId): Option<HashSet<UInt64>> {
        LocationOpt(value).flatMap({ loc => loc.origins })
    }
    private func EnsureOrigins(value: ValId): HashSet<UInt64> { Location(value).EnsureOrigins() }
    private func ParamSlot(value: ValId): Int32 { paramIndex[Int64(ArenaValueIndex(value))] }
    private func TypeOf(value: ValId): ChirTypeId { body.ReadValue(value).typeId }

    private func Add(set: HashSet<UInt64>, place: UInt64): Unit {
        // Dense alias sets can require quadratic work within one graph round,
        // even when an insertion repeats a fact already present in the set.
        if (insertAttemptsLeft == 0) { return }
        insertAttemptsLeft--
        if (set.add(place)) { changed = true }
    }

    private func Include(set: HashSet<UInt64>, incoming: HashSet<UInt64>): Unit {
        if (incoming.isEmpty() || refEq(set, incoming)) { return }
        for (place in incoming) {
            Add(set, place)
            if (insertAttemptsLeft == 0) { return }
        }
    }

    private func IncludeOpt(set: HashSet<UInt64>, incoming: Option<HashSet<UInt64>>): Unit {
        if (let Some(src) <- incoming) { Include(set, src) }
    }

    private func Heap(location: ArenaEscapeLocation, reason: ArenaEscapeReason): Unit {
        if (location.heap.isNone()) {
            location.heap = Some(reason)
            changed = true
        }
    }

    private func Return(location: ArenaEscapeLocation, region: Bool): Unit {
        if (!location.returned || (region && !location.region)) {
            location.returned = true
            location.region = location.region || region
            changed = true
        }
    }

    private func RetainInCallerRegion(location: ArenaEscapeLocation): Unit {
        if (!location.callerStorage) {
            location.callerStorage = true
            location.region = true
            changed = true
        }
    }

    private func HeapValue(value: ValId, reason: ArenaEscapeReason): Unit {
        if (let Some(origins) <- OriginsOpt(value)) {
            for (place in origins where place != ESCAPE_UNKNOWN) { Heap(Location(EscapeRoot(place)), reason) }
        }
    }

    private func ReturnValue(value: ValId, region: Bool): Unit {
        // Local results can refer to the caller's region even after the
        // canonicalizer has flattened explicit exclave groups.
        let callerRegion = region || modes[Int64(ArenaValueIndex(value))] != CHIRMode.NONE
        if (callerRegion) { Return(Location(value), true) }
        if (let Some(origins) <- OriginsOpt(value)) {
            for (place in origins where place != ESCAPE_UNKNOWN) {
                Return(Location(EscapeRoot(place)), callerRegion)
            }
        }
    }

    private func IsActiveExpr(expr: ExprId): Bool {
        let row = body.ReadExpr(expr)
        let result = row.result
        let opcode = ArenaExprKind(row.kind)
        match (opcode) {
            case ExprKind.ALLOCATE | ExprKind.TRY_ALLOCATE | ExprKind.RAW_ARRAY_ALLOCATE |
                ExprKind.TRY_RAW_ARRAY_ALLOCATE | ExprKind.GOTO | ExprKind.BRANCH | ExprKind.MULTIBRANCH |
                ExprKind.START_REGION | ExprKind.END_REGION | ExprKind.DEBUGEXPR | ExprKind.EXCLAVE => false
            case ExprKind.CONSTANT | ExprKind.INSTANCEOF | ExprKind.NOT | ExprKind.BITNOT | ExprKind.NEG |
                ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.DIV | ExprKind.MOD | ExprKind.EXP |
                ExprKind.LSHIFT | ExprKind.RSHIFT | ExprKind.BITAND | ExprKind.BITOR | ExprKind.BITXOR |
                ExprKind.LT | ExprKind.GT | ExprKind.LE | ExprKind.GE | ExprKind.EQUAL | ExprKind.NOTEQUAL |
                ExprKind.AND | ExprKind.OR | ExprKind.TRY_NEG | ExprKind.TRY_ADD | ExprKind.TRY_SUB | ExprKind.TRY_MUL |
                ExprKind.TRY_DIV | ExprKind.TRY_MOD | ExprKind.TRY_EXP | ExprKind.TRY_LSHIFT | ExprKind.TRY_RSHIFT |
                ExprKind.GET_RTTI | ExprKind.GET_RTTI_STATIC | ExprKind.LOAD | ExprKind.UNBOX_TO_VALUE =>
                result != ARENA_INVALID_ID && tracked[Int64(ArenaValueIndex(result))]
            case ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC =>
                match (ArenaPayloadIntrinsic(body, expr)) {
                    case IntrinsicKind.ARRAY_SIZE | IntrinsicKind.OBJECT_REFEQ | IntrinsicKind.RAW_ARRAY_REFEQ |
                        IntrinsicKind.IS_NULL => false
                    case _ => true
                }
            case _ => true
        }
    }

    private func Seed(): Unit {
        for (i in 0..params.size) { paramIndex[Int64(ArenaValueIndex(params[i]))] = Int32(i) }
        for (i in 0..values.size) {
            if (!tracked[i]) { continue }
            let value = values[i]
            let tag = ArenaValueTag(value)
            if (paramIndex[i] >= 0) {
                EnsureOrigins(value).add(EscapePlace(value))
            } else if (tag == ARENA_GLOBAL || tag != ARENA_LOCAL) {
                EnsureOrigins(value).add(ESCAPE_UNKNOWN)
            } else if (body.ReadValue(value).defExpr == ARENA_INVALID_ID ||
                body.IsDeleted(body.ReadValue(value).defExpr)) {
                EnsureOrigins(value).add(ESCAPE_UNKNOWN)
            }
        }

        for (expr in 0..body.ExprCount() where !body.IsDeleted(expr)) {
            let value = body.ReadExpr(expr).result
            match (ArenaKind(body, expr)) {
                case ExprKind.ALLOCATE | ExprKind.TRY_ALLOCATE | ExprKind.BOX |
                    ExprKind.RAW_ARRAY_ALLOCATE | ExprKind.TRY_RAW_ARRAY_ALLOCATE =>
                    allocations.add(expr)
                    EnsureOrigins(value).add(EscapePlace(value))
                    if (let Some(reason) <- AllocationRejection(expr)) {
                        rejectedLayouts[expr] = reason
                        // A dynamic array length limits allocation rewriting.
                        let kind = ArenaKind(body, expr)
                        if (kind != ExprKind.RAW_ARRAY_ALLOCATE && kind != ExprKind.TRY_RAW_ARRAY_ALLOCATE) {
                            Heap(Location(value), reason)
                        }
                    }
                    let (functionGroup, inExclave) = Scope(expr)
                    if (functionGroup != body.RootGroup()) { Heap(Location(value), ArenaEscapeReason.ClosureCapture) }
                    if (modes[Int64(ArenaValueIndex(value))] != CHIRMode.NONE &&
                        (inExclave || !HasFrameRegion(expr))) {
                        RetainInCallerRegion(Location(value))
                    }
                case ExprKind.LAMBDA => EnsureOrigins(value).add(EscapePlace(value))
                case _ => ()
            }
            if (IsActiveExpr(expr)) { activeExprs.add(expr) }
        }
    }

    // A local allocation in a flattened exclave can lack a group or an
    // attribute. The frame owns it only if START_REGION is the most recent
    // marker on every path from a group entry, including paths through earlier
    // blocks.
    private func HasFrameRegion(expr: ExprId): Bool {
        let open = frameRegions ?? FrameRegions()
        frameRegions = Some(open)
        return open[Int64(expr)]
    }

    // A must-analysis over blocks. Blocks without predecessors, flagged blocks
    // and blocks that no such block reaches start closed. Every other block
    // starts open and closes when a predecessor exits closed. A block closes at
    // most once, so the worklist is linear in blocks and edges. One forward
    // sweep per block then records the state before each expression.
    private func FrameRegions(): Array<Bool> {
        let count = Int64(body.BlockCount())
        let marker = Array<Int8>(count, repeat: 0)
        let successors = Array<ArrayList<Int64>>(count, { _ => ArrayList<Int64>() })
        let entryOpen = Array<Bool>(count, repeat: false)
        let reached = Array<Bool>(count, repeat: false)
        let work = ArrayList<Int64>()
        for (block in 0..count) {
            let row = body.ReadBlock(UInt32(block))
            var expr = row.lastExpr
            while (expr != ARENA_INVALID_ID) {
                let kind = ArenaKind(body, expr)
                if (kind == ExprKind.START_REGION) {
                    marker[block] = 1
                    break
                }
                if (kind == ExprKind.END_REGION) {
                    marker[block] = -1
                    break
                }
                expr = body.ReadLink(expr).prev
            }
            for (i in 0..row.predLen) { successors[Int64(body.Predecessor(UInt32(block), i))].add(block) }
            if (row.predLen == 0 || row.flags != 0) {
                reached[block] = true
                work.add(block)
            }
        }
        var next = 0
        while (next < work.size) {
            let block = work[next]
            next++
            for (succ in successors[block] where !reached[succ]) {
                reached[succ] = true
                entryOpen[succ] = true
                work.add(succ)
            }
        }

        work.clear()
        for (block in 0..count) { work.add(block) }
        while (!work.isEmpty()) {
            let block = work.remove(at: work.size - 1)
            if (marker[block] == 1 || (marker[block] == 0 && entryOpen[block])) { continue }
            for (succ in successors[block] where entryOpen[succ]) {
                entryOpen[succ] = false
                work.add(succ)
            }
        }

        let open = Array<Bool>(Int64(body.ExprCount()), repeat: false)
        for (block in 0..count) {
            var state = entryOpen[block]
            var expr = body.ReadBlock(UInt32(block)).firstExpr
            while (expr != ARENA_INVALID_ID) {
                open[Int64(expr)] = state
                let kind = ArenaKind(body, expr)
                if (kind == ExprKind.START_REGION) { state = true }
                else if (kind == ExprKind.END_REGION) { state = false }
                expr = body.ReadLink(expr).next
            }
        }
        return open
    }

    // Precomputed per-group scope handles both explicit exclave groups and
    // the function attribute used by region lowering in O(1).
    private func Scope(expr: ExprId): (GroupId, Bool) {
        return groupScopes[Int64(body.ReadBlock(body.ReadLink(expr).parent).group)]
    }

    private func SeedReturns(): Unit {
        if (returnsReceiver && !params.isEmpty()) { ReturnValue(params[0], exclaveFunction) }
        for (id in 0..body.GroupCount()) {
            let value = body.ReadGroup(id).returnValue
            if (value == ARENA_INVALID_ID) { continue }
            let owner = body.ReadGroup(id).ownerExpr
            if (id == body.RootGroup()) {
                ReturnValue(value, exclaveFunction)
            } else if (owner != ARENA_INVALID_ID && ArenaKind(body, owner) == ExprKind.EXCLAVE) {
                ReturnValue(value, true)
            } else {
                HeapValue(value, ArenaEscapeReason.ClosureCapture)
            }
        }
    }

    private func Propagate(): Unit {
        for (slot in locations) {
            let location = slot ?? continue
            if (location.heap.isNone() && !location.returned && !location.callerStorage && !location.HasFieldEffects()) {
                continue
            }
            if (insertAttemptsLeft == 0) { return }
            if (let Some(contents) <- location.contents) {
                PropagateContents(location, contents)
            }
            if (let Some(fields) <- location.fieldContents) {
                for ((_, contents) in fields) {
                    if (insertAttemptsLeft == 0) { return }
                    PropagateContents(location, contents)
                }
            }
        }
    }

    private func PropagateContents(location: ArenaEscapeLocation, contents: HashSet<UInt64>): Unit {
        for (place in contents where place != ESCAPE_UNKNOWN) {
            if (insertAttemptsLeft == 0) { return }
            let child = Location(EscapeRoot(place))
            if (let Some(reason) <- location.heap) { Heap(child, reason) }
            if (location.returned) { Return(child, location.region) }
            if (location.callerStorage) { RetainInCallerRegion(child) }
            if (let Some(fset) <- location.fields && !fset.isEmpty()) {
                Include(child.EnsureFields(), fset)
            }
        }
    }

    private func LayoutFields(ty: ChirTypeId): UInt32 {
        if (let Some(count) <- layoutFields.get(ty)) { return count }
        let count = CountLayoutFields(ty)
        layoutFields[ty] = count
        return count
    }

    private func CountLayoutFields(ty: ChirTypeId): UInt32 {
        if (IsTuple(types, ty)) {
            let count = types.ReadType(ty).argLen
            return if (count <= ESCAPE_FIELD_LIMIT) { count } else { 0 }
        }
        if (IsClass(types, ty)) {
            if (ClassRejection(ty, ESCAPE_LAYOUT_DEPTH).isSome()) { return 0 }
        } else if (!(IsStruct(types, ty) && FixedLayout(ty, ESCAPE_LAYOUT_DEPTH))) {
            return 0
        }
        var head = ty
        var fields = 0u32
        for (_ in 0..ESCAPE_LAYOUT_DEPTH) {
            let def = types.ReadDefinition(types.ReadType(head).defId)
            if (def.members.len > ESCAPE_FIELD_LIMIT - fields) { return 0 }
            fields += def.members.len
            head = def.superClass
            if (head == ARENA_INVALID_ID) { return fields }
        }
        return 0
    }

    private func Project(place: UInt64, field: UInt32, base: ValId): UInt64 {
        if (place == ESCAPE_UNKNOWN || EscapeField(place) != ARENA_INVALID_ID) { return place }
        let root = EscapeRoot(place)
        let rootTy = StripRef(types, TypeOf(root))
        let baseTy = StripRef(types, TypeOf(base))
        // A cast can change the mapping from field indices to byte offsets.
        let precise = field < ESCAPE_FIELD_LIMIT && field < LayoutFields(baseTy) && rootTy == baseTy
        return EscapePlace(root, field: if (precise) { field } else { ESCAPE_ANY_PROJECTION })
    }

    private func Field(expr: ExprId): UInt32 {
        let path = body.Payload(expr)
        if (path.len == 0) { return ARENA_INVALID_ID }
        let field = body.WordAt(path, 0)
        if (field >= UInt64(ARENA_INVALID_ID)) { return ARENA_INVALID_ID }
        return UInt32(field)
    }

    private func Read(result: ValId, base: ValId, field!: UInt32 = ARENA_INVALID_ID, projection!: Bool = false): Unit {
        if (!tracked[Int64(ArenaValueIndex(result))]) { return }
        let baseOrigins = OriginsOpt(base) ?? return ()
        if (baseOrigins.isEmpty()) { return }
        let out = EnsureOrigins(result)
        for (origin in baseOrigins) {
            if (origin == ESCAPE_UNKNOWN) {
                Add(out, ESCAPE_UNKNOWN)
                continue
            }
            let place = if (projection) { Project(origin, field, base) } else { origin }
            let root = EscapeRoot(place)
            if (let Some(location) <- LocationOpt(root)) {
                IncludeOpt(out, location.contents)
                let index = EscapeField(place)
                if (let Some(fields) <- location.fieldContents) {
                    if (index < ESCAPE_FIELD_LIMIT) {
                        if (let Some(contents) <- fields.get(index)) { Include(out, contents) }
                    } else {
                        for ((_, contents) in fields) { Include(out, contents) }
                    }
                }
                if (location.unknownWrites || location.heap.isSome()) { Add(out, ESCAPE_UNKNOWN) }
            }
            if (ParamSlot(root) >= 0) {
                Add(out, ESCAPE_UNKNOWN)
                Add(out, EscapePlace(root))
                // Incoming parameters may alias one another.
                Include(out, callerContents)
            }
        }
    }

    private func Write(source: ValId, dest: ValId, field: UInt32, inExclave: Bool,
        projection!: Bool = false): Unit {
        let destOrigins = OriginsOpt(dest) ?? return ()
        if (destOrigins.isEmpty()) { return }
        let sourcesOpt = OriginsOpt(source)
        let hasSources = match (sourcesOpt) {
            case Some(s) => !s.isEmpty()
            case None => false
        }
        for (origin in destOrigins) {
            if (insertAttemptsLeft == 0) { return }
            if (origin == ESCAPE_UNKNOWN) {
                HeapValue(source, ArenaEscapeReason.GlobalStorage)
                continue
            }
            let place = if (projection) { Project(origin, field, dest) } else { origin }
            let root = EscapeRoot(place)
            let location = Location(root)
            let index = EscapeField(place)
            if (index < ESCAPE_FIELD_LIMIT && hasSources) {
                let fields = location.fieldContents ?? HashMap<UInt32, HashSet<UInt64>>()
                let contents = fields.get(index) ?? HashSet<UInt64>()
                IncludeOpt(contents, sourcesOpt)
                fields[index] = contents
                location.fieldContents = Some(fields)
            } else if (hasSources) {
                IncludeOpt(location.EnsureContents(), sourcesOpt)
            }
            if (inExclave && root == rootReturn) { Return(location, true) }
            let pSlot = ParamSlot(root)
            if (pSlot >= 0) {
                IncludeOpt(callerContents, sourcesOpt)
                let fieldIndex = EscapeField(place)
                let effect = EscapePlace(UInt32(pSlot),
                    field: if (fieldIndex < ESCAPE_FIELD_LIMIT) { fieldIndex } else { ARENA_INVALID_ID })
                if (let Some(sources) <- sourcesOpt) {
                    for (srcOrigin in sources where srcOrigin != ESCAPE_UNKNOWN) {
                        Add(Location(EscapeRoot(srcOrigin)).EnsureFields(), effect)
                    }
                }
            }
        }
    }

    private func Visit(expr: ExprId): Unit {
        let row = body.ReadExpr(expr)
        let result = row.result
        let opcode = ArenaExprKind(row.kind)
        match (opcode) {
            case ExprKind.ALLOCATE | ExprKind.TRY_ALLOCATE | ExprKind.RAW_ARRAY_ALLOCATE |
                ExprKind.TRY_RAW_ARRAY_ALLOCATE | ExprKind.GOTO | ExprKind.BRANCH | ExprKind.MULTIBRANCH |
                ExprKind.START_REGION | ExprKind.END_REGION | ExprKind.DEBUGEXPR | ExprKind.EXCLAVE => ()
            case ExprKind.CONSTANT =>
                if (tracked[Int64(ArenaValueIndex(result))]) { Add(EnsureOrigins(result), ESCAPE_UNKNOWN) }
            case ExprKind.LOAD | ExprKind.UNBOX_TO_VALUE =>
                Read(result, body.Operand(expr, 0))
            case ExprKind.FIELD | ExprKind.FIELD_BY_NAME =>
                let base = body.Operand(expr, 0)
                if (EscapeInlineAggregate(types, TypeOf(base))) {
                    CopyResult(result, base)
                } else {
                    let field = if (opcode == ExprKind.FIELD) { Field(expr) } else { ARENA_INVALID_ID }
                    Read(result, base, field: field, projection: true)
                }
            case ExprKind.GET_ELEMENT_REF | ExprKind.GET_ELEMENT_BY_NAME | ExprKind.UNBOX_TO_REF =>
                let field = if (opcode == ExprKind.GET_ELEMENT_REF) { Field(expr) } else { ARENA_INVALID_ID }
                let base = body.Operand(expr, 0)
                if (let Some(baseOrigins) <- OriginsOpt(base) && !baseOrigins.isEmpty()) {
                    let out = EnsureOrigins(result)
                    for (place in baseOrigins) { Add(out, Project(place, field, base)) }
                }
            case ExprKind.STORE | ExprKind.STORE_ELEMENT_REF | ExprKind.STORE_ELEMENT_BY_NAME =>
                let field = if (opcode == ExprKind.STORE_ELEMENT_REF) { Field(expr) } else { ARENA_INVALID_ID }
                Write(body.Operand(expr, 0), body.Operand(expr, 1), field, Scope(expr)[1],
                    projection: opcode != ExprKind.STORE)
            case ExprKind.RAW_ARRAY_LITERAL_INIT =>
                for (i in 1u32..body.FirstSuccessor(expr)) {
                    Write(body.Operand(expr, i), body.Operand(expr, 0), ARENA_INVALID_ID, false)
                }
                CopyResult(result, body.Operand(expr, 0))
            case ExprKind.RAW_ARRAY_INIT_BY_VALUE =>
                Write(body.Operand(expr, 2), body.Operand(expr, 0), ARENA_INVALID_ID, false)
                CopyResult(result, body.Operand(expr, 0))
            case ExprKind.TUPLE | ExprKind.VARRAY =>
                for (i in 0..body.FirstSuccessor(expr)) {
                    CopyResult(result, body.Operand(expr, i))
                }
            case ExprKind.BOX =>
                let source = body.Operand(expr, 0)
                if (let Some(srcOrigins) <- OriginsOpt(source) && !srcOrigins.isEmpty()) {
                    Include(Location(result).EnsureContents(), srcOrigins)
                }
                // BOX can lower to an identity conversion for references.
                CopyResult(result, source)
            case ExprKind.CLASS_STATIC_CAST | ExprKind.GET_INSTANTIATE_VALUE =>
                CopyResult(result, body.Operand(expr, 0))
            case ExprKind.NUMERIC_CAST | ExprKind.TRY_NUMERIC_CAST =>
                let source = body.Operand(expr, 0)
                if (EscapeManagedRef(types, TypeOf(source)) && EscapeManagedRef(types, TypeOf(result))) {
                    CopyResult(result, source)
                } else {
                    Opaque(expr, ArenaEscapeReason.UnsupportedExpression)
                }
            case ExprKind.CAST_TO_GENERIC | ExprKind.CAST_TO_CONCRETE =>
                CopyResult(result, body.Operand(expr, 0))
                UnknownResult(result)
            case ExprKind.EXIT =>
                if (body.FirstSuccessor(expr) == 0) { return }
                let (group, inExclave) = Scope(expr)
                if (group == body.RootGroup()) { ReturnValue(body.Operand(expr, 0), inExclave) }
                else { HeapValue(body.Operand(expr, 0), ArenaEscapeReason.ClosureCapture) }
            case ExprKind.APPLY | ExprKind.TRY_APPLY => Apply(expr)
            case ExprKind.INVOKE | ExprKind.TRY_INVOKE | ExprKind.INVOKESTATIC | ExprKind.TRY_INVOKESTATIC =>
                Opaque(expr, ArenaEscapeReason.OpaqueCall)
            case ExprKind.SPAWN | ExprKind.TRY_SPAWN => Opaque(expr, ArenaEscapeReason.Spawn)
            case ExprKind.RAISE_EXCEPTION | ExprKind.GET_EXCEPTION => Opaque(expr, ArenaEscapeReason.Exception)
            case ExprKind.INSTANCEOF | ExprKind.NOT | ExprKind.BITNOT | ExprKind.NEG |
                ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.DIV | ExprKind.MOD | ExprKind.EXP |
                ExprKind.LSHIFT | ExprKind.RSHIFT | ExprKind.BITAND | ExprKind.BITOR | ExprKind.BITXOR |
                ExprKind.LT | ExprKind.GT | ExprKind.LE | ExprKind.GE | ExprKind.EQUAL | ExprKind.NOTEQUAL |
                ExprKind.AND | ExprKind.OR | ExprKind.TRY_NEG | ExprKind.TRY_ADD | ExprKind.TRY_SUB | ExprKind.TRY_MUL |
                ExprKind.TRY_DIV | ExprKind.TRY_MOD | ExprKind.TRY_EXP | ExprKind.TRY_LSHIFT | ExprKind.TRY_RSHIFT =>
                UnknownResult(result)
            // GET_RTTI loads the immutable TypeInfo header word; it neither stores nor
            // publishes the receiver, so devirtualization guards keep it local.
            case ExprKind.GET_RTTI | ExprKind.GET_RTTI_STATIC => UnknownResult(result)
            case ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC =>
                let kind = ArenaPayloadIntrinsic(body, expr)
                match (kind) {
                    case IntrinsicKind.ARRAY_SIZE | IntrinsicKind.OBJECT_REFEQ | IntrinsicKind.RAW_ARRAY_REFEQ |
                        IntrinsicKind.IS_NULL => return
                    case IntrinsicKind.OBJECT_AS =>
                        CopyResult(result, body.Operand(expr, 0))
                        return
                    // Element accesses touch only the payload of the raw array in
                    // operand 0. They neither publish nor retain the array itself,
                    // so it keeps its state. Elements flow through the array's
                    // contents exactly as for LOAD and STORE, so a stored value
                    // escapes when the array does and a loaded element aliases
                    // everything stored into the array. CodeGen tells gets from
                    // sets by arity, so any other shape stays opaque.
                    case IntrinsicKind.ARRAY_GET | IntrinsicKind.ARRAY_GET_UNCHECKED =>
                        if (body.FirstSuccessor(expr) == 2) {
                            if (result != ARENA_INVALID_ID) { Read(result, body.Operand(expr, 0)) }
                            return
                        }
                    case IntrinsicKind.ARRAY_SET | IntrinsicKind.ARRAY_SET_UNCHECKED =>
                        if (body.FirstSuccessor(expr) == 3) {
                            Write(body.Operand(expr, 2), body.Operand(expr, 0), ARENA_INVALID_ID, Scope(expr)[1])
                            return
                        }
                    // The element address is an imprecise projection of the array,
                    // like GET_ELEMENT_REF, so loads and stores through it reach
                    // the same contents as ARRAY_GET and ARRAY_SET.
                    case IntrinsicKind.ARRAY_GET_REF_UNCHECKED =>
                        if (body.FirstSuccessor(expr) == 2 && result != ARENA_INVALID_ID) {
                            let base = body.Operand(expr, 0)
                            if (let Some(baseOrigins) <- OriginsOpt(base) && !baseOrigins.isEmpty()) {
                                let out = EnsureOrigins(result)
                                for (place in baseOrigins) { Add(out, Project(place, ARENA_INVALID_ID, base)) }
                            }
                            return
                        }
                    case _ => ()
                }
                let intrinsic = ArenaIntrinsicOrdinal(kind)
                let start = ArenaIntrinsicOrdinal(IntrinsicKind.REFLECTION_INTRINSIC_START_FLAG)
                let end = ArenaIntrinsicOrdinal(IntrinsicKind.REFLECTION_INTRINSIC_END_FLAG)
                Opaque(expr, if (start < intrinsic && intrinsic < end) { ArenaEscapeReason.Reflection }
                    else { ArenaEscapeReason.UnsupportedExpression })
            case ExprKind.LAMBDA =>
                for (capture in body.GetCapturedVariables(expr)) {
                    HeapValue(capture, ArenaEscapeReason.ClosureCapture)
                }
                for (i in 0..body.FirstSuccessor(expr)) {
                    HeapValue(body.Operand(expr, i), ArenaEscapeReason.ClosureCapture)
                }
            case _ => Opaque(expr, ArenaEscapeReason.UnsupportedExpression)
        }
    }

    private func CopyResult(result: ValId, source: ValId): Unit {
        if (result != ARENA_INVALID_ID && tracked[Int64(ArenaValueIndex(result))]) {
            if (let Some(srcOrigins) <- OriginsOpt(source) && !srcOrigins.isEmpty()) {
                Include(EnsureOrigins(result), srcOrigins)
            }
        }
    }

    private func UnknownResult(value: ValId): Unit {
        if (value != ARENA_INVALID_ID && tracked[Int64(ArenaValueIndex(value))]) {
            Add(EnsureOrigins(value), ESCAPE_UNKNOWN)
        }
    }

    private func Opaque(expr: ExprId, reason: ArenaEscapeReason): Unit {
        for (i in 0..body.FirstSuccessor(expr)) { HeapValue(body.Operand(expr, i), reason) }
        UnknownResult(body.ReadExpr(expr).result)
    }

    private func Apply(expr: ExprId): Unit {
        let target = body.Operand(expr, 0)
        if (ArenaValueTag(target) != ARENA_FUNCTION) {
            Opaque(expr, ArenaEscapeReason.OpaqueCall)
            return
        }
        let id = body.ReadValue(target).meta
        let decl = types.ReadFunction(id)
        let attrs = (decl.attrBits, decl.attrHigh)
        if (decl.packageName != ARENA_INVALID_ID && types.ReadString(decl.packageName) == REFLECT_PACKAGE_NAME) {
            Opaque(expr, ArenaEscapeReason.Reflection)
            return
        }
        let count = body.FirstSuccessor(expr) - 1
        if (ArenaHasAttr(attrs, Attribute.FOREIGN) || ArenaHasAttr(attrs, Attribute.JAVA_FOREIGN) ||
            ArenaHasAttr(attrs, Attribute.OBJ_C_FOREIGN) || ArenaHasAttr(attrs, Attribute.IMPORTED) ||
            decl.isCFFIWrapper || decl.signature == ARENA_INVALID_ID || IsCFunc(types, decl.signature)) {
            return Opaque(expr, ArenaEscapeReason.OpaqueCall)
        }
        let effects = summaries.get(id) ?? return Opaque(expr, ArenaEscapeReason.OpaqueCall)
        if (effects.ParameterCount() != Int64(count)) { return Opaque(expr, ArenaEscapeReason.OpaqueCall) }
        if (effects.widened) {
            Opaque(expr, ArenaEscapeReason.AnalysisLimit)
            return
        }
        let result = body.ReadExpr(expr).result
        let (_, inExclave) = Scope(expr)
        UnknownResult(result)
        for (i in 0..count) {
            let arg = body.Operand(expr, i + 1)
            // Summaries describe argument flows, but the callee can also
            // introduce a reference from a global or a fresh allocation.
            if (let Some(argOrigins) <- OriginsOpt(arg)) {
                for (place in argOrigins where place != ESCAPE_UNKNOWN) {
                    let location = Location(EscapeRoot(place))
                    if (!location.unknownWrites) {
                        location.unknownWrites = true
                        changed = true
                    }
                }
            }
            if (effects.EscapesToHeap(Int64(i))) { HeapValue(arg, ArenaEscapeReason.CalleeHeap) }
            if (effects.FlowsToReturn(Int64(i))) { CopyResult(result, arg) }
            if (effects.FlowsToCallerRegion(Int64(i))) {
                if (let Some(argOrigins) <- OriginsOpt(arg)) {
                    for (place in argOrigins where place != ESCAPE_UNKNOWN) {
                        RetainInCallerRegion(Location(EscapeRoot(place)))
                    }
                }
            }
            for (place in effects.FieldEffects(Int64(i))) {
                let dest = body.Operand(expr, EscapeRoot(place) + 1)
                Write(arg, dest, EscapeField(place), inExclave, projection: EscapeField(place) != ARENA_INVALID_ID)
            }
        }
    }

    private func AllocationRejection(expr: ExprId): Option<ArenaEscapeReason> {
        let kind = ArenaKind(body, expr)
        if (kind == ExprKind.BOX) {
            if (FixedLayout(TypeOf(body.Operand(expr, 0)), ESCAPE_LAYOUT_DEPTH)) { return None }
            return Some(ArenaEscapeReason.DynamicLayout)
        }

        let ty = ArenaPayloadType(body, expr)
        if (kind == ExprKind.RAW_ARRAY_ALLOCATE || kind == ExprKind.TRY_RAW_ARRAY_ALLOCATE) {
            if (ArenaArrayConstant(body, body.Operand(expr, 0)).isNone()) {
                return Some(ArenaEscapeReason.DynamicLayout)
            }
        } else if (ArenaTypeIs(types, ty, TypeKind.TYPE_CLASS)) {
            return ClassRejection(ty, ESCAPE_LAYOUT_DEPTH)
        }
        if (!FixedLayout(ty, ESCAPE_LAYOUT_DEPTH)) { return Some(ArenaEscapeReason.DynamicLayout) }
        return None
    }

    private func ClassRejection(ty: ChirTypeId, depth: Int64): Option<ArenaEscapeReason> {
        // The arguments must be concrete here. Whether each member then has a
        // fixed layout is checked against the member types they produce.
        if (!ArenaTypeIs(types, ty, TypeKind.TYPE_CLASS) || IsGenericRelated(types, ty)) {
            return Some(ArenaEscapeReason.DynamicLayout)
        }
        let owner = ArenaConcreteClass.Of(types, ty) ?? return Some(ArenaEscapeReason.DynamicLayout)
        return ClassRejection(owner, depth, inherited: false)
    }

    private func ClassRejection(owner: ArenaConcreteClass, depth: Int64, inherited!: Bool): Option<ArenaEscapeReason> {
        if (depth == 0) { return Some(ArenaEscapeReason.DynamicLayout) }
        let def = owner.def
        let generic = if (def.genericDecl == ARENA_INVALID_ID) { def } else { types.ReadDefinition(def.genericDecl) }
        if (generic.packageName != ARENA_INVALID_ID && def.sourceName != ARENA_INVALID_ID) {
            let home = types.ReadString(generic.packageName)
            let name = types.ReadString(def.sourceName)
            if ((home == REF_PACKAGE_NAME && name == STD_LIB_WEAK_REF) ||
                (home == CORE_PACKAGE_NAME && name == "FinalReference")) {
                return Some(ArenaEscapeReason.WeakOrFinalizable)
            }
        }
        if (owner.DeclaresFinalizer()) { return Some(ArenaEscapeReason.WeakOrFinalizable) }
        // Object is imported by every package except std.core and has no fields.
        if (inherited && IsObject(types, def.typeId)) { return None }
        if (def.superClass != ARENA_INVALID_ID) {
            let parent = owner.Superclass() ?? return Some(ArenaEscapeReason.DynamicLayout)
            if (let Some(reason) <- ClassRejection(parent, depth - 1, inherited: true)) { return Some(reason) }
        }
        // A concrete instantiation must have its own complete member table.
        // Imported finalizer registrations remain observable uses in CHIR.
        if (ArenaForeignLayout(def) || ArenaForeignLayout(generic) ||
            def.members.len != generic.members.len || !FixedMembers(owner, depth - 1)) {
            return Some(ArenaEscapeReason.DynamicLayout)
        }
        return None
    }

    private func FixedMembers(owner: ArenaConcreteClass, depth: Int64): Bool {
        if (!owner.HasExpectedArity()) { return false }
        let frame = LayoutSubstFrame(owner.def, owner.TypeArgs(), None)
        for (i in 0..owner.def.members.len) {
            if (!FixedTypeLayout(owner.RawMemberType(i), Some(frame), depth)) { return false }
        }
        return true
    }

    private func FixedStructMembers(frame: LayoutSubstFrame, depth: Int64): Bool {
        if (!frame.HasExpectedArity(types)) { return false }
        for (i in 0..frame.def.members.len) {
            let memberTy = types.ReadMember(types.DeclarationIdAt(frame.def.members, i)).typeId
            if (!FixedTypeLayout(memberTy, Some(frame), depth)) { return false }
        }
        return true
    }

    private func FixedEnumPayloads(frame: LayoutSubstFrame, depth: Int64): Bool {
        if (!frame.HasExpectedArity(types)) { return false }
        for (i in 0..frame.def.constructors.len) {
            let ctor = types.ReadEnumConstructor(types.DeclarationIdAt(frame.def.constructors, i))
            for (j in 0..ctor.payloadTypes.len) {
                let payloadTy = types.DeclarationIdAt(ctor.payloadTypes, j)
                if (!FixedTypeLayout(payloadTy, Some(frame), depth)) { return false }
            }
        }
        return true
    }

    private func AllGenericsBound(ty: ChirTypeId, env: Option<LayoutSubstFrame>, depth: Int64): Bool {
        if (depth == 0 || ty == ARENA_INVALID_ID) { return false }
        if (!IsGenericRelated(types, ty)) { return true }
        let frame = env ?? return false
        let row = types.ReadType(ty)
        if (row.typeKind == TypeKind.TYPE_GENERIC) {
            let bound = frame.BoundArgument(types, ty) ?? return false
            return AllGenericsBound(bound, frame.parent, depth - 1)
        }
        for (i in 0..row.argLen) {
            if (!AllGenericsBound(types.TypeArgument(ty, i), env, depth - 1)) { return false }
        }
        return true
    }

    private func FixedLayout(ty: ChirTypeId, depth: Int64): Bool {
        FixedTypeLayout(ty, None, depth)
    }

    private func FixedTypeLayout(ty: ChirTypeId, env: Option<LayoutSubstFrame>, depth: Int64): Bool {
        if (depth == 0 || ty == ARENA_INVALID_ID) { return false }
        if (EscapePlainValue(types, ty)) { return true }
        let row = types.ReadType(ty)
        if (row.typeKind == TypeKind.TYPE_GENERIC) {
            let frame = env ?? return false
            let bound = frame.BoundArgument(types, ty) ?? return false
            return FixedTypeLayout(bound, frame.parent, depth - 1)
        }
        if (env.isSome() && !IsGenericRelated(types, ty)) {
            return FixedTypeLayout(ty, None, depth)
        }
        return match (row.typeKind) {
            case TypeKind.TYPE_CSTRING => true
            case TypeKind.TYPE_CLASS | TypeKind.TYPE_RAWARRAY | TypeKind.TYPE_BOXTYPE | TypeKind.TYPE_FUNC |
                TypeKind.TYPE_CPOINTER =>
                AllGenericsBound(ty, env, depth)
            case TypeKind.TYPE_REFTYPE | TypeKind.TYPE_TUPLE | TypeKind.TYPE_VARRAY =>
                for (i in 0..row.argLen) {
                    if (!FixedTypeLayout(types.TypeArgument(ty, i), env, depth - 1)) { return false }
                }
                true
            case TypeKind.TYPE_STRUCT =>
                if (row.defId == ARENA_INVALID_ID) { return false }
                let rawArgs = Array<ChirTypeId>(Int64(row.argLen), { i => types.TypeArgument(ty, UInt32(i)) })
                for (arg in rawArgs where !AllGenericsBound(arg, env, depth - 1)) { return false }
                let frame = LayoutSubstFrame(types.ReadDefinition(row.defId), rawArgs, env)
                !frame.def.isInterface && FixedStructMembers(frame, depth - 1)
            case TypeKind.TYPE_ENUM =>
                if (row.defId == ARENA_INVALID_ID) { return false }
                let rawArgs = Array<ChirTypeId>(Int64(row.argLen), { i => types.TypeArgument(ty, UInt32(i)) })
                for (arg in rawArgs where !AllGenericsBound(arg, env, depth - 1)) { return false }
                let frame = LayoutSubstFrame(types.ReadDefinition(row.defId), rawArgs, env)
                FixedEnumPayloads(frame, depth - 1)
            case _ => false
        }
    }

    private func State(value: ValId): ArenaEscapeState {
        var state = if (ParamSlot(value) >= 0) { ArenaEscapeState.ArgEscape } else { ArenaEscapeState.NoEscape }
        if (let Some(origins) <- OriginsOpt(value)) {
            for (place in origins) {
                if (place == ESCAPE_UNKNOWN) { return ArenaEscapeState.GlobalEscape }
                let root = EscapeRoot(place)
                if (let Some(location) <- LocationOpt(root)) {
                    if (location.heap.isSome()) { return ArenaEscapeState.GlobalEscape }
                    if (ParamSlot(root) >= 0 || location.returned || location.region || location.HasFieldEffects()) {
                        state = ArenaEscapeState.ArgEscape
                    }
                } else if (ParamSlot(root) >= 0) {
                    state = ArenaEscapeState.ArgEscape
                }
            }
        }
        return state
    }

    // Unlike a getter, a reader of a scalar address can have arbitrary
    // other effects. The call stays in place and receives the scalar slot.
    private func ScalarReader(summary: ArenaEscapeSummary): Option<(Int64, ChirTypeId)> {
        for (i in 0..params.size where summary.IsNonCapturing(i)) {
            let param = params[i]
            let ty = TypeOf(param)
            if (!IsRef(types, ty) || !ArenaIsScalarType(types, StripRef(types, ty))) { continue }
            var reads = false
            for (u in 0..body.ReadValue(param).userLen) {
                let kind = ArenaKind(body, body.User(param, u))
                if (kind == ExprKind.DEBUGEXPR) { continue }
                reads = kind == ExprKind.LOAD
                if (!reads) { break }
            }
            if (reads) { return Some((i, ty)) }
        }
        return None
    }

    private func Getter(summary: ArenaEscapeSummary): Option<(Int64, ChirTypeId, UInt64)> {
        if (params.isEmpty() || body.RootGroup() == ARENA_INVALID_ID) { return None }
        let group = body.ReadGroup(body.RootGroup())
        if (group.blockLen != 1) { return None }
        let block = body.ReadBlock(group.entry)
        if (block.flags != 0 || block.lastExpr == ARENA_INVALID_ID ||
            ArenaKind(body, block.lastExpr) != ExprKind.EXIT) { return None }
        // Accept both FIELD + EXIT and the ordinary lowered form with a
        // return slot and GET_ELEMENT_REF + LOAD. Account for every operation.
        let slot = group.returnValue
        var field = block.firstExpr
        while (field != block.lastExpr && ArenaKind(body, field) == ExprKind.DEBUGEXPR) {
            field = body.ReadLink(field).next
        }
        if (slot != ARENA_INVALID_ID) {
            if (ArenaKind(body, field) != ExprKind.ALLOCATE || body.ReadExpr(field).result != slot) { return None }
            field = body.ReadLink(field).next
        }
        var read = field
        if (ArenaKind(body, field) == ExprKind.GET_ELEMENT_REF) {
            read = body.ReadLink(field).next
            if (ArenaKind(body, read) != ExprKind.LOAD ||
                body.Operand(read, 0) != body.ReadExpr(field).result) { return None }
        } else if (ArenaKind(body, field) != ExprKind.FIELD) { return None }
        let result = body.ReadExpr(read).result
        if (body.Payload(field).len != 1 || !ArenaIsScalarType(types, TypeOf(result))) { return None }
        let next = body.ReadLink(read).next
        if (slot == ARENA_INVALID_ID) {
            if (next != block.lastExpr || body.OperandCount(next) != 1 ||
                body.Operand(next, 0) != result) { return None }
        } else if (ArenaKind(body, next) != ExprKind.STORE || body.Operand(next, 0) != result ||
            body.Operand(next, 1) != slot || body.ReadLink(next).next != block.lastExpr ||
            body.OperandCount(block.lastExpr) != 0) { return None }
        let base = body.Operand(field, 0)
        let index = Int64(ParamSlot(base))
        if (index < 0 || !summary.IsNonCapturing(index)) { return None }
        return Some((index, TypeOf(base), body.WordAt(body.Payload(field), 0)))
    }

    private func Snapshot(widen: Bool): ArenaEscapeFunctionFacts {
        let summary = ArenaEscapeSummary(params.size, widened: widen)
        if (!widen) {
            for (i in 0..params.size) {
                if (let Some(location) <- LocationOpt(params[i])) {
                    summary.Record(i, location.heap.isSome(), location.returned, location.callerStorage, location.fields)
                }
            }
            summary.getter = Getter(summary)
            summary.scalarReader = ScalarReader(summary)
        }
        let states = values.map({ value => if (widen) { ArenaEscapeState.GlobalEscape } else { State(value) } })
        let regions = values.map({ value =>
            if (let Some(loc) <- LocationOpt(value) && loc.region) { return true }
            if (let Some(origins) <- OriginsOpt(value)) {
                for (place in origins where place != ESCAPE_UNKNOWN) {
                    if (let Some(rootLoc) <- LocationOpt(EscapeRoot(place)) && rootLoc.region) { return true }
                }
            }
            false
        })
        let candidates = ArrayList<ValId>()
        let rejected = ArrayList<ArenaRejectedAllocation>()
        for (expr in allocations) {
            let value = body.ReadExpr(expr).result
            let index = Int64(ArenaValueIndex(value))
            let state = states[index]
            if (state.IsNoEscape()) {
                if (let Some(reason) <- rejectedLayouts.get(expr)) {
                    rejected.add(ArenaRejectedAllocation(body.FunctionId(), expr, value, state, reason))
                } else { candidates.add(value) }
            } else {
                var reason = if (regions[index]) { ArenaEscapeReason.CallerRegion } else { ArenaEscapeReason.CallerVisible }
                if (let Some(origins) <- OriginsOpt(value)) {
                    for (place in origins) {
                        if (place == ESCAPE_UNKNOWN) { reason = ArenaEscapeReason.GlobalStorage }
                        else if (let Some(rootLoc) <- LocationOpt(EscapeRoot(place)) && let Some(leak) <- rootLoc.heap) {
                            reason = leak
                            break
                        }
                    }
                }
                if (widen) { reason = ArenaEscapeReason.AnalysisLimit }
                rejected.add(ArenaRejectedAllocation(body.FunctionId(), expr, value, state, reason))
            }
        }
        return ArenaEscapeFunctionFacts(values, states, modes, regions, candidates.toArray(), rejected.toArray(), summary)
    }
}

private class LayoutSubstFrame {
    let def: DefSlot
    let rawArgs: Array<ChirTypeId>
    let parent: Option<LayoutSubstFrame>

    init(def: DefSlot, rawArgs: Array<ChirTypeId>, parent: Option<LayoutSubstFrame>) {
        this.def = def
        this.rawArgs = rawArgs
        this.parent = parent
    }

    func HasExpectedArity(types: ChirTypeReader): Bool {
        let arity = if (def.genericParams.len != 0) {
            def.genericParams.len
        } else if (def.typeId == ARENA_INVALID_ID) {
            0u32
        } else {
            types.ReadType(def.typeId).argLen
        }
        return Int64(arity) == rawArgs.size
    }

    func BoundArgument(types: ChirTypeReader, ty: ChirTypeId): Option<ChirTypeId> {
        for (i in 0..rawArgs.size) {
            let param = if (def.genericParams.len != 0) {
                if (UInt32(i) < def.genericParams.len) { types.DeclarationIdAt(def.genericParams, UInt32(i)) }
                else { ARENA_INVALID_ID }
            } else if (def.typeId != ARENA_INVALID_ID && UInt32(i) < types.ReadType(def.typeId).argLen) {
                types.TypeArgument(def.typeId, UInt32(i))
            } else {
                ARENA_INVALID_ID
            }
            if (param == ty) {
                return if (rawArgs[i] == ARENA_INVALID_ID) { None } else { Some(rawArgs[i]) }
            }
        }
        return None
    }
}
