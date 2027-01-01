package cjcj::chir.opt

import cjcj::chir.*
import cjcj::basic.OptRemarks
import cjcj::utils.CORE_PACKAGE_NAME
import std.collection.*
import std.sort.sort

private func ArenaSroaAttrMask(attrs: Array<Attribute>): (UInt64, UInt64) {
    var lo = 0u64
    var hi = 0u64
    for (attr in attrs) {
        let index = AttributeIndex(attr)
        let bit = 1u64 << UInt64(index % 64)
        if (index < 64) { lo |= bit } else { hi |= bit }
    }
    return (lo, hi)
}

private let ARENA_SROA_FOREIGN_ATTR_MASK: (UInt64, UInt64) = ArenaSroaAttrMask([
    Attribute.FOREIGN, Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT,
    Attribute.OBJ_C_FOREIGN, Attribute.OBJ_C_EXPORT
])

private const SROA_NO_PATH: Int32 = -1
private const SROA_BOX_FIELD: UInt64 = 0xFFFF_FFFF_FFFF_FFFFu64

// Compact trie encoding field access paths as dense Int32 IDs instead of
// slash-delimited Strings, eliminating string formatting, slicing, parsing,
// and String-keyed HashMap/HashSet lookups on every SROA candidate.
private class ArenaSroaPathTable {
    private let parents = ArrayList<Int32>()
    private let topMembers = ArrayList<Int32>()
    private let fieldIndices = ArrayList<UInt64>()
    private let depths = ArrayList<Int32>()
    private let accessed = ArrayList<Bool>()
    private let prefixed = ArrayList<Bool>()
    private var lookup: Option<HashMap<UInt64, Int32>> = None
    private var boxPath: Int32 = SROA_NO_PATH

    prop count: Int64 { get() { parents.size } }

    func BoxPath(): Int32 {
        if (boxPath != SROA_NO_PATH) { return boxPath }
        let id = Int32(parents.size)
        parents.add(SROA_NO_PATH)
        topMembers.add(id)
        fieldIndices.add(SROA_BOX_FIELD)
        depths.add(1i32)
        accessed.add(false)
        prefixed.add(false)
        boxPath = id
        return id
    }

    func IsBox(id: Int32): Bool { id != SROA_NO_PATH && id == boxPath }
    func Parent(id: Int32): Int32 { parents[Int64(id)] }
    func TopMember(id: Int32): Int32 { topMembers[Int64(id)] }
    func HasAccess(id: Int32): Bool { accessed[Int64(id)] }
    func HasPrefix(id: Int32): Bool { prefixed[Int64(id)] }
    func MarkAccess(id: Int32): Unit { accessed[Int64(id)] = true }
    func MarkPrefix(id: Int32): Unit { prefixed[Int64(id)] = true }

    func Step(parent: Int32, fieldIndex: UInt64): Int32 {
        let n = parents.size
        if (n <= 16 && lookup.isNone()) {
            for (i in 0..n) {
                if (parents[i] == parent && fieldIndices[i] == fieldIndex) { return Int32(i) }
            }
        } else if (fieldIndex < UInt64(UInt32.Max)) {
            let map = EnsureLookup()
            let key = (UInt64(UInt32(parent + 1)) << 32) | fieldIndex
            if (let Some(existing) <- map.get(key)) { return existing }
        } else {
            for (i in 0..n) {
                if (parents[i] == parent && fieldIndices[i] == fieldIndex) { return Int32(i) }
            }
        }
        let id = Int32(n)
        parents.add(parent)
        topMembers.add(if (parent == SROA_NO_PATH) { id } else { topMembers[Int64(parent)] })
        fieldIndices.add(fieldIndex)
        depths.add(if (parent == SROA_NO_PATH) { 1i32 } else { depths[Int64(parent)] + 1i32 })
        accessed.add(false)
        prefixed.add(false)
        if (let Some(map) <- lookup && fieldIndex < UInt64(UInt32.Max)) {
            map[(UInt64(UInt32(parent + 1)) << 32) | fieldIndex] = id
        }
        return id
    }

    private func EnsureLookup(): HashMap<UInt64, Int32> {
        if (let Some(map) <- lookup) { return map }
        let map = HashMap<UInt64, Int32>()
        for (i in 0..parents.size) {
            let fi = fieldIndices[i]
            if (fi < UInt64(UInt32.Max)) {
                map[(UInt64(UInt32(parents[i] + 1)) << 32) | fi] = Int32(i)
            }
        }
        lookup = Some(map)
        return map
    }

    func SubIndices(id: Int32): Array<UInt64> {
        let len = Int64(depths[Int64(id)] - 1)
        if (len <= 0) { return Array<UInt64>() }
        let out = Array<UInt64>(len, repeat: 0u64)
        var cur = id
        var pos = len - 1
        while (pos >= 0) {
            out[pos] = fieldIndices[Int64(cur)]
            cur = parents[Int64(cur)]
            pos--
        }
        return out
    }
}

// A cross-CFG split gives every accessed field an entry-block local and a
// store at the allocation site. Independent scalar slots promote cleanly.
// Keep the smaller limit for whole composites that may require frame storage.
let ARENA_SROA_MAX_COMPOSITE_WIDTH: Int64 = 8
let ARENA_SROA_MAX_CFG_SLOTS_PER_ALLOCATION: Int64 = 32
let ARENA_SROA_MIN_CFG_SLOT_BUDGET: Int64 = ARENA_SROA_MAX_CFG_SLOTS_PER_ALLOCATION
let ARENA_SROA_CFG_SLOTS_PER_CANDIDATE: Int64 = 3
let ARENA_SROA_AGGREGATE_DEPTH: Int64 = 8

public class ArenaScalarReplacement {
    public static func RunOnPackage(pkg: ChirArenaPackage, jobs!: Int64 = 1): Int64 {
        let dropped = pkg.typeArena.WithReadOnlyTypes({ =>
            RunArenaLocalPass(pkg, jobs, { body => DropNoopRegistrations(body) })
        })
        // Lock-free type reads for the parallel escape workers; the analysis
        // never interns types.
        let analysis = pkg.typeArena.WithReadOnlyTypes({ => ArenaEscapeAnalysis.AnalyzePackage(pkg, jobs: jobs) })
        let linear = pkg.typeArena.WithReadOnlyTypes({ =>
            RunArenaLocalPass(pkg, jobs, { body =>
                let facts = analysis.FunctionFacts(body.FunctionId()) ?? return 0
                Rewrite(body, facts, acrossCFG: false, analysis: Some(analysis))
            })
        })
        // The CFG rewrite may intern new scalar slot types and zero constants
        // into the shared type arena. Visit bodies in declaration order on one
        // worker so shared IDs do not depend on scheduling; keep jobs at 1.
        return dropped + linear + RunArenaLocalPass(pkg, 1, { body =>
            let facts = analysis.FunctionFacts(body.FunctionId()) ?? return 0
            Rewrite(body, facts, acrossCFG: true, analysis: Some(analysis))
        })
    }

