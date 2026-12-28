package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::sema.Interop.CheckArkTSWriteOnlyUsage
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticBuilder as BasicDiagnosticBuilder
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.Range as BasicRange
import cjcj::macro_pkg.TestEntryConstructor
import cjcj::modules.GetPackageRelation as ModulesGetPackageRelation
import cjcj::modules.PackageRelation as ModulesPackageRelation
import cjcj::modules.SemaImportManager

private func TypeCheckReferenceRange(node: Node): BasicRange {
    var rangeEnd = node.end
    if (node.begin.fileID != node.end.fileID) {
        rangeEnd = node.begin + 1
    }
    return MakeRange(node.begin, rangeEnd)
}

private func TypeCheckReferenceFieldRange(ma: MemberAccess): BasicRange {
    let beginPos = ma.field.Begin()
    if (!beginPos.IsZero()) {
        let endPos = ma.field.End()
        if (!endPos.IsZero()) {
            return MakeRange(beginPos, endPos)
        }
    }
    return TypeCheckReferenceRange(ma)
}

private func TypeCheckReferenceAllFuncDecl(values: ArrayList<Option<Decl>>): Bool {
    if (values.isEmpty()) {
        return false
    }
    for (value in values) {
        if (!(value.map({ decl => decl is FuncDecl && decl.IsFunc() }) ?? false)) {
            return false
        }
    }
    return true
}

private func TypeCheckReferenceAllMemberDecl(values: ArrayList<Decl>): Bool {
    if (values.isEmpty()) {
        return false
    }
    for (value in values) {
        if (!value.IsMemberDecl()) {
            return false
        }
    }
    return true
}

private func TypeCheckReferenceFuncScopeLevel(funcDecl: FuncDecl): Int64 {
    if (funcDecl.TestAttr(Attribute.IMPORTED) && funcDecl.TestAttr(Attribute.GLOBAL)) {
        return -1
    }
    if (funcDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
        return 0
    }
    return Int64(funcDecl.scopeLevel)
}

private func TypeCheckReferenceParamTys(tm: TypeManager, funcDecl: FuncDecl): ArrayList<Ty> {
    if (let Some(ty) <- funcDecl.GetTy()) {
        if (let Some(funcTy) <- (ty as FuncTy)) {
            let out = ArrayList<Ty>()
            for (paramTy in funcTy.paramTys) {
                out.add(paramTy)
            }
            return out
        }
    }
    return GetParamTys(funcDecl, typeManager: Some(tm))
}

private func TypeCheckReferenceSameFuncSignature(tm: TypeManager, leftDecl: FuncDecl, rightDecl: FuncDecl): Bool {
    if (leftDecl.TestAttr(Attribute.GENERIC) != rightDecl.TestAttr(Attribute.GENERIC)) {
        return false
    }
    return tm.IsFuncParameterTypesIdentical(
        TypeCheckReferenceParamTys(tm, leftDecl), TypeCheckReferenceParamTys(tm, rightDecl))
}

private func TypeCheckReferenceSameFuncTarget(tm: TypeManager, left: FuncDecl, right: FuncDecl): Bool {
    return SameDecl(left, right) && TypeCheckReferenceSameFuncSignature(tm, left, right)
}

private func TypeCheckReferenceSameTarget(tm: TypeManager, left: Decl, right: Decl): Bool {
    if (let Some(leftFunc) <- (left as FuncDecl)) {
        if (let Some(rightFunc) <- (right as FuncDecl)) {
            return TypeCheckReferenceSameFuncTarget(tm, leftFunc, rightFunc)
        }
    }
    return SameDecl(left, right)
}

private func TypeCheckReferenceAddUniqueFunc(tm: TypeManager, values: ArrayList<FuncDecl>, decl: FuncDecl): Unit {
    for (value in values) {
        if (TypeCheckReferenceSameFuncTarget(tm, value, decl)) {
            return
        }
    }
    values.add(decl)
}

private func TypeCheckReferenceFilterShadowedFuncs(tm: TypeManager, targets: ArrayList<Option<Decl>>): Unit {
    if (!TypeCheckReferenceAllFuncDecl(targets)) {
        return
    }
    let funcs = ArrayList<FuncDecl>()
    for (target in targets) {
        if (let Some(decl) <- target) {
            if (let Some(funcDecl) <- (decl as FuncDecl)) {
                TypeCheckReferenceAddUniqueFunc(tm, funcs, funcDecl)
            }
        }
    }
    let filtered = ArrayList<FuncDecl>()
    for (funcDecl in funcs) {
        filtered.add(funcDecl)
    }
    for (funcDecl in funcs) {
        let currentLevel = TypeCheckReferenceFuncScopeLevel(funcDecl)
        var idx: Int64 = 0
        while (idx < filtered.size) {
            let target = filtered[idx]
            if (!SameDecl(funcDecl, target) &&
                TypeCheckReferenceFuncScopeLevel(target) < currentLevel &&
                TypeCheckReferenceSameFuncSignature(tm, funcDecl, target)) {
                filtered.remove(at: idx)
            } else {
                idx++
            }
        }
    }
    var idx: Int64 = 0
    while (idx < targets.size) {
        if (let Some(decl) <- targets[idx]) {
            if (let Some(funcDecl) <- (decl as FuncDecl)) {
                var keep = false
                for (filteredFunc in filtered) {
                    if (SameDecl(funcDecl, filteredFunc)) {
                        keep = true
                        break
                    }
                }
                if (!keep) {
                    targets.remove(at: idx)
                    continue
                }
            }
        }
        idx++
    }
}

private func TypeCheckReferenceFilterMacroFuncTargets(curFuncBody: Option<FuncBody>,
    targets: ArrayList<Option<Decl>>): Unit {
    var idx: Int64 = 0
    while (idx < targets.size) {
        if (let None <- targets[idx]) {
            idx++
            continue
        }
        let target = targets[idx].getOrThrow()
        var removeTarget = false
        if (let None <- curFuncBody) {
            removeTarget = target.TestAttr(Attribute.MACRO_FUNC)
        } else {
            let funcBody = curFuncBody.getOrThrow()
            removeTarget = !funcBody.TestAttr(Attribute.MACRO_INVOKE_BODY) && target.TestAttr(Attribute.MACRO_FUNC)
        }
        if (removeTarget) {
            targets.remove(at: idx)
        } else {
            idx++
        }
    }
}

private func TypeCheckReferenceFilterCandidatesForRef(
    tm: TypeManager,
    ctx: ASTContext,
    re: RefExpr,
    targets: ArrayList<Option<Decl>>
): Unit {
    let curFuncBody = TypeCheckReferenceGetCurFuncBody(ctx, re.scopeName)
    TypeCheckReferenceFilterMacroFuncTargets(curFuncBody, targets)
    if (let Some(outerDecl) <- TypeCheckReferenceGetCurInheritableDecl(ctx, re.scopeName)) {
        let nonNullTargets = ArrayList<Decl>()
        for (target in targets) {
            if (let Some(decl) <- target) { nonNullTargets.add(decl) }
        }
        let _ = TypeCheckReferenceFilterTargetsInExtend(tm, re, outerDecl.GetTy(), nonNullTargets)
        var idx: Int64 = 0
        while (idx < targets.size) {
            if (let Some(decl) <- targets[idx]) {
                var keep = false
                for (candidate in nonNullTargets) {
                    if (SameDecl(decl, candidate)) {
                        keep = true
                        break
                    }
                }
                if (!keep) { targets.remove(at: idx); continue }
            }
            idx++
        }
    }
    TypeCheckReferenceFilterShadowedFuncs(tm, targets)
}

private func TypeCheckReferenceCheckForQuestFuncRetType(
    diag: BasicDiagnosticEngine,
    target: Decl,
    expr: Expr,
    hasTargetTy: Bool
): Bool {
    if (hasTargetTy) {
        return true
    }
    if (target.astKind != ASTKind.FUNC_DECL) {
        return true
    }
    if (let Some(targetTy) <- target.GetTy()) {
        if (Ty.IsTyCorrect(targetTy) && targetTy.HasQuestTy()) {
            let builder = diag.DiagnoseRefactor(
                BasicDiagKindRefactor.sema_unable_to_infer_return_type,
                TypeCheckReferenceRange(target))
            builder.AddNote(TypeCheckReferenceRange(expr), "with recursive usage from")
            builder.Emit()
            return false
        }
    }
    return true
}

private func TypeCheckReferenceCheckAmbiguousImportedNonFuncs(
    diag: BasicDiagnosticEngine,
    expr: Expr,
    targets: ArrayList<Option<Decl>>,
    name: String,
    importManager: SemaImportManager
): Bool {
    let source = ArrayList<Option<Decl>>()
    let imported = ArrayList<Decl>()
    for (targetOpt in targets) {
        let target = targetOpt.getOrThrow()
        if (target.TestAttr(Attribute.IMPORTED)) {
            imported.add(target)
        } else {
            source.add(Some(target))
        }
    }
    if (!source.isEmpty() && !TypeCheckReferenceAllFuncDecl(source)) {
        return true
    }
    if (imported.size <= 1) {
        return true
    }
    var hasImportedNonFunc = false
    for (target in imported) {
        if (target.astKind != ASTKind.FUNC_DECL) {
            hasImportedNonFunc = true
            break
        }
    }
    if (!hasImportedNonFunc || TypeCheckReferenceAllMemberDecl(imported)) {
        return true
    }
    DiagAmbiguousUse(diag, expr, name, imported, importManager)
    return false
}

private func TypeCheckReferenceNominalKindName(ty: Ty): String {
    if (ty.IsClass()) {
        return "class"
    }
    if (ty.IsInterface()) {
        return "interface"
    }
    if (ty.IsStruct()) {
        return "struct"
    }
    if (ty.IsEnum()) {
        return "enum"
    }
    return "type"
}

private func TypeCheckReferenceDisplayTyName(ty: Ty): String {
    if (!ty.name.isEmpty()) {
        return ty.name + ty.PrintTypeArgs()
    }
    return ty.String()
}

private func TypeCheckReferenceNeedPoint(str: String): Bool {
    let bytes = str.toArray()
    if (bytes.isEmpty()) {
        return false
    }
    let last = bytes[bytes.size - 1]
    return (last >= b'a' && last <= b'z') || (last >= b'A' && last <= b'Z') || (last >= b'0' && last <= b'9')
}

private func TypeCheckReferenceGetCurInheritableDecl(ctx: ASTContext, scopeName: String): Option<InheritableDecl> {
    if (let Some(symbol) <- ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, scopeName)) {
        if (let Some(node) <- symbol.node) {
            if (let Some(decl) <- (node as InheritableDecl)) {
                return Some(decl)
            }
        }
    }
    return None
}

private func TypeCheckReferenceGetFuncBodyOfNode(node: Node): Option<FuncBody> {
    if (let Some(funcDecl) <- (node as FuncDecl)) {
        return funcDecl.funcBody
    }
    if (let Some(lambdaExpr) <- (node as LambdaExpr)) {
        return lambdaExpr.funcBody
    }
    if (let Some(macroDecl) <- (node as MacroDecl)) {
        if (let Some(desugarDecl) <- macroDecl.desugarDecl) {
            return desugarDecl.funcBody
        }
        return macroDecl.funcBody
    }
    if (let Some(primaryCtor) <- (node as PrimaryCtorDecl)) {
        return primaryCtor.funcBody
    }
    return None
}

private func TypeCheckReferenceGetCurFuncBody(ctx: ASTContext, scopeName: String): Option<FuncBody> {
    if (let Some(symbol) <- ScopeManager.GetCurSymbolByKind(SymbolKind.FUNC_LIKE, ctx, scopeName)) {
        if (let Some(node) <- symbol.node) {
            return TypeCheckReferenceGetFuncBodyOfNode(node)
        }
    }
    return None
}

public func IsInCFunc(ctx: ASTContext, refExpr: RefExpr): Bool {
    var symbolOpt = ScopeManager.GetCurSymbolByKind(SymbolKind.FUNC_LIKE, ctx, refExpr.scopeName)
    while (let Some(symbol) <- symbolOpt) {
        if (symbol.scopeName.isEmpty()) {
            return false
        }
        if (let Some(node) <- symbol.node) {
            if (let Some(lambdaExpr) <- (node as LambdaExpr)) {
                if (let Some(lambdaTy) <- lambdaExpr.GetTy()) {
                    if (Ty.IsTyCorrect(lambdaTy) && lambdaTy.IsCFunc()) {
                        return true
                    }
                }
            }
        }
        symbolOpt = ScopeManager.GetCurSymbolByKind(SymbolKind.FUNC_LIKE, ctx, symbol.scopeName)
    }
    return false
}

public func CheckInvalidRefInCFunc(
    ctx: ASTContext,
    refExpr: RefExpr,
    target: Decl,
    diag: BasicDiagnosticEngine
): Unit {
    if (!IsInCFunc(ctx, refExpr) || target.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.ENUM_CONSTRUCTOR)) {
        return
    }
    let isNonStaticMember = !target.TestAttr(Attribute.STATIC) &&
        (target.TestAnyAttr(Attribute.IN_CLASSLIKE, Attribute.IN_STRUCT, Attribute.IN_ENUM) ||
        target.TestAttr(Attribute.IN_EXTEND))
    if (isNonStaticMember) {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_cfunc_cannot_capture_this, refExpr, arguments: ["this"]).Emit()
    }
}

public func CheckInvalidRefInCFunc(
    ctx: ASTContext,
    refExpr: RefExpr,
    diag: BasicDiagnosticEngine
): Unit {
    if (!IsInCFunc(ctx, refExpr)) {
        return
    }
    if (refExpr.isThis) {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_cfunc_cannot_capture_this, refExpr, arguments: ["this"]).Emit()
    } else if (refExpr.isSuper) {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_cfunc_cannot_capture_this, refExpr, arguments: ["super"]).Emit()
    }
}

