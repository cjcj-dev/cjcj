package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.OverflowStrategy
import std.collection.HashMap
import std.collection.HashSet

public struct ArenaConstCell {
    public static let Bottom: UInt8 = 0
    public static let Top: UInt8 = 1
    public static let Int: UInt8 = 2
    public static let UInt: UInt8 = 3
    public static let Float: UInt8 = 4
    public static let BoolValue: UInt8 = 5
    public static let RuneValue: UInt8 = 6
    static let Aggregate: UInt8 = 7
    static let ArrayLength: UInt8 = 8
    static let EnumTag: UInt8 = 9
    public let tag: UInt8
    public let value: UInt64
    public init(tag: UInt8, value!: UInt64 = 0) {
        this.tag = tag
        this.value = value
    }
    public func IsConstant(): Bool { tag > Top && tag <= RuneValue }
    func Same(other: ArenaConstCell): Bool { tag == other.tag && value == other.value }
}

private let unknown = ArenaConstCell(ArenaConstCell.Top)
private let bottom = ArenaConstCell(ArenaConstCell.Bottom)
private let escapedSlot = ARENA_INVALID_ID - 1

private func ArenaConstJoin(lhs: ArenaConstCell, rhs: ArenaConstCell): ArenaConstCell {
    if (lhs.tag == ArenaConstCell.Bottom) { return rhs }
    if (rhs.tag == ArenaConstCell.Bottom || lhs.Same(rhs)) { return lhs }
    return unknown
}

private enum ConstCoreMethod {
    | Other | ArrayInit | ArraySlice | ArraySize | RangeInit
}

private func ConstCoreType(types: ChirTypeReader, ty: ChirTypeId): String {
    if (!ArenaOptKind(types, ty, TypeKind.TYPE_STRUCT)) { return "" }
    let id = types.ReadType(ty).defId
    if (id == ARENA_INVALID_ID) { return "" }
    let def = types.ReadDefinition(id)
    if (def.packageName == ARENA_INVALID_ID || def.sourceName == ARENA_INVALID_ID ||
        types.ReadString(def.packageName) != "std.core") { return "" }
    return types.ReadString(def.sourceName)
}

private func ConstCoreCall(body: ChirFuncArena, expr: ExprId): ConstCoreMethod {
    let kind = ArenaKind(body, expr)
    if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { return ConstCoreMethod.Other }
    let callee = body.Operand(expr, 0)
    if (ArenaValueTag(callee) != ARENA_FUNCTION) { return ConstCoreMethod.Other }
    let types = body.Types()
    let fn = types.ReadFunction(body.ReadValue(callee).meta)
    if (fn.owner == ARENA_INVALID_ID || fn.sourceName == ARENA_INVALID_ID || fn.packageName == ARENA_INVALID_ID ||
        types.ReadString(fn.packageName) != "std.core" || ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.STATIC)) {
        return ConstCoreMethod.Other
    }
    let name = types.ReadString(fn.sourceName)
    let owner = ConstCoreType(types, types.ReadDefinition(fn.owner).typeId)
    let count = body.FirstSuccessor(expr)
    if (owner == "Array") {
        if (name == "init" && count >= 2 && count <= 5) { return ConstCoreMethod.ArrayInit }
        if (name == "slice" && count == 4 &&
            ArenaOptKind(types, body.ReadValue(body.Operand(expr, 2)).typeId, TypeKind.TYPE_INT64) &&
            ArenaOptKind(types, body.ReadValue(body.Operand(expr, 3)).typeId, TypeKind.TYPE_INT64)) {
            return ConstCoreMethod.ArraySlice
        }
        if (name == "$sizeget" && count == 2) { return ConstCoreMethod.ArraySize }
    }
    if (owner == "Range" && name == "init" && count == 8) { return ConstCoreMethod.RangeInit }
    return ConstCoreMethod.Other
}

