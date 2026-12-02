package cjcj::chir

import cjcj::utils.OverflowStrategy
import std.collection.HashMap

public struct ArenaConstCell {
    public static let Bottom: UInt8 = 0
    public static let Top: UInt8 = 1
    public static let Int: UInt8 = 2
    public static let UInt: UInt8 = 3
    public static let Float: UInt8 = 4
    public static let BoolValue: UInt8 = 5
    public static let RuneValue: UInt8 = 6
    public let tag: UInt8
    public let value: UInt64
    public init(tag: UInt8, value!: UInt64 = 0) {
        this.tag = tag
        this.value = value
    }
    public func IsConstant(): Bool { tag > Top }
    func Same(other: ArenaConstCell): Bool { tag == other.tag && value == other.value }
}

private let unknown = ArenaConstCell(ArenaConstCell.Top)
private let bottom = ArenaConstCell(ArenaConstCell.Bottom)
private let escapedSlot = ARENA_INVALID_ID - 1

private func ArenaConstJoin(lhs: ArenaConstCell, rhs: ArenaConstCell): ArenaConstCell {
    if (lhs.tag == ArenaConstCell.Bottom) { return rhs }
    if (rhs.tag == ArenaConstCell.Bottom || lhs.Same(rhs)) { return lhs }
    if (!lhs.IsConstant() || !rhs.IsConstant()) { return unknown }
    return unknown // Distinct incoming constants join to Top.
}

func ArenaStrategy(body: ChirBodyReader, expr: ExprId): OverflowStrategy {
    return match (body.WordAt(body.Payload(expr), 0)) {
        case 0 => OverflowStrategy.NA
        case 1 => OverflowStrategy.CHECKED
        case 2 => OverflowStrategy.WRAPPING
        case 3 => OverflowStrategy.THROWING
        case 4 => OverflowStrategy.SATURATING
        case _ => throw IllegalArgumentException("invalid arena overflow strategy")
    }
}

private func ScalarTag(ty: TypeKind): UInt8 {
    return match (ty) {
        case TypeKind.TYPE_INT8 | TypeKind.TYPE_INT16 | TypeKind.TYPE_INT32 | TypeKind.TYPE_INT64 |
            TypeKind.TYPE_INT_NATIVE => ArenaConstCell.Int
        case TypeKind.TYPE_UINT8 | TypeKind.TYPE_UINT16 | TypeKind.TYPE_UINT32 | TypeKind.TYPE_UINT64 |
            TypeKind.TYPE_UINT_NATIVE => ArenaConstCell.UInt
        case TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 | TypeKind.TYPE_FLOAT64 => ArenaConstCell.Float
        case TypeKind.TYPE_BOOLEAN => ArenaConstCell.BoolValue
        case TypeKind.TYPE_RUNE => ArenaConstCell.RuneValue
        case _ => ArenaConstCell.Top
    }
}

private func IntegerBits(number: Int64): UInt64 {
    if (number >= 0) { return UInt64(number) }
    return 0x8000000000000000u64 + UInt64(number - Int64.Min)
}

private func IntegerWidth(ty: TypeKind): UInt64 {
    match (ty) {
        case TypeKind.TYPE_INT8 | TypeKind.TYPE_UINT8 => 8u64
        case TypeKind.TYPE_INT16 | TypeKind.TYPE_UINT16 => 16u64
        case TypeKind.TYPE_INT32 | TypeKind.TYPE_UINT32 | TypeKind.TYPE_RUNE => 32u64
        case TypeKind.TYPE_BOOLEAN => 1u64
        case _ => 64u64
    }
}

private func MakeBool(value: Bool): ArenaConstCell {
    ArenaConstCell(ArenaConstCell.BoolValue, value: if (value) { 1u64 } else { 0u64 })
}

private func CompareScalar<T>(kind: ExprKind, lhs: T, rhs: T): ArenaConstCell where T <: Comparable<T> {
    match (kind) {
        case ExprKind.EQUAL => MakeBool(lhs == rhs)
        case ExprKind.NOTEQUAL => MakeBool(lhs != rhs)
        case ExprKind.LT => MakeBool(lhs < rhs)
        case ExprKind.GT => MakeBool(lhs > rhs)
        case ExprKind.LE => MakeBool(lhs <= rhs)
        case ExprKind.GE => MakeBool(lhs >= rhs)
        case _ => unknown
    }
}

