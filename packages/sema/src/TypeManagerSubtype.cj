package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::utils.PData

public enum TypeCompatibility {
    | INCOMPATIBLE
    | SUBTYPE
    | IDENTICAL
}

private func TypeCompatibilityIndex(value: TypeCompatibility): Int64 {
    match (value) {
        case TypeCompatibility.INCOMPATIBLE => 0
        case TypeCompatibility.SUBTYPE => 1
        case TypeCompatibility.IDENTICAL => 2
    }
}

extend TypeCompatibility <: Equatable<TypeCompatibility> {
    public operator func ==(right: TypeCompatibility): Bool {
        return TypeCompatibilityIndex(this) == TypeCompatibilityIndex(right)
    }

    public operator func !=(right: TypeCompatibility): Bool {
        return !(this == right)
    }
}

// C++ TypeManager.h:483-512 SubtypeCacheKey, SubtypeCacheKeyHash and SubtypeCacheKeyEqual.
internal struct SubtypeCacheKey <: Hashable & Equatable<SubtypeCacheKey> {
    private let leaf: Ty
    private let root: Ty
    private let implicitBoxed: Bool
    private let allowOptionBox: Bool
    private let includeArkTSImplicitSupertype: Bool
    private let hash: Int64

    @OverflowWrapping
    public init(leaf: Ty, root: Ty, implicitBoxed!: Bool = true, allowOptionBox!: Bool = true,
        includeArkTSImplicitSupertype!: Bool = true) {
        this.leaf = leaf
        this.root = root
        this.implicitBoxed = implicitBoxed
        this.allowOptionBox = allowOptionBox
        this.includeArkTSImplicitSupertype = includeArkTSImplicitSupertype
        let types = leaf.hashCode() * 131 + root.hashCode()
        let boxing = types * 131 + (if (implicitBoxed) { 1 } else { 0 })
        let options = boxing * 131 + (if (allowOptionBox) { 1 } else { 0 })
        hash = options * 131 + (if (includeArkTSImplicitSupertype) { 1 } else { 0 })
    }

    public operator func ==(right: SubtypeCacheKey): Bool {
        return leaf == right.leaf && root == right.root && implicitBoxed == right.implicitBoxed &&
            allowOptionBox == right.allowOptionBox && includeArkTSImplicitSupertype == right.includeArkTSImplicitSupertype
    }

    public operator func !=(right: SubtypeCacheKey): Bool {
        return !(this == right)
    }

    public func hashCode(): Int64 { return hash }
}

internal struct SubtypeIdKey <: Hashable & Equatable<SubtypeIdKey> {
    private let pair: UInt64
    private let args: UInt64
    private let flags: UInt8

    public init(leaf: TyId, root: TyId, leafArg0Id: TyId, rootArg0Id: TyId, implicitBoxed: Bool, allowOptionBox: Bool,
        includeArkTSImplicitSupertype: Bool) {
        pair = (UInt64(leaf.raw) << 32) | UInt64(root.raw)
        args = (UInt64(leafArg0Id.raw) << 32) | UInt64(rootArg0Id.raw)
        flags = (if (implicitBoxed) { 1u8 } else { 0u8 }) | (if (allowOptionBox) { 2u8 } else { 0u8 }) |
            (if (includeArkTSImplicitSupertype) { 4u8 } else { 0u8 })
    }

    public operator func ==(other: SubtypeIdKey): Bool { return pair == other.pair && args == other.args && flags == other.flags }
    public operator func !=(other: SubtypeIdKey): Bool { return !(this == other) }

    @OverflowWrapping
    public func hashCode(): Int64 {
        let hash = (pair >> 32) * 131 + UInt64(UInt32(pair))
        return Int64(((hash * 131 + (args >> 32)) * 131 + UInt64(UInt32(args))) * 131 + UInt64(flags))
    }
}

private const SUBTYPE_STRUCTURAL_CACHE_LIMIT: Int64 = 1024

