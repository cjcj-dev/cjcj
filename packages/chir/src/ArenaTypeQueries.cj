package cjcj::chir

import std.collection.*
import cjcj::mangle.DecimalToManglingNumber

public func IsRef(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_REFTYPE) }
public func IsClass(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_CLASS) }
public func IsStruct(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_STRUCT) }
public func IsEnum(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_ENUM) }
public func IsGeneric(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_GENERIC) }
public func IsFunc(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_FUNC) }
public func IsTuple(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_TUPLE) }
public func IsRawArray(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_RAWARRAY) }
public func IsVArray(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_VARRAY) }
public func IsCPointer(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_CPOINTER) }
public func IsBox(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_BOXTYPE) }
public func IsUnit(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_UNIT) }
public func IsNothing(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_NOTHING) }
public func IsThis(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_THIS) }
public func IsCString(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_CSTRING) }
public func IsBoolean(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_BOOLEAN) }
public func IsRune(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_RUNE) }
public func IsVoid(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_VOID) }
public func IsInvalid(types: ChirTypeReader, id: ChirTypeId): Bool { ArenaOptKind(types, id, TypeKind.TYPE_INVALID) }

public func IsCustom(types: ChirTypeReader, id: ChirTypeId): Bool {
    IsClass(types, id) || IsStruct(types, id) || IsEnum(types, id)
}

private func ArenaInRange(types: ChirTypeReader, id: ChirTypeId, first: TypeKind, last: TypeKind): Bool {
    if (id == ARENA_INVALID_ID) { return false }
    let kind = Int64(types.ReadType(id).kind)
    kind >= TypeKindIndex(first) && kind <= TypeKindIndex(last)
}

public func IsPrimitive(types: ChirTypeReader, id: ChirTypeId): Bool {
    ArenaInRange(types, id, TypeKind.TYPE_INT8, TypeKind.TYPE_NOTHING)
}

public func IsInteger(types: ChirTypeReader, id: ChirTypeId): Bool {
    ArenaInRange(types, id, TypeKind.TYPE_INT8, TypeKind.TYPE_UINT_NATIVE)
}

public func IsSignedInteger(types: ChirTypeReader, id: ChirTypeId): Bool {
    ArenaInRange(types, id, TypeKind.TYPE_INT8, TypeKind.TYPE_INT_NATIVE)
}

public func IsUnsignedInteger(types: ChirTypeReader, id: ChirTypeId): Bool {
    ArenaInRange(types, id, TypeKind.TYPE_UINT8, TypeKind.TYPE_UINT_NATIVE)
}

public func IsFloat(types: ChirTypeReader, id: ChirTypeId): Bool {
    ArenaInRange(types, id, TypeKind.TYPE_FLOAT16, TypeKind.TYPE_FLOAT64)
}

public func IsNumeric(types: ChirTypeReader, id: ChirTypeId): Bool {
    id != ARENA_INVALID_ID && ArenaOptIsNumericKind(types.ReadType(id).typeKind)
}

public func IsClassOrArray(types: ChirTypeReader, id: ChirTypeId): Bool {
    IsClass(types, id) || IsRawArray(types, id)
}

public func IsClassRef(types: ChirTypeReader, id: ChirTypeId): Bool {
    IsRef(types, id) && IsClass(types, types.TypeArgument(id, 0))
}

public func IsCFunc(types: ChirTypeReader, id: ChirTypeId): Bool {
    IsFunc(types, id) && (types.ReadType(id).flags & 2) != 0
}

public func HasVarArg(types: ChirTypeReader, id: ChirTypeId): Bool {
    IsFunc(types, id) && (types.ReadType(id).flags & 1) != 0
}

public func IsValueType(types: ChirTypeReader, id: ChirTypeId): Bool {
    id != ARENA_INVALID_ID && (IsNothing(types, id) || ArenaOptIsValueKind(types.ReadType(id).typeKind))
}

public func IsReferenceType(types: ChirTypeReader, id: ChirTypeId): Bool {
    id != ARENA_INVALID_ID && ArenaOptIsReferenceKind(types.ReadType(id).typeKind)
}

public func IsReferenceTypeWithRefDims(types: ChirTypeReader, id: ChirTypeId, dims: Int64): Bool {
    ArenaOptRefDepth(types, id) == dims && IsReferenceType(types, StripAllRefs(types, id))
}

public func IsValueOrGenericTypeWithRefDims(types: ChirTypeReader, id: ChirTypeId, dims: Int64): Bool {
    let base = StripAllRefs(types, id)
    ArenaOptRefDepth(types, id) == dims && (IsValueType(types, base) || IsGeneric(types, base))
}

public func StripRef(types: ChirTypeReader, id: ChirTypeId): ChirTypeId {
    if (IsRef(types, id)) { types.TypeArgument(id, 0) } else { id }
}

public func StripAllRefs(types: ChirTypeReader, id: ChirTypeId): ChirTypeId { ArenaStripRefs(types, id) }

public func TypeArgsOf(types: ChirTypeReader, id: ChirTypeId): Array<ChirTypeId> {
    Array<ChirTypeId>(Int64(types.ReadType(id).argLen), { i => types.TypeArgument(id, UInt32(i)) })
}

public func DefOf(types: ChirTypeReader, id: ChirTypeId): DefId {
    if (id == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { types.ReadType(StripAllRefs(types, id)).defId }
}

public func ElementTypeOf(types: ChirTypeReader, id: ChirTypeId): ChirTypeId { types.TypeArgument(id, 0) }

public func ParamTypesOf(types: ChirTypeReader, id: ChirTypeId): Array<ChirTypeId> {
    Array<ChirTypeId>(Int64(types.ReadType(id).argLen) - 1, { i => types.TypeArgument(id, UInt32(i)) })
}

public func ReturnTypeOf(types: ChirTypeReader, id: ChirTypeId): ChirTypeId { ArenaFuncResult(types, id) }

private func ArenaCoreName(types: ChirTypeReader, def: DefSlot, name: String): Bool {
    def.packageName != ARENA_INVALID_ID && def.sourceName != ARENA_INVALID_ID &&
        types.ReadString(def.packageName) == "std.core" && types.ReadString(def.sourceName) == name
}

private func ArenaIsCore(types: ChirTypeReader, id: ChirTypeId, name: String): Bool {
    let def = DefOf(types, id)
    def != ARENA_INVALID_ID && ArenaCoreName(types, types.ReadDefinition(def), name)
}

public func IsAny(types: ChirTypeReader, id: ChirTypeId): Bool {
    IsClass(types, id) && (id == types.GetAnyTy() || ArenaIsCore(types, id, "Any"))
}

public func IsObject(types: ChirTypeReader, id: ChirTypeId): Bool {
    IsClass(types, id) && (id == types.GetObjectTy() || ArenaIsCore(types, id, "Object"))
}

public func IsStructArray(types: ChirTypeReader, id: ChirTypeId): Bool {
    IsStruct(types, StripRef(types, id)) && ArenaIsCore(types, id, "Array")
}

public func IsString(types: ChirTypeReader, id: ChirTypeId): Bool {
    if (!IsStruct(types, id)) { return false }
    let def = types.ReadDefinition(DefOf(types, id))
    if (ArenaCoreName(types, def, "String")) { return true }
    if (def.packageName == ARENA_INVALID_ID || def.name == ARENA_INVALID_ID ||
        types.ReadString(def.packageName) != "std.core") { return false }
    let name = types.ReadString(def.name)
    name == "String" || name == "_Cstd_core_String"
}

public func ArenaOptWithModal(types: ChirTypeInterner, id: ChirTypeId, modal: UInt8): ChirTypeId {
    ArenaModalView(types, id, modal, None)
}

private func ArenaModalView(types: ChirTypeInterner, id: ChirTypeId, modal: UInt8,
    visiting: Option<HashSet<ChirTypeId>>): ChirTypeId {
    if (id == ARENA_INVALID_ID) { return id }
    var row = types.ReadType(id)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE)) ||
        row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_BOXTYPE))) {
        let inner = types.TypeArgument(id, 0)
        let updated = ArenaModalView(types, inner, modal, visiting)
        return if (updated == inner) { id } else { types.ResolveOptType(row, [updated]) }
    }
    if (row.modal == modal) { return id }
    let args = Array<ChirTypeId>(Int64(row.argLen), { i => types.TypeArgument(id, UInt32(i)) })
    row.modal = modal
    let interned = types.ResolveOptType(row, args)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)) && row.auxLen != 0 &&
        types.ReadType(interned).auxLen == 0) {
        let active = visiting ?? HashSet<ChirTypeId>()
        if (!active.add(id)) { return interned }
        types.SetGenericBounds(interned, Array<ChirTypeId>(Int64(row.auxLen), { i =>
            ArenaModalView(types, types.TypeAuxiliary(id, UInt32(i)), modal, active)
        }))
        active.remove(id)
    }
    return interned
}

