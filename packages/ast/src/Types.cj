package cjcj::ast

import std.collection.*
import std.sort.*
import std.sync.AtomicInt64
import cjcj::utils.Identifiable

private let CORE_PACKAGE_NAME: String = "std.core"
private let STD_LIB_OPTION: String = "Option"
private let CTYPE_NAME: String = "CType"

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
    return left.objectId < right.objectId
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
internal func hashCombine(seed: Int64, value: Int64): Int64 {
    return seed * 1315423911 + value + 0x9e3779b9
}

private func genericLowerBound(ty: Ty): Option<Ty> {
    if (let Some(gen) <- (ty as GenericsTy)) {
        return gen.lowerBound
    }
    return None
}

private func hasCoreDecl<T>(decl: Option<T>, name: String): Bool where T <: Decl {
    let value = decl ?? return false
    return value.fullPackageName == CORE_PACKAGE_NAME && value.identifier == name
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

private func containsGenericArg(values: ArrayList<Ty>, ty: Ty): Bool {
    for (value in values) {
        if (refEq(value, ty)) {
            return true
        }
    }
    return false
}

private func containsGenericCandidate(values: ArrayList<GenericsTy>, ty: GenericsTy): Bool {
    for (value in values) {
        if (refEq(value, ty)) {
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
            return hasCoreDecl(enumTy.declPtr, STD_LIB_OPTION)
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
            if (hasCoreDecl(structTy.declPtr, "Array")) {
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
            if (hasCoreDecl(classTy.declPtr, "Object")) {
                return true
            }
        }
        return kindIndex == tyKindIndexCLASS && name == "Object"
    }

    public func IsAny(): Bool {
        if (kindIndex == tyKindIndexANY) { return true }
        if (kindIndex != tyKindIndexINTERFACE) { return false }
        if (let Some(it) <- (this as InterfaceTy)) { return hasCoreDecl(it.declPtr, "Any") }
        return false
    }

    public func IsCType(): Bool {
        if (kindIndex != tyKindIndexINTERFACE) { return false }
        if (let Some(it) <- (this as InterfaceTy)) { return hasCoreDecl(it.declPtr, CTYPE_NAME) }
        return false
    }

    public func IsNothing(): Bool {
        return kindIndex == tyKindIndexNOTHING
    }

    public func IsString(): Bool {
        if (let Some(structTy) <- (this as StructTy)) {
            if (hasCoreDecl(structTy.declPtr, "String")) {
                return true
            }
        }
        return kindIndex == tyKindIndexSTRUCT && name == "String"
    }

    public func IsRange(): Bool {
        if (let Some(structTy) <- (this as StructTy)) {
            if (hasCoreDecl(structTy.declPtr, "Range") && typeArgs.size == 1) {
                return true
            }
        }
        return kindIndex == tyKindIndexSTRUCT && name == "Range" && typeArgs.size == 1
    }

    public func IsPrimitiveRange(): Bool {
        let range = (this as StructTy) ?? return false
        return hasCoreDecl(range.declPtr, "Range") && typeArgs.size == 1 &&
            (typeArgs[0].IsSignedInteger() || typeArgs[0].IsUnsignedInteger())
    }

    public func ContainsAny(tys: ArrayList<GenericsTy>): Bool {
        return containsMatch(this, { child: Ty =>
            for (ty in tys) {
                if (refEq(child, ty)) { return true }
            }
            false
        })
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
        return this.objectId.hashCode()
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

private func hashTypeSet(tys: ArrayList<Ty>, kind: TypeKind): Int64 {
    let ids = Array<Int64>(tys.size, { i => tys[i].objectId })
    sort(ids)
    var out: Int64 = 0
    for (id in ids) { out = hashCombine(out, id.hashCode()) }
    return hashCombine(out, TypeKindIndex(kind))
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
        return hashTypeSet(tys, TypeKind.TYPE_UNION)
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
        return hashTypeSet(tys, TypeKind.TYPE_INTERSECTION)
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

public func CompTyByNames(ty1: Option<Ty>, ty2: Option<Ty>): Bool {
    if (let Some(left) <- ty1) {
        if (let Some(right) <- ty2) {
            let leftStr = left.String()
            let rightStr = right.String()
            return leftStr < rightStr || (leftStr == rightStr && left.Hash() < right.Hash())
        }
        return false
    }
    return ty2.isSome()
}
