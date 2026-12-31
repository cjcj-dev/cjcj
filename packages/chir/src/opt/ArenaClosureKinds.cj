package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*

let ccFuncKind = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
let ccRefKind = UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))
let ccClassKind = UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))
let ccGenericKind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
let ccBoxKind = UInt8(TypeKindIndex(TypeKind.TYPE_BOXTYPE))
let ccThisKind = UInt8(TypeKindIndex(TypeKind.TYPE_THIS))
let ccGenericMethod = "$GenericVirtualFunc"
let ccInstMethod = "$InstVirtualFunc"

let ccApplyKind = UInt8(ExprKindIndex(ExprKind.APPLY))
let ccTryApplyKind = UInt8(ExprKindIndex(ExprKind.TRY_APPLY))
private let ccInvokeKind = UInt8(ExprKindIndex(ExprKind.INVOKE))
private let ccTryInvokeKind = UInt8(ExprKindIndex(ExprKind.TRY_INVOKE))
private let ccInvokeStaticKind = UInt8(ExprKindIndex(ExprKind.INVOKESTATIC))
private let ccTryInvokeStaticKind = UInt8(ExprKindIndex(ExprKind.TRY_INVOKESTATIC))
let ccLambdaKind = UInt8(ExprKindIndex(ExprKind.LAMBDA))
let ccCastKind = UInt8(ExprKindIndex(ExprKind.CLASS_STATIC_CAST))
let ccBoxExprKind = UInt8(ExprKindIndex(ExprKind.BOX))
let ccUnboxExprKind = UInt8(ExprKindIndex(ExprKind.UNBOX_TO_VALUE))
let ccFieldKind = UInt8(ExprKindIndex(ExprKind.FIELD))
let ccGetElemRefKind = UInt8(ExprKindIndex(ExprKind.GET_ELEMENT_REF))
let ccStoreKind = UInt8(ExprKindIndex(ExprKind.STORE))
let ccStoreElemRefKind = UInt8(ExprKindIndex(ExprKind.STORE_ELEMENT_REF))
let ccTupleKind = UInt8(ExprKindIndex(ExprKind.TUPLE))
let ccRawArrayInitKind = UInt8(ExprKindIndex(ExprKind.RAW_ARRAY_INIT_BY_VALUE))
let ccRawArrayLiteralKind = UInt8(ExprKindIndex(ExprKind.RAW_ARRAY_LITERAL_INIT))
let ccIntrinsicKind = UInt8(ExprKindIndex(ExprKind.INTRINSIC))
let ccTryIntrinsicKind = UInt8(ExprKindIndex(ExprKind.TRY_INTRINSIC))
let ccSpawnKind = UInt8(ExprKindIndex(ExprKind.SPAWN))
let ccTrySpawnKind = UInt8(ExprKindIndex(ExprKind.TRY_SPAWN))

let ccDefFlagClosure: UInt8 = 1u8
let ccDefFlagSpecialized: UInt8 = 2u8
let ccDefFlagGeneric: UInt8 = 4u8
let ccDefFlagModalBox: UInt8 = 8u8

enum ClosureClassKind {
    | GENERIC_BASE
    | SPECIALIZED_BASE
    | ENV_IMPL
    | ADAPTER
    | CAPTURED_BOX
}

func IsDirectCallCode(kind: UInt8): Bool {
    kind == ccApplyKind || kind == ccTryApplyKind
}

func IsDispatchCode(kind: UInt8): Bool {
    kind == ccInvokeKind || kind == ccTryInvokeKind ||
        kind == ccInvokeStaticKind || kind == ccTryInvokeStaticKind
}

let arenaClosureTypeKinds = [
    TypeKind.TYPE_INVALID, TypeKind.TYPE_INT8, TypeKind.TYPE_INT16, TypeKind.TYPE_INT32, TypeKind.TYPE_INT64,
    TypeKind.TYPE_INT_NATIVE, TypeKind.TYPE_UINT8, TypeKind.TYPE_UINT16, TypeKind.TYPE_UINT32, TypeKind.TYPE_UINT64,
    TypeKind.TYPE_UINT_NATIVE, TypeKind.TYPE_FLOAT16, TypeKind.TYPE_FLOAT32, TypeKind.TYPE_FLOAT64, TypeKind.TYPE_RUNE,
    TypeKind.TYPE_BOOLEAN, TypeKind.TYPE_UNIT, TypeKind.TYPE_NOTHING, TypeKind.TYPE_VOID, TypeKind.TYPE_TUPLE,
    TypeKind.TYPE_STRUCT, TypeKind.TYPE_ENUM, TypeKind.TYPE_FUNC, TypeKind.TYPE_CLASS, TypeKind.TYPE_RAWARRAY,
    TypeKind.TYPE_VARRAY, TypeKind.TYPE_CPOINTER, TypeKind.TYPE_CSTRING, TypeKind.TYPE_GENERIC, TypeKind.TYPE_REFTYPE,
    TypeKind.TYPE_BOXTYPE, TypeKind.TYPE_THIS
]

func AppendArrays<T>(first: Array<T>, second: Array<T>): Array<T> {
    return Array<T>(first.size + second.size, { i =>
        if (i < first.size) { first[i] } else { second[i - first.size] }
    })
}

// Most bodies need no edits. Allocate a list only on the first match.
func AppendClosureItem<T>(items: Option<ArrayList<T>>, item: T): ArrayList<T> {
    let list = items ?? ArrayList<T>()
    list.add(item)
    return list
}
