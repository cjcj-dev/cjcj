package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::utils.CJC_ASSERT
import cjcj::basic.Diagnostic as BasicDiagnostic
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor

// Only inspect the final packed arguments. Trial overloads can leave a bare
// constructor typed with the enum's own, lexically unbound parameter.
private func FinalVariadicPack(call: CallExpr): Option<ArrayLit> {
    if (call.callKind != CallKind.CALL_VARIADIC_FUNCTION || !Ty.IsTyCorrect(call.GetTy())) { return None }
    let expanded = call.desugarExpr.flatMap({ expr => expr as CallExpr }) ?? return None
    if (!(expanded.sourceExpr.map({ source => refEq(source, call) }) ?? false)) { return None }
    var last: Option<Expr> = None
    for (arg in expanded.args) {
        if (!arg.name.Empty()) { break }
        last = arg.expr
    }
    return last.flatMap({ expr => expr as ArrayLit })
}

private func LexicalGeneric(node: Node): Option<Generic> {
    if (let Some(body) <- (node as FuncBody)) { return body.generic }
    return (node as Decl).flatMap({ d => d.generic })
}

// Visit each packed expression once, keeping any intervening generic scopes.
internal func CheckFinalVariadicEnumArguments(pkg: Package, diag: BasicDiagnosticEngine): Unit {
    let scopes = ArrayList<Generic>()
    let packs = HashSet<Node>()
    let active = HashSet<Node>()
    let _ = Walker(pkg, visitPre: { node: Node =>
        if (let Some(scope) <- LexicalGeneric(node)) { scopes.add(scope) }
        if ((let Some(call) <- (node as CallExpr)) && (let Some(pack) <- FinalVariadicPack(call))) {
            packs.add(pack)
        }
        if (node is ArrayLit && packs.remove(node)) { active.add(node) }
        if (!active.isEmpty() && (let Some(expr) <- (node as NameReferenceExpr)) &&
            (let Some(ty) <- expr.GetTy()) && ty.IsEnum() && Ty.IsTyCorrect(ty) &&
            (let Some(ctor) <- expr.GetTarget()) && ctor.TestAttr(Attribute.ENUM_CONSTRUCTOR) &&
            (let Some(_) <- ctor.GetGeneric())) {
            for (arg in ty.GetGenericTyArgs()) {
                let param = (arg as GenericsTy).flatMap({ t => t.decl }) ?? continue
                if (!scopes.any({ scope => scope.typeParameters.any({ p => refEq(p, param) }) })) {
                    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_generic_type_without_type_argument, expr).Emit()
                    return VisitAction.SKIP_CHILDREN
                }
            }
        }
        VisitAction.WALK_CHILDREN
    }, visitPost: { node: Node =>
        if (node is ArrayLit) { active.remove(node) }
        if (let Some(_) <- LexicalGeneric(node)) { scopes.remove(at: scopes.size - 1) }
        VisitAction.KEEP_DECISION
    }).Walk()
}

internal func BodyParamList(fd: FuncDecl): Option<FuncParamList> {
    let body = fd.funcBody ?? return None
    if (body.paramLists.isEmpty()) { None } else { Some(body.paramLists[0]) }
}

internal func GetExprTy(arg: FuncArg): Ty {
    let ty = arg.GetTy()
    if (arg.withInout && (let Some(argTy) <- ty) && Ty.IsTyCorrect(argTy) &&
        argTy.IsPointer() && argTy.typeArgs.size == 1) {
        return argTy.typeArgs[0]
    }
    arg.expr.flatMap({ expr => expr.GetTy() }) ?? (ty ?? TypeManager.GetInvalidTy())
}

private func GetInoutTargetTy(arg: FuncArg): Ty {
    if ((let Some(expr) <- arg.expr) && (let Some(ty) <- expr.GetTy()) && Ty.IsTyCorrect(ty)) { return ty }
    let argTy = arg.GetTy().getOrThrow()
    CJC_ASSERT(argTy.IsPointer() && argTy.typeArgs.size == 1)
    return argTy.typeArgs[0]
}

internal func GetRealNonOptionTy(ty: Ty): Ty {
    var current = ty
    while (current.IsCoreOptionType() && current.typeArgs.size == 1) {
        current = current.typeArgs[0]
    }
    return current
}

