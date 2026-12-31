package cjcj::sema

import std.collection.*
import std.sort.*
import cjcj::ast.*
import cjcj::utils.{CJC_ASSERT, CJC_NULLPTR_CHECK, PData}
import cjcj::basic.Diagnostic as BasicDiagnostic
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagSeverity as BasicDiagSeverity
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticBuilder
import cjcj::basic.SubDiagnostic
import cjcj::modules.SemaImportManager

public type CallArgChecker = (Ty, FuncArg) -> Bool
public type CallDesugarChecker = (Ty, Expr) -> Bool
public type CallDeclSynthesizer = (FuncDecl) -> Bool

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
            ctor.GetGeneric().isSome()) {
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
        if (LexicalGeneric(node).isSome()) { scopes.remove(at: scopes.size - 1) }
        VisitAction.KEEP_DECISION
    }).Walk()
}

private class MatchingStat {
    public var matchedArgs: UInt32 = 0u32
    public var argNameValid: Bool = false

    public init() {}
}

private class FunctionMatchingUnit {
    public var id: Int64 = -1
    public var fd: FuncDecl
    public let argumentModes = ArrayList<Option<ASTMode>>()
    public var tysInArgOrder: ArrayList<Ty>
    public var typeMapping: SubstPack
    public var diags: Array<BasicDiagnostic> = Array<BasicDiagnostic>()
    public var ver: CstVersionID = CstVersionID()
    public var matchedArgs: UInt32 = 0u32
    public var argNameValid: Bool = true

    public init(fd: FuncDecl, tysInArgOrder: ArrayList<Ty>, typeMapping: SubstPack) {
        this.fd = fd
        this.tysInArgOrder = tysInArgOrder
        this.typeMapping = typeMapping
    }
}

private class FunctionCandidate {
    public var fd: FuncDecl
    public var ce: CallExpr
    public let argCombinations: ArrayList<ArrayList<Ty>>
    public var stat: MatchingStat = MatchingStat()

    // All candidates read the same completed combinations. Inference receives one combination
    // at a time and copies its types into the solver state.
    public init(fd: FuncDecl, ce: CallExpr, argCombinations: ArrayList<ArrayList<Ty>>) {
        this.fd = fd
        this.ce = ce
        this.argCombinations = argCombinations
    }
}

internal class FuncTyPair {
    public var genericIgnored: Bool = false
    public let candidates: ArrayList<(FuncDecl, Ty, TypeSubst)> = ArrayList<(FuncDecl, Ty, TypeSubst)>()

    public init() {}
}

private class CallInferenceFailure {
    public var failed: Bool = false
    public var candidate: Option<FuncDecl> = None

    public init() {}
}

private func DiagRef(diag: BasicDiagnosticEngine, node: Node, kind: BasicDiagKindRefactor,
    args!: Array<String> = Array<String>()): Unit {
    DiagnoseRefactor(diag, kind, node, arguments: args).Emit()
}