internal func RecommendImportForMemberAccess(
    tm: TypeManager,
    importManager: Option<SemaImportManager>,
    ma: MemberAccess,
    builder: BasicDiagnosticBuilder
): Unit {
    let manager = match (importManager) {
        case Some(m) => m
        case None => return
    }
    let baseExpr = match (ma.baseExpr) {
        case Some(b) => b
        case None => return
    }
    if (!Ty.IsTyCorrect(baseExpr.GetTy())) {
        return
    }
    let baseTy = baseExpr.GetTy().getOrThrow()
    for (ed in tm.GetAllExtendsByTy(baseTy)) {
        for (decl in ed.members) {
            if (decl.identifier == ma.field.Val()) {
                if (let Some(curFile) <- ma.curFile) {
                    if (tm.IsBodyWorker()) { throw DeferBodyToSerialException() }
                    manager.IsExtendMemberAccessible(curFile, decl, baseTy, Some(builder))
                }
            }
        }
    }
}

public func DiagMemberAccessNotFound(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ma: MemberAccess,
    importManager: Option<SemaImportManager>
): Unit {
    if (IsFieldOperator(ma.field.Val())) {
        return
    }
    if (tm.compileTestsOnly) {
        if (let Some(target) <- ma.target) {
            if (TestEntryConstructor.IsTestRegistrationFunction(target)) {
                return
            }
        }
    }
    let baseExpr = ma.baseExpr.getOrThrow()
    if (!Ty.IsTyCorrect(baseExpr.GetTy())) {
        return
    }
    let baseTy = baseExpr.GetTy().getOrThrow()
    if (ma.isExposedAccess) {
        let builder = DiagnoseRefactor(diag,
            BasicDiagKindRefactor.sema_not_found_from_generic_upper_bounds, ma,
            TypeCheckReferenceFieldRange(ma),
            arguments: [ma.field.Val(), baseTy.name])
        builder.Emit()
        return
    } else if (baseTy.IsNominal()) {
        let builder = DiagnoseRefactor(diag,
            BasicDiagKindRefactor.sema_not_member_of, ma,
            TypeCheckReferenceFieldRange(ma),
            arguments: [
                ma.field.Val(),
                TypeCheckReferenceNominalKindName(baseTy),
                TypeCheckReferenceDisplayTyName(baseTy)
            ])
        RecommendImportForMemberAccess(tm, importManager, ma, builder)
        builder.Emit()
        return
    }
    if (!ma.ShouldDiagnose(allowCompilerAdd: true)) {
        return
    }
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_undeclared_identifier, ma,
        TypeCheckReferenceFieldRange(ma),
        arguments: [ma.field.Val()])
    RecommendImportForMemberAccess(tm, importManager, ma, builder)
    builder.Emit()
}

public func TypeCheckReferenceCheckTargetTypeArgs(decl: Option<Decl>, numTypeArgs: Int64): Bool {
    if (let Some(value) <- decl) {
        if (let Some(generic) <- value.GetGeneric()) {
            return generic.typeParameters.size == numTypeArgs
        }
    }
    return false
}

public func TypeCheckReferenceRemoveDuplicateTargets(tm: TypeManager, targets: ArrayList<Option<Decl>>): Unit {
    var idx: Int64 = 0
    while (idx < targets.size) {
        var seen = false
        var prev: Int64 = 0
        while (prev < idx) {
            let same = match ((targets[prev], targets[idx])) {
                case (None, None) => true
                case (Some(left), Some(right)) => TypeCheckReferenceSameTarget(tm, left, right)
                case _ => false
            }
            if (same) {
                seen = true
                break
            }
            prev++
        }
        if (seen) {
            targets.remove(at: idx)
        } else {
            idx++
        }
    }
}

public func TypeCheckReferenceIsRefTypeArgSizeValid(
    diag: BasicDiagnosticEngine,
    expr: Expr,
    targets: ArrayList<Option<Decl>>
): Bool {
    let typeArgs = GetSyntaxTypeArguments(expr) ?? return true
    if (typeArgs.isEmpty()) {
        return true
    }
    let numTypeArgs = typeArgs.size
    var isValid = false
    let typeAliasSubstituted = typeArgs[0].TestAttr(Attribute.COMPILER_ADD) && !targets.isEmpty() &&
        targets[0].getOrThrow().astKind == ASTKind.TYPE_ALIAS_DECL
    if (typeAliasSubstituted) {
        isValid = TypeCheckReferenceCheckTargetTypeArgs(GetRealTarget(targets[0]), numTypeArgs)
    } else {
        var idx: Int64 = 0
        while (idx < targets.size) {
            if (!TypeCheckReferenceCheckTargetTypeArgs(targets[idx], numTypeArgs)) {
                targets.remove(at: idx)
            } else {
                isValid = true
                idx++
            }
        }
    }
    if (!isValid) {
        let builder = diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_generic_argument_no_match,
            TypeCheckReferenceRange(expr))
        builder.Emit()
    }
    return isValid
}

public func TypeCheckReferenceFilterInvalidEnumTargets(
    diag: BasicDiagnosticEngine,
    nre: NameReferenceExpr,
    targets: ArrayList<Option<Decl>>
): Bool {
    if (targets.isEmpty()) {
        return true
    }
    let candidates = ArrayList<Option<Decl>>()
    for (target in targets) {
        candidates.add(target)
    }
    let maOpt = nre as MemberAccess
    var idx: Int64 = 0
    while (idx < targets.size) {
        if (let None <- targets[idx]) {
            idx++
            continue
        }
        let target = targets[idx].getOrThrow()
        var hasCallOrPattern = false
        if (let Some(_) <- nre.callOrPattern) {
            hasCallOrPattern = true
        }
        var removeTarget = target.TestAttr(Attribute.ENUM_CONSTRUCTOR) && target.IsFunc() && !hasCallOrPattern
        if (removeTarget) {
            if (let Some(memberAccess) <- maOpt) {
                if (memberAccess.isPattern) {
                    removeTarget = false
                }
            }
        }
        if (removeTarget) {
            targets.remove(at: idx)
        } else {
            idx++
        }
    }
    if (targets.isEmpty()) {
        let builder = DiagnoseRefactor(diag,
            BasicDiagKindRefactor.sema_enum_constructor_with_param_must_have_args, nre,
            arguments: [candidates[0].getOrThrow().identifier.Val()])
        for (candidate in candidates) {
            let decl = candidate.getOrThrow()
            AddNote(builder, decl, MakeRangeForDeclIdentifier(decl), "found candidate")
        }
        builder.Emit()
        return false
    }
    return true
}

public func OwnsThis(fd: FuncDecl): Bool {
    let isMember = (fd.outerDecl.map({ d => d is InheritableDecl }) ?? false) || fd.propDecl.isSome()
    return isMember && !fd.TestAttr(Attribute.STATIC)
}

internal func BoundMethodEnclosingMode(ctx: ASTContext, scopeName: String): ASTMode {
    // `this` belongs to the nearest instance member: lambdas, nested and static functions have none.
    let owner = ScopeManager.GetCurSatisfiedSymbolUntilTopLevel(ctx, scopeName, { sym: Symbol =>
        sym.node.flatMap({ node => node as FuncDecl }).map({ fd => OwnsThis(fd) }) ?? false
    }).flatMap({ sym => sym.node }).flatMap({ node => node as FuncDecl })
    match (owner) {
        case Some(fd) => GetReceiverMode(fd)
        case None => ASTMode.NOT
    }
}

// Rank bound methods only after generic/type matching has established which
// signatures are viable. Equal receiver modes never break an overload tie.
internal func FilterBoundMethodReceivers(tm: TypeManager, ctx: ASTContext, expr: NameReferenceExpr,
    targets: ArrayList<FuncDecl>): Unit {
    if (expr.callOrPattern.isSome()) { return }
    var hasMethod = false
    for (fd in targets) {
        if (IsInstanceMember(fd) && !fd.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.ENUM_CONSTRUCTOR)) {
            hasMethod = true
            break
        }
    }
    if (!hasMethod) { return }
    let enclosing = BoundMethodEnclosingMode(ctx, expr.scopeName)
    let base = (expr as MemberAccess).flatMap({ ma => ma.baseExpr })
    let actualMode: Option<ASTMode> = if (let Some(obj) <- base) {
        CallSiteMode(tm, obj, enclosing, HashSet<Decl>())
    } else { Some(enclosing) }
    let actual = KnownReceiverMode(tm, actualMode)
    let receiverTy = if (let Some(obj) <- base) { obj.GetTy() }
        else { GetCurInheritableDecl(ctx, expr.scopeName).flatMap({ d => d.GetTy() }) }
    let copy = IsModalCopyType(tm, receiverTy)
    var best = 0
    let ranks = ArrayList<Int64>()
    for (fd in targets) {
        let mode = GetReceiverMode(fd)
        let rank: Int64 = if (!IsInstanceMember(fd) || fd.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.ENUM_CONSTRUCTOR)) {
            -1 // No bound receiver to compare.
        } else if (let Some(m) <- actual) {
            if (m == mode) { 3 } else if (m.IsSubMode(mode)) { 2 } else if (copy) { 1 } else { 0 }
        } else {
            // Without a known mode every viable signature stays legal. Prefer the ordinary
            // receiver when it competes, as constructor calls do.
            if (mode == ASTMode.NOT) { 2 } else { 1 }
        }
        ranks.add(rank)
        if (rank > best) { best = rank }
    }
    var i = targets.size
    while (i > 0) {
        i--
        if (ranks[i] >= 0 && (ranks[i] == 0 || ranks[i] < best)) { targets.remove(at: i) }
    }
}

public func TypeCheckReferenceFilterTargetsForFuncReference(
    diag: BasicDiagnosticEngine, tm: TypeManager, ctx: ASTContext,
    expr: NameReferenceExpr,
    targets: ArrayList<Option<Decl>>,
    importManager: SemaImportManager
): Bool {
    var idx: Int64 = 0
    while (idx < targets.size) {
        if (targets[idx].isNone()) { targets.remove(at: idx) } else { idx++ }
    }
    if (!expr.HasNonEmptyTypeArguments() && !targets.isEmpty()) {
        idx = 0
        while (idx < targets.size) {
            if ((let Some(target) <- targets[idx]) && target.IsFunc() && target.GetGeneric().isSome()) {
                targets.remove(at: idx)
            } else { idx++ }
        }
        if (targets.isEmpty()) {
            DiagGenericFuncWithoutTypeArg(diag, expr)
            return false
        }
    }
    if (TypeCheckReferenceAllFuncDecl(targets)) {
        let methods = ArrayList<FuncDecl>()
        for (target in targets) {
            if (let Some(fd) <- target.flatMap({ d => d as FuncDecl })) { methods.add(fd) }
        }
        let name = methods[0].identifier.Val()
        FilterBoundMethodReceivers(tm, ctx, expr, methods)
        targets.clear()
        if (methods.isEmpty()) {
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_no_match_function_declaration_for_ref, expr, arguments: [name]).Emit()
            return false
        }
        if (methods.size > 1) {
            let candidates = ArrayList<Decl>()
            for (fd in methods) { candidates.add(fd) }
            DiagAmbiguousUse(diag, expr, name, candidates, importManager)
            return false
        }
        targets.add(Some<Decl>(methods[0]))
    }
    return true
}

public func TypeCheckReferenceRemoveTargetNotMeetExtendConstraint(
    tm: TypeManager,
    baseTy: Option<Ty>,
    targets: ArrayList<Decl>
): Unit {
    if (!Ty.IsTyCorrect(baseTy)) {
        return
    }
    let realBaseTy = baseTy.getOrThrow()
    var idx: Int64 = 0
    while (idx < targets.size) {
        let target = targets[idx]
        var removeTarget = false
        if (let Some(outer) <- target.outerDecl) {
            let isInheritableOuter = if (let Some(_) <- (outer as InheritableDecl)) { true } else { false }
            if (isInheritableOuter && Ty.IsTyCorrect(outer.GetTy())) {
                let outerTy = outer.GetTy().getOrThrow()
                let promotedOuterTys = Promotion(tm).Promote(realBaseTy, outerTy)
                if (promotedOuterTys.values.isEmpty()) {
                    removeTarget = true
                } else {
                    var extendDecl: Option<ExtendDecl> = tm.GetExtendDeclByInterface(realBaseTy, outerTy)
                    if (let None <- extendDecl) {
                        extendDecl = outer as ExtendDecl
                    }
                    if (let Some(extendValue) <- extendDecl) {
                        if (let Some(extendedType) <- extendValue.extendedType) {
                            if (let Some(extendedTy) <- extendedType.GetTy()) {
                                let promotedExtendedTys = Promotion(tm).Promote(realBaseTy, extendedTy)
                                let promotedTy = if (!promotedExtendedTys.values.isEmpty()) {
                                    promotedExtendedTys.values[0]
                                } else {
                                    TypeManager.GetInvalidTy()
                                }
                                if (Ty.IsTyCorrect(promotedTy)) {
                                    let declOpt: Option<Decl> = extendValue as Decl
                                    removeTarget = !tm.CheckGenericDeclInstantiation(declOpt, promotedTy.typeArgs)
                                }
                            }
                        }
                    }
                }
            }
        }
        if (removeTarget) {
            targets.remove(at: idx)
        } else {
            idx++
        }
    }
}

public func TypeCheckReferenceFilterTargetsInExtend(
    tm: TypeManager,
    nre: NameReferenceExpr,
    baseTy: Option<Ty>,
    targets: ArrayList<Decl>
): Bool {
    if (let Some(memberAccess) <- (nre as MemberAccess)) {
        if (let Some(baseExpr) <- memberAccess.baseExpr) {
            if (let Some(target) <- baseExpr.GetTarget()) {
                if (target.IsTypeDecl() && Ty.IsTyCorrect(baseTy) && !IsThisOrSuper(baseExpr)) {
                    var hasCallOrPattern = false
                    if (let Some(_) <- memberAccess.callOrPattern) {
                        hasCallOrPattern = true
                    }
                    let inferrable = !baseTy.getOrThrow().typeArgs.isEmpty() &&
                        !HasSyntaxTypeArguments(baseExpr) && hasCallOrPattern
                    if (inferrable) {
                        return true
                    }
                }
            }
        }
    }
    TypeCheckReferenceRemoveTargetNotMeetExtendConstraint(tm, baseTy, targets)
    return !targets.isEmpty()
}

