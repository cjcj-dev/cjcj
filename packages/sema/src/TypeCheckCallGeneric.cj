package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::utils.PData
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticBuilder
import cjcj::basic.SubDiagnostic

internal func TypeCheckCallGenericListContains(values: ArrayList<GenericsTy>, ty: Ty): Bool {
    values.any({ value => Ptr<Ty>(value) == Ptr<Ty>(ty) })
}

private func TypeCheckCallCollectTypeArgTys(typeArgs: ArrayList<Type>): ArrayList<Ty> {
    let out = ArrayList<Ty>()
    for (typeArg in typeArgs) {
        if (let Some(ty) <- typeArg.GetTy()) {
            out.add(ty)
        }
    }
    return out
}

private func ErasePromoteMappingForOmittedBaseTypeArgs(mapping: MultiTypeSubst, baseDecl: Decl,
    baseTypeArgs: Option<ArrayList<Type>>): Unit {
    let baseTy = baseDecl.GetTy() ?? return;
    let genericTys = GetAllGenericTys(baseTy)
    let definedTys = baseTypeArgs.map({ args => TypeCheckCallCollectTypeArgTys(args) })
    for (mapIdx in 0..mapping.entries.size) {
        let tys = mapping.entries.ValueAt(mapIdx)
        let retained = SubstTySet()
        for (tyIdx in 0..tys.size) {
            let mappedTy = tys.ValueAt(tyIdx)
            if (!TypeCheckCallGenericListContains(genericTys, mappedTy.value) ||
                (definedTys.map({ types => TyListContains(types, mappedTy.value) }) ?? false)) {
                retained.add(mappedTy)
            }
        }
        mapping.entries.SetValueAt(mapIdx, retained)
    }
}

func GenerateTypeMappingForBaseExpr(typeManager: TypeManager, baseExpr: Expr,
    typeMapping: SubstPack): Unit {
    let memberAccess = (baseExpr as MemberAccess) ?? return;
    let memberBase = memberAccess.baseExpr ?? return;
    let memberBaseTy = memberBase.GetTy() ?? return;
    if (!Ty.IsTyCorrect(memberBaseTy)) {
        return
    }
    if (IsThisOrSuper(memberBase)) {
        typeManager.GenerateGenericMapping(typeMapping, memberBaseTy)
        return
    }
    let directBase = memberBase.GetTarget()
    let realBase = GetRealTarget(directBase)
    let directMapping = SubstPack()
    if (let Some(directDecl) <- directBase) {
        if (let Some(realDecl) <- realBase) {
            if (!SameDecl(directDecl, realDecl)) {
                typeManager.MakeInstTyVar(directMapping, directDecl)
            }
        }
    }
    if (let Some(realDecl) <- realBase) {
        if (realDecl.astKind == ASTKind.PACKAGE_DECL) {
            return
        }
        if (let Some(maTarget) <- memberAccess.GetTarget()) {
            if (let Some(outerDecl) <- maTarget.outerDecl) {
                if (realDecl.IsTypeDecl() || realDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
                    let outerTy = outerDecl.GetTy() ?? return;
                    let instBaseTy = typeManager.GetInstantiatedTy(memberBaseTy, directMapping.u2i)
                    let promoteMapping = Promotion(typeManager).GetPromoteTypeMapping(instBaseTy, outerTy)
                    if (let Some(realTy) <- realDecl.GetTy()) {
                        if (Ptr<Ty>(realTy) != Ptr<Ty>(instBaseTy)) {
                            typeManager.PackMapping(typeMapping, GenerateTypeMapping(realDecl, instBaseTy.typeArgs))
                        }
                    }
                    ErasePromoteMappingForOmittedBaseTypeArgs(promoteMapping, realDecl,
                        GetSyntaxTypeArguments(memberBase))
                    let genericTysInst = GetAllGenericTys(memberBaseTy)
                    let removed = ArrayList<Ptr<GenericsTy>>()
                    for (mapIdx in 0..directMapping.u2i.entries.size) {
                        let tyVar = directMapping.u2i.entries.KeyAt(mapIdx)
                        if (!TypeCheckCallGenericListContains(genericTysInst, tyVar.value)) {
                            removed.add(tyVar)
                        }
                    }
                    for (tyVar in removed) {
                        directMapping.u2i.entries.remove(tyVar)
                    }
                    typeMapping.Merge(directMapping)
                    typeManager.PackMapping(typeMapping, promoteMapping)
                    return
                }
            }
        }
    }
    typeManager.GenerateGenericMapping(typeMapping, memberBaseTy)
}

private func GenerateSubstPackByTyArgs(typeManager: TypeManager, tmaps: SubstPack,
    typeArgs: Option<ArrayList<Type>>, generic: Generic): Unit {
    if ((let Some(args) <- typeArgs) && args.size > generic.typeParameters.size) { return }
    for (idx in 0..generic.typeParameters.size) {
        let ty = generic.typeParameters[idx].GetTy() ?? continue
        if (!Ty.IsTyCorrect(ty)) { continue }
        let param = (ty as GenericsTy) ?? continue
        if (!tmaps.u2i.Contains(param)) { tmaps.u2i.Put(param, typeManager.AllocTyVar()) }
        let args = typeArgs ?? continue
        if (idx >= args.size) { continue }
        let arg = args[idx].GetTy() ?? continue
        if (!Ty.IsTyCorrect(arg)) { continue }
        let bound = if (arg.HasIntersectionTy()) { typeManager.BindAliasPlaceholders(tmaps, arg) } else { arg }
        if (bound.HasIntersectionTy()) { continue }
        if (arg.HasIntersectionTy() && bound.IsGeneric()) {
            // `type Y<B> = X<Int64, B>`: the target parameter is inferred through the alias parameter's variable.
            tmaps.u2i.Put(param, bound)
            continue
        }
        let inst = tmaps.u2i.Get(param).flatMap({ mapped => mapped as GenericsTy }) ?? continue
        // An explicit type argument supersedes all inferred choices for this parameter.
        let choices = SubstTySet()
        choices.add(Ptr<Ty>(bound))
        tmaps.inst.entries.Set(Ptr<GenericsTy>(inst), choices)
    }
}

internal func GenerateTypeMappingByTyArgs(typeArgs: ArrayList<Type>, generic: Generic): TypeSubst {
    let typeMapping = TypeSubst()
    if (generic.typeParameters.size != typeArgs.size) { return typeMapping }
    for (idx in 0..typeArgs.size) {
        let arg = typeArgs[idx].GetTy() ?? continue
        if (arg.HasIntersectionTy() || !Ty.IsTyCorrect(arg)) { continue }
        let ty = generic.typeParameters[idx].GetTy() ?? continue
        if (Ty.IsTyCorrect(ty) && (let Some(param) <- (ty as GenericsTy))) { typeMapping.Put(param, arg) }
    }
    typeMapping
}

private func GetEffectiveTypeArgsForCall(baseFunc: Expr): Option<ArrayList<Type>> {
    let args = GetSyntaxTypeArguments(baseFunc) ?? return None
    if ((let Some(ref) <- (baseFunc as RefExpr)) && ref.compilerAddedTyArgs) {
        for (typeArg in args) {
            if (Ty.IsTyCorrect(typeArg.GetTy()) && typeArg.TyKind() == TypeKind.TYPE_GENERICS) {
                return None
            }
        }
    }
    return Some(args)
}

private func IsBaseTypeOmittedTypeArgs(memberAccess: MemberAccess): Bool {
    let baseExpr = memberAccess.baseExpr ?? return false
    let baseTarget = GetRealTarget(baseExpr.GetTarget())
    let isGenericType = if (let Some(target) <- baseTarget) {
        target.IsTypeDecl() && target.TestAttr(Attribute.GENERIC)
    } else {
        false
    }
    if (!isGenericType) {
        return false
    }
    if (IsThisOrSuper(baseExpr)) {
        return false
    }
    let nameReference = (baseExpr as NameReferenceExpr) ?? return false
    return !nameReference.HasNonEmptyInstantiationTypes() && NeedFurtherInstantiation(baseExpr)
}

