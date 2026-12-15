package cjcj::chir

@OverflowWrapping
func HashCombine(seed: Int64, value: Int64): Int64 {
    return seed ^ (value + 0x9e3779b9 + (seed << 6) + (seed >> 2))
}

// The wire format and CodeGen expose these 32-bit IDs. Keep packed storage
// at that boundary and decode payload fields through domain-specific views.
public type ExprId = UInt32
public type ValId = UInt32
public type BlockId = UInt32
public type GroupId = UInt32
public type ChirTypeId = UInt32
public type StrId = UInt32
public type FuncId = UInt32
public type GlobalId = UInt32
public type DefId = UInt32
public type ConstId = UInt32

public let ARENA_INVALID_ID: UInt32 = 0xFFFF_FFFFu32

// Optional fields use all ones. Tagged ValIds occupy a different ID domain.
public let ARENA_PROVISIONAL_BIT: UInt32 = 0x80000000u32

public func ArenaIsProvisionalId(id: UInt32): Bool {
    id != ARENA_INVALID_ID && (id & ARENA_PROVISIONAL_BIT) != 0
}

public func ArenaProvisionalIndex(id: UInt32): Int64 {
    ArenaRequire(ArenaIsProvisionalId(id), "expected provisional arena ID")
    return Int64(id ^ ARENA_PROVISIONAL_BIT)
}

func ArenaRemapId(id: UInt32, mapping: Array<UInt32>): UInt32 {
    if (!ArenaIsProvisionalId(id)) { return id }
    let mapped = mapping[ArenaProvisionalIndex(id)]
    ArenaRequire(mapped < ARENA_PROVISIONAL_BIT, "expected committed arena ID")
    return mapped
}

public let ARENA_LOCAL: UInt8 = 0
public let ARENA_PARAMETER: UInt8 = 1
public let ARENA_LITERAL: UInt8 = 2
public let ARENA_GLOBAL: UInt8 = 3
public let ARENA_FUNCTION: UInt8 = 4
public let ARENA_BLOCK: UInt8 = 5
public let ARENA_GROUP: UInt8 = 6
public let ARENA_GROUP_FLAG_DELETED: UInt32 = 1

let ARENA_VALUE_LIMIT: UInt32 = 1u32 << 29

public func ArenaValueTag(id: ValId): UInt8 { UInt8(id >> 29) }
public func ArenaValueIndex(id: ValId): UInt32 { id & (ARENA_VALUE_LIMIT - 1) }

public struct ArenaSpan {
    public let start: UInt32
    public let len: UInt32

    public init(start!: UInt32 = 0, len!: UInt32 = 0) {
        this.start = start
        this.len = len
    }

    public func Pack(): UInt64 { (UInt64(len) << 32) | UInt64(start) }

    public static func Unpack(word: UInt64): ArenaSpan {
        ArenaSpan(start: UInt32(word & 0xFFFF_FFFFu64), len: UInt32(word >> 32))
    }
}

// Kinds 1 through 14 use the CR01 annotation ordinals. Kind 15 is an
// ordered span of GlobalIds for annotation factories. For optional values,
// present records presence and bits carries the scalar or arena ID.
public struct ArenaAnnotationSlot {
    public let kind: UInt8
    public let bits: UInt64
    public let present: Bool

    public init(kind: UInt8, bits: UInt64, present!: Bool = true) {
        this.kind = kind
        this.bits = bits
        this.present = present
    }
}

// Readers return scalar rows by value. Offsets in rows are local to the reader.
public interface ChirTypeReader {
    func GetObjectTy(): ChirTypeId
    func GetAnyTy(): ChirTypeId
    func GetSourceFileName(fileId: UInt32): String
    func ExtendsOf(defId: DefId): Array<DefId>
    func ExtendsOfBuiltin(kind: TypeKind): Array<DefId>
    func TypeCount(): UInt32
    func ReadType(id: ChirTypeId): TypeSlot
    func TypeArgument(id: ChirTypeId, index: UInt32): ChirTypeId
    func TypeAuxiliary(id: ChirTypeId, index: UInt32): ChirTypeId
    func ReadString(id: StrId): String
    func ReadFunction(id: FuncId): FuncSlot
    func ReadGlobal(id: GlobalId): GlobalSlot
    func ReadDefinition(id: DefId): DefSlot
    func ReadEnumConstructor(id: UInt32): ArenaEnumConstructorSlot
    func DecodeEnumConstructorAnnoInfo(id: UInt32): AnnoInfo
    func PackageInitFuncId(): FuncId
    func PackageLiteralInitFuncId(): FuncId
    func DecodeFunctionLocation(packed: UInt64): DebugLocation
    func ReadConstant(id: ConstId): ConstSlot
    func ReadMember(id: UInt32): ArenaMemberSlot
    func ReadVTable(id: UInt32): ArenaVTableSlot
    func ReadVirtualMethod(id: UInt32): ArenaVirtualMethodSlot
    func DeclarationIdAt(span: ArenaSpan, index: UInt32): UInt32
}