private func CheckNameArgInParams(diag: Option<BasicDiagnosticEngine>, arg: FuncArg, argName: String,
    params: ArrayList<FuncParam>, marks: ArrayList<Bool>): Option<Int64> {
    for (idx in 0..params.size) {
        let param = params[idx]
        if (param.identifier.Val() != argName) { continue }
        if (!param.isNamedParam) {
            if (let Some(diagValue) <- diag) {
                DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_invalid_named_arguments, arg, arguments: [argName]).Emit()
            }
            return None
        }
        if (marks[idx]) {
            if (let Some(diagValue) <- diag) {
                DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_multiple_named_argument, arg, arguments: [argName]).Emit()
            }
            return None
        }
        return Some(idx)
    }
    if (let Some(diagValue) <- diag) {
        DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_unknown_named_argument, arg, arguments: [argName]).Emit()
    }
    return None
}

internal func ProcessParamToArg(typeManager: TypeManager, atu: LocTyArgSynArgPack): Unit {
    let argSize = atu.argTys.size
    for (idx in 0..argSize) {
        let argTy = atu.argTys[idx]
        let paramTy = typeManager.InstOf(atu.paramTys[idx])
        atu.paramTys[idx] = paramTy
        if (argTy.IsInteger() && paramTy.IsNumeric()) {
            atu.argTys[idx] = TypeManager.GetPrimitiveTy(TypeKind.TYPE_IDEAL_INT)
        } else if (argTy.IsFloating() && paramTy.IsNumeric()) {
            atu.argTys[idx] = TypeManager.GetPrimitiveTy(TypeKind.TYPE_IDEAL_FLOAT)
        }
    }
}

internal func CheckArgsWithParamName(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ce: CallExpr,
    fd: FuncDecl): Bool {
    let params = (BodyParamList(fd) ?? return false).params
    if (ce.args.size == params.size) {
        var i = 0
        while (i < params.size && !params[i].isNamedParam && GetArgName(fd, ce.args[i]).isEmpty()) { i++ }
        if (i == params.size) { return true }
    }
    let hasTy = ArrayList<Bool>()
    let marks = ArrayList<Bool>()
    for (param in params) {
        hasTy.add(param.TestAttr(Attribute.HAS_INITIAL))
        marks.add(false)
    }
    var namedArgFound = false
    var pos: Int64 = 0
    var argIdx: Int64 = 0
    for (arg in ce.args) {
        let argName = GetArgName(fd, arg)
        var index: Int64 = 0
        if (argName.isEmpty()) {
            if (namedArgFound) {
                if (let Some(diagValue) <- diag) {
                    DiagRef(diagValue, arg, BasicDiagKindRefactor.sema_unordered_arguments)
                }
                return false
            }
            if (pos < params.size && params[pos].isNamedParam) {
                if (let Some(diagValue) <- diag) {
                    DiagNeedNamedArgument(diagValue, ce, fd, pos, argIdx)
                }
                return false
            }
            index = pos
            pos++
        } else {
            if (let Some(argIndex) <- CheckNameArgInParams(diag, arg, argName, params, marks)) {
                index = argIndex
            } else {
                return false
            }
            namedArgFound = true
        }
        if (index < params.size) {
            marks[index] = true
            hasTy[index] = true
        }
        argIdx++
    }
    for (entry in hasTy) {
        if (!entry) {
            if (let Some(diagValue) <- diag) {
                if (let None <- ce.sourceExpr) {
                    DiagWrongNumberOfArguments(typeManager, diagValue, ce, fd)
                }
            }
            return false
        }
    }
    return true
}

private func GetPositionalParamSize(fd: FuncDecl): Int64 {
    let params = (BodyParamList(fd) ?? return 0).params
    var count = params.size
    while (count > 0 && params[count - 1].isNamedParam) { count-- }
    count
}

internal func GetInitializedNamedParamSize(fd: FuncDecl): Int64 {
    let params = (BodyParamList(fd) ?? return 0).params
    var count: Int64 = 0
    var end = params.size
    while (end > 0 && params[end - 1].isNamedParam) {
        end--
        if (params[end].TestAttr(Attribute.HAS_INITIAL)) { count++ }
    }
    count
}

private func GetPositionalArgSize(ce: CallExpr): Int64 {
    var count: Int64 = 0
    for (arg in ce.args) {
        if (!arg.name.Empty()) {
            break
        }
        count++
    }
    return count
}

internal func HasSamePositionalArgsSize(fd: FuncDecl, ce: CallExpr): Bool {
    var positionalArgSize = GetPositionalArgSize(ce)
    if (!ce.args.isEmpty()) {
        if (ce.args[ce.args.size - 1].TestAttr(Attribute.IMPLICIT_ADD)) {
            if (let Some(params) <- BodyParamList(fd)) {
                if (!params.params.isEmpty() && params.params[params.params.size - 1].isNamedParam &&
                    positionalArgSize == ce.args.size) {
                    positionalArgSize--
                }
            }
        }
    }
    return GetPositionalParamSize(fd) == positionalArgSize
}