private func GenerateTypeMappingByCallContext(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: ASTContext, fd: FuncDecl, ce: CallExpr, typeMapping: SubstPack): Bool {
    let structDecl = fd.outerDecl ?? return false
    let structTy = structDecl.GetTy() ?? return false
    if (!Ty.IsTyCorrect(structTy)) {
        return false
    }
    if (!structDecl.TestAttr(Attribute.GENERIC)) {
        return true
    }
    let sym = GetCurStructSymbol(ctx, ce.scopeName) ?? return false
    let symNode = sym.node ?? return false
    let symTy = symNode.GetTy() ?? return false
    let promotedTys = Promotion(typeManager).Promote(symTy, structTy)
    var generated = false
    for (promoteTy in promotedTys.values) {
        if (!Ty.IsTyCorrect(promoteTy)) {
            continue
        }
        let isConstraintFit = if (let Some(_) <- GetCurrentGeneric(fd, ce)) {
            typeManager.CheckGenericDeclInstantiation(Some(structDecl), promoteTy.typeArgs)
        } else {
            CheckGenericDeclInstantiation(typeManager, diag, structDecl, promoteTy.typeArgs, ce)
        }
        let invalidArgSize = structTy.typeArgs.size != promoteTy.typeArgs.size
        if (!isConstraintFit || invalidArgSize) {
            continue
        }
        GenerateTypeMapping(typeManager, typeMapping, structDecl, promoteTy.typeArgs)
        generated = true
    }
    return generated
}

private func GenerateExtendGenericTypeMapping(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: ASTContext, fd: FuncDecl, ce: CallExpr, typeMapping: SubstPack): Bool {
    let outerDecl = fd.outerDecl ?? return false
    let extendDecl = (outerDecl as ExtendDecl) ?? return false
    let extendedType = extendDecl.extendedType ?? return false
    let extendedTy = extendedType.GetTy() ?? return false
    if (!Ty.IsTyCorrect(extendedTy)) {
        return false
    }
    let base = ce.baseFunc ?? return false
    if ((let None <- GetCurrentGeneric(fd, ce)) && extendDecl.TestAttr(Attribute.GENERIC) &&
        HasSyntaxTypeArguments(base)) {
        if (let Some(diagValue) <- diag) {
            DiagRef(diagValue, ce, BasicDiagKindRefactor.sema_non_generic_function_with_type_argument)
        }
        return false
    }
    if (base.astKind == ASTKind.REF_EXPR) {
        if (!GenerateTypeMappingByCallContext(typeManager, diag, ctx, fd, ce, typeMapping)) {
            return false
        }
    }
    if (base.astKind != ASTKind.MEMBER_ACCESS) {
        return true
    }

    let memberAccess = (base as MemberAccess) ?? return false
    let memberBase = memberAccess.baseExpr ?? return false
    let memberBaseTy = memberBase.GetTy() ?? return false
    if (!Ty.IsTyCorrect(memberBaseTy)) {
        return false
    }

    if (let Some(generic) <- extendDecl.generic) {
        for (extGenParam in generic.typeParameters) {
            if (let Some(paramTy) <- extGenParam.GetTy()) {
                if (let Some(genericTy) <- (paramTy as GenericsTy)) {
                    typeManager.MakeInstTyVar(typeMapping, genericTy)
                }
            }
        }
    }
    if (IsBaseTypeOmittedTypeArgs(memberAccess)) {
        return true
    }
    let instantiatedExtendedTy = typeManager.GetInstantiatedTy(extendedTy, typeMapping.u2i)
    let promotedTys = Promotion(typeManager).Promote(memberBaseTy, instantiatedExtendedTy)
    let promotedTy = if (promotedTys.values.isEmpty()) { TypeManager.GetInvalidTy() } else { promotedTys.values[0] }
    if (!Ty.IsTyCorrect(promotedTy)) {
        return false
    }
    let baseArgs = typeManager.GetTypeArgs(promotedTy)
    if (extendDecl.TestAttr(Attribute.GENERIC) &&
        !CheckGenericDeclInstantiation(typeManager, diag, extendDecl, baseArgs, ce)) {
        return false
    }
    GenerateTypeMapping(typeManager, typeMapping, extendDecl, baseArgs)
    RelayMappingFromExtendToExtended(typeManager, typeMapping, extendDecl)
    return true
}

private func TypeCheckCallIsTypeObjectCreation(fd: FuncDecl, ce: CallExpr): Bool {
    let isTypeNameCall = ce.callKind == CallKind.CALL_OBJECT_CREATION || ce.callKind == CallKind.CALL_STRUCT_CREATION
    return (isTypeNameCall && fd.TestAttr(Attribute.CONSTRUCTOR)) || fd.TestAttr(Attribute.ENUM_CONSTRUCTOR)
}

internal func IsGenericUpperBoundCall(expr: Expr, target: Decl): Bool {
    let memberAccess = (expr as MemberAccess) ?? return false
    let baseExpr = memberAccess.baseExpr ?? return false
    let baseTy = baseExpr.GetTy() ?? return false
    if (!baseTy.IsGeneric() || (let None <- target.outerDecl)) { return false }
    if (let Some(upperBoundEntries) <- memberAccess.GetFoundUpperBoundMapOrNone()) {
        for (entry in upperBoundEntries) {
            if (SameDecl(entry[0], target) && !entry[1].isEmpty()) {
                return true
            }
        }
    }
    return false
}

private func GenerateTypeMappingForUpperBounds(typeManager: TypeManager, memberAccess: MemberAccess,
    target: Decl, typeMapping: SubstPack): Unit {
    if (let Some(upperBoundEntries) <- memberAccess.GetFoundUpperBoundMapOrNone()) {
        for (entry in upperBoundEntries) {
            if (SameDecl(entry[0], target)) {
                for (upper in entry[1]) {
                    typeManager.GenerateGenericMapping(typeMapping, upper)
                }
            }
        }
    }
}

extend InstCtxScope {
    public func SetRefDecl(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ctx: Option<ASTContext>,
        fd: FuncDecl, ce: CallExpr): Bool {
        refMaps = SubstPack()
        if (let Some(base) <- ce.baseFunc) {
            let typeArgs = GetEffectiveTypeArgsForCall(base)
            let enclosing = fd.outerDecl
            let isInStructDecl = (enclosing.map({ d => d.IsNominalDecl() }) ?? false) &&
                !TypeCheckCallIsTypeObjectCreation(fd, ce)
            if (IsGenericUpperBoundCall(base, fd)) {
                if (let Some(memberAccess) <- (base as MemberAccess)) {
                    GenerateTypeMappingForUpperBounds(typeManager, memberAccess, fd, refMaps)
                }
            } else if (isInStructDecl && (let Some(outer) <- enclosing) && outer.astKind == ASTKind.EXTEND_DECL) {
                let context = ctx ?? return false
                if (!GenerateExtendGenericTypeMapping(typeManager, diag, context, fd, ce, refMaps)) { return false }
            } else {
                if ((let None <- GetCurrentGeneric(fd, ce)) &&
                    (let Some(args) <- typeArgs) && !args.isEmpty()) {
                    if (let Some(diagValue) <- diag) {
                        DiagRef(diagValue, ce, BasicDiagKindRefactor.sema_non_generic_function_with_type_argument)
                    }
                    return false
                }
                if (base is RefExpr && isInStructDecl) {
                    let context = ctx ?? return false
                    if (!GenerateTypeMappingByCallContext(typeManager, diag, context, fd, ce, refMaps)) { return false }
                } else if (base is MemberAccess) {
                    ReplaceTarget(base, Some(fd))
                    GenerateTypeMappingForBaseExpr(typeManager, base, refMaps)
                }
            }
            if (let Some(generic) <- GetCurrentGeneric(fd, ce)) {
                GenerateSubstPackByTyArgs(typeManager, refMaps, typeArgs, generic)
            }
        }
        maps = curMaps.Clone()
        maps.Merge(refMaps)
        return true
    }
}

private func GetUnivTyVarsToSolve(maps: SubstPack): TyVars {
    let ret = TyVars()
    for (mapIdx in 0..maps.u2i.entries.size) {
        let tyVar = maps.u2i.entries.KeyAt(mapIdx)
        let ty = maps.u2i.entries.ValueAt(mapIdx)
        if (let Some(instTyVar) <- (ty as GenericsTy)) {
            if (let None <- maps.inst.Get(instTyVar)) {
                ret.add(tyVar.value)
            }
        }
    }
    return ret
}

private func DiagnosticType(ty: Ty): Ty {
    match (ty.kind) {
        case TypeKind.TYPE_IDEAL_INT => TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        case TypeKind.TYPE_IDEAL_FLOAT => TypeManager.GetPrimitiveTy(TypeKind.TYPE_FLOAT64)
        case _ => ty
    }
}