public func ArenaOptSameTypeIgnoringModal(types: ChirTypeReader, a: ChirTypeId, b: ChirTypeId): Bool {
    if (a == b) { return true }
    if (a == ARENA_INVALID_ID || b == ARENA_INVALID_ID) { return false }
    let left = types.ReadType(a)
    let right = types.ReadType(b)
    if (left.kind != right.kind || left.defId != right.defId || left.flags != right.flags ||
        left.auxBits != right.auxBits || left.argLen != right.argLen) { return false }
    if (left.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) {
        let same = if (left.nameId != ARENA_INVALID_ID || right.nameId != ARENA_INVALID_ID) {
            left.nameId == right.nameId
        } else {
            left.binderId == right.binderId
        }
        if (!same) { return false }
    }
    for (i in 0..left.argLen) {
        if (!ArenaOptSameTypeIgnoringModal(types, types.TypeArgument(a, i), types.TypeArgument(b, i))) {
            return false
        }
    }
    return true
}

public func ArenaOptSameType(types: ChirTypeReader, a: ChirTypeId, b: ChirTypeId): Bool {
    if (a == b) { return true }
    if (a == ARENA_INVALID_ID || b == ARENA_INVALID_ID) { return false }
    let left = types.ReadType(a)
    var right = types.ReadType(b)
    // Importing a modal variant and applying its modal during substitution can
    // produce separate binders for the same named generic.
    if (left.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)) && left.nameId != ARENA_INVALID_ID) {
        right.binderId = left.binderId
    }
    if (!ArenaSameTypeDescriptor(left, right) || left.argLen != right.argLen) { return false }
    for (i in 0..left.argLen) {
        if (!ArenaOptSameType(types, types.TypeArgument(a, i), types.TypeArgument(b, i))) { return false }
    }
    return true
}

public func ArenaOptSubstitute(types: ChirTypeInterner, id: ChirTypeId, bindings: HashMap<ChirTypeId, ChirTypeId>): ChirTypeId {
    if (id == ARENA_INVALID_ID || bindings.isEmpty()) { return id }
    if (let Some(mapped) <- bindings.get(id)) { return mapped }
    let row = types.ReadType(id)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)) && row.nameId != ARENA_INVALID_ID) {
        var fallback = ARENA_INVALID_ID
        for ((from, to) in bindings) {
            let candidate = types.ReadType(from)
            if (candidate.kind == row.kind && candidate.nameId == row.nameId && candidate.auxBits == row.auxBits) {
                if (candidate.modal == 0) {
                    return if (row.modal != 0) { ArenaOptWithModal(types, to, row.modal) } else { to }
                }
                if (fallback == ARENA_INVALID_ID) { fallback = to }
            }
        }
        if (fallback != ARENA_INVALID_ID) {
            return if (row.modal != 0) { ArenaOptWithModal(types, fallback, row.modal) } else { fallback }
        }
    }
    if (row.argLen == 0) { return id }
    let args = Array<ChirTypeId>(Int64(row.argLen), { i =>
        ArenaOptSubstitute(types, types.TypeArgument(id, UInt32(i)), bindings)
    })
    for (i in 0..row.argLen) {
        if (args[Int64(i)] != types.TypeArgument(id, i)) { return types.ResolveOptType(row, args) }
    }
    return id
}

// Match generic type patterns by binder ID (the arena type ID identifies the
// binder). Substitution rebuilds compound types through the shared interner.
public func ArenaOptBind(types: ChirTypeReader, pattern: ChirTypeId, actual: ChirTypeId,
    bindings: HashMap<ChirTypeId, ChirTypeId>): Bool {
    ArenaBindPattern(types, pattern, actual, bindings, matchModal: true)
}

// A declaration belongs to the underlying receiver. Only the outer modal
// is irrelevant here. Nested arguments still go through strict ArenaOptBind.
private func ArenaBindReceiver(types: ChirTypeReader, pattern: ChirTypeId, actual: ChirTypeId,
    bindings: HashMap<ChirTypeId, ChirTypeId>): Bool {
    ArenaBindPattern(types, StripAllRefs(types, pattern), StripAllRefs(types, actual), bindings, matchModal: false)
}

private func ArenaBindPattern(types: ChirTypeReader, pattern: ChirTypeId, actual: ChirTypeId,
    bindings: HashMap<ChirTypeId, ChirTypeId>, matchModal!: Bool): Bool {
    if (pattern == ARENA_INVALID_ID || actual == ARENA_INVALID_ID) { return pattern == actual }
    if (ArenaOptKind(types, pattern, TypeKind.TYPE_GENERIC) || ArenaOptKind(types, pattern, TypeKind.TYPE_THIS)) {
        if (let Some(bound) <- bindings.get(pattern)) { return bound == actual }
        bindings[pattern] = actual
        return true
    }
    // Identical compound types still contribute bindings for their nested parameters.
    let left = types.ReadType(pattern)
    let right = types.ReadType(actual)
    if (left.kind != right.kind || left.defId != right.defId || left.argLen != right.argLen ||
        (matchModal && left.modal != right.modal) || left.flags != right.flags || left.auxBits != right.auxBits) { return false }
    for (i in 0..left.argLen) {
        if (!ArenaOptBind(types, types.TypeArgument(pattern, i), types.TypeArgument(actual, i), bindings)) {
            return false
        }
    }
    return true
}

public func ArenaOptRefDepth(types: ChirTypeReader, id: ChirTypeId): Int64 {
    var depth = 0i64
    var current = id
    while (ArenaOptKind(types, current, TypeKind.TYPE_REFTYPE)) {
        depth++
        current = types.TypeArgument(current, 0)
    }
    return depth
}