private func IsCallSourceExprVariadic(ce: CallExpr): Bool {
    let source = ce.sourceExpr.flatMap({ expr => expr as CallExpr }) ?? return false
    source.callKind == CallKind.CALL_VARIADIC_FUNCTION
}

private func IsFuncDeclPossibleVariadic(fd: FuncDecl): Bool {
    if (fd.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
        return false
    }
    let name = fd.identifier.Val()
    if (name != "()" && name != "[]" && IsFieldOperator(name)) {
        return false
    }
    if (let Some(params) <- BodyParamList(fd)) {
        var idx = params.params.size - 1
        while (idx >= 0) {
            let param = params.params[idx]
            if (!param.isNamedParam) {
                if (let Some(paramTy) <- param.GetTy()) {
                    return Ty.IsTyCorrect(paramTy) && paramTy.IsStructArray()
                }
                return false
            }
            idx--
        }
    }
    return false
}

private func HasEnoughVariadicArgs(fd: FuncDecl, ce: CallExpr): Bool {
    return GetPositionalArgSize(ce) + 1 >= GetPositionalParamSize(fd)
}

internal func IsPossibleVariadicFunction(fd: FuncDecl, ce: CallExpr): Bool {
    return !IsCallSourceExprVariadic(ce) && IsFuncDeclPossibleVariadic(fd) &&
        HasEnoughVariadicArgs(fd, ce)
}

internal func IsPossibleVariadicFunction(funcTy: FuncTy, ce: CallExpr): Bool {
    if (funcTy.hasVariableLenArg || funcTy.paramTys.isEmpty() || IsCallSourceExprVariadic(ce)) {
        return false
    }
    if (GetPositionalArgSize(ce) + 1 < funcTy.paramTys.size) {
        return false
    }
    return funcTy.paramTys[funcTy.paramTys.size - 1].IsStructArray()
}

private func ChkArgsOrder(diag: Option<BasicDiagnosticEngine>, ce: CallExpr): Bool {
    var foundNamedArg = false
    for (arg in ce.args) {
        // A trailing closure takes its name from the last parameter during candidate matching.
        if (foundNamedArg && arg.name.Empty() && !arg.TestAttr(Attribute.IMPLICIT_ADD)) {
            if (let Some(diagValue) <- diag) {
                DiagRef(diagValue, arg, BasicDiagKindRefactor.sema_unordered_arguments)
            }
            return false
        }
        if (!arg.name.Empty()) {
            foundNamedArg = true
        }
    }
    return true
}

internal func IsPossibleVariadicFunction(candidates: ArrayList<FuncDecl>, ce: CallExpr): Bool {
    candidates.any({ fd => IsPossibleVariadicFunction(fd, ce) })
}

// Match each fixed arity in order, excluding the final variadic array parameter.
private func FuncDeclsGroupByFixedPositionalArity(candidates: ArrayList<FuncDecl>,
    ce: CallExpr): TreeMap<Int64, ArrayList<FuncDecl>> {
    let groups = TreeMap<Int64, ArrayList<FuncDecl>>()
    for (fd in candidates) {
        if (!IsPossibleVariadicFunction(fd, ce)) {
            continue
        }
        let fixedPositionalArity = GetPositionalParamSize(fd) - 1
        if (let Some(group) <- groups.get(fixedPositionalArity)) {
            group.add(fd)
        } else {
            let group = ArrayList<FuncDecl>()
            group.add(fd)
            groups.add(fixedPositionalArity, group)
        }
    }
    return groups
}

// Each variadic group is matched on its own, so scope priority still has to be applied across groups.
// Uses the same scope order as MatchFunctionForCall; `matched` has already been through FilterShadowedFunc.
private func KeepInnermostCandidates(ctx: Option<ASTContext>, ce: CallExpr, matched: ArrayList<FuncDecl>): ArrayList<FuncDecl> {
    if (matched.size < 2) { return matched }
    let scopeLevels = HashMap<Node, Int64>()
    let ordered = GetOrderedCandidates(ctx, ce, matched, scopeLevels)
    let innermost = scopeLevels[ordered[0]]
    let out = ArrayList<FuncDecl>()
    for (fd in ordered where scopeLevels[fd] == innermost) {
        out.add(fd)
    }
    return out
}

