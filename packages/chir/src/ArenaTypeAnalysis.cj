package cjcj::chir

import std.collection.*

private let ARENA_TYPE_UNSEEN = ARENA_INVALID_ID - 1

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
    private let types: ChirTypeArena
    private let summaries: Option<ArenaTypeSummaries>
    private let subtypes: HashMap<UInt64, Bool>
    private let concrete: Array<ChirTypeId>
    private let reachable: Array<Bool>
    private let slots: Array<UInt32>
    private let work: ArenaRpoWorklist
    private let incoming: Array<Array<ChirTypeId>>
    private let scratch: Array<Array<ChirTypeId>>

    public init(body: ChirBodyReader) { this(body, None) }

    init(body: ChirBodyReader, summaries: Option<ArenaTypeSummaries>,
        subtypes!: HashMap<UInt64, Bool> = HashMap<UInt64, Bool>()) {
        this.body = body
        this.summaries = summaries
        this.subtypes = subtypes
        types = (body.Types() as ChirTypeArena).getOrThrow()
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
        let base = ArenaOptValueType(types, id)
        if (ArenaOptFinal(types, base)) { return base }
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
                if (slot != ARENA_INVALID_ID) { state[Int64(slot)] = ARENA_INVALID_ID }
                let source = if (kind == ExprKind.LOAD) { slots[ArenaIndexOfValue(instruction.op0)] } else { ARENA_INVALID_ID }
                let fact = if (source == ARENA_INVALID_ID) { Transfer(expr, result) } else {
                    let known = StaticType(body.ReadValue(result).typeId)
                    if (known == ARENA_INVALID_ID) { state[Int64(source)] } else { known }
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
                let source = ArenaOptValueType(types, body.ReadValue(operand).typeId)
                let dest = ArenaOptValueType(types, resultType)
                let fact = Fact(operand)
                if (source == ARENA_INVALID_ID || dest == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
                if (fact == ARENA_TYPE_UNSEEN) { return fact }
                if (ArenaCachedSubtype(types, fact, dest, subtypes) &&
                    (ArenaCachedSubtype(types, fact, source, subtypes) || ArenaOptKind(types, source, TypeKind.TYPE_GENERIC))) {
                    return fact
                }
                if (ArenaOptKind(types, dest, TypeKind.TYPE_GENERIC) && ArenaCachedSubtype(types, fact, source, subtypes)) {
                    // Generic casts carry the object unchanged. Its next nominal use
                    // still has to prove the instantiated subtype relationship.
                    return fact
                }
            case ExprKind.ALLOCATE | ExprKind.TRY_ALLOCATE =>
                let allocated = UInt32(body.WordAt(body.Payload(expr), 0))
                if (ArenaOptKind(types, resultType, TypeKind.TYPE_REFTYPE) &&
                    types.TypeArgument(resultType, 0) == allocated &&
                    ArenaOptKind(types, allocated, TypeKind.TYPE_CLASS)) { return allocated }
            case ExprKind.APPLY | ExprKind.TRY_APPLY =>
                let callee = body.Operand(expr, 0)
                if (ArenaValueTag(callee) != ARENA_FUNCTION) { return ARENA_INVALID_ID }
                let id = body.ReadValue(callee).meta
                if (body.FirstSuccessor(expr) >= 2 && ArenaOptConstructorReturnsReceiver(types.ReadFunction(id))) {
                    return Fact(body.Operand(expr, 1))
                }
                if (let Some(info) <- summaries) {
                    return info.CallResult(body, expr, id, resultType, { value => Fact(value) })
                }
            case ExprKind.LOAD =>
                if (let Some(info) <- summaries) { return info.Load(body, body.Operand(expr, 0), resultType) }
            case ExprKind.FIELD =>
                if (let Some(info) <- summaries) { return info.Field(body, expr, resultType) }
            case _ => ()
        }
        return ARENA_INVALID_ID
    }
}

private class ArenaLocalTypeSummary {
    var returned = ARENA_INVALID_ID
    var returnedParam = ARENA_INVALID_ID
    let members = HashMap<UInt32, ChirTypeId>()
    let globals = HashMap<GlobalId, ChirTypeId>()
}

// Read-only package facts are built before the parallel rewrite. An unknown or
// conflicting write poisons its storage summary for the whole package.
class ArenaTypeSummaries {
    private let types: ChirTypeArena
    private let returns = HashMap<FuncId, ChirTypeId>()
    private let returnedParams = HashMap<FuncId, UInt32>()
    private let members = HashMap<UInt32, ChirTypeId>()
    private let globals = HashMap<GlobalId, ChirTypeId>()