public func IsGenericRelated(types: ChirTypeReader, id: ChirTypeId): Bool {
    if (id == ARENA_INVALID_ID) { return false }
    let row = types.ReadType(id)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) { return true }
    for (i in 0..row.argLen) {
        if (IsGenericRelated(types, types.TypeArgument(id, i))) { return true }
    }
    return false
}

func ArenaOptHasGenericInNonFuncScope(types: ChirTypeReader, id: ChirTypeId): Bool {
    if (id == ARENA_INVALID_ID) { return false }
    let row = types.ReadType(id)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))) { return false }
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) { return true }
    for (i in 0..row.argLen) {
        if (ArenaOptHasGenericInNonFuncScope(types, types.TypeArgument(id, i))) { return true }
    }
    return false
}

func ArenaOptIsNumericKind(kind: TypeKind): Bool {
    let index = TypeKindIndex(kind)
    index >= TypeKindIndex(TypeKind.TYPE_INT8) && index <= TypeKindIndex(TypeKind.TYPE_FLOAT64)
}

func ArenaOptIsValueKind(kind: TypeKind): Bool {
    if (ArenaOptIsNumericKind(kind)) { return true }
    return match (kind) {
        case TypeKind.TYPE_BOOLEAN | TypeKind.TYPE_RUNE | TypeKind.TYPE_UNIT | TypeKind.TYPE_ENUM |
            TypeKind.TYPE_TUPLE | TypeKind.TYPE_STRUCT | TypeKind.TYPE_VARRAY | TypeKind.TYPE_CPOINTER |
            TypeKind.TYPE_CSTRING | TypeKind.TYPE_FUNC => true
        case _ => false
    }
}

func ArenaOptIsReferenceKind(kind: TypeKind): Bool {
    kind == TypeKind.TYPE_CLASS || kind == TypeKind.TYPE_RAWARRAY || kind == TypeKind.TYPE_BOXTYPE ||
        kind == TypeKind.TYPE_THIS
}

// The optimizer inserts a load before an existing cast. Translation emits
// both operations into the current block through ArenaLowerCastOrBox.
func ArenaCastKind(types: ChirTypeReader, from: ChirTypeId, to: ChirTypeId): (ExprKind, Bool) {
    let srcBase = StripAllRefs(types, from)
    let dstBase = StripAllRefs(types, to)
    let srcDepth = ArenaOptRefDepth(types, from)
    let dstDepth = ArenaOptRefDepth(types, to)
    let srcKind = ArenaWireTypeKind(types.ReadType(srcBase).kind)
    let dstKind = ArenaWireTypeKind(types.ReadType(dstBase).kind)
    let srcValue = srcDepth <= 1 && IsValueType(types, srcBase)
    let dstValue = dstDepth <= 1 && IsValueType(types, dstBase)
    let srcRef = srcDepth == 1 && ArenaOptIsReferenceKind(srcKind)
    let dstRef = dstDepth == 1 && ArenaOptIsReferenceKind(dstKind)
    let srcBox = srcDepth == 1 && srcKind == TypeKind.TYPE_BOXTYPE && types.TypeArgument(srcBase, 0) == to
    let dstBox = dstDepth == 1 && dstKind == TypeKind.TYPE_BOXTYPE && types.TypeArgument(dstBase, 0) == from

    var replacement = ExprKind.CLASS_STATIC_CAST
    if (srcValue && dstRef) {
        replacement = ExprKind.BOX
    } else if (srcRef && dstValue) {
        replacement = if (dstDepth == 0) { ExprKind.UNBOX_TO_VALUE } else { ExprKind.UNBOX_TO_REF }
    } else if (srcBox) {
        replacement = ExprKind.UNBOX_TO_VALUE
    } else if (dstBox) {
        replacement = ExprKind.BOX
    } else {
        let enumTupleOrUInt = srcDepth == 0 && dstDepth == 0 && (
            (srcKind == TypeKind.TYPE_ENUM &&
                (dstKind == TypeKind.TYPE_TUPLE || IsUnsignedInteger(types, to))) ||
            (dstKind == TypeKind.TYPE_ENUM &&
                (srcKind == TypeKind.TYPE_TUPLE || IsUnsignedInteger(types, from))))
        let skipGeneric = enumTupleOrUInt || (IsStructArray(types, from) && IsStructArray(types, to))
        if (!skipGeneric && ArenaOptHasGenericInNonFuncScope(types, to) &&
            !ArenaOptHasGenericInNonFuncScope(types, from)) {
            replacement = ExprKind.CAST_TO_GENERIC
        } else if (!skipGeneric && ArenaOptHasGenericInNonFuncScope(types, from) &&
            !ArenaOptHasGenericInNonFuncScope(types, to)) {
            replacement = ExprKind.CAST_TO_CONCRETE
        } else if (srcDepth == 0 && dstDepth == 0 && ArenaOptIsNumericKind(srcKind) && ArenaOptIsNumericKind(dstKind)) {
            replacement = ExprKind.NUMERIC_CAST
        }
    }
    return (replacement, srcValue && dstRef && srcDepth == 1)
}

public func ArenaLowerCastOrBox(types: ChirTypeReader, value: ValId, src: ChirTypeId, dst: ChirTypeId,
    loc: DebugLocation, emit: (ExprKind, ChirTypeId, ValId, DebugLocation) -> ValId): ValId {
    let (kind, load) = ArenaCastKind(types, src, dst)
    if ((kind == ExprKind.CLASS_STATIC_CAST || kind == ExprKind.NUMERIC_CAST) &&
        (src == dst || IsNothing(types, src))) { return value }
    var operand = value
    if (load) {
        operand = emit(ExprKind.LOAD, StripRef(types, src), value, loc)
    } else if (kind == ExprKind.CLASS_STATIC_CAST && IsRef(types, src) && IsGeneric(types, StripRef(types, src))) {
        operand = emit(ExprKind.LOAD, StripRef(types, src), value, INVALID_LOCATION)
    }
    return emit(kind, dst, operand, loc)
}

public func ArenaExtensions(types: ChirTypeReader, ty: ChirTypeId): Array<DefId> {
    let base = StripAllRefs(types, ty)
    if (base == ARENA_INVALID_ID) { return [] }
    let row = types.ReadType(base)
    if (row.defId != ARENA_INVALID_ID) { return types.ExtendsOf(row.defId) }
    let extensions = types.ExtendsOfBuiltin(row.typeKind)
    if (IsCPointer(types, base)) { return extensions }
    return extensions.filter({ id =>
        let target = StripAllRefs(types, types.ReadDefinition(id).extendedType)
        ArenaOptSameTypeIgnoringModal(types, target, base)
    })
}

