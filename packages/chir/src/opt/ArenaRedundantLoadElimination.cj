package cjcj::chir.opt

import cjcj::chir.*
import std.collection.ArrayList
import std.collection.HashMap
import std.collection.HashSet

// A reachable row contains either a unique reaching expression or TOP.
// Unreachable rows are the lattice bottom and take their first input verbatim.
let ARENA_NO_FACT: ExprId = ARENA_INVALID_ID

abstract class ArenaLocalFlow {
    protected let arena: ChirFuncArena
    protected let state: Array<ExprId>
    private let straightLine: Bool
    // Fact rows are dense in first-touch order. Removed blocks keep their arena
    // ordinal until late compaction, so a block-id keyed matrix paid a full row
    // for every tombstone on every run.
    private var incoming: Array<ExprId>
    private let rows: Array<UInt32>
    private var rowCount: Int64 = 0
    private var rowCapacity: Int64
    private let reachable: Array<Bool>
    private let queued: Array<Bool>
    private let queue: Array<BlockId>
    private let dfsBlocks: Array<BlockId>
    private let dfsNext: Array<UInt32>
    private let groups: Array<GroupId>
    private var groupCount: Int64 = 0

    protected init(arena: ChirFuncArena, width: Int64) {
        this.arena = arena
        let root = arena.RootGroup()
        let entry = if (root == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { arena.ReadGroup(root).entry }
        let term = if (entry == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { arena.ReadBlock(entry).lastExpr }
        straightLine = arena.GroupCount() == 1 && entry != ARENA_INVALID_ID &&
            (term == ARENA_INVALID_ID || arena.FirstSuccessor(term) == arena.OperandCount(term))
        let blocks = if (straightLine) { 0 } else { Int64(arena.BlockCount()) }
        state = Array<ExprId>(width, repeat: ARENA_NO_FACT)
        var live: Int64 = 0
        if (!straightLine) {
            for (g in 0u32..arena.GroupCount()) { live += Int64(arena.ReadGroup(g).blockLen) }
        }
        rowCapacity = min(live, blocks)
        incoming = Array<ExprId>(rowCapacity * width, repeat: ARENA_NO_FACT)
        rows = Array<UInt32>(blocks, repeat: ARENA_INVALID_ID)
        reachable = Array<Bool>(blocks, repeat: false)
        queued = Array<Bool>(blocks, repeat: false)
        queue = Array<BlockId>(blocks, repeat: ARENA_INVALID_ID)
        dfsBlocks = Array<BlockId>(blocks, repeat: ARENA_INVALID_ID)
        dfsNext = Array<UInt32>(blocks, repeat: 0)
        groups = Array<GroupId>(if (straightLine) { 0 } else { Int64(arena.GroupCount()) }, repeat: ARENA_INVALID_ID)
    }

    protected func Transfer(expr: ExprId, replay: Bool): Unit

    protected open func PrepareLambda(owner: ExprId): Unit { let _ = owner }

    protected open func EdgeFact(term: ExprId, successor: UInt32): (Int64, ExprId) {
        let _ = term
        let _ = successor
        return (-1, ARENA_NO_FACT)
    }

    // Every row starts as ARENA_NO_FACT, exactly like a block-id keyed matrix.
    // Resolve the base before touching `incoming`: growing replaces the array.
    private func RowBase(block: BlockId): Int64 {
        let index = Int64(block)
        var row = rows[index]
        if (row == ARENA_INVALID_ID) {
            if (rowCount == rowCapacity) { GrowRows() }
            row = UInt32(rowCount)
            rows[index] = row
            rowCount++
        }
        return Int64(row) * state.size
    }

    // Group block lists cover every block a live edge can reach, so this is a
    // safety net rather than a hot path.
    private func GrowRows(): Unit {
        rowCapacity = rowCapacity * 2 + 1
        let grown = Array<ExprId>(rowCapacity * state.size, repeat: ARENA_NO_FACT)
        incoming.copyTo(grown, 0, 0, rowCount * state.size)
        incoming = grown
    }

    protected func RunFlow(): Unit {
        let root = arena.RootGroup()
        if (root == ARENA_INVALID_ID) { return }
        let entry = arena.ReadGroup(root).entry
        if (entry == ARENA_INVALID_ID) { return }
        if (straightLine) {
            Walk(entry, true)
            return
        }
        reachable[Int64(entry)] = true
        groups[0] = root
        groupCount = 1
        var i = 0
        while (i < groupCount) {
            let group = arena.ReadGroup(groups[i])
            if (group.ownerExpr != ARENA_INVALID_ID) {
                let base = RowBase(group.entry)
                incoming.copyTo(state, base, 0, state.size)
                PrepareLambda(group.ownerExpr)
                state.copyTo(incoming, 0, base, state.size)
            }
            Solve(group.entry)
            i++
        }
        for (g in 0..groupCount) {
            let group = arena.ReadGroup(groups[g])
            for (j in 0..Int64(group.blockLen)) {
                let block = ArenaBlockAt(arena, group, UInt32(j))
                if (reachable[Int64(block)]) { Visit(block, true) }
            }
        }
    }

    private func Unreachable(block: BlockId): Bool {
        ArenaHasAttr(arena.ValueAttributes(arena.ReadBlock(block).value), Attribute.UNREACHABLE)
    }

    private func Visit(block: BlockId, replay: Bool): Unit {
        let base = RowBase(block)
        incoming.copyTo(state, base, 0, state.size)
        Walk(block, replay)
    }

    private func Walk(block: BlockId, replay: Bool): Unit {
        var expr = arena.ReadBlock(block).firstExpr
        while (expr != ARENA_INVALID_ID) {
            if (ArenaKind(arena, expr) == ExprKind.LAMBDA) {
                if (!replay) { SaveLambda(expr) }
            } else {
                Transfer(expr, replay)
            }
            expr = arena.ReadLink(expr).next
        }
    }

    private func SaveLambda(expr: ExprId): Unit {
        let children = arena.OwnedGroups(expr)
        if (children.len == 0) { return }
        let child = arena.IdAt(children, 0)
        let entry = arena.ReadGroup(child).entry
        if (entry == ARENA_INVALID_ID) { return }
        if (!reachable[Int64(entry)]) {
            groups[groupCount] = child
            groupCount++
            reachable[Int64(entry)] = true
        }
        let base = RowBase(entry)
        state.copyTo(incoming, 0, base, state.size)
    }

    private func Solve(entry: BlockId): Unit {
        if (Unreachable(entry)) { return }
        var tail = SeedWorklist(entry)
        var head = 0
        while (head < tail) {
            let block = queue[head % queue.size]
            head++
            queued[Int64(block)] = false
            if (!reachable[Int64(block)]) { continue }
            Visit(block, false)
            let term = arena.ReadBlock(block).lastExpr
            if (term == ARENA_INVALID_ID) { continue }
            let first = arena.FirstSuccessor(term)
            for (i in Int64(first)..Int64(arena.OperandCount(term))) {
                let target = arena.ReadValue(arena.Operand(term, UInt32(i))).meta
                if (Unreachable(target)) { continue }
                let changed = Join(target, EdgeFact(term, UInt32(i) - first))
                if (changed && !queued[Int64(target)]) {
                    queue[tail % queue.size] = target
                    tail++
                    queued[Int64(target)] = true
                }
            }
        }
    }

    private func Join(target: BlockId, edge: (Int64, ExprId)): Bool {
        let index = Int64(target)
        let offset = RowBase(target)
        let first = !reachable[index]
        reachable[index] = true
        var changed = first
        for (i in 0..state.size) {
            let input = if (i == edge[0]) { edge[1] } else { state[i] }
            let old = incoming[offset + i]
            let joined = if (first || old == input) { input } else { ARENA_NO_FACT }
            if (old != joined) {
                incoming[offset + i] = joined
                changed = true
            }
        }
        return changed
    }

    // Match the legacy engine's discovery order for nested lambdas.
    private func SeedWorklist(entry: BlockId): Int64 {
        var depth: Int64 = 0
        var count: Int64 = 0
        PushBlock(entry, depth)
        while (depth >= 0) {
            let block = dfsBlocks[depth]
            let term = arena.ReadBlock(block).lastExpr
            let first = if (term == ARENA_INVALID_ID) { 0u32 } else { arena.FirstSuccessor(term) }
            if (dfsNext[depth] == first) {
                queue[count] = block
                count++
                depth--
            } else {
                dfsNext[depth]--
                let target = arena.ReadValue(arena.Operand(term, dfsNext[depth])).meta
                if (!queued[Int64(target)] && !Unreachable(target)) {
                    depth++
                    PushBlock(target, depth)
                }
            }
        }
        for (i in 0..count / 2) {
            let last = count - 1 - i
            let block = queue[i]
            queue[i] = queue[last]
            queue[last] = block
        }
        return count
    }

    private func PushBlock(block: BlockId, depth: Int64): Unit {
        dfsBlocks[depth] = block
        let term = arena.ReadBlock(block).lastExpr
        dfsNext[depth] = if (term == ARENA_INVALID_ID) { 0u32 } else { arena.OperandCount(term) }
        queued[Int64(block)] = true
    }
}

public class ArenaRedundantLoadElimination {
    public static func Run(arena: ChirFuncArena, isDebug!: Bool = false): Int64 {
        Run(ArenaLocalEdits(arena), isDebug)
    }

    static func Run(editor: ArenaLocalEdits, isDebug: Bool): Int64 {
        let arena = editor.arena
        var slots: Option<Array<Int64>> = None
        var count = 0
        for (i in 0..Int64(arena.ExprCount())) {
            let expr: ExprId = UInt32(i)
            let row = arena.ReadExpr(expr)
            if ((row.flags & ARENA_DELETED) != 0) { continue }
            let kind = ArenaExprKind(row.kind)
            if (kind != ExprKind.ALLOCATE && kind != ExprKind.TRY_ALLOCATE) { continue }
            let result = row.result
            if (result == ARENA_INVALID_ID) { continue }
            let ty = ArenaPayloadType(arena, expr)
            if (CanTrack(arena.Types(), ty)) {
                let tracked = slots ?? Array<Int64>(Int64(arena.ValueCount()), repeat: -1)
                tracked[ArenaIndexOfValue(result)] = count
                slots = Some(tracked)
                count++
            }
        }
        let tracked = slots ?? return 0
        return ArenaReachingLoads(editor, tracked, count, isDebug).Run()
    }

    private static func CanTrack(types: ChirTypeReader, ty: ChirTypeId): Bool {
        let row = types.ReadType(ty)
        let kind = row.kind
        if (kind == UInt8(TypeKindIndex(TypeKind.TYPE_CLASS)) || kind == UInt8(TypeKindIndex(TypeKind.TYPE_VARRAY)) ||
            kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) { return false }
        return kind != UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT)) || !types.ReadDefinition(row.defId).isCStruct
    }
}

