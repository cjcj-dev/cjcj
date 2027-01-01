package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*

private enum ArenaObjectFactKind {
    | ViewFact   // value is this object as Ref<typeId>, so the object is a typeId
    | IsFact     // a taken `is typeId` edge
    | IsNotFact  // a refused `is typeId` edge
    | TestFact   // value holds `object is typeId`
    | InfoFact   // value holds the object's TypeInfo, represented as typeId
}

private struct ArenaObjectFact {
    let kind: ArenaObjectFactKind
    let typeId: ChirTypeId
    let value: ValId
    let block: BlockId

    init(kind: ArenaObjectFactKind, typeId: ChirTypeId, value: ValId, block: BlockId) {
        this.kind = kind
        this.typeId = typeId
        this.value = value
        this.block = block
    }
}

// Interned before the parallel phase, which must not extend the constant table.
struct ArenaTruthConstants {
    let no: ConstId
    let yes: ConstId

    init(types: ChirTypeArena) {
        var row = ConstSlot()
        row.typeId = types.GetBoolTy()
        row.kind = UInt8(LiteralKindIndex(LiteralKind.BOOL))
        no = types.InternConstant(row)
        row.bits = 1
        yes = types.InternConstant(row)
    }
}

// Answers type tests, and drops repeated casts and TypeInfo reads, that a
// dominating test, cast or TypeInfo read of the same object already decides.
//
// Facts belong to SSA objects, never to slots, so stores and calls cannot
// invalidate them: a reloaded field is a different value with no facts.
class ArenaTypeNarrowing {
    private static const FACTS_PER_OBJECT = 64i64
    private static const MAX_NOT_CHAIN: Int64 = 16
    // Longer or cyclic chains are treated as unknown.
    private static const SUPERCLASS_LIMIT = 256i64

    private let body: ChirFuncArena
    private let types: ChirTypeReader
    private let truth: ArenaTruthConstants
    private let hierarchy: Bool
    private let tree: ArenaDominators
    private let protectedValues: HashSet<ValId>
    private let facts = HashMap<ValId, ArrayList<ArenaObjectFact>>()
    private let staticInfo = HashMap<ChirTypeId, ArrayList<ArenaObjectFact>>()
    private let subtypeCache = HashMap<UInt64, Bool>()
    private let rootedCache = HashMap<ChirTypeId, Bool>()
    private var changed = 0i64

    private init(body: ChirFuncArena, truth: ArenaTruthConstants, hierarchy: Bool) {
        this.body = body
        this.truth = truth
        this.hierarchy = hierarchy
        types = body.Types()
        tree = ArenaDominators(body)
        protectedValues = ArenaOptProtectedValues(body)
    }