private func MakeOneBlameHint(blame: Blame): String {
    let lb = DiagnosticType(blame.lb ?? return "").String()
    let ub = DiagnosticType(blame.ub ?? return "").String()
    match (blame.style) {
        case BlameStyle.ARGUMENT => "of type '${lb}', should match parameter type '${ub}'"
        case BlameStyle.RETURN => "of return type '${lb}', should match expected type '${ub}'"
        case BlameStyle.CONSTRAINT => ""
    }
}

private func MakeBlameMsg(builder: DiagnosticBuilder, diagInfo: SolvingErrInfo): Unit {
    match (diagInfo.style) {
        case SolvingErrStyle.NO_CONSTRAINT =>
            let tyVar = diagInfo.tyVar ?? return;
            let decl = tyVar.decl ?? return;
            AddNote(builder, decl, MakeRangeForDeclIdentifier(decl),
                "no information known for type variable '" + tyVar.String() + "'")
        case SolvingErrStyle.ARG_MISMATCH | SolvingErrStyle.RET_MISMATCH =>
            let blame = diagInfo.blames[0].values[0]
            let lb = DiagnosticType(blame.lb ?? return).String()
            let ub = DiagnosticType(blame.ub ?? return).String()
            let src = blame.src ?? return;
            let hint = match (diagInfo.style) {
                case SolvingErrStyle.ARG_MISMATCH =>
                    "of type '${lb}', impossible to match parameter type '${ub}'"
                case _ => "of return type '${lb}', impossible to match expected type '${ub}'"
            }
            let subDiag = SubDiagnostic("mismatched types")
            subDiag.AddMainHint(MakeRange(src.GetBegin(), src.GetEnd()), hint)
            builder.AddNote(subDiag)
        case SolvingErrStyle.CONFLICTING_CONSTRAINTS =>
            let tyVar = diagInfo.tyVar ?? return;
            let decl = tyVar.decl ?? return;
            let bounds = ArrayList<String>()
            for (lb in diagInfo.lbs) { bounds.add(DiagnosticType(lb).String() + " <: " + tyVar.String()) }
            for (ub in diagInfo.ubs) { bounds.add(tyVar.String() + " <: " + DiagnosticType(ub).String()) }
            var constraintsMsg = ""
            for (bound in bounds) { constraintsMsg += "\n      '${bound}'" }
            AddNote(builder, decl, MakeRangeForDeclIdentifier(decl),
                "following constraints for type variable '" + tyVar.String() + "' cannot be solved:" + constraintsMsg)
            for (i in 0..bounds.size) {
                let msg = "constraint '${bounds[i]}' may come from:"
                for (blame in diagInfo.blames[i].values) {
                    let src = blame.src ?? continue
                    let subDiag = SubDiagnostic(msg)
                    subDiag.AddMainHint(MakeRange(src.GetBegin(), src.GetEnd()), MakeOneBlameHint(blame))
                    builder.AddNote(subDiag)
                }
            }
        case SolvingErrStyle.DEFAULT => ()
    }
}

private func TyListContains(values: ArrayList<Ty>, ty: Ty): Bool {
    values.any({ value => SameTy(value, ty) })
}

private class TyArgSynState {
    public let tyVarsToSolve: ArrayList<GenericsTy> = ArrayList<GenericsTy>()
    public var retTarget: Option<Ty> = None
    public let argTys: ArrayList<Ty> = ArrayList<Ty>()
    public let ignoredEnumCtor: ArrayList<Int64> = ArrayList<Int64>()
    public let failSet: ArrayList<Bool> = ArrayList<Bool>()
    public let questParamTys: ArrayList<Option<Ty>> = ArrayList<Option<Ty>>()
    public var unsolvedCount: Int64 = 0
    public var newInfo: Bool = true
    public var lastResortUnused: Bool = true
    public var solution: Option<TypeSubst> = None

    public init() {}
}

private func SubstContainsTyVar(subst: TypeSubst, tyVar: GenericsTy): Bool {
    for (mapIdx in 0..subst.entries.size) {
        if (subst.entries.ValueAt(mapIdx).Contains(tyVar)) {
            return true
        }
    }
    return false
}

private func CountUnsolvedTyVars(tyVarsToSolve: ArrayList<GenericsTy>, subst: TypeSubst): Int64 {
    var count: Int64 = 0
    for (tyVar in tyVarsToSolve) {
        if (let None <- subst.Get(tyVar)) {
            count++
        } else if (SubstContainsTyVar(subst, tyVar)) {
            count++
        }
    }
    return count
}

private func HasUnsolvedTyVars(tyVarsToSolve: ArrayList<GenericsTy>, subst: TypeSubst): Bool {
    return CountUnsolvedTyVars(tyVarsToSolve, subst) > 0
}

private func MayNeedNextIteration(stat: TyArgSynState, newUnsolvedCount: Int64): Bool {
    if ((let None <- stat.solution) || newUnsolvedCount == 0) {
        stat.unsolvedCount = newUnsolvedCount
        return false
    }
    if (newUnsolvedCount >= stat.unsolvedCount) {
        return false
    }
    stat.unsolvedCount = newUnsolvedCount
    return true
}

private func ContainsTyVar(values: ArrayList<GenericsTy>, target: Ty): Bool {
    let variable = (target as GenericsTy) ?? return false
    values.any({ value => SameTy(value, variable) })
}

private func IsConcreteForTyArgSynthesis(tyVarsToSolve: ArrayList<GenericsTy>, ty: Ty): Bool {
    if (!Ty.IsTyCorrect(ty)) {
        return false
    }
    for (genericTy in ty.GetGenericTyArgs()) {
        if (ContainsTyVar(tyVarsToSolve, genericTy)) {
            return false
        }
    }
    return true
}

private func UnsolvedAsQuest(typeManager: TypeManager, tyVarsToSolve: ArrayList<GenericsTy>, ty: Ty): Option<Ty> {
    if (!Ty.IsTyCorrect(ty)) {
        return Some(ty)
    }
    if (let Some(funcTy) <- (ty as FuncTy)) {
        for (param in funcTy.paramTys) {
            if (!IsConcreteForTyArgSynthesis(tyVarsToSolve, param)) { return None }
        }
        let ret = UnsolvedAsQuest(typeManager, tyVarsToSolve, funcTy.retTy) ?? return None
        return Some(typeManager.GetFunctionTy(funcTy.paramTys.toArray(), ret, cfg: funcTy.CopyConfig()))
    }
    if (IsConcreteForTyArgSynthesis(tyVarsToSolve, ty)) { Some(ty) } else { Some(TypeManager.GetQuestTy()) }
}

private func PrepareQuestParamTy(typeManager: TypeManager, paramsTy: ArrayList<Ty>, stat: TyArgSynState): Bool {
    var anyNewTarget = false
    for (idx in 0..paramsTy.size) {
        stat.questParamTys[idx] = None
        if (stat.failSet[idx] && !stat.ignoredEnumCtor.contains(idx)) {
            if (let Some(solution) <- stat.solution) {
                let partial = typeManager.GetInstantiatedTy(paramsTy[idx], solution)
                if (let Some(questParamTy) <- UnsolvedAsQuest(typeManager, stat.tyVarsToSolve, partial)) {
                    stat.questParamTys[idx] = Some(questParamTy)
                    anyNewTarget = true
                }
            }
        }
    }
    return anyNewTarget
}

private func ValidateArgTys(ce: CallExpr, stat: TyArgSynState): ArrayList<Ty> {
    let validArgTys = ArrayList<Ty>()
    stat.ignoredEnumCtor.clear()
    for (idx in 0..stat.argTys.size) {
        let isIgnoredEnumCtor = if (idx < ce.args.size) {
            if (let Some(expr) <- ce.args[idx].expr) {
                IsEnumCtorWithoutTypeArgs(expr, expr.GetTarget())
            } else {
                false
            }
        } else {
            false
        }
        if (isIgnoredEnumCtor) {
            stat.failSet[idx] = true
            stat.ignoredEnumCtor.add(idx)
        } else if (Ty.IsTyCorrect(stat.argTys[idx])) {
            stat.failSet[idx] = false
            validArgTys.add(stat.argTys[idx])
        } else {
            stat.failSet[idx] = true
        }
    }
    return validArgTys
}

