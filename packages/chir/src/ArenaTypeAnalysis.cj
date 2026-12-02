package cjcj::chir

import std.collection.*

private let ARENA_TYPE_UNSEEN = ARENA_INVALID_ID - 1

func ArenaOptFinal(types: ChirTypeReader, typeId: ChirTypeId): Bool {
    if (!ArenaOptKind(types, typeId, TypeKind.TYPE_CLASS)) { return false }
    let id = types.ReadType(typeId).defId
    if (id == ARENA_INVALID_ID) { return false }
    let def = types.ReadDefinition(id)
    return !def.isInterface && !ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.ABSTRACT) &&
        (ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.FINAL) ||
            !ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.VIRTUAL))
}

func ArenaOptConstructorReturnsReceiver(fn: FuncSlot): Bool {
    return !ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.STATIC) &&
        !ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.FOREIGN) &&
        (fn.kind == UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) ||
            fn.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_CLASS_CONSTRUCTOR)))
}

// Exact dynamic types are stored by physical value index. INVALID is the
// overdefined state, and UNSEEN is the identity element for a CFG join.
public class ArenaTypeAnalysis {
    private let body: ChirBodyReader
    private let types: ChirTypeReader
    private let concrete: Array<ChirTypeId>
    private let reachable: Array<Bool>
    private let allocations = ArrayList<ValId>()
    private let trackedLoads: Array<Bool>
    private let blockWork = ArrayList<BlockId>()
    private let incoming: Array<ChirTypeId>
    private let queued: Array<Bool>