private func DiagRefEmit(diag: BasicDiagnosticEngine, node: Node, kind: BasicDiagKindRefactor,
    args!: Array<String> = Array<String>()): Unit {
    DiagnoseRefactor(diag, kind, node, arguments: args).Emit()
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

private func BodyParamList(fd: FuncDecl): Option<FuncParamList> {
    if (let Some(body) <- fd.funcBody) {
        if (!body.paramLists.isEmpty()) {
            return Some(body.paramLists[0])
        }
    }
    return None
}

private func GetExprTy(arg: FuncArg): Ty {
    if (arg.withInout && Ty.IsTyCorrect(arg.GetTy())) {
        if (let Some(argTy) <- arg.GetTy()) {
            if (argTy.IsPointer() && argTy.typeArgs.size == 1) {
                return argTy.typeArgs[0]
            }
        }
    }
    if (let Some(expr) <- arg.expr) {
        if (let Some(exprTy) <- expr.GetTy()) {
            return exprTy
        }
    }
    return arg.GetTy() ?? TypeManager.GetInvalidTy()
}

private func GetInoutTargetTy(arg: FuncArg): Ty {
    let exprTy = arg.expr.getOrThrow().GetTy()
    if (Ty.IsTyCorrect(exprTy)) {
        return exprTy.getOrThrow()
    }
    let argTy = arg.GetTy().getOrThrow()
    CJC_ASSERT(argTy.IsPointer() && argTy.typeArgs.size == 1)
    return argTy.typeArgs[0]
}

private func IsVArrayTy(ty: Ty): Bool {
    if (let Some(_) <- (ty as VArrayTy)) {
        return true
    }
    return false
}

private func GetRealNonOptionTy(ty: Ty): Ty {
    var current = ty
    var keepGoing = true
    while (keepGoing) {
        keepGoing = false
        if (current.IsCoreOptionType() && current.typeArgs.size == 1) {
            current = current.typeArgs[0]
            keepGoing = true
        }
    }
    return current
}

private func IsSuperCall(ce: CallExpr): Bool {
    if (let Some(base) <- ce.baseFunc) {
        if (let Some(refExpr) <- (base as RefExpr)) {
            return refExpr.isSuper
        }
        if (let Some(member) <- (base as MemberAccess)) {
            if (let Some(receiver) <- GetThisOrSuper(member.baseExpr)) {
                return receiver.isSuper
            }
        }
    }
    return false
}

private func ContainsFuncDecl(decls: ArrayList<FuncDecl>, candidate: FuncDecl): Bool {
    for (decl in decls) {
        if (refEq(decl, candidate)) {
            return true
        }
    }
    return false
}

private func CheckNameArgInParams(diag: Option<BasicDiagnosticEngine>, arg: FuncArg, argName: String,
    params: ArrayList<FuncParam>, marks: ArrayList<Bool>): Option<Int64> {
    var idx: Int64 = 0
    while (idx < params.size) {
        let param = params[idx]
        if (param.identifier.Val() != argName) {
            idx++
            continue
        }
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

private func ProcessParamToArg(typeManager: TypeManager, atu: LocTyArgSynArgPack): Unit {
    let argSize = atu.argTys.size
    var idx: Int64 = 0
    while (idx < argSize) {
        let argTy = atu.argTys[idx]
        let paramTy = typeManager.InstOf(atu.paramTys[idx])
        atu.paramTys[idx] = paramTy
        if (argTy.IsInteger() && paramTy.IsNumeric()) {
            atu.argTys[idx] = TypeManager.GetPrimitiveTy(TypeKind.TYPE_IDEAL_INT)
        } else if (argTy.IsFloating() && paramTy.IsNumeric()) {
            atu.argTys[idx] = TypeManager.GetPrimitiveTy(TypeKind.TYPE_IDEAL_FLOAT)
        }
        idx++
    }
}

private func CheckArgsWithParamName(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ce: CallExpr,
    fd: FuncDecl): Bool {
    if (let None <- BodyParamList(fd)) {
        return false
    }
    let params = BodyParamList(fd).getOrThrow().params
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
    if (let None <- BodyParamList(fd)) {
        return 0
    }
    let params = BodyParamList(fd).getOrThrow().params
    var namedSize: Int64 = 0
    var idx = params.size - 1
    while (idx >= 0) {
        if (params[idx].isNamedParam) {
            namedSize++
        } else {
            break
        }
        idx--
    }
    return params.size - namedSize
}

private func GetInitializedlNameParamSize(fd: FuncDecl): Int64 {
    if (let None <- BodyParamList(fd)) {
        return 0
    }
    let params = BodyParamList(fd).getOrThrow().params
    var result: Int64 = 0
    var idx = params.size - 1
    while (idx >= 0) {
        let param = params[idx]
        if (param.isNamedParam) {
            if (param.TestAttr(Attribute.HAS_INITIAL)) {
                result++
            }
        } else {
            break
        }
        idx--
    }
    return result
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

private func HasSamePositionalArgsSize(fd: FuncDecl, ce: CallExpr): Bool {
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
    if (let Some(source) <- ce.sourceExpr) {
        if (let Some(sourceCall) <- (source as CallExpr)) {
            return sourceCall.callKind == CallKind.CALL_VARIADIC_FUNCTION
        }
    }
    return false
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

private func AreFuncDeclAndCallExprFullfillVariadicInequality(fd: FuncDecl, ce: CallExpr): Bool {
    return GetPositionalArgSize(ce) + 1 >= GetPositionalParamSize(fd)
}

private func IsPossibleVariadicFunction(fd: FuncDecl, ce: CallExpr): Bool {
    return !IsCallSourceExprVariadic(ce) && IsFuncDeclPossibleVariadic(fd) &&
        AreFuncDeclAndCallExprFullfillVariadicInequality(fd, ce)
}

private func IsPossibleVariadicFunction(funcTy: FuncTy, ce: CallExpr): Bool {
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

// Mirror C++ IsPossibleVariadicFunction(candidates, ce) (TypeCheckCall.cpp:443): the call may target a
// variadic function if any candidate is itself a possible variadic match for this call.
internal func IsPossibleVariadicFunction(candidates: ArrayList<FuncDecl>, ce: CallExpr): Bool {
    for (fd in candidates) {
        if (IsPossibleVariadicFunction(fd, ce)) {
            return true
        }
    }
    return false
}

// C++ src/Sema/TypeCheckCall.cpp:175 IsPossibleEnumConstructor.
internal func IsPossibleEnumConstructor(candidates: ArrayList<FuncDecl>, baseExpr: Expr): Bool {
    if (baseExpr.astKind != ASTKind.REF_EXPR) {
        return false
    }
    let re = (baseExpr as RefExpr).getOrThrow()
    if (!candidates.isEmpty()) {
        if (let Some(outer) <- candidates[0].outerDecl) {
            if ((outer as EnumDecl).isSome()) {
                if (let Some(targets) <- re.ref.GetTargetsOrNone()) {
                    for (target in targets) {
                        let decl = target.getOrThrow()
                        if (let None <- decl.GetTy()) {
                            return true
                        }
                        if (decl.TyKind() != TypeKind.TYPE_FUNC) {
                            return true
                        }
                    }
                }
            }
        }
    }
    return false
}

// Mirror C++ FuncDeclsGroupByFixedPositionalArity (TypeCheckCall.cpp:530): group the variadic-capable
// candidates by their fixed positional arity (positional param count minus the trailing variadic array
// param). Uses an ordered TreeMap so group iteration order is deterministic (bcgate parity).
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

// Mirror C++ ChkVariadicCallExpr (TypeCheckCall.cpp:3333): when normal candidate matching fails and the
// call may target a variadic function, desugar the trailing arguments into an Array literal (grouped by
// fixed positional arity) and retry MatchFunctionForCall on the desugared call. On success, propagate
// the desugared call's resolved type/function back onto the original call.
// `variadicDesugar` is DesugarVariadicCallExpr, threaded in as a callback from the ctx-aware dispatch
// (sema.TypeCheckExpr subpackage) because this main-sema package cannot import sema.Desugar directly.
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


private func SyntaxFilterCandidates(typeManager: TypeManager, ce: CallExpr, candidates: ArrayList<FuncDecl>): ArrayList<FuncDecl> {
    let definitelyMismatched = ArrayList<FuncDecl>()
    let mismatched = ArrayList<FuncDecl>()
    let matched = ArrayList<FuncDecl>()
    for (fd in candidates) {
        let paramTys = GetParamTys(fd, typeManager: Some(typeManager))
        var mismatch = false
        var definitelyMismatch = false
        var idx: Int64 = 0
        while (idx < ce.args.size) {
            let arg = ce.args[idx]
            if (let Some(expr) <- arg.expr) {
                if (let None <- (expr as LambdaExpr)) {
                    idx++
                    continue
                }
            } else {
                idx++
                continue
            }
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
            idx++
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
            let initializedParamSize = GetInitializedlNameParamSize(bad)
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
    if (let Some(fdTy) <- fd.GetTy()) {
        if (let Some(funcTy) <- (fdTy as FuncTy)) {
            if (!Ty.IsTyCorrect(funcTy)) {
                return false
            }
            if (let Some(params) <- BodyParamList(fd)) {
                return funcTy.paramTys.size == params.params.size || fd.hasVariableLenArg
            }
        }
    }
    return false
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

// C++ src/Sema/TypeCheckCall.cpp:1755-1794 TypeCheckerImpl::FilterShadowedFunc.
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
        if (!levelMap.contains(scopeLevel)) {
            levelMap[scopeLevel] = ArrayList<FuncDecl>()
        }
        levelMap.get(scopeLevel).getOrThrow().add(fd)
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
        if (ContainsFuncDecl(levelMap.get(scopeLevel).getOrThrow(), fd)) {
            idx++
        } else {
            candidates.remove(at: idx)
        }
    }
}

private func FilterShadowedFunc(typeManager: TypeManager, candidates: ArrayList<FuncDecl>): ArrayList<FuncDecl> {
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
    for (inheritedType in extendDecl.inheritedTypes) {
        if (let Some(inheritedTy) <- inheritedType.GetTy()) {
            if (let Some(interfaceTy) <- (inheritedTy as InterfaceTy)) {
                if (let Some(declPtr) <- interfaceTy.declPtr) {
                    if (!refEq(declPtr, interfaceDecl)) {
                        continue
                    }
                    let maps = SubstPack()
                    GenerateTypeMapping(typeManager, maps, interfaceDecl, interfaceTy.typeArgs)
                    if (!maps.u2i.IsEmpty()) {
                        return Some(maps.u2i)
                    }
                }
            }
        }
    }
    return None
}

private func IsInterfaceAbstractImplementedByExtend(typeManager: TypeManager, interfaceFunc: FuncDecl,
    extendFunc: FuncDecl): Bool {
    if (!interfaceFunc.TestAttr(Attribute.ABSTRACT) || !Ty.IsTyCorrect(interfaceFunc.GetTy())) {
        return false
    }
    if (!Ty.IsTyCorrect(extendFunc.GetTy())) {
        return false
    }
    if (let None <- interfaceFunc.outerDecl) {
        return false
    }
    if (let None <- extendFunc.outerDecl) {
        return false
    }
    if (let None <- (interfaceFunc.outerDecl.getOrThrow() as InterfaceDecl)) {
        return false
    }
    if (let None <- (extendFunc.outerDecl.getOrThrow() as ExtendDecl)) {
        return false
    }
    let interfaceDecl = (interfaceFunc.outerDecl.getOrThrow() as InterfaceDecl).getOrThrow()
    let extendDecl = (extendFunc.outerDecl.getOrThrow() as ExtendDecl).getOrThrow()
    let mappingOpt = CheckAndObtainTypeMappingBetweenInterfaceAndExtend(typeManager, extendDecl, interfaceDecl)
    if (let None <- mappingOpt) {
        return false
    }
    let typeMapping = mappingOpt.getOrThrow()
    let instantiatedInterfaceTy = typeManager.GetInstantiatedTy(interfaceFunc.GetTy().getOrThrow(), typeMapping)
    if (let None <- (instantiatedInterfaceTy as FuncTy)) {
        return false
    }
    if (let None <- (extendFunc.GetTy().getOrThrow() as FuncTy)) {
        return false
    }
    let interfaceTy = (instantiatedInterfaceTy as FuncTy).getOrThrow()
    let extendTy = (extendFunc.GetTy().getOrThrow() as FuncTy).getOrThrow()
    return typeManager.IsFuncParameterTypesIdentical(interfaceTy.paramTys, extendTy.paramTys) && typeManager.IsSubtype(
        extendTy.retTy, interfaceTy.retTy)
}

private func FilterExtendImplAbstractFunc(typeManager: TypeManager, candidates: ArrayList<FuncDecl>): Unit {
    if (candidates.size < 2) { return }
    let implemented = ArrayList<FuncDecl>()
    for (fd1 in candidates) {
        if (let None <- fd1.outerDecl) {
            continue
        }
        if (fd1.outerDecl.getOrThrow().astKind != ASTKind.INTERFACE_DECL) {
            continue
        }
        for (fd2 in candidates) {
            if (let None <- fd2.outerDecl) {
                continue
            }
            if (fd2.outerDecl.getOrThrow().astKind != ASTKind.EXTEND_DECL) {
                continue
            }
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
    let symOfCurStruct = ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, ce.symbol.getOrThrow().scopeName)
    if (let Some(symbol) <- symOfCurStruct) {
        if (let Some(symbolNode) <- symbol.node) {
            if (symbolNode.astKind == ASTKind.EXTEND_DECL) {
                let extendDecl = (symbolNode as ExtendDecl).getOrThrow()
                if (let Some(extendedType) <- extendDecl.extendedType) {
                    if (let Some(outer) <- fd.outerDecl) {
                        if (let Some(declPtr) <- Ty.GetDeclPtrOfTy(extendedType.GetTy())) {
                            if (refEq(declPtr, outer)) {
                                return Int64(fd.scopeLevel)
                            }
                        }
                    }
                }
            }
        }
    }
    return 0
}

private func GetOrderedCandidates(ctx: Option<ASTContext>, ce: CallExpr, candidates: ArrayList<FuncDecl>,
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
            return CalculateEnumCtorScopeLevel(ctx.getOrThrow(), ce, fd)
        }
        return Int64(fd.scopeLevel)
    }
    let reExportScopeLevelCompare: (FuncDecl, FuncDecl) -> Ordering = { fd1: FuncDecl, fd2: FuncDecl =>
        let scopeLevel1 = scopeCal(fd1, true)
        fdScopeLevelMap[fd1] = scopeLevel1
        let scopeLevel2 = scopeCal(fd2, true)
        fdScopeLevelMap[fd2] = scopeLevel2
        if (scopeLevel1 > scopeLevel2) {
            Ordering.LT
        } else if (scopeLevel1 < scopeLevel2) {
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
    let importedScopeLevelCompare: (FuncDecl, FuncDecl) -> Ordering = { fd1: FuncDecl, fd2: FuncDecl =>
        let scopeLevel1 = scopeCal(fd1, false)
        fdScopeLevelMap[fd1] = scopeLevel1
        let scopeLevel2 = scopeCal(fd2, false)
        fdScopeLevelMap[fd2] = scopeLevel2
        if (scopeLevel1 > scopeLevel2) {
            Ordering.LT
        } else if (scopeLevel1 < scopeLevel2) {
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
    sort(reExportAndCurrentPkgFuncTargets, by: reExportScopeLevelCompare, stable: false)
    if (importedFuncTargets.size != 1) {
        sort(importedFuncTargets, by: importedScopeLevelCompare, stable: false)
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
        if (fdScopeLevelMap.get(importedFunc).getOrThrow() > fdScopeLevelMap.get(reExportFunc).getOrThrow()) {
            orderedCandidates.add(importedFunc)
            importedIdx++
        } else {
            orderedCandidates.add(reExportFunc)
            reExportIdx++
        }
    }
    while (reExportIdx < reExportSize) {
        orderedCandidates.add(reExportAndCurrentPkgFuncTargets[reExportIdx])
        reExportIdx++
    }
    while (importedIdx < importedFuncTargets.size) {
        orderedCandidates.add(importedFuncTargets[importedIdx])
        importedIdx++
    }
    return orderedCandidates
}

private func CompareParamTys(typeManager: TypeManager, leftTys: ArrayList<Ty>, rightTys: ArrayList<Ty>): Bool {
    if (leftTys.size != rightTys.size) {
        return false
    }
    var idx: Int64 = 0
    while (idx < leftTys.size) {
        let left = leftTys[idx]
        let right = rightTys[idx]
        if (left.IsNumeric() && right.IsNumeric()) {
            if (CompareIntAndFloat(left, right) == ComparisonRes.GT) {
                return false
            }
        } else if (!typeManager.IsSubtype(left, right)) {
            return false
        }
        idx++
    }
    return true
}

private func IsInterfaceFuncWithSameSignature(typeManager: TypeManager, left: FunctionMatchingUnit,
    right: FunctionMatchingUnit): Bool {
    if (let None <- left.fd.outerDecl) {
        return false
    }
    if (let None <- right.fd.outerDecl) {
        return false
    }
    let leftOuter = left.fd.outerDecl.getOrThrow()
    let rightOuter = right.fd.outerDecl.getOrThrow()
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
    var hasGeneric = false
    for (ty in right.tysInArgOrder) {
        if (ty.HasGeneric()) {
            hasGeneric = true
            break
        }
    }
    if (GetCurrentGeneric(right.fd, ce).isSome() && hasGeneric) {
        let instCtxScope = InstCtxScope(typeManager)
        instCtxScope.SetRefDeclSimple(typeManager, right.fd, ce)
        let pack = LocTyArgSynArgPack()
        for (tyVar in GetTyVarsToSolve(typeManager.GetInstMapping())) {
            pack.tyVarsToSolve.add(tyVar)
        }
        for (argTy in left.tysInArgOrder) {
            pack.argTys.add(argTy)
        }
        for (paramTy in right.tysInArgOrder) {
            pack.paramTys.add(paramTy)
        }
        ProcessParamToArg(typeManager, pack)
        let synthesisResult = LocalTypeArgumentSynthesis(typeManager, pack, GCBlames()).SynthesizeTypeArguments()
        instCtxScope.Close()
        if (synthesisResult.isNone()) {
            return false
        }
        var pos: Int64 = 0
        while (pos < left.tysInArgOrder.size) {
            let l = LocalParameterMode(left.fd, ModeArgumentIndex(left.fd, ce, pos))
            let r = LocalParameterMode(right.fd, ModeArgumentIndex(right.fd, ce, pos))
            if (!l.IsSubMode(r) && !typeManager.IsModalCopyType(left.tysInArgOrder[pos])) { return false }
            if (left.tysInArgOrder[pos].IsNumeric() && right.tysInArgOrder[pos].IsNumeric() &&
                CompareIntAndFloat(left.tysInArgOrder[pos], right.tysInArgOrder[pos]) == ComparisonRes.GT) {
                return false
            }
            pos++
        }
        return !HasWorseReceiverMode(typeManager, left.fd, right.fd, ce)
    }
    if (let Some(leftOuter) <- left.fd.outerDecl) {
        if (let Some(rightOuter) <- right.fd.outerDecl) {
            let sameNumberOfParams = right.fd.GetTy().getOrThrow().typeArgs.size ==
                left.fd.GetTy().getOrThrow().typeArgs.size
            if (sameNumberOfParams &&
                typeManager.IsFuncParameterTypesIdentical(left.tysInArgOrder, right.tysInArgOrder)) {
                let rightImplementable = rightOuter.astKind == ASTKind.INTERFACE_DECL || right
                    .fd
                    .TestAttr(Attribute.ABSTRACT)
                let leftImpl = leftOuter.astKind != ASTKind.INTERFACE_DECL && !left.fd.TestAttr(Attribute.ABSTRACT)
                return rightImplementable && leftImpl
            }
        }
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

private func FilterOverriden(typeManager: TypeManager, candidates: ArrayList<FunctionMatchingUnit>,
    targetMark: ArrayList<Bool>): Unit {
    var idx: Int64 = 0
    while (idx < candidates.size) {
        if (let None <- candidates[idx].fd.outerDecl) {
            return
        }
        let outerDecl = candidates[idx].fd.outerDecl.getOrThrow()
        let instOuter = typeManager.ApplySubstPack(outerDecl.GetTy().getOrThrow(), candidates[idx].typeMapping)
        if (!Ty.IsTyCorrect(instOuter)) {
            return
        }
        let instFuncTy = typeManager.ApplySubstPack(candidates[idx].fd.GetTy().getOrThrow(),
            candidates[idx].typeMapping)
        let funcBody = candidates[idx].fd.funcBody.getOrThrow()
        var otherIdx: Int64 = 0
        while (otherIdx < candidates.size) {
            if (idx == otherIdx || (let None <- candidates[otherIdx].fd.outerDecl)) {
                otherIdx++
                continue
            }
            let otherOuterDecl = candidates[otherIdx].fd.outerDecl.getOrThrow()
            let otherOuter = typeManager.ApplySubstPack(otherOuterDecl.GetTy().getOrThrow(),
                candidates[otherIdx].typeMapping)
            if (!Ty.IsTyCorrect(otherOuter) || SameTy(instOuter, otherOuter)) {
                otherIdx++
                continue
            }
            let otherInstFuncTy = typeManager.ApplySubstPack(candidates[otherIdx].fd.GetTy().getOrThrow(),
                candidates[otherIdx].typeMapping)
            let otherFuncBody = candidates[otherIdx].fd.funcBody.getOrThrow()
            var sameSig = SameTy(instFuncTy, otherInstFuncTy) && SameModalInputs(candidates[idx].fd, candidates[otherIdx].fd)
            sameSig = sameSig && (funcBody.generic.isNone() == otherFuncBody.generic.isNone())
            if (sameSig) {
                if (let Some(generic) <- funcBody.generic) {
                    sameSig = generic.typeParameters.size == otherFuncBody.generic.getOrThrow().typeParameters.size
                    let mapping = GenerateTypeMappingBetweenFuncs(typeManager, candidates[idx].fd,
                        candidates[otherIdx].fd)
                    let subFuncs = typeManager.GetInstantiatedTys(candidates[idx].fd.GetTy().getOrThrow(), mapping)
                    sameSig = sameSig && subFuncs.Contains(candidates[otherIdx].fd.GetTy().getOrThrow())
                }
            }
            if (typeManager.IsSubtype(instOuter, otherOuter) && sameSig) {
                targetMark[otherIdx] = false
                break
            }
            otherIdx++
        }
        idx++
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
                    var setterHasImplicitMode = true
                    if (let Some(typeNode) <- fp.typeNode) { setterHasImplicitMode = typeNode.modal.isNone() }
                    if (fp.isPropSetterValue && fp.resolvedMode != ASTMode.NOT && setterHasImplicitMode) {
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
        // An if/match/try yields one of its branches; a branch that cannot complete normally (type
        // Nothing) contributes no value. Differing branch modes join to HALF, as in
        // LocalModeAnalysis.MergeBranchModes (std.fs file_info.cj:245 `let pathStr = if ...`,
        // std.ast parse_node.cj:695 `let macroNode = match ...`, ffi.cj:206 `try { ... } finally`).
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
                var joined: Option<ASTMode> = None
                for (branch in branches) {
                    if ((let Some(bt) <- branch.GetTy()) && bt.IsNothing()) { continue }
                    let m = Evaluate(branch) ?? return None;
                    joined = if (let Some(j) <- joined) { if (j == m) { j } else { ASTMode.HALF } } else { m }
                }
                return joined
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

private func ReceiverAtCall(call: CallExpr, ctx: Option<ASTContext>): ASTMode {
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

private func PermitsModalCall(typeManager: TypeManager, unit: FunctionMatchingUnit, call: CallExpr, receiver: ASTMode): Bool {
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
            let actual = if (i < unit.argumentModes.size && unit.argumentModes[i].isSome()) { unit.argumentModes[i] }
                else { CallSiteMode(typeManager, value, receiver, HashSet<Decl>()) }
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
    if (call.modal.isSome() || call.expectedLocalMode.isSome()) { return }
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
    let preferNot = actual.isNone() && hasNot
    if (!exact && !sub && !preferNot) { return }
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

private func ResolveOverload(typeManager: TypeManager, candidates: ArrayList<FunctionMatchingUnit>, ce: CallExpr,
    ctx: Option<ASTContext>): ArrayList<Int64> {
    let targetMark = ArrayList<Bool>()
    for (_ in candidates) {
        targetMark.add(true)
    }
    FilterOverriden(typeManager, candidates, targetMark)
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
    var idx: Int64 = 0
    while (idx < candidates.size) {
        if (!targetMark[idx]) {
            idx++
            continue
        }
        var otherIdx = idx + 1
        while (otherIdx < candidates.size) {
            if (!targetMark[otherIdx]) {
                otherIdx++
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
            otherIdx++
        }
        idx++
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
    var markIdx: Int64 = 0
    while (markIdx < targetMark.size) {
        if (targetMark[markIdx]) {
            out.add(markIdx)
        }
        markIdx++
    }
    return out
}

private func SortCallArgumentByParamOrder(fd: FuncDecl, ce: CallExpr, out: ArrayList<Option<FuncArg>>): Unit {
    let body = fd.funcBody.getOrThrow()
    CJC_ASSERT(!body.paramLists.isEmpty())
    let params = body.paramLists[0].params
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
        var paramIdx: Int64 = 0
        while (paramIdx < params.size) {
            if (params[paramIdx].identifier.Val() == argName) {
                out[paramIdx] = Some(arg)
                break
            }
            paramIdx++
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
                if (Ty.IsTyCorrect(current.GetTy())) {
                    current.SetTy(typeManager.ApplySubstPack(current.GetTy().getOrThrow(), typeMapping))
                }
                VisitAction.WALK_CHILDREN
        }
    )
    let _ = walker.Walk()
}

// Mirrors C++ TypeCheckCall.cpp:1461-1511.
private func ReorderCallArgument(typeManager: TypeManager, ctx: Option<ASTContext>, fmu: FunctionMatchingUnit,
    ce: CallExpr, argChecker: Option<CallArgChecker>): ArrayList<FuncDecl> {
    let out = ArrayList<FuncDecl>()
    let bodyParams = BodyParamList(fmu.fd).getOrThrow().params
    let desugarArgs = ArrayList<Option<FuncArg>>()
    let defaultArgs = ArrayList<FuncArg>()
    for (param in bodyParams) {
        if (param.TestAttr(Attribute.HAS_INITIAL)) {
            let defaultArg = CreateFuncArgForOptional(param)
            if (!fmu.fd.TestAttr(Attribute.TOOL_ADD)) {
                defaultArg.EnableAttr(Attribute.HAS_INITIAL)
            } else if (Ty.IsTyCorrect(defaultArg.GetTy()) &&
                !Ty.IsTyCorrect(defaultArg.expr.getOrThrow().GetTy())) {
                let checker = argChecker.getOrThrow()
                let checked = checker(defaultArg.GetTy().getOrThrow(), defaultArg)
                CJC_ASSERT(checked)
            }
            SpreadInstantiationTy(typeManager, defaultArg, fmu.typeMapping)
            defaultArgs.add(defaultArg)
            desugarArgs.add(Some(defaultArg))
        } else {
            desugarArgs.add(None)
        }
    }
    SortCallArgumentByParamOrder(fmu.fd, ce, desugarArgs)
    ce.desugarArgs = Some(desugarArgs)
    ce.ClearDefaultArgs()
    for (defaultArg in defaultArgs) {
        ce.defaultArgs.add(defaultArg)
    }
    let funcTy = (fmu.fd.GetTy().getOrThrow() as FuncTy).getOrThrow()
    if (IsGenericCall(ctx, ce, fmu.fd)) {
        return UpdateFuncGenericType(typeManager, ctx, fmu, ce)
    }
    var idx: Int64 = 0
    while (idx < funcTy.paramTys.size) {
        let arg = desugarArgs[idx].getOrThrow()
        if (arg.TestAttr(Attribute.HAS_INITIAL)) {
            idx++
            continue
        }
        if (arg.GetTy().isSome() && arg.GetTy().getOrThrow().IsIdeal()) {
            return out
        }
        idx++
    }
    ce.baseFunc.getOrThrow().SetTy(funcTy)
    ce.SetTy(GetCallTy(typeManager, ctx, ce, fmu.fd))
    out.add(fmu.fd)
    return out
}

private func TypeCheckCallGenericListContains(values: ArrayList<GenericsTy>, ty: Ty): Bool {
    for (value in values) {
        if (Ptr<Ty>(value) == Ptr<Ty>(ty)) {
            return true
        }
    }
    return false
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
    if (let None <- baseDecl.GetTy()) {
        return
    }
    let genericTys = GetAllGenericTys(baseDecl.GetTy().getOrThrow())
    let definedTys = baseTypeArgs.map({ args => TypeCheckCallCollectTypeArgTys(args) })
    var mapIdx: Int64 = 0
    while (mapIdx < mapping.entries.size) {
        let tys = mapping.entries.ValueAt(mapIdx)
        let retained = SubstTySet()
        var tyIdx: Int64 = 0
        while (tyIdx < tys.size) {
            let mappedTy = tys.ValueAt(tyIdx)
            if (!TypeCheckCallGenericListContains(genericTys, mappedTy.value) ||
                (definedTys.map({ types => TyListContains(types, mappedTy.value) }) ?? false)) {
                retained.add(mappedTy)
            }
            tyIdx++
        }
        mapping.entries.SetValueAt(mapIdx, retained)
        mapIdx++
    }
}

// Mirrors C++ ExtraScopes.cpp:237-293.
func GenerateTypeMappingForBaseExpr(typeManager: TypeManager, baseExpr: Expr,
    typeMapping: SubstPack): Unit {
    let memberAccess = match (baseExpr as MemberAccess) {
        case Some(value) => value
        case None => return
    }
    let memberBase = match (memberAccess.baseExpr) {
        case Some(value) => value
        case None => return
    }
    let memberBaseTy = match (memberBase.GetTy()) {
        case Some(value) => value
        case None => return
    }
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
                    let outerTy = match (outerDecl.GetTy()) {
                        case Some(value) => value
                        case None => return
                    }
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
                    var mapIdx: Int64 = 0
                    while (mapIdx < directMapping.u2i.entries.size) {
                        let tyVar = directMapping.u2i.entries.KeyAt(mapIdx)
                        if (!TypeCheckCallGenericListContains(genericTysInst, tyVar.value)) {
                            removed.add(tyVar)
                        }
                        mapIdx++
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

// Mirrors C++ ExtraScopes.cpp:204-233.
private func GenerateSubstPackByTyArgs(typeManager: TypeManager, tmaps: SubstPack,
    typeArgs: Option<ArrayList<Type>>, generic: Generic): Unit {
    let tyParamSize = generic.typeParameters.size
    let tyArgSize = typeArgs.map({ args => args.size }) ?? 0
    if (tyParamSize < tyArgSize) {
        return
    }
    var idx: Int64 = 0
    while (idx < tyParamSize) {
        let typeParam = generic.typeParameters[idx]
        if (let Some(paramTy) <- typeParam.GetTy()) {
            if (Ty.IsTyCorrect(paramTy)) {
                if (let Some(genericTy) <- (paramTy as GenericsTy)) {
                    if (!tmaps.u2i.Contains(genericTy)) {
                        tmaps.u2i.Put(genericTy, typeManager.AllocTyVar())
                    }
                    if (idx < tyArgSize) {
                        if (let Some(typeArgTy) <- typeArgs.getOrThrow()[idx].GetTy()) {
                            if (Ty.IsTyCorrect(typeArgTy) && !typeArgTy.HasIntersectionTy()) {
                                if (let Some(mappedTy) <- tmaps.u2i.Get(genericTy)) {
                                    if (let Some(instGenTy) <- (mappedTy as GenericsTy)) {
                                        // C++ ExtraScopes.cpp:229 assigns a singleton set,
                                        // replacing every prior instantiation for this key.
                                        let instTys = SubstTySet()
                                        instTys.add(Ptr<Ty>(typeArgTy))
                                        tmaps.inst.entries.Set(Ptr<GenericsTy>(instGenTy), instTys)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        idx++
    }
}

// C++ src/Sema/TypeCheckCall.cpp:938 GenerateTypeMappingByTyArgs.
private func GenerateTypeMappingByTyArgs(typeArgs: ArrayList<Type>, generic: Generic): TypeSubst {
    let typeMapping = TypeSubst()
    let typeArgsSize = typeArgs.size
    if (generic.typeParameters.size != typeArgsSize) {
        return typeMapping
    }
    var idx: Int64 = 0
    while (idx < typeArgsSize) {
        let typeParam = generic.typeParameters[idx]
        var typeArgTy: Ty = TypeManager.GetInvalidTy()
        if (let Some(ty) <- typeArgs[idx].GetTy()) {
            if (ty.HasIntersectionTy()) {
                idx++
                continue
            }
            typeArgTy = ty
        }
        if (let Some(paramTy) <- typeParam.GetTy()) {
            if (Ty.IsTyCorrect(paramTy) && Ty.IsTyCorrect(typeArgTy)) {
                if (let Some(genericTy) <- (paramTy as GenericsTy)) {
                    typeMapping.Put(genericTy, typeArgTy)
                }
            }
        }
        idx++
    }
    return typeMapping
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

// Mirrors C++ ExtraScopes.cpp:28-41.
private func IsBaseTypeOmittedTypeArgs(memberAccess: MemberAccess): Bool {
    let baseExpr = match (memberAccess.baseExpr) {
        case Some(value) => value
        case None => return false
    }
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
    let nameReference = match (baseExpr as NameReferenceExpr) {
        case Some(value) => value
        case None => return false
    }
    return !nameReference.HasNonEmptyInstantiationTypes() && NeedFurtherInstantiation(baseExpr)
}

// Mirrors C++ ExtraScopes.cpp:107-144.
private func GenerateTypeMappingByCallContext(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: ASTContext, fd: FuncDecl, ce: CallExpr, typeMapping: SubstPack): Bool {
    let structDecl = match (fd.outerDecl) {
        case Some(value) => value
        case None => return false
    }
    let structTy = match (structDecl.GetTy()) {
        case Some(value) => value
        case None => return false
    }
    if (!Ty.IsTyCorrect(structTy)) {
        return false
    }
    if (!structDecl.TestAttr(Attribute.GENERIC)) {
        return true
    }
    let sym = match (TypeCheckCallGetCurStructSymbol(ctx, ce.scopeName)) {
        case Some(value) => value
        case None => return false
    }
    let symNode = match (sym.node) {
        case Some(value) => value
        case None => return false
    }
    let symTy = match (symNode.GetTy()) {
        case Some(value) => value
        case None => return false
    }
    let promotedTys = Promotion(typeManager).Promote(symTy, structTy)
    var generated = false
    for (promoteTy in promotedTys.values) {
        if (!Ty.IsTyCorrect(promoteTy)) {
            continue
        }
        let isConstraintFit = if (GetCurrentGeneric(fd, ce).isSome()) {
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

// Mirrors C++ ExtraScopes.cpp:147-204.
private func GenerateExtendGenericTypeMapping(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: ASTContext, fd: FuncDecl, ce: CallExpr, typeMapping: SubstPack): Bool {
    let outerDecl = match (fd.outerDecl) {
        case Some(value) => value
        case None => return false
    }
    let extendDecl = match (outerDecl as ExtendDecl) {
        case Some(value) => value
        case None => return false
    }
    let extendedType = match (extendDecl.extendedType) {
        case Some(value) => value
        case None => return false
    }
    let extendedTy = match (extendedType.GetTy()) {
        case Some(value) => value
        case None => return false
    }
    if (!Ty.IsTyCorrect(extendedTy)) {
        return false
    }
    let base = match (ce.baseFunc) {
        case Some(value) => value
        case None => return false
    }
    if (GetCurrentGeneric(fd, ce).isNone() && extendDecl.TestAttr(Attribute.GENERIC) &&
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

    let memberAccess = match (base as MemberAccess) {
        case Some(value) => value
        case None => return false
    }
    let memberBase = match (memberAccess.baseExpr) {
        case Some(value) => value
        case None => return false
    }
    let memberBaseTy = match (memberBase.GetTy()) {
        case Some(value) => value
        case None => return false
    }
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

// Mirrors C++ TypeCheckUtil.cpp:382-392.
internal func IsGenericUpperBoundCall(expr: Expr, target: Decl): Bool {
    let memberAccess = match (expr as MemberAccess) {
        case Some(value) => value
        case None => return false
    }
    let baseExpr = match (memberAccess.baseExpr) {
        case Some(value) => value
        case None => return false
    }
    let baseTy = match (baseExpr.GetTy()) {
        case Some(value) => value
        case None => return false
    }
    if (!baseTy.IsGeneric() || target.outerDecl.isNone()) {
        return false
    }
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
    // Mirrors C++ ExtraScopes.cpp:303-339.
    public func SetRefDecl(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ctx: Option<ASTContext>,
        fd: FuncDecl, ce: CallExpr): Bool {
        refMaps = SubstPack()
        if (let Some(base) <- ce.baseFunc) {
            let typeArgs = GetEffectiveTypeArgsForCall(base)
            let isInStructDecl = fd.outerDecl.isSome() && fd.outerDecl.getOrThrow().IsNominalDecl() &&
                !TypeCheckCallIsTypeObjectCreation(fd, ce)
            if (IsGenericUpperBoundCall(base, fd)) {
                if (let Some(memberAccess) <- (base as MemberAccess)) {
                    GenerateTypeMappingForUpperBounds(typeManager, memberAccess, fd, refMaps)
                }
            } else if (isInStructDecl && fd.outerDecl.getOrThrow().astKind == ASTKind.EXTEND_DECL) {
                if (let Some(ctxValue) <- ctx) {
                    if (!GenerateExtendGenericTypeMapping(typeManager, diag, ctxValue, fd, ce, refMaps)) {
                        return false
                    }
                } else {
                    return false
                }
            } else {
                if (GetCurrentGeneric(fd, ce).isNone() &&
                    (let Some(args) <- typeArgs) && !args.isEmpty()) {
                    if (let Some(diagValue) <- diag) {
                        DiagRef(diagValue, ce, BasicDiagKindRefactor.sema_non_generic_function_with_type_argument)
                    }
                    return false
                }
                if (let Some(_) <- (base as RefExpr)) {
                    if (isInStructDecl) {
                        if (let Some(ctxValue) <- ctx) {
                            if (!GenerateTypeMappingByCallContext(typeManager, diag, ctxValue, fd, ce, refMaps)) {
                                return false
                            }
                        } else {
                            return false
                        }
                    }
                } else if (let Some(_) <- (base as MemberAccess)) {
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


// Mirrors C++ TypeArgumentInference.cpp:28-37.
private func GetUnivTyVarsToSolve(maps: SubstPack): TyVars {
    let ret = TyVars()
    var mapIdx: Int64 = 0
    while (mapIdx < maps.u2i.entries.size) {
        let tyVar = maps.u2i.entries.KeyAt(mapIdx)
        let ty = maps.u2i.entries.ValueAt(mapIdx)
        if (let Some(instTyVar) <- (ty as GenericsTy)) {
            if (let None <- maps.inst.Get(instTyVar)) {
                ret.add(tyVar.value)
            }
        }
        mapIdx++
    }
    return ret
}

// Mirrors C++ TypeArgumentInference.cpp:40-51.
private func TryReplaceIdeal(ty: Option<Ty>): Option<Ty> {
    if (let Some(value) <- ty) {
        if (value.kind == TypeKind.TYPE_IDEAL_INT) {
            return Some(TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64))
        } else if (value.kind == TypeKind.TYPE_IDEAL_FLOAT) {
            return Some(TypeManager.GetPrimitiveTy(TypeKind.TYPE_FLOAT64))
        }
    }
    return ty
}

// Mirrors C++ TypeArgumentInference.cpp:53-70.
private func MakeOneBlameHint(blame: Blame): String {
    let lb = TryReplaceIdeal(blame.lb)
    let ub = TryReplaceIdeal(blame.ub)
    return match (blame.style) {
        case BlameStyle.ARGUMENT =>
            "of type '" + lb.getOrThrow().String() +
                "', should match parameter type '" + ub.getOrThrow().String() + "'"
        case BlameStyle.RETURN =>
            "of return type '" + lb.getOrThrow().String() +
                "', should match expected type '" + ub.getOrThrow().String() + "'"
        case BlameStyle.CONSTRAINT => ""
    }
}

// Mirrors C++ TypeArgumentInference.cpp:72-156.
private func MakeBlameMsg(builder: DiagnosticBuilder, diagInfo: SolvingErrInfo): Unit {
    match (diagInfo.style) {
        case SolvingErrStyle.NO_CONSTRAINT =>
            let tyVar = diagInfo.tyVar.getOrThrow()
            let decl = tyVar.decl.getOrThrow()
            AddNote(builder, decl, MakeRangeForDeclIdentifier(decl),
                "no information known for type variable '" + tyVar.String() + "'")
        case SolvingErrStyle.ARG_MISMATCH =>
            let blame = diagInfo.blames[0].values[0]
            let lb = TryReplaceIdeal(blame.lb).getOrThrow()
            let ub = TryReplaceIdeal(blame.ub).getOrThrow()
            let src = blame.src.getOrThrow()
            let subDiag = SubDiagnostic("mismatched types")
            subDiag.AddMainHint(MakeRange(src.GetBegin(), src.GetEnd()),
                "of type '" + lb.String() + "', impossible to match parameter type '" + ub.String() + "'")
            builder.AddNote(subDiag)
        case SolvingErrStyle.RET_MISMATCH =>
            let blame = diagInfo.blames[0].values[0]
            let lb = TryReplaceIdeal(blame.lb).getOrThrow()
            let ub = TryReplaceIdeal(blame.ub).getOrThrow()
            let src = blame.src.getOrThrow()
            let subDiag = SubDiagnostic("mismatched types")
            subDiag.AddMainHint(MakeRange(src.GetBegin(), src.GetEnd()),
                "of return type '" + lb.String() + "', impossible to match expected type '" + ub.String() + "'")
            builder.AddNote(subDiag)
        case SolvingErrStyle.CONFLICTING_CONSTRAINTS =>
            let tyVar = diagInfo.tyVar.getOrThrow()
            var constraintsMsg = ""
            let indentStr = "\n      "
            for (lb0 in diagInfo.lbs) {
                let lb = TryReplaceIdeal(Some(lb0)).getOrThrow()
                constraintsMsg += indentStr + "'" + lb.String() + " <: " + tyVar.String() + "'"
            }
            for (ub0 in diagInfo.ubs) {
                let ub = TryReplaceIdeal(Some(ub0)).getOrThrow()
                constraintsMsg += indentStr + "'" + tyVar.String() + " <: " + ub.String() + "'"
            }
            let decl = tyVar.decl.getOrThrow()
            AddNote(builder, decl, MakeRangeForDeclIdentifier(decl),
                "following constraints for type variable '" + tyVar.String() +
                "' cannot be solved:" + constraintsMsg)
            var blameId: Int64 = 0
            for (lb0 in diagInfo.lbs) {
                let lb = TryReplaceIdeal(Some(lb0)).getOrThrow()
                let msg = "constraint '" + lb.String() + " <: " + tyVar.String() + "' may come from:"
                for (blame in diagInfo.blames[blameId].values) {
                    let src = blame.src.getOrThrow()
                    let subDiag = SubDiagnostic(msg)
                    subDiag.AddMainHint(MakeRange(src.GetBegin(), src.GetEnd()), MakeOneBlameHint(blame))
                    builder.AddNote(subDiag)
                }
                blameId++
            }
            for (ub0 in diagInfo.ubs) {
                let ub = TryReplaceIdeal(Some(ub0)).getOrThrow()
                let msg = "constraint '" + tyVar.String() + " <: " + ub.String() + "' may come from:"
                for (blame in diagInfo.blames[blameId].values) {
                    let src = blame.src.getOrThrow()
                    let subDiag = SubDiagnostic(msg)
                    subDiag.AddMainHint(MakeRange(src.GetBegin(), src.GetEnd()), MakeOneBlameHint(blame))
                    builder.AddNote(subDiag)
                }
                blameId++
            }
        case SolvingErrStyle.DEFAULT => ()
    }
}

private func TyListContains(values: ArrayList<Ty>, ty: Ty): Bool {
    for (value in values) {
        if (SameTy(value, ty)) {
            return true
        }
    }
    return false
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
    var mapIdx: Int64 = 0
    while (mapIdx < subst.entries.size) {
        if (subst.entries.ValueAt(mapIdx).Contains(tyVar)) {
            return true
        }
        mapIdx++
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
    if (let Some(targetVar) <- (target as GenericsTy)) {
        for (value in values) {
            if (SameTy(value, targetVar)) {
                return true
            }
        }
    }
    return false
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

private func CloneFuncTyCfgForQuest(funcTy: FuncTy): FuncTyConfig {
    return funcTy.CopyConfig()
}

private func UnsolvedAsQuest(typeManager: TypeManager, tyVarsToSolve: ArrayList<GenericsTy>, ty: Ty): Option<Ty> {
    if (!Ty.IsTyCorrect(ty)) {
        return Some(ty)
    }
    if (let Some(funcTy) <- (ty as FuncTy)) {
        let paramTys = ArrayList<Ty>()
        for (paramTy in funcTy.paramTys) {
            if (!IsConcreteForTyArgSynthesis(tyVarsToSolve, paramTy)) {
                return None
            }
            paramTys.add(paramTy)
        }
        if (let Some(retTy) <- UnsolvedAsQuest(typeManager, tyVarsToSolve, funcTy.retTy)) {
            return Some(typeManager.GetFunctionTy(paramTys.toArray(), retTy, cfg: CloneFuncTyCfgForQuest(funcTy)))
        }
        return None
    }
    if (IsConcreteForTyArgSynthesis(tyVarsToSolve, ty)) {
        return Some(ty)
    }
    return Some(TypeManager.GetQuestTy())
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
    var mapIdx: Int64 = 0
    while (mapIdx < instMapping.u2i.entries.size) {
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
                mapIdx++
                continue
            }
            for (upperBound in tyVar.value.upperBounds) {
                let bounds = typeManager.constraints.GetOrCreate(instTv)
                bounds.ubs.Add(typeManager.InstOf(upperBound))
            }
        }
        mapIdx++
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
                        if (let Some(_) <- (node as LambdaExpr)) {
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
    match (left) {
        case Some(leftDecl) => if (let Some(rightDecl) <- right) {
            SameDecl(leftDecl, rightDecl)
        } else {
            false
        }
        case None => match (right) {
            case Some(_) => false
            case None => true
        }
    }
}

private func TryUpdateEnumTyByTarget(ce: CallExpr, fd: FuncDecl, retTarget: Option<Ty>): Unit {
    if (let Some(baseFunc) <- ce.baseFunc) {
        if (let Some(memberAccess) <- (baseFunc as MemberAccess)) {
            if (let Some(baseExpr) <- memberAccess.baseExpr) {
                if (IsEnumCtorWithoutTypeArgs(memberAccess, Some(fd)) &&
                    SameDeclOpt(Ty.GetDeclPtrOfTy(retTarget), fd.outerDecl)) {
                    baseExpr.SetTy(retTarget.getOrThrow())
                }
            }
        }
    }
}

private func HasInvalidArgTy(argTys: ArrayList<Ty>): Bool {
    for (argTy in argTys) {
        // Initial is an unresolved placeholder (e.g. a contextual lambda), not a diagnosed error.
        if (!Ty.IsTyCorrect(argTy) && !Ty.IsInitialTy(argTy)) {
            return true
        }
    }
    return false
}

// Mirrors C++ TypeArgumentInference.cpp:431-535.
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
            if ((let None <- stat.solution) || stat.unsolvedCount > 0) {
                stat.solution = None
                // Use the types synthesized for this candidate, not FuncArg.ty: other candidates and the speculative
                // check in PropagatePlaceholderAndSolve overwrite that field and discard their diagnostics.
                // Check ds.HasError() before emitting ignoredEnumCtor diagnostics so generic enum constructors
                // without type arguments do not suppress the enclosing call's sema_unable_to_infer_generic_func
                // (mirrors C++ TypeArgumentInference.cpp:525-586).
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
            PData.Reset(typeManager.constraints)
            return ErrOrSubst(stat.solution.getOrThrow())
        }
    }
    return ErrOrSubst(SolvingErrInfo())
}

// Mirrors C++ TypeArgumentInference.cpp:541-555.
private func GenerateTypeMappingForCall(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: Option<ASTContext>, candidate: FunctionCandidate, inferenceFailure: Option<CallInferenceFailure>,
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
        for (mapping in GenerateTypeMappingByInference(typeManager, diag, ctx, candidate, inferenceFailure,
            target, argChecker, argSynthesizer, declSynthesizer)) {
            typeMappings.add(mapping)
        }
    } else {
        typeMappings.add(instMapping)
    }
    instCtxScope.Close()
    return typeMappings
}

// Mirrors C++ TypeArgumentInference.cpp:557-588.
private func GenerateTypeMappingByInference(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: Option<ASTContext>, candidate: FunctionCandidate, _: Option<CallInferenceFailure>,
    target: Option<Ty>, argChecker: Option<CallArgChecker>, argSynthesizer: Option<(FuncArg) -> Ty>,
    declSynthesizer: Option<CallDeclSynthesizer>): ArrayList<SubstPack> {
    let ce = candidate.ce
    let fd = candidate.fd
    if (!Ty.IsTyCorrect(fd.GetTy()) || !(fd.GetTy() ?? TypeManager.GetInvalidTy()).IsFunc()) {
        return ArrayList<SubstPack>()
    }
    let typeMappings = ArrayList<SubstPack>()
    let realCtx = ctx ?? return typeMappings
    let hasInvalidArg = BoolRef()
    for (args in candidate.argCombinations) {
        if (HasInvalidArgTy(args)) {
            hasInvalidArg.value = true
            break
        }
    }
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

// Mirrors C++ TypeArgumentInference.cpp:158-206.
private func DiagnoseForCallInference(diag: Option<BasicDiagnosticEngine>, ce: CallExpr, fd: FuncDecl,
    maps: SubstPack, diagInfo: SolvingErrInfo): Unit {
    if (let Some(diagValue) <- diag) {
        if (let Some(baseFunc) <- ce.baseFunc) {
            let tyVars = GetUnivTyVarsToSolve(maps)
            let builder = DiagnoseRefactor(
                diagValue, BasicDiagKindRefactor.sema_unable_to_infer_generic_func, baseFunc)
            var typeStr = "'" + fd.GetTy().getOrThrow().String() + "'"
            if (let Some(memberAccess) <- (baseFunc as MemberAccess)) {
                if (let Some(baseExpr) <- memberAccess.baseExpr) {
                    if (Ty.IsTyCorrect(baseExpr.GetTy())) {
                        let refBase = baseExpr as RefExpr
                        let isNormalRef = if (let Some(refExpr) <- refBase) {
                            !refExpr.isThis && !refExpr.isSuper
                        } else {
                            true
                        }
                        if (isNormalRef) {
                            typeStr += " in context type '" + baseExpr.GetTy().getOrThrow().String() + "'"
                        }
                    }
                }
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
            if (!constraintStr.isEmpty()) {
                let comma = constraintStr.lastIndexOf(",").getOrThrow()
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
    }
}

private func FillEnumTypeArgumentsTy(typeManager: TypeManager, ctorDecl: Decl, typeMapping: SubstPack,
    ma: MemberAccess): Unit {
    let enumDecl = match (ctorDecl.outerDecl) {
        case Some(outerDecl) => match (outerDecl as EnumDecl) {
            case Some(value) => value
            case None => return
        }
        case None => return
    }
    let generic = match (enumDecl.generic) {
        case Some(value) => value
        case None => return
    }
    let baseExpr = ma.baseExpr.getOrThrow()
    if (let Some(ref) <- (baseExpr as NameReferenceExpr)) {
        if (!ref.HasNonEmptyTypeArguments()) {
            ref.ClearInstantiationTypes()
        }
        if (!ref.HasNonEmptyInstantiationTypes()) {
            for (typeParam in generic.typeParameters) {
                let genericTy = (typeParam.GetTy().getOrThrow() as GenericsTy).getOrThrow()
                ref.instTys.add(typeManager.ApplySubstPack(genericTy, typeMapping))
            }
        }
    }
    baseExpr.SetTy(typeManager.ApplySubstPack(enumDecl.GetTy().getOrThrow(), typeMapping))
    let enumCallNoTyArgs = !ma.HasNonEmptyTypeArguments() && !HasSyntaxTypeArguments(baseExpr)
    if (enumCallNoTyArgs) {
        ma.SetTy(typeManager.ApplySubstPack(ma.GetTy().getOrThrow(), typeMapping))
    }
}

private func FillTypeArgumentsTy(typeManager: TypeManager, fd: FuncDecl, ce: CallExpr, typeMapping: SubstPack): Unit {
    let generic = GetCurrentGeneric(fd, ce)
    if (let Some(base) <- ce.baseFunc) {
        if ((let Some(ref) <- (base as NameReferenceExpr)) && (let Some(genericDecl) <- generic)) {
            if (!ref.HasNonEmptyTypeArguments()) {
                ref.ClearInstantiationTypes()
            }
            if (!ref.HasNonEmptyInstantiationTypes()) {
                for (typeParam in genericDecl.typeParameters) {
                    let genericTy = (typeParam.GetTy().getOrThrow() as GenericsTy).getOrThrow()
                    ref.instTys.add(typeManager.ApplySubstPack(genericTy, typeMapping))
                }
            }
        }
    }

    let memberAccess = match (ce.baseFunc) {
        case Some(base) => match (base as MemberAccess) {
            case Some(value) => value
            case None => return
        }
        case None => return
    }
    let outerDecl = match (fd.outerDecl) {
        case Some(value) => value
        case None => return
    }
    if (fd.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
        FillEnumTypeArgumentsTy(typeManager, fd, typeMapping, memberAccess)
        return
    }
    if (let Some(baseExpr) <- memberAccess.baseExpr) {
        if (let Some(innerMemberAccess) <- (baseExpr as MemberAccess)) {
            if (let Some(innerTarget) <- innerMemberAccess.target) {
                if (innerTarget.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
                    FillEnumTypeArgumentsTy(typeManager, innerTarget, typeMapping, innerMemberAccess)
                }
            }
        }
    }

    let baseExpr = memberAccess.baseExpr.getOrThrow()
    let baseDecl = match (GetRealTarget(baseExpr.GetTarget())) {
        case Some(value) => value
        case None => return
    }
    let ref = match (baseExpr as NameReferenceExpr) {
        case Some(value) => value
        case None => return
    }
    let baseGeneric = match (baseDecl.GetGeneric()) {
        case Some(value) => value
        case None => return
    }
    let typeAccessOmitTypeArgs =
        (fd.TestAttr(Attribute.STATIC) || baseDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR)) && !ref.HasNonEmptyInstantiationTypes()
    if (!typeAccessOmitTypeArgs) {
        return
    }
    if (baseDecl != outerDecl) {
        var mapping = TypeSubst()
        let outerDeclTy = typeManager.GetInstantiatedTy(outerDecl.GetTy().getOrThrow(), typeMapping.u2i)
        if (let Some(baseDeclTy) <- baseDecl.GetTy()) {
            if (outerDecl.GetTy().isSome()) {
                mapping = MultiTypeSubstToTypeSubst(
                    Promotion(typeManager).GetDowngradeTypeMapping(baseDeclTy, outerDeclTy))
            }
        }
        typeManager.PackMapping(typeMapping, mapping)
    }
    for (typeParameter in baseGeneric.typeParameters) {
        let genericTy = (typeParameter.GetTy().getOrThrow() as GenericsTy).getOrThrow()
        ref.instTys.add(typeManager.ApplySubstPack(genericTy, typeMapping))
    }
    baseExpr.SetTy(typeManager.ApplySubstPack(baseExpr.GetTy().getOrThrow(), typeMapping))
}

private func CheckCallArgCompatible(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ce: CallExpr,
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
    // C++ CheckWithCache(ctx, paramTy, arg) => arg <: param (TypeCheckCall.cpp)
    if (!typeManager.IsSubtype(normalizedArgTy, normalizedParamTy)) {
        if (let Some(diagValue) <- diag) {
            DiagRef(diagValue, ce.args[idx], BasicDiagKindRefactor.sema_parameters_and_arguments_mismatch)
        }
        return false
    }
    return true
}

private func CheckCallCompatible(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ce: CallExpr,
    fd: FuncDecl, paramTys: ArrayList<Ty>, stat: MatchingStat, argChecker: Option<CallArgChecker>): Bool {
    if (paramTys.size != ce.args.size) {
        return false
    }
    let shouldClearArg = argChecker.isSome()
    var idx: Int64 = 0
    while (idx < paramTys.size) {
        let paramTy = paramTys[idx]
        if (shouldClearArg) {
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
            idx++
            continue
        }
        if (Ty.IsCStructType(argTy) && !SameTy(argTy, paramTy)) {
            if (let Some(diagValue) <- diag) {
                DiagRef(diagValue, ce.args[idx], BasicDiagKindRefactor.sema_cstruct_cannot_autobox, args: [paramTy.String()])
            }
            return false
        }
        stat.matchedArgs++
        idx++
    }
    return true
}

// C++ src/Sema/TypeCheckCall.cpp:2065 ReInferCallArgs.
private func ReInferCallArgs(typeManager: TypeManager, ce: CallExpr, legal: FunctionMatchingUnit,
    argChecker: Option<CallArgChecker>): Unit {
    let checker = argChecker ?? return
    var idx: Int64 = 0
    while (idx < legal.tysInArgOrder.size && idx < ce.args.size) {
        let instTy = typeManager.ApplySubstPack(legal.tysInArgOrder[idx], legal.typeMapping)
        let _ = checker(instTy, ce.args[idx])
        idx++
    }
}

// C++ src/Sema/TypeCheckCall.cpp:2075 RecoverCallArgs.
internal func RecoverCallArgs(ce: CallExpr, argsTys: ArrayList<Option<Ty>>, argChecker: Option<CallArgChecker>): Unit {
    if (argsTys.isEmpty() || argsTys.size != ce.args.size) {
        return
    }
    if (let Some(fd) <- ce.resolvedFunction) {
        UpdateCallTargetsForLSP(ce, fd)
    }
    let checker = argChecker ?? return
    var idx: Int64 = 0
    while (idx < argsTys.size) {
        let _ = checker(argsTys[idx].getOrThrow(), ce.args[idx])
        idx++
    }
}

// C++ src/Sema/TypeCheckGeneric.cpp:218-284 TypeCheckerImpl::CheckGenericDeclInstantiation.
private func CheckGenericDeclInstantiation(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    decl: Decl, typeArgs: ArrayList<Ty>, checkNode: Node,
    typeNodes!: Option<ArrayList<Type>> = None): Bool {
    let genericParams = GetDeclTypeParams(decl)
    if (!Ty.IsTyCorrect(decl.GetTy()) || typeArgs.isEmpty() || genericParams.size != typeArgs.size) {
        if (let Some(diagValue) <- diag) {
            DiagRefEmit(diagValue, checkNode, BasicDiagKindRefactor.sema_generic_argument_no_match)
        }
        return false
    }
    let instMap = MultiTypeSubst()
    if (let Some(memberAccess) <- (checkNode as MemberAccess)) {
        GenerateTypeMappingForBaseExpr(typeManager, memberAccess, instMap)
    }
    let instantiateMap = MultiTypeSubstToTypeSubst(instMap)
    let generic = decl.GetGeneric()
    if (let None <- generic) {
        return true
    }
    let directMapping = GenerateTypeMapping(decl, typeArgs)
    var mapIdx: Int64 = 0
    while (mapIdx < directMapping.entries.size) {
        instantiateMap.Put(directMapping.entries.KeyAt(mapIdx).value, directMapping.entries.ValueAt(mapIdx))
        mapIdx++
    }
    for (constraint in generic.getOrThrow().genericConstraints) {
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

private func CheckGenericDeclInstantiation(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    decl: Decl, typeNodes: ArrayList<Type>, checkNode: Node): Bool {
    let typeArgs = ArrayList<Ty>()
    for (typeNode in typeNodes) {
        if (let Some(ty) <- typeNode.GetTy()) {
            typeArgs.add(ty)
        } else {
            if (let Some(diagValue) <- diag) {
                DiagRefEmit(diagValue, checkNode, BasicDiagKindRefactor.sema_generic_argument_no_match)
            }
            return false
        }
    }
    return CheckGenericDeclInstantiation(typeManager, diag, decl, typeArgs, checkNode, typeNodes: typeNodes)
}

// C2e[B]: C++ src/Sema/TypeCheckReference.cpp:122 ReplaceWithGenericTyInInheritableDecl.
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

// C2e[B]: C++ src/Sema/TypeCheckCall.cpp:1116 CheckAndGetMappingForTypeDecl.
// Selfhost MultiTypeSubst stores generic-ty keys, matching the reachable body after C++'s generic-key guard.
private func CheckAndGetMappingForTypeDecl(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    baseExpr: Expr, typeDecl: Decl, targetDecl: Decl, typeMapping: SubstPack): Bool {
    let mts = MultiTypeSubst()
    var mapping = MultiTypeSubst()
    if (let Some(baseTy) <- baseExpr.GetTy()) {
        if (let Some(targetTy) <- targetDecl.GetTy()) {
            mapping = Promotion(typeManager).GetPromoteTypeMapping(baseTy, targetTy)
        }
    }
    var mapIdx: Int64 = 0
    while (mapIdx < mapping.entries.size) {
        let tyVar = mapping.entries.KeyAt(mapIdx)
        let tys = mapping.entries.ValueAt(mapIdx)
        var tyIdx: Int64 = 0
        while (tyIdx < tys.size) {
            let ty = tys.ValueAt(tyIdx)
            if (ty.value.IsGeneric()) {
                if (let Some(genTy) <- (ty.value as GenericsTy)) {
                    mts.Put(genTy, typeManager.ApplySubstPack(tyVar.value, typeMapping))
                }
            }
            tyIdx++
        }
        mapIdx++
    }
    var valid = true
    var diagMessage = ""
    mapIdx = 0
    while (mapIdx < mts.entries.size) {
        let tyVar = mts.entries.KeyAt(mapIdx)
        let tys = mts.entries.ValueAt(mapIdx)
        if (tys.size > 1) {
            if (!diagMessage.isEmpty()) {
                diagMessage += ", "
            }
            let values = ArrayList<Ty>()
            var tyIdx: Int64 = 0
            while (tyIdx < tys.size) {
                values.add(tys.ValueAt(tyIdx).value)
                tyIdx++
            }
            diagMessage += "'" + tyVar.value.String() + "' to '" + Ty.GetTypesToStr(values, "', '") + "'"
            valid = false
        }
        mapIdx++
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

// C2e[B]: C++ src/Sema/TypeCheckCall.cpp:1171-1213 (outer-decl constraint block of
// CheckCandidateConstrains). Replaces the earlier simplified func-own-generic approximation.
private func CheckInstantiatedCandidateGenericDecl(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ce: CallExpr, fd: FuncDecl, typeMapping: SubstPack): Bool {
    let ignored = match (fd.outerDecl) {
        case Some(outer) => !outer.IsNominalDecl() || !Ty.IsTyCorrect(outer.GetTy())
        case None => true
    }
    if (ignored) {
        return true
    }
    var structDecl = fd.outerDecl.getOrThrow()
    if (let Some(base) <- ce.baseFunc) {
        if (let Some(ma) <- (base as MemberAccess)) {
            if (let Some(baseExpr) <- ma.baseExpr) {
                if (Ty.IsTyCorrect(baseExpr.GetTy())) {
                    var baseTy = baseExpr.GetTy().getOrThrow()
                    if (let Some(structTy) <- structDecl.GetTy()) {
                        if (let Some(res) <- typeManager.GetExtendDeclByInterface(baseTy, structTy)) {
                            structDecl = res
                        }
                    }
                    if (let None <- structDecl.GetGeneric()) {
                        return true
                    }
                    var typeDecl: Option<Decl> = None
                    if (let Some(td) <- Ty.GetInheritableDeclPtrOfTy(Some(baseTy))) {
                        let tdDecl: Decl = td
                        typeDecl = Some(tdDecl)
                    }
                    let sameStructTypeDecl = SameDeclOpt(typeDecl, Some(structDecl))
                    if (sameStructTypeDecl && (let Some(typeArgs) <- GetSyntaxTypeArguments(baseExpr)) &&
                        !NeedFurtherInstantiation(typeArgs)) {
                        return CheckGenericDeclInstantiation(typeManager, diag, structDecl, typeArgs, baseExpr)
                    }
                    let needCheckTypeInconsistency = match (typeDecl) {
                        case Some(td) => td.TestAttr(Attribute.GENERIC) && !sameStructTypeDecl
                        case None => false
                    }
                    if (needCheckTypeInconsistency) {
                        if (!CheckAndGetMappingForTypeDecl(typeManager, diag, baseExpr, typeDecl.getOrThrow(),
                            structDecl, typeMapping)) {
                            return false
                        }
                    }
                    if (structDecl.astKind == ASTKind.EXTEND_DECL) {
                        if (let Some(td) <- typeDecl) {
                            baseTy = replaceWithGenericTyInInheritableDecl(typeManager, baseTy, structDecl, td)
                        }
                    }
                    if (let Some(structTy) <- structDecl.GetTy()) {
                        let prRes = Promotion(typeManager).Promote(baseTy, structTy)
                        if (prRes.values.isEmpty()) {
                            return true
                        }
                        let instTy = typeManager.ApplySubstPack(prRes.values[0], typeMapping)
                        return Ty.IsTyCorrect(instTy) &&
                            CheckGenericDeclInstantiation(typeManager, diag, structDecl, instTy.typeArgs,
                                baseExpr)
                    }
                    return true
                }
            }
        }
    }
    if (IsClassOrEnumConstructor(fd) && (let Some(base) <- ce.baseFunc) &&
        (let Some(args) <- GetSyntaxTypeArguments(base)) && !NeedFurtherInstantiation(args)) {
        return CheckGenericDeclInstantiation(typeManager, diag, structDecl, args, base)
    }
    return true
}

private func CheckCandidateConstrains(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ce: CallExpr,
    fd: FuncDecl, typeMapping: SubstPack): Bool {
    if (fd.TestAttr(Attribute.GENERIC) && (let Some(base) <- ce.baseFunc) &&
        (let Some(args) <- GetSyntaxTypeArguments(base)) && !NeedFurtherInstantiation(args) &&
        !CheckGenericDeclInstantiation(typeManager, diag, fd, args, base)) {
        return false
    }
    return CheckInstantiatedCandidateGenericDecl(typeManager, diag, ce, fd, typeMapping)
}

internal func BuildCallSiteSigContext(ctx: Option<ASTContext>, ce: CallExpr): CallSiteSigContext {
    let argCount = ce.args.size
    var positionalArgCount: Int64 = 0
    var sawNamed = false
    var allPositionalArgs = true
    for (arg in ce.args) {
        let isImplicit = arg.TestAttr(Attribute.IMPLICIT_ADD)
        let hasName = !arg.name.Empty()
        if (hasName) {
            sawNamed = true
        } else if (!sawNamed) {
            positionalArgCount++
        }
        if (hasName || isImplicit) {
            allPositionalArgs = false
        }
    }
    let hasImplicitLastArg = argCount > 0 && ce.args[argCount - 1].TestAttr(Attribute.IMPLICIT_ADD)
    var hasBaseFunc = false
    var baseIsMemberAccess = false
    var baseIsRefExpr = false
    var hasSyntaxTypeArgs = false
    var syntaxTypeArgIds: Array<Int64> = []
    var syntaxTypeArgsCacheable = true
    var baseExpr: Option<Expr> = None
    if (let Some(base) <- ce.baseFunc) {
        hasBaseFunc = true
        baseIsRefExpr = base.astKind == ASTKind.REF_EXPR
        if (let Some(typeArgs) <- GetSyntaxTypeArguments(base)) {
            if (!typeArgs.isEmpty()) {
                hasSyntaxTypeArgs = true
                let ids = Array<Int64>(typeArgs.size, repeat: 0)
                for (i in 0..typeArgs.size) {
                    if (let Some(argTy) <- typeArgs[i].GetTy()) {
                        if (IsCacheableTy(argTy)) {
                            ids[i] = argTy.objectId
                        } else {
                            syntaxTypeArgsCacheable = false
                            break
                        }
                    } else {
                        syntaxTypeArgsCacheable = false
                        break
                    }
                }
                if (syntaxTypeArgsCacheable) { syntaxTypeArgIds = ids }
            }
        }
        if (let Some(ma) <- (base as MemberAccess)) {
            baseIsMemberAccess = true
            baseExpr = ma.baseExpr
        }
    }
    let isSuper = IsSuperCall(ce)
    var hasCtx = false
    var curStructSym: Option<Symbol> = None
    var curStructSymId: Int64 = 0
    if (let Some(ctxValue) <- ctx) {
        hasCtx = true
        if (let Some(sym) <- TypeCheckCallGetCurStructSymbol(ctxValue, ce.scopeName)) {
            curStructSym = Some(sym)
            curStructSymId = Int64(sym.symbolId.raw)
        }
    }
    return CallSiteSigContext(
        argCount, positionalArgCount, allPositionalArgs, hasImplicitLastArg,
        hasBaseFunc, baseIsMemberAccess, baseIsRefExpr, isSuper,
        hasSyntaxTypeArgs, syntaxTypeArgIds, syntaxTypeArgsCacheable,
        baseExpr, hasCtx, curStructSym, curStructSymId
    )
}

internal func GetOrBuildCandidateFuncSig(typeManager: TypeManager, fd: FuncDecl): Option<CandidateFuncSignature> {
    let fdTyRaw = fd.GetTy() ?? return None
    if (!IsCacheableTy(fdTyRaw)) { return None }
    let funcTy = (fdTyRaw as FuncTy) ?? return None
    let paramList = BodyParamList(fd) ?? return None
    let params = paramList.params
    let key = CandidateFuncSigKey(fd.objectId, fdTyRaw.objectId, UInt64(funcTy.retTy.objectId),
        typeManager.localModeEnabled, fd.hasVariableLenArg, fd.TestAttr(Attribute.C), params.size)
    var cached = typeManager.candidateSigCache.GetFuncSig(key)
    let isWorkerNonImported = !fd.TestAttr(Attribute.IMPORTED) && typeManager.IsBodyWorker()
    // Reordering reads live HAS_INITIAL. Check the same parameter metadata on
    // hits, including hits in the coordinator's read-only snapshot.
    for (i in 0..params.size) {
        let param = params[i]
        let pTy = param.GetTy() ?? return None
        if (!IsCacheableTy(pTy)) { return None }
        if (!isWorkerNonImported && (let Some(tn) <- param.typeNode) &&
            (let Some(tnTy) <- tn.GetTy()) && tnTy.objectId != pTy.objectId) { return None }
        if ((let Some(sig) <- cached) && !sig.MatchesParam(fd, i, param, pTy)) { cached = None }
    }
    if (cached.isSome()) { return cached }
    let nonThisRetTy: Option<Ty> = if (funcTy.retTy is ClassThisTy) {
        None
    } else {
        let subRet = typeManager.SubstituteTypeAliasInTy(funcTy.retTy)
        if (!IsCacheableTy(subRet)) { return None }
        Some(subRet)
    }
    let sig = CandidateFuncSignature(key, fd, funcTy, params, IsInGenericStructDecl(fd), nonThisRetTy)
    typeManager.candidateSigCache.PutFuncSig(key, sig)
    return Some(sig)
}

internal func BuildCandidateCallContextKey(fd: FuncDecl,
    baseSig: CandidateFuncSignature, callCtx: CallSiteSigContext): CandidateCallContextKey {
    var flags: UInt8 = 0u8
    if (callCtx.hasBaseFunc) { flags |= 1u8 }
    if (callCtx.baseIsMemberAccess) { flags |= 2u8 }
    if (callCtx.baseIsRefExpr) { flags |= 4u8 }
    if (callCtx.isSuperCall) { flags |= 8u8 }
    if (callCtx.hasSyntaxTypeArgs) { flags |= 16u8 }
    if (callCtx.hasCtx) { flags |= 32u8 }
    if (callCtx.baseExpr.isSome()) { flags |= 64u8 }
    let needsEnclosingStruct = callCtx.hasCtx && (baseSig.retIsClassThis ||
        (callCtx.baseIsRefExpr && !fd.scopeName.isEmpty() && fd.scopeName != "a"))
    let thisTy: Option<Ty> = if (let Some(expr) <- callCtx.baseExpr) {
        expr.GetTy()
    } else if (needsEnclosingStruct) {
        callCtx.EnclosingTy()
    } else {
        None
    }
    let enclosingStructSymId = if (needsEnclosingStruct) { callCtx.curStructSymId } else { 0 }
    return CandidateCallContextKey(baseSig.key, thisTy.map({ ty => ty.objectId }) ?? 0,
        enclosingStructSymId, flags, callCtx.syntaxTypeArgIds)
}

// Only context-dependent facts live in the second cache. Always pair them
// with the function signature validated for this lookup.
internal func GetOrBuildCandidateCallSig(typeManager: TypeManager, ctx: Option<ASTContext>, ce: CallExpr,
    fd: FuncDecl, callCtx: CallSiteSigContext): Option<(CandidateFuncSignature, CandidateCallContextSig)> {
    if (!callCtx.IsContextCacheable()) { return None }
    // Static This can resolve through the outer declaration, independently of the receiver.
    var resolvedThis: Option<Ty> = None
    if ((let Some(ty) <- fd.GetTy()) && (let Some(ft) <- (ty as FuncTy)) && ft.retTy is ClassThisTy) {
        let ret = GetCallTy(typeManager, ctx, ce, fd)
        if (!IsCacheableTy(ret)) { return None }
        resolvedThis = Some(ret)
    }
    let baseSig = GetOrBuildCandidateFuncSig(typeManager, fd) ?? return None
    let ctxKey = BuildCandidateCallContextKey(fd, baseSig, callCtx)
    let callRetTy = baseSig.nonThisRetTy ?? resolvedThis.getOrThrow()
    if (!IsCacheableTy(callRetTy)) { return None }
    if ((let Some(cached) <- typeManager.candidateSigCache.GetCallSig(ctxKey)) &&
        cached.callRetTy.objectId == callRetTy.objectId) {
        return Some((baseSig, cached))
    }
    let entry = CandidateCallContextSig(IsGenericCall(ctx, ce, fd), callRetTy)
    typeManager.candidateSigCache.PutCallSig(ctxKey, entry)
    return Some((baseSig, entry))
}

private func CheckArgsWithParamNameWithSig(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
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

private func CheckCandidate(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ctx: Option<ASTContext>,
    candidate: FunctionCandidate, target: Option<Ty>, argChecker!: Option<CallArgChecker> = None,
    inferenceFailure!: Option<CallInferenceFailure> = None,
    declSynthesizer!: Option<CallDeclSynthesizer> = None,
    argSynthesizer!: Option<(FuncArg) -> Ty> = None,
    callCtx!: Option<CallSiteSigContext> = None): Option<FunctionMatchingUnit> {
    let ce = candidate.ce
    let fd = candidate.fd
    let resolvedCallCtx = callCtx ?? BuildCallSiteSigContext(ctx, ce)
    let signatures = GetOrBuildCandidateCallSig(typeManager, ctx, ce, fd, resolvedCallCtx)
    let cachedBaseSig = signatures.map({ pair => pair[0] })
    let cachedCtxSig = signatures.map({ pair => pair[1] })
    let wrongNormalArgSize = if (let Some(sig) <- cachedBaseSig) {
        !sig.hasVariableLenArg && sig.ParamCount() != resolvedCallCtx.argCount &&
            !sig.HasSamePositionalArgs(resolvedCallCtx)
    } else {
        !fd.hasVariableLenArg && (if (let Some(params) <- BodyParamList(
            fd)) {
            params.params.size != ce.args.size
        } else {
            true
        }) && !HasSamePositionalArgsSize(fd, ce)
    }
    if (wrongNormalArgSize) {
        if (let Some(diagValue) <- diag) {
            DiagWrongNumberOfArguments(typeManager, diagValue, ce, fd)
        }
        return None
    }
    candidate.stat.argNameValid = if (let Some(sig) <- cachedBaseSig) {
        CheckArgsWithParamNameWithSig(typeManager, diag, ce, fd, sig, resolvedCallCtx)
    } else {
        CheckArgsWithParamName(typeManager, diag, ce, fd)
    }
    let paramTyInArgOrder = if (let Some(sig) <- cachedBaseSig) {
        sig.CopyParamTysInArgsOrder(typeManager, ce, resolvedCallCtx)
    } else {
        GetParamTysInArgsOrder(typeManager, ce, fd)
    }
    if (paramTyInArgOrder.size != ce.args.size) {
        return None
    }
    let isGeneric = if (let Some(ctxSig) <- cachedCtxSig) {
        ctxSig.isGenericCall
    } else {
        IsGenericCall(ctx, ce, fd)
    }
    let typeMapping = if (isGeneric) {
        // C2c: generic calls go through CheckGenericCallCompatible (multi-mapping expand/resolve),
        // which does its own per-mapping argument check; non-generic calls keep CheckCallCompatible.
        match (CheckGenericCallCompatible(typeManager, diag, ctx, candidate, target, argChecker,
            inferenceFailure, argSynthesizer, declSynthesizer, cachedParamTys: Some(paramTyInArgOrder))) {
            case Some(value) => value
            case None => return None
        }
    } else {
        if (!CheckCallCompatible(typeManager, diag, ce, fd, paramTyInArgOrder, candidate.stat, argChecker)) {
            return None
        }
        SubstPack()
    }
    let unit = FunctionMatchingUnit(fd, paramTyInArgOrder, typeMapping)
    for (arg in ce.args) { unit.argumentModes.add(arg.checkedMode) }
    unit.argNameValid = candidate.stat.argNameValid
    unit.matchedArgs = candidate.stat.matchedArgs
    if (cachedBaseSig.isNone() && NeedSynOnUsed(fd)) {
        if (let Some(synthesizer) <- declSynthesizer) {
            let _ = synthesizer(fd)
        }
    }
    let fdTy: Ty = if (let Some(sig) <- cachedBaseSig) { sig.fdTy } else { fd.GetTy() ?? TypeManager.GetInvalidTy() }
    if (!Ty.IsTyCorrect(fdTy) || !fdTy.IsFunc()) {
        return None
    }
    if (let Some(targetTy) <- target) {
        let retTy = if ((let Some(pair) <- signatures) && !pair[0].retIsClassThis) {
            pair[1].callRetTy
        } else {
            GetCallTy(typeManager, ctx, ce, fd)
        }
        let instRetTy = if (isGeneric) { typeManager.ApplySubstPack(retTy, typeMapping) } else { retTy }
        if (!instRetTy.HasIdealTy() && !typeManager.IsSubtype(instRetTy, targetTy)) {
            if (ce.sourceExpr.isNone()) {
                if (let Some(diagValue) <- diag) {
                    DiagMismatchedTypesWithFoundTy(diagValue, ce, targetTy, instRetTy)
                }
            }
            return None
        }
    }
    return if (candidate.stat.argNameValid) {
        Some(unit)
    } else {
        None
    }
}

internal func UpdateCallTargetsForLSP(ce: CallExpr, fd: FuncDecl): Unit {
    ReplaceTarget(ce.baseFunc.getOrThrow(), Some(fd))
    let body = fd.funcBody.getOrThrow()
    CJC_ASSERT(!body.paramLists.isEmpty())
    let namedParams = HashMap<String, FuncParam>()
    for (param in body.paramLists[0].params) {
        if (param.isNamedParam) {
            namedParams[param.identifier.Val()] = param
        }
    }
    for (arg in ce.args) {
        if (!arg.name.Empty() && namedParams.contains(arg.name.Val())) {
            ReplaceTarget(arg, Some(namedParams.get(arg.name.Val()).getOrThrow()))
        }
    }
}

private func GetCallTy(typeManager: TypeManager, ctx: Option<ASTContext>, ce: CallExpr, fd: FuncDecl): Ty {
    if (let Some(fdTy) <- fd.GetTy()) {
        if (let Some(funcTy) <- (fdTy as FuncTy)) {
            let rawRet = funcTy.retTy
            if (let Some(_) <- (rawRet as ClassThisTy)) {
                if (let Some(base) <- ce.baseFunc) {
                    if (let Some(member) <- (base as MemberAccess)) {
                        if (fd.TestAttr(Attribute.STATIC)) {
                            if (let Some(outer) <- fd.outerDecl) {
                                return outer.GetTy() ?? rawRet
                            }
                        }
                        if (let Some(baseExpr) <- member.baseExpr) {
                            return baseExpr.GetTy() ?? rawRet
                        }
                    }
                }
                if (let Some(ctxValue) <- ctx) {
                    if (let Some(sym) <- TypeCheckCallGetCurStructSymbol(ctxValue, ce.scopeName)) {
                        if (let Some(symNode) <- sym.node) {
                            if (let Some(symTy) <- symNode.GetTy()) {
                                if (let Some(classTy) <- (symTy as ClassTy)) {
                                    if (let Some(classDecl) <- classTy.decl) {
                                        return typeManager.GetClassThisTy(classDecl, classTy.typeArgs.toArray())
                                    }
                                }
                                return symTy
                            }
                        }
                    }
                }
            }
            return typeManager.SubstituteTypeAliasInTy(rawRet)
        }
    }
    return TypeManager.GetInvalidTy()
}

private func TypeCheckCallGetCurStructSymbol(ctx: ASTContext, scopeName: String): Option<Symbol> {
    var scopeGateName = GetScopeGateName(scopeName)
    while (!scopeGateName.isEmpty()) {
        if (let Some(symbol) <- GetScopeGate(ctx, scopeGateName)) {
            if (let Some(node) <- symbol.node) {
                if (node.IsNominalDecl()) {
                    return Some(symbol)
                }
            }
        }
        scopeGateName = GetScopeGateName(scopeGateName)
    }
    return None
}

private func IsInGenericStructDecl(fd: FuncDecl): Bool {
    if (let Some(outerDecl) <- fd.outerDecl) {
        return outerDecl.IsNominalDecl() && outerDecl.GetGeneric().isSome()
    }
    return false
}

// C++ src/Sema/TypeCheckCall.cpp:197 GetAllGenericTys(const Expr&, const FuncDecl&).
private func GetAllGenericTys(expr: Expr, fd: FuncDecl): ArrayList<Ty> {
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

// C++ src/Sema/TypeCheckGeneric.cj mirror of TypeCheckerImpl::GenerateGenericTypeMapping(ctx, expr).
private func GenerateGenericTypeMapping(typeManager: TypeManager, ctx: ASTContext, expr: Expr): SubstPack {
    let typeMapping = GenerateGenericTypeMapping(typeManager, expr)
    if (let Some(refExpr) <- (expr as RefExpr)) {
        if (let Some(symbol) <- TypeCheckCallGetCurStructSymbol(ctx, refExpr.scopeName)) {
            if (let Some(node) <- symbol.node) {
                if (node.IsNominalDecl()) {
                    if (!Ty.IsTyCorrect(node.GetTy())) {
                        return typeMapping
                    }
                    typeManager.GenerateGenericMapping(typeMapping, node.GetTy().getOrThrow())
                }
            }
        }
    }
    return typeMapping
}

// C++ src/Sema/TypeCheckCall.cpp:2716 GetDeclOfThisType.
private func GetDeclOfThisType(ctx: ASTContext, expr: Expr): Option<Decl> {
    if (let Some(memberAccess) <- (expr as MemberAccess)) {
        if (let Some(baseExpr) <- memberAccess.baseExpr) {
            if (let Some(classTy) <- ((baseExpr.GetTy() ?? TypeManager.GetInvalidTy()) as ClassTy)) {
                if (let Some(decl) <- classTy.declPtr) {
                    return Some(decl)
                }
            }
        }
        return None
    }
    if (let Some(refExpr) <- (expr as RefExpr)) {
        if (let Some(baseFunc) <- refExpr.GetTarget()) {
            if (let Some(varDecl) <- (baseFunc as VarDecl)) {
                if (let Some(initializer) <- varDecl.initializer) {
                    if (let Some(maInitializer) <- (initializer as MemberAccess)) {
                        if (let Some(baseExpr) <- maInitializer.baseExpr) {
                            if (let Some(baseTarget) <- baseExpr.GetTarget()) {
                                if (let Some(baseTy) <- baseTarget.GetTy()) {
                                    if (let Some(classTy) <- (baseTy as ClassTy)) {
                                        if (let Some(decl) <- classTy.declPtr) {
                                            return Some(decl)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                if (let Some(outMostFunc) <- ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC, expr.scopeName)) {
                    if (let Some(node) <- outMostFunc.node) {
                        if (let Some(funcDecl) <- (node as FuncDecl)) {
                            if (let Some(body) <- funcDecl.funcBody) {
                                if (let Some(parentClassLike) <- body.parentClassLike) {
                                    return Some(parentClassLike)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    return None
}

// C++ src/Sema/TypeCheckCall.cpp:997 FilterTypeMappings.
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
        if (let Some(_) <- memberAccess.baseExpr) {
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
            let baseExpr = memberAccess.baseExpr.getOrThrow()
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
    var mapIdx: Int64 = 0
    while (mapIdx < typeMappings.size) {
        typeMappings[mapIdx] = ReduceMultiTypeSubst(typeManager, tyVars, typeMappings[mapIdx])
        mapIdx++
    }
    if (typeMappings.isEmpty()) {
        typeMappings.add(MultiTypeSubst())
    }
}

// C++ src/Sema/TypeCheckCall.cpp:1547 CollectValidFuncTys.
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

// C++ src/Sema/TypeCheckCall.cpp:1618 HasBaseOfPlaceholderTy.
private func HasBaseOfPlaceholderTy(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ctx: ASTContext,
    node: Option<Expr>, exprSynthesizer: Option<(Expr) -> Ty>): Bool {
    if (let None <- node) {
        return false
    }
    if (typeManager.GetUnsolvedTyVars().isEmpty()) {
        return false
    }
    let expr = node.getOrThrow()
    if (let Some(memberAccess) <- (expr as MemberAccess)) {
        if (let Some(baseExpr) <- memberAccess.baseExpr) {
            SetIsNotAlone(baseExpr)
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

// C++ src/Sema/TypeCheckCall.cpp:1692 GetArgsCombination.
private func GetArgsCombination(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ctx: ASTContext,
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
            if (alternatives.isNone()) { alternatives = Some(ArrayList<(Int64, ArrayList<Ty>)>()) }
            alternatives.getOrThrow().add((args.size, choices.values))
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

// Mirrors C++ TypeCheckCall.cpp:725-772.
private func IsGenericCall(ctx: Option<ASTContext>, ce: CallExpr, fd: FuncDecl): Bool {
    let fdHasGenericTy = if (let Some(fdTy) <- fd.GetTy()) { fdTy.HasGeneric() } else { false }
    if (fd.TestAttr(Attribute.GENERIC) || fdHasGenericTy) {
        return true
    }
    let baseFunc = match (ce.baseFunc) {
        case Some(value) => value
        case None => return false
    }
    if (HasSyntaxTypeArguments(baseFunc)) {
        return true
    }
    if (IsSuperCall(ce)) {
        if (let Some(body) <- fd.funcBody) {
            if (let Some(parentClassLike) <- body.parentClassLike) {
                if (parentClassLike.GetGeneric().isSome()) {
                    return true
                }
            }
        }
    }
    if (let Some(memberAccess) <- (baseFunc as MemberAccess)) {
        let baseExpr = match (memberAccess.baseExpr) {
            case Some(value) => value
            case None => return false
        }
        let baseType = match (baseExpr.GetTy()) {
            case Some(value) => value
            case None => return false
        }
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
        (let Some(declScope) <- TypeCheckCallGetCurStructSymbol(ctxValue, fd.scopeName)) &&
        (let Some(declNode) <- declScope.node) && (let Some(declTy) <- declNode.GetTy()) &&
        Ty.IsTyCorrect(declTy) && !declTy.typeArgs.isEmpty()) {
        let callScope = TypeCheckCallGetCurStructSymbol(ctxValue, ce.scopeName) ?? return true
        return !SameSymbol(callScope, declScope)
    }
    return false
}

private func ReplaceIdealTypeInSubstPack(typeManager: TypeManager, maps: SubstPack): Unit {
    var mapIdx: Int64 = 0
    while (mapIdx < maps.inst.entries.size) {
        let tys = maps.inst.entries.ValueAt(mapIdx)
        let replaced = SubstTySet()
        var tyIdx: Int64 = 0
        while (tyIdx < tys.size) {
            replaced.add(Ptr<Ty>(typeManager.ReplaceIdealTy(tys.ValueAt(tyIdx).value)))
            tyIdx++
        }
        maps.inst.entries.SetValueAt(mapIdx, replaced)
        mapIdx++
    }
}

// Mirrors C++ TypeCheckCall.cpp:1363-1391.
private func UpdateFuncGenericType(typeManager: TypeManager, ctx: Option<ASTContext>, unit: FunctionMatchingUnit,
    ce: CallExpr): ArrayList<FuncDecl> {
    let out = ArrayList<FuncDecl>()
    let fdTy = match (unit.fd.GetTy()) {
        case Some(value) => value
        case None => return out
    }
    let funcTy = match (fdTy as FuncTy) {
        case Some(value) => value
        case None => return out
    }
    ReplaceIdealTypeInSubstPack(typeManager, unit.typeMapping)
    let desugarArgs = match (ce.desugarArgs) {
        case Some(value) => value
        case None => return out
    }
    for (arg in desugarArgs) {
        if (let Some(argExpr) <- arg.getOrThrow().expr) {
            if (let Some(argTy) <- argExpr.GetTy()) {
                if (argTy.HasIdealTy()) {
                    return out
                }
            }
        }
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

internal func CheckCallKind(diag: Option<BasicDiagnosticEngine>, ce: CallExpr, decl: Decl): Bool {
    match (decl.astKind) {
        case ASTKind.INTERFACE_DECL =>
            if (let Some(diagValue) <- diag) {
                DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_interface_can_not_be_instantiated, ce, arguments: [decl.identifier.Val()]).Emit()
            }
            ce.callKind = CallKind.CALL_INVALID
            true
        case ASTKind.CLASS_DECL =>
            var isSuper = false
            var isThis = false
            if (let Some(base) <- ce.baseFunc) {
                if (let Some(refExpr) <- (base as RefExpr)) {
                    isSuper = refExpr.isSuper
                    isThis = refExpr.isThis
                }
            }
            if (decl.TestAttr(Attribute.ABSTRACT) && !isSuper && !isThis) {
                if (let Some(diagValue) <- diag) {
                    DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_abstract_class_can_not_be_instantiated, ce, arguments: [decl.identifier.Val()]).Emit()
                }
                ce.callKind = CallKind.CALL_INVALID
                return true
            }
            if (isThis) {
                ce.callKind = CallKind.CALL_DECLARED_FUNCTION
            } else {
                ce.callKind = if (isSuper) {
                    CallKind.CALL_SUPER_FUNCTION
                } else {
                    CallKind.CALL_OBJECT_CREATION
                }
            }
            true
        case ASTKind.STRUCT_DECL =>
            var isThis = false
            if (let Some(base) <- ce.baseFunc) {
                if (let Some(refExpr) <- (base as RefExpr)) {
                    isThis = refExpr.isThis
                }
            }
            ce.callKind = if (isThis) {
                CallKind.CALL_DECLARED_FUNCTION
            } else {
                CallKind.CALL_STRUCT_CREATION
            }
            true
        case ASTKind.FUNC_DECL =>
            if (IsSuperCall(ce)) {
                ce.callKind = CallKind.CALL_SUPER_FUNCTION
            } else if (decl.TestAttr(Attribute.INTRINSIC)) {
                ce.callKind = CallKind.CALL_INTRINSIC_FUNCTION
            } else {
                ce.callKind = CallKind.CALL_DECLARED_FUNCTION
            }
            true
        case _ => false
    }
}

private func DynamicBindingThisType(typeManager: TypeManager, ce: CallExpr, fd: FuncDecl, typeMapping: SubstPack): Option<Ty> {
    if (!IsFuncReturnThisType(fd)) {
        return None
    }
    if (let None <- ce.baseFunc) {
        return None
    }
    let base = ce.baseFunc.getOrThrow()
    let baseTy = if (Ty.IsTyCorrect(base.GetTy()) && (base.GetTy().getOrThrow()).IsFunc()) {
        base.GetTy().getOrThrow()
    } else {
        fd.GetTy() ?? TypeManager.GetInvalidTy()
    }
    if (let None <- (baseTy as FuncTy)) {
        return None
    }
    let funcTy = baseTy as FuncTy
    // Rebuild only the result type: the parameter modes live in the config, not in paramTys.
    if (let Some(member) <- (base as MemberAccess)) {
        if (let Some(memberBase) <- member.baseExpr) {
            let memberBaseTy = memberBase.GetTy() ?? TypeManager.GetInvalidTy()
            if (let Some(genericTy) <- (memberBaseTy as GenericsTy)) {
                base.SetTy(typeManager.GetFunctionTy(funcTy.getOrThrow().paramTys.toArray(), genericTy,
                    cfg: funcTy.getOrThrow().CopyConfig()))
                return Some(genericTy)
            }
            if (let Some(classTy) <- (memberBaseTy as ClassTy)) {
                if (let Some(classDecl) <- classTy.declPtr) {
                    let thisTy = typeManager.ApplySubstPack(
                        typeManager.GetClassThisTy(classDecl, classTy.typeArgs.toArray()), typeMapping)
                    base.SetTy(typeManager.GetFunctionTy(funcTy.getOrThrow().paramTys.toArray(), thisTy,
                        cfg: funcTy.getOrThrow().CopyConfig()))
                    return Some(thisTy)
                }
            }
        }
    }
    return None
}

private func diagForInvalidAccess(diag: BasicDiagnosticEngine, re: RefExpr, decl: Decl,
    curFuncBody: FuncBody): Unit {
    if (let Some(funcDecl) <- curFuncBody.funcDecl) {
        var identifierName = if (funcDecl.TestAttr(Attribute.COMPILER_ADD) && funcDecl.ownerFunc.isSome()) {
            funcDecl.ownerFunc.getOrThrow().identifier.Val()
        } else {
            funcDecl.identifier.Val()
        }
        if (funcDecl.propDecl.isSome()) {
            let propDeclName = "*et"
            identifierName = funcDecl.identifier.Val()[identifierName.size - propDeclName.size..]
        }
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_static_function_cannot_access_non_static_member, re, arguments: [decl.identifier.Val(), identifierName]).Emit()
    } else {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_static_lambdaExpr_cannot_access_non_static, re, arguments: [decl.identifier.Val()]).Emit()
    }
}

// C++ src/Sema/TypeCheckExpr.cpp:52 IsLegalAccessFromStaticFunc.
internal func IsLegalAccessFromStaticFunc(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: ASTContext, re: RefExpr, decl: Decl): Bool {
    let curFuncBody = match (GetCurFuncBody(ctx, re.scopeName)) {
        case Some(value) => value
        case None => return true
    }
    if (!curFuncBody.TestAttr(Attribute.STATIC) || decl.TestAttr(Attribute.STATIC) || IsClassOrEnumConstructor(decl)) {
        return true
    }
    let symOfCurStruct = ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, re.scopeName)
    CJC_NULLPTR_CHECK(symOfCurStruct)
    CJC_NULLPTR_CHECK(re.curFile)
    let structTy = symOfCurStruct.getOrThrow().node.getOrThrow().GetTy().getOrThrow()
    let decls = if (let Some(typeDecl) <- Ty.GetDeclPtrOfTy(structTy)) {
        FieldLookup(typeManager, Some(typeDecl), decl.identifier.Val(),
            info: LookupInfo(baseTy: typeDecl.GetTy().getOrThrow(), file: re.curFile.getOrThrow()))
    } else {
        ExtendFieldLookup(typeManager, re.curFile.getOrThrow(), structTy, decl.identifier.Val())
    }
    for (it in decls) {
        if (SameDecl(it, decl)) {
            if (let Some(diagValue) <- diag) {
                diagForInvalidAccess(diagValue, re, decl, curFuncBody)
            }
            return false
        }
    }
    return true
}

// C++ src/Sema/TypeCheckCall.cpp:3407 CheckStaticCallNonStatic.
private func CheckStaticCallNonStatic(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: Option<ASTContext>, ce: CallExpr, result: FuncDecl): Bool {
    if ((let None <- result.outerDecl) || !result.outerDecl.getOrThrow().IsNominalDecl()) {
        return true
    }
    if (let Some(ctxValue) <- ctx) {
        if (let Some(base) <- ce.baseFunc) {
            if (let Some(refExpr) <- (base as RefExpr)) {
                return IsLegalAccessFromStaticFunc(typeManager, diag, ctxValue, refExpr, result)
            }
        }
    }
    return true
}

internal func PostCheckCallExpr(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ctx: Option<ASTContext>,
    ce: CallExpr, fd: FuncDecl, typeMapping: SubstPack,
    genericChecker!: Option<(Decl, ArrayList<Type>, Expr) -> Bool> = None): Bool {
    if (!fd.TestAttr(Attribute.CONSTRUCTOR) && !CheckStaticCallNonStatic(typeManager, diag, ctx, ce, fd)) {
        ce.SetTy(TypeManager.GetInvalidTy())
        ce.callKind = CallKind.CALL_INVALID
        return false
    }
    if (fd.TestAttr(Attribute.GENERIC)) {
        let base = ce.baseFunc.getOrThrow()
        let noTypeArgs = if (let Some(refExpr) <- (base as NameReferenceExpr)) {
            !refExpr.HasNonEmptyTypeArguments() && !refExpr.HasNonEmptyInstantiationTypes()
        } else {
            false
        }
        let legal = !noTypeArgs && genericChecker.isSome() &&
            genericChecker.getOrThrow()(fd, GetSyntaxTypeArguments(base) ?? ArrayList<Type>(0), base)
        if (!legal) {
            ce.SetTy(TypeManager.GetInvalidTy())
            ce.callKind = CallKind.CALL_INVALID
            return false
        }
    }
    ce.resolvedFunction = Some(fd)
    UpdateCallTargetsForLSP(ce, fd)
    let _ = DynamicBindingThisType(typeManager, ce, fd, typeMapping)
    if (!IsExternalForeign(fd) && !fd.TestAttr(Attribute.C)) {
        var valid = true
        for (arg in ce.args) {
            if (arg.withInout) {
                if (let Some(diagValue) <- diag) {
                    DiagRef(diagValue, arg, BasicDiagKindRefactor.sema_inout_can_only_used_in_cfunc_calling)
                }
                valid = false
            }
        }
        if (!valid) {
            ce.SetTy(TypeManager.GetInvalidTy())
            ce.callKind = CallKind.CALL_INVALID
            return false
        }
    } else {
        for (arg in ce.args) {
            if (IsVArrayTy(GetExprTy(arg)) && !arg.withInout) {
                if (let Some(diagValue) <- diag) {
                    DiagRef(diagValue, arg, BasicDiagKindRefactor.sema_inout_mismatch, args: ["VArray"])
                }
                ce.SetTy(TypeManager.GetInvalidTy())
                ce.callKind = CallKind.CALL_INVALID
                return false
            }
        }
    }
    if (let Some(fdTy) <- fd.GetTy()) {
        if (fdTy.HasQuestTy()) {
            ce.SetTy(TypeManager.GetInvalidTy())
            ce.callKind = CallKind.CALL_INVALID
            return false
        }
    }
    return true
}

// Mirrors C++ TypeCheckCall.cpp:859-891.
private func InstantiatePartOfTheGenericParameters(typeManager: TypeManager,
    candidates: ArrayList<FunctionMatchingUnit>): Unit {
    for (candidate in candidates) {
        if (candidate.typeMapping.u2i.IsEmpty()) {
            continue
        }
        if (IsClassOrEnumConstructor(candidate.fd)) {
            continue
        }
        let outerDeclTypeMapping = candidate.typeMapping.Clone()
        let funcBody = candidate.fd.funcBody.getOrThrow()
        if (let Some(generic) <- funcBody.generic) {
            for (typeParameter in generic.typeParameters) {
                if (let Some(genericTy) <- (typeParameter.GetTy().getOrThrow() as GenericsTy)) {
                    outerDeclTypeMapping.u2i.entries.remove(Ptr<GenericsTy>(genericTy))
                }
            }
            if (outerDeclTypeMapping.u2i.IsEmpty()) {
                continue
            }
        }
        var idx: Int64 = 0
        while (idx < candidate.tysInArgOrder.size) {
            candidate.tysInArgOrder[idx] =
                typeManager.ApplySubstPack(candidate.tysInArgOrder[idx], outerDeclTypeMapping)
            idx++
        }
    }
}

// Mirrors C++ TypeCheckCall.cpp:2096-2144.
private func CheckEmptyMatchResult(diag: Option<BasicDiagnosticEngine>, ce: CallExpr,
    illegals: ArrayList<FunctionMatchingUnit>): Unit {
    if (illegals.isEmpty()) {
        return
    }
    let diags = ArrayList<Array<BasicDiagnostic>>()
    var maxMatched: UInt32 = 0u32
    var hasValid = false
    for (illegal in illegals) {
        if (illegal.matchedArgs > maxMatched) {
            maxMatched = illegal.matchedArgs
            diags.clear()
            hasValid = illegal.argNameValid
            diags.add(illegal.diags)
        } else if (illegal.matchedArgs == maxMatched) {
            if (illegal.argNameValid && !hasValid) {
                hasValid = true
                diags.clear()
            }
            if (illegal.argNameValid == hasValid) {
                diags.add(illegal.diags)
            }
        }
    }
    var selectedIdx: Int64 = 0
    var idx: Int64 = 0
    while (idx < diags.size) {
        var hasCallIrrelatedDiag = false
        for (info in diags[idx]) {
            var outsideEveryArgument = true
            for (arg in ce.args) {
                let pos = if (info.start.IsZero()) { info.mainHint.range.begin } else { info.start }
                if (pos.IsZero() || pos == arg.begin) {
                    outsideEveryArgument = false
                    break
                }
            }
            if (info.start != ce.begin && outsideEveryArgument) {
                hasCallIrrelatedDiag = true
                break
            }
        }
        if (hasCallIrrelatedDiag) {
            selectedIdx = idx
            break
        }
        idx++
    }
    if (let Some(diagValue) <- diag) {
        for (info in diags[selectedIdx]) {
            diagValue.Diagnose(info).Emit()
        }
    }
}

// Mirrors C++ TypeCheckCall.cpp:2147-2196.
private func CheckMatchResult(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ctx: Option<ASTContext>,
    ce: CallExpr, legals: ArrayList<FunctionMatchingUnit>, illegals: ArrayList<FunctionMatchingUnit>,
    effectiveArgChecker: Option<CallArgChecker>): (ArrayList<FuncDecl>, SubstPack) {
    let out = ArrayList<FuncDecl>()
    if (legals.isEmpty()) {
        CheckEmptyMatchResult(diag, ce, illegals)
        return (out, SubstPack())
    }
    var selectedIdx: Int64 = 0
    if (legals.size != 1) {
        for (unit in legals) {
            out.add(unit.fd)
        }
        var hasEnumCtor = false
        for (fd in out) {
            if (fd.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
                hasEnumCtor = true
                break
            }
        }
        if (hasEnumCtor) {
            return (out, SubstPack())
        }
        InstantiatePartOfTheGenericParameters(typeManager, legals)
        let resolved = ResolveOverload(typeManager, legals, ce, ctx)
        if (resolved.size == 1) {
            selectedIdx = resolved[0]
        } else {
            return if (resolved.size > 1) { (out, SubstPack()) } else { (ArrayList<FuncDecl>(), SubstPack()) }
        }
    }
    let selected = legals[selectedIdx]
    PData.Apply(typeManager.constraints, selected.ver)
    var funcHasError = false
    for (funcDiag in selected.diags) {
        if (funcDiag.diagSeverity == BasicDiagSeverity.DS_ERROR) {
            funcHasError = true
        }
        if (let Some(diagValue) <- diag) {
            diagValue.Diagnose(funcDiag).Emit()
        }
    }
    if (funcHasError) {
        return (ArrayList<FuncDecl>(), SubstPack())
    }
    if (let Some(outerDecl) <- selected.fd.outerDecl) {
        if (outerDecl.astKind == ASTKind.INTERFACE_DECL) {
            if (let Some(base) <- ce.baseFunc) {
                if (let Some(refExpr) <- (base as NameReferenceExpr)) {
                    refExpr.matchedParentTy = outerDecl.GetTy()
                }
            }
        }
    }
    ReInferCallArgs(typeManager, ce, selected, effectiveArgChecker)
    let result = ReorderCallArgument(typeManager, ctx, selected, ce, effectiveArgChecker)
    return (result, selected.typeMapping)
}

// Mirrors C++ TypeCheckCall.cpp:1719-1734.
private func CheckFunctionMatch(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: Option<ASTContext>, candidate: FunctionCandidate, target: Option<Ty>, argChecker: Option<CallArgChecker>,
    declSynthesizer: Option<CallDeclSynthesizer>, argSynthesizer: Option<(FuncArg) -> Ty>,
    effectiveArgChecker: Option<CallArgChecker>,
    callCtx!: Option<CallSiteSigContext> = None): (ArrayList<FuncDecl>, SubstPack) {
    let matched = CheckCandidate(typeManager, diag, ctx, candidate, target, argChecker: argChecker,
        inferenceFailure: None, declSynthesizer: declSynthesizer, argSynthesizer: argSynthesizer,
        callCtx: callCtx)
    if (matched.isNone()) {
        return (ArrayList<FuncDecl>(), SubstPack())
    }
    let unit = matched.getOrThrow()
    if (let Some(outerDecl) <- candidate.fd.outerDecl) {
        if (outerDecl.astKind == ASTKind.INTERFACE_DECL) {
            if (let Some(base) <- candidate.ce.baseFunc) {
                if (let Some(refExpr) <- (base as NameReferenceExpr)) {
                    refExpr.matchedParentTy = outerDecl.GetTy()
                }
            }
        }
    }
    ReInferCallArgs(typeManager, candidate.ce, unit, effectiveArgChecker)
    let result = ReorderCallArgument(typeManager, ctx, unit, candidate.ce, effectiveArgChecker)
    return (result, unit.typeMapping)
}

extend TypeCheckerImpl {
internal func MatchFunctionForCall(ctx: Option<ASTContext>, candidates: ArrayList<FuncDecl>, ce: CallExpr,
    target: Option<Ty>, argChecker!: Option<CallArgChecker> = None,
    declSynthesizer!: Option<CallDeclSynthesizer> = None, argSynthesizer!: Option<(FuncArg) -> Ty> = None,
    exprSynthesizer!: Option<(Expr) -> Ty> = None,
    effectiveArgChecker!: Option<CallArgChecker> = None): (ArrayList<FuncDecl>, SubstPack) {
    // C++ src/Sema/TypeCheckCall.cpp:2011 MatchFunctionForCall.
    let tyVarScope = TyVarScope(typeManager, introducingNode: ce)
    let argCombinations = if (let Some(ctxValue) <- ctx) {
        GetArgsCombination(typeManager, diag, ctxValue, ce, argSynthesizer, exprSynthesizer, declSynthesizer)
    } else {
        let fallbackCombinations = ArrayList<ArrayList<Ty>>()
        let currentArgs = ArrayList<Ty>()
        for (arg in ce.args) {
            currentArgs.add(GetExprTy(arg))
        }
        fallbackCombinations.add(currentArgs)
        fallbackCombinations
    }
    let filterSum = { ret: ArrayList<FuncDecl> =>
        if (let Some(baseFunc) <- ce.baseFunc) {
            if (let Some(ma) <- (baseFunc as MemberAccess)) {
                if (let Some(baseExpr) <- ma.baseExpr) {
                    if (let Some(baseTy) <- baseExpr.GetTy()) {
                        if (baseTy.IsPlaceholder() && ret.size == 1) {
                            FilterSumUpperbound(ma, (baseTy as GenericsTy).getOrThrow(), ret[0])
                        }
                    }
                }
            }
        }
        ret
    }
    if (!ce.args.isEmpty() && argCombinations.isEmpty()) {
        EndTyVarScope(tyVarScope)
        return (ArrayList<FuncDecl>(), SubstPack())
    }
    let callSigCtx = BuildCallSiteSigContext(ctx, ce)
    if (candidates.size == 1) {
        let candidate = FunctionCandidate(candidates[0], ce, argCombinations)
        let result = CheckFunctionMatch(typeManager, diag, ctx, candidate, target, argChecker, declSynthesizer,
            argSynthesizer, effectiveArgChecker, callCtx: Some(callSigCtx))
        EndTyVarScope(tyVarScope)
        return (filterSum(result[0]), result[1])
    }
    let legals = ArrayList<FunctionMatchingUnit>()
    let fdScopeLevelMap = HashMap<Node, Int64>()
    let orderedCandidates = GetOrderedCandidates(ctx, ce, candidates, fdScopeLevelMap)
    var compareModes = false
    for (i in 1..candidates.size) {
        if (!SameModalInputs(candidates[0], candidates[i])) { compareModes = true; break }
    }
    let enclosingMode = ReceiverAtCall(ce, ctx)
    let illegals = ArrayList<FunctionMatchingUnit>()
    var preScopeLevel: Int64 = 0
    if (!orderedCandidates.isEmpty()) {
        if (!fdScopeLevelMap.contains(orderedCandidates[0])) {
            fdScopeLevelMap[orderedCandidates[0]] = 0
        }
        preScopeLevel = fdScopeLevelMap.get(orderedCandidates[0]).getOrThrow()
    }
    var result = (ArrayList<FuncDecl>(), SubstPack())
    try (cs = PData.CommitScope(typeManager.constraints)) {
        var candidateIdx: Int64 = 0
        while (candidateIdx < orderedCandidates.size) {
            let fd = orderedCandidates[candidateIdx]
            if (!fdScopeLevelMap.contains(fd)) {
                fdScopeLevelMap[fd] = 0
            }
            let curScopeLevel = fdScopeLevelMap.get(fd).getOrThrow()
            if (curScopeLevel != preScopeLevel && !legals.isEmpty()) {
                break
            }
            var checked: Option<FunctionMatchingUnit> = None
            var suppressedDiags: Array<BasicDiagnostic> = Array<BasicDiagnostic>()
            let candidate = FunctionCandidate(fd, ce, argCombinations)
            try (ds = DiagSuppressor(diag)) {
                checked = CheckCandidate(typeManager, diag, ctx, candidate, target, argChecker: argChecker,
                    inferenceFailure: None, declSynthesizer: declSynthesizer, argSynthesizer: argSynthesizer,
                    callCtx: Some(callSigCtx))
                if (compareModes && !fd.TestAttr(Attribute.ENUM_CONSTRUCTOR) && (let Some(unit) <- checked) &&
                    !PermitsModalCall(typeManager, unit, ce, enclosingMode)) { checked = None }
                suppressedDiags = ds.GetSuppressedDiag()
            }
            let duplicated = checked.isSome() && !legals.isEmpty() &&
                legals[legals.size - 1].id == candidateIdx
            if (checked.isNone() || duplicated) {
                let illegal = FunctionMatchingUnit(fd, ArrayList<Ty>(), SubstPack())
                illegal.diags = suppressedDiags
                illegal.matchedArgs = candidate.stat.matchedArgs
                illegal.argNameValid = candidate.stat.argNameValid
                illegals.add(illegal)
                PData.Reset(typeManager.constraints)
                candidateIdx++
                continue
            }
            let unit = checked.getOrThrow()
            unit.diags = suppressedDiags
            unit.matchedArgs = candidate.stat.matchedArgs
            unit.argNameValid = candidate.stat.argNameValid
            unit.ver = PData.Stash(typeManager.constraints)
            unit.id = candidateIdx
            preScopeLevel = curScopeLevel
            legals.add(unit)
            candidateIdx++
        }
        result = CheckMatchResult(typeManager, diag, ctx, ce, legals, illegals, effectiveArgChecker)
    }
    EndTyVarScope(tyVarScope)
    return (filterSum(result[0]), result[1])
}
}

private func CheckCallArgs(diag: Option<BasicDiagnosticEngine>, typeManager: TypeManager, ce: CallExpr, funcTy: FuncTy): Option<ArrayList<Ty>> {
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

private func CheckFuncPtrCall(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, target: Option<Ty>,
    ce: CallExpr, funcTy: FuncTy, argChecker!: Option<CallArgChecker> = None): Bool {
    if (IsValidCFuncConstructorCall(ce)) {
        return true
    }
    if (let Some(base) <- ce.baseFunc) {
        if (let Some(targetDecl) <- base.GetTarget()) {
            if (targetDecl.astKind == ASTKind.TYPE_ALIAS_DECL) {
                if (let Some(diagValue) <- diag) {
                    let builder = DiagnoseRefactor(
                        diagValue, BasicDiagKindRefactor.sema_invalid_called_object, base)
                    builder.AddNote("cannot call a type alias for a function type")
                    builder.Emit()
                }
                return false
            }
        }
    }
    if (let None <- CheckCallArgs(diag, typeManager, ce, funcTy)) {
        return false
    }
    let paramTys = CheckCallArgs(None, typeManager, ce, funcTy).getOrThrow()
    let typeMapping = if (funcTy.HasGeneric()) {
        let mapping = SubstPack()
        if (let Some(base) <- ce.baseFunc) {
            GenerateTypeMappingForBaseExpr(typeManager, base, mapping)
        }
        mapping
    } else {
        SubstPack()
    }
    var idx: Int64 = 0
    while (idx < paramTys.size) {
        let param = typeManager.ApplySubstPack(paramTys[idx], typeMapping)
        if (!CheckCallArgCompatible(typeManager, diag, ce, idx, param, argChecker)) {
            return false
        }
        idx++
    }
    ce.SetTy(typeManager.ApplySubstPack(funcTy.retTy, typeMapping))
    if (let Some(targetTy) <- target) {
        if (!typeManager.IsSubtype(ce.GetTy() ?? TypeManager.GetInvalidTy(), targetTy)) {
            if (let Some(diagValue) <- diag) {
                // C++ src/Sema/TypeCheckCall.cpp:2268-2271.
                DiagMismatchedTypes(diagValue, ce, targetTy)
            }
            return false
        }
    }
    ce.callKind = CallKind.CALL_FUNCTION_PTR
    return true
}

private func MakePlaceholderFuncTy(arity: Int64, tyMgr: TypeManager): FuncTy {
    let paramTys = ArrayList<Ty>()
    let retTy = tyMgr.AllocTyVar()
    var idx: Int64 = 0
    while (idx < arity) {
        paramTys.add(tyMgr.AllocTyVar())
        idx++
    }
    return tyMgr.GetFunctionTy(paramTys.toArray(), retTy)
}

private func TryCastingToFuncTy(ty: Option<Ty>, arity: Int64, tyMgr: TypeManager): Option<FuncTy> {
    if (let Some(value) <- ty) {
        if (let Some(funcTy) <- (value as FuncTy)) {
            return Some(funcTy)
        }
        if (let Some(genTy) <- (value as GenericsTy)) {
            if (genTy.isPlaceholder) {
                if (let Some(placeholderFuncTy) <-
                    tyMgr.ConstrainByCtor(genTy, MakePlaceholderFuncTy(arity, tyMgr))) {
                    return placeholderFuncTy as FuncTy
                }
                return None
            }
            for (upperBound in genTy.upperBounds) {
                if (let Some(funcTy) <- (upperBound as FuncTy)) {
                    return Some(funcTy)
                }
            }
        }
    }
    return None
}

internal func CheckNonNormalCall(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, target: Option<Ty>,
    ce: CallExpr, functionCallChecker: (Option<Ty>, CallExpr) -> Bool,
    variadicDesugar: (CallExpr, Int64) -> Unit,
    argChecker!: Option<CallArgChecker> = None): Bool {
    let base = ce.baseFunc.getOrThrow()
    var res = false
    if (let Some(funcTy) <- TryCastingToFuncTy(base.GetTy(), ce.args.size, typeManager)) {
        let maybeVariadic = IsPossibleVariadicFunction(funcTy, ce)
        let diagnostics = ArrayList<BasicDiagnostic>()
        if (maybeVariadic) {
            try (ds = DiagSuppressor(diag)) {
                res = CheckFuncPtrCall(typeManager, diag, target, ce, funcTy, argChecker: argChecker)
                for (diagnostic in ds.GetSuppressedDiag()) {
                    diagnostics.add(diagnostic)
                }
            }
        } else {
            res = CheckFuncPtrCall(typeManager, diag, target, ce, funcTy, argChecker: argChecker)
        }
        if (!res && maybeVariadic) {
            variadicDesugar(ce, funcTy.paramTys.size - 1)
            var success = false
            try (ds = DiagSuppressor(diag)) {
                let desugarCallExpr = (ce.desugarExpr.getOrThrow() as CallExpr).getOrThrow()
                success = CheckFuncPtrCall(typeManager, diag, target, desugarCallExpr, funcTy,
                    argChecker: argChecker)
                if (diagnostics.isEmpty()) {
                    for (diagnostic in ds.GetSuppressedDiag()) {
                        diagnostics.add(diagnostic)
                    }
                }
            }
            if (success) {
                ce.SetTy(ce.desugarExpr.getOrThrow().GetTy().getOrThrow())
                res = true
            } else {
                RecoverFromVariadicCallExpr(ce)
                if (let Some(diagValue) <- diag) {
                    for (diagnostic in diagnostics) {
                        diagValue.Diagnose(diagnostic).Emit()
                    }
                }
                ce.SetTy(TypeManager.GetInvalidTy())
                res = false
            }
        }
        if (funcTy.IsCFunc()) {
            for (arg in ce.args) {
                if (IsVArrayTy(GetExprTy(arg)) && !arg.withInout) {
                    if (let Some(diagValue) <- diag) {
                        DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_inout_mismatch, arg,
                            arguments: ["VArray"]).Emit()
                    }
                    res = false
                    break
                }
            }
        } else {
            for (arg in ce.args where arg.withInout) {
                if (let Some(diagValue) <- diag) {
                    DiagRef(diagValue, arg, BasicDiagKindRefactor.sema_inout_can_only_used_in_cfunc_calling)
                }
                res = false
            }
        }
        if (funcTy.isC && !ce.TestAttr(Attribute.UNSAFE) && !IsValidCFuncConstructorCall(ce)) {
            if (let Some(diagValue) <- diag) {
                DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_unsafe_function_invoke_failed, ce).Emit()
            }
            res = false
        }
    } else if (functionCallChecker(target, ce)) {
        res = true
    }
    if (!res) {
        ce.SetTy(TypeManager.GetInvalidTy())
    }
    return res
}

private func IsSearchTargetInMemberAccessUpperBound(ce: CallExpr): Bool {
    if (let Some(baseFunc) <- ce.baseFunc) {
        if (let Some(memberAccess) <- (baseFunc as MemberAccess)) {
            return memberAccess.isExposedAccess
        }
    }
    return false
}

private func GetErrorKindForCall(candidatesBeforeCheck: ArrayList<FuncDecl>,
    candidatesAfterCheck: ArrayList<FuncDecl>, ce: CallExpr): BasicDiagKindRefactor {
    let hasEmpty = candidatesBeforeCheck.isEmpty() || candidatesAfterCheck.isEmpty()
    var target: Option<Decl> = None
    if (let Some(baseFunc) <- ce.baseFunc) {
        target = baseFunc.GetTarget()
    }
    if (hasEmpty) {
        if (IsSearchTargetInMemberAccessUpperBound(ce)) {
            return BasicDiagKindRefactor.sema_generic_no_method_match_in_upper_bounds
        }
        if (let Some(targetDecl) <- target) {
            if (targetDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
                return BasicDiagKindRefactor.sema_enum_constructor_type_not_match
            }
        }
        if (ce.callKind == CallKind.CALL_OBJECT_CREATION ||
            ce.callKind == CallKind.CALL_STRUCT_CREATION) {
            return BasicDiagKindRefactor.sema_no_match_constructor
        }
        return BasicDiagKindRefactor.sema_no_match_function_declaration_for_call
    }
    if (IsSearchTargetInMemberAccessUpperBound(ce)) {
        return BasicDiagKindRefactor.sema_generic_ambiguous_method_match_in_upper_bounds
    }
    if (let Some(targetDecl) <- target) {
        if (targetDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
            return BasicDiagKindRefactor.sema_multiple_constructor_in_enum
        }
    }
    if (ce.callKind == CallKind.CALL_OBJECT_CREATION ||
        ce.callKind == CallKind.CALL_STRUCT_CREATION) {
        return BasicDiagKindRefactor.sema_ambiguous_constructor_match
    }
    return BasicDiagKindRefactor.sema_ambiguous_match
}

private func DiagnoseDisabledLocalCall(diag: BasicDiagnosticEngine, candidates: ArrayList<FuncDecl>, ce: CallExpr,
    baseFunc: Expr): Bool {
    for (fd in candidates) { if (!IsDisabledLocalAPI(fd)) { return false } }
    var api: Option<Decl> = if (candidates.isEmpty()) { baseFunc.GetTarget() } else { Some(candidates[0]) }
    if (!(api.map({ d => IsDisabledLocalAPI(d) }) ?? false)) { return false }
    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_local_api_disabled, baseFunc,
        arguments: [api.getOrThrow().identifier.Val()]).Emit()
    ce.callKind = CallKind.CALL_INVALID
    return true
}

internal func DiagnoseForCall(diag: Option<BasicDiagnosticEngine>, typeManager: TypeManager,
    importManager: SemaImportManager, candidatesBeforeCheck: ArrayList<FuncDecl>,
    candidatesAfterCheck: ArrayList<FuncDecl>, ce: CallExpr, decl: Decl): Unit {
    if (let None <- diag) {
        return
    }
    let diagValue = diag.getOrThrow()
    let baseFunc = ce.baseFunc.getOrThrow()
    if (ce.sourceExpr.isSome() || baseFunc.TestAttr(Attribute.MACRO_INVOKE_BODY)) {
        return
    }
    if (!candidatesBeforeCheck.isEmpty() && candidatesAfterCheck.isEmpty() && Ty.IsTyCorrect(baseFunc.GetTy())) {
        for (arg in ce.args) {
            if (!Ty.IsTyCorrect(arg.GetTy())) {
                return
            }
        }
    }
    // With local mode disabled, name the unusable API rather than the mismatch it causes.
    if (!typeManager.localModeEnabled && DiagnoseDisabledLocalCall(diagValue, candidatesBeforeCheck, ce, baseFunc)) {
        return
    }
    let isSuperCreation = ce.callKind == CallKind.CALL_SUPER_FUNCTION && decl.astKind != ASTKind.FUNC_DECL
    var identifier = if (isSuperCreation) { "super" } else { decl.identifier.Val() }
    var identifierPos = ce.begin
    if (let Some(refExpr) <- (baseFunc as RefExpr)) {
        identifier = refExpr.ref.identifier.Val()
    } else if ((let Some(memberAccess) <- (baseFunc as MemberAccess)) && !memberAccess.field.ZeroPos()) {
        identifierPos = memberAccess.field.Begin()
    }
    let errorKind = GetErrorKindForCall(candidatesBeforeCheck, candidatesAfterCheck, ce)
    if (candidatesBeforeCheck.isEmpty()) {
        ce.callKind = CallKind.CALL_INVALID
        let builder = DiagnoseRefactor(diagValue, errorKind, ce, identifierPos, arguments: [identifier])
        if (let Some(memberAccess) <- (baseFunc as MemberAccess)) {
            RecommendImportForMemberAccess(typeManager, Some(importManager), memberAccess, builder)
        }
        builder.Emit()
        return
    }
    if (candidatesBeforeCheck.size == 1) {
        return
    }
    let hasEmpty = candidatesBeforeCheck.isEmpty() || candidatesAfterCheck.isEmpty()
    let candidates = if (hasEmpty) { candidatesBeforeCheck } else { candidatesAfterCheck }
    let noteMsg = if (hasEmpty) {
        "found possible candidate"
    } else {
        "found candidate"
    }
    let importedTargets = ArrayList<Decl>()
    let builder = DiagnoseRefactor(diagValue, errorKind, ce, identifierPos,
        arguments: [identifier])
    for (candidate in candidates) {
        if (candidate.TestAttr(Attribute.IMPORTED)) {
            importedTargets.add(candidate)
        } else {
            let notePos = candidate.GetMacroCallPos(candidate.identifier.Begin())
            if (notePos.IsZero()) {
                builder.AddNote(noteMsg)
            } else {
                builder.AddNote(notePos, noteMsg)
            }
        }
    }
    let fullPackageName = ce.curFile.getOrThrow().curPackage.getOrThrow().fullPackageName
    AddDiagNotesForImportedDecls(builder, importManager.GetImportsOfDecl(fullPackageName), importedTargets)
    builder.Emit()
}

public func SelfhostPortStatus_TypeCheckCall(): Bool {
    return true
}

// C++ src/Sema/TypeCheckCall.cpp:970 ReduceSubstPack.
public func ReduceSubstPack(maps: SubstPack, typeManager: TypeManager): Unit {
    var mapIdx: Int64 = 0
    while (mapIdx < maps.inst.entries.size) {
        let tys = maps.inst.entries.ValueAt(mapIdx)
        let instsFinal = SubstTySet()
        var tyIdx: Int64 = 0
        while (tyIdx < tys.size) {
            for (instTy in typeManager.GetInstantiatedTys(tys.ValueAt(tyIdx).value, maps.inst).values) {
                instsFinal.add(Ptr<Ty>(instTy))
            }
            tyIdx++
        }
        maps.inst.entries.SetValueAt(mapIdx, instsFinal)
        mapIdx++
    }
}

// C++ src/Sema/TypeCheckCall.cpp:982 FilterAndReduceSubstPacks.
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
    for (maps in filtered) {
        mapsList.add(maps)
    }
}

// C++ src/Sema/TypeCheckCall.cpp:268 ResolveTypeMappings.
// (CompareParamTys is already present as the private helper above at :938 — same as C++ :246.)
// fd.GetTy() is asserted a func and ApplySubstPack preserves func-ness before CompareParamTys.
public func ResolveTypeMappings(typeManager: TypeManager, typeMappings: ArrayList<SubstPack>,
    fd: FuncDecl): ArrayList<SubstPack> {
    let mappingSize = typeMappings.size
    let matchMark = ArrayList<Bool>()
    for (_ in 0..mappingSize) {
        matchMark.add(true)
    }
    let fdTy = fd.GetTy().getOrThrow()
    var i = 0
    while (i < mappingSize) {
        if (!matchMark[i]) {
            i++
            continue
        }
        var j = i + 1
        while (j < mappingSize) {
            if (!matchMark[j]) {
                j++
                continue
            }
            if (let Some(iTy) <- (typeManager.ApplySubstPack(fdTy, typeMappings[i]) as FuncTy)) {
                if (let Some(jTy) <- (typeManager.ApplySubstPack(fdTy, typeMappings[j]) as FuncTy)) {
                    if (SameTy(iTy, jTy)) {
                        matchMark[j] = false
                        j++
                        continue
                    }
                    let iToJ = CompareParamTys(typeManager, iTy.paramTys, jTy.paramTys)
                    let jToI = CompareParamTys(typeManager, jTy.paramTys, iTy.paramTys)
                    if (iToJ && !jToI) {
                        matchMark[j] = false
                    } else if (!iToJ && jToI) {
                        matchMark[i] = false
                        break
                    }
                }
            }
            j++
        }
        i++
    }
    let resMappings = ArrayList<SubstPack>()
    var k = 0
    while (k < mappingSize) {
        if (matchMark[k]) {
            resMappings.add(typeMappings[k])
        }
        k++
    }
    return resMappings
}

// C++ src/Sema/TypeCheckCall.cpp:309 DiagnoseForMultiMapping.
public func DiagnoseForMultiMapping(diag: Option<BasicDiagnosticEngine>, ce: CallExpr, fd: FuncDecl,
    typeMappings: ArrayList<SubstPack>, resMappings: ArrayList<SubstPack>): Unit {
    let diagValue = match (diag) {
        case Some(d) => d
        case None => return
    }
    // Do not know how to skip the whole type checking process at some earlier stage for function
    // calls. Patch here: skip when any argument has an invalid type.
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

// C++ src/Sema/TypeCheckCall.cpp:1053 CheckGenericCallCompatible.
// The selfhost argChecker callback is TypeChecker.cj's CheckWithCache entry, matching C++ line 1090.
private func CheckGenericCallCompatible(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: Option<ASTContext>, candidate: FunctionCandidate, target: Option<Ty>, argChecker: Option<CallArgChecker>,
    inferenceFailure: Option<CallInferenceFailure>, argSynthesizer: Option<(FuncArg) -> Ty>,
    declSynthesizer: Option<CallDeclSynthesizer>,
    cachedParamTys!: Option<ArrayList<Ty>> = None): Option<SubstPack> {
    let ce = candidate.ce
    let fd = candidate.fd
    let typeMappings = GenerateTypeMappingForCall(typeManager, diag, ctx, candidate,
        inferenceFailure, target, argChecker, argSynthesizer, declSynthesizer)
    FilterAndReduceSubstPacks(typeMappings, typeManager)
    if (typeMappings.isEmpty()) {
        return None
    }
    let paramTyInArgOrder = cachedParamTys ?? GetParamTysInArgsOrder(typeManager, ce, fd)
    if (paramTyInArgOrder.size != ce.args.size) {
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
            var i = 0
            while (i < paramTyInArgOrder.size) {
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
                i++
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
        if (CheckCandidateConstrains(typeManager, diag, ce, fd, selectedMapping)) {
            return Some(selectedMapping)
        }
        return None
    }
    DiagnoseForMultiMapping(diag, ce, fd, typeMappings, resolved)
    return None
}

private func IsPossibleTrailingClosureParam(param: Ty): Bool {
    let ty = GetRealNonOptionTy(param)
    return ty.IsGeneric() || ty.IsFunc()
}

// C++ src/Sema/TypeCheckCall.cpp:596 IsFunctionalType.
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

// C++ src/Sema/TypeCheckCall.cpp:605 CheckUseTrailingClosureWithFunctionType.
private func CheckUseTrailingClosureWithFunctionType(diag: Option<BasicDiagnosticEngine>, arg: FuncArg,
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