    init(pkg: ChirArenaPackage, jobs!: Int64 = 1) {
        types = pkg.typeArena
        let packageName = types.strings.Intern(pkg.name)
        for (id in pkg.globals) {
            let row = types.ReadGlobal(id)
            if (row.initializerKind == 2 && pkg.HasBody(row.initializer) &&
                ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.READONLY) &&
                !ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.IMPORTED) &&
                ArenaOptKind(types, row.typeId, TypeKind.TYPE_REFTYPE) &&
                ArenaOptKind(types, ArenaOptValueType(types, types.TypeArgument(row.typeId, 0)), TypeKind.TYPE_CLASS)) {
                globals[id] = ARENA_TYPE_UNSEEN
            }
        }
        for (id in pkg.definitions) {
            let def = types.ReadDefinition(id)
            if (def.packageName != packageName || def.extendedType != ARENA_INVALID_ID || def.kind != 2) { continue }
            for (i in 0..def.members.len) {
                let member = types.DeclarationIdAt(def.members, i)
                let row = types.ReadMember(member)
                let ty = ArenaOptValueType(types, row.typeId)
                if ((ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.READONLY) ||
                     ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.CONST)) &&
                    ArenaOptKind(types, ty, TypeKind.TYPE_CLASS) && !ArenaOptFinal(types, ty)) {
                    members[member] = ARENA_TYPE_UNSEEN
                }
            }
        }
        let locals = Array<Option<ArenaLocalTypeSummary>>(Int64(types.FunctionCount()), repeat: None)
        let deferred = Array<Bool>(locals.size, repeat: false)
        types.WithReadOnlyTypes({ =>
            ArenaForEachFunctionWorker(pkg, jobs, { _ =>
                let subtypes = HashMap<UInt64, Bool>()
                { id: FuncId, body: ChirFuncArena =>
                    try {
                        locals[Int64(id)] = Collect(body, subtypes)
                    } catch (_: ArenaOptTypeNotPrepared) {
                        deferred[Int64(id)] = true
                    }
                }
            })
        })
        let subtypes = HashMap<UInt64, Bool>()
        for (i in 0..locals.size) {
            let id = UInt32(i)
            let local = if (deferred[i]) { Collect(pkg.GetBody(id).getOrThrow(), subtypes) } else { locals[i] }
            if (let Some(summary) <- local) {
                if (summary.returned != ARENA_INVALID_ID) { returns[id] = summary.returned }
                if (summary.returnedParam != ARENA_INVALID_ID) { returnedParams[id] = summary.returnedParam }
                for ((member, ty) in summary.members) { members[member] = MergeWrite(members[member], ty) }
                for ((global, ty) in summary.globals) { globals[global] = MergeWrite(globals[global], ty) }
            }
        }
    }

    private func Collect(body: ChirFuncArena, subtypes: HashMap<UInt64, Bool>): Option<ArenaLocalTypeSummary> {
        if (body.RootGroup() == ARENA_INVALID_ID) { return None }
        let fn = types.ReadFunction(body.FunctionId())
        if (fn.signature == ARENA_INVALID_ID) { return None }
        let sig = types.ReadType(fn.signature)
        if (sig.argLen == 0) { return None }
        let result = ArenaOptValueType(types, types.TypeArgument(fn.signature, sig.argLen - 1))
        let collectReturn = ArenaOptKind(types, result, TypeKind.TYPE_CLASS) && !ArenaOptFinal(types, result)
        let collectWrites = !globals.isEmpty() || !members.isEmpty()
        if (!collectReturn && !collectWrites) { return None }
        let summary = ArenaLocalTypeSummary()
        var analysis: Option<ArenaTypeAnalysis> = None
        if (collectReturn) {
            let root = body.RootGroup()
            let group = body.ReadGroup(root)
            let params = ArenaSpan(start: group.paramStart, len: group.paramLen)
            summary.returnedParam = ReturnFact(body, root, { value => ReturnedParameter(body, params, value) },
                allowLambda: false)
            if (summary.returnedParam == ARENA_INVALID_ID) {
                let facts = ArenaTypeAnalysis(body, None, subtypes: subtypes)
                analysis = Some(facts)
                let found = ReturnFact(body, root, { value => facts.ConcreteType(value) })
                if (found != ARENA_INVALID_ID && ArenaCachedSubtype(types, found, result, subtypes)) {
                    summary.returned = found
                }
            }
        }
        if (collectWrites) { CollectWrites(body, analysis, summary, subtypes) }
        return Some(summary)
    }

    private func ReturnedParameter(body: ChirBodyReader, params: ArenaSpan, value: ValId): UInt32 {
        var operand = value
        while (ArenaValueTag(operand) == ARENA_LOCAL) {
            let def = body.ReadValue(operand).defExpr
            if (def == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(def).kind) != ExprKind.CLASS_STATIC_CAST) {
                return ARENA_INVALID_ID
            }
            operand = body.Operand(def, 0)
        }
        if (ArenaValueTag(operand) == ARENA_PARAMETER) {
            for (i in 0..params.len) {
                if (body.IdAt(params, i) == operand) { return i }
            }
        }
        return ARENA_INVALID_ID
    }

    private func ReturnFact(body: ChirBodyReader, group: GroupId, resolve: (ValId) -> UInt32,
        allowLambda!: Bool = true): UInt32 {
        let row = body.ReadGroup(group)
        if (row.returnValue != ARENA_INVALID_ID) {
            var found = ARENA_INVALID_ID
            var storedIn = ARENA_INVALID_ID
            let slot = row.returnValue
            for (i in 0..body.ReadValue(slot).userLen) {
                let user = body.User(slot, i)
                match (ArenaExprKind(body.ReadExpr(user).kind)) {
                    case ExprKind.STORE =>
                        if (found != ARENA_INVALID_ID || body.Operand(user, 1) != slot ||
                            body.ReadBlock(body.ReadLink(user).parent).group != group) { return ARENA_INVALID_ID }
                        found = body.Operand(user, 0)
                        storedIn = body.ReadLink(user).parent
                    case ExprKind.LOAD | ExprKind.DEBUGEXPR | ExprKind.EXIT => ()
                    case _ => return ARENA_INVALID_ID
                }
            }
            if (found == ARENA_INVALID_ID || CanExitBefore(body, row.entry, storedIn)) { return ARENA_INVALID_ID }
            if (allowLambda) {
                let def = body.ReadValue(found).defExpr
                if (def != ARENA_INVALID_ID && ArenaExprKind(body.ReadExpr(def).kind) == ExprKind.APPLY) {
                    let lambda = body.ReadValue(body.Operand(def, 0)).defExpr
                    if (lambda != ARENA_INVALID_ID && ArenaExprKind(body.ReadExpr(lambda).kind) == ExprKind.LAMBDA) {
                        let groups = body.OwnedGroups(lambda)
                        if (groups.len == 1) {
                            return ReturnFact(body, body.IdAt(groups, 0), resolve, allowLambda: false)
                        }
                    }
                }
            }
            return resolve(found)
        }
        var found = ARENA_TYPE_UNSEEN
        let blocks = ArenaSpan(start: row.blockStart, len: row.blockLen)
        for (i in 0..blocks.len) {
            let block = body.IdAt(blocks, i)
            let exit = body.ReadBlock(block).lastExpr
            if (exit == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(exit).kind) != ExprKind.EXIT) { continue }
            if (body.OperandCount(exit) != 1) { return ARENA_INVALID_ID }
            let ty = resolve(body.Operand(exit, 0))
            if (found != ARENA_TYPE_UNSEEN && found != ty) { return ARENA_INVALID_ID }
            found = ty
        }
        return if (found == ARENA_TYPE_UNSEEN) { ARENA_INVALID_ID } else { found }
    }

    private func CanExitBefore(body: ChirBodyReader, entry: BlockId, store: BlockId): Bool {
        if (entry == ARENA_INVALID_ID) { return true }
        let work = ArrayList<BlockId>([entry])
        let seen = HashSet<BlockId>([entry])
        while (!work.isEmpty()) {
            let block = work.remove(at: work.size - 1)
            if (block == store) { continue }
            let term = body.ReadBlock(block).lastExpr
            if (term == ARENA_INVALID_ID) { continue }
            if (ArenaExprKind(body.ReadExpr(term).kind) == ExprKind.EXIT) { return true }
            for (i in body.FirstSuccessor(term)..body.OperandCount(term)) {
                let next = ArenaTarget(body, term, i)
                if (seen.add(next)) { work.add(next) }
            }
        }
        return false
    }

    private func CollectWrites(body: ChirBodyReader, existing: Option<ArenaTypeAnalysis>,
        summary: ArenaLocalTypeSummary, subtypes: HashMap<UInt64, Bool>): Unit {
        var analysis = existing
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr)) { continue }
            let row = body.ReadExpr(expr)
            match (ArenaExprKind(row.kind)) {
                case ExprKind.STORE =>
                    if (ArenaValueTag(row.op1) != ARENA_GLOBAL) { continue }
                    let id = body.ReadValue(row.op1).meta
                    if (!globals.contains(id)) { continue }
                    let previous = summary.globals.get(id) ?? ARENA_TYPE_UNSEEN
                    if (body.FunctionId() != types.ReadGlobal(id).initializer) {
                        summary.globals[id] = ARENA_INVALID_ID
                        continue
                    }
                    if (analysis.isNone()) { analysis = Some(ArenaTypeAnalysis(body, None, subtypes: subtypes)) }
                    summary.globals[id] = MergeWrite(previous, analysis.getOrThrow().ConcreteType(row.op0))
                case ExprKind.STORE_ELEMENT_REF =>
                    let (id, owner) = Member(body, expr, row.op1)
                    if (!members.contains(id)) { continue }
                    let previous = summary.members.get(id) ?? ARENA_TYPE_UNSEEN
                    if (analysis.isNone()) { analysis = Some(ArenaTypeAnalysis(body, None, subtypes: subtypes)) }
                    summary.members[id] = MergeWrite(previous, MemberWriteType(owner, analysis.getOrThrow().ConcreteType(row.op0)))
                case ExprKind.GET_ELEMENT_REF =>
                    let (id, owner) = Member(body, expr, row.op0)
                    if (!members.contains(id)) { continue }
                    for (i in 0..body.ReadValue(row.result).userLen) {
                        let user = body.User(row.result, i)
                        match (ArenaExprKind(body.ReadExpr(user).kind)) {
                            case ExprKind.LOAD | ExprKind.DEBUGEXPR => ()
                            case ExprKind.STORE =>
                                if (body.Operand(user, 1) != row.result || body.Operand(user, 0) == row.result) {
                                    summary.members[id] = ARENA_INVALID_ID
                                } else {
                                    if (analysis.isNone()) { analysis = Some(ArenaTypeAnalysis(body, None, subtypes: subtypes)) }
                                    let ty = analysis.getOrThrow().ConcreteType(body.Operand(user, 0))
                                    summary.members[id] = MergeWrite(summary.members.get(id) ?? ARENA_TYPE_UNSEEN, MemberWriteType(owner, ty))
                                }
                            case _ => summary.members[id] = ARENA_INVALID_ID
                        }
                    }
                case _ => ()
            }
        }
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            if (ArenaValueTag(value) != ARENA_GLOBAL) { continue }
            let row = body.ReadValue(value)
            if (!globals.contains(row.meta)) { continue }
            for (j in 0..row.userLen) {
                let user = body.User(value, j)
                let kind = ArenaExprKind(body.ReadExpr(user).kind)
                if (kind != ExprKind.LOAD && kind != ExprKind.DEBUGEXPR &&
                    (kind != ExprKind.STORE || body.Operand(user, 1) != value || body.Operand(user, 0) == value)) {
                    summary.globals[row.meta] = ARENA_INVALID_ID
                }
            }
        }
    }

    private func MergeWrite(previous: ChirTypeId, next: ChirTypeId): ChirTypeId {
        if (previous == ARENA_TYPE_UNSEEN || previous == next) { return next }
        return ARENA_INVALID_ID
    }

    private func MemberWriteType(owner: ChirTypeId, exact: ChirTypeId): ChirTypeId {
        // A write through a particular instantiation is not a universal fact
        // for the raw field. Constructors write through their own binders.
        let def = types.ReadDefinition(types.ReadType(owner).defId)
        return if (def.typeId == owner) { exact } else { ARENA_INVALID_ID }
    }

    private func MemberCount(owner: ChirTypeId): UInt64 {
        if (owner == ARENA_INVALID_ID) { return 0 }
        let id = types.ReadType(owner).defId
        if (id == ARENA_INVALID_ID) { return 0 }
        let def = types.ReadDefinition(id)
        return UInt64(def.members.len) + MemberCount(def.superClass)
    }

    private func Member(body: ChirBodyReader, expr: ExprId, receiver: ValId): (UInt32, ChirTypeId) {
        let path = body.Payload(expr)
        if (members.isEmpty() || path.len != 1) { return (ARENA_INVALID_ID, ARENA_INVALID_ID) }
        let index = body.WordAt(path, 0)
        var owner = ArenaOptValueType(types, body.ReadValue(receiver).typeId)
        while (ArenaOptKind(types, owner, TypeKind.TYPE_CLASS)) {
            let id = types.ReadType(owner).defId
            if (id == ARENA_INVALID_ID) { break }
            let def = types.ReadDefinition(id)
            let inherited = MemberCount(def.superClass)
            if (index >= inherited) {
                if (index - inherited >= UInt64(def.members.len)) { break }
                return (types.DeclarationIdAt(def.members, UInt32(index - inherited)), owner)
            }
            let bindings = HashMap<ChirTypeId, ChirTypeId>()
            if (!ArenaOptBind(types, def.typeId, owner, bindings)) { break }
            owner = ArenaOptSubstitute(types, def.superClass, bindings)
        }
        return (ARENA_INVALID_ID, ARENA_INVALID_ID)
    }

    private func Result(exact: ChirTypeId, declared: ChirTypeId): ChirTypeId {
        if (exact == ARENA_TYPE_UNSEEN || exact == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
        let target = ArenaOptValueType(types, declared)
        return if (ArenaOptSubtype(types, exact, target)) { exact } else { ARENA_INVALID_ID }
    }

    func Field(body: ChirBodyReader, expr: ExprId, declared: ChirTypeId): ChirTypeId {
        let (id, owner) = Member(body, expr, body.Operand(expr, 0))
        let exact = members.get(id) ?? return ARENA_INVALID_ID
        if (exact == ARENA_TYPE_UNSEEN || exact == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
        let bindings = HashMap<ChirTypeId, ChirTypeId>()
        let def = types.ReadDefinition(types.ReadType(owner).defId)
        if (!ArenaOptBind(types, def.typeId, owner, bindings)) { return ARENA_INVALID_ID }
        return Result(ArenaOptSubstitute(types, exact, bindings), declared)
    }

    func Load(body: ChirBodyReader, address: ValId, declared: ChirTypeId): ChirTypeId {
        let row = body.ReadValue(address)
        if (ArenaValueTag(address) == ARENA_GLOBAL) {
            if (body.FunctionId() == types.ReadGlobal(row.meta).initializer) { return ARENA_INVALID_ID }
            return Result(globals.get(row.meta) ?? ARENA_INVALID_ID, declared)
        }
        if (row.defExpr != ARENA_INVALID_ID && ArenaExprKind(body.ReadExpr(row.defExpr).kind) == ExprKind.GET_ELEMENT_REF) {
            return Field(body, row.defExpr, declared)
        }
        return ARENA_INVALID_ID
    }

    func CallResult(body: ChirBodyReader, expr: ExprId, id: FuncId, declared: ChirTypeId,
        operandType: (ValId) -> ChirTypeId): ChirTypeId {
        if (let Some(index) <- returnedParams.get(id)) {
            if (index + 1 >= body.FirstSuccessor(expr)) { return ARENA_INVALID_ID }
            let exact = operandType(body.Operand(expr, index + 1))
            return if (exact == ARENA_TYPE_UNSEEN) { exact } else { Result(exact, declared) }
        }
        let exact = returns.get(id) ?? return ARENA_INVALID_ID
        let fn = types.ReadFunction(id)
        let payload = body.Payload(expr)
        let args = ArenaSpan.Unpack(body.WordAt(payload, 0))
        let bindings = HashMap<ChirTypeId, ChirTypeId>()
        if (args.len != fn.genericParams.len) { return ARENA_INVALID_ID }
        for (i in 0..args.len) {
            bindings[types.DeclarationIdAt(fn.genericParams, i)] = body.IdAt(args, i)
        }
        if (fn.owner != ARENA_INVALID_ID) {
            let owner = types.ReadDefinition(fn.owner)
            let pattern = if (owner.extendedType == ARENA_INVALID_ID) { owner.typeId } else { owner.extendedType }
            var receiver = ArenaOptValueType(types, UInt32(body.WordAt(payload, 1)))
            if (receiver == ARENA_INVALID_ID && body.FirstSuccessor(expr) >= 2 &&
                !ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.STATIC)) {
                receiver = ArenaOptValueType(types, body.ReadValue(body.Operand(expr, 1)).typeId)
            }
            if (owner.genericParams.len != 0 && !ArenaOptBind(types, pattern, receiver, bindings)) {
                return ARENA_INVALID_ID
            }
        }
        return Result(ArenaOptSubstitute(types, exact, bindings), declared)
    }
}