private class ArenaReachingLoads <: ArenaLocalFlow {
    private let editor: ArenaLocalEdits
    private let slots: Array<Int64>
    private let aliased: ArrayList<Int64> = ArrayList<Int64>()
    private let removed = ArrayList<ExprId>()
    private let captures = HashMap<ExprId, HashSet<Int64>>()
    private let captureSeen: Array<UInt32>
    private let isDebug: Bool
    private var captureEpoch: UInt32 = 0

    init(editor: ArenaLocalEdits, slots: Array<Int64>, width: Int64, isDebug: Bool) {
        super(editor.arena, width * 2)
        this.editor = editor
        this.slots = slots
        this.isDebug = isDebug
        captureSeen = Array<UInt32>(Int64(arena.ExprCount()), repeat: 0)
        for (i in 0..slots.size) {
            if (slots[i] >= 0 && Escapes(arena.ValueIdAt(UInt32(i)))) { aliased.add(slots[i]) }
        }
    }

    func Run(): Int64 {
        RunFlow()
        for (expr in removed) { editor.Remove(expr) }
        return removed.size
    }

    private func Escapes(value: ValId): Bool {
        let row = arena.ReadValue(value)
        let group = ExpressionGroup(row.defExpr)
        for (i in 0..Int64(row.userLen)) {
            let user = arena.User(value, UInt32(i))
            // A closure can access this slot even when the call's callee is opaque.
            if (ExpressionGroup(user) != group) { return true }
            let kind = ArenaKind(arena, user)
            if (kind == ExprKind.LOAD || kind == ExprKind.DEBUGEXPR) { continue }
            if ((kind == ExprKind.STORE || kind == ExprKind.STORE_ELEMENT_REF) && arena.Operand(user, 0) != value) {
                continue
            }
            if (kind == ExprKind.GET_ELEMENT_REF && ReadOnlyUsers(arena.ReadExpr(user).result, group)) { continue }
            return true
        }
        return false
    }

