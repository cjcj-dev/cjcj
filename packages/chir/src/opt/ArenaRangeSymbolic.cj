package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.OverflowStrategy

// Order relations have no fixed-width subtraction, so they also cover
// comparisons whose mathematical difference would overflow the operand type.
let ARENA_ORDER_LT: UInt8 = 1

let ARENA_ORDER_EQ: UInt8 = 2
let ARENA_ORDER_GT: UInt8 = 4
let ARENA_ORDER_UNKNOWN: UInt8 = 7

func ArenaOrderMask(kind: ExprKind): UInt8 {
    match (kind) {
        case ExprKind.LT => ARENA_ORDER_LT
        case ExprKind.LE => ARENA_ORDER_LT | ARENA_ORDER_EQ
        case ExprKind.GT => ARENA_ORDER_GT
        case ExprKind.GE => ARENA_ORDER_GT | ARENA_ORDER_EQ
        case ExprKind.EQUAL => ARENA_ORDER_EQ
        case _ => ARENA_ORDER_LT | ARENA_ORDER_GT
    }
}

func ArenaReverseOrder(mask: UInt8): UInt8 {
    return ((mask & ARENA_ORDER_LT) << 2) | (mask & ARENA_ORDER_EQ) | ((mask & ARENA_ORDER_GT) >> 2)
}

let ARENA_MAX_SYMBOLIC_GAP: Int64 = 1_000_000_000

// Cap transitive difference-bound graph lookups so queries stay O(1)-bounded even on huge functions.
private let ARENA_MAX_DIFF_BRIDGE_EDGES: Int64 = 64

