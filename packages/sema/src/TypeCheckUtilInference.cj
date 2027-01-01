package cjcj::sema

import std.collection.*
import cjcj::ast.*

// C++ src/Sema/TypeCheckUtil.cpp:723 HasTyVarsToSolve.
public func HasTyVarsToSolve(maps: SubstPack): Bool {
    for (mapIdx in 0..maps.u2i.entries.size) {
        let ty = maps.u2i.entries.ValueAt(mapIdx)
        let solved = if (let Some(tv) <- (ty as GenericsTy)) {
            maps.inst.Get(tv).isSome()
        } else {
            false
        }
        if (!solved) {
            return true
        }
    }
    return false
}

// C++ src/Sema/TypeCheckUtil.cpp:733 HasUnsolvedTyVars.
public func HasUnsolvedTyVars(subst: TypeSubst, tyVars: ArrayList<GenericsTy>): Bool {
    for (tyVar in tyVars) {
        if (let None <- subst.Get(tyVar)) {
            return true
        }
        for (mapIdx in 0..subst.entries.size) {
            if (subst.entries.ValueAt(mapIdx).Contains(tyVar)) {
                return true
            }
        }
    }
    return false
}

// C++ src/Sema/TypeCheckUtil.cpp:743 GetTyVarsToSolve.
public func GetTyVarsToSolve(maps: SubstPack): ArrayList<GenericsTy> {
    let ret = ArrayList<GenericsTy>()
    for (mapIdx in 0..maps.u2i.entries.size) {
        let ty = maps.u2i.entries.ValueAt(mapIdx)
        if (let Some(tv) <- (ty as GenericsTy)) {
            if (let None <- maps.inst.Get(tv)) {
                ret.add(tv)
            }
        }
    }
    return ret
}

// C++ src/Sema/TypeCheckUtil.cpp:924 LessThanAll.
public func LessThanAll(ty: Ty, tys: TySet, lessThan: (Ty, Ty) -> Bool): Bool {
    for (element in tys.values) {
        if (!lessThan(ty, element)) {
            return false
        }
    }
    return true
}

// C++ src/Sema/TypeCheckUtil.cpp:930 FindSmallestTy.
public func FindSmallestTy(tys: TySet, lessThan: (Ty, Ty) -> Bool): Ty {
    if (tys.values.isEmpty()) {
        return TypeManager.GetNothingTy()
    }
    var bubble: Option<Ty> = None
    for (ty in tys.values) {
        if (let Some(bubbleTy) <- bubble) {
            if (lessThan(bubbleTy, ty)) {
                continue
            } else if (lessThan(ty, bubbleTy)) {
                bubble = Some(ty)
            } else {
                bubble = None
            }
        } else {
            bubble = Some(ty)
        }
    }
    if (let Some(bubbleTy2) <- bubble) {
        if (LessThanAll(bubbleTy2, tys, lessThan)) {
            return bubbleTy2
        }
    }
    return TypeManager.GetInvalidTy()
}

// C++ src/Sema/TypeCheckUtil.cpp:958-976 MemberMatchesSig.
private func MemberMatchesSig(member: Decl, sig: MemSig): Bool {
    if (member.identifier.Val() != sig.id) {
        return false
    }
    if (sig.isVarOrProp) {
        return member.astKind == ASTKind.VAR_DECL || member.astKind == ASTKind.PROP_DECL
    }
    let funcDecl = (member as FuncDecl) ?? return false
    let funcBody = funcDecl.funcBody ?? return false
    if (funcBody.paramLists.isEmpty()) {
        return false
    }
    let genArity = if (let Some(generic) <- funcDecl.GetGeneric()) {
        UInt64(generic.typeParameters.size)
    } else {
        0u64
    }
    return UInt64(funcBody.paramLists[0].params.size) == sig.arity &&
        (sig.genArity == 0u64 || genArity == sig.genArity)
}