    public static func Run(body: ChirFuncArena): Int64 {
        let dropped = DropNoopRegistrations(body)
        let facts = ArenaEscapeAnalysis.AnalyzeFunction(body)
        dropped + Rewrite(body, facts, acrossCFG: false) + Rewrite(body, facts, acrossCFG: true)
    }

    // Object.init registers its receiver for finalization, and inlining copies
    // that call next to every allocation. The runtime ignores objects whose
    // class has no ~init(), but the call still looks like an escape. Drop it
    // when the receiver is an allocation of a class that can never have one.
    // Any other receiver may be a finalizable subclass and keeps its call.
    private static func DropNoopRegistrations(body: ChirFuncArena): Int64 {
        if (body.RootGroup() == ARENA_INVALID_ID) { return 0 }
        let noop = ArrayList<ExprId>()
        for (expr in 0..body.ExprCount() where !body.IsDeleted(expr) && IsRegistration(body, expr)) {
            if (IsNeverFinalized(body, body.Operand(expr, 0))) { noop.add(expr) }
        }
        if (noop.isEmpty()) { return 0 }
        let protectedValues = ArenaOptProtectedValues(body)
        var changed = 0i64
        for (expr in noop) {
            let result = body.ReadExpr(expr).result
            let receiver = body.Operand(expr, 0)
            if (result == ARENA_INVALID_ID || protectedValues.contains(result) ||
                body.ReadValue(result).typeId != body.ReadValue(receiver).typeId) { continue }
            if (changed == 0) { body.Unfreeze() }
            body.ReplaceUses(result, receiver)
            body.RemoveExpr(expr)
            changed++
        }
        if (changed != 0) { ChirArenaVerifier.Verify(body) }
        return changed
    }

    private static func IsRegistration(body: ChirFuncArena, expr: ExprId): Bool {
        ArenaKind(body, expr) == ExprKind.INTRINSIC &&
            ArenaPayloadIntrinsic(body, expr) == IntrinsicKind.REGISTER_FINALIZER
    }

    private static func IsNeverFinalized(body: ChirFuncArena, receiver: ValId): Bool {
        let types = body.Types()
        var value = receiver
        while (true) {
            let def = body.ReadValue(value).defExpr
            if (def == ARENA_INVALID_ID || body.IsDeleted(def)) { return false }
            if (ArenaKind(body, def) == ExprKind.ALLOCATE) {
                let ty = ArenaPayloadType(body, def)
                if (!IsClass(types, ty)) { return false }
                let owner = ArenaConcreteClass.Of(types, ty) ?? return false
                if (owner.NeverFinalized()) { return true }
                // Codegen emits TypeInfo for a concrete generic instantiation
                // from this declaration's methods, even across packages. A
                // non-generic import can instead have opaque external metadata.
                let row = owner.def
                return ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.IMPORTED) &&
                    row.genericParams.len != 0 && owner.HasExpectedArity() && !IsGenericRelated(types, ty) &&
                    row.methods.len != 0 && !ArenaForeignLayout(row) && !owner.DeclaresFinalizer() &&
                    IsObject(types, row.superClass)
            }
            if (ArenaKind(body, def) != ExprKind.CLASS_STATIC_CAST && !IsRegistration(body, def)) { return false }
            value = body.Operand(def, 0)
        }
        return false
    }

    private static func Rewrite(body: ChirFuncArena, facts: ArenaEscapeFunctionFacts, acrossCFG!: Bool,
        analysis!: Option<ArenaEscapeAnalysis> = None): Int64 {
        let root = body.RootGroup()
        if (root == ARENA_INVALID_ID) { return 0 }
        if (!acrossCFG && OptRemarks.IsEnabled()) {
            for (item in facts.RejectedCandidates()) {
                let reason = if (item.state.IsNoEscape()) { "unsupported-layout" } else { "escapes" }
                OptRemarks.Record("sroa", false, ArenaRemarkName(body.Types(), body.FunctionId()), reason,
                    "allocation=${item.expr} cause=${item.reason.RemarkCode()}")
            }
        }
        let candidates = facts.NonEscapingAllocations()
        if (candidates.isEmpty()) { return 0 }
        let fn = body.Types().ReadFunction(body.FunctionId())
        if (ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.EXCLAVE)) { return 0 }

        let scalarizer = ArenaFieldScalarizer(body, root, acrossCFG, analysis)
        // Anti-bloat: cross-CFG splitting adds entry-block locals, so stop once
        // it has added a few locals for each candidate it started from.
        let scaled = ARENA_SROA_CFG_SLOTS_PER_CANDIDATE * Int64(candidates.size)
        scalarizer.slotBudget = if (scaled > ARENA_SROA_MIN_CFG_SLOT_BUDGET) { scaled } else {
            ARENA_SROA_MIN_CFG_SLOT_BUDGET
        }
        var changed = 0i64
        for (value in candidates) {
            // Escape analysis also checks fixed layout, weak references and
            // inherited finalizers. Keep region-managed storage in CHIR.
            if (facts.RegionEscape(value) || facts.LocalMode(value) != CHIRMode.NONE) {
                if (!acrossCFG && OptRemarks.IsEnabled()) {
                    OptRemarks.Record("sroa", false, ArenaRemarkName(body.Types(), body.FunctionId()),
                        "region-managed", "allocation=${body.ReadValue(value).defExpr}")
                }
                continue
            }
            if (acrossCFG) {
                if (scalarizer.RewriteCFG(value)) { changed++ }
                else if (OptRemarks.IsEnabled()) { scalarizer.ReportMiss(value) }
                continue
            }
            let plan = scalarizer.Plan(value) ?? continue
            if (changed == 0) { body.Unfreeze() }
            for ((expr, source) in plan where source != ARENA_INVALID_ID) {
                body.ReplaceUses(body.ReadExpr(expr).result, source)
            }
            if (OptRemarks.IsEnabled()) {
                OptRemarks.Record("sroa", true, ArenaRemarkName(body.Types(), body.FunctionId()),
                    "scalar-replaced", "allocation=${plan[0][0]} linear")
            }
            for (i in 0..plan.size) { body.RemoveExpr(plan[plan.size - 1 - i][0]) }
            changed++
        }
        if (changed != 0) { ChirArenaVerifier.Verify(body) }
        return changed
    }
}

private class ArenaFieldScalarizer {
    var slotBudget: Int64 = ARENA_SROA_MIN_CFG_SLOT_BUDGET
    private var addedSlots: Int64 = 0
    private var bloatGuard = false

    // A failed linear attempt may still succeed across the CFG. Report only the final miss.
    func ReportMiss(value: ValId): Unit {
        let alloc = body.ReadValue(value).defExpr
        if (alloc == ARENA_INVALID_ID || body.IsDeleted(alloc)) { return }
        var reason = "unsupported-use"
        if (bloatGuard) {
            reason = "bloat-guard"
            bloatGuard = false
        } else if (ArenaKind(body, alloc) == ExprKind.ALLOCATE) {
            let ty = ArenaPayloadType(body, alloc)
            if (!IsClass(types, ty) && !IsStruct(types, ty) && !IsTuple(types, ty)) { reason = "non-struct" }
        }
        OptRemarks.Record("sroa", false, ArenaRemarkName(types, body.FunctionId()), reason, "allocation=${alloc}")
    }

