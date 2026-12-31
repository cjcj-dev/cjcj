package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.OverflowStrategy
import std.collection.{ArrayList, HashMap}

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

func ArenaCallableEntry(body: ChirFuncArena, group: GroupId): BlockId {
    let row = body.ReadGroup(group)
    for (i in 0..row.paramLen) {
        let param = body.IdAt(ArenaSpan(start: row.paramStart, len: row.paramLen), i)
        if (ArenaNumberFor(body, param).kind == UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))) { return ARENA_INVALID_ID }
    }
    return row.entry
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

enum ArenaArrayMethod {
    | Other
    | Init
    | Slice
    | Size
    | SizeField
    | Access
    | StringSize
    | StringLengthField
    | ArrayListSize
    | ArrayListSizeAddr
}

class ArenaArrayNames {
    let core: StrId
    let collection: StrId
    let array: StrId
    let string: StrId
    let arrayList: StrId
    let ctor: StrId
    let slice: StrId
    let length: StrId
    let lengthField: StrId
    let stringLengthField: StrId
    let arrayListSizeField: StrId
    let get: StrId
    let index: StrId

    init(strings: ChirStringTable) {
        core = strings.Intern("std.core")
        collection = strings.Intern("std.collection")
        array = strings.Intern("Array")
        string = strings.Intern("String")
        arrayList = strings.Intern("ArrayList")
        ctor = strings.Intern("init")
        slice = strings.Intern("slice")
        length = strings.Intern("$sizeget")
        lengthField = strings.Intern("len")
        stringLengthField = strings.Intern("length")
        arrayListSizeField = strings.Intern("mySize")
        get = strings.Intern("get")
        index = strings.Intern("[]")
    }

    func IsArray(body: ChirFuncArena, ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        return IsArrayType(body.Types(), body.Types().ReadType(ty))
    }

    func IsArrayType(types: ChirTypeReader, row: TypeSlot): Bool {
        if (row.defId == ARENA_INVALID_ID || row.kind != UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT))) { return false }
        let decl = types.ReadDefinition(row.defId)
        return decl.packageName == core && decl.sourceName == array
    }

    func IsString(body: ChirFuncArena, ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        return IsStringType(body.Types(), body.Types().ReadType(ty))
    }

    func IsStringType(types: ChirTypeReader, row: TypeSlot): Bool {
        if (row.defId == ARENA_INVALID_ID || row.kind != UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT))) { return false }
        let decl = types.ReadDefinition(row.defId)
        return decl.packageName == core && decl.sourceName == string
    }

    func IsArrayList(body: ChirFuncArena, ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        return IsArrayListType(body.Types(), ty)
    }

    func IsArrayListType(types: ChirTypeReader, ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        var cur = types.ReadType(ty)
        if (cur.kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE)) && cur.argLen > 0) {
            let elem = types.TypeArgument(ty, 0)
            if (elem == ARENA_INVALID_ID) { return false }
            cur = types.ReadType(elem)
        }
        if (cur.defId == ARENA_INVALID_ID || cur.kind != UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))) { return false }
        let decl = types.ReadDefinition(cur.defId)
        return decl.packageName == collection && decl.sourceName == arrayList
    }

    func ArrayMethod(body: ChirFuncArena, e: ExprId, kind: ExprKind): ArenaArrayMethod {
        if (kind == ExprKind.FIELD) {
            let types = body.Types()
            let ty = body.ReadValue(body.Operand(e, 0)).typeId
            let path = body.Payload(e)
            if (path.len == 1) {
                if (IsArray(body, ty)) {
                    let members = types.ReadDefinition(types.ReadType(ty).defId).members
                    let offset = body.WordAt(path, 0)
                    if (offset < UInt64(members.len) &&
                        types.ReadMember(types.DeclarationIdAt(members, UInt32(offset))).name == lengthField) {
                        return ArenaArrayMethod.SizeField
                    }
                } else if (IsString(body, ty)) {
                    let members = types.ReadDefinition(types.ReadType(ty).defId).members
                    let offset = body.WordAt(path, 0)
                    if (offset < UInt64(members.len) &&
                        types.ReadMember(types.DeclarationIdAt(members, UInt32(offset))).name == stringLengthField) {
                        return ArenaArrayMethod.StringLengthField
                    }
                }
            }
        }
        if (kind == ExprKind.GET_ELEMENT_REF) {
            let types = body.Types()
            let ty = body.ReadValue(body.Operand(e, 0)).typeId
            let path = body.Payload(e)
            if (path.len == 1 && IsArrayList(body, ty)) {
                var baseRow = types.ReadType(ty)
                if (baseRow.kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE)) && baseRow.argLen > 0) {
                    baseRow = types.ReadType(types.TypeArgument(ty, 0))
                }
                if (baseRow.defId != ARENA_INVALID_ID) {
                    let members = types.ReadDefinition(baseRow.defId).members
                    let offset = body.WordAt(path, 0)
                    if (offset < UInt64(members.len) &&
                        types.ReadMember(types.DeclarationIdAt(members, UInt32(offset))).name == arrayListSizeField) {
                        return ArenaArrayMethod.ArrayListSizeAddr
                    }
                }
            }
        }
        if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { return ArenaArrayMethod.Other }
        let callee = body.Operand(e, 0)
        if (ArenaValueTag(callee) != ARENA_FUNCTION) { return ArenaArrayMethod.Other }
        let types = body.Types()
        let fn = types.ReadFunction(body.ReadValue(callee).meta)
        if (fn.owner == ARENA_INVALID_ID || fn.signature == ARENA_INVALID_ID ||
            ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.STATIC)) { return ArenaArrayMethod.Other }
        let ownerTy = types.ReadDefinition(fn.owner).typeId
        let args = types.ReadType(fn.signature).argLen
        let name = fn.sourceName
        if (fn.packageName == core && IsString(body, ownerTy)) {
            if (name == length && args == 2) { return ArenaArrayMethod.StringSize }
            return ArenaArrayMethod.Other
        }
        if (fn.packageName == collection && IsArrayList(body, ownerTy)) {
            if (name == length && args == 2) { return ArenaArrayMethod.ArrayListSize }
            return ArenaArrayMethod.Other
        }
        if (fn.packageName != core || !IsArray(body, ownerTy)) { return ArenaArrayMethod.Other }
        let i64 = { i: UInt32 => types.ReadType(types.TypeArgument(fn.signature, i)).kind == UInt8(TypeKindIndex(TypeKind.TYPE_INT64)) }
        if (name == ctor) { return ArenaArrayMethod.Init }
        if (name == slice && args == 4 && i64(1) && i64(2)) { return ArenaArrayMethod.Slice }
        if (name == length && args == 2) { return ArenaArrayMethod.Size }
        if (((name == get && args == 3) || (name == index && args >= 3)) && i64(1)) { return ArenaArrayMethod.Access }
        return ArenaArrayMethod.Other
    }
}

