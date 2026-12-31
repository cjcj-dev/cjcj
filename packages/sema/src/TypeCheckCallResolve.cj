package cjcj::sema

import std.collection.*
import std.sort.*
import cjcj::ast.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::modules.SemaImportManager

internal func IsSuperCall(ce: CallExpr): Bool {
    let base = ce.baseFunc ?? return false
    match (base) {
        case ref: RefExpr => ref.isSuper
        case member: MemberAccess => GetThisOrSuper(member.baseExpr).map({ receiver => receiver.isSuper }) ?? false
        case _ => false
    }
}

private func ContainsFuncDecl(decls: ArrayList<FuncDecl>, candidate: FuncDecl): Bool {
    decls.any({ decl => refEq(decl, candidate) })
}

internal func IsPossibleEnumConstructor(candidates: ArrayList<FuncDecl>, baseExpr: Expr): Bool {
    if (candidates.isEmpty() || baseExpr.astKind != ASTKind.REF_EXPR) { return false }
    let ref = (baseExpr as RefExpr) ?? return false
    let outer = candidates[0].outerDecl ?? return false
    if (!(outer is EnumDecl)) { return false }
    let targets = ref.ref.GetTargetsOrNone() ?? return false
    for (target in targets) {
        let decl = target ?? continue
        if ((let None <- decl.GetTy()) || decl.TyKind() != TypeKind.TYPE_FUNC) { return true }
    }
    false
}

private func SyntaxFilterCandidates(typeManager: TypeManager, ce: CallExpr, candidates: ArrayList<FuncDecl>): ArrayList<FuncDecl> {
    let definitelyMismatched = ArrayList<FuncDecl>()
    let mismatched = ArrayList<FuncDecl>()
    let matched = ArrayList<FuncDecl>()
    for (fd in candidates) {
        let paramTys = GetParamTys(fd, typeManager: Some(typeManager))
        var mismatch = false
        var definitelyMismatch = false
        for (idx in 0..ce.args.size) {
            let arg = ce.args[idx]
            let expr = arg.expr ?? continue
            if (!(expr is LambdaExpr)) { continue }
            if (arg.TestAttr(Attribute.IMPLICIT_ADD)) {
                definitelyMismatch = paramTys.isEmpty() || !IsPossibleTrailingClosureParam(paramTys[paramTys.size - 1])
                break
            }
            if (arg.name.Empty() && paramTys.size <= idx) {
                definitelyMismatch = true
                break
            }
            var paramTy: Option<Ty> = None
            if (arg.name.Empty()) {
                paramTy = Some(GetRealNonOptionTy(paramTys[idx]))
            } else if (let Some(paramInfo) <- GetParamTyAccordingToArgName(fd, arg.name.Val(),
                typeManager: Some(typeManager))) {
                paramTy = Some(GetRealNonOptionTy(paramInfo.ty))
            }
            if (let Some(realParamTy) <- paramTy) {
                if (!realParamTy.IsFunc() && !realParamTy.IsAny() && !realParamTy.IsGeneric()) {
                    mismatch = true
                }
            } else {
                mismatch = true
            }
        }
        if (definitelyMismatch) {
            definitelyMismatched.add(fd)
        } else if (mismatch) {
            mismatched.add(fd)
        } else {
            matched.add(fd)
        }
    }
    if (!matched.isEmpty()) {
        return matched
    }
    if (!mismatched.isEmpty()) {
        return mismatched
    }
    return definitelyMismatched
}

private func FilterIncompatibleCandidatesForCall(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ce: CallExpr,
    candidates: ArrayList<FuncDecl>): ArrayList<FuncDecl> {
    if (candidates.isEmpty()) {
        return candidates
    }
    let filtered = SyntaxFilterCandidates(typeManager, ce, candidates)
    var badCandidate: Option<FuncDecl> = None
    var idx: Int64 = 0
    while (idx < filtered.size) {
        let fd = filtered[idx]
        if (fd.hasVariableLenArg || IsPossibleVariadicFunction(fd, ce)) {
            idx++
            continue
        }
        if (HasSamePositionalArgsSize(fd, ce) && CheckArgsWithParamName(typeManager, None, ce, fd)) {
            idx++
        } else {
            badCandidate = Some(fd)
            filtered.remove(at: idx)
        }
    }
    if (filtered.isEmpty()) {
        if (let Some(bad) <- badCandidate) {
            let initializedParamSize = GetInitializedNamedParamSize(bad)
            let paramSize = if (let Some(params) <- BodyParamList(bad)) {
                params.params.size
            } else {
                0
            }
            if (ce.args.size >= paramSize - initializedParamSize && ce.args.size <= paramSize) {
                let _ = CheckArgsWithParamName(typeManager, diag, ce, bad)
            } else if (let Some(diagValue) <- diag) {
                DiagWrongNumberOfArguments(typeManager, diagValue, ce, bad)
            }
        }
    }
    return filtered
}

private func FuncParamTysValid(fd: FuncDecl): Bool {
    let fn = fd.GetTy().flatMap({ ty => ty as FuncTy }) ?? return false
    if (!Ty.IsTyCorrect(fn)) { return false }
    let list = BodyParamList(fd) ?? return false
    fn.paramTys.size == list.params.size || fd.hasVariableLenArg
}