// True when an extension's `where` bounds are already declared on the extended
// nominal type's matching generic parameters, so every well-typed instantiation
// of that nominal satisfies the extension unconditionally.
public func ArenaExtensionBoundsImpliedByNominal(types: ChirTypeInterner, def: DefSlot): Bool {
    let extTy = def.extendedType
    if (extTy == ARENA_INVALID_ID) { return false }
    let extRow = types.ReadType(extTy)
    if (extRow.defId == ARENA_INVALID_ID) { return false }
    let targetDef = types.ReadDefinition(extRow.defId)
    if (targetDef.genericParams.len == 0 || extRow.argLen != targetDef.genericParams.len) { return false }
    let extToTarget = HashMap<ChirTypeId, ChirTypeId>()
    for (i in 0..extRow.argLen) {
        let arg = types.TypeArgument(extTy, i)
        let targetParam = types.DeclarationIdAt(targetDef.genericParams, i)
        if (arg == ARENA_INVALID_ID || targetParam == ARENA_INVALID_ID ||
            !ArenaOptKind(types, arg, TypeKind.TYPE_GENERIC) || extToTarget.contains(arg)) {
            return false
        }
        extToTarget[arg] = targetParam
    }
    for (i in 0..def.genericParams.len) {
        let binder = types.DeclarationIdAt(def.genericParams, i)
        if (binder == ARENA_INVALID_ID) { return false }
        let binderRow = types.ReadType(binder)
        if (binderRow.auxLen == 0) { continue }
        let targetParam = extToTarget.get(binder) ?? return false
        let targetRow = types.ReadType(targetParam)
        if (targetRow.auxLen == 0) { return false }
        for (j in 0..binderRow.auxLen) {
            let expected = ArenaOptSubstitute(types, types.TypeAuxiliary(binder, j), extToTarget)
            var found = false
            for (k in 0..targetRow.auxLen) {
                if (types.TypeAuxiliary(targetParam, k) == expected) {
                    found = true
                    break
                }
            }
            if (!found) { return false }
        }
    }
    return true
}

public func ArenaOptParents(types: ChirTypeInterner, id: ChirTypeId): ArrayList<ChirTypeId> {
    let parents = ArrayList<ChirTypeId>()
    let owner = DefOf(types, id)
    if (owner == ARENA_INVALID_ID) { return parents }
    let def = types.ReadDefinition(owner)
    let bindings = HashMap<ChirTypeId, ChirTypeId>()
    if (!ArenaBindReceiver(types, def.typeId, id, bindings)) { return parents }
    if (def.superClass != ARENA_INVALID_ID) { parents.add(ArenaOptSubstitute(types, def.superClass, bindings)) }
    ArenaAppendInterfaces(types, def, bindings, parents)
    return parents
}

public func ArenaOptParentsWithUnconditionalExtends(types: ChirTypeInterner, id: ChirTypeId): ArrayList<ChirTypeId> {
    let parents = ArenaOptParents(types, id)
    let owner = DefOf(types, id)
    if (owner == ARENA_INVALID_ID) { return parents }
    for (extId in types.ExtendsOf(owner)) {
        let extDef = types.ReadDefinition(extId)
        if (extDef.extendedType == ARENA_INVALID_ID) { continue }
        let extBindings = HashMap<ChirTypeId, ChirTypeId>()
        if (!ArenaBindReceiver(types, extDef.extendedType, id, extBindings)) { continue }
        var hasBounds = false
        var allBound = true
        for (i in 0..extDef.genericParams.len) {
            let binder = types.DeclarationIdAt(extDef.genericParams, i)
            if (binder == ARENA_INVALID_ID || !extBindings.contains(binder)) {
                allBound = false
                break
            }
            if (types.ReadType(binder).auxLen != 0) { hasBounds = true }
        }
        if (allBound && (!hasBounds || ArenaExtensionBoundsImpliedByNominal(types, extDef))) {
            ArenaAppendInterfaces(types, extDef, extBindings, parents)
        }
    }
    return parents
}

public func ArenaOptSubtype(types: ChirTypeInterner, child: ChirTypeId, parent: ChirTypeId): Bool {
    if (child == parent) { return child != ARENA_INVALID_ID }
    if (!ArenaOptKind(types, child, TypeKind.TYPE_CLASS) ||
        !ArenaOptKind(types, parent, TypeKind.TYPE_CLASS)) { return false }
    let seen = HashSet<ChirTypeId>([child])
    let work = ArrayList<ChirTypeId>([child])
    while (!work.isEmpty()) {
        for (base in ArenaOptParentsWithUnconditionalExtends(types, work.remove(at: work.size - 1))) {
            if (base == parent) { return true }
            if (seen.add(base)) { work.add(base) }
        }
    }
    return false
}

private func ArenaDefIsCopyable(types: ChirTypeReader, def: DefSlot, visited: HashSet<DefId>): Bool {
    if (def.isCStruct || ArenaCoreName(types, def, "Copyable")) { return true }
    for (span in [def.parents, def.extendInterfaces]) {
        for (i in 0..span.len) {
            let parent = types.ReadType(types.DeclarationIdAt(span, i)).defId
            if (parent != ARENA_INVALID_ID && visited.add(parent) &&
                ArenaDefIsCopyable(types, types.ReadDefinition(parent), visited)) { return true }
        }
    }
    return false
}

public func IsCopyable(types: ChirTypeReader, ty: ChirTypeId): Bool {
    if (ty == ARENA_INVALID_ID) { return false }
    let row = types.ReadType(ty)
    match (ArenaWireTypeKind(row.kind)) {
        case TypeKind.TYPE_STRUCT =>
            let visited = HashSet<DefId>()
            if (ArenaDefIsCopyable(types, types.ReadDefinition(row.defId), visited)) { return true }
            for (ext in types.ExtendsOf(row.defId)) {
                if (ArenaDefIsCopyable(types, types.ReadDefinition(ext), visited)) { return true }
            }
            return false
        case TypeKind.TYPE_GENERIC =>
            for (i in 0..row.auxLen) {
                let typeId = ArenaStripRefs(types, types.TypeAuxiliary(ty, i))
                let bound = types.ReadType(typeId).defId
                if (bound != ARENA_INVALID_ID && ArenaDefIsCopyable(types, types.ReadDefinition(bound), HashSet<DefId>())) {
                    return true
                }
            }
            return false
        case TypeKind.TYPE_TUPLE =>
            for (i in 0..row.argLen) {
                if (!IsCopyable(types, types.TypeArgument(ty, i))) { return false }
            }
            return true
        case TypeKind.TYPE_CPOINTER | TypeKind.TYPE_CSTRING | TypeKind.TYPE_VOID | TypeKind.TYPE_VARRAY => return true
        case _ => return IsPrimitive(types, ty)
    }
}

func ArenaDefSymbol(types: ChirTypeReader, def: DefSlot): String {
    let name = types.ReadString(def.name)
    if (name.startsWith("_") || name.startsWith("@")) { name[1..] } else { name }
}