internal func IsModalCopyType(tm: TypeManager, ty: Option<Ty>): Bool {
    match (ty) {
        case Some(value) => tm.IsModalCopyType(value)
        case None => false
    }
}

// Without the local mode API every value is ordinary, so an unknown receiver is NOT.
internal func KnownReceiverMode(tm: TypeManager, actual: Option<ASTMode>): Option<ASTMode> {
    if (actual.isNone() && !tm.localModeEnabled) { return Some(ASTMode.NOT) }
    return actual
}

// Keep the properties which admit the receiver mode, then drop HALF next to a more specific one.
// Unlike a method call, a Copyable receiver does not make a mismatched accessor viable.
private func FilterPropertyReceivers(diag: BasicDiagnosticEngine, tm: TypeManager, ctx: ASTContext, expr: Expr,
    base: Option<Expr>, targets: ArrayList<Option<Decl>>): Bool {
    var firstProperty: Option<Decl> = None
    for (candidate in targets) {
        if ((let Some(t) <- candidate) && t is PropDecl && IsInstanceMember(t)) {
            firstProperty = Some(t)
            break
        }
    }
    let first = firstProperty ?? return true
    // Diagnose a missing implicit receiver before ranking its accessor overloads.
    if ((let Some(re) <- (expr as RefExpr)) && !IsLegalAccessFromStaticFunc(tm, Some(diag), ctx, re, first)) {
        return false
    }
    let before = ArrayList<Option<Decl>>(targets)
    let enclosing = BoundMethodEnclosingMode(ctx, expr.scopeName)
    let actualMode = if (let Some(b) <- base) { CallSiteMode(tm, b, enclosing, HashSet<Decl>()) } else { Some(enclosing) }
    let actual = KnownReceiverMode(tm, actualMode)
    let admits = { mode: ASTMode => actual.map({ m => m.IsSubMode(mode) }) ?? true }
    var hasSpecific = false
    for (candidate in targets) {
        if ((let Some(t) <- candidate) && (let Some(pd) <- (t as PropDecl)) && IsInstanceMember(t)) {
            let mode = PropertyMode(pd)
            if (mode != ASTMode.HALF && admits(mode)) { hasSpecific = true }
        }
    }
    var i: Int64 = 0
    while (i < targets.size) {
        if ((let Some(t) <- targets[i]) && (let Some(pd) <- (t as PropDecl)) && IsInstanceMember(t)) {
            let mode = PropertyMode(pd)
            if (!admits(mode) || (mode == ASTMode.HALF && hasSpecific)) {
                targets.remove(at: i)
                continue
            }
        }
        i++
    }
    return CheckPropertyReceivers(diag, tm, expr, first, before, targets)
}

// Report properties of the right name whose accessors all reject the receiver, or stay equally specific.
private func CheckPropertyReceivers(diag: BasicDiagnosticEngine, tm: TypeManager, expr: Expr, first: Decl,
    before: ArrayList<Option<Decl>>, after: ArrayList<Option<Decl>>): Bool {
    let kept = ArrayList<PropDecl>()
    for (candidate in after) {
        let decl = candidate ?? continue
        let pd = (decl as PropDecl) ?? return true
        kept.add(pd)
    }
    var ambiguous = false
    for (pd in kept) { if (PropertyMode(pd) != PropertyMode(kept[0])) { ambiguous = true } }
    if (!kept.isEmpty() && !ambiguous) { return true }
    if (kept.isEmpty() && !tm.localModeEnabled) {
        for (candidate in before) {
            if ((let Some(decl) <- candidate) && IsDisabledLocalAPI(decl)) {
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_local_api_disabled, expr,
                    arguments: [decl.identifier.Val()]).Emit()
                return false
            }
        }
    }
    let kind = if (ambiguous) { BasicDiagKindRefactor.sema_ambiguous_match } else {
        BasicDiagKindRefactor.sema_no_match_prop_accessor_for_call }
    let builder = DiagnoseRefactor(diag, kind, expr, arguments: [first.identifier.Val()])
    for (candidate in (if (ambiguous) { after } else { before })) {
        if (let Some(decl) <- candidate) {
            AddNote(builder, decl, MakeRangeForDeclIdentifier(decl), "found candidate")
        }
    }
    builder.Emit()
    return false
}

public func FilterAndCheckTargetsOfRef(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    re: RefExpr,
    targets: ArrayList<Option<Decl>>,
    importManager: SemaImportManager
): Bool {
    TypeCheckReferenceRemoveDuplicateTargets(tm, targets)
    TypeCheckReferenceFilterCandidatesForRef(tm, ctx, re, targets)
    if (targets.isEmpty()) {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_undeclared_identifier, re, arguments: [re.ref.identifier.Val()]).Emit()
        return false
    }
    if (!FilterPropertyReceivers(diag, tm, ctx, re, None, targets)) {
        targets.clear()
        return false
    }
    if (targets.size == 1 && targets[0].getOrThrow().astKind == ASTKind.PACKAGE_DECL && re.isAlone) {
        let builder = diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_cannot_ref_to_pkg_name,
            TypeCheckReferenceRange(re))
        builder.Emit()
        targets.clear()
        return false
    }
    if (!TypeCheckReferenceCheckAmbiguousImportedNonFuncs(
        diag, re, targets, re.ref.identifier.Val(), importManager)) {
        return false
    }
    if (!TypeCheckReferenceIsRefTypeArgSizeValid(diag, re, targets) ||
        !TypeCheckReferenceFilterInvalidEnumTargets(diag, re, targets)) {
        return false
    }
    var hasCallOrPattern = false
    if (let Some(_) <- re.callOrPattern) {
        hasCallOrPattern = true
    }
    let hasTargetTy = ctx.HasTargetTy(re) || re.isInFlowExpr
    if (!hasTargetTy && re.isAlone) {
        return TypeCheckReferenceFilterTargetsForFuncReference(diag, tm, ctx, re, targets, importManager)
    }
    let hasTarget = hasTargetTy || hasCallOrPattern
    if (targets.isEmpty()) {
        return false
    }
    return TypeCheckReferenceCheckForQuestFuncRetType(diag, targets[0].getOrThrow(), re, hasTarget)
}

public func FilterAndCheckTargetsOfNameAccess(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    ma: MemberAccess,
    targets: ArrayList<Decl>,
    importManager!: Option<SemaImportManager> = None
): Bool {
    if (targets.isEmpty()) {
        DiagMemberAccessNotFound(diag, tm, ma, importManager)
        return false
    }
    var idx: Int64 = 0
    while (idx < targets.size) {
        let target = targets[idx]
        if (!target.TestAttr(Attribute.ENUM_CONSTRUCTOR) && !target.TestAttr(Attribute.STATIC) &&
            !target.TestAttr(Attribute.GLOBAL)) {
            targets.remove(at: idx)
        } else {
            idx++
        }
    }
    if (targets.isEmpty()) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_illegal_access_non_static_member, ma, arguments: [ma.field.Val()])
        builder.Emit()
        return false
    }
    let nullableTargets = ArrayList<Option<Decl>>()
    for (candidate in targets) { nullableTargets.add(Some(candidate)) }
    TypeCheckReferenceRemoveDuplicateTargets(tm, nullableTargets)
    targets.clear()
    for (candidate in nullableTargets) { targets.add(candidate.getOrThrow()) }
    var baseTy: Option<Ty> = None
    if (let Some(baseExpr) <- ma.baseExpr) {
        baseTy = baseExpr.GetTy()
    }
    if (!TypeCheckReferenceFilterTargetsInExtend(tm, ma, baseTy, targets)) {
        DiagMemberAccessNotFound(diag, tm, ma, importManager)
        return false
    }
    nullableTargets.clear()
    for (candidate in targets) { nullableTargets.add(Some(candidate)) }
    if (!TypeCheckReferenceIsRefTypeArgSizeValid(diag, ma, nullableTargets) ||
        !TypeCheckReferenceFilterInvalidEnumTargets(diag, ma, nullableTargets)) {
        targets.clear()
        for (candidate in nullableTargets) { targets.add(candidate.getOrThrow()) }
        return false
    }
    targets.clear()
    for (candidate in nullableTargets) { targets.add(candidate.getOrThrow()) }
    if (targets.isEmpty()) {
        DiagMemberAccessNotFound(diag, tm, ma, importManager)
        return false
    }
    var hasCallOrPattern = false
    if (let Some(_) <- ma.callOrPattern) {
        hasCallOrPattern = true
    }
    let hasTargetTy = ctx.HasTargetTy(ma)
    let referenceNeedTypeInfer = (
        ((!hasTargetTy && (ma.isAlone || !hasCallOrPattern)) ||
            (!targets.isEmpty() && targets[0].astKind != ASTKind.FUNC_DECL &&
                !targets[0].TestAttr(Attribute.ENUM_CONSTRUCTOR))) &&
        !ma.isInFlowExpr && !ma.isPattern)
    if (referenceNeedTypeInfer) {
        if (let Some(baseExpr) <- ma.baseExpr) {
            if (let Some(targetOfBase) <- baseExpr.GetTarget()) {
                if (targetOfBase.IsTypeDecl() && (let Some(_) <- targetOfBase.GetGeneric()) &&
                    NeedFurtherInstantiation(baseExpr)) {
                    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_generic_type_without_type_argument, baseExpr).Emit()
                    return false
                }
            }
        }
        nullableTargets.clear()
        for (candidate in targets) { nullableTargets.add(Some(candidate)) }
        let valid = TypeCheckReferenceFilterTargetsForFuncReference(
            diag, tm, ctx, ma, nullableTargets, importManager.getOrThrow())
        targets.clear()
        for (candidate in nullableTargets) { targets.add(candidate.getOrThrow()) }
        return valid
    }
    if (targets.isEmpty()) {
        return false
    }
    let hasTarget = hasTargetTy || ma.isInFlowExpr || hasCallOrPattern
    return TypeCheckReferenceCheckForQuestFuncRetType(diag, targets[0], ma, hasTarget)
}

// Member access on a value receiver, including a generic receiver resolved through its upper bounds.
public func TypeCheckReferenceFilterPropertyReceivers(diag: BasicDiagnosticEngine, tm: TypeManager, ctx: ASTContext,
    ma: MemberAccess, targets: ArrayList<Decl>): Bool {
    let candidates = ArrayList<Option<Decl>>()
    for (candidate in targets) { candidates.add(Some(candidate)) }
    let valid = FilterPropertyReceivers(diag, tm, ctx, ma, ma.baseExpr, candidates)
    targets.clear()
    if (!valid) { return false }
    for (candidate in candidates) { if (let Some(decl) <- candidate) { targets.add(decl) } }
    return true
}

public func TypeCheckReferenceFilterAndGetTargetsOfObjAccess(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    ma: MemberAccess,
    targets: ArrayList<Decl>,
    importManager!: Option<SemaImportManager> = None
): Option<Decl> {
    if (targets.isEmpty()) {
        DiagMemberAccessNotFound(diag, tm, ma, importManager)
        return None
    }
    let baseExpr = ma.baseExpr.getOrThrow()
    if (!TypeCheckReferenceFilterTargetsInExtend(tm, ma, baseExpr.GetTy(), targets)) {
        DiagMemberAccessNotFound(diag, tm, ma, importManager)
        return None
    }
    // Only members which exist on this instantiation compete by receiver mode.
    if (!TypeCheckReferenceFilterPropertyReceivers(diag, tm, ctx, ma, targets)) { return None }
    var idx: Int64 = 0
    while (idx < targets.size) {
        let decl = targets[idx]
        if (decl.TestAttr(Attribute.STATIC)) {
            targets.remove(at: idx)
        } else {
            if (decl.astKind == ASTKind.FUNC_DECL) {
                ma.targets.add(Some((decl as FuncDecl).getOrThrow()))
            }
            idx++
        }
    }
    if (targets.isEmpty()) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_object_cannot_access_static_member, ma, arguments: [ma.field.Val()])
        builder.Emit()
    }
    var hasTarget = ctx.HasTargetTy(ma) || ma.isInFlowExpr
    let referenceNeedTypeInfer = !hasTarget && (ma.isAlone || ma.callOrPattern.isNone())
    if (referenceNeedTypeInfer) {
        if (targets.isEmpty()) {
            return None
        }
        let accessibleDecls = GetAccessibleDecls(tm, ctx, ma, targets, importManager: importManager)
        if (!accessibleDecls.isEmpty()) {
            let nullableAccessibleDecls = ArrayList<Option<Decl>>()
            for (candidate in accessibleDecls) { nullableAccessibleDecls.add(Some(candidate)) }
            if (!TypeCheckReferenceFilterTargetsForFuncReference(
                diag, tm, ctx, ma, nullableAccessibleDecls, importManager.getOrThrow())) {
                return None
            }
            accessibleDecls.clear()
            for (candidate in nullableAccessibleDecls) { accessibleDecls.add(candidate.getOrThrow()) }
        }
        return if (accessibleDecls.isEmpty()) { Some(targets[0]) } else { Some(accessibleDecls[0]) }
    }
    var target = GetAccessibleDecl(tm, ctx, ma, targets, importManager: importManager)
    if (let None <- target) {
        if (targets.isEmpty()) {
            return None
        }
        target = Some(targets[0])
    }
    hasTarget = hasTarget || ma.callOrPattern.isSome()
    let selected = target.getOrThrow()
    return if (TypeCheckReferenceCheckForQuestFuncRetType(diag, selected, ma, hasTarget)) {
        Some(selected)
    } else {
        None
    }
}

private func TypeCheckReferencePackageNameOfAccessSite(ma: MemberAccess): String {
    if (let Some(file) <- ma.curFile) {
        if (let Some(pkg) <- file.curPackage) {
            return pkg.fullPackageName
        }
    }
    return ma.GetFullPackageName()
}

