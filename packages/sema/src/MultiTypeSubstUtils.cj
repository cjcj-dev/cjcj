package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::utils.CJC_NULLPTR_CHECK

private func containsGeneric(values: ArrayList<GenericsTy>, tyVar: GenericsTy): Bool {
    for (value in values) {
        if (refEq(value, tyVar)) {
            return true
        }
    }
    return false
}

private func addGenericUnique(values: ArrayList<GenericsTy>, tyVar: GenericsTy): Bool {
    if (containsGeneric(values, tyVar)) {
        return false
    }
    values.add(tyVar)
    return true
}

private func sameDeclOpt(left: Option<Decl>, right: Option<Decl>): Bool {
    if (let Some(leftDecl) <- left) {
        if (let Some(rightDecl) <- right) {
            return SameDecl(leftDecl, rightDecl)
        }
        return false
    }
    if (let Some(_) <- right) {
        return false
    }
    return true
}

private func keySet(mapping: MultiTypeSubst): ArrayList<GenericsTy> {
    let out = ArrayList<GenericsTy>()
    var idx: Int64 = 0
    while (idx < mapping.entries.size) {
        let _ = addGenericUnique(out, mapping.entries.KeyAt(idx).value)
        idx++
    }
    return out
}

private func copyTypeArgs(args: ArrayList<Ty>): ArrayList<Ty> {
    let out = ArrayList<Ty>()
    for (arg in args) {
        out.add(arg)
    }
    return out
}

private func getDirectMappingTys(tyVar: GenericsTy, mts: MultiTypeSubst): TySet {
    let res = TySet()
    let first = mts.Get(tyVar) ?? return res
    if (first.size == 1 && !(first.ValueAt(0).value is GenericsTy)) {
        res.Add(first.ValueAt(0).value)
        return res
    }
    // Visit each key once, in the same stack order as erasing it from a copy.
    let visited = HashSet<Ptr<GenericsTy>>()
    let stack = ArrayList<GenericsTy>([tyVar])
    while (!stack.isEmpty()) {
        let curTy = stack.remove(at: stack.size - 1)
        if (!visited.add(Ptr<GenericsTy>(curTy))) { continue }
        let targets = mts.Get(curTy) ?? continue
        var hasTarget = false
        for (i in 0..targets.size) {
            let ty = targets.ValueAt(i).value
            if (refEq(ty, curTy)) { continue }
            if (!hasTarget) {
                let _ = res.Remove(curTy)
                hasTarget = true
            }
            if (let Some(genTy) <- (ty as GenericsTy)) { stack.add(genTy) }
            res.Add(ty)
        }
    }
    return res
}

private func FilterUnusedMapping(mapping: MultiTypeSubst, tys: TySet): MultiTypeSubst {
    let all = keySet(mapping)
    let reachable = ArrayList<GenericsTy>()
    let worklist = ArrayList<GenericsTy>()
    for (ty in tys.values) {
        for (tyVar in ty.GetGenericTyArgs(all)) {
            if (addGenericUnique(reachable, tyVar)) {
                worklist.add(tyVar)
            }
        }
    }
    var workIdx: Int64 = 0
    while (workIdx < worklist.size) {
        let tv = worklist[workIdx]
        workIdx++
        if (let Some(instTys) <- mapping.Get(tv)) {
            var tyIdx: Int64 = 0
            while (tyIdx < instTys.size) {
                for (used in instTys.ValueAt(tyIdx).value.GetGenericTyArgs(all)) {
                    let _ = addGenericUnique(reachable, used)
                }
                tyIdx++
            }
        }
    }
    let ret = MultiTypeSubst()
    var mapIdx: Int64 = 0
    while (mapIdx < mapping.entries.size) {
        let tyVar = mapping.entries.KeyAt(mapIdx)
        let tys = mapping.entries.ValueAt(mapIdx)
        if (containsGeneric(reachable, tyVar.value)) {
            let retained = SubstTySet()
            var tyIdx: Int64 = 0
            while (tyIdx < tys.size) {
                retained.add(tys.ValueAt(tyIdx))
                tyIdx++
            }
            ret.entries.Set(tyVar, retained)
        }
        mapIdx++
    }
    return ret
}