// C++ src/Sema/TypeCheckUtil.cpp:978-990 GetDeclGenericParamVec.
private func GetDeclGenericParamVec(decl: Decl): ArrayList<GenericsTy> {
    let result = ArrayList<GenericsTy>()
    if (let Some(generic) <- decl.GetGeneric()) {
        for (typeParameter in generic.typeParameters) {
            if (let Some(typeParameterTy) <- typeParameter.GetTy()) {
                if (let Some(genericTy) <- (typeParameterTy as GenericsTy)) {
                    result.add(genericTy)
                }
            }
        }
    }
    return result
}

// C++ src/Sema/TypeCheckUtil.cpp:994-1006 CollectMemberParamCoverage.
private func CollectMemberParamCoverage(member: Decl, ownerGps: TySet, covered: TySet): Unit {
    let funcDecl = (member as FuncDecl) ?? return ()
    let list = BodyParamList(funcDecl) ?? return ()
    let ownerGpsVec = StaticToTyVars(ownerGps)
    for (param in list.params) {
        let paramTy = param.GetTy() ?? continue
        if (!paramTy.HasGeneric()) { continue }
        for (genericTy in paramTy.GetGenericTyArgs(ownerGpsVec)) {
            covered.Add(genericTy)
        }
    }
}

private func MemberResultTy(member: Decl): Option<Ty> {
    let declared = (member as FuncDecl).flatMap({ fd => fd.funcBody })
        .flatMap({ body => body.retType }).flatMap({ ret => ret.GetTy() })
    if (Ty.IsTyCorrect(declared)) { return declared }
    let memberTy = member.GetTy() ?? return declared
    if (memberTy.IsFunc()) { return (memberTy as FuncTy).getOrThrow().retTy }
    return declared ?? memberTy
}

// C++ src/Sema/TypeCheckUtil.cpp:1008-1025 CollectMemberResultCoverage.
private func CollectMemberResultCoverage(member: Decl, ownerGps: TySet, covered: TySet): Unit {
    let ty = MemberResultTy(member) ?? return ()
    if (!ty.HasGeneric()) { return }
    for (genericTy in ty.GetGenericTyArgs(StaticToTyVars(ownerGps))) {
        covered.Add(genericTy)
    }
}

// C++ src/Sema/TypeCheckUtil.cpp:1030-1048 DirectMemberCoverage.
private func DirectMemberCoverage(owner: Decl, input: CoverageInput, ownerGps: TySet): CoverageContext {
    let context = CoverageContext(input)
    for (member in owner.GetMemberDecls()) {
        for (sig in input.memSigs) {
            if (!MemberMatchesSig(member, sig)) {
                continue
            }
            context.anyMatch = true
            CollectMemberParamCoverage(member, ownerGps, context.covered)
            if (input.resultConstrainedMemSigs.contains(sig)) {
                CollectMemberResultCoverage(member, ownerGps, context.covered)
            }
        }
    }
    return context
}

// C++ src/Sema/TypeCheckUtil.cpp:1050-1054 CoverageInput.
private class CoverageInput {
    let memSigs: ArrayList<MemSig>
    let resultConstrainedMemSigs: HashSet<MemSig>
    let tyMgr: TypeManager

    init(memSigs: ArrayList<MemSig>, resultConstrainedMemSigs: HashSet<MemSig>, tyMgr: TypeManager) {
        this.memSigs = memSigs
        this.resultConstrainedMemSigs = resultConstrainedMemSigs
        this.tyMgr = tyMgr
    }
}

// C++ src/Sema/TypeCheckUtil.cpp:1059-1064 CoverageContext.
private class CoverageContext {
    let input: CoverageInput
    var anyMatch = false
    let covered = TySet()

    init(input: CoverageInput) {
        this.input = input
    }
}

