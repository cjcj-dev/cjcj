package cjcj::ast

import std.collection.*
import std.sort.*
import std.sync.AtomicInt64
import cjcj::utils.Identifiable

private let CORE_PACKAGE_NAME: String = "std.core"
private let STD_LIB_OPTION: String = "Option"
private let CTYPE_NAME: String = "CType"

private func anyGeneric(values: ArrayList<Ty>): Bool {
    for (value in values) {
        if (value.HasGeneric()) {
            return true
        }
    }
    return false
}

private func typeArgsString(values: ArrayList<Ty>, delimiter: String): String {
    let parts = ArrayList<String>(0)
    for (value in values) {
        parts.add(value.String())
    }
    return JoinStrings(parts, delimiter)
}

private func CompTyByNames(left: Ty, right: Ty): Bool {
    let leftStr = left.String()
    let rightStr = right.String()
    if (leftStr < rightStr) {
        return true
    }
    if (leftStr != rightStr) {
        return false
    }
    let leftDecl = Ty.GetDeclPtrOfTy(Some(left))
    let rightDecl = Ty.GetDeclPtrOfTy(Some(right))
    if (let Some(leftDeclValue) <- leftDecl) {
        if (let Some(rightDeclValue) <- rightDecl) {
            return CompNodeByPos(leftDeclValue, rightDeclValue)
        }
    }
    return Ptr<Ty>(left) < Ptr<Ty>(right)
}

private func stableTypeArgsString(values: ArrayList<Ty>, delimiter: String): String {
    let sorted = ArrayList<Ty>(0)
    for (value in values) {
        var idx: Int64 = 0
        var inserted = false
        while (idx < sorted.size) {
            if (!CompTyByNames(sorted[idx], value) && !CompTyByNames(value, sorted[idx])) {
                inserted = true
                break
            }
            if (CompTyByNames(value, sorted[idx])) {
                sorted.add(value, at: idx)
                inserted = true
                break
            }
            idx++
        }
        if (!inserted) {
            sorted.add(value)
        }
    }
    return typeArgsString(sorted, delimiter)
}

@OverflowWrapping
private func hashCombine(seed: Int64, value: Int64): Int64 {
    return seed * 1315423911 + value + 0x9e3779b9
}

private func boolHash(value: Bool): Int64 {
    return if (value) { 1 } else { 0 }
}

private func genericLowerBound(ty: Ty): Option<Ty> {
    if (let Some(gen) <- (ty as GenericsTy)) {
        return gen.lowerBound
    }
    return None
}

private func hasCoreDecl(decl: Decl, name: String): Bool {
    return decl.fullPackageName == CORE_PACKAGE_NAME && decl.identifier == name
}

private func hasCoreClassDecl(decl: Option<ClassDecl>, name: String): Bool {
    if (let Some(value) <- decl) {
        return hasCoreDecl(value, name)
    }
    return false
}

private func hasCoreInterfaceDecl(decl: Option<InterfaceDecl>, name: String): Bool {
    if (let Some(value) <- decl) {
        return hasCoreDecl(value, name)
    }
    return false
}

private func hasCoreStructDecl(decl: Option<StructDecl>, name: String): Bool {
    if (let Some(value) <- decl) {
        return hasCoreDecl(value, name)
    }
    return false
}

private func hasCoreEnumDecl(decl: Option<EnumDecl>, name: String): Bool {
    if (let Some(value) <- decl) {
        return hasCoreDecl(value, name)
    }
    return false
}

private func anyChildTypeMatches(ty: Ty, pred: (Ty) -> Bool): Bool {
    if (let Some(fn) <- (ty as FuncTy)) {
        if (pred(fn.retTy)) { return true }
        for (param in fn.paramTys) {
            if (pred(param)) { return true }
        }
        return false
    }
    if (let Some(intersectionTy) <- (ty as IntersectionTy)) {
        for (child in intersectionTy.tys) {
            if (pred(child)) {
                return true
            }
        }
    }
    if (let Some(unionTy) <- (ty as UnionTy)) {
        for (child in unionTy.tys) {
            if (pred(child)) {
                return true
            }
        }
    }
    for (i in 0..ty.TypeArgCount()) {
        if (pred(ty.TypeArgAt(i))) {
            return true
        }
    }
    return false
}

private func anyTypeMatches(ty: Ty, visited: HashSet<Int64>, pred: (Ty) -> Bool): Bool {
    if (!visited.add(ty.objectId)) { return false }
    if (pred(ty)) { return true }
    let visit = { child: Ty => anyTypeMatches(child, visited, pred) }
    return anyChildTypeMatches(ty, visit)
}

// The ordinary argument tree is shallow. Fall back once at the root for
// cycles, deep DAGs and set types, whose members are stored separately.
private func matchShallowArgs(ty: Ty, pred: (Ty) -> Bool, depth: Int64): Option<Bool> {
    if (pred(ty)) { return Some(true) }
    if (ty.IsUnion() || ty.IsIntersection()) { return None }
    let count = ty.TypeArgCount()
    if (count == 0) { return Some(false) }
    if (depth >= 4 || count > 8) { return None }
    for (i in 0..count) {
        let found = matchShallowArgs(ty.TypeArgAt(i), pred, depth + 1) ?? return None
        if (found) { return Some(true) }
    }
    return Some(false)
}

private func containsMatch(ty: Ty, pred: (Ty) -> Bool): Bool {
    return matchShallowArgs(ty, pred, 0) ?? anyTypeMatches(ty, HashSet<Int64>(), pred)
}

private func sameGenericArg(left: Ty, right: Ty): Bool {
    return Ptr<Ty>(left) == Ptr<Ty>(right)
}

private func containsGenericArg(values: ArrayList<Ty>, ty: Ty): Bool {
    for (value in values) {
        if (sameGenericArg(value, ty)) {
            return true
        }
    }
    return false
}

private func containsGenericCandidate(values: ArrayList<GenericsTy>, ty: GenericsTy): Bool {
    for (value in values) {
        if (sameGenericArg(value, ty)) {
            return true
        }
    }
    return false
}

private func collectGenericTyArgs(ty: Ty, out: ArrayList<Ty>, depth: Int64, visited: Option<HashSet<Int64>>): Bool {
    if (let Some(seen) <- visited) {
        if (!seen.add(ty.objectId)) { return true }
    } else if (depth >= 8) {
        return false
    }
    if (ty.IsGeneric()) {
        if (!containsGenericArg(out, ty)) {
            out.add(ty)
        }
        return true
    }
    for (i in 0..ty.TypeArgCount()) {
        let arg = ty.TypeArgAt(i)
        if (arg.HasGeneric() && !collectGenericTyArgs(arg, out, depth + 1, visited)) { return false }
    }
    return true
}

private func collectCandidateGenericTyArgs(
    ty: Ty,
    candidates: ArrayList<GenericsTy>,
    out: ArrayList<GenericsTy>,
    depth: Int64, visited: Option<HashSet<Int64>>
): Bool {
    if (let Some(seen) <- visited) {
        if (!seen.add(ty.objectId)) { return true }
    } else if (depth >= 8) {
        return false
    }
    if (let Some(genericTy) <- (ty as GenericsTy)) {
        if (containsGenericCandidate(candidates, genericTy) && !containsGenericCandidate(out, genericTy)) {
            out.add(genericTy)
        }
        return true
    }
    for (i in 0..ty.TypeArgCount()) {
        let arg = ty.TypeArgAt(i)
        if (arg.HasGeneric() && !collectCandidateGenericTyArgs(arg, candidates, out, depth + 1, visited)) { return false }
    }
    return true
}

private func HashNominalTy(ty: Ty, declHash: Int64): Int64 {
    var out: Int64 = 0
    out = hashCombine(out, ty.name.hashCode())
    for (i in 0..ty.TypeArgCount()) {
        out = hashCombine(out, Ptr<Ty>(ty.TypeArgAt(i)).hashCode())
    }
    out = hashCombine(out, declHash)
    return out
}