public interface ChirBodyReader {
    func Types(): ChirTypeReader
    func FunctionId(): FuncId
    func RootGroup(): GroupId
    func ExprCount(): UInt32
    func ValueCount(): UInt32
    func BlockCount(): UInt32
    func GroupCount(): UInt32
    func ReadExpr(id: ExprId): ExprSlot
    func ReadLink(id: ExprId): ExprLink
    func ReadValue(id: ValId): ValSlot
    func ValueIdAt(index: UInt32): ValId
    func ReadBlock(id: BlockId): BlockSlot
    func ReadGroup(id: GroupId): GroupSlot
    func IsTerminator(id: ExprId): Bool
    func IsDeleted(id: ExprId): Bool
    func OperandCount(id: ExprId): UInt32
    func FirstSuccessor(id: ExprId): UInt32
    func Operand(id: ExprId, index: UInt32): ValId
    func User(id: ValId, index: UInt32): ExprId
    func Predecessor(id: BlockId, index: UInt32): BlockId
    func IdAt(span: ArenaSpan, index: UInt32): UInt32
    func Payload(id: ExprId): ArenaSpan
    func WordAt(span: ArenaSpan, index: UInt32): UInt64
    func OwnedGroups(id: ExprId): ArenaSpan
    func CatchTypes(id: BlockId): ArenaSpan
    func ValueAttributes(id: ValId): (UInt64, UInt64)
    func ExprAttributes(id: ExprId): (UInt64, UInt64)
    func ExprAnnotations(id: ExprId): ArenaSpan
    func ValueAnnotations(id: ValId): ArenaSpan
    func ReadAnnotation(span: ArenaSpan, index: UInt32): ArenaAnnotationSlot
    func ValueNames(id: ValId): (StrId, StrId)
    func ValueLocation(id: ValId): UInt64
    func LambdaParameters(id: ExprId): ArenaSpan
    func LambdaReturnValue(id: ExprId): ValId
    func GetCapturedVariables(lambdaExpr: ExprId): Array<ValId>
    func GetDebugExpr(id: ValId): ExprId
    func ParameterDefault(id: ValId): FuncId
    func ParameterDefaultValue(id: ValId): ValId
    func DecodeLocation(packed: UInt64): DebugLocation
}

public interface ChirArenaEditor <: ChirBodyReader {
    func CreateValue(tag: UInt8, typeId: ChirTypeId, meta!: UInt32): ValId
    func CreateGroup(): GroupId
    func CreateBlock(group: GroupId): BlockId
    func SetRootGroup(group: GroupId): Unit
    func SetGroupEntry(group: GroupId, block: BlockId): Unit
    func SetGroupParameters(group: GroupId, parameters: Array<ValId>, returnValue!: ValId): Unit
    func SetOwnedGroups(expr: ExprId, groups: Array<GroupId>): Unit
    func SetValueMetadata(id: ValId, typeId: ChirTypeId, attrs: UInt64, high: UInt64,
        name!: StrId, sourceName!: StrId, loc!: UInt64): Unit
    func SetExprAnnotations(id: ExprId, annotations: Array<ArenaAnnotationSlot>): Unit
    func SetValueAnnotations(id: ValId, annotations: Array<ArenaAnnotationSlot>): Unit
    func SetExprAttributes(id: ExprId, low: UInt64, high: UInt64): Unit
    func SetParameterDefaultValue(id: ValId, helper: ValId): Unit
    func SetCatchTypes(block: BlockId, types: Array<ChirTypeId>, landingPad!: Bool): Unit
    func StoreIds(ids: Array<UInt32>): ArenaSpan
    func EncodeLocation(loc: DebugLocation): UInt64
    func AppendExpr(block: BlockId, kind: ExprKind, operands: Array<ValId>,
        result!: ValId, payload!: Array<UInt64>, loc!: UInt64): ExprId
    func InsertBefore(before: ExprId, kind: ExprKind, operands: Array<ValId>,
        result!: ValId, payload!: Array<UInt64>, loc!: UInt64): ExprId
    func ReplaceOperand(expr: ExprId, index: UInt32, value: ValId): Unit
    func ReplaceSuccessor(expr: ExprId, index: UInt32, block: BlockId): Unit
    func ReplaceUses(from: ValId, to: ValId): Unit
    func MoveExpr(expr: ExprId, block: BlockId, before!: ExprId): Unit
    func RemoveExpr(expr: ExprId): Unit
    func RemoveBlock(block: BlockId): Unit
    func RemoveGroup(group: GroupId): Unit
    func SetExprPayload(id: ExprId, payload: Array<UInt64>): Unit
    func SetExprLocation(id: ExprId, loc: UInt64): Unit
    func SetBlockAttributes(block: BlockId, low: UInt64, high: UInt64): Unit
    func UpdateValueType(id: ValId, typeId: ChirTypeId): Unit
    func DetachOwnedGroups(expr: ExprId): Array<GroupId>
    func Freeze(): ChirBodyReader
    func Freeze(verify!: Bool): ChirBodyReader
    func Unfreeze(): Unit
}