private func TypeCheckReferenceIsVisibleFromPackage(target: Decl, packageName: String): Bool {
    let relation = ModulesGetPackageRelation(packageName, target.fullPackageName)
    return target.TestAttr(Attribute.PUBLIC) || relation == ModulesPackageRelation.SAME_PACKAGE ||
        (target.TestAttr(Attribute.PROTECTED) && relation != ModulesPackageRelation.NONE) ||
        (target.TestAttr(Attribute.INTERNAL) &&
            (relation == ModulesPackageRelation.CHILD || relation == ModulesPackageRelation.SAME_PACKAGE))
}

private func TypeCheckReferenceEmitRefNotType(
    diag: BasicDiagnosticEngine,
    usage: Node,
    name: String,
    target: Decl
): Unit {
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_ref_not_be_type, usage,
        arguments: [name])
    let targetPos = target.GetBegin()
    if (targetPos.IsZero()) {
        builder.AddNote("found candidate")
    } else {
        builder.AddNote(targetPos, "found candidate")
    }
    builder.Emit()
}

private func TypeCheckReferenceIsNamespaceMemberAccessLegal(
    diag: BasicDiagnosticEngine,
    ma: MemberAccess,
    targetOfBaseDecl: Decl,
    target: Decl
): Bool {
    var valid = true
    let realTarget = GetRealTarget(targetOfBaseDecl)
    if (targetOfBaseDecl.astKind == ASTKind.PACKAGE_DECL && target.TestAttr(Attribute.GLOBAL)) {
        let packageName = TypeCheckReferencePackageNameOfAccessSite(ma)
        let targetPackage = target.fullPackageName
        if (!TypeCheckReferenceIsVisibleFromPackage(target, packageName)) {
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_package_internal_decl_obtain_illegal, ma, arguments: [
                    GetAccessLevelStr(target),
                    ma.field.Val(),
                    targetPackage
                ])
            builder.Emit()
            valid = false
        }
    } else if (realTarget.IsNominalDecl() && !IsExternalForeign(realTarget) &&
        target.TestAttr(Attribute.ABSTRACT)) {
        let strType = if (target.astKind == ASTKind.FUNC_DECL) { "function" } else { "property" }
        let builder = DiagnoseRefactor(diag,
            BasicDiagKindRefactor.sema_interface_call_with_unimplemented_call,
            ma, TypeCheckReferenceFieldRange(ma), arguments: [strType, ma.field.Val()])
        builder.Emit()
        valid = false
    }
    if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR) && ma.HasNonEmptyTypeArguments()) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_invalid_type_param_of_enum_member_access, ma, arguments: [ma.field.Val(), targetOfBaseDecl.identifier.Val()])
        builder.Emit()
        valid = false
    }
    return valid
}

extend TypeCheckerImpl {
    // C++ src/Sema/TypeCheckExpr.cpp:193-208 TypeCheckerImpl::CheckImmutableFuncAccessMutableFunc.
    func CheckImmutableFuncAccessMutableFunc(
        pos: Position,
        srcNode: Node,
        destNode: Decl,
        isLeftStructValue: Bool
    ): Unit {
        let accessMutableTarget =
            (destNode.astKind == ASTKind.FUNC_DECL && destNode.TestAttr(Attribute.MUT)) ||
            (destNode.astKind == ASTKind.PROP_DECL && isLeftStructValue &&
                (destNode as PropDecl).getOrThrow().isVar)
        let bothInstance = !srcNode.TestAttr(Attribute.STATIC) && !destNode.TestAttr(Attribute.STATIC)
        if ((let Some(fdSrc) <- (srcNode as FuncDecl)) && !fdSrc.TestAttr(Attribute.MUT) &&
            fdSrc.outerDecl.isSome() && bothInstance && !fdSrc.TestAttr(Attribute.CONSTRUCTOR) &&
            !fdSrc.TestAttr(Attribute.PRIMARY_CONSTRUCTOR) && accessMutableTarget) {
            let srcName = if (fdSrc.isGetter) { "get" } else { fdSrc.identifier.Val() }
            let dstName = if (destNode.astKind == ASTKind.PROP_DECL) {
                "set"
            } else {
                destNode.identifier.Val()
            }
            DiagnoseRefactor(diag.getOrThrow(), BasicDiagKindRefactor.sema_immutable_function_cannot_access_mutable_function, srcNode, pos, arguments: [srcName, dstName]).Emit()
        }
    }

    // C++ src/Sema/TypeCheckExpr.cpp:210-231 TypeCheckerImpl::CheckForbiddenFuncReferenceAccess.
    func CheckForbiddenFuncReferenceAccess(
        pos: Position,
        fd: FuncDecl,
        decl: Decl
    ): Unit {
        if (fd.outerDecl.isNone() || decl.outerDecl.isNone() || !IsDeclaredFuncOrProp(decl) ||
            decl.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.STATIC)) {
            return
        }
        let fdOuterDecl = fd.outerDecl.getOrThrow()
        let declOuterDecl = decl.outerDecl.getOrThrow()
        let inOpenClassCtor = fdOuterDecl.astKind == ASTKind.CLASS_DECL &&
            fd.TestAttr(Attribute.CONSTRUCTOR) &&
            fdOuterDecl.TestAnyAttr(Attribute.OPEN, Attribute.ABSTRACT)
        let useMemberInCtor = inOpenClassCtor &&
            decl.TestAnyAttr(Attribute.IN_CLASSLIKE, Attribute.IN_EXTEND)
        if (useMemberInCtor) {
            DiagnoseRefactor(diag.getOrThrow(), BasicDiagKindRefactor.sema_illegal_member_used_in_open_constructor, fd, pos, arguments: [DeclKindToString(decl), decl.identifier.Val(),
                    fdOuterDecl.identifier.Val()]).Emit()
        }
        if (fd.IsFinalizer() && typeManager.IsSubtype(
            fdOuterDecl.GetTy().getOrThrow(), declOuterDecl.GetTy().getOrThrow())) {
            let memberType = if (decl.TestAttr(Attribute.OBJ_C_FOREIGN) &&
                decl.TestAttr(Attribute.DESUGARED_FOREIGN_FIELD)) { "field of an Objective-C mirror"
            } else if (decl.astKind == ASTKind.PROP_DECL) { "property" } else { "function" }
            diag.getOrThrow().DiagnoseRefactor(
                BasicDiagKindRefactor.sema_instance_func_cannot_be_used_in_finalizer, pos, memberType).Emit()
        }
    }

    // C++ src/Sema/TypeCheckExpr/NameReferenceExpr.cpp:1158-1173 TypeCheckerImpl::CheckForbiddenMemberAccess.
    func CheckForbiddenMemberAccess(
        ctx: ASTContext,
        ma: MemberAccess,
        target: Decl
    ): Unit {
        let funcSrc = ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC, ma.scopeName)
        if ((let Some(baseExpr) <- ma.baseExpr) && (let Some(re) <- (UnwrapParenExpr(baseExpr) as RefExpr)) &&
            (let Some(funcSymbol) <- funcSrc)) {
            let isThisOrSuper = re.GetTy().isSome() && (re.isThis || re.isSuper)
            if (re.isThis) {
                let accessStructLeftValue = ma.TestAttr(Attribute.LEFT_VALUE) && re.GetTy().isSome() &&
                    re.GetTy().getOrThrow().IsStruct()
                CheckImmutableFuncAccessMutableFunc(ma.begin, funcSymbol.node.getOrThrow(), target,
                    accessStructLeftValue)
            }
            let funcDecl = (funcSymbol.node.getOrThrow() as FuncDecl).getOrThrow()
            if (isThisOrSuper) {
                let pos = if (ma.field.ZeroPos()) { ma.begin } else { ma.field.Begin() }
                CheckForbiddenFuncReferenceAccess(pos, funcDecl, target)
            }
        }
        if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
            DiagnoseRefactor(diag.getOrThrow(), BasicDiagKindRefactor.sema_invalid_enum_member_access, ma).Emit()
        }
        if (target.astKind == ASTKind.VAR_DECL && ma.HasNonEmptyTypeArguments() && ma.isAlone) {
            DiagnoseRefactor(diag.getOrThrow(), BasicDiagKindRefactor.sema_generic_argument_no_match, ma).Emit()
        }
    }
}

public func TypeCheckReferenceCheckStaticMemberAccessLegality(
    diag: BasicDiagnosticEngine,
    ma: MemberAccess,
    target: Decl
): Bool {
    var valid = true
    if (let Some(baseExpr) <- ma.baseExpr) {
        if (let Some(targetOfBase) <- baseExpr.GetTarget()) {
            if (!TypeCheckReferenceIsNamespaceMemberAccessLegal(diag, ma, targetOfBase, target)) {
                valid = false
            }
        }
    }
    if (ma.isAlone && target.IsTypeDecl()) {
        TypeCheckReferenceEmitRefNotType(diag, ma, ma.field.Val(), target)
        valid = false
    }
    return valid
}

public func CheckInstanceMemberAccessLegality(
    diag: BasicDiagnosticEngine,
    _: TypeManager,
    impl: TypeCheckerImpl,
    ctx: ASTContext,
    ma: MemberAccess,
    target: Decl
): Bool {
    var valid = true
    // C++ src/Sema/TypeCheckReference.cpp:718-723 CheckInstanceMemberAccessLegality.
    impl.CheckForbiddenMemberAccess(ctx, ma, target)
    impl.CheckLetInstanceAccessMutableFunc(diag, ctx, ma, target)
    if (let Some(receiver) <- GetThisOrSuper(ma.baseExpr)) {
        if (receiver.isSuper && target.TestAttr(Attribute.ABSTRACT)) {
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_abstract_method_cannot_be_accessed_directly, ma, arguments: [target.identifier.Val()])
            builder.Emit()
            valid = false
        }
    }
    return valid
}

public func TypeCheckReferenceCheckAccessLegalityOfMemberAccess(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    impl: TypeCheckerImpl,
    ctx: ASTContext,
    ma: MemberAccess
): Bool {
    let declOpt: Option<Decl> = if (let Some(value) <- ma.target) {
        Some(value)
    } else if ((let Some(targets) <- ma.GetTargetsOrNone()) && !targets.isEmpty()) {
        match (targets[0]) {
            case Some(funcDecl) => Some(funcDecl)
            case None => None
        }
    } else {
        None
    }
    if (let None <- declOpt) {
        return true
    }
    if (let None <- ma.baseExpr) {
        return true
    }
    var decl = declOpt.getOrThrow()
    if (decl.astKind == ASTKind.PACKAGE_DECL) {
        return true
    }
    if (let Some(funcDecl) <- (decl as FuncDecl)) {
        if (let Some(propDecl) <- funcDecl.propDecl) {
            decl = propDecl
        }
    }
    var valid = true
    if (decl.IsFunc()) {
        if (ma.isAlone) {
            let candidates = ArrayList<Decl>()
            candidates.add(decl)
            if (let None <- CheckFuncAccessControl(diag, tm, ctx, ma, candidates,
                importManager: impl.importManager)) {
                valid = false
            }
            // Operands of a composition expression (`f ~> g`) are name references as well.
            if (decl.TestAnyAttr(Attribute.UNSAFE, Attribute.INTRINSIC)) {
                let builder = DiagnoseRefactor(diag,
                    BasicDiagKindRefactor.sema_func_can_only_be_called, ma,
                    if (decl.TestAttr(Attribute.UNSAFE)) { "unsafe" } else { "intrinsic" })
                builder.Emit()
                valid = false
            }
        }
    } else if (!CheckNonFuncAccessControl(diag, tm, ctx, ma, decl,
        importManager: impl.importManager)) {
        valid = false
    }

    let baseExpr = ma.baseExpr.getOrThrow()
    let targetOfBase = baseExpr.GetTarget()
    let isStaticAccessByName = if (let Some(baseTarget) <- targetOfBase) {
        baseTarget.IsTypeDecl() && GetThisOrSuper(baseExpr).isNone()
    } else {
        false
    }
    if (decl.IsTypeDecl() || decl.TestAttr(Attribute.GLOBAL) || decl.TestAttr(Attribute.STATIC) ||
        isStaticAccessByName) {
        if (!TypeCheckReferenceCheckStaticMemberAccessLegality(diag, ma, decl)) {
            valid = false
        }
    } else if (!CheckInstanceMemberAccessLegality(diag, tm, impl, ctx, ma, decl)) {
        valid = false
    }
    return valid
}

private func TypeCheckReferencePrimaryTargetOfRefExpr(re: RefExpr): Option<Decl> {
    if (let Some(target) <- re.ref.target) {
        return Some(target)
    }
    if ((let Some(targets) <- re.ref.GetTargetsOrNone()) && !targets.isEmpty()) {
        return targets[0]
    }
    return None
}

private func TypeCheckReferenceCopyTargetsOrSingle(candidates: Option<ArrayList<Option<Decl>>>, fallback: Decl): ArrayList<Decl> {
    let out = ArrayList<Decl>()
    if ((let Some(targets) <- candidates) && !targets.isEmpty()) {
        for (target in targets) {
            out.add(target.getOrThrow())
        }
    } else {
        out.add(fallback)
    }
    return out
}

