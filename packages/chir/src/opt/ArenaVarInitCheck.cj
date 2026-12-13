package cjcj::chir.opt

import cjcj::chir.*

private class ArenaInitSlots {
    private let body: ChirBodyReader
    private let locations: Array<ArenaSpan>
    let elements: Array<ArenaSpan>
    let partial: Array<UInt64>
    var count: UInt32 = 0

    init(body: ChirBodyReader) {
        this.body = body
        locations = Array<ArenaSpan>(Int64(body.ValueCount()), repeat: ArenaSpan())
        elements = Array<ArenaSpan>(Int64(body.ExprCount()), repeat: ArenaSpan())
        partial = Array<UInt64>(ArenaWords(body.ExprCount()), repeat: 0)
        for (id in 0u32..body.ExprCount()) {
            if (body.IsDeleted(id)) { continue }
            let row = body.ReadExpr(id)
            let kind = ArenaExprKind(row.kind)
            if ((kind == ExprKind.ALLOCATE || kind == ExprKind.TRY_ALLOCATE) && row.result != ARENA_INVALID_ID) {
                let ty = ArenaPayloadType(body, id)
                let span = ArenaSpan(start: count, len: SlotCount(ty))
                IndexLocation(row.result, ty, span)
                count += span.len
            }
        }
    }

    // Tuple fields occupy disjoint ranges. Whole-value stores and fresh allocations
    // update every field, while a projected store updates just its selected range.
    private func SlotCount(ty: ChirTypeId): UInt32 {
        let row = body.Types().ReadType(ty)
        if (ArenaWireTypeKind(row.kind) != TypeKind.TYPE_TUPLE || row.argLen == 0) { return 1 }
        var count = 0u32
        for (i in 0u32..row.argLen) { count += SlotCount(body.Types().TypeArgument(ty, i)) }
        return count
    }

    private func IndexLocation(value: ValId, ty: ChirTypeId, span: ArenaSpan): Unit {
        locations[Int64(ArenaValueIndex(value))] = span
        if (ArenaWireTypeKind(body.Types().ReadType(ty).kind) != TypeKind.TYPE_TUPLE) { return }
        for (i in 0u32..body.ReadValue(value).userLen) {
            let use = body.User(value, i)
            let row = body.ReadExpr(use)
            let kind = ArenaExprKind(row.kind)
            if (!(kind == ExprKind.GET_ELEMENT_REF && row.op0 == value) &&
                !(kind == ExprKind.STORE_ELEMENT_REF && row.op1 == value)) { continue }
            let path = body.Payload(use)
            var field = ty
            var start = span.start
            var depth = 0u32
            while (depth < path.len) {
                let parent = body.Types().ReadType(field)
                let index = body.WordAt(path, depth)
                if (ArenaWireTypeKind(parent.kind) != TypeKind.TYPE_TUPLE || index >= UInt64(parent.argLen)) { break }
                for (j in 0u32..UInt32(index)) { start += SlotCount(body.Types().TypeArgument(field, j)) }
                field = body.Types().TypeArgument(field, UInt32(index))
                depth++
            }
            if (depth == 0 || (depth < path.len && ArenaWireTypeKind(body.Types().ReadType(field).kind) == TypeKind.TYPE_TUPLE)) { continue }
            ArenaSetBit(partial, use, depth < path.len)
            let element = ArenaSpan(start: start, len: SlotCount(field))
            elements[Int64(use)] = element
            if (kind == ExprKind.GET_ELEMENT_REF && row.result != ARENA_INVALID_ID) {
                IndexLocation(row.result, field, element)
            }
        }
    }

    func Location(value: ValId): ArenaSpan {
        return if (value == ARENA_INVALID_ID) { ArenaSpan() } else { locations[Int64(ArenaValueIndex(value))] }
    }
}

// Each block has two contiguous bit planes. OR is the join for both may
// domains. An allocation is definitely initialized when only the init bit is set.
public class ArenaVarInitCheck {
    private let body: ChirBodyReader
    private let flow: ArenaDataflowFramework
    private let slots: ArenaInitSlots
    private let words: Int64
    private let entry: Array<UInt64>
    private let scratch: Array<UInt64>
    private let reached: Array<UInt64>
    private let uses: Array<UInt64>
    private let assignments: Array<UInt64>

    public init(body: ChirBodyReader) {
        this.body = body
        flow = ArenaDataflowFramework(body)
        slots = ArenaInitSlots(body)
        words = ArenaWords(slots.count)
        scratch = Array<UInt64>(2 * words, repeat: 0)
        entry = Array<UInt64>(scratch.size * Int64(body.BlockCount()), repeat: 0)
        reached = Array<UInt64>(ArenaWords(body.BlockCount()), repeat: 0)
        uses = Array<UInt64>(ArenaWords(body.ExprCount()), repeat: 0)
        assignments = Array<UInt64>(ArenaWords(body.ExprCount()), repeat: 0)
        for (i in 0..words) { scratch[words + i] = UInt64.Max }
        Join(ArenaAnalysisEntry(body))
        flow.Solve({ b => Visit(b, false) })
        for (rank in 0..flow.OrderCount()) { Visit(flow.BlockAt(rank), true) }
    }