    private let body: ChirFuncArena
    private let types: ChirTypeReader
    private let root: GroupId
    private let entry: BlockId
    private let acrossCFG: Bool
    private let analysis: Option<ArenaEscapeAnalysis>
    private let params: HashSet<ValId>
    private let protectedValues: HashSet<ValId>
    private let order: ArrayList<Int64>
    private let segment: ArrayList<ExprId>
    private var dominators: Option<ArenaDominators> = None
    private let memberTypesCache = HashMap<ChirTypeId, Option<Array<ChirTypeId>>>()

    init(body: ChirFuncArena, root: GroupId, acrossCFG: Bool, analysis: Option<ArenaEscapeAnalysis>) {
        this.analysis = analysis
        this.body = body
        this.root = root
        this.acrossCFG = acrossCFG
        types = body.Types()
        let group = body.ReadGroup(root)
        entry = group.entry
        params = HashSet<ValId>(ArenaOptParameters(body, group))
        protectedValues = ArenaOptProtectedValues(body)
        order = ArrayList<Int64>(Int64(body.ExprCount()), { _ => -1 })
        segment = ArrayList<ExprId>(order.size, { _ => ARENA_INVALID_ID })
        IndexPaths(group)
    }

    // Each segment follows plain gotos into blocks with a unique predecessor.
    // The entry, joins, EH edges and region boundaries start a new segment.
    private func IndexPaths(group: GroupSlot): Unit {
        var position = 0i64
        for (i in 0..group.blockLen) {
            var block = ArenaBlockAt(body, group, i)
            if (LinearPredecessor(block, group.entry) != ARENA_INVALID_ID) { continue }
            var start = body.ReadBlock(block).firstExpr
            while (block != ARENA_INVALID_ID) {
                let row = body.ReadBlock(block)
                var expr = row.firstExpr
                while (expr != ARENA_INVALID_ID) {
                    let kind = ArenaKind(body, expr)
                    if (kind == ExprKind.START_REGION || kind == ExprKind.END_REGION) { start = expr }
                    order[Int64(expr)] = position
                    segment[Int64(expr)] = start
                    position++
                    expr = body.ReadLink(expr).next
                }
                if (row.lastExpr == ARENA_INVALID_ID || ArenaKind(body, row.lastExpr) != ExprKind.GOTO) { break }
                let next = body.ReadValue(body.Operand(row.lastExpr, 0)).meta
                if (LinearPredecessor(next, group.entry) != block) { break }
                block = next
            }
        }
    }

    // Later candidates look up every expression by id, including the ones inserted here.
    private func InsertAt(anchor: ExprId, kind: ExprKind, operands: Array<ValId>, result!: ValId = ARENA_INVALID_ID,
        payload!: Array<UInt64> = [], loc!: UInt64 = 0): Unit {
        let expr = body.InsertBefore(anchor, kind, operands, result: result, payload: payload, loc: loc)
        while (order.size < Int64(body.ExprCount())) {
            order.add(-1)
            segment.add(ARENA_INVALID_ID)
        }
        order[Int64(expr)] = order[Int64(anchor)]
        segment[Int64(expr)] = segment[Int64(anchor)]
    }

    private func LinearPredecessor(block: BlockId, entry: BlockId): BlockId {
        let row = body.ReadBlock(block)
        if (block == entry || row.predLen != 1 || row.flags != 0) { return ARENA_INVALID_ID }
        let prev = body.Predecessor(block, 0)
        let term = body.ReadBlock(prev).lastExpr
        if (term == ARENA_INVALID_ID || ArenaKind(body, term) != ExprKind.GOTO) { return ARENA_INVALID_ID }
        return prev
    }

    private func Earlier(def: ExprId, use: ExprId): Bool {
        def != ARENA_INVALID_ID && !body.IsDeleted(def) && segment[Int64(def)] != ARENA_INVALID_ID &&
            segment[Int64(def)] == segment[Int64(use)] && order[Int64(def)] < order[Int64(use)]
    }

    private func ValidUse(def: ExprId, use: ExprId): Bool {
        if (!acrossCFG) { return Earlier(def, use) }
        let from = body.ReadLink(def).parent
        let to = body.ReadLink(use).parent
        let block = body.ReadBlock(to)
        return block.group == root && block.flags == 0 &&
            (from != to || order[Int64(def)] < order[Int64(use)])
    }

    private func Available(value: ValId, use: ExprId): Bool {
        let tag = ArenaValueTag(value)
        if (tag == ARENA_LOCAL) {
            let def = body.ReadValue(value).defExpr
            return Earlier(def, use) || DominatesFromAbove(def, use)
        }
        if (tag == ARENA_PARAMETER) { return params.contains(value) }
        return tag == ARENA_LITERAL || tag == ARENA_GLOBAL
    }

    // A definition in another block is available where every path from the entry
    // passes through that block. Forwarding adds no storage, so such an input
    // serves later loads of the segment as well as one computed inside it.
    private func DominatesFromAbove(def: ExprId, use: ExprId): Bool {
        if (def == ARENA_INVALID_ID || body.IsDeleted(def)) { return false }
        let from = body.ReadLink(def).parent
        let to = body.ReadLink(use).parent
        return from != to && body.ReadBlock(from).group == root && body.ReadBlock(to).group == root &&
            !IsBypassed(from, to)
    }

    private func Discardable(expr: ExprId): Bool {
        let result = body.ReadExpr(expr).result
        result == ARENA_INVALID_ID || (!protectedValues.contains(result) && body.ReadValue(result).userLen == 0)
    }

    private func CanReplace(result: ValId, expr: ExprId, ty: ChirTypeId): Bool {
        if (result == ARENA_INVALID_ID || protectedValues.contains(result) || body.ReadValue(result).typeId != ty) {
            return false
        }
        for (i in 0..body.ReadValue(result).userLen) {
            if (!ValidUse(expr, body.User(result, i))) { return false }
        }
        return true
    }