private func MakeArgBlames(stat: TyArgSynState, ce: CallExpr, argTys: ArrayList<Ty>,
    paramTys: ArrayList<Ty>, typeManager: TypeManager): ArrayList<Blame> {
    let blames = ArrayList<Blame>()
    var j: Int64 = 0
    for (idx in 0..ce.args.size) {
        if (!stat.ignoredEnumCtor.contains(idx) && Ty.IsTyCorrect(stat.argTys[idx])) {
            if (j < argTys.size && j < paramTys.size) {
                blames.add(Blame(src: Some(ce.args[idx]), lb: Some(argTys[j]),
                    ub: Some(typeManager.RecoverUnivTyVar(paramTys[j])), style: BlameStyle.ARGUMENT))
            }
            j++
        }
    }
    return blames
}

private func DisableBodyInferForArgs(ctx: ASTContext, ce: CallExpr): Unit {
    for (arg in ce.args) {
        let walker = Walker(arg, visitPre: { node: Node =>
            if (let Some(lambda) <- (node as LambdaExpr)) {
                ctx.funcArgReachable[lambda] = true
                return VisitAction.SKIP_CHILDREN
            }
            if (IsQuestableNode(node)) {
                return VisitAction.WALK_CHILDREN
            }
            VisitAction.SKIP_CHILDREN
        })
        let _ = walker.Walk()
    }
}

private func ConstrainByUpperbound(typeManager: TypeManager): Unit {
    let instMapping = typeManager.GetInstMapping()
    for (mapIdx in 0..instMapping.u2i.entries.size) {
        let tyVar = instMapping.u2i.entries.KeyAt(mapIdx)
        let ty = instMapping.u2i.entries.ValueAt(mapIdx)
        if (let Some(instTv) <- (ty as GenericsTy)) {
            var found = false
            for (toSolve in typeManager.GetUnsolvedTyVars()) {
                if (SameTy(toSolve, instTv)) {
                    found = true
                    break
                }
            }
            if (!found) {
                continue
            }
            for (upperBound in tyVar.value.upperBounds) {
                let bounds = typeManager.constraints.GetOrCreate(instTv)
                bounds.ubs.Add(typeManager.InstOf(upperBound))
            }
        }
    }
}

private class BoolRef {
    public var value: Bool = false

    public init() {}
}

private func NeedLastTry(ce: CallExpr): Bool {
    for (arg in ce.args) {
        if (let Some(expr) <- arg.expr) {
            let found = BoolRef()
            let walker = Walker(
                expr,
                visitPre: {
                    node: Node =>
                        if (node is LambdaExpr) {
                            found.value = true
                            return VisitAction.STOP_NOW
                        }
                        if (IsQuestableNode(node)) {
                            return VisitAction.WALK_CHILDREN
                        }
                        VisitAction.SKIP_CHILDREN
                }
            )
            let _ = walker.Walk()
            if (found.value) {
                return true
            }
        }
    }
    return false
}

private func PropagatePlaceholderAndSolve(typeManager: TypeManager, ce: CallExpr, paramTys: ArrayList<Ty>,
    funcRetTy: Ty, retTyUB: Option<Ty>, argChecker: Option<CallArgChecker>, tyVarsToSolve: ArrayList<GenericsTy>,
    diag: Option<BasicDiagnosticEngine>): Option<TypeSubst> {
    if (!NeedLastTry(ce)) {
        return None
    }
    try (ds = DiagSuppressor(diag)) {
        let checker = argChecker ?? return None
        for (tyVar in tyVarsToSolve) {
            typeManager.MarkAsUnsolvedTyVar(tyVar)
        }
        ConstrainByUpperbound(typeManager)
        if (let Some(target) <- retTyUB) {
            if (!typeManager.IsSubtype(funcRetTy, target)) {
                return None
            }
        }
        for (idx in 0..ce.args.size) {
            if (!checker(paramTys[idx], ce.args[idx])) {
                return None
            }
        }
        return LocalTypeArgumentSynthesis.SolveConstraints(typeManager, typeManager.constraints)
    }
    return None
}

private func SameDeclOpt(left: Option<Decl>, right: Option<Decl>): Bool {
    match ((left, right)) {
        case (Some(a), Some(b)) => SameDecl(a, b)
        case (None, None) => true
        case _ => false
    }
}

private func TryUpdateEnumTyByTarget(ce: CallExpr, fd: FuncDecl, retTarget: Option<Ty>): Unit {
    let target = retTarget ?? return;
    let member = ce.baseFunc.flatMap({ expr => expr as MemberAccess }) ?? return;
    let base = member.baseExpr ?? return;
    if (IsEnumCtorWithoutTypeArgs(member, Some(fd)) && SameDeclOpt(Ty.GetDeclPtrOfTy(target), fd.outerDecl)) {
        base.SetTy(target)
    }
}

private func HasInvalidArgTy(argTys: ArrayList<Ty>): Bool {
    // Contextual arguments may still have the initial type before inference.
    argTys.any({ ty => !Ty.IsTyCorrect(ty) && !Ty.IsInitialTy(ty) })
}

// Sets hasInvalidArg when inference fails and an argument was synthesized to an invalid type.
private func PrepareTyArgsSynthesis(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ctx: ASTContext,
    fd: FuncDecl, ce: CallExpr, combination: ArrayList<Ty>, retTyUB: Option<Ty>,
    argChecker: Option<CallArgChecker>, argSynthesizer: Option<(FuncArg) -> Ty>,
    declSynthesizer: Option<CallDeclSynthesizer>, hasInvalidArg: BoolRef, hasArgSynthError: BoolRef): ErrOrSubst {
    let fdTy = fd.GetTy() ?? TypeManager.GetInvalidTy()
    if (!Ty.IsTyCorrect(fdTy) || !fdTy.IsFunc()) {
        return ErrOrSubst(SolvingErrInfo())
    }
    DisableBodyInferForArgs(ctx, ce)
    let stat = TyArgSynState()
    for (argTy in combination) {
        stat.argTys.add(argTy)
    }
    if (stat.argTys.size != ce.args.size) {
        return ErrOrSubst(SolvingErrInfo())
    }
    if (NeedSynOnUsed(fd) && Ty.IsTyCorrect(retTyUB)) {
        if (let Some(synthesizer) <- declSynthesizer) {
            let _ = synthesizer(fd)
        }
    }
    for (_ in stat.argTys) {
        stat.failSet.add(true)
        stat.questParamTys.add(None)
    }
    for (tyVar in GetTyVarsToSolve(typeManager.GetInstMapping())) {
        stat.tyVarsToSolve.add(tyVar)
    }
    stat.unsolvedCount = stat.tyVarsToSolve.size + 1
    try (ds = DiagSuppressor(diag)) {
        try (cs = PData.CommitScope(typeManager.constraints)) {
            for (idx in 0..stat.argTys.size) {
                if (Ty.IsTyCorrect(stat.argTys[idx])) {
                    stat.failSet[idx] = false
                }
            }
            stat.retTarget = retTyUB
            let paramsTyInOrder = GetParamTysInArgsOrder(typeManager, ce, fd)
            for (idx2 in 0..paramsTyInOrder.size) {
                paramsTyInOrder[idx2] = typeManager.InstOf(paramsTyInOrder[idx2])
            }
            let funcRetTy = if (let Some(funcTy) <- (fdTy as FuncTy)) {
                typeManager.InstOf(funcTy.retTy)
            } else {
                TypeManager.GetInvalidTy()
            }
            var argPack = LocTyArgSynArgPack()
            while (stat.newInfo) {
                for (argIdx in 0..stat.argTys.size) {
                    if (stat.failSet[argIdx] && (let Some(questParamTy) <- stat.questParamTys[argIdx])) {
                        try (ds2 = DiagSuppressor(diag)) {
                            ce.args[argIdx].Clear()
                            if (let Some(checker) <- argChecker) {
                                if (checker(questParamTy, ce.args[argIdx])) {
                                    stat.argTys[argIdx] = ce.args[argIdx].GetTy() ?? TypeManager.GetInvalidTy()
                                }
                            }
                        }
                    } else if (Ty.IsInitialTy(Some(stat.argTys[argIdx]))) {
                        if (let Some(synthesizer) <- argSynthesizer) {
                            stat.argTys[argIdx] = synthesizer(ce.args[argIdx])
                        }
                    } else if (stat.failSet[argIdx] && !stat.lastResortUnused) {
                        try (ds3 = DiagSuppressor(diag)) {
                            if (let Some(synthesizer2) <- argSynthesizer) {
                                stat.argTys[argIdx] = synthesizer2(ce.args[argIdx])
                            }
                        }
                    }
                }
                let validArgTys = ValidateArgTys(ce, stat)
                let paramTys = ArrayList<Ty>()
                for (paramIdx in 0..paramsTyInOrder.size) {
                    if (!stat.failSet[paramIdx]) {
                        paramTys.add(paramsTyInOrder[paramIdx])
                    }
                }
                argPack = LocTyArgSynArgPack()
                for (tyVar2 in stat.tyVarsToSolve) {
                    argPack.tyVarsToSolve.add(tyVar2)
                }
                for (argTy in validArgTys) {
                    argPack.argTys.add(argTy)
                }
                for (paramTy in paramTys) {
                    argPack.paramTys.add(paramTy)
                }
                argPack.funcRetTy = Some(funcRetTy)
                argPack.retTyUB = stat.retTarget
                let synCtx = LocalTypeArgumentSynthesis(typeManager, argPack, ctx.gcBlames, needDiagMsg: false)
                stat.solution = synCtx.SynthesizeTypeArguments(allowPartial: true)
                let newUnsolvedCount = if (let Some(solution) <- stat.solution) {
                    synCtx.CountUnsolvedTyVars(solution)
                } else {
                    0
                }
                stat.newInfo = MayNeedNextIteration(stat, newUnsolvedCount)
                if (stat.newInfo) {
                    stat.newInfo = PrepareQuestParamTy(typeManager, paramsTyInOrder, stat)
                }
                if (!stat.newInfo && stat.unsolvedCount > 0 && stat.lastResortUnused) {
                    stat.lastResortUnused = false
                    if (let Some(sol) <- PropagatePlaceholderAndSolve(typeManager, ce, paramsTyInOrder, funcRetTy,
                        retTyUB, argChecker, stat.tyVarsToSolve, diag)) {
                        if (!HasUnsolvedTyVars(stat.tyVarsToSolve, sol)) {
                            stat.solution = Some(sol)
                            stat.unsolvedCount = 0
                        }
                    }
                }
            }
            if ((let Some(solution) <- stat.solution) && stat.unsolvedCount == 0) {
                PData.Reset(typeManager.constraints)
                return ErrOrSubst(solution)
            }
            stat.solution = None
            // Use the types synthesized for this candidate, not FuncArg.ty: other candidates and the speculative
            // check in PropagatePlaceholderAndSolve overwrite that field and discard their diagnostics.
            // Check ds.HasError() before emitting ignoredEnumCtor diagnostics so generic enum constructors
            // without type arguments do not suppress the enclosing call's sema_unable_to_infer_generic_func.
            if (HasInvalidArgTy(stat.argTys) || ds.HasError()) {
                hasInvalidArg.value = true
            }
            if (ds.HasError()) {
                hasArgSynthError.value = true
            }
            for (idx3 in stat.ignoredEnumCtor) {
                if (idx3 < ce.args.size) {
                    if (let Some(expr) <- ce.args[idx3].expr) {
                        if (let Some(diagValue) <- diag) {
                            DiagRef(diagValue, expr, BasicDiagKindRefactor.sema_generic_type_without_type_argument)
                        }
                    }
                }
            }
            ds.ReportDiag()
            argPack.argBlames.add(all: MakeArgBlames(stat, ce, argPack.argTys, argPack.paramTys, typeManager))
            argPack.retBlame = Blame(src: Some(ce), lb: Some(typeManager.RecoverUnivTyVar(funcRetTy)),
                ub: retTyUB, style: BlameStyle.RETURN)
            let diagSyn = LocalTypeArgumentSynthesis(typeManager, argPack, ctx.gcBlames, needDiagMsg: true)
            let _ = diagSyn.SynthesizeTypeArguments(allowPartial: false)
            return ErrOrSubst(diagSyn.GetErrInfo())
        }
    }
    return ErrOrSubst(SolvingErrInfo())
}