private func FoldFloat(kind: ExprKind, ty: TypeKind, lhs: UInt64, rhs: UInt64): ArenaConstCell {
    let x = Float64.fromBits(lhs)
    let y = Float64.fromBits(rhs)
    let result = match (kind) {
        case ExprKind.NEG => -x
        case ExprKind.ADD => x + y
        case ExprKind.SUB => x - y
        case ExprKind.MUL => x * y
        case ExprKind.DIV => x / y
        case _ => return unknown
    }
    let bits = CutOffHighBits(result, ty).toBits()
    if (((bits >> 52) & 0x7ff) == 0x7ff) { return unknown }
    return ArenaConstCell(ArenaConstCell.Float, value: bits)
}

private func FoldInteger(kind: ExprKind, ty: TypeKind, lhs: ArenaConstCell, rhs: ArenaConstCell,
    strategy: OverflowStrategy): ArenaConstCell {
    let checked = strategy != OverflowStrategy.WRAPPING && strategy != OverflowStrategy.SATURATING
    let x = lhs.value
    let y = rhs.value
    let tag = ScalarTag(ty)
    if (tag != ArenaConstCell.Int && tag != ArenaConstCell.UInt) { return unknown }
    if ((kind == ExprKind.DIV || kind == ExprKind.MOD) && y == 0) { return unknown }
    let width = IntegerWidth(ty)
    if ((kind == ExprKind.DIV || kind == ExprKind.MOD) && strategy == OverflowStrategy.NA &&
        tag == ArenaConstCell.Int && y == UInt64.Max && (SignExtend64(x) == (Int64.Min >> (64u64 - width)) ||
        (ty == TypeKind.TYPE_INT_NATIVE && SignExtend64(x) == Int64(Int32.Min)))) { return unknown }
    var bits: UInt64 = 0
    match (kind) {
        case ExprKind.BITNOT => bits = x ^ UInt64.Max
        case ExprKind.BITAND => bits = x & y
        case ExprKind.BITOR => bits = x | y
        case ExprKind.BITXOR => bits = x ^ y
        case ExprKind.LSHIFT | ExprKind.RSHIFT =>
            if (y >= width) { return unknown }
            bits = if (kind == ExprKind.LSHIFT) { x << y }
                else if (tag == ArenaConstCell.Int) { IntegerBits(SignExtend64(x) >> y) } else { x >> y }
        case ExprKind.NUMERIC_CAST =>
            let result = if (lhs.tag == ArenaConstCell.Int) {
                OverflowChecker.IsTypecastOverflowForInt(SignExtend64(x), ty, strategy)
            } else { OverflowChecker.IsTypecastOverflowForInt(x, ty, strategy) }
            if (checked && result.isOverflow) { return unknown }
            bits = IntegerBits(result.value)
        case ExprKind.EXP =>
            if (lhs.tag != ArenaConstCell.Int || rhs.tag != ArenaConstCell.UInt) { return unknown }
            let result = OverflowChecker.IsExpOverflow(SignExtend64(x), y, strategy)
            if (result.isOverflow && checked) { return unknown }
            bits = IntegerBits(result.value)
        case ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.DIV | ExprKind.MOD | ExprKind.NEG =>
            if (tag == ArenaConstCell.Int) {
                let result = OverflowChecker.IsIntOverflow(ty, kind, SignExtend64(x), SignExtend64(y), strategy)
                if (checked && result.isOverflow) { return unknown }
                bits = IntegerBits(result.value)
            } else {
                let result = OverflowChecker.IsUIntOverflow(ty, kind, x, y, strategy)
                if (checked && result.isOverflow) { return unknown }
                bits = result.value
            }
        case _ => return unknown
    }
    return ArenaConstCell(tag, value: if (tag == ArenaConstCell.Int) { IntegerBits(SignExtend64(bits, width)) }
        else { CutOffHighBits(bits, ty) })
}