public func TypeCheckReferenceCheckAccessLegalityOfRefExpr(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    impl: TypeCheckerImpl,
    ctx: ASTContext,
    re: RefExpr
): Bool {
    if (re.isThis || re.isSuper) {
        return true
    }
    if (let None <- TypeCheckReferencePrimaryTargetOfRefExpr(re)) {
        return true
    }
    var decl = TypeCheckReferencePrimaryTargetOfRefExpr(re).getOrThrow()
    if (decl.astKind == ASTKind.PACKAGE_DECL) {
        return true
    }
    if (let Some(funcDecl) <- (decl as FuncDecl)) {
        if (let Some(propDecl) <- funcDecl.propDecl) {
            decl = propDecl
        }
    }
    // C++ src/Sema/TypeCheckReference.cpp:600-608 CheckAccessLegalityOfRefExpr.
    if (let Some(funcSrc) <- ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC, re.scopeName)) {
        if (let Some(outerFd) <- (funcSrc.node.getOrThrow() as FuncDecl)) {
            let accessStructLeftValue = re.TestAttr(Attribute.LEFT_VALUE) && outerFd.funcBody.isSome() &&
                outerFd.funcBody.getOrThrow().parentStruct.isSome()
            impl.CheckImmutableFuncAccessMutableFunc(re.begin, outerFd, decl, accessStructLeftValue)
            impl.CheckForbiddenFuncReferenceAccess(re.begin, outerFd, decl)
        }
    }
    var valid = true
    if (decl.IsFunc()) {
        impl.CheckImplicitRefAccessMutableFunc(diag, ctx, re, decl)
        if (re.isAlone) {
            let candidates = TypeCheckReferenceCopyTargetsOrSingle(re.ref.GetTargetsOrNone(), decl)
            if (let None <- CheckFuncAccessControl(diag, tm, ctx, re, candidates,
                importManager: impl.importManager)) {
                valid = false
            }
            // Operands of a composition expression (`f ~> g`) are name references as well.
            if (decl.TestAnyAttr(Attribute.UNSAFE, Attribute.INTRINSIC)) {
                let builder = DiagnoseRefactor(diag,
                    BasicDiagKindRefactor.sema_func_can_only_be_called, re,
                    if (decl.TestAttr(Attribute.UNSAFE)) { "unsafe" } else { "intrinsic" })
                builder.Emit()
                valid = false
            }
        }
    } else if (!CheckNonFuncAccessControl(diag, tm, ctx, re, decl,
        importManager: impl.importManager)) {
        valid = false
    }
    // C++ src/Sema/TypeCheckReference.cpp:621-628 CheckAccessLegalityOfRefExpr.
    if ((re.ref.GetTargetsOrNone().map({ targets => targets.size }) ?? 0) <= 1) {
        let _ = IsLegalAccessFromStaticFunc(tm, Some(diag), ctx, re, decl)
    }
    if (re.isAlone && decl.IsTypeDecl()) {
        TypeCheckReferenceEmitRefNotType(diag, re, re.ref.identifier.Val(), decl)
        valid = false
    }
    CheckInvalidRefInCFunc(ctx, re, decl, diag)
    return valid
}

public func CheckThisOrSuperInInitializer(
    diag: BasicDiagnosticEngine,
    node: Node,
    re: RefExpr
): Bool {
    if (node.astKind != ASTKind.VAR_DECL) {
        return true
    }
    if (node.TestAttr(Attribute.STATIC)) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_this_or_super_not_allowed_to_initialize_static_member, re, arguments: [re.ref.identifier.Val()])
        builder.Emit()
        return false
    }
    if (re.isSuper || (re.isThis && re.isAlone)) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_this_or_super_not_allowed_to_initialize_non_static_member, re, arguments: [re.ref.identifier.Val()])
        builder.Emit()
        return false
    }
    return true
}

private func CheckUsageOfThis(
    diag: BasicDiagnosticEngine,
    ctx: ASTContext,
    re: RefExpr
): Bool {
    if (let None <- TypeCheckReferenceGetCurInheritableDecl(ctx, re.scopeName)) {
        return true
    }
    let outerDecl = TypeCheckReferenceGetCurInheritableDecl(ctx, re.scopeName).getOrThrow()
    let curFuncBodyOpt = TypeCheckReferenceGetCurFuncBody(ctx, re.scopeName)
    var valid = true
    if (let Some(curFuncBody) <- curFuncBodyOpt) {
        if (curFuncBody.TestAttr(Attribute.STATIC)) {
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_static_members_cannot_call_members, re, re.begin, arguments: [re.ref.identifier.Val()])
            builder.Emit()
            valid = false
        }
    }
    if (outerDecl.astKind == ASTKind.INTERFACE_DECL) {
        if (let Some(_) <- re.callOrPattern) {
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_illegal_this_in_interface, re)
            builder.Emit()
            valid = false
        }
    }

    let outMostFuncSymbolOpt = ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC_LIKE, re.scopeName)
    var outMostFuncOpt: Option<FuncDecl> = None
    if (let Some(outMostFuncSymbol) <- outMostFuncSymbolOpt) {
        if (let Some(outMostNode) <- outMostFuncSymbol.node) {
            outMostFuncOpt = outMostNode as FuncDecl
        }
    }
    var insideConstructor = false
    if (let Some(outMostFunc) <- outMostFuncOpt) {
        insideConstructor = IsInstanceConstructor(outMostFunc)
        var lambdaOrNestedFuncInMutFunc = false
        if (let Some(curFuncBody) <- curFuncBodyOpt) {
            lambdaOrNestedFuncInMutFunc = IsNestedInMutFunc(curFuncBody, outMostFunc)
        }
        if (lambdaOrNestedFuncInMutFunc) {
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_capture_this_or_instance_field_in_func, re, arguments: [
                    re.ref.identifier.Val(),
                    "mutable function '" + outMostFunc.identifier.Val() + "'"
                ])
            builder.Emit()
            valid = false
        }
        let referenceNotAllowed = re.isAlone &&
            (outMostFunc.TestAttr(Attribute.MUT) || outMostFunc.IsFinalizer() ||
            (insideConstructor && IsInheritableClass(outerDecl)))
        if (referenceNotAllowed) {
            let info = if (outMostFunc.TestAttr(Attribute.MUT)) {
                "mutable function '" + outMostFunc.identifier.Val() + "'"
            } else if (outMostFunc.IsFinalizer()) {
                "finalizer"
            } else {
                "constructor of " + (if (outerDecl.TestAttr(Attribute.OPEN)) { "open" } else { "abstract" }) + " class"
            }
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_use_this_as_an_expression_in_func, re, arguments: [info])
            builder.Emit()
            valid = false
        }
    }

    var referenceInStruct = false
    if (outerDecl.astKind == ASTKind.STRUCT_DECL) {
        if (let None <- re.callOrPattern) {
            referenceInStruct = true
        }
    }
    if (referenceInStruct) {
        var notInConstructor = false
        if (let Some(curFuncBody) <- curFuncBodyOpt) {
            if (let Some(curFuncDecl) <- curFuncBody.funcDecl) {
                notInConstructor = !curFuncDecl.TestAttr(Attribute.CONSTRUCTOR)
            } else {
                notInConstructor = true
            }
        }
        if (notInConstructor && insideConstructor) {
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_illegal_capture_this, re, arguments: ["struct"]).Emit()
            valid = false
        }
        var inInvalidCtx = false
        if (let None <- curFuncBodyOpt) {
            inInvalidCtx = true
        } else if (let Some(outMostFuncSymbol) <- outMostFuncSymbolOpt) {
            if (outMostFuncSymbol.astKind == ASTKind.LAMBDA_EXPR) {
                inInvalidCtx = true
            }
        }
        if (inInvalidCtx) {
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_illegal_this_outside_struct_constructor, re)
            builder.Emit()
            valid = false
        }
    }
    var referenceInInitializer = false
    if (let None <- curFuncBodyOpt) {
        referenceInInitializer = !ctx.currentCheckingNodes.isEmpty()
    }
    if (referenceInInitializer) {
        let currentNode = ctx.currentCheckingNodes[ctx.currentCheckingNodes.size - 1]
        valid = CheckThisOrSuperInInitializer(diag, currentNode, re) && valid
    }
    CheckInvalidRefInCFunc(ctx, re, diag)
    return valid
}

private func CheckUsageOfSuper(
    diag: BasicDiagnosticEngine,
    ctx: ASTContext,
    re: RefExpr
): Bool {
    if (let None <- GetCurInheritableDecl(ctx, re.scopeName)) {
        return true
    }
    let outerDecl = GetCurInheritableDecl(ctx, re.scopeName).getOrThrow()
    let curFuncBodyOpt = GetCurFuncBody(ctx, re.scopeName)
    var valid = true
    if (let Some(curFuncBody) <- curFuncBodyOpt) {
        if (curFuncBody.TestAttr(Attribute.STATIC)) {
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_static_members_cannot_call_members, re, re.begin, arguments: [re.ref.identifier.Val()])
            builder.Emit()
            valid = false
        }
    }
    if (outerDecl.astKind == ASTKind.INTERFACE_DECL) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_use_super_in_interface, re, re.begin)
        builder.Emit()
        valid = false
    }
    if (outerDecl.astKind == ASTKind.EXTEND_DECL) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_extend_use_super, re)
        builder.Emit()
        valid = false
    } else if (outerDecl.astKind != ASTKind.CLASS_DECL) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_super_use_error_inside_non_class, re, re.begin)
        builder.Emit()
        valid = false
    } else if (re.isAlone) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_illegal_super_alone, re)
        builder.Emit()
        valid = false
    }
    var referenceInInitializer = false
    if (let None <- curFuncBodyOpt) {
        referenceInInitializer = !ctx.currentCheckingNodes.isEmpty()
    }
    if (referenceInInitializer) {
        let currentNode = ctx.currentCheckingNodes[ctx.currentCheckingNodes.size - 1]
        valid = CheckThisOrSuperInInitializer(diag, currentNode, re) && valid
    }
    CheckInvalidRefInCFunc(ctx, re, diag)
    return valid
}

public func TypeCheckReferenceCheckLegalityIsSkip(node: Node): Bool {
    if (node.astKind == ASTKind.PRIMARY_CTOR_DECL || node.astKind == ASTKind.ANNOTATION) {
        return true
    }
    if (node.astKind == ASTKind.FUNC_DECL || node.astKind == ASTKind.PROP_DECL) {
        return node.TestAttr(Attribute.FROM_COMMON_PART)
    }
    if (node.astKind == ASTKind.FUNC_ARG) {
        return node.TestAttr(Attribute.HAS_INITIAL)
    }
    return false
}

// Function types carry their parameter and return types in typeArgs.
public func HasLocalSignature(ty: Ty): Bool {
    if (ty.typeArgs.isEmpty() && !ty.IsFunc()) { return false }
    return HasLocalSignature(ty, HashSet<Ptr<Ty>>())
}

private func HasLocalSignature(ty: Ty, seen: HashSet<Ptr<Ty>>): Bool {
    if (!seen.add(Ptr<Ty>(ty))) { return false }
    if (let Some(ft) <- (ty as FuncTy)) {
        if (ft.retMode != ASTMode.NOT) { return true }
        for (i in 0..ft.paramTys.size) {
            if (ft.ParamMode(i) != ASTMode.NOT) { return true }
        }
    }
    for (arg in ty.typeArgs) {
        if (HasLocalSignature(arg, seen)) { return true }
    }
    return false
}

// An API which only a client with local mode enabled can name: its own mode or its signature is local.
public func IsDisabledLocalAPI(decl: Decl): Bool {
    let mode = if (let Some(pd) <- (decl as PropDecl)) {
        PropertyMode(pd)
    } else if (let Some(fd) <- (decl as FuncDecl)) {
        GetReceiverMode(fd)
    } else if (decl is VarDecl) {
        decl.resolvedMode
    } else { ASTMode.NOT }
    return mode == ASTMode.FULL || (decl.GetTy().map({ ty => HasLocalSignature(ty) }) ?? false)
}

private func HasLocalSignatureCached(ty: Ty, signatures: HashMap<Ptr<Ty>, Bool>): Bool {
    if (ty.typeArgs.isEmpty() && !ty.IsFunc()) { return false }
    let key = Ptr<Ty>(ty)
    if (let Some(found) <- signatures.get(key)) { return found }
    let found = HasLocalSignature(ty)
    signatures[key] = found
    return found
}

private func LocalModeEnabled(impl: TypeCheckerImpl): Bool {
    return if (let Some(instance) <- impl.ci) { instance.globalOptions.enableLocalMode } else { false }
}

// ResolveNames has expanded aliases on the use-site Type. Visit the source
// files, not the imported declarations, and include signatures without bodies
// or expression references (and children skipped by expression legality).
public func CheckLocalTypeReferences(diag: BasicDiagnosticEngine, impl: TypeCheckerImpl, pkg: Package): Unit {
    if (LocalModeEnabled(impl)) { return }
    let signatures = HashMap<Ptr<Ty>, Bool>()
    for (file in pkg.files) {
        let _ = Walker(file, visitPre: { node: Node =>
            if (node.astKind == ASTKind.REF_TYPE || node.astKind == ASTKind.QUALIFIED_TYPE) {
                if ((let Some(ty) <- node.GetTy()) && HasLocalSignatureCached(ty, signatures)) {
                    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_local_api_disabled, node,
                        arguments: [node.ToString()]).Emit()
                    return VisitAction.SKIP_CHILDREN
                }
            }
            return VisitAction.WALK_CHILDREN
        }).Walk()
    }
}

private func CheckLegalityOfReferenceForNameReferenceExpr(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    impl: TypeCheckerImpl,
    ctx: ASTContext,
    nameRef: NameReferenceExpr
): Unit {
    if (!LocalModeEnabled(impl) && (let Some(decl) <- nameRef.GetTarget()) && IsDisabledLocalAPI(decl)) {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_local_api_disabled, nameRef,
            arguments: [decl.identifier.Val()]).Emit()
    }
    if (nameRef.HasNonEmptyInstantiationTypes()) {
        let _ = impl.CheckInstTypeCompleteness(ctx, nameRef)
    }
    if (let Some(refExpr) <- (nameRef as RefExpr)) {
        if (refExpr.isThis) {
            let _ = CheckUsageOfThis(diag, ctx, refExpr)
        } else if (refExpr.isSuper) {
            let _ = CheckUsageOfSuper(diag, ctx, refExpr)
        } else {
            let _ = TypeCheckReferenceCheckAccessLegalityOfRefExpr(diag, tm, impl, ctx, refExpr)
        }
    }
}