func ArenaRequire(condition: Bool, message: String): Unit {
    if (!condition) { throw IllegalArgumentException(message) }
}

func ArenaIndex(index: UInt32, size: UInt32): Int64 {
    ArenaRequire(index < size, "arena index out of bounds")
    return Int64(index)
}

func ArenaSpanIndex(span: ArenaSpan, index: UInt32, size: UInt32): UInt32 {
    ArenaRequire(index < span.len && UInt64(span.start) + UInt64(span.len) <= UInt64(size), "arena span out of bounds")
    return ArenaSpanIndex(span.start, index)
}

func ArenaSpanIndex(start: UInt32, index: UInt32): UInt32 {
    let offset = UInt64(start) + UInt64(index)
    ArenaRequire(offset < UInt64(ARENA_INVALID_ID), "arena span index out of bounds")
    return UInt32(offset)
}

// Storage is an Array<T> with a logical length and geometric growth. Slots and
// pool elements use scalar-only specializations of this buffer.
class ArenaBuffer<T> {
    private let empty: T
    private var data: Array<T> = Array<T>()
    var size: UInt32 = 0

    init(empty: T) { this.empty = empty }

    operator func [](index: UInt32): T { data[ArenaIndex(index, size)] }
    operator func [](index: UInt32, value!: T): Unit { data[ArenaIndex(index, size)] = value }

    func Reserve(count: UInt32): UInt32 {
        let start = size
        let end = UInt64(start) + UInt64(count)
        ArenaRequire(end <= UInt64(ARENA_INVALID_ID), "arena storage exhausted")
        if (end > UInt64(data.size)) {
            let capacity = min(UInt64(ARENA_INVALID_ID), max(end, max(8u64, UInt64(data.size) * 2)))
            let grown = Array<T>(Int64(capacity), repeat: empty)
            data.copyTo(grown, 0, 0, Int64(size))
            data = grown
        }
        size = UInt32(end)
        return start
    }

    func Add(value: T): UInt32 {
        let index = Reserve(1)
        data[Int64(index)] = value
        return index
    }

    func Append(values: Array<T>): ArenaSpan {
        ArenaRequire(values.size < Int64(ARENA_INVALID_ID), "arena span too large")
        let len = UInt32(values.size)
        if (len == 0) { return ArenaSpan() }
        let start = Reserve(len)
        values.copyTo(data, 0, Int64(start), values.size)
        return ArenaSpan(start: start, len: len)
    }

    func Clone(): ArenaBuffer<T> {
        let copy = ArenaBuffer<T>(empty)
        if (size > 0) {
            let cloned = Array<T>(Int64(size), repeat: empty)
            data.copyTo(cloned, 0, 0, Int64(size))
            copy.data = cloned
            copy.size = size
        }
        return copy
    }
}

// Payload words for each opcode. Span words use ArenaSpan.Pack. Unless a
// variant lists more fields, a scalar format uses one word.
public enum ArenaPayloadFormat {
    | Empty
    | Overflow
    | Type
    | IndexPath
    | NamePath
    | Apply
    | Dispatch
    | Intrinsic
    | Spawn
    | Branch
    | Switch
    | Instantiation
    | Debug
    | Lambda
}

