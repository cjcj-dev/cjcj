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

// Fail-closed, on-demand exact element type-set analysis for non-escaping local
// RawArray<Ref<Class>> allocations (including those wrapped in a local
// std.core:Array<Ref<Class>> slot). Proves that the backing raw array never
// escapes, is fully initialized before any element read, and only ever receives
// values whose dynamic types belong to a closed set of 1..4 concrete classes.
class ArenaLocalArrayElementTypes {
    private let body: ChirBodyReader
    private let types: ChirTypeArena
    private let facts: ArenaTypeAnalysis
    private let subtypes: HashMap<UInt64, Bool>
    private let cache = HashMap<ValId, Array<ChirTypeId>>()

    init(body: ChirBodyReader, facts: ArenaTypeAnalysis, subtypes: HashMap<UInt64, Bool>) {
        this.body = body
        this.facts = facts
        this.subtypes = subtypes
        types = (body.Types() as ChirTypeArena).getOrThrow()
    }

    func ElementTypes(value: ValId): Array<ChirTypeId> {
        let getExpr = TraceElementLoad(value, 6)
        if (getExpr == ARENA_INVALID_ID) { return [] }
        return ElementTypesOfLoadExpr(getExpr, 8)
    }

    private func ElementTypesOfLoadExpr(getExpr: ExprId, fuel: Int64): Array<ChirTypeId> {
        if (fuel <= 0 || getExpr == ARENA_INVALID_ID) { return [] }
        let raw = OriginRawArray(body.Operand(getExpr, 0), 6)
        if (raw == ARENA_INVALID_ID) { return [] }
        if (let Some(cached) <- cache.get(raw)) { return cached }
        // Seed empty to break any cycle before analyzing.
        cache[raw] = []
        let resolved = AnalyzeRawArray(raw, fuel)
        cache[raw] = resolved
        return resolved
    }