private func ConstReceiverOnly(body: ChirFuncArena, expr: ExprId, value: ValId): Bool {
    if (body.FirstSuccessor(expr) < 2 || body.Operand(expr, 1) != value || body.Operand(expr, 0) == value) {
        return false
    }
    for (i in 2u32..body.FirstSuccessor(expr)) {
        if (body.Operand(expr, i) == value) { return false }
    }
    return true
}

private func ArrayLength(fact: ArenaConstCell): ArenaConstCell {
    if (fact.tag == ArenaConstCell.Int && SignExtend64(fact.value) >= 0) {
        return ArenaConstCell(ArenaConstCell.ArrayLength, value: fact.value)
    }
    return if (fact.tag == ArenaConstCell.Bottom) { bottom } else { unknown }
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
            TypeKind.TYPE_UINT_NATIVE | TypeKind.TYPE_ENUM => ArenaConstCell.UInt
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

private func IntegerWidth(ty: TypeKind, is32BitPointer!: Bool = false): UInt64 {
    match (ty) {
        case TypeKind.TYPE_INT8 | TypeKind.TYPE_UINT8 => 8u64
        case TypeKind.TYPE_INT16 | TypeKind.TYPE_UINT16 => 16u64
        case TypeKind.TYPE_INT32 | TypeKind.TYPE_UINT32 | TypeKind.TYPE_RUNE => 32u64
        case TypeKind.TYPE_INT_NATIVE | TypeKind.TYPE_UINT_NATIVE => if (is32BitPointer) { 32u64 } else { 64u64 }
        case TypeKind.TYPE_BOOLEAN => 1u64
        case TypeKind.TYPE_ENUM => 32u64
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
    strategy: OverflowStrategy, is32BitPointer: Bool): ArenaConstCell {
    let checked = strategy != OverflowStrategy.WRAPPING && strategy != OverflowStrategy.SATURATING
    let x = lhs.value
    let y = rhs.value
    let tag = ScalarTag(ty)
    if (tag != ArenaConstCell.Int && tag != ArenaConstCell.UInt) { return unknown }
    if ((kind == ExprKind.DIV || kind == ExprKind.MOD) && y == 0) { return unknown }
    let width = IntegerWidth(ty, is32BitPointer: is32BitPointer)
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
                OverflowChecker.IsTypecastOverflowForInt(SignExtend64(x), ty, strategy, is32BitPointer: is32BitPointer)
            } else { OverflowChecker.IsTypecastOverflowForInt(x, ty, strategy, is32BitPointer: is32BitPointer) }
            if (checked && result.isOverflow) { return unknown }
            bits = IntegerBits(result.value)
        case ExprKind.EXP =>
            if (lhs.tag != ArenaConstCell.Int || rhs.tag != ArenaConstCell.UInt) { return unknown }
            let result = OverflowChecker.IsExpOverflow(SignExtend64(x), y, strategy)
            if (result.isOverflow && checked) { return unknown }
            bits = IntegerBits(result.value)
        case ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.DIV | ExprKind.MOD | ExprKind.NEG =>
            if (tag == ArenaConstCell.Int) {
                let result = OverflowChecker.IsIntOverflow(ty, kind, SignExtend64(x), SignExtend64(y), strategy,
                    is32BitPointer: is32BitPointer)
                if (checked && result.isOverflow) { return unknown }
                bits = IntegerBits(result.value)
            } else {
                let result = OverflowChecker.IsUIntOverflow(ty, kind, x, y, strategy,
                    is32BitPointer: is32BitPointer)
                if (checked && result.isOverflow) { return unknown }
                bits = result.value
            }
        case _ => return unknown
    }
    return ArenaConstCell(tag, value: if (tag == ArenaConstCell.Int) { IntegerBits(SignExtend64(bits, width)) }
        else { CutOffHighBits(bits, ty, is32BitPointer: is32BitPointer) })
}

// SSA definitions need one cell each. Only the contents of local allocations
// need a different cell per CFG block. Address values themselves remain Top.
public class ArenaConstAnalysis {
    private let body: ChirFuncArena
    private let foldGlobals: Bool
    private let is32BitPointer: Bool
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
    // Projections read the selected SSA component, which is not a direct operand.
    private let projectedUsers = HashMap<ValId, HashSet<BlockId>>()
    private let coreCalls = HashMap<ExprId, ConstCoreMethod>()
    private let reached: Array<UInt64>
    private let targets: Array<BlockId>