private func CompareBounds(kind: ExprKind, x: ArenaInterval, y: ArenaInterval, same: Bool): ArenaInterval {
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

private struct ArenaIncomingRange {
    let index: Int64
    var bounds: ArenaInterval
    let next: UInt32
    init(index: Int64, bounds: ArenaInterval, next: UInt32) {
        this.index = index; this.bounds = bounds; this.next = next
    }
}

// Order relations have no fixed-width subtraction, so they also cover
// comparisons whose mathematical difference would overflow the operand type.
private let ARENA_ORDER_LT: UInt8 = 1
private let ARENA_ORDER_EQ: UInt8 = 2
private let ARENA_ORDER_GT: UInt8 = 4
private let ARENA_ORDER_UNKNOWN: UInt8 = 7

private func ArenaOrderMask(kind: ExprKind): UInt8 {
    match (kind) {
        case ExprKind.LT => ARENA_ORDER_LT
        case ExprKind.LE => ARENA_ORDER_LT | ARENA_ORDER_EQ
        case ExprKind.GT => ARENA_ORDER_GT
        case ExprKind.GE => ARENA_ORDER_GT | ARENA_ORDER_EQ
        case ExprKind.EQUAL => ARENA_ORDER_EQ
        case _ => ARENA_ORDER_LT | ARENA_ORDER_GT
    }
}

private func ArenaReverseOrder(mask: UInt8): UInt8 {
    return ((mask & ARENA_ORDER_LT) << 2) | (mask & ARENA_ORDER_EQ) | ((mask & ARENA_ORDER_GT) >> 2)
}

private struct ArenaSymbolicBound {
    let pair: UInt64
    var order: UInt8
    let next: UInt32
    init(pair: UInt64, order: UInt8, next: UInt32) {
        this.pair = pair
        this.order = order
        this.next = next
    }
}

private let ARENA_MAX_SYMBOLIC_GAP: Int64 = 1_000_000_000
// Cap transitive difference-bound graph lookups so queries stay O(1)-bounded even on huge functions.
private let ARENA_MAX_DIFF_BRIDGE_EDGES: Int64 = 64

private struct ArenaSymbolicGap {
    let pair: UInt64
    var gap: UInt64
    let next: UInt32
    init(pair: UInt64, gap: UInt64, next: UInt32) {
        this.pair = pair
        this.gap = gap
        this.next = next
    }
}

enum ArenaGlobalConst {
    | Scalar(UInt8, ArenaInterval)
    | Aggregate(Array<Option<ArenaGlobalConst>>)
}

private enum ArenaAggFact {
    | Empty
    | Unknown
    | TupleExpr(ExprId)
    | Global(GlobalId, UInt64, ArenaGlobalConst)
}

private func IsAggEmpty(fact: ArenaAggFact): Bool {
    match (fact) {
        case ArenaAggFact.Empty => true
        case _ => false
    }
}

private func SameAgg(a: ArenaAggFact, b: ArenaAggFact): Bool {
    match ((a, b)) {
        case (ArenaAggFact.Empty, ArenaAggFact.Empty) => true
        case (ArenaAggFact.Unknown, ArenaAggFact.Unknown) => true
        case (ArenaAggFact.TupleExpr(x), ArenaAggFact.TupleExpr(y)) => x == y
        case (ArenaAggFact.Global(x, px, _), ArenaAggFact.Global(y, py, _)) => x == y && px == py
        case _ => false
    }
}

private func JoinAgg(a: ArenaAggFact, b: ArenaAggFact): ArenaAggFact {
    if (SameAgg(a, b)) { return a }
    return ArenaAggFact.Unknown
}

private class ArenaGlobalStoreCapture {
    var count: Int64 = 0
    var exported: Option<ArenaGlobalConst> = None
}

func ArenaBuildGlobalConsts(pkg: ChirArenaPackage, names: ArenaArrayNames, targetPtrBits: UInt64): HashMap<GlobalId, ArenaGlobalConst> {
    let result = HashMap<GlobalId, ArenaGlobalConst>()
    let types = pkg.typeArena
    let initGlobals = ArrayList<(GlobalId, FuncId)>()
    for (g in pkg.globals) {
        let row = types.ReadGlobal(g)
        let attrs = (row.attrBits, row.attrHigh)
        if (!ArenaHasAttr(attrs, Attribute.READONLY)) { continue }
        if (ArenaHasAttr(attrs, Attribute.IMPORTED) && !ArenaHasAttr(attrs, Attribute.CONST)) { continue }
        if (row.initializerKind == 1 && row.initializer != ARENA_INVALID_ID) {
            let literal = types.ReadConstant(row.initializer)
            if (literal.typeId == ARENA_INVALID_ID) { continue }
            let ty = types.ReadType(literal.typeId)
            let declared = ArenaNumber(ty.kind, targetPtrBits: targetPtrBits)
            if (literal.kind == 3 && declared.IsFloat()) {
                let bits = CutOffHighBits(Float64.fromBits(literal.bits), ArenaWireTypeKind(declared.kind)).toBits()
                result[g] = ArenaGlobalConst.Scalar(declared.kind, ArenaInterval(bits, bits))
            } else if ((literal.kind == 1 || literal.kind == 2) && declared.width != 0) {
                let rank = declared.Rank(literal.bits)
                result[g] = ArenaGlobalConst.Scalar(declared.kind, ArenaInterval(rank, rank))
            }
        } else if (row.initializerKind == 2 && row.initializer != ARENA_INVALID_ID &&
            !ArenaHasAttr(attrs, Attribute.IMPORTED)) {
            if (row.typeId == ARENA_INVALID_ID) { continue }
            var baseTy = row.typeId
            if (types.ReadType(baseTy).kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))) {
                baseTy = types.TypeArgument(baseTy, 0)
            }
            let baseKind = types.ReadType(baseTy).kind
            let num = ArenaNumber(baseKind, targetPtrBits: targetPtrBits)
            if (num.width != 0 || num.IsFloat() ||
                baseKind == UInt8(TypeKindIndex(TypeKind.TYPE_TUPLE)) ||
                baseKind == UInt8(TypeKindIndex(TypeKind.TYPE_ENUM))) {
                initGlobals.add((g, row.initializer))
            }
        }
    }
    for ((g, initFn) in initGlobals) {
        let initBody = pkg.GetBody(initFn) ?? continue
        if (initBody.RootGroup() == ARENA_INVALID_ID) { continue }
        let analysis = ArenaRangeAnalysis(initBody, names, false, targetPtrBits, globalConsts: Some(result))
        let capture = ArenaGlobalStoreCapture()
        analysis.VisitExpressions({ e, kind, _ =>
            if (kind == ExprKind.STORE) {
                let dst = initBody.Operand(e, 1)
                if (ArenaValueTag(dst) == ARENA_GLOBAL && initBody.ReadValue(dst).meta == g) {
                    capture.count++
                    if (capture.count == 1) {
                        capture.exported = analysis.ExportConst(initBody.Operand(e, 0))
                    } else {
                        capture.exported = None
                    }
                }
            }
        })
        if (capture.count == 1) {
            if (let Some(gc) <- capture.exported) {
                result[g] = gc
            }
        }
    }
    return result
}