private func FilterUnusedMapping(mapping: SubstPack, tys: TySet): SubstPack {
    let allUniversal = ArrayList<GenericsTy>()
    let allInst = ArrayList<GenericsTy>()
    var mapIdx: Int64 = 0
    while (mapIdx < mapping.u2i.entries.size) {
        let tyVar = mapping.u2i.entries.KeyAt(mapIdx)
        let ty = mapping.u2i.entries.ValueAt(mapIdx)
        let _ = addGenericUnique(allUniversal, tyVar.value)
        if (let Some(instTyVar) <- (ty as GenericsTy)) {
            let _ = addGenericUnique(allInst, instTyVar)
        }
        mapIdx++
    }

    let reachable = ArrayList<GenericsTy>()
    let worklist = ArrayList<GenericsTy>()
    for (ty in tys.values) {
        for (universalTyVar in ty.GetGenericTyArgs(allUniversal)) {
            if (let Some(instTy) <- mapping.u2i.Get(universalTyVar)) {
                if (let Some(instTyVar) <- (instTy as GenericsTy)) {
                    if (addGenericUnique(reachable, instTyVar)) {
                        worklist.add(instTyVar)
                    }
                }
            }
        }
    }

    var workIdx: Int64 = 0
    while (workIdx < worklist.size) {
        let instTyVar = worklist[workIdx]
        workIdx++
        if (let Some(instTys) <- mapping.inst.Get(instTyVar)) {
            var tyIdx: Int64 = 0
            while (tyIdx < instTys.size) {
                for (used in instTys.ValueAt(tyIdx).value.GetGenericTyArgs(allInst)) {
                    let _ = addGenericUnique(reachable, used)
                }
                tyIdx++
            }
        }
    }

    let ret = SubstPack()
    mapIdx = 0
    while (mapIdx < mapping.u2i.entries.size) {
        let tyVar = mapping.u2i.entries.KeyAt(mapIdx)
        let ty = mapping.u2i.entries.ValueAt(mapIdx)
        if (let Some(instTyVar) <- (ty as GenericsTy)) {
            if (containsGeneric(reachable, instTyVar)) {
                ret.u2i.Put(tyVar.value, ty)
            }
        }
        mapIdx++
    }
    mapIdx = 0
    while (mapIdx < mapping.inst.entries.size) {
        let tyVar = mapping.inst.entries.KeyAt(mapIdx)
        let tys = mapping.inst.entries.ValueAt(mapIdx)
        if (containsGeneric(reachable, tyVar.value)) {
            let retained = SubstTySet()
            var tyIdx: Int64 = 0
            while (tyIdx < tys.size) {
                retained.add(tys.ValueAt(tyIdx))
                tyIdx++
            }
            ret.inst.entries.Set(tyVar, retained)
        }
        mapIdx++
    }
    return ret
}

private func ExpandFilteredMultiTypeSubst(mts: MultiTypeSubst): ArrayList<TypeSubst> {
    let res = ArrayList<TypeSubst>()
    res.add(TypeSubst())
    var mapIdx: Int64 = 0
    while (mapIdx < mts.entries.size) {
        let tyVar = mts.entries.KeyAt(mapIdx)
        let tys = mts.entries.ValueAt(mapIdx)
        // Each partial mapping is owned by this expansion. Only branching
        // choices need copies for independent results.
        if (tys.size == 1) {
            for (mapping in res) { mapping.Put(tyVar.value, tys.ValueAt(0).value) }
            mapIdx++
            continue
        }
        let next = ArrayList<TypeSubst>()
        for (mapping in res) {
            var tyIdx: Int64 = 0
            while (tyIdx < tys.size) {
                let ty = tys.ValueAt(tyIdx)
                let cloned = mapping.Clone()
                cloned.Put(tyVar.value, ty.value)
                next.add(cloned)
                tyIdx++
            }
        }
        res.clear()
        for (mapping in next) {
            res.add(mapping)
        }
        mapIdx++
    }
    return res
}