private func HasSameUpperBounds(typeManager: TypeManager, left: GenericsTy, right: GenericsTy,
    mapping: TypeSubst): Bool {
    if (left.upperBounds.size != right.upperBounds.size) {
        return false
    }
    for (leftBound in left.upperBounds) {
        let mapped = typeManager.GetInstantiatedTy(leftBound, mapping)
        var found = false
        for (rightBound in right.upperBounds) {
            if (typeManager.CheckTypeCompatibility(mapped, rightBound, implicitBoxed: false) ==
                TypeCompatibility.IDENTICAL) {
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

// Whether two generic functions have the same signature once the type parameters of `target` are renamed to
// those of `fd`. The type parameter count and the constraints must agree as well.
private func IsSameGenericSignature(typeManager: TypeManager, target: FuncDecl, fd: FuncDecl,
    targetParamTys: ArrayList<Ty>, paramTys: ArrayList<Ty>): Bool {
    if (targetParamTys.size != paramTys.size) {
        return false
    }
    if (let Some(targetGeneric) <- target.GetGeneric()) {
        if (let Some(generic) <- fd.GetGeneric()) {
            if (targetGeneric.typeParameters.size != generic.typeParameters.size) {
                return false
            }
            let mapping = typeManager.GenerateGenericMappingFromGeneric(target, fd)
            if (!typeManager.IsFuncParameterTypesIdentical(targetParamTys, paramTys, typeMapping: mapping)) {
                return false
            }
            for (idx in 0..generic.typeParameters.size) {
                let targetTy = targetGeneric.typeParameters[idx].GetTy() ?? TypeManager.GetInvalidTy()
                let ty = generic.typeParameters[idx].GetTy() ?? TypeManager.GetInvalidTy()
                if ((let Some(targetTyParam) <- (targetTy as GenericsTy)) && (let Some(tyParam) <- (ty as GenericsTy)) &&
                    HasSameUpperBounds(typeManager, targetTyParam, tyParam, mapping)) {
                    continue
                }
                return false
            }
            return true
        }
    }
    return false
}

private func RemoveShadowedFunc(typeManager: TypeManager, fd: FuncDecl, currentLevel: Int64, targetLevel: Int64,
    funcs: ArrayList<FuncDecl>): Unit {
    if (targetLevel >= currentLevel) {
        return
    }
    let paramTys = GetParamTys(fd, typeManager: Some(typeManager))
    var idx: Int64 = 0
    while (idx < funcs.size) {
        let target = funcs[idx]
        let sameGeneric = fd.TestAttr(Attribute.GENERIC) == target.TestAttr(Attribute.GENERIC)
        let targetParamTys = GetParamTys(target, typeManager: Some(typeManager))
        if (sameGeneric && (typeManager.IsFuncParameterTypesIdentical(targetParamTys, paramTys) ||
            IsSameGenericSignature(typeManager, target, fd, targetParamTys, paramTys))) {
            funcs.remove(at: idx)
        } else {
            idx++
        }
    }
}

private func ShadowingScopeLevel(fd: FuncDecl): Int64 {
    if (fd.TestAttr(Attribute.IMPORTED) && fd.TestAttr(Attribute.GLOBAL)) {
        return -1
    }
    return if (fd.TestAttr(Attribute.ENUM_CONSTRUCTOR)) { 0 } else { Int64(fd.scopeLevel) }
}

private func FilterShadowedFuncInPlace(typeManager: TypeManager, candidates: ArrayList<FuncDecl>): Unit {
    if (candidates.size < 2) { return }
    let firstLevel = ShadowingScopeLevel(candidates[0])
    var index = 1
    while (index < candidates.size && ShadowingScopeLevel(candidates[index]) == firstLevel) {
        index++
    }
    if (index == candidates.size) { return }
    let levelMap = HashMap<Int64, ArrayList<FuncDecl>>()
    for (fd in candidates) {
        let scopeLevel = ShadowingScopeLevel(fd)
        if (let Some(group) <- levelMap.get(scopeLevel)) {
            group.add(fd)
        } else {
            levelMap[scopeLevel] = ArrayList<FuncDecl>([fd])
        }
    }
    for ((level, funcsAtLevel) in levelMap) {
        for (fd in funcsAtLevel) {
            for ((targetLevel, funcs) in levelMap) {
                RemoveShadowedFunc(typeManager, fd, level, targetLevel, funcs)
            }
        }
    }
    var idx: Int64 = 0
    while (idx < candidates.size) {
        let fd = candidates[idx]
        let scopeLevel = ShadowingScopeLevel(fd)
        if (ContainsFuncDecl(levelMap[scopeLevel], fd)) {
            idx++
        } else {
            candidates.remove(at: idx)
        }
    }
}

internal func FilterShadowedFunc(typeManager: TypeManager, candidates: ArrayList<FuncDecl>): ArrayList<FuncDecl> {
    if (candidates.size < 2) { return candidates }
    let filtered = ArrayList<FuncDecl>(candidates.size)
    for (candidate in candidates) {
        filtered.add(candidate)
    }
    FilterShadowedFuncInPlace(typeManager, filtered)
    return filtered
}

private func CheckAndObtainTypeMappingBetweenInterfaceAndExtend(typeManager: TypeManager, extendDecl: ExtendDecl,
    interfaceDecl: InterfaceDecl): Option<TypeSubst> {
    for (inherited in extendDecl.inheritedTypes) {
        let ty = inherited.GetTy().flatMap({ value => value as InterfaceTy }) ?? continue
        let decl = ty.declPtr ?? continue
        if (!refEq(decl, interfaceDecl)) { continue }
        let maps = SubstPack()
        GenerateTypeMapping(typeManager, maps, interfaceDecl, ty.typeArgs)
        if (!maps.u2i.IsEmpty()) { return maps.u2i }
    }
    None
}

private func IsInterfaceAbstractImplementedByExtend(typeManager: TypeManager, interfaceFunc: FuncDecl,
    extendFunc: FuncDecl): Bool {
    if (!interfaceFunc.TestAttr(Attribute.ABSTRACT)) { return false }
    let declared = interfaceFunc.GetTy() ?? return false
    let extendTy = extendFunc.GetTy().flatMap({ ty => ty as FuncTy }) ?? return false
    if (!Ty.IsTyCorrect(declared) || !Ty.IsTyCorrect(extendTy)) { return false }
    let interfaceDecl = interfaceFunc.outerDecl.flatMap({ d => d as InterfaceDecl }) ?? return false
    let extendDecl = extendFunc.outerDecl.flatMap({ d => d as ExtendDecl }) ?? return false
    let mapping = CheckAndObtainTypeMappingBetweenInterfaceAndExtend(typeManager, extendDecl, interfaceDecl) ??
        return false
    let interfaceTy = (typeManager.GetInstantiatedTy(declared, mapping) as FuncTy) ?? return false
    typeManager.IsFuncParameterTypesIdentical(interfaceTy.paramTys, extendTy.paramTys) &&
        typeManager.IsSubtype(extendTy.retTy, interfaceTy.retTy)
}

private func FilterExtendImplAbstractFunc(typeManager: TypeManager, candidates: ArrayList<FuncDecl>): Unit {
    if (candidates.size < 2) { return }
    let implemented = ArrayList<FuncDecl>()
    for (fd1 in candidates) {
        let owner = fd1.outerDecl ?? continue
        if (owner.astKind != ASTKind.INTERFACE_DECL) { continue }
        for (fd2 in candidates) {
            let other = fd2.outerDecl ?? continue
            if (other.astKind != ASTKind.EXTEND_DECL) { continue }
            if (IsInterfaceAbstractImplementedByExtend(typeManager, fd1, fd2) && !ContainsFuncDecl(implemented, fd1)) {
                implemented.add(fd1)
            }
        }
    }
    if (implemented.isEmpty()) {
        return
    }
    var idx: Int64 = 0
    while (idx < candidates.size) {
        if (ContainsFuncDecl(implemented, candidates[idx])) {
            candidates.remove(at: idx)
        } else {
            idx++
        }
    }
}

@When[test]
public func FilterCandidatesForTest(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    call: CallExpr, candidates: ArrayList<FuncDecl>): ArrayList<FuncDecl> {
    return FilterCandidates(typeManager, diag, None, call, candidates)
}

internal func FilterCandidates(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ctx: Option<ASTContext>,
    ce: CallExpr, candidates: ArrayList<FuncDecl>,
    importManager!: Option<SemaImportManager> = None): ArrayList<FuncDecl> {
    let baseFunc = match (ce.baseFunc) {
        case Some(value) => value
        case None =>
            candidates.clear()
            return candidates
    }
    var curStructSymbol: Option<Symbol> = None
    if (let Some(ctxValue) <- ctx) {
        curStructSymbol = GetCurStructSymbol(ctxValue, baseFunc.scopeName)
    }
    var idx: Int64 = 0
    while (idx < candidates.size) {
        let fd = candidates[idx]
        if ((let None <- BodyParamList(fd)) ||
            !IsLegalAccess(typeManager, curStructSymbol, fd, baseFunc, importManager: importManager)) {
            candidates.remove(at: idx)
        } else {
            idx++
        }
    }
    let filtered = FilterIncompatibleCandidatesForCall(typeManager, diag, ce, candidates)
    idx = 0
    while (idx < filtered.size) {
        if (FuncParamTysValid(filtered[idx])) {
            idx++
        } else {
            filtered.remove(at: idx)
        }
    }
    FilterShadowedFuncInPlace(typeManager, filtered)
    FilterExtendImplAbstractFunc(typeManager, filtered)
    return filtered
}

private func CalculateEnumCtorScopeLevel(ctx: ASTContext, ce: CallExpr, fd: FuncDecl): Int64 {
    if (fd.TestAttr(Attribute.IMPORTED)) {
        return 0
    }
    if (IsNode1ScopeVisibleForNode2(fd, ce)) {
        return Int64(fd.scopeLevel)
    }
    let callSymbol = ce.symbol ?? return 0
    let symbol = ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, callSymbol.scopeName) ?? return 0
    let extension = symbol.node.flatMap({ node => node as ExtendDecl }) ?? return 0
    let extended = extension.extendedType ?? return 0
    let outer = fd.outerDecl ?? return 0
    let decl = Ty.GetDeclPtrOfTy(extended.GetTy()) ?? return 0
    if (refEq(decl, outer)) { Int64(fd.scopeLevel) } else { 0 }
}

internal func GetOrderedCandidates(ctx: Option<ASTContext>, ce: CallExpr, candidates: ArrayList<FuncDecl>,
    fdScopeLevelMap: HashMap<Node, Int64>): ArrayList<FuncDecl> {
    let reExportAndCurrentPkgFuncTargets = ArrayList<FuncDecl>()
    let importedFuncTargets = ArrayList<FuncDecl>()
    for (funcDecl in candidates) {
        if (funcDecl.isReExportedOrRenamed) {
            reExportAndCurrentPkgFuncTargets.add(funcDecl)
        } else {
            importedFuncTargets.add(funcDecl)
        }
    }
    let scopeCal: (FuncDecl, Bool) -> Int64 = { fd: FuncDecl, reExport: Bool =>
        if (!fd.IsSamePackage(ce) && fd.TestAttr(Attribute.GLOBAL) &&
            ((let None <- fd.outerDecl) || fd.TestAttr(Attribute.ENUM_CONSTRUCTOR))) {
            return if (reExport) { 0 } else { -1 }
        }
        if (fd.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
            return CalculateEnumCtorScopeLevel(ctx ?? return 0, ce, fd)
        }
        return Int64(fd.scopeLevel)
    }
    let compare = { fd1: FuncDecl, fd2: FuncDecl, reExport: Bool =>
        let first = scopeCal(fd1, reExport)
        let second = scopeCal(fd2, reExport)
        fdScopeLevelMap[fd1] = first
        fdScopeLevelMap[fd2] = second
        if (first > second) {
            Ordering.LT
        } else if (first < second) {
            Ordering.GT
        } else if (fd1.begin.fileID < fd2.begin.fileID) {
            Ordering.LT
        } else if (fd1.begin.fileID > fd2.begin.fileID) {
            Ordering.GT
        } else if (fd1.begin < fd2.begin) {
            Ordering.LT
        } else if (fd2.begin < fd1.begin) {
            Ordering.GT
        } else {
            Ordering.EQ
        }
    }
    let reExportSize = reExportAndCurrentPkgFuncTargets.size
    sort(reExportAndCurrentPkgFuncTargets, by: { a, b => compare(a, b, true) }, stable: false)
    if (importedFuncTargets.size != 1) {
        sort(importedFuncTargets, by: { a, b => compare(a, b, false) }, stable: false)
    } else {
        fdScopeLevelMap[importedFuncTargets[0]] = if (importedFuncTargets[0].TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
            0
        } else {
            -1
        }
    }
    let orderedCandidates = ArrayList<FuncDecl>()
    var reExportIdx: Int64 = 0
    var importedIdx: Int64 = 0
    while (reExportIdx < reExportSize && importedIdx < importedFuncTargets.size) {
        let reExportFunc = reExportAndCurrentPkgFuncTargets[reExportIdx]
        let importedFunc = importedFuncTargets[importedIdx]
        if (!fdScopeLevelMap.contains(reExportFunc)) {
            fdScopeLevelMap[reExportFunc] = 0
        }
        if (!fdScopeLevelMap.contains(importedFunc)) {
            fdScopeLevelMap[importedFunc] = 0
        }
        if (fdScopeLevelMap[importedFunc] > fdScopeLevelMap[reExportFunc]) {
            orderedCandidates.add(importedFunc)
            importedIdx++
        } else {
            orderedCandidates.add(reExportFunc)
            reExportIdx++
        }
    }
    for (i in reExportIdx..reExportSize) { orderedCandidates.add(reExportAndCurrentPkgFuncTargets[i]) }
    for (i in importedIdx..importedFuncTargets.size) { orderedCandidates.add(importedFuncTargets[i]) }
    return orderedCandidates
}

private func CompareParamTys(typeManager: TypeManager, leftTys: ArrayList<Ty>, rightTys: ArrayList<Ty>): Bool {
    if (leftTys.size != rightTys.size) {
        return false
    }
    for (idx in 0..leftTys.size) {
        let left = leftTys[idx]
        let right = rightTys[idx]
        if (left.IsNumeric() && right.IsNumeric()) {
            if (CompareIntAndFloat(left, right) == ComparisonRes.GT) {
                return false
            }
        } else if (!typeManager.IsSubtype(left, right)) {
            return false
        }
    }
    return true
}

private func IsInterfaceFuncWithSameSignature(typeManager: TypeManager, left: FunctionMatchingUnit,
    right: FunctionMatchingUnit): Bool {
    let leftOuter = left.fd.outerDecl ?? return false
    let rightOuter = right.fd.outerDecl ?? return false
    if (leftOuter.astKind != ASTKind.INTERFACE_DECL || rightOuter.astKind != ASTKind.INTERFACE_DECL ||
        !left.fd.TestAttr(Attribute.ABSTRACT) || !right.fd.TestAttr(Attribute.ABSTRACT) ||
        !SameModalInputs(left.fd, right.fd)) {
        return false
    }
    if (let Some(leftTy) <- left.fd.GetTy()) {
        if (let Some(rightTy) <- right.fd.GetTy()) {
            return SameTy(typeManager.ApplySubstPack(leftTy, left.typeMapping),
                typeManager.ApplySubstPack(rightTy, right.typeMapping))
        }
    }
    return false
}

// A mode which only a subset of the arguments satisfies makes the left candidate no better.
private func HasWorseParameterMode(typeManager: TypeManager, left: FunctionMatchingUnit, right: FunctionMatchingUnit,
    ce: CallExpr): Bool {
    for (i in 0..left.tysInArgOrder.size) {
        let l = LocalParameterMode(left.fd, ModeArgumentIndex(left.fd, ce, i))
        let r = LocalParameterMode(right.fd, ModeArgumentIndex(right.fd, ce, i))
        if (!l.IsSubMode(r) && !typeManager.IsModalCopyType(left.tysInArgOrder[i])) { return true }
    }
    return false
}

private func HasWorseReceiverMode(typeManager: TypeManager, left: FuncDecl, right: FuncDecl, ce: CallExpr): Bool {
    let a = GetReceiverMode(left)
    let b = GetReceiverMode(right)
    if (a == b || !IsInstanceMember(left) || !IsInstanceMember(right)) { return false }
    if (IsModalCopyType(typeManager, left.outerDecl.flatMap({ d => d.GetTy() })) &&
        IsModalCopyType(typeManager, right.outerDecl.flatMap({ d => d.GetTy() }))) {
        return false
    }
    if (left.TestAttr(Attribute.CONSTRUCTOR) && right.TestAttr(Attribute.CONSTRUCTOR)) {
        // Only an exact match breaks a tie. For @local?, ordinary and @local! tie.
        let created = ce.modal.map({ m => m.local }) ?? (ce.expectedLocalMode ?? return false)
        return b == created
    }
    return !a.IsSubMode(b)
}

private func CompareFuncCandidates(typeManager: TypeManager, left: FunctionMatchingUnit, right: FunctionMatchingUnit,
    ce: CallExpr): Bool {
    if (!SameModalInputs(left.fd, right.fd) &&
        typeManager.IsFuncParameterTypesIdentical(left.tysInArgOrder, right.tysInArgOrder)) {
        return MoreSpecificModes(typeManager, left.fd, right.fd, ce)
    }
    if ((let Some(_) <- GetCurrentGeneric(right.fd, ce)) && right.tysInArgOrder.any({ ty => ty.HasGeneric() })) {
        let instCtxScope = InstCtxScope(typeManager)
        instCtxScope.SetRefDeclSimple(typeManager, right.fd, ce)
        let pack = LocTyArgSynArgPack()
        pack.tyVarsToSolve.add(all: GetTyVarsToSolve(typeManager.GetInstMapping()))
        pack.argTys.add(all: left.tysInArgOrder)
        pack.paramTys.add(all: right.tysInArgOrder)
        ProcessParamToArg(typeManager, pack)
        let synthesisResult = LocalTypeArgumentSynthesis(typeManager, pack, GCBlames()).SynthesizeTypeArguments()
        instCtxScope.Close()
        if (let None <- synthesisResult) { return false }
        for (pos in 0..left.tysInArgOrder.size) {
            let l = LocalParameterMode(left.fd, ModeArgumentIndex(left.fd, ce, pos))
            let r = LocalParameterMode(right.fd, ModeArgumentIndex(right.fd, ce, pos))
            if (!l.IsSubMode(r) && !typeManager.IsModalCopyType(left.tysInArgOrder[pos])) { return false }
            if (left.tysInArgOrder[pos].IsNumeric() && right.tysInArgOrder[pos].IsNumeric() &&
                CompareIntAndFloat(left.tysInArgOrder[pos], right.tysInArgOrder[pos]) == ComparisonRes.GT) {
                return false
            }
        }
        return !HasWorseReceiverMode(typeManager, left.fd, right.fd, ce)
    }
    if ((let Some(leftOuter) <- left.fd.outerDecl) && (let Some(rightOuter) <- right.fd.outerDecl) &&
        (let Some(leftTy) <- left.fd.GetTy()) && (let Some(rightTy) <- right.fd.GetTy()) &&
        leftTy.typeArgs.size == rightTy.typeArgs.size &&
        typeManager.IsFuncParameterTypesIdentical(left.tysInArgOrder, right.tysInArgOrder)) {
        let rightImplementable = rightOuter.astKind == ASTKind.INTERFACE_DECL || right.fd.TestAttr(Attribute.ABSTRACT)
        let leftImpl = leftOuter.astKind != ASTKind.INTERFACE_DECL && !left.fd.TestAttr(Attribute.ABSTRACT)
        return rightImplementable && leftImpl
    }
    return CompareParamTys(typeManager, left.tysInArgOrder, right.tysInArgOrder) &&
        !HasWorseParameterMode(typeManager, left, right, ce) &&
        !HasWorseReceiverMode(typeManager, left.fd, right.fd, ce)
}

private func GenerateTypeMappingBetweenFuncs(typeManager: TypeManager, src: FuncDecl, target: FuncDecl): MultiTypeSubst {
    let out = MultiTypeSubst()
    if (let Some(outer) <- src.outerDecl) {
        if (Ty.IsTyCorrect(outer.GetTy())) {
            MergeMultiTypeSubsts(out, typeManager.GenerateStructDeclTypeMapping(outer))
        }
    }
    if (target.TestAttr(Attribute.GENERIC) && src.TestAttr(Attribute.GENERIC)) {
        MergeTypeSubstToMultiTypeSubst(out, typeManager.GenerateGenericMappingFromGeneric(target, src))
    }
    return out
}

private func FilterOverridden(typeManager: TypeManager, candidates: ArrayList<FunctionMatchingUnit>,
    targetMark: ArrayList<Bool>): Unit {
    for (idx in 0..candidates.size) {
        let candidate = candidates[idx]
        let owner = candidate.fd.outerDecl ?? return;
        let instOuter = typeManager.ApplySubstPack(owner.GetTy() ?? return, candidate.typeMapping)
        if (!Ty.IsTyCorrect(instOuter)) { return }
        let declared = candidate.fd.GetTy() ?? return;
        let instFuncTy = typeManager.ApplySubstPack(declared, candidate.typeMapping)
        let generic = candidate.fd.funcBody.flatMap({ body => body.generic })
        for (otherIdx in 0..candidates.size) {
            if (idx == otherIdx) { continue }
            let other = candidates[otherIdx]
            let otherOwner = other.fd.outerDecl ?? continue
            let otherOuter = typeManager.ApplySubstPack(otherOwner.GetTy() ?? continue, other.typeMapping)
            if (!Ty.IsTyCorrect(otherOuter) || SameTy(instOuter, otherOuter)) { continue }
            let otherDeclared = other.fd.GetTy() ?? continue
            let otherFuncTy = typeManager.ApplySubstPack(otherDeclared, other.typeMapping)
            let otherGeneric = other.fd.funcBody.flatMap({ body => body.generic })
            let sameSig = SameTy(instFuncTy, otherFuncTy) && SameModalInputs(candidate.fd, other.fd) &&
                match ((generic, otherGeneric)) {
                    case (None, None) => true
                    case (Some(left), Some(right)) =>
                        let mapping = GenerateTypeMappingBetweenFuncs(typeManager, candidate.fd, other.fd)
                        let subFuncs = typeManager.GetInstantiatedTys(declared, mapping)
                        left.typeParameters.size == right.typeParameters.size && subFuncs.Contains(otherDeclared)
                    case _ => false
                }
            if (typeManager.IsSubtype(instOuter, otherOuter) && sameSig) {
                targetMark[otherIdx] = false
                break
            }
        }
    }
}

// Type checking selects an overload before the whole-body lifetime walk. Inspect the
// declared slot or a local initializer without changing the shared semantic data type.
public func CallSiteMode(typeManager: TypeManager, expr: Expr, receiver: ASTMode,
    seen: HashSet<Decl>): Option<ASTMode> {
    return CallSiteModeQuery(typeManager, receiver, seen).Evaluate(expr)
}

// One query observes one speculative typing state and one enclosing receiver.
// A result reached through a cycle can depend on which initializer is active.
private class CallSiteModeQuery {
    private let typeManager: TypeManager
    private let receiver: ASTMode
    private let seen: HashSet<Decl>
    private let initializers = HashMap<Decl, Option<ASTMode>>()
    private var cycleCount: Int64 = 0

    public init(typeManager: TypeManager, receiver: ASTMode, seen: HashSet<Decl>) {
        this.typeManager = typeManager
        this.receiver = receiver
        this.seen = seen
    }

    public func Evaluate(expr: Expr): Option<ASTMode> {
        if (let Some(array) <- (expr as ArrayLit)) {
            if (let Some(expected) <- array.expectedLocalMode) { return expected }
            return JoinKnownResultModes(typeManager, array.children, { e => Evaluate(e) })
        }
        if (let Some(tuple) <- (expr as TupleLit)) {
            return JoinKnownResultModes(typeManager, tuple.children, { e => Evaluate(e) })
        }
        if (let Some(paren) <- (expr as ParenExpr)) {
            if (let Some(inner) <- paren.expr) { return Evaluate(inner) }
        }
        if (let Some(block) <- (expr as Block)) {
            if ((let Some(last) <- block.GetLastExprOrDecl()) && (let Some(value) <- (last as Expr))) {
                return Evaluate(value)
            }
        }
        if (let Some(index) <- (expr as SubscriptExpr)) {
            if (index.isTupleAccess || index.IsVArrayAccess()) {
                if (let Some(base) <- index.baseExpr) { return Evaluate(base) }
            }
            if (let Some(lowered) <- index.desugarExpr) { return Evaluate(lowered) }
            if ((let Some(target) <- index.GetTarget()) && (let Some(fd) <- (target as FuncDecl)) &&
                (let Some(ty) <- fd.GetTy()) && (let Some(ft) <- (ty as FuncTy))) { return ft.retMode }
        }
        if (let Some(call) <- (expr as CallExpr)) {
            if (let Some(m) <- call.modal) { return m.local }
            if (let Some(fd) <- call.resolvedFunction) {
                if (fd.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
                    let args = ArrayList<Expr>()
                    for (arg in call.args) {
                        if (let Some(value) <- arg.expr) { args.add(value) }
                    }
                    return call.expectedLocalMode ?? JoinKnownResultModes(typeManager, args, { e => Evaluate(e) })
                }
                if (fd.TestAttr(Attribute.CONSTRUCTOR)) { return GetReceiverMode(fd) }
                if ((let Some(t) <- fd.GetTy()) && (let Some(ft) <- (t as FuncTy))) { return ft.retMode }
            } else if ((let Some(callee) <- call.baseFunc) && (let Some(t) <- callee.GetTy()) &&
                (let Some(ft) <- (t as FuncTy))) {
                // A call through a function-typed value has the result mode of that function type.
                return ft.retMode
            }
            if (let Some(lowered) <- call.desugarExpr) { return Evaluate(lowered) }
            return None
        }
        if (let Some(ma) <- (expr as MemberAccess)) {
            let target = ma.GetTarget() ?? return None;
            if (let Some(pd) <- (target as PropDecl)) { return PropertyMode(pd) }
            if (target is VarDecl && IsInstanceMember(target) && !HasLocalModifier(target, TokenKind.DEMODE)) {
                let base = ma.baseExpr ?? return None;
                return Evaluate(base)
            }
            return target.resolvedMode
        }
        if (let Some(ref) <- (expr as RefExpr)) {
            if (ref.isThis || ref.isSuper) { return receiver }
            let target = ref.GetTarget() ?? return None;
            if (let Some(pd) <- (target as PropDecl)) { return PropertyMode(pd) }
            if (let Some(vd) <- (target as VarDeclAbstract)) {
                if (IsInstanceMember(vd) && !HasLocalModifier(vd, TokenKind.DEMODE)) { return receiver }
                // A setter value without a written modal has the property mode bound by the collector.
                if (let Some(fp) <- (vd as FuncParam)) {
                    if (fp.isPropSetterValue && fp.resolvedMode != ASTMode.NOT &&
                        (let None <- fp.typeNode.flatMap({ node => node.modal }))) {
                        return fp.resolvedMode
                    }
                }
                if (vd.TestAttr(Attribute.GLOBAL) || vd.TestAttr(Attribute.STATIC)) { return Some(ASTMode.NOT) }
                if (let Some(t) <- vd.typeNode) {
                    if (let Some(modal) <- t.modal) { return Some(modal.local) }
                    return Some(t.resolvedMode)
                }
                if (let Some(initValue) <- vd.initializer) {
                    if (seen.contains(vd)) {
                        cycleCount++
                        return None
                    }
                    if (let Some(cached) <- initializers.get(vd)) { return cached }
                    seen.add(vd)
                    let before = cycleCount
                    let mode = Evaluate(initValue)
                    seen.remove(vd)
                    if (cycleCount == before) { initializers[vd] = mode }
                    return mode
                }
            }
            return target.resolvedMode
        }
        if (let Some(unary) <- (expr as UnaryExpr)) {
            if (let Some(lowered) <- unary.desugarExpr) { return Evaluate(lowered) }
            if (let Some(operand) <- unary.expr) { return Evaluate(operand) }
            return Some(unary.resolvedMode)
        }
        if (let Some(be) <- (expr as BinaryExpr)) {
            // `a ?? b` yields the content of `a`, or `b`. A right side that cannot complete normally
            // (throw/return, type Nothing) contributes no value, so the result has the mode of `a`.
            if (be.op == TokenKind.COALESCING) {
                let left = be.leftExpr ?? return None;
                let leftMode = Evaluate(left)
                let rightMode = if (let Some(right) <- be.rightExpr) {
                    if ((let Some(rt) <- right.GetTy()) && rt.IsNothing()) { leftMode } else { Evaluate(right) }
                } else { leftMode }
                // Either operand may be the result, so different modes join as for branches.
                if ((let Some(l) <- leftMode) && (let Some(r) <- rightMode)) {
                    return if (l == r) { l } else { ASTMode.HALF }
                }
                return None
            }
            // Any other operator produces a fresh result, not an operand alias: the generic tail
            // below (resolved mode, operator-call lowering, Copyable fallback) decides.
        }
        if (let Some(conv) <- (expr as TypeConvExpr)) {
            if (let Some(lowered) <- conv.desugarExpr) { return Evaluate(lowered) }
            if ((let Some(ty) <- conv.GetTy()) && typeManager.IsModalCopyType(ty)) {
                return Some(ASTMode.NOT)
            }
            if (let Some(operand) <- conv.expr) { return Evaluate(operand) }
            return Some(conv.resolvedMode)
        }
        if (let Some(isExpr) <- (expr as IsExpr)) {
            if (let Some(lowered) <- isExpr.desugarExpr) { return Evaluate(lowered) }
            return Some(ASTMode.NOT)
        }
        if (let Some(update) <- (expr as IncOrDecExpr)) {
            if (let Some(lowered) <- update.desugarExpr) { return Evaluate(lowered) }
            if (let Some(operand) <- update.expr) { return Evaluate(operand) }
            return Some(update.resolvedMode)
        }
        if (let Some(range) <- (expr as RangeExpr)) {
            if (let Some(lowered) <- range.desugarExpr) { return Evaluate(lowered) }
            return Some(range.resolvedMode)
        }
        if (let Some(lambda) <- (expr as LambdaExpr)) {
            if (let Some(lowered) <- lambda.desugarExpr) { return Evaluate(lowered) }
            return Some(lambda.resolvedMode)
        }
        if (expr is SpawnExpr) { return Some(ASTMode.NOT) }
        if (let Some(sync) <- (expr as SynchronizedExpr)) {
            // DesugarBeforeTypeCheck moves the body into the lowered block.
            if (let Some(lowered) <- sync.desugarExpr) { return Evaluate(lowered) }
            if (let Some(body) <- sync.body) { return Evaluate(body) }
            return Some(ASTMode.NOT)
        }
        if (let Some(array) <- (expr as ArrayExpr)) { return Some(array.resolvedMode) }
        // Use the same Copyable and Nothing rules as the lifetime walk. Region
        // origins are available only in that later pass.
        if (expr is IfExpr || expr is MatchExpr || expr is TryExpr) {
            let branches = ArrayList<Expr>()
            if (let Some(ie) <- (expr as IfExpr)) {
                branches.add(ie.thenBody ?? return None)
                // Without else the result is Unit.
                branches.add(ie.elseBody ?? return Some(ASTMode.NOT))
            } else if (let Some(me) <- (expr as MatchExpr)) {
                for (c in me.matchCases) { branches.add(c.exprOrDecls ?? return None) }
                for (c in me.matchCaseOthers) { branches.add(c.exprOrDecls ?? return None) }
            } else if (let Some(te) <- (expr as TryExpr)) {
                branches.add(te.tryBlock ?? return None)
                for (c in te.catchBlocks) { branches.add(c) }
                for (handler in te.handlers) {
                    if (let Some(block) <- handler.block) { branches.add(block) }
                }
            }
            if (!branches.isEmpty()) {
                return JoinKnownResultModes(typeManager, branches, { e => Evaluate(e) })
            }
        }
        // `x as T` is a view of x itself (socket_util.cj:77 `(socketAddress as IPSocketAddress) ?? return`).
        if (let Some(ae) <- (expr as AsExpr)) {
            if (let Some(inner) <- ae.leftExpr) { return Evaluate(inner) }
        }
        if (let Some(lit) <- (expr as LitConstExpr)) { return lit.expectedLocalMode ?? lit.resolvedMode }
        if (expr.resolvedMode != ASTMode.NOT) { return expr.resolvedMode }
        // Sugar lowered before or during type checking (a trailing closure, `|>`/`~>`, `quote(...)`,
        // `?.`) has the mode of its lowering: std.unittest entry_main.cj:48 `Framework.launch(...) { }`,
        // testmacro instrumentation.cj:690 `... |> collectHashSet`, macro_state.cj:23 `quote(@Attribute[)`.
        if (let Some(lowered) <- expr.desugarExpr) { return Evaluate(lowered) }
        if ((let Some(ty) <- expr.GetTy()) && typeManager.IsModalCopyType(ty)) {
            return Some(ASTMode.NOT)
        }
        return None
    }
}

private func ModeArgumentIndex(fd: FuncDecl, call: CallExpr, i: Int64): Int64 {
    if (i >= call.args.size) { return i }
    let name = GetArgName(fd, call.args[i])
    if (name.isEmpty()) { return i }
    let body = fd.funcBody ?? return i
    if (body.paramLists.isEmpty()) { return i }
    let params = body.paramLists[0].params
    for (index in 0..params.size) {
        if (params[index].identifier.Val() == name) { return index }
    }
    return i
}

internal func ReceiverAtCall(call: CallExpr, ctx: Option<ASTContext>): ASTMode {
    if (let Some(context) <- ctx) { return BoundMethodEnclosingMode(context, call.scopeName) }
    return ASTMode.NOT
}

private func IsModalCopyArgument(typeManager: TypeManager, value: Expr): Bool {
    match (value.GetTy()) {
        case Some(ty) => Ty.IsTyCorrect(ty) && typeManager.IsModalCopyType(ty)
        case None => false
    }
}

private func ReceiverModePermits(actual: Option<ASTMode>, required: ASTMode, isCopyReceiver: Bool): Bool {
    match (actual) {
        case Some(mode) => mode.IsSubMode(required) || isCopyReceiver
        case None => true
    }
}

internal func PermitsModalCall(typeManager: TypeManager, unit: FunctionMatchingUnit, call: CallExpr, receiver: ASTMode): Bool {
    let fd = unit.fd
    let base = call.baseFunc ?? return true;
    if (!fd.TestAttr(Attribute.CONSTRUCTOR) && !fd.TestAttr(Attribute.ENUM_CONSTRUCTOR) &&
        (let Some(mode) <- call.expectedLocalMode) && (let Some(ty) <- fd.GetTy()) &&
        (let Some(ft) <- (ty as FuncTy)) && !ft.retMode.IsSubMode(mode) &&
        !typeManager.IsModalCopyType(typeManager.ApplySubstPack(ft.retTy, unit.typeMapping))) {
        return false
    }
    if (fd.TestAttr(Attribute.CONSTRUCTOR) && !fd.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
        let copy = IsModalCopyType(typeManager, fd.outerDecl.flatMap({ d => d.GetTy() }))
        if (!copy) {
            let mode = GetReceiverMode(fd)
            if ((let Some(r) <- (base as RefExpr)) && (r.isThis || r.isSuper)) {
                if (receiver != mode) { return false }
            } else if (let Some(m) <- call.modal) {
                if (m.local != mode) { return false }
            } else if ((let Some(expected) <- call.expectedLocalMode) && !mode.IsSubMode(expected)) {
                return false
            }
        }
    } else if (IsInstanceMember(fd)) {
        var actual: Option<ASTMode> = Some(receiver)
        var receiverTy = fd.outerDecl.flatMap({ d => d.GetTy() })
        if ((let Some(ma) <- (base as MemberAccess)) && (let Some(obj) <- ma.baseExpr)) {
            actual = CallSiteMode(typeManager, obj, receiver, HashSet<Decl>())
            receiverTy = obj.GetTy()
        }
        if (!ReceiverModePermits(actual, GetReceiverMode(fd), IsModalCopyType(typeManager, receiverTy))) {
            return false
        }
    }
    for (i in 0..call.args.size) {
        if (let Some(value) <- call.args[i].expr) {
            // Candidate argument checking may have rolled back the speculative expression type.
            // Use the already matched, substituted parameter for Copyable conversions in that case.
            if (IsModalCopyArgument(typeManager, value) ||
                (i < unit.tysInArgOrder.size &&
                typeManager.IsModalCopyType(typeManager.ApplySubstPack(unit.tysInArgOrder[i], unit.typeMapping)))) {
                continue
            }
            let slot = LocalParameterMode(fd, ModeArgumentIndex(fd, call, i))
            let actual = if (i < unit.argumentModes.size && (let Some(mode) <- unit.argumentModes[i])) {
                Some(mode)
            } else {
                CallSiteMode(typeManager, value, receiver, HashSet<Decl>())
            }
            if ((let Some(m) <- actual) && !m.IsSubMode(slot)) { return false }
        }
    }
    return true
}

private func MoreSpecificModes(typeManager: TypeManager, left: FuncDecl, right: FuncDecl, ce: CallExpr): Bool {
    let a = GetReceiverMode(left)
    let b = GetReceiverMode(right)
    var better = false
    if (a != b) {
        if (left.TestAttr(Attribute.CONSTRUCTOR) && right.TestAttr(Attribute.CONSTRUCTOR)) {
            if (HasWorseReceiverMode(typeManager, left, right, ce)) { return false }
            better = HasWorseReceiverMode(typeManager, right, left, ce)
        } else {
            if (!a.IsSubMode(b)) { return false }
            better = true
        }
    }
    for (i in 0..ce.args.size) {
        let l = LocalParameterMode(left, ModeArgumentIndex(left, ce, i))
        let r = LocalParameterMode(right, ModeArgumentIndex(right, ce, i))
        if (!l.IsSubMode(r)) { return false }
        if (l != r) { better = true }
    }
    return better
}

// With no requested result mode, prefer an ordinary constructor receiver even
// when every viable overload accepts local arguments (TypeCheckCall.cpp:711-735).
private func FilterConstructorReceiverModes(call: CallExpr, candidates: ArrayList<FunctionMatchingUnit>,
    marks: ArrayList<Bool>): Unit {
    if ((let Some(_) <- call.modal) || (let Some(_) <- call.expectedLocalMode)) { return }
    for (i in 0..marks.size) {
        if (!marks[i] || !IsInstanceMember(candidates[i].fd) || GetReceiverMode(candidates[i].fd) != ASTMode.NOT) {
            continue
        }
        for (j in 0..marks.size) {
            let fd = candidates[j].fd
            if (marks[j] && IsInstanceMember(fd) && GetReceiverMode(fd) != ASTMode.NOT) { marks[j] = false }
        }
        return
    }
}

// Match the implicit or explicit receiver before comparing the ordinary parameter list.
// A Copyable argument does not make a less specific receiver as good as an exact one.
private func FilterReceiverModes(typeManager: TypeManager, call: CallExpr, enclosing: ASTMode,
    candidates: ArrayList<FunctionMatchingUnit>, marks: ArrayList<Bool>): Unit {
    let base = call.baseFunc ?? return;
    if (!(base is NameReferenceExpr)) { return }
    var actualMode: Option<ASTMode> = Some(enclosing)
    if ((let Some(member) <- (base as MemberAccess)) && (let Some(obj) <- member.baseExpr)) {
        actualMode = CallSiteMode(typeManager, obj, enclosing, HashSet<Decl>())
    }
    let actual = KnownReceiverMode(typeManager, actualMode)
    var exact = false
    var sub = false
    var hasNot = false
    for (i in 0..marks.size) {
        let fd = candidates[i].fd
        if (!marks[i] || !IsInstanceMember(fd) || fd.TestAttr(Attribute.CONSTRUCTOR)) { continue }
        let param = GetReceiverMode(fd)
        if (param == ASTMode.NOT) { hasNot = true }
        if (let Some(mode) <- actual) {
            if (mode == param) { exact = true }
            if (mode.IsSubMode(param)) { sub = true }
        }
    }
    // Every mode unifies with an undetermined receiver: prefer the ordinary one, as for bound methods.
    if (!exact && !sub) {
        if (!hasNot || (let Some(_) <- actual)) { return }
    }
    for (i in 0..marks.size) {
        let fd = candidates[i].fd
        if (!marks[i] || !IsInstanceMember(fd) || fd.TestAttr(Attribute.CONSTRUCTOR)) { continue }
        let param = GetReceiverMode(fd)
        let keep = match (actual) {
            case Some(mode) => if (exact) { mode == param } else { mode.IsSubMode(param) }
            case None => param == ASTMode.NOT
        }
        if (!keep) { marks[i] = false }
    }
}

private func HasAnyLocalInput(unit: FunctionMatchingUnit, call: CallExpr): Bool {
    if (GetReceiverMode(unit.fd) != ASTMode.NOT) { return true }
    for (i in 0..unit.tysInArgOrder.size) {
        if (LocalParameterMode(unit.fd, ModeArgumentIndex(unit.fd, call, i)) != ASTMode.NOT) { return true }
    }
    return false
}

// Equivalent data types with Copyable elements can tie even after ordinary generic comparison.
// Only a RawArray intrinsic may break such a tie on the mode of the first parameter.
private func CompareRawArrayIntrinsicModes(tm: TypeManager, left: FunctionMatchingUnit,
    right: FunctionMatchingUnit, call: CallExpr): Option<Bool> {
    let n = left.tysInArgOrder.size
    if (!left.fd.TestAttr(Attribute.INTRINSIC) || !right.fd.TestAttr(Attribute.INTRINSIC) ||
        n == 0 || n != right.tysInArgOrder.size || n != call.args.size) { return None }
    let arr = tm.ApplySubstPack(left.tysInArgOrder[0], left.typeMapping)
    if (!arr.IsArray() || arr.typeArgs.isEmpty() || !tm.IsModalCopyType(arr.typeArgs[0]) ||
        !SameTy(arr, tm.ApplySubstPack(right.tysInArgOrder[0], right.typeMapping))) { return None }
    let a = LocalParameterMode(left.fd, ModeArgumentIndex(left.fd, call, 0))
    let b = LocalParameterMode(right.fd, ModeArgumentIndex(right.fd, call, 0))
    if (a == b) { return None }
    for (i in 1..n) {
        let ty = tm.ApplySubstPack(left.tysInArgOrder[i], left.typeMapping)
        if (!SameTy(ty, tm.ApplySubstPack(right.tysInArgOrder[i], right.typeMapping))) { return None }
        if (LocalParameterMode(left.fd, ModeArgumentIndex(left.fd, call, i)) !=
            LocalParameterMode(right.fd, ModeArgumentIndex(right.fd, call, i)) && !tm.IsModalCopyType(ty)) { return None }
    }
    if (a.IsSubMode(b)) { return Some(true) }
    if (b.IsSubMode(a)) { return Some(false) }
    return None
}

// Substitute explicit type arguments only when the declarations match in both directions.
//     func f<T>(x: T): Unit where T <: Base {}
//     func f<T>(x: Base): Unit {}
//     f<Sub>(Sub())
// The call fixes T to Sub, so the first overload has the more specific parameter. Substituting before the declarations
// are compared would instead lose the preference for a concrete parameter over an identical instantiated one.
private func CompareExplicitParamTypes(typeManager: TypeManager, left: FunctionMatchingUnit,
    right: FunctionMatchingUnit): (Bool, Bool) {
    if (left.tysInArgOrder.size != right.tysInArgOrder.size) {
        return (true, true)
    }
    var leftToRight = true
    var rightToLeft = true
    for (i in 0..left.tysInArgOrder.size) {
        let leftTy = typeManager.ApplySubstPack(left.tysInArgOrder[i], left.typeMapping)
        let rightTy = typeManager.ApplySubstPack(right.tysInArgOrder[i], right.typeMapping)
        leftToRight = leftToRight && typeManager.IsSubtype(leftTy, rightTy)
        rightToLeft = rightToLeft && typeManager.IsSubtype(rightTy, leftTy)
    }
    return if (leftToRight == rightToLeft) { (true, true) } else { (leftToRight, rightToLeft) }
}

internal func ResolveOverload(typeManager: TypeManager, candidates: ArrayList<FunctionMatchingUnit>, ce: CallExpr,
    ctx: Option<ASTContext>): ArrayList<Int64> {
    let targetMark = ArrayList<Bool>()
    for (_ in candidates) {
        targetMark.add(true)
    }
    FilterOverridden(typeManager, candidates, targetMark)
    var differs = false
    for (i in 1..candidates.size) {
        if (!SameModalInputs(candidates[i].fd, candidates[0].fd)) { differs = true; break }
    }
    if (differs) {
        let receiver = ReceiverAtCall(ce, ctx)
        for (i in 0..candidates.size) {
            if (targetMark[i]) { targetMark[i] = PermitsModalCall(typeManager, candidates[i], ce, receiver) }
        }
        if (ce.callKind == CallKind.CALL_OBJECT_CREATION || ce.callKind == CallKind.CALL_STRUCT_CREATION) {
            FilterConstructorReceiverModes(ce, candidates, targetMark)
        } else {
            FilterReceiverModes(typeManager, ce, receiver, candidates, targetMark)
        }
    }
    let isCtorCall = ce.callKind == CallKind.CALL_OBJECT_CREATION || ce.callKind == CallKind.CALL_STRUCT_CREATION
    let hasExplicitTypeArgs = if (!isCtorCall && (let Some(base) <- ce.baseFunc) &&
        (let Some(args) <- GetSyntaxTypeArguments(base))) {
        !NeedFurtherInstantiation(args)
    } else {
        false
    }
    for (idx in 0..candidates.size) {
        if (!targetMark[idx]) {
            continue
        }
        for (otherIdx in (idx + 1)..candidates.size) {
            if (!targetMark[otherIdx]) {
                continue
            }
            var leftToRight = CompareFuncCandidates(typeManager, candidates[idx], candidates[otherIdx], ce)
            var rightToLeft = CompareFuncCandidates(typeManager, candidates[otherIdx], candidates[idx], ce)
            if (leftToRight && rightToLeft && hasExplicitTypeArgs) {
                (leftToRight, rightToLeft) = CompareExplicitParamTypes(typeManager, candidates[idx], candidates[otherIdx])
            }
            if (!leftToRight && !rightToLeft) {
                if (let Some(leftBetter) <- CompareRawArrayIntrinsicModes(typeManager, candidates[idx], candidates[otherIdx], ce)) {
                    leftToRight = leftBetter
                    rightToLeft = !leftBetter
                }
            }
            if (leftToRight && !rightToLeft) {
                targetMark[otherIdx] = false
            } else if (!leftToRight && rightToLeft) {
                targetMark[idx] = false
                break
            }
            if (IsInterfaceFuncWithSameSignature(typeManager, candidates[idx], candidates[otherIdx])) {
                targetMark[idx] = false
                break
            }
        }
    }
    var hasOrdinary = false
    for (i in 0..targetMark.size) {
        if (targetMark[i] && !HasAnyLocalInput(candidates[i], ce)) { hasOrdinary = true; break }
    }
    if (hasOrdinary) {
        for (i in 0..targetMark.size) {
            if (targetMark[i] && HasAnyLocalInput(candidates[i], ce)) { targetMark[i] = false }
        }
    }
    let out = ArrayList<Int64>()
    for (markIdx in 0..targetMark.size) {
        if (targetMark[markIdx]) {
            out.add(markIdx)
        }
    }
    return out
}

private func DiagUnableToInferReturnType(diag: BasicDiagnosticEngine, funcDecl: FuncDecl, expr: Expr): Unit {
    if (Ty.IsTyCorrect(funcDecl.GetTy())) {
        let builder = DiagnoseRefactor(
            diag,
            BasicDiagKindRefactor.sema_unable_to_infer_return_type,
            funcDecl,
            MakeRangeForDeclIdentifier(funcDecl))
        AddNote(builder, expr, MakeRange(expr.begin, expr.end), "with recursive usage from")
        builder.Emit()
    }
}

private func GetDeclOfThisType(ctx: ASTContext, expr: Expr): Option<Decl> {
    if (let Some(member) <- (expr as MemberAccess)) {
        let receiver = member.baseExpr ?? return None
        let cls = receiver.GetTy().flatMap({ ty => ty as ClassTy }) ?? return None
        return Some(cls.declPtr ?? return None)
    }
    let ref = (expr as RefExpr) ?? return None
    let target = ref.GetTarget() ?? return None
    if (let Some(variable) <- (target as VarDecl)) {
        let member = variable.initializer.flatMap({ initExpr => initExpr as MemberAccess }) ?? return None
        let receiver = member.baseExpr.flatMap({ base => base.GetTarget() }) ?? return None
        let cls = receiver.GetTy().flatMap({ ty => ty as ClassTy }) ?? return None
        return Some(cls.declPtr ?? return None)
    }
    let symbol = ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC, expr.scopeName) ?? return None
    let fn = symbol.node.flatMap({ node => node as FuncDecl }) ?? return None
    let body = fn.funcBody ?? return None
    Some(body.parentClassLike ?? return None)
}

private func FilterTypeMappings(typeManager: TypeManager, ctx: ASTContext, expr: Expr, fd: FuncDecl,
    typeMappings: ArrayList<MultiTypeSubst>): Unit {
    let genericParams = StaticToTyVars(GetAllGenericTys(expr, fd))
    for (curTyParam in genericParams) {
        var idx: Int64 = 0
        while (idx < typeMappings.size) {
            if ((let None <- typeMappings[idx].Get(curTyParam))) {
                typeMappings.remove(at: idx)
            } else {
                idx++
            }
        }
    }
    let tyVars = if (let Some(fdTy) <- fd.GetTy()) {
        GetAllGenericTys(fdTy)
    } else {
        ArrayList<GenericsTy>()
    }
    if (let Some(body) <- fd.funcBody) {
        if (let Some(generic) <- body.generic) {
            for (typeParam in generic.typeParameters) {
                if (let Some(paramTy) <- typeParam.GetTy()) {
                    if (let Some(genericTy) <- (paramTy as GenericsTy)) {
                        if (!TypeCheckCallGenericListContains(tyVars, genericTy)) {
                            tyVars.add(genericTy)
                        }
                    }
                }
            }
        }
    }
    if (IsFuncReturnThisType(fd)) {
        if (let Some(thisDecl) <- GetDeclOfThisType(ctx, expr)) {
            if (let Some(thisTy) <- thisDecl.GetTy()) {
                for (genericTy in GetAllGenericTys(thisTy)) {
                    if (!TypeCheckCallGenericListContains(tyVars, genericTy)) {
                        tyVars.add(genericTy)
                    }
                }
            }
        }
    } else if (let Some(memberAccess) <- (expr as MemberAccess)) {
        if (let Some(baseExpr) <- memberAccess.baseExpr) {
            if (let Some(outerDecl) <- fd.outerDecl) {
                let fdTyHasQuest = if (let Some(fdTy) <- fd.GetTy()) { fdTy.HasQuestTy() } else { false }
                if (IsGenericUpperBoundCall(memberAccess, fd) || fdTyHasQuest) {
                    if (let Some(outerTy) <- outerDecl.GetTy()) {
                        for (genericTy2 in GetAllGenericTys(outerTy)) {
                            if (!TypeCheckCallGenericListContains(tyVars, genericTy2)) {
                                tyVars.add(genericTy2)
                            }
                        }
                    }
                }
            }
            if (let Some(baseTarget) <- GetRealTarget(baseExpr.GetTarget())) {
                let isNameAccessNeedInfer = baseTarget.IsTypeDecl() && !HasSyntaxTypeArguments(baseExpr)
                if (isNameAccessNeedInfer) {
                    if (let Some(baseTy) <- baseTarget.GetTy()) {
                        for (genericTy3 in GetAllGenericTys(baseTy)) {
                            if (!TypeCheckCallGenericListContains(tyVars, genericTy3)) {
                                tyVars.add(genericTy3)
                            }
                        }
                    }
                }
            }
        }
    }
    for (mapIdx in 0..typeMappings.size) {
        typeMappings[mapIdx] = ReduceMultiTypeSubst(typeManager, tyVars, typeMappings[mapIdx])
    }
    if (typeMappings.isEmpty()) {
        typeMappings.add(MultiTypeSubst())
    }
}

internal func CollectValidFuncTys(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ctx: ASTContext,
    funcs: ArrayList<FuncDecl>, expr: Expr, targetTy!: Option<FuncTy> = None,
    declSynthesizer!: Option<CallDeclSynthesizer> = None): FuncTyPair {
    let pair = FuncTyPair()
    let filteredFuncs = FilterShadowedFunc(typeManager, funcs)
    let typeArgs = GetSyntaxTypeArguments(expr)
    try (ds = DiagSuppressor(diag)) {
        for (fd in filteredFuncs) {
            let fdTy = fd.GetTy() ?? TypeManager.GetInvalidTy()
            if (!Ty.IsTyCorrect(fdTy) || !fdTy.IsFunc()) {
                continue
            }
            let mts = SubstPack()
            if (let Some(generic) <- fd.GetGeneric()) {
                if ((let Some(args) <- typeArgs) && !args.isEmpty()) {
                    if (!CheckGenericDeclInstantiation(typeManager, diag, fd, args, expr)) {
                        continue
                    }
                    typeManager.PackMapping(mts, GenerateTypeMappingByTyArgs(args, generic))
                } else {
                    pair.genericIgnored = true
                    continue
                }
            }
            ReplaceTarget(expr, Some(fd))
            mts.Merge(GenerateGenericTypeMapping(typeManager, ctx, expr))
            let typeMappings = ArrayList<MultiTypeSubst>()
            typeMappings.add(typeManager.ZipSubstPack(mts))
            FilterTypeMappings(typeManager, ctx, expr, fd, typeMappings)
            let usedTys = TySet()
            usedTys.Add(fdTy)
            usedTys.AddAll(GetGenericParamsForDecl(fd))
            let resMappings = ExpandMultiTypeSubst(typeMappings[0], usedTys)
            let thisCd: Option<ClassDecl> = if (let Some(thisDecl) <- GetDeclOfThisType(ctx, expr)) {
                thisDecl as ClassDecl
            } else {
                None
            }
            let hasThisRet = if (let Some(classDecl) <- thisCd) {
                Ty.IsTyCorrect(classDecl.GetTy()) && IsFuncReturnThisType(fd)
            } else {
                false
            }
            let genericParams = GetAllGenericTys(expr, fd)
            for (mapping in resMappings) {
                if (!genericParams.isEmpty() && mapping.IsEmpty()) {
                    pair.genericIgnored = true
                    break
                }
                var instTy = typeManager.GetInstantiatedTy(fdTy, mapping)
                if (let Some(targetFuncTy) <- targetTy) {
                    if (let Some(instFuncTy) <- (instTy as FuncTy)) {
                        if (!typeManager.IsFuncParametersSubtype(instFuncTy, targetFuncTy)) {
                            continue
                        }
                    }
                }
                if (NeedSynOnUsed(fd)) {
                    if (let Some(synthesizer) <- declSynthesizer) {
                        if (synthesizer(fd)) {
                            let newFdTy = fd.GetTy() ?? TypeManager.GetInvalidTy()
                            if (!Ty.IsTyCorrect(newFdTy) || newFdTy.HasQuestTy()) {
                                if (let Some(diagValue) <- diag) {
                                    DiagUnableToInferReturnType(diagValue, fd, expr)
                                }
                                break
                            }
                        }
                    }
                }
                let latestFdTy = fd.GetTy() ?? TypeManager.GetInvalidTy()
                instTy = typeManager.GetInstantiatedTy(latestFdTy, mapping)
                if (!instTy.IsFunc()) {
                    continue
                }
                if (hasThisRet) {
                    if (let Some(classDecl2) <- thisCd) {
                        if (let Some(classTy) <- classDecl2.GetTy()) {
                            let realThisTy = typeManager.GetInstantiatedTy(classTy, mapping)
                            if (let Some(instFuncTy2) <- (instTy as FuncTy)) {
                                instTy = typeManager.GetFunctionTy(instFuncTy2.paramTys.toArray(), realThisTy,
                                    cfg: instFuncTy2.CopyConfig())
                            }
                        }
                    }
                }
                pair.candidates.add((fd, instTy, mapping))
            }
        }
    }
    return pair
}

public func ResolveTypeMappings(typeManager: TypeManager, typeMappings: ArrayList<SubstPack>,
    fd: FuncDecl): ArrayList<SubstPack> {
    let mappingSize = typeMappings.size
    let matchMark = Array<Bool>(mappingSize, repeat: true)
    let fdTy = fd.GetTy().getOrThrow()
    for (i in 0..mappingSize) {
        if (!matchMark[i]) { continue }
        for (j in (i + 1)..mappingSize) {
            if (!matchMark[j]) { continue }
            let left = (typeManager.ApplySubstPack(fdTy, typeMappings[i]) as FuncTy) ?? continue
            let right = (typeManager.ApplySubstPack(fdTy, typeMappings[j]) as FuncTy) ?? continue
            if (SameTy(left, right)) {
                matchMark[j] = false
                continue
            }
            let iToJ = CompareParamTys(typeManager, left.paramTys, right.paramTys)
            let jToI = CompareParamTys(typeManager, right.paramTys, left.paramTys)
            if (iToJ && !jToI) {
                matchMark[j] = false
            } else if (!iToJ && jToI) {
                matchMark[i] = false
                break
            }
        }
    }
    let resMappings = ArrayList<SubstPack>()
    for (i in 0..mappingSize) {
        if (matchMark[i]) { resMappings.add(typeMappings[i]) }
    }
    resMappings
}

public func DiagnoseForMultiMapping(diag: Option<BasicDiagnosticEngine>, ce: CallExpr, fd: FuncDecl,
    typeMappings: ArrayList<SubstPack>, resMappings: ArrayList<SubstPack>): Unit {
    let diagValue = diag ?? return;
    // An invalid argument already has a diagnostic.
    for (arg in ce.args) {
        if (let Some(expr) <- arg.expr) {
            if (let Some(argTy) <- expr.GetTy()) {
                if (argTy.IsInvalid()) {
                    return
                }
            }
        }
    }
    if (resMappings.isEmpty()) {
        DiagRef(diagValue, ce, BasicDiagKindRefactor.sema_parameters_and_arguments_mismatch)
    } else if (resMappings.size > typeMappings.size) {
        DiagRef(diagValue, ce, BasicDiagKindRefactor.sema_generic_ambiguous_method_match_in_upper_bounds, args: [fd.identifier.Val()])
    } else {
        DiagRef(diagValue, ce, BasicDiagKindRefactor.sema_ambiguous_arg_type)
    }
}