extend ArenaRangeAnalysis {
    func SymbolicPair(left: Int64, right: Int64): UInt64 {
        return (UInt64(min(left, right)) << 32) | UInt64(max(left, right))
    }

    func DirectedPair(left: Int64, right: Int64): UInt64 {
        return (UInt64(left) << 32) | UInt64(right)
    }

    func ForgetSymbolic(index: Int64): Unit {
        if (!refine || !symbolicValues[index]) { return }
        if (!symbolic.isEmpty()) {
            for ((pair, _) in symbolic) {
                if ((pair >> 32) == UInt64(index) || (pair & UInt64(UInt32.Max)) == UInt64(index)) { expired.add(pair) }
            }
            for (pair in expired) { symbolic.remove(pair) }
            expired.clear()
        }
        if (!symbolicGap.isEmpty()) {
            for ((pair, _) in symbolicGap) {
                if ((pair >> 32) == UInt64(index) || (pair & UInt64(UInt32.Max)) == UInt64(index)) { expired.add(pair) }
            }
            for (pair in expired) { symbolicGap.remove(pair) }
            expired.clear()
        }
    }

    // Invalidate all symbolic facts involving mutable heap ArrayList.mySize
    // snapshots whenever an instruction may write heap memory.
    func ForgetArrayListSymbolic(): Unit {
        if (!refine) { return }
        if (!symbolic.isEmpty()) {
            for ((pair, _) in symbolic) {
                let lo = Int64(pair >> 32)
                let hi = Int64(pair & UInt64(UInt32.Max))
                if (arrayListSizes[lo] || arrayListSizes[hi]) { expired.add(pair) }
            }
            for (pair in expired) { symbolic.remove(pair) }
            expired.clear()
        }
        if (!symbolicGap.isEmpty()) {
            for ((pair, _) in symbolicGap) {
                let lo = Int64(pair >> 32)
                let hi = Int64(pair & UInt64(UInt32.Max))
                if (arrayListSizes[lo] || arrayListSizes[hi]) { expired.add(pair) }
            }
            for (pair in expired) { symbolicGap.remove(pair) }
            expired.clear()
        }
    }

    func SymbolicIndex(value: ValId, block: BlockId, until: ExprId): Int64 {
        let loaded = LoadedCell(value, block, until)
        return if (loaded >= 0) { loaded } else { SnapshotIndex(value, block, until) }
    }

    // Extract the by-value String receiver if `value` is `FIELD(str, length)`
    // (UInt32 byte length) and `str` is a stable snapshot in `block`.
    private func StringLengthFieldReceiver(value: ValId, block: BlockId): Int64 {
        let def = body.ReadValue(value).defExpr
        if (def == ARENA_INVALID_ID) { return -1 }
        match (methods[Int64(def)]) {
            case ArenaArrayMethod.StringLengthField =>
                let src = body.Operand(def, 0)
                let receiver = ArenaIndexOfValue(src)
                if (stringLengths[receiver] && !cells[receiver] &&
                    (ArenaValueTag(src) == ARENA_PARAMETER || body.ReadLink(def).parent == block)) {
                    return receiver
                }
            case _ => ()
        }
        return -1
    }

    func MayMutateHeap(e: ExprId, kind: ExprKind): Bool {
        return match (kind) {
            case ExprKind.STORE =>
                let dst = ArenaIndexOfValue(body.Operand(e, 1))
                !cells[dst] && !aggregateCells[dst]
            case ExprKind.STORE_ELEMENT_REF | ExprKind.STORE_ELEMENT_BY_NAME |
                ExprKind.INVOKE | ExprKind.TRY_INVOKE |
                ExprKind.INVOKESTATIC | ExprKind.TRY_INVOKESTATIC => true
            case ExprKind.APPLY | ExprKind.TRY_APPLY =>
                match (methods[Int64(e)]) {
                    case ArenaArrayMethod.Size | ArenaArrayMethod.StringSize |
                        ArenaArrayMethod.ArrayListSize => false
                    case _ => true
                }
            case ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC =>
                match (ArenaPayloadIntrinsic(body, e)) {
                    case IntrinsicKind.ARRAY_GET_UNCHECKED | IntrinsicKind.ARRAY_GET_REF_UNCHECKED |
                        IntrinsicKind.ARRAY_GET | IntrinsicKind.ARRAY_SIZE |
                        IntrinsicKind.VARRAY_GET => false
                    case _ => true
                }
            case _ => false
        }
    }

    // An SSA size survives a mutation, but no longer describes the receiver.
    // Check the path to the use even when rebuilding facts on a branch edge.
    private func CurrentListSize(def: ExprId, block: BlockId, until: ExprId): Bool {
        if (body.ReadLink(def).parent != block) { return false }
        var e = body.ReadLink(def).next
        while (e != until && e != ARENA_INVALID_ID) {
            if (MayMutateHeap(e, ArenaKind(body, e))) { return false }
            e = body.ReadLink(e).next
        }
        return e == until
    }

    func SnapshotIndex(value: ValId, block: BlockId, until: ExprId): Int64 {
        let index = ArenaIndexOfValue(value)
        let def = body.ReadValue(value).defExpr
        if (def == ARENA_INVALID_ID || numbers[index].kind != 4) { return index }
        match (methods[Int64(def)]) {
            case ArenaArrayMethod.Size =>
                if (body.FirstSuccessor(def) != 2) { return index }
                let src = body.Operand(def, 1)
                let receiver = ArenaIndexOfValue(src)
                if (!arrayLengths[receiver] || cells[receiver] ||
                    (ArenaValueTag(src) != ARENA_PARAMETER && body.ReadLink(def).parent != block)) { return index }
                return receiver
            case ArenaArrayMethod.SizeField =>
                let src = body.Operand(def, 0)
                let receiver = ArenaIndexOfValue(src)
                if (!arrayLengths[receiver] || cells[receiver] ||
                    (ArenaValueTag(src) != ARENA_PARAMETER && body.ReadLink(def).parent != block)) { return index }
                return receiver
            case ArenaArrayMethod.StringSize =>
                if (body.FirstSuccessor(def) != 2) { return index }
                let src = body.Operand(def, 1)
                let receiver = ArenaIndexOfValue(src)
                if (!stringLengths[receiver] || cells[receiver] ||
                    (ArenaValueTag(src) != ARENA_PARAMETER && body.ReadLink(def).parent != block)) { return index }
                return receiver
            case ArenaArrayMethod.ArrayListSize =>
                if (body.FirstSuccessor(def) != 2) { return index }
                let src = body.Operand(def, 1)
                let receiver = ArenaIndexOfValue(src)
                if (!arrayListSizes[receiver] || cells[receiver] ||
                    !CurrentListSize(def, block, until)) { return index }
                return receiver
            case _ => ()
        }
        let kind = ArenaKind(body, def)
        if (kind == ExprKind.NUMERIC_CAST && body.FirstSuccessor(def) >= 1) {
            let receiver = StringLengthFieldReceiver(body.Operand(def, 0), block)
            if (receiver >= 0) { return receiver }
        }
        if (kind == ExprKind.LOAD && body.FirstSuccessor(def) >= 1) {
            let ptr = body.Operand(def, 0)
            let ptrDef = body.ReadValue(ptr).defExpr
            if (ptrDef != ARENA_INVALID_ID) {
                match (methods[Int64(ptrDef)]) {
                    case ArenaArrayMethod.ArrayListSizeAddr =>
                        let src = body.Operand(ptrDef, 0)
                        let receiver = ArenaIndexOfValue(src)
                        if (arrayListSizes[receiver] && !cells[receiver] && body.ReadLink(ptrDef).parent == block &&
                            CurrentListSize(def, block, until)) { return receiver }
                    case _ => ()
                }
            }
        }
        return index
    }

    // A LOAD of a private scalar cell names the cell's content while no write
    // to that cell runs between the load and `until` (block end if invalid).
    // STORE forgets every relation of the cell, so relations keyed on the
    // cell then hold for the loaded value. This carries a loop guard on one
    // load of an induction cell to the reloads in the guarded body.
    func LoadedCell(value: ValId, block: BlockId, until: ExprId): Int64 {
        if (!refine) { return -1 }
        let def = body.ReadValue(value).defExpr
        if (def == ARENA_INVALID_ID || ArenaKind(body, def) != ExprKind.LOAD ||
            body.ReadLink(def).parent != block) { return -1 }
        let ptr = body.Operand(def, 0)
        let cell = ArenaIndexOfValue(ptr)
        if (!cells[cell] || arrayLengths[cell] || numbers[cell].width <= 1 ||
            numbers[cell].kind != numbers[ArenaIndexOfValue(value)].kind) { return -1 }
        var e = body.ReadLink(def).next
        while (e != ARENA_INVALID_ID && e != until) {
            let k = ArenaKind(body, e)
            if ((k == ExprKind.STORE && body.Operand(e, 1) == ptr) || ((k == ExprKind.APPLY ||
                k == ExprKind.TRY_APPLY) && body.FirstSuccessor(e) >= 2 && body.Operand(e, 1) == ptr)) { return -1 }
            e = body.ReadLink(e).next
        }
        return cell
    }

    private func DirectOrder(l: Int64, r: Int64): UInt8 {
        if (l == r) { return ARENA_ORDER_EQ }
        let stored = symbolic.get(SymbolicPair(l, r)) ?? ARENA_ORDER_UNKNOWN
        return if (l < r) { stored } else { ArenaReverseOrder(stored) }
    }

    // Bounded 2-hop transitive order closure (`l op m` && `m op r`) over matching
    // integer widths and signedness. Handles common bounds idioms such as
    // `i < limit && limit <= arr.size => i < arr.size` without bloating per-block state.
    private func TransitiveOrder(l: Int64, r: Int64): UInt8 {
        var order = DirectOrder(l, r)
        if (order != ARENA_ORDER_UNKNOWN || symbolic.isEmpty() || symbolic.size > ARENA_MAX_DIFF_BRIDGE_EDGES) {
            return order
        }
        let nl = numbers[l]
        let nr = numbers[r]
        if (nl.width <= 1 || nl.width != nr.width || nl.sign != nr.sign) { return order }
        for ((pair, stored) in symbolic) {
            let a = Int64(pair >> 32)
            let b = Int64(pair & UInt64(UInt32.Max))
            if (a != l && b != l) { continue }
            let m = if (a == l) { b } else { a }
            if (m == r) { continue }
            let nm = numbers[m]
            if (nm.width != nl.width || nm.sign != nl.sign) { continue }
            let lm = if (a == l) { stored } else { ArenaReverseOrder(stored) }
            let mr = DirectOrder(m, r)
            if (mr == ARENA_ORDER_UNKNOWN) { continue }
            if (lm == ARENA_ORDER_EQ) {
                order &= mr
            } else if (mr == ARENA_ORDER_EQ) {
                order &= lm
            } else if ((lm & ARENA_ORDER_GT) == 0 && (mr & ARENA_ORDER_GT) == 0) {
                order &= if (lm == ARENA_ORDER_LT || mr == ARENA_ORDER_LT) {
                    ARENA_ORDER_LT
                } else {
                    ARENA_ORDER_LT | ARENA_ORDER_EQ
                }
            } else if ((lm & ARENA_ORDER_LT) == 0 && (mr & ARENA_ORDER_LT) == 0) {
                order &= if (lm == ARENA_ORDER_GT || mr == ARENA_ORDER_GT) {
                    ARENA_ORDER_GT
                } else {
                    ARENA_ORDER_GT | ARENA_ORDER_EQ
                }
            }
            if (order == ARENA_ORDER_LT || order == ARENA_ORDER_GT || order == ARENA_ORDER_EQ) { break }
        }
        return order
    }

    // Bounded 2-hop difference-bound query returning the strongest known `g > 0`
    // such that `a + g <= b` over exact integers of matching width and signedness.
    private func QuerySymbolicGap(a: Int64, b: Int64): UInt64 {
        if (a == b) { return 0u64 }
        var best = symbolicGap.get(DirectedPair(a, b)) ?? 0u64
        let directOrd = DirectOrder(a, b)
        if (directOrd == ARENA_ORDER_LT && best < 1) { best = 1u64 }
        if (symbolicGap.size + symbolic.size > ARENA_MAX_DIFF_BRIDGE_EDGES) { return best }
        let na = numbers[a]
        let nb = numbers[b]
        if (na.width <= 1 || na.width != nb.width || na.sign != nb.sign) { return best }
        let cap = UInt64(ARENA_MAX_SYMBOLIC_GAP)
        for ((pair, g1) in symbolicGap) {
            if (Int64(pair >> 32) != a) { continue }
            let m = Int64(pair & UInt64(UInt32.Max))
            if (m == b || numbers[m].width != na.width || numbers[m].sign != na.sign) { continue }
            let g2 = symbolicGap.get(DirectedPair(m, b)) ?? 0u64
            if (g2 > 0) {
                let sum = if (g1 >= cap || g2 >= cap - g1) { cap } else { g1 + g2 }
                if (sum > best) { best = sum }
            } else {
                let mr = DirectOrder(m, b)
                if (mr == ARENA_ORDER_LT) {
                    let sum = if (g1 >= cap) { cap } else { g1 + 1u64 }
                    if (sum > best) { best = sum }
                } else if ((mr & ARENA_ORDER_GT) == 0 && g1 > best) {
                    best = g1
                }
            }
        }
        for ((pair, stored) in symbolic) {
            let x = Int64(pair >> 32)
            let y = Int64(pair & UInt64(UInt32.Max))
            if (x != a && y != a) { continue }
            let m = if (x == a) { y } else { x }
            if (m == b || numbers[m].width != na.width || numbers[m].sign != na.sign) { continue }
            let am = if (x == a) { stored } else { ArenaReverseOrder(stored) }
            if ((am & ARENA_ORDER_GT) != 0) { continue }
            let g2 = symbolicGap.get(DirectedPair(m, b)) ?? 0u64
            if (g2 > 0) {
                let extra = if (am == ARENA_ORDER_LT) { 1u64 } else { 0u64 }
                let sum = if (g2 >= cap || extra >= cap - g2) { cap } else { g2 + extra }
                if (sum > best) { best = sum }
            }
        }
        return best
    }

    private func CompareFromSymbolic(kind: ExprKind, l: Int64, r: Int64): ArenaInterval {
        let order = TransitiveOrder(l, r)
        let possible = order & ArenaOrderMask(kind)
        if (possible == 0) { return ArenaInterval(0, 0) }
        if (possible == order) { return ArenaInterval(1, 1) }
        return ArenaInterval(0, 1)
    }

    private func SignedSource(value: ValId, block: BlockId, until: ExprId): Option<Int64> {
        let to = Number(value)
        if (to.width <= 1 || to.sign != 0) { return None }
        let def = body.ReadValue(value).defExpr
        if (def == ARENA_INVALID_ID || ArenaKind(body, def) != ExprKind.NUMERIC_CAST ||
            body.ReadLink(def).parent != block) { return None }
        let src = body.Operand(def, 0)
        // UInt64(str.length) zero-extends UInt32 byte length, matching Int64(str.length).
        if (to.width == 64) {
            let strReceiver = StringLengthFieldReceiver(src, block)
            if (strReceiver >= 0) { return Some(strReceiver) }
        }
        let from = Number(src)
        if (from.sign == 0 || from.width != to.width) { return None }
        let index = SymbolicIndex(src, block, until)
        let bounds = RangeWithSymbolicBounds(index)
        if (max(Range(src).lo, bounds.lo) < from.sign) {
            // A nonnegative base plus a positive step that did not overflow stays nonnegative.
            let base = StepBase(src, false)
            if (base == ARENA_INVALID_ID ||
                max(Range(base).lo, RangeWithSymbolicBounds(SymbolicIndex(base, block, until)).lo) < from.sign) { return None }
        }
        return Some(index)
    }

    // Inlined slices can split the offset between the cursor advance and
    // the access. Each step must independently prove exact arithmetic.
    // Bound the walk and keep the result within the symbolic gap budget.
    func AffineOffset(value: ValId): (ValId, Int64) {
        var (base, offset) = AffineStep(value)
        if (base == value) { return (value, 0) }
        for (_ in 0..3) {
            let (next, delta) = AffineStep(base)
            if (next == base || offset + delta > ARENA_MAX_SYMBOLIC_GAP ||
                offset + delta < -ARENA_MAX_SYMBOLIC_GAP) { break }
            base = next
            offset += delta
        }
        return (base, offset)
    }

    private func AffineStep(value: ValId): (ValId, Int64) {
        let def = body.ReadValue(value).defExpr
        if (def == ARENA_INVALID_ID || body.FirstSuccessor(def) != 2 ||
            ArenaOverflow(body, def) != OverflowStrategy.THROWING) { return (value, 0) }
        let kind = ArenaKind(body, def)
        if (kind != ExprKind.ADD && kind != ExprKind.SUB) { return (value, 0) }
        let num = Number(value)
        if (num.width <= 1) { return (value, 0) }
        let op0 = body.Operand(def, 0)
        let op1 = body.Operand(def, 1)
        let r1 = Range(op1)
        if (r1.Single() && r1.lo >= num.sign) {
            let c = r1.lo - num.sign
            let from = Number(op0)
            if (c <= UInt64(ARENA_MAX_SYMBOLIC_GAP) && from.width == num.width && from.sign == num.sign) {
                return (op0, if (kind == ExprKind.ADD) { Int64(c) } else { -Int64(c) })
            }
        }
        if (kind == ExprKind.ADD) {
            let r0 = Range(op0)
            if (r0.Single() && r0.lo >= num.sign) {
                let c = r0.lo - num.sign
                let from = Number(op1)
                if (c <= UInt64(ARENA_MAX_SYMBOLIC_GAP) && from.width == num.width && from.sign == num.sign) {
                    return (op1, Int64(c))
                }
            }
        }
        return (value, 0)
    }

    // `value = base + c` for a positive literal c. A THROWING add that produced
    // a value did not overflow, so base < value holds on the integers.
    func StepBase(value: ValId, one: Bool): ValId {
        let (base, offset) = AffineOffset(value)
        if (base == value || offset <= 0 || (one && offset != 1)) { return ARENA_INVALID_ID }
        return base
    }

    // Query recorded difference gaps `a + g <= b` for affine operands
    // `(lb + loff) <kind> (rb + roff)`.
    private func GapCompare(kind: ExprKind, left: ValId, right: ValId, block: BlockId, until: ExprId): ArenaInterval {
        let (lb, loff) = AffineOffset(left)
        let (rb, roff) = AffineOffset(right)
        let li = SymbolicIndex(lb, block, until)
        let ri = SymbolicIndex(rb, block, until)
        var order = ARENA_ORDER_UNKNOWN
        if (li == ri) {
            order = if (loff < roff) { ARENA_ORDER_LT }
                else if (loff > roff) { ARENA_ORDER_GT }
                else { ARENA_ORDER_EQ }
        } else {
            let fwd = QuerySymbolicGap(li, ri)
            if (fwd > 0) {
                let diff = Int64(fwd) + roff - loff
                if (diff >= 1) { order = ARENA_ORDER_LT }
                else if (diff == 0) { order = ARENA_ORDER_LT | ARENA_ORDER_EQ }
            }
            if (order == ARENA_ORDER_UNKNOWN) {
                let rev = QuerySymbolicGap(ri, li)
                if (rev > 0) {
                    let diff = Int64(rev) + loff - roff
                    if (diff >= 1) { order = ARENA_ORDER_GT }
                    else if (diff == 0) { order = ARENA_ORDER_GT | ARENA_ORDER_EQ }
                }
            }
        }
        if (order == ARENA_ORDER_UNKNOWN) { return ArenaInterval(0, 1) }
        let possible = order & ArenaOrderMask(kind)
        if (possible == 0) { return ArenaInterval(0, 0) }
        if (possible == order) { return ArenaInterval(1, 1) }
        return ArenaInterval(0, 1)
    }

    // base + 1 < r follows from base < x and x < r for any x.
    private func StepLess(value: ValId, r: Int64, block: BlockId, until: ExprId): Bool {
        let base = StepBase(value, true)
        if (base == ARENA_INVALID_ID) { return false }
        let b = SymbolicIndex(base, block, until)
        if (b == r) { return false }
        for ((pair, order) in symbolic) {
            let lo = Int64(pair >> 32)
            let hi = Int64(pair & UInt64(UInt32.Max))
            if (lo != b && hi != b) { continue }
            let x = if (lo == b) { hi } else { lo }
            let below = if (lo == b) { order } else { ArenaReverseOrder(order) }
            if (below != ARENA_ORDER_LT || x == r) { continue }
            let stored = symbolic.get(SymbolicPair(x, r)) ?? ARENA_ORDER_UNKNOWN
            if ((if (x < r) { stored } else { ArenaReverseOrder(stored) }) == ARENA_ORDER_LT) { return true }
        }
        return false
    }

    private func StepCompare(kind: ExprKind, left: ValId, right: ValId, block: BlockId, until: ExprId): ArenaInterval {
        let gapResult = GapCompare(kind, left, right, block, until)
        if (gapResult.Single()) { return gapResult }
        let order = if (StepLess(left, SymbolicIndex(right, block, until), block, until)) { ARENA_ORDER_LT }
            else if (StepLess(right, SymbolicIndex(left, block, until), block, until)) { ARENA_ORDER_GT }
            else { return ArenaInterval(0, 1) }
        return if ((order & ArenaOrderMask(kind)) == 0) { ArenaInterval(0, 0) } else { ArenaInterval(1, 1) }
    }

    func Compare(kind: ExprKind, left: ValId, right: ValId, block: BlockId, until: ExprId): ArenaInterval {
        let range = CompareBounds(kind, Range(left), Range(right), left == right)
        if (range.Single() || (symbolic.isEmpty() && symbolicGap.isEmpty())) { return range }
        let direct = CompareFromSymbolic(kind, SymbolicIndex(left, block, until), SymbolicIndex(right, block, until))
        if (direct.Single()) { return direct }
        let stepped = StepCompare(kind, left, right, block, until)
        if (stepped.Single()) { return stepped }
        // Inlined Array/String subscript checks compare unsigned casts. Casting
        // equally wide nonnegative signed operands (or UInt32 String.length) preserves order.
        if (let Some(l) <- SignedSource(left, block, until)) {
            if (let Some(r) <- SignedSource(right, block, until)) {
                let signed = CompareFromSymbolic(kind, l, r)
                if (signed.Single()) { return signed }
                let ls = body.Operand(body.ReadValue(left).defExpr, 0)
                let rs = body.Operand(body.ReadValue(right).defExpr, 0)
                let (lb, loff) = AffineOffset(ls)
                let (rb, roff) = AffineOffset(rs)
                let li = SymbolicIndex(lb, block, until)
                let ri = if (StringLengthFieldReceiver(rs, block) >= 0) { r } else { SymbolicIndex(rb, block, until) }
                let fwd = QuerySymbolicGap(li, ri)
                if (fwd > 0) {
                    let diff = Int64(fwd) + roff - loff
                    if (diff >= 1) {
                        let possible = ARENA_ORDER_LT & ArenaOrderMask(kind)
                        if (possible == 0) { return ArenaInterval(0, 0) }
                        if (possible == ARENA_ORDER_LT) { return ArenaInterval(1, 1) }
                    }
                }
                return StepCompare(kind, ls, rs, block, until)
            }
        }
        return range
    }

    func RangeWithSymbolicBounds(i: Int64): ArenaInterval {
        var result = state[i]
        if (!refine || !symbolicValues[i]) { return result }
        for ((pair, order) in symbolic) {
            let left = Int64(pair >> 32)
            let right = Int64(pair & UInt64(UInt32.Max))
            if (i != left && i != right) { continue }
            let (other, relation) = if (i == left) { (state[right], order) }
                else { (state[left], ArenaReverseOrder(order)) }
            // A strict bound at a rank endpoint is infeasible. Leave the
            // numeric fact unchanged if independent projections disagree.
            var lo = result.lo
            var hi = result.hi
            if ((relation & ARENA_ORDER_LT) == 0) {
                if (relation == ARENA_ORDER_GT && other.lo == numbers[i].mask) { continue }
                lo = max(lo, other.lo + (if (relation == ARENA_ORDER_GT) { 1u64 } else { 0u64 }))
            }
            if ((relation & ARENA_ORDER_GT) == 0) {
                if (relation == ARENA_ORDER_LT && other.hi == 0) { continue }
                hi = min(hi, other.hi - (if (relation == ARENA_ORDER_LT) { 1u64 } else { 0u64 }))
            }
            if (lo <= hi) { result = ArenaInterval(lo, hi, result.possibleBits) }
        }
        for ((pair, gap) in symbolicGap) {
            let left = Int64(pair >> 32)
            let right = Int64(pair & UInt64(UInt32.Max))
            if (i != left && i != right) { continue }
            if (numbers[left].width != numbers[right].width || numbers[left].sign != numbers[right].sign) { continue }
            var lo = result.lo
            var hi = result.hi
            if (i == left) {
                let otherHi = state[right].hi
                if (otherHi < gap) { continue }
                hi = min(hi, otherHi - gap)
            } else {
                let otherLo = state[left].lo
                if (otherLo > numbers[i].mask - gap) { continue }
                lo = max(lo, otherLo + gap)
            }
            if (lo <= hi) { result = ArenaInterval(lo, hi, result.possibleBits) }
        }
        return result
    }

    // Refine an operand's range with both its own symbolic/gap bounds and (when
    // it is an unclobbered load of a private cell) its owning cell's symbolic/gap bounds.
    internal func RefinedRange(value: ValId, block: BlockId, until: ExprId): ArenaInterval {
        let baseIdx = ArenaIndexOfValue(value)
        var res = RangeWithSymbolicBounds(baseIdx)
        if (!refine) { return res }
        let symIdx = SymbolicIndex(value, block, until)
        if (symIdx != baseIdx && !arrayLengths[symIdx] && !stringLengths[symIdx] && !arrayListSizes[symIdx] &&
            numbers[symIdx].kind == numbers[baseIdx].kind) {
            let symRange = RangeWithSymbolicBounds(symIdx)
            let lo = max(res.lo, symRange.lo)
            let hi = min(res.hi, symRange.hi)
            if (lo <= hi) { res = ArenaInterval(lo, hi, res.possibleBits & symRange.possibleBits) }
        }
        return res
    }

    func ArrayAccessLength(e: ExprId): Option<UInt64> {
        match (methods[Int64(e)]) {
            case ArenaArrayMethod.Access =>
                if (body.FirstSuccessor(e) >= 3) {
                    let cell = body.Operand(e, 1)
                    let i = ArenaIndexOfValue(cell)
                    let length = Range(cell)
                    if (arrayLengths[i] && length.Single() && length.lo >= numbers[i].sign) {
                        return Some(numbers[i].Bits(length.lo))
                    }
                }
            case _ => ()
        }
        return None
    }
}
