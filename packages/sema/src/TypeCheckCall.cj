package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::utils.PData
import cjcj::basic.Diagnostic as BasicDiagnostic
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagSeverity as BasicDiagSeverity
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::modules.SemaImportManager

public type CallArgChecker = (Ty, FuncArg) -> Bool
public type CallDesugarChecker = (Ty, Expr) -> Bool
public type CallDeclSynthesizer = (FuncDecl) -> Bool

internal class MatchingStat {
    public var matchedArgs: UInt32 = 0u32
    public var argNameValid: Bool = false

    public init() {}
}

internal class FunctionMatchingUnit {
    public let fd: FuncDecl
    public let argumentModes = ArrayList<Option<ASTMode>>()
    public let tysInArgOrder: ArrayList<Ty>
    public let typeMapping: SubstPack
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

internal class FunctionCandidate {
    public let fd: FuncDecl
    public let ce: CallExpr
    public let argCombinations: ArrayList<ArrayList<Ty>>
    public let stat: MatchingStat = MatchingStat()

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

internal func DiagRef(diag: BasicDiagnosticEngine, node: Node, kind: BasicDiagKindRefactor,
    args!: Array<String> = Array<String>()): Unit {
    DiagnoseRefactor(diag, kind, node, arguments: args).Emit()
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
        if (let Some(sym) <- GetCurStructSymbol(ctxValue, ce.scopeName)) {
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
    if (let Some(hit) <- cached) { return hit }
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
    if (let Some(_) <- callCtx.baseExpr) { flags |= 64u8 }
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
    let callRetTy = baseSig.nonThisRetTy ?? (resolvedThis ?? return None)
    if (!IsCacheableTy(callRetTy)) { return None }
    if ((let Some(cached) <- typeManager.candidateSigCache.GetCallSig(ctxKey)) &&
        cached.callRetTy.objectId == callRetTy.objectId) {
        return Some((baseSig, cached))
    }
    let entry = CandidateCallContextSig(IsGenericCall(ctx, ce, fd), callRetTy)
    typeManager.candidateSigCache.PutCallSig(ctxKey, entry)
    return Some((baseSig, entry))
}

private func CheckCandidate(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, ctx: Option<ASTContext>,
    candidate: FunctionCandidate, target: Option<Ty>, argChecker!: Option<CallArgChecker> = None,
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
        let count = BodyParamList(fd).map({ list => list.params.size })
        !fd.hasVariableLenArg && count != Some(ce.args.size) && !HasSamePositionalArgsSize(fd, ce)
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
        CheckGenericCallCompatible(typeManager, diag, ctx, candidate, target, argChecker,
            argSynthesizer, declSynthesizer, paramTyInArgOrder) ?? return None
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
    if ((let None <- cachedBaseSig) && NeedSynOnUsed(fd) && (let Some(synthesize) <- declSynthesizer)) {
        let _ = synthesize(fd)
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
            if ((let None <- ce.sourceExpr) && (let Some(diagValue) <- diag)) {
                DiagMismatchedTypesWithFoundTy(diagValue, ce, targetTy, instRetTy)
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
    let base = ce.baseFunc ?? return;
    ReplaceTarget(base, Some(fd))
    let params = BodyParamList(fd) ?? return;
    let namedParams = HashMap<String, FuncParam>()
    for (param in params.params) {
        if (param.isNamedParam) {
            namedParams[param.identifier.Val()] = param
        }
    }
    for (arg in ce.args) {
        if (!arg.name.Empty() && (let Some(param) <- namedParams.get(arg.name.Val()))) {
            ReplaceTarget(arg, Some(param))
        }
    }
}

internal func GetCallTy(typeManager: TypeManager, ctx: Option<ASTContext>, ce: CallExpr, fd: FuncDecl): Ty {
    let fn = fd.GetTy().flatMap({ ty => ty as FuncTy }) ?? return TypeManager.GetInvalidTy()
    let result = fn.retTy
    if (result is ClassThisTy) {
        if ((let Some(base) <- ce.baseFunc) && (let Some(member) <- (base as MemberAccess))) {
            if (fd.TestAttr(Attribute.STATIC) && (let Some(outer) <- fd.outerDecl)) {
                return outer.GetTy() ?? result
            }
            if (let Some(receiver) <- member.baseExpr) { return receiver.GetTy() ?? result }
        }
        if ((let Some(context) <- ctx) && (let Some(symbol) <- GetCurStructSymbol(context, ce.scopeName)) &&
            (let Some(node) <- symbol.node) && (let Some(ty) <- node.GetTy())) {
            if ((let Some(cls) <- (ty as ClassTy)) && (let Some(decl) <- cls.decl)) {
                return typeManager.GetClassThisTy(decl, cls.typeArgs.toArray())
            }
            return ty
        }
    }
    typeManager.SubstituteTypeAliasInTy(result)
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
    let base = ce.baseFunc ?? return None
    let member = (base as MemberAccess) ?? return None
    let receiver = member.baseExpr.flatMap({ expr => expr.GetTy() }) ?? return None
    let baseTy = if ((let Some(ty) <- base.GetTy()) && Ty.IsTyCorrect(ty) && ty.IsFunc()) {
        ty
    } else {
        fd.GetTy() ?? return None
    }
    let funcTy = (baseTy as FuncTy) ?? return None
    let result: Ty = match (receiver) {
        case generic: GenericsTy => generic
        case cls: ClassTy =>
            let decl = cls.declPtr ?? return None
            typeManager.ApplySubstPack(typeManager.GetClassThisTy(decl, cls.typeArgs.toArray()), typeMapping)
        case _ => return None
    }
    // Preserve parameter modes when rebinding the result.
    base.SetTy(typeManager.GetFunctionTy(funcTy.paramTys.toArray(), result, cfg: funcTy.CopyConfig()))
    Some(result)
}

private func diagForInvalidAccess(diag: BasicDiagnosticEngine, re: RefExpr, decl: Decl,
    curFuncBody: FuncBody): Unit {
    if (let Some(funcDecl) <- curFuncBody.funcDecl) {
        var identifierName = if (funcDecl.TestAttr(Attribute.COMPILER_ADD) && (let Some(owner) <- funcDecl.ownerFunc)) {
            owner.identifier.Val()
        } else {
            funcDecl.identifier.Val()
        }
        if (let Some(_) <- funcDecl.propDecl) {
            let propDeclName = "*et"
            identifierName = funcDecl.identifier.Val()[identifierName.size - propDeclName.size..]
        }
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_static_function_cannot_access_non_static_member, re, arguments: [decl.identifier.Val(), identifierName]).Emit()
    } else {
        DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_static_lambdaExpr_cannot_access_non_static, re, arguments: [decl.identifier.Val()]).Emit()
    }
}

internal func IsLegalAccessFromStaticFunc(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: ASTContext, re: RefExpr, decl: Decl): Bool {
    let curFuncBody = GetCurFuncBody(ctx, re.scopeName) ?? return true
    if (!curFuncBody.TestAttr(Attribute.STATIC) || decl.TestAttr(Attribute.STATIC) || IsClassOrEnumConstructor(decl)) {
        return true
    }
    let symbol = ScopeManager.GetCurSymbolByKind(SymbolKind.STRUCT, ctx, re.scopeName) ?? return true
    let structTy = symbol.node.flatMap({ node => node.GetTy() }) ?? return true
    let file = re.curFile ?? return true
    let decls = if (let Some(typeDecl) <- Ty.GetDeclPtrOfTy(structTy)) {
        FieldLookup(typeManager, Some(typeDecl), decl.identifier.Val(),
            info: LookupInfo(baseTy: typeDecl.GetTy().getOrThrow(), file: file))
    } else {
        ExtendFieldLookup(typeManager, file, structTy, decl.identifier.Val())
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

private func CheckStaticCallNonStatic(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: Option<ASTContext>, ce: CallExpr, result: FuncDecl): Bool {
    let outer = result.outerDecl ?? return true
    if (!outer.IsNominalDecl()) { return true }
    let context = ctx ?? return true
    let ref = ce.baseFunc.flatMap({ base => base as RefExpr }) ?? return true
    IsLegalAccessFromStaticFunc(typeManager, diag, context, ref, result)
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
        let base = ce.baseFunc ?? return false
        let noTypeArgs = if (let Some(refExpr) <- (base as NameReferenceExpr)) {
            !refExpr.HasNonEmptyTypeArguments() && !refExpr.HasNonEmptyInstantiationTypes()
        } else {
            false
        }
        let legal = !noTypeArgs && (genericChecker.map({ check =>
            check(fd, GetSyntaxTypeArguments(base) ?? ArrayList<Type>(0), base)
        }) ?? false)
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
            if (GetExprTy(arg) is VArrayTy && !arg.withInout) {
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
    for (idx in 0..diags.size) {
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
    }
    if (let Some(diagValue) <- diag) {
        for (info in diags[selectedIdx]) {
            diagValue.Diagnose(info).Emit()
        }
    }
}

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

private func CheckFunctionMatch(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>,
    ctx: Option<ASTContext>, candidate: FunctionCandidate, target: Option<Ty>, argChecker: Option<CallArgChecker>,
    declSynthesizer: Option<CallDeclSynthesizer>, argSynthesizer: Option<(FuncArg) -> Ty>,
    effectiveArgChecker: Option<CallArgChecker>,
    callCtx!: Option<CallSiteSigContext> = None): (ArrayList<FuncDecl>, SubstPack) {
    let matched = CheckCandidate(typeManager, diag, ctx, candidate, target, argChecker: argChecker,
        declSynthesizer: declSynthesizer, argSynthesizer: argSynthesizer,
        callCtx: callCtx)
    let unit = matched ?? return (ArrayList<FuncDecl>(), SubstPack())
    if ((let Some(outer) <- candidate.fd.outerDecl) && outer.astKind == ASTKind.INTERFACE_DECL &&
        (let Some(base) <- candidate.ce.baseFunc) && (let Some(ref) <- (base as NameReferenceExpr))) {
        ref.matchedParentTy = outer.GetTy()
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
            if (ret.size == 1 && (let Some(base) <- ce.baseFunc) && (let Some(ma) <- (base as MemberAccess)) &&
                (let Some(expr) <- ma.baseExpr) && (let Some(ty) <- expr.GetTy()) && ty.IsPlaceholder() &&
                (let Some(generic) <- (ty as GenericsTy))) {
                FilterSumUpperbound(ma, generic, ret[0])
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
        var result = (ArrayList<FuncDecl>(), SubstPack())
        try (cs = PData.CommitScope(typeManager.constraints)) {
            for (fd in orderedCandidates) {
                let curScopeLevel = fdScopeLevelMap.get(fd) ?? 0
                if (curScopeLevel != preScopeLevel && !legals.isEmpty()) {
                    break
                }
                var checked: Option<FunctionMatchingUnit> = None
                var suppressedDiags: Array<BasicDiagnostic> = Array<BasicDiagnostic>()
                let candidate = FunctionCandidate(fd, ce, argCombinations)
                try (ds = DiagSuppressor(diag)) {
                    checked = CheckCandidate(typeManager, diag, ctx, candidate, target, argChecker: argChecker,
                        declSynthesizer: declSynthesizer, argSynthesizer: argSynthesizer,
                        callCtx: Some(callSigCtx))
                    if (compareModes && !fd.TestAttr(Attribute.ENUM_CONSTRUCTOR) && (let Some(unit) <- checked) &&
                        !PermitsModalCall(typeManager, unit, ce, enclosingMode)) { checked = None }
                    suppressedDiags = ds.GetSuppressedDiag()
                }
                let unit = checked ?? FunctionMatchingUnit(fd, ArrayList<Ty>(), SubstPack())
                unit.diags = suppressedDiags
                unit.matchedArgs = candidate.stat.matchedArgs
                unit.argNameValid = candidate.stat.argNameValid
                if (let None <- checked) {
                    illegals.add(unit)
                    PData.Reset(typeManager.constraints)
                    continue
                }
                unit.ver = PData.Stash(typeManager.constraints)
                preScopeLevel = curScopeLevel
                legals.add(unit)
            }
            result = CheckMatchResult(typeManager, diag, ctx, ce, legals, illegals, effectiveArgChecker)
        }
        EndTyVarScope(tyVarScope)
        return (filterSum(result[0]), result[1])
    }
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
    let paramTys = CheckCallArgs(diag, typeManager, ce, funcTy) ?? return false
    let typeMapping = if (funcTy.HasGeneric()) {
        let mapping = SubstPack()
        if (let Some(base) <- ce.baseFunc) {
            GenerateTypeMappingForBaseExpr(typeManager, base, mapping)
        }
        mapping
    } else {
        SubstPack()
    }
    for (idx in 0..paramTys.size) {
        let param = typeManager.ApplySubstPack(paramTys[idx], typeMapping)
        if (!CheckCallArgCompatible(typeManager, diag, ce, idx, param, argChecker)) {
            return false
        }
    }
    ce.SetTy(typeManager.ApplySubstPack(funcTy.retTy, typeMapping))
    if (let Some(targetTy) <- target) {
        if (!typeManager.IsSubtype(ce.GetTy() ?? TypeManager.GetInvalidTy(), targetTy)) {
            if (let Some(diagValue) <- diag) {
                DiagMismatchedTypes(diagValue, ce, targetTy)
            }
            return false
        }
    }
    ce.callKind = CallKind.CALL_FUNCTION_PTR
    return true
}

private func MakePlaceholderFuncTy(arity: Int64, tyMgr: TypeManager): FuncTy {
    let retTy = tyMgr.AllocTyVar()
    let params = Array<Ty>(arity, { _ => tyMgr.AllocTyVar() })
    tyMgr.GetFunctionTy(params, retTy)
}

private func TryCastingToFuncTy(ty: Option<Ty>, arity: Int64, tyMgr: TypeManager): Option<FuncTy> {
    let value = ty ?? return None
    if (let Some(fn) <- (value as FuncTy)) { return fn }
    let generic = (value as GenericsTy) ?? return None
    if (generic.isPlaceholder) {
        let constrained = tyMgr.ConstrainByCtor(generic, MakePlaceholderFuncTy(arity, tyMgr)) ?? return None
        return constrained as FuncTy
    }
    for (upper in generic.upperBounds) {
        if (let Some(fn) <- (upper as FuncTy)) { return fn }
    }
    None
}

internal func CheckNonNormalCall(typeManager: TypeManager, diag: Option<BasicDiagnosticEngine>, target: Option<Ty>,
    ce: CallExpr, functionCallChecker: (Option<Ty>, CallExpr) -> Bool,
    variadicDesugar: (CallExpr, Int64) -> Unit,
    argChecker!: Option<CallArgChecker> = None): Bool {
    let base = ce.baseFunc ?? return false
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
            let desugarCallExpr = ce.desugarExpr.flatMap({ expr => expr as CallExpr }) ?? return false
            var success = false
            try (ds = DiagSuppressor(diag)) {
                success = CheckFuncPtrCall(typeManager, diag, target, desugarCallExpr, funcTy,
                    argChecker: argChecker)
                if (diagnostics.isEmpty()) {
                    for (diagnostic in ds.GetSuppressedDiag()) {
                        diagnostics.add(diagnostic)
                    }
                }
            }
            if (success) {
                ce.SetTy(desugarCallExpr.GetTy() ?? TypeManager.GetInvalidTy())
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
                if (GetExprTy(arg) is VArrayTy && !arg.withInout) {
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

internal func GetErrorKindForCall(candidatesBeforeCheck: ArrayList<FuncDecl>,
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
    let api: Decl = if (candidates.isEmpty()) { baseFunc.GetTarget() ?? return false } else { candidates[0] }
    if (!IsDisabledLocalAPI(api)) { return false }
    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_local_api_disabled, baseFunc,
        arguments: [api.identifier.Val()]).Emit()
    ce.callKind = CallKind.CALL_INVALID
    return true
}

internal func DiagnoseForCall(diag: Option<BasicDiagnosticEngine>, typeManager: TypeManager,
    importManager: SemaImportManager, candidatesBeforeCheck: ArrayList<FuncDecl>,
    candidatesAfterCheck: ArrayList<FuncDecl>, ce: CallExpr, decl: Decl): Unit {
    let diagValue = diag ?? return;
    let baseFunc = ce.baseFunc ?? return;
    if ((let Some(_) <- ce.sourceExpr) || baseFunc.TestAttr(Attribute.MACRO_INVOKE_BODY)) {
        return
    }
    if (!candidatesBeforeCheck.isEmpty() && candidatesAfterCheck.isEmpty() && Ty.IsTyCorrect(baseFunc.GetTy())) {
        for (arg in ce.args) {
            if (!Ty.IsTyCorrect(arg.GetTy())) {
                return
            }
        }
    }
    // A disabled local API has a more specific diagnostic than a signature mismatch.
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
    let hasEmpty = candidatesAfterCheck.isEmpty()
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
    if ((let Some(file) <- ce.curFile) && (let Some(pkg) <- file.curPackage)) {
        AddDiagNotesForImportedDecls(builder, importManager.GetImportsOfDecl(pkg.fullPackageName), importedTargets)
    }
    builder.Emit()
}