private struct ArenaIncomingAgg {
    let index: Int64
    var fact: ArenaAggFact
    let next: UInt32
    init(index: Int64, fact: ArenaAggFact, next: UInt32) {
        this.index = index; this.fact = fact; this.next = next
    }
}

// A reached block with an empty fact list has the initial state. An
// unreached block is bottom and contributes no outgoing edges.
private class ArenaRangeInputs {
    let reached: Array<Bool>
    let heads: Array<UInt32>
    let facts = ArenaBuffer<ArenaIncomingRange>(ArenaIncomingRange(0, ArenaInterval(0, 0), ARENA_INVALID_ID))
    let aggHeads: Array<UInt32>
    let aggFacts = ArenaBuffer<ArenaIncomingAgg>(ArenaIncomingAgg(0, ArenaAggFact.Empty, ARENA_INVALID_ID))
    let symbolicHeads: Array<UInt32>
    let symbolicFacts = ArenaBuffer<ArenaSymbolicBound>(ArenaSymbolicBound(0, ARENA_ORDER_UNKNOWN, ARENA_INVALID_ID))
    let gapHeads: Array<UInt32>
    let gapFacts = ArenaBuffer<ArenaSymbolicGap>(ArenaSymbolicGap(0, 0, ARENA_INVALID_ID))

    init(blocks: Int64) {
        reached = Array<Bool>(blocks, repeat: false)
        heads = Array<UInt32>(blocks, repeat: ARENA_INVALID_ID)
        aggHeads = Array<UInt32>(blocks, repeat: ARENA_INVALID_ID)
        symbolicHeads = Array<UInt32>(blocks, repeat: ARENA_INVALID_ID)
        gapHeads = Array<UInt32>(blocks, repeat: ARENA_INVALID_ID)
    }
}

// Ranks are dense. A forward edge adds a bit ahead of the cursor, and
// a backedge moves the cursor back to the earliest block needing transfer.
class ArenaRpoWorklist {
    let order: ArenaBlockOrder
    private let pending: Array<Bool>
    private var cursor: Int64
    private var count = 0i64

    init(body: ChirBodyReader) { this(ArenaBlockOrder(body)) }

    init(order: ArenaBlockOrder) {
        this.order = order
        pending = Array<Bool>(order.OrderCount(), repeat: false)
        cursor = pending.size
    }

    func InGroupCFG(block: BlockId): Bool { order.Rank(block) != ARENA_INVALID_ID }

    func IsBackedge(from: BlockId, to: BlockId): Bool { order.Rank(to) <= order.Rank(from) }

    func Schedule(block: BlockId): Unit {
        let rank = Int64(order.Rank(block))
        if (!pending[rank]) {
            pending[rank] = true
            cursor = min(cursor, rank)
            count++
        }
    }

    func IsEmpty(): Bool { count == 0 }

    func Pop(): BlockId {
        while (!pending[cursor]) { cursor++ }
        let block = order.BlockAt(cursor)
        pending[cursor] = false
        cursor++
        count--
        return block
    }
}