private func GenerateTypeMappingForCall(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: Option<ASTContext>, candidate: FunctionCandidate,
    target: Option<Ty>, argChecker: Option<CallArgChecker>, argSynthesizer: Option<(FuncArg) -> Ty>,
    declSynthesizer: Option<CallDeclSynthesizer>): ArrayList<SubstPack> {
    let typeMappings = ArrayList<SubstPack>()
    let ce = candidate.ce
    let fd = candidate.fd
    TryUpdateEnumTyByTarget(ce, fd, target)
    let instCtxScope = InstCtxScope(typeManager)
    if (!instCtxScope.SetRefDecl(typeManager, diag, ctx, fd, ce)) {
        instCtxScope.Close()
        return typeMappings
    }
    let instMapping = typeManager.GetInstMapping()
    if (HasTyVarsToSolve(instMapping)) {
        for (mapping in GenerateTypeMappingByInference(typeManager, diag, ctx, candidate,
            target, argChecker, argSynthesizer, declSynthesizer)) {
            typeMappings.add(mapping)
        }
    } else {
        typeMappings.add(instMapping)
    }
    instCtxScope.Close()
    return typeMappings
}

private func GenerateTypeMappingByInference(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: Option<ASTContext>, candidate: FunctionCandidate,
    target: Option<Ty>, argChecker: Option<CallArgChecker>, argSynthesizer: Option<(FuncArg) -> Ty>,
    declSynthesizer: Option<CallDeclSynthesizer>): ArrayList<SubstPack> {
    let ce = candidate.ce
    let fd = candidate.fd
    let typeMappings = ArrayList<SubstPack>()
    let fdTy = fd.GetTy() ?? return typeMappings
    if (!Ty.IsTyCorrect(fdTy) || !fdTy.IsFunc()) { return typeMappings }
    let realCtx = ctx ?? return typeMappings
    let hasInvalidArg = BoolRef()
    hasInvalidArg.value = candidate.argCombinations.any({ args => HasInvalidArgTy(args) })
    try (ds = DiagSuppressor(diag)) {
        let hasArgSynthError = BoolRef()
        var diagInfo = SolvingErrInfo()
        for (combination in candidate.argCombinations) {
            let errOrSubst = PrepareTyArgsSynthesis(typeManager, diag, realCtx, fd, ce, combination, target,
                argChecker, argSynthesizer, declSynthesizer, hasInvalidArg, hasArgSynthError)
            if (let Some(newSubst) <- errOrSubst.subst) {
                let currentSubst = typeManager.GetInstMapping()
                typeManager.PackMapping(currentSubst, newSubst)
                typeMappings.add(currentSubst)
            } else if (let Some(error) <- errOrSubst.error) {
                diagInfo = error
            }
        }
        if (typeMappings.isEmpty() && !hasInvalidArg.value && !hasArgSynthError.value) {
            DiagnoseForCallInference(diag, ce, fd, typeManager.GetInstMapping(), diagInfo)
        }
        ds.ReportDiag()
    }
    return typeMappings
}

private func DiagnoseForCallInference(diag: Option<BasicDiagnosticEngine>, ce: CallExpr, fd: FuncDecl,
    maps: SubstPack, diagInfo: SolvingErrInfo): Unit {
    let diagValue = diag ?? return;
    let baseFunc = ce.baseFunc ?? return;
    let fdTy = fd.GetTy() ?? return;
    let tyVars = GetUnivTyVarsToSolve(maps)
    let builder = DiagnoseRefactor(
        diagValue, BasicDiagKindRefactor.sema_unable_to_infer_generic_func, baseFunc)
    var typeStr = "'" + fdTy.String() + "'"
    if ((let Some(member) <- (baseFunc as MemberAccess)) && (let Some(expr) <- member.baseExpr) &&
        (let Some(ty) <- expr.GetTy()) && Ty.IsTyCorrect(ty)) {
        let implicitReceiver = (expr as RefExpr).map({ ref => ref.isThis || ref.isSuper }) ?? false
        if (!implicitReceiver) { typeStr += " in context type '" + ty.String() + "'" }
    }
    let fdVars = TySet()
    if (let Some(fdGeneric) <- fd.GetGeneric()) {
        for (tyParam in fdGeneric.typeParameters) {
            if (let Some(ty) <- tyParam.GetTy()) {
                fdVars.Add(ty)
            }
        }
    }
    var constraintStr = ""
    var fdConstraints = ""
    for (ty in tyVars) {
        if (!ty.upperBounds.isEmpty()) {
            let str = ty.String() + " <: " + Ty.GetTypesToStableStr(ty.upperBounds, " & ")
            if (fdVars.Contains(ty)) {
                fdConstraints += str + ", "
            } else {
                constraintStr += str + ", "
            }
        }
    }
    constraintStr += fdConstraints
    if (let Some(comma) <- constraintStr.lastIndexOf(",")) {
        typeStr += " with constraint '" + constraintStr[0..comma] + "'"
    }
    if (fd.ShouldDiagnose()) {
        let addFunctionTypeNote = match (diagInfo.style) {
            case SolvingErrStyle.CONFLICTING_CONSTRAINTS | SolvingErrStyle.NO_CONSTRAINT => false
            case _ => true
        }
        if (addFunctionTypeNote) {
            AddNote(builder, fd, MakeRangeForDeclIdentifier(fd), "for function type " + typeStr)
        }
        MakeBlameMsg(builder, diagInfo)
    }
    builder.Emit()
}

