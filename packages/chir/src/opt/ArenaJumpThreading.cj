package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*

// Lets a block that leaves constants in private slots jump straight to the block
// those constants select. `return`, `break` and `continue` in a for-in body store
// an exit level that the latch, the loop condition and the code after the loop
// each load, compare and count down again, so without this every iteration pays
// for an exit that it does not take. The latch safepoint can prevent LLVM
// from threading these tests later.
//
// The walk runs only loads and constant stores of slots that never escape,
// constant arithmetic, and tests of the results. Nothing it passes over can trap,
// call, allocate, or be seen by another thread. The stores it passes over are
// replayed in the jumping block, so every slot holds what it held before.
class ArenaJumpThreading {
    private static const MAX_STEPS = 32i64

    private let body: ChirFuncArena
    private let types: ChirTypeReader
    private var tree: ArenaDominators
    private let protectedValues: HashSet<ValId>
    private let slots = HashMap<ValId, Bool>()
    private let loops = HashMap<BlockId, HashSet<BlockId>>()
    private let literals = HashMap<ChirTypeId, HashMap<UInt64, ConstId>>()

    private init(body: ChirFuncArena) {
        this.body = body
        types = body.Types()
        tree = ArenaDominators(body)
        protectedValues = ArenaOptProtectedValues(body)
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr) || ArenaKind(body, expr) != ExprKind.CONSTANT) { continue }
            let value = body.Operand(expr, 0)
            if (ArenaValueTag(value) != ARENA_LITERAL) { continue }
            let constant = body.ReadValue(value).meta
            let row = types.ReadConstant(constant)
            if (!ScalarLiteral(row)) { continue }
            if (!literals.contains(row.typeId)) { literals[row.typeId] = HashMap<UInt64, ConstId>() }
            literals[row.typeId][row.bits] = constant
        }
    }

    static func Run(body: ChirFuncArena): Int64 {
        if (body.RootGroup() == ARENA_INVALID_ID || !HasCandidate(body)) { return 0 }
        let threaded = ArenaJumpThreading(body).Blocks()
        if (threaded != 0) { ArenaCFGSimplify.RunDCE(body) }
        return threaded
    }

    // A constant store in a block that ends in a jump.
    private static func HasCandidate(body: ChirFuncArena): Bool {
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr) || ArenaKind(body, expr) != ExprKind.STORE) { continue }
            let last = body.ReadBlock(body.ReadLink(expr).parent).lastExpr
            if (last != ARENA_INVALID_ID && ArenaKind(body, last) == ExprKind.GOTO &&
                ArenaConstOf(body, body.Operand(expr, 0)).isSome()) { return true }
        }
        return false
    }

    private func Scalar(ty: ChirTypeId): Bool {
        IsBoolean(types, ty) || ArenaOptKind(types, ty, TypeKind.TYPE_INT64)
    }

    // A typed null placeholder is not a literal zero.
    private func ScalarLiteral(row: ConstSlot): Bool {
        (row.kind == UInt8(LiteralKindIndex(LiteralKind.INT)) && ArenaOptKind(types, row.typeId, TypeKind.TYPE_INT64)) ||
            (row.kind == UInt8(LiteralKindIndex(LiteralKind.BOOL)) && IsBoolean(types, row.typeId) && row.bits <= 1)
    }

    // A scalar local that is only loaded and stored by its own group: nothing else
    // can name it, so calls, landing pads and lambdas cannot change it.
    private func Private(slot: ValId): Bool {
        if (let Some(known) <- slots.get(slot)) { return known }
        let result = IsPrivate(slot)
        slots[slot] = result
        return result
    }

    private func IsPrivate(slot: ValId): Bool {
        if (ArenaValueTag(slot) != ARENA_LOCAL) { return false }
        let row = body.ReadValue(slot)
        if (row.defExpr == ARENA_INVALID_ID || ArenaKind(body, row.defExpr) != ExprKind.ALLOCATE ||
            !Scalar(ArenaPayloadType(body, row.defExpr))) { return false }
        let group = body.ReadBlock(body.ReadLink(row.defExpr).parent).group
        if (protectedValues.contains(slot)) { return false }
        for (i in 0..row.userLen) {
            let user = body.User(slot, i)
            if (body.ReadBlock(body.ReadLink(user).parent).group != group) { return false }
            match (ArenaKind(body, user)) {
                case ExprKind.LOAD | ExprKind.DEBUGEXPR => ()
                case ExprKind.STORE => if (body.Operand(user, 0) == slot) { return false }
                case _ => return false
            }
        }
        return true
    }

    private func Blocks(): Int64 {
        var threaded = 0
        // Keep a stable worklist, not stale dominance or loop membership. A
        // redirected edge may even make a later candidate unreachable.
        let order = tree
        for (i in 0..order.OrderCount()) {
            let block = order.BlockAt(i)
            if (!tree.Reachable(block) || body.ReadBlock(block).flags != 0) { continue }
            let last = body.ReadBlock(block).lastExpr
            if (last == ARENA_INVALID_ID || ArenaKind(body, last) != ExprKind.GOTO) { continue }
            let state = HashMap<ValId, UInt64>()
            var expr = body.ReadBlock(block).firstExpr
            while (expr != last) {
                if (ArenaKind(body, expr) == ExprKind.STORE && Private(body.Operand(expr, 1))) {
                    let slot = body.Operand(expr, 1)
                    if (let Some(bits) <- Constant(body.Operand(expr, 0))) { state[slot] = bits } else { state.remove(slot) }
                }
                expr = body.ReadLink(expr).next
            }
            if (!state.isEmpty() && Thread(block, last, state)) {
                threaded++
                if (threaded == MAX_STEPS) { break }
                tree = ArenaDominators(body)
                loops.clear()
            }
        }
        if (threaded != 0 && ChirArenaVerifier.ShouldVerifyByDefault()) { ChirArenaVerifier.Verify(body) }
        return threaded
    }

    private func Constant(value: ValId): Option<UInt64> {
        let row = ArenaConstOf(body, value) ?? return None
        return if (ScalarLiteral(row)) { Some(row.bits) } else { None }
    }

    // Follows the jump for as long as `state` decides the way and retargets it to
    // the furthest block that may be entered directly.
    private func Thread(from: BlockId, jump: ExprId, state: HashMap<ValId, UInt64>): Bool {
        let before = state.clone()
        let passed = ArrayList<BlockId>()
        let values = HashMap<ValId, UInt64>()
        var decided = false
        var best = ARENA_INVALID_ID
        var stores = ArrayList<(ValId, ConstId)>()
        var at = ArenaTarget(body, jump, 0)
        while (at != from && passed.size < MAX_STEPS) {
            let (next, tested) = Step(at, state, values) ?? break
            passed.add(at)
            decided = decided || tested
            at = next
            if (at == from || passed.contains(at)) { break }
            if (!decided || !MayEnter(from, at, passed)) { continue }
            if (let Some(replay) <- Replay(before, state)) {
                best = at
                stores = replay
            }
        }
        if (best == ARENA_INVALID_ID) { return false }
        for ((slot, constant) in stores) {
            let value = ArenaConstant(body, from, constant, before: jump)
            body.InsertBefore(jump, ExprKind.STORE, [value, slot])
        }
        body.ReplaceSuccessor(jump, 0, best)
        return true
    }

    // Constants are immutable here, so a changed slot needs a literal of the body.
    private func Replay(before: HashMap<ValId, UInt64>, after: HashMap<ValId, UInt64>): Option<ArrayList<(ValId, ConstId)>> {
        let result = ArrayList<(ValId, ConstId)>()
        for ((slot, bits) in after) {
            if (before.get(slot) == Some(bits)) { continue }
            let ty = ArenaPayloadType(body, body.ReadValue(slot).defExpr)
            let known = literals.get(ty) ?? return None
            result.add((slot, known.get(bits) ?? return None))
        }
        return Some(result)
    }

    // Runs one block. None when it has an effect or leaves in an unknown direction.
    private func Step(block: BlockId, state: HashMap<ValId, UInt64>, values: HashMap<ValId, UInt64>): Option<(BlockId, Bool)> {
        if (body.ReadBlock(block).flags != 0) { return None }
        func read(value: ValId): Option<UInt64> { values.get(value) ?? Constant(value) ?? return None }
        var expr = body.ReadBlock(block).firstExpr
        while (expr != ARENA_INVALID_ID) {
            let kind = ArenaKind(body, expr)
            let result = body.ReadExpr(expr).result
            match (kind) {
                case ExprKind.DEBUGEXPR => ()
                case ExprKind.CONSTANT =>
                    if (result == ARENA_INVALID_ID || Constant(result).isNone()) { return None }
                case ExprKind.LOAD =>
                    if (!Private(body.Operand(expr, 0))) { return None }
                    if (let Some(bits) <- state.get(body.Operand(expr, 0))) { values[result] = bits }
                case ExprKind.STORE =>
                    let slot = body.Operand(expr, 1)
                    if (!Private(slot)) { return None }
                    state[slot] = read(body.Operand(expr, 0)) ?? return None
                case ExprKind.ADD | ExprKind.SUB =>
                    if (result == ARENA_INVALID_ID) { return None }
                    values[result] = Combine(expr, kind, read(body.Operand(expr, 0)), read(body.Operand(expr, 1))) ?? return None
                case ExprKind.LT | ExprKind.LE | ExprKind.GT | ExprKind.GE | ExprKind.EQUAL | ExprKind.NOTEQUAL =>
                    if (!Scalar(body.ReadValue(body.Operand(expr, 0)).typeId)) { return None }
                    if (let Some(bits) <- Compare(expr, kind, read(body.Operand(expr, 0)), read(body.Operand(expr, 1)))) {
                        values[result] = bits
                    }
                case ExprKind.NOT =>
                    if (result == ARENA_INVALID_ID || !IsBoolean(types, body.ReadValue(result).typeId)) { return None }
                    if (let Some(bits) <- read(body.Operand(expr, 0))) { values[result] = bits ^ 1 }
                case ExprKind.GOTO =>
                    return Some((ArenaTarget(body, expr, 0), false))
                case ExprKind.BRANCH =>
                    let taken = read(body.Operand(expr, 0)) ?? return None
                    // ArenaTarget takes an operand index, not a successor ordinal.
                    return Some((ArenaTarget(body, expr, if (taken != 0) { 1 } else { 2 }), true))
                case _ => return None
            }
            expr = body.ReadLink(expr).next
        }
        return None
    }

    private func Signed(value: ValId): Bool {
        ArenaOptKind(types, body.ReadValue(value).typeId, TypeKind.TYPE_INT64)
    }

    // Small operands only: no overflow strategy can then affect the result.
    private func Combine(expr: ExprId, kind: ExprKind, left: Option<UInt64>, right: Option<UInt64>): Option<UInt64> {
        if (!Signed(body.Operand(expr, 0)) || !Signed(body.ReadExpr(expr).result)) { return None }
        let a = left ?? return None
        let b = right ?? return None
        if (a > 0xffff || b > 0xffff || (kind == ExprKind.SUB && a < b)) { return None }
        return Some(if (kind == ExprKind.ADD) { a + b } else { a - b })
    }

    private func Compare(expr: ExprId, kind: ExprKind, left: Option<UInt64>, right: Option<UInt64>): Option<UInt64> {
        let a = left ?? return None
        let b = right ?? return None
        let signed = Signed(body.Operand(expr, 0))
        if (!signed && kind != ExprKind.EQUAL && kind != ExprKind.NOTEQUAL) { return None }
        // Flipping the sign bit orders two's complement values as unsigned ones.
        let x = a ^ 0x8000000000000000
        let y = b ^ 0x8000000000000000
        let holds = match (kind) {
            case ExprKind.LT => x < y
            case ExprKind.LE => x <= y
            case ExprKind.GT => x > y
            case ExprKind.GE => x >= y
            case ExprKind.EQUAL => x == y
            case _ => x != y
        }
        return Some(if (holds) { 1u64 } else { 0u64 })
    }

    private func MayEnter(from: BlockId, to: BlockId, passed: ArrayList<BlockId>): Bool {
        if (body.ReadBlock(to).flags != 0) { return false }
        for (block in passed) {
            // Passing a header is fine on the way out of its loop. Anything else
            // would give a loop a second entry or a second header.
            let members = Loop(block)
            if (!members.isEmpty() && (!members.contains(from) || members.contains(to))) { return false }
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let result = body.ReadExpr(expr).result
                if (result != ARENA_INVALID_ID && !StaysBelow(result, block, to)) { return false }
                expr = body.ReadLink(expr).next
            }
        }
        return true
    }

    // Whether every use of a skipped definition is still reached only through it.
    // The new edge enters at `to`, so a chain of single predecessors that avoids
    // `to` is unaffected.
    private func StaysBelow(value: ValId, block: BlockId, to: BlockId): Bool {
        if (protectedValues.contains(value)) { return false }
        for (i in 0..body.ReadValue(value).userLen) {
            var at = body.ReadLink(body.User(value, i)).parent
            var steps = 0
            while (at != block) {
                if (at == to || tree.IsEntry(at) || body.ReadBlock(at).predLen != 1 || steps == MAX_STEPS) { return false }
                at = body.Predecessor(at, 0)
                steps++
            }
        }
        return true
    }

    // Natural loop of `header`, cached only until the next edit.
    private func Loop(header: BlockId): HashSet<BlockId> {
        if (let Some(known) <- loops.get(header)) { return known }
        let members = HashSet<BlockId>()
        let work = ArrayList<BlockId>()
        for (i in 0..body.ReadBlock(header).predLen) {
            let pred = body.Predecessor(header, i)
            if (!tree.Dominates(header, pred)) { continue }
            members.add(header)
            if (members.add(pred)) { work.add(pred) }
        }
        while (!work.isEmpty()) {
            let block = work.remove(at: work.size - 1)
            for (i in 0..body.ReadBlock(block).predLen) {
                let pred = body.Predecessor(block, i)
                if (tree.Reachable(pred) && members.add(pred)) { work.add(pred) }
            }
        }
        loops[header] = members
        return members
    }
}