private let tyKindIndexANY: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_ANY))
private let tyKindIndexARRAY: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_ARRAY))
private let tyKindIndexBOOLEAN: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_BOOLEAN))
private let tyKindIndexCLASS: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))
private let tyKindIndexCSTRING: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_CSTRING))
private let tyKindIndexENUM: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_ENUM))
private let tyKindIndexFLOAT16: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_FLOAT16))
private let tyKindIndexFLOAT32: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_FLOAT32))
private let tyKindIndexFLOAT64: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_FLOAT64))
private let tyKindIndexFUNC: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
private let tyKindIndexGENERICS: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_GENERICS))
private let tyKindIndexIDEAL_FLOAT: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_IDEAL_FLOAT))
private let tyKindIndexIDEAL_INT: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_IDEAL_INT))
private let tyKindIndexINITIAL: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_INITIAL))
private let tyKindIndexINT16: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_INT16))
private let tyKindIndexINT32: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_INT32))
private let tyKindIndexINT64: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_INT64))
private let tyKindIndexINT8: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_INT8))
private let tyKindIndexINTERFACE: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_INTERFACE))
private let tyKindIndexINTERSECTION: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_INTERSECTION))
private let tyKindIndexINT_NATIVE: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_INT_NATIVE))
private let tyKindIndexINVALID: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_INVALID))
private let tyKindIndexNOTHING: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))
private let tyKindIndexPOINTER: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_POINTER))
private let tyKindIndexQUEST: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_QUEST))
private let tyKindIndexRUNE: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_RUNE))
private let tyKindIndexSTRUCT: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT))
private let tyKindIndexTUPLE: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_TUPLE))
private let tyKindIndexUINT16: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_UINT16))
private let tyKindIndexUINT32: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_UINT32))
private let tyKindIndexUINT64: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_UINT64))
private let tyKindIndexUINT8: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_UINT8))
private let tyKindIndexUINT_NATIVE: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_UINT_NATIVE))
private let tyKindIndexUNION: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_UNION))
private let tyKindIndexUNIT: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_UNIT))
private let tyKindIndexVARRAY: UInt8 = UInt8(TypeKindIndex(TypeKind.TYPE_VARRAY))

private let tyFlagIdeal: UInt8 = 1u8
private let tyFlagQuest: UInt8 = 2u8
private let tyFlagIntersection: UInt8 = 4u8
private let tyFlagInstantiation: UInt8 = 8u8

public open class Ty <: Identifiable & Hashable & Equatable<Ty> {
    private static let noArgs: Array<Ty> = []
    private static let nextObjectId = AtomicInt64(1)

    private let objectIdValue: Int64
    public prop objectId: Int64 {
        get() { objectIdValue }
    }
    private var arenaOwner: Int64 = -1
    private var arenaId: TyId = TyId.INVALID
    public prop tyId: TyId {
        get() { return arenaId }
    }
    public var isEphemeralInterned: Bool = false

    internal func ArenaId(owner: Int64): TyId {
        return if (arenaOwner == owner || arenaOwner == 0) { arenaId } else { TyId.INVALID }
    }

    // A fresh canonical object receives its ID before the store publishes it.
    internal func AttachArenaId(owner: Int64, id: TyId): Unit {
        if (arenaId != TyId.INVALID) { throw IllegalStateException("type already has an arena ID") }
        arenaOwner = owner
        arenaId = id
    }

    public let kind: TypeKind
    public let kindIndex: UInt8
    public var name: String = ""
    private let storedTypeArgs: Option<ArrayList<Ty>>
    public open prop typeArgs: ArrayList<Ty> {
        get() { storedTypeArgs.getOrThrow() }
    }

    public func HasStoredTypeArgs(): Bool { return storedTypeArgs.isSome() }
    public func HasTypeArgs(): Bool { return TypeArgCount() != 0 }
    public open func TypeArgCount(): Int64 { return if (let Some(args) <- storedTypeArgs) { args.size } else { 0 } }
    public open func TypeArgAt(i: Int64): Ty { return storedTypeArgs.getOrThrow()[i] }
    public var mangleAdapterId: Int64 = -1
    protected var invalid: Bool = false
    protected var generic: Bool = false
    protected var tyAggregateFlags: UInt8 = 0u8

    public init(kind: TypeKind, argCapacity!: Int64 = 0, args!: Array<Ty> = noArgs) {
        var aggregateFlags: UInt8 = match (kind) {
            case TypeKind.TYPE_IDEAL_INT | TypeKind.TYPE_IDEAL_FLOAT => tyFlagIdeal
            case TypeKind.TYPE_QUEST => tyFlagQuest
            case TypeKind.TYPE_INTERSECTION => tyFlagIntersection | tyFlagInstantiation
            case TypeKind.TYPE_GENERICS | TypeKind.TYPE_UNION | TypeKind.TYPE_ARRAY => tyFlagInstantiation
            case _ => 0u8
        }
        if (kind == TypeKind.TYPE_FUNC) {
            storedTypeArgs = None
        } else {
            let values = ArrayList<Ty>(max(argCapacity, args.size))
            for (arg in args) {
                values.add(arg)
                if (arg.HasInvalidTy()) { invalid = true }
                if (arg.HasGeneric()) { generic = true }
                aggregateFlags |= arg.tyAggregateFlags
            }
            storedTypeArgs = Some(values)
        }
        tyAggregateFlags = aggregateFlags
        objectIdValue = nextObjectId.fetchAdd(1)
        this.kind = kind
        this.kindIndex = UInt8(TypeKindIndex(kind))
    }

    public func RefreshAggregateFlags(): Unit {
        var flags: UInt8 = if (kindIndex == tyKindIndexIDEAL_INT || kindIndex == tyKindIndexIDEAL_FLOAT) {
            tyFlagIdeal
        } else if (kindIndex == tyKindIndexQUEST) {
            tyFlagQuest
        } else if (kindIndex == tyKindIndexINTERSECTION) {
            tyFlagIntersection | tyFlagInstantiation
        } else if (IsGeneric() || IsUnion() || IsArray()) {
            tyFlagInstantiation
        } else {
            0u8
        }
        if (let Some(funcTy) <- (this as FuncTy)) {
            flags |= funcTy.retTy.tyAggregateFlags
            for (paramTy in funcTy.paramTys) {
                flags |= paramTy.tyAggregateFlags
            }
        } else if (let Some(unionTy) <- (this as UnionTy)) {
            for (memberTy in unionTy.tys) {
                if (!refEq(memberTy, this)) { flags |= memberTy.tyAggregateFlags }
            }
        } else if (let Some(interTy) <- (this as IntersectionTy)) {
            for (memberTy in interTy.tys) {
                if (!refEq(memberTy, this)) { flags |= memberTy.tyAggregateFlags }
            }
        }
        if (let Some(args) <- storedTypeArgs) {
            for (arg in args) {
                if (!refEq(arg, this)) { flags |= arg.tyAggregateFlags }
            }
        }
        tyAggregateFlags = flags
    }

    public open func IsCFunc(): Bool {
        return false
    }

    public func IsInteger(): Bool {
        return IsSignedInteger() || IsUnsignedInteger() || kindIndex == tyKindIndexIDEAL_INT
    }

    public func IsIntegerSubType(): Bool {
        if (IsInteger()) {
            return true
        }
        if (let Some(lowerBound) <- genericLowerBound(this)) {
            return lowerBound.IsInteger()
        }
        return false
    }

    public func IsSignedInteger(): Bool {
        return (kindIndex >= tyKindIndexINT8 && kindIndex <= tyKindIndexINT_NATIVE)
    }

    public func IsUnsignedInteger(): Bool {
        return (kindIndex >= tyKindIndexUINT8 && kindIndex <= tyKindIndexUINT_NATIVE)
    }

    public func IsFloating(): Bool {
        return (kindIndex >= tyKindIndexFLOAT16 && kindIndex <= tyKindIndexFLOAT64) ||
            kindIndex == tyKindIndexIDEAL_FLOAT
    }

    public func IsFloatingSubType(): Bool {
        if (IsFloating()) {
            return true
        }
        if (let Some(lowerBound) <- genericLowerBound(this)) {
            return lowerBound.IsFloating()
        }
        return false
    }