private func FillReferenceTypeArgs(typeManager: TypeManager, ref: NameReferenceExpr, generic: Generic,
    mapping: SubstPack): Unit {
    if (!ref.HasNonEmptyTypeArguments()) { ref.ClearInstantiationTypes() }
    if (ref.HasNonEmptyInstantiationTypes()) { return }
    for (param in generic.typeParameters) {
        let ty = param.GetTy().flatMap({ t => t as GenericsTy }) ?? continue
        ref.instTys.add(typeManager.ApplySubstPack(ty, mapping))
    }
}

private func FillEnumTypeArgumentsTy(typeManager: TypeManager, ctorDecl: Decl, typeMapping: SubstPack,
    ma: MemberAccess): Unit {
    let enumDecl = ctorDecl.outerDecl.flatMap({ owner => owner as EnumDecl }) ?? return;
    let generic = enumDecl.generic ?? return;
    let base = ma.baseExpr ?? return;
    if (let Some(ref) <- (base as NameReferenceExpr)) {
        FillReferenceTypeArgs(typeManager, ref, generic, typeMapping)
    }
    base.SetTy(typeManager.ApplySubstPack(enumDecl.GetTy() ?? return, typeMapping))
    if (!ma.HasNonEmptyTypeArguments() && !HasSyntaxTypeArguments(base) && (let Some(ty) <- ma.GetTy())) {
        ma.SetTy(typeManager.ApplySubstPack(ty, typeMapping))
    }
}

private func FillTypeArgumentsTy(typeManager: TypeManager, fd: FuncDecl, ce: CallExpr, typeMapping: SubstPack): Unit {
    let base = ce.baseFunc ?? return;
    if ((let Some(ref) <- (base as NameReferenceExpr)) && (let Some(generic) <- GetCurrentGeneric(fd, ce))) {
        FillReferenceTypeArgs(typeManager, ref, generic, typeMapping)
    }
    let memberAccess = (base as MemberAccess) ?? return;
    let outerDecl = fd.outerDecl ?? return;
    if (fd.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
        FillEnumTypeArgumentsTy(typeManager, fd, typeMapping, memberAccess)
        return
    }
    let baseExpr = memberAccess.baseExpr ?? return;
    if ((let Some(inner) <- (baseExpr as MemberAccess)) && (let Some(target) <- inner.target) &&
        target.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
        FillEnumTypeArgumentsTy(typeManager, target, typeMapping, inner)
    }
    let baseDecl = (GetRealTarget(baseExpr.GetTarget())) ?? return;
    let ref = (baseExpr as NameReferenceExpr) ?? return;
    let baseGeneric = baseDecl.GetGeneric() ?? return;
    let typeAccessOmitTypeArgs =
        (fd.TestAttr(Attribute.STATIC) || baseDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR)) && !ref.HasNonEmptyInstantiationTypes()
    if (!typeAccessOmitTypeArgs) {
        return
    }
    if (baseDecl != outerDecl && (let Some(outerTy) <- outerDecl.GetTy()) &&
        (let Some(baseTy) <- baseDecl.GetTy())) {
        let instantiated = typeManager.GetInstantiatedTy(outerTy, typeMapping.u2i)
        let mapping = Promotion(typeManager).GetDowngradeTypeMapping(baseTy, instantiated)
        typeManager.PackMapping(typeMapping, MultiTypeSubstToTypeSubst(mapping))
    }
    for (param in baseGeneric.typeParameters) {
        let ty = param.GetTy().flatMap({ t => t as GenericsTy }) ?? continue
        ref.instTys.add(typeManager.ApplySubstPack(ty, typeMapping))
    }
    baseExpr.SetTy(typeManager.ApplySubstPack(baseExpr.GetTy() ?? return, typeMapping))
}

internal func CheckGenericDeclInstantiation(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    decl: Decl, typeArgs: ArrayList<Ty>, checkNode: Node,
    typeNodes!: Option<ArrayList<Type>> = None): Bool {
    let genericParams = GetDeclTypeParams(decl)
    if (!Ty.IsTyCorrect(decl.GetTy()) || typeArgs.isEmpty() || genericParams.size != typeArgs.size) {
        if (let Some(diagValue) <- diag) {
            DiagRef(diagValue, checkNode, BasicDiagKindRefactor.sema_generic_argument_no_match)
        }
        return false
    }
    let instMap = MultiTypeSubst()
    if (let Some(memberAccess) <- (checkNode as MemberAccess)) {
        GenerateTypeMappingForBaseExpr(typeManager, memberAccess, instMap)
    }
    let instantiateMap = MultiTypeSubstToTypeSubst(instMap)
    let generic = decl.GetGeneric() ?? return true
    let directMapping = GenerateTypeMapping(decl, typeArgs)
    for (i in 0..directMapping.entries.size) {
        instantiateMap.Put(directMapping.entries.KeyAt(i).value, directMapping.entries.ValueAt(i))
    }
    for (constraint in generic.genericConstraints) {
        let refType = constraint.refType ?? return false
        let refTy = refType.GetTy() ?? return false
        let instTy = typeManager.GetInstantiatedTy(refTy, instantiateMap)
        if (!Ty.IsTyCorrect(instTy)) {
            return false
        }
        if (let Some(genericTy) <- (instTy as GenericsTy)) {
            if (!genericTy.isUpperBoundLegal) {
                continue
            }
        }
        for (upperBound in constraint.upperBounds) {
            let upperBoundTy = upperBound.GetTy() ?? return false
            let instantiatedUpperBoundTy = typeManager.GetInstantiatedTy(upperBoundTy, instantiateMap)
            if (!Ty.IsTyCorrect(instantiatedUpperBoundTy)) {
                return false
            }
            let sameTyButCType = SameTy(instTy, instantiatedUpperBoundTy) && instTy.IsCType()
            if (!typeManager.IsSubtype(instTy, instantiatedUpperBoundTy,
                implicitBoxed: true, allowOptionBox: false) || sameTyButCType) {
                if (let Some(diagValue) <- diag) {
                    let diagNode = match (typeNodes) {
                        case Some(nodes) => getGenericConstraintDiagNode(checkNode, nodes, genericParams, refTy)
                        case None => checkNode
                    }
                    let declTy = decl.GetTy() ?? TypeManager.GetInvalidTy()
                    let builder = DiagnoseRefactor(diagValue,
                        BasicDiagKindRefactor.sema_generic_type_argument_not_match_constraint,
                        diagNode,
                        arguments: [declTy.String()])
                    let noteMsg = "'${instTy.String()}' is not a subtype of '${instantiatedUpperBoundTy.String()}'"
                    let notePos = constraint.GetBegin()
                    if (notePos.IsZero()) {
                        builder.AddNote(noteMsg)
                    } else {
                        builder.AddNote(notePos, noteMsg)
                    }
                    builder.Emit()
                }
                return false
            }
        }
    }
    return true
}

internal func CheckGenericDeclInstantiation(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    decl: Decl, typeNodes: ArrayList<Type>, checkNode: Node): Bool {
    let typeArgs = ArrayList<Ty>()
    for (typeNode in typeNodes) {
        if (let Some(ty) <- typeNode.GetTy()) {
            typeArgs.add(ty)
        } else {
            if (let Some(diagValue) <- diag) {
                DiagRef(diagValue, checkNode, BasicDiagKindRefactor.sema_generic_argument_no_match)
            }
            return false
        }
    }
    return CheckGenericDeclInstantiation(typeManager, diag, decl, typeArgs, checkNode, typeNodes: typeNodes)
}

private func replaceWithGenericTyInInheritableDecl(typeManager: TypeManager, ty: Ty, outerDecl: Decl, id: Decl): Ty {
    if (!ty.HasGeneric()) {
        return ty
    }
    var typeMapping = MultiTypeSubst()
    if (let Some(currentTy) <- outerDecl.GetTy()) {
        if (let Some(idTy) <- id.GetTy()) {
            typeMapping = Promotion(typeManager).GetPromoteTypeMapping(currentTy, idTy)
        }
    }
    if (typeMapping.entries.isEmpty()) {
        return ty
    }
    return typeManager.GetBestInstantiatedTy(ty, typeMapping)
}