private func insertInstMapping(typeManager: TypeManager, maps: SubstPack, genTy: GenericsTy, instTy: Ty): Unit {
    if (!maps.u2i.Contains(genTy)) {
        maps.u2i.Put(genTy, typeManager.AllocTyVar())
    }
    if (let Some(mappedTy) <- maps.u2i.Get(genTy)) {
        if (let Some(instTyVar) <- (mappedTy as GenericsTy)) {
            maps.inst.Put(instTyVar, instTy)
        }
    }
}

// Share bindings across nested arguments so a repeated parameter cannot
// silently replace a different binding from an earlier argument.
private func bindTypeArgs(srcArgs: ArrayList<Ty>, instantiateArgs: ArrayList<Ty>, typeMapping: TypeSubst): Bool {
    if (srcArgs.size != instantiateArgs.size) { return false }
    for (idx in 0..srcArgs.size) {
        let srcTy = srcArgs[idx]
        let instantiateTy = instantiateArgs[idx]
        if (let Some(genTy) <- (srcTy as GenericsTy)) {
            if (let Some(bound) <- typeMapping.Get(genTy)) {
                if (!SameTy(bound, instantiateTy)) { return false }
            } else {
                typeMapping.Put(genTy, instantiateTy)
            }
        } else {
            if (srcTy.kind != instantiateTy.kind || !sameDeclOpt(Ty.GetDeclPtrOfTy(srcTy), Ty.GetDeclPtrOfTy(instantiateTy))) {
                continue
            }
            if (!bindTypeArgs(srcTy.typeArgs, instantiateTy.typeArgs, typeMapping)) { return false }
        }
    }
    return true
}

private func generateTypeMappingByArgs(typeManager: TypeManager, maps: SubstPack,
    srcArgs: ArrayList<Ty>, instantiateArgs: ArrayList<Ty>): Unit {
    if (srcArgs.size != instantiateArgs.size) {
        return
    }
    for (idx in 0..srcArgs.size) {
        let srcTy = srcArgs[idx]
        let instantiateTy = instantiateArgs[idx]
        if (let Some(genTy) <- (srcTy as GenericsTy)) {
            insertInstMapping(typeManager, maps, genTy, instantiateTy)
        } else {
            if (srcTy.kind != instantiateTy.kind || !sameDeclOpt(Ty.GetDeclPtrOfTy(srcTy), Ty.GetDeclPtrOfTy(instantiateTy))) {
                continue
            }
            generateTypeMappingByArgs(typeManager, maps, srcTy.typeArgs, instantiateTy.typeArgs)
        }
    }
}

private func genericParamType(param: GenericParamDecl): Option<GenericsTy> {
    if (let Some(paramTy) <- param.GetTy()) {
        return paramTy as GenericsTy
    }
    return None
}

public func MultiTypeSubstToTypeSubst(mts: MultiTypeSubst): TypeSubst {
    let out = TypeSubst()
    var mapIdx: Int64 = 0
    while (mapIdx < mts.entries.size) {
        let tyVar = mts.entries.KeyAt(mapIdx)
        let tys = mts.entries.ValueAt(mapIdx)
        var chosen = tys.ValueAt(0).value
        if (tys.size > 1) {
            let candidates = SubstTySet()
            var tyIdx: Int64 = 0
            while (tyIdx < tys.size) {
                candidates.add(tys.ValueAt(tyIdx))
                tyIdx++
            }
            candidates.remove(Ptr<Ty>(tyVar.value))
            chosen = candidates.ValueAt(0).value
        }
        out.Put(tyVar.value, chosen)
        mapIdx++
    }
    return out
}

