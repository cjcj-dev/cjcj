package cjcj::chir.opt

import cjcj::chir.*

protected func ArenaOptRef(types: ChirTypeArena, base: ChirTypeId): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))
    return types.ResolveOptType(row, [base])
}

protected func ArenaOptLiteral(body: ChirFuncArena, typeId: ChirTypeId, kind: LiteralKind, bits!: UInt64 = 0): ValId {
    let types = (body.Types() as ChirTypeArena).getOrThrow()
    var row = ConstSlot()
    row.typeId = typeId
    row.kind = UInt8(LiteralKindIndex(kind))
    row.bits = bits
    return body.CreateValue(ARENA_LITERAL, typeId, meta: types.InternConstant(row))
}

func ArenaOptFunctionNamed(types: ChirTypeReader, fn: FuncSlot, packageName: String,
    ownerName: String, name: String): Bool {
    if (fn.sourceName == ARENA_INVALID_ID || fn.packageName == ARENA_INVALID_ID ||
        types.ReadString(fn.sourceName) != name || types.ReadString(fn.packageName) != packageName) { return false }
    if (fn.owner == ARENA_INVALID_ID) { return ownerName.isEmpty() }
    let owner = types.ReadDefinition(fn.owner)
    return owner.sourceName != ARENA_INVALID_ID && types.ReadString(owner.sourceName) == ownerName
}

func ArenaSetFuncAttr(types: ChirTypeArena, id: FuncId, attr: Attribute): Unit {
    var row = types.ReadFunction(id)
    let index = AttributeIndex(attr)
    let mask = 1u64 << UInt64(index % 64)
    if (index < 64) {
        if ((row.attrBits & mask) != 0) { return }
        row.attrBits |= mask
    } else {
        if ((row.attrHigh & mask) != 0) { return }
        row.attrHigh |= mask
    }
    types.SetFunction(id, row)
}

func ArenaIsConstructorFunc(types: ChirTypeReader, fn: FuncSlot): Bool {
    return !IsStaticInitFunc(types, fn) &&
        (fn.kind == UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) ||
        fn.kind == UInt8(FuncKindIndex(FuncKind.STRUCT_CONSTRUCTOR)) ||
        fn.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_CLASS_CONSTRUCTOR)) ||
        fn.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_STRUCT_CONSTRUCTOR))) &&
        !ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.STATIC)
}

func ArenaIsGenericOrThisType(types: ChirTypeReader, id: ChirTypeId): Bool {
    if (id == ARENA_INVALID_ID) { return false }
    let row = types.ReadType(id)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)) ||
        row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_THIS))) { return true }
    for (i in 0..row.argLen) {
        if (ArenaIsGenericOrThisType(types, types.TypeArgument(id, i))) { return true }
    }
    return false
}

func ArenaIsScalarType(types: ChirTypeReader, id: ChirTypeId): Bool {
    if (id == ARENA_INVALID_ID) { return false }
    let kind = ArenaWireTypeKind(types.ReadType(id).kind)
    let idx = TypeKindIndex(kind)
    return (idx >= TypeKindIndex(TypeKind.TYPE_INT8) && idx <= TypeKindIndex(TypeKind.TYPE_FLOAT64)) ||
        kind == TypeKind.TYPE_BOOLEAN || kind == TypeKind.TYPE_RUNE
}

// Type arguments are interned before their parent, and neither their IDs nor the kind changes.
func ArenaInlineConcreteTypes(types: ChirTypeArena): Array<Bool> {
    let concrete = Array<Bool>(Int64(types.TypeCount()), repeat: false)
    for (i in 0..concrete.size) {
        let id = UInt32(i)
        let row = types.ReadType(id)
        if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_THIS)) ||
            row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) { continue }
        concrete[i] = true
        for (j in 0..row.argLen) {
            if (!concrete[Int64(types.TypeArgument(id, j))]) {
                concrete[i] = false
                break
            }
        }
    }
    return concrete
}

func ArenaOptClearWirePredecessors(pkg: ChirArenaPackage, body: ChirFuncArena): Unit {
    let orders = pkg.wireMetadata.predecessorOrder
    if (orders.isEmpty()) { return }
    let prefix = UInt64(body.FunctionId()) << 32
    for (block in 0..body.BlockCount()) { orders.remove(prefix | UInt64(block)) }
}

func ArenaOptRetargetReturnSlots(body: ChirFuncArena, from: ValId, to: ValId): Unit {
    for (id in 0..body.GroupCount()) {
        let group = body.ReadGroup(id)
        if (group.returnValue == from) {
            body.SetGroupParameters(id, ArenaOptParameters(body, group), returnValue: to)
        }
    }
}

func ArenaInlineIntrinsicThrowingForm(body: ChirBodyReader, expr: ExprId): ExprKind {
    return match (ArenaPayloadIntrinsic(body, expr)) {
        case IntrinsicKind.ARRAY_GET | IntrinsicKind.ARRAY_SET | IntrinsicKind.VARRAY_GET |
            IntrinsicKind.VARRAY_SET |
            IntrinsicKind.ARRAY_ACQUIRE_RAW_DATA | IntrinsicKind.ARRAY_RELEASE_RAW_DATA => ExprKind.TRY_INTRINSIC
        case IntrinsicKind.ARRAY_SIZE | IntrinsicKind.ARRAY_GET_UNCHECKED |
            IntrinsicKind.ARRAY_SET_UNCHECKED | IntrinsicKind.ARRAY_GET_REF_UNCHECKED |
            IntrinsicKind.BEGIN_CATCH => ExprKind.INTRINSIC
        case _ => ExprKind.INVALID
    }
}