    public func Reached(block: BlockId): Bool { ArenaBit(reached, block) }
    public func ReassignedReadOnly(expr: ExprId): Bool { ArenaBit(assignments, expr) }
    public func UninitializedUse(expr: ExprId): Bool { ArenaBit(uses, expr) }
    public func MaybeInitialized(block: BlockId, allocation: ValId): Bool {
        return AnySet(entry, slots.Location(allocation), Int64(block) * scratch.size)
    }
    public func MaybeUninitialized(block: BlockId, allocation: ValId): Bool {
        return AnySet(entry, slots.Location(allocation), Int64(block) * scratch.size + words)
    }

    public func DefinitelyInitialized(block: BlockId, allocation: ValId): Bool {
        return MaybeInitialized(block, allocation) && !MaybeUninitialized(block, allocation)
    }

    private func AnySet(bits: Array<UInt64>, span: ArenaSpan, offset: Int64): Bool {
        for (i in 0u32..span.len) {
            if (ArenaBit(bits, span.start + i, offset: offset)) { return true }
        }
        return false
    }

    private func SetInitialized(span: ArenaSpan, initialized: Bool, projection!: ExprId = ARENA_INVALID_ID): Unit {
        for (i in 0u32..span.len) {
            ArenaSetBit(scratch, span.start + i, initialized)
            if (projection != ARENA_INVALID_ID && ArenaBit(slots.partial, projection)) { continue } // May still have unwritten fields.
            ArenaSetBit(scratch, span.start + i, !initialized, offset: words)
        }
    }

    private func Join(block: BlockId): Unit {
        if (ArenaUnreachable(body, block)) { return }
        var changed = !Reached(block)
        let base = Int64(block) * scratch.size
        for (i in 0..scratch.size) {
            let joined = entry[base + i] | scratch[i]
            changed = changed || joined != entry[base + i]
            entry[base + i] = joined
        }
        if (changed) {
            ArenaSetBit(reached, block, true)
            flow.Schedule(block)
        }
    }

    private func CheckElement(base: ValId): Bool {
        var ty = body.ReadValue(base).typeId
        while (ty != ARENA_INVALID_ID) {
            let kind = ArenaWireTypeKind(body.Types().ReadType(ty).kind)
            if (kind != TypeKind.TYPE_REFTYPE) {
                return kind == TypeKind.TYPE_TUPLE || kind == TypeKind.TYPE_STRUCT || kind == TypeKind.TYPE_ENUM
            }
            ty = body.Types().TypeArgument(ty, 0)
        }
        return false
    }

    private func Visit(block: BlockId, diagnose: Bool): Unit {
        if (!Reached(block)) { return }
        let base = Int64(block) * scratch.size
        for (i in 0..scratch.size) { scratch[i] = entry[base + i] }
        var expr = body.ReadBlock(block).firstExpr
        while (expr != ARENA_INVALID_ID) {
            let row = body.ReadExpr(expr)
            let kind = ArenaExprKind(row.kind)
            if (kind == ExprKind.ALLOCATE) {
                SetInitialized(slots.Location(row.result), false)
            } else if (kind == ExprKind.STORE || kind == ExprKind.STORE_ELEMENT_REF) {
                let span = if (kind == ExprKind.STORE) { slots.Location(row.op1) } else { slots.elements[Int64(expr)] }
                if (diagnose && AnySet(scratch, span, 0) &&
                    AttributeInfoBits(body.ReadValue(row.op1).attrBits).Test(Attribute.READONLY)) {
                    ArenaSetBit(assignments, expr, true)
                }
                SetInitialized(span, true, projection: if (kind == ExprKind.STORE) { body.ReadValue(row.op1).defExpr } else { expr })
            } else if (diagnose && (kind == ExprKind.LOAD || (kind == ExprKind.GET_ELEMENT_REF && CheckElement(row.op0)))) {
                let element = slots.elements[Int64(expr)]
                let span = if (element.len != 0) { element } else { slots.Location(row.op0) }
                if (AnySet(scratch, span, words)) { ArenaSetBit(uses, expr, true) }
            }
            if (!diagnose) {
                let groups = body.OwnedGroups(expr)
                for (i in 0u32..groups.len) { Join(body.ReadGroup(body.IdAt(groups, i)).entry) }
                let first = body.FirstSuccessor(expr)
                if (kind == ExprKind.TRY_ALLOCATE) {
                    // Failure preserves the incoming slot. Only success creates fresh storage.
                    Join(ArenaTarget(body, expr, first + 1))
                    SetInitialized(slots.Location(row.result), false)
                    Join(ArenaTarget(body, expr, first))
                } else {
                    for (i in first..body.OperandCount(expr)) { Join(ArenaTarget(body, expr, i)) }
                }
            }
            expr = body.ReadLink(expr).next
        }
    }
}