// C++ src/Sema/TypeCheckAccess.cpp:199-231.
private func CheckIllegalMemberHelper(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    reportThis: Bool,
    errorStr: String,
    nre: NameReferenceExpr
): Unit {
    if (let None <- nre.GetTarget()) {
        return
    }
    let target = nre.GetTarget().getOrThrow()
    if (let None <- target.outerDecl) {
        return
    }
    let targetOuter = target.outerDecl.getOrThrow()
    let isMemberDecl = target.astKind == ASTKind.VAR_DECL || target.astKind == ASTKind.PROP_DECL ||
        target.astKind == ASTKind.FUNC_DECL
    let isInstanceMember = isMemberDecl && targetOuter.IsNominalDecl() &&
        !target.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.ENUM_CONSTRUCTOR, Attribute.STATIC)
    if (!isInstanceMember) {
        return
    }
    if (let None <- ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, nre.scopeName)) {
        return
    }
    if (let None <- ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, target.scopeName)) {
        return
    }
    let exprStruct = ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, nre.scopeName).getOrThrow()
    let declStruct = ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, target.scopeName).getOrThrow()
    let inSameDecl = SameSymbol(exprStruct, declStruct)
    var identifier = ""
    var pos = nre.GetBegin()
    if (nre.astKind == ASTKind.REF_EXPR) {
        identifier = (nre as RefExpr).getOrThrow().ref.identifier.Val()
    } else {
        let memberAccess = (nre as MemberAccess).getOrThrow()
        identifier = memberAccess.field.Val()
        pos = memberAccess.GetFieldPos()
    }
    if (inSameDecl && reportThis) {
        diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_assignment_of_member_variable_cannot_use_this_or_super, pos, arguments: [identifier, errorStr]).Emit()
    } else if (!inSameDecl) {
        let exprStructTy = exprStruct.node.getOrThrow().GetTy().getOrThrow()
        if (tm.IsSubtype(exprStructTy, exprStructTy)) {
            diag.DiagnoseRefactor(BasicDiagKindRefactor.sema_assignment_of_member_variable_cannot_use_this_or_super, pos, arguments: [identifier, errorStr]).Emit()
        }
    }
}

// C++ src/Sema/TypeCheckAccess.cpp:169-197.
private func CheckIllegalMemberWalker(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    node: Node,
    reportThis: Bool,
    errorStr: String
): Unit {
    let walker = Walker(node, visitPre: { current: Node =>
        if (let Some(refExpr) <- (current as RefExpr)) {
            if (reportThis && refExpr.isThis && refExpr.isAlone) {
                DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_assignment_of_member_variable_cannot_use_this_or_super, refExpr, arguments: [refExpr.ref.identifier.Val(), errorStr]).Emit()
            }
            CheckIllegalMemberHelper(diag, tm, ctx, reportThis, errorStr, refExpr)
            return VisitAction.WALK_CHILDREN
        }
        if (let Some(memberAccess) <- (current as MemberAccess)) {
            if (let Some(refExpr) <- GetThisOrSuper(memberAccess.baseExpr)) {
                if ((refExpr.isThis && reportThis) || refExpr.isSuper) {
                    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_assignment_of_member_variable_cannot_use_this_or_super, memberAccess, arguments: [refExpr.ref.identifier.Val(), errorStr]).Emit()
                } else {
                    CheckIllegalMemberHelper(diag, tm, ctx, reportThis, errorStr, memberAccess)
                }
                return VisitAction.SKIP_CHILDREN
            }
            // Descend into the receiver chain so nested accesses such as this.a.b are checked as well.
            return VisitAction.WALK_CHILDREN
        }
        return VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
}

// C++ src/Sema/TypeCheckAccess.cpp:144-167.
private func CheckMemberAccessInCtorParamOrCtorArg(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    fd: FuncDecl
): Unit {
    if (let None <- fd.funcBody) {
        return
    }
    let funcBody = fd.funcBody.getOrThrow()
    for (paramList in funcBody.paramLists) {
        for (param in paramList.params) {
            if (let Some(assignment) <- param.assignment) {
                CheckIllegalMemberWalker(
                    diag, tm, ctx, assignment, true, "default parameter value of the constructor")
            }
        }
    }
    let hasConstructorCall = match (fd.constructorCall) {
        case ConstructorCall.NONE => false
        case ConstructorCall.OTHER_INIT => true
        case ConstructorCall.SUPER => true
    }
    if (hasConstructorCall && !funcBody.body.getOrThrow().body.isEmpty()) {
        let body = funcBody.body.getOrThrow()
        if (let Some(callExpr) <- (body.body[0] as CallExpr)) {
            if (let None <- callExpr.baseFunc) {
                return
            }
            if (let None <- (callExpr.baseFunc.getOrThrow() as RefExpr)) {
                return
            }
            let refExpr = (callExpr.baseFunc.getOrThrow() as RefExpr).getOrThrow()
            if (!refExpr.isThis && !refExpr.isSuper) {
                return
            }
            for (arg in callExpr.args) {
                CheckIllegalMemberWalker(diag, tm, ctx, arg, refExpr.isThis, "arguments of constructor call")
            }
        }
    }
}

private func TypeCheckReferenceCheckLegalityForExpr(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    impl: TypeCheckerImpl,
    ctx: ASTContext,
    walkerID: UInt32,
    expr: Expr
): VisitAction {
    if (let Some(desugarExpr) <- expr.desugarExpr) {
        TypeCheckReferenceCheckLegalityOfReferenceInternal(diag, tm, impl, ctx, desugarExpr, walkerID)
        return VisitAction.SKIP_CHILDREN
    }
    if (let Some(nameRef) <- (expr as NameReferenceExpr)) {
        CheckLegalityOfReferenceForNameReferenceExpr(diag, tm, impl, ctx, nameRef)
        return VisitAction.WALK_CHILDREN
    }
    if (let Some(assignExpr) <- (expr as AssignExpr)) {
        if (let Some(leftValue) <- assignExpr.leftValue) {
            CheckMutationInStruct(diag, ctx, leftValue)
        }
    } else if (let Some(incOrDecExpr) <- (expr as IncOrDecExpr)) {
        if (let Some(targetExpr) <- incOrDecExpr.expr) {
            CheckMutationInStruct(diag, ctx, targetExpr)
        }
    }
    return VisitAction.WALK_CHILDREN
}

private func TypeCheckReferenceCheckLegalityOfReferenceInternal(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    impl: TypeCheckerImpl,
    ctx: ASTContext,
    root: Node,
    walkerID: UInt32
): Unit {
    let walker = Walker(root, walkerID, visitPre: { current: Node =>
        if (TypeCheckReferenceCheckLegalityIsSkip(current)) {
            return VisitAction.SKIP_CHILDREN
        }
        if (current.astKind == ASTKind.VAR_DECL) {
            ctx.currentCheckingNodes.add(current)
        }
        // A callee is not a standalone name reference. Some calls are created after collecting, e.g. the right operand
        // of a pipeline expression `x |> f` becomes the callee of `f(x)`.
        if (let Some(callExpr) <- (current as CallExpr)) {
            if (let Some(baseFunc) <- callExpr.baseFunc) {
                SetIsNotAlone(baseFunc)
            }
        }
        // C++ src/Sema/TypeCheckReference.cpp:819-823.
        if (let Some(lambdaExpr) <- (current as LambdaExpr)) {
            if (lambdaExpr.GetTy().getOrThrow().IsCFunc()) {
                if (let Some(outerDecl) <- GetCurInheritableDecl(ctx, lambdaExpr.scopeName)) {
                    DesugarStaticRefCall2MemberAccessInCFuncLam(tm, lambdaExpr, outerDecl.GetTy().getOrThrow())
                }
            }
        }
        if (let Some(expr) <- (current as Expr)) {
            return TypeCheckReferenceCheckLegalityForExpr(diag, tm, impl, ctx, walkerID, expr)
        }
        if (let Some(funcArg) <- (current as FuncArg)) {
            if (funcArg.withInout) {
                if (let Some(argExpr) <- funcArg.expr) {
                    CheckMutationInStruct(diag, ctx, argExpr)
                }
            }
        } else if (let Some(funcDecl) <- (current as FuncDecl)) {
            if (IsInstanceConstructor(funcDecl)) {
                CheckMemberAccessInCtorParamOrCtorArg(diag, tm, ctx, funcDecl)
            }
        } else if (let Some(inheritable) <- (current as InheritableDecl)) {
            impl.CheckInheritedTypeArgs(ctx, inheritable)
        }
        return VisitAction.WALK_CHILDREN
    }, visitPost: { current: Node =>
        if (current.astKind == ASTKind.VAR_DECL && !ctx.currentCheckingNodes.isEmpty()) {
            ctx.currentCheckingNodes.remove(at: ctx.currentCheckingNodes.size - 1)
        }
        if (let Some(memberAccess) <- (current as MemberAccess)) {
            let _ = TypeCheckReferenceCheckAccessLegalityOfMemberAccess(diag, tm, impl, ctx, memberAccess)
        }
        return VisitAction.KEEP_DECISION
    })
    let _ = walker.Walk()
}

// C++ src/Sema/Desugar/DesugarInTypeCheck.cpp:690-726.
private func DesugarRef2MemberAccess(
    typeManager: TypeManager,
    target: Decl,
    field: RefExpr,
    curTopDeclTy: Ty
): Option<MemberAccess> {
    let targetOuterDecl = target.outerDecl.getOrThrow()
    let baseExpr = RefExpr()
    baseExpr.ref.identifier = targetOuterDecl.identifier
    let targetOuterDeclTys = Promotion(typeManager).Promote(curTopDeclTy, targetOuterDecl.GetTy().getOrThrow())
    if (targetOuterDeclTys.values.isEmpty()) {
        return None
    }
    baseExpr.SetTy(targetOuterDeclTys.values.iterator().next().getOrThrow())
    baseExpr.SetTarget(Some(targetOuterDecl))
    baseExpr.isAlone = false
    baseExpr.EnableAttr(Attribute.COMPILER_ADD)
    CopyBasicInfo(field, baseExpr)

    let baseFunc = MemberAccess()
    baseFunc.baseExpr = Some(baseExpr)
    baseFunc.field = field.ref.identifier
    baseFunc.SetTy(field.GetTy().getOrThrow())
    baseFunc.SetTarget(Some(target))
    baseFunc.EnableAttr(Attribute.COMPILER_ADD)
    baseFunc.leftAnglePos = field.leftAnglePos
    if (let Some(typeArguments) <- field.GetTypeArgumentsOrNone()) {
        for (typeArgument in typeArguments) {
            baseFunc.typeArguments.add(typeArgument)
        }
    }
    baseFunc.rightAnglePos = field.rightAnglePos
    if (let Some(instantiationTypes) <- field.GetInstantiationTypesOrNone()) {
        for (instTy in instantiationTypes) {
            baseFunc.instTys.add(instTy)
        }
    }
    field.ClearInstantiationTypes()
    baseFunc.matchedParentTy = field.matchedParentTy
    baseFunc.aliasTarget = field.aliasTarget
    baseFunc.isAlone = field.isAlone
    baseFunc.compilerAddedTyArgs = field.compilerAddedTyArgs
    CopyBasicInfo(field, baseFunc)
    AddCurFile(baseFunc, file: field.curFile)
    return Some(baseFunc)
}

// C++ src/Sema/Desugar/DesugarInTypeCheck.cpp:728-761.
private func DesugarStaticRefCall2MemberAccessInCFuncLam(
    typeManager: TypeManager,
    lambdaExpr: LambdaExpr,
    curTopDeclTy: Ty
): Unit {
    if (!lambdaExpr.GetTy().getOrThrow().IsCFunc()) {
        return
    }
    let _ = Walker(lambdaExpr, visitPre: { node: Node =>
        if (let Some(callExpr) <- (node as CallExpr)) {
            if (let Some(baseFunc) <- callExpr.baseFunc) {
                if (baseFunc.astKind == ASTKind.REF_EXPR && (let None <- callExpr.desugarExpr)) {
                    let target = baseFunc.GetTarget()
                    var targetIsStaticInOpenDecl = false
                    if (let Some(targetDecl) <- target) {
                        if (targetDecl.TestAttr(Attribute.STATIC) && (let Some(outerDecl) <- targetDecl.outerDecl)) {
                            targetIsStaticInOpenDecl = outerDecl.IsOpen()
                        }
                    }
                    if (!targetIsStaticInOpenDecl) {
                        return VisitAction.WALK_CHILDREN
                    }
                    let refExpr = (baseFunc as RefExpr).getOrThrow()
                    let clonedCallExpr = (ASTCloner.Clone(callExpr) as CallExpr).getOrThrow()
                    if (let Some(desugaredBaseFunc) <- DesugarRef2MemberAccess(
                        typeManager, target.getOrThrow(), refExpr, curTopDeclTy)) {
                        clonedCallExpr.baseFunc = Some(desugaredBaseFunc)
                        callExpr.desugarExpr = Some(clonedCallExpr)
                    }
                }
            }
        } else if (let Some(refExpr) <- (node as RefExpr)) {
            if (refExpr.isAlone && (let None <- refExpr.desugarExpr)) {
                let target = refExpr.GetTarget()
                var targetIsStaticPropInOpenDecl = false
                if (let Some(targetDecl) <- target) {
                    if (targetDecl.astKind == ASTKind.PROP_DECL && targetDecl.TestAttr(Attribute.STATIC) &&
                        (let Some(outerDecl) <- targetDecl.outerDecl)) {
                        targetIsStaticPropInOpenDecl = outerDecl.IsOpen()
                    }
                }
                if (!targetIsStaticPropInOpenDecl) {
                    return VisitAction.WALK_CHILDREN
                }
                if (let Some(desugaredRef) <- DesugarRef2MemberAccess(
                    typeManager, target.getOrThrow(), refExpr, curTopDeclTy)) {
                    refExpr.desugarExpr = Some(desugaredRef)
                }
            }
        }
        return VisitAction.WALK_CHILDREN
    }).Walk()
}

public func TypeCheckReferenceCheckLegalityOfReference(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    impl: TypeCheckerImpl,
    ctx: ASTContext,
    root: Node
): Unit {
    TypeCheckReferenceCheckLegalityOfReferenceInternal(diag, tm, impl, ctx, root, GetNextWalkerID())
}