    public func IsBoolean(): Bool {
        return kindIndex == tyKindIndexBOOLEAN
    }

    public func IsBooleanSubType(): Bool {
        if (IsBoolean()) {
            return true
        }
        if (let Some(lowerBound) <- genericLowerBound(this)) {
            return lowerBound.IsBoolean()
        }
        return false
    }

    public func IsRune(): Bool {
        return kindIndex == tyKindIndexRUNE
    }

    public func IsIdeal(): Bool {
        return kindIndex == tyKindIndexIDEAL_INT || kindIndex == tyKindIndexIDEAL_FLOAT
    }

    public func IsInvalid(): Bool {
        return kindIndex == tyKindIndexINVALID || kindIndex == tyKindIndexINITIAL
    }

    public func IsUnit(): Bool {
        return kindIndex == tyKindIndexUNIT
    }

    public func IsUnitOrNothing(): Bool {
        return kindIndex == tyKindIndexUNIT || kindIndex == tyKindIndexNOTHING
    }

    public func IsQuest(): Bool {
        return kindIndex == tyKindIndexQUEST
    }

    public func IsPrimitive(): Bool {
        return (kindIndex >= tyKindIndexUNIT && kindIndex <= tyKindIndexBOOLEAN)
    }

    public func IsPrimitiveSubType(): Bool {
        if (IsPrimitive()) {
            return true
        }
        if (let Some(lowerBound) <- genericLowerBound(this)) {
            return lowerBound.IsPrimitive()
        }
        return false
    }

    public func IsExtendable(): Bool {
        if (let Some(aliasTy) <- (this as TypeAliasTy)) {
            if (let Some(aliasDecl) <- aliasTy.declPtr) {
                if (aliasDecl.TestAttr(Attribute.IN_REFERENCE_CYCLE)) {
                    return false
                }
                if (let Some(typeNode) <- aliasDecl.typeNode) {
                    if (let Some(aliasTargetTy) <- typeNode.GetTy()) {
                        return aliasTargetTy.IsExtendable()
                    }
                }
            }
            return false
        }
        return kindIndex == tyKindIndexCLASS || kindIndex == tyKindIndexENUM || kindIndex == tyKindIndexSTRUCT ||
            IsArray() || IsPointer() || IsPrimitive() || IsCString()
    }

    public func IsNumeric(): Bool {
        return (kindIndex >= tyKindIndexINT8 && kindIndex <= tyKindIndexIDEAL_FLOAT)
    }

    public func IsNative(): Bool {
        return kindIndex == tyKindIndexINT_NATIVE || kindIndex == tyKindIndexUINT_NATIVE
    }

    public func IsBuiltin(): Bool {
        return (kindIndex >= tyKindIndexUNIT && kindIndex <= tyKindIndexBOOLEAN) || kindIndex == tyKindIndexARRAY ||
            kindIndex == tyKindIndexPOINTER || kindIndex == tyKindIndexCSTRING || kindIndex == tyKindIndexVARRAY
    }

    public func IsImmutableType(): Bool {
        return (kindIndex >= tyKindIndexUNIT && kindIndex <= tyKindIndexFUNC) || IsString() || IsRange()
    }

    public func IsGeneric(): Bool {
        return kindIndex == tyKindIndexGENERICS
    }

    public func IsPlaceholder(): Bool {
        if (IsGeneric() && (let Some(gen) <- (this as GenericsTy))) {
            return gen.isPlaceholder
        }
        return false
    }

    public func IsStruct(): Bool {
        return kindIndex == tyKindIndexSTRUCT
    }

    public func IsEnum(): Bool {
        return kindIndex == tyKindIndexENUM
    }

    public func IsCoreOptionType(): Bool {
        if (IsEnum() && TypeArgCount() == 1 && (let Some(enumTy) <- (this as EnumTy))) {
            return hasCoreEnumDecl(enumTy.declPtr, STD_LIB_OPTION)
        }
        return false
    }

    public func IsClass(): Bool {
        return kindIndex == tyKindIndexCLASS
    }

    public func IsInterface(): Bool {
        return kindIndex == tyKindIndexINTERFACE
    }

    public func IsIntersection(): Bool {
        return kindIndex == tyKindIndexINTERSECTION
    }

    public func IsUnion(): Bool {
        return kindIndex == tyKindIndexUNION
    }

    public func IsNominal(): Bool {
        return kindIndex == tyKindIndexCLASS || kindIndex == tyKindIndexINTERFACE || kindIndex == tyKindIndexSTRUCT ||
            kindIndex == tyKindIndexENUM
    }

    public func IsArray(): Bool {
        return kindIndex == tyKindIndexARRAY
    }

    public func IsStructArray(): Bool {
        if (let Some(structTy) <- (this as StructTy)) {
            if (hasCoreStructDecl(structTy.declPtr, "Array")) {
                return true
            }
        }
        return kindIndex == tyKindIndexSTRUCT && name == "Array"
    }

    public func IsPointer(): Bool {
        return kindIndex == tyKindIndexPOINTER
    }

    public func IsCString(): Bool {
        return kindIndex == tyKindIndexCSTRING
    }

    public func IsClassLike(): Bool {
        return kindIndex == tyKindIndexCLASS || kindIndex == tyKindIndexINTERFACE
    }

    public func IsFunc(): Bool {
        return kindIndex == tyKindIndexFUNC
    }

    public func IsTuple(): Bool {
        return kindIndex == tyKindIndexTUPLE
    }

    public func IsClosureType(): Bool {
        if (let Some(tupleTy) <- (this as TupleTy)) {
            return tupleTy.isClosureTy
        }
        return false
    }

    public func IsObject(): Bool {
        if (let Some(classTy) <- (this as ClassTy)) {
            if (hasCoreClassDecl(classTy.declPtr, "Object")) {
                return true
            }
        }
        return kindIndex == tyKindIndexCLASS && name == "Object"
    }

    public func IsAny(): Bool {
        if (kindIndex == tyKindIndexANY) { return true }
        if (kindIndex != tyKindIndexINTERFACE) { return false }
        if (name == "Any") { return true }
        if (let Some(it) <- (this as InterfaceTy)) { return hasCoreInterfaceDecl(it.declPtr, "Any") }
        return false
    }

    public func IsCType(): Bool {
        if (kindIndex != tyKindIndexINTERFACE) { return false }
        if (name == CTYPE_NAME) { return true }
        if (let Some(it) <- (this as InterfaceTy)) { return hasCoreInterfaceDecl(it.declPtr, CTYPE_NAME) }
        return false
    }

    public func IsNothing(): Bool {
        return kindIndex == tyKindIndexNOTHING
    }

    public func IsString(): Bool {
        if (let Some(structTy) <- (this as StructTy)) {
            if (hasCoreStructDecl(structTy.declPtr, "String")) {
                return true
            }
        }
        return kindIndex == tyKindIndexSTRUCT && name == "String"
    }

    public func IsRange(): Bool {
        if (let Some(structTy) <- (this as StructTy)) {
            if (hasCoreStructDecl(structTy.declPtr, "Range") && typeArgs.size == 1) {
                return true
            }
        }
        return kindIndex == tyKindIndexSTRUCT && name == "Range" && typeArgs.size == 1
    }

    public func Contains(ty: Ty): Bool {
        return containsMatch(this, { child: Ty => refEq(child, ty) })
    }

    public func HasInvalidTy(): Bool {
        return invalid
    }

    // tyFlagIdeal/Quest/Intersection serve as conservative O(1) fast-negatives:
    // if the bit is clear, no descendant has that kind; if set on a composite
    // type, verify live so in-place child edits (e.g. ReplaceIdealTy on a
    // non-interned child) never leave a parent reporting stale true.
    public func HasIdealTy(): Bool {
        if ((tyAggregateFlags & tyFlagIdeal) == 0u8) { return false }
        if (IsIdeal()) { return true }
        if (!HasTypeChildren()) { return false }
        return containsMatch(this, { child: Ty => child.IsIdeal() })
    }