public func ArenaMangleType(types: ChirTypeReader, ty: ChirTypeId, generics: ArenaSpan): String {
    let row = types.ReadType(ty)
    let kind = ArenaWireTypeKind(row.kind)
    var token = ManglePrimitive(kind)
    if (token.isEmpty()) {
        let args = Array<String>(Int64(row.argLen), { i => ArenaMangleType(types, types.TypeArgument(ty, UInt32(i)), generics) })
        let items = String.join(args, delimiter: "")
        token = match (kind) {
            case TypeKind.TYPE_TUPLE => "T" + DecimalToManglingNumber(args.size.toString()) + items + "E"
            case TypeKind.TYPE_CLASS | TypeKind.TYPE_STRUCT | TypeKind.TYPE_ENUM =>
                let prefix = if (kind == TypeKind.TYPE_CLASS) { "C" } else if (kind == TypeKind.TYPE_STRUCT) { "R" } else { "N" }
                prefix + StripCangjiePrefix(ArenaDefSymbol(types, types.ReadDefinition(row.defId))) + items
            case TypeKind.TYPE_FUNC =>
                let params = if (args.size == 1) { "v" } else { String.join(args[0..args.size - 1], delimiter: "") }
                (if ((row.flags & 2) != 0) { "FC" } else { "F0" }) + args[args.size - 1] + params + "E"
            case TypeKind.TYPE_RAWARRAY => "A" + DecimalToManglingNumber(row.auxBits.toString()) + items
            case TypeKind.TYPE_VARRAY => "V" + DecimalToManglingNumber(row.auxBits.toString()) + items
            case TypeKind.TYPE_REFTYPE => items
            case TypeKind.TYPE_BOXTYPE => "C3Box" + items
            case TypeKind.TYPE_THIS => "C4This"
            case TypeKind.TYPE_CPOINTER => "P" + items
            case TypeKind.TYPE_GENERIC =>
                var i = Int64(generics.len) - 1
                while (i >= 0 && types.ReadType(types.DeclarationIdAt(generics, UInt32(i))).auxBits != row.auxBits) { i-- }
                ArenaRequire(i >= 0, "undeclared generic in type name")
                "G" + DecimalToManglingNumber(i.toString())
            case _ => throw IllegalArgumentException("cannot mangle type " + TypeKindName(kind))
        }
    }
    token + (if (row.modal == 0) { "" } else if (row.modal == 1) { "QlE" } else { "QLE" })
}

public func ArenaMangleType(types: ChirTypeReader, ty: ChirTypeId): String {
    ArenaMangleType(types, ty, ArenaSpan())
}

private func ArenaAppendInterfaces(types: ChirTypeInterner, def: DefSlot, bindings: HashMap<ChirTypeId, ChirTypeId>,
    result: ArrayList<ChirTypeId>): Unit {
    for (i in 0..def.parents.len) {
        let parent = types.DeclarationIdAt(def.parents, i)
        if (parent != def.superClass) { result.add(ArenaOptSubstitute(types, parent, bindings)) }
    }
}

// Closure annotations live on the package. Vtable construction supplies
// their lookup while declaration and body translation only need the reader.
class ArenaTypeHierarchy {
    private let types: ChirTypeInterner
    private let pkg: Option<ChirArenaPackage>

    init(types: ChirTypeInterner, pkg!: Option<ChirArenaPackage> = None) {
        this.types = types
        this.pkg = pkg
    }

    private func IsAutoEnv(ty: ChirTypeId): Bool {
        IsClass(types, ty) && (pkg?.IsAutoEnvClass(DefOf(types, ty)) ?? false)
    }

    func DirectParents(def: DefSlot, bindings: HashMap<ChirTypeId, ChirTypeId>): ArrayList<ChirTypeId> {
        let result = ArrayList<ChirTypeId>()
        ArenaAppendInterfaces(types, def, bindings, result)
        if (def.superClass != ARENA_INVALID_ID) { result.add(ArenaOptSubstitute(types, def.superClass, bindings)) }
        result
    }

    func ExtensionBindings(ty: ChirTypeId, id: DefId, checking: HashSet<UInt64>): Option<HashMap<ChirTypeId, ChirTypeId>> {
        let ext = types.ReadDefinition(id)
        let bindings = HashMap<ChirTypeId, ChirTypeId>()
        if (!ArenaBindReceiver(types, ext.extendedType, ty, bindings)) { return None }
        var applicable = true
        for ((param, actual) in bindings) {
            for (i in 0..types.ReadType(param).auxLen) {
                let rawBound = types.TypeAuxiliary(param, i)
                let bound = ArenaOptSubstitute(types, rawBound, bindings)
                if (param == actual && bound == rawBound) { continue }
                if (!Subtype(actual, bound, checking)) { applicable = false; break }
            }
            if (!applicable) { break }
        }
        return if (applicable) { Some(bindings) } else { None }
    }

    func InstanceParents(ty: ChirTypeId, checking: HashSet<UInt64>): ArrayList<ChirTypeId> {
        let parents = ArrayList<ChirTypeId>()
        for (id in ArenaExtensions(types, ty)) {
            if (let Some(bindings) <- ExtensionBindings(ty, id, checking)) {
                parents.add(all: DirectParents(types.ReadDefinition(id), bindings))
            }
        }
        let owner = types.ReadType(ty).defId
        if (owner != ARENA_INVALID_ID) {
            let def = types.ReadDefinition(owner)
            parents.add(all: DirectParents(def, ArenaOwnerBindings(types, ty)))
        }
        parents
    }

    private func VisitParent(ty: ChirTypeId, seen: HashSet<ChirTypeId>, order: ArrayList<ChirTypeId>): Unit {
        if (!seen.add(ty)) { return }
        for (parent in InstanceParents(ty, HashSet<UInt64>())) { VisitParent(parent, seen, order) }
        order.add(ty)
    }

    func Subtype(child: ChirTypeId, parent: ChirTypeId): Bool {
        Subtype(child, parent, HashSet<UInt64>())
    }

    private func Subtype(child: ChirTypeId, parent: ChirTypeId, checking: HashSet<UInt64>): Bool {
        if (child == ARENA_INVALID_ID || parent == ARENA_INVALID_ID) { return false }
        if (ArenaOptKind(types, child, TypeKind.TYPE_REFTYPE) && ArenaOptKind(types, parent, TypeKind.TYPE_REFTYPE)) {
            return Subtype(types.TypeArgument(child, 0), types.TypeArgument(parent, 0), checking)
        }
        let childDeref = StripAllRefs(types, child)
        let parentDeref = StripAllRefs(types, parent)
        if (ArenaOptSameType(types, childDeref, parentDeref)) { return ArenaOptSameType(types, child, parent) }
        if (ArenaOptKind(types, childDeref, TypeKind.TYPE_NOTHING) || IsAny(types, parentDeref)) { return true }
        if (ArenaOptKind(types, childDeref, TypeKind.TYPE_INVALID) ||
            ArenaOptKind(types, parentDeref, TypeKind.TYPE_INVALID) || ArenaOptKind(types, parentDeref, TypeKind.TYPE_GENERIC)) {
            return false
        }

        let key = (UInt64(child) << 32) | UInt64(parent)
        if (!checking.add(key)) { return false }
        try {
            if (ArenaOptKind(types, parentDeref, TypeKind.TYPE_CLASS)) {
                let base = types.ReadDefinition(types.ReadType(parentDeref).defId)
                if (base.packageName != ARENA_INVALID_ID && base.sourceName != ARENA_INVALID_ID &&
                    types.ReadString(base.packageName) == "std.core") {
                    let baseName = types.ReadString(base.sourceName)
                    if (baseName == "CType") { return SatisfiesCType(child) }
                    if (baseName == "Copyable" && SatisfiesImplicitCopyable(childDeref, parentDeref, checking)) {
                        return true
                    }
                }
            }
            if (ArenaOptKind(types, childDeref, TypeKind.TYPE_GENERIC)) {
                // Any one upper bound can prove the relation. An unbounded parameter
                // supplies no such proof (identity and Any were handled above).
                for (i in 0..types.ReadType(childDeref).auxLen) {
                    let bound = StripAllRefs(types, types.TypeAuxiliary(childDeref, i))
                    if (Subtype(bound, parentDeref, checking)) { return true }
                }
                return false
            }
            let isFunction = ArenaOptKind(types, childDeref, TypeKind.TYPE_FUNC)
            if (isFunction || ArenaOptKind(types, childDeref, TypeKind.TYPE_TUPLE)) {
                let left = types.ReadType(childDeref)
                let right = types.ReadType(parentDeref)
                return left.kind == right.kind && left.flags == right.flags &&
                    SubtypeArguments(childDeref, parentDeref, isFunction, checking)
            }
            if (IsAutoEnv(childDeref)) {
                if (!IsAutoEnv(parentDeref)) { return false }
                return SubtypeArguments(AutoEnvBase(childDeref), AutoEnvBase(parentDeref), true, checking)
            }
            if (!ArenaOptKind(types, parentDeref, TypeKind.TYPE_CLASS)) { return false }
            let seen = HashSet<ChirTypeId>([childDeref])
            let pending = ArrayList<ChirTypeId>([childDeref])
            while (!pending.isEmpty()) {
                for (ancestor in InstanceParents(pending.remove(at: pending.size - 1), checking)) {
                    // InstanceParents has already substituted the receiver's arguments.
                    // A parameter in the requested parent is a fixed type here.
                    if (ArenaOptSameType(types, ancestor, parentDeref)) { return true }
                    if (seen.add(ancestor)) { pending.add(ancestor) }
                }
            }
            false
        } finally { checking.remove(key) }
    }

