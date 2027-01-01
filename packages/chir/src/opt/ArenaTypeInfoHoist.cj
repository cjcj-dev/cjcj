package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*

// Hoists static String views and invariant TypeInfo reads and tests.
// An object's header word and a class's TypeInfo never change, so stores
// and calls inside the loop cannot invalidate either. The object itself has to be
// an SSA value from outside the loop: slot and field loads are never moved.
//
// Reading the header of a null reference faults, so a read may only run earlier
// than it did, or on a path that skipped it, once the object is known non-null.
// The CFG is left alone: a loop without a single entering block is skipped.
class ArenaTypeInfoHoist {
    private let body: ChirFuncArena
    private let types: ChirTypeReader
    private let tree: ArenaDominators
    private let protectedValues: HashSet<ValId>
    private let receiver: ValId
    private var changed = 0i64

    private init(body: ChirFuncArena) {
        this.body = body
        types = body.Types()
        tree = ArenaDominators(body)
        protectedValues = ArenaOptProtectedValues(body)
        receiver = Receiver(body)
    }

    static func Run(body: ChirFuncArena): Int64 {
        if (body.RootGroup() == ARENA_INVALID_ID) { return 0 }
        for (expr in 0..body.ExprCount()) {
            if (!body.IsDeleted(expr) && Candidate(body, expr)) { return ArenaTypeInfoHoist(body).Loops() }
        }
        return 0
    }

    private static func Candidate(body: ChirFuncArena, expr: ExprId): Bool {
        match (ArenaKind(body, expr)) {
            case ExprKind.GET_RTTI | ExprKind.GET_RTTI_STATIC | ExprKind.INSTANCEOF => true
            case ExprKind.CONSTANT =>
                let row = body.ReadExpr(expr)
                if (row.result == ARENA_INVALID_ID || ArenaValueTag(row.op0) != ARENA_LITERAL) { return false }
                let literal = body.Types().ReadConstant(body.ReadValue(row.op0).meta)
                literal.kind == UInt8(LiteralKindIndex(LiteralKind.STRING)) && literal.typeId == body.ReadValue(row.result).typeId &&
                    body.Types().ReadType(literal.typeId).modal == 0 && IsString(body.Types(), literal.typeId)
            case _ => false
        }
    }