extend TypeManager {
    public func GetRealExtendedTy(child: Ty, interfaceTy: Ty): Ty {
        if (interfaceTy.IsInterface() && child.IsClass() && !isTyExtendInterface(child, interfaceTy)) {
            if (let Some(superTy) <- getExtendInterfaceSuperTy(child, interfaceTy)) {
                return superTy
            }
        }
        return child
    }

    public func GetAllSuperTys(ty: Ty, typeMapping!: TypeSubst = TypeSubst(), withExtended!: Bool = true): TySet {
        return ReadAllSuperTys(ty, typeMapping: typeMapping, withExtended: withExtended).Clone()
    }

    // Read-only queries over the (possibly cached) super type set. They avoid the Clone() done by
    // GetAllSuperTys and never hand the cached TySet itself to the caller.
    internal func AnySuperTy(ty: Ty, pred: (Ty) -> Bool, withExtended!: Bool = true): Bool {
        for (superTy in readAllSuperTysNoSubst(ty, withExtended).values) {
            if (pred(superTy)) {
                return true
            }
        }
        return false
    }

    internal func ForEachSuperTy(ty: Ty, visit: (Ty) -> Unit, withExtended!: Bool = true): Unit {
        for (superTy in readAllSuperTysNoSubst(ty, withExtended).values) {
            visit(superTy)
        }
    }

    internal func CopyAllSuperTysTo(ty: Ty, dst: TySet, withExtended!: Bool = true): Unit {
        dst.AddAll(readAllSuperTysNoSubst(ty, withExtended))
    }

    // Internal callers borrow the cached set and must not change it.
    private func noSubstSuperTysFor(withExtended: Bool): HashMap<Int64, TySet> {
        return if (withExtended) { noSubstSuperTysWithExtended } else { noSubstSuperTys }
    }

    // Empty-mapping super-type read for callers that have no substitution at hand. A hit costs
    // one Int64 probe; only a miss allocates the empty TypeSubst the general path expects.
    private func readAllSuperTysNoSubst(ty: Ty, withExtended: Bool): TySet {
        if (let Some(cached) <- noSubstSuperTysFor(withExtended).get(ty.objectId)) {
            return cached
        }
        return ReadAllSuperTys(ty, typeMapping: TypeSubst(), withExtended: withExtended)
    }

    private func ReadAllSuperTys(ty: Ty, typeMapping!: TypeSubst = TypeSubst(), withExtended!: Bool = true): TySet {
        if (!Ty.IsTyCorrect(ty)) {
            return TySet()
        }
        let unsubstituted = typeMapping.IsEmpty()
        if (unsubstituted) {
            if (let Some(cached) <- noSubstSuperTysFor(withExtended).get(ty.objectId)) { return cached }
        } else {
            let key = SubstitutionCacheKey(ty.objectId, typeMapping, variant: withExtended)
            if (let Some(cached) <- tyToSuperTysMap.get(key)) { return cached }
        }
        let out = TySet()
        let maybeInstTy = ApplyTypeSubstForTy(typeMapping, ty)
        if (maybeInstTy.IsClassLike() || maybeInstTy.IsStruct()) {
            out.Add(maybeInstTy)
        } else if (let Some(genTy) <- (maybeInstTy as GenericsTy)) {
            out.AddAll(GetAllUpperBounds(genTy))
            out.Add(genTy)
        } else if (let Some(intersectionTy) <- (maybeInstTy as IntersectionTy)) {
            for (item in intersectionTy.tys) {
                out.AddAll(ReadAllSuperTys(item, typeMapping: typeMapping, withExtended: withExtended))
            }
            out.Add(intersectionTy)
        }
        if (ty.IsNominal()) {
            collectNominalSuperTys(ty, typeMapping, withExtended, out)
        }
        if (withExtended) {
            for (extendInterfaceTy in ReadAllExtendInterfaceTy(ty).values) {
                out.Add(GetInstantiatedTy(extendInterfaceTy, typeMapping))
            }
        }
        if (!ty.HasPlaceholder()) {
            if (unsubstituted) {
                noSubstSuperTysFor(withExtended)[ty.objectId] = out
            } else {
                tyToSuperTysMap[SubstitutionCacheKey(ty.objectId, typeMapping, variant: withExtended, snapshot: true)] = out
            }
        }
        return out
    }

    public func HasSuperTy(ty: Ty, superTy: Ty, typeMapping: TypeSubst, withExtended!: Bool = true): Bool {
        if (!Ty.IsTyCorrect(ty) || !Ty.IsTyCorrect(superTy)) {
            return false
        }
        let maybeInstTy = if (typeMapping.IsEmpty()) { ty } else { GetInstantiatedTy(ty, typeMapping) }
        if (SameTy(maybeInstTy, superTy)) {
            return true
        }
        if (let Some(genTy) <- (maybeInstTy as GenericsTy)) {
            if (GetAllUpperBounds(genTy).Contains(superTy)) {
                return true
            }
        } else if (let Some(intersectionTy) <- (maybeInstTy as IntersectionTy)) {
            for (item in intersectionTy.tys) {
                if (HasSuperTy(item, superTy, typeMapping, withExtended: withExtended)) {
                    return true
                }
            }
        }
        if (ty.IsNominal() && hasNominalSuperTy(ty, superTy, typeMapping, withExtended)) {
            return true
        }
        return withExtended && HasExtendedInterfaceTy(ty, superTy, typeMapping)
    }

    public func GetAllCommonSuperTys(tys: TySet): TySet {
        if (tys.values.isEmpty()) {
            return TySet()
        }
        var supers = GetAllSuperTys(tys.values[0])
        let firstWithSelf = tys.values[0]
        if (Ty.IsTyCorrect(firstWithSelf)) {
            supers.Add(firstWithSelf)
        }
        let supersNext = TySet()
        for (ty in tys.values) {
            let supersCur = TySet()
            if (Ty.IsTyCorrect(ty)) {
                supersCur.AddAll(readAllSuperTysNoSubst(ty, true))
                supersCur.Add(ty)
            }
            for (candidate in supersCur.values) {
                if (supers.Contains(candidate)) {
                    supersNext.Add(candidate)
                }
            }
            supers.Clear()
            supers.AddAll(supersNext)
            supersNext.Clear()
        }
        return supers
    }

    public func GetAllSuperInterfaceTysBFS(decl: InheritableDecl): ArrayList<InterfaceTy> {
        let out = ArrayList<InterfaceTy>()
        let queue = ArrayList<InterfaceTy>()
        let mappings = ArrayList<TypeSubst>()
        for (ty in decl.GetSuperInterfaceTys()) {
            queue.add(ty)
            mappings.add(GetSubstituteMapping(ty, TypeSubst()))
        }
        var index: Int64 = 0
        while (index < queue.size) {
            let item = queue[index]
            let itemMapping = mappings[index]
            index++
            if (!containsInterface(out, item)) {
                out.add(item)
                if (let Some(interfaceDecl) <- item.declPtr) {
                    for (parentType in interfaceDecl.inheritedTypes) {
                        if (let Some(parentTy) <- parentType.GetTy()) {
                            if (let Some(parentInterfaceTy) <- (parentTy as InterfaceTy)) {
                                let parentMapping = GetSubstituteMapping(parentInterfaceTy, itemMapping)
                                if (let Some(instParent) <- (GetInstantiatedTy(parentInterfaceTy, itemMapping) as InterfaceTy)) {
                                    queue.add(instParent)
                                    mappings.add(parentMapping)
                                }
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    public func IsSubtype(leaf: Ty, root: Ty, implicitBoxed!: Bool = true, allowOptionBox!: Bool = true,
        includeArkTSImplicitSupertype!: Bool = true): Bool {
        if (refEq(leaf, root)) {
            return Ty.IsTyCorrect(leaf)
        }
        if (!Ty.IsTyCorrect(leaf) || !Ty.IsTyCorrect(root)) {
            return false
        }
        if (leaf.IsQuest() || root.IsQuest()) {
            return true
        }
        let ffiFastCheck = root.IsCType() && Ty.IsMetCType(leaf)
        let fastCheck = ffiFastCheck || SameTy(leaf, root) || (leaf.IsNothing() && !root.IsPlaceholder()) ||
            ((implicitBoxed || leaf.IsClassLike()) && root.IsAny() && !leaf.IsPlaceholder())
        if (fastCheck) {
            return true
        }
        if (IsCopyInterface(root) && IsModalCopyType(leaf)) { return true }
        if (root.IsNothing()) {
            return false
        }
        if (includeArkTSImplicitSupertype && IsArkTSRootInterface(root) && IsArkTSCompatibleLeaf(leaf, implicitBoxed)) {
            return true
        }
        let idKey = subtypeKey(leaf, root, implicitBoxed, allowOptionBox, includeArkTSImplicitSupertype)
        let generation = subtypeGeneration
        if (let Some(key) <- idKey) {
            if (let Some(cached) <- subtypeIdCache.get(key)) { return cached }
            subtypeIdCache[key] = false
            let result = ComputeSubtype(leaf, root, implicitBoxed, allowOptionBox, includeArkTSImplicitSupertype)
            // Publish into the same row even when inference changes the live types.
            if (generation == canonicalTypes.generation) {
                if (leaf.HasPlaceholder() || root.HasPlaceholder()) {
                    subtypeIdCache.remove(key)
                } else if (result) {
                    subtypeIdCache[key] = true
                }
            }
            return result
        }
        let key = SubtypeCacheKey(leaf, root, implicitBoxed: implicitBoxed, allowOptionBox: allowOptionBox,
            includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)
        if (let Some(cached) <- subtypeCache.get(key)) { return cached }
        if (!activeStructuralSubtypes.add(key)) { return false }
        let result: Bool
        try {
            result = ComputeSubtype(leaf, root, implicitBoxed, allowOptionBox, includeArkTSImplicitSupertype)
        } finally {
            activeStructuralSubtypes.remove(key)
        }
        // Structural keys retain both types. Limit completed entries independently of recursion.
        if (generation == canonicalTypes.generation && !leaf.HasPlaceholder() && !root.HasPlaceholder()) {
            if (subtypeCache.size >= SUBTYPE_STRUCTURAL_CACHE_LIMIT) { subtypeCache.clear() }
            subtypeCache[key] = result
        }
        return result
    }

    private func ComputeSubtype(leaf: Ty, root: Ty, implicitBoxed: Bool, allowOptionBox: Bool,
        includeArkTSImplicitSupertype: Bool): Bool {
        if (isCommonAndSpecificRelation(leaf, root) || isPlaceholderSubtype(leaf, root) ||
            isGenericSubtype(leaf, root, implicitBoxed, allowOptionBox, includeArkTSImplicitSupertype) ||
            isClassLikeSubtype(leaf, root, implicitBoxed, allowOptionBox, includeArkTSImplicitSupertype) ||
            isPointerSubtype(leaf, root) ||
            isStructOrEnumSubtype(leaf, root, implicitBoxed, allowOptionBox, includeArkTSImplicitSupertype) ||
            IsFuncSubtype(leaf, root, includeArkTSImplicitSupertype: includeArkTSImplicitSupertype) ||
            IsTupleSubtype(leaf, root, includeArkTSImplicitSupertype: includeArkTSImplicitSupertype) ||
            isArraySubtype(leaf, root) || isVArraySubtype(leaf, root) || isPrimitiveSubtype(leaf, root)) {
            return true
        }
        if (!implicitBoxed || leaf.IsGeneric() || !root.IsInterface()) { return false }
        ReadAllExtendInterfaceTy(leaf).Contains(root) ||
            ((leaf.HasPlaceholder() || root.HasPlaceholder()) &&
                LocalTypeArgumentSynthesis.Unify(this, constraints, leaf, root))
    }

    public func IsFuncSubtype(leaf: Ty, root: Ty,
        includeArkTSImplicitSupertype!: Bool = true): Bool {
        let left = (leaf as FuncTy) ?? return false
        let right = (root as FuncTy) ?? return false
        left.retMode.IsSubMode(right.retMode) &&
            IsFuncParametersSubtype(left, right, includeArkTSImplicitSupertype: includeArkTSImplicitSupertype) &&
            IsSubtype(left.retTy, right.retTy, implicitBoxed: left.noCast || right.noCast,
                includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)
    }

    public func IsFuncParametersSubtype(leaf: FuncTy, root: FuncTy,
        includeArkTSImplicitSupertype!: Bool = true): Bool {
        if (leaf.paramTys.size != root.paramTys.size) {
            return false
        }
        let noCast = leaf.noCast || root.noCast
        for (idx in 0..leaf.paramTys.size) {
            if (!root.ParamMode(idx).IsSubMode(leaf.ParamMode(idx)) ||
                !IsSubtype(root.paramTys[idx], leaf.paramTys[idx], implicitBoxed: noCast,
                    includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
                return false
            }
        }
        return leaf.isC == root.isC && leaf.hasVariableLenArg == root.hasVariableLenArg
    }

    public func IsTupleSubtype(leaf: Ty, root: Ty,
        includeArkTSImplicitSupertype!: Bool = true): Bool {
        if (let Some(leftTuple) <- (leaf as TupleTy)) {
            if (let Some(rightTuple) <- (root as TupleTy)) {
                if (leftTuple.typeArgs.size != rightTuple.typeArgs.size) {
                    return false
                }
                for (idx in 0..leftTuple.typeArgs.size) {
                    if (!IsSubtype(leftTuple.typeArgs[idx], rightTuple.typeArgs[idx], implicitBoxed: false,
                        includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
                        return false
                    }
                }
                return true
            }
        }
        return false
    }

    public func IsTyEqual(subTy: Ty, baseTy: Ty): Bool {
        try (cs = constraints.CommitScope()) {
            if (IsSubtype(subTy, baseTy, implicitBoxed: false, allowOptionBox: false) &&
                IsSubtype(baseTy, subTy, implicitBoxed: false, allowOptionBox: false)) {
                return true
            }
            constraints.Reset()
            return false
        }
        return false
    }

    public func IsPlaceholderEqual(leaf: Ty, root: Ty): Bool {
        return leaf.IsPlaceholder() && root.IsPlaceholder() && SameTy(leaf, root)
    }

    public func IsLitBoxableType(leaf: Ty, root: Ty): Bool {
        if (!Ty.IsTyCorrect(leaf) || !Ty.IsTyCorrect(root)) {
            return false
        }
        if (SameTy(leaf, root) || (root.IsInteger() && leaf.IsInteger()) ||
            (root.IsFloating() && leaf.IsFloating())) {
            return true
        }
        if (IsSubtype(leaf, root)) {
            return true
        }
        if (root.IsCoreOptionType() && root.TypeArgCount() == 1) {
            return IsLitBoxableType(leaf, root.TypeArgAt(0))
        }
        return false
    }

    public func HasExtensionRelation(childTy: Ty, interfaceTy: Ty): Bool {
        if (!Ty.IsTyCorrect(childTy) || !Ty.IsTyCorrect(interfaceTy)) {
            return false
        }
        let validRelation = childTy.kind != TypeKind.TYPE_INTERFACE && childTy.kind != TypeKind.TYPE_NOTHING &&
            interfaceTy.kind == TypeKind.TYPE_INTERFACE
        if (!validRelation) {
            return false
        }
        if (interfaceTy.IsAny()) {
            return true
        }
        if (!childTy.IsClass()) {
            return readAllSuperTysNoSubst(childTy, true).Contains(interfaceTy)
        }
        return ReadAllExtendInterfaceTy(childTy).Contains(interfaceTy)
    }

    public func IsFuncParameterTypesIdentical(t1: FuncTy, t2: FuncTy): Bool {
        if (!Ty.IsTyCorrect(t1) || !Ty.IsTyCorrect(t2) || t1.paramTys.size != t2.paramTys.size) {
            return false
        }
        for (idx in 0..t2.paramTys.size) {
            if (t1.ParamMode(idx) != t2.ParamMode(idx) ||
                CheckTypeCompatibility(t1.paramTys[idx], t2.paramTys[idx], implicitBoxed: false) !=
                TypeCompatibility.IDENTICAL) {
                return false
            }
        }
        return true
    }

    public func IsFuncParameterTypesIdentical(paramTys1: ArrayList<Ty>, paramTys2: ArrayList<Ty>,
        typeMapping!: TypeSubst = TypeSubst()): Bool {
        if (paramTys1.size != paramTys2.size) {
            return false
        }
        for (idx in 0..paramTys2.size) {
            let paramTy1 = GetInstantiatedTy(paramTys1[idx], typeMapping)
            if (CheckTypeCompatibility(paramTy1, paramTys2[idx], implicitBoxed: false) !=
                TypeCompatibility.IDENTICAL) {
                return false
            }
        }
        return true
    }

    public func CheckTypeCompatibility(lvalue: Ty, rvalue: Ty, implicitBoxed!: Bool = true,
        isGeneric!: Bool = false): TypeCompatibility {
        if (!Ty.IsTyCorrect(lvalue) || !Ty.IsTyCorrect(rvalue)) {
            return TypeCompatibility.INCOMPATIBLE
        }
        if (SameTy(lvalue, rvalue) || isCommonAndSpecificRelation(lvalue, rvalue)) {
            return TypeCompatibility.IDENTICAL
        }
        if (IsSubtype(lvalue, rvalue, implicitBoxed: implicitBoxed)) {
            return TypeCompatibility.SUBTYPE
        }
        if (isGeneric && checkGenericType(lvalue, rvalue, implicitBoxed)) {
            return TypeCompatibility.IDENTICAL
        }
        if (lvalue.IsEnum() && rvalue.IsEnum()) {
            if (let Some(leftEnum) <- (lvalue as EnumTy)) {
                if (let Some(rightEnum) <- (rvalue as EnumTy)) {
                    if (isEnumCompatibleForSubtype(leftEnum, rightEnum, implicitBoxed)) {
                        return TypeCompatibility.IDENTICAL
                    }
                }
            }
        }
        return TypeCompatibility.INCOMPATIBLE
    }

    public func GetAllExtendInterfaceTy(ty: Ty): TySet {
        return ReadAllExtendInterfaceTy(ty).Clone()
    }

    // Internal callers borrow the cached set and must not change it.
    private func ReadAllExtendInterfaceTy(ty: Ty): TySet {
        if (!Ty.IsTyCorrect(ty)) {
            return TySet()
        }
        if (let Some(cached) <- tyExtendInterfaceTyMap.get(ty.objectId)) {
            return cached
        }
        let out = getAllExtendInterfaceTyHelper(GetAllExtendsByTy(ty), GetTypeArgs(ty))
        if (ty.IsClass()) {
            let directSupers = readAllSuperTysNoSubst(ty, false)
            for (superTy in directSupers.values) {
                if (SameTy(superTy, ty)) {
                    continue
                }
                if (let Some(classTy) <- (superTy as ClassTy)) {
                    if (let Some(classDecl) <- classTy.declPtr) {
                        out.AddAll(getAllExtendInterfaceTyHelper(GetDeclExtends(classDecl), GetTypeArgs(superTy)))
                    }
                }
            }
        }
        if (!ty.HasPlaceholder()) {
            tyExtendInterfaceTyMap[ty.objectId] = out
        }
        return out
    }

    public func HasExtendedInterfaceTy(ty: Ty, superTy: Ty, typeMapping: TypeSubst): Bool {
        if (!Ty.IsTyCorrect(ty) || !Ty.IsTyCorrect(superTy)) {
            return false
        }
        if (HasExtendInterfaceTyHelper(superTy, GetAllExtendsByTy(ty), GetTypeArgs(ty))) {
            return true
        }
        if (ty.IsClass()) {
            if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(ty))) {
                let substituteMapping = GetSubstituteMapping(ty, typeMapping)
                for (inheritedType in decl.inheritedTypes) {
                    if (let Some(inheritedTy) <- inheritedType.GetTy()) {
                        if (inheritedTy.IsClass() && IsInheritableType(inheritedTy)) {
                            return HasExtendedInterfaceTy(inheritedTy, superTy, substituteMapping)
                        }
                    }
                }
            }
        }
        return false
    }

    public func GetOverrideDeclInClassLike(baseDecl: Decl, funcDecl: FuncDecl,
        withAbstractOverrides!: Bool = false): Option<Decl> {
        for (member in baseDecl.GetMemberDecls()) {
            if (member.astKind != ASTKind.FUNC_DECL && member.astKind != ASTKind.PROP_DECL) {
                continue
            }
            if ((!withAbstractOverrides && member.TestAttr(Attribute.ABSTRACT)) ||
                member.TestAttr(Attribute.GENERIC)) {
                continue
            }
            if (let Some(memberFunc) <- (member as FuncDecl)) {
                if (IsFuncDeclSubType(memberFunc, funcDecl)) {
                    return memberFunc
                }
            } else if (let Some(propDecl) <- (member as PropDecl)) {
                for (getter in propDecl.getters) {
                    if (IsFuncDeclSubType(getter, funcDecl)) {
                        return getter
                    }
                }
                for (setter in propDecl.setters) {
                    if (IsFuncDeclSubType(setter, funcDecl)) {
                        return setter
                    }
                }
            }
        }
        return None
    }

    public func GetTopOverriddenFuncDecl(funcDecl: Option<FuncDecl>): Option<FuncDecl> {
        let fd = funcDecl ?? return None
        let seed = fd.genericDecl.flatMap({ decl => decl as FuncDecl }) ?? fd
        // Serialize the resolver walk because instantiation writes manager caches.
        let tops = synchronized(overrideResolverImplMutex) {
            let ownerTy = fd.outerDecl.flatMap({ owner => owner.GetTy() }) ?? return fd
            OverrideFunctionResolver(this).GetTopOverriddenFuncs(ownerTy, seed)
        }
        tops.iterator().next() ?? fd
    }

    public func IsFuncDeclSubType(decl: FuncDecl, funcDecl: FuncDecl): Bool {
        if (!SameModalInputs(decl, funcDecl)) { return false }
        if (decl.identifier != funcDecl.identifier) {
            return false
        }
        if (let Some(leftTy) <- decl.GetTy()) {
            if (let Some(leftFuncTy) <- (leftTy as FuncTy)) {
                if (let Some(rightTy) <- funcDecl.GetTy()) {
                    if (let Some(rightFuncTy) <- (rightTy as FuncTy)) {
                        return IsFuncTySubType(leftFuncTy, rightFuncTy)
                    }
                }
            }
        }
        return false
    }

    public func IsFuncTySubType(type1: FuncTy, type2: FuncTy): Bool {
        return type1.retMode.IsSubMode(type2.retMode) && IsFuncParameterTypesIdentical(type1, type2) &&
            IsSubtype(type1.retTy, type2.retTy)
    }

    public func IsFuncDeclEqualType(decl: FuncDecl, funcDecl: FuncDecl): Bool {
        return IsFuncDeclSubType(decl, funcDecl) && IsFuncDeclSubType(funcDecl, decl)
    }

    public func IsExtendInheritRelation(r: ExtendDecl, l: ExtendDecl): (Bool, Bool) {
        let rToL = GenerateTypeMappingByTy(r.GetTy(), l.GetTy())
        let lToR = GenerateTypeMappingByTy(l.GetTy(), r.GetTy())
        for (lSuper in l.inheritedTypes) {
            let lRaw = lSuper.GetTy() ?? continue
            let lTy = GetInstantiatedTy(lRaw, lToR)
            for (rSuper in r.inheritedTypes) {
                let rRaw = rSuper.GetTy() ?? continue
                let rTy = GetInstantiatedTy(rRaw, rToL)
                if (IsSubtype(lTy, rTy)) {
                    return (true, true)
                }
                if (IsSubtype(rTy, lTy)) {
                    return (true, false)
                }
            }
        }
        return (false, false)
    }

    public func PairIsOverrideOrImpl(child: Decl, parent: Decl, baseTy!: Option<Ty> = None,
        parentTy!: Option<Ty> = None): Bool {
        if (child.astKind != parent.astKind || child.identifier != parent.identifier) {
            return false
        }
        if (let Some(childFunc) <- (child as FuncDecl)) {
            if (let Some(parentFunc) <- (parent as FuncDecl)) {
                return IsOverrideOrShadow(childFunc, parentFunc, baseTy, parentTy)
            }
        } else if (let Some(childProp) <- (child as PropDecl)) {
            if (let Some(parentProp) <- (parent as PropDecl)) {
                return IsOverrideOrShadow(childProp, parentProp, baseTy)
            }
        }
        return false
    }

    private func IsOverrideOrShadow(src: FuncDecl, target: FuncDecl, baseTy: Option<Ty>,
        expectInstParent: Option<Ty>): Bool {
        if (src.TestAttr(Attribute.IS_BROKEN) || target.TestAttr(Attribute.IS_BROKEN)) {
            return false
        }
        if (!SameModalInputs(src, target)) { return false }
        if (let Some(cached) <- GetOverrideCache(Some(src), Some(target), baseTy, expectInstParent)) {
            return cached
        }
        if (src.TestAttr(Attribute.STATIC) != target.TestAttr(Attribute.STATIC)) {
            return false
        }
        let srcFuncTy = GetFuncTyForOverride(src)
        let targetFuncTy = GetFuncTyForOverride(target)
        let mts = GenerateOverrideTypeMapping(src, target, expectInstParent)
        let usefulTys = CollectOverrideUsefulTys(srcFuncTy, targetFuncTy, src, target)
        for (typeMapping in ExpandMultiTypeSubst(mts, usefulTys)) {
            let srcParamTys = GetOverrideParamTys(src, srcFuncTy)
            let targetParamTys = GetOverrideParamTys(target, targetFuncTy)
            if (srcParamTys.size != targetParamTys.size) {
                AddOverrideCache(src, target, baseTy, expectInstParent, false)
                return false
            }
            AddInterfaceBaseMappingIfNeeded(typeMapping, src.outerDecl, target.outerDecl, baseTy)
            let instantiatedSrcParams = InstantiateTyList(srcParamTys, typeMapping)
            let instantiatedTargetParams = InstantiateTyList(targetParamTys, typeMapping)
            if (IsFuncParameterTypesIdentical(instantiatedSrcParams, instantiatedTargetParams)) {
                if (IsCrossPlatformPair(src, target)) {
                    continue
                }
                AddOverrideCache(src, target, baseTy, expectInstParent, true)
                return true
            }
        }
        AddOverrideCache(src, target, baseTy, expectInstParent, false)
        return false
    }

    private func IsOverrideOrShadow(src: PropDecl, target: PropDecl, baseTy: Option<Ty>): Bool {
        if (PropertyMode(src) != PropertyMode(target)) { return false }
        let outerDecl = src.outerDecl ?? return false
        let mts = GenerateStructDeclTypeMapping(outerDecl)
        let typeMapping = MultiTypeSubstToTypeSubst(mts)
        AddInterfaceBaseMappingIfNeeded(typeMapping, src.outerDecl, target.outerDecl, baseTy)
        if (let Some(srcTy) <- GetPropOverrideTy(src)) {
            if (let Some(targetTy) <- GetPropOverrideTy(target)) {
                return SameTy(srcTy, GetInstantiatedTy(targetTy, typeMapping))
            }
        }
        return false
    }

    private func GenerateOverrideTypeMapping(src: FuncDecl, target: FuncDecl,
        expectInstParent: Option<Ty>): MultiTypeSubst {
        let mts = MultiTypeSubst()
        if (let Some(parentTy) <- expectInstParent) {
            if (let Some(targetOuter) <- target.outerDecl) {
                MergeTypeSubstToMultiTypeSubst(mts, GenerateTypeMappingByTy(targetOuter.GetTy(), Some(parentTy)))
            }
            if (let Some(srcOuter) <- src.outerDecl) {
                if (let Some(targetOuter) <- target.outerDecl) {
                    if (let Some(srcOuterTy) <- srcOuter.GetTy()) {
                        if (let Some(targetOuterTy) <- targetOuter.GetTy()) {
                            for (promotedTy in Promotion(this).Promote(srcOuterTy, targetOuterTy).values) {
                                MergeTypeSubstToMultiTypeSubst(mts,
                                    GenerateTypeMappingByTy(Some(promotedTy), Some(parentTy)))
                            }
                        }
                    }
                }
            }
            if (target.TestAttr(Attribute.GENERIC) && src.TestAttr(Attribute.GENERIC)) {
                MergeTypeSubstToMultiTypeSubst(mts, GenerateGenericMappingFromGeneric(target, src))
            }
            return mts
        }
        if (let Some(srcOuter) <- src.outerDecl) {
            if (Ty.IsTyCorrect(srcOuter.GetTy())) {
                MergeMultiTypeSubsts(mts, GenerateStructDeclTypeMapping(srcOuter))
            }
        }
        if (target.TestAttr(Attribute.GENERIC) && src.TestAttr(Attribute.GENERIC)) {
            MergeTypeSubstToMultiTypeSubst(mts, GenerateGenericMappingFromGeneric(target, src))
        }
        return mts
    }

    private func AddInterfaceBaseMappingIfNeeded(typeMapping: TypeSubst, srcOuter: Option<Decl>,
        targetOuter: Option<Decl>, baseTy: Option<Ty>): Unit {
        if (let Some(base) <- baseTy) {
            if (!Ty.IsTyCorrect(base)) {
                return
            }
            if (let Some(srcOuterDecl) <- srcOuter) {
                if (let Some(targetOuterDecl) <- targetOuter) {
                    if (srcOuterDecl is InterfaceDecl && targetOuterDecl is InterfaceDecl) {
                        if (let Some(targetOuterTy) <- targetOuterDecl.GetTy()) {
                            if (let Some(srcOuterTy) <- srcOuterDecl.GetTy()) {
                                let parentStructTy = GetInstantiatedTy(targetOuterTy, typeMapping)
                                let childStructTy = GetInstantiatedTy(srcOuterTy, typeMapping)
                                if (!IsSubtype(childStructTy, parentStructTy)) {
                                    let baseMapping = MultiTypeSubst()
                                    GenerateGenericMapping(baseMapping, base)
                                    mergeTypeSubst(typeMapping, MultiTypeSubstToTypeSubst(baseMapping))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func CollectOverrideUsefulTys(srcFuncTy: Option<FuncTy>, targetFuncTy: Option<FuncTy>,
        src: FuncDecl, target: FuncDecl): TySet {
        let usefulTys = TySet()
        if (let Some(srcTy) <- srcFuncTy) {
            usefulTys.Add(srcTy)
        } else {
            for (ty in GetParamTys(src, typeManager: Some(this))) {
                usefulTys.Add(ty)
            }
        }
        if (let Some(targetTy) <- targetFuncTy) {
            usefulTys.Add(targetTy)
        } else {
            for (ty in GetParamTys(target, typeManager: Some(this))) {
                usefulTys.Add(ty)
            }
        }
        return usefulTys
    }

    private func GetOverrideParamTys(fd: FuncDecl, funcTy: Option<FuncTy>): ArrayList<Ty> {
        if (let Some(value) <- funcTy) {
            return CopyTyList(value.paramTys)
        }
        return GetParamTys(fd, typeManager: Some(this))
    }

    private func GetFuncTyForOverride(fd: FuncDecl): Option<FuncTy> {
        if (let Some(ty) <- fd.GetTy()) {
            return ty as FuncTy
        }
        return None
    }

    private func GetPropOverrideTy(propDecl: PropDecl): Option<Ty> {
        if (let Some(typeNode) <- propDecl.typeNode) {
            if (let Some(ty) <- typeNode.GetTy()) {
                return ty
            }
        }
        return propDecl.GetTy()
    }

    private func InstantiateTyList(values: ArrayList<Ty>, typeMapping: TypeSubst): ArrayList<Ty> {
        let out = ArrayList<Ty>()
        for (ty in values) {
            out.add(GetInstantiatedTy(ty, typeMapping))
        }
        return out
    }

    private func CopyTyList(values: ArrayList<Ty>): ArrayList<Ty> {
        let out = ArrayList<Ty>()
        for (ty in values) {
            out.add(ty)
        }
        return out
    }

    private func IsCrossPlatformPair(src: Decl, target: Decl): Bool {
        return (src.TestAttr(Attribute.COMMON) && target.TestAttr(Attribute.SPECIFIC)) ||
            (src.TestAttr(Attribute.SPECIFIC) && target.TestAttr(Attribute.COMMON))
    }

    private func subtypeArg0(ty: Ty, owner: Int64): Option<TyId> {
        match (ty.TypeArgCount()) {
            case 0 => Some(TyId.INVALID)
            case 1 =>
                let arg = ty.TypeArgAt(0)
                if (TyArena.OwnsId(owner, arg)) { Some(arg.tyId) } else { None }
            case _ => None
        }
    }

    private func subtypeKey(leaf: Ty, root: Ty, implicitBoxed: Bool, allowOptionBox: Bool,
        includeArkTSImplicitSupertype: Bool): Option<SubtypeIdKey> {
        // A fork can outlive a parent Clear(), which restarts the ID sequence.
        let owner = canonicalTypes.generation
        if (subtypeGeneration != owner) {
            subtypeCache.clear()
            activeStructuralSubtypes.clear()
            subtypeIdCache.clear()
            subtypeGeneration = owner
        }
        if (!TyArena.OwnsId(owner, leaf) || !TyArena.OwnsId(owner, root)) { return None }
        let leafArg0Id = subtypeArg0(leaf, owner) ?? return None
        let rootArg0Id = subtypeArg0(root, owner) ?? return None
        return Some(SubtypeIdKey(leaf.tyId, root.tyId, leafArg0Id, rootArg0Id, implicitBoxed, allowOptionBox,
            includeArkTSImplicitSupertype))
    }

    private func isPlaceholderSubtype(leaf: Ty, root: Ty): Bool {
        if (leaf.IsPlaceholder() || root.IsPlaceholder()) {
            return LocalTypeArgumentSynthesis.Unify(this, constraints, leaf, root)
        }
        return false
    }

    private func isGenericSubtype(leaf: Ty, root: Ty, implicitBoxed: Bool, allowOptionBox: Bool,
        includeArkTSImplicitSupertype: Bool): Bool {
        if (let Some(genTy) <- (leaf as GenericsTy)) {
            if (root.IsAny() && !implicitBoxed) {
                if (!genTy.HasUpperBounds()) { return false }
                for (upper in genTy.upperBounds) {
                    if (upper.IsClass()) {
                        return true
                    }
                }
                return false
            }
            if (genTy.HasUpperBounds()) {
                for (upper in genTy.upperBounds) {
                    if (SameTy(upper, root)) { return true }
                }
            }
            if (!genTy.isUpperBoundLegal) { return false }
            if (genTy.isAliasParam) { return true }
            if (genTy.HasUpperBounds()) {
                for (upper in genTy.upperBounds) {
                    if (IsSubtype(upper, root, implicitBoxed: implicitBoxed, allowOptionBox: allowOptionBox,
                        includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
                        return true
                    }
                }
            }
        }
        if (let Some(intersectionTy) <- (leaf as IntersectionTy)) {
            for (ty in intersectionTy.tys) {
                if (IsSubtype(ty, root, implicitBoxed: implicitBoxed, allowOptionBox: allowOptionBox,
                    includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
                    return true
                }
            }
        }
        if (let Some(intersectionTy) <- (root as IntersectionTy)) {
            for (ty in intersectionTy.tys) {
                if (!IsSubtype(leaf, ty, implicitBoxed: implicitBoxed, allowOptionBox: allowOptionBox,
                    includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
                    return false
                }
            }
            return true
        }
        if (let Some(unionTy) <- (leaf as UnionTy)) {
            for (ty in unionTy.tys) {
                if (!IsSubtype(ty, root, implicitBoxed: implicitBoxed, allowOptionBox: allowOptionBox,
                    includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
                    return false
                }
            }
            return true
        }
        return false
    }

    private func isCommonAndSpecificRelation(leafTy: Ty, rootTy: Ty): Bool {
        if (!leafTy.IsNominal() || !rootTy.IsNominal()) {
            return false
        }
        if (let Some(leafDeclRaw) <- Ty.GetDeclOfTy(Some(leafTy))) {
            if (let Some(rootDeclRaw) <- Ty.GetDeclOfTy(Some(rootTy))) {
                let leafDecl = if (let Some(specific) <- leafDeclRaw.specificImplementation) {
                    specific
                } else {
                    leafDeclRaw
                }
                let rootDecl = if (let Some(specific) <- rootDeclRaw.specificImplementation) {
                    specific
                } else {
                    rootDeclRaw
                }
                if (!leafDecl.TestAttr(Attribute.SPECIFIC) || !rootDecl.TestAttr(Attribute.SPECIFIC)) {
                    return false
                }
                return SameDecl(leafDecl, rootDecl)
            }
        }
        return false
    }

    private func isClassLikeSubtype(leaf: Ty, root: Ty, implicitBoxed: Bool, allowOptionBox: Bool,
        includeArkTSImplicitSupertype: Bool): Bool {
        if (let Some(thisTyOfLeaf) <- (leaf as ClassThisTy)) {
            if (let Some(leafDecl) <- thisTyOfLeaf.declPtr) {
                let leafClassTy = GetClassTy(leafDecl, thisTyOfLeaf.typeArgs.toArray())
                if (let Some(thisTyOfRoot) <- (root as ClassThisTy)) {
                    if (let Some(rootDecl) <- thisTyOfRoot.declPtr) {
                        return IsSubtype(leafClassTy, GetClassTy(rootDecl, thisTyOfRoot.typeArgs.toArray()),
                            implicitBoxed: implicitBoxed, allowOptionBox: allowOptionBox,
                            includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)
                    }
                }
                return IsSubtype(leafClassTy, root, implicitBoxed: implicitBoxed, allowOptionBox: allowOptionBox,
                    includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)
            }
        }
        if (leaf.IsClassLike() && root.IsClassLike()) {
            let superTys = readAllSuperTysNoSubst(leaf, true)
            for (superTy in superTys.values) {
                if (isClassTyEqual(superTy, root, includeArkTSImplicitSupertype)) {
                    return true
                }
            }
        }
        return false
    }

    private func isClassTyEqual(leaf: Ty, root: Ty,
        includeArkTSImplicitSupertype: Bool): Bool {
        if (SameTy(leaf, root) || isCommonAndSpecificRelation(leaf, root)) {
            return true
        }
        if (leaf is ClassThisTy || root is ClassThisTy) {
            return false
        }
        if (!leaf.IsClassLike() || !root.IsClassLike() || leaf.IsClass()) {
            return false
        }
        if (leaf.TypeArgCount() != root.TypeArgCount()) {
            return false
        }
        if ((let Some(left) <- (leaf as ClassLikeTy)) && (let Some(right) <- (root as ClassLikeTy))) {
            let leftDecl = left.commonDecl ?? return false
            let rightDecl = right.commonDecl ?? return false
            if (!SameDecl(leftDecl, rightDecl)) { return false }
        }
        for (idx in 0..leaf.TypeArgCount()) {
            let leafArg = leaf.TypeArgAt(idx)
            let rootArg = root.TypeArgAt(idx)
            if (rootArg.IsIntersection()) {
                if (!IsSubtype(leafArg, rootArg,
                    includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)) {
                    return false
                }
            } else if (!SameTy(rootArg, leafArg) && !IsPlaceholderEqual(rootArg, leafArg)) {
                return false
            }
        }
        return true
    }

    private func isEnumCompatibleForSubtype(left: EnumTy, right: EnumTy, implicitBoxed: Bool): Bool {
        if (left.typeArgs.size != right.typeArgs.size || left.name != right.name ||
            !sameEnumDeclOption(left.declPtr, right.declPtr)) {
            return false
        }
        for (idx in 0..left.typeArgs.size) {
            if (CheckTypeCompatibility(left.typeArgs[idx], right.typeArgs[idx], implicitBoxed: implicitBoxed,
                isGeneric: left.typeArgs[idx].IsGeneric()) == TypeCompatibility.INCOMPATIBLE) {
                return false
            }
        }
        return true
    }

    private func isStructOrEnumSubtype(leaf: Ty, root: Ty, implicitBoxed: Bool, allowOptionBox: Bool,
        includeArkTSImplicitSupertype: Bool): Bool {
        let enumRefCompatible = (leaf is RefEnumTy && leaf.IsEnum() && root.IsEnum()) ||
            (root is RefEnumTy && root.IsEnum() && leaf.IsEnum())
        if (enumRefCompatible) {
            if (let Some(leftEnum) <- (leaf as EnumTy)) {
                if (let Some(rightEnum) <- (root as EnumTy)) {
                    if (isEnumCompatibleForSubtype(leftEnum, rightEnum, implicitBoxed)) {
                        return true
                    }
                }
            }
        }
        if (implicitBoxed) {
            if (leaf.IsStruct() && root.kind == TypeKind.TYPE_INTERFACE &&
                HasSuperTy(leaf, root, TypeSubst(), withExtended: implicitBoxed)) {
                return true
            }
            if (root.IsCoreOptionType() && root.TypeArgCount() == 1 && allowOptionBox &&
                CountOptionNestedLevel(leaf) < CountOptionNestedLevel(root)) {
                return IsSubtype(leaf, root.TypeArgAt(0), implicitBoxed: implicitBoxed,
                    includeArkTSImplicitSupertype: includeArkTSImplicitSupertype)
            }
            if (leaf.IsEnum() && root.kind == TypeKind.TYPE_INTERFACE &&
                HasSuperTy(leaf, root, TypeSubst(), withExtended: implicitBoxed)) {
                return true
            }
        }
        return false
    }

    private func isArraySubtype(leaf: Ty, root: Ty): Bool {
        if (let Some(leftArray) <- (leaf as ArrayTy)) {
            if (let Some(rightArray) <- (root as ArrayTy)) {
                return leftArray.dims == rightArray.dims && !leftArray.typeArgs.isEmpty() &&
                    !rightArray.typeArgs.isEmpty() && IsTyEqual(leftArray.typeArgs[0], rightArray.typeArgs[0])
            }
        }
        return false
    }

    private func isVArraySubtype(leaf: Ty, root: Ty): Bool {
        if (let Some(leftArray) <- (leaf as VArrayTy)) {
            if (let Some(rightArray) <- (root as VArrayTy)) {
                return leftArray.size == rightArray.size && !leftArray.typeArgs.isEmpty() &&
                    !rightArray.typeArgs.isEmpty() && IsTyEqual(leftArray.typeArgs[0], rightArray.typeArgs[0])
            }
        }
        return false
    }

    private func isPointerSubtype(leaf: Ty, root: Ty): Bool {
        if (let Some(leftPointer) <- (leaf as PointerTy)) {
            if (let Some(rightPointer) <- (root as PointerTy)) {
                return !leftPointer.typeArgs.isEmpty() && !rightPointer.typeArgs.isEmpty() &&
                    IsTyEqual(leftPointer.typeArgs[0], rightPointer.typeArgs[0])
            }
        }
        return false
    }

    private func isPrimitiveSubtype(leaf: Ty, root: Ty): Bool {
        if (leaf.kind == TypeKind.TYPE_IDEAL_INT && root.IsInteger()) {
            return true
        }
        if (leaf.kind == TypeKind.TYPE_IDEAL_FLOAT && root.IsFloating()) {
            return true
        }
        if (leaf.kind == TypeKind.TYPE_IDEAL_INT) {
            return IsSubtype(GetPrimitiveTy(TypeKind.TYPE_INT64), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_UINT64), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_INT32), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_UINT32), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_INT16), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_UINT16), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_INT8), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_UINT8), root)
        }
        if (leaf.kind == TypeKind.TYPE_IDEAL_FLOAT) {
            return IsSubtype(GetPrimitiveTy(TypeKind.TYPE_FLOAT64), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_FLOAT32), root) ||
                IsSubtype(GetPrimitiveTy(TypeKind.TYPE_FLOAT16), root)
        }
        return leaf.IsPrimitive() && root.IsPrimitive() && leaf.kind == root.kind
    }

    private func checkGenericType(lvalue: Ty, rvalue: Ty, implicitBoxed: Bool): Bool {
        if (Ty.IsTyCorrect(lvalue) && Ty.IsTyCorrect(rvalue) &&
            lvalue.kind == TypeKind.TYPE_GENERICS && rvalue.kind == TypeKind.TYPE_GENERICS) {
            if (let Some(leftGen) <- (lvalue as GenericsTy)) {
                if (let Some(rightGen) <- (rvalue as GenericsTy)) {
                    if (leftGen.isPlaceholder || rightGen.isPlaceholder) {
                        return false
                    }
                    if (!leftGen.HasUpperBounds() || !rightGen.HasUpperBounds()) {
                        return leftGen.HasUpperBounds() == rightGen.HasUpperBounds()
                    }
                    if (leftGen.upperBounds.size != rightGen.upperBounds.size) {
                        return false
                    }
                    for (idx in 0..leftGen.upperBounds.size) {
                        if (CheckTypeCompatibility(leftGen.upperBounds[idx], rightGen.upperBounds[idx],
                            implicitBoxed: implicitBoxed) != TypeCompatibility.IDENTICAL) {
                            return false
                        }
                    }
                    return true
                }
            }
        }
        return IsSubtype(rvalue, lvalue, implicitBoxed: implicitBoxed, allowOptionBox: false)
    }

    private func sameEnumDeclOption(left: Option<EnumDecl>, right: Option<EnumDecl>): Bool {
        match ((left, right)) {
            case (Some(a), Some(b)) => SameDecl(a, b)
            case (None, None) => true
            case _ => false
        }
    }

    public func IsCopyInterface(ty: Ty): Bool {
        if (ty.IsInterface() && (let Some(it) <- (ty as InterfaceTy))) {
            if (let Some(d) <- it.declPtr) {
                return d.fullPackageName == "std.core" && d.identifier.Val() == "Copyable"
            }
        }
        return false
    }

    public func IsModalCopyType(ty: Ty): Bool {
        if (Ty.IsMetCType(ty)) { return true }
        if (ty.kind == TypeKind.TYPE_INVALID) { return true }
        if (ty is PrimitiveTy) {
            // Primitive copyability is a language property. Keep this fallback independent
            // of Copyable declarations in std.core, which may be absent from an older CJO.
            return match (ty.kind) {
                case TypeKind.TYPE_UNIT | TypeKind.TYPE_INT8 | TypeKind.TYPE_INT16 |
                    TypeKind.TYPE_INT32 | TypeKind.TYPE_INT64 | TypeKind.TYPE_INT_NATIVE |
                    TypeKind.TYPE_IDEAL_INT | TypeKind.TYPE_UINT8 | TypeKind.TYPE_UINT16 |
                    TypeKind.TYPE_UINT32 | TypeKind.TYPE_UINT64 | TypeKind.TYPE_UINT_NATIVE |
                    TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 | TypeKind.TYPE_FLOAT64 |
                    TypeKind.TYPE_IDEAL_FLOAT | TypeKind.TYPE_RUNE | TypeKind.TYPE_NOTHING |
                    TypeKind.TYPE_BOOLEAN => true
                case _ => false
            }
        }
        if (ty.IsTuple() || ty.kind == TypeKind.TYPE_VARRAY) {
            for (i in 0..ty.TypeArgCount()) { if (!IsModalCopyType(ty.TypeArgAt(i))) { return false } }
            return true
        }
        if (let Some(g) <- (ty as GenericsTy)) {
            if (!g.isUpperBoundLegal || !g.HasUpperBounds()) { return false }
            for (upper in GetAllUpperBounds(g).values) { if (IsCopyInterface(upper)) { return true } }
        } else if (ty.IsStruct()) {
            for (upper in readAllSuperTysNoSubst(ty, true).values) { if (IsCopyInterface(upper)) { return true } }
        }
        return false
    }

    private func GetAllUpperBounds(genTy: GenericsTy): TySet {
        let out = TySet()
        if (!genTy.HasUpperBounds()) { return out }
        let worklist = ArrayList<Ty>()
        for (upper in genTy.upperBounds) {
            if (out.Add(upper) && upper.IsGeneric()) {
                worklist.add(upper)
            }
        }
        while (!worklist.isEmpty()) {
            let last = worklist[worklist.size - 1]
            worklist.remove(at: worklist.size - 1)
            if (let Some(currentGen) <- (last as GenericsTy)) {
                if (!currentGen.HasUpperBounds()) { continue }
                for (upper in currentGen.upperBounds) {
                    if (out.Add(upper) && upper.IsGeneric()) {
                        worklist.add(upper)
                    }
                }
            }
        }
        return out
    }

    private func collectNominalSuperTys(ty: Ty, typeMapping: TypeSubst, withExtended: Bool, out: TySet): Unit {
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(ty))) {
            let substituteMapping = GetSubstituteMapping(ty, typeMapping)
            for (inheritedType in decl.inheritedTypes) {
                if (let Some(inheritedTy) <- inheritedType.GetTy()) {
                    if (IsInheritableType(inheritedTy)) {
                        out.AddAll(ReadAllSuperTys(inheritedTy, typeMapping: substituteMapping,
                            withExtended: withExtended))
                    }
                }
            }
        }
    }

    private func hasNominalSuperTy(ty: Ty, superTy: Ty, typeMapping: TypeSubst, withExtended: Bool): Bool {
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(ty))) {
            let substituteMapping = GetSubstituteMapping(ty, typeMapping)
            for (inheritedType in decl.inheritedTypes) {
                if (let Some(inheritedTy) <- inheritedType.GetTy()) {
                    if (IsInheritableType(inheritedTy) &&
                        HasSuperTy(inheritedTy, superTy, substituteMapping, withExtended: withExtended)) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private func getAllExtendInterfaceTyHelper(extends: ArrayList<ExtendDecl>, typeArgs: ArrayList<Ty>): TySet {
        let out = TySet()
        for (extendDecl in extends) {
            if (!CheckGenericDeclInstantiation(Some(extendDecl), typeArgs)) {
                continue
            }
            let typeMapping = TypeSubst()
            if (let Some(extendedType) <- extendDecl.extendedType) {
                if (let Some(extendedTy) <- extendedType.GetTy()) {
                    if (extendedTy.TypeArgCount() != typeArgs.size) {
                        continue
                    }
                    for (idx in 0..typeArgs.size) {
                        mergeTypeSubst(typeMapping,
                            GenerateTypeMappingByTy(Some(extendedTy.TypeArgAt(idx)), Some(typeArgs[idx])))
                    }
                }
            }
            for (superInterfaceTy in extendDecl.inheritedTypes) {
                if (let Some(inheritedTy) <- superInterfaceTy.GetTy()) {
                    if (IsInheritableType(inheritedTy)) {
                        let instTy = GetInstantiatedTy(inheritedTy, typeMapping)
                        out.AddAll(readAllSuperTysNoSubst(instTy, true))
                    }
                }
            }
        }
        return out
    }

    private func HasExtendInterfaceTyHelper(
        superTy: Ty, extends: ArrayList<ExtendDecl>, typeArgs: ArrayList<Ty>): Bool {
        try (cs = PData.CommitScope(constraints)) {
            for (extendDecl in extends) {
                if (!CheckGenericDeclInstantiation(Some(extendDecl), typeArgs)) {
                    PData.Reset(constraints)
                    continue
                }
                let extendedTy = extendDecl.extendedType.flatMap({ node => node.GetTy() })
                if ((extendedTy.map({ ty => ty.TypeArgCount() }) ?? -1) != typeArgs.size) {
                    PData.Reset(constraints)
                    continue
                }
                let typeMapping = GenerateTypeMapping(extendDecl, typeArgs)
                for (superInterfaceTy in extendDecl.inheritedTypes) {
                    if (let Some(inheritedTy) <- superInterfaceTy.GetTy()) {
                        if (!IsInheritableType(inheritedTy)) {
                            continue
                        }
                        let instTy = GetInstantiatedTy(inheritedTy, typeMapping)
                        if (HasSuperTy(instTy, superTy, typeMapping, withExtended: true)) {
                            return true
                        }
                    }
                }
                PData.Reset(constraints)
            }
        }
        return false
    }

    private func isTyExtendInterface(classTy: Ty, interfaceTy: Ty): Bool {
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(classTy))) {
            return getAllExtendInterfaceTyHelper(GetDeclExtends(decl), GetTypeArgs(classTy)).Contains(interfaceTy)
        }
        return false
    }

    private func getExtendInterfaceSuperTy(classTy: Ty, interfaceTy: Ty): Option<Ty> {
        if (let Some(decl) <- Ty.GetDeclPtrOfTy(Some(classTy))) {
            if (let Some(classDecl) <- (decl as ClassDecl)) {
                let mapping = MultiTypeSubst()
                GenerateGenericMapping(mapping, classTy)
                let typeMapping = MultiTypeSubstToTypeSubst(mapping)
                var current = classDecl.GetSuperClassDecl()
                while (let Some(superDecl) <- current) {
                    if (let Some(superTy) <- superDecl.GetTy()) {
                        let instTy = GetInstantiatedTy(superTy, typeMapping)
                        if (isTyExtendInterface(instTy, interfaceTy)) {
                            return instTy
                        }
                    }
                    current = superDecl.GetSuperClassDecl()
                }
            }
        }
        return None
    }

    private func collectDeclaredSupers(ty: Ty, out: TySet): Unit {
        if (let Some(classTy) <- (ty as ClassTy)) {
            if (let Some(superClass) <- classTy.GetSuperClassTy()) {
                if (out.Add(superClass)) {
                    collectDeclaredSupers(superClass, out)
                }
            }
            for (interfaceTy in classTy.GetSuperInterfaceTys()) {
                if (out.Add(interfaceTy)) {
                    collectDeclaredSupers(interfaceTy, out)
                }
            }
        } else if (let Some(interfaceTy) <- (ty as InterfaceTy)) {
            for (parent in interfaceTy.GetSuperInterfaceTys()) {
                if (out.Add(parent)) {
                    collectDeclaredSupers(parent, out)
                }
            }
        } else if (let Some(structTy) <- (ty as StructTy)) {
            for (interfaceTy in structTy.GetSuperInterfaceTys()) {
                if (out.Add(interfaceTy)) {
                    collectDeclaredSupers(interfaceTy, out)
                }
            }
        } else if (let Some(enumTy) <- (ty as EnumTy)) {
            for (interfaceTy in enumTy.GetSuperInterfaceTys()) {
                if (out.Add(interfaceTy)) {
                    collectDeclaredSupers(interfaceTy, out)
                }
            }
        }
    }

    private func containsInterface(values: ArrayList<InterfaceTy>, ty: InterfaceTy): Bool {
        values.any({ value => SameTy(value, ty) })
    }

    public func GetExtendDeclByInterface(baseTy: Ty, interfaceTy: Ty): Option<ExtendDecl> {
        if (!interfaceTy.IsInterface()) {
            return None
        }
        let extendedTy = GetRealExtendedTy(baseTy, interfaceTy)
        for (extendDecl in GetAllExtendsByTy(extendedTy)) {
            for (inherited in extendDecl.inheritedTypes) {
                if (let Some(ty) <- inherited.GetTy()) {
                    if (IsSubtype(ty, interfaceTy)) {
                        return extendDecl
                    }
                }
            }
        }
        return None
    }

    public func GetExtendDeclByMember(member: Decl, baseTy: Ty): Option<ExtendDecl> {
        if (let Some(outer) <- member.outerDecl) {
            if (outer.astKind == ASTKind.INTERFACE_DECL) {
                if (let Some(outerTy) <- outer.GetTy()) {
                    return GetExtendDeclByInterface(baseTy, outerTy)
                }
            } else if (let Some(extendDecl) <- (outer as ExtendDecl)) {
                return extendDecl
            }
        }
        return None
    }
}
