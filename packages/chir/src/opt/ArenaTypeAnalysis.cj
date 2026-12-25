package cjcj::chir.opt

import cjcj::chir.*
import cjcj::basic.Linkage as BasicLinkage
import std.collection.*

// A class value can have one reference layer. Further layers address storage.
func ArenaOptValueType(types: ChirTypeReader, id: ChirTypeId): ChirTypeId {
    if (!ArenaOptKind(types, id, TypeKind.TYPE_REFTYPE)) { return id }
    let base = types.TypeArgument(id, 0)
    if (ArenaOptKind(types, base, TypeKind.TYPE_REFTYPE)) { return ARENA_INVALID_ID }
    return base
}

func ArenaOptFinal(types: ChirTypeReader, typeId: ChirTypeId): Bool {
    if (!ArenaOptKind(types, typeId, TypeKind.TYPE_CLASS)) { return false }
    let id = types.ReadType(typeId).defId
    if (id == ARENA_INVALID_ID) { return false }
    let def = types.ReadDefinition(id)
    return !def.isInterface && !ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.ABSTRACT) &&
        (ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.FINAL) ||
            !ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.VIRTUAL))
}

func ArenaOptConstructorReturnsReceiver(types: ChirTypeReader, fn: FuncSlot): Bool {
    return ConstructorReturnsReceiver(types, fn)
}

// Three-height join-semilattice of exact dynamic types (rustc JoinSemiLattice):
//   Bottom (no information yet) < Exact(id) < Top (overdefined / unknown).
// The representation is private: the only way to build an Exact element is
// `Of`, which maps ARENA_INVALID_ID to Top. Exact(ARENA_INVALID_ID) is therefore
// unconstructible, so Join is idempotent for every constructible value and an
// invalid id or Bottom can never reach a subtype query, a cast or a rewrite.
private enum ArenaTypeFactRepr {
    | FactBottom
    | FactExact(ChirTypeId)
    | FactTop
}

public struct ArenaTypeFact <: Equatable<ArenaTypeFact> {
    private let repr: ArenaTypeFactRepr

    private init(repr: ArenaTypeFactRepr) { this.repr = repr }

    public static prop Bottom: ArenaTypeFact {
        get() { ArenaTypeFact(ArenaTypeFactRepr.FactBottom) }
    }

    public static prop Top: ArenaTypeFact {
        get() { ArenaTypeFact(ArenaTypeFactRepr.FactTop) }
    }

    public static func Of(id: ChirTypeId): ArenaTypeFact {
        if (id == ARENA_INVALID_ID) {
            ArenaTypeFact(ArenaTypeFactRepr.FactTop)
        } else {
            ArenaTypeFact(ArenaTypeFactRepr.FactExact(id))
        }
    }

    // Bottom is the identity, Top is absorbing, and two different exact types
    // are overdefined.
    public func Join(other: ArenaTypeFact): ArenaTypeFact {
        match ((repr, other.repr)) {
            case (ArenaTypeFactRepr.FactBottom, _) => other
            case (_, ArenaTypeFactRepr.FactBottom) => this
            case (ArenaTypeFactRepr.FactExact(a), ArenaTypeFactRepr.FactExact(b)) =>
                if (a == b) { this } else { ArenaTypeFact(ArenaTypeFactRepr.FactTop) }
            case _ => ArenaTypeFact(ArenaTypeFactRepr.FactTop)
        }
    }

    // The proven exact type, or ARENA_INVALID_ID for Bottom and Top.
    public func ExactType(): ChirTypeId {
        match (repr) {
            case ArenaTypeFactRepr.FactExact(id) => id
            case _ => ARENA_INVALID_ID
        }
    }

    public func IsExact(): Bool {
        match (repr) {
            case ArenaTypeFactRepr.FactExact(_) => true
            case _ => false
        }
    }

    public func IsBottom(): Bool {
        match (repr) {
            case ArenaTypeFactRepr.FactBottom => true
            case _ => false
        }
    }

    public func IsTop(): Bool {
        match (repr) {
            case ArenaTypeFactRepr.FactTop => true
            case _ => false
        }
    }