    public init(body: ChirFuncArena, foldGlobals!: Bool = true, is32BitPointer!: Bool = false) {
        this.body = body
        this.foldGlobals = foldGlobals
        this.is32BitPointer = is32BitPointer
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
                cells[Int64(i)] = Literal(body.Types(), body.Types().ReadConstant(body.ReadValue(id).meta),
                    is32BitPointer)
                ArenaSetBit(constants, i, cells[Int64(i)].IsConstant())
            }
            if (def == ARENA_INVALID_ID) { continue }
            let kind = ArenaKind(body, def)
            if (kind != ExprKind.ALLOCATE && kind != ExprKind.TRY_ALLOCATE) { continue }
            let ty = ArenaPayloadType(body, def)
            if (ty == ARENA_INVALID_ID) { continue }
            let typeKind = ArenaWireTypeKind(body.Types().ReadType(ty).kind)
            let core = ConstCoreType(body.Types(), ty)
            let aggregate = typeKind == TypeKind.TYPE_TUPLE || typeKind == TypeKind.TYPE_VARRAY ||
                core == "Array" || core == "Range"
            if (!aggregate && ScalarTag(typeKind) == ArenaConstCell.Top) { continue }
            let group = body.ReadBlock(body.ReadLink(def).parent).group
            var loaded = false
            var escapes = false
            for (j in 0..body.ReadValue(id).userLen) {
                let use = body.User(id, j)
                let kind = ArenaKind(body, use)
                if (kind == ExprKind.LOAD) { loaded = true }
                if (body.ReadBlock(body.ReadLink(use).parent).group != group) { escapes = true; continue }
                if (kind == ExprKind.LOAD || kind == ExprKind.DEBUGEXPR ||
                    (kind == ExprKind.STORE && body.Operand(use, 1) == id && body.Operand(use, 0) != id)) { continue }
                if ((core == "Array" || core == "Range") && ConstReceiverOnly(body, use, id)) {
                    match (ConstCoreCall(body, use)) {
                        case ConstCoreMethod.ArraySize =>
                            loaded = true
                            continue
                        case ConstCoreMethod.ArrayInit | ConstCoreMethod.RangeInit | ConstCoreMethod.ArraySlice => continue
                        case _ => ()
                    }
                }
                escapes = true
            }
            if (!loaded || (aggregate && escapes)) { continue }
            if (escapes) { slots[Int64(i)] = escapedSlot } else { slots[Int64(i)] = count; count++ }
        }
        memory = Array<ArenaConstCell>(Int64(count), repeat: unknown)
        // Rows are keyed by RPO rank, not by block id. Removed blocks keep their arena
        // ordinal until late compaction, so a block-id keyed matrix paid slots * 16 bytes
        // for every tombstone. Only ranked blocks can be scheduled, hence visited.
        incoming = Array<ArenaConstCell>(memory.size * flow.OrderCount(), repeat: bottom)
        Join(ArenaAnalysisEntry(body))
        flow.Solve({ b => Visit(b) })
    }

    public func Value(id: ValId): ArenaConstCell { cells[Int64(ArenaValueIndex(id))] }
    public func ResolvedTarget(block: BlockId): BlockId { targets[Int64(block)] }
    public func Reached(block: BlockId): Bool { ArenaBit(reached, block) }

    private func KindOf(value: ValId): TypeKind { ArenaConstValueKind(body, value) }

    private static func Literal(types: ChirTypeReader, literal: ConstSlot, is32BitPointer: Bool): ArenaConstCell {
        if (literal.kind < 1 || literal.kind > 4 || literal.typeId == ARENA_INVALID_ID) { return unknown }
        let ty = ArenaWireTypeKind(types.ReadType(literal.typeId).kind)
        let tag = ScalarTag(ty)
        if (tag == ArenaConstCell.Top || ty == TypeKind.TYPE_FLOAT16) { return unknown }
        let bits = if (tag == ArenaConstCell.Int) {
            IntegerBits(SignExtend64(literal.bits, IntegerWidth(ty, is32BitPointer: is32BitPointer)))
        } else if (tag == ArenaConstCell.UInt) {
            if (ty == TypeKind.TYPE_ENUM) { literal.bits & 0xffffffffu64 }
            else { CutOffHighBits(literal.bits, ty, is32BitPointer: is32BitPointer) }
        } else if (tag == ArenaConstCell.Float) { CutOffHighBits(Float64.fromBits(literal.bits), ty).toBits() }
        else { literal.bits }
        return ArenaConstCell(tag, value: bits)
    }

    private func Join(block: BlockId): Unit {
        if (ArenaUnreachable(body, block)) { return }
        var changed = !Reached(block)
        let rank = flow.Rank(block)
        // An unranked block is never scheduled, so its facts would never be read.
        if (rank != ARENA_INVALID_ID) {
            let base = Int64(rank) * memory.size
            for (i in 0..memory.size) {
                let old = incoming[base + i]
                let joined = ArenaConstJoin(old, memory[i])
                changed = changed || !old.Same(joined)
                incoming[base + i] = joined
            }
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
        if (let Some(blocks) <- projectedUsers.get(value)) {
            for (block in blocks) { flow.Schedule(block) }
        }
    }

    private func CoreCall(expr: ExprId): ConstCoreMethod {
        if (let Some(method) <- coreCalls.get(expr)) { return method }
        let method = ConstCoreCall(body, expr)
        coreCalls[expr] = method
        return method
    }

    private func ReadStorage(value: ValId): ArenaConstCell {
        if (ArenaValueTag(value) == ARENA_GLOBAL) {
            if (!foldGlobals) { return unknown }
            let types = body.Types()
            let global = types.ReadGlobal(body.ReadValue(value).meta)
            if (global.initializerKind == 1 && ArenaOptAttr(global.attrBits, global.attrHigh, Attribute.READONLY) &&
                (!ArenaOptAttr(global.attrBits, global.attrHigh, Attribute.IMPORTED) ||
                    ArenaOptAttr(global.attrBits, global.attrHigh, Attribute.CONST))) {
                return Literal(types, types.ReadConstant(global.initializer), is32BitPointer)
            }
            return unknown
        }
        let slot = slots[ArenaIndexOfValue(value)]
        if (slot == escapedSlot) { return escapedMemory.get(value) ?? unknown }
        return if (slot == ARENA_INVALID_ID) { unknown } else { memory[Int64(slot)] }
    }

    private func Observe(expr: ExprId, component: ValId): ArenaConstCell {
        let block = body.ReadLink(expr).parent
        let users = projectedUsers.get(component) ?? HashSet<BlockId>()
        if (users.isEmpty()) { projectedUsers[component] = users }
        users.add(block)
        return Value(component)
    }

    private func Project(expr: ExprId, base: ArenaConstCell, index: UInt64): ArenaConstCell {
        if (base.tag == ArenaConstCell.Bottom) { return bottom }
        if (base.tag == ArenaConstCell.ArrayLength && index == 2) {
            return ArenaConstCell(ArenaConstCell.Int, value: base.value)
        }
        if (base.tag != ArenaConstCell.Aggregate) { return unknown }
        let producer = UInt32(base.value)
        let kind = ArenaKind(body, producer)
        if ((kind == ExprKind.TUPLE || kind == ExprKind.VARRAY) && index < UInt64(body.FirstSuccessor(producer))) {
            return Observe(expr, body.Operand(producer, UInt32(index)))
        }
        if ((kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) && index < 6) {
            // std.core.Range fields are initialized in constructor argument order.
            return Observe(expr, body.Operand(producer, UInt32(index) + 2))
        }
        return unknown
    }

    private func Field(expr: ExprId, operand: ValId): ArenaConstCell {
        let path = body.Payload(expr)
        var fact = Value(operand)
        for (i in 0u32..path.len) { fact = Project(expr, fact, body.WordAt(path, i)) }
        return fact
    }

    private func ClassCast(row: ExprSlot): ArenaConstCell {
        let source = Value(row.op0)
        let src = KindOf(row.op0)
        let dst = KindOf(row.result)
        if (source.tag == ArenaConstCell.Bottom || body.ReadValue(row.op0).typeId == body.ReadValue(row.result).typeId) {
            return source
        }
        // Only enum tags whose scalar representation is explicit are tracked.
        if (src == TypeKind.TYPE_UINT32 && dst == TypeKind.TYPE_ENUM && source.tag == ArenaConstCell.UInt) {
            return ArenaConstCell(ArenaConstCell.EnumTag, value: source.value)
        }
        if (src == TypeKind.TYPE_ENUM && dst == TypeKind.TYPE_UINT32 && source.tag == ArenaConstCell.EnumTag) {
            return ArenaConstCell(ArenaConstCell.UInt, value: source.value)
        }
        return unknown
    }

    // Every value is an instance of its own static type, so a test against exactly
    // that concrete type is true. Subtype and negative answers stay unknown: an
    // extension elsewhere can add an interface, and generic or This types bind late.
    private func InstanceOf(expr: ExprId, operand: ValId): ArenaConstCell {
        let types = body.Types()
        let source = ArenaOptValueType(types, body.ReadValue(operand).typeId)
        let target = ArenaOptValueType(types, ArenaPayloadType(body, expr))
        if (source == ARENA_INVALID_ID || source != target || ArenaIsGenericOrThisType(types, source)) {
            return unknown
        }
        return MakeBool(true)
    }

    private func VArrayElement(expr: ExprId, operand: ValId): ArenaConstCell {
        if (ArenaPayloadIntrinsic(body, expr) != IntrinsicKind.VARRAY_GET) {
            return unknown
        }
        var fact = Value(operand)
        for (i in 1u32..body.FirstSuccessor(expr)) {
            let index = Value(body.Operand(expr, i))
            if (index.tag == ArenaConstCell.Bottom) { return bottom }
            if (index.tag != ArenaConstCell.Int && index.tag != ArenaConstCell.UInt) { return unknown }
            fact = Project(expr, fact, index.value)
        }
        return fact
    }

    private func ConstructedValue(expr: ExprId, method: ConstCoreMethod): ArenaConstCell {
        if (let ConstCoreMethod.RangeInit <- method) {
            return ArenaConstCell(ArenaConstCell.Aggregate, value: UInt64(expr))
        }
        let count = body.FirstSuccessor(expr)
        return match (count) {
            case 2 => ArenaConstCell(ArenaConstCell.ArrayLength)
            case 4 => ArrayLength(Value(body.Operand(expr, 2)))
            case 5 => ArrayLength(Value(body.Operand(expr, 4)))
            case _ => unknown
        }
    }

    private func Evaluate(expr: ExprId, kind: ExprKind, row: ExprSlot): ArenaConstCell {
        if (kind == ExprKind.CONSTANT) { return Value(row.op0) }
        match (kind) {
            case ExprKind.LOAD => return ReadStorage(row.op0)
            case ExprKind.TUPLE | ExprKind.VARRAY => return ArenaConstCell(ArenaConstCell.Aggregate, value: UInt64(expr))
            case ExprKind.FIELD => return Field(expr, row.op0)
            case ExprKind.CLASS_STATIC_CAST => return ClassCast(row)
            case ExprKind.INSTANCEOF => return InstanceOf(expr, row.op0)
            case ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC => return VArrayElement(expr, row.op0)
            case ExprKind.APPLY | ExprKind.TRY_APPLY =>
                match (CoreCall(expr)) {
                    case ConstCoreMethod.ArraySlice => return ArrayLength(Value(body.Operand(expr, 3)))
                    case ConstCoreMethod.ArraySize =>
                        let receiver = row.op1
                        let value = if (KindOf(receiver) == TypeKind.TYPE_REFTYPE) { ReadStorage(receiver) } else { Value(receiver) }
                        if (value.tag == ArenaConstCell.ArrayLength) {
                            return ArenaConstCell(ArenaConstCell.Int, value: value.value)
                        }
                        return if (value.tag == ArenaConstCell.Bottom) { bottom } else { unknown }
                    case _ => return unknown
                }
            case _ => ()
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
        let operandTag = ScalarTag(KindOf(row.op0))
        if (row.op0 == row.op1 && major == ExprMajorKind.BINARY_EXPR &&
            operandTag != ArenaConstCell.Top && operandTag != ArenaConstCell.Float) {
            if (kind == ExprKind.SUB && (ScalarTag(dest) == ArenaConstCell.Int || ScalarTag(dest) == ArenaConstCell.UInt)) {
                return ArenaConstCell(ScalarTag(dest))
            }
            let same = CompareScalar(kind, 0u64, 0u64)
            if (same.IsConstant()) { return same }
        }
        if (kind == ExprKind.EXP && ScalarTag(dest) == ArenaConstCell.Int) {
            if (rhs.tag == ArenaConstCell.UInt && rhs.value == 0) { return ArenaConstCell(ArenaConstCell.Int, value: 1) }
            if (lhs.tag == ArenaConstCell.Int && lhs.value == 1 && ScalarTag(KindOf(row.op1)) == ArenaConstCell.UInt) {
                return lhs
            }
            if (lhs.tag == ArenaConstCell.Int && lhs.value == 0 && rhs.tag == ArenaConstCell.UInt && rhs.value > 0) {
                return lhs
            }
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
        return FoldInteger(kind, dest, lhs, rhs, ArenaStrategy(body, expr), is32BitPointer)
    }

    private func BranchOperand(expr: ExprId, kind: ExprKind): UInt32 {
        let condition = Value(body.Operand(expr, 0))
        if (kind == ExprKind.BRANCH && condition.tag == ArenaConstCell.BoolValue) {
            return if (condition.value == 0) { 2u32 } else { 1u32 }
        }
        if (kind == ExprKind.MULTIBRANCH && (condition.tag == ArenaConstCell.Int || condition.tag == ArenaConstCell.UInt ||
            condition.tag == ArenaConstCell.RuneValue || condition.tag == ArenaConstCell.BoolValue)) {
            let ty = KindOf(body.Operand(expr, 0))
            let mask = UInt64.Max >> (64u64 - IntegerWidth(ty, is32BitPointer: is32BitPointer))
            let selected = SwitchOperand(body.Payload(expr), condition.value, mask)
            // When targeting 64-bit by default without an explicit 32-bit flag, still guard native switches.
            if (!is32BitPointer && (ty == TypeKind.TYPE_INT_NATIVE || ty == TypeKind.TYPE_UINT_NATIVE) &&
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
            return (rhs.tag == ArenaConstCell.Int || rhs.tag == ArenaConstCell.UInt) &&
                rhs.value >= IntegerWidth(KindOf(row.result), is32BitPointer: is32BitPointer)
        }
        return rhs.tag == dst && (rhs.value == 0 || (op != ExprKind.DIV && op != ExprKind.MOD) ||
            ArenaStrategy(body, expr) != OverflowStrategy.NA)
    }

    private func Visit(block: BlockId): Unit {
        if (!Reached(block)) { return }
        // Solve only hands out scheduled blocks, and Schedule rejects unranked ones.
        let base = Int64(flow.Rank(block)) * memory.size
        for (i in 0..memory.size) { memory[i] = incoming[base + i] }
        escapedMemory.clear()
        if (let Some(previous) <- escapedIncoming.get(block)) {
            for ((id, fact) in previous) { if (fact.tag != ArenaConstCell.Top) { escapedMemory[id] = fact } }
        }
        var expr = body.ReadBlock(block).firstExpr
        while (expr != ARENA_INVALID_ID) {
            let row = body.ReadExpr(expr)
            let kind = ArenaExprKind(row.kind)
            let scalarOp = PlainExprKind(kind)
            let evaluated = if (row.result == ARENA_INVALID_ID) { unknown } else { Evaluate(expr, scalarOp, row) }
            if (row.result != ARENA_INVALID_ID) { Define(row.result, evaluated) }
            var initializedSlot = ARENA_INVALID_ID
            var initializedValue = unknown
            if ((kind == ExprKind.ALLOCATE || kind == ExprKind.TRY_ALLOCATE) && row.result != ARENA_INVALID_ID) {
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
                    case ExprKind.APPLY | ExprKind.TRY_APPLY =>
                        escapedMemory.clear()
                        let method = CoreCall(expr)
                        match (method) {
                            case ConstCoreMethod.ArrayInit | ConstCoreMethod.RangeInit =>
                                let slot = slots[ArenaIndexOfValue(row.op1)]
                                if (slot != ARENA_INVALID_ID && slot != escapedSlot) {
                                    initializedValue = ConstructedValue(expr, method)
                                    if (kind == ExprKind.APPLY) {
                                        memory[Int64(slot)] = initializedValue
                                    } else {
                                        memory[Int64(slot)] = unknown
                                        initializedSlot = slot
                                    }
                                }
                            case _ => ()
                        }
                    case ExprKind.INVOKE | ExprKind.TRY_INVOKE |
                        ExprKind.INVOKESTATIC | ExprKind.TRY_INVOKESTATIC | ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC |
                        ExprKind.SPAWN | ExprKind.TRY_SPAWN | ExprKind.STORE_ELEMENT_REF | ExprKind.STORE_ELEMENT_BY_NAME |
                        ExprKind.INLINE_ASM =>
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
                } else if ((scalarOp != kind || kind == ExprKind.TRY_INTRINSIC) && row.result != ARENA_INVALID_ID) {
                    let fact = evaluated
                    if (fact.tag == ArenaConstCell.Bottom) { return }
                    if (fact.IsConstant()) { selected = body.FirstSuccessor(expr) }
                    else if (scalarOp != kind && KnownIntegerTrap(expr, scalarOp, row)) {
                        selected = body.FirstSuccessor(expr) + 1
                    }
                }
                targets[Int64(block)] = if (selected == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { ArenaTarget(body, expr, selected) }
                for (i in body.FirstSuccessor(expr)..body.OperandCount(expr)) {
                    if (selected == ARENA_INVALID_ID || selected == i) {
                        if (initializedSlot != ARENA_INVALID_ID) {
                            memory[Int64(initializedSlot)] = if (i == body.FirstSuccessor(expr)) { initializedValue } else { unknown }
                        }
                        Join(ArenaTarget(body, expr, i))
                    }
                }
            }
            expr = body.ReadLink(expr).next
        }
    }

    public func Rewrite(): Int64 { Facts().Rewrite() }

    func Facts(): ArenaConstFacts { ArenaConstFacts(body, cells, constants, reached, targets) }
}

private func ArenaConstValueKind(body: ChirFuncArena, value: ValId): TypeKind {
    let ty = body.ReadValue(value).typeId
    return if (ty == ARENA_INVALID_ID) { TypeKind.TYPE_INVALID } else {
        ArenaWireTypeKind(body.Types().ReadType(ty).kind)
    }
}

// Retain the solved values and edges across the type-arena phase boundary.
// The worker's dense block-by-slot matrix is only needed while solving.
class ArenaConstFacts {
    private let body: ChirFuncArena
    private let cells: Array<ArenaConstCell>
    private let constants: Array<UInt64>
    private let reached: Array<UInt64>
    private let targets: Array<BlockId>

    init(body: ChirFuncArena, cells: Array<ArenaConstCell>, constants: Array<UInt64>,
        reached: Array<UInt64>, targets: Array<BlockId>) {
        this.body = body
        this.cells = cells
        this.constants = constants
        this.reached = reached
        this.targets = targets
    }

    func Value(id: ValId): ArenaConstCell { cells[Int64(ArenaValueIndex(id))] }
    func ResolvedTarget(block: BlockId): BlockId { targets[Int64(block)] }
    func Reached(block: BlockId): Bool { ArenaBit(reached, block) }

    func Rewrite(): Int64 {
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
                ArenaOptRewrite(body, id, ExprKind.GOTO, [body.ReadBlock(target).value], [])
                changed++
                continue
            }
            if (row.result == ARENA_INVALID_ID || kind == ExprKind.CONSTANT) { continue }
            let terminal = body.IsTerminator(id)
            if (terminal && ((PlainExprKind(kind) == kind && kind != ExprKind.TRY_INTRINSIC) ||
                target == ARENA_INVALID_ID || target != ArenaTarget(body, id, body.FirstSuccessor(id)))) { continue }
            if (ArenaBit(constants, ArenaValueIndex(row.result))) {
                let cell = Value(row.result)
                let ty = body.ReadValue(row.result).typeId
                if (ScalarTag(ArenaConstValueKind(body, row.result)) != cell.tag) { continue }
                let literalKind = if (cell.tag == ArenaConstCell.BoolValue) { LiteralKind.BOOL }
                    else if (cell.tag == ArenaConstCell.Float) { LiteralKind.FLOAT }
                    else if (cell.tag == ArenaConstCell.RuneValue) { LiteralKind.RUNE } else { LiteralKind.INT }
                let operand = ArenaOptLiteral(body, ty, literalKind, bits: cell.value)
                ArenaOptRewrite(body, id, ExprKind.CONSTANT, [operand], [])
                if (terminal) {
                    body.AppendExpr(link.parent, ExprKind.GOTO, [body.ReadBlock(target).value], loc: row.packedLoc)
                }
                changed++
            } else if (!terminal && body.ReadValue(row.result).userLen != 0) {
                let identity = Identity(kind, row)
                if (identity == ARENA_INVALID_ID || body.ReadValue(identity).typeId != body.ReadValue(row.result).typeId) { continue }
                body.ReplaceUses(row.result, identity)
                changed++
            }
        }
        if (ChirArenaVerifier.ShouldVerifyByDefault()) { ChirArenaVerifier.Verify(body) }
        return changed
    }

    private func Identity(kind: ExprKind, row: ExprSlot): ValId {
        if (kind == ExprKind.NOT || kind == ExprKind.BITNOT) {
            let inner = body.ReadValue(row.op0).defExpr
            if (inner != ARENA_INVALID_ID && ArenaKind(body, inner) == kind) { return body.Operand(inner, 0) }
            return ARENA_INVALID_ID
        }
        if (ExprKindMajor(kind) != ExprMajorKind.BINARY_EXPR) { return ARENA_INVALID_ID }
        let tag = ScalarTag(ArenaConstValueKind(body, row.result))
        if (tag != ArenaConstCell.Int && tag != ArenaConstCell.UInt) { return ARENA_INVALID_ID }
        let lhs = Value(row.op0)
        let rhs = Value(row.op1)
        return match (kind) {
            case ExprKind.ADD =>
                if (lhs.IsConstant() && lhs.value == 0) { row.op1 }
                else if (rhs.IsConstant() && rhs.value == 0) { row.op0 } else { ARENA_INVALID_ID }
            case ExprKind.SUB | ExprKind.LSHIFT | ExprKind.RSHIFT =>
                if (rhs.IsConstant() && rhs.value == 0) { row.op0 } else { ARENA_INVALID_ID }
            case ExprKind.MUL =>
                if (lhs.IsConstant() && lhs.value == 1) { row.op1 }
                else if (rhs.IsConstant() && rhs.value == 1) { row.op0 } else { ARENA_INVALID_ID }
            case ExprKind.DIV | ExprKind.EXP =>
                if (rhs.IsConstant() && rhs.value == 1) { row.op0 } else { ARENA_INVALID_ID }
            case ExprKind.BITAND | ExprKind.BITOR => if (row.op0 == row.op1) { row.op0 } else { ARENA_INVALID_ID }
            case _ => ARENA_INVALID_ID
        }
    }
}