public func GetDeclTypeParams(decl: Decl): ArrayList<Ty> {
    let out = ArrayList<Ty>()
    if (let Some(_) <- (decl as ExtendDecl)) {
        CJC_NULLPTR_CHECK(decl.GetTy())
        for (typeArg in decl.GetTy().getOrThrow().typeArgs) {
            out.add(typeArg)
        }
        return out
    }
    if (let Some(generic) <- decl.GetGeneric()) {
        for (param in generic.typeParameters) {
            CJC_NULLPTR_CHECK(param.GetTy())
            out.add(param.GetTy().getOrThrow())
        }
    }
    return out
}

public func GetAllGenericTys(ty: Ty): ArrayList<GenericsTy> {
    let res = ArrayList<GenericsTy>()
    if (let Some(gen) <- (ty as GenericsTy)) {
        res.add(gen)
        return res
    }
    let visited = HashSet<Ptr<Ty>>()
    let queue = ArrayList<Ty>()
    queue.add(ty)
    var idx: Int64 = 0
    while (idx < queue.size) {
        let curTy = queue[idx]
        idx++
        // Match upstream Ptr identity: structural equality can merge distinct objects
        // and recurse through cyclic type arguments. Generics remain leaves.
        if (!visited.add(Ptr<Ty>(curTy))) {
            continue
        }
        if (let Some(genTy) <- (curTy as GenericsTy)) {
            let _ = addGenericUnique(res, genTy)
            continue
        }
        // FuncTy.typeArgs materializes a fresh parameter and result list.
        if (let Some(fn) <- (curTy as FuncTy)) {
            for (param in fn.paramTys) { queue.add(param) }
            queue.add(fn.retTy)
        } else {
            for (arg in curTy.typeArgs) { queue.add(arg) }
        }
    }
    return res
}

public func ReduceMultiTypeSubst(typeManager: TypeManager, tyVars: ArrayList<GenericsTy>,
    mts: MultiTypeSubst): MultiTypeSubst {
    let res = MultiTypeSubst()
    for (tyVar in tyVars) {
        let targets = getDirectMappingTys(tyVar, mts)
        if (!targets.IsEmpty()) { res.PutAll(tyVar, targets) }
    }
    if (res.entries.isEmpty() || res.entries.size == mts.entries.size) { return res }

    // Direct targets use the original map. Only the remaining keys can
    // participate in the recursive substitution of those targets.
    let mapping = MultiTypeSubst()
    let gtysCache = HashMap<Ptr<Ty>, ArrayList<GenericsTy>>()
    for (i in 0..mts.entries.size) {
        let key = mts.entries.KeyAt(i)
        if (containsGeneric(tyVars, key.value)) { continue }
        let tys = mts.entries.ValueAt(i)
        for (j in 0..tys.size) {
            let ty = tys.ValueAt(j)
            // A shared target may be recursive for one key but valid for another.
            if (!gtysCache.contains(ty)) { gtysCache[ty] = GetAllGenericTys(ty.value) }
            if (!containsGeneric(gtysCache[ty], key.value)) { mapping.Put(key.value, ty.value) }
        }
    }
    if (mapping.entries.isEmpty()) { return res }
    var mapIdx: Int64 = 0
    while (mapIdx < res.entries.size) {
        let tys = res.entries.ValueAt(mapIdx)
        let targetRes = SubstTySet()
        var tyIdx: Int64 = 0
        while (tyIdx < tys.size) {
            let ty = tys.ValueAt(tyIdx)
            for (instTy in typeManager.GetInstantiatedTys(ty.value, mapping).values) {
                targetRes.add(Ptr<Ty>(instTy))
            }
            tyIdx++
        }
        res.entries.SetValueAt(mapIdx, targetRes)
        mapIdx++
    }
    return res
}