// C++ src/Sema/TypeCheckUtil.cpp:1071-1100 CollectExtendCoverage.
private func CollectExtendCoverage(inheritableDecl: InheritableDecl, gpsVec: ArrayList<GenericsTy>,
    context: CoverageContext): Unit {
    for (extendDecl in context.input.tyMgr.GetDeclExtends(inheritableDecl)) {
        let extGpsVec = GetDeclGenericParamVec(extendDecl)
        let extGps = TySet()
        for (genericTy in extGpsVec) {
            extGps.Add(genericTy)
        }
        let ext = DirectMemberCoverage(extendDecl, context.input, extGps)
        if (!ext.anyMatch) {
            continue
        }
        context.anyMatch = true
        let extendedType = extendDecl.extendedType ?? continue
        let extTy = extendedType.GetTy() ?? continue
        for (idx in 0..min(gpsVec.size, extTy.typeArgs.size)) {
            let arg = extTy.typeArgs[idx]
            if (arg.HasGeneric()) {
                let need = arg.GetGenericTyArgs(extGpsVec)
                var allCovered = !need.isEmpty()
                for (genericTy2 in need) {
                    if (!ext.covered.Contains(genericTy2)) {
                        allCovered = false
                        break
                    }
                }
                if (allCovered) {
                    context.covered.Add(gpsVec[idx])
                }
            }
        }
    }
}

// C++ src/Sema/TypeCheckUtil.cpp:1106-1133 CollectSuperCoverage.
private func CollectSuperCoverage(inheritableDecl: InheritableDecl, gps: TySet, visited: HashSet<Decl>,
    context: CoverageContext): Unit {
    let gpsVec = StaticToTyVars(gps)
    for (inheritedType in inheritableDecl.inheritedTypes) {
        let superTy = inheritedType.GetTy() ?? continue
        let superDeclRaw = Ty.GetDeclOfTy(Some(superTy)) ?? continue
        let superDecl = (superDeclRaw as InheritableDecl) ?? continue
        if (visited.contains(superDecl)) {
            continue
        }
        visited.add(superDecl)
        let inherited = CoveredGenericsOf(superDecl, context.input, visited)
        if (!inherited.anyMatch) {
            continue
        }
        context.anyMatch = true
        let superGpsVec = GetDeclGenericParamVec(superDecl)
        for (idx in 0..min(superGpsVec.size, superTy.typeArgs.size)) {
            let arg = superTy.typeArgs[idx]
            if (inherited.covered.Contains(superGpsVec[idx]) && arg.HasGeneric()) {
                for (genericTy in arg.GetGenericTyArgs(gpsVec)) {
                    context.covered.Add(genericTy)
                }
            }
        }
    }
}

// C++ src/Sema/TypeCheckUtil.cpp:1138-1153 CoveredGenericsOf.
private func CoveredGenericsOf(decl: Decl, input: CoverageInput, visited: HashSet<Decl>): CoverageContext {
    let gpsVec = GetDeclGenericParamVec(decl)
    let gps = TySet()
    for (genericTy in gpsVec) {
        gps.Add(genericTy)
    }
    let context = DirectMemberCoverage(decl, input, gps)
    let inheritableDecl = (decl as InheritableDecl) ?? return context
    CollectExtendCoverage(inheritableDecl, gpsVec, context)
    CollectSuperCoverage(inheritableDecl, gps, visited, context)
    return context
}

// C++ src/Sema/TypeCheckUtil.cpp:1160-1174 CanDetermineCandidate.
private func CanDetermineCandidate(candidate: Decl, memSigs: ArrayList<MemSig>,
    resultConstrainedMemSigs: HashSet<MemSig>, tyMgr: TypeManager): Bool {
    if (memSigs.isEmpty()) {
        return true
    }
    let gpsVec = GetDeclGenericParamVec(candidate)
    if (gpsVec.isEmpty()) {
        return true
    }
    let visited = HashSet<Decl>()
    visited.add(candidate)
    let input = CoverageInput(memSigs, resultConstrainedMemSigs, tyMgr)
    let context = CoveredGenericsOf(candidate, input, visited)
    if (!context.anyMatch) {
        return true
    }
    for (genericTy in gpsVec) {
        if (!context.covered.Contains(genericTy)) {
            return false
        }
    }
    return true
}