// SSA definitions need one cell each. Only the contents of local allocations
// need a different cell per CFG block. Address values themselves remain Top.
public class ArenaConstAnalysis {
    private let body: ChirFuncArena
    private let flow: ArenaDataflowFramework
    private let cells: Array<ArenaConstCell>
    private let constants: Array<UInt64>
    private let slots: Array<UInt32>
    private let incoming: Array<ArenaConstCell>
    private let memory: Array<ArenaConstCell>
    // A direct store to an escaped address is still known until a call or
    // indirect write. Keep only these exceptional facts outside the dense row.
    private let escapedMemory = HashMap<ValId, ArenaConstCell>()
    private let escapedIncoming = HashMap<BlockId, Array<(ValId, ArenaConstCell)>>()
    private let reached: Array<UInt64>
    private let targets: Array<BlockId>

    public init(body: ChirFuncArena) {
        this.body = body
        flow = ArenaDataflowFramework(body)
        cells = Array<ArenaConstCell>(Int64(body.ValueCount()), repeat: bottom)
        constants = Array<UInt64>(ArenaWords(body.ValueCount()), repeat: 0)
        slots = Array<UInt32>(cells.size, repeat: ARENA_INVALID_ID)
        reached = Array<UInt64>(ArenaWords(body.BlockCount()), repeat: 0)
        targets = Array<BlockId>(Int64(body.BlockCount()), repeat: ARENA_INVALID_ID)
        var count: UInt32 = 0
        for (i in 0u32..body.ValueCount()) {
            let id = body.ValueIdAt(i)
            let def = body.ReadValue(id).defExpr
            if (def == ARENA_INVALID_ID) { cells[Int64(i)] = unknown }
            if (ArenaValueTag(id) == ARENA_LITERAL) {
                cells[Int64(i)] = Literal(body, id)
                ArenaSetBit(constants, i, cells[Int64(i)].IsConstant())
            }
            if (def == ARENA_INVALID_ID || ArenaKind(body, def) != ExprKind.ALLOCATE) { continue }
            let ty = UInt32(body.WordAt(body.Payload(def), 0))
            if (ty == ARENA_INVALID_ID || ScalarTag(ArenaWireTypeKind(body.Types().ReadType(ty).kind)) ==
                ArenaConstCell.Top) { continue }
            let group = body.ReadBlock(body.ReadLink(def).parent).group
            var loaded = false
            var escapes = false
            for (j in 0..body.ReadValue(id).userLen) {
                let use = body.User(id, j)
                let kind = ArenaKind(body, use)
                if (kind == ExprKind.LOAD) { loaded = true }
                if (body.ReadBlock(body.ReadLink(use).parent).group != group || (kind != ExprKind.LOAD &&
                    kind != ExprKind.DEBUGEXPR && !(kind == ExprKind.STORE && body.Operand(use, 0) != id))) {
                    escapes = true
                }
            }
            if (!loaded) { continue }
            if (escapes) { slots[Int64(i)] = escapedSlot } else { slots[Int64(i)] = count; count++ }
        }
        memory = Array<ArenaConstCell>(Int64(count), repeat: unknown)
        incoming = Array<ArenaConstCell>(memory.size * Int64(body.BlockCount()), repeat: bottom)
        Join(ArenaAnalysisEntry(body))
        flow.Solve({ b => Visit(b) })
    }

    public func Value(id: ValId): ArenaConstCell { cells[Int64(ArenaValueIndex(id))] }
    public func ResolvedTarget(block: BlockId): BlockId { targets[Int64(block)] }
    public func Reached(block: BlockId): Bool { ArenaBit(reached, block) }

    private func KindOf(value: ValId): TypeKind {
        let ty = body.ReadValue(value).typeId
        return if (ty == ARENA_INVALID_ID) { TypeKind.TYPE_INVALID } else { ArenaWireTypeKind(body.Types().ReadType(ty).kind) }
    }