public func ExpandMultiTypeSubst(maps: SubstPack, usefulTys: TySet): ArrayList<SubstPack> {
    let ret = ArrayList<SubstPack>()
    let filtered = FilterUnusedMapping(maps, usefulTys)
    for (mapping in ExpandFilteredMultiTypeSubst(filtered.inst)) {
        let substPack = SubstPack()
        substPack.u2i = filtered.u2i.Clone()
        MergeTypeSubstToMultiTypeSubst(substPack.inst, mapping)
        ret.add(substPack)
    }
    return ret
}

public func ExpandMultiTypeSubst(mts: MultiTypeSubst, usefulTys: TySet): ArrayList<TypeSubst> {
    return ExpandFilteredMultiTypeSubst(FilterUnusedMapping(mts, usefulTys))
}

public func GetMappedTy(mts: MultiTypeSubst, tyVar: GenericsTy): Ty {
    if (let Some(tys) <- mts.Get(tyVar)) {
        var tyIdx: Int64 = 0
        while (tyIdx < tys.size) {
            let ty = tys.ValueAt(tyIdx)
            if (!SameTy(ty.value, tyVar)) {
                return ty.value
            }
            tyIdx++
        }
    }
    return tyVar
}

public func GetMappedTy(typeMapping: TypeSubst, tyVar: GenericsTy): Ty {
    if (let Some(ty) <- typeMapping.Get(tyVar)) {
        return ty
    }
    return tyVar
}

public func GenerateTypeMappingByTy(genericTy: Option<Ty>, instantTy: Option<Ty>): TypeSubst {
    let out = TypeSubst()
    if (let Some(gTy) <- genericTy) {
        if (let Some(iTy) <- instantTy) {
            if (!gTy.IsGeneric() && (gTy.kind != iTy.kind || !sameDeclOpt(Ty.GetDeclPtrOfTy(gTy), Ty.GetDeclPtrOfTy(iTy)))) {
                return out
            }
            let srcArgs = ArrayList<Ty>()
            let dstArgs = ArrayList<Ty>()
            srcArgs.add(gTy)
            dstArgs.add(iTy)
            if (!bindTypeArgs(srcArgs, dstArgs, out)) { return TypeSubst() }
        }
    }
    return out
}

public func GenerateTypeMapping(typeManager: TypeManager, maps: SubstPack, decl: Decl, typeArgs: ArrayList<Ty>): Unit {
    if (let None <- decl.GetGeneric()) {
        return
    }
    if (let Some(extendDecl) <- (decl as ExtendDecl)) {
        if (let Some(extendedType) <- extendDecl.extendedType) {
            if (let Some(extendedTy) <- extendedType.GetTy()) {
                generateTypeMappingByArgs(typeManager, maps, extendedTy.typeArgs, typeArgs)
            }
        }
        return
    }
    if (let Some(generic) <- decl.GetGeneric()) {
        if (generic.typeParameters.size != typeArgs.size) {
            return
        }
        for (idx in 0..typeArgs.size) {
            if (Ty.IsTyCorrect(typeArgs[idx])) {
                if (let Some(genTy) <- genericParamType(generic.typeParameters[idx])) {
                    insertInstMapping(typeManager, maps, genTy, typeArgs[idx])
                }
            }
        }
    }
}

public func RelayMappingFromExtendToExtended(typeManager: TypeManager, maps: SubstPack, decl: ExtendDecl): Unit {
    if (let Some(extendedType) <- decl.extendedType) {
        if (let Some(target) <- extendedType.GetTarget()) {
            if (let Some(originalTy) <- GetRealTarget(target).GetTy()) {
                let originalTypeArgs = copyTypeArgs(originalTy.typeArgs)
                if (let Some(extendedTy) <- extendedType.GetTy()) {
                    let extendedTypeArgsInst = ArrayList<Ty>()
                    for (ty in extendedTy.typeArgs) {
                        extendedTypeArgsInst.add(typeManager.GetInstantiatedTy(ty, maps.u2i))
                    }
                    generateTypeMappingByArgs(typeManager, maps, originalTypeArgs, extendedTypeArgsInst)
                }
            }
        }
    }
}