    public operator func ==(other: ArenaTypeFact): Bool {
        match ((repr, other.repr)) {
            case (ArenaTypeFactRepr.FactBottom, ArenaTypeFactRepr.FactBottom) => true
            case (ArenaTypeFactRepr.FactTop, ArenaTypeFactRepr.FactTop) => true
            case (ArenaTypeFactRepr.FactExact(a), ArenaTypeFactRepr.FactExact(b)) => a == b
            case _ => false
        }
    }

    public operator func !=(other: ArenaTypeFact): Bool { !(this == other) }
}

// Exact dynamic types are stored by physical value index as ArenaTypeFact
// lattice elements. Direct calls can also use exact returns proved for small,
// package-local factory bodies before rewriting any call sites.
public class ArenaTypeAnalysis {
    private let body: ChirBodyReader
    private let types: ChirTypeArena
    private let subtypes: HashMap<UInt64, Bool>
    private let factoryReturns: HashMap<FuncId, ChirTypeId>
    private let concrete: Array<ArenaTypeFact>
    private let reachable: Array<Bool>
    private let slots: Array<UInt32>
    private let work: ArenaRpoWorklist
    private let incoming: Array<Array<ArenaTypeFact>>
    private let scratch: Array<Array<ArenaTypeFact>>

    public init(body: ChirBodyReader) { this(body, subtypes: HashMap<UInt64, Bool>()) }