    public func HasQuestTy(): Bool {
        if ((tyAggregateFlags & tyFlagQuest) == 0u8) { return false }
        if (IsQuest()) { return true }
        if (!HasTypeChildren()) { return false }
        return containsMatch(this, { child: Ty => child.IsQuest() })
    }

    // Set members live outside typeArgs, and raw arrays may need dimension
    // folding even without a generic element. Propagate their presence to
    // enclosing signatures so specialization can skip ordinary closed types.
    public func MayNeedInstantiation(): Bool {
        return HasGeneric() || (tyAggregateFlags & tyFlagInstantiation) != 0u8
    }

    public func HasGeneric(): Bool {
        return generic
    }

    public func HasIntersectionTy(): Bool {
        if ((tyAggregateFlags & tyFlagIntersection) == 0u8) { return false }
        if (IsIntersection()) { return true }
        if (!HasTypeChildren()) { return false }
        return containsMatch(this, { child: Ty => child.IsIntersection() })
    }

    public func HasTypeChildren(): Bool {
        if (HasTypeArgs()) { return true }
        if (!IsUnion() && !IsIntersection()) { return false }
        if (let Some(unionTy) <- (this as UnionTy)) { return !unionTy.tys.isEmpty() }
        if (let Some(intersectionTy) <- (this as IntersectionTy)) { return !intersectionTy.tys.isEmpty() }
        return false
    }

    private static func hasPlaceholderOrigin(ty: Ty): Bool {
        if (ty.IsFunc() && (let Some(fn) <- (ty as FuncTy))) { return fn.constructedWithPlaceholder }
        return ty.IsPlaceholder()
    }

    public func HasPlaceholder(visited!: Option<HashSet<Int64>> = None): Bool {
        if (let Some(seen) <- visited) { return anyTypeMatches(this, seen, hasPlaceholderOrigin) }
        return containsMatch(this, hasPlaceholderOrigin)
    }

    @OverflowWrapping
    public func PlaceholderGenerationSnapshot(): (UInt64, ArrayList<(Int64, UInt64)>) {
        let hash: Array<Int64> = [0]
        let snapshot = ArrayList<(Int64, UInt64)>(0)
        anyTypeMatches(this, HashSet<Int64>(), { child: Ty =>
            if ((let Some(gen) <- (child as GenericsTy)) && gen.isPlaceholder) {
                snapshot.add((gen.objectId, gen.placeholderGeneration))
                hash[0] = hashCombine(hashCombine(hash[0], gen.objectId), Int64(gen.placeholderGeneration))
            }
            false
        })
        return (UInt64(hash[0]), snapshot)
    }

    public func HasAliasTy(): Bool {
        if (kind == TypeKind.TYPE) { return true }
        if (!HasTypeChildren()) { return false }
        return containsMatch(this, { child: Ty => child.kind == TypeKind.TYPE })
    }

    public func IsTyArgsSingleton(): Bool {
        return TypeArgCount() == 1
    }

    public func GetGenericTyArgs(): ArrayList<Ty> {
        let out = ArrayList<Ty>(0)
        if ((IsGeneric() || HasTypeArgs()) && !collectGenericTyArgs(this, out, 0, None)) {
            collectGenericTyArgs(this, out, 0, Some(HashSet<Int64>()))
        }
        return out
    }

    public func GetGenericTyArgs(candidates: ArrayList<GenericsTy>): ArrayList<GenericsTy> {
        let out = ArrayList<GenericsTy>(0)
        if ((IsGeneric() || HasTypeArgs()) && !collectCandidateGenericTyArgs(this, candidates, out, 0, None)) {
            collectCandidateGenericTyArgs(this, candidates, out, 0, Some(HashSet<Int64>()))
        }
        return out
    }

    public open func String(): String {
        return TypeKindName(kind)
    }

    public func PrintTypeArgs(): String {
        if (!HasTypeArgs()) {
            return ""
        }
        return "<" + typeArgsString(typeArgs, ", ") + ">"
    }

    public open func Hash(): Int64 {
        return Ptr<Ty>(this).hashCode()
    }

    public open operator func ==(right: Ty): Bool {
        return refEq(this, right)
    }

    @OverflowWrapping
    public func hashCode(): Int64 {
        var value = TypeKindIndex(kind) * 131 + name.hashCode()
        for (i in 0..TypeArgCount()) {
            value = value * 131 + TypeArgAt(i).name.hashCode()
        }
        return value
    }

    public static func KindName(kind: TypeKind): String {
        return TypeKindName(kind)
    }

    public static func ToString(ty: Option<Ty>): String {
        if (let Some(value) <- ty) {
            return value.String()
        }
        return "Invalid"
    }

    public static func GetTypesToStr(tys: ArrayList<Ty>, delimiter: String): String {
        return typeArgsString(tys, delimiter)
    }

    public static func GetTypesToStableStr(tys: ArrayList<Ty>, delimiter: String): String {
        return stableTypeArgsString(tys, delimiter)
    }

    public static func IsTyCorrect(ty: Option<Ty>): Bool {
        if (let Some(value) <- ty) {
            return !value.HasInvalidTy()
        }
        return false
    }

    public static func IsTyCorrect(ty: Ty): Bool {
        return !ty.HasInvalidTy()
    }

    public static func GetPrimitiveUpperBound(ty: Ty): Ty {
        if (let Some(genTy) <- (ty as GenericsTy)) {
            if (!genTy.isPlaceholder) {
                if (let Some(lower) <- genTy.lowerBound) {
                    return lower
                }
            }
        }
        return ty
    }

    public static func GetPrimitiveUpperBound(ty: Option<Ty>): Option<Ty> {
        if (let Some(value) <- ty) {
            return Ty.GetPrimitiveUpperBound(value)
        }
        return None
    }

    public static func IsPrimitiveCType(ty: Ty): Bool {
        return ty.kindIndex == tyKindIndexUNIT || ty.kindIndex == tyKindIndexBOOLEAN ||
            ty.kindIndex == tyKindIndexINT8 || ty.kindIndex == tyKindIndexUINT8 ||
            ty.kindIndex == tyKindIndexINT16 || ty.kindIndex == tyKindIndexUINT16 ||
            ty.kindIndex == tyKindIndexINT32 || ty.kindIndex == tyKindIndexUINT32 ||
            ty.kindIndex == tyKindIndexINT64 || ty.kindIndex == tyKindIndexUINT64 ||
            ty.kindIndex == tyKindIndexINT_NATIVE || ty.kindIndex == tyKindIndexUINT_NATIVE ||
            ty.kindIndex == tyKindIndexFLOAT32 || ty.kindIndex == tyKindIndexFLOAT64
    }

    public static func IsCStructType(ty: Ty): Bool {
        if (let Some(structTy) <- (ty as StructTy)) {
            if (let Some(decl) <- structTy.declPtr) {
                return decl.TestAttr(Attribute.C)
            }
        }
        return false
    }

    public static func IsMetCType(ty: Ty): Bool {
        if (ty.kindIndex == tyKindIndexVARRAY && (let Some(varrayTy) <- (ty as VArrayTy))) {
            if (!varrayTy.typeArgs.isEmpty() && Ty.IsTyCorrect(varrayTy.typeArgs[0])) {
                return Ty.IsMetCType(varrayTy.typeArgs[0])
            }
            return false
        }
        let isCType = Ty.IsPrimitiveCType(ty) || ty.IsPointer() || ty.IsCString() ||
            ty.IsCFunc() || (ty.IsStruct() && Ty.IsCStructType(ty))
        return isCType || ty.kindIndex == tyKindIndexQUEST
    }

    public static func IsCTypeBasePointer(ty: Ty): Bool {
        return ty.IsPointer() || ty.IsCString() || ty.IsCFunc()
    }

    public static func IsCTypeConstraint(ty: Ty): Bool {
        if (Ty.IsMetCType(ty) && !Ty.IsPrimitiveCType(ty)) {
            if (let Some(structTy) <- (ty as StructTy)) {
                return structTy.name != "String"
            }
        }
        return false
    }

