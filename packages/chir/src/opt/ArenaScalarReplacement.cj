package cjcj::chir.opt

import cjcj::chir.*
import cjcj::basic.OptRemarks
import cjcj::utils.CORE_PACKAGE_NAME
import std.collection.*
import std.convert.*
import std.sort.sort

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
    private let bypasses = HashMap<BlockId, HashSet<BlockId>>()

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
            !Bypassing(from).contains(to)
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

    // An empty key denotes an address projection or debug instruction to erase.
    private func Collect(value: ValId): Option<(ExprId, ArrayList<(ExprId, String)>)> {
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

        let accesses = ArrayList<(ExprId, String)>()
        let paths = HashSet<String>()
        let prefixes = HashSet<String>()
        for (i in 0..body.ReadValue(value).userLen) {
            let user = body.User(value, i)
            if (!ValidUse(alloc, user)) { return None }
            if (ArenaKind(body, user) == ExprKind.DEBUGEXPR && Discardable(user)) {
                accesses.add((user, ""))
            } else if (boxed) {
                if (!CollectUnbox(user, rootTy, paths, prefixes, accesses)) { return None }
            } else if (!CollectObjectUse(user, value, rootTy, paths, prefixes, accesses)) {
                return None
            }
        }
        return Some((alloc, accesses))
    }

    // A one-dimensional primitive array has no identity or bounds effects
    // left when every use is an in-bounds constant subscript. TRY forms,
    // initialization callbacks and address-taking stay on the original path.
    private func CollectArray(alloc: ExprId, value: ValId, resultTy: ChirTypeId):
        Option<(ExprId, ArrayList<(ExprId, String)>)> {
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
        let accesses = ArrayList<(ExprId, String)>()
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
            accesses.add((expr, index.toString() + "/"))
        }
        return Some((alloc, accesses))
    }

    // Forward reaching stores and avoid creating any new storage on linear paths.
    func Plan(value: ValId): Option<Array<(ExprId, ValId)>> {
        let (alloc, accesses) = Collect(value) ?? return None
        sort(accesses, by: { a: (ExprId, String), b: (ExprId, String) => order[Int64(a[0])].compare(order[Int64(b[0])]) })

        let latest = HashMap<String, ValId>()
        let forwarded = HashMap<ValId, ValId>()
        let plan = ArrayList<(ExprId, ValId)>(accesses.size + 1)
        plan.add((alloc, ARENA_INVALID_ID))
        if (ArenaKind(body, alloc) == ExprKind.BOX) { latest["box/"] = body.Operand(alloc, 0) }
        for ((expr, path) in accesses) {
            var replacement = ARENA_INVALID_ID
            if (!path.isEmpty()) {
                if (IsStoreAccess(expr)) {
                    let input = StoreInput(expr)
                    if (!Available(input, expr)) { return None }
                    latest[path] = forwarded.get(input) ?? input
                } else {
                    replacement = latest.get(path) ?? return None
                    forwarded[body.ReadExpr(expr).result] = replacement
                }
            }
            plan.add((expr, replacement))
        }
        return Some(plan.toArray())
    }

    func RewriteCFG(value: ValId): Bool {
        let (alloc, accesses) = Collect(value) ?? return false
        let allocBlock = body.ReadLink(alloc).parent
        if (body.ReadBlock(allocBlock).flags != 0 || !accesses.any({ access =>
            body.ReadLink(access[0]).parent != allocBlock ||
                (!access[1].isEmpty() && ArenaKind(body, access[0]) == ExprKind.GET_ELEMENT_REF)
        })) { return false }
        let bypass = Bypassing(allocBlock)
        let boxed = ArenaKind(body, alloc) == ExprKind.BOX
        for ((expr, _) in accesses) {
            if (bypass.contains(body.ReadLink(expr).parent)) { return false }
        }
        let distinctPaths = ArrayList<String>()
        let seenPaths = HashSet<String>()
        for ((_, path) in accesses where !path.isEmpty() && seenPaths.add(path)) {
            distinctPaths.add(path)
        }
        let (initializedPaths, wholeInitializedMembers) = InitializedInAllocSegment(alloc, accesses)
        let wholeAggregates = HashMap<String, ChirTypeId>()
        for (p in distinctPaths) {
            let member = TopMember(p)
            if (p != member && seenPaths.contains(member)) {
                if (boxed) { return false }
                if (!wholeAggregates.contains(member)) {
                    let mTy = wholeInitializedMembers.get(member) ??
                        StoredBeforeUse(alloc, member, accesses, matchSubpaths: true) ?? return false
                    if (!(IsStruct(types, mTy) || IsTuple(types, mTy))) { return false }
                    wholeAggregates[member] = mTy
                }
            }
        }
        // Any remaining paths outside `wholeAggregates` must be pairwise prefix-disjoint.
        for (i in 0..distinctPaths.size) {
            let a = distinctPaths[i]
            if (wholeAggregates.contains(TopMember(a))) { continue }
            for (j in 0..distinctPaths.size where i != j) {
                let b = distinctPaths[j]
                if (!wholeAggregates.contains(TopMember(b)) && b.startsWith(a)) { return false }
            }
        }
        let slotWidths = HashMap<String, Int64>()
        for ((m, mTy) in wholeAggregates) {
            slotWidths[m] = CompositeSlotWidth(mTy, ARENA_SROA_AGGREGATE_DEPTH) ?? return false
        }
        for ((expr, path) in accesses where !path.isEmpty()) {
            let member = TopMember(path)
            if (wholeAggregates.contains(member) || slotWidths.contains(path)) { continue }
            let ty = AccessType(expr)
            if (IsScalarSlotType(ty)) {
                slotWidths[path] = 1
            } else if (!boxed && (initializedPaths.contains(path) ||
                StoredBeforeUse(alloc, path, accesses, matchSubpaths: false).isSome())) {
                slotWidths[path] = CompositeSlotWidth(ty, ARENA_SROA_AGGREGATE_DEPTH) ?? return false
            } else {
                return false
            }
        }
        var width = 0i64
        for ((_, w) in slotWidths) { width += w }
        if (width > ARENA_SROA_MAX_CFG_SLOTS_PER_ALLOCATION ||
            addedSlots + width > slotBudget) {
            if (OptRemarks.IsEnabled()) { bloatGuard = true }
            return false
        }
        addedSlots += width

        body.Unfreeze()
        let anchor = body.ReadBlock(entry).firstExpr
        let loc = body.ReadExpr(alloc).packedLoc
        let slots = HashMap<String, ValId>()
        for ((expr, path) in accesses where !path.isEmpty()) {
            let member = TopMember(path)
            let aggTy = wholeAggregates.get(member)
            let key = if (aggTy.isSome()) { member } else { path }
            if (slots.contains(key)) { continue }
            let ty = aggTy ?? AccessType(expr)
            let slot = body.CreateValue(ARENA_LOCAL, ArenaOptRef((types as ChirTypeArena).getOrThrow(), ty))
            InsertAt(anchor, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(ty)], loc: loc)
            if (boxed) {
                InsertAt(alloc, ExprKind.STORE, [body.Operand(alloc, 0), slot], loc: loc)
            } else if (aggTy.isNone() && IsScalarSlotType(ty)) {
                // Execute the initialization at the original allocation site,
                // including on each iteration when that site is inside a loop.
                let initial = ZeroBefore(alloc, ty, loc)
                InsertAt(alloc, ExprKind.STORE, [initial, slot], loc: loc)
            }
            slots[key] = slot
        }
        for ((expr, path) in accesses where !path.isEmpty()) {
            let member = TopMember(path)
            let useWhole = wholeAggregates.contains(member)
            let slot = slots[if (useWhole) { member } else { path }]
            let subIndices = if (useWhole && path != member) { SubIndices(path[member.size..]) } else { Array<UInt64>() }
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
            if (path.isEmpty()) { body.RemoveExpr(expr) }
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
    private func StoredBeforeUse(alloc: ExprId, target: String,
        accesses: ArrayList<(ExprId, String)>, matchSubpaths!: Bool = true): Option<ChirTypeId> {
        let first = HashMap<BlockId, (ExprId, String)>()
        for ((expr, path) in accesses where !path.isEmpty() &&
            (path == target || (matchSubpaths && TopMember(path) == target))) {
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

    private func Bypassing(block: BlockId): HashSet<BlockId> {
        if (let Some(known) <- bypasses.get(block)) { return known }
        let reached = ReachableWithout(block)
        bypasses[block] = reached
        return reached
    }

    // If a use is reachable while bypassing the allocation block, the
    // initialization does not dominate it. Follow exceptional edges as well.
    private func ReachableWithout(excluded: BlockId): HashSet<BlockId> {
        let seen = HashSet<BlockId>()
        if (entry == excluded) { return seen }
        seen.add(entry)
        let work = ArrayList<BlockId>([entry])
        var i = 0
        while (i < work.size) {
            let term = body.ReadBlock(work[i]).lastExpr
            i++
            if (term == ARENA_INVALID_ID) { continue }
            for (op in body.FirstSuccessor(term)..body.OperandCount(term)) {
                let target = body.ReadValue(body.Operand(term, op)).meta
                if (target != excluded && seen.add(target)) { work.add(target) }
            }
        }
        return seen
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

    private func TopMember(path: String): String {
        let end = path.indexOf("/") ?? return path
        return path[..=end]
    }

    private func SubIndices(path: String): Array<UInt64> {
        let indices = ArrayList<UInt64>()
        for (part in path.split("/", removeEmpty: true)) { indices.add(UInt64.parse(part)) }
        return indices.toArray()
    }

    // Paths whose first access after `alloc` within `alloc`'s single-entry
    // unconditional-GOTO segment (including inlined `<init>` blocks) is a store
    // need no synthetic zero constant: every dynamic path leaving `alloc`
    // executes that segment in order before reaching any branch or join.
    private func InitializedInAllocSegment(alloc: ExprId,
        accesses: ArrayList<(ExprId, String)>): (HashSet<String>, HashMap<String, ChirTypeId>) {
        let allocSeg = segment[Int64(alloc)]
        let allocOrd = order[Int64(alloc)]
        let segAccesses = ArrayList<(ExprId, String)>()
        for ((expr, path) in accesses where !path.isEmpty() &&
            segment[Int64(expr)] == allocSeg && order[Int64(expr)] > allocOrd) {
            segAccesses.add((expr, path))
        }
        let initializedPaths = HashSet<String>()
        let wholeMembers = HashMap<String, ChirTypeId>()
        if (segAccesses.isEmpty()) { return (initializedPaths, wholeMembers) }
        sort(segAccesses, by: { a: (ExprId, String), b: (ExprId, String) =>
            order[Int64(a[0])].compare(order[Int64(b[0])])
        })
        let seenPath = HashSet<String>()
        let seenMember = HashSet<String>()
        for ((expr, path) in segAccesses) {
            if (seenPath.add(path) && IsStoreAccess(expr)) { initializedPaths.add(path) }
            let member = TopMember(path)
            if (seenMember.add(member) && path == member && IsStoreAccess(expr)) {
                wholeMembers[member] = AccessType(expr)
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
        return !def.isInterface && ![Attribute.FOREIGN, Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT,
            Attribute.OBJ_C_FOREIGN, Attribute.OBJ_C_EXPORT].any({ attr => ArenaHasAttr(attrs, attr) })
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

    private func CollectUnbox(expr: ExprId, ty: ChirTypeId, paths: HashSet<String>, prefixes: HashSet<String>,
        accesses: ArrayList<(ExprId, String)>): Bool {
        let result = body.ReadExpr(expr).result
        match (ArenaKind(body, expr)) {
            case ExprKind.UNBOX_TO_VALUE =>
                if (prefixes.contains("box/") || !CanReplace(result, expr, ty)) { return false }
                paths.add("box/")
                accesses.add((expr, "box/"))
                true
            case ExprKind.UNBOX_TO_REF => CollectAddress(expr, result, ty, "box/", paths, prefixes, accesses)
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
    private func CollectObjectUse(expr: ExprId, base: ValId, rootTy: ChirTypeId, paths: HashSet<String>,
        prefixes: HashSet<String>, accesses: ArrayList<(ExprId, String)>): Bool {
        if (ArenaKind(body, expr) == ExprKind.APPLY) {
            let summary = CallSummary(expr) ?? return false
            let (arg, refTy, index) = summary.getter ?? return false
            if (!UniqueArgument(expr, arg, base, refTy)) { return false }
            let ty = MemberType(rootTy, index) ?? return false
            if ((MemberType(StripRef(types, refTy), index) ?? return false) != ty) { return false }
            let path = index.toString() + "/"
            if ((!acrossCFG && prefixes.contains(path)) || !CanReplace(body.ReadExpr(expr).result, expr, ty)) {
                return false
            }
            paths.add(path)
            accesses.add((expr, path))
            return true
        }
        if (ArenaKind(body, expr) != ExprKind.CLASS_STATIC_CAST) {
            return CollectField(expr, base, rootTy, paths, prefixes, accesses)
        }
        let view = body.ReadExpr(expr).result
        if (view == ARENA_INVALID_ID || protectedValues.contains(view) || !IsClass(types, rootTy)) { return false }
        let viewTy = body.ReadValue(view).typeId
        if (!IsRef(types, viewTy) || !IsSuperclassOf(StripRef(types, viewTy), rootTy)) { return false }
        let viewClass = StripRef(types, viewTy)
        accesses.add((expr, ""))
        for (i in 0..body.ReadValue(view).userLen) {
            let user = body.User(view, i)
            if (!ValidUse(expr, user)) { return false }
            let kind = ArenaKind(body, user)
            if (kind == ExprKind.DEBUGEXPR && Discardable(user)) {
                accesses.add((user, ""))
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
            if (!CollectObjectUse(user, view, rootTy, paths, prefixes, accesses)) { return false }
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

    private func CollectField(expr: ExprId, base: ValId, startTy: ChirTypeId, paths: HashSet<String>,
        prefixes: HashSet<String>, accesses: ArrayList<(ExprId, String)>, startPath!: String = ""): Bool {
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
            if ((!startPath.isEmpty() || i != 0) && !(IsStruct(types, ty) || IsTuple(types, ty))) { return false }
            let index = body.WordAt(span, i)
            ty = MemberType(ty, index) ?? return false
            if (types.ReadType(StripAllRefs(types, ty)).modal != 0) { return false }
            path += index.toString() + "/"
            if (i + 1 < span.len) {
                if (!acrossCFG && paths.contains(path)) { return false }
                prefixes.add(path)
            }
        }
        let result = body.ReadExpr(expr).result
        if (kind == ExprKind.GET_ELEMENT_REF) {
            return CollectAddress(expr, result, ty, path, paths, prefixes, accesses)
        }
        if (!acrossCFG && prefixes.contains(path)) { return false }
        paths.add(path)
        if (kind == ExprKind.FIELD) {
            if (!CanReplace(result, expr, ty)) { return false }
        } else if (!IsStore(expr, base, ty)) { return false }
        accesses.add((expr, path))
        return true
    }

    private func CollectAddress(expr: ExprId, addr: ValId, ty: ChirTypeId, path: String,
        paths: HashSet<String>, prefixes: HashSet<String>, accesses: ArrayList<(ExprId, String)>): Bool {
        if (addr == ARENA_INVALID_ID || protectedValues.contains(addr)) { return false }
        let refTy = body.ReadValue(addr).typeId
        if (!IsRef(types, refTy) || StripRef(types, refTy) != ty) { return false }
        var keepAddress = false
        let projection = accesses.size
        accesses.add((expr, ""))
        for (i in 0..body.ReadValue(addr).userLen) {
            let user = body.User(addr, i)
            if (!ValidUse(expr, user)) { return false }
            match (ArenaKind(body, user)) {
                case ExprKind.DEBUGEXPR =>
                    if (!Discardable(user)) { return false }
                    accesses.add((user, ""))
                case ExprKind.APPLY =>
                    if (!acrossCFG || path == "box/" || path != TopMember(path)) { return false }
                    let summary = CallSummary(user) ?? return false
                    let (arg, paramTy) = summary.scalarReader ?? return false
                    if (!UniqueArgument(user, arg, addr, paramTy)) { return false }
                    keepAddress = true
                case ExprKind.LOAD =>
                    if ((!acrossCFG && prefixes.contains(path)) ||
                        !CanReplace(body.ReadExpr(user).result, user, ty)) { return false }
                    paths.add(path)
                    accesses.add((user, path))
                case ExprKind.STORE =>
                    if ((!acrossCFG && prefixes.contains(path)) || !IsStore(user, addr, ty)) { return false }
                    paths.add(path)
                    accesses.add((user, path))
                case ExprKind.GET_ELEMENT_REF | ExprKind.STORE_ELEMENT_REF | ExprKind.FIELD =>
                    if (path == "box/" || (!acrossCFG && paths.contains(path)) ||
                        !(IsStruct(types, ty) || IsTuple(types, ty))) {
                        return false
                    }
                    prefixes.add(path)
                    if (!CollectField(user, addr, ty, paths, prefixes, accesses, startPath: path)) { return false }
                case _ => return false
            }
        }
        if (keepAddress) {
            paths.add(path)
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

    private func MemberType(ty: ChirTypeId, index: UInt64): Option<ChirTypeId> {
        if (IsTuple(types, ty)) {
            if (index >= UInt64(types.ReadType(ty).argLen)) { return None }
            return Some(types.TypeArgument(ty, UInt32(index)))
        }
        // CHIR numbers inherited fields before fields declared in the class.
        let owners = ArrayList<ArenaConcreteClass>()
        var declared = ty
        var owner = ArenaConcreteClass.Of(types, ty) ?? return None
        while (true) {
            if (!(IsClass(types, declared) || IsStruct(types, declared)) ||
                !OrdinaryNominal(declared, inherited: !owners.isEmpty())) { return None }
            owners.add(owner)
            declared = owner.def.superClass
            if (declared == ARENA_INVALID_ID) { break }
            owner = owner.Superclass() ?? return None
        }
        var offset = index
        for (i in 0..owners.size) {
            let holder = owners[owners.size - 1 - i]
            let count = UInt64(holder.def.members.len)
            if (offset < count) { return holder.MemberType(UInt32(offset)) }
            offset -= count
        }
        return None
    }
}
