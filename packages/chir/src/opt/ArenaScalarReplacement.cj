package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.CORE_PACKAGE_NAME
import std.collection.*
import std.convert.*
import std.sort.sort

// A cross-CFG split gives every accessed field an entry-block local and a
// store at the allocation site. Wide records would multiply locals (and the
// frame) for little gain, so they stay whole; small hot-loop records still split.
let ARENA_SROA_MAX_CFG_SLOTS_PER_ALLOCATION: Int64 = 8
let ARENA_SROA_MIN_CFG_SLOT_BUDGET: Int64 = 16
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
                Rewrite(body, facts, acrossCFG: false)
            })
        })
        // The CFG rewrite may intern new scalar slot types and zero constants
        // into the shared type arena. Visit bodies in declaration order on one
        // worker so shared IDs do not depend on scheduling; keep jobs at 1.
        return dropped + linear + RunArenaLocalPass(pkg, 1, { body =>
            let facts = analysis.FunctionFacts(body.FunctionId()) ?? return 0
            Rewrite(body, facts, acrossCFG: true)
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
                return owner.NeverFinalized()
            }
            if (ArenaKind(body, def) != ExprKind.CLASS_STATIC_CAST && !IsRegistration(body, def)) { return false }
            value = body.Operand(def, 0)
        }
        return false
    }

    private static func Rewrite(body: ChirFuncArena, facts: ArenaEscapeFunctionFacts, acrossCFG!: Bool): Int64 {
        let root = body.RootGroup()
        if (root == ARENA_INVALID_ID) { return 0 }
        let candidates = facts.NonEscapingAllocations()
        if (candidates.isEmpty()) { return 0 }
        let fn = body.Types().ReadFunction(body.FunctionId())
        if (ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.EXCLAVE)) { return 0 }

        let scalarizer = ArenaFieldScalarizer(body, root, acrossCFG)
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
            if (facts.RegionEscape(value) || facts.LocalMode(value) != CHIRMode.NONE) { continue }
            if (acrossCFG) {
                if (scalarizer.RewriteCFG(value)) { changed++ }
                continue
            }
            let plan = scalarizer.Plan(value) ?? continue
            if (changed == 0) { body.Unfreeze() }
            for ((expr, source) in plan where source != ARENA_INVALID_ID) {
                body.ReplaceUses(body.ReadExpr(expr).result, source)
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
    private let body: ChirFuncArena
    private let types: ChirTypeReader
    private let root: GroupId
    private let entry: BlockId
    private let acrossCFG: Bool
    private let params: HashSet<ValId>
    private let protectedValues: HashSet<ValId>
    private let order: ArrayList<Int64>
    private let segment: ArrayList<ExprId>
    private let bypasses = HashMap<BlockId, HashSet<BlockId>>()

    init(body: ChirFuncArena, root: GroupId, acrossCFG: Bool) {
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
                if (!CollectUnbox(user, rootTy, accesses)) { return None }
            } else if (!CollectObjectUse(user, value, rootTy, paths, prefixes, accesses)) {
                return None
            }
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
                let op = ArenaKind(body, expr)
                if (op == ExprKind.STORE || op == ExprKind.STORE_ELEMENT_REF) {
                    let input = body.Operand(expr, 0)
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
            body.ReadLink(access[0]).parent != allocBlock
        })) { return false }
        let bypass = Bypassing(allocBlock)
        let boxed = ArenaKind(body, alloc) == ExprKind.BOX
        for ((expr, _) in accesses) {
            if (bypass.contains(body.ReadLink(expr).parent)) { return false }
        }
        let aggregates = AggregateSlots(alloc, boxed, accesses) ?? return false
        // An aggregate slot occupies the frame like the fields it holds.
        var width = 0i64
        for ((_, ty) in aggregates) { width += SlotWidth(ty, ARENA_SROA_AGGREGATE_DEPTH) ?? return false }
        let distinct = HashSet<String>()
        for ((_, path) in accesses where !path.isEmpty() && !aggregates.contains(Member(path))) { distinct.add(path) }
        width += distinct.size
        if (width > ARENA_SROA_MAX_CFG_SLOTS_PER_ALLOCATION || addedSlots + width > slotBudget) { return false }
        addedSlots += width

        body.Unfreeze()
        let anchor = body.ReadBlock(entry).firstExpr
        let loc = body.ReadExpr(alloc).packedLoc
        let slots = HashMap<String, ValId>()
        for ((expr, path) in accesses where !path.isEmpty()) {
            let aggregate = aggregates.get(Member(path))
            let key = if (aggregate.isSome()) { Member(path) } else { path }
            if (slots.contains(key)) { continue }
            let ty = aggregate ?? AccessType(expr)
            let slot = body.CreateValue(ARENA_LOCAL, ArenaOptRef((types as ChirTypeArena).getOrThrow(), ty))
            InsertAt(anchor, ExprKind.ALLOCATE, [], result: slot, payload: [UInt64(ty)], loc: loc)
            slots[key] = slot
            // Every path to a read already stores the whole aggregate.
            if (aggregate.isSome()) { continue }
            let initial = if (boxed) { body.Operand(alloc, 0) } else { ZeroBefore(alloc, ty, loc) }
            // Execute the initialization at the original allocation site,
            // including on each iteration when that site is inside a loop.
            InsertAt(alloc, ExprKind.STORE, [initial, slot], loc: loc)
        }
        for ((expr, path) in accesses where !path.isEmpty()) {
            let member = Member(path)
            let part = if (aggregates.contains(member)) { Indices(path[member.size..]) } else { Array<UInt64>() }
            let slot = slots[if (aggregates.contains(member)) { member } else { path }]
            let loc = body.ReadExpr(expr).packedLoc
            if (IsStoreAccess(expr)) {
                let kind = if (part.isEmpty()) { ExprKind.STORE } else { ExprKind.STORE_ELEMENT_REF }
                InsertAt(expr, kind, [body.Operand(expr, 0), slot], payload: part, loc: loc)
            } else {
                let ty = AccessType(expr)
                var address = slot
                if (!part.isEmpty()) {
                    address = body.CreateValue(ARENA_LOCAL, ArenaOptRef((types as ChirTypeArena).getOrThrow(), ty))
                    InsertAt(expr, ExprKind.GET_ELEMENT_REF, [slot], result: address, payload: part, loc: loc)
                }
                let old = body.ReadExpr(expr).result
                let result = body.CreateValue(ARENA_LOCAL, ty)
                InsertAt(expr, ExprKind.LOAD, [address], result: result, loc: loc)
                body.ReplaceUses(old, result)
            }
            body.RemoveExpr(expr)
        }
        for (i in 0..accesses.size) {
            let (expr, path) = accesses[accesses.size - 1 - i]
            if (path.isEmpty()) { body.RemoveExpr(expr) }
        }
        body.RemoveExpr(alloc)
        return true
    }

    // The member an access path starts in: "0/" for "0/1/", "box/" for a payload.
    private func Member(path: String): String {
        let end = path.indexOf("/") ?? return path
        return path[..=end]
    }

    private func Indices(path: String): Array<UInt64> {
        let indices = ArrayList<UInt64>()
        for (index in path.split("/", removeEmpty: true)) { indices.add(UInt64.parse(index)) }
        return indices.toArray()
    }

    private func IsAggregate(ty: ChirTypeId): Bool { IsStruct(types, ty) || IsTuple(types, ty) }

    // Members read or written as a whole struct or tuple get one slot of that
    // type. CodeGen gives it the storage of a source-level `var`, so its
    // references stay typed, rooted and cleared on entry. CHIR has no zero
    // literal for an aggregate; each path from the allocation must therefore
    // store the whole member first, which also hides a previous iteration.
    private func AggregateSlots(alloc: ExprId, boxed: Bool,
        accesses: ArrayList<(ExprId, String)>): Option<HashMap<String, ChirTypeId>> {
        let slots = HashMap<String, ChirTypeId>()
        // A box is initialized with its whole payload, whichever parts are read.
        if (boxed && !IsScalarSlotType(body.ReadValue(body.Operand(alloc, 0)).typeId)) { return None }
        for ((expr, path) in accesses where !path.isEmpty()) {
            let ty = AccessType(expr)
            if (IsScalarSlotType(ty)) { continue }
            if (!IsAggregate(ty)) { return None }
            let member = Member(path)
            if (!slots.contains(member)) {
                slots[member] = StoredBeforeUse(alloc, member, accesses) ?? return None
            }
        }
        return Some(slots)
    }

    // Walk from the allocation until a block's first access to the member. A
    // walk that comes back to the allocation meets a new object there.
    private func StoredBeforeUse(alloc: ExprId, member: String,
        accesses: ArrayList<(ExprId, String)>): Option<ChirTypeId> {
        let first = HashMap<BlockId, (ExprId, String)>()
        for ((expr, path) in accesses where !path.isEmpty() && Member(path) == member) {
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
                if (path != member || !IsStoreAccess(expr)) { return None }
                stored = Some(AccessType(expr))
                continue
            }
            let term = body.ReadBlock(block).lastExpr
            if (term == ARENA_INVALID_ID) { continue }
            for (op in body.FirstSuccessor(term)..body.OperandCount(term)) {
                let target = body.ReadValue(body.Operand(term, op)).meta
                if (seen.add(target)) { work.add(target) }
            }
        }
        return stored
    }

    // Scalar fields an aggregate holds, or None if it holds anything a scalar
    // slot could not.
    private func SlotWidth(ty: ChirTypeId, depth: Int64): Option<Int64> {
        if (IsScalarSlotType(ty)) { return Some(1) }
        if (depth == 0 || !IsAggregate(ty)) { return None }
        let count = if (IsTuple(types, ty)) { types.ReadType(ty).argLen } else {
            types.ReadDefinition(types.ReadType(ty).defId).members.len
        }
        var width = 0i64
        for (i in 0..count) {
            width += SlotWidth(ValueMember(ty, UInt64(i)) ?? return None, depth - 1) ?? return None
            if (width > ARENA_SROA_MAX_CFG_SLOTS_PER_ALLOCATION) { return None }
        }
        return Some(if (width == 0) { 1 } else { width })
    }

    // Only sizes a slot that keeps the aggregate's own layout, so unlike
    // MemberType this may look into imported structs such as String.
    private func ValueMember(ty: ChirTypeId, index: UInt64): Option<ChirTypeId> {
        if (IsTuple(types, ty)) { return MemberType(ty, index) }
        if (!IsStruct(types, ty) || types.ReadType(ty).modal != 0) { return None }
        let owner = ArenaConcreteClass.Of(types, ty) ?? return None
        let attrs = (owner.def.attrBits, owner.def.attrHigh)
        if (owner.def.isCStruct || ArenaHasAttr(attrs, Attribute.FOREIGN) || index >= UInt64(owner.def.members.len)) {
            return None
        }
        return owner.MemberType(UInt32(index))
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
        kind == ExprKind.STORE || kind == ExprKind.STORE_ELEMENT_REF
    }

    private func AccessType(expr: ExprId): ChirTypeId {
        let value = if (IsStoreAccess(expr)) { body.Operand(expr, 0) } else { body.ReadExpr(expr).result }
        return body.ReadValue(value).typeId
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

    private func CollectUnbox(expr: ExprId, ty: ChirTypeId, accesses: ArrayList<(ExprId, String)>): Bool {
        let result = body.ReadExpr(expr).result
        match (ArenaKind(body, expr)) {
            case ExprKind.UNBOX_TO_VALUE =>
                if (!CanReplace(result, expr, ty)) { return false }
                accesses.add((expr, "box/"))
                true
            case ExprKind.UNBOX_TO_REF => CollectAddress(expr, result, ty, "box/", accesses)
            case _ => false
        }
    }

    // An upcast only changes the static view of the same object. CHIR numbers
    // inherited fields first, so a superclass view reaches the same field slots.
    private func CollectObjectUse(expr: ExprId, base: ValId, rootTy: ChirTypeId, paths: HashSet<String>,
        prefixes: HashSet<String>, accesses: ArrayList<(ExprId, String)>): Bool {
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
            } else if (kind != ExprKind.CLASS_STATIC_CAST) {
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

    private func CollectField(expr: ExprId, base: ValId, rootTy: ChirTypeId, paths: HashSet<String>,
        prefixes: HashSet<String>, accesses: ArrayList<(ExprId, String)>, prefix!: String = ""): Bool {
        let kind = ArenaKind(body, expr)
        if (kind != ExprKind.GET_ELEMENT_REF && kind != ExprKind.FIELD && kind != ExprKind.STORE_ELEMENT_REF) {
            return false
        }
        let span = body.Payload(expr)
        if (span.len == 0) { return false }
        var ty = rootTy
        var path = prefix
        for (i in 0..span.len) {
            // Traversing another reference would access a different allocation.
            if (!path.isEmpty() && !IsAggregate(ty)) { return false }
            let index = body.WordAt(span, i)
            ty = MemberType(ty, index) ?? return false
            path += index.toString() + "/"
            if (i + 1 < span.len) {
                if (!acrossCFG && paths.contains(path)) { return false }
                prefixes.add(path)
            }
        }
        // Entry slots keep an aggregate whole when its parts are accessed too.
        if (!acrossCFG && prefixes.contains(path)) { return false }
        if (types.ReadType(StripAllRefs(types, ty)).modal != 0) { return false }
        paths.add(path)
        let result = body.ReadExpr(expr).result
        if (kind == ExprKind.GET_ELEMENT_REF) { return CollectAddress(expr, result, ty, path, accesses) }
        if (kind == ExprKind.FIELD) {
            if (!CanReplace(result, expr, ty)) { return false }
        } else if (!IsStore(expr, base, ty)) { return false }
        accesses.add((expr, path))
        return true
    }

    private func CollectAddress(expr: ExprId, addr: ValId, ty: ChirTypeId, path: String,
        accesses: ArrayList<(ExprId, String)>): Bool {
        if (addr == ARENA_INVALID_ID || protectedValues.contains(addr)) { return false }
        let refTy = body.ReadValue(addr).typeId
        if (!IsRef(types, refTy) || StripRef(types, refTy) != ty) { return false }
        accesses.add((expr, ""))
        for (i in 0..body.ReadValue(addr).userLen) {
            let user = body.User(addr, i)
            if (!ValidUse(expr, user)) { return false }
            match (ArenaKind(body, user)) {
                case ExprKind.DEBUGEXPR =>
                    if (!Discardable(user)) { return false }
                    accesses.add((user, ""))
                case ExprKind.LOAD =>
                    if (!CanReplace(body.ReadExpr(user).result, user, ty)) { return false }
                    accesses.add((user, path))
                case ExprKind.STORE =>
                    if (!IsStore(user, addr, ty)) { return false }
                    accesses.add((user, path))
                case ExprKind.GET_ELEMENT_REF | ExprKind.FIELD | ExprKind.STORE_ELEMENT_REF =>
                    // A part of an aggregate part: the entry slot replays the joined path.
                    if (!acrossCFG || !IsAggregate(ty) || !CollectField(user, addr, ty, HashSet<String>(),
                        HashSet<String>(), accesses, prefix: path)) { return false }
                case _ => return false
            }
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
        let attrs = (def.attrBits, def.attrHigh)
        // The arguments of a generic class give its fields their types. An
        // inherited class is spelled with its subclass's parameters instead.
        let generic = if (IsClass(types, ty)) { !inherited && IsGenericRelated(types, ty) } else {
            row.argLen != 0 || def.genericParams.len != 0
        }
        let specialized = def.genericDecl != ARENA_INVALID_ID && (!inherited || def.members.len != 0)
        let imported = ArenaHasAttr(attrs, Attribute.IMPORTED) && !(inherited && IsObject(types, ty))
        if (generic || specialized || imported || def.isCStruct || ArenaHasAttr(attrs, Attribute.FOREIGN)) {
            return false
        }
        // The backend gives these classes special GC and volatile accesses.
        return def.packageName == ARENA_INVALID_ID || types.ReadString(def.packageName) != CORE_PACKAGE_NAME ||
            def.sourceName == ARENA_INVALID_ID ||
            (types.ReadString(def.sourceName) != "Reference" && types.ReadString(def.sourceName) != "ReferenceQueue")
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