// Retry each arity with its trailing arguments packed into an array. The expression
// checker supplies the desugaring callback to avoid a dependency on sema.Desugar.
extend TypeCheckerImpl {
    internal func ChkVariadicCallExpr(ctx: Option<ASTContext>, target: Option<Ty>, ce: CallExpr,
        candidates: ArrayList<FuncDecl>, diagnostics: ArrayList<BasicDiagnostic>,
        variadicDesugar: (CallExpr, Int64) -> Unit, argChecker!: Option<CallArgChecker> = None,
        declSynthesizer!: Option<CallDeclSynthesizer> = None, argSynthesizer!: Option<(FuncArg) -> Ty> = None,
        exprSynthesizer!: Option<(Expr) -> Ty> = None, effectiveArgChecker!: Option<CallArgChecker> = None,
        genericChecker!: Option<(Decl, ArrayList<Type>, Expr) -> Bool> = None): Bool {
        if (!ChkArgsOrder(diag, ce)) {
            return false
        }
        let matched = ArrayList<FuncDecl>()
        let groups = FuncDeclsGroupByFixedPositionalArity(candidates, ce)
        for ((fixedPositionalArity, group) in groups) {
            variadicDesugar(ce, fixedPositionalArity)
            try (ds = DiagSuppressor(diag)) {
                if (let Some(desugar) <- ce.desugarExpr) {
                    if (let Some(desugarCall) <- (desugar as CallExpr)) {
                        let (matchResults, _) = MatchFunctionForCall(ctx, group, desugarCall, target,
                            argChecker: argChecker, declSynthesizer: declSynthesizer, argSynthesizer: argSynthesizer,
                            exprSynthesizer: exprSynthesizer, effectiveArgChecker: effectiveArgChecker)
                        // An ambiguous group keeps all of its matches: the call must not fall through to another group.
                        matched.add(all: matchResults)
                    }
                }
                if (diagnostics.isEmpty()) {
                    for (diagnostic in ds.GetSuppressedDiag()) {
                        diagnostics.add(diagnostic)
                    }
                }
            }
            RecoverFromVariadicCallExpr(ce)
        }
        let results = KeepInnermostCandidates(ctx, ce, matched)
        if (results.size == 1) {
            let fixedPositionalArity = GetPositionalParamSize(results[0]) - 1
            variadicDesugar(ce, fixedPositionalArity)
            if (let Some(desugar) <- ce.desugarExpr) {
                if (let Some(desugarCall) <- (desugar as CallExpr)) {
                    let errors = diag.map({ engine => engine.GetErrorCount() }) ?? 0u64
                    let (matchResults, typeMapping) = MatchFunctionForCall(ctx, results, desugarCall, target,
                        argChecker: argChecker, declSynthesizer: declSynthesizer, argSynthesizer: argSynthesizer,
                        exprSynthesizer: exprSynthesizer, effectiveArgChecker: effectiveArgChecker)
                    if (matchResults.size != 1 && (let Some(engine) <- diag) && engine.GetErrorCount() == errors) {
                        DiagnoseRefactor(engine, GetErrorKindForCall(results, matchResults, ce), ce,
                            arguments: [results[0].identifier.Val()]).Emit()
                    }
                    if (matchResults.size == 1 && PostCheckCallExpr(typeManager, diag, ctx, desugarCall,
                        matchResults[0], typeMapping, genericChecker: genericChecker)) {
                        ce.SetTy(desugarCall.GetTy() ?? TypeManager.GetInvalidTy())
                        ce.resolvedFunction = desugarCall.resolvedFunction
                        return true
                    }
                }
            }
            RecoverFromVariadicCallExpr(ce)
        } else if (results.isEmpty()) {
            if (let Some(diagValue) <- diag) {
                for (diagnostic in diagnostics) {
                    diagValue.Diagnose(diagnostic).Emit()
                }
            }
        } else if (results.size > 1) {
            DiagnoseForCall(diag, typeManager, importManager.getOrThrow(), candidates, results, ce, results[0])
        }
        ce.callKind = CallKind.CALL_INVALID
        return false
    }
}

private func SortCallArgumentByParamOrder(fd: FuncDecl, params: ArrayList<FuncParam>, ce: CallExpr,
    out: ArrayList<Option<FuncArg>>): Unit {
    var namedArgFound = false
    var pos: Int64 = 0
    for (arg in ce.args) {
        let expr = arg.expr.getOrThrow()
        expr.SetTy(if (arg.withInout) { GetInoutTargetTy(arg) } else { arg.GetTy().getOrThrow() })
        let argName = GetArgName(fd, arg)
        if (argName.isEmpty()) {
            if (namedArgFound) {
                break
            }
            if (pos < out.size) {
                out[pos] = Some(arg)
            } else {
                out.add(Some(arg))
            }
            pos++
            continue
        }
        namedArgFound = true
        for (paramIdx in 0..params.size) {
            if (params[paramIdx].identifier.Val() == argName) {
                out[paramIdx] = Some(arg)
                break
            }
        }
    }
}