    // `this` of a class instance method.
    private static func Receiver(body: ChirFuncArena): ValId {
        let fn = body.Types().ReadFunction(body.FunctionId())
        let group = body.ReadGroup(body.RootGroup())
        if (fn.owner == ARENA_INVALID_ID || group.paramLen == 0 ||
            ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.STATIC)) { return ARENA_INVALID_ID }
        let owner = body.Types().ReadDefinition(fn.owner).typeId
        let first = body.IdAt(ArenaSpan(start: group.paramStart, len: group.paramLen), 0)
        let ty = body.ReadValue(first).typeId
        return if (ArenaObjectReference(body.Types(), ty) && body.Types().TypeArgument(ty, 0) == owner) { first } else { ARENA_INVALID_ID }
    }

    // Inner headers follow outer ones in reverse postorder, so walking backwards
    // lets a value climb through a whole nest.
    private func Loops(): Int64 {
        for (i in 0..tree.OrderCount()) {
            let header = tree.BlockAt(tree.OrderCount() - 1 - i)
            let latches = ArrayList<BlockId>()
            var before = ARENA_INVALID_ID
            var entering = 0
            for (p in 0..body.ReadBlock(header).predLen) {
                let pred = body.Predecessor(header, p)
                if (tree.Dominates(header, pred)) {
                    latches.add(pred)
                } else {
                    before = pred
                    entering++
                }
            }
            if (latches.isEmpty() || entering != 1 || !tree.Reachable(before) || body.ReadBlock(header).flags != 0) { continue }
            Loop(header, before, latches)
        }
        if (changed != 0 && ChirArenaVerifier.ShouldVerifyByDefault()) { ChirArenaVerifier.Verify(body) }
        return changed
    }

    private func Loop(header: BlockId, before: BlockId, latches: ArrayList<BlockId>): Unit {
        let members = HashSet<BlockId>([header])
        let work = ArrayList<BlockId>()
        for (latch in latches) { if (members.add(latch)) { work.add(latch) } }
        while (!work.isEmpty()) {
            let block = work.remove(at: work.size - 1)
            for (p in 0..body.ReadBlock(block).predLen) {
                let pred = body.Predecessor(block, p)
                if (tree.Reachable(pred) && members.add(pred)) { work.add(pred) }
            }
        }
        // Whether everything between the entering edge and this point is free of effects.
        var immediate = ArenaKind(body, body.ReadBlock(before).lastExpr) == ExprKind.GOTO
        for (rank in Int64(tree.Rank(header))..tree.OrderCount()) {
            let block = tree.BlockAt(rank)
            // Leave tests alone that some iterations skip.
            if (!members.contains(block) || !latches.iterator().all({ latch => tree.Dominates(block, latch) })) { continue }
            immediate = immediate && block == header
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let next = body.ReadLink(expr).next
                if (Candidate(body, expr)) { Move(expr, before, members, immediate) }
                immediate = immediate && Harmless(ArenaKind(body, expr))
                expr = next
            }
        }
    }

    private static func Harmless(kind: ExprKind): Bool {
        match (kind) {
            case ExprKind.CONSTANT | ExprKind.CLASS_STATIC_CAST | ExprKind.LOAD | ExprKind.NOT | ExprKind.EQUAL |
                ExprKind.NOTEQUAL | ExprKind.LT | ExprKind.LE | ExprKind.GT | ExprKind.GE | ExprKind.GET_RTTI |
                ExprKind.GET_RTTI_STATIC | ExprKind.INSTANCEOF => true
            case _ => false
        }
    }

    private func Move(expr: ExprId, before: BlockId, members: HashSet<BlockId>, immediate: Bool): Unit {
        let row = body.ReadExpr(expr)
        if (row.result == ARENA_INVALID_ID || protectedValues.contains(row.result)) { return }
        let kind = ArenaKind(body, expr)
        // ReadStringLiteralCache slices an immutable module array. Hoist the
        // whole view, including its GC read, so relocation still sees a live
        // managed reference. Local literals allocate and must stay in place.
        if (kind == ExprKind.CONSTANT) {
            body.MoveExpr(expr, before, before: body.ReadBlock(before).lastExpr)
            changed++
            return
        }
        // Generic TypeInfo depends on where it is materialized.
        if (kind != ExprKind.GET_RTTI &&
            ArenaIsGenericOrThisType(types, ArenaOptValueType(types, ArenaPayloadType(body, expr)))) { return }
        if (kind != ExprKind.GET_RTTI_STATIC) {
            if (!ArenaObjectReference(types, body.ReadValue(row.op0).typeId)) { return }
            // A cast inside the loop is only another view of the outer object.
            let object = ArenaObjectRoot(body, row.op0)
            if (!Available(object, before, members) || !(immediate || NonNull(object, before))) { return }
            if (object != row.op0) { body.ReplaceOperand(expr, 0, object) }
        }
        body.MoveExpr(expr, before, before: body.ReadBlock(before).lastExpr)
        changed++
    }

    // Defined ahead of the terminator of `before` on every path.
    private func Available(value: ValId, before: BlockId, members: HashSet<BlockId>): Bool {
        if (ArenaValueTag(value) == ARENA_PARAMETER) { return true }
        if (ArenaValueTag(value) != ARENA_LOCAL) { return false }
        let def = body.ReadValue(value).defExpr
        if (def == ARENA_INVALID_ID) { return false }
        let block = body.ReadLink(def).parent
        // A nested group only runs after its captures are defined.
        if (body.ReadBlock(block).group != body.ReadBlock(before).group) { return true }
        return !members.contains(block) && Precedes(def, before)
    }

    private func Precedes(expr: ExprId, before: BlockId): Bool {
        tree.Dominates(body.ReadLink(expr).parent, before) && expr != body.ReadBlock(before).lastExpr
    }

    private func NonNull(object: ValId, before: BlockId): Bool {
        if (object == receiver) { return true }
        let row = body.ReadValue(object)
        if (ArenaValueTag(object) == ARENA_LOCAL) {
            match (ArenaKind(body, row.defExpr)) {
                case ExprKind.ALLOCATE | ExprKind.TRY_ALLOCATE => return true
                case _ => ()
            }
        }
        // An earlier read of the same header, or dispatch through it, would have faulted.
        for (i in 0..row.userLen) {
            let user = body.User(object, i)
            let read = match (ArenaKind(body, user)) {
                case ExprKind.GET_RTTI | ExprKind.INSTANCEOF => body.Operand(user, 0) == object
                case ExprKind.INVOKE | ExprKind.TRY_INVOKE => body.Operand(user, 1) == object
                case _ => false
            }
            if (read && Precedes(user, before)) { return true }
        }
        return false
    }
}