    public static func IsTyArgsSizeEqual(ty1: Ty, ty2: Ty): Bool {
        return ty1.TypeArgCount() == ty2.TypeArgCount()
    }

    public static func GetDeclOfTy(ty: Option<Ty>): Option<Decl> {
        if (let Some(value) <- ty) {
            if (let Some(classTy) <- (value as ClassTy)) {
                if (let Some(decl) <- classTy.decl) {
                    return decl
                }
                return None
            }
            if (let Some(interfaceTy) <- (value as InterfaceTy)) {
                if (let Some(decl) <- interfaceTy.decl) {
                    return decl
                }
                return None
            }
            if (let Some(structTy) <- (value as StructTy)) {
                if (let Some(decl) <- structTy.decl) {
                    return decl
                }
                return None
            }
            if (let Some(enumTy) <- (value as EnumTy)) {
                if (let Some(decl) <- enumTy.decl) {
                    return decl
                }
                return None
            }
            if (let Some(aliasTy) <- (value as TypeAliasTy)) {
                if (let Some(decl) <- aliasTy.declPtr) {
                    return decl
                }
                return None
            }
        }
        return None
    }

    public static func GetDeclPtrOfTy(ty: Option<Ty>): Option<Decl> {
        var decl: Option<Decl> = None
        if (let Some(value) <- ty) {
            if (let Some(classTy) <- (value as ClassTy)) {
                if (let Some(valueDecl) <- classTy.declPtr) {
                    decl = Some(valueDecl)
                }
            } else if (let Some(interfaceTy) <- (value as InterfaceTy)) {
                if (let Some(valueDecl) <- interfaceTy.declPtr) {
                    decl = Some(valueDecl)
                }
            } else if (let Some(structTy) <- (value as StructTy)) {
                if (let Some(valueDecl) <- structTy.declPtr) {
                    decl = Some(valueDecl)
                }
            } else if (let Some(enumTy) <- (value as EnumTy)) {
                if (let Some(valueDecl) <- enumTy.declPtr) {
                    decl = Some(valueDecl)
                }
            } else if (let Some(aliasTy) <- (value as TypeAliasTy)) {
                if (let Some(valueDecl) <- aliasTy.declPtr) {
                    decl = Some(valueDecl)
                }
            }
        }
        if (let Some(genericDecl) <- decl) {
            if (let Some(specificDecl) <- genericDecl.specificImplementation) {
                decl = Some(specificDecl)
            }
        }
        return decl
    }

    public static func GetInheritableDeclPtrOfTy(ty: Option<Ty>): Option<InheritableDecl> {
        if (let Some(decl) <- Ty.GetDeclPtrOfTy(ty)) {
            return decl as InheritableDecl
        }
        return None
    }

    public static func GetGenericTyOfInsTy(ty: Ty): Option<Ty> {
        if (!Ty.IsTyCorrect(ty)) {
            return None
        }
        if (let Some(classTy) <- (ty as ClassTy)) {
            if (let Some(genericTy) <- classTy.GetGenericTy()) {
                return genericTy
            }
            return None
        }
        if (let Some(interfaceTy) <- (ty as InterfaceTy)) {
            if (let Some(genericTy) <- interfaceTy.GetGenericTy()) {
                return genericTy
            }
            return None
        }
        if (let Some(structTy) <- (ty as StructTy)) {
            if (let Some(genericTy) <- structTy.GetGenericTy()) {
                return genericTy
            }
            return None
        }
        if (let Some(enumTy) <- (ty as EnumTy)) {
            if (let Some(genericTy) <- enumTy.GetGenericTy()) {
                return genericTy
            }
            return None
        }
        return None
    }

    public static func IsInitialTy(ty: Option<Ty>): Bool {
        if (let Some(value) <- ty) {
            return value.kindIndex == tyKindIndexINITIAL
        }
        return true
    }

    public static func AreTysCorrect(tys: ArrayList<Ty>): Bool {
        for (ty in tys) {
            if (ty.HasInvalidTy()) {
                return false
            }
        }
        return true
    }

    public static func ExistGeneric(tys: ArrayList<Ty>): Bool {
        return anyGeneric(tys)
    }

    public static func GetInitialTy(): Ty {
        return TyArena.Builtin(TypeKind.TYPE_INITIAL)
    }
}

public class InitialTy <: Ty {
    public init() {
        super(TypeKind.TYPE_INITIAL)
        invalid = true
    }
}

public class InvalidTy <: Ty {
    public init() {
        super(TypeKind.TYPE_INVALID)
        invalid = true
    }
}

public class QuestTy <: Ty {
    public init() {
        super(TypeKind.TYPE_QUEST)
    }
}

public open class PrimitiveTy <: Ty {
    public var bitness: UInt64 = 64

    public init(kind: TypeKind) {
        super(kind)
        name = TypeKindName(kind)
    }
}

public class NothingTy <: PrimitiveTy {
    public init() {
        super(TypeKind.TYPE_NOTHING)
    }
}

public class AnyTy <: Ty {
    public init() {
        super(TypeKind.TYPE_ANY)
        name = "Any"
    }

    public override func String(): String {
        return "Any"
    }
}

public class ArrayTy <: Ty {
    public var dims: UInt64 = 0

    public init(elemTy: Ty, dims: UInt64) {
        super(TypeKind.TYPE_ARRAY, argCapacity: 1)
        name = "RawArray"
        this.dims = dims
        typeArgs.add(elemTy)
        invalid = elemTy.HasInvalidTy()
        generic = elemTy.HasGeneric()
        tyAggregateFlags |= elemTy.tyAggregateFlags
    }

    public override func String(): String {
        var out = typeArgs[0].String()
        for (_ in 0..dims) {
            out = "Array<" + out + ">"
        }
        return out
    }

    public override func Hash(): Int64 {
        var out: Int64 = 0
        if (!typeArgs.isEmpty()) {
            out = hashCombine(out, Ptr<Ty>(typeArgs[0]).hashCode())
        }
        out = hashCombine(out, Int64(dims))
        return hashCombine(out, TypeKindIndex(TypeKind.TYPE_ARRAY))
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightArray) <- (right as ArrayTy)) {
            if (dims != rightArray.dims || typeArgs.size != rightArray.typeArgs.size) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightArray.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            return true
        }
        return false
    }
}

public class VArrayTy <: Ty {
    public var size: Int64 = 0

    public init(elemTy: Ty, size: Int64) {
        super(TypeKind.TYPE_VARRAY, argCapacity: 1)
        name = "VArray"
        this.size = size
        typeArgs.add(elemTy)
        invalid = elemTy.HasInvalidTy()
        generic = elemTy.HasGeneric()
        tyAggregateFlags |= elemTy.tyAggregateFlags
    }

    public override func String(): String {
        return "VArray<${typeArgs[0].String()}, $${size}>"
    }

    public override func Hash(): Int64 {
        var out: Int64 = 0
        if (!typeArgs.isEmpty()) {
            out = hashCombine(out, Ptr<Ty>(typeArgs[0]).hashCode())
        }
        out = hashCombine(out, size)
        return hashCombine(out, TypeKindIndex(TypeKind.TYPE_VARRAY))
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightVArray) <- (right as VArrayTy)) {
            if (size != rightVArray.size || typeArgs.size != rightVArray.typeArgs.size) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightVArray.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            return true
        }
        return false
    }
}

public class PointerTy <: Ty {
    public init(elemTy: Ty) {
        super(TypeKind.TYPE_POINTER, argCapacity: 1)
        name = "CPointer"
        typeArgs.add(elemTy)
        invalid = elemTy.HasInvalidTy()
        generic = elemTy.HasGeneric()
        tyAggregateFlags |= elemTy.tyAggregateFlags
    }

    public override func String(): String {
        return "CPointer<${typeArgs[0].String()}>"
    }