private func SpreadInstantiationTy(typeManager: TypeManager, node: Node, typeMapping: SubstPack): Unit {
    if (typeMapping.u2i.IsEmpty() || !Ty.IsTyCorrect(node.GetTy())) {
        return
    }
    let walker = Walker(
        node,
        visitPre: {
            current: Node =>
                if ((let Some(ty) <- current.GetTy()) && Ty.IsTyCorrect(ty)) {
                    current.SetTy(typeManager.ApplySubstPack(ty, typeMapping))
                }
                VisitAction.WALK_CHILDREN
        }
    )
    let _ = walker.Walk()
}

internal func ReorderCallArgument(typeManager: TypeManager, ctx: Option<ASTContext>, fmu: FunctionMatchingUnit,
    ce: CallExpr, argChecker: Option<CallArgChecker>): ArrayList<FuncDecl> {
    let out = ArrayList<FuncDecl>()
    let bodyParams = (BodyParamList(fmu.fd) ?? return out).params
    let desugarArgs = ArrayList<Option<FuncArg>>()
    let defaultArgs = ArrayList<FuncArg>()
    for (param in bodyParams) {
        if (param.TestAttr(Attribute.HAS_INITIAL)) {
            let defaultArg = CreateFuncArgForOptional(param)
            if (!fmu.fd.TestAttr(Attribute.TOOL_ADD)) {
                defaultArg.EnableAttr(Attribute.HAS_INITIAL)
            } else if ((let Some(ty) <- defaultArg.GetTy()) && Ty.IsTyCorrect(ty) &&
                !Ty.IsTyCorrect(defaultArg.expr.flatMap({ expr => expr.GetTy() }))) {
                let checker = argChecker ?? return out
                let checked = checker(ty, defaultArg)
                CJC_ASSERT(checked)
            }
            SpreadInstantiationTy(typeManager, defaultArg, fmu.typeMapping)
            defaultArgs.add(defaultArg)
            desugarArgs.add(Some(defaultArg))
        } else {
            desugarArgs.add(None)
        }
    }
    SortCallArgumentByParamOrder(fmu.fd, bodyParams, ce, desugarArgs)
    ce.desugarArgs = Some(desugarArgs)
    ce.ClearDefaultArgs()
    ce.defaultArgs.add(all: defaultArgs)
    let funcTy = fmu.fd.GetTy().flatMap({ ty => ty as FuncTy }) ?? return out
    if (IsGenericCall(ctx, ce, fmu.fd)) {
        return UpdateFuncGenericType(typeManager, ctx, fmu, ce)
    }
    for (idx in 0..funcTy.paramTys.size) {
        let arg = desugarArgs[idx] ?? return out
        if (arg.TestAttr(Attribute.HAS_INITIAL)) { continue }
        if ((let Some(ty) <- arg.GetTy()) && ty.IsIdeal()) { return out }
    }
    let base = ce.baseFunc ?? return out
    base.SetTy(funcTy)
    ce.SetTy(GetCallTy(typeManager, ctx, ce, fmu.fd))
    out.add(fmu.fd)
    return out
}

internal func CheckCallArgCompatible(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ce: CallExpr,
    idx: Int64, paramTy: Ty, argChecker: Option<CallArgChecker>): Bool {
    if (let Some(checker) <- argChecker) {
        if (checker(paramTy, ce.args[idx])) {
            return true
        }
        if (ce.args[idx].ShouldDiagnose() && !CanSkipDiag(ce.args[idx])) {
            if (let Some(diagValue) <- diag) {
                DiagRef(diagValue, ce.args[idx], BasicDiagKindRefactor.sema_parameters_and_arguments_mismatch)
            }
        }
        return false
    }
    let argTy = GetExprTy(ce.args[idx])
    if (refEq(argTy, paramTy) && argTy.IsPrimitive() && Ty.IsTyCorrect(argTy)) {
        return true
    }
    let normalizedParamTy = typeManager.SubstituteTypeAliasInTy(paramTy)
    let normalizedArgTy = typeManager.SubstituteTypeAliasInTy(argTy)
    if (!typeManager.IsSubtype(normalizedArgTy, normalizedParamTy)) {
        if (let Some(diagValue) <- diag) {
            DiagRef(diagValue, ce.args[idx], BasicDiagKindRefactor.sema_parameters_and_arguments_mismatch)
        }
        return false
    }
    return true
}