// One dense scratch row per function. First arrival at a block stores only its
// non-top facts in a primitive pool. Later arrivals can only widen those facts.
public class ArenaRangeAnalysis {
    let body: ChirFuncArena
    private let targetPtrBits: UInt64
    private let refine: Bool
    private let globalConsts: Option<HashMap<GlobalId, ArenaGlobalConst>>
    private let initial: Array<ArenaInterval>
    private let state: Array<ArenaInterval>
    private let numbers: Array<ArenaNumber>
    private let declaredKinds: Array<UInt8>
    private let cells: Array<Bool>
    private let aggregateCells: Array<Bool>
    private let aggState: Array<ArenaAggFact>
    private let aggWritten: Array<Bool>
    private let aggTouched = ArrayList<Int64>()
    private let arrayLengths: Array<Bool>
    private let stringLengths: Array<Bool>
    private let arrayListSizes: Array<Bool>
    private let methods: Array<ArenaArrayMethod>
    private let touched = ArrayList<Int64>()
    private let written: Array<Bool>
    private let symbolic = HashMap<UInt64, UInt8>()
    private let symbolicGap = HashMap<UInt64, UInt64>()
    private let symbolicValues: Array<Bool>
    private let expired = ArrayList<UInt64>()
    private let assumed = ArrayList<(UInt64, UInt8)>()
    private let assumedGaps = ArrayList<(UInt64, UInt64)>()
    private var inputs: ArenaRangeInputs
    private let visits: Array<Int64>
    private let work: ArenaRpoWorklist
    private var ascendingBlock: BlockId = ARENA_INVALID_ID
    private var widenedAny: Bool = false
    private var narrowing = false

    public init(body: ChirFuncArena, refine!: Bool = true, targetPtrBits!: UInt64 = UInt64(sizeOf<IntNative>() * 8)) {
        this(body, ArenaArrayNames((body.Types() as ChirTypeArena).getOrThrow().strings), refine, targetPtrBits)
    }

    init(body: ChirFuncArena, names: ArenaArrayNames, refine: Bool, targetPtrBits: UInt64,
        globalConsts!: Option<HashMap<GlobalId, ArenaGlobalConst>> = None) {
        this.body = body
        this.refine = refine
        this.targetPtrBits = targetPtrBits
        this.globalConsts = globalConsts
        let values = Int64(body.ValueCount())
        let formats = Array<ArenaNumber>(values, repeat: ArenaNumber(0))
        let kinds = Array<UInt8>(values, repeat: 0)
        let lengths = Array<Bool>(values, repeat: false)
        let strLengths = Array<Bool>(values, repeat: false)
        let listSizes = Array<Bool>(values, repeat: false)
        let tracked = Array<Bool>(values, repeat: false)
        let aggTracked = Array<Bool>(values, repeat: false)
        let methodTable = Array<ArenaArrayMethod>(Int64(body.ExprCount()), { i =>
            let row = body.ReadExpr(UInt32(i))
            if ((row.flags & ARENA_DELETED) != 0) { ArenaArrayMethod.Other }
            else { names.ArrayMethod(body, UInt32(i), ArenaExprKind(row.kind)) }
        })
        numbers = formats
        declaredKinds = kinds
        arrayLengths = lengths
        stringLengths = strLengths
        arrayListSizes = listSizes
        cells = tracked
        aggregateCells = aggTracked
        aggState = Array<ArenaAggFact>(values, repeat: ArenaAggFact.Empty)
        aggWritten = Array<Bool>(values, repeat: false)
        methods = methodTable
        written = Array<Bool>(values, repeat: false)
        symbolicValues = Array<Bool>(if (refine) { values } else { 0 }, repeat: false)
        let types = body.Types()
        initial = Array<ArenaInterval>(values, { i =>
            let value = body.ValueIdAt(UInt32(i))
            let row = body.ReadValue(value)
            let ty = if (row.typeId == ARENA_INVALID_ID) { TypeSlot() } else { types.ReadType(row.typeId) }
            let declared = ArenaNumber(ty.kind, targetPtrBits: targetPtrBits)
            kinds[i] = declared.kind
            var num = declared
            if (names.IsArrayType(types, ty)) {
                lengths[i] = true
                num = ArenaNumber(4)
            } else if (names.IsStringType(types, ty)) {
                strLengths[i] = true
                num = ArenaNumber(4)
            } else if (names.IsArrayListType(types, row.typeId)) {
                listSizes[i] = true
                num = ArenaNumber(4)
            }
            let privateCell = PrivateCell(body, methodTable, value, row)
            if (privateCell) {
                let cellType = types.ReadType(ArenaPayloadType(body, row.defExpr))
                num = ArenaNumber(cellType.kind, targetPtrBits: targetPtrBits)
                if (names.IsArrayType(types, cellType)) { num = ArenaNumber(4); lengths[i] = true }
                tracked[i] = num.width != 0 || num.IsFloat()
                if (!tracked[i] && (cellType.kind == UInt8(TypeKindIndex(TypeKind.TYPE_TUPLE)) ||
                    cellType.kind == UInt8(TypeKindIndex(TypeKind.TYPE_ENUM)))) {
                    aggTracked[i] = true
                }
            }
            formats[i] = num
            if (!privateCell && strLengths[i]) {
                return ArenaInterval(num.sign, num.Rank(0xFFFF_FFFFu64))
            }
            if (!privateCell && !lengths[i] && !listSizes[i] && ArenaValueTag(value) == ARENA_LITERAL) {
                let literal = types.ReadConstant(row.meta)
                if (literal.kind == 3 && declared.IsFloat()) {
                    let bits = CutOffHighBits(Float64.fromBits(literal.bits), ArenaWireTypeKind(declared.kind)).toBits()
                    return ArenaInterval(bits, bits)
                }
                if ((literal.kind == 1 || literal.kind == 2) && declared.width != 0) {
                    let rank = declared.Rank(literal.bits)
                    return ArenaInterval(rank, rank)
                }
            }
            num.Top()
        })
        state = initial.clone()
        let blocks = Int64(body.BlockCount())
        inputs = ArenaRangeInputs(blocks)
        visits = Array<Int64>(blocks, repeat: 0)
        let order = ArenaBlockOrder(body)
        work = ArenaRpoWorklist(order)
        if (body.RootGroup() != ARENA_INVALID_ID) { Seed(body.RootGroup()) }
        while (!work.IsEmpty()) {
            ascendingBlock = work.Pop()
            visits[Int64(ascendingBlock)]++
            Restore(ascendingBlock, inputs)
            Walk(ascendingBlock, None)
        }
        if (widenedAny) { Narrow(order) }
    }