    private static func Literal(body: ChirBodyReader, value: ValId): ArenaConstCell {
        let literal = body.Types().ReadConstant(body.ReadValue(value).meta)
        if (literal.kind < 1 || literal.kind > 4 || literal.typeId == ARENA_INVALID_ID) { return unknown }
        let ty = ArenaWireTypeKind(body.Types().ReadType(literal.typeId).kind)
        let tag = ScalarTag(ty)
        if (tag == ArenaConstCell.Top || ty == TypeKind.TYPE_FLOAT16) { return unknown }
        let bits = if (tag == ArenaConstCell.Int) { IntegerBits(SignExtend64(literal.bits, IntegerWidth(ty))) }
            else if (tag == ArenaConstCell.UInt) { CutOffHighBits(literal.bits, ty) }
            else if (tag == ArenaConstCell.Float) { CutOffHighBits(Float64.fromBits(literal.bits), ty).toBits() }
            else { literal.bits }
        return ArenaConstCell(tag, value: bits)
    }

    private func Join(block: BlockId): Unit {
        if (ArenaUnreachable(body, block)) { return }
        var changed = !Reached(block)
        let base = Int64(block) * memory.size
        for (i in 0..memory.size) {
            let old = incoming[base + i]
            let joined = ArenaConstJoin(old, memory[i])
            changed = changed || !old.Same(joined)
            incoming[base + i] = joined
        }
        if (let Some(previous) <- escapedIncoming.get(block)) {
            for (i in 0..previous.size) {
                let (id, old) = previous[i]
                let joined = ArenaConstJoin(old, escapedMemory.get(id) ?? unknown)
                if (!old.Same(joined)) {
                    previous[i] = (id, joined)
                    changed = true
                }
            }
        } else if (!Reached(block) && !escapedMemory.isEmpty()) {
            let entries = escapedMemory.iterator()
            escapedIncoming[block] = Array<(ValId, ArenaConstCell)>(escapedMemory.size, { _ => entries.next().getOrThrow() })
        }
        if (changed) {
            ArenaSetBit(reached, block, true)
            flow.Schedule(block)
        }
    }

    private func Define(value: ValId, cell: ArenaConstCell): Unit {
        let i = Int64(ArenaValueIndex(value))
        let joined = ArenaConstJoin(cells[i], cell)
        if (joined.Same(cells[i])) { return }
        cells[i] = joined
        ArenaSetBit(constants, UInt32(i), joined.IsConstant())
        for (j in 0u32..body.ReadValue(value).userLen) { flow.Schedule(body.ReadLink(body.User(value, j)).parent) }
    }