    public override func Hash(): Int64 {
        var out: Int64 = 0
        if (!typeArgs.isEmpty()) {
            out = hashCombine(out, Ptr<Ty>(typeArgs[0]).hashCode())
        }
        return hashCombine(out, TypeKindIndex(TypeKind.TYPE_POINTER))
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightPointer) <- (right as PointerTy)) {
            if (typeArgs.size != rightPointer.typeArgs.size) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightPointer.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            return true
        }
        return false
    }
}

public class CStringTy <: Ty {
    public init() {
        super(TypeKind.TYPE_CSTRING)
        name = "CString"
    }

    public override func String(): String {
        return "CString"
    }
}

public class TupleTy <: Ty {
    public var isClosureTy: Bool = false

    public init(elemTys: Array<Ty>, isClosureTy!: Bool = false) {
        super(TypeKind.TYPE_TUPLE, args: elemTys)
        name = "Tuple"
        this.isClosureTy = isClosureTy
    }

    public override func String(): String {
        let prefix = if (isClosureTy) { "Closure<" } else { "Tuple<" }
        return prefix + typeArgsString(typeArgs, ", ") + ">"
    }

    public override func Hash(): Int64 {
        var out = hashCombine(0, boolHash(isClosureTy))
        for (typeArg in typeArgs) {
            out = hashCombine(out, Ptr<Ty>(typeArg).hashCode())
        }
        return hashCombine(out, TypeKindIndex(TypeKind.TYPE_TUPLE))
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightTuple) <- (right as TupleTy)) {
            if (isClosureTy != rightTuple.isClosureTy || typeArgs.size != rightTuple.typeArgs.size) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightTuple.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            return true
        }
        return false
    }
}

// Locality belongs to a signature slot, never to the shared primitive Ty.
public class FuncTyConfig {
    public var paramModes: Array<ASTMode> = []
    public var retMode: ASTMode = ASTMode.NOT

    public func ReadModes(ft: FuncType): Unit {
        for (param in ft.paramTypes) {
            if (TypeMode(param) != ASTMode.NOT) {
                paramModes = Array<ASTMode>(ft.paramTypes.size, { i => TypeMode(ft.paramTypes[i]) })
                break
            }
        }
        retMode = TypeMode(ft.retType)
    }

    public func ReadModes(fb: FuncBody): Unit {
        if (!fb.paramLists.isEmpty()) {
            let params = fb.paramLists[0].params
            for (param in params) {
                if (TypeMode(param.typeNode) != ASTMode.NOT) {
                    paramModes = Array<ASTMode>(params.size, { i => TypeMode(params[i].typeNode) })
                    break
                }
            }
        }
        retMode = TypeMode(fb.retType)
        if ((let Some(fd) <- fb.funcDecl) && (let Some(pd) <- fd.propDecl)) {
            if (fd.isGetter) { retMode = PropertyMode(pd) }
            if (fd.isSetter) { paramModes = [PropertyMode(pd)] }
        }
    }

    private func TypeMode(t: Option<Type>): ASTMode {
        if (let Some(node) <- t) { return node.modal.map({ m => m.local }) ?? node.resolvedMode }
        return ASTMode.NOT
    }

    public var isC: Bool = false
    public var isClosureTy: Bool = false
    public var hasVariableLenArg: Bool = false
    public var noCast: Bool = false

    public init() {}
}

public class FuncTy <: Ty {
    private static let defaultConfig = FuncTyConfig()
    private let paramModes: Array<ASTMode>
    public let retMode: ASTMode

    public func ParamMode(i: Int64): ASTMode {
        return if (paramModes.isEmpty()) { ASTMode.NOT } else { paramModes[i] }
    }

    public func CopyConfig(): FuncTyConfig {
        let cfg = FuncTyConfig()
        if (!paramModes.isEmpty()) { cfg.paramModes = paramModes.clone() }
        cfg.retMode = retMode
        cfg.isC = isC
        cfg.isClosureTy = isClosureTy
        cfg.hasVariableLenArg = hasVariableLenArg
        cfg.noCast = noCast
        return cfg
    }

    public func SameModes(other: FuncTy): Bool {
        if (paramTys.size != other.paramTys.size || retMode != other.retMode) { return false }
        for (i in 0..paramTys.size) {
            if (ParamMode(i) != other.ParamMode(i)) { return false }
        }
        return true
    }

    public let paramTys: ArrayList<Ty>
    private var storedRetTy: Ty
    public mut prop retTy: Ty {
        get() { storedRetTy }
        set(value) {
            storedRetTy = value
            RefreshAggregateFlags()
        }
    }
    // Worker placeholder provenance survives signature edits without retaining old children.
    public let constructedWithPlaceholder: Bool

    public override prop typeArgs: ArrayList<Ty> {
        get() {
            let args = ArrayList<Ty>(TypeArgCount())
            args.add(all: paramTys)
            args.add(storedRetTy)
            return args
        }
    }

    public override func TypeArgCount(): Int64 { return paramTys.size + 1 }
    public override func TypeArgAt(i: Int64): Ty {
        return if (i == paramTys.size) { storedRetTy } else { paramTys[i] }
    }
    public var isC: Bool = false
    public var isClosureTy: Bool = false
    public var hasVariableLenArg: Bool = false
    public var noCast: Bool = false

    public init(paramVector: Array<Ty>, retType: Ty, cfg!: FuncTyConfig = defaultConfig) {
        super(TypeKind.TYPE_FUNC)
        paramTys = ArrayList<Ty>(paramVector.size)
        if (!cfg.paramModes.isEmpty() && cfg.paramModes.size != paramVector.size) {
            throw IllegalArgumentException("function parameter/mode arity mismatch")
        }
        paramModes = if (cfg.paramModes.isEmpty()) { cfg.paramModes } else { cfg.paramModes.clone() }
        retMode = cfg.retMode
        storedRetTy = retType
        name = "Function"
        isC = cfg.isC
        isClosureTy = cfg.isClosureTy
        hasVariableLenArg = cfg.hasVariableLenArg
        noCast = cfg.noCast
        var placeholder = retType.HasPlaceholder()
        var hasInv = retType.HasInvalidTy() || (!isC && hasVariableLenArg)
        var hasGen = retType.HasGeneric()
        var flags = retType.tyAggregateFlags
        for (param in paramVector) {
            placeholder = placeholder || param.HasPlaceholder()
            if (param.HasInvalidTy()) { hasInv = true }
            if (param.HasGeneric()) { hasGen = true }
            flags |= param.tyAggregateFlags
            paramTys.add(param)
        }
        constructedWithPlaceholder = placeholder
        invalid = hasInv
        generic = hasGen
        tyAggregateFlags = flags
    }

    public override func IsCFunc(): Bool {
        return isC
    }

    public override func String(): String {
        let parts = ArrayList<String>(0)
        for (i in 0..paramTys.size) { parts.add(paramTys[i].String() + ParamMode(i).Suffix()) }
        let params = JoinStrings(parts, ", ")
        let out = "(${params}) -> ${retTy.String()}" + retMode.Suffix()
        return if (isC) { "CFunc<" + out + ">" } else { out }
    }

    public override func Hash(): Int64 {
        var out = hashCombine(0, Ptr<Ty>(retTy).hashCode())
        for (paramTy in paramTys) {
            out = hashCombine(out, Ptr<Ty>(paramTy).hashCode())
        }
        for (i in 0..paramModes.size) {
            if (paramModes[i] != ASTMode.NOT) { out = hashCombine(out, i * 3 + Int64(paramModes[i].WireValue())) }
        }
        if (retMode != ASTMode.NOT) { out = hashCombine(out, Int64(retMode.WireValue())) }
        out = hashCombine(out, boolHash(isClosureTy))
        out = hashCombine(out, boolHash(isC))
        out = hashCombine(out, boolHash(hasVariableLenArg))
        out = hashCombine(out, boolHash(noCast))
        return hashCombine(out, TypeKindIndex(TypeKind.TYPE_FUNC))
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightFunc) <- (right as FuncTy)) {
            if (!SameModes(rightFunc) || isC != rightFunc.isC || noCast != rightFunc.noCast ||
                hasVariableLenArg != rightFunc.hasVariableLenArg || isClosureTy != rightFunc.isClosureTy ||
                !refEq(retTy, rightFunc.retTy) || paramTys.size != rightFunc.paramTys.size) {
                return false
            }
            var idx: Int64 = 0
            while (idx < paramTys.size) {
                if (!refEq(paramTys[idx], rightFunc.paramTys[idx])) {
                    return false
                }
                idx++
            }
            return true
        }
        return false
    }
}

