package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.OverflowStrategy

extend ArenaRangeAnalysis {
    func VArrayTarget(e: ExprId, outOfBounds!: (ArenaNumber, ArenaInterval, UInt64, UInt32) -> Unit = { _, _, _, _ => }): UInt32 {
        ArenaVArrayTarget(body, e, { index, length, dimension =>
            let num = Number(index)
            let range = RangeWithSymbolicBounds(ArenaIndexOfValue(index))
            let target = num.IndexTarget(range, length)
            if (target == 1) { outOfBounds(num, range, length, dimension) }
            target
        })
    }

    // Mirrors cangjie_compiler ValueAnalysis.h:935-952,1476-1494 (PropagateWithoutChildren):
    // track direct tuple/enum aggregate children (path length 1), not nested aggregates.
    func EvaluateAgg(e: ExprId, kind: ExprKind): ArenaAggFact {
        if (kind == ExprKind.TUPLE) { return ArenaAggFact.TupleExpr(e) }
        if (body.FirstSuccessor(e) == 0) { return ArenaAggFact.Empty }
        let left = body.Operand(e, 0)
        if (kind == ExprKind.LOAD) {
            if (ArenaValueTag(left) == ARENA_GLOBAL) {
                if (let Some(table) <- globalConsts) {
                    let g = body.ReadValue(left).meta
                    if (let Some(gc) <- table.get(g)) {
                        match (gc) {
                            case ArenaGlobalConst.Aggregate(_) => return ArenaAggFact.Global(g, 0u64, gc)
                            case _ => ()
                        }
                    }
                }
                return ArenaAggFact.Empty
            }
            let idx = ArenaIndexOfValue(left)
            if (aggregateCells[idx]) { return aggState[idx] }
            return ArenaAggFact.Empty
        }
        return ArenaAggFact.Empty
    }

    private func ResolveFieldScalar(e: ExprId, base: ValId, num: ArenaNumber): ArenaInterval {
        let path = body.Payload(e)
        if (path.len != 1) { return num.Top() }
        let idx = body.WordAt(path, 0)
        match (aggState[ArenaIndexOfValue(base)]) {
            case ArenaAggFact.TupleExpr(te) =>
                if (idx >= UInt64(body.FirstSuccessor(te))) { return num.Top() }
                let elem = body.Operand(te, UInt32(idx))
                let elemIdx = ArenaIndexOfValue(elem)
                if (!arrayLengths[elemIdx] && !stringLengths[elemIdx] && !arrayListSizes[elemIdx] && Number(elem).kind == num.kind) { return state[elemIdx] }
                return num.Top()
            case ArenaAggFact.Global(_, _, ArenaGlobalConst.Aggregate(elems)) =>
                if (idx >= UInt64(elems.size)) { return num.Top() }
                match (elems[Int64(idx)]) {
                    case Some(ArenaGlobalConst.Scalar(sk, iv)) =>
                        if (sk == num.kind) { return iv }
                        return num.Top()
                    case _ => return num.Top()
                }
            case _ => return num.Top()
        }
    }

    func Evaluate(e: ExprId, kind: ExprKind, num: ArenaNumber): ArenaInterval {
        let n = body.FirstSuccessor(e)
        if ((!num.IsFloat() && num.width == 0) || n == 0) { return num.Top() }
        let left = body.Operand(e, 0)
        let x = Range(left)
        match (methods[Int64(e)]) {
            case ArenaArrayMethod.SizeField => return if (arrayLengths[ArenaIndexOfValue(left)]) { x } else { num.Top() }
            case ArenaArrayMethod.Size =>
                if (n == 2 && arrayLengths[ArenaIndexOfValue(body.Operand(e, 1))]) { return Range(body.Operand(e, 1)) }
            case ArenaArrayMethod.StringSize =>
                if (n == 2 && stringLengths[ArenaIndexOfValue(body.Operand(e, 1))]) { return Range(body.Operand(e, 1)) }
            case ArenaArrayMethod.Slice =>
                if (n == 4 && Number(body.Operand(e, 3)).kind == 4) { return Range(body.Operand(e, 3)) }
            case _ => ()
        }
        let resIdx = ArenaIndexOfValue(body.ReadExpr(e).result)
        if (kind == ExprKind.CONSTANT && (arrayLengths[resIdx] || stringLengths[resIdx] || arrayListSizes[resIdx])) { return num.Top() }
        if (kind == ExprKind.CONSTANT || (kind == ExprKind.LOAD && cells[ArenaIndexOfValue(left)])) { return x }
        if (kind == ExprKind.LOAD && ArenaValueTag(left) == ARENA_GLOBAL &&
            !arrayLengths[resIdx] && !stringLengths[resIdx] && !arrayListSizes[resIdx]) {
            if (let Some(table) <- globalConsts) {
                if (let Some(ArenaGlobalConst.Scalar(sk, iv)) <- table.get(body.ReadValue(left).meta)) {
                    if (sk == num.kind) { return iv }
                }
            }
            return num.Top()
        }
        if (kind == ExprKind.FIELD && !arrayLengths[resIdx] && !stringLengths[resIdx] && !arrayListSizes[resIdx]) {
            return ResolveFieldScalar(e, left, num)
        }
        let right = if (n > 1) { body.Operand(e, 1) } else { left }
        let y = Range(right)
        let lhsNum = Number(left)
        if (num.IsFloat()) {
            if (!x.Single() || !y.Single()) { return num.Top() }
            let a = Float64.fromBits(x.lo)
            let b = Float64.fromBits(y.lo)
            let value = match (kind) {
                case ExprKind.ADD => a + b
                case ExprKind.SUB => a - b
                case ExprKind.MUL => a * b
                case ExprKind.DIV => a / b
                case ExprKind.NEG => -a
                case ExprKind.NUMERIC_CAST =>
                    if (lhsNum.IsFloat()) { a } else if (lhsNum.width > 1) {
                        let bits = lhsNum.Bits(x.lo)
                        let v = if (lhsNum.sign != 0) { Float64(BCHIRCellFromUInt64(bits)) } else { Float64(bits) }
                        // Narrow only when the intermediate integer conversion is exact.
                        if (num.kind != 13 && (v >= 9007199254740992.0 || v <= -9007199254740992.0)) { return num.Top() }
                        v
                    } else { return num.Top() }
                case _ => return num.Top()
            }
            if (((value.toBits() >> 52) & 0x7ff) == 0x7ff) { return num.Top() }
            let bits = CutOffHighBits(value, ArenaWireTypeKind(num.kind)).toBits()
            return ArenaInterval(bits, bits)
        }
        // Float facts carry exact IEEE values only. A join with different bits
        // is unknown, including when both outcomes come from the same operand.
        if (ArenaCompare(kind) && n == 2 && lhsNum.IsFloat()) {
            if (!x.Single() || !y.Single()) { return num.Top() }
            let a = Float64.fromBits(x.lo)
            let b = Float64.fromBits(y.lo)
            let truth = match (kind) {
                case ExprKind.LT => a < b
                case ExprKind.LE => a <= b
                case ExprKind.GT => a > b
                case ExprKind.GE => a >= b
                case ExprKind.EQUAL => a == b
                case _ => a != b
            }
            let bit = if (truth) { 1u64 } else { 0u64 }
            return ArenaInterval(bit, bit)
        }
        if (ArenaCompare(kind) && n == 2 && (lhsNum.kind == 16 || (left == right &&
            lhsNum.kind != 0 && (lhsNum.kind < 11 || lhsNum.kind > 13)))) {
            return CompareBounds(kind, ArenaInterval(0, 0), ArenaInterval(0, 0), true)
        }
        if (ArenaCompare(kind) && lhsNum.width != 0 && n == 2) {
            if (!refine && left != right && (!x.Single() || !y.Single())) { return num.Top() }
            return Compare(kind, left, right, body.ReadLink(e).parent, e)
        }
        if (kind == ExprKind.NOT && num.kind == 15) { return ArenaInterval(1 - x.hi, 1 - x.lo) }
        if (num.kind == 15 && kind == ExprKind.AND) { return ArenaInterval(x.lo & y.lo, x.hi & y.hi) }
        if (num.kind == 15 && kind == ExprKind.OR) { return ArenaInterval(x.lo | y.lo, x.hi | y.hi) }
        let op = PlainExprKind(kind)
        if (kind == ExprKind.NUMERIC_CAST || kind == ExprKind.TRY_NUMERIC_CAST) {
            if (refine && kind == ExprKind.NUMERIC_CAST && x.Single() && lhsNum.IsFloat() && num.width > 1) {
                let value = Float64.fromBits(x.lo)
                let half = Float64(1u64 << (num.width - 1))
                let (lo, end) = if (num.sign != 0) { (-half, half) } else { (0.0, 2.0 * half) }
                if (value >= lo && value < end) {
                    let bits = if (num.sign != 0) { BCHIRUInt64FromCell(Int64(value)) } else { UInt64(value) }
                    let rank = num.Rank(bits)
                    return ArenaInterval(rank, rank)
                }
            }
            if (lhsNum.width > 1 && num.width > 1) {
                let strategy = ArenaOverflow(body, e)
                let low = lhsNum.Cast(x.lo, num, strategy)
                if (x.Single()) {
                    if (!low.isOverflow || strategy == OverflowStrategy.WRAPPING || strategy == OverflowStrategy.SATURATING) {
                        let rank = num.Rank(BCHIRUInt64FromCell(low.value))
                        return ArenaInterval(rank, rank)
                    }
                } else if (refine && !low.isOverflow) {
                    // Exact casts preserve order over the whole interval when
                    // both endpoints fit, including signed and unsigned changes.
                    let high = lhsNum.Cast(x.hi, num, strategy)
                    if (!high.isOverflow) {
                        return ArenaInterval(num.Rank(BCHIRUInt64FromCell(low.value)),
                            num.Rank(BCHIRUInt64FromCell(high.value)))
                    }
                }
            }
            return num.Top()
        }
        if (op == ExprKind.BITNOT) {
            return ArenaInterval(num.mask - x.hi, num.mask - x.lo)
        }
        if (refine && op == ExprKind.BITAND && num.width > 1 && lhsNum.kind == num.kind &&
            Number(right).kind == num.kind && !(x.Single() && y.Single())) {
            // Keep the bit mask through joins, e.g. when a reduction merges
            // its initial value with zero on the backedge.
            return num.FromPossibleBits(num.PossibleBits(x) & num.PossibleBits(y))
        }
        if (refine && (op == ExprKind.BITOR || op == ExprKind.BITXOR) && num.width > 1 &&
            lhsNum.kind == num.kind && Number(right).kind == num.kind && !(x.Single() && y.Single())) {
            let bits = num.FromPossibleBits(num.PossibleBits(x) | num.PossibleBits(y))
            if (op == ExprKind.BITOR && x.lo >= num.sign && y.lo >= num.sign) {
                let lo = max(bits.lo, max(x.lo, y.lo))
                if (lo <= bits.hi) { return ArenaInterval(lo, bits.hi, bits.possibleBits) }
            }
            return bits
        }
        if ((op == ExprKind.LSHIFT || op == ExprKind.RSHIFT) && lhsNum.kind == num.kind &&
            num.width > 1 && y.Single() && (refine || x.Single())) {
            let amount = Number(right).Bits(y.lo)
            if (amount >= num.width) { return num.Top() }
            if (op == ExprKind.RSHIFT) {
                // Arithmetic and logical right shifts preserve order in their respective types.
                return ArenaInterval(num.ShiftRight(x.lo, amount), num.ShiftRight(x.hi, amount))
            }
            if (x.Single()) {
                let rank = num.Rank(num.Bits(x.lo) << amount)
                return ArenaInterval(rank, rank)
            }
            // Left shift may discard high bits or set the sign bit. Shift the
            // bit mask so the interval remains valid across signed wraparound.
            return num.FromPossibleBits(num.PossibleBits(x) << amount)
        }
        if (op == ExprKind.BITAND || op == ExprKind.BITOR || op == ExprKind.BITXOR ||
            op == ExprKind.LSHIFT || op == ExprKind.RSHIFT || op == ExprKind.EXP) {
            if (op == ExprKind.EXP && lhsNum.kind == UInt8(TypeKindIndex(TypeKind.TYPE_INT64)) &&
                Number(right).width > 1 && Number(right).sign == 0) {
                if ((y.Single() && y.lo == 0) || (x.Single() && lhsNum.Bits(x.lo) == 1)) {
                    let one = num.Rank(1)
                    return ArenaInterval(one, one)
                }
                if (x.Single() && lhsNum.Bits(x.lo) == 0 && y.lo > 0) {
                    return ArenaInterval(num.sign, num.sign)
                }
            }
            if (!x.Single() || !y.Single() || lhsNum.width < 2) { return num.Top() }
            let rhs = Number(right)
            let a = lhsNum.Bits(x.lo)
            let b = rhs.Bits(y.lo)
            let bits = match (op) {
                case ExprKind.BITAND => a & b
                case ExprKind.BITOR => a | b
                case ExprKind.BITXOR => a ^ b
                case ExprKind.LSHIFT | ExprKind.RSHIFT => return num.Top()
                case _ =>
                    if (lhsNum.kind != UInt8(TypeKindIndex(TypeKind.TYPE_INT64)) || rhs.sign != 0) { return num.Top() }
                    let strategy = ArenaOverflow(body, e)
                    let exp = OverflowChecker.IsExpOverflow(BCHIRCellFromUInt64(a), b, strategy)
                    if (exp.isOverflow && strategy != OverflowStrategy.WRAPPING && strategy != OverflowStrategy.SATURATING) {
                        return num.Top()
                    }
                    BCHIRUInt64FromCell(exp.value)
            }
            let rank = num.Rank(bits)
            return ArenaInterval(rank, rank)
        }
        if (!ArenaArith(op) || num.kind == 15) { return num.Top() }
        let zero = ArenaInterval(num.sign, num.sign)
        if ((op == ExprKind.MUL && ((x.Single() && x.lo == num.sign) || (y.Single() && y.lo == num.sign))) ||
            (op == ExprKind.MOD && y.Single() && num.Bits(y.lo) == 1)) { return zero }
        if ((op == ExprKind.DIV || op == ExprKind.MOD) && y.lo <= num.sign && y.hi >= num.sign) { return num.Top() }
        let point = x.Single() && y.Single()
        if (!point && refine && op == ExprKind.MUL) { return ProductBounds(num, x, y) }
        if (!point && refine && (op == ExprKind.DIV || op == ExprKind.MOD)) {
            return DivRemBounds(num, op, x, y)
        }
        if (!point && (!refine || (op != ExprKind.ADD && op != ExprKind.SUB))) { return num.Top() }
        let strategy = ArenaOverflow(body, e)
        let low = ArenaArithmeticPoint(num, op, x.lo, if (op == ExprKind.SUB) { y.hi } else { y.lo }, strategy)
        let high = ArenaArithmeticPoint(num, op, x.hi, if (op == ExprKind.SUB) { y.lo } else { y.hi }, strategy)
        if ((low.isOverflow || high.isOverflow) && (!point || (strategy != OverflowStrategy.WRAPPING &&
            strategy != OverflowStrategy.SATURATING))) { return num.Top() }
        return ArenaInterval(num.Rank(low.value), num.Rank(high.value))
    }

    private func DivRemBounds(num: ArenaNumber, op: ExprKind, x: ArenaInterval, y: ArenaInterval): ArenaInterval {
        // Caller already excluded divisor intervals containing zero.
        if (num.sign == 0) {
            if (op == ExprKind.DIV) {
                // Unsigned division is monotone increasing in x and decreasing in y > 0.
                return ArenaInterval(x.lo / y.hi, x.hi / y.lo)
            }
            // Unsigned remainder (Blood prove/kernel.blood uspan_div_rem):
            // if y.lo > x.hi then x % y == x; otherwise 0 <= x % y <= min(x.hi, y.hi - 1).
            if (y.lo > x.hi) { return ArenaInterval(x.lo, x.hi) }
            return ArenaInterval(0u64, min(x.hi, y.hi - 1u64))
        }
        // Signed division/remainder: exclude MIN / -1 and MIN % -1.
        if (x.lo == 0 && y.lo <= num.sign - 1 && y.hi >= num.sign - 1) { return num.Top() }
        if (op == ExprKind.DIV) {
            var lo = num.mask
            var hi = 0u64
            for (a in 0..(if (x.Single()) { 1 } else { 2 })) {
                let lhs = if (a == 0) { x.lo } else { x.hi }
                for (b in 0..(if (y.Single()) { 1 } else { 2 })) {
                    let rhs = if (b == 0) { y.lo } else { y.hi }
                    let q = ArenaArithmeticPoint(num, ExprKind.DIV, lhs, rhs, OverflowStrategy.THROWING)
                    if (q.isOverflow) { return num.Top() }
                    let rank = num.Rank(q.value)
                    lo = min(lo, rank)
                    hi = max(hi, rank)
                }
            }
            return ArenaInterval(lo, hi)
        }
        // Signed remainder (Blood prove/kernel.blood sspan_arith(.Rem)):
        // |a % b| <= max(|b_lo| - 1, |b_hi| - 1), keeping the sign of a.
        let absMinusOne = { rank: UInt64 =>
            let d = BCHIRCellFromUInt64(num.Bits(rank))
            if (d < 0) { UInt64(-(d + 1)) } else { UInt64(d - 1) }
        }
        let cap = max(absMinusOne(y.lo), absMinusOne(y.hi))
        let rlo = if (x.lo >= num.sign) { num.sign } else { max(x.lo, num.sign - cap) }
        let rhi = if (x.hi <= num.sign) { num.sign } else { min(x.hi, num.sign + cap) }
        if (rlo <= rhi) { return ArenaInterval(rlo, rhi) }
        return num.Top()
    }

    private func ProductBounds(num: ArenaNumber, x: ArenaInterval, y: ArenaInterval): ArenaInterval {
        // The extrema of an integer product over two intervals occur at the
        // four corners. If any corner can overflow, keep the result unknown.
        var lo = num.mask
        var hi = 0u64
        for (a in 0..(if (x.Single()) { 1 } else { 2 })) {
            let lhs = if (a == 0) { x.lo } else { x.hi }
            for (b in 0..(if (y.Single()) { 1 } else { 2 })) {
                let rhs = if (b == 0) { y.lo } else { y.hi }
                let product = ArenaArithmeticPoint(num, ExprKind.MUL, lhs, rhs, OverflowStrategy.THROWING)
                if (product.isOverflow) { return num.Top() }
                let rank = num.Rank(product.value)
                lo = min(lo, rank)
                hi = max(hi, rank)
            }
        }
        return ArenaInterval(lo, hi)
    }

    // Returns the successor ordinal (default is zero for MULTIBRANCH).
    public func Selected(e: ExprId): UInt32 {
        Selected(e, ArenaKind(body, e))
    }

    func Selected(e: ExprId, kind: ExprKind): UInt32 {
        if (kind != ExprKind.BRANCH && kind != ExprKind.MULTIBRANCH) { return ARENA_INVALID_ID }
        let cond = body.Operand(e, 0)
        let number = Number(cond)
        let r = Range(cond)
        if (!r.Single() || number.width == 0) { return ARENA_INVALID_ID }
        if (kind == ExprKind.BRANCH) { return if (r.lo == 0) { 1u32 } else { 0u32 } }
        let span = body.Payload(e)
        for (i in 1u32..span.len) {
            if (number.Rank(body.WordAt(span, i)) == r.lo) { return i }
        }
        return 0u32
    }
}