    // SROA_NO_PATH denotes an address projection or debug instruction to erase.
    private func Collect(value: ValId): Option<(ExprId, ArrayList<(ExprId, Int32)>, ArenaSroaPathTable)> {
        let alloc = body.ReadValue(value).defExpr
        if (alloc == ARENA_INVALID_ID || body.IsDeleted(alloc) || protectedValues.contains(value) ||
            segment[Int64(alloc)] == ARENA_INVALID_ID) { return None }
        let kind = ArenaKind(body, alloc)
        let boxed = kind == ExprKind.BOX
        let resultTy = body.ReadValue(value).typeId
        if (kind == ExprKind.RAW_ARRAY_ALLOCATE) { return CollectArray(alloc, value, resultTy) }
        let rootTy = if (boxed) {
            let payloadTy = body.ReadValue(body.Operand(alloc, 0)).typeId
            if (!IsBox(types, StripRef(types, resultTy)) ||
                types.TypeArgument(StripRef(types, resultTy), 0) != payloadTy ||
                !IsValueType(types, payloadTy) || IsFunc(types, payloadTy) ||
                (!acrossCFG && !Available(body.Operand(alloc, 0), alloc))) { return None }
            payloadTy
        } else {
            if (kind != ExprKind.ALLOCATE) { return None }
            let ty = ArenaPayloadType(body, alloc)
            if (!IsRef(types, resultTy) || StripRef(types, resultTy) != ty ||
                !(IsClass(types, ty) || IsStruct(types, ty) || IsTuple(types, ty))) { return None }
            if (acrossCFG && !IsClass(types, ty)) { return None }
            if ((IsClass(types, ty) || IsStruct(types, ty)) && !OrdinaryNominal(ty)) { return None }
            ty
        }

        let accesses = ArrayList<(ExprId, Int32)>()
        let pathTable = ArenaSroaPathTable()
        for (i in 0..body.ReadValue(value).userLen) {
            let user = body.User(value, i)
            if (!ValidUse(alloc, user)) { return None }
            if (ArenaKind(body, user) == ExprKind.DEBUGEXPR && Discardable(user)) {
                accesses.add((user, SROA_NO_PATH))
            } else if (boxed) {
                if (!CollectUnbox(user, rootTy, pathTable, accesses)) { return None }
            } else if (!CollectObjectUse(user, value, rootTy, pathTable, accesses)) {
                return None
            }
        }
        return Some((alloc, accesses, pathTable))
    }

    // A one-dimensional primitive array has no identity or bounds effects
    // left when every use is an in-bounds constant subscript. TRY forms,
    // initialization callbacks and address-taking stay on the original path.
    private func CollectArray(alloc: ExprId, value: ValId, resultTy: ChirTypeId):
        Option<(ExprId, ArrayList<(ExprId, Int32)>, ArenaSroaPathTable)> {
        let elem = ArenaPayloadType(body, alloc)
        let arrayTy = StripRef(types, resultTy)
        if (!IsRef(types, resultTy) || !IsRawArray(types, arrayTy) || types.ReadType(arrayTy).auxBits != 1 ||
            types.TypeArgument(arrayTy, 0) != elem || !ArenaIsScalarType(types, elem) ||
            body.OperandCount(alloc) != 1) { return None }
        let length = ArenaArrayConstant(body, body.Operand(alloc, 0)) ?? return None
        if (length > UInt64(ARENA_SROA_MAX_CFG_SLOTS_PER_ALLOCATION)) {
            if (acrossCFG && OptRemarks.IsEnabled()) { bloatGuard = true }
            return None
        }
        let accesses = ArrayList<(ExprId, Int32)>()
        let pathTable = ArenaSroaPathTable()
        for (i in 0..body.ReadValue(value).userLen) {
            let expr = body.User(value, i)
            if (!ValidUse(alloc, expr) || ArenaKind(body, expr) != ExprKind.INTRINSIC ||
                body.Operand(expr, 0) != value) { return None }
            match (ArenaPayloadIntrinsic(body, expr)) {
                case IntrinsicKind.ARRAY_GET | IntrinsicKind.ARRAY_GET_UNCHECKED =>
                    if (body.OperandCount(expr) != 2 || !CanReplace(body.ReadExpr(expr).result, expr, elem)) {
                        return None
                    }
                case IntrinsicKind.ARRAY_SET | IntrinsicKind.ARRAY_SET_UNCHECKED =>
                    if (body.OperandCount(expr) != 3 || !Discardable(expr) ||
                        body.ReadValue(body.Operand(expr, 2)).typeId != elem) { return None }
                case _ => return None
            }
            let index = ArenaArrayConstant(body, body.Operand(expr, 1)) ?? return None
            if (index >= length) { return None }
            let pid = pathTable.Step(SROA_NO_PATH, index)
            pathTable.MarkAccess(pid)
            accesses.add((expr, pid))
        }
        return Some((alloc, accesses, pathTable))
    }

    // Forward reaching stores and avoid creating any new storage on linear paths.
    func Plan(value: ValId): Option<Array<(ExprId, ValId)>> {
        let (alloc, accesses, pathTable) = Collect(value) ?? return None
        sort(accesses, by: { a: (ExprId, Int32), b: (ExprId, Int32) => order[Int64(a[0])].compare(order[Int64(b[0])]) })

        let latest = Array<ValId>(pathTable.count, repeat: ARENA_INVALID_ID)
        let forwarded = HashMap<ValId, ValId>()
        let plan = ArrayList<(ExprId, ValId)>(accesses.size + 1)
        plan.add((alloc, ARENA_INVALID_ID))
        if (ArenaKind(body, alloc) == ExprKind.BOX && pathTable.count > 0) {
            let boxId = pathTable.BoxPath()
            if (Int64(boxId) < latest.size) { latest[Int64(boxId)] = body.Operand(alloc, 0) }
        }
        for ((expr, path) in accesses) {
            var replacement = ARENA_INVALID_ID
            if (path != SROA_NO_PATH) {
                if (IsStoreAccess(expr)) {
                    let input = StoreInput(expr)
                    if (!Available(input, expr)) { return None }
                    latest[Int64(path)] = forwarded.get(input) ?? input
                } else {
                    replacement = latest[Int64(path)]
                    if (replacement == ARENA_INVALID_ID) { return None }
                    forwarded[body.ReadExpr(expr).result] = replacement
                }
            }
            plan.add((expr, replacement))
        }
        return Some(plan.toArray())
    }