    private func ExpressionGroup(expr: ExprId): GroupId {
        arena.ReadBlock(arena.ReadLink(expr).parent).group
    }

    private func ReadOnlyUsers(value: ValId, group: GroupId): Bool {
        if (value == ARENA_INVALID_ID) { return false }
        for (i in 0..Int64(arena.ReadValue(value).userLen)) {
            let user = arena.User(value, UInt32(i))
            if (ExpressionGroup(user) != group) { return false }
            let kind = ArenaKind(arena, user)
            if (kind != ExprKind.LOAD && kind != ExprKind.DEBUGEXPR) { return false }
        }
        return true
    }

    private func Invalidate(index: Int64): Unit {
        if (index >= 0) {
            state[2 * index] = ARENA_NO_FACT
            state[2 * index + 1] = ARENA_NO_FACT
        }
    }

    private func InvalidateAliased(): Unit {
        for (index in aliased) { Invalidate(index) }
    }

    private func Track(value: ValId): Int64 { slots[ArenaIndexOfValue(value)] }

    private func Root(value: ValId): ValId {
        var current = value
        var def = arena.ReadValue(current).defExpr
        while (def != ARENA_INVALID_ID) {
            let kind = ArenaKind(arena, def)
            if (kind != ExprKind.GET_ELEMENT_REF && kind != ExprKind.GET_ELEMENT_BY_NAME) { break }
            current = arena.Operand(def, 0)
            def = arena.ReadValue(current).defExpr
        }
        return current
    }

