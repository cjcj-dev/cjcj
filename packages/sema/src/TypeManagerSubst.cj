package cjcj::sema

import std.collection.*
import cjcj::ast.*

private const MAX_TYPE_ALIAS_EXPANSION_DEPTH: Int64 = 256
private const MAX_TYPE_ALIAS_EXPANSION_STEPS: Int64 = 8192

private class AliasExpansionBudget {
    var steps: Int64 = 0
    var exceeded: Bool = false
}

internal class DeclInstantiationStatusEntry {
    public let typeArgs: ArrayList<Ty> = ArrayList<Ty>()
    public var value: Bool

    public init(typeArgs: ArrayList<Ty>, value: Bool) {
        for (ty in typeArgs) {
            this.typeArgs.add(ty)
        }
        this.value = value
    }
}

extend TypeManager {
    public func GetInstantiatedTys(ty: Ty, mts: MultiTypeSubst): TySet {
        if (mts.entries.isEmpty() || !NeedsInstantiation(ty)) { return TySet([ty]) }
        if (let Some(gen) <- (ty as GenericsTy)) {
            let targets = mts.Get(gen) ?? return TySet([ty])
            if (targets.size == 1 && Ty.IsTyCorrect(ty)) {
                let target = targets.ValueAt(0).value
                if (!target.IsGeneric() && !target.HasTypeChildren()) { return TySet([target]) }
                // Reduction removes the requested key. With no other keys
                // there is nothing left to substitute inside its target.
                if (mts.entries.size == 1 || (!target.IsGeneric() && !NeedsInstantiation(target))) {
                    if (refEq(target, ty)) { return TySet([ty]) }
                    let result = TySet()
                    result.Add(target)
                    return result
                }
            }
        }
        let usefulTys = TySet([ty])
        let generics = GetAllGenericTys(ty)
        if (generics.isEmpty()) { return usefulTys }
        let reduced = ReduceMultiTypeSubst(this, generics, mts)
        if (reduced.entries.isEmpty()) { return usefulTys }
        let mappings = ExpandMultiTypeSubst(reduced, usefulTys)
        let res = TySet()
        for (mapping in mappings) {
            res.Add(GetInstantiatedTy(ty, mapping))
        }
        if (res.values.size > 1) {
            let _ = res.Remove(ty)
        }
        return res
    }

    public func GetBestInstantiatedTy(ty: Ty, mts: MultiTypeSubst): Ty {
        if (mts.entries.isEmpty()) {
            return ty
        }
        if (!Ty.IsTyCorrect(ty)) {
            return TypeManager.GetInvalidTy()
        }
        let instTys = GetInstantiatedTys(ty, mts)
        if (instTys.IsEmpty()) {
            return ty
        }
        return instTys.values[0]
    }

    private static func needsInstantiation(ty: Ty, depth: Int64, visited: Option<HashSet<Int64>>): Option<Bool> {
        // Set members live outside typeArgs. A raw nested array also needs dimension folding.
        if (ty.HasGeneric() || ty.IsUnion() || ty.IsIntersection()) { return Some(true) }
        let count = ty.TypeArgCount()
        if (count == 0) { return Some(false) }
        if (ty.IsArray() && count == 1 && ty.TypeArgAt(0) is ArrayTy) { return Some(true) }
        if (let Some(seen) <- visited) {
            if (!seen.add(ty.objectId)) { return Some(false) }
        } else if (depth >= 8) {
            return None
        }
        for (i in 0..count) {
            let found = needsInstantiation(ty.TypeArgAt(i), depth + 1, visited) ?? return None
            if (found) { return Some(true) }
        }
        return Some(false)
    }

    private static func NeedsInstantiation(ty: Ty): Bool {
        return needsInstantiation(ty, 0, None) ?? needsInstantiation(ty, 0, Some(HashSet<Int64>())).getOrThrow()
    }

    public func GetInstantiatedTy(ty: Ty, typeMapping: TypeSubst): Ty {
        if (typeMapping.IsEmpty() || !Ty.IsTyCorrect(ty) || !NeedsInstantiation(ty)) {
            return ty
        }
        // C++ TypeManager.cpp:309-358 TyInstantiator::Instantiate dispatches by kind.
        // Types.cj constructors fix kind for every family below. Dispatch before
        // the checked cast: recursive substitution otherwise probes every earlier
        // family, including on primitive leaves. ClassThisTy and RefEnumTy share
        // their base kind, so keep their more-specific casts first within it.
        match (ty.kind) {
            case TypeKind.TYPE_GENERICS =>
                if (let Some(gen) <- (ty as GenericsTy)) {
                    return getInstantiatedGenericTy(gen, typeMapping)
                }
            case TypeKind.TYPE_ARRAY =>
                if (let Some(arrayTy) <- (ty as ArrayTy)) {
                    if (arrayTy.typeArgs.size == 1) {
                        return GetArrayTy(GetInstantiatedTy(arrayTy.typeArgs[0], typeMapping), arrayTy.dims)
                    }
                }
            case TypeKind.TYPE_VARRAY =>
                if (let Some(varrayTy) <- (ty as VArrayTy)) {
                    if (varrayTy.typeArgs.size == 1) {
                        return GetVArrayTy(GetInstantiatedTy(varrayTy.typeArgs[0], typeMapping), varrayTy.size)
                    }
                }
            case TypeKind.TYPE_POINTER =>
                if (let Some(pointerTy) <- (ty as PointerTy)) {
                    if (pointerTy.typeArgs.size == 1) {
                        return GetPointerTy(GetInstantiatedTy(pointerTy.typeArgs[0], typeMapping))
                    }
                }
            case TypeKind.TYPE_TUPLE =>
                if (let Some(tupleTy) <- (ty as TupleTy)) {
                    let args = instantiateArgs(tupleTy.typeArgs, typeMapping)
                    return GetTupleTy(args, isClosureTy: tupleTy.isClosureTy)
                }
            case TypeKind.TYPE_FUNC =>
                if (let Some(funcTy) <- (ty as FuncTy)) {
                    let params = instantiateArgs(funcTy.paramTys, typeMapping)
                    let ret = GetInstantiatedTy(funcTy.retTy, typeMapping)
                    let cfg = funcTy.CopyConfig()
                    return GetFunctionTy(params, ret, cfg: cfg)
                }
            case TypeKind.TYPE_CLASS =>
                if (let Some(classTy) <- (ty as ClassThisTy)) {
                    if (let Some(decl) <- classTy.declPtr) {
                        return GetClassThisTy(decl, instantiateArgs(classTy.typeArgs, typeMapping))
                    }
                }
                if (let Some(classTy) <- (ty as ClassTy)) {
                    if (let Some(decl) <- classTy.declPtr) {
                        return GetClassTy(decl, instantiateArgs(classTy.typeArgs, typeMapping))
                    }
                }
            case TypeKind.TYPE_INTERFACE =>
                if (let Some(interfaceTy) <- (ty as InterfaceTy)) {
                    if (let Some(decl) <- interfaceTy.declPtr) {
                        return GetInterfaceTy(decl, instantiateArgs(interfaceTy.typeArgs, typeMapping))
                    }
                }
            case TypeKind.TYPE_STRUCT =>
                if (let Some(structTy) <- (ty as StructTy)) {
                    if (let Some(decl) <- structTy.declPtr) {
                        return GetStructTy(decl, instantiateArgs(structTy.typeArgs, typeMapping))
                    }
                }
            case TypeKind.TYPE_ENUM =>
                if (let Some(refEnumTy) <- (ty as RefEnumTy)) {
                    if (let Some(decl) <- refEnumTy.declPtr) {
                        return GetRefEnumTy(decl, instantiateArgs(refEnumTy.typeArgs, typeMapping))
                    }
                }
                if (let Some(enumTy) <- (ty as EnumTy)) {
                    if (let Some(decl) <- enumTy.declPtr) {
                        return GetEnumTy(decl, typeArgs: instantiateArgs(enumTy.typeArgs, typeMapping))
                    }
                }
            case TypeKind.TYPE =>
                if (let Some(aliasTy) <- (ty as TypeAliasTy)) {
                    if (let Some(decl) <- aliasTy.declPtr) {
                        return GetTypeAliasTy(decl, instantiateArgs(aliasTy.typeArgs, typeMapping))
                    }
                }
            case TypeKind.TYPE_UNION =>
                if (let Some(unionTy) <- (ty as UnionTy)) {
                    return GetUnionTy(instantiateArgs(unionTy.tys, typeMapping))
                }
            case TypeKind.TYPE_INTERSECTION =>
                if (let Some(intersectionTy) <- (ty as IntersectionTy)) {
                    return GetIntersectionTy(instantiateArgs(intersectionTy.tys, typeMapping))
                }
            case _ => ()
        }
        return ty
    }

    public func ApplyTypeSubstForTy(typeMapping: TypeSubst, ty: Ty): Ty {
        if (typeMapping.IsEmpty()) {
            return ty
        }
        let tyVarScope = BeginTyVarScope(this)
        let substPack = SubstPack()
        PackMapping(substPack, typeMapping)
        let result = ApplySubstPack(ty, substPack)
        EndTyVarScope(tyVarScope)
        return result
    }

    public func ApplyTypeSubstForTys(subst: TypeSubst, tys: TySet): TySet {
        let out = TySet()
        for (ty in tys.values) {
            out.Add(ApplyTypeSubstForTy(subst, ty))
        }
        return out
    }

    private func getSolvedU2I(maps: SubstPack): TypeSubst {
        let out = TypeSubst()
        for (mapIdx in 0..maps.u2i.entries.size) {
            let tyVar = maps.u2i.entries.KeyAt(mapIdx)
            let ty = maps.u2i.entries.ValueAt(mapIdx)
            if (let Some(instTv) <- (ty as GenericsTy)) {
                if (let Some(_) <- maps.inst.Get(instTv)) {
                    out.Put(tyVar.value, ty)
                }
            }
        }
        return out
    }

    public func ApplySubstPack(declaredTy: Ty, maps: SubstPack, ignoreUnsolved!: Bool = false): Ty {
        let u2i = if (ignoreUnsolved) { getSolvedU2I(maps) } else { maps.u2i }
        let afterU2I = GetInstantiatedTy(declaredTy, u2i)
        return GetBestInstantiatedTy(afterU2I, maps.inst)
    }

    public func ApplySubstPackNonUniq(declaredTy: Ty, maps: SubstPack, ignoreUnsolved!: Bool = false): TySet {
        let u2i = if (ignoreUnsolved) { getSolvedU2I(maps) } else { maps.u2i }
        return GetInstantiatedTys(GetInstantiatedTy(declaredTy, u2i), maps.inst)
    }

    public func InstOf(ty: Ty): Ty {
        if (instCtxScopes.isEmpty()) {
            return ty
        }
        let topIndex = instCtxScopes.size - 1
        return ApplySubstPack(ty, instCtxScopes[topIndex].maps)
    }

    public func RecoverUnivTyVar(ty: Ty): Ty {
        if (instCtxScopes.isEmpty()) {
            return ty
        }
        let mapping = instCtxScopes[instCtxScopes.size - 1].maps
        if (mapping.u2i.IsEmpty() || !NeedsInstantiation(ty)) { return ty }
        let i2uMap = TypeSubst()
        for (mapIdx in 0..mapping.u2i.entries.size) {
            let tyVar = mapping.u2i.entries.KeyAt(mapIdx)
            let ty = mapping.u2i.entries.ValueAt(mapIdx)
            if (let Some(instTv) <- (ty as GenericsTy)) {
                i2uMap.Put(instTv, tyVar.value)
            }
        }
        return GetInstantiatedTy(ty, i2uMap)
    }

    public func GetInstMapping(): SubstPack {
        if (instCtxScopes.isEmpty()) {
            return SubstPack()
        }
        let topIndex = instCtxScopes.size - 1
        return instCtxScopes[topIndex].maps.Clone()
    }

    private func ensureInstTyVar(maps: SubstPack, tv: GenericsTy): Option<GenericsTy> {
        if (let Some(existing) <- maps.u2i.Get(tv)) {
            if (let Some(existingGen) <- (existing as GenericsTy)) {
                return existingGen
            }
        }
        if (tv.isPlaceholder) {
            return None
        }
        let instTv = AllocTyVar(srcId: tv.name)
        maps.u2i.Put(tv, instTv)
        return instTv
    }

    public func PackMapping(maps: SubstPack, m: MultiTypeSubst): Unit {
        for (i in 0..m.entries.size) {
            let key = m.entries.KeyAt(i)
            let tys = m.entries.ValueAt(i)
            let tv = key.value
            let target = if (tv.isPlaceholder) { tv } else { ensureInstTyVar(maps, tv) ?? continue }
            for (j in 0..tys.size) {
                let ty = tys.ValueAt(j)
                if (!tv.isPlaceholder || ty != Ptr<Ty>(tv)) { maps.inst.Put(target, ty.value) }
            }
        }
    }

    public func PackMapping(maps: SubstPack, m: TypeSubst): Unit {
        for (i in 0..m.entries.size) {
            PackMapping(maps, m.entries.KeyAt(i).value, m.entries.ValueAt(i))
        }
    }

    public func PackMapping(maps: SubstPack, tv: GenericsTy, instTy: Ty): Unit {
        if (tv.isPlaceholder) {
            if (!SameTy(tv, instTy)) {
                maps.inst.Put(tv, instTy)
            }
        } else {
            if (let Some(instTv) <- ensureInstTyVar(maps, tv)) {
                maps.inst.Put(instTv, instTy)
            }
        }
    }

    public func ZipSubstPack(mapping: SubstPack): MultiTypeSubst {
        let out = MultiTypeSubst()
        for (i in 0..mapping.u2i.entries.size) {
            let key = mapping.u2i.entries.KeyAt(i).value
            let ty = mapping.u2i.entries.ValueAt(i)
            if ((let Some(instVar) <- (ty as GenericsTy)) && (let Some(instSet) <- mapping.inst.Get(instVar))) {
                for (j in 0..instSet.size) {
                    out.Put(key, instSet.ValueAt(j).value)
                }
            } else {
                out.Put(key, ty)
            }
        }
        return out
    }

    public func MakeInstTyVar(maps: SubstPack, uTv: GenericsTy): Unit {
        let _ = ensureInstTyVar(maps, uTv)
    }

    // Alias expansion wraps each omitted parameter in a singleton intersection. Replace it, at any depth, with the
    // alias parameter's instantiation variable so that every occurrence shares one inference result.
    internal func BindAliasPlaceholders(maps: SubstPack, ty: Ty): Ty {
        if (!ty.HasIntersectionTy()) { return ty }
        if (let Some(intersection) <- (ty as IntersectionTy)) {
            if (intersection.tys.size != 1) { return ty }
            let param = (intersection.tys[0] as GenericsTy) ?? return ty
            return if (let Some(inst) <- ensureInstTyVar(maps, param)) { inst } else { ty }
        }
        let args = ArrayList<Ty>(ty.typeArgs.size)
        for (arg in ty.typeArgs) { args.add(BindAliasPlaceholders(maps, arg)) }
        return substituteTypeArgs(ty, args.toArray())
    }

    public func MakeInstTyVar(maps: SubstPack, d: Decl): Unit {
        if (let Some(generic) <- d.GetGeneric()) {
            for (param in generic.typeParameters) {
                if (let Some(paramTy) <- param.GetTy()) {
                    if (let Some(genTy) <- (paramTy as GenericsTy)) {
                        MakeInstTyVar(maps, genTy)
                    }
                }
            }
        }
    }

    public func GetTypeArgs(ty: Ty): ArrayList<Ty> {
        let out = ArrayList<Ty>()
        if (let Some(arrayTy) <- (ty as ArrayTy)) {
            if (arrayTy.dims == 1u64) {
                for (arg in arrayTy.typeArgs) {
                    out.add(arg)
                }
                return out
            }
            if (!arrayTy.typeArgs.isEmpty() && arrayTy.dims > 1u64) {
                out.add(GetArrayTy(arrayTy.typeArgs[0], arrayTy.dims - 1u64))
                return out
            }
        }
        for (i in 0..ty.TypeArgCount()) { out.add(ty.TypeArgAt(i)) }
        return out
    }

    public func GetSubstituteMapping(nominalTy: Ty, typeMapping: TypeSubst): TypeSubst {
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(nominalTy))) {
            let substituteMapping = GenerateTypeMapping(decl, nominalTy.typeArgs)
            for (mapIdx in 0..substituteMapping.entries.size) {
                substituteMapping.entries.SetValueAt(mapIdx,
                    GetInstantiatedTy(substituteMapping.entries.ValueAt(mapIdx), typeMapping))
            }
            return substituteMapping
        }
        return TypeSubst()
    }

    public func CheckGenericDeclInstantiation(d: Option<Decl>, typeArgs: ArrayList<Ty>): Bool {
        let decl = d ?? return false
        if (typeArgs.isEmpty()) { return true }
        let params = GetDeclTypeParams(decl)
        if (params.size != typeArgs.size) { return false }
        for (i in 0..params.size) {
            if (!params[i].HasGeneric() && !SameTy(params[i], typeArgs[i])) { return false }
        }
        let isExtension = decl.astKind == ASTKind.EXTEND_DECL
        let generic = decl.GetGeneric() ?? return isExtension
        for (constraint in generic.genericConstraints) {
            if (let None <- constraint.refType) { return false }
        }
        // Even without constraints, repeated extension parameters must agree.
        let constrained = !generic.genericConstraints.isEmpty()
        if (constrained) {
            if (let Some(value) <- getDeclInstantiationStatus(decl, typeArgs)) { return value }
        } else if (!isExtension) {
            return true
        }
        let mapping = GenerateTypeMapping(decl, typeArgs)
        if (isExtension) {
            for (i in 0..params.size) {
                if (!SameTy(GetInstantiatedTy(params[i], mapping), typeArgs[i])) {
                    if (constrained) { addDeclInstantiationStatus(decl, typeArgs, false) }
                    return false
                }
            }
        }
        if (!constrained) { return true }
        let result = CheckGenericConstraints(generic, mapping)
        addDeclInstantiationStatus(decl, typeArgs, result)
        result
    }

    public func CheckExtendWithConstraint(ty: Ty, extendDecl: Option<ExtendDecl>): Bool {
        if (let Some(value) <- extendDecl) {
            let declOpt: Option<Decl> = value as Decl
            return CheckGenericDeclInstantiation(declOpt, GetTypeArgs(ty))
        }
        return false
    }

    private func hasVisitedGenericMappingTy(visited: HashSet<Int64>, ty: Ty): Bool {
        return visited.contains(ty.objectId)
    }

    internal func IsInheritableType(ty: Ty): Bool {
        if (!Ty.IsTyCorrect(ty) || !ty.IsClassLike()) {
            return false
        }
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(ty))) {
            return !decl.TestAttr(Attribute.IN_REFERENCE_CYCLE)
        }
        return false
    }

    private func generateGenericMappingVisit(m: MultiTypeSubst, baseType: Ty, visited: HashSet<Int64>): Unit {
        if (!Ty.IsTyCorrect(baseType) || hasVisitedGenericMappingTy(visited, baseType)) {
            return
        }
        visited.add(baseType.objectId)
        generateExtendGenericMappingVisit(m, baseType, visited)
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(baseType))) {
            generateStructDeclGenericMappingVisit(m, decl, baseType, visited)
        }
    }

    private func generateExtendGenericMappingVisit(m: MultiTypeSubst, baseType: Ty, visited: HashSet<Int64>): Unit {
        if (!Ty.IsTyCorrect(baseType)) {
            return
        }
        for (extendDecl in GetAllExtendsByTy(baseType)) {
            generateStructDeclGenericMappingVisit(m, extendDecl, baseType, visited)
        }
    }

    private func generateStructDeclGenericMappingVisit(m: MultiTypeSubst, decl: InheritableDecl, targetTy: Ty,
        visited: HashSet<Int64>): Unit {
        if (!Ty.IsTyCorrect(targetTy)) {
            return
        }
        MergeTypeSubstToMultiTypeSubst(m, GenerateTypeMapping(decl, targetTy.typeArgs))
        for (inheritedType in decl.inheritedTypes) {
            if (let Some(inheritedTy) <- inheritedType.GetTy()) {
                if (IsInheritableType(inheritedTy)) {
                    generateGenericMappingVisit(m, inheritedTy, visited)
                }
            }
        }
    }

    private func generateGenericMappingVisit(m: SubstPack, baseType: Ty, visited: HashSet<Int64>, contextual: Bool): Unit {
        if (!Ty.IsTyCorrect(baseType) || hasVisitedGenericMappingTy(visited, baseType)) {
            return
        }
        visited.add(baseType.objectId)
        generateExtendGenericMappingVisit(m, baseType, visited, contextual)
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(Some(baseType))) {
            generateStructDeclGenericMappingVisit(m, decl, baseType, visited, contextual)
        }
    }

    private func generateExtendGenericMappingVisit(m: SubstPack, baseType: Ty, visited: HashSet<Int64>,
        contextual: Bool): Unit {
        if (!Ty.IsTyCorrect(baseType)) {
            return
        }
        for (extendDecl in GetAllExtendsByTy(baseType)) {
            generateStructDeclGenericMappingVisit(m, extendDecl, baseType, visited, contextual)
        }
    }

    private func generateStructDeclGenericMappingVisit(m: SubstPack, decl: InheritableDecl, targetTy: Ty,
        visited: HashSet<Int64>, contextual: Bool): Unit {
        if (!Ty.IsTyCorrect(targetTy)) {
            return
        }
        if (contextual) {
            GenerateTypeMapping(this, m, decl, targetTy.typeArgs)
        } else {
            let typeArgs = ArrayList<Ty>()
            for (i in 0..targetTy.TypeArgCount()) {
                let argTy = targetTy.TypeArgAt(i)
                typeArgs.add(GetInstantiatedTy(argTy, m.u2i))
            }
            GenerateTypeMapping(this, m, decl, typeArgs)
        }
        for (inheritedType in decl.inheritedTypes) {
            if (let Some(inheritedTy) <- inheritedType.GetTy()) {
                if (IsInheritableType(inheritedTy)) {
                    generateGenericMappingVisit(m, inheritedTy, visited, false)
                }
            }
        }
    }

    public func GenerateStructDeclGenericMapping(m: MultiTypeSubst, decl: InheritableDecl, targetTy: Ty): Unit {
        let visited = HashSet<Int64>()
        generateStructDeclGenericMappingVisit(m, decl, targetTy, visited)
    }

    public func GenerateGenericMapping(m: MultiTypeSubst, baseType: Ty): Unit {
        let visited = HashSet<Int64>()
        generateGenericMappingVisit(m, baseType, visited)
    }

    public func GenerateGenericMapping(m: SubstPack, baseType: Ty): Unit {
        let visited = HashSet<Int64>()
        generateGenericMappingVisit(m, baseType, visited, true)
    }

    public func GenerateTypeMappingForUpperBounds(m: SubstPack, ma: MemberAccess, target: Decl): Unit {
        let entries = ma.GetFoundUpperBoundMapOrNone() ?? return ()
        for ((foundTarget, upperBounds) in entries) {
            if (foundTarget == target) {
                for (upperBound in upperBounds) {
                    GenerateGenericMapping(m, upperBound)
                }
                return
            }
        }
    }

    public func GenerateTypeMappingForUpperBounds(m: MultiTypeSubst, ma: MemberAccess, target: Decl): Unit {
        let entries = ma.GetFoundUpperBoundMapOrNone() ?? return ()
        for ((foundTarget, upperBounds) in entries) {
            if (foundTarget == target) {
                for (upperBound in upperBounds) {
                    GenerateGenericMapping(m, upperBound)
                }
                return
            }
        }
    }

    public func GenerateGenericMappingFromGeneric(parentDecl: Decl, childDecl: Decl): TypeSubst {
        let out = TypeSubst()
        let parent = parentDecl.GetGeneric() ?? return out
        let child = childDecl.GetGeneric() ?? return out
        if (parent.typeParameters.size != child.typeParameters.size) { return out }
        for (idx in 0..parent.typeParameters.size) {
            let param = parent.typeParameters[idx].GetTy().flatMap({ ty => ty as GenericsTy }) ?? continue
            let arg = child.typeParameters[idx].GetTy() ?? continue
            out.Put(param, arg)
        }
        out
    }

    public func GenerateStructDeclTypeMapping(decl: Decl): MultiTypeSubst {
        let out = MultiTypeSubst()
        if (!decl.IsNominalDecl()) {
            return out
        }
        var parentTy = decl.GetTy()
        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            if (let Some(extendedType) <- extendDecl.extendedType) {
                parentTy = extendedType.GetTy()
            } else {
                return out
            }
        }
        if (let Some(value) <- parentTy) {
            GenerateGenericMapping(out, value)
        }
        return out
    }

    public func ReplaceIdealTy(ty: Ty): Ty {
        return ReplaceIdealTy(ty, IsBodySemaWorker(), None)
    }

    private func ReplaceIdealTy(ty: Ty, functional: Bool, memo: Option<HashMap<Int64, Ty>>): Ty {
        if (!Ty.IsTyCorrect(ty)) {
            return ty
        }
        if (ty.kind == TypeKind.TYPE_IDEAL_INT) {
            return GetPrimitiveTy(TypeKind.TYPE_INT64)
        }
        if (ty.kind == TypeKind.TYPE_IDEAL_FLOAT) {
            return GetPrimitiveTy(TypeKind.TYPE_FLOAT64)
        }
        match (ty.kind) {
            case TypeKind.TYPE_CLASS | TypeKind.TYPE_INTERFACE | TypeKind.TYPE_ENUM |
                TypeKind.TYPE_ARRAY | TypeKind.TYPE_POINTER | TypeKind.TYPE_TUPLE => ()
            case _ => return ty
        }
        let nonInterned = ty.tyId == TyId.INVALID && !ty.isEphemeralInterned
        if (!functional && nonInterned) {
            for (i in 0..ty.typeArgs.size) { ty.typeArgs[i] = ReplaceIdealTy(ty.typeArgs[i], false, None) }
            ty.RefreshAggregateFlags()
            return ty
        }
        if (!functional) { return ReplaceIdealComposite(ty, false, None, nonInterned) }
        let replacements = memo ?? HashMap<Int64, Ty>()
        if (let Some(replacement) <- replacements.get(ty.objectId)) { return replacement }
        let replacement = ReplaceIdealComposite(ty, true, Some(replacements), nonInterned)
        replacements[ty.objectId] = replacement
        return replacement
    }

    private func ReplaceIdealComposite(ty: Ty, functional: Bool, memo: Option<HashMap<Int64, Ty>>,
        nonInterned: Bool): Ty {
        // Rebuild only if an argument changes, keeping the published descriptor
        // and the object it indexes consistent.
        var args: Array<Ty> = []
        for (i in 0..ty.typeArgs.size) {
            let arg = ReplaceIdealTy(ty.typeArgs[i], functional, memo)
            if (args.isEmpty() && !refEq(arg, ty.typeArgs[i])) {
                args = ty.typeArgs.toArray()
            }
            if (!args.isEmpty()) { args[i] = arg }
        }
        if (args.isEmpty()) { return ty }
        if (nonInterned) { return CopyIdealComposite(ty, args) }

        match (ty) {
            case t: ClassThisTy => return GetClassThisTy(t.declPtr ?? return ty, args)
            case t: ClassTy => return GetClassTy(t.declPtr ?? return ty, args)
            case t: InterfaceTy => return GetInterfaceTy(t.declPtr ?? return ty, args)
            case t: RefEnumTy => return GetRefEnumTy(t.declPtr ?? return ty, args)
            case t: EnumTy => return GetEnumTy(t.declPtr ?? return ty, typeArgs: args)
            case t: ArrayTy => return GetArrayTy(args[0], t.dims)
            case _: PointerTy => return GetPointerTy(args[0])
            case t: TupleTy => return GetTupleTy(args, isClosureTy: t.isClosureTy)
            case _ => return ty
        }
    }

    // Preserve the shape and metadata of a non-interned type when replacing
    // its arguments. Canonical constructors can normalize raw shapes.
    private func CopyIdealComposite(ty: Ty, args: Array<Ty>): Ty {
        let copy: Ty = match (ty) {
            case t: ClassThisTy =>
                ClassThisTy(t.name, t.declPtr ?? t.decl ?? throw ForeignBodyWriteException(), args)
            case t: ClassTy => ClassTy(t.name, t.declPtr ?? t.decl ?? throw ForeignBodyWriteException(), args)
            case t: InterfaceTy => InterfaceTy(t.name, t.declPtr ?? t.decl ?? throw ForeignBodyWriteException(), args)
            case t: RefEnumTy => RefEnumTy(t.name, t.declPtr ?? t.decl ?? throw ForeignBodyWriteException(), args)
            case t: EnumTy => EnumTy(t.name, t.declPtr ?? t.decl ?? throw ForeignBodyWriteException(), args)
            case t: ClassLikeTy => ClassLikeTy(t.kind, t.commonDecl ?? throw ForeignBodyWriteException(), args)
            case t: ArrayTy => ArrayTy(args[0], t.dims)
            case _: PointerTy => PointerTy(args[0])
            case t: TupleTy => TupleTy(args, isClosureTy: t.isClosureTy)
            case _ => Ty(ty.kind, args: args)
        }
        copy.name = ty.name
        if ((let Some(original) <- (ty as ClassLikeTy)) && (let Some(result) <- (copy as ClassLikeTy))) {
            result.commonDecl = original.commonDecl
            for (subtype in original.directSubtypes) { result.directSubtypes.add(subtype) }
        }
        if ((let Some(original) <- (ty as ClassTy)) && (let Some(result) <- (copy as ClassTy))) {
            result.declPtr = original.declPtr
            result.decl = original.decl
        }
        if ((let Some(original) <- (ty as InterfaceTy)) && (let Some(result) <- (copy as InterfaceTy))) {
            result.declPtr = original.declPtr
            result.decl = original.decl
        }
        if ((let Some(original) <- (ty as EnumTy)) && (let Some(result) <- (copy as EnumTy))) {
            result.declPtr = original.declPtr
            result.decl = original.decl
            result.hasCorrespondRefEnumTy = original.hasCorrespondRefEnumTy
            for ((field, index) in original.fieldMap) { result.fieldMap[field] = index }
        }
        return copy
    }

    public func ConstrainByCtor(tv: GenericsTy, tyCtor: Ty): Option<Ty> {
        let bounds = constraints.GetOrCreate(tv)
        for (upper in bounds.ubs.values) {
            if (OfSameCtor(upper, tyCtor)) {
                return upper
            }
        }
        let mapping = TypeSubst()
        for (i in 0..tyCtor.TypeArgCount()) {
            let tyArg = tyCtor.TypeArgAt(i)
            if (let Some(ctorArg) <- (tyArg as GenericsTy)) {
                mapping.Put(ctorArg, AllocTyVar(srcId: "T-Fly", needSolving: true, derivedFrom: tv))
            } else {
                return None
            }
        }
        let placeholderTy = GetInstantiatedTy(tyCtor, mapping)
        if (IsSubtype(tv, placeholderTy, implicitBoxed: true, allowOptionBox: false)) {
            return placeholderTy
        }
        return None
    }

    public func AddSumByCtor(tv: GenericsTy, tyCtor: Ty, tyArgs: ArrayList<GenericsTy>): Option<Ty> {
        for (_ in tyArgs.size..tyCtor.TypeArgCount()) {
            tyArgs.add(AllocTyVar(srcId: "T-Fly", needSolving: true, derivedFrom: tv))
        }
        let mapping = TypeSubst()
        for (idx in 0..tyCtor.TypeArgCount()) {
            let ctorArg = (tyCtor.TypeArgAt(idx) as GenericsTy) ?? return None
            mapping.Put(ctorArg, tyArgs[idx])
        }
        let placeholderTy = GetInstantiatedTy(tyCtor, mapping)
        let bounds = constraints.GetOrCreate(tv)
        bounds.sum.Add(placeholderTy)
        return placeholderTy
    }

    public func OfSameCtor(ty: Ty, tyCtor: Ty): Bool {
        if (!Ty.IsTyCorrect(ty) || !Ty.IsTyCorrect(tyCtor)) {
            return false
        }
        if (ty.TypeArgCount() != tyCtor.TypeArgCount()) {
            return false
        }
        let mapping = TypeSubst()
        for (idx in 0..tyCtor.TypeArgCount()) {
            if (let Some(ctorArg) <- (tyCtor.TypeArgAt(idx) as GenericsTy)) {
                mapping.Put(ctorArg, ty.TypeArgAt(idx))
            } else {
                return false
            }
        }
        return SameTy(GetInstantiatedTy(tyCtor, mapping), ty)
    }

    public func TryGreedySubst(ty: Ty): Ty {
        if (Ty.IsTyCorrect(ty) && ty.HasPlaceholder()) {
            let subst = TypeSubst()
            for (entry in constraints.entries) {
                if (!entry.bounds.eq.IsEmpty()) {
                    subst.Put(entry.tyVar, entry.bounds.eq.values[0])
                }
            }
            return GetInstantiatedTy(ty, subst)
        }
        return ty
    }

    public func ReplaceThisTy(now: Ty): Ty {
        let count = now.TypeArgCount()
        if (let Some(thisTy) <- (now as ClassThisTy)) {
            if (let Some(decl) <- thisTy.declPtr) {
                return GetClassTy(decl, Array<Ty>(count, { i => ReplaceThisTy(now.TypeArgAt(i)) }))
            }
        }
        var replacedArgs: Array<Ty> = []
        var changed = false
        for (i in 0..count) {
            let original = now.TypeArgAt(i)
            let arg = ReplaceThisTy(original)
            if (!refEq(arg, original)) {
                if (replacedArgs.isEmpty()) { replacedArgs = Array<Ty>(count, { j => now.TypeArgAt(j) }) }
                replacedArgs[i] = arg
                changed = changed || !SameTy(original, arg)
            }
        }
        if (!changed) { return now }
        if (now is UnionTy || now is IntersectionTy) { return now }
        if (let Some(tuple) <- (now as TupleTy)) {
            return GetTupleTy(replacedArgs, isClosureTy: tuple.isClosureTy)
        }
        substituteTypeArgs(now, replacedArgs)
    }

    public func GetThisRealTy(now: Ty): Ty {
        return ReplaceThisTy(now)
    }

    private func AliasTypeOfReference(rt: RefType, ty: Ty): Ty {
        if (ty.IsCFunc()) {
            if (rt.typeArguments.size == 1 && (let Some(fn) <- (AliasTypeOf(rt.typeArguments[0]) as FuncTy))) {
                let cfg = fn.CopyConfig()
                cfg.isC = true
                return GetFunctionTy(fn.paramTys.toArray(), fn.retTy, cfg: cfg)
            }
            return ty
        }
        if (ty is ClassThisTy) { return ty }
        let args = Array<Ty>(rt.typeArguments.size, { i => AliasTypeOf(rt.typeArguments[i]) })
        substituteTypeArgs(ty, args)
    }

    private func AliasTypeOfFunction(fd: FuncDecl, ty: Ty): Ty {
        let fn = (ty as FuncTy) ?? return ty
        let body = fd.funcBody ?? return ty
        if (body.paramLists.isEmpty()) { return ty }
        let args = ArrayList<Ty>()
        for (param in body.paramLists[0].params) { args.add(AliasTypeOf(param)) }
        args.add(body.retType.map({ node => AliasTypeOf(node) }) ?? fn.retTy)
        substituteTypeArgs(fn, args.toArray())
    }

    public func ObtainsAliasType(node: Option<Node>): Option<Ty> {
        let value = node ?? return GetInvalidTy()
        AliasTypeOf(value)
    }

    private func AliasTypeOf(value: Node): Ty {
        let ty = value.GetTy() ?? return GetInvalidTy()
        if (!Ty.IsTyCorrect(ty)) { return GetInvalidTy() }
        if (value.TestAttr(Attribute.COMPILER_ADD)) { return ty }
        if ((let Some(node) <- (value as Type)) && !Ty.IsInitialTy(node.aliasTy)) {
            let alias = Ty.GetDeclPtrOfTy(node.aliasTy) ?? return ty
            if (!alias.IsExportedDecl() && !alias.TestAttr(Attribute.IMPLICIT_USED)) { return ty }
            return node.aliasTy ?? ty
        }
        match (value) {
            case ref: RefType => AliasTypeOfReference(ref, ty)
            case paren: ParenType => AliasTypeOf(paren.innerType ?? return GetInvalidTy())
            case vector: VArrayType =>
                let arg = vector.typeArgument.map({ node => AliasTypeOf(node) }) ?? GetInvalidTy()
                substituteTypeArgs(ty, [arg])
            case fn: FuncType =>
                let funcTy = (ty as FuncTy) ?? return ty
                let params = Array<Ty>(fn.paramTypes.size, { i => AliasTypeOf(fn.paramTypes[i]) })
                let ret = fn.retType.map({ node => AliasTypeOf(node) }) ?? GetInvalidTy()
                let cfg = funcTy.CopyConfig()
                cfg.isC = fn.isC
                cfg.hasVariableLenArg = funcTy.hasVariableLenArg
                GetFunctionTy(params, ret, cfg: cfg)
            case tuple: TupleType =>
                let fields = Array<Ty>(tuple.fieldTypes.size, { i => AliasTypeOf(tuple.fieldTypes[i]) })
                substituteTypeArgs(ty, fields)
            case variable: VarDeclAbstract => variable.typeNode.map({ node => AliasTypeOf(node) }) ?? ty
            case fd: FuncDecl => AliasTypeOfFunction(fd, ty)
            case extension: ExtendDecl => AliasTypeOf(extension.extendedType ?? return GetInvalidTy())
            case _ => ty
        }
    }
    public func SubstituteTypeAliasInTy(ty: Ty, needSubstituteGeneric!: Bool = false,
        typeMapping!: TypeSubst = TypeSubst()): Ty {
        return SubstituteTypeAliasInTyChecked(ty, needSubstituteGeneric: needSubstituteGeneric,
            typeMapping: typeMapping)[0]
    }

    internal func SubstituteTypeAliasInTyChecked(ty: Ty, needSubstituteGeneric!: Bool = false,
        typeMapping!: TypeSubst = TypeSubst()): (Ty, Bool) {
        if (!needSubstituteGeneric && !ty.HasAliasTy()) {
            return (if (Ty.IsTyCorrect(ty)) { ty } else { GetInvalidTy() }, false)
        }
        // A substitution has one fixed generic mapping. Share completed subtrees only
        // within this call, including forward references to as-yet unresolved aliases.
        // Bound both recursion depth and distinct expansion steps to stop exponential
        // acyclic generic alias blowup before allocation or stack exhaustion.
        let budget = AliasExpansionBudget()
        let result = substituteAlias(ty, needSubstituteGeneric, typeMapping, HashMap<Int64, Ty>(), 0, budget)
        if (budget.exceeded) {
            return (GetInvalidTy(), true)
        }
        return (result, false)
    }

    private func substituteAlias(ty: Ty, needSubstituteGeneric: Bool, typeMapping: TypeSubst,
        resolved: HashMap<Int64, Ty>, depth: Int64, budget: AliasExpansionBudget): Ty {
        if (budget.exceeded) { return GetInvalidTy() }
        if (let Some(result) <- resolved.get(ty.objectId)) { return result }
        if (depth > MAX_TYPE_ALIAS_EXPANSION_DEPTH || budget.steps >= MAX_TYPE_ALIAS_EXPANSION_STEPS) {
            budget.exceeded = true
            return GetInvalidTy()
        }
        budget.steps++
        let result = expandAlias(ty, needSubstituteGeneric, typeMapping, resolved, depth, budget)
        if (budget.exceeded) { return GetInvalidTy() }
        resolved[ty.objectId] = result
        return result
    }

    private func expandAlias(ty: Ty, needSubstituteGeneric: Bool, typeMapping: TypeSubst,
        resolved: HashMap<Int64, Ty>, depth: Int64, budget: AliasExpansionBudget): Ty {
        if (!Ty.IsTyCorrect(ty)) {
            return GetInvalidTy()
        }
        let typeArgs = substituteAliasArgs(ty, needSubstituteGeneric, typeMapping, resolved, depth, budget)
        if (budget.exceeded) { return GetInvalidTy() }
        if (let Some(aliasTy) <- (ty as TypeAliasTy)) {
            if (let Some(decl) <- aliasTy.declPtr) {
                if (decl.TestAttr(Attribute.IN_REFERENCE_CYCLE)) {
                    return GetTypeAliasTy(decl, typeArgs)
                }
                if (let Some(typeNode) <- decl.typeNode) {
                    if (let Some(targetTy) <- typeNode.GetTy()) {
                        let aliasMapping = GenerateTypeMapping(decl, arrayToTypeList(typeArgs))
                        let instAliasedTy = instantiateAliasTarget(targetTy, aliasMapping, HashMap<Int64, Ty>(),
                            depth + 1, budget)
                        if (budget.exceeded) { return GetInvalidTy() }
                        if (instAliasedTy.HasAliasTy()) {
                            return substituteAlias(instAliasedTy, needSubstituteGeneric, typeMapping, resolved,
                                depth + 1, budget)
                        }
                        return instAliasedTy
                    }
                }
            }
        }
        if (let Some(genTy) <- (ty as GenericsTy)) {
            if (!needSubstituteGeneric) {
                return genTy
            }
            if (let Some(mapped) <- typeMapping.Get(genTy)) {
                return mapped
            }
            let intersectionArgs = ArrayList<Ty>()
            intersectionArgs.add(genTy)
            return GetIntersectionTy(intersectionArgs.toArray())
        }
        return substituteTypeArgs(ty, typeArgs)
    }

    // Memoized, depth- and step-bounded instantiation for type-alias bodies so
    // shared DAG alias RHSs (e.g. type A<T> = (B<T>, B<T>); type C<T> = A<A<T>>)
    // cannot trigger exponential unmemoized traversal inside GetInstantiatedTy.
    private func instantiateAliasTarget(ty: Ty, mapping: TypeSubst, memo: HashMap<Int64, Ty>,
        depth: Int64, budget: AliasExpansionBudget): Ty {
        if (budget.exceeded) { return GetInvalidTy() }
        if (mapping.IsEmpty() || !Ty.IsTyCorrect(ty) || !NeedsInstantiation(ty)) {
            return ty
        }
        if (let Some(cached) <- memo.get(ty.objectId)) { return cached }
        if (depth > MAX_TYPE_ALIAS_EXPANSION_DEPTH || budget.steps >= MAX_TYPE_ALIAS_EXPANSION_STEPS) {
            budget.exceeded = true
            return GetInvalidTy()
        }
        budget.steps++
        let out: Ty = match (ty.kind) {
            case TypeKind.TYPE_GENERICS =>
                if (let Some(gen) <- (ty as GenericsTy)) {
                    getInstantiatedGenericTy(gen, mapping)
                } else {
                    ty
                }
            case _ =>
                if (!ty.HasTypeArgs()) {
                    ty
                } else {
                    let args = Array<Ty>(ty.TypeArgCount(), { i =>
                        if (budget.exceeded) { return GetInvalidTy() }
                        instantiateAliasTarget(ty.TypeArgAt(i), mapping, memo, depth + 1, budget)
                    })
                    if (budget.exceeded) { return GetInvalidTy() }
                    substituteTypeArgs(ty, args)
                }
        }
        if (budget.exceeded) { return GetInvalidTy() }
        memo[ty.objectId] = out
        return out
    }

    private func sameDeclInstantiationTypeArgs(left: ArrayList<Ty>, right: ArrayList<Ty>): Bool {
        if (left.size != right.size) {
            return false
        }
        for (idx in 0..left.size) {
            if (!SameTy(left[idx], right[idx])) {
                return false
            }
        }
        return true
    }

    private func getDeclInstantiationStatus(decl: Decl, typeArgs: ArrayList<Ty>): Option<Bool> {
        if (let Some(entries) <- declInstantiationStatus.get(decl)) {
            for (entry in entries) {
                if (sameDeclInstantiationTypeArgs(entry.typeArgs, typeArgs)) {
                    return entry.value
                }
            }
        }
        return None
    }

    private func addDeclInstantiationStatus(decl: Decl, typeArgs: ArrayList<Ty>, value: Bool): Unit {
        if (let None <- getDeclInstantiationStatus(decl, typeArgs)) {
            if (let Some(entries) <- declInstantiationStatus.get(decl)) {
                entries.add(DeclInstantiationStatusEntry(typeArgs, value))
            } else {
                let entries = ArrayList<DeclInstantiationStatusEntry>()
                entries.add(DeclInstantiationStatusEntry(typeArgs, value))
                declInstantiationStatus.add(decl, entries)
            }
        }
    }

    private func arrayToTypeList(args: Array<Ty>): ArrayList<Ty> {
        let out = ArrayList<Ty>()
        for (arg in args) {
            out.add(arg)
        }
        return out
    }

    private func substituteAliasArgs(ty: Ty, needSubstituteGeneric: Bool, typeMapping: TypeSubst,
        resolved: HashMap<Int64, Ty>, depth: Int64, budget: AliasExpansionBudget): Array<Ty> {
        return Array<Ty>(ty.TypeArgCount(), { i =>
            if (budget.exceeded) { return GetInvalidTy() }
            let arg = ty.TypeArgAt(i)
            if (Ty.IsTyCorrect(arg) || needSubstituteGeneric) {
                substituteAlias(arg, needSubstituteGeneric, typeMapping, resolved, depth + 1, budget)
            } else {
                arg
            }
        })
    }

    private func substituteTypeArgs(ty: Ty, typeArgs: Array<Ty>): Ty {
        match (ty) {
            case cls: ClassThisTy => GetClassThisTy(cls.declPtr ?? return ty, typeArgs)
            case cls: ClassTy => GetClassTy(cls.declPtr ?? return ty, typeArgs)
            case iface: InterfaceTy => GetInterfaceTy(iface.declPtr ?? return ty, typeArgs)
            case record: StructTy => GetStructTy(record.declPtr ?? return ty, typeArgs)
            case ref: RefEnumTy => GetRefEnumTy(ref.declPtr ?? return ty, typeArgs)
            case value: EnumTy => GetEnumTy(value.declPtr ?? return ty, typeArgs: typeArgs)
            case fn: FuncTy =>
                if (typeArgs.isEmpty()) { return GetInvalidTy() }
                let n = typeArgs.size - 1
                GetFunctionTy(typeArgs[0..n], typeArgs[n], cfg: fn.CopyConfig())
            case _: TupleTy => GetTupleTy(typeArgs)
            case array: ArrayTy => if (typeArgs.isEmpty()) { ty } else { GetArrayTy(typeArgs[0], array.dims) }
            case vector: VArrayTy => if (typeArgs.isEmpty()) { ty } else { GetVArrayTy(typeArgs[0], vector.size) }
            case _: PointerTy => if (typeArgs.isEmpty()) { ty } else { GetPointerTy(typeArgs[0]) }
            case alias: TypeAliasTy => GetTypeAliasTy(alias.declPtr ?? return ty, typeArgs)
            case _: UnionTy => GetUnionTy(typeArgs)
            case _: IntersectionTy => GetIntersectionTy(typeArgs)
            case _ => ty
        }
    }

    internal func mergeTypeSubst(target: TypeSubst, source: TypeSubst): Unit {
        for (mapIdx in 0..source.entries.size) {
            target.Put(source.entries.KeyAt(mapIdx).value, source.entries.ValueAt(mapIdx))
        }
    }

    private func getInstantiatedGenericTy(ty: GenericsTy, typeMapping: TypeSubst): Ty {
        let first = typeMapping.Get(ty) ?? return ty
        if (!first.IsGeneric() && !first.HasGeneric()) { return first }
        // Single-hop rename (T -> U with U unmapped): the chain walk below would stop at U
        // and return it unchanged, so answer without allocating the visited list.
        if ((let Some(firstGen) <- (first as GenericsTy)) && !typeMapping.Contains(firstGen)) { return first }
        var current = first
        let visited = ArrayList<GenericsTy>([ty])
        while (let Some(currentGen) <- (current as GenericsTy)) {
            if (containsGeneric(visited, currentGen)) { return current }
            visited.add(currentGen)
            current = typeMapping.Get(currentGen) ?? break
        }
        // The visited guard already terminates generic chains and cycles. Only
        // recursive substitution into a composite consumes the reduced mapping;
        // direct, unmapped and cyclic results need no copy of the whole table.
        // Keep every followed key excluded from that recursive substitution.
        if (!current.IsGeneric() && current.HasGeneric()) {
            let mapping = typeMapping.Clone()
            for (genericTy in visited) {
                removeTypeSubst(mapping, genericTy)
            }
            if (!mapping.IsEmpty()) {
                return GetInstantiatedTy(current, mapping)
            }
        }
        return current
    }

    private func instantiateArgs(args: ArrayList<Ty>, typeMapping: TypeSubst): Array<Ty> {
        if (args.isEmpty()) { return noDescriptorArgs }
        return Array<Ty>(args.size, { i => GetInstantiatedTy(args[i], typeMapping) })
    }

    private func removeTypeSubst(mapping: TypeSubst, tyVar: GenericsTy): Unit {
        mapping.entries.remove(Ptr<GenericsTy>(tyVar))
    }

    private func CheckGenericConstraints(generic: Generic, mapping: TypeSubst): Bool {
        for (constraint in generic.genericConstraints) {
            let ref = constraint.refType ?? return false
            let ty = GetInstantiatedTy(ref.GetTy() ?? return false, mapping)
            for (bound in constraint.upperBounds) {
                let upper = GetInstantiatedTy(bound.GetTy() ?? return false, mapping)
                let matches = IsSubtype(ty, upper)
                if (ty.kind == TypeKind.TYPE_GENERICS && (let Some(param) <- (ty as GenericsTy)) &&
                    param.HasUpperBounds() && param.upperBounds.any({ assumption => IsSubtype(assumption, upper) })) {
                    continue
                }
                if (!matches) { return false }
            }
        }
        true
    }
}
