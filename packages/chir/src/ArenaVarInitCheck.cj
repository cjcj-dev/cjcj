package cjcj::chir

// Each block has two contiguous bit planes. OR is the join for both may
// domains. An allocation is definitely initialized when only the init bit is set.
public class ArenaVarInitCheck {
    private let body: ChirBodyReader
    private let flow: ArenaDataflowFramework
    private let ordinal: Array<UInt32>
    private let words: Int64
    private let entry: Array<UInt64>
    private let scratch: Array<UInt64>
    private let reached: Array<UInt64>
    private let uses: Array<UInt64>
    private let assignments: Array<UInt64>

    public init(body: ChirBodyReader) {
        this.body = body
        flow = ArenaDataflowFramework(body)
        ordinal = Array<UInt32>(Int64(body.ValueCount()), repeat: ARENA_INVALID_ID)
        var slots: UInt32 = 0
        for (id in 0u32..body.ExprCount()) {
            if (body.IsDeleted(id)) { continue }
            let row = body.ReadExpr(id)
            let kind = ArenaExprKind(row.kind)
            if ((kind == ExprKind.ALLOCATE || kind == ExprKind.TRY_ALLOCATE) && row.result != ARENA_INVALID_ID) {
                ordinal[Int64(ArenaValueIndex(row.result))] = slots
                slots++
            }
        }
        words = ArenaWords(slots)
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
        let slot = ordinal[Int64(ArenaValueIndex(allocation))]
        return slot != ARENA_INVALID_ID && ArenaBit(entry, slot, offset: Int64(block) * scratch.size)
    }
    public func MaybeUninitialized(block: BlockId, allocation: ValId): Bool {
        let slot = ordinal[Int64(ArenaValueIndex(allocation))]
        return slot != ARENA_INVALID_ID && ArenaBit(entry, slot, offset: Int64(block) * scratch.size + words)
    }

    public func DefinitelyInitialized(block: BlockId, allocation: ValId): Bool {
        return MaybeInitialized(block, allocation) && !MaybeUninitialized(block, allocation)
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
            if (kind != TypeKind.TYPE_REFTYPE) { return kind == TypeKind.TYPE_STRUCT || kind == TypeKind.TYPE_ENUM }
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
            if (kind == ExprKind.STORE || kind == ExprKind.ALLOCATE) {
                let stored = kind == ExprKind.STORE
                let location = if (stored) { row.op1 } else { row.result }
                if (location != ARENA_INVALID_ID) {
                    let slot = ordinal[Int64(ArenaValueIndex(location))]
                    if (slot != ARENA_INVALID_ID) {
                        if (diagnose && stored && ArenaBit(scratch, slot) &&
                            AttributeInfoBits(body.ReadValue(location).attrBits).Test(Attribute.READONLY)) {
                            ArenaSetBit(assignments, expr, true)
                        }
                        ArenaSetBit(scratch, slot, stored)
                        ArenaSetBit(scratch, slot, !stored, offset: words)
                    }
                }
            } else if (diagnose && (kind == ExprKind.LOAD || (kind == ExprKind.GET_ELEMENT_REF && CheckElement(row.op0)))) {
                let slot = ordinal[Int64(ArenaValueIndex(row.op0))]
                if (slot != ARENA_INVALID_ID && ArenaBit(scratch, slot, offset: words)) { ArenaSetBit(uses, expr, true) }
            }
            if (!diagnose) {
                let groups = body.OwnedGroups(expr)
                for (i in 0u32..groups.len) { Join(body.ReadGroup(body.IdAt(groups, i)).entry) }
                // TryApply's success and error successors receive the pre-continuation facts.
                for (i in body.FirstSuccessor(expr)..body.OperandCount(expr)) {
                    Join(ArenaTarget(body, expr, i))
                }
            }
            expr = body.ReadLink(expr).next
        }
    }
}