    private func Narrow(order: ArenaBlockOrder): Unit {
        narrowing = true
        for (_ in 0..4) {
            // Compute F(previous) into fresh rows. Every reachable predecessor
            // transfers from the same post-fixpoint, including late backedges.
            let previous = inputs
            inputs = ArenaRangeInputs(visits.size)
            Seed(body.RootGroup())
            for (rank in 0..order.OrderCount()) {
                let block = order.BlockAt(rank)
                if (previous.reached[Int64(block)]) {
                    visits[Int64(block)]++
                    Restore(block, previous)
                    Walk(block, None)
                }
            }
            if (SameInputs(previous)) { break }
        }
        narrowing = false
    }

    private func SameInputs(previous: ArenaRangeInputs): Bool {
        for (b in 0..visits.size) {
            if (inputs.reached[b] != previous.reached[b]) { return false }
            if (!inputs.reached[b]) { continue }
            Restore(UInt32(b), previous)
            var count = 0i64
            var link = inputs.heads[b]
            while (link != ARENA_INVALID_ID) {
                let fact = inputs.facts[link]
                let old = state[fact.index]
                if (!old.Same(fact.bounds)) { return false }
                if (written[fact.index]) { count++ }
                link = fact.next
            }
            if (count != touched.size) { return false }
            count = 0
            link = inputs.aggHeads[b]
            while (link != ARENA_INVALID_ID) {
                let fact = inputs.aggFacts[link]
                if (!SameAgg(aggState[fact.index], fact.fact)) { return false }
                if (aggWritten[fact.index]) { count++ }
                link = fact.next
            }
            if (count != aggTouched.size) { return false }
            count = 0
            link = inputs.symbolicHeads[b]
            while (link != ARENA_INVALID_ID) {
                let fact = inputs.symbolicFacts[link]
                if ((symbolic.get(fact.pair) ?? ARENA_ORDER_UNKNOWN) != fact.order) { return false }
                if (fact.order != ARENA_ORDER_UNKNOWN) { count++ }
                link = fact.next
            }
            if (count != symbolic.size) { return false }
            count = 0
            link = inputs.gapHeads[b]
            while (link != ARENA_INVALID_ID) {
                let fact = inputs.gapFacts[link]
                if ((symbolicGap.get(fact.pair) ?? 0u64) != fact.gap) { return false }
                if (fact.gap != 0) { count++ }
                link = fact.next
            }
            if (count != symbolicGap.size) { return false }
        }
        return true
    }

    private static func PrivateCell(body: ChirFuncArena, methods: Array<ArenaArrayMethod>,
        value: ValId, row: ValSlot): Bool {
        if (row.defExpr == ARENA_INVALID_ID) { return false }
        let kind = ArenaKind(body, row.defExpr)
        if (kind != ExprKind.ALLOCATE && kind != ExprKind.TRY_ALLOCATE) { return false }
        let group = body.ReadBlock(body.ReadLink(row.defExpr).parent).group
        for (i in 0..row.userLen) {
            let e = body.User(value, i)
            if (body.ReadBlock(body.ReadLink(e).parent).group != group) { return false }
            match (ArenaKind(body, e)) {
                case ExprKind.DEBUGEXPR | ExprKind.LOAD => ()
                case ExprKind.STORE => if (body.Operand(e, 1) != value || body.Operand(e, 0) == value) { return false }
                case ExprKind.APPLY | ExprKind.TRY_APPLY =>
                    // Only the receiver may name this private array cell.
                    if (body.FirstSuccessor(e) < 2 || body.Operand(e, 1) != value) { return false }
                    for (j in 2u32..body.FirstSuccessor(e)) { if (body.Operand(e, j) == value) { return false } }
                    match (methods[Int64(e)]) {
                        case ArenaArrayMethod.Other => return false
                        case _ => ()
                    }
                case _ => return false
            }
        }
        return true
    }

    private func Seed(group: GroupId): Unit {
        let entry = ArenaCallableEntry(body, group)
        // A callable entry always receives the initial state, even if a
        // backedge reached it before its owning expression was replayed.
        if (entry != ARENA_INVALID_ID && (!IsReachable(entry) || inputs.heads[Int64(entry)] != ARENA_INVALID_ID ||
            inputs.aggHeads[Int64(entry)] != ARENA_INVALID_ID ||
            inputs.symbolicHeads[Int64(entry)] != ARENA_INVALID_ID ||
            inputs.gapHeads[Int64(entry)] != ARENA_INVALID_ID)) {
            inputs.heads[Int64(entry)] = ARENA_INVALID_ID
            inputs.aggHeads[Int64(entry)] = ARENA_INVALID_ID
            inputs.symbolicHeads[Int64(entry)] = ARENA_INVALID_ID
            inputs.gapHeads[Int64(entry)] = ARENA_INVALID_ID
            Queue(entry)
        }
    }