public func GenerateTypeMapping(decl: Decl, typeArgs: ArrayList<Ty>): TypeSubst {
    return TryGenerateTypeMapping(decl, typeArgs) ?? TypeSubst()
}

internal func TryGenerateTypeMapping(decl: Decl, typeArgs: ArrayList<Ty>): Option<TypeSubst> {
    let substituteMapping = TypeSubst()
    let generic = if (let Some(value) <- decl.GetGeneric()) { value } else { return substituteMapping }
    if (let Some(extendDecl) <- (decl as ExtendDecl)) {
        let extendedTypeArgs = extendDecl.extendedType.getOrThrow().GetTy().getOrThrow().typeArgs
        if (!bindTypeArgs(extendedTypeArgs, typeArgs, substituteMapping)) { return None }
        return substituteMapping
    }
    if (generic.typeParameters.size == typeArgs.size) {
        for (idx in 0..typeArgs.size) {
            if (Ty.IsTyCorrect(generic.typeParameters[idx].GetTy()) && Ty.IsTyCorrect(typeArgs[idx])) {
                if (let Some(genTy) <- genericParamType(generic.typeParameters[idx])) {
                    substituteMapping.Put(genTy, typeArgs[idx])
                }
            }
        }
    }
    return substituteMapping
}

public func InverseMapping(typeMapping: TypeSubst): TypeSubst {
    let inversed = TypeSubst()
    var idx: Int64 = 0
    while (idx < typeMapping.entries.size) {
        let tyVar = typeMapping.entries.KeyAt(idx)
        let ty = typeMapping.entries.ValueAt(idx)
        if (let Some(genTo) <- (ty as GenericsTy)) {
            if (!inversed.Contains(genTo)) {
                inversed.Put(genTo, tyVar.value)
            }
        }
        idx++
    }
    return inversed
}

public func MergeTypeSubstToMultiTypeSubst(mts: MultiTypeSubst, typeMapping: TypeSubst): Unit {
    var idx: Int64 = 0
    while (idx < typeMapping.entries.size) {
        mts.Put(typeMapping.entries.KeyAt(idx).value, typeMapping.entries.ValueAt(idx))
        idx++
    }
}

public func MergeMultiTypeSubsts(target: MultiTypeSubst, src: MultiTypeSubst): Unit {
    var mapIdx: Int64 = 0
    while (mapIdx < src.entries.size) {
        let tyVar = src.entries.KeyAt(mapIdx)
        let tys = src.entries.ValueAt(mapIdx)
        var tyIdx: Int64 = 0
        while (tyIdx < tys.size) {
            target.Put(tyVar.value, tys.ValueAt(tyIdx).value)
            tyIdx++
        }
        mapIdx++
    }
}

public func MergeMultiTypeSubst(lhs: MultiTypeSubst, rhs: MultiTypeSubst): MultiTypeSubst {
    let out = lhs.Clone()
    MergeMultiTypeSubsts(out, rhs)
    return out
}

public func HaveCyclicSubstitution(typeManager: TypeManager, typeMapping: TypeSubst): Bool {
    var idx: Int64 = 0
    while (idx < typeMapping.entries.size) {
        let tyVar = typeMapping.entries.KeyAt(idx)
        let ty = typeMapping.entries.ValueAt(idx)
        let mapping = typeMapping.Clone()
        removeTypeSubst(mapping, tyVar.value)
        let substitutedTy = typeManager.GetInstantiatedTy(ty, mapping)
        if (!SameTy(substitutedTy, tyVar.value) && substitutedTy.Contains(tyVar.value)) {
            return true
        }
        idx++
    }
    return false
}

private func removeTypeSubst(mapping: TypeSubst, tyVar: GenericsTy): Unit {
    mapping.entries.remove(Ptr<GenericsTy>(tyVar))
}