    // Without `hierarchy` only identical types are related. Incremental builds do
    // not track which bodies depended on a subtype relation.
    static func Run(body: ChirFuncArena, truth: ArenaTruthConstants, hierarchy!: Bool = true): Int64 {
        if (body.RootGroup() == ARENA_INVALID_ID) { return 0 }
        var queries = 0
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr)) { continue }
            match (ArenaKind(body, expr)) {
                case ExprKind.INSTANCEOF | ExprKind.GET_RTTI | ExprKind.GET_RTTI_STATIC |
                    ExprKind.CLASS_STATIC_CAST => queries++
                case _ => ()
            }
            if (queries > 0) { break }
        }
        // A single query can still be decided from a fresh allocation or the
        // value's static reference type.  Keep the cheap scan above, but do not
        // hide those sound local folds behind a multi-query profitability guard.
        if (queries == 0) { return 0 }
        return ArenaTypeNarrowing(body, truth, hierarchy).Walk()
    }

    // Reverse postorder visits a dominator first, and a block in order, so any
    // recorded fact whose block dominates the current one also precedes it.
    private func Walk(): Int64 {
        for (rank in 0..tree.OrderCount()) {
            let block = tree.BlockAt(rank)
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let next = body.ReadLink(expr).next
                match (ArenaKind(body, expr)) {
                    case ExprKind.CLASS_STATIC_CAST => Cast(expr, block)
                    case ExprKind.INSTANCEOF => Test(expr, block)
                    case ExprKind.GET_RTTI => Info(expr, block)
                    case ExprKind.GET_RTTI_STATIC => StaticInfo(expr, block)
                    case ExprKind.BRANCH => Edges(expr, block)
                    case _ => ()
                }
                expr = next
            }
        }
        if (changed != 0 && ChirArenaVerifier.ShouldVerifyByDefault()) { ChirArenaVerifier.Verify(body) }
        return changed
    }

    private func Add(object: ValId, fact: ArenaObjectFact): Unit {
        let known = facts.get(object) ?? ArrayList<ArenaObjectFact>()
        if (known.isEmpty()) { facts[object] = known }
        if (known.size < FACTS_PER_OBJECT) { known.add(fact) }
    }

    // Reusing a value may not make a nested group capture something new.
    private func LocalTo(value: ValId, block: BlockId): Bool {
        let group = body.ReadBlock(block).group
        if (ArenaValueTag(value) == ARENA_LOCAL) {
            let def = body.ReadValue(value).defExpr
            return def != ARENA_INVALID_ID && body.ReadBlock(body.ReadLink(def).parent).group == group
        }
        return ArenaValueTag(value) == ARENA_PARAMETER && group == body.RootGroup()
    }

    private func Reuse(expr: ExprId, value: ValId): Bool {
        let result = body.ReadExpr(expr).result
        if (protectedValues.contains(result)) { return false }
        body.ReplaceUses(result, value)
        body.RemoveExpr(expr)
        changed++
        return true
    }

    private func Cast(expr: ExprId, block: BlockId): Unit {
        let row = body.ReadExpr(expr)
        if (row.result == ARENA_INVALID_ID) { return }
        let ty = body.ReadValue(row.result).typeId
        if (!ArenaObjectReference(types, ty) || !ArenaObjectReference(types, body.ReadValue(row.op0).typeId)) { return }
        let object = ArenaObjectRoot(body, row.op0)
        var view = ARENA_INVALID_ID
        if (body.ReadValue(row.op0).typeId == ty) {
            view = row.op0
        } else if (body.ReadValue(object).typeId == ty && LocalTo(object, block)) {
            view = object
        } else if (let Some(known) <- facts.get(object)) {
            for (fact in known) {
                if (!tree.Dominates(fact.block, block)) { continue }
                match (fact.kind) {
                    case ViewFact => if (body.ReadValue(fact.value).typeId == ty) { view = fact.value }
                    case _ => ()
                }
                if (view != ARENA_INVALID_ID) { break }
            }
        }
        if (view != ARENA_INVALID_ID && Reuse(expr, view)) { return }
        Add(object, ArenaObjectFact(ViewFact, types.TypeArgument(ty, 0), row.result, block))
    }

    private func Test(expr: ExprId, block: BlockId): Unit {
        let row = body.ReadExpr(expr)
        let target = ArenaOptValueType(types, ArenaPayloadType(body, expr))
        // Generic and This types bind late.
        if (row.result == ARENA_INVALID_ID || target == ARENA_INVALID_ID || ArenaIsGenericOrThisType(types, target)) { return }
        let object = ArenaObjectRoot(body, row.op0)
        var answer: Option<Bool> = None
        var earlier = ARENA_INVALID_ID
        if (ArenaObjectReference(types, body.ReadValue(row.op0).typeId)) {
            answer = Decide(types.TypeArgument(body.ReadValue(row.op0).typeId, 0), target)
            if (answer.isNone() && object != row.op0) {
                answer = Decide(types.TypeArgument(body.ReadValue(object).typeId, 0), target)
            }
            if (answer.isNone()) { answer = DecideExact(object, target) }
        }
        if (answer.isNone() && let Some(known) <- facts.get(object)) {
            for (fact in known) {
                if (!tree.Dominates(fact.block, block)) { continue }
                match (fact.kind) {
                    case ViewFact | IsFact => answer = Decide(fact.typeId, target)
                    case IsNotFact => if (Subtype(target, fact.typeId)) { answer = Some(false) }
                    case TestFact => if (fact.typeId == target) { earlier = fact.value }
                    case InfoFact => ()
                }
                if (answer.isSome()) { break }
            }
        }
        if (let Some(known) <- answer) {
            let constant = if (known) { truth.yes } else { truth.no }
            if (types.ReadConstant(constant).typeId != body.ReadValue(row.result).typeId) { return }
            ArenaOptRewrite(body, expr, ExprKind.CONSTANT, [ArenaLiteral(body, constant)], [])
            changed++
            return
        }
        if (earlier != ARENA_INVALID_ID && body.ReadValue(earlier).typeId == body.ReadValue(row.result).typeId &&
            LocalTo(earlier, block) && Reuse(expr, earlier)) { return }
        Add(object, ArenaObjectFact(TestFact, target, row.result, block))
    }

    private func Info(expr: ExprId, block: BlockId): Unit {
        let row = body.ReadExpr(expr)
        if (row.result == ARENA_INVALID_ID || !ArenaObjectReference(types, body.ReadValue(row.op0).typeId)) { return }
        let object = ArenaObjectRoot(body, row.op0)
        // Static dispatch reads TypeInfo as Unit, guards read it as a pointer.
        let ty = body.ReadValue(row.result).typeId
        if (let Some(known) <- facts.get(object)) {
            for (fact in known) {
                if (!tree.Dominates(fact.block, block)) { continue }
                match (fact.kind) {
                    case InfoFact => if (fact.typeId == ty && Reuse(expr, fact.value)) { return }
                    case _ => ()
                }
            }
        }
        Add(object, ArenaObjectFact(InfoFact, ty, row.result, block))
    }

    private func StaticInfo(expr: ExprId, block: BlockId): Unit {
        let result = body.ReadExpr(expr).result
        let named = ArenaPayloadType(body, expr)
        if (result == ARENA_INVALID_ID || ArenaIsGenericOrThisType(types, named)) { return }
        let ty = body.ReadValue(result).typeId
        let known = staticInfo.get(named) ?? ArrayList<ArenaObjectFact>()
        if (known.isEmpty()) { staticInfo[named] = known }
        for (fact in known) {
            if (fact.typeId == ty && tree.Dominates(fact.block, block) && Reuse(expr, fact.value)) { return }
        }
        if (known.size < FACTS_PER_OBJECT) { known.add(ArenaObjectFact(InfoFact, ty, result, block)) }
    }

    private func Edges(expr: ExprId, block: BlockId): Unit {
        var condition = body.Operand(expr, 0)
        let first = body.FirstSuccessor(expr)
        var yes = ArenaTarget(body, expr, first)
        var no = ArenaTarget(body, expr, first + 1)
        if (yes == no) { return }
        for (_ in 0..MAX_NOT_CHAIN) {
            if (ArenaValueTag(condition) != ARENA_LOCAL) { return }
            let def = body.ReadValue(condition).defExpr
            if (def == ARENA_INVALID_ID) { return }
            match (ArenaKind(body, def)) {
                case ExprKind.NOT =>
                    condition = body.Operand(def, 0)
                    (yes, no) = (no, yes)
                case ExprKind.INSTANCEOF =>
                    let target = ArenaOptValueType(types, ArenaPayloadType(body, def))
                    if (target == ARENA_INVALID_ID || ArenaIsGenericOrThisType(types, target)) { return }
                    let object = ArenaObjectRoot(body, body.Operand(def, 0))
                    if (tree.EdgeDominates(block, yes)) {
                        Add(object, ArenaObjectFact(IsFact, target, ARENA_INVALID_ID, yes))
                    }
                    if (tree.EdgeDominates(block, no)) {
                        Add(object, ArenaObjectFact(IsNotFact, target, ARENA_INVALID_ID, no))
                    }
                    return
                case _ => return
            }
        }
    }

    // What an instance of `known` answers to `is target`.
    private func Decide(known: ChirTypeId, target: ChirTypeId): Option<Bool> {
        if (Subtype(known, target)) { return Some(true) }
        if (Class(known) && Class(target) && RootedAtObject(known) && RootedAtObject(target) &&
            !Inherits(known, target) && !Inherits(target, known)) { return Some(false) }
        return None
    }

    // A fresh allocation is exactly its class, so a further subclass is refused too.
    private func DecideExact(object: ValId, target: ChirTypeId): Option<Bool> {
        if (ArenaValueTag(object) != ARENA_LOCAL) { return None }
        let def = body.ReadValue(object).defExpr
        if (def == ARENA_INVALID_ID ||
            (ArenaKind(body, def) != ExprKind.ALLOCATE && ArenaKind(body, def) != ExprKind.TRY_ALLOCATE)) { return None }
        let exact = ArenaPayloadType(body, def)
        if (Class(exact) && Class(target) && RootedAtObject(exact) && !Inherits(exact, target)) { return Some(false) }
        return None
    }

    // Classes only: an extension elsewhere can add an interface to any type.
    private func Class(id: ChirTypeId): Bool {
        if (!hierarchy || !ArenaOptKind(types, id, TypeKind.TYPE_CLASS)) { return false }
        let def = types.ReadType(id).defId
        return def != ARENA_INVALID_ID && !types.ReadDefinition(def).isInterface
    }

    // Declared supertypes, read without instantiating them: this runs while the
    // type table is read-only. A generic supertype whose arguments would need
    // substitution never equals the concrete target, so it is only a missed fold.
    private func Subtype(child: ChirTypeId, parent: ChirTypeId): Bool {
        if (child == parent) { return true }
        if (!hierarchy || !ArenaOptKind(types, child, TypeKind.TYPE_CLASS) ||
            !ArenaOptKind(types, parent, TypeKind.TYPE_CLASS)) { return false }
        let key = (UInt64(child) << 32) | UInt64(parent)
        if (let Some(cached) <- subtypeCache.get(key)) { return cached }
        var found = false
        let seen = HashSet<ChirTypeId>([child])
        let work = ArrayList<ChirTypeId>([child])
        while (!work.isEmpty()) {
            let id = types.ReadType(work.remove(at: work.size - 1)).defId
            if (id == ARENA_INVALID_ID) { continue }
            let def = types.ReadDefinition(id)
            if (def.superClass == parent) { found = true; break }
            if (def.superClass != ARENA_INVALID_ID && seen.add(def.superClass)) { work.add(def.superClass) }
            for (i in 0..def.parents.len) {
                let base = types.DeclarationIdAt(def.parents, i)
                if (base == parent) { found = true; break }
                if (seen.add(base)) { work.add(base) }
            }
            if (found) { break }
        }
        subtypeCache[key] = found
        return found
    }

    // Superclass chain by definition, ignoring type arguments.
    private func Inherits(child: ChirTypeId, parent: ChirTypeId): Bool {
        let target = types.ReadType(parent).defId
        var id = types.ReadType(child).defId
        for (_ in 0..SUPERCLASS_LIMIT) {
            if (id == target) { return true }
            if (id == ARENA_INVALID_ID) { return false }
            let base = types.ReadDefinition(id).superClass
            if (base == ARENA_INVALID_ID) { return false }
            id = types.ReadType(base).defId
        }
        return true
    }

    // An incompletely imported chain proves nothing about unrelated classes.
    private func RootedAtObject(ty: ChirTypeId): Bool {
        if (let Some(cached) <- rootedCache.get(ty)) { return cached }
        var id = types.ReadType(ty).defId
        var rooted = false
        for (_ in 0..SUPERCLASS_LIMIT) {
            if (id == ARENA_INVALID_ID) { break }
            let def = types.ReadDefinition(id)
            if (def.superClass == ARENA_INVALID_ID) {
                rooted = def.sourceName != ARENA_INVALID_ID && def.packageName != ARENA_INVALID_ID &&
                    types.ReadString(def.sourceName) == "Object" && types.ReadString(def.packageName) == "std.core"
                break
            }
            id = types.ReadType(def.superClass).defId
        }
        rootedCache[ty] = rooted
        return rooted
    }
}