// C++ src/Sema/TypeCheckUtil.cpp:1177-1219 TryEnforceCandidate.
public func TryEnforceCandidate(tv: GenericsTy, candidates: HashSet<Decl>, tyMgr: TypeManager,
    memSigs!: ArrayList<MemSig> = ArrayList<MemSig>(),
    resultConstrainedMemSigs!: HashSet<MemSig> = HashSet<MemSig>()): Unit {
    if (candidates.isEmpty()) {
        return
    }
    let declTys = TySet()
    for (decl in candidates) {
        if (let Some(declTy) <- decl.GetTy()) {
            declTys.Add(declTy)
        }
    }
    let promotion = Promotion(tyMgr)
    let isSuperDecl = { sup: Ty, sub: Ty =>
        !promotion.Promote(sub, sup).values.isEmpty()
    }
    let uniq = FindSmallestTy(declTys, isSuperDecl)
    if (resultConstrainedMemSigs.isEmpty() && Ty.IsTyCorrect(uniq)) {
        let _ = tyMgr.ConstrainByCtor(tv, uniq)
    } else {
        let sumTys = TySet()
        for (decl2 in candidates) {
            if (CanDetermineCandidate(decl2, memSigs, resultConstrainedMemSigs, tyMgr)) {
                if (let Some(declTy2) <- decl2.GetTy()) {
                    sumTys.Add(declTy2)
                }
            }
        }
        if (sumTys.IsEmpty() && !resultConstrainedMemSigs.isEmpty()) {
            sumTys.AddAll(declTys)
        }
        if (sumTys.IsEmpty()) {
            return
        }
        let tyArgs = ArrayList<GenericsTy>()
        tyMgr.constraints.GetOrCreate(tv).sum.softClear()
        for (sumTy in sumTys.values) {
            let _ = tyMgr.AddSumByCtor(tv, sumTy, tyArgs)
        }
    }
}

// C++ src/Sema/TypeCheckUtil.cpp:993 GetGenericParamsForDecl.
public func GetGenericParamsForDecl(decl: Decl): TySet {
    let ret = TySet()
    if (let Some(generic) <- decl.generic) {
        for (gp in generic.typeParameters) {
            if (let Some(ty) <- gp.GetTy()) {
                ret.Add(ty)
            }
        }
    }
    if (let Some(ed) <- (decl as ExtendDecl)) {
        if (let Some(extendedType) <- ed.extendedType) {
            if (let Some(target) <- extendedType.GetTarget()) {
                ret.AddAll(GetGenericParamsForDecl(GetRealTarget(target)))
            }
        }
    } else if (let Some(fd) <- (decl as FuncDecl)) {
        if (let Some(funcBody) <- fd.funcBody) {
            if (let Some(generic) <- funcBody.generic) {
                for (gp in generic.typeParameters) {
                    if (let Some(ty) <- gp.GetTy()) {
                        ret.Add(ty)
                    }
                }
            }
        }
    }
    if (let Some(outer) <- decl.outerDecl) {
        ret.AddAll(GetGenericParamsForDecl(outer))
    }
    return ret
}

// C++ src/Sema/TypeCheckUtil.cpp:1017 GetGenericParamsForTy.
public func GetGenericParamsForTy(ty: Ty): TySet {
    if (let Some(id) <- Ty.GetInheritableDeclPtrOfTy(Some(ty))) {
        return GetGenericParamsForDecl(id)
    }
    return TySet()
}

// C++ src/Sema/TypeCheckUtil.cpp:1025 GetGenericParamsForCall.
public func GetGenericParamsForCall(ce: CallExpr, fd: FuncDecl): TySet {
    let ret = GetGenericParamsForDecl(fd)
    var base: Option<Expr> = ce.baseFunc
    while (let Some(b) <- base) {
        if (let Some(bty) <- b.GetTy()) {
            ret.AddAll(GetGenericParamsForTy(bty))
        }
        if (let Some(ma) <- (b as MemberAccess)) {
            if (let Some(target) <- ma.target) {
                ret.AddAll(GetGenericParamsForDecl(target))
            }
            base = ma.baseExpr
        } else if (let Some(ce0) <- (b as CallExpr)) {
            base = ce0.baseFunc
        } else if (let Some(re) <- (b as RefExpr)) {
            if (let Some(target) <- re.ref.target) {
                ret.AddAll(GetGenericParamsForDecl(target))
            }
            base = None
        } else {
            base = None
        }
    }
    return ret
}