public func TypeCheckReferenceAddFuncTargetsForMemberAccess(memberAccess: MemberAccess, targets: ArrayList<Decl>): Unit {
    memberAccess.ClearTargets()
    for (target in targets) {
        if (memberAccess.isPattern || target.astKind == ASTKind.FUNC_DECL) {
            let funcTarget = (target as FuncDecl).getOrThrow()
            var exists = false
            if (let Some(existingTargets) <- memberAccess.GetTargetsOrNone()) {
                for (candidate in existingTargets) {
                    if (SameDecl(candidate.getOrThrow(), funcTarget)) {
                        exists = true
                        break
                    }
                }
            }
            if (!exists) {
                memberAccess.targets.add(Some(funcTarget))
            }
        }
    }
}

public func TypeCheckReferenceDiagnoseKindOfFuncDecl(target: FuncDecl): String {
    if (target.TestAttr(Attribute.CONSTRUCTOR)) {
        return "constructor"
    }
    if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
        if (let Some(outer) <- target.outerDecl) {
            return "enum '" + outer.identifier.Val() + "' constructor"
        }
        return "enum constructor"
    }
    if (target.op != TokenKind.ILLEGAL) {
        return "operator"
    }
    return "function"
}

public func TypeCheckReferenceDiagnoseKindOfVarDecl(target: VarDecl): String {
    if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
        if (let Some(outer) <- target.outerDecl) {
            return "enum '" + outer.identifier.Val() + "' constructor"
        }
        return "enum constructor"
    }
    return "variable"
}

public func TypeCheckReferenceKindOfDeprecatedDeclaration(
    usage: Node,
    target: Decl
): Option<String> {
    if (target.astKind == ASTKind.CLASS_DECL) {
        return Some("class")
    }
    if (target.astKind == ASTKind.INTERFACE_DECL) {
        return Some("interface")
    }
    if (target.astKind == ASTKind.STRUCT_DECL) {
        return Some("struct")
    }
    if (target.astKind == ASTKind.ENUM_DECL) {
        return Some("enum")
    }
    if (target.astKind == ASTKind.PROP_DECL) {
        return Some("property")
    }
    if (target.astKind == ASTKind.MACRO_DECL) {
        return Some("macro")
    }
    if (target.astKind == ASTKind.TYPE_ALIAS_DECL) {
        return Some("type alias")
    }
    if (target.astKind == ASTKind.VAR_DECL) {
        if (let Some(varDecl) <- (target as VarDecl)) {
            return Some(TypeCheckReferenceDiagnoseKindOfVarDecl(varDecl))
        }
        return Some("variable")
    }
    if (target.astKind == ASTKind.FUNC_DECL) {
        if (target.TestAttr(Attribute.MACRO_FUNC)) {
            return None
        }
        if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
            if (let Some(memberAccess) <- (usage as MemberAccess)) {
                if (memberAccess.isPattern) {
                    return None
                }
            }
        }
        if (let Some(funcDecl) <- (target as FuncDecl)) {
            if (funcDecl.isSetter) {
                return Some("property setter of")
            }
            return Some(TypeCheckReferenceDiagnoseKindOfFuncDecl(funcDecl))
        }
        return None
    }
    if (target.astKind == ASTKind.FUNC_PARAM) {
        if (target.TestAttr(Attribute.HAS_INITIAL)) {
            return Some("function parameter")
        }
    }
    return None
}

public func TypeCheckReferenceFindDeprecatedAnnotation(target: Decl): Option<Annotation> {
    if (let Some(annotations) <- target.GetAnnotationsOrNone()) {
        for (annotation in annotations) {
            if (annotation.kind == AstAnnotationKind.DEPRECATED) {
                return Some(annotation)
            }
        }
    }
    return None
}

private func TypeCheckReferenceExtractDeprecatedArguments(annotation: Annotation): (String, String, Bool) {
    var message = ""
    var since = "."
    var strict = false
    for (arg in annotation.args) {
        if (let Some(expr) <- arg.expr) {
            if (let Some(lit) <- (expr as LitConstExpr)) {
                if (arg.name.Empty() || arg.name.Val() == "message") {
                    message = " " + lit.stringValue
                } else if (arg.name.Val() == "since") {
                    since = " since " + lit.stringValue
                } else if (arg.name.Val() == "strict") {
                    strict = lit.ToString() == "true"
                }
            }
        }
    }
    if (TypeCheckReferenceNeedPoint(message)) {
        message += "."
    }
    if (TypeCheckReferenceNeedPoint(since)) {
        since += "."
    }
    return (message, since, strict)
}

private func TypeCheckReferenceIsSamePackageAsContext(target: Decl, context: Option<Node>): Bool {
    if (let Some(contextNode) <- context) {
        return target.IsSamePackage(contextNode)
    }
    return false
}

private func TypeCheckReferenceShouldSkipDeprecationDiagnostic(
    target: Decl,
    strict: Bool,
    deprecatedContext: Option<Node>,
    strictDeprecatedContext: Option<Node>
): Bool {
    if (TypeCheckReferenceIsSamePackageAsContext(target, strictDeprecatedContext)) {
        return true
    }
    if (!strict && TypeCheckReferenceIsSamePackageAsContext(target, deprecatedContext)) {
        return true
    }
    return false
}

public func DiagnoseDeprecatedUsage(
    diag: BasicDiagnosticEngine,
    usage: Node,
    target: Decl,
    nameOfDiagnose!: String = "",
    deprecatedContext!: Option<Node> = None,
    strictDeprecatedContext!: Option<Node> = None
): Bool {
    if (let None <- TypeCheckReferenceFindDeprecatedAnnotation(target)) {
        return false
    }
    let annotation = TypeCheckReferenceFindDeprecatedAnnotation(target).getOrThrow()
    if (let None <- TypeCheckReferenceKindOfDeprecatedDeclaration(usage, target)) {
        return false
    }
    let kind = TypeCheckReferenceKindOfDeprecatedDeclaration(usage, target).getOrThrow()
    let name = if (nameOfDiagnose.isEmpty()) { target.identifier.Val() } else { nameOfDiagnose }
    var range = TypeCheckReferenceRange(usage)
    if (let Some(ma) <- (usage as MemberAccess)) {
        range = TypeCheckReferenceFieldRange(ma)
    }
    if ((let Some(resource) <- (usage as VarDecl)) && resource.isResourceVar && name == "isClosed" &&
        !resource.identifier.ZeroPos()) {
        range = MakeRange(resource.identifier.Begin(), resource.identifier.End())
    }
    let (message, since, strict) = TypeCheckReferenceExtractDeprecatedArguments(annotation)
    let diagKind = if (strict) {
        BasicDiagKindRefactor.sema_deprecated_error
    } else {
        BasicDiagKindRefactor.sema_deprecated_warning
    }
    if (TypeCheckReferenceShouldSkipDeprecationDiagnostic(
        target, strict, deprecatedContext, strictDeprecatedContext)) {
        return false
    }
    let builder = diag.DiagnoseRefactor(diagKind, range, arguments: [kind, name, since, message])
    builder.Emit()
    return true
}

private func TypeCheckReferenceDeprecatedParentOfConstructor(usage: Node, target: Decl): Option<Decl> {
    if (let Some(funcDecl) <- (target as FuncDecl)) {
        if (let Some(body) <- funcDecl.funcBody) {
            if (let Some(parentClassLike) <- body.parentClassLike) {
                if (parentClassLike.HasAnno(AstAnnotationKind.DEPRECATED)) {
                    return Some(parentClassLike)
                }
            } else if (let Some(parentStruct) <- body.parentStruct) {
                if (parentStruct.HasAnno(AstAnnotationKind.DEPRECATED)) {
                    return Some(parentStruct)
                }
            } else if (let Some(parentEnum) <- body.parentEnum) {
                if (parentEnum.HasAnno(AstAnnotationKind.DEPRECATED)) {
                    return Some(parentEnum)
                }
            }
        }
        if (let Some(refExpr) <- (usage as RefExpr)) {
            if (let Some(aliasTarget) <- refExpr.aliasTarget) {
                if (aliasTarget.HasAnno(AstAnnotationKind.DEPRECATED)) {
                    return Some(aliasTarget)
                }
            }
        }
    }
    if (target.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
        if (let Some(varDecl) <- (target as VarDecl)) {
            if (let Some(outer) <- varDecl.outerDecl) {
                if (outer.HasAnno(AstAnnotationKind.DEPRECATED)) {
                    return Some(outer)
                }
            }
        }
    }
    return None
}

public func CheckUsageOfDeprecatedWithTarget(
    diag: BasicDiagnosticEngine,
    usage: Node,
    target: Decl,
    deprecatedContext!: Option<Node> = None,
    strictDeprecatedContext!: Option<Node> = None
): Bool {
    if (target.HasAnno(AstAnnotationKind.DEPRECATED)) {
        if (target.astKind == ASTKind.FUNC_PARAM) {
            return false
        }
        if (target.astKind == ASTKind.VAR_DECL && usage.TestAnyAttr(Attribute.COMPILER_ADD)) {
            return false
        }
        return DiagnoseDeprecatedUsage(
            diag,
            usage,
            target,
            deprecatedContext: deprecatedContext,
            strictDeprecatedContext: strictDeprecatedContext)
    }
    if (IsClassOrEnumConstructor(target)) {
        if (let Some(_) <- (usage as MemberAccess)) {
            return false
        }
        if (!usage.TestAnyAttr(Attribute.COMPILER_ADD)) {
            if (let Some(parentTarget) <- TypeCheckReferenceDeprecatedParentOfConstructor(usage, target)) {
                return DiagnoseDeprecatedUsage(
                    diag,
                    usage,
                    parentTarget,
                    deprecatedContext: deprecatedContext,
                    strictDeprecatedContext: strictDeprecatedContext)
            }
        }
    }
    if (let Some(aliasDecl) <- (target as TypeAliasDecl)) {
        if (let Some(typeNode) <- aliasDecl.typeNode) {
            if (let Some(aliasedDecl) <- Ty.GetDeclOfTy(typeNode.GetTy())) {
                if (aliasedDecl.HasAnno(AstAnnotationKind.DEPRECATED)) {
                    return DiagnoseDeprecatedUsage(
                        diag,
                        usage,
                        aliasedDecl,
                        deprecatedContext: deprecatedContext,
                        strictDeprecatedContext: strictDeprecatedContext)
                }
            }
        }
    }
    return false
}

private class TypeCheckReferenceDeprecationState {
    public var deprecatedContext: Option<Node> = None
    public var strictDeprecatedContext: Option<Node> = None

    public init() {}
}

private func TypeCheckReferenceSameContextNode(context: Option<Node>, node: Node): Bool {
    if (let Some(contextNode) <- context) {
        return refEq(contextNode, node)
    }
    return false
}

private func TypeCheckReferenceIsDeprecatedStrict(decl: Decl): Bool {
    if (let Some(annotation) <- TypeCheckReferenceFindDeprecatedAnnotation(decl)) {
        let (_, _, strict) = TypeCheckReferenceExtractDeprecatedArguments(annotation)
        return strict
    }
    return false
}

private func TypeCheckReferenceEnterDeprecatedContext(
    decl: Decl,
    node: Node,
    state: TypeCheckReferenceDeprecationState
): Unit {
    if (!decl.HasAnno(AstAnnotationKind.DEPRECATED)) {
        return
    }
    if (TypeCheckReferenceIsDeprecatedStrict(decl) && (let None <- state.strictDeprecatedContext)) {
        state.strictDeprecatedContext = Some(node)
    } else if (let None <- state.deprecatedContext) {
        state.deprecatedContext = Some(node)
    }
}

private func TypeCheckReferenceExitDeprecatedContext(node: Node, state: TypeCheckReferenceDeprecationState): Unit {
    if (TypeCheckReferenceSameContextNode(state.deprecatedContext, node)) {
        state.deprecatedContext = None
    }
    if (TypeCheckReferenceSameContextNode(state.strictDeprecatedContext, node)) {
        state.strictDeprecatedContext = None
    }
}

private func DiagnoseDeprecatedUsageImpl(
    diag: BasicDiagnosticEngine,
    usage: Node,
    target: Decl,
    state: TypeCheckReferenceDeprecationState,
    nameOfDiagnose!: String = ""
): Bool {
    return DiagnoseDeprecatedUsage(
        diag,
        usage,
        target,
        nameOfDiagnose: nameOfDiagnose,
        deprecatedContext: state.deprecatedContext,
        strictDeprecatedContext: state.strictDeprecatedContext)
}

private func CheckUsageOfDeprecatedWithTargetImpl(
    diag: BasicDiagnosticEngine,
    usage: Node,
    target: Decl,
    state: TypeCheckReferenceDeprecationState
): Bool {
    return CheckUsageOfDeprecatedWithTarget(
        diag,
        usage,
        target,
        deprecatedContext: state.deprecatedContext,
        strictDeprecatedContext: state.strictDeprecatedContext)
}

private func CheckUsageOfDeprecatedParameters(
    diag: BasicDiagnosticEngine,
    usage: Node,
    state: TypeCheckReferenceDeprecationState
): Unit {
    if (let None <- (usage as CallExpr)) {
        return
    }
    let callExpr = (usage as CallExpr).getOrThrow()
    if (let None <- callExpr.resolvedFunction) {
        return
    }
    let funcDecl = callExpr.resolvedFunction.getOrThrow()
    if (let None <- funcDecl.funcBody) {
        return
    }
    let funcBody = funcDecl.funcBody.getOrThrow()
    if (funcBody.paramLists.isEmpty()) {
        return
    }
    if (let None <- callExpr.desugarArgs) {
        return
    }
    let args = callExpr.desugarArgs.getOrThrow()
    for (paramList in funcBody.paramLists) {
        let params = paramList.params
        if (params.size != args.size) {
            continue
        }
        var idx: Int64 = 0
        while (idx < args.size) {
            let param = params[idx]
            if (param.HasAnno(AstAnnotationKind.DEPRECATED)) {
                let arg = args[idx].getOrThrow()
                if (!arg.TestAnyAttr(Attribute.COMPILER_ADD)) {
                    let _ = DiagnoseDeprecatedUsageImpl(diag, arg, param, state)
                }
            }
            idx++
        }
    }
}