    init(body: ChirBodyReader, subtypes!: HashMap<UInt64, Bool>,
        factoryReturns!: HashMap<FuncId, ChirTypeId> = HashMap<FuncId, ChirTypeId>()) {
        this.body = body
        this.subtypes = subtypes
        this.factoryReturns = factoryReturns
        types = (body.Types() as ChirTypeArena).getOrThrow()
        concrete = Array<ArenaTypeFact>(Int64(body.ValueCount()), repeat: ArenaTypeFact.Bottom)
        slots = Array<UInt32>(concrete.size, repeat: ARENA_INVALID_ID)
        reachable = Array<Bool>(Int64(body.BlockCount()), repeat: false)
        incoming = Array<Array<ArenaTypeFact>>(reachable.size, repeat: [])
        scratch = Array<Array<ArenaTypeFact>>(Int64(body.GroupCount()), repeat: [])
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
            scratch[g] = Array<ArenaTypeFact>(Int64(counts[g]), repeat: ArenaTypeFact.Bottom)
        }
        if (body.RootGroup() != ARENA_INVALID_ID) { Seed(body.RootGroup()) }
        while (!work.IsEmpty()) { Visit(work.Pop()) }
    }

    // Only a proven Exact fact is exposed; Bottom and Top both map to INVALID.
    public func ConcreteType(value: ValId): ChirTypeId { Fact(value).ExactType() }

    public func TypeFact(value: ValId): ArenaTypeFact { Fact(value) }

    private func Fact(value: ValId): ArenaTypeFact { concrete[Int64(ArenaValueIndex(value))] }

    private func Update(val: ValId, fact: ArenaTypeFact): Bool {
        let i = Int64(ArenaValueIndex(val))
        let next = concrete[i].Join(fact)
        if (concrete[i] == next) { return false }
        concrete[i] = next
        return true
    }

    private func StaticType(id: ChirTypeId): ArenaTypeFact {
        let base = ArenaOptValueType(types, id)
        if (ArenaOptFinal(types, base)) { return ArenaTypeFact.Of(base) }
        if (id == ARENA_INVALID_ID) { return ArenaTypeFact.Top }
        let kind = types.ReadType(id).kind
        if (kind > 0 && kind <= UInt8(TypeKindIndex(TypeKind.TYPE_UNIT)) ||
            kind == UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT)) || kind == UInt8(TypeKindIndex(TypeKind.TYPE_ENUM))) {
            return ArenaTypeFact.Of(id)
        }
        return ArenaTypeFact.Top
    }

    private func Seed(group: GroupId): Unit {
        let entry = body.ReadGroup(group).entry
        if (entry == ARENA_INVALID_ID || reachable[Int64(entry)]) { return }
        incoming[Int64(entry)] = Array<ArenaTypeFact>(scratch[Int64(group)].size, repeat: ArenaTypeFact.Top)
        reachable[Int64(entry)] = true
        work.Schedule(entry)
    }

    private func TrackAllocation(value: ValId): Bool {
        if (ArenaValueTag(value) != ARENA_LOCAL) { return false }
        let row = body.ReadValue(value)
        if (!ArenaOptKind(types, row.typeId, TypeKind.TYPE_REFTYPE) || row.defExpr == ARENA_INVALID_ID) { return false }
        let base = ArenaOptValueType(types, types.TypeArgument(row.typeId, 0))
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
                case ExprKind.LOAD =>
                    if (body.Operand(user, 0) != value) { return false }
                    hasLoad = true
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
                if (slot != ARENA_INVALID_ID) { state[Int64(slot)] = ArenaTypeFact.Top }
                let source = if (kind == ExprKind.LOAD) { slots[ArenaIndexOfValue(instruction.op0)] } else { ARENA_INVALID_ID }
                let fact = if (source == ARENA_INVALID_ID) { Transfer(expr, result) } else {
                    let known = StaticType(body.ReadValue(result).typeId)
                    if (known.IsExact()) { known } else { state[Int64(source)] }
                }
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

    private func Merge(dest: BlockId, state: Array<ArenaTypeFact>): Unit {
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
            let merged = next[i].Join(state[i])
            if (merged != next[i]) { next[i] = merged; changed = true }
        }
        if (changed) { work.Schedule(dest) }
    }

    private func Subtype(sub: ChirTypeId, sup: ChirTypeId): Bool {
        sub != ARENA_INVALID_ID && sup != ARENA_INVALID_ID && ArenaCachedSubtype(types, sub, sup, subtypes)
    }

    private func Transfer(expr: ExprId, result: ValId): ArenaTypeFact {
        let resultType = body.ReadValue(result).typeId
        let known = StaticType(resultType)
        if (known.IsExact()) { return known }
        match (ArenaExprKind(body.ReadExpr(expr).kind)) {
            case ExprKind.CLASS_STATIC_CAST | ExprKind.BOX | ExprKind.CAST_TO_GENERIC | ExprKind.CAST_TO_CONCRETE =>
                // A cast only forwards a proven Exact(ty) when ty satisfies both
                // the operand's static type and the cast's destination type.
                // Bottom is never forwarded, and downcasts, unsafe casts and
                // generic pass-through casts whose relation cannot be proven
                // here are overdefined (Top).
                let operand = body.Operand(expr, 0)
                let source = ArenaOptValueType(types, body.ReadValue(operand).typeId)
                let dest = ArenaOptValueType(types, resultType)
                if (source == ARENA_INVALID_ID || dest == ARENA_INVALID_ID) { return ArenaTypeFact.Top }
                let input = Fact(operand)
                // Bottom stays Bottom (Join identity) so a later visit can refine
                // it; it is never exposed as a concrete type.
                if (input.IsBottom()) { return ArenaTypeFact.Bottom }
                let ty = input.ExactType()
                if (ty != ARENA_INVALID_ID && Subtype(ty, dest) && Subtype(ty, source)) {
                    return ArenaTypeFact.Of(ty)
                }
            case ExprKind.ALLOCATE | ExprKind.TRY_ALLOCATE =>
                let allocated = ArenaPayloadType(body, expr)
                if (allocated != ARENA_INVALID_ID && ArenaOptKind(types, resultType, TypeKind.TYPE_REFTYPE) &&
                    types.TypeArgument(resultType, 0) == allocated &&
                    ArenaOptKind(types, allocated, TypeKind.TYPE_CLASS)) { return ArenaTypeFact.Of(allocated) }
            case ExprKind.APPLY | ExprKind.TRY_APPLY =>
                let callee = body.Operand(expr, 0)
                if (ArenaValueTag(callee) != ARENA_FUNCTION) { return ArenaTypeFact.Top }
                let target = body.ReadValue(callee)
                let fn = types.ReadFunction(target.meta)
                if (body.FirstSuccessor(expr) >= 2 && ArenaOptConstructorReturnsReceiver(types, fn)) {
                    let receiver = Fact(body.Operand(expr, 1))
                    if (receiver.IsBottom() || receiver.IsExact()) { return receiver }
                }
                if (let Some(exact) <- factoryReturns.get(target.meta)) {
                    let (name, _) = body.ValueNames(callee)
                    if (target.typeId == fn.signature && (name == ARENA_INVALID_ID || name == fn.name) &&
                        ArenaCallPayload(body, body.Payload(expr)).typeArgs.len == 0 &&
                        Subtype(exact, ArenaOptValueType(types, resultType))) { return ArenaTypeFact.Of(exact) }
                }
            case _ => ()
        }
        return ArenaTypeFact.Top
    }
}