    private func Evaluate(expr: ExprId, kind: ExprKind, row: ExprSlot): ArenaConstCell {
        if (kind == ExprKind.CONSTANT) { return Value(row.op0) }
        if (kind == ExprKind.LOAD) {
            let slot = slots[Int64(ArenaValueIndex(row.op0))]
            if (slot == escapedSlot) { return escapedMemory.get(row.op0) ?? unknown }
            return if (slot == ARENA_INVALID_ID) { unknown } else { memory[Int64(slot)] }
        }
        let major = ExprKindMajor(kind)
        if (major != ExprMajorKind.UNARY_EXPR && major != ExprMajorKind.BINARY_EXPR && kind != ExprKind.NUMERIC_CAST) {
            return unknown
        }
        let lhs = Value(row.op0)
        let rhs = if (major == ExprMajorKind.BINARY_EXPR) { Value(row.op1) } else { lhs }
        let dest = KindOf(row.result)
        if (kind == ExprKind.AND || kind == ExprKind.OR) {
            let decisive = if (kind == ExprKind.OR) { 1u64 } else { 0u64 }
            if ((lhs.tag == ArenaConstCell.BoolValue && lhs.value == decisive) ||
                (rhs.tag == ArenaConstCell.BoolValue && rhs.value == decisive)) { return MakeBool(decisive == 1) }
        }
        if (row.op0 == row.op1 && major == ExprMajorKind.BINARY_EXPR && ScalarTag(KindOf(row.op0)) != ArenaConstCell.Float) {
            if (kind == ExprKind.SUB && (ScalarTag(dest) == ArenaConstCell.Int || ScalarTag(dest) == ArenaConstCell.UInt)) {
                return ArenaConstCell(ScalarTag(dest))
            }
            let same = CompareScalar(kind, 0u64, 0u64)
            if (same.IsConstant()) { return same }
        }
        if (kind == ExprKind.EXP && ScalarTag(dest) == ArenaConstCell.Int) {
            if (rhs.tag == ArenaConstCell.UInt && rhs.value == 0) { return ArenaConstCell(ArenaConstCell.Int, value: 1) }
            if (lhs.tag == ArenaConstCell.Int && (lhs.value == 0 || lhs.value == 1) && rhs.IsConstant()) { return lhs }
        }
        if (lhs.tag == ArenaConstCell.Bottom || rhs.tag == ArenaConstCell.Bottom) { return bottom }
        if (!lhs.IsConstant() || !rhs.IsConstant()) {
            let tag = ScalarTag(dest)
            if ((tag == ArenaConstCell.Int || tag == ArenaConstCell.UInt) &&
                ((kind == ExprKind.MUL && ((lhs.IsConstant() && lhs.value == 0) || (rhs.IsConstant() && rhs.value == 0))) ||
                (kind == ExprKind.MOD && rhs.IsConstant() && rhs.value == 1))) { return ArenaConstCell(tag) }
            return unknown
        }
        if (dest == TypeKind.TYPE_BOOLEAN) {
            match (kind) {
                case ExprKind.NOT => return MakeBool(lhs.value == 0)
                case ExprKind.AND => return MakeBool(lhs.value != 0 && rhs.value != 0)
                case ExprKind.OR => return MakeBool(lhs.value != 0 || rhs.value != 0)
                case _ =>
                    if (lhs.tag == ArenaConstCell.Float) {
                        return CompareScalar(kind, Float64.fromBits(lhs.value), Float64.fromBits(rhs.value))
                    }
                    if (lhs.tag == ArenaConstCell.Int) { return CompareScalar(kind, SignExtend64(lhs.value), SignExtend64(rhs.value)) }
                    return CompareScalar(kind, lhs.value, rhs.value)
            }
        }
        if (lhs.tag == ArenaConstCell.Float) { return FoldFloat(kind, dest, lhs.value, rhs.value) }
        if (lhs.tag != ArenaConstCell.Int && lhs.tag != ArenaConstCell.UInt) { return unknown }
        return FoldInteger(kind, dest, lhs, rhs, ArenaStrategy(body, expr))
    }

    private func BranchOperand(expr: ExprId, kind: ExprKind): UInt32 {
        let condition = Value(body.Operand(expr, 0))
        if (kind == ExprKind.BRANCH && condition.tag == ArenaConstCell.BoolValue) {
            return if (condition.value == 0) { 2u32 } else { 1u32 }
        }
        if (kind == ExprKind.MULTIBRANCH && (condition.tag == ArenaConstCell.Int || condition.tag == ArenaConstCell.UInt ||
            condition.tag == ArenaConstCell.RuneValue || condition.tag == ArenaConstCell.BoolValue)) {
            let ty = KindOf(body.Operand(expr, 0))
            let mask = UInt64.Max >> (64u64 - IntegerWidth(ty))
            let selected = SwitchOperand(body.Payload(expr), condition.value, mask)
            // A body reader has no target triple. Native switches must agree on both supported widths.
            if ((ty == TypeKind.TYPE_INT_NATIVE || ty == TypeKind.TYPE_UINT_NATIVE) &&
                selected != SwitchOperand(body.Payload(expr), condition.value, 0xffffffffu64)) { return ARENA_INVALID_ID }
            return selected
        }
        return ARENA_INVALID_ID
    }

    private func SwitchOperand(payload: ArenaSpan, selector: UInt64, mask: UInt64): UInt32 {
        for (i in 1u32..payload.len) {
            if ((body.WordAt(payload, i) & mask) == (selector & mask)) { return 1 + i }
        }
        return 1u32
    }