private func TypeCheckReferenceCheckUsageOfDeprecatedSetter(
    diag: BasicDiagnosticEngine,
    assignExpr: AssignExpr,
    state: TypeCheckReferenceDeprecationState
): Unit {
    if (let None <- assignExpr.leftValue) {
        return
    }
    let leftValue = assignExpr.leftValue.getOrThrow()
    if (let None <- leftValue.GetTarget()) {
        return
    }
    let target = leftValue.GetTarget().getOrThrow()
    if (let None <- (target as PropDecl)) {
        return
    }
    let propDecl = (target as PropDecl).getOrThrow()
    if (!propDecl.isVar) {
        return
    }
    if (let Some(setter) <- GetUsableSetterForProperty(propDecl)) {
        if (setter.HasAnno(AstAnnotationKind.DEPRECATED)) {
            let _ = DiagnoseDeprecatedUsageImpl(
                diag,
                leftValue,
                setter,
                state,
                nameOfDiagnose: propDecl.identifier.Val())
        }
    }
}

private func TypeCheckReferenceEmitDeprecationOverrideDiagnostic(
    diag: BasicDiagnosticEngine,
    kind: BasicDiagKindRefactor,
    decl: Decl,
    declType!: String = "",
    name!: String = ""
): Unit {
    if (declType.isEmpty()) {
        let builder = DiagnoseRefactor(diag, kind, decl)
        builder.Emit()
    } else {
        let builder = DiagnoseRefactor(diag, kind, decl, arguments: [declType, name])
        builder.Emit()
    }
}

private func TypeCheckReferenceCheckOverridingOrRedefiningOfDeprecated(
    diag: BasicDiagnosticEngine,
    overridden: Decl,
    overriding: Decl,
    declType: String
): Unit {
    if (!overridden.HasAnno(AstAnnotationKind.DEPRECATED)) {
        return
    }
    let overriddenStrict = TypeCheckReferenceIsDeprecatedStrict(overridden)
    if (overriding.HasAnno(AstAnnotationKind.DEPRECATED)) {
        if (overriddenStrict && !TypeCheckReferenceIsDeprecatedStrict(overriding)) {
            TypeCheckReferenceEmitDeprecationOverrideDiagnostic(
                diag, BasicDiagKindRefactor.sema_deprecation_weakening, overriding)
        }
        return
    }
    let diagKind = if (overridden.TestAttr(Attribute.STATIC)) {
        if (overriddenStrict) {
            BasicDiagKindRefactor.sema_deprecation_redef_error
        } else {
            BasicDiagKindRefactor.sema_deprecation_redef_warning
        }
    } else {
        if (overriddenStrict) {
            BasicDiagKindRefactor.sema_deprecation_override_error
        } else {
            BasicDiagKindRefactor.sema_deprecation_override_warning
        }
    }
    let name = if (declType == "setter") { "set" } else { overriding.identifier.Val() }
    TypeCheckReferenceEmitDeprecationOverrideDiagnostic(diag, diagKind, overriding, declType: declType, name: name)
}

private func TypeCheckReferenceDeclHasFuncTy(funcDecl: FuncDecl): Bool {
    if (let Some(ty) <- funcDecl.GetTy()) {
        if (let Some(_) <- (ty as FuncTy)) {
            return true
        }
    }
    return false
}

private func TypeCheckReferenceCheckOverridingOrRedefinitionOfDeprecatedFunction(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    classDecl: ClassDecl,
    member: Decl
): Unit {
    if (let None <- (member as FuncDecl)) {
        return
    }
    let funcOverride = (member as FuncDecl).getOrThrow()
    if (funcOverride.TestAttr(Attribute.GENERIC)) {
        return
    }
    for (inheritedType in classDecl.inheritedTypes) {
        if (let Some(inheritedDecl) <- Ty.GetDeclPtrOfTy(inheritedType.GetTy())) {
            for (memberDecl in inheritedDecl.GetMemberDecls()) {
                if (let Some(baseFuncDecl) <- (memberDecl as FuncDecl)) {
                    if (TypeCheckReferenceDeclHasFuncTy(baseFuncDecl) &&
                        TypeCheckReferenceDeclHasFuncTy(funcOverride) &&
                        tm.IsFuncDeclSubType(funcOverride, baseFuncDecl)) {
                        TypeCheckReferenceCheckOverridingOrRedefiningOfDeprecated(
                            diag, baseFuncDecl, funcOverride, "function")
                    }
                }
            }
        }
    }
}

private func TypeCheckReferenceCheckOverridingOrRedefinitionOfDeprecatedProperty(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    classDecl: ClassDecl,
    member: Decl
): Unit {
    if (let None <- (member as PropDecl)) {
        return
    }
    let propOverride = (member as PropDecl).getOrThrow()
    let getterOverride = GetUsableGetterForProperty(propOverride)
    var setterOverride: Option<FuncDecl> = None
    if (propOverride.isVar) {
        setterOverride = GetUsableSetterForProperty(propOverride)
    }
    for (inheritedType in classDecl.inheritedTypes) {
        if (let Some(inheritedDecl) <- Ty.GetDeclPtrOfTy(inheritedType.GetTy())) {
            for (memberDecl in inheritedDecl.GetMemberDecls()) {
                if (let Some(basePropDecl) <- (memberDecl as PropDecl)) {
                    if (basePropDecl.TestAttr(Attribute.GENERIC)) {
                        return
                    }
                    if (let Some(baseGetter) <- GetUsableGetterForProperty(basePropDecl)) {
                        if (let Some(currentGetter) <- getterOverride) {
                            if (TypeCheckReferenceDeclHasFuncTy(currentGetter) &&
                                TypeCheckReferenceDeclHasFuncTy(baseGetter) &&
                                tm.IsFuncDeclSubType(currentGetter, baseGetter)) {
                                TypeCheckReferenceCheckOverridingOrRedefiningOfDeprecated(
                                    diag, basePropDecl, propOverride, "property")
                            }
                        }
                    }
                    if (basePropDecl.isVar) {
                        if (let Some(baseSetter) <- GetUsableSetterForProperty(basePropDecl)) {
                            if (let Some(currentSetter) <- setterOverride) {
                                if (TypeCheckReferenceDeclHasFuncTy(currentSetter) &&
                                    TypeCheckReferenceDeclHasFuncTy(baseSetter) &&
                                    tm.IsFuncDeclSubType(currentSetter, baseSetter)) {
                                    TypeCheckReferenceCheckOverridingOrRedefiningOfDeprecated(
                                        diag, baseSetter, currentSetter, "setter")
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

private func TypeCheckReferenceCheckOverridingOrRedefinitionOfDeprecated(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    classDecl: ClassDecl
): Unit {
    if (let None <- classDecl.body) {
        return
    }
    let body = classDecl.body.getOrThrow()
    for (member in body.decls) {
        TypeCheckReferenceCheckOverridingOrRedefinitionOfDeprecatedFunction(diag, tm, classDecl, member)
        TypeCheckReferenceCheckOverridingOrRedefinitionOfDeprecatedProperty(diag, tm, classDecl, member)
    }
}

private func TypeCheckReferenceCheckDeprecationLevelOnInheritors(
    diag: BasicDiagnosticEngine,
    classLikeDecl: ClassLikeDecl
): Unit {
    let parentStrict = TypeCheckReferenceIsDeprecatedStrict(classLikeDecl)
    for (subDecl in classLikeDecl.subDecls) {
        if (subDecl.HasAnno(AstAnnotationKind.DEPRECATED)) {
            if (parentStrict && !TypeCheckReferenceIsDeprecatedStrict(subDecl)) {
                TypeCheckReferenceEmitDeprecationOverrideDiagnostic(
                    diag, BasicDiagKindRefactor.sema_deprecation_weakening, subDecl)
            }
        } else {
            let diagKind = if (parentStrict) {
                BasicDiagKindRefactor.sema_deprecation_override_error
            } else {
                BasicDiagKindRefactor.sema_deprecation_override_warning
            }
            TypeCheckReferenceEmitDeprecationOverrideDiagnostic(
                diag,
                diagKind,
                subDecl,
                declType: DeclKindToString(subDecl),
                name: subDecl.identifier.Val())
        }
    }
}

private func TypeCheckReferenceCheckTargetForDeprecatedUsage(
    diag: BasicDiagnosticEngine,
    usage: Node,
    state: TypeCheckReferenceDeprecationState
): Unit {
    if (let Some(target) <- usage.GetTarget()) {
        if (let Some(usageDecl) <- (usage as Decl)) {
            if (SameDecl(usageDecl, target)) {
                return
            }
        }
        let _ = CheckUsageOfDeprecatedWithTargetImpl(diag, usage, target, state)
    }
}

// Share cleanup selection between legality checking and lowering. A more specific
// upper bound can override the Resource declaration and change its annotations.
public func ResourceMethods(tm: TypeManager, context: Option<ASTContext>, resource: VarDecl,
    name: String): ArrayList<FuncDecl> {
    let methods = ArrayList<FuncDecl>()
    let ty = resource.GetTy() ?? return methods
    let access = CreateMemberAccess(CreateRefExpr(resource), name)
    access.curFile = resource.curFile
    access.scopeName = resource.scopeName
    let bounds = if (let Some(generic) <- (ty as GenericsTy)) {
        generic.upperBounds
    } else { ArrayList<Ty>([ty]) }
    for (bound in bounds) {
        if (!Ty.IsTyCorrect(bound)) { continue }
        let targets = FieldLookup(tm, Ty.GetDeclPtrOfTy(Some(bound)), name,
            info: LookupInfo(baseTy: Some(bound), file: resource.curFile))
        let visible = if (let Some(ctx) <- context) {
            GetAccessibleDecls(tm, ctx, access, targets)
        } else { targets }
        for (target in visible) {
            let fd = (target as FuncDecl) ?? continue
            let fn = fd.GetTy().flatMap({ t => t as FuncTy }) ?? continue
            if (!fn.paramTys.isEmpty() || fd.TestAttr(Attribute.STATIC) || methods.contains(fd)) { continue }
            methods.add(fd)
        }
    }
    if (let Some(ctx) <- context) { FilterBoundMethodReceivers(tm, ctx, access, methods) }
    return methods
}

public func SelectResourceMethod(tm: TypeManager, methods: ArrayList<FuncDecl>): Option<FuncDecl> {
    if (methods.size == 1) { return methods[0] }
    for (candidate in methods) {
        let owner = candidate.outerDecl.flatMap({ d => d.GetTy() }) ?? continue
        if (methods.all({ other =>
            other.outerDecl.flatMap({ d => d.GetTy() }).map({ ty => tm.IsSubtype(owner, ty) }) ?? false
        })) { return candidate }
    }
    return None
}

public func TypeCheckReferenceCheckUsageOfDeprecated(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    root: Node,
    context!: Option<ASTContext> = None,
    checkSafety!: Bool = false
): Unit {
    let state = TypeCheckReferenceDeprecationState()
    let walker = Walker(root, visitPre: { usage: Node =>
        if (usage.astKind == ASTKind.ENUM_PATTERN) {
            return VisitAction.SKIP_CHILDREN
        }
        if (let Some(decl) <- (usage as Decl)) {
            if (decl.TestAttr(Attribute.FROM_COMMON_PART)) {
                return VisitAction.SKIP_CHILDREN
            }
            TypeCheckReferenceEnterDeprecatedContext(decl, usage, state)
            if (let Some(classDecl) <- (decl as ClassDecl)) {
                TypeCheckReferenceCheckOverridingOrRedefinitionOfDeprecated(diag, tm, classDecl)
            }
            if (decl.HasAnno(AstAnnotationKind.DEPRECATED)) {
                if (let Some(classLikeDecl) <- (decl as ClassLikeDecl)) {
                    TypeCheckReferenceCheckDeprecationLevelOnInheritors(diag, classLikeDecl)
                }
            }
            return VisitAction.WALK_CHILDREN
        }
        CheckArkTSWriteOnlyUsage(usage, diag)
        if (let Some(callExpr) <- (usage as CallExpr)) {
            CheckUsageOfDeprecatedParameters(diag, callExpr, state)
        } else if (let Some(te) <- (usage as TryExpr)) {
            for (resource in te.resourceSpec) {
                if (!Ty.IsTyCorrect(resource.GetTy()) || resource.curFile.isNone()) { continue }
                for (name in ["isClosed", "close"]) {
                    let methods = ResourceMethods(tm, context, resource, name)
                    if (methods.isEmpty()) {
                        let signature = if (name == "close") { "func close(): Unit" } else { "func isClosed(): Bool" }
                        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_inaccessible_resource_member,
                            resource, arguments: [signature, resource.identifier.Val()]).Emit()
                        break
                    }
                    if (checkSafety && !te.TestAttr(Attribute.UNSAFE) &&
                        methods.any({ fd => fd.TestAttr(Attribute.UNSAFE) || IsExternalForeign(fd) })) {
                        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_unsafe_function_invoke_failed, resource).Emit()
                    }
                    if (let Some(method) <- SelectResourceMethod(tm, methods)) {
                        let _ = DiagnoseDeprecatedUsageImpl(diag, resource, method, state)
                    }
                }
            }
        } else if (let Some(assignExpr) <- (usage as AssignExpr)) {
            TypeCheckReferenceCheckUsageOfDeprecatedSetter(diag, assignExpr, state)
        }
        TypeCheckReferenceCheckTargetForDeprecatedUsage(diag, usage, state)
        return VisitAction.WALK_CHILDREN
    }, visitPost: { usage: Node =>
        TypeCheckReferenceExitDeprecatedContext(usage, state)
        return VisitAction.KEEP_DECISION
    })
    let _ = walker.Walk()
}

// Upstream a51ced71, src/Sema/TypeCheckExpr.cpp:43-46.
public func IsDeclaredFuncOrProp(decl: Decl): Bool {
    return decl.IsFuncOrProp() && !decl.TestAttr(Attribute.OBJ_C_EXPORT_MOVED_MEMBER_PROXY)
}