// The narrowest static class type an upcast chain or a private local slot still
// proves for a receiver. Unlike ArenaTypeAnalysis this is an upper bound, not an
// exact dynamic type: the value may be an instance of any subtype of the result.
// The walk is flow insensitive, so a slot must hold the same bound in all stores.
class ArenaReceiverBound {
    private let body: ChirBodyReader
    private let types: ChirTypeArena
    private let subtypes: HashMap<UInt64, Bool>
    private var fuel = 32i64

    init(body: ChirBodyReader, subtypes: HashMap<UInt64, Bool>) {
        this.body = body
        this.subtypes = subtypes
        types = (body.Types() as ChirTypeArena).getOrThrow()
    }

    func Of(value: ValId): ChirTypeId {
        let row = body.ReadValue(value)
        if (!ArenaOptKind(types, row.typeId, TypeKind.TYPE_REFTYPE)) { return ARENA_INVALID_ID }
        let declared = ArenaOptValueType(types, row.typeId)
        if (!ArenaOptKind(types, declared, TypeKind.TYPE_CLASS)) { return ARENA_INVALID_ID }
        if (fuel <= 0 || ArenaValueTag(value) != ARENA_LOCAL || row.defExpr == ARENA_INVALID_ID) { return declared }
        fuel--
        let source = match (ArenaExprKind(body.ReadExpr(row.defExpr).kind)) {
            case ExprKind.CLASS_STATIC_CAST => Of(body.Operand(row.defExpr, 0))
            case ExprKind.LOAD => Stored(body.Operand(row.defExpr, 0))
            case _ => ARENA_INVALID_ID
        }
        // A downcast's operand is wider than its result and proves nothing.
        return if (source != ARENA_INVALID_ID && ArenaCachedSubtype(types, source, declared, subtypes)) { source } else {
            declared
        }
    }

    // Any use other than a direct load or store can write the slot elsewhere.
    private func Stored(slot: ValId): ChirTypeId {
        let row = body.ReadValue(slot)
        if (ArenaValueTag(slot) != ARENA_LOCAL || row.defExpr == ARENA_INVALID_ID || row.userLen > 16 ||
            ArenaExprKind(body.ReadExpr(row.defExpr).kind) != ExprKind.ALLOCATE) { return ARENA_INVALID_ID }
        var bound = ARENA_INVALID_ID
        for (i in 0..row.userLen) {
            let use = body.User(slot, i)
            match (ArenaExprKind(body.ReadExpr(use).kind)) {
                case ExprKind.LOAD | ExprKind.DEBUGEXPR => ()
                case ExprKind.STORE =>
                    if (body.Operand(use, 1) != slot || body.Operand(use, 0) == slot) { return ARENA_INVALID_ID }
                    let stored = Of(body.Operand(use, 0))
                    if (stored == ARENA_INVALID_ID || (bound != ARENA_INVALID_ID && bound != stored)) {
                        return ARENA_INVALID_ID
                    }
                    bound = stored
                case _ => return ARENA_INVALID_ID
            }
        }
        return bound
    }
}

