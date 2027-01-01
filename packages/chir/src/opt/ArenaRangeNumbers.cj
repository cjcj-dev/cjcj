package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.OverflowStrategy

// Bounds are inclusive ranks. Flipping the sign bit maps signed machine
// integers into unsigned order, including Int64.Min and UInt64.Max.
public struct ArenaInterval {
    public let lo: UInt64
    public let hi: UInt64
    let possibleBits: UInt64

    public init(lo: UInt64, hi: UInt64) { this(lo, hi, UInt64.Max) }

    init(lo: UInt64, hi: UInt64, possibleBits: UInt64) {
        this.lo = lo
        this.hi = hi
        this.possibleBits = possibleBits
    }

    public func Single(): Bool { lo == hi }

    func Same(other: ArenaInterval): Bool { lo == other.lo && hi == other.hi && possibleBits == other.possibleBits }
}

struct ArenaNumber {
    let kind: UInt8
    let width: UInt64
    let mask: UInt64
    let sign: UInt64

    init(kind: UInt8, targetPtrBits!: UInt64 = UInt64(sizeOf<IntNative>() * 8)) {
        this.kind = kind
        width = match (kind) {
            case 1 | 6 => 8u64
            case 2 | 7 => 16u64
            case 3 | 8 => 32u64
            case 4 | 9 => 64u64
            case 5 | 10 => targetPtrBits
            case 15 => 1u64
            case _ => 0u64
        }
        mask = if (width == 64 || (kind >= 11 && kind <= 13)) { UInt64.Max } else { (1u64 << width) - 1 }
        sign = if (kind >= 1 && kind <= 5) { 1u64 << (width - 1) } else { 0u64 }
    }

    func IsFloat(): Bool { kind >= 11 && kind <= 13 }
    func OverflowType(): TypeKind {
        // OverflowChecker uses fixed widths for its arithmetic and cast rules.
        return match (kind) {
            case 5 => if (width == 32) { TypeKind.TYPE_INT32 } else { TypeKind.TYPE_INT64 }
            case 10 => if (width == 32) { TypeKind.TYPE_UINT32 } else { TypeKind.TYPE_UINT64 }
            case _ => ArenaWireTypeKind(kind)
        }
    }
    func IndexTarget(r: ArenaInterval, length: UInt64): UInt32 {
        if (width <= 1) { return ARENA_INVALID_ID }
        if (r.hi < sign || (r.lo >= sign && Bits(r.lo) >= length)) { return 1 }
        if (r.lo >= sign && Bits(r.hi) < length) { return 0 }
        return ARENA_INVALID_ID
    }
    func Cast(rank: UInt64, target: ArenaNumber, strategy: OverflowStrategy): IntOverflowResult {
        let ty = target.OverflowType()
        return if (sign != 0) { OverflowChecker.IsTypecastOverflowForInt(BCHIRCellFromUInt64(Bits(rank)), ty, strategy) }
            else { OverflowChecker.IsTypecastOverflowForInt(Bits(rank), ty, strategy) }
    }
    func Top(): ArenaInterval { ArenaInterval(0, mask) }
    func Rank(bits: UInt64): UInt64 { (bits & mask) ^ sign }
    func Bits(rank: UInt64): UInt64 {
        let raw = rank ^ sign
        return if ((raw & sign) != 0) { raw | (UInt64.Max ^ mask) } else { raw }
    }

    func PossibleBits(range: ArenaInterval): UInt64 {
        // All ranks in the interval have the same prefix above the highest
        // differing bit. Lower bits may vary independently.
        var varying = range.lo ^ range.hi
        varying |= varying >> 1
        varying |= varying >> 2
        varying |= varying >> 4
        varying |= varying >> 8
        varying |= varying >> 16
        varying |= varying >> 32
        return ((range.lo ^ sign) | varying) & range.possibleBits
    }

    func FromPossibleBits(bits: UInt64): ArenaInterval {
        let allowed = bits & mask
        return if ((allowed & sign) == 0) { ArenaInterval(sign, Rank(allowed), allowed) }
            else { ArenaInterval(0, mask, allowed) }
    }

    func ShiftRight(rank: UInt64, amount: UInt64): UInt64 {
        let bits = Bits(rank)
        return Rank(if (sign == 0) { bits >> amount }
            else { BCHIRUInt64FromCell(BCHIRCellFromUInt64(bits) >> amount) })
    }

    // A mask that admits every bit the interval allows adds nothing. Dropping
    // it keeps a widened sub-64-bit Top equal to Top(), so it is not recorded
    // as a refinement. A singleton is exact without a mask; on an infeasible
    // EQUAL edge the operand masks may even exclude it.
    func Normalize(range: ArenaInterval): ArenaInterval {
        if (range.possibleBits == UInt64.Max) { return range }
        let span = PossibleBits(ArenaInterval(range.lo, range.hi))
        if (range.Single() || (range.possibleBits & mask) == mask || (span & range.possibleBits) == span) {
            return ArenaInterval(range.lo, range.hi)
        }
        return range
    }
    func Text(rank: UInt64): String {
        return if (sign != 0) { BCHIRCellFromUInt64(Bits(rank)).toString() } else { Bits(rank).toString() }
    }
}

