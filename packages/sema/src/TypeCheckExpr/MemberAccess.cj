package cjcj::sema.TypeCheckExpr

import std.collection.*
import std.sort.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::sema.*

private func typeCheckExprGetCurInheritableDecl(ctx: ASTContext, scopeName: String,
    currentFuncBody: Option<FuncBody>): Option<InheritableDecl> {
    var scopeGateName = GetScopeGateName(scopeName)
    while (!scopeGateName.isEmpty()) {
        if (let Some(symbol) <- GetScopeGate(ctx, scopeGateName) && let Some(node) <- symbol.node &&
            let Some(decl) <- (node as InheritableDecl)) {
            return Some(decl)
        }
        scopeGateName = GetScopeGateName(scopeGateName)
    }
    if (let Some(funcBody) <- currentFuncBody) {
        if (let Some(funcDecl) <- funcBody.funcDecl && let Some(outer) <- funcDecl.outerDecl &&
            let Some(inheritable) <- (outer as InheritableDecl)) {
            return Some(inheritable)
        }
        if (let Some(classLike) <- funcBody.parentClassLike) {
            return Some(classLike)
        }
        if (let Some(structDecl) <- funcBody.parentStruct) {
            return Some(structDecl)
        }
        if (let Some(enumDecl) <- funcBody.parentEnum) {
            return Some(enumDecl)
        }
    }
    return None
}