    private func TraceElementLoad(val: ValId, fuel: Int64): ExprId {
        if (fuel <= 0 || val == ARENA_INVALID_ID || ArenaValueTag(val) != ARENA_LOCAL) { return ARENA_INVALID_ID }
        let def = body.ReadValue(val).defExpr
        if (def == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
        let kind = ArenaExprKind(body.ReadExpr(def).kind)
        if (kind == ExprKind.INTRINSIC || kind == ExprKind.TRY_INTRINSIC) {
            let intr = ArenaPayloadIntrinsic(body, def)
            if ((intr == IntrinsicKind.ARRAY_GET || intr == IntrinsicKind.ARRAY_GET_UNCHECKED) &&
                body.FirstSuccessor(def) == 2) {
                return def
            }
            return ARENA_INVALID_ID
        }
        if (kind == ExprKind.CLASS_STATIC_CAST) {
            let src = body.Operand(def, 0)
            let srcClass = ArenaOptValueType(types, body.ReadValue(src).typeId)
            let dstClass = ArenaOptValueType(types, body.ReadValue(val).typeId)
            if (srcClass != ARENA_INVALID_ID && dstClass != ARENA_INVALID_ID &&
                ArenaCachedSubtype(types, srcClass, dstClass, subtypes)) {
                return TraceElementLoad(src, fuel - 1)
            }
            return ARENA_INVALID_ID
        }
        if (kind == ExprKind.LOAD) {
            let slot = body.Operand(def, 0)
            if (ArenaValueTag(slot) != ARENA_LOCAL) { return ARENA_INVALID_ID }
            let slotRow = body.ReadValue(slot)
            if (slotRow.defExpr == ARENA_INVALID_ID || slotRow.userLen > 16 ||
                ArenaExprKind(body.ReadExpr(slotRow.defExpr).kind) != ExprKind.ALLOCATE) {
                return ARENA_INVALID_ID
            }
            let slotGroup = body.ReadBlock(body.ReadLink(slotRow.defExpr).parent).group
            var stored = ARENA_INVALID_ID
            for (i in 0..slotRow.userLen) {
                let u = body.User(slot, i)
                if (body.ReadBlock(body.ReadLink(u).parent).group != slotGroup) { return ARENA_INVALID_ID }
                match (ArenaExprKind(body.ReadExpr(u).kind)) {
                    case ExprKind.LOAD => if (body.Operand(u, 0) != slot) { return ARENA_INVALID_ID }
                    case ExprKind.DEBUGEXPR => ()
                    case ExprKind.STORE =>
                        if (body.Operand(u, 1) != slot || body.Operand(u, 0) == slot ||
                            stored != ARENA_INVALID_ID) { return ARENA_INVALID_ID }
                        stored = body.Operand(u, 0)
                    case _ => return ARENA_INVALID_ID
                }
            }
            if (stored != ARENA_INVALID_ID && SlotDefinitelyInitialized(slot)) {
                return TraceElementLoad(stored, fuel - 1)
            }
        }
        return ARENA_INVALID_ID
    }

    private func OriginRawArray(rawOrAlias: ValId, fuel: Int64): ValId {
        if (fuel <= 0 || rawOrAlias == ARENA_INVALID_ID || ArenaValueTag(rawOrAlias) != ARENA_LOCAL) {
            return ARENA_INVALID_ID
        }
        let def = body.ReadValue(rawOrAlias).defExpr
        if (def == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
        let kind = ArenaExprKind(body.ReadExpr(def).kind)
        if (kind == ExprKind.RAW_ARRAY_ALLOCATE || kind == ExprKind.TRY_RAW_ARRAY_ALLOCATE) {
            return rawOrAlias
        }
        if (kind == ExprKind.FIELD && body.Payload(def).len == 1 && body.WordAt(body.Payload(def), 0) == 0u64) {
            let arrVal = body.Operand(def, 0)
            if (ArenaValueTag(arrVal) != ARENA_LOCAL) { return ARENA_INVALID_ID }
            let loadExpr = body.ReadValue(arrVal).defExpr
            if (loadExpr == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(loadExpr).kind) != ExprKind.LOAD) {
                return ARENA_INVALID_ID
            }
            return UniqueField0Store(body.Operand(loadExpr, 0), fuel - 1)
        }
        if (kind == ExprKind.LOAD) {
            let ptr = body.Operand(def, 0)
            if (ArenaValueTag(ptr) != ARENA_LOCAL) { return ARENA_INVALID_ID }
            let ptrDef = body.ReadValue(ptr).defExpr
            if (ptrDef == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
            let ptrKind = ArenaExprKind(body.ReadExpr(ptrDef).kind)
            if (ptrKind == ExprKind.GET_ELEMENT_REF && body.Payload(ptrDef).len == 1 &&
                body.WordAt(body.Payload(ptrDef), 0) == 0u64) {
                return UniqueField0Store(body.Operand(ptrDef, 0), fuel - 1)
            }
            if (ptrKind == ExprKind.ALLOCATE) {
                let row = body.ReadValue(ptr)
                var stored = ARENA_INVALID_ID
                for (i in 0..row.userLen) {
                    let u = body.User(ptr, i)
                    if (ArenaExprKind(body.ReadExpr(u).kind) == ExprKind.STORE && body.Operand(u, 1) == ptr) {
                        if (stored != ARENA_INVALID_ID) { return ARENA_INVALID_ID }
                        stored = body.Operand(u, 0)
                    }
                }
                if (stored != ARENA_INVALID_ID) { return OriginRawArray(stored, fuel - 1) }
            }
        }
        return ARENA_INVALID_ID
    }

    private func UniqueField0Store(arraySlot: ValId, fuel: Int64): ValId {
        if (fuel <= 0 || ArenaValueTag(arraySlot) != ARENA_LOCAL) { return ARENA_INVALID_ID }
        let row = body.ReadValue(arraySlot)
        if (row.defExpr == ARENA_INVALID_ID ||
            ArenaExprKind(body.ReadExpr(row.defExpr).kind) != ExprKind.ALLOCATE) {
            return ARENA_INVALID_ID
        }
        var found = ARENA_INVALID_ID
        for (i in 0..row.userLen) {
            let u = body.User(arraySlot, i)
            let k = ArenaExprKind(body.ReadExpr(u).kind)
            if (k == ExprKind.STORE_ELEMENT_REF && body.Operand(u, 1) == arraySlot &&
                body.Payload(u).len == 1 && body.WordAt(body.Payload(u), 0) == 0u64) {
                if (found != ARENA_INVALID_ID) { return ARENA_INVALID_ID }
                found = body.Operand(u, 0)
            } else if (k == ExprKind.GET_ELEMENT_REF && body.Operand(u, 0) == arraySlot &&
                body.Payload(u).len == 1 && body.WordAt(body.Payload(u), 0) == 0u64) {
                let gep = body.ReadExpr(u).result
                if (gep == ARENA_INVALID_ID) { continue }
                let gepRow = body.ReadValue(gep)
                for (j in 0..gepRow.userLen) {
                    let gu = body.User(gep, j)
                    if (ArenaExprKind(body.ReadExpr(gu).kind) == ExprKind.STORE && body.Operand(gu, 1) == gep) {
                        if (found != ARENA_INVALID_ID) { return ARENA_INVALID_ID }
                        found = body.Operand(gu, 0)
                    }
                }
            }
        }
        return if (found == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { OriginRawArray(found, fuel - 1) }
    }

    private func IsStdCoreArrayAlloc(slot: ValId, group: GroupId): Bool {
        if (ArenaValueTag(slot) != ARENA_LOCAL) { return false }
        let row = body.ReadValue(slot)
        if (row.defExpr == ARENA_INVALID_ID ||
            ArenaExprKind(body.ReadExpr(row.defExpr).kind) != ExprKind.ALLOCATE ||
            body.ReadBlock(body.ReadLink(row.defExpr).parent).group != group) {
            return false
        }
        if (!ArenaOptKind(types, row.typeId, TypeKind.TYPE_REFTYPE)) { return false }
        let inner = types.TypeArgument(row.typeId, 0)
        if (!ArenaOptKind(types, inner, TypeKind.TYPE_STRUCT)) { return false }
        let defId = types.ReadType(inner).defId
        if (defId == ARENA_INVALID_ID) { return false }
        let def = types.ReadDefinition(defId)
        return def.packageName != ARENA_INVALID_ID && def.sourceName != ARENA_INVALID_ID &&
            types.ReadString(def.packageName) == "std.core" && types.ReadString(def.sourceName) == "Array"
    }

    private func AnalyzeRawArray(raw: ValId, fuel: Int64): Array<ChirTypeId> {
        let rawRow = body.ReadValue(raw)
        if (rawRow.defExpr == ARENA_INVALID_ID) { return [] }
        let allocExpr = rawRow.defExpr
        let allocBlock = body.ReadLink(allocExpr).parent
        let allocGroup = body.ReadBlock(allocBlock).group
        if (!ArenaOptKind(types, rawRow.typeId, TypeKind.TYPE_REFTYPE)) { return [] }
        let rawTy = types.TypeArgument(rawRow.typeId, 0)
        if (!ArenaOptKind(types, rawTy, TypeKind.TYPE_RAWARRAY)) { return [] }
        let elemTy = types.TypeArgument(rawTy, 0)
        let elemClass = ArenaOptValueType(types, elemTy)
        if (elemClass == ARENA_INVALID_ID || !ArenaOptKind(types, elemClass, TypeKind.TYPE_CLASS)) { return [] }

        let rawAliases = ArrayList<ValId>([raw])
        let seenAliases = HashSet<ValId>([raw])
        let arraySlots = ArrayList<ValId>()
        let seenArraySlots = HashSet<ValId>()
        let rawPtrSlots = ArrayList<ValId>()
        let seenRawPtrSlots = HashSet<ValId>()
        let readExprs = ArrayList<ExprId>()
        let writeExprs = ArrayList<ExprId>()
        let storedValues = ArrayList<ValId>()
        var initLiteralExpr = ARENA_INVALID_ID
        var initByValueExpr = ARENA_INVALID_ID

        var aliasIdx = 0i64
        var arraySlotIdx = 0i64
        var ptrSlotIdx = 0i64
        while (aliasIdx < rawAliases.size || arraySlotIdx < arraySlots.size || ptrSlotIdx < rawPtrSlots.size) {
            while (aliasIdx < rawAliases.size) {
                let alias = rawAliases[aliasIdx]
                aliasIdx++
                let row = body.ReadValue(alias)
                for (i in 0..row.userLen) {
                    let u = body.User(alias, i)
                    if (body.ReadBlock(body.ReadLink(u).parent).group != allocGroup) { return [] }
                    let uKind = ArenaExprKind(body.ReadExpr(u).kind)
                    match (uKind) {
                        case ExprKind.DEBUGEXPR => ()
                        case ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC =>
                            let intr = ArenaPayloadIntrinsic(body, u)
                            match (intr) {
                                case IntrinsicKind.ARRAY_SIZE =>
                                    if (body.FirstSuccessor(u) != 1 || body.Operand(u, 0) != alias) { return [] }
                                case IntrinsicKind.ARRAY_GET | IntrinsicKind.ARRAY_GET_UNCHECKED =>
                                    if (body.FirstSuccessor(u) != 2 || body.Operand(u, 0) != alias) { return [] }
                                    readExprs.add(u)
                                case IntrinsicKind.ARRAY_SET | IntrinsicKind.ARRAY_SET_UNCHECKED =>
                                    if (body.FirstSuccessor(u) != 3 || body.Operand(u, 0) != alias ||
                                        body.Operand(u, 2) == alias) { return [] }
                                    writeExprs.add(u)
                                    storedValues.add(body.Operand(u, 2))
                                case _ => return []
                            }
                        case ExprKind.RAW_ARRAY_INIT_BY_VALUE =>
                            if (alias != raw || initByValueExpr != ARENA_INVALID_ID ||
                                initLiteralExpr != ARENA_INVALID_ID || body.FirstSuccessor(u) != 3 ||
                                body.Operand(u, 0) != raw || body.Operand(u, 2) == raw) { return [] }
                            let res = body.ReadExpr(u).result
                            if (res != ARENA_INVALID_ID && body.ReadValue(res).userLen != 0) { return [] }
                            initByValueExpr = u
                            storedValues.add(body.Operand(u, 2))
                        case ExprKind.RAW_ARRAY_LITERAL_INIT =>
                            if (alias != raw || initLiteralExpr != ARENA_INVALID_ID ||
                                initByValueExpr != ARENA_INVALID_ID || body.FirstSuccessor(u) < 2 ||
                                body.Operand(u, 0) != raw) { return [] }
                            let res = body.ReadExpr(u).result
                            if (res != ARENA_INVALID_ID && body.ReadValue(res).userLen != 0) { return [] }
                            for (k in 1u32..body.FirstSuccessor(u)) {
                                let v = body.Operand(u, k)
                                if (v == raw) { return [] }
                                storedValues.add(v)
                            }
                            initLiteralExpr = u
                        case ExprKind.STORE_ELEMENT_REF =>
                            if (body.FirstSuccessor(u) != 2 || body.Operand(u, 0) != alias ||
                                body.Payload(u).len != 1 || body.WordAt(body.Payload(u), 0) != 0u64) { return [] }
                            let arrSlot = body.Operand(u, 1)
                            if (!IsStdCoreArrayAlloc(arrSlot, allocGroup)) { return [] }
                            if (seenArraySlots.add(arrSlot)) { arraySlots.add(arrSlot) }
                        case ExprKind.STORE =>
                            if (body.FirstSuccessor(u) != 2 || body.Operand(u, 0) != alias ||
                                body.Operand(u, 1) == alias) { return [] }
                            let dst = body.Operand(u, 1)
                            if (ArenaValueTag(dst) != ARENA_LOCAL) { return [] }
                            let dstDef = body.ReadValue(dst).defExpr
                            if (dstDef == ARENA_INVALID_ID ||
                                body.ReadBlock(body.ReadLink(dstDef).parent).group != allocGroup) { return [] }
                            let dstKind = ArenaExprKind(body.ReadExpr(dstDef).kind)
                            if (dstKind == ExprKind.ALLOCATE && body.ReadValue(dst).typeId ==
                                ArenaOptRef(types, rawRow.typeId)) {
                                if (seenRawPtrSlots.add(dst)) { rawPtrSlots.add(dst) }
                            } else if (dstKind == ExprKind.GET_ELEMENT_REF && body.Payload(dstDef).len == 1 &&
                                body.WordAt(body.Payload(dstDef), 0) == 0u64) {
                                let arrSlot = body.Operand(dstDef, 0)
                                if (!IsStdCoreArrayAlloc(arrSlot, allocGroup)) { return [] }
                                if (seenArraySlots.add(arrSlot)) { arraySlots.add(arrSlot) }
                            } else {
                                return []
                            }
                        case _ => return []
                    }
                }
            }
            while (ptrSlotIdx < rawPtrSlots.size) {
                let slot = rawPtrSlots[ptrSlotIdx]
                ptrSlotIdx++
                let row = body.ReadValue(slot)
                for (i in 0..row.userLen) {
                    let u = body.User(slot, i)
                    if (body.ReadBlock(body.ReadLink(u).parent).group != allocGroup) { return [] }
                    match (ArenaExprKind(body.ReadExpr(u).kind)) {
                        case ExprKind.DEBUGEXPR => ()
                        case ExprKind.STORE =>
                            if (body.Operand(u, 1) != slot || !seenAliases.contains(body.Operand(u, 0))) { return [] }
                        case ExprKind.LOAD =>
                            if (body.Operand(u, 0) != slot) { return [] }
                            let res = body.ReadExpr(u).result
                            if (res != ARENA_INVALID_ID && seenAliases.add(res)) { rawAliases.add(res) }
                        case _ => return []
                    }
                }
            }
            while (arraySlotIdx < arraySlots.size) {
                let arrSlot = arraySlots[arraySlotIdx]
                arraySlotIdx++
                let row = body.ReadValue(arrSlot)
                for (i in 0..row.userLen) {
                    let u = body.User(arrSlot, i)
                    if (body.ReadBlock(body.ReadLink(u).parent).group != allocGroup) { return [] }
                    match (ArenaExprKind(body.ReadExpr(u).kind)) {
                        case ExprKind.DEBUGEXPR => ()
                        case ExprKind.STORE_ELEMENT_REF =>
                            if (body.FirstSuccessor(u) != 2 || body.Operand(u, 1) != arrSlot ||
                                body.Payload(u).len != 1) { return [] }
                            let fieldIdx = body.WordAt(body.Payload(u), 0)
                            if (fieldIdx == 0u64) {
                                if (!seenAliases.contains(body.Operand(u, 0))) { return [] }
                            } else if (fieldIdx != 1u64 && fieldIdx != 2u64) {
                                return []
                            }
                        case ExprKind.GET_ELEMENT_REF =>
                            if (body.Operand(u, 0) != arrSlot || body.Payload(u).len != 1) { return [] }
                            let fieldIdx = body.WordAt(body.Payload(u), 0)
                            let gep = body.ReadExpr(u).result
                            if (gep == ARENA_INVALID_ID) { continue }
                            let gepRow = body.ReadValue(gep)
                            for (j in 0..gepRow.userLen) {
                                let gu = body.User(gep, j)
                                if (body.ReadBlock(body.ReadLink(gu).parent).group != allocGroup) { return [] }
                                let gk = ArenaExprKind(body.ReadExpr(gu).kind)
                                if (fieldIdx == 0u64) {
                                    match (gk) {
                                        case ExprKind.DEBUGEXPR => ()
                                        case ExprKind.STORE =>
                                            if (body.Operand(gu, 1) != gep ||
                                                !seenAliases.contains(body.Operand(gu, 0))) { return [] }
                                        case ExprKind.LOAD =>
                                            if (body.Operand(gu, 0) != gep) { return [] }
                                            let res = body.ReadExpr(gu).result
                                            if (res != ARENA_INVALID_ID && seenAliases.add(res)) {
                                                rawAliases.add(res)
                                            }
                                        case _ => return []
                                    }
                                } else if (fieldIdx == 1u64 || fieldIdx == 2u64) {
                                    if (gk != ExprKind.DEBUGEXPR && gk != ExprKind.LOAD &&
                                        !(gk == ExprKind.STORE && body.Operand(gu, 1) == gep &&
                                            body.Operand(gu, 0) != gep)) {
                                        return []
                                    }
                                } else {
                                    return []
                                }
                            }
                        case ExprKind.LOAD =>
                            if (body.Operand(u, 0) != arrSlot) { return [] }
                            let arrVal = body.ReadExpr(u).result
                            if (arrVal == ARENA_INVALID_ID) { continue }
                            let valRow = body.ReadValue(arrVal)
                            for (j in 0..valRow.userLen) {
                                let vu = body.User(arrVal, j)
                                if (body.ReadBlock(body.ReadLink(vu).parent).group != allocGroup) { return [] }
                                let vk = ArenaExprKind(body.ReadExpr(vu).kind)
                                if (vk == ExprKind.DEBUGEXPR) { continue }
                                if (vk != ExprKind.FIELD || body.Payload(vu).len != 1) { return [] }
                                let fieldIdx = body.WordAt(body.Payload(vu), 0)
                                if (fieldIdx == 0u64) {
                                    let res = body.ReadExpr(vu).result
                                    if (res != ARENA_INVALID_ID && seenAliases.add(res)) { rawAliases.add(res) }
                                } else if (fieldIdx != 1u64 && fieldIdx != 2u64) {
                                    return []
                                }
                            }
                        case _ => return []
                    }
                }
            }
        }

        if (storedValues.isEmpty() || readExprs.isEmpty()) { return [] }
        if (!IsFullyInitializedBeforeReads(allocExpr, allocBlock, seenAliases, arraySlots,
                readExprs, writeExprs, initLiteralExpr, initByValueExpr)) {
            return []
        }

        let result = ArrayList<ChirTypeId>()
        for (v in storedValues) {
            if (!CollectExactTypes(v, result, elemClass, fuel)) { return [] }
        }
        return result.toArray()
    }

    private func ConstantIntValue(val: ValId): Option<Int64> {
        if (val == ARENA_INVALID_ID) { return None }
        if (ArenaValueTag(val) == ARENA_LITERAL) {
            let c = types.ReadConstant(body.ReadValue(val).meta)
            if (c.kind == UInt8(LiteralKindIndex(LiteralKind.INT))) { return Some(BCHIRCellFromUInt64(c.bits)) }
            return None
        }
        if (ArenaValueTag(val) != ARENA_LOCAL) { return None }
        let def = body.ReadValue(val).defExpr
        if (def == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(def).kind) != ExprKind.CONSTANT) { return None }
        let lit = body.Operand(def, 0)
        if (ArenaValueTag(lit) != ARENA_LITERAL) { return None }
        let c = types.ReadConstant(body.ReadValue(lit).meta)
        if (c.kind == UInt8(LiteralKindIndex(LiteralKind.INT))) { return Some(BCHIRCellFromUInt64(c.bits)) }
        return None
    }

    private func SameIntValue(a: ValId, b: ValId): Bool {
        if (a == b) { return true }
        if (let Some(ca) <- ConstantIntValue(a)) {
            if (let Some(cb) <- ConstantIntValue(b)) { return ca == cb }
        }
        return false
    }

    private func IsFullyInitializedBeforeReads(allocExpr: ExprId, allocBlock: BlockId,
        seenAliases: HashSet<ValId>, arraySlots: ArrayList<ValId>, readExprs: ArrayList<ExprId>,
        writeExprs: ArrayList<ExprId>, initLiteralExpr: ExprId, initByValueExpr: ExprId): Bool {
        let lenVal = body.Operand(allocExpr, 0)
        let readSet = HashSet<ExprId>(readExprs)
        let arraySlotSet = HashSet<ValId>(arraySlots)
        let isBlockedRead = { e: ExprId =>
            readSet.contains(e) || (ArenaExprKind(body.ReadExpr(e).kind) == ExprKind.LOAD &&
                arraySlotSet.contains(body.Operand(e, 0)))
        }

        // Form A: RAW_ARRAY_LITERAL_INIT covering exact constant length in allocBlock before any read.
        if (initLiteralExpr != ARENA_INVALID_ID && body.ReadLink(initLiteralExpr).parent == allocBlock) {
            if (let Some(n) <- ConstantIntValue(lenVal)) {
                if (n > 0 && n == Int64(body.FirstSuccessor(initLiteralExpr) - 1)) {
                    var cur = body.ReadLink(allocExpr).next
                    while (cur != ARENA_INVALID_ID) {
                        if (cur == initLiteralExpr) { return true }
                        if (isBlockedRead(cur)) { return false }
                        cur = body.ReadLink(cur).next
                    }
                }
            }
        }

        // Form B: RAW_ARRAY_INIT_BY_VALUE covering full length in allocBlock before any read.
        if (initByValueExpr != ARENA_INVALID_ID && body.ReadLink(initByValueExpr).parent == allocBlock &&
            SameIntValue(lenVal, body.Operand(initByValueExpr, 1))) {
            var cur = body.ReadLink(allocExpr).next
            while (cur != ARENA_INVALID_ID) {
                if (cur == initByValueExpr) { return true }
                if (isBlockedRead(cur)) { return false }
                cur = body.ReadLink(cur).next
            }
        }

        // Form C: Small constant length with every index 0..n-1 written in allocBlock before any read.
        if (let Some(n) <- ConstantIntValue(lenVal)) {
            if (n >= 1 && n <= 64) {
                let covered = Array<Bool>(n, repeat: false)
                var remaining = n
                let writeSet = HashSet<ExprId>(writeExprs)
                var cur = body.ReadLink(allocExpr).next
                while (cur != ARENA_INVALID_ID) {
                    if (isBlockedRead(cur)) { break }
                    if (writeSet.contains(cur)) {
                        if (let Some(idx) <- ConstantIntValue(body.Operand(cur, 1))) {
                            if (idx >= 0 && idx < n && !covered[idx]) {
                                covered[idx] = true
                                remaining--
                                if (remaining == 0) { return true }
                            }
                        }
                    }
                    cur = body.ReadLink(cur).next
                }
            }
        }

        // Form D: Full 0..len / 0..ARRAY_SIZE(raw) counting fill loop (arrayInitByFunction shape).
        // Verify no read in allocBlock after allocExpr, allocBlock jumps to headerBlock,
        // counterSlot steps 0 -> +1 -> < limit with ARRAY_SET(raw, idx, _) in latchBlock
        // before increment, and no read occurs inside the loop region.
        var cur = body.ReadLink(allocExpr).next
        while (cur != ARENA_INVALID_ID) {
            if (isBlockedRead(cur)) { return false }
            cur = body.ReadLink(cur).next
        }
        let allocTerm = body.ReadBlock(allocBlock).lastExpr
        if (allocTerm == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(allocTerm).kind) != ExprKind.GOTO) {
            return false
        }
        let headerBlock = ArenaTarget(body, allocTerm, 0)
        if (headerBlock == allocBlock) { return false }
        let headerTerm = body.ReadBlock(headerBlock).lastExpr
        if (headerTerm == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(headerTerm).kind) != ExprKind.BRANCH) {
            return false
        }
        let condVal = body.Operand(headerTerm, 0)
        if (ArenaValueTag(condVal) != ARENA_LOCAL) { return false }
        let condExpr = body.ReadValue(condVal).defExpr
        if (condExpr == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(condExpr).kind) != ExprKind.LT ||
            body.ReadLink(condExpr).parent != headerBlock) {
            return false
        }
        let idxVal = body.Operand(condExpr, 0)
        let limitVal = body.Operand(condExpr, 1)
        let validLimit = if (SameIntValue(lenVal, limitVal)) {
            true
        } else if (ArenaValueTag(limitVal) == ARENA_LOCAL) {
            let limDef = body.ReadValue(limitVal).defExpr
            limDef != ARENA_INVALID_ID &&
                ArenaExprKind(body.ReadExpr(limDef).kind) == ExprKind.INTRINSIC &&
                ArenaPayloadIntrinsic(body, limDef) == IntrinsicKind.ARRAY_SIZE &&
                body.FirstSuccessor(limDef) == 1 && seenAliases.contains(body.Operand(limDef, 0))
        } else {
            false
        }
        if (!validLimit || ArenaValueTag(idxVal) != ARENA_LOCAL) { return false }
        let idxDef = body.ReadValue(idxVal).defExpr
        if (idxDef == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(idxDef).kind) != ExprKind.LOAD ||
            body.ReadLink(idxDef).parent != headerBlock) {
            return false
        }
        let counterSlot = body.Operand(idxDef, 0)
        if (ArenaValueTag(counterSlot) != ARENA_LOCAL) { return false }
        let counterRow = body.ReadValue(counterSlot)
        if (counterRow.defExpr == ARENA_INVALID_ID ||
            ArenaExprKind(body.ReadExpr(counterRow.defExpr).kind) != ExprKind.ALLOCATE ||
            body.ReadLink(counterRow.defExpr).parent != allocBlock) {
            return false
        }
        var initStore = ARENA_INVALID_ID
        var incStore = ARENA_INVALID_ID
        for (i in 0..counterRow.userLen) {
            let u = body.User(counterSlot, i)
            match (ArenaExprKind(body.ReadExpr(u).kind)) {
                case ExprKind.DEBUGEXPR => ()
                case ExprKind.LOAD => if (body.Operand(u, 0) != counterSlot) { return false }
                case ExprKind.STORE =>
                    if (body.Operand(u, 1) != counterSlot) { return false }
                    let uBlock = body.ReadLink(u).parent
                    if (uBlock == allocBlock) {
                        if (initStore != ARENA_INVALID_ID) { return false }
                        if ((ConstantIntValue(body.Operand(u, 0)) ?? -1) != 0) { return false }
                        initStore = u
                    } else {
                        if (incStore != ARENA_INVALID_ID) { return false }
                        incStore = u
                    }
                case _ => return false
            }
        }
        if (initStore == ARENA_INVALID_ID || incStore == ARENA_INVALID_ID) { return false }
        let bodyEntry = ArenaTarget(body, headerTerm, 1)
        let exitBlock = ArenaTarget(body, headerTerm, 2)
        let latchBlock = body.ReadLink(incStore).parent
        if (latchBlock == allocBlock || latchBlock == headerBlock || latchBlock == exitBlock) { return false }
        let incVal = body.Operand(incStore, 0)
        if (ArenaValueTag(incVal) != ARENA_LOCAL) { return false }
        let incDef = body.ReadValue(incVal).defExpr
        if (incDef == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(incDef).kind) != ExprKind.ADD) { return false }
        let a0 = body.Operand(incDef, 0)
        let a1 = body.Operand(incDef, 1)
        let isIdxPlusOne = (a0 == idxVal && (ConstantIntValue(a1) ?? 0) == 1) ||
            (a1 == idxVal && (ConstantIntValue(a0) ?? 0) == 1)
        if (!isIdxPlusOne) { return false }
        let latchTerm = body.ReadBlock(latchBlock).lastExpr
        if (latchTerm == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(latchTerm).kind) != ExprKind.GOTO ||
            ArenaTarget(body, latchTerm, 0) != headerBlock) {
            return false
        }
        // Require an ARRAY_SET(alias, idxVal, _) in latchBlock before incStore.
        let writeSet = HashSet<ExprId>(writeExprs)
        var sawLatchWrite = false
        var le = body.ReadBlock(latchBlock).firstExpr
        while (le != ARENA_INVALID_ID && le != incStore) {
            if (writeSet.contains(le) && body.Operand(le, 1) == idxVal) { sawLatchWrite = true }
            le = body.ReadLink(le).next
        }
        if (!sawLatchWrite) { return false }

        // Every predecessor of headerBlock must be allocBlock or latchBlock, so no
        // external entry or non-latch backedge (e.g. continue skipping ARRAY_SET)
        // can reach headerBlock.
        let headerRow = body.ReadBlock(headerBlock)
        for (pi in 0u32..headerRow.predLen) {
            let pred = body.Predecessor(headerBlock, pi)
            if (pred != allocBlock && pred != latchBlock) { return false }
        }

        // Verify no read of raw or arraySlots occurs in headerBlock or any block
        // reachable from bodyEntry without passing through exitBlock, and no loop-body
        // block (other than headerBlock) exits early to exitBlock or jumps back to
        // headerBlock without going through latchBlock.
        let visited = HashSet<BlockId>([exitBlock])
        let queue = ArrayList<BlockId>([headerBlock, bodyEntry])
        visited.add(headerBlock)
        visited.add(bodyEntry)
        var qi = 0i64
        while (qi < queue.size) {
            let b = queue[qi]
            qi++
            if (b == allocBlock) { return false }
            var e = body.ReadBlock(b).firstExpr
            while (e != ARENA_INVALID_ID) {
                if (isBlockedRead(e)) { return false }
                e = body.ReadLink(e).next
            }
            if (b == headerBlock) { continue }
            let term = body.ReadBlock(b).lastExpr
            if (term != ARENA_INVALID_ID) {
                for (s in body.FirstSuccessor(term)..body.OperandCount(term)) {
                    let succ = ArenaTarget(body, term, s)
                    if (succ == exitBlock) { return false }
                    if (succ == headerBlock && b != latchBlock) { return false }
                    if (visited.add(succ)) { queue.add(succ) }
                }
            }
        }
        return visited.contains(latchBlock)
    }

    // Prove that every execution path from slot's ALLOCATE to any LOAD(slot)
    // executes a STORE(_, slot) first.
    private func SlotDefinitelyInitialized(slot: ValId): Bool {
        let row = body.ReadValue(slot)
        let allocExpr = row.defExpr
        if (allocExpr == ARENA_INVALID_ID) { return false }
        let allocBlock = body.ReadLink(allocExpr).parent
        let touchedBlocks = HashSet<BlockId>([allocBlock])
        for (i in 0..row.userLen) {
            touchedBlocks.add(body.ReadLink(body.User(slot, i)).parent)
        }
        let writesBeforeLoad = HashSet<BlockId>()
        let hasUninitLoad = HashSet<BlockId>()
        for (b in touchedBlocks) {
            var seenStore = false
            var e = if (b == allocBlock) { body.ReadLink(allocExpr).next } else { body.ReadBlock(b).firstExpr }
            while (e != ARENA_INVALID_ID) {
                let k = ArenaExprKind(body.ReadExpr(e).kind)
                if (k == ExprKind.STORE && body.Operand(e, 1) == slot) {
                    seenStore = true
                } else if (k == ExprKind.LOAD && body.Operand(e, 0) == slot) {
                    if (!seenStore) {
                        hasUninitLoad.add(b)
                        break
                    }
                }
                e = body.ReadLink(e).next
            }
            if (seenStore && !hasUninitLoad.contains(b)) { writesBeforeLoad.add(b) }
        }
        if (hasUninitLoad.contains(allocBlock)) { return false }
        if (writesBeforeLoad.contains(allocBlock)) { return true }
        let visited = HashSet<BlockId>([allocBlock])
        let queue = ArrayList<BlockId>()
        let startTerm = body.ReadBlock(allocBlock).lastExpr
        if (startTerm != ARENA_INVALID_ID) {
            for (s in body.FirstSuccessor(startTerm)..body.OperandCount(startTerm)) {
                let succ = ArenaTarget(body, startTerm, s)
                if (visited.add(succ)) { queue.add(succ) }
            }
        }
        var qi = 0i64
        while (qi < queue.size) {
            let b = queue[qi]
            qi++
            if (hasUninitLoad.contains(b)) { return false }
            if (writesBeforeLoad.contains(b)) { continue }
            let term = body.ReadBlock(b).lastExpr
            if (term != ARENA_INVALID_ID) {
                for (s in body.FirstSuccessor(term)..body.OperandCount(term)) {
                    let succ = ArenaTarget(body, term, s)
                    if (visited.add(succ)) { queue.add(succ) }
                }
            }
        }
        return true
    }

    private func CollectExactTypes(v: ValId, out: ArrayList<ChirTypeId>, elemClass: ChirTypeId,
        fuel: Int64): Bool {
        if (fuel <= 0 || v == ARENA_INVALID_ID) { return false }
        let exact = facts.ConcreteType(v)
        if (exact != ARENA_INVALID_ID) {
            if (!ArenaOptKind(types, exact, TypeKind.TYPE_CLASS) || ArenaIsGenericOrThisType(types, exact)) {
                return false
            }
            let defId = types.ReadType(exact).defId
            if (defId == ARENA_INVALID_ID) { return false }
            let def = types.ReadDefinition(defId)
            if (def.isInterface || ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.ABSTRACT) ||
                !ArenaCachedSubtype(types, exact, elemClass, subtypes)) {
                return false
            }
            if (!out.contains(exact)) {
                if (out.size >= 4) { return false }
                out.add(exact)
            }
            return true
        }
        if (ArenaValueTag(v) != ARENA_LOCAL) { return false }
        let def = body.ReadValue(v).defExpr
        if (def == ARENA_INVALID_ID) { return false }
        match (ArenaExprKind(body.ReadExpr(def).kind)) {
            case ExprKind.CLASS_STATIC_CAST =>
                let src = body.Operand(def, 0)
                let srcClass = ArenaOptValueType(types, body.ReadValue(src).typeId)
                let dstClass = ArenaOptValueType(types, body.ReadValue(v).typeId)
                if (srcClass == ARENA_INVALID_ID || dstClass == ARENA_INVALID_ID ||
                    !ArenaCachedSubtype(types, srcClass, dstClass, subtypes)) {
                    return false
                }
                return CollectExactTypes(src, out, elemClass, fuel - 1)
            case ExprKind.LOAD =>
                let slot = body.Operand(def, 0)
                if (ArenaValueTag(slot) != ARENA_LOCAL) { return false }
                let slotRow = body.ReadValue(slot)
                if (slotRow.defExpr == ARENA_INVALID_ID || slotRow.userLen > 16 ||
                    ArenaExprKind(body.ReadExpr(slotRow.defExpr).kind) != ExprKind.ALLOCATE) {
                    return false
                }
                let slotGroup = body.ReadBlock(body.ReadLink(slotRow.defExpr).parent).group
                var hasStore = false
                for (i in 0..slotRow.userLen) {
                    let u = body.User(slot, i)
                    if (body.ReadBlock(body.ReadLink(u).parent).group != slotGroup) { return false }
                    match (ArenaExprKind(body.ReadExpr(u).kind)) {
                        case ExprKind.LOAD => if (body.Operand(u, 0) != slot) { return false }
                        case ExprKind.DEBUGEXPR => ()
                        case ExprKind.STORE =>
                            if (body.Operand(u, 1) != slot || body.Operand(u, 0) == slot) { return false }
                            hasStore = true
                            if (!CollectExactTypes(body.Operand(u, 0), out, elemClass, fuel - 1)) { return false }
                        case _ => return false
                    }
                }
                return hasStore && SlotDefinitelyInitialized(slot)
            case ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC =>
                let intr = ArenaPayloadIntrinsic(body, def)
                if ((intr == IntrinsicKind.ARRAY_GET || intr == IntrinsicKind.ARRAY_GET_UNCHECKED) &&
                    body.FirstSuccessor(def) == 2 && fuel > 2) {
                    let innerTypes = ElementTypesOfLoadExpr(def, fuel - 2)
                    if (innerTypes.isEmpty()) { return false }
                    for (t in innerTypes) {
                        if (!ArenaCachedSubtype(types, t, elemClass, subtypes)) { return false }
                        if (!out.contains(t)) {
                            if (out.size >= 4) { return false }
                            out.add(t)
                        }
                    }
                    return true
                }
                return false
            case _ => return false
        }
    }
}