    // Tuple fields and function results are covariant. Function parameters are contravariant.
    private func SubtypeArguments(child: ChirTypeId, parent: ChirTypeId, isFunction: Bool,
        checking: HashSet<UInt64>): Bool {
        if (child == ARENA_INVALID_ID || parent == ARENA_INVALID_ID) { return false }
        let count = types.ReadType(child).argLen
        if (count != types.ReadType(parent).argLen) { return false }
        for (i in 0..count) {
            let childArg = types.TypeArgument(child, i)
            let parentArg = types.TypeArgument(parent, i)
            if (isFunction && i + 1 < count) {
                if (!Subtype(parentArg, childArg, checking)) { return false }
            } else if (!Subtype(childArg, parentArg, checking)) { return false }
        }
        true
    }

    private func AutoEnvBase(ty: ChirTypeId): ChirTypeId {
        var current = ty
        let seen = HashSet<DefId>()
        while (IsAutoEnv(current)) {
            let row = types.ReadType(current)
            let def = types.ReadDefinition(row.defId)
            if (ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.ABSTRACT) && row.argLen != 0) { return current }
            if (!seen.add(row.defId) || def.superClass == ARENA_INVALID_ID) { break }
            let bindings = HashMap<ChirTypeId, ChirTypeId>()
            ArenaOptBind(types, def.typeId, current, bindings)
            current = ArenaOptSubstitute(types, def.superClass, bindings)
        }
        ARENA_INVALID_ID
    }

    private func SatisfiesCType(ty: ChirTypeId): Bool {
        let row = types.ReadType(ty)
        if (ArenaOptKind(types, ty, TypeKind.TYPE_VARRAY)) { return SatisfiesCType(types.TypeArgument(ty, 0)) }
        (row.kind >= UInt8(TypeKindIndex(TypeKind.TYPE_INT8)) && row.kind <= UInt8(TypeKindIndex(TypeKind.TYPE_UNIT))) ||
            ArenaOptKind(types, ty, TypeKind.TYPE_CPOINTER) || ArenaOptKind(types, ty, TypeKind.TYPE_CSTRING) ||
            (ArenaOptKind(types, ty, TypeKind.TYPE_FUNC) && (row.flags & 2) != 0) ||
            (ArenaOptKind(types, ty, TypeKind.TYPE_STRUCT) && types.ReadDefinition(row.defId).isCStruct)
    }

    private func SatisfiesImplicitCopyable(ty: ChirTypeId, copyableTy: ChirTypeId,
        checking: HashSet<UInt64>): Bool {
        if (SatisfiesCType(ty) || IsPrimitive(types, ty)) { return true }
        if (ArenaOptKind(types, ty, TypeKind.TYPE_TUPLE) || ArenaOptKind(types, ty, TypeKind.TYPE_VARRAY)) {
            let count = types.ReadType(ty).argLen
            for (i in 0..count) {
                if (!Subtype(types.TypeArgument(ty, i), copyableTy, checking)) { return false }
            }
            return true
        }
        false
    }

    func Ancestors(def: DefSlot, bindings: HashMap<ChirTypeId, ChirTypeId>): ArrayList<ChirTypeId> {
        let order = ArrayList<ChirTypeId>()
        let seen = HashSet<ChirTypeId>()
        for (p in DirectParents(def, bindings)) { VisitParent(p, seen, order) }
        order
    }
}

// Keep codegen's interface bitmap and method lookup on the same bounds check as CHIR.
public func ArenaApplicableExtension(types: ChirTypeInterner, receiver: ChirTypeId, ext: DefId): Bool {
    ArenaTypeHierarchy(types).ExtensionBindings(receiver, ext, HashSet<UInt64>()).isSome()
}

public func ArenaIsSubtype(types: ChirTypeInterner, child: ChirTypeId, parent: ChirTypeId,
    pkg!: Option<ChirArenaPackage> = None): Bool {
    ArenaTypeHierarchy(types, pkg: pkg).Subtype(child, parent)
}

public func ArenaParents(types: ChirTypeInterner, id: ChirTypeId): Array<ChirTypeId> {
    let ty = StripAllRefs(types, id)
    if (IsGeneric(types, ty)) {
        return Array<ChirTypeId>(Int64(types.ReadType(ty).auxLen), { i =>
            StripAllRefs(types, types.TypeAuxiliary(ty, UInt32(i)))
        })
    }
    return ArenaTypeHierarchy(types).InstanceParents(ty, HashSet<UInt64>()).toArray()
}

private func ArenaOwnerBindings(types: ChirTypeInterner, ty: ChirTypeId): HashMap<ChirTypeId, ChirTypeId> {
    let bindings = HashMap<ChirTypeId, ChirTypeId>()
    let owner = DefOf(types, ty)
    if (owner == ARENA_INVALID_ID) { return bindings }
    let def = types.ReadDefinition(owner)
    if (def.genericParams.len == 0) {
        ArenaBindReceiver(types, def.typeId, ty, bindings)
        return bindings
    }
    ArenaRequire(def.genericParams.len == types.ReadType(ty).argLen, "wrong number of nominal type arguments")
    for (i in 0..def.genericParams.len) {
        bindings[types.DeclarationIdAt(def.genericParams, i)] = types.TypeArgument(ty, i)
    }
    return bindings
}

// Push in reverse so depth-first traversal visits each bound in source order.
private func ArenaPushBounds(types: ChirTypeReader, ty: ChirTypeId, work: ArrayList<ChirTypeId>): Unit {
    let count = types.ReadType(ty).auxLen
    for (offset in 0..count) {
        work.add(StripAllRefs(types, types.TypeAuxiliary(ty, count - 1 - offset)))
    }
}

public func ArenaGetInstMap(types: ChirTypeInterner, root: ChirTypeId): HashMap<ChirTypeId, ChirTypeId> {
    return ArenaCollectInstMap(types, [StripAllRefs(types, root)])
}