    public init(body: ChirBodyReader) {
        this.body = body
        types = body.Types()
        concrete = Array<ChirTypeId>(Int64(body.ValueCount()), repeat: ARENA_TYPE_UNSEEN)
        reachable = Array<Bool>(Int64(body.BlockCount()), repeat: false)
        trackedLoads = Array<Bool>(Int64(body.ExprCount()), repeat: false)
        incoming = Array<ChirTypeId>(Int64(body.BlockCount()), repeat: ARENA_TYPE_UNSEEN)
        queued = Array<Bool>(Int64(body.BlockCount()), repeat: false)
        if (body.RootGroup() != ARENA_INVALID_ID) { MarkReachable(body.RootGroup()) }
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            if (ArenaValueTag(value) != ARENA_LOCAL) { concrete[Int64(i)] = StaticType(body.ReadValue(value).typeId) }
            if (TrackAllocation(value)) { allocations.add(value) }
        }
        Solve()
    }

    public func ConcreteType(value: ValId): ChirTypeId {
        let ty = Fact(value)
        if (ty == ARENA_TYPE_UNSEEN) { ARENA_INVALID_ID } else { ty }
    }

    private func Fact(value: ValId): ChirTypeId { concrete[Int64(ArenaValueIndex(value))] }

    private func Join(a: ChirTypeId, b: ChirTypeId): ChirTypeId {
        if (a == b || b == ARENA_TYPE_UNSEEN) { return a }
        if (a == ARENA_TYPE_UNSEEN) { return b }
        return ARENA_INVALID_ID
    }

    private func Update(val: ValId, typeId: ChirTypeId): Bool {
        let i = Int64(ArenaValueIndex(val))
        let next = Join(concrete[i], typeId)
        if (concrete[i] == next) { return false }
        concrete[i] = next
        return true
    }

    private func StaticType(id: ChirTypeId): ChirTypeId {
        if (ArenaOptFinal(types, id)) { return id }
        if (id == ARENA_INVALID_ID) { return id }
        let kind = types.ReadType(id).kind
        if (kind > 0 && kind <= UInt8(TypeKindIndex(TypeKind.TYPE_UNIT)) ||
            kind == UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT)) || kind == UInt8(TypeKindIndex(TypeKind.TYPE_ENUM))) {
            return id
        }
        return ARENA_INVALID_ID
    }

    private func MarkReachable(group: GroupId): Unit {
        let entry = body.ReadGroup(group).entry
        if (entry == ARENA_INVALID_ID) { return }
        let pending = ArrayList<BlockId>()
        EnqueueReachable(entry, pending)
        var i = 0i64
        while (i < pending.size) {
            let row = body.ReadBlock(pending[i])
            i++
            var expr = row.firstExpr
            while (expr != ARENA_INVALID_ID) {
                let children = body.OwnedGroups(expr)
                for (j in 0..children.len) { EnqueueReachable(body.ReadGroup(body.IdAt(children, j)).entry, pending) }
                for (j in body.FirstSuccessor(expr)..body.OperandCount(expr)) {
                    EnqueueReachable(body.ReadValue(body.Operand(expr, j)).meta, pending)
                }
                expr = body.ReadLink(expr).next
            }
        }
    }

    private func EnqueueReachable(block: BlockId, pending: ArrayList<BlockId>): Unit {
        if (block != ARENA_INVALID_ID && !reachable[Int64(block)]) {
            reachable[Int64(block)] = true
            pending.add(block)
        }
    }

    private func TrackAllocation(value: ValId): Bool {
        if (ArenaValueTag(value) != ARENA_LOCAL) { return false }
        let row = body.ReadValue(value)
        if (!ArenaOptKind(types, row.typeId, TypeKind.TYPE_REFTYPE) || row.defExpr == ARENA_INVALID_ID) { return false }
        let base = types.TypeArgument(row.typeId, 0)
        if (!ArenaOptKind(types, base, TypeKind.TYPE_CLASS) && !ArenaOptKind(types, base, TypeKind.TYPE_GENERIC)) {
            return false
        }
        let def = body.ReadExpr(row.defExpr)
        if (ArenaExprKind(def.kind) != ExprKind.ALLOCATE ||
            !reachable[Int64(body.ReadLink(row.defExpr).parent)]) { return false }
        let group = body.ReadBlock(body.ReadLink(row.defExpr).parent).group
        var hasLoad = false
        for (i in 0..row.userLen) {
            let user = body.User(value, i)
            if (body.ReadBlock(body.ReadLink(user).parent).group != group) { return false }
            match (ArenaExprKind(body.ReadExpr(user).kind)) {
                case ExprKind.LOAD => hasLoad = true
                case ExprKind.STORE =>
                    if (body.Operand(user, 1) != value || body.Operand(user, 0) == value) { return false }
                case ExprKind.DEBUGEXPR => ()
                case _ => return false
            }
        }
        if (!hasLoad) { return false }
        for (i in 0..row.userLen) {
            let user = body.User(value, i)
            if (ArenaExprKind(body.ReadExpr(user).kind) == ExprKind.LOAD) { trackedLoads[Int64(user)] = true }
        }
        return true
    }

    private func Solve(): Unit {
        var changed = true
        while (changed) {
            changed = false
            for (expr in 0..body.ExprCount()) {
                if (body.IsDeleted(expr) || trackedLoads[Int64(expr)] ||
                    !reachable[Int64(body.ReadLink(expr).parent)]) { continue }
                let result = body.ReadExpr(expr).result
                if (result != ARENA_INVALID_ID && Update(result, Transfer(expr, result))) { changed = true }
            }
            for (allocation in allocations) {
                if (SolveAllocation(allocation)) { changed = true }
            }
        }
    }

    private func Transfer(expr: ExprId, result: ValId): ChirTypeId {
        let resultType = body.ReadValue(result).typeId
        let known = StaticType(resultType)
        if (known != ARENA_INVALID_ID) { return known }
        match (ArenaExprKind(body.ReadExpr(expr).kind)) {
            case ExprKind.CLASS_STATIC_CAST | ExprKind.BOX | ExprKind.CAST_TO_GENERIC | ExprKind.CAST_TO_CONCRETE =>
                let operand = body.Operand(expr, 0)
                // A reference cast aliases mutable contents. Only the local
                // allocation transfer establishes facts for loads through refs.
                if (ArenaOptKind(types, body.ReadValue(operand).typeId, TypeKind.TYPE_REFTYPE) ||
                    ArenaOptKind(types, resultType, TypeKind.TYPE_REFTYPE)) { return ARENA_INVALID_ID }
                return Fact(operand)
            case ExprKind.ALLOCATE | ExprKind.TRY_ALLOCATE =>
                let allocated = UInt32(body.WordAt(body.Payload(expr), 0))
                if (ArenaOptKind(types, resultType, TypeKind.TYPE_REFTYPE) &&
                    types.TypeArgument(resultType, 0) == allocated &&
                    ArenaOptKind(types, allocated, TypeKind.TYPE_CLASS)) { return allocated }
            case ExprKind.APPLY | ExprKind.TRY_APPLY =>
                let callee = body.Operand(expr, 0)
                if (ArenaValueTag(callee) == ARENA_FUNCTION && body.FirstSuccessor(expr) >= 2 &&
                    ArenaOptConstructorReturnsReceiver(types.ReadFunction(body.ReadValue(callee).meta))) {
                    return Fact(body.Operand(expr, 1))
                }
            case _ => ()
        }
        return ARENA_INVALID_ID
    }

    private func SolveAllocation(value: ValId): Bool {
        let def = body.ReadValue(value).defExpr
        let entry = body.ReadGroup(body.ReadBlock(body.ReadLink(def).parent).group).entry
        let group = body.ReadGroup(body.ReadBlock(entry).group)
        let blocks = ArenaSpan(start: group.blockStart, len: group.blockLen)
        for (i in 0..blocks.len) { incoming[Int64(body.IdAt(blocks, i))] = ARENA_TYPE_UNSEEN }
        incoming[Int64(entry)] = ARENA_INVALID_ID
        blockWork.add(entry)
        queued[Int64(entry)] = true
        var changed = false
        while (!blockWork.isEmpty()) {
            let block = blockWork.remove(at: blockWork.size - 1)
            queued[Int64(block)] = false
            var state = incoming[Int64(block)]
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let row = body.ReadExpr(expr)
                let kind = ArenaExprKind(row.kind)
                if (expr == def) {
                    state = ARENA_INVALID_ID
                } else if (kind == ExprKind.STORE && body.Operand(expr, 1) == value) {
                    state = Fact(body.Operand(expr, 0))
                } else if (kind == ExprKind.LOAD && body.Operand(expr, 0) == value &&
                    row.result != ARENA_INVALID_ID && Update(row.result, state)) {
                    changed = true
                }
                for (j in body.FirstSuccessor(expr)..body.OperandCount(expr)) {
                    let dest = Int64(body.ReadValue(body.Operand(expr, j)).meta)
                    let merged = Join(incoming[dest], state)
                    if (merged != incoming[dest]) {
                        incoming[dest] = merged
                        if (!queued[dest]) {
                            queued[dest] = true
                            blockWork.add(UInt32(dest))
                        }
                    }
                }
                expr = body.ReadLink(expr).next
            }
        }
        return changed
    }
}