internal func CheckCallCompatible(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ce: CallExpr,
    fd: FuncDecl, paramTys: ArrayList<Ty>, stat: MatchingStat, argChecker: Option<CallArgChecker>): Bool {
    if (paramTys.size != ce.args.size) {
        return false
    }
    for (idx in 0..paramTys.size) {
        let paramTy = paramTys[idx]
        if (let Some(_) <- argChecker) {
            ce.args[idx].Clear()
        }
        if (!CheckCallArgCompatible(typeManager, diag, ce, idx, paramTy, argChecker)) {
            return false
        }
        if (!CheckUseTrailingClosureWithFunctionType(diag, ce.args[idx], paramTys[idx], fd)) {
            return false
        }
        let argTy = ce.args[idx].GetTy().getOrThrow()
        if (fd.TestAttr(Attribute.C) && argTy.IsUnit()) {
            if (let Some(diagValue) <- diag) {
                DiagRef(diagValue, ce.args[idx], BasicDiagKindRefactor.sema_unit_cannot_as_cfunc_arg)
            }
            return false
        }
        if (IsExternalForeign(fd) && fd.hasVariableLenArg &&
            idx >= GetParamTys(fd, typeManager: Some(typeManager)).size) {
            // 'CType' itself has no C representation; a variadic extra needs a concrete C type.
            if (let Some(argExpr) <- ce.args[idx].expr && let Some(exprTy) <- argExpr.GetTy() &&
                SameTy(exprTy, typeManager.GetCTypeTy())) {
                if (let Some(diagValue) <- diag) {
                    DiagMismatchedTypesWithFoundTy(diagValue, ce.args[idx], "a concrete type implementing CType",
                        exprTy.String())
                }
                return false
            }
            stat.matchedArgs++
            continue
        }
        if (Ty.IsCStructType(argTy) && !SameTy(argTy, paramTy)) {
            if (let Some(diagValue) <- diag) {
                DiagRef(diagValue, ce.args[idx], BasicDiagKindRefactor.sema_cstruct_cannot_autobox, args: [paramTy.String()])
            }
            return false
        }
        stat.matchedArgs++
    }
    return true
}

internal func ReInferCallArgs(typeManager: TypeManager, ce: CallExpr, legal: FunctionMatchingUnit,
    argChecker: Option<CallArgChecker>): Unit {
    let checker = argChecker ?? return;
    for (idx in 0..legal.tysInArgOrder.size) {
        if (idx >= ce.args.size) { break }
        let instTy = typeManager.ApplySubstPack(legal.tysInArgOrder[idx], legal.typeMapping)
        let _ = checker(instTy, ce.args[idx])
    }
}

internal func RecoverCallArgs(ce: CallExpr, argsTys: ArrayList<Option<Ty>>, argChecker: Option<CallArgChecker>): Unit {
    if (argsTys.isEmpty() || argsTys.size != ce.args.size) {
        return
    }
    if (let Some(fd) <- ce.resolvedFunction) {
        UpdateCallTargetsForLSP(ce, fd)
    }
    let checker = argChecker ?? return;
    for (idx in 0..argsTys.size) {
        if (let Some(ty) <- argsTys[idx]) { let _ = checker(ty, ce.args[idx]) }
    }
}