extend TypeChecker {
    private func TryInitializeBaseSum(ctx: ASTContext, ma: MemberAccess, base: Expr): Unit {
        let typeVar = (base.GetTy().getOrThrow() as GenericsTy) ?? return ()
        if (!typeVar.IsPlaceholder()) {
            return
        }
        let sum = impl.typeManager.constraints.GetOrCreate(typeVar).sum
        if (sum.values.size != 1 || !sum.values[0].IsAny()) {
            return
        }
        let signature = if ((let Some(callOrPattern) <- ma.callOrPattern) &&
            (let Some(callExpr) <- (callOrPattern as CallExpr))) {
            let typeArgCount = ma.GetTypeArgumentsOrNone().map({ args => args.size }) ?? 0
            MemSig(ma.field.Val(), false, UInt64(callExpr.args.size), UInt64(typeArgCount))
        } else {
            MemSig(ma.field.Val(), true, 0u64, 0u64)
        }
        let candidates = HashSet<Decl>()
        for (candidate in ctx.Mem2Decls(signature)) {
            candidates.add(candidate)
        }
        let memSigs = ArrayList<MemSig>()
        memSigs.add(signature)
        TryEnforceCandidate(typeVar, candidates, impl.typeManager, memSigs: memSigs)
    }

    private func SelectMemberTarget(ctx: ASTContext, ma: MemberAccess, targets: ArrayList<Decl>): Unit {
        if (!FilterAndCheckTargetsOfNameAccess(requiredDiag, impl.typeManager,
            ctx, ma, targets, importManager: impl.importManager)) {
            return
        }
        let target = GetAccessibleDecl(impl.typeManager, ctx, ma, targets,
            importManager: impl.importManager) ?? targets[0]
        ReplaceTarget(ma, Some(target))
        AddFuncTargetsForMemberAccess(ma, targets)
    }

    private func CheckExtendField(ctx: ASTContext, ma: MemberAccess, base: Expr): Unit {
        ma.SetTy(TypeManager.GetInvalidTy())
        let targets = impl.ExtendFieldLookup(ctx, ma.curFile.getOrThrow(), base.GetTy(), ma.field.Val())
        SelectMemberTarget(ctx, ma, targets)
    }

    private func InferBuiltInStaticAccess(ctx: ASTContext, ma: MemberAccess, base: Expr, builtInDecl: BuiltInDecl): Unit {
        if (builtInDecl.IsType(BuiltInType.ARRAY)) {
            InferArrayStaticAccess(ctx, ma, base)
        } else if (builtInDecl.IsType(BuiltInType.POINTER) || builtInDecl.IsType(BuiltInType.CSTRING)) {
            CheckExtendField(ctx, ma, base)
        } else if (builtInDecl.IsType(BuiltInType.CFUNC)) {
            ma.SetTy(TypeManager.GetInvalidTy())
            DiagMemberAccessNotFound(requiredDiag, impl.typeManager, ma, impl.importManager)
        }
    }

    private func InferArrayStaticAccess(ctx: ASTContext, ma: MemberAccess, baseExpr: Expr): Unit {
        if (let Some(args) <- GetSyntaxTypeArguments(baseExpr) && !args.isEmpty()) {
            baseExpr.SetTy(impl.typeManager.GetArrayTy(args[0].GetTy().getOrThrow(), 1u64))
        } else {
            let builder = DiagnoseRefactor(requiredDiag, BasicDiagKindRefactor.sema_generic_type_without_type_argument, ma)
            builder.Emit()
            ma.SetTy(TypeManager.GetInvalidTy())
            return
        }
        let targets = impl.ExtendFieldLookup(ctx, ma.curFile.getOrThrow(), baseExpr.GetTy(), ma.field.Val())
        SelectMemberTarget(ctx, ma, targets)
    }

    private func GetUpperBoundTargets(ctx: ASTContext, ma: MemberAccess, baseExprTy: Ty,
        isStaticAccess: Bool): ArrayList<Decl> {
        let file = ma.curFile.getOrThrow()
        let isSetter = ma.TestAttr(Attribute.LEFT_VALUE)
        let info: Option<LookupInfo> = match (baseExprTy) {
            case _: EnumTy => Some(LookupInfo(file: Some(file)))
            case _: StructTy => Some(LookupInfo(file: Some(file), isSetter: isSetter))
            case _: ClassTy | _: InterfaceTy =>
                Some(LookupInfo(baseTy: Some(baseExprTy), file: Some(file), isSetter: isSetter))
            case _ => None
        }
        let targets = if (let Some(lookup) <- info) {
            let decl = Ty.GetDeclOfTy(baseExprTy).getOrThrow()
            impl.FieldLookup(ctx, Some(decl), ma.field.Val(), info: lookup)
        } else {
            impl.ExtendFieldLookup(ctx, file, Some(baseExprTy), ma.field.Val())
        }
        targets.removeIf({ target => target.TestAttr(Attribute.STATIC) != isStaticAccess })
        return targets
    }

    private func GetIdealTypeFuncTargetFromExtend(ctx: ASTContext, ma: MemberAccess,
        baseExprTy: Ty): Option<Decl> {
        let candidates = ArrayList<Decl>()
        let targetTys = ArrayList<Ty>()
        for (typeKind in GetIdealTypesByKind(baseExprTy.kind)) {
            let primitiveTy = TypeManager.GetPrimitiveTy(typeKind)
            for (target in impl.ExtendFieldLookup(ctx, ma.curFile.getOrThrow(), Some(primitiveTy), ma.field.Val())) {
                if (!target.TestAttr(Attribute.STATIC)) {
                    if (!candidates.contains(target)) {
                        candidates.add(target)
                    }
                    targetTys.add(primitiveTy)
                }
            }
        }
        if (candidates.size > 1) {
            let baseExpr = ma.baseExpr.getOrThrow()
            let _ = ReplaceIdealTy(impl.typeManager, baseExpr, diag: impl.diag)
            if (let Some(literalExpr) <- (baseExpr as LitConstExpr)) {
                InitializeLitConstValue(literalExpr)
            }
            var target: Option<Decl> = None
            try (diagSuppressor = DiagSuppressor(impl.diag)) {
                target = GetObjMemberAccessTarget(ctx, ma, baseExpr.GetTy().getOrThrow())
            }
            if (Ty.IsTyCorrect(baseExpr.GetTy()) && target.isNone()) {
                let typeStrings = ArrayList<String>()
                for (ty in targetTys) {
                    typeStrings.add(ty.String())
                }
                let builder = DiagnoseRefactor(requiredDiag,
                    BasicDiagKindRefactor.sema_ambiguous_match_primitive_extend, ma,
                    arguments: [ma.field.Val(), JoinStrings(typeStrings, " ")])
                builder.Emit()
            }
            return target
        } else if (candidates.size == 1) {
            ma.baseExpr.getOrThrow().SetTy(targetTys[targetTys.size - 1])
            ReplaceTarget(ma, Some(candidates[0]))
            if (candidates[0].astKind == ASTKind.FUNC_DECL && let Some(fd) <- (candidates[0] as FuncDecl)) {
                ma.targets.add(Some(fd))
            }
            return Some(candidates[0])
        }
        DiagMemberAccessNotFound(requiredDiag, impl.typeManager, ma, impl.importManager)
        return None
    }

    private func GetObjMemberAccessTarget(ctx: ASTContext, ma: MemberAccess, baseExprTy: Ty): Option<Decl> {
        let baseRef = GetThisOrSuper(ma.baseExpr)
        let outerDecl = typeCheckExprGetCurInheritableDecl(ctx, ma.scopeName, currentFuncBody)
        let isThisAccess = baseRef.map({ base => base.isThis }) ?? false
        let searchExtend = !isThisAccess ||
            (outerDecl.map({ decl => decl.astKind == ASTKind.EXTEND_DECL }) ?? true)
        let file = ma.curFile.getOrThrow()
        if (let Some(classTy) <- (baseExprTy as ClassTy)) {
            let info = LookupInfo(baseTy: Some(classTy), file: Some(file), lookupInherit: true,
                lookupExtend: searchExtend, isSetter: ma.TestAttr(Attribute.LEFT_VALUE))
            let decl: Decl = classTy.declPtr.getOrThrow()
            let targets = impl.FieldLookup(ctx, Some(decl), ma.field.Val(), info: info)
            return TypeCheckReferenceFilterAndGetTargetsOfObjAccess(requiredDiag, impl.typeManager,
                ctx, ma, targets, importManager: impl.importManager)
        }
        if (let Some(interfaceTy) <- (baseExprTy as InterfaceTy)) {
            let decl: Decl = interfaceTy.declPtr.getOrThrow()
            let targets = impl.FieldLookup(ctx, Some(decl), ma.field.Val(),
                info: LookupInfo(baseTy: Some(interfaceTy), file: Some(file),
                    isSetter: ma.TestAttr(Attribute.LEFT_VALUE)))
            return TypeCheckReferenceFilterAndGetTargetsOfObjAccess(requiredDiag, impl.typeManager,
                ctx, ma, targets, importManager: impl.importManager)
        }
        if (let Some(structTy) <- (baseExprTy as StructTy)) {
            let decl: Decl = structTy.declPtr.getOrThrow()
            let targets = impl.FieldLookup(ctx, Some(decl), ma.field.Val(),
                info: LookupInfo(file: Some(file), lookupExtend: searchExtend,
                    isSetter: ma.TestAttr(Attribute.LEFT_VALUE)))
            return TypeCheckReferenceFilterAndGetTargetsOfObjAccess(requiredDiag, impl.typeManager,
                ctx, ma, targets, importManager: impl.importManager)
        }
        if (let Some(enumTy) <- (baseExprTy as EnumTy)) {
            let decl: Decl = enumTy.declPtr.getOrThrow()
            let targets = impl.FieldLookup(ctx, Some(decl), ma.field.Val(),
                info: LookupInfo(file: Some(file), lookupExtend: searchExtend))
            return TypeCheckReferenceFilterAndGetTargetsOfObjAccess(requiredDiag, impl.typeManager,
                ctx, ma, targets, importManager: impl.importManager)
        }
        if (let Some(arrayTy) <- (baseExprTy as ArrayTy)) {
            let targets = impl.ExtendFieldLookup(ctx, file, Some(arrayTy), ma.field.Val())
            return TypeCheckReferenceFilterAndGetTargetsOfObjAccess(requiredDiag, impl.typeManager,
                ctx, ma, targets, importManager: impl.importManager)
        }
        if (let Some(varrayTy) <- (baseExprTy as VArrayTy)) {
            if (ma.field.Val() == "size") {
                let sizeTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
                ma.SetTy(sizeTy)
                let literalExpr = CreateLitConstExpr(LitConstKind.INTEGER, varrayTy.size.toString(), sizeTy)
                ma.desugarExpr = literalExpr
                literalExpr.SetTy(sizeTy)
            } else {
                DiagMemberAccessNotFound(
                    requiredDiag, impl.typeManager, ma, impl.importManager)
            }
            return None
        }
        if (let Some(pointerTy) <- (baseExprTy as PointerTy)) {
            let targets = impl.ExtendFieldLookup(ctx, file, Some(pointerTy), ma.field.Val())
            return TypeCheckReferenceFilterAndGetTargetsOfObjAccess(requiredDiag, impl.typeManager,
                ctx, ma, targets, importManager: impl.importManager)
        }
        if (let Some(genericsTy) <- (baseExprTy as GenericsTy)) {
            if (genericsTy.isPlaceholder) {
                let maybeSolution = impl.typeManager.TryGreedySubst(genericsTy)
                if (!maybeSolution.IsPlaceholder()) {
                    ma.baseExpr.getOrThrow().SetTy(maybeSolution)
                    return GetObjMemberAccessTarget(ctx, ma, maybeSolution)
                }
                impl.typeManager.RequireOwnedBodyPlaceholder(genericsTy)
                let constraint = impl.typeManager.constraints.GetOrCreate(genericsTy)
                genericsTy.upperBounds.clear()
                for (upperBound in constraint.ubs.values) {
                    genericsTy.upperBounds.add(upperBound)
                }
                for (sumTy in constraint.sum.values) {
                    if (!genericsTy.upperBounds.contains(sumTy)) {
                        genericsTy.upperBounds.add(sumTy)
                    }
                }
            }
            return GetMemberAccessExposedTarget(ctx, ma, genericsTy, false)
        }
        if (baseExprTy.IsIdeal()) {
            return GetIdealTypeFuncTargetFromExtend(ctx, ma, baseExprTy)
        }
        let targets = impl.ExtendFieldLookup(ctx, file, Some(baseExprTy), ma.field.Val())
        return TypeCheckReferenceFilterAndGetTargetsOfObjAccess(requiredDiag, impl.typeManager,
            ctx, ma, targets, importManager: impl.importManager)
    }

    private func CheckUpperBoundTargetsCaseFuncCall(ctx: ASTContext, ma: MemberAccess,
        allTargets: ArrayList<(Ty, ArrayList<Decl>)>): Option<Decl> {
        ma.ClearTargets()
        ma.ClearFoundUpperBoundMap()
        let funcKinds = ArrayList<ASTKind>()
        funcKinds.add(ASTKind.FUNC_DECL)
        for (entry in GetUpperBoundTargetsWithGivenKind(allTargets, funcKinds)) {
            ma.foundUpperBoundMap.add(entry)
        }
        let base = ma.baseExpr.getOrThrow()
        let functionTargets = if (base.GetTy().getOrThrow().IsPlaceholder()) {
            MergeFuncTargetsInSum(impl.typeManager, ma)
        } else {
            MergeFuncTargetsInUpperBounds(impl.typeManager, ma)
        }
        sort(functionTargets, by: { left: Decl, right: Decl =>
            if (CompNodeByPos(left, right)) { Ordering.LT } else if (CompNodeByPos(right, left)) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        })
        if (base.GetTarget().map({ d => d.astKind == ASTKind.GENERIC_PARAM_DECL }) ?? false) {
            let _ = FilterAndCheckTargetsOfNameAccess(requiredDiag, impl.typeManager,
                ctx, ma, functionTargets, importManager: impl.importManager)
        } else {
            let selected = TypeCheckReferenceFilterAndGetTargetsOfObjAccess(requiredDiag, impl.typeManager,
                ctx, ma, functionTargets, importManager: impl.importManager)
            // For an inferred bound reference the object lookup already chose the
            // declaration. Keep its upper bound instead of reverting to lookup order.
            if (ma.callOrPattern.isNone() && !ctx.HasTargetTy(ma) && !ma.isInFlowExpr) {
                if (let Some(fd) <- selected) {
                    ma.ClearTargets()
                    ma.targets.add(fd as FuncDecl)
                    if (let Some(upperBoundEntries) <- ma.GetFoundUpperBoundMapOrNone()) {
                        for ((candidate, bounds) in upperBoundEntries) {
                            if (candidate == fd) { ma.matchedParentTy = Some(bounds[0]); break }
                        }
                    }
                }
                return selected
            }
        }
        if (functionTargets.isEmpty()) {
            return None
        }
        for (target in functionTargets) {
            let fd = (target as FuncDecl) ?? throw NoneValueException("Expected an upper-bound function")
            ma.targets.add(Some(fd))
        }
        if (let Some(upperBoundEntries) <- ma.GetFoundUpperBoundMapOrNone()) {
            for ((target, upperBounds) in upperBoundEntries) {
                if (target == functionTargets[0]) {
                    ma.matchedParentTy = Some(upperBounds[0])
                    break
                }
            }
        }
        return Some(functionTargets[0])
    }

    private func FilterSumUpperbound(ctx: ASTContext, ma: MemberAccess, typeVar: GenericsTy,
        targets: ArrayList<Decl>, allTargets: ArrayList<(Ty, ArrayList<Decl>)>): Unit {
        var targetTy = ctx.targetTypeMap.get(ma)
        if (let Some(target) <- targetTy) {
            if (target.HasQuestTy()) {
                targetTy = None
            }
        }
        if (let Some(expectedTy) <- targetTy) {
            // For repeated declarations, the last upper bound wins.
            let declToUpperBound = HashMap<Decl, Ty>()
            for ((upperBound, decls) in allTargets) {
                for (decl in decls) {
                    declToUpperBound[decl] = upperBound
                }
            }
            let filteredTargets = ArrayList<Decl>()
            var validTy: Option<Ty> = None
            for (decl in targets) {
                let outer = if (let Some(owner) <- decl.outerDecl) { owner } else {
                    filteredTargets.add(decl)
                    continue
                }
                let upperBound = declToUpperBound.get(decl).getOrThrow()
                if (impl.typeManager.constraints.GetOrCreate(typeVar).ubs.values.contains(upperBound)) {
                    filteredTargets.add(decl)
                    continue
                }
                let instCtx = InstCtxScope(impl.typeManager)
                instCtx.SetRefDecl(outer, upperBound)
                let instantiatedTy = impl.typeManager.InstOf(decl.GetTy().getOrThrow())
                if (impl.typeManager.IsSubtype(instantiatedTy, expectedTy)) {
                    if (let Some(previousTy) <- validTy) {
                        if (!(instantiatedTy == previousTy)) {
                            instCtx.Close()
                            return
                        }
                    }
                    filteredTargets.add(decl)
                    validTy = Some(instantiatedTy)
                }
                instCtx.Close()
            }
            targets.clear()
            for (target in filteredTargets) {
                targets.add(target)
            }
        }
        if (targets.size == 1 && !impl.FilterSumUpperbound(ma, typeVar, targets[0])) {
            ma.SetTy(TypeManager.GetInvalidTy())
            DiagMismatchedTypesWithFoundTy(requiredDiag, ma,
                targetTy.getOrThrow(), ma.GetTy().getOrThrow())
        }
    }

    private func CheckUpperBoundTargetsCaseOthers(ctx: ASTContext, ma: MemberAccess,
        allTargets: ArrayList<(Ty, ArrayList<Decl>)>): Option<Decl> {
        ma.ClearFoundUpperBoundMap()
        let otherKinds = ArrayList<ASTKind>()
        otherKinds.add(ASTKind.VAR_DECL)
        otherKinds.add(ASTKind.PROP_DECL)
        for (entry in GetUpperBoundTargetsWithGivenKind(allTargets, otherKinds)) {
            ma.foundUpperBoundMap.add(entry)
        }
        let upperDecls = ArrayList<Decl>()
        if (let Some(upperBoundEntries) <- ma.GetFoundUpperBoundMapOrNone()) {
            for ((decl, _) in upperBoundEntries) {
                upperDecls.add(decl)
            }
        }
        sort(upperDecls, by: { left: Decl, right: Decl =>
            if (CompNodeByPos(left, right)) { Ordering.LT } else if (CompNodeByPos(right, left)) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        })
        // Compare properties across all bounds before merging declarations with the same data type.
        if (!TypeCheckReferenceFilterPropertyReceivers(requiredDiag, impl.typeManager, ctx, ma, upperDecls)) {
            return None
        }
        let tempTargets = ArrayList<Decl>()
        for (decl in upperDecls) {
            var found: Option<Int64> = None
            for (idx in 0..tempTargets.size) {
                if (impl.typeManager.IsTyEqual(tempTargets[idx].GetTy().getOrThrow(), decl.GetTy().getOrThrow())) {
                    found = Some(idx)
                    break
                }
            }
            if (let Some(foundIdx) <- found) {
                if (IsCloserToImpl(tempTargets[foundIdx], decl)) {
                    tempTargets[foundIdx] = decl
                }
            } else {
                tempTargets.add(decl)
            }
        }
        let baseTy = ma.baseExpr.flatMap({ expr => expr.GetTy() }).getOrThrow()
        if (let Some(typeVar) <- (baseTy as GenericsTy) && typeVar.isPlaceholder) {
            FilterSumUpperbound(ctx, ma, typeVar, tempTargets, allTargets)
        }
        if (tempTargets.isEmpty()) {
            let builder = DiagnoseRefactor(requiredDiag, BasicDiagKindRefactor.sema_generic_no_member_match_in_upper_bounds, ma, ma.field.Begin())
            builder.Emit()
            return None
        }
        if (tempTargets.size == 1) {
            if (let Some(upperBoundEntries) <- ma.GetFoundUpperBoundMapOrNone()) {
                for ((decl, upperBounds) in upperBoundEntries) {
                    if (decl == tempTargets[0]) {
                        ma.matchedParentTy = Some(upperBounds[0])
                        return Some(tempTargets[0])
                    }
                }
            }
        }
        let candidates = ArrayList<Decl>()
        for (target in tempTargets) {
            candidates.add(target)
        }
        sort(candidates, by: { left: Decl, right: Decl =>
            if (CompNodeByPos(left, right)) { Ordering.LT } else if (CompNodeByPos(right, left)) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        })
        DiagAmbiguousUpperBoundTargets(requiredDiag, ma, candidates)
        return None
    }

    private func GetMemberAccessExposedTarget(ctx: ASTContext, ma: MemberAccess, genericsTy: GenericsTy,
        isStaticAccess: Bool): Option<Decl> {
        ma.isExposedAccess = true
        if (!genericsTy.isUpperBoundLegal) {
            return None
        }
        let allTargets = ArrayList<(Ty, ArrayList<Decl>)>()
        for (upperBound in genericsTy.upperBounds) {
            if (!Ty.IsTyCorrect(upperBound)) {
                continue
            }
            let targets = GetUpperBoundTargets(ctx, ma, upperBound, isStaticAccess)
            if (!targets.isEmpty()) {
                allTargets.add((upperBound, targets))
            }
        }
        if (allTargets.isEmpty()) {
            if (isStaticAccess) {
                DiagForGenericParamMemberNotFound(requiredDiag, ma, genericsTy.decl.getOrThrow())
            } else {
                DiagMemberAccessNotFound(
                    requiredDiag, impl.typeManager, ma, impl.importManager)
            }
            return None
        }
        let kind = GetTargetsSameASTKind(allTargets)
        if (kind == ASTKind.INVALID_DECL) {
            let candidates = ArrayList<Decl>()
            for ((_, targets) in allTargets) {
                for (target in targets) {
                    if (!candidates.contains(target)) {
                        candidates.add(target)
                    }
                }
            }
            sort(candidates, by: { left: Decl, right: Decl =>
                if (CompNodeByPos(left, right)) { Ordering.LT } else if (CompNodeByPos(right, left)) {
                    Ordering.GT
                } else {
                    Ordering.EQ
                }
            })
            DiagAmbiguousUpperBoundTargets(requiredDiag, ma, candidates)
            return None
        }
        return if (kind == ASTKind.FUNC_DECL) {
            CheckUpperBoundTargetsCaseFuncCall(ctx, ma, allTargets)
        } else {
            CheckUpperBoundTargetsCaseOthers(ctx, ma, allTargets)
        }
    }

    private func DiagPackageMemberNotFound(ma: MemberAccess, packageDecl: PackageDecl): Unit {
        let memberRange = if (ma.field.ZeroPos()) { MakeRange(ma.begin, ma.end) } else {
            MakeRange(ma.field.Begin(), ma.field.End())
        }
        let decls = requiredImports.GetPackageMembersByName(
            packageDecl.srcPackage, ma.field.Val())
        let builder = if (decls.isEmpty()) {
            DiagnoseRefactor(requiredDiag, BasicDiagKindRefactor.sema_not_member_of, ma, memberRange,
                arguments: [ma.field.Val(), "package", packageDecl.identifier.Val()])
        } else {
            DiagnoseRefactor(requiredDiag, BasicDiagKindRefactor.sema_member_not_imported, ma, memberRange,
                arguments: [packageDecl.identifier.Val() + "." + ma.field.Val()])
        }
        builder.Emit()
    }

    private func InferStaticAccess(ctx: ASTContext, ma: MemberAccess, baseExpr: Expr, targetOfBaseExpr: Decl): Unit {
        ma.SetTy(TypeManager.GetInvalidTy())
        if (targetOfBaseExpr.astKind == ASTKind.GENERIC_PARAM_DECL) {
            let genericTy = (baseExpr.GetTy().getOrThrow() as GenericsTy) ?? return ()
            if (let Some(selected) <- GetMemberAccessExposedTarget(ctx, ma, genericTy, true)) {
                ReplaceTarget(ma, Some(selected))
            }
            return
        }
        let targets = ArrayList<Decl>()
        targets.add(all: impl.FieldLookup(ctx, Some(targetOfBaseExpr), ma.field.Val(),
            info: LookupInfo(baseTy: baseExpr.GetTy(), file: ma.curFile, lookupInherit: true,
                lookupExtend: true, isSetter: ma.TestAttr(Attribute.LEFT_VALUE))))
        let hadTargets = !targets.isEmpty()
        if (targetOfBaseExpr.astKind == ASTKind.PACKAGE_DECL && !ma.TestAttr(Attribute.MACRO_INVOKE_BODY)) {
            targets.removeIf({ target => target.TestAttr(Attribute.MACRO_FUNC) })
        }
        if (!targets.isEmpty()) {
            SelectMemberTarget(ctx, ma, targets)
        } else if (hadTargets) {
            // All matches were macros hidden outside macro invocation bodies.
            requiredDiag.DiagnoseRefactor(BasicDiagKindRefactor.sema_undeclared_identifier,
                MakeRange(ma.field.Begin(), ma.field.End()), arguments: [ma.field.Val()]).Emit()
        } else if (targetOfBaseExpr.astKind == ASTKind.PACKAGE_DECL &&
            let Some(pkg) <- (targetOfBaseExpr as PackageDecl)) {
            DiagPackageMemberNotFound(ma, pkg)
        } else {
            DiagMemberAccessNotFound(requiredDiag, impl.typeManager, ma, impl.importManager)
        }
    }

    private func InferInstanceAccess(ctx: ASTContext, ma: MemberAccess): Unit {
        let baseExpr = ma.baseExpr ?? return ()
        if (Ty.IsInitialTy(baseExpr.GetTy())) {
            return
        }
        ma.SetTy(TypeManager.GetInvalidTy())
        let target = GetObjMemberAccessTarget(ctx, ma, baseExpr.GetTy().getOrThrow())
        if (let None <- target) {
            return
        }
        ReplaceTarget(ma, target)
    }

    private func GetBaseDeclInMemberAccess(ctx: ASTContext, ma: MemberAccess): Option<Decl> {
        let baseExpr = ma.baseExpr ?? return None
        let _ = SynthesizeWithNegCache(ctx, SynPos.EXPR_ARG, baseExpr)
        let inner = UnwrapParenExpr(baseExpr)
        return GetRealTarget(inner, inner.GetTarget())
    }

    private func IsAllFuncDecl(results: ArrayList<Option<FuncDecl>>): Bool {
        for (target in results) {
            if (let Some(value) <- target) {
                if (value.astKind != ASTKind.FUNC_DECL && value.astKind != ASTKind.MACRO_DECL) {
                    return false
                }
            }
        }
        return true
    }

    internal func InferMemberAccess(ctx: ASTContext, ma: MemberAccess): Unit {
        if (ma.target.isSome() && Ty.IsTyCorrect(ma.GetTy())) {
            return
        }
        var isWellTyped = true
        if (let Some(typeArguments) <- ma.GetTypeArgumentsOrNone()) {
            for (typeArgument in typeArguments) {
                isWellTyped = Ty.IsTyCorrect(GetTyFromASTType(impl.typeManager, ctx, typeArgument)) && isWellTyped
            }
        }
        let baseExpr = if (isWellTyped && let Some(base) <- ma.baseExpr) {
            base
        } else {
            ma.SetTy(TypeManager.GetInvalidTy())
            return
        }
        SetReceiverIsNotAlone(baseExpr)
        if (baseExpr is ParenExpr && let Some(ref) <- (UnwrapParenExpr(baseExpr) as RefExpr) &&
            let Some(pkg) <- ref.GetTarget() && pkg.astKind == ASTKind.PACKAGE_DECL) {
            DiagnoseRefactor(requiredDiag, BasicDiagKindRefactor.sema_cannot_ref_to_pkg_name, ref).Emit()
            ma.SetTy(TypeManager.GetInvalidTy())
            return
        }
        let targetOfBase = GetBaseDeclInMemberAccess(ctx, ma)
        if (IsExternValue(baseExpr) && ma.field.Val() != "&&" && ma.field.Val() != "||") {
            let ty = baseExpr.GetTy().getOrThrow()
            let diag = requiredDiag
            ma.SetTy(if (CheckExternMember(diag, ma) && CheckExternRuntime(diag, ma, ty)) {
                ty
            } else { TypeManager.GetInvalidTy() })
            return
        }
        TryInitializeBaseSum(ctx, ma, baseExpr)
        let isPrimitiveTypeAlias = if (let Some(baseTarget) <- targetOfBase) {
            baseTarget.astKind == ASTKind.TYPE_ALIAS_DECL &&
                (baseExpr.GetTy().map({ ty => ty.IsPrimitive() }) ?? false)
        } else {
            false
        }
        if (let Some(decl) <- targetOfBase && decl.IsBuiltIn() && let Some(builtin) <- (decl as BuiltInDecl)) {
            InferBuiltInStaticAccess(ctx, ma, baseExpr, builtin)
        } else if (baseExpr.astKind == ASTKind.PRIMITIVE_TYPE_EXPR || isPrimitiveTypeAlias) {
            CheckExtendField(ctx, ma, baseExpr)
        } else if (let Some(decl) <- targetOfBase && !IsThisOrSuper(baseExpr) &&
            (decl.IsTypeDecl() || decl.astKind == ASTKind.PACKAGE_DECL)) {
            InferStaticAccess(ctx, ma, baseExpr, decl)
        } else if (targetOfBase.isNone() && Ty.IsInitialTy(baseExpr.GetTy()) &&
            (ma.isAlone || ma.callOrPattern.isSome())) {
            let memberRange = if (ma.field.ZeroPos()) { MakeRange(ma.begin, ma.end) } else {
                MakeRange(ma.field.Begin(), ma.field.End())
            }
            let builder = DiagnoseRefactor(requiredDiag,
                BasicDiagKindRefactor.sema_undeclared_identifier, ma, memberRange, arguments: [ma.field.Val()])
            builder.Emit()
        } else {
            InferInstanceAccess(ctx, ma)
        }
        let target = ma.target ?? return ()
        if ((ma.callOrPattern.isSome() || ctx.HasTargetTy(ma)) &&
            (let Some(targets) <- ma.GetTargetsOrNone()) && targets.size > 1 && IsAllFuncDecl(targets)) {
            ma.SetTy(TypeManager.GetQuestTy())
            return
        }
        if (!SynTargetOnUsed(ctx, ma, target)) {
            ma.SetTy(TypeManager.GetInvalidTy())
            return
        }
        ma.SetTy(impl.typeManager.SubstituteTypeAliasInTy(target.GetTy().getOrThrow()))
        if (!target.IsFunc() || ma.isAlone) {
            InstantiateReferenceType(ctx, ma)
        }
    }
}