    // Checked integer operations with concrete, correctly typed operands either
    // produce a scalar or trap. Top from an unknown operand cannot select an edge.
    private func KnownIntegerTrap(expr: ExprId, op: ExprKind, row: ExprSlot): Bool {
        let dst = ScalarTag(KindOf(row.result))
        if (dst != ArenaConstCell.Int && dst != ArenaConstCell.UInt) { return false }
        let lhs = Value(row.op0)
        if (lhs.tag != ArenaConstCell.Int && lhs.tag != ArenaConstCell.UInt) { return false }
        if (op == ExprKind.NUMERIC_CAST) { return true }
        if (lhs.tag != dst) { return false }
        if (op == ExprKind.NEG) { return true }
        let rhs = Value(body.Operand(expr, 1))
        if (op == ExprKind.EXP) { return dst == ArenaConstCell.Int && rhs.tag == ArenaConstCell.UInt }
        if (op == ExprKind.LSHIFT || op == ExprKind.RSHIFT) {
            return (rhs.tag == ArenaConstCell.Int || rhs.tag == ArenaConstCell.UInt) && rhs.value >= IntegerWidth(KindOf(row.result))
        }
        return rhs.tag == dst && (rhs.value == 0 || (op != ExprKind.DIV && op != ExprKind.MOD) ||
            ArenaStrategy(body, expr) != OverflowStrategy.NA)
    }

