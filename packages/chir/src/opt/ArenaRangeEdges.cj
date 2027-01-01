package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.OverflowStrategy

extend ArenaRangeAnalysis {
    // Exceptional integer operations can choose an edge without replacing the
    // terminator. The checked operation still defines its result on success.
    private func ExceptionalTarget(e: ExprId): UInt32 {
        if (body.OperandCount(e) - body.FirstSuccessor(e) != 2) { return ARENA_INVALID_ID }
        let kind = ArenaKind(body, e)
        let num = Number(body.ReadExpr(e).result)
        if (num.kind == UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING)) &&
            (kind == ExprKind.TRY_APPLY || kind == ExprKind.TRY_INVOKE || kind == ExprKind.TRY_INVOKESTATIC)) { return 1 }
        let op = PlainExprKind(kind)
        if (kind == ExprKind.TRY_LSHIFT || kind == ExprKind.TRY_RSHIFT) {
            let amount = body.Operand(e, 1)
            let rhs = Number(amount)
            return rhs.IndexTarget(Range(amount), num.width)
        }
        if (kind == ExprKind.TRY_NUMERIC_CAST) {
            let source = body.Operand(e, 0)
            let from = Number(source)
            if (from.width <= 1 || num.width <= 1) { return ARENA_INVALID_ID }
            let r = Range(source)
            let strategy = ArenaOverflow(body, e)
            if (strategy == OverflowStrategy.WRAPPING || strategy == OverflowStrategy.SATURATING) { return 0 }
            let low = from.Cast(r.lo, num, strategy)
            let high = from.Cast(r.hi, num, strategy)
            if (!low.isOverflow && !high.isOverflow) { return 0 }
            if (strategy == OverflowStrategy.THROWING && low.isOverflow && high.isOverflow &&
                (r.hi < from.sign || r.lo >= from.sign)) { return 1 }
            return ARENA_INVALID_ID
        }
        if (kind == ExprKind.TRY_INTRINSIC) {
            return VArrayTarget(e)
        }
        if (!ArenaArith(op) || num.width == 0 || num.kind == 15) { return ARENA_INVALID_ID }
        let x = Range(body.Operand(e, 0))
        let y = if (op == ExprKind.NEG) { x } else { Range(body.Operand(e, 1)) }
        if ((op == ExprKind.DIV || op == ExprKind.MOD) && y.Single() && num.Bits(y.lo) == 0) { return 1 }
        if (!x.Single() || !y.Single()) { return ARENA_INVALID_ID }
        let strategy = ArenaOverflow(body, e)
        let result = ArenaArithmeticPoint(num, op, x.lo, y.lo, strategy)
        if (!result.isOverflow || strategy == OverflowStrategy.WRAPPING || strategy == OverflowStrategy.SATURATING) {
            return 0u32
        }
        return if (strategy == OverflowStrategy.THROWING) { 1u32 } else { ARENA_INVALID_ID }
    }

    func Edges(e: ExprId, kind: ExprKind, block: BlockId): Unit {
        let first = body.FirstSuccessor(e)
        let branch = Selected(e, kind)
        let selected = if (branch == ARENA_INVALID_ID) { ExceptionalTarget(e) } else { branch }
        for (i in first..body.OperandCount(e)) {
            let ordinal = i - first
            if (selected != ARENA_INVALID_ID && selected != ordinal) { continue }
            let dest = body.ReadValue(body.Operand(e, i)).meta
            if (refine && kind == ExprKind.BRANCH) {
                RefineEdge(body.Operand(e, 0), ordinal == 0, block, dest)
            } else { Merge(dest) }
        }
    }

    private func RefineEdge(cond: ValId, truth: Bool, source: BlockId, dest: BlockId): Unit {
        let at = ArenaIndexOfValue(cond)
        let saved = state[at]
        let bit = if (truth) { 1u64 } else { 0u64 }
        Write(at, ArenaInterval(bit, bit))
        let def = body.ReadValue(cond).defExpr
        if (def != ARENA_INVALID_ID && ArenaCompare(ArenaKind(body, def))) {
            let l = body.Operand(def, 0)
            let r = body.Operand(def, 1)
            if (Number(l).width != 0) {
                let x = Range(l)
                let y = Range(r)
                let k = ArenaKind(body, def)
                // Another guard may have tightened the operands since cond was defined.
                let local = body.ReadLink(def).parent == source
                let possible = if (local) { Compare(k, l, r, source, ARENA_INVALID_ID) } else { CompareBounds(k, x, y, l == r) }
                if (possible.Single()) {
                    if (possible.lo == bit) {
                        if (local) { MergeSymbolicEdge(l, r, k, truth, source, dest) }
                        else { Merge(dest) }
                    }
                    state[at] = saved
                    return
                }
                if ((k == ExprKind.EQUAL && truth) || (k == ExprKind.NOTEQUAL && !truth)) {
                    // Write normalizes the meet: a singleton keeps no mask, so the
                    // operand masks cannot contradict Single() after this edge.
                    let common = ArenaInterval(max(x.lo, y.lo), min(x.hi, y.hi), x.possibleBits & y.possibleBits)
                    Write(ArenaIndexOfValue(l), common)
                    Write(ArenaIndexOfValue(r), common)
                } else if (k != ExprKind.EQUAL && k != ExprKind.NOTEQUAL) {
                    let less = (k == ExprKind.LT || k == ExprKind.LE) == truth
                    let strict = (k == ExprKind.LT || k == ExprKind.GT) == truth
                    let a = ArenaIndexOfValue(if (less) { l } else { r })
                    let b = ArenaIndexOfValue(if (less) { r } else { l })
                    let delta = if (strict) { 1u64 } else { 0u64 }
                    // Feasibility gives a.lo < b.hi on a strict edge, so both offsets fit.
                    let floor = state[a].lo + delta
                    Write(a, ArenaInterval(state[a].lo, min(state[a].hi, state[b].hi - delta), state[a].possibleBits))
                    Write(b, ArenaInterval(max(state[b].lo, floor), state[b].hi, state[b].possibleBits))
                }
                // A guard on an unclobbered load also bounds the cell it read, and a guard on
                // an immutable Array.len / String.length snapshot bounds its receiver's length.
                let immutableSnap = { v: ValId =>
                    let s = SnapshotIndex(v, source, ARENA_INVALID_ID)
                    if (s != ArenaIndexOfValue(v) && !cells[s] && (arrayLengths[s] || stringLengths[s]) &&
                        numbers[s].kind == Number(v).kind) { s } else { -1i64 }
                }
                let lcRaw = LoadedCell(l, source, ARENA_INVALID_ID)
                let rcRaw = LoadedCell(r, source, ARENA_INVALID_ID)
                let lc = if (lcRaw >= 0) { lcRaw } else { immutableSnap(l) }
                let rc = if (rcRaw >= 0) { rcRaw } else { immutableSnap(r) }
                let lcSaved = if (lc >= 0) { state[lc] } else { x }
                let rcSaved = if (rc >= 0) { state[rc] } else { y }
                if (lc >= 0) {
                    let narrowed = state[ArenaIndexOfValue(l)]
                    let lo = max(lcSaved.lo, narrowed.lo)
                    let hi = min(lcSaved.hi, narrowed.hi)
                    if (lo <= hi) { Write(lc, ArenaInterval(lo, hi, lcSaved.possibleBits & narrowed.possibleBits)) }
                }
                if (rc >= 0 && rc != lc) {
                    let narrowed = state[ArenaIndexOfValue(r)]
                    let lo = max(rcSaved.lo, narrowed.lo)
                    let hi = min(rcSaved.hi, narrowed.hi)
                    if (lo <= hi) { Write(rc, ArenaInterval(lo, hi, rcSaved.possibleBits & narrowed.possibleBits)) }
                }
                // An upper bound on `base + c` bounds base, and the cell it loaded, c lower.
                var stepIndex = -1i64
                var stepCell = -1i64
                var stepSaved = x
                var stepCellSaved = x
                if (k != ExprKind.EQUAL && k != ExprKind.NOTEQUAL) {
                    let upper = if ((k == ExprKind.LT || k == ExprKind.LE) == truth) { l } else { r }
                    let (stepBase, stepOff) = AffineOffset(upper)
                    let base = if (stepBase != upper && stepOff > 0) { stepBase } else { ARENA_INVALID_ID }
                    let top = state[ArenaIndexOfValue(upper)].hi
                    let c = if (base == ARENA_INVALID_ID) { 0u64 } else { UInt64(stepOff) }
                    if (base != ARENA_INVALID_ID && top >= c) {
                        stepIndex = ArenaIndexOfValue(base)
                        stepSaved = state[stepIndex]
                        let hi = min(stepSaved.hi, top - c)
                        if (hi >= stepSaved.lo) { Write(stepIndex, ArenaInterval(stepSaved.lo, hi, stepSaved.possibleBits)) }
                        stepCell = LoadedCell(base, source, ARENA_INVALID_ID)
                        if (stepCell >= 0 && stepCell != lc && stepCell != rc) {
                            stepCellSaved = state[stepCell]
                            Write(stepCell, state[stepIndex])
                        } else { stepCell = -1 }
                    }
                }
                if (local) { MergeSymbolicEdge(l, r, k, truth, source, dest) }
                else { Merge(dest) }
                if (stepCell >= 0) { state[stepCell] = stepCellSaved }
                if (stepIndex >= 0) { state[stepIndex] = stepSaved }
                if (rc >= 0) { state[rc] = rcSaved }
                if (lc >= 0) { state[lc] = lcSaved }
                state[ArenaIndexOfValue(l)] = x
                state[ArenaIndexOfValue(r)] = y
                state[at] = saved
                return
            }
        }
        Merge(dest)
        state[at] = saved
    }

    private func MergeSymbolicEdge(left: ValId, right: ValId, kind: ExprKind, truth: Bool,
        source: BlockId, dest: BlockId): Unit {
        let l = SymbolicIndex(left, source, ARENA_INVALID_ID)
        let r = SymbolicIndex(right, source, ARENA_INVALID_ID)
        let a = Number(left)
        let b = Number(right)
        if (l == r || a.width <= 1 || a.width != b.width || a.sign != b.sign) {
            Merge(dest)
            return
        }
        let pair = SymbolicPair(l, r)
        let previous = symbolic.get(pair) ?? ARENA_ORDER_UNKNOWN
        let mask = ArenaOrderMask(kind)
        let edge = if (truth) { mask } else { ARENA_ORDER_UNKNOWN ^ mask }
        let order = previous & (if (l < r) { edge } else { ArenaReverseOrder(edge) })
        if (order == 0) { return }
        symbolicValues[l] = true
        symbolicValues[r] = true
        symbolic[pair] = order
        // A successor can still use the original load after leaving this
        // block or overwriting its cell. Keep the guard on that SSA value as
        // well as the relation on the cell used by later reloads.
        let leftSnapshot = SnapshotIndex(left, source, ARENA_INVALID_ID)
        let rightSnapshot = SnapshotIndex(right, source, ARENA_INVALID_ID)
        if (leftSnapshot != l || rightSnapshot != r) {
            AssumeOrder(leftSnapshot, rightSnapshot, edge)
        }
        // On this edge `base + c <= other` also gives base < base + c and base < other,
        // and records exact difference gaps `lb + gap <= rb` for affine bounds (i + k < n, i < n - k).
        let relation = if (l < r) { order } else { ArenaReverseOrder(order) }
        if ((relation & ARENA_ORDER_GT) == 0) {
            AssumeStep(left, l, r, source)
            AssumeAffineGap(left, right, (relation & ARENA_ORDER_EQ) == 0, source)
        }
        if ((relation & ARENA_ORDER_LT) == 0) {
            AssumeStep(right, r, l, source)
            AssumeAffineGap(right, left, (relation & ARENA_ORDER_EQ) == 0, source)
        }
        Merge(dest)
        var undoGap = assumedGaps.size
        while (undoGap > 0) {
            undoGap--
            let (gapPair, beforeGap) = assumedGaps[undoGap]
            if (beforeGap == 0) { symbolicGap.remove(gapPair) } else { symbolicGap[gapPair] = beforeGap }
        }
        assumedGaps.clear()
        var undo = assumed.size
        while (undo > 0) {
            undo--
            let (assumedPair, before) = assumed[undo]
            if (before == ARENA_ORDER_UNKNOWN) { symbolic.remove(assumedPair) } else { symbolic[assumedPair] = before }
        }
        assumed.clear()
        if (previous == ARENA_ORDER_UNKNOWN) { symbolic.remove(pair) }
        else { symbolic[pair] = previous }
    }

    private func AssumeAffineGap(smaller: ValId, larger: ValId, strict: Bool, source: BlockId): Unit {
        let (lb, loff) = AffineOffset(smaller)
        let (rb, roff) = AffineOffset(larger)
        let gap = loff - roff + (if (strict) { 1i64 } else { 0i64 })
        if (gap <= 0 || gap > ARENA_MAX_SYMBOLIC_GAP) { return }
        let lIdx = SymbolicIndex(lb, source, ARENA_INVALID_ID)
        let rIdx = SymbolicIndex(rb, source, ARENA_INVALID_ID)
        if (lIdx != rIdx) {
            AssumeGap(lIdx, rIdx, UInt64(gap))
            AssumeOrder(lIdx, rIdx, ARENA_ORDER_LT)
        }
        let lSnap = SnapshotIndex(lb, source, ARENA_INVALID_ID)
        let rSnap = SnapshotIndex(rb, source, ARENA_INVALID_ID)
        if ((lSnap != lIdx || rSnap != rIdx) && lSnap != rSnap) {
            AssumeGap(lSnap, rSnap, UInt64(gap))
            AssumeOrder(lSnap, rSnap, ARENA_ORDER_LT)
        }
    }

    private func AssumeGap(a: Int64, b: Int64, gap: UInt64): Unit {
        if (a == b || gap == 0) { return }
        let pair = DirectedPair(a, b)
        let previous = symbolicGap.get(pair) ?? 0u64
        if (gap <= previous) { return }
        assumedGaps.add((pair, previous))
        symbolicValues[a] = true
        symbolicValues[b] = true
        symbolicGap[pair] = gap
    }

    private func AssumeStep(value: ValId, v: Int64, other: Int64, source: BlockId): Unit {
        let base = StepBase(value, false)
        if (base == ARENA_INVALID_ID) { return }
        let b = SymbolicIndex(base, source, ARENA_INVALID_ID)
        AssumeOrder(b, v, ARENA_ORDER_LT)
        AssumeOrder(b, other, ARENA_ORDER_LT)
    }

    private func AssumeOrder(a: Int64, b: Int64, relation: UInt8): Unit {
        if (a == b) { return }
        let pair = SymbolicPair(a, b)
        let previous = symbolic.get(pair) ?? ARENA_ORDER_UNKNOWN
        let order = previous & (if (a < b) { relation } else { ArenaReverseOrder(relation) })
        if (order == 0 || order == previous) { return }
        assumed.add((pair, previous))
        symbolicValues[a] = true
        symbolicValues[b] = true
        symbolic[pair] = order
    }
}