    func RewriteCFG(value: ValId): Bool {
        let (alloc, accesses, pathTable) = Collect(value) ?? return false
        let allocBlock = body.ReadLink(alloc).parent
        if (body.ReadBlock(allocBlock).flags != 0 || !accesses.any({ access =>
            body.ReadLink(access[0]).parent != allocBlock ||
                (access[1] != SROA_NO_PATH && ArenaKind(body, access[0]) == ExprKind.GET_ELEMENT_REF)
        })) { return false }
        let boxed = ArenaKind(body, alloc) == ExprKind.BOX
        if (allocBlock != entry) {
            let tree = Dominators()
            for ((expr, _) in accesses) {
                let useBlock = body.ReadLink(expr).parent
                if (tree.Reachable(useBlock) && !tree.Dominates(allocBlock, useBlock)) { return false }
            }
        }
        let pathCount = pathTable.count
        let seenPaths = Array<Bool>(pathCount, repeat: false)
        for ((_, path) in accesses where path != SROA_NO_PATH) {
            seenPaths[Int64(path)] = true
        }
        let (initializedPaths, wholeInitializedMembers) = InitializedInAllocSegment(alloc, accesses, pathTable)
        let wholeAggregates = Array<ChirTypeId>(pathCount, repeat: ARENA_INVALID_ID)
        for (p in 0..pathCount) {
            if (!seenPaths[p]) { continue }
            let pid = Int32(p)
            let member = pathTable.TopMember(pid)
            if (pid != member && seenPaths[Int64(member)]) {
                if (boxed) { return false }
                if (wholeAggregates[Int64(member)] == ARENA_INVALID_ID) {
                    let initTy = wholeInitializedMembers[Int64(member)]
                    let mTy = if (initTy != ARENA_INVALID_ID) { initTy }
                        else { StoredBeforeUse(alloc, member, accesses, pathTable, matchSubpaths: true) ?? return false }
                    if (!(IsStruct(types, mTy) || IsTuple(types, mTy))) { return false }
                    wholeAggregates[Int64(member)] = mTy
                }
            }
        }
        // Any remaining paths outside `wholeAggregates` must be pairwise prefix-disjoint.
        for (p in 0..pathCount) {
            if (!seenPaths[p]) { continue }
            let pid = Int32(p)
            if (wholeAggregates[Int64(pathTable.TopMember(pid))] != ARENA_INVALID_ID) { continue }
            var anc = pathTable.Parent(pid)
            while (anc != SROA_NO_PATH) {
                if (seenPaths[Int64(anc)]) { return false }
                anc = pathTable.Parent(anc)
            }
        }
        let slotWidths = Array<Int64>(pathCount, repeat: -1)
        for (m in 0..pathCount) {
            let mTy = wholeAggregates[m]
            if (mTy != ARENA_INVALID_ID) {
                slotWidths[m] = CompositeSlotWidth(mTy, ARENA_SROA_AGGREGATE_DEPTH) ?? return false
            }
        }
        for ((expr, path) in accesses where path != SROA_NO_PATH) {
            let member = pathTable.TopMember(path)
            if (wholeAggregates[Int64(member)] != ARENA_INVALID_ID || slotWidths[Int64(path)] >= 0) { continue }
            let ty = AccessType(expr)
            if (IsScalarSlotType(ty)) {
                slotWidths[Int64(path)] = 1
            } else if (!boxed && (initializedPaths[Int64(path)] ||
                StoredBeforeUse(alloc, path, accesses, pathTable, matchSubpaths: false).isSome())) {
                slotWidths[Int64(path)] = CompositeSlotWidth(ty, ARENA_SROA_AGGREGATE_DEPTH) ?? return false
            } else {
                return false
            }
        }
        var width = 0i64
        for (w in slotWidths where w > 0) { width += w }
        if (width > ARENA_SROA_MAX_CFG_SLOTS_PER_ALLOCATION ||
            addedSlots + width > slotBudget) {
            if (OptRemarks.IsEnabled()) { bloatGuard = true }
            return false
        }
        addedSlots += width

        body.Unfreeze()
        let anchor = body.ReadBlock(entry).firstExpr
        let loc = body.ReadExpr(alloc).packedLoc
        let slots = Array<ValId>(pathCount, repeat: ARENA_INVALID_ID)
        for ((expr, path) in accesses where path != SROA_NO_PATH) {
            let member = pathTable.TopMember(path)
            let aggTy = wholeAggregates[Int64(member)]
            let key = if (aggTy != ARENA_INVALID_ID) { member } else { path }
            if (slots[Int64(key)] != ARENA_INVALID_ID) { continue }
            let ty = if (aggTy != ARENA_INVALID_ID) { aggTy } else { AccessType(expr) }
            let slot = body.CreateValue(ARENA_LOCAL, ArenaOptRef((types as ChirTypeArena).getOrThrow(), ty))
            InsertAt(anchor, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(ty)], loc: loc)
            if (boxed) {
                InsertAt(alloc, ExprKind.STORE, [body.Operand(alloc, 0), slot], loc: loc)
            } else if (aggTy == ARENA_INVALID_ID && IsScalarSlotType(ty)) {
                // Execute the initialization at the original allocation site,
                // including on each iteration when that site is inside a loop.
                let initial = ZeroBefore(alloc, ty, loc)
                InsertAt(alloc, ExprKind.STORE, [initial, slot], loc: loc)
            }
            slots[Int64(key)] = slot
        }
        for ((expr, path) in accesses where path != SROA_NO_PATH) {
            let member = pathTable.TopMember(path)
            let useWhole = wholeAggregates[Int64(member)] != ARENA_INVALID_ID
            let slot = slots[Int64(if (useWhole) { member } else { path })]
            let subIndices = if (useWhole && path != member) { pathTable.SubIndices(path) } else { Array<UInt64>() }
            let loc = body.ReadExpr(expr).packedLoc
            if (ArenaKind(body, expr) == ExprKind.GET_ELEMENT_REF) {
                // All surviving users are read-only calls on this exact slot.
                body.ReplaceUses(body.ReadExpr(expr).result, slot)
            } else if (IsStoreAccess(expr)) {
                let kind = if (subIndices.isEmpty()) { ExprKind.STORE } else { ExprKind.STORE_ELEMENT_REF }
                InsertAt(expr, kind, [StoreInput(expr), slot], payload: subIndices, loc: loc)
            } else {
                let ty = AccessType(expr)
                var addr = slot
                if (!subIndices.isEmpty()) {
                    addr = body.CreateValue(ARENA_LOCAL, ArenaOptRef((types as ChirTypeArena).getOrThrow(), ty))
                    InsertAt(expr, ExprKind.GET_ELEMENT_REF, [slot], result: addr, payload: subIndices, loc: loc)
                }
                let old = body.ReadExpr(expr).result
                let result = body.CreateValue(ARENA_LOCAL, ty)
                InsertAt(expr, ExprKind.LOAD, [addr], result: result, loc: loc)
                body.ReplaceUses(old, result)
            }
            body.RemoveExpr(expr)
        }
        for (i in 0..accesses.size) {
            let (expr, path) = accesses[accesses.size - 1 - i]
            if (path == SROA_NO_PATH) { body.RemoveExpr(expr) }
        }
        body.RemoveExpr(alloc)
        if (OptRemarks.IsEnabled()) {
            OptRemarks.Record("sroa", true, ArenaRemarkName(types, body.FunctionId()),
                "scalar-replaced", "allocation=${alloc} slots=${width}")
        }
        return true
    }

    // Walk from the allocation until a block's first access matching `target`
    // (or any sub-path of `target` when `matchSubpaths` is true). A walk that
    // comes back to the allocation meets a new object there.
    private func StoredBeforeUse(alloc: ExprId, target: Int32,
        accesses: ArrayList<(ExprId, Int32)>, pathTable: ArenaSroaPathTable,
        matchSubpaths!: Bool = true): Option<ChirTypeId> {
        let first = HashMap<BlockId, (ExprId, Int32)>()
        for ((expr, path) in accesses where path != SROA_NO_PATH &&
            (path == target || (matchSubpaths && pathTable.TopMember(path) == target))) {
            let block = body.ReadLink(expr).parent
            if (let Some((known, _)) <- first.get(block)) {
                if (order[Int64(known)] <= order[Int64(expr)]) { continue }
            }
            first[block] = (expr, path)
        }
        var stored: Option<ChirTypeId> = None
        let start = body.ReadLink(alloc).parent
        let seen = HashSet<BlockId>([start])
        let work = ArrayList<BlockId>([start])
        var i = 0
        while (i < work.size) {
            let block = work[i]
            i++
            if (let Some((expr, path)) <- first.get(block)) {
                if (path != target || !IsStoreAccess(expr)) { return None }
                stored = Some(AccessType(expr))
                continue
            }
            let term = body.ReadBlock(block).lastExpr
            if (term == ARENA_INVALID_ID) { continue }
            for (op in body.FirstSuccessor(term)..body.OperandCount(term)) {
                let next = body.ReadValue(body.Operand(term, op)).meta
                if (seen.add(next)) { work.add(next) }
            }
        }
        return stored
    }

    private func Dominators(): ArenaDominators {
        if (let Some(tree) <- dominators) { return tree }
        let tree = ArenaDominators(body)
        dominators = Some(tree)
        return tree
    }

    // If a use is reachable while bypassing the allocation/definition block,
    // that block does not dominate it.
    private func IsBypassed(excluded: BlockId, target: BlockId): Bool {
        if (excluded == entry) { return false }
        let tree = Dominators()
        return tree.Reachable(target) && !tree.Dominates(excluded, target)
    }

    private func IsStoreAccess(expr: ExprId): Bool {
        let kind = ArenaKind(body, expr)
        kind == ExprKind.STORE || kind == ExprKind.STORE_ELEMENT_REF ||
            (kind == ExprKind.INTRINSIC && body.OperandCount(expr) == 3)
    }

    private func StoreInput(expr: ExprId): ValId {
        body.Operand(expr, if (ArenaKind(body, expr) == ExprKind.INTRINSIC) { 2u32 } else { 0u32 })
    }

    private func AccessType(expr: ExprId): ChirTypeId {
        let value = if (IsStoreAccess(expr)) { StoreInput(expr) } else { body.ReadExpr(expr).result }
        let ty = body.ReadValue(value).typeId
        return if (ArenaKind(body, expr) == ExprKind.GET_ELEMENT_REF) { StripRef(types, ty) } else { ty }
    }

    // Paths whose first access after `alloc` within `alloc`'s single-entry
    // unconditional-GOTO segment (including inlined `<init>` blocks) is a store
    // need no synthetic zero constant: every dynamic path leaving `alloc`
    // executes that segment in order before reaching any branch or join.
    private func InitializedInAllocSegment(alloc: ExprId,
        accesses: ArrayList<(ExprId, Int32)>, pathTable: ArenaSroaPathTable): (Array<Bool>, Array<ChirTypeId>) {
        let allocSeg = segment[Int64(alloc)]
        let allocOrd = order[Int64(alloc)]
        let segAccesses = ArrayList<(ExprId, Int32)>()
        for ((expr, path) in accesses where path != SROA_NO_PATH &&
            segment[Int64(expr)] == allocSeg && order[Int64(expr)] > allocOrd) {
            segAccesses.add((expr, path))
        }
        let pathCount = pathTable.count
        let initializedPaths = Array<Bool>(pathCount, repeat: false)
        let wholeMembers = Array<ChirTypeId>(pathCount, repeat: ARENA_INVALID_ID)
        if (segAccesses.isEmpty()) { return (initializedPaths, wholeMembers) }
        sort(segAccesses, by: { a: (ExprId, Int32), b: (ExprId, Int32) =>
            order[Int64(a[0])].compare(order[Int64(b[0])])
        })
        let seenPath = Array<Bool>(pathCount, repeat: false)
        let seenMember = Array<Bool>(pathCount, repeat: false)
        for ((expr, path) in segAccesses) {
            let pIdx = Int64(path)
            if (!seenPath[pIdx]) {
                seenPath[pIdx] = true
                if (IsStoreAccess(expr)) { initializedPaths[pIdx] = true }
            }
            let member = pathTable.TopMember(path)
            let mIdx = Int64(member)
            if (!seenMember[mIdx]) {
                seenMember[mIdx] = true
                if (path == member && IsStoreAccess(expr)) {
                    wholeMembers[mIdx] = AccessType(expr)
                }
            }
        }
        return (initializedPaths, wholeMembers)
    }

    private func TooWide(): Option<Int64> {
        if (OptRemarks.IsEnabled()) { bloatGuard = true }
        return None
    }

    private func CompositeSlotWidth(ty: ChirTypeId, depth: Int64): Option<Int64> {
        if (ty == ARENA_INVALID_ID || types.ReadType(ty).modal != 0 || IsGenericRelated(types, ty)) {
            return None
        }
        if (IsScalarSlotType(ty) || ArenaTypeIs(types, ty, TypeKind.TYPE_CPOINTER) ||
            ArenaTypeIs(types, ty, TypeKind.TYPE_CSTRING)) {
            return Some(1)
        }
        if (depth == 0) { return None }
        if (IsTuple(types, ty)) {
            let len = types.ReadType(ty).argLen
            var total = 0i64
            for (i in 0..len) {
                total += CompositeSlotWidth(types.TypeArgument(ty, i), depth - 1) ?? return None
                if (total > ARENA_SROA_MAX_COMPOSITE_WIDTH) { return TooWide() }
            }
            return Some(if (total == 0) { 1 } else { total })
        }
        if (IsStruct(types, ty)) {
            let owner = ArenaConcreteClass.Of(types, ty) ?? return None
            let attrs = (owner.def.attrBits, owner.def.attrHigh)
            if (!owner.HasExpectedArity() || owner.def.isInterface || owner.def.isCStruct ||
                ArenaHasAttr(attrs, Attribute.FOREIGN)) {
                return None
            }
            var total = 0i64
            for (i in 0..owner.def.members.len) {
                let memberTy = owner.MemberType(i) ?? return None
                total += CompositeSlotWidth(memberTy, depth - 1) ?? return None
                if (total > ARENA_SROA_MAX_COMPOSITE_WIDTH) { return TooWide() }
            }
            return Some(if (total == 0) { 1 } else { total })
        }
        if (IsEnum(types, ty)) {
            let owner = ArenaConcreteClass.Of(types, ty) ?? return None
            let attrs = (owner.def.attrBits, owner.def.attrHigh)
            if (!owner.HasExpectedArity() || ArenaHasAttr(attrs, Attribute.FOREIGN)) { return None }
            var maxPayload = 0i64
            for (i in 0..owner.def.constructors.len) {
                let ctor = types.ReadEnumConstructor(types.DeclarationIdAt(owner.def.constructors, i))
                var ctorWidth = 0i64
                for (j in 0..ctor.payloadTypes.len) {
                    let rawPayload = types.DeclarationIdAt(ctor.payloadTypes, j)
                    let payloadTy = owner.Resolve(rawPayload) ?? return None
                    ctorWidth += CompositeSlotWidth(payloadTy, depth - 1) ?? return None
                    if (ctorWidth > ARENA_SROA_MAX_COMPOSITE_WIDTH) { return TooWide() }
                }
                if (ctorWidth > maxPayload) { maxPayload = ctorWidth }
            }
            return Some(if (maxPayload == 0) { 1 } else { maxPayload })
        }
        return None
    }

    private func IsScalarSlotType(ty: ChirTypeId): Bool {
        if (ArenaIsScalarType(types, ty)) { return true }
        if (!IsRef(types, ty)) { return false }
        let base = StripRef(types, ty)
        if (IsRawArray(types, base) || IsBox(types, base)) { return true }
        if (!IsClass(types, base)) { return false }
        let def = types.ReadDefinition(types.ReadType(base).defId)
        let attrs = (def.attrBits, def.attrHigh)
        return !def.isInterface &&
            ((attrs[0] & ARENA_SROA_FOREIGN_ATTR_MASK[0]) | (attrs[1] & ARENA_SROA_FOREIGN_ATTR_MASK[1])) == 0
    }

    private func ZeroBefore(alloc: ExprId, ty: ChirTypeId, loc: UInt64): ValId {
        let kind = match (types.ReadType(ty).typeKind) {
            case TypeKind.TYPE_BOOLEAN => LiteralKind.BOOL
            case TypeKind.TYPE_RUNE => LiteralKind.RUNE
            case TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 | TypeKind.TYPE_FLOAT64 => LiteralKind.FLOAT
            // Codegen lowers Ref<managed> storage to an ordinary rooted local.
            case TypeKind.TYPE_REFTYPE => LiteralKind.NULL
            case _ => LiteralKind.INT
        }
        let zero = body.CreateValue(ARENA_LOCAL, ty)
        InsertAt(alloc, ExprKind.CONSTANT, [ArenaOptLiteral(body, ty, kind)], result: zero, loc: loc)
        return zero
    }

    private func CollectUnbox(expr: ExprId, ty: ChirTypeId, pathTable: ArenaSroaPathTable,
        accesses: ArrayList<(ExprId, Int32)>): Bool {
        let result = body.ReadExpr(expr).result
        let boxPath = pathTable.BoxPath()
        match (ArenaKind(body, expr)) {
            case ExprKind.UNBOX_TO_VALUE =>
                if (pathTable.HasPrefix(boxPath) || !CanReplace(result, expr, ty)) { return false }
                pathTable.MarkAccess(boxPath)
                accesses.add((expr, boxPath))
                true
            case ExprKind.UNBOX_TO_REF => CollectAddress(expr, result, ty, boxPath, pathTable, accesses)
            case _ => false
        }
    }

    private func CallSummary(expr: ExprId): Option<ArenaEscapeSummary> {
        let target = body.Operand(expr, 0)
        if (ArenaValueTag(target) != ARENA_FUNCTION) { return None }
        let packageFacts = analysis ?? return None
        let callee = packageFacts.FunctionFacts(body.ReadValue(target).meta) ?? return None
        if (Int64(body.OperandCount(expr)) != callee.summary.ParameterCount() + 1) { return None }
        return Some(callee.summary)
    }

    private func UniqueArgument(expr: ExprId, arg: Int64, value: ValId, ty: ChirTypeId): Bool {
        if (body.Operand(expr, UInt32(arg + 1)) != value || body.ReadValue(value).typeId != ty) { return false }
        for (i in 1u32..body.OperandCount(expr) where i != UInt32(arg + 1)) {
            if (body.Operand(expr, i) == value) { return false }
        }
        return true
    }

    // An upcast only changes the static view of the same object. CHIR numbers
    // inherited fields first, so a superclass view reaches the same field slots.
    private func CollectObjectUse(expr: ExprId, base: ValId, rootTy: ChirTypeId, pathTable: ArenaSroaPathTable,
        accesses: ArrayList<(ExprId, Int32)>): Bool {
        if (ArenaKind(body, expr) == ExprKind.APPLY) {
            let summary = CallSummary(expr) ?? return false
            let (arg, refTy, index) = summary.getter ?? return false
            if (!UniqueArgument(expr, arg, base, refTy)) { return false }
            let ty = MemberType(rootTy, index) ?? return false
            if ((MemberType(StripRef(types, refTy), index) ?? return false) != ty) { return false }
            let path = pathTable.Step(SROA_NO_PATH, index)
            if ((!acrossCFG && pathTable.HasPrefix(path)) || !CanReplace(body.ReadExpr(expr).result, expr, ty)) {
                return false
            }
            pathTable.MarkAccess(path)
            accesses.add((expr, path))
            return true
        }
        if (ArenaKind(body, expr) != ExprKind.CLASS_STATIC_CAST) {
            return CollectField(expr, base, rootTy, pathTable, accesses)
        }
        let view = body.ReadExpr(expr).result
        if (view == ARENA_INVALID_ID || protectedValues.contains(view) || !IsClass(types, rootTy)) { return false }
        let viewTy = body.ReadValue(view).typeId
        if (!IsRef(types, viewTy) || !IsSuperclassOf(StripRef(types, viewTy), rootTy)) { return false }
        let viewClass = StripRef(types, viewTy)
        accesses.add((expr, SROA_NO_PATH))
        for (i in 0..body.ReadValue(view).userLen) {
            let user = body.User(view, i)
            if (!ValidUse(expr, user)) { return false }
            let kind = ArenaKind(body, user)
            if (kind == ExprKind.DEBUGEXPR && Discardable(user)) {
                accesses.add((user, SROA_NO_PATH))
                continue
            }
            if (kind == ExprKind.FIELD || kind == ExprKind.GET_ELEMENT_REF || kind == ExprKind.STORE_ELEMENT_REF) {
                let span = body.Payload(user)
                if (span.len == 0) { return false }
                let index = body.WordAt(span, 0)
                let declared = MemberType(viewClass, index) ?? return false
                if ((MemberType(rootTy, index) ?? return false) != declared) { return false }
            } else if (kind != ExprKind.CLASS_STATIC_CAST && kind != ExprKind.APPLY) {
                return false
            }
            if (!CollectObjectUse(user, view, rootTy, pathTable, accesses)) { return false }
        }
        return true
    }

    private func IsSuperclassOf(target: ChirTypeId, ty: ChirTypeId): Bool {
        if (target == ty) { return true }
        if (!IsClass(types, target) || !IsClass(types, ty) ||
            types.ReadType(target).modal != types.ReadType(ty).modal) { return false }
        var owner = ArenaConcreteClass.Of(types, ty) ?? return false
        while (owner.def.superClass != ARENA_INVALID_ID) {
            if (owner.def.superClass == target) { return true }
            owner = owner.Superclass() ?? return false
            if (owner.Names(target)) { return true }
        }
        return false
    }

    private func CollectField(expr: ExprId, base: ValId, startTy: ChirTypeId, pathTable: ArenaSroaPathTable,
        accesses: ArrayList<(ExprId, Int32)>, startPath!: Int32 = SROA_NO_PATH): Bool {
        let kind = ArenaKind(body, expr)
        if (kind != ExprKind.GET_ELEMENT_REF && kind != ExprKind.FIELD && kind != ExprKind.STORE_ELEMENT_REF) {
            return false
        }
        let baseOperand = if (kind == ExprKind.STORE_ELEMENT_REF) { 1u32 } else { 0u32 }
        if (body.Operand(expr, baseOperand) != base) { return false }
        let span = body.Payload(expr)
        if (span.len == 0) { return false }
        var ty = startTy
        var path = startPath
        for (i in 0..span.len) {
            // Traversing another reference would access a different allocation.
            if ((startPath != SROA_NO_PATH || i != 0) && !(IsStruct(types, ty) || IsTuple(types, ty))) { return false }
            let index = body.WordAt(span, i)
            ty = MemberType(ty, index) ?? return false
            if (types.ReadType(StripAllRefs(types, ty)).modal != 0) { return false }
            path = pathTable.Step(path, index)
            if (i + 1 < span.len) {
                if (!acrossCFG && pathTable.HasAccess(path)) { return false }
                pathTable.MarkPrefix(path)
            }
        }
        let result = body.ReadExpr(expr).result
        if (kind == ExprKind.GET_ELEMENT_REF) {
            return CollectAddress(expr, result, ty, path, pathTable, accesses)
        }
        if (!acrossCFG && pathTable.HasPrefix(path)) { return false }
        pathTable.MarkAccess(path)
        if (kind == ExprKind.FIELD) {
            if (!CanReplace(result, expr, ty)) { return false }
        } else if (!IsStore(expr, base, ty)) { return false }
        accesses.add((expr, path))
        return true
    }

    private func CollectAddress(expr: ExprId, addr: ValId, ty: ChirTypeId, path: Int32,
        pathTable: ArenaSroaPathTable, accesses: ArrayList<(ExprId, Int32)>): Bool {
        if (addr == ARENA_INVALID_ID || protectedValues.contains(addr)) { return false }
        let refTy = body.ReadValue(addr).typeId
        if (!IsRef(types, refTy) || StripRef(types, refTy) != ty) { return false }
        var keepAddress = false
        let projection = accesses.size
        accesses.add((expr, SROA_NO_PATH))
        for (i in 0..body.ReadValue(addr).userLen) {
            let user = body.User(addr, i)
            if (!ValidUse(expr, user)) { return false }
            match (ArenaKind(body, user)) {
                case ExprKind.DEBUGEXPR =>
                    if (!Discardable(user)) { return false }
                    accesses.add((user, SROA_NO_PATH))
                case ExprKind.APPLY =>
                    if (!acrossCFG || pathTable.IsBox(path) || path != pathTable.TopMember(path)) { return false }
                    let summary = CallSummary(user) ?? return false
                    let (arg, paramTy) = summary.scalarReader ?? return false
                    if (!UniqueArgument(user, arg, addr, paramTy)) { return false }
                    keepAddress = true
                case ExprKind.LOAD =>
                    if ((!acrossCFG && pathTable.HasPrefix(path)) ||
                        !CanReplace(body.ReadExpr(user).result, user, ty)) { return false }
                    pathTable.MarkAccess(path)
                    accesses.add((user, path))
                case ExprKind.STORE =>
                    if ((!acrossCFG && pathTable.HasPrefix(path)) || !IsStore(user, addr, ty)) { return false }
                    pathTable.MarkAccess(path)
                    accesses.add((user, path))
                case ExprKind.GET_ELEMENT_REF | ExprKind.STORE_ELEMENT_REF | ExprKind.FIELD =>
                    if (pathTable.IsBox(path) || (!acrossCFG && pathTable.HasAccess(path)) ||
                        !(IsStruct(types, ty) || IsTuple(types, ty))) {
                        return false
                    }
                    pathTable.MarkPrefix(path)
                    if (!CollectField(user, addr, ty, pathTable, accesses, startPath: path)) { return false }
                case _ => return false
            }
        }
        if (keepAddress) {
            pathTable.MarkAccess(path)
            accesses[projection] = (expr, path)
        }
        return true
    }

    private func IsStore(expr: ExprId, addr: ValId, ty: ChirTypeId): Bool {
        let value = body.Operand(expr, 0)
        body.Operand(expr, 1) == addr && value != addr && body.ReadValue(value).typeId == ty &&
            !ArenaHasAttr(body.ValueAttributes(value), Attribute.FOREIGN) && Discardable(expr)
    }

    private func OrdinaryNominal(ty: ChirTypeId, inherited!: Bool = false): Bool {
        let row = types.ReadType(ty)
        if (row.defId == ARENA_INVALID_ID || row.modal != 0) { return false }
        let def = types.ReadDefinition(row.defId)
        // The arguments of a generic class or struct give its fields their
        // types. An inherited class is spelled with its subclass's parameters.
        let generic = !inherited && IsGenericRelated(types, ty)
        let origin = if (def.genericDecl == ARENA_INVALID_ID) { def } else { types.ReadDefinition(def.genericDecl) }
        if (generic || ArenaForeignLayout(def) || ArenaForeignLayout(origin) ||
            origin.members.len != def.members.len) { return false }
        if (!inherited) {
            let owner = ArenaConcreteClass.Of(types, ty) ?? return false
            if (!owner.HasExpectedArity()) { return false }
        }
        // The backend gives these classes special GC and volatile accesses.
        return origin.packageName == ARENA_INVALID_ID || types.ReadString(origin.packageName) != CORE_PACKAGE_NAME ||
            origin.sourceName == ARENA_INVALID_ID ||
            (types.ReadString(origin.sourceName) != "Reference" && types.ReadString(origin.sourceName) != "ReferenceQueue")
    }

    private func ComputeMemberTypes(ty: ChirTypeId): Option<Array<ChirTypeId>> {
        // CHIR numbers inherited fields before fields declared in the class.
        let owners = ArrayList<ArenaConcreteClass>()
        var declared = ty
        var owner = ArenaConcreteClass.Of(types, ty) ?? return None
        var totalFields = 0i64
        while (true) {
            if (!(IsClass(types, declared) || IsStruct(types, declared)) ||
                !OrdinaryNominal(declared, inherited: !owners.isEmpty())) { return None }
            owners.add(owner)
            totalFields += Int64(owner.def.members.len)
            declared = owner.def.superClass
            if (declared == ARENA_INVALID_ID) { break }
            owner = owner.Superclass() ?? return None
        }
        let fields = Array<ChirTypeId>(totalFields, repeat: ARENA_INVALID_ID)
        var cursor = 0i64
        for (i in 0..owners.size) {
            let holder = owners[owners.size - 1 - i]
            for (m in 0u32..holder.def.members.len) {
                fields[cursor] = holder.MemberType(m) ?? ARENA_INVALID_ID
                cursor++
            }
        }
        return Some(fields)
    }

    private func MemberType(ty: ChirTypeId, index: UInt64): Option<ChirTypeId> {
        if (IsTuple(types, ty)) {
            if (index >= UInt64(types.ReadType(ty).argLen)) { return None }
            return Some(types.TypeArgument(ty, UInt32(index)))
        }
        let fields = if (let Some(cached) <- memberTypesCache.get(ty)) {
            cached
        } else {
            let computed = ComputeMemberTypes(ty)
            memberTypesCache[ty] = computed
            computed
        }
        let arr = fields ?? return None
        if (index >= UInt64(arr.size)) { return None }
        let resolved = arr[Int64(index)]
        return if (resolved == ARENA_INVALID_ID) { None } else { Some(resolved) }
    }
}