    private func MergeLambda(group: GroupId): Unit {
        let entry = ArenaCallableEntry(body, group)
        if (entry == ARENA_INVALID_ID) { return }
        let b = Int64(entry)
        if (!IsReachable(entry)) {
            for (i in touched) {
                if (!cells[i] && !state[i].Same(initial[i])) {
                    inputs.heads[b] = inputs.facts.Add(ArenaIncomingRange(i, state[i], inputs.heads[b]))
                }
            }
            for (i in aggTouched) {
                if (!aggregateCells[i] && !IsAggEmpty(aggState[i])) {
                    inputs.aggHeads[b] = inputs.aggFacts.Add(ArenaIncomingAgg(i, aggState[i], inputs.aggHeads[b]))
                }
            }
            Queue(entry)
            return
        }
        let widen = !narrowing && visits[b] >= 4
        var link = inputs.heads[b]
        while (link != ARENA_INVALID_ID) {
            var fact = inputs.facts[link]
            let incoming = if (cells[fact.index]) { initial[fact.index] } else { state[fact.index] }
            let (bounds, widened) = ArenaJoinFact(numbers[fact.index], fact.bounds, incoming, refine, widen)
            if (widened) { widenedAny = true }
            if (!bounds.Same(fact.bounds)) {
                fact.bounds = bounds
                inputs.facts[link] = fact
                Queue(entry)
            }
            link = fact.next
        }
        link = inputs.aggHeads[b]
        while (link != ARENA_INVALID_ID) {
            var fact = inputs.aggFacts[link]
            let incoming = if (aggregateCells[fact.index]) { ArenaAggFact.Unknown } else { aggState[fact.index] }
            let joined = JoinAgg(fact.fact, incoming)
            if (!SameAgg(joined, fact.fact)) {
                fact.fact = joined
                inputs.aggFacts[link] = fact
                Queue(entry)
            }
            link = fact.next
        }
    }

    private func Queue(block: BlockId): Unit {
        inputs.reached[Int64(block)] = true
        if (!narrowing) { work.Schedule(block) }
    }
    public func IsReachable(block: BlockId): Bool { inputs.reached[Int64(block)] }
    func StructuralOrder(): ArenaBlockOrder { work.order }
    @When[test]
    func VisitCount(block: BlockId): Int64 { visits[Int64(block)] }
    public func Range(value: ValId): ArenaInterval { state[ArenaIndexOfValue(value)] }

    private func Write(i: Int64, raw: ArenaInterval): Unit {
        let bounds = numbers[i].Normalize(raw)
        if (!written[i] && !initial[i].Same(bounds)) {
            written[i] = true
            touched.add(i)
        }
        state[i] = bounds
    }

    private func WriteAgg(i: Int64, fact: ArenaAggFact): Unit {
        if (!aggWritten[i] && !IsAggEmpty(fact)) {
            aggWritten[i] = true
            aggTouched.add(i)
        }
        aggState[i] = fact
    }

    func ExportConst(value: ValId, depth!: Int64 = 0): Option<ArenaGlobalConst> {
        if (value == ARENA_INVALID_ID || depth > 1) { return None }
        let idx = ArenaIndexOfValue(value)
        let num = Number(value)
        if (!arrayLengths[idx] && !stringLengths[idx] && !arrayListSizes[idx] && (num.width != 0 || num.IsFloat())) {
            let r = state[idx]
            if (r.Single()) { return Some(ArenaGlobalConst.Scalar(num.kind, r)) }
            return None
        }
        if (depth > 0) { return None }
        match (aggState[idx]) {
            case ArenaAggFact.TupleExpr(te) =>
                let count = Int64(body.FirstSuccessor(te))
                let elems = Array<Option<ArenaGlobalConst>>(count, { k => ExportConst(body.Operand(te, UInt32(k)), depth: depth + 1) })
                for (elem in elems) {
                    if (elem.isSome()) { return Some(ArenaGlobalConst.Aggregate(elems)) }
                }
                return None
            case ArenaAggFact.Global(_, _, gc) => return Some(gc)
            case _ => return None
        }
    }

    private func SymbolicPair(left: Int64, right: Int64): UInt64 {
        return (UInt64(min(left, right)) << 32) | UInt64(max(left, right))
    }

    private func DirectedPair(left: Int64, right: Int64): UInt64 {
        return (UInt64(left) << 32) | UInt64(right)
    }

