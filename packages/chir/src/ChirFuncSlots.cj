package cjcj::chir

let ARENA_ATTACHED: UInt16 = 1
let ARENA_CONNECTED: UInt16 = 2
let ARENA_DELETED: UInt16 = 4
let ARENA_WIDE: UInt16 = 8
let ARENA_EXPR_METADATA: UInt16 = 16
let ARENA_DETACHED_PARAMETER: UInt32 = UInt32.Max - 1
public let ARENA_LANDING_PAD: UInt16 = 1

public struct ExprSlot {
    public var packedLoc: UInt64 = 0
    public var op0: ValId = ARENA_INVALID_ID
    public var op1: ValId = ARENA_INVALID_ID
    public var extraOpStart: UInt32 = 0
    public var result: ValId = ARENA_INVALID_ID
    public var payloadIdx: UInt32 = ARENA_INVALID_ID
    public var extraOpLen: UInt16 = 0
    public var flags: UInt16 = 0
    public var firstSuccessor: UInt16 = 0
    public var kind: UInt8 = 0
    public var inlineCount: UInt8 = 0
}

public struct ExprLink {
    public var parent: BlockId = ARENA_INVALID_ID
    public var prev: ExprId = ARENA_INVALID_ID
    public var next: ExprId = ARENA_INVALID_ID
}

public struct BlockSlot {
    public var loc: UInt64 = 0
    public var firstExpr: ExprId = ARENA_INVALID_ID
    public var lastExpr: ExprId = ARENA_INVALID_ID
    public var exprCount: UInt32 = 0
    public var predStart: UInt32 = 0
    public var predLen: UInt32 = 0
    public var group: GroupId = ARENA_INVALID_ID
    public var value: ValId = ARENA_INVALID_ID
    public var flags: UInt16 = 0
}

public struct ValSlot {
    public var attrBits: UInt64 = 0
    public var typeId: ChirTypeId = ARENA_INVALID_ID
    public var defExpr: ExprId = ARENA_INVALID_ID
    public var singleUser: ExprId = ARENA_INVALID_ID
    public var extraUserStart: UInt32 = 0
    public var userLen: UInt32 = 0
    public var meta: UInt32 = ARENA_INVALID_ID
}

public struct GroupSlot {
    public var loc: UInt64 = 0
    public var entry: BlockId = ARENA_INVALID_ID
    public var blockStart: UInt32 = 0
    public var blockLen: UInt32 = 0
    public var ownerExpr: ExprId = ARENA_INVALID_ID
    public var paramStart: UInt32 = 0
    public var paramLen: UInt32 = 0
    public var returnValue: ValId = ARENA_INVALID_ID
    public var value: ValId = ARENA_INVALID_ID
    public var name: StrId = ARENA_INVALID_ID
    public var flags: UInt32 = 0
}

public func ArenaOpcodeIsTerminator(kind: UInt8): Bool {
    (kind >= UInt8(ExprKindIndex(ExprKind.GOTO)) && kind <= UInt8(ExprKindIndex(ExprKind.TRY_RAW_ARRAY_ALLOCATE))) ||
        kind == UInt8(ExprKindIndex(ExprKind.EXCLAVE))
}

func ArenaOpcodeAllowsSuccessors(kind: UInt8, count: UInt32): Bool {
    return match (kind) {
        case 1 => count == 1
        case 3 => count >= 1
        case 8 => count <= 1
        case _ =>
            if (kind == 2 || (kind >= 5 && kind <= 22)) { count == 2 }
            else { count == 0 }
    }
}

private let arenaExprKinds: Array<ExprKind> = [
    ExprKind.INVALID, ExprKind.GOTO, ExprKind.BRANCH, ExprKind.MULTIBRANCH, ExprKind.EXIT,
    ExprKind.TRY_APPLY, ExprKind.TRY_INVOKE, ExprKind.TRY_INVOKESTATIC, ExprKind.RAISE_EXCEPTION, ExprKind.TRY_NEG,
    ExprKind.TRY_ADD, ExprKind.TRY_SUB, ExprKind.TRY_MUL, ExprKind.TRY_DIV, ExprKind.TRY_MOD,
    ExprKind.TRY_EXP, ExprKind.TRY_LSHIFT, ExprKind.TRY_RSHIFT, ExprKind.TRY_SPAWN, ExprKind.TRY_NUMERIC_CAST,
    ExprKind.TRY_INTRINSIC, ExprKind.TRY_ALLOCATE, ExprKind.TRY_RAW_ARRAY_ALLOCATE, ExprKind.NEG, ExprKind.NOT,
    ExprKind.BITNOT, ExprKind.ADD, ExprKind.SUB, ExprKind.MUL, ExprKind.DIV,
    ExprKind.MOD, ExprKind.EXP, ExprKind.LSHIFT, ExprKind.RSHIFT, ExprKind.BITAND,
    ExprKind.BITOR, ExprKind.BITXOR, ExprKind.LT, ExprKind.GT, ExprKind.LE,
    ExprKind.GE, ExprKind.EQUAL, ExprKind.NOTEQUAL, ExprKind.AND, ExprKind.OR,
    ExprKind.ALLOCATE, ExprKind.LOAD, ExprKind.STORE, ExprKind.GET_ELEMENT_REF, ExprKind.GET_ELEMENT_BY_NAME,
    ExprKind.STORE_ELEMENT_REF, ExprKind.STORE_ELEMENT_BY_NAME, ExprKind.FORIN_RANGE, ExprKind.FORIN_ITER, ExprKind.FORIN_CLOSED_RANGE,
    ExprKind.LAMBDA, ExprKind.CONSTANT, ExprKind.DEBUGEXPR, ExprKind.TUPLE, ExprKind.FIELD,
    ExprKind.FIELD_BY_NAME, ExprKind.APPLY, ExprKind.INVOKE, ExprKind.INVOKESTATIC, ExprKind.INSTANCEOF,
    ExprKind.CLASS_STATIC_CAST, ExprKind.NUMERIC_CAST, ExprKind.GET_EXCEPTION, ExprKind.RAW_ARRAY_ALLOCATE, ExprKind.RAW_ARRAY_LITERAL_INIT,
    ExprKind.RAW_ARRAY_INIT_BY_VALUE, ExprKind.VARRAY, ExprKind.VARRAY_BUILDER, ExprKind.INTRINSIC, ExprKind.SPAWN,
    ExprKind.GET_INSTANTIATE_VALUE, ExprKind.BOX, ExprKind.UNBOX_TO_VALUE, ExprKind.CAST_TO_GENERIC, ExprKind.CAST_TO_CONCRETE,
    ExprKind.UNBOX_TO_REF, ExprKind.GET_RTTI, ExprKind.GET_RTTI_STATIC, ExprKind.START_REGION, ExprKind.END_REGION,
    ExprKind.EXCLAVE, ExprKind.INLINE_ASM
]

public func ArenaExprKind(ordinal: UInt8): ExprKind {
    arenaExprKinds[ArenaIndex(UInt32(ordinal), UInt32(arenaExprKinds.size))]
}