public class UnionTy <: Ty {
    public let tys: ArrayList<Ty>

    public init(values: Array<Ty>) {
        super(TypeKind.TYPE_UNION)
        tys = ArrayList<Ty>(values.size)
        var flags: UInt8 = tyFlagInstantiation
        for (value in values) {
            tys.add(value)
            flags |= value.tyAggregateFlags
        }
        tyAggregateFlags = flags
    }

    public override func String(): String {
        return stableTypeArgsString(tys, " | ")
    }

    public override func Hash(): Int64 {
        let orderedTys = ArrayList<Ptr<Ty>>()
        for (ty in tys) {
            orderedTys.add(Ptr<Ty>(ty))
        }
        sort(orderedTys, by: { left: Ptr<Ty>, right: Ptr<Ty> => left.compare(right) }, stable: true)
        var out: Int64 = 0
        for (ty in orderedTys) {
            out = hashCombine(out, ty.hashCode())
        }
        return hashCombine(out, TypeKindIndex(TypeKind.TYPE_UNION))
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightUnion) <- (right as UnionTy)) {
            if (tys.size != rightUnion.tys.size) {
                return false
            }
            for (leftValue in tys) {
                var found = false
                for (rightValue in rightUnion.tys) {
                    if (refEq(leftValue, rightValue)) {
                        found = true
                        break
                    }
                }
                if (!found) {
                    return false
                }
            }
            return true
        }
        return false
    }
}

public class IntersectionTy <: Ty {
    public let tys: ArrayList<Ty>

    public init(values: Array<Ty>) {
        super(TypeKind.TYPE_INTERSECTION)
        tys = ArrayList<Ty>(values.size)
        var flags: UInt8 = tyFlagIntersection | tyFlagInstantiation
        for (value in values) {
            tys.add(value)
            flags |= value.tyAggregateFlags
        }
        tyAggregateFlags = flags
    }

    public override func String(): String {
        return stableTypeArgsString(tys, " & ")
    }

    public override func Hash(): Int64 {
        let orderedTys = ArrayList<Ptr<Ty>>()
        for (ty in tys) {
            orderedTys.add(Ptr<Ty>(ty))
        }
        sort(orderedTys, by: { left: Ptr<Ty>, right: Ptr<Ty> => left.compare(right) }, stable: true)
        var out: Int64 = 0
        for (ty in orderedTys) {
            out = hashCombine(out, ty.hashCode())
        }
        return hashCombine(out, TypeKindIndex(TypeKind.TYPE_INTERSECTION))
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightIntersection) <- (right as IntersectionTy)) {
            if (tys.size != rightIntersection.tys.size) {
                return false
            }
            for (leftValue in tys) {
                var found = false
                for (rightValue in rightIntersection.tys) {
                    if (refEq(leftValue, rightValue)) {
                        found = true
                        break
                    }
                }
                if (!found) {
                    return false
                }
            }
            return true
        }
        return false
    }
}

public open class ClassLikeTy <: Ty {
    public var commonDecl: Option<ClassLikeDecl> = None
    public let directSubtypes = ArrayList<Ty>(0)
    public func HasDirectSubtypes(): Bool { return !directSubtypes.isEmpty() }

    public init(kind: TypeKind, decl: ClassLikeDecl, args: Array<Ty>) {
        super(kind, args: args)
        commonDecl = decl
    }

    public init(kind: TypeKind, decl: ClassLikeDecl, argCapacity!: Int64 = 0) {
        super(kind, argCapacity: argCapacity)
        commonDecl = decl
    }

    public open func GetSuperInterfaceTys(): ArrayList<InterfaceTy> {
        return ArrayList<InterfaceTy>(0)
    }
}

public class InterfaceTy <: ClassLikeTy {
    public var declPtr: Option<InterfaceDecl> = None
    public var decl: Option<InterfaceDecl> = None

    public init(name: String, decl: InterfaceDecl, typeArgs: Array<Ty>) {
        super(TypeKind.TYPE_INTERFACE, decl, typeArgs)
        this.name = name
        this.declPtr = decl
        this.decl = decl
    }

    public override func String(): String {
        return "Interface-" + name + PrintTypeArgs()
    }

    public override func Hash(): Int64 {
        var declHash: Int64 = 0
        if (let Some(value) <- declPtr) {
            declHash = value.hashCode()
        }
        return HashNominalTy(this, declHash)
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightInterface) <- (right as InterfaceTy)) {
            if (typeArgs.size != rightInterface.typeArgs.size || name != rightInterface.name) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightInterface.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            if (let Some(leftDecl) <- declPtr) {
                if (let Some(rightDecl) <- rightInterface.declPtr) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightInterface.declPtr.isNone()
        }
        return false
    }

    public func GetGenericTy(): Option<InterfaceTy> {
        if (let Some(interfaceDecl) <- declPtr) {
            if (let Some(_) <- interfaceDecl.generic) {
                if (let Some(ty) <- interfaceDecl.GetTy()) {
                    return ty as InterfaceTy
                }
            }
        }
        return None
    }

    public override func GetSuperInterfaceTys(): ArrayList<InterfaceTy> {
        if (let Some(interfaceDecl) <- decl) {
            return interfaceDecl.GetSuperInterfaceTys()
        }
        return ArrayList<InterfaceTy>(0)
    }
}

public open class ClassTy <: ClassLikeTy {
    public var declPtr: Option<ClassDecl> = None
    public var decl: Option<ClassDecl> = None

    public init(name: String, decl: ClassDecl, typeArgs: Array<Ty>) {
        super(TypeKind.TYPE_CLASS, decl, typeArgs)
        this.name = name
        this.declPtr = decl
        this.decl = decl
    }

    public func GetSuperClassTy(): Option<ClassTy> {
        if (let Some(classDecl) <- decl) {
            for (typeNode in classDecl.inheritedTypes) {
                if (let Some(ty) <- typeNode.GetTy()) {
                    if (let Some(classTy) <- (ty as ClassTy)) {
                        return classTy
                    }
                }
            }
        }
        return None
    }

    public func GetGenericTy(): Option<ClassTy> {
        if (let Some(classDecl) <- declPtr) {
            if (let Some(_) <- classDecl.generic) {
                if (let Some(ty) <- classDecl.GetTy()) {
                    return ty as ClassTy
                }
            }
        }
        return None
    }

    public override func GetSuperInterfaceTys(): ArrayList<InterfaceTy> {
        if (let Some(classDecl) <- decl) {
            return classDecl.GetSuperInterfaceTys()
        }
        return ArrayList<InterfaceTy>(0)
    }

    public open override func String(): String {
        return "Class-" + name + PrintTypeArgs()
    }

    public open override func Hash(): Int64 {
        var declHash: Int64 = 0
        if (let Some(value) <- declPtr) {
            declHash = value.hashCode()
        }
        let base = HashNominalTy(this, declHash)
        return hashCombine(base, 0)
    }

    public open override operator func ==(right: Ty): Bool {
        if ((right as ClassThisTy).isSome()) {
            return false
        }
        if (let Some(rightClass) <- (right as ClassTy)) {
            if (typeArgs.size != rightClass.typeArgs.size || name != rightClass.name) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightClass.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            if (let Some(leftDecl) <- declPtr) {
                if (let Some(rightDecl) <- rightClass.declPtr) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightClass.declPtr.isNone()
        }
        return false
    }
}

public class ClassThisTy <: ClassTy {
    public init(name: String, decl: ClassDecl, typeArgs: Array<Ty>) {
        super(name, decl, typeArgs)
    }

    public override func String(): String {
        return "This"
    }