    private func Stripped(ty: ChirTypeId): ChirTypeId {
        let types = arena.Types()
        var current = ty
        while (current != ARENA_INVALID_ID &&
            types.ReadType(current).kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))) {
            current = types.TypeArgument(current, 0)
        }
        return current
    }

    private func KillStruct(value: ValId): Unit {
        let loc = Root(value)
        let slot = Track(loc)
        if (slot < 0) { return }
        let ty = Stripped(arena.ReadValue(loc).typeId)
        if (ty != ARENA_INVALID_ID && arena.Types().ReadType(ty).kind == UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT))) {
            Invalidate(slot)
        }
    }

    // Inherited fields precede direct fields in CHIR's member-path indexing.
    private func Member(def: DefId, index: UInt64): (UInt64, UInt32) {
        let types = arena.Types()
        let row = types.ReadDefinition(def)
        var remaining = index
        if (row.superClass != ARENA_INVALID_ID) {
            let (left, member) = Member(types.ReadType(row.superClass).defId, index)
            if (member != ARENA_INVALID_ID) { return (left, member) }
            remaining = left
        }
        if (remaining < UInt64(row.members.len)) {
            return (remaining, types.DeclarationIdAt(row.members, UInt32(remaining)))
        }
        return (remaining - UInt64(row.members.len), ARENA_INVALID_ID)
    }

    private func ImmutablePath(expr: ExprId): Bool {
        let types = arena.Types()
        var ty = arena.ReadValue(arena.Operand(expr, 0)).typeId
        let path = arena.Payload(expr)
        for (i in 0..Int64(path.len)) {
            ty = Stripped(ty)
            if (ty == ARENA_INVALID_ID) { return false }
            let def = types.ReadType(ty).defId
            if (def == ARENA_INVALID_ID) { return false }
            let (_, id) = Member(def, arena.WordAt(path, UInt32(i)))
            if (id == ARENA_INVALID_ID) { return false }
            let member = types.ReadMember(id)
            let attrs = (member.attrBits, member.attrHigh)
            if (ArenaHasAttr(attrs, Attribute.READONLY) || ArenaHasAttr(attrs, Attribute.CONST)) { return true }
            ty = member.typeId
        }
        return false
    }

    protected override func Transfer(expr: ExprId, replay: Bool): Unit {
        match (ArenaKind(arena, expr)) {
            case ExprKind.STORE =>
                let slot = Track(arena.Operand(expr, 1))
                if (slot < 0) {
                    InvalidateAliased()
                } else {
                    state[slot * 2] = expr
                    state[slot * 2 + 1] = ARENA_NO_FACT
                }
            case ExprKind.LOAD => Load(expr, replay)
            case ExprKind.GET_ELEMENT_REF =>
                if (!ImmutablePath(expr)) { KillStruct(arena.Operand(expr, 0)) }
            // Member stores that canonicalization has not yet resolved to indices
            // write the same root as STORE_ELEMENT_REF and share its operand order.
            case ExprKind.STORE_ELEMENT_REF | ExprKind.STORE_ELEMENT_BY_NAME =>
                InvalidateAliased()
                Invalidate(Track(Root(arena.Operand(expr, 1))))
            case ExprKind.APPLY | ExprKind.TRY_APPLY =>
                InvalidateAliased()
                let value = arena.Operand(expr, 0)
                if (arena.FirstSuccessor(expr) > 1 && ArenaValueTag(value) == ARENA_FUNCTION) {
                    let fn = arena.Types().ReadFunction(arena.ReadValue(value).meta)
                    if (fn.owner != ARENA_INVALID_ID && !ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.STATIC)) {
                        KillStruct(arena.Operand(expr, 1))
                    }
                }
                let lambda = AppliedLambda(expr)
                if (lambda != ARENA_INVALID_ID) { PrepareLambda(lambda) }
            case ExprKind.INVOKE | ExprKind.INVOKESTATIC | ExprKind.SPAWN | ExprKind.TRY_INVOKE |
                ExprKind.TRY_INVOKESTATIC | ExprKind.TRY_SPAWN | ExprKind.VARRAY_BUILDER => InvalidateAliased()
            case ExprKind.INLINE_ASM =>
                let flags = arena.WordAt(arena.Payload(expr), 2)
                if ((flags & (INLINE_ASM_FLAG_NOMEM | INLINE_ASM_FLAG_READONLY)) == 0) {
                    InvalidateAliased()
                }
            case ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC =>
                if (ReadOnlyIntrinsic(expr)) { return }
                InvalidateAliased()
                let intrinsic = UInt16(arena.WordAt(arena.Payload(expr), 1))
                if (intrinsic == ArenaIntrinsicOrdinal(IntrinsicKind.INOUT_PARAM)) {
                    Invalidate(Track(Root(arena.Operand(expr, 0))))
                }
            case _ => ()
        }
    }

    // These intrinsics neither write memory, run user code, nor synchronize with
    // other threads, so an escaped slot cannot change across them. Everything
    // else fails closed: atomic loads still order against other threads' writes.
    private func ReadOnlyIntrinsic(expr: ExprId): Bool {
        match (ArenaPayloadIntrinsic(arena, expr)) {
            case IntrinsicKind.ARRAY_SIZE | IntrinsicKind.OBJECT_REFEQ | IntrinsicKind.RAW_ARRAY_REFEQ |
                IntrinsicKind.FUNC_REFEQ | IntrinsicKind.IS_NULL | IntrinsicKind.SIZE_OF | IntrinsicKind.ALIGN_OF |
                IntrinsicKind.CHR | IntrinsicKind.ORD | IntrinsicKind.BIT_CAST => true
            // CodeGen tells element gets from sets by arity.
            case IntrinsicKind.ARRAY_GET | IntrinsicKind.ARRAY_GET_UNCHECKED => arena.FirstSuccessor(expr) == 2
            case IntrinsicKind.OVERFLOW_CHECKED_ADD | IntrinsicKind.OVERFLOW_CHECKED_SUB |
                IntrinsicKind.OVERFLOW_CHECKED_MUL | IntrinsicKind.OVERFLOW_CHECKED_DIV |
                IntrinsicKind.OVERFLOW_CHECKED_MOD | IntrinsicKind.OVERFLOW_CHECKED_POW |
                IntrinsicKind.OVERFLOW_CHECKED_INC | IntrinsicKind.OVERFLOW_CHECKED_DEC |
                IntrinsicKind.OVERFLOW_CHECKED_NEG | IntrinsicKind.OVERFLOW_THROWING_ADD |
                IntrinsicKind.OVERFLOW_THROWING_SUB | IntrinsicKind.OVERFLOW_THROWING_MUL |
                IntrinsicKind.OVERFLOW_THROWING_DIV | IntrinsicKind.OVERFLOW_THROWING_MOD |
                IntrinsicKind.OVERFLOW_THROWING_POW | IntrinsicKind.OVERFLOW_THROWING_INC |
                IntrinsicKind.OVERFLOW_THROWING_DEC | IntrinsicKind.OVERFLOW_THROWING_NEG |
                IntrinsicKind.OVERFLOW_SATURATING_ADD | IntrinsicKind.OVERFLOW_SATURATING_SUB |
                IntrinsicKind.OVERFLOW_SATURATING_MUL | IntrinsicKind.OVERFLOW_SATURATING_DIV |
                IntrinsicKind.OVERFLOW_SATURATING_MOD | IntrinsicKind.OVERFLOW_SATURATING_POW |
                IntrinsicKind.OVERFLOW_SATURATING_INC | IntrinsicKind.OVERFLOW_SATURATING_DEC |
                IntrinsicKind.OVERFLOW_SATURATING_NEG | IntrinsicKind.OVERFLOW_WRAPPING_ADD |
                IntrinsicKind.OVERFLOW_WRAPPING_SUB | IntrinsicKind.OVERFLOW_WRAPPING_MUL |
                IntrinsicKind.OVERFLOW_WRAPPING_DIV | IntrinsicKind.OVERFLOW_WRAPPING_MOD |
                IntrinsicKind.OVERFLOW_WRAPPING_POW | IntrinsicKind.OVERFLOW_WRAPPING_INC |
                IntrinsicKind.OVERFLOW_WRAPPING_DEC | IntrinsicKind.OVERFLOW_WRAPPING_NEG => true
            case IntrinsicKind.ABS | IntrinsicKind.FABS | IntrinsicKind.FLOOR | IntrinsicKind.CEIL |
                IntrinsicKind.TRUNC | IntrinsicKind.SIN | IntrinsicKind.COS | IntrinsicKind.EXP | IntrinsicKind.EXP2 |
                IntrinsicKind.LOG | IntrinsicKind.LOG2 | IntrinsicKind.LOG10 | IntrinsicKind.SQRT |
                IntrinsicKind.ROUND | IntrinsicKind.POW | IntrinsicKind.POWI => true
            case _ => false
        }
    }

    private func Load(expr: ExprId, replay: Bool): Unit {
        if (arena.OperandCount(expr) != 1) { return }
        let slot = Track(arena.Operand(expr, 0)) * 2
        if (slot < 0) { return }
        if (state[slot + 1] == ARENA_NO_FACT) { state[slot + 1] = expr }
        if (!replay) { return }
        let store = state[slot]
        let previous = state[slot + 1]
        let result = arena.ReadExpr(expr).result
        if (store != ARENA_NO_FACT) {
            let value = arena.Operand(store, 0)
            editor.UpdateStaticReceiver(result, value)
            ReplaceLoad(expr, result, value)
        } else if (previous != expr) {
            ReplaceLoad(expr, result, arena.ReadExpr(previous).result)
        }
    }

    private func ReplaceLoad(expr: ExprId, result: ValId, value: ValId): Unit {
        editor.Replace(result, value)
        removed.add(expr)
        if (isDebug) {
            let types = arena.Types()
            let row = arena.ReadValue(value)
            let tag = ArenaValueTag(value)
            let name = if (tag == ARENA_GLOBAL) { types.ReadGlobal(row.meta).name }
                else if (tag == ARENA_FUNCTION) { types.ReadFunction(row.meta).name }
                else { arena.ValueNames(value)[0] }
            let identifier = if (name == ARENA_INVALID_ID) { "" } else { types.ReadString(name) }
            let replacement = if (identifier.isEmpty()) { "%" + ArenaValueIndex(value).toString() }
                else { identifier }
            let loc = arena.DecodeLocation(arena.ReadExpr(expr).packedLoc)
            println("[RLE] replaced Load " + loc.ToString() + " with " + replacement + ".")
        }
    }

    private func AppliedLambda(expr: ExprId): ExprId {
        let kind = ArenaKind(arena, expr)
        if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { return ARENA_INVALID_ID }
        let def = arena.ReadValue(arena.Operand(expr, 0)).defExpr
        return if (def != ARENA_INVALID_ID && ArenaKind(arena, def) == ExprKind.LAMBDA) { def } else { ARENA_INVALID_ID }
    }

    protected override func PrepareLambda(owner: ExprId): Unit {
        if (let Some(cached) <- captures.get(owner)) {
            for (slot in cached) { Invalidate(slot) }
        } else {
            captureEpoch++
            let captured = HashSet<Int64>()
            CollectCaptures(owner, captured)
            captures[owner] = captured
            for (slot in captured) { Invalidate(slot) }
        }
    }

    private func CollectCaptures(lambda: ExprId, captured: HashSet<Int64>): Unit {
        // Each cache entry is a complete walk from its own root. A recursive
        // callee encountered partway through a walk has no independent entry yet.
        if (captureSeen[Int64(lambda)] == captureEpoch) { return }
        captureSeen[Int64(lambda)] = captureEpoch
        let children = arena.OwnedGroups(lambda)
        if (children.len == 0) { return }
        let body = arena.IdAt(children, 0)
        ScanCaptures(body, body, arena.ReadExpr(lambda).result, captured)
    }

    private func ScanCaptures(group: GroupId, captureBody: GroupId, lambdaResult: ValId,
        captured: HashSet<Int64>): Unit {
        let row = arena.ReadGroup(group)
        for (i in 0..Int64(row.blockLen)) {
            var expr = arena.ReadBlock(ArenaBlockAt(arena, row, UInt32(i))).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let applied = AppliedLambda(expr)
                if (applied != ARENA_INVALID_ID) { CollectCaptures(applied, captured) }
                if (captureBody != ARENA_INVALID_ID) {
                    for (j in 0..Int64(arena.FirstSuccessor(expr))) {
                        let operand = arena.Operand(expr, UInt32(j))
                        let slot = Track(operand)
                        if (slot >= 0 && operand != lambdaResult) {
                            let def = arena.ReadValue(operand).defExpr
                            if (ExpressionGroup(def) != captureBody) { captured.add(slot) }
                        }
                    }
                }
                let children = arena.OwnedGroups(expr)
                let nestedBody = if (ArenaKind(arena, expr) == ExprKind.LAMBDA) { ARENA_INVALID_ID } else { captureBody }
                for (j in 0..Int64(children.len)) {
                    ScanCaptures(arena.IdAt(children, UInt32(j)), nestedBody, lambdaResult, captured)
                }
                expr = arena.ReadLink(expr).next
            }
        }
    }
}