// Mirrors C++ CHIR/Utils/Utils.cpp:803-821 GetInstMapFromCustomDefAndParent:
// for an ExtendDef, include its own implemented interfaces in addition to extendedType.
public func ArenaGetDefInstMap(types: ChirTypeInterner, def: DefSlot): HashMap<ChirTypeId, ChirTypeId> {
    if (def.extendedType == ARENA_INVALID_ID) {
        return ArenaGetInstMap(types, def.typeId)
    }
    let parents = ArenaTypeHierarchy(types).DirectParents(def, HashMap<ChirTypeId, ChirTypeId>())
    parents.add(def.extendedType)
    return ArenaCollectInstMap(types, parents.toArray().map({ ty => StripAllRefs(types, ty) }))
}

private func ArenaCollectInstMap(types: ChirTypeInterner, roots: Array<ChirTypeId>): HashMap<ChirTypeId, ChirTypeId> {
    let result = HashMap<ChirTypeId, ChirTypeId>()
    let seen = HashSet<ChirTypeId>()
    let work = ArrayList<ChirTypeId>()
    for (idx in roots.size..0 : -1) { work.add(roots[idx - 1]) }
    let hierarchy = ArenaTypeHierarchy(types)
    while (!work.isEmpty()) {
        let ty = work.remove(at: work.size - 1)
        if (!seen.add(ty)) { continue }
        if (IsGeneric(types, ty)) {
            ArenaPushBounds(types, ty, work)
            continue
        }
        let owner = DefOf(types, ty)
        if (owner == ARENA_INVALID_ID) { continue }
        let bindings = ArenaOwnerBindings(types, ty)
        for ((param, actual) in bindings) {
            if (!result.contains(param)) { result[param] = actual }
        }
        // DirectParents lists declared interfaces first, then the superclass.
        let parents = hierarchy.DirectParents(types.ReadDefinition(owner), bindings)
        parents.reverse()
        work.add(all: parents)
    }
    return result
}

private func ArenaMemberOwner(types: ChirTypeInterner, ty: ChirTypeId): ChirTypeId {
    let base = StripAllRefs(types, ty)
    if (!IsGeneric(types, base)) { return base }
    var concrete = ARENA_INVALID_ID
    for (bound in ArenaParents(types, base)) {
        if (IsClass(types, bound) && (concrete == ARENA_INVALID_ID || ArenaIsSubtype(types, bound, concrete))) {
            concrete = bound
        }
    }
    ArenaRequire(concrete != ARENA_INVALID_ID, "generic member access requires a class bound")
    return concrete
}

private func ArenaMemberView(types: ChirTypeInterner, member: ArenaMemberSlot,
    bindings: HashMap<ChirTypeId, ChirTypeId>, modal: UInt8): (ChirTypeId, Bool) {
    var ty = ArenaOptSubstitute(types, member.typeId, bindings)
    if (modal != 0 && !ArenaOptAttr(member.attrBits, member.attrHigh, Attribute.DEMODE)) {
        ty = types.WithModal(ty, modal)
    }
    return (ty, ArenaOptAttr(member.attrBits, member.attrHigh, Attribute.READONLY))
}

// Field offsets count inherited fields before the current definition's fields.
private func ArenaMemberAt(types: ChirTypeInterner, root: ChirTypeId, index: UInt64): ChirTypeId {
    var owner = ArenaMemberOwner(types, root)
    let modal = if (owner == ARENA_INVALID_ID) { 0u8 } else { types.ReadType(owner).modal }
    let chain = ArrayList<ChirTypeId>()
    let seen = HashSet<DefId>()
    while (owner != ARENA_INVALID_ID) {
        let defId = DefOf(types, owner)
        if (defId == ARENA_INVALID_ID || !seen.add(defId)) { break }
        chain.add(owner)
        let def = types.ReadDefinition(defId)
        owner = ArenaOptSubstitute(types, def.superClass, ArenaOwnerBindings(types, owner))
    }
    var offset = index
    while (!chain.isEmpty()) {
        let ty = chain.remove(at: chain.size - 1)
        let members = types.ReadDefinition(DefOf(types, ty)).members
        if (offset < UInt64(members.len)) {
            let member = types.ReadMember(types.DeclarationIdAt(members, UInt32(offset)))
            return ArenaMemberView(types, member, ArenaOwnerBindings(types, ty), modal)[0]
        }
        offset -= UInt64(members.len)
    }
    throw IllegalArgumentException("member index out of range")
}

public func ArenaGetInstMemberTypeByPath(types: ChirTypeInterner, root: ChirTypeId, path: Iterable<UInt64>): ChirTypeId {
    var ty = root
    for (index in path) { ty = ArenaMemberAt(types, ty, index) }
    return ty
}

private func ArenaFindMember(types: ChirTypeInterner, root: ChirTypeId, name: String): (ChirTypeId, Bool) {
    var owner = ArenaMemberOwner(types, root)
    let modal = types.ReadType(owner).modal
    let seen = HashSet<DefId>()
    while (owner != ARENA_INVALID_ID) {
        let defId = DefOf(types, owner)
        if (defId == ARENA_INVALID_ID || !seen.add(defId)) { break }
        let def = types.ReadDefinition(defId)
        let bindings = ArenaOwnerBindings(types, owner)
        for (offset in 0..def.members.len) {
            let member = types.ReadMember(types.DeclarationIdAt(def.members, def.members.len - 1 - offset))
            if (types.ReadString(member.name) != name) { continue }
            return ArenaMemberView(types, member, bindings, modal)
        }
        owner = ArenaOptSubstitute(types, def.superClass, bindings)
    }
    throw IllegalStateException("member variable is not available: ${name}")
}

public func ArenaGetInstMemberTypeByNameCheckingReadOnly(types: ChirTypeInterner, root: ChirTypeId,
    names: Iterable<String>): (ChirTypeId, Bool) {
    var current = root
    var readOnly = false
    var empty = true
    for (name in names) {
        let (ty, immutable) = ArenaFindMember(types, current, name)
        current = ty
        readOnly = readOnly || immutable
        empty = false
    }
    ArenaRequire(!empty, "expected a member path")
    return (current, readOnly)
}

public func ArenaGetInstMemberTypeByName(types: ChirTypeInterner, root: ChirTypeId, names: Iterable<String>): ChirTypeId {
    ArenaGetInstMemberTypeByNameCheckingReadOnly(types, root, names)[0]
}

private func ArenaMethodMatches(types: ChirTypeInterner, declared: ChirTypeId, actual: ChirTypeId,
    bindings: HashMap<ChirTypeId, ChirTypeId>, isStatic: Bool, relaxed: Bool): Bool {
    for (i in 0..(types.ReadType(declared).argLen - 1)) {
        let expected = ArenaOptSubstitute(types, types.TypeArgument(declared, i), bindings)
        let arg = types.TypeArgument(actual, i)
        if (i == 0 && !isStatic) {
            if (types.ReadType(StripAllRefs(types, expected)).modal != types.ReadType(StripAllRefs(types, arg)).modal) {
                return false
            }
        } else if (!IsGeneric(types, arg) && !ArenaOptSameType(types, expected, arg)) {
            if (!relaxed || !ArenaOptSameType(types, types.WithModal(expected, 0), types.WithModal(arg, 0))) {
                return false
            }
        }
    }
    return true
}