    public override func Hash(): Int64 {
        var declHash: Int64 = 0
        if (let Some(value) <- declPtr) {
            declHash = value.hashCode()
        }
        let base = HashNominalTy(this, declHash)
        return hashCombine(base, 1)
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightThis) <- (right as ClassThisTy)) {
            if (typeArgs.size != rightThis.typeArgs.size || name != rightThis.name) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightThis.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            if (let Some(leftDecl) <- declPtr) {
                if (let Some(rightDecl) <- rightThis.declPtr) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightThis.declPtr.isNone()
        }
        return false
    }
}

public class TypeAliasTy <: Ty {
    public var declPtr: Option<TypeAliasDecl> = None

    public init(name: String, decl: TypeAliasDecl, typeArgs: Array<Ty>) {
        super(TypeKind.TYPE, args: typeArgs)
        this.name = name
        declPtr = decl
    }

    public override func String(): String {
        return "TypeAlias-" + name + PrintTypeArgs()
    }

    public override func Hash(): Int64 {
        var declHash: Int64 = 0
        if (let Some(value) <- declPtr) {
            declHash = value.hashCode()
        }
        return HashNominalTy(this, declHash)
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightAlias) <- (right as TypeAliasTy)) {
            if (typeArgs.size != rightAlias.typeArgs.size || name != rightAlias.name) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightAlias.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            if (let Some(leftDecl) <- declPtr) {
                if (let Some(rightDecl) <- rightAlias.declPtr) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightAlias.declPtr.isNone()
        }
        return false
    }
}

public class GenericsTy <: Ty {
    public var decl: Option<GenericParamDecl> = None
    public let upperBounds = ArrayList<Ty>(0)
    public func HasUpperBounds(): Bool { return !upperBounds.isEmpty() }
    public var isUpperBoundLegal: Bool = true
    public var lowerBound: Option<Ty> = None
    public var isAliasParam: Bool = false
    public var isPlaceholder: Bool = false
    public var placeholderGeneration: UInt64 = 0u64

    public init(name: String, decl: GenericParamDecl) {
        super(TypeKind.TYPE_GENERICS)
        this.name = name
        this.decl = decl
        generic = true
    }

    public override func String(): String {
        return "Generics-" + name
    }

    public override func Hash(): Int64 {
        var out = 0
        if (let Some(genericDecl) <- decl) {
            out = hashCombine(out, genericDecl.hashCode())
        }
        return out
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightGeneric) <- (right as GenericsTy)) {
            if (let Some(leftDecl) <- decl) {
                if (let Some(rightDecl) <- rightGeneric.decl) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightGeneric.decl.isNone()
        }
        return false
    }
}

public open class EnumTy <: Ty {
    public var declPtr: Option<EnumDecl> = None
    public var decl: Option<EnumDecl> = None
    public let fieldMap = HashMap<String, Int64>(0)
    public func HasFieldMap(): Bool { return !fieldMap.isEmpty() }
    public var hasCorrespondRefEnumTy: Bool = false

    public init(name: String, decl: EnumDecl, typeArgs: Array<Ty>) {
        super(TypeKind.TYPE_ENUM, args: typeArgs)
        this.name = name
        declPtr = decl
        this.decl = decl
    }

    public func IsNonExhaustive(): Bool {
        if (let Some(enumDecl) <- decl) {
            return enumDecl.hasEllipsis
        }
        return false
    }

    public func GetGenericTy(): Option<EnumTy> {
        if (let Some(enumDecl) <- declPtr) {
            if (let Some(_) <- enumDecl.generic) {
                if (let Some(ty) <- enumDecl.GetTy()) {
                    return ty as EnumTy
                }
            }
        }
        return None
    }

    public func GetSuperInterfaceTys(): ArrayList<InterfaceTy> {
        if (let Some(enumDecl) <- decl) {
            return enumDecl.GetSuperInterfaceTys()
        }
        return ArrayList<InterfaceTy>(0)
    }

    public open override func String(): String {
        return "Enum-" + name + PrintTypeArgs()
    }

    public open override func Hash(): Int64 {
        var declHash: Int64 = 0
        if (let Some(value) <- declPtr) {
            declHash = value.hashCode()
        }
        let base = HashNominalTy(this, declHash)
        return hashCombine(base, 0)
    }

    public open override operator func ==(right: Ty): Bool {
        if ((right as RefEnumTy).isSome()) {
            return false
        }
        if (let Some(rightEnum) <- (right as EnumTy)) {
            if (typeArgs.size != rightEnum.typeArgs.size || name != rightEnum.name) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightEnum.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            if (let Some(leftDecl) <- declPtr) {
                if (let Some(rightDecl) <- rightEnum.declPtr) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightEnum.declPtr.isNone()
        }
        return false
    }
}

public class RefEnumTy <: EnumTy {
    public init(name: String, decl: EnumDecl, typeArgs: Array<Ty>) {
        super(name, decl, typeArgs)
        hasCorrespondRefEnumTy = true
    }

    public override func String(): String {
        return "Enum-" + name + PrintTypeArgs() + "(asRef)"
    }

    public override func Hash(): Int64 {
        var declHash: Int64 = 0
        if (let Some(value) <- declPtr) {
            declHash = value.hashCode()
        }
        let base = HashNominalTy(this, declHash)
        return hashCombine(base, 1)
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightRefEnum) <- (right as RefEnumTy)) {
            if (typeArgs.size != rightRefEnum.typeArgs.size || name != rightRefEnum.name) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightRefEnum.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            if (let Some(leftDecl) <- declPtr) {
                if (let Some(rightDecl) <- rightRefEnum.declPtr) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightRefEnum.declPtr.isNone()
        }
        return false
    }
}

public class StructTy <: Ty & Equatable<StructTy> {
    public var declPtr: Option<StructDecl> = None
    public var decl: Option<StructDecl> = None

    public init(name: String, decl: StructDecl, typeArgs: Array<Ty>) {
        super(TypeKind.TYPE_STRUCT, args: typeArgs)
        this.name = name
        declPtr = decl
        this.decl = decl
    }

    public override func String(): String {
        return "Struct-" + name + PrintTypeArgs()
    }

    public override func Hash(): Int64 {
        var declHash: Int64 = 0
        if (let Some(value) <- declPtr) {
            declHash = value.hashCode()
        }
        return HashNominalTy(this, declHash)
    }

    public override operator func ==(right: Ty): Bool {
        if (let Some(rightStruct) <- (right as StructTy)) {
            if (typeArgs.size != rightStruct.typeArgs.size || name != rightStruct.name) {
                return false
            }
            var idx: Int64 = 0
            while (idx < typeArgs.size) {
                if (!refEq(typeArgs[idx], rightStruct.typeArgs[idx])) {
                    return false
                }
                idx++
            }
            if (let Some(leftDecl) <- declPtr) {
                if (let Some(rightDecl) <- rightStruct.declPtr) {
                    return refEq(leftDecl, rightDecl)
                }
                return false
            }
            return rightStruct.declPtr.isNone()
        }
        return false
    }

    public operator func ==(right: StructTy): Bool {
        return (this as Ty) == (right as Ty)
    }

    public func GetGenericTy(): Option<StructTy> {
        if (let Some(structDecl) <- declPtr) {
            if (let Some(_) <- structDecl.generic) {
                if (let Some(ty) <- structDecl.GetTy()) {
                    return ty as StructTy
                }
            }
        }
        return None
    }

    public func GetSuperInterfaceTys(): ArrayList<InterfaceTy> {
        if (let Some(structDecl) <- decl) {
            return structDecl.GetSuperInterfaceTys()
        }
        return ArrayList<InterfaceTy>(0)
    }
}

public func CompTyByNames(ty1: Option<Ty>, ty2: Option<Ty>): Bool {
    if (let Some(left) <- ty1) {
        if (let Some(right) <- ty2) {
            let leftStr = left.String()
            let rightStr = right.String()
            return leftStr < rightStr || (leftStr == rightStr && left.Hash() < right.Hash())
        }
        return false
    }
    if (let Some(_) <- ty2) {
        return true
    }
    return false
}