private func CheckAndGetMappingForTypeDecl(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    baseExpr: Expr, typeDecl: Decl, targetDecl: Decl, typeMapping: SubstPack): Bool {
    let mts = MultiTypeSubst()
    var mapping = MultiTypeSubst()
    if (let Some(baseTy) <- baseExpr.GetTy()) {
        if (let Some(targetTy) <- targetDecl.GetTy()) {
            mapping = Promotion(typeManager).GetPromoteTypeMapping(baseTy, targetTy)
        }
    }
    for (mapIdx in 0..mapping.entries.size) {
        let tyVar = mapping.entries.KeyAt(mapIdx)
        let tys = mapping.entries.ValueAt(mapIdx)
        for (tyIdx in 0..tys.size) {
            let ty = tys.ValueAt(tyIdx)
            if (ty.value.IsGeneric()) {
                if (let Some(genTy) <- (ty.value as GenericsTy)) {
                    mts.Put(genTy, typeManager.ApplySubstPack(tyVar.value, typeMapping))
                }
            }
        }
    }
    var valid = true
    var diagMessage = ""
    for (mapIdx in 0..mts.entries.size) {
        let tyVar = mts.entries.KeyAt(mapIdx)
        let tys = mts.entries.ValueAt(mapIdx)
        if (tys.size > 1) {
            if (!diagMessage.isEmpty()) {
                diagMessage += ", "
            }
            let values = ArrayList<Ty>()
            for (tyIdx in 0..tys.size) {
                values.add(tys.ValueAt(tyIdx).value)
            }
            diagMessage += "'" + tyVar.value.String() + "' to '" + Ty.GetTypesToStr(values, "', '") + "'"
            valid = false
        }
    }
    if (!valid) {
        if (let Some(diagValue) <- diag) {
            if (let Some(typeDeclTy) <- typeDecl.GetTy()) {
                let builder = DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_generic_type_inconsistent,
                    baseExpr, MakeRange(baseExpr.begin, baseExpr.end), arguments: [typeDeclTy.String()])
                builder.AddNote(diagMessage)
                builder.Emit()
            }
        }
    }
    return valid
}

private func CheckInstantiatedCandidateGenericDecl(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ce: CallExpr, fd: FuncDecl, typeMapping: SubstPack): Bool {
    var structDecl = fd.outerDecl ?? return true
    if (!structDecl.IsNominalDecl() || !Ty.IsTyCorrect(structDecl.GetTy())) { return true }
    if ((let Some(base) <- ce.baseFunc) && (let Some(ma) <- (base as MemberAccess)) &&
        (let Some(expr) <- ma.baseExpr) && (let Some(receiver) <- expr.GetTy()) && Ty.IsTyCorrect(receiver)) {
        if ((let Some(ty) <- structDecl.GetTy()) &&
            (let Some(extension) <- typeManager.GetExtendDeclByInterface(receiver, ty))) {
            structDecl = extension
        }
        if (let None <- structDecl.GetGeneric()) { return true }
        var baseTy = receiver
        if (let Some(td) <- Ty.GetInheritableDeclPtrOfTy(Some(receiver))) {
            if (SameDecl(td, structDecl)) {
                if ((let Some(args) <- GetSyntaxTypeArguments(expr)) && !NeedFurtherInstantiation(args)) {
                    return CheckGenericDeclInstantiation(typeManager, diag, structDecl, args, expr)
                }
            } else if (td.TestAttr(Attribute.GENERIC) &&
                !CheckAndGetMappingForTypeDecl(typeManager, diag, expr, td, structDecl, typeMapping)) {
                return false
            }
            if (structDecl.astKind == ASTKind.EXTEND_DECL) {
                baseTy = replaceWithGenericTyInInheritableDecl(typeManager, receiver, structDecl, td)
            }
        }
        let structTy = structDecl.GetTy() ?? return true
        let promoted = Promotion(typeManager).Promote(baseTy, structTy)
        if (promoted.values.isEmpty()) { return true }
        let instTy = typeManager.ApplySubstPack(promoted.values[0], typeMapping)
        return Ty.IsTyCorrect(instTy) &&
            CheckGenericDeclInstantiation(typeManager, diag, structDecl, instTy.typeArgs, expr)
    }
    if (IsClassOrEnumConstructor(fd) && (let Some(base) <- ce.baseFunc) &&
        (let Some(args) <- GetSyntaxTypeArguments(base)) && !NeedFurtherInstantiation(args)) {
        return CheckGenericDeclInstantiation(typeManager, diag, structDecl, args, base)
    }
    return true
}

private func CheckCandidateConstraints(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ce: CallExpr,
    fd: FuncDecl, typeMapping: SubstPack): Bool {
    if (fd.TestAttr(Attribute.GENERIC) && (let Some(base) <- ce.baseFunc) &&
        (let Some(args) <- GetSyntaxTypeArguments(base)) && !NeedFurtherInstantiation(args) &&
        !CheckGenericDeclInstantiation(typeManager, diag, fd, args, base)) {
        return false
    }
    return CheckInstantiatedCandidateGenericDecl(typeManager, diag, ce, fd, typeMapping)
}

internal func IsInGenericStructDecl(fd: FuncDecl): Bool {
    let outer = fd.outerDecl ?? return false
    if (!outer.IsNominalDecl()) { return false }
    if (let Some(_) <- outer.GetGeneric()) { true } else { false }
}

internal func GetAllGenericTys(expr: Expr, fd: FuncDecl): ArrayList<Ty> {
    let result = ArrayList<Ty>()
    let generics = ArrayList<Generic>()
    if (let Some(body) <- fd.funcBody) {
        if (let Some(generic) <- body.generic) {
            generics.add(generic)
        }
    }
    if (IsInGenericStructDecl(fd)) {
        let isStaticMemberAccess = (expr.astKind == ASTKind.MEMBER_ACCESS) && fd.TestAttr(Attribute.STATIC)
        if (isStaticMemberAccess || IsClassOrEnumConstructor(fd)) {
            if (let Some(outerDecl) <- fd.outerDecl) {
                if (let Some(generic) <- outerDecl.GetGeneric()) {
                    generics.add(generic)
                }
            }
        }
    }
    for (generic in generics) {
        for (typeParam in generic.typeParameters) {
            if (let Some(paramTy) <- typeParam.GetTy()) {
                result.add(paramTy)
            }
        }
    }
    return result
}

internal func GenerateGenericTypeMapping(typeManager: TypeManager, ctx: ASTContext, expr: Expr): SubstPack {
    let typeMapping = GenerateGenericTypeMapping(typeManager, expr)
    if ((let Some(ref) <- (expr as RefExpr)) && (let Some(symbol) <- GetCurStructSymbol(ctx, ref.scopeName)) &&
        (let Some(node) <- symbol.node) && node.IsNominalDecl() && (let Some(ty) <- node.GetTy()) && Ty.IsTyCorrect(ty)) {
        typeManager.GenerateGenericMapping(typeMapping, ty)
    }
    return typeMapping
}

internal func IsGenericCall(ctx: Option<ASTContext>, ce: CallExpr, fd: FuncDecl): Bool {
    let fdHasGenericTy = if (let Some(fdTy) <- fd.GetTy()) { fdTy.HasGeneric() } else { false }
    if (fd.TestAttr(Attribute.GENERIC) || fdHasGenericTy) {
        return true
    }
    let baseFunc = ce.baseFunc ?? return false
    if (HasSyntaxTypeArguments(baseFunc)) {
        return true
    }
    if (IsSuperCall(ce) && (let Some(body) <- fd.funcBody) && (let Some(parent) <- body.parentClassLike) &&
        (let Some(_) <- parent.GetGeneric())) { return true }
    if (let Some(memberAccess) <- (baseFunc as MemberAccess)) {
        let baseExpr = memberAccess.baseExpr ?? return false
        let baseType = baseExpr.GetTy() ?? return false
        if (!Ty.IsTyCorrect(baseType)) {
            return false
        }
        if (let Some(decl) <- Ty.GetDeclPtrOfTy(Some(baseType))) {
            if (decl.TestAttr(Attribute.GENERIC) &&
                (decl.astKind != ASTKind.ENUM_DECL || fd.TestAttr(Attribute.ENUM_CONSTRUCTOR) ||
                    fd.TestAttr(Attribute.STATIC))) {
                return true
            }
        }
        if (IsInGenericStructDecl(fd)) {
            return true
        }
    }
    if (baseFunc.astKind == ASTKind.REF_EXPR && (let Some(ctxValue) <- ctx) &&
        (let Some(declScope) <- GetCurStructSymbol(ctxValue, fd.scopeName)) &&
        (let Some(declNode) <- declScope.node) && (let Some(declTy) <- declNode.GetTy()) &&
        Ty.IsTyCorrect(declTy) && !declTy.typeArgs.isEmpty()) {
        let callScope = GetCurStructSymbol(ctxValue, ce.scopeName) ?? return true
        return !SameSymbol(callScope, declScope)
    }
    return false
}