func ArenaFactoryReturns(pkg: ChirArenaPackage): HashMap<FuncId, ChirTypeId> {
    let types = pkg.typeArena
    let returns = HashMap<FuncId, ChirTypeId>()
    let subtypes = HashMap<UInt64, Bool>()
    for (id in 0..types.FunctionCount()) {
        let body = pkg.GetBody(id) ?? continue
        let root = body.RootGroup()
        if (root == ARENA_INVALID_ID || body.GroupCount() != 1 || body.ExprCount() > 32) { continue }
        let group = body.ReadGroup(root)
        if (group.blockLen != 1) { continue }
        let fn = types.ReadFunction(id)
        if (!fn.defined || fn.signature == ARENA_INVALID_ID || fn.genericParams.len != 0 || fn.isCFFIWrapper ||
            (fn.sourceSignature != ARENA_INVALID_ID && fn.sourceSignature != fn.signature) ||
            pkg.FunctionLinkTypeInfo(id) != BasicLinkage.INTERNAL || IsCFunc(types, fn.signature)) { continue }
        let sig = types.ReadType(fn.signature)
        if (sig.argLen == 0) { continue }
        let declared = ArenaOptValueType(types, types.TypeArgument(fn.signature, sig.argLen - 1))
        if (!IsClass(types, declared) || ArenaIsGenericOrThisType(types, declared) || ArenaOptFinal(types, declared)) {
            continue
        }
        let value = ArenaFactoryReturnValue(body, group)
        if (value == ARENA_INVALID_ID) { continue }
        if (!ArenaReturnsFreshAllocation(body, value)) { continue }
        let exact = ArenaTypeAnalysis(body, subtypes: subtypes).ConcreteType(value)
        if (IsClass(types, exact) && !ArenaIsGenericOrThisType(types, exact) &&
            ArenaCachedSubtype(types, exact, declared, subtypes)) {
            returns[id] = exact
        }
    }
    return returns
}

private func ArenaFactoryReturnValue(body: ChirBodyReader, group: GroupSlot): ValId {
    let exit = body.ReadBlock(group.entry).lastExpr
    if (exit == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(exit).kind) != ExprKind.EXIT) { return ARENA_INVALID_ID }
    let slot = group.returnValue
    if (slot == ARENA_INVALID_ID) {
        return if (body.OperandCount(exit) == 1) { body.Operand(exit, 0) } else { ARENA_INVALID_ID }
    }
    if (body.OperandCount(exit) != 0) { return ARENA_INVALID_ID }
    let row = body.ReadValue(slot)
    if (row.defExpr == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(row.defExpr).kind) != ExprKind.ALLOCATE) {
        return ARENA_INVALID_ID
    }
    var value = ARENA_INVALID_ID
    for (i in 0..row.userLen) {
        let use = body.User(slot, i)
        match (ArenaExprKind(body.ReadExpr(use).kind)) {
            case ExprKind.STORE =>
                if (value != ARENA_INVALID_ID || body.Operand(use, 1) != slot) { return ARENA_INVALID_ID }
                value = body.Operand(use, 0)
            case ExprKind.LOAD | ExprKind.EXIT | ExprKind.DEBUGEXPR => ()
            case _ => return ARENA_INVALID_ID
        }
    }
    return value
}

private func ArenaReturnsFreshAllocation(body: ChirBodyReader, returned: ValId): Bool {
    var value = returned
    for (_ in 0..body.ExprCount()) {
        if (ArenaValueTag(value) != ARENA_LOCAL) { return false }
        let def = body.ReadValue(value).defExpr
        if (def == ARENA_INVALID_ID) { return false }
        match (ArenaExprKind(body.ReadExpr(def).kind)) {
            case ExprKind.ALLOCATE => return IsClass(body.Types(), ArenaPayloadType(body, def))
            case ExprKind.CLASS_STATIC_CAST => value = body.Operand(def, 0)
            case ExprKind.APPLY =>
                let callee = body.Operand(def, 0)
                if (ArenaValueTag(callee) != ARENA_FUNCTION || body.FirstSuccessor(def) < 2 ||
                    !ArenaOptConstructorReturnsReceiver(body.Types(), body.Types().ReadFunction(body.ReadValue(callee).meta))) {
                    return false
                }
                value = body.Operand(def, 1)
            case _ => return false
        }
    }
    return false
}