internal func CheckArgsWithParamNameWithSig(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ce: CallExpr, fd: FuncDecl, sig: CandidateFuncSignature, callCtx: CallSiteSigContext): Bool {
    if (callCtx.allPositionalArgs) {
        let argCount = callCtx.argCount
        if (argCount == sig.ParamCount() && sig.allPositional) { return true }
        if (argCount <= sig.positionalParamCount && sig.TailHasInitialFrom(argCount)) { return true }
        if (argCount > sig.ParamCount() && sig.allPositional && sig.isC) { return true }
    }
    let paramCount = sig.ParamCount()
    let hasTy = Array<Bool>(paramCount, { i => sig.ParamHasInitial(i) })
    let marks = Array<Bool>(paramCount, repeat: false)
    var namedArgFound = false
    var pos: Int64 = 0
    var argIdx: Int64 = 0
    for (arg in ce.args) {
        let argName = sig.ArgName(arg)
        var index: Int64 = 0
        if (argName.isEmpty()) {
            if (namedArgFound) {
                if (let Some(diagValue) <- diag) {
                    DiagRef(diagValue, arg, BasicDiagKindRefactor.sema_unordered_arguments)
                }
                return false
            }
            if (pos < paramCount && sig.ParamIsNamed(pos)) {
                if (let Some(diagValue) <- diag) {
                    DiagNeedNamedArgument(diagValue, ce, fd, pos, argIdx)
                }
                return false
            }
            index = pos
            pos++
        } else {
            if (let Some(argIndex) <- sig.FindParamIndex(argName)) {
                if (!sig.ParamIsNamed(argIndex)) {
                    if (let Some(diagValue) <- diag) {
                        DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_invalid_named_arguments, arg, arguments: [argName]).Emit()
                    }
                    return false
                }
                if (marks[argIndex]) {
                    if (let Some(diagValue) <- diag) {
                        DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_multiple_named_argument, arg, arguments: [argName]).Emit()
                    }
                    return false
                }
                index = argIndex
            } else {
                if (let Some(diagValue) <- diag) {
                    DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_unknown_named_argument, arg, arguments: [argName]).Emit()
                }
                return false
            }
            namedArgFound = true
        }
        if (index < paramCount) {
            marks[index] = true
            hasTy[index] = true
        }
        argIdx++
    }
    for (entry in hasTy) {
        if (!entry) {
            if (let Some(diagValue) <- diag) {
                if (let None <- ce.sourceExpr) {
                    DiagWrongNumberOfArguments(typeManager, diagValue, ce, fd)
                }
            }
            return false
        }
    }
    return true
}

private func HasBaseOfPlaceholderTy(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ctx: ASTContext,
    node: Option<Expr>, exprSynthesizer: Option<(Expr) -> Ty>): Bool {
    let expr = node ?? return false
    if (typeManager.GetUnsolvedTyVars().isEmpty()) { return false }
    if (let Some(memberAccess) <- (expr as MemberAccess)) {
        if (let Some(baseExpr) <- memberAccess.baseExpr) {
            SetReceiverIsNotAlone(baseExpr)
            if (HasBaseOfPlaceholderTy(typeManager, diag, ctx, Some(baseExpr), exprSynthesizer)) {
                return true
            }
        }
    }
    let wasOK = Ty.IsTyCorrect(expr.GetTy())
    if (Ty.IsInitialTy(expr.GetTy())) {
        try (ds = DiagSuppressor(diag)) {
            ctx.targetTypeMap[expr] = TypeManager.GetQuestTy()
            if (let Some(synthesizer) <- exprSynthesizer) {
                let _ = synthesizer(expr)
            }
            ctx.targetTypeMap.remove(expr)
        }
    }
    if ((expr.GetTy() ?? TypeManager.GetInvalidTy()).IsPlaceholder()) {
        return true
    }
    if (!wasOK) {
        expr.Clear()
    }
    return false
}

internal func GetArgsCombination(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ctx: ASTContext,
    ce: CallExpr, argSynthesizer: Option<(FuncArg) -> Ty>, exprSynthesizer: Option<(Expr) -> Ty>,
    declSynthesizer: Option<CallDeclSynthesizer>): ArrayList<ArrayList<Ty>> {
    let args = ArrayList<Ty>(ce.args.size)
    var alternatives: Option<ArrayList<(Int64, ArrayList<Ty>)>> = None
    for (arg in ce.args) {
        let expr = arg.expr ?? continue
        if (!expr.IsReferenceExpr() || HasBaseOfPlaceholderTy(typeManager, diag, ctx, Some(expr), exprSynthesizer)) {
            args.add(Ty.GetInitialTy())
            continue
        }
        ctx.targetTypeMap[expr] = TypeManager.GetQuestTy()
        if (let Some(synthesizer) <- argSynthesizer) {
            let _ = synthesizer(arg)
        }
        ctx.targetTypeMap.remove(expr)
        let targets = GetFuncTargets(expr)
        let argTy = arg.GetTy() ?? TypeManager.GetInvalidTy()
        if (!Ty.IsTyCorrect(argTy) || targets.isEmpty()) {
            args.add(argTy)
            continue
        }
        let nonNullTargets = ArrayList<FuncDecl>(targets.size)
        for (target in targets) {
            if (let Some(funcDecl) <- target) {
                nonNullTargets.add(funcDecl)
            }
        }
        let validFuncTys = CollectValidFuncTys(typeManager, diag, ctx, nonNullTargets, expr,
            declSynthesizer: declSynthesizer)
        let funcs = validFuncTys.candidates
        if (funcs.isEmpty() && validFuncTys.genericIgnored) {
            if (let Some(diagValue) <- diag) {
                DiagRef(diagValue, arg, BasicDiagKindRefactor.sema_generic_type_without_type_argument)
            }
            return ArrayList<ArrayList<Ty>>(0)
        }
        if (funcs.size < 2) {
            let choice = if (funcs.isEmpty()) { arg.GetTy() ?? TypeManager.GetInvalidTy() } else { funcs[0][1] }
            args.add(choice)
            continue
        }
        let choices = TySet()
        for (candidate in funcs) { choices.Add(candidate[1]) }
        if (choices.values.size > 1) {
            let overloads = alternatives ?? ArrayList<(Int64, ArrayList<Ty>)>()
            overloads.add((args.size, choices.values))
            alternatives = Some(overloads)
        }
        args.add(choices.values[0])
    }
    if (!ce.args.isEmpty() && args.isEmpty()) { return ArrayList<ArrayList<Ty>>(0) }

    var combinations = ArrayList<ArrayList<Ty>>(1)
    combinations.add(args)
    if (let Some(overloads) <- alternatives) {
        // Each vector already contains the first choice at every position. Keep that vector
        // in place and copy it only for the other choices, in overload order.
        for ((argIndex, choices) in overloads) {
            let next = ArrayList<ArrayList<Ty>>()
            for (combination in combinations) {
                next.add(combination)
                for (choiceIndex in 1..choices.size) {
                    let combined = ArrayList<Ty>(args.size)
                    for (i in 0..args.size) { combined.add(combination[i]) }
                    combined[argIndex] = choices[choiceIndex]
                    next.add(combined)
                }
            }
            combinations = next
        }
    }
    return combinations
}