public func ArenaOpcodePayload(kind: ExprKind): ArenaPayloadFormat {
    return match (kind) {
        case ExprKind.NEG | ExprKind.NOT | ExprKind.BITNOT | ExprKind.TRY_NEG |
            ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.DIV | ExprKind.MOD | ExprKind.EXP |
            ExprKind.LSHIFT | ExprKind.RSHIFT | ExprKind.BITAND | ExprKind.BITOR | ExprKind.BITXOR |
            ExprKind.LT | ExprKind.GT | ExprKind.LE | ExprKind.GE | ExprKind.EQUAL | ExprKind.NOTEQUAL |
            ExprKind.AND | ExprKind.OR | ExprKind.TRY_ADD | ExprKind.TRY_SUB | ExprKind.TRY_MUL |
            ExprKind.TRY_DIV | ExprKind.TRY_MOD | ExprKind.TRY_EXP | ExprKind.TRY_LSHIFT |
            ExprKind.TRY_RSHIFT | ExprKind.NUMERIC_CAST | ExprKind.TRY_NUMERIC_CAST => ArenaPayloadFormat.Overflow
        case ExprKind.ALLOCATE | ExprKind.TRY_ALLOCATE | ExprKind.RAW_ARRAY_ALLOCATE |
            ExprKind.TRY_RAW_ARRAY_ALLOCATE | ExprKind.INSTANCEOF | ExprKind.GET_RTTI_STATIC => ArenaPayloadFormat.Type
        // One word per index, with at least one index.
        case ExprKind.FIELD | ExprKind.GET_ELEMENT_REF | ExprKind.STORE_ELEMENT_REF => ArenaPayloadFormat.IndexPath
        case ExprKind.FIELD_BY_NAME | ExprKind.GET_ELEMENT_BY_NAME | ExprKind.STORE_ELEMENT_BY_NAME =>
            ArenaPayloadFormat.NamePath
        // Instantiated types, receiver type, super-call bit.
        case ExprKind.APPLY | ExprKind.TRY_APPLY => ArenaPayloadFormat.Apply
        // Instantiated types, receiver type, overflow, virtual slot presence and offset.
        case ExprKind.INVOKE | ExprKind.INVOKESTATIC | ExprKind.TRY_INVOKE | ExprKind.TRY_INVOKESTATIC =>
            ArenaPayloadFormat.Dispatch
        // Instantiated types and ordinal.
        case ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC => ArenaPayloadFormat.Intrinsic
        case ExprKind.SPAWN | ExprKind.TRY_SPAWN => ArenaPayloadFormat.Spawn
        case ExprKind.BRANCH => ArenaPayloadFormat.Branch
        // Source classification followed by the case values for successors 1..N.
        case ExprKind.MULTIBRANCH => ArenaPayloadFormat.Switch
        case ExprKind.GET_INSTANTIATE_VALUE => ArenaPayloadFormat.Instantiation
        case ExprKind.DEBUGEXPR => ArenaPayloadFormat.Debug
        // Signature, identifier, source name, flags, generics, default-helper host
        // parameter and generic declaration. The owned group stores parameters and return slot.
        case ExprKind.LAMBDA => ArenaPayloadFormat.Lambda
        case ExprKind.INVALID | ExprKind.GOTO | ExprKind.EXIT | ExprKind.RAISE_EXCEPTION | ExprKind.LOAD |
            ExprKind.STORE | ExprKind.FORIN_RANGE | ExprKind.FORIN_ITER | ExprKind.FORIN_CLOSED_RANGE |
            ExprKind.CONSTANT | ExprKind.TUPLE | ExprKind.CLASS_STATIC_CAST | ExprKind.GET_EXCEPTION |
            ExprKind.RAW_ARRAY_LITERAL_INIT | ExprKind.RAW_ARRAY_INIT_BY_VALUE | ExprKind.VARRAY |
            ExprKind.VARRAY_BUILDER | ExprKind.BOX | ExprKind.UNBOX_TO_VALUE | ExprKind.CAST_TO_GENERIC |
            ExprKind.CAST_TO_CONCRETE | ExprKind.UNBOX_TO_REF | ExprKind.GET_RTTI | ExprKind.START_REGION |
            ExprKind.END_REGION | ExprKind.EXCLAVE => ArenaPayloadFormat.Empty
    }
}