    private func ForgetSymbolic(index: Int64): Unit {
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
    private func ForgetArrayListSymbolic(): Unit {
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

    private func SymbolicIndex(value: ValId, block: BlockId, until: ExprId): Int64 {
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

    private func MayMutateHeap(e: ExprId, kind: ExprKind): Bool {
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

    private func SnapshotIndex(value: ValId, block: BlockId, until: ExprId): Int64 {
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
    private func LoadedCell(value: ValId, block: BlockId, until: ExprId): Int64 {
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
    private func AffineOffset(value: ValId): (ValId, Int64) {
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
    private func StepBase(value: ValId, one: Bool): ValId {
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

    private func Compare(kind: ExprKind, left: ValId, right: ValId, block: BlockId, until: ExprId): ArenaInterval {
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

    private func RangeWithSymbolicBounds(i: Int64): ArenaInterval {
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

    func Number(value: ValId): ArenaNumber {
        if (value == ARENA_INVALID_ID) { return ArenaNumber(0) }
        let i = ArenaIndexOfValue(value)
        let kind = declaredKinds[i]
        let format = numbers[i]
        return if (kind == format.kind) { format } else { ArenaNumber(kind, targetPtrBits: targetPtrBits) }
    }

    func VArrayTarget(e: ExprId, outOfBounds!: (ArenaNumber, ArenaInterval, UInt64, UInt32) -> Unit = { _, _, _, _ => }): UInt32 {
        ArenaVArrayTarget(body, e, { index, length, dimension =>
            let num = Number(index)
            let range = RangeWithSymbolicBounds(ArenaIndexOfValue(index))
            let target = num.IndexTarget(range, length)
            if (target == 1) { outOfBounds(num, range, length, dimension) }
            target
        })
    }

    private func Restore(block: BlockId, from: ArenaRangeInputs): Unit {
        for (i in touched) { state[i] = initial[i]; written[i] = false }
        touched.clear()
        var link = from.heads[Int64(block)]
        while (link != ARENA_INVALID_ID) {
            let fact = from.facts[link]
            Write(fact.index, fact.bounds)
            link = fact.next
        }
        for (i in aggTouched) { aggState[i] = ArenaAggFact.Empty; aggWritten[i] = false }
        aggTouched.clear()
        link = from.aggHeads[Int64(block)]
        while (link != ARENA_INVALID_ID) {
            let fact = from.aggFacts[link]
            WriteAgg(fact.index, fact.fact)
            link = fact.next
        }
        symbolic.clear()
        link = from.symbolicHeads[Int64(block)]
        while (link != ARENA_INVALID_ID) {
            let fact = from.symbolicFacts[link]
            if (fact.order != ARENA_ORDER_UNKNOWN) { symbolic[fact.pair] = fact.order }
            link = fact.next
        }
        symbolicGap.clear()
        link = from.gapHeads[Int64(block)]
        while (link != ARENA_INVALID_ID) {
            let fact = from.gapFacts[link]
            if (fact.gap != 0) { symbolicGap[fact.pair] = fact.gap }
            link = fact.next
        }
    }

    private func Merge(block: BlockId): Unit {
        let b = Int64(block)
        if (!IsReachable(block)) {
            for (i in touched) {
                if (!state[i].Same(initial[i])) {
                    inputs.heads[b] = inputs.facts.Add(ArenaIncomingRange(i, state[i], inputs.heads[b]))
                }
            }
            for (i in aggTouched) {
                if (!IsAggEmpty(aggState[i])) {
                    inputs.aggHeads[b] = inputs.aggFacts.Add(ArenaIncomingAgg(i, aggState[i], inputs.aggHeads[b]))
                }
            }
            for ((pair, order) in symbolic) {
                inputs.symbolicHeads[b] = inputs.symbolicFacts.Add(ArenaSymbolicBound(pair, order, inputs.symbolicHeads[b]))
            }
            for ((pair, gap) in symbolicGap) {
                inputs.gapHeads[b] = inputs.gapFacts.Add(ArenaSymbolicGap(pair, gap, inputs.gapHeads[b]))
            }
            Queue(block)
            return
        }
        // Every cycle crosses a backward RPO edge. Forward edges can keep the
        // guard's exact bounds, even after repeated visits.
        let widen = !narrowing && visits[b] >= 4 && work.IsBackedge(ascendingBlock, block)
        var link = inputs.heads[b]
        while (link != ARENA_INVALID_ID) {
            var fact = inputs.facts[link]
            let (bounds, widened) = ArenaJoinFact(numbers[fact.index], fact.bounds, state[fact.index], refine, widen)
            if (widened) { widenedAny = true }
            if (!bounds.Same(fact.bounds)) {
                fact.bounds = bounds
                inputs.facts[link] = fact
                Queue(block)
            }
            link = fact.next
        }
        link = inputs.aggHeads[b]
        while (link != ARENA_INVALID_ID) {
            var fact = inputs.aggFacts[link]
            let joined = JoinAgg(fact.fact, aggState[fact.index])
            if (!SameAgg(joined, fact.fact)) {
                fact.fact = joined
                inputs.aggFacts[link] = fact
                Queue(block)
            }
            link = fact.next
        }
        link = inputs.symbolicHeads[b]
        while (link != ARENA_INVALID_ID) {
            var fact = inputs.symbolicFacts[link]
            if (fact.order != ARENA_ORDER_UNKNOWN) {
                let joined = fact.order | (symbolic.get(fact.pair) ?? ARENA_ORDER_UNKNOWN)
                if (joined != fact.order) {
                    fact.order = joined
                    inputs.symbolicFacts[link] = fact
                    Queue(block)
                }
            }
            link = fact.next
        }
        link = inputs.gapHeads[b]
        while (link != ARENA_INVALID_ID) {
            var fact = inputs.gapFacts[link]
            if (fact.gap != 0) {
                let incoming = symbolicGap.get(fact.pair) ?? 0u64
                var joined = min(fact.gap, incoming)
                if (widen && joined < fact.gap) { joined = if (incoming > 0) { 1u64 } else { 0u64 } }
                if (joined != fact.gap) {
                    fact.gap = joined
                    inputs.gapFacts[link] = fact
                    Queue(block)
                }
            }
            link = fact.next
        }
    }

    // The visitor sees the stable operand and result intervals. Edits must be
    // deferred until traversal completes.
    public func Visit(visit: (ExprId) -> Unit): Unit {
        VisitExpressions({ e, _, _ => visit(e) })
    }

    func VisitExpressions(visit: (ExprId, ExprKind, ExprSlot) -> Unit): Unit {
        for (b in 0..body.BlockCount()) {
            if (IsReachable(b)) { Restore(b, inputs); Walk(b, Some(visit)) }
        }
    }

    // Visits every structurally reachable block, for bodies no caller can enter.
    func VisitUncallable(visit: (ExprId) -> Unit): Unit {
        for (rank in 0..work.order.OrderCount()) {
            let block = work.order.BlockAt(rank)
            Restore(block, inputs)
            Walk(block, Some({ e, _, _ => visit(e) }))
        }
    }

    private func Walk(block: BlockId, visit: Option<(ExprId, ExprKind, ExprSlot) -> Unit>): Unit {
        var e = body.ReadBlock(block).firstExpr
        while (e != ARENA_INVALID_ID) {
            let row = body.ReadExpr(e)
            let kind = ArenaExprKind(row.kind)
            let result = row.result
            match (methods[Int64(e)]) {
                case ArenaArrayMethod.Init =>
                    let n = body.FirstSuccessor(e)
                    if (n >= 2) {
                        let i = ArenaIndexOfValue(body.Operand(e, 1))
                        if (cells[i] && arrayLengths[i]) {
                            let length = if (n == 2) { ArenaInterval(numbers[i].sign, numbers[i].sign) }
                                else if (n == 4 || n == 5) {
                                    let arg = body.Operand(e, if (n == 4) { 2u32 } else { 4u32 })
                                    if (Number(arg).kind == 4) { Range(arg) } else { numbers[i].Top() }
                                } else { numbers[i].Top() }
                            Write(i, length)
                        }
                    }
                case _ => ()
            }
            if (kind == ExprKind.STORE) {
                let cell = ArenaIndexOfValue(body.Operand(e, 1))
                if (cells[cell]) {
                    ForgetSymbolic(cell)
                    let src = body.Operand(e, 0)
                    Write(cell, if (arrayLengths[cell] && !arrayLengths[ArenaIndexOfValue(src)]) { numbers[cell].Top() } else { Range(src) })
                } else if (aggregateCells[cell]) {
                    let src = ArenaIndexOfValue(body.Operand(e, 0))
                    WriteAgg(cell, if (IsAggEmpty(aggState[src])) { ArenaAggFact.Unknown } else { aggState[src] })
                }
            } else if (result != ARENA_INVALID_ID) {
                let i = ArenaIndexOfValue(result)
                let bounds = if (cells[i]) { numbers[i].Top() }
                    else if (stringLengths[i]) { ArenaInterval(numbers[i].sign, numbers[i].Rank(0xFFFF_FFFFu64)) }
                    else { Evaluate(e, kind, numbers[i]) }
                // The same SSA definition may execute again on a loop.
                ForgetSymbolic(i)
                Write(i, bounds)
                // Unsigned `x % n` (with `n > 0`) and nonnegative signed `x % n` (with `n > 0`)
                // strictly satisfy `0 <= result < n`, feeding downstream bounds-check elision
                // such as `arr[hash % arr.size]`.
                let plainKind = PlainExprKind(kind)
                if (refine && plainKind == ExprKind.MOD && !cells[i] && body.FirstSuccessor(e) >= 2 &&
                    numbers[i].width > 1) {
                    let lhsOp = body.Operand(e, 0)
                    let rhsOp = body.Operand(e, 1)
                    let num = numbers[i]
                    if (Number(lhsOp).kind == num.kind && Number(rhsOp).kind == num.kind) {
                        let lhsRange = Range(lhsOp)
                        let rhsRange = Range(rhsOp)
                        let strictPositiveDivisor = if (num.sign == 0) { rhsRange.lo > 0 }
                            else { lhsRange.lo >= num.sign && rhsRange.lo > num.sign }
                        if (strictPositiveDivisor) {
                            let rhsIdx = SymbolicIndex(rhsOp, block, e)
                            if (rhsIdx != i && numbers[rhsIdx].width == num.width && numbers[rhsIdx].sign == num.sign) {
                                symbolicValues[i] = true
                                symbolicValues[rhsIdx] = true
                                let pair = SymbolicPair(i, rhsIdx)
                                let edge = if (i < rhsIdx) { ARENA_ORDER_LT } else { ARENA_ORDER_GT }
                                symbolic[pair] = (symbolic.get(pair) ?? ARENA_ORDER_UNKNOWN) & edge
                                let dir = DirectedPair(i, rhsIdx)
                                if ((symbolicGap.get(dir) ?? 0u64) < 1u64) { symbolicGap[dir] = 1u64 }
                            }
                        }
                    }
                }
                let agg = EvaluateAgg(e, kind)
                if (!IsAggEmpty(agg) || aggWritten[i]) { WriteAgg(i, agg) }
            }
            if (MayMutateHeap(e, kind)) { ForgetArrayListSymbolic() }
            let terminator = ArenaOpcodeIsTerminator(row.kind)
            if (let Some(action) <- visit) { action(e, kind, row) }
            else {
                let groups = body.OwnedGroups(e)
                for (j in 0..groups.len) { MergeLambda(body.IdAt(groups, j)) }
                if (terminator) { Edges(e, kind, block) }
            }
            // Nothing-valued non-null instructions cannot complete normally. An allocation of
            // a Nothing cell yields a reference and does complete, so use the declared kind.
            if (!terminator && result != ARENA_INVALID_ID &&
                declaredKinds[ArenaIndexOfValue(result)] == UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING)) &&
                kind != ExprKind.CONSTANT) { break }
            e = body.ReadLink(e).next
        }
    }

    // Mirrors cangjie_compiler ValueAnalysis.h:935-952,1476-1494 (PropagateWithoutChildren):
    // track direct tuple/enum aggregate children (path length 1), not nested aggregates.
    private func EvaluateAgg(e: ExprId, kind: ExprKind): ArenaAggFact {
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

    private func Evaluate(e: ExprId, kind: ExprKind, num: ArenaNumber): ArenaInterval {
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

    private func Edges(e: ExprId, kind: ExprKind, block: BlockId): Unit {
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