internal func CheckCallArgs(diag: Option<BasicDiagnosticEngine>, typeManager: TypeManager, ce: CallExpr, funcTy: FuncTy): Option<ArrayList<Ty>> {
    let paramTys = ArrayList<Ty>()
    for (paramTy in funcTy.paramTys) {
        paramTys.add(paramTy)
    }
    if (funcTy.hasVariableLenArg && ce.args.size > funcTy.paramTys.size) {
        let varargsSize = ce.args.size - funcTy.paramTys.size
        for (_ in 0..varargsSize) {
            paramTys.add(if (funcTy.isC) {
                typeManager.GetCTypeTy()
            } else {
                typeManager.GetAnyTy()
            })
        }
    }
    if (paramTys.size != ce.args.size) {
        if (let Some(diagValue) <- diag) {
            DiagWrongNumberOfArguments(diagValue, ce, paramTys.toArray())
        }
        return None
    }
    for (arg in ce.args) {
        if (!arg.name.Empty()) {
            if (let Some(diagValue) <- diag) {
                DiagRef(diagValue, arg, BasicDiagKindRefactor.sema_unsupport_named_argument)
            }
        }
    }
    return Some(paramTys)
}

internal func IsPossibleTrailingClosureParam(param: Ty): Bool {
    let ty = GetRealNonOptionTy(param)
    return ty.IsGeneric() || ty.IsFunc()
}

private func AcceptsTrailingClosure(originalTy: Ty): Bool {
    let ty = GetRealNonOptionTy(originalTy)
    if (let Some(generic) <- (ty as GenericsTy)) {
        for (upperBound in generic.upperBounds) {
            if (upperBound.IsFunc()) { return true }
        }
        return false
    }
    return ty.IsFunc()
}

internal func CheckUseTrailingClosureWithFunctionType(diag: Option<BasicDiagnosticEngine>, arg: FuncArg,
    originalTy: Ty, candidate: FuncDecl): Bool {
    // Implicit added func argument is added by trailing closure.
    if (!arg.TestAttr(Attribute.IMPLICIT_ADD) || AcceptsTrailingClosure(originalTy)) {
        return true
    }
    arg.SetTy(TypeManager.GetInvalidTy())
    if (let Some(expr) <- arg.expr) {
        expr.SetTy(TypeManager.GetInvalidTy())
    }
    let message = if (originalTy.IsGeneric()) {
        "generic type without upper bound of function type"
    } else {
        "non-function type"
    }
    if (let Some(diagValue) <- diag) {
        let builder = DiagnoseRefactor(diagValue,
            BasicDiagKindRefactor.sema_trailing_lambda_cannot_used_for_non_function,
            arg, arguments: [message])
        builder.AddMainHintArguments(originalTy.String())
        AddNote(builder, candidate, MakeRangeForDeclIdentifier(candidate), "found candidate")
        builder.Emit()
    }
    return false
}