private func ReplaceIdealTypeInSubstPack(typeManager: TypeManager, maps: SubstPack): Unit {
    for (mapIdx in 0..maps.inst.entries.size) {
        let tys = maps.inst.entries.ValueAt(mapIdx)
        let replaced = SubstTySet()
        for (tyIdx in 0..tys.size) {
            replaced.add(Ptr<Ty>(typeManager.ReplaceIdealTy(tys.ValueAt(tyIdx).value)))
        }
        maps.inst.entries.SetValueAt(mapIdx, replaced)
    }
}

internal func UpdateFuncGenericType(typeManager: TypeManager, ctx: Option<ASTContext>, unit: FunctionMatchingUnit,
    ce: CallExpr): ArrayList<FuncDecl> {
    let out = ArrayList<FuncDecl>()
    let fdTy = unit.fd.GetTy() ?? return out
    let funcTy = (fdTy as FuncTy) ?? return out
    ReplaceIdealTypeInSubstPack(typeManager, unit.typeMapping)
    let desugarArgs = ce.desugarArgs ?? return out
    for (arg in desugarArgs) {
        if ((let Some(value) <- arg) && (let Some(expr) <- value.expr) && (let Some(ty) <- expr.GetTy()) &&
            ty.HasIdealTy()) { return out }
    }
    if (let Some(base) <- ce.baseFunc) {
        if (let Some(refExpr) <- (base as NameReferenceExpr)) {
            if (let Some(parentTy) <- refExpr.matchedParentTy) {
                refExpr.matchedParentTy = Some(typeManager.ApplySubstPack(parentTy, unit.typeMapping))
            }
        }
        if (let Some(memberAccess) <- (base as MemberAccess)) {
            if (let Some(parentTy) <- memberAccess.matchedParentTy) {
                if (parentTy.HasGeneric()) {
                    if (let Some(memberBase) <- memberAccess.baseExpr) {
                        if (let Some(memberBaseTy) <- memberBase.GetTy()) {
                            if (!memberBaseTy.IsGeneric()) {
                                let promotedTys = Promotion(typeManager).Promote(memberBaseTy, parentTy)
                                if (!promotedTys.values.isEmpty()) {
                                    let updatedTy = promotedTys.values[0]
                                    if (Ty.IsTyCorrect(updatedTy)) {
                                        memberAccess.matchedParentTy = Some(updatedTy)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        base.SetTy(typeManager.ApplySubstPack(funcTy, unit.typeMapping))
    }
    let rawCallTy = GetCallTy(typeManager, ctx, ce, unit.fd)
    let instCallTy = typeManager.ApplySubstPack(rawCallTy, unit.typeMapping)
    ce.SetTy(instCallTy)
    FillTypeArgumentsTy(typeManager, unit.fd, ce, unit.typeMapping)
    out.add(unit.fd)
    return out
}

internal func InstantiatePartOfTheGenericParameters(typeManager: TypeManager,
    candidates: ArrayList<FunctionMatchingUnit>): Unit {
    for (candidate in candidates) {
        if (candidate.typeMapping.u2i.IsEmpty()) {
            continue
        }
        if (IsClassOrEnumConstructor(candidate.fd)) {
            continue
        }
        let outerDeclTypeMapping = candidate.typeMapping.Clone()
        if (let Some(generic) <- candidate.fd.funcBody.flatMap({ body => body.generic })) {
            for (typeParameter in generic.typeParameters) {
                if (let Some(genericTy) <- typeParameter.GetTy().flatMap({ ty => ty as GenericsTy })) {
                    outerDeclTypeMapping.u2i.entries.remove(Ptr<GenericsTy>(genericTy))
                }
            }
            if (outerDeclTypeMapping.u2i.IsEmpty()) {
                continue
            }
        }
        for (idx in 0..candidate.tysInArgOrder.size) {
            candidate.tysInArgOrder[idx] =
                typeManager.ApplySubstPack(candidate.tysInArgOrder[idx], outerDeclTypeMapping)
        }
    }
}

public func ReduceSubstPack(maps: SubstPack, typeManager: TypeManager): Unit {
    for (mapIdx in 0..maps.inst.entries.size) {
        let tys = maps.inst.entries.ValueAt(mapIdx)
        let instsFinal = SubstTySet()
        for (tyIdx in 0..tys.size) {
            for (instTy in typeManager.GetInstantiatedTys(tys.ValueAt(tyIdx).value, maps.inst).values) {
                instsFinal.add(Ptr<Ty>(instTy))
            }
        }
        maps.inst.entries.SetValueAt(mapIdx, instsFinal)
    }
}

public func FilterAndReduceSubstPacks(mapsList: ArrayList<SubstPack>, typeManager: TypeManager): Unit {
    let filtered = ArrayList<SubstPack>()
    for (maps in mapsList) {
        if (!HasTyVarsToSolve(maps)) {
            filtered.add(maps)
        }
    }
    for (maps in filtered) {
        ReduceSubstPack(maps, typeManager)
    }
    mapsList.clear()
    mapsList.add(all: filtered)
}

internal func CheckGenericCallCompatible(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: Option<ASTContext>, candidate: FunctionCandidate, target: Option<Ty>, argChecker: Option<CallArgChecker>,
    argSynthesizer: Option<(FuncArg) -> Ty>,
    declSynthesizer: Option<CallDeclSynthesizer>,
    paramTyInArgOrder: ArrayList<Ty>): Option<SubstPack> {
    let ce = candidate.ce
    let fd = candidate.fd
    let typeMappings = GenerateTypeMappingForCall(typeManager, diag, ctx, candidate,
        target, argChecker, argSynthesizer, declSynthesizer)
    FilterAndReduceSubstPacks(typeMappings, typeManager)
    if (typeMappings.isEmpty()) {
        return None
    }
    let usedTys = TySet()
    if (let Some(fdTy) <- fd.GetTy()) {
        usedTys.Add(fdTy)
    }
    usedTys.AddAll(GetGenericParamsForCall(ce, fd))
    let resMappings = ArrayList<SubstPack>()
    for (mts in typeMappings) {
        for (m in ExpandMultiTypeSubst(mts, usedTys)) {
            resMappings.add(m)
        }
    }
    var matchedCnt: Int64 = 0
    var mi = 0
    while (mi < resMappings.size) {
        let mapping = resMappings[mi]
        var matched = true
        var currentCnt = 0
        try (ds = DiagSuppressor(diag)) {
            for (i in 0..paramTyInArgOrder.size) {
                var paramTy = paramTyInArgOrder[i]
                if (paramTy.HasGeneric()) {
                    paramTy = typeManager.ApplySubstPack(paramTy, mapping)
                }
                if (!CheckCallArgCompatible(typeManager, diag, ce, i, paramTy, argChecker)) {
                    matched = false
                    break
                }
                // The declared type decides whether a trailing closure is legal. A type
                // argument inferred from the closure itself is always a function type.
                if (!CheckUseTrailingClosureWithFunctionType(diag, ce.args[i], paramTyInArgOrder[i], fd)) {
                    matched = false
                    break
                }
                currentCnt++
            }
            if (currentCnt > matchedCnt) {
                matchedCnt = currentCnt
            }
            if (matched || resMappings.size == 1) {
                ds.ReportDiag()
            }
        }
        if (matched) {
            mi++
        } else {
            resMappings.remove(at: mi)
        }
    }
    candidate.stat.matchedArgs = UInt32(matchedCnt)
    let resolved = ResolveTypeMappings(typeManager, resMappings, fd)
    if (resolved.size == 1) {
        let selectedMapping = resolved[0]
        if (CheckCandidateConstraints(typeManager, diag, ce, fd, selectedMapping)) {
            return Some(selectedMapping)
        }
        return None
    }
    DiagnoseForMultiMapping(diag, ce, fd, typeMappings, resolved)
    return None
}