// Exact overloads take priority. Only the second pass may relax the
// outer modal of a non-receiver argument.
public func ArenaGetExpectedFunc(types: ChirTypeInterner, owner: DefId, name: String, signature: ChirTypeId,
    isStatic: Bool, bindings: HashMap<ChirTypeId, ChirTypeId>, args: Array<ChirTypeId>, checkAbstractMethod: Bool,
    pkg!: Option<ChirArenaPackage> = None): Option<FuncId> {
    if (let Some(index) <- pkg.flatMap({ p => p.methodIndex })) {
        if (let Some(candidates) <- index.Candidates(ArenaMethodKey(owner, name, isStatic, args.size,
            Int64(types.ReadType(signature).argLen)))) {
            for (relaxed in [false, true]) {
                for ((id, raw) in candidates) {
                    if (ArenaMethodAccepts(types, id, signature, isStatic, bindings, args, relaxed)) {
                        return ArenaMethodResult(types, owner, id, raw, checkAbstractMethod)
                    }
                }
            }
        }
        return None
    }
    // Declarations are still growing (or no package is known): scan the owner.
    let methods = types.ReadDefinition(owner).methods
    for (relaxed in [false, true]) {
        for (i in 0..methods.len) {
            let id = types.DeclarationIdAt(methods, i)
            let method = types.ReadFunction(id)
            if (ArenaOptAttr(method.attrBits, method.attrHigh, Attribute.STATIC) != isStatic ||
                Int64(method.genericParams.len) != args.size || method.signature == ARENA_INVALID_ID) { continue }
            let raw = pkg.flatMap({ p => p.WrappedRawMethod(id) }) ?? id
            let original = types.ReadFunction(raw)
            if (original.sourceName == ARENA_INVALID_ID || types.ReadString(original.sourceName) != name ||
                types.ReadType(method.signature).argLen != types.ReadType(signature).argLen) { continue }
            if (ArenaMethodAccepts(types, id, signature, isStatic, bindings, args, relaxed)) {
                return ArenaMethodResult(types, owner, id, raw, checkAbstractMethod)
            }
        }
    }
    return None
}

private func ArenaMethodAccepts(types: ChirTypeInterner, id: FuncId, signature: ChirTypeId, isStatic: Bool,
    bindings: HashMap<ChirTypeId, ChirTypeId>, args: Array<ChirTypeId>, relaxed: Bool): Bool {
    let method = types.ReadFunction(id)
    let local = bindings.clone()
    for (j in 0..method.genericParams.len) { local[types.DeclarationIdAt(method.genericParams, j)] = args[Int64(j)] }
    return ArenaMethodMatches(types, method.signature, signature, local, isStatic, relaxed)
}

private func ArenaMethodResult(types: ChirTypeInterner, owner: DefId, id: FuncId, raw: FuncId,
    checkAbstractMethod: Bool): Option<FuncId> {
    let result = if (types.ReadFunction(raw).owner == owner) { raw } else { id }
    let fn = types.ReadFunction(result)
    if (!checkAbstractMethod && ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.ABSTRACT)) { return None }
    return result
}

public func ArenaGetExpectedFunc(types: ChirTypeInterner, receiver: ChirTypeId, name: String, signature: ChirTypeId,
    isStatic: Bool, args: Array<ChirTypeId>, checkAbstractMethod: Bool,
    pkg!: Option<ChirArenaPackage> = None): Option<FuncId> {
    let hierarchy = ArenaTypeHierarchy(types, pkg: pkg)
    let work = ArrayList<ChirTypeId>([StripAllRefs(types, receiver)])
    let seen = HashSet<ChirTypeId>()
    while (!work.isEmpty()) {
        let ty = work.remove(at: work.size - 1)
        if (!seen.add(ty)) { continue }
        if (IsGeneric(types, ty)) {
            ArenaPushBounds(types, ty, work)
            continue
        }
        let owner = DefOf(types, ty)
        let builtin = owner == ARENA_INVALID_ID
        let bindings = ArenaOwnerBindings(types, ty)
        if (!builtin) {
            if (let Some(id) <- ArenaGetExpectedFunc(types, owner, name, signature, isStatic,
                bindings, args, checkAbstractMethod, pkg: pkg)) { return id }
        }
        let interfaces = ArrayList<ChirTypeId>()
        for (ext in ArenaExtensions(types, ty)) {
            let extBindings = hierarchy.ExtensionBindings(ty, ext, HashSet<UInt64>()) ?? continue
            if (let Some(id) <- ArenaGetExpectedFunc(types, ext, name, signature, isStatic, extBindings, args,
                checkAbstractMethod, pkg: pkg)) {
                if (!builtin || pkg.flatMap({ p => p.WrappedRawMethod(id) }).isNone()) { return id }
            }
            if (!builtin) { ArenaAppendInterfaces(types, types.ReadDefinition(ext), extBindings, interfaces) }
        }
        if (builtin) { continue }
        // Search the superclass first, then extension interfaces and finally
        // declared interfaces, preserving declaration order within each group.
        let def = types.ReadDefinition(owner)
        ArenaAppendInterfaces(types, def, bindings, interfaces)
        interfaces.reverse()
        work.add(all: interfaces)
        if (def.superClass != ARENA_INVALID_ID) { work.add(ArenaOptSubstitute(types, def.superClass, bindings)) }
    }
    return None
}

// These spellings are part of the bytecode ABI for dispatch, boxing and extensions.
public func ArenaTypeName(types: ChirTypeReader, id: ChirTypeId): String {
    let row = types.ReadType(id)
    let args = ArrayList<String>()
    for (i in 0..row.argLen) { args.add(ArenaTypeName(types, types.TypeArgument(id, i))) }
    let kind = row.typeKind
    let name = match (kind) {
        case TypeKind.TYPE_REFTYPE => return args[0] + "&"
        case TypeKind.TYPE_BOXTYPE => return "Box<" + args[0] + ">"
        case TypeKind.TYPE_GENERIC => "Generic-" + types.ReadString(row.nameId)
        case TypeKind.TYPE_TUPLE => "Tuple(" + JoinStrings(args, ",") + ")"
        case TypeKind.TYPE_FUNC =>
            let ret = args.remove(at: args.size - 1)
            if ((row.flags & 3) == 3) { args.add("...") }
            let signature = "(" + JoinStrings(args, ", ") + ") -> " + ret
            if ((row.flags & 2) != 0) { "CFunc<" + signature + ">" } else { signature }
        case TypeKind.TYPE_STRUCT | TypeKind.TYPE_CLASS | TypeKind.TYPE_ENUM =>
            let nominal = ArenaDefSymbol(types, types.ReadDefinition(row.defId))
            let suffix = if (args.isEmpty()) { "" } else { "<" + JoinStrings(args, ", ") + ">" }
            TypeKindName(kind) + "-" + nominal + suffix
        case TypeKind.TYPE_RAWARRAY =>
            var array = args[0]
            for (_ in 0..row.auxBits) { array = "RawArray<" + array + ">" }
            array
        case TypeKind.TYPE_VARRAY => "VArray<" + args[0] + ", $" + row.auxBits.toString() + ">"
        case TypeKind.TYPE_CPOINTER => "CPointer<" + args[0] + ">"
        case TypeKind.TYPE_INVALID => return TypeKindName(kind)
        case _ => TypeKindName(kind)
    }
    return match (row.modal) {
        case 0 => name
        case 1 => name + " @local?"
        case 2 => name + " @local!"
        case _ => throw IllegalArgumentException("invalid type modal")
    }
}
