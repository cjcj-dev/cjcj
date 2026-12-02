package cjcj::chir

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
    private let slots: Array<UInt32>
    private let work: ArenaRpoWorklist
    private let incoming: Array<Array<ChirTypeId>>
    private let scratch: Array<Array<ChirTypeId>>

    public init(body: ChirBodyReader) {
        this.body = body
        types = body.Types()
        concrete = Array<ChirTypeId>(Int64(body.ValueCount()), repeat: ARENA_TYPE_UNSEEN)
        slots = Array<UInt32>(concrete.size, repeat: ARENA_INVALID_ID)
        reachable = Array<Bool>(Int64(body.BlockCount()), repeat: false)
        incoming = Array<Array<ChirTypeId>>(reachable.size, repeat: [])
        scratch = Array<Array<ChirTypeId>>(Int64(body.GroupCount()), repeat: [])
        work = ArenaRpoWorklist(body)
        let counts = Array<UInt32>(Int64(body.GroupCount()), repeat: 0)
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            if (ArenaValueTag(value) != ARENA_LOCAL) { concrete[Int64(i)] = StaticType(body.ReadValue(value).typeId) }
            if (TrackAllocation(value)) {
                let block = body.ReadLink(body.ReadValue(value).defExpr).parent
                let group = Int64(body.ReadBlock(block).group)
                slots[Int64(i)] = counts[group]
                counts[group]++
            }
        }
        for (g in 0..counts.size) {
            scratch[g] = Array<ChirTypeId>(Int64(counts[g]), repeat: ARENA_TYPE_UNSEEN)
        }
        if (body.RootGroup() != ARENA_INVALID_ID) { Seed(body.RootGroup()) }
        while (!work.IsEmpty()) { Visit(work.Pop()) }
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

    private func Seed(group: GroupId): Unit {
        let entry = body.ReadGroup(group).entry
        if (entry == ARENA_INVALID_ID || reachable[Int64(entry)]) { return }
        incoming[Int64(entry)] = Array<ChirTypeId>(scratch[Int64(group)].size, repeat: ARENA_INVALID_ID)
        reachable[Int64(entry)] = true
        work.Schedule(entry)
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
            !work.InGroupCFG(body.ReadLink(row.defExpr).parent)) { return false }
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
        return hasLoad
    }

    // Transfer all of this group's private slots in instruction order. SSA
    // facts also flow to users in other blocks (including captured values).
    private func Visit(block: BlockId): Unit {
        let row = body.ReadBlock(block)
        let state = scratch[Int64(row.group)]
        incoming[Int64(block)].copyTo(state)
        var expr = row.firstExpr
        while (expr != ARENA_INVALID_ID) {
            let instruction = body.ReadExpr(expr)
            let result = instruction.result
            let kind = ArenaExprKind(instruction.kind)
            if (kind == ExprKind.STORE) {
                let slot = slots[ArenaIndexOfValue(instruction.op1)]
                if (slot != ARENA_INVALID_ID) { state[Int64(slot)] = Fact(instruction.op0) }
            }
            if (result != ARENA_INVALID_ID) {
                let slot = slots[ArenaIndexOfValue(result)]
                if (slot != ARENA_INVALID_ID) { state[Int64(slot)] = ARENA_INVALID_ID }
                let source = if (kind == ExprKind.LOAD) { slots[ArenaIndexOfValue(instruction.op0)] } else { ARENA_INVALID_ID }
                let fact = if (source == ARENA_INVALID_ID) { Transfer(expr, result) } else { state[Int64(source)] }
                if (Update(result, fact)) {
                    for (j in 0..body.ReadValue(result).userLen) {
                        let user = body.ReadLink(body.User(result, j)).parent
                        if (user != block && reachable[Int64(user)]) { work.Schedule(user) }
                    }
                }
            }
            let groups = body.OwnedGroups(expr)
            for (j in 0..groups.len) { Seed(body.IdAt(groups, j)) }
            for (j in body.FirstSuccessor(expr)..body.OperandCount(expr)) {
                Merge(ArenaTarget(body, expr, j), state)
            }
            expr = body.ReadLink(expr).next
        }
    }

    private func Merge(dest: BlockId, state: Array<ChirTypeId>): Unit {
        let b = Int64(dest)
        if (!reachable[b]) {
            reachable[b] = true
            incoming[b] = state.clone()
            work.Schedule(dest)
            return
        }
        let next = incoming[b]
        var changed = false
        for (i in 0..state.size) {
            let merged = Join(next[i], state[i])
            if (merged != next[i]) { next[i] = merged; changed = true }
        }
        if (changed) { work.Schedule(dest) }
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
}