// Joins the state reaching a block into its recorded input fact. Returns the
// new fact and whether widening dropped information. A widened fact also drops
// its bit mask: otherwise each newly possible bit would requeue the loop, up to
// once per bit of the width, instead of the O(1) bound interval widening gives.
func ArenaJoinFact(num: ArenaNumber, old: ArenaInterval, rhs: ArenaInterval, refine: Bool,
    widen: Bool): (ArenaInterval, Bool) {
    // Normalize can drop a redundant mask. The bounds still constrain the
    // possible bits, even when neither input has an explicit mask.
    let joinsBits = refine && num.width > 1
    let oldBits = if (joinsBits) { num.PossibleBits(old) } else { UInt64.Max }
    let possibleBits = if (joinsBits) { oldBits | num.PossibleBits(rhs) } else { UInt64.Max }
    if (rhs.lo >= old.lo && rhs.hi <= old.hi && possibleBits == oldBits) { return (old, false) }
    let lo = if (widen && rhs.lo < old.lo) { 0u64 } else { min(old.lo, rhs.lo) }
    let hi = if (widen && rhs.hi > old.hi) { num.mask } else { max(old.hi, rhs.hi) }
    let widened = widen && (lo < min(old.lo, rhs.lo) || hi > max(old.hi, rhs.hi) || possibleBits != oldBits)
    return (num.Normalize(ArenaInterval(lo, hi, if (widened) { UInt64.Max } else { possibleBits })), widened)
}

func ArenaNumberFor(body: ChirFuncArena, value: ValId,
    targetPtrBits!: UInt64 = UInt64(sizeOf<IntNative>() * 8)): ArenaNumber {
    if (value == ARENA_INVALID_ID) { return ArenaNumber(0) }
    let ty = body.ReadValue(value).typeId
    return ArenaNumber(if (ty == ARENA_INVALID_ID) { 0u8 } else { body.Types().ReadType(ty).kind },
        targetPtrBits: targetPtrBits)
}

func ArenaCompare(kind: ExprKind): Bool {
    match (kind) {
        case ExprKind.EQUAL | ExprKind.NOTEQUAL | ExprKind.GT | ExprKind.GE | ExprKind.LT | ExprKind.LE => true
        case _ => false
    }
}

func ArenaArith(kind: ExprKind): Bool {
    match (kind) {
        case ExprKind.NEG | ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.DIV | ExprKind.MOD => true
        case _ => false
    }
}

func ArenaOverflow(body: ChirFuncArena, expr: ExprId): OverflowStrategy {
    let span = body.Payload(expr)
    return match (if (span.len == 0) { 0u64 } else { body.WordAt(span, 0) }) {
        case 1 => OverflowStrategy.CHECKED
        case 2 => OverflowStrategy.WRAPPING
        case 3 => OverflowStrategy.THROWING
        case 4 => OverflowStrategy.SATURATING
        case _ => OverflowStrategy.NA
    }
}

func ArenaArithmeticPoint(num: ArenaNumber, kind: ExprKind, x: UInt64, y: UInt64,
    strategy: OverflowStrategy): UIntOverflowResult {
    let ty = num.OverflowType()
    if (num.sign == 0) {
        return OverflowChecker.IsUIntOverflow(ty, kind, num.Bits(x), num.Bits(y), strategy)
    }
    let r = OverflowChecker.IsIntOverflow(ty, kind, BCHIRCellFromUInt64(num.Bits(x)),
        BCHIRCellFromUInt64(num.Bits(y)), strategy)
    return UIntOverflowResult(r.isOverflow, BCHIRUInt64FromCell(r.value))
}

func CompareBounds(kind: ExprKind, x: ArenaInterval, y: ArenaInterval, same: Bool): ArenaInterval {
    let (yes, no) = match (kind) {
        case ExprKind.LT => (x.hi < y.lo, same || x.lo >= y.hi)
        case ExprKind.LE => (same || x.hi <= y.lo, x.lo > y.hi)
        case ExprKind.GT => (x.lo > y.hi, same || x.hi <= y.lo)
        case ExprKind.GE => (same || x.lo >= y.hi, x.hi < y.lo)
        case ExprKind.EQUAL => (same || (x.Single() && y.Single() && x.lo == y.lo), x.hi < y.lo || y.hi < x.lo)
        case _ => (x.hi < y.lo || y.hi < x.lo, same || (x.Single() && y.Single() && x.lo == y.lo))
    }
    if (yes) { return ArenaInterval(1, 1) }
    if (no) { return ArenaInterval(0, 0) }
    return ArenaInterval(0, 1)
}