    private func Visit(block: BlockId): Unit {
        if (!Reached(block)) { return }
        let base = Int64(block) * memory.size
        for (i in 0..memory.size) { memory[i] = incoming[base + i] }
        escapedMemory.clear()
        if (let Some(previous) <- escapedIncoming.get(block)) {
            for ((id, fact) in previous) { if (fact.tag != ArenaConstCell.Top) { escapedMemory[id] = fact } }
        }
        var expr = body.ReadBlock(block).firstExpr
        while (expr != ARENA_INVALID_ID) {
            let row = body.ReadExpr(expr)
            let kind = ArenaExprKind(row.kind)
            let scalarOp = if (kind == ExprKind.TRY_NUMERIC_CAST) { ExprKind.NUMERIC_CAST } else { PlainExprKind(kind) }
            let evaluated = if (row.result == ARENA_INVALID_ID) { unknown } else { Evaluate(expr, scalarOp, row) }
            if (row.result != ARENA_INVALID_ID) { Define(row.result, evaluated) }
            if (kind == ExprKind.ALLOCATE && row.result != ARENA_INVALID_ID) {
                let slot = slots[ArenaIndexOfValue(row.result)]
                if (slot == escapedSlot) { escapedMemory.remove(row.result) }
                else if (slot != ARENA_INVALID_ID) { memory[Int64(slot)] = unknown }
            } else if (kind == ExprKind.STORE) {
                let slot = slots[Int64(ArenaValueIndex(row.op1))]
                if (slot == escapedSlot) {
                    let fact = Value(row.op0)
                    if (fact.tag == ArenaConstCell.Top) { escapedMemory.remove(row.op1) } else { escapedMemory[row.op1] = fact }
                } else if (slot != ARENA_INVALID_ID) {
                    memory[Int64(slot)] = Value(row.op0)
                } else if (!escapedMemory.isEmpty()) {
                    let def = body.ReadValue(row.op1).defExpr
                    if (def == ARENA_INVALID_ID || ArenaKind(body, def) != ExprKind.ALLOCATE) { escapedMemory.clear() }
                }
            } else {
                match (kind) {
                    case ExprKind.APPLY | ExprKind.TRY_APPLY | ExprKind.INVOKE | ExprKind.TRY_INVOKE |
                        ExprKind.INVOKESTATIC | ExprKind.TRY_INVOKESTATIC | ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC |
                        ExprKind.SPAWN | ExprKind.TRY_SPAWN | ExprKind.STORE_ELEMENT_REF | ExprKind.STORE_ELEMENT_BY_NAME =>
                        escapedMemory.clear()
                    case _ => ()
                }
            }
            let groups = body.OwnedGroups(expr)
            if (groups.len != 0) {
                escapedMemory.clear()
                for (i in 0u32..groups.len) { Join(body.ReadGroup(body.IdAt(groups, i)).entry) }
            }
            if (body.IsTerminator(expr)) {
                var selected = ARENA_INVALID_ID
                if (kind == ExprKind.BRANCH || kind == ExprKind.MULTIBRANCH) {
                    if (Value(row.op0).tag == ArenaConstCell.Bottom) { return }
                    selected = BranchOperand(expr, kind)
                } else if (scalarOp != kind && row.result != ARENA_INVALID_ID) {
                    let fact = evaluated
                    if (fact.tag == ArenaConstCell.Bottom) { return }
                    if (fact.IsConstant()) { selected = body.FirstSuccessor(expr) }
                    else if (KnownIntegerTrap(expr, scalarOp, row)) { selected = body.FirstSuccessor(expr) + 1 }
                }
                targets[Int64(block)] = if (selected == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { ArenaTarget(body, expr, selected) }
                for (i in body.FirstSuccessor(expr)..body.OperandCount(expr)) {
                    if (selected == ARENA_INVALID_ID || selected == i) { Join(ArenaTarget(body, expr, i)) }
                }
            }
            expr = body.ReadLink(expr).next
        }
    }

    public func Rewrite(): Int64 {
        var changed: Int64 = 0
        let count = body.ExprCount()
        for (id in 0u32..count) {
            if (body.IsDeleted(id)) { continue }
            let row = body.ReadExpr(id)
            let kind = ArenaExprKind(row.kind)
            let link = body.ReadLink(id)
            if (!Reached(link.parent)) { continue }
            let target = ResolvedTarget(link.parent)
            if ((kind == ExprKind.BRANCH || kind == ExprKind.MULTIBRANCH) && target != ARENA_INVALID_ID) {
                Replace(id, ExprKind.GOTO, body.ReadBlock(target).value)
                changed++
            } else if (row.result != ARENA_INVALID_ID && kind != ExprKind.CONSTANT && !body.IsTerminator(id) &&
                ArenaBit(constants, ArenaValueIndex(row.result))) {
                var literal = ConstSlot()
                let cell = Value(row.result)
                literal.typeId = body.ReadValue(row.result).typeId
                literal.bits = cell.value
                literal.kind = if (cell.tag == ArenaConstCell.BoolValue) { 1u8 }
                    else if (cell.tag == ArenaConstCell.Float) { 3u8 }
                    else if (cell.tag == ArenaConstCell.RuneValue) { 4u8 } else { 2u8 }
                let types = (body.Types() as ChirTypeArena).getOrThrow()
                let operand = body.CreateValue(ARENA_LITERAL, literal.typeId, meta: types.InternConstant(literal))
                Replace(id, ExprKind.CONSTANT, operand)
                changed++
            }
        }
        if (ChirArenaVerifier.ShouldVerifyByDefault()) { ChirArenaVerifier.Verify(body) }
        return changed
    }

    private func Replace(id: ExprId, kind: ExprKind, operand: ValId): Unit {
        let row = body.ReadExpr(id)
        let link = body.ReadLink(id)
        let (low, high) = body.ExprAttributes(id)
        let span = body.ExprAnnotations(id)
        let annotations = Array<ArenaAnnotationSlot>(Int64(span.len), { i => body.ReadAnnotation(span, UInt32(i)) })
        // Keep the original result ID (including non-operand references and debug metadata).
        // The fresh operand is unique to this replacement, so its transient users are exactly the old users.
        let hasUsers = row.result != ARENA_INVALID_ID && body.ReadValue(row.result).userLen != 0
        let temporary = if (hasUsers && kind == ExprKind.GOTO) { body.CreateValue(ARENA_LOCAL, body.ReadValue(row.result).typeId) } else { operand }
        if (hasUsers) { body.ReplaceUses(row.result, temporary) }
        body.RemoveExpr(id)
        if (hasUsers) { body.ReplaceUses(temporary, row.result) }
        let replacement = if (link.next == ARENA_INVALID_ID) {
            body.AppendExpr(link.parent, kind, [operand], result: row.result, loc: row.packedLoc)
        } else { body.InsertBefore(link.next, kind, [operand], result: row.result, loc: row.packedLoc) }
        if (low != 0 || high != 0) { body.SetExprAttributes(replacement, low, high) }
        if (!annotations.isEmpty()) { body.SetExprAnnotations(replacement, annotations) }
    }
}
