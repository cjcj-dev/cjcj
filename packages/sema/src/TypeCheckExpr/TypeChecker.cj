package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagnosticEngine as BodyDiagnosticEngine
import cjcj::option.GlobalOptions as OptionGlobalOptions
import cjcj::sema.*
import cjcj::sema.CJMP.*
import cjcj::sema.Desugar.*
import cjcj::utils.FreeIdleMemoryToOS
import cjcj::utils.CJC_ABORT

internal func contextPackage(ctx: ASTContext): Option<Package> {
    return ctx.curPackage
}

internal func tyOrInvalid(node: Node): Ty {
    return node.GetTy() ?? TypeManager.GetInvalidTy()
}

func typeCheckExprPutTargetType(ctx: ASTContext, node: Node, ty: Ty): Unit {
    ctx.targetTypeMap[node] = ty
}

internal func typeCheckExprClearTargetType(ctx: ASTContext, node: Node): Unit {
    ctx.targetTypeMap.remove(node)
}

internal func lookupResolvedPackageDecl(ctx: ASTContext, packageName: String, name: String): Option<Decl> {
    if (let Some(packageMap) <- ctx.resolvedPackageMemberDeclsMap.get(packageName)) {
        if (let Some(decls) <- packageMap.get(name)) {
            for (decl in decls) {
                if (decl.identifier.Val() == name) {
                    return Some(decl)
                }
            }
        }
    }
    for (packageDecl in ctx.packageDecls) {
        if (packageDecl.fullPackageName == packageName || packageDecl.srcPackage.fullPackageName == packageName) {
            for (file in packageDecl.srcPackage.files) {
                for (decl2 in file.decls) {
                    if (decl2.identifier.Val() == name) {
                        return Some(decl2)
                    }
                }
            }
        }
    }
    return None
}

private func isStringLiteral(expr: Expr): Bool {
    if (let Some(lit) <- (expr as LitConstExpr)) {
        return lit.kind == LitConstKind.STRING || lit.kind == LitConstKind.JSTRING
    }
    return false
}

public class TypeChecker {
    internal var impl: TypeCheckerImpl = TypeCheckerImpl()
    internal let contexts: ArrayList<ASTContext> = ArrayList<ASTContext>()
    internal let localModeEnabled: Bool
    internal var currentFuncBody: Option<FuncBody> = None
    internal var bodyPlan: Option<PackageBodyPlan> = None
    internal var currentBodyResults: Option<BodyTypeckResults> = None
    internal var currentWorkDecl: Option<FuncDecl> = None
    internal var bodyRootStarted = false
    internal let activeEnumConstructorRegistrations: ArrayList<EnumDecl> = ArrayList<EnumDecl>()
    internal var deferredCaptureMarks: Option<(File, ArrayList<Decl>)> = None
    internal var mpImpl: MPTypeCheckerImpl = MPTypeCheckerImpl(impl.typeManager)

    internal init(parent: TypeChecker, tm: TypeManager, diag: BodyDiagnosticEngine) {
        localModeEnabled = parent.localModeEnabled
        tm.localModeEnabled = localModeEnabled
        impl = TypeCheckerImpl(ci: parent.impl.ci, typeManager: tm, diag: Some(diag),
            importManager: parent.impl.importManager)
        mpImpl = MPTypeCheckerImpl(tm, diag)
    }

    public init(ci: Option<CompilerInstance>) {
        localModeEnabled = match (ci) {
            case Some(instance) => instance.globalOptions.enableLocalMode
            case None => false
        }
        let tm = if (let Some(instance) <- ci) { instance.typeManager } else { TypeManager() }
        tm.localModeEnabled = localModeEnabled
        if (let Some(instance) <- ci) {
            tm.compileTestsOnly = instance.globalOptions.compileTestsOnly
        }
        impl = if (let Some(instance) <- ci) {
            TypeCheckerImpl(ci: ci, typeManager: tm, diag: instance.diag, importManager: instance.importManager)
        } else {
            TypeCheckerImpl(ci: ci, typeManager: tm)
        }
        mpImpl = if (let Some(instance) <- impl.ci) {
            MPTypeCheckerImpl(instance)
        } else {
            MPTypeCheckerImpl(impl.typeManager)
        }
    }

}

extend TypeChecker {
    public func SynReferenceSeparately(ctx: ASTContext, scopeName: String, expr: Expr,
        hasLocalDecl: Bool): Candidate {
        return impl.SynReferenceSeparately(ctx, scopeName, expr, hasLocalDecl)
    }

    public func TypeCheckForPackages(pkgs: ArrayList<Package>): Unit {
        let activeContexts = try {
            let prepared = PreTypeCheck(pkgs)
            for (ctx in prepared) {
                if (let Some(pkg) <- contextPackage(ctx)) {
                    DoTypeCheck(ctx, pkg)
                }
            }
            prepared
        } finally {
            impl.typeManager.EndBodyLookupIndexes()
        }
        impl.typeManager.ReleasePairQueryCaches()
        FreeIdleMemoryToOS(phase: "post-body-sema")
        PostTypeCheck(activeContexts)
        if ((let Some(instance) <- impl.ci) && instance.globalOptions.IsLocalModeAnalysis() &&
            (let Some(diag) <- impl.diag) && diag.GetErrorCount() == 0u64) {
            for (pkg in pkgs) { LocalModeAnalysis(diag, impl.typeManager).Resolve(pkg) }
        }
    }

    private func DoTypeCheck(ctx: ASTContext, pkg: Package): Unit {
        let decls = ArrayList<Decl>()
        for (sym in impl.GetToplevelDecls(ctx)) {
            if ((let Some(node) <- sym.node) && (let Some(decl) <- (node as Decl))) { decls.add(decl) }
        }
        CheckPackageBodies(ctx, pkg, decls)
        let importedDecls = ArrayList<Decl>()
        for (decl in pkg.srcImportedNonGenericDecls) {
            importedDecls.add(decl)
        }
        for (decl in importedDecls) {
            SynthesizeTree(ctx, decl)
        }
        if (pkg.TestAttr(Attribute.IMPORTED)) {
            TypeCheckImportedGenericMember(ctx)
        }
        ctx.ReleaseTypeCheckCache()
    }

    internal func GlobalOptions(): OptionGlobalOptions {
        if (let Some(instance) <- impl.ci) {
            return instance.globalOptions
        }
        return OptionGlobalOptions()
    }

    internal func TypeCheckTopLevelDecl(ctx: ASTContext, decl: Decl): Unit {
        let tyVarScope = BeginTyVarScope(impl.typeManager)
        try {
            SynthesizeTree(ctx, decl)
        } finally {
            EndTyVarScope(tyVarScope)
        }
    }

    private func TypeCheckImportedGenericMember(ctx: ASTContext): Unit {
        for (sym in impl.GetAllStructDecls(ctx)) {
            if (let Some(node) <- sym.node) {
                if (let Some(inheritable) <- (node as InheritableDecl)) {
                    if (inheritable.TestAttr(Attribute.GENERIC)) {
                        continue
                    }
                    for (member in inheritable.GetMemberDecls()) {
                        if (member.TestAttr(Attribute.GENERIC)) {
                            SynthesizeTree(ctx, member)
                        }
                    }
                }
            }
        }
    }

    private func SynthesizeTree(ctx: ASTContext, root: Node): Ty {
        return SynthesizeNode(ctx, root)
    }

    internal func SynthesizeWithoutRecover(ctx: ASTContext, pos: SynPos, node: Node): Ty {
        ctx.ClearTypeCheckCache(node)
        ctx.SkipSynForCorrectTyRec(node)
        let ret = SynthesizeNode(ctx, pos, node)
        DesugarCheckedProperties(impl.typeManager, node, impl.diag.getOrThrow())
        return ret
    }

    internal func SynthesizeNode(ctx: ASTContext, node: Node): Ty {
        return SynthesizeNode(ctx, SynPos.NONE, node)
    }

    // C++ src/Sema/TypeChecker.cpp:741-750.
    private func IsChecked(ctx: ASTContext, node: Node): Bool {
        let decl = node as Decl
        let typeNode = node as Type
        var visitedDecl = false
        if (let Some(declValue) <- decl) {
            visitedDecl = declValue.TestAttr(Attribute.IS_CHECK_VISITED) ||
                declValue.TestAttr(Attribute.IMPORTED)
        }
        let visitedExpr = decl.isNone() && typeNode.isNone() &&
            ctx.typeCheckCache.get(node).flatMap({ cache => cache.lastKey }).isSome() &&
            impl.typeManager.GetUnsolvedTyVars().isEmpty()
        var visitedType = false
        if (let Some(typeValue) <- typeNode) {
            visitedType = typeValue.TestAttr(Attribute.IS_CHECK_VISITED)
        }
        return Ty.IsTyCorrect(node.GetTy()) && node.TyKind() != TypeKind.TYPE_QUEST &&
            (visitedExpr || visitedDecl || visitedType)
    }

    // C++ src/Sema/TypeChecker.cpp:752-770.
    internal func PerformBasicChecksForSynthesize(ctx: ASTContext, node: Option<Node>): Option<Ty> {
        let nodeValue = match (node) {
            case Some(value) => value
            case None => return Some(TypeManager.GetInvalidTy())
        }
        if (nodeValue.TestAttr(Attribute.IS_BROKEN)) {
            nodeValue.SetTy(TypeManager.GetInvalidTy())
            return nodeValue.GetTy()
        }
        if (IsChecked(ctx, nodeValue)) {
            return nodeValue.GetTy()
        }
        if ((nodeValue as Decl).isSome() && nodeValue.symbol.isNone()) {
            return nodeValue.GetTy()
        }
        return None
    }

    internal func SynthesizeNode(ctx: ASTContext, pos: SynPos, node: Node): Ty {
        if (let Some(typeNode) <- (node as Type)) {
            impl.SetTypeTy(ctx, typeNode)
            if (let Some(diagValue) <- impl.diag) {
                let _ = TypeCheckTypeCheckReferenceTypeLegality(diagValue, impl.typeManager, typeNode,
                    importManager: impl.importManager)
            }
            return tyOrInvalid(typeNode)
        }
        if (let Some(funcArg) <- (node as FuncArg)) {
            return SynthesizeFuncArg(ctx, funcArg)
        }
        if (let Some(funcBody) <- (node as FuncBody)) {
            return SynthesizeFuncBody(ctx, funcBody)
        }
        if (let Some(decl) <- (node as Decl)) {
            return SynthesizeDecl(ctx, decl)
        }
        if (let Some(expr) <- (node as Expr)) {
            return Synthesize(ctx, pos, expr)
        }
        return tyOrInvalid(node)
    }

    internal func FinishSynthesize(ctx: ASTContext, expr: Expr, ty: Ty): Ty {
        expr.SetTy(impl.typeManager.TryGreedySubst(ty))
        ctx.SkipSynForCorrectTy(expr)
        return expr.GetTy().getOrThrow()
    }

    internal func FinishCheck(ctx: ASTContext, expr: Expr, ok: Bool): Bool {
        expr.SetTy(impl.typeManager.TryGreedySubst(expr.GetTy().getOrThrow()))
        if (ok) {
            ctx.SkipSynForCorrectTy(expr)
        }
        typeCheckExprClearTargetType(ctx, expr)
        return ok
    }

    internal func LookupCoreTy(ctx: ASTContext, name: String): Option<Ty> {
        let _ = ctx
        if (let Some(manager) <- impl.importManager) {
            if (let Some(decl) <- manager.GetCoreDecl<Decl>(name)) {
                return decl.GetTy()
            }
        }
        return None
    }

    private func LookupCoreEnumDecl(ctx: ASTContext, name: String): Option<EnumDecl> {
        let _ = ctx
        if (let Some(manager) <- impl.importManager) {
            return manager.GetCoreDecl<EnumDecl>(name)
        }
        return None
    }

    internal func Synthesize(ctx: ASTContext, expr: Expr): Ty {
        return Synthesize(ctx, SynPos.NONE, expr)
    }

    internal func Synthesize(ctx: ASTContext, pos: SynPos, expr: Expr): Ty {
        if (expr.TestAttr(Attribute.IS_BROKEN)) {
            expr.SetTy(TypeManager.GetInvalidTy())
            return expr.GetTy() ?? TypeManager.GetInvalidTy()
        }
        if (impl.typeManager.GetUnsolvedTyVars().isEmpty() && ctx.IsSynSkippedForCorrectTy(expr)) {
            return expr.GetTy() ?? TypeManager.GetInvalidTy()
        }
        GetTypeCheckCache(ctx, expr).lastKey = GetCacheKeyForSyn(ctx, expr)
        match (expr.astKind) {
            case ASTKind.INC_OR_DEC_EXPR =>
                if (let Some(incOrDec) <- (expr as IncOrDecExpr)) {
                    return FinishSynthesize(ctx, incOrDec, SynIncOrDecExpr(incOrDec,
                        { leftValue: Expr => Synthesize(ctx, SynPos.LEFT_VALUE, leftValue) },
                        { desugar: Expr => Synthesize(ctx, SynPos.UNUSED, desugar) },
                        diag: impl.diag))
                }
            case ASTKind.SYNCHRONIZED_EXPR =>
                if (let Some(syncExpr) <- (expr as SynchronizedExpr)) {
                    var lockTy: Option<Ty> = None
                    if (let Some(manager) <- impl.importManager) {
                        if (let Some(lockDecl) <- manager.GetSyncDecl("Lock")) {
                            lockTy = lockDecl.GetTy()
                        }
                    }
                    return FinishSynthesize(ctx, syncExpr, SynSyncExpr(impl.typeManager, syncExpr, lockTy: lockTy,
                        diag: impl.diag,
                        checker: Some({ targetTy: Ty, mutexExpr: Expr => Check(ctx, targetTy, mutexExpr) }),
                        synthesizer: Some({ node: Node => SynthesizeNode(ctx, SynPos.EXPR_ARG, node) }),
                        trySynthesizer: Some({ tryExpr: TryExpr => Synthesize(ctx, tryExpr) })))
                }
            case ASTKind.TRAIL_CLOSURE_EXPR =>
                if (let Some(trailingClosure) <- (expr as TrailingClosureExpr)) {
                    return FinishSynthesize(ctx, trailingClosure, SynTrailingClosure(ctx, trailingClosure))
                }
            case _ => ()
        }
        if (let Some(desugar) <- expr.desugarExpr) {
            let _ = Synthesize(ctx, pos, desugar)
        }
        match (expr.astKind) {
            case ASTKind.BLOCK =>
                if (let Some(block) <- (expr as Block)) {
                    MarkUnsafeBlockChildren(block)
                    return this.SynBlock(CheckerContext(ctx, pos), block)
                }
            case ASTKind.PRIMITIVE_TYPE_EXPR =>
                if (let Some(primitiveTypeExpr) <- (expr as PrimitiveTypeExpr)) {
                    let primitiveTy = TypeManager.GetPrimitiveTy(primitiveTypeExpr.typeKind)
                    primitiveTypeExpr.SetTy(primitiveTy)
                    return FinishSynthesize(ctx, primitiveTypeExpr, primitiveTy)
                }
            case ASTKind.CALL_EXPR =>
                if (let Some(callExpr) <- (expr as CallExpr)) {
                    return FinishSynthesize(ctx, callExpr, SynCallExpr(ctx, callExpr).getOrThrow())
                }
            case ASTKind.IF_EXPR =>
                if (let Some(ifExpr) <- (expr as IfExpr)) {
                    return this.SynIfExpr(CheckerContext(ctx, pos), ifExpr)
                }
            case ASTKind.MATCH_EXPR =>
                if (let Some(matchExpr) <- (expr as MatchExpr)) {
                    if (let None <- matchExpr.selector) {
                        let matchTy = this.SynMatchExpr(ctx, matchExpr)
                        ctx.SkipSynForCorrectTy(matchExpr)
                        return matchTy
                    }
                    let matchTy = this.SynMatchExpr(ctx, matchExpr)
                    ctx.SkipSynForCorrectTy(matchExpr)
                    return matchTy
                }
            case ASTKind.JUMP_EXPR =>
                if (let Some(jumpExpr) <- (expr as JumpExpr)) {
                    return FinishSynthesize(ctx, jumpExpr, SynLoopControlExpr(ctx, jumpExpr))
                }
            case ASTKind.FOR_IN_EXPR =>
                if (let Some(forInExpr) <- (expr as ForInExpr)) {
                    return FinishSynthesize(ctx, forInExpr, this.SynForInExpr(ctx, forInExpr))
                }
            case ASTKind.WHILE_EXPR =>
                if (let Some(whileExpr) <- (expr as WhileExpr)) {
                    return FinishSynthesize(ctx, whileExpr, this.SynWhileExpr(ctx, whileExpr))
                }
            case ASTKind.DO_WHILE_EXPR =>
                if (let Some(doWhileExpr) <- (expr as DoWhileExpr)) {
                    return FinishSynthesize(ctx, doWhileExpr, this.SynDoWhileExpr(ctx, doWhileExpr))
                }
            case ASTKind.RETURN_EXPR =>
                if (let Some(returnExpr) <- (expr as ReturnExpr)) {
                    return FinishSynthesize(ctx, returnExpr, SynthesizeReturnExpr(ctx, returnExpr))
                }
            case ASTKind.LAMBDA_EXPR =>
                if (let Some(lambdaExpr) <- (expr as LambdaExpr)) {
                    let lambdaTy = SynLamExpr(ctx, lambdaExpr)
                    // C++ src/Sema/TypeChecker.cpp:814-817 returns immediately after a rejected SynLamExpr;
                    // do not let the selfhost recursive-refresh compatibility path enter its disabled body.
                    if (!Ty.IsTyCorrect(lambdaTy)) {
                        return lambdaTy
                    }
                    return FinishSynthesize(ctx, lambdaExpr, lambdaTy)
                }
            case ASTKind.IF_AVAILABLE_EXPR =>
                if (let Some(ifAvailableExpr) <- (expr as IfAvailableExpr)) {
                    return FinishSynthesize(ctx, ifAvailableExpr, this.SynIfAvailableExpr(ctx, ifAvailableExpr))
                }
            case ASTKind.PAREN_EXPR =>
                if (let Some(parenExpr) <- (expr as ParenExpr)) {
                    return FinishSynthesize(ctx, parenExpr, SynParenExpr(impl.typeManager, parenExpr,
                        synthesizer: Some({ innerExpr: Expr => Synthesize(ctx, pos, innerExpr) })))
                }
            case ASTKind.UNARY_EXPR =>
                if (let Some(unaryExpr) <- (expr as UnaryExpr)) {
                    return FinishSynthesize(ctx, unaryExpr, this.SynUnaryExpr(ctx, unaryExpr))
                }
            case ASTKind.BINARY_EXPR =>
                if (let Some(binaryExpr) <- (expr as BinaryExpr)) {
                    return FinishSynthesize(ctx, binaryExpr, SynBinaryExpr(ctx, binaryExpr))
                }
            case ASTKind.QUOTE_EXPR =>
                if (let Some(quoteExpr) <- (expr as QuoteExpr)) {
                    return FinishSynthesize(ctx, quoteExpr, this.SynQuoteExpr(ctx, quoteExpr))
                }
            case ASTKind.REF_EXPR =>
                if (let Some(refExpr) <- (expr as RefExpr)) {
                    this.InferRefExpr(ctx, refExpr)
                    return FinishSynthesize(ctx, refExpr, refExpr.GetTy().getOrThrow())
                }
            case ASTKind.MEMBER_ACCESS =>
                if (let Some(nameRef) <- (expr as NameReferenceExpr)) {
                    return FinishSynthesize(ctx, nameRef, SynthesizeNameReference(ctx, nameRef))
                }
            case ASTKind.SUBSCRIPT_EXPR =>
                if (let Some(subscript) <- (expr as SubscriptExpr)) {
                    return FinishSynthesize(ctx, subscript, SynSubscriptExpr(impl.typeManager, ctx, subscript,
                        { subscriptPos: SynPos, child: Expr => Synthesize(ctx, subscriptPos, child) },
                        { subscriptTarget: Ty, child2: Expr => Check(ctx, subscriptTarget, child2) },
                        impl.diag.getOrThrow()))
                }
            case ASTKind.ASSIGN_EXPR =>
                if (let Some(assign) <- (expr as AssignExpr)) {
                    let assignTy = SynAssignExpr(ctx, assign)
                    assign.SetTy(assignTy)
                    return FinishSynthesize(ctx, assign, assignTy)
                }
            case ASTKind.EXCLAVE_EXPR =>
                if (let Some(ex) <- (expr as ExclaveExpr)) {
                    return SynthesizeExclaveExpr(ctx, ex)
                }
            case ASTKind.INLINE_ASM_EXPR =>
                if (let Some(asmExpr) <- (expr as InlineAsmExpr)) {
                    return FinishSynthesize(ctx, asmExpr, SynthesizeInlineAsmExpr(ctx, asmExpr))
                }
            case ASTKind.THROW_EXPR =>
                if (let Some(throwExpr) <- (expr as ThrowExpr)) {
                    return SynthesizeThrowExpr(ctx, throwExpr)
                }
            case ASTKind.TRY_EXPR =>
                if (let Some(tryExpr) <- (expr as TryExpr)) {
                    return SynTryExpr(ctx, tryExpr)
                }
            case ASTKind.PERFORM_EXPR =>
                if (let Some(performExpr) <- (expr as PerformExpr)) {
                    let commandTy: Option<Ty> = if (let Some(commandDecl) <-
                        lookupResolvedPackageDecl(ctx, "stdx.effect", "Command")) {
                        commandDecl.GetTy()
                    } else { None }
                    return FinishSynthesize(ctx, performExpr, SynPerformExpr(impl.typeManager, performExpr,
                        commandTy: commandTy,
                        synthesizer: Some({ innerExpr: Expr => Synthesize(ctx, SynPos.EXPR_ARG, innerExpr) }),
                        diag: impl.diag))
                }
            case ASTKind.RESUME_EXPR =>
                if (let Some(resumeExpr) <- (expr as ResumeExpr)) {
                    return FinishSynthesize(ctx, resumeExpr, SynResumeExpr(impl.typeManager, resumeExpr,
                        exceptionTy: LookupCoreTy(ctx, "Exception"), errorTy: LookupCoreTy(ctx, "Error"),
                        synthesizer: Some({ innerExpr: Expr => Synthesize(ctx, SynPos.EXPR_ARG, innerExpr) }),
                        checker: Some({ targetTy: Ty, innerExpr2: Expr => Check(ctx, targetTy, innerExpr2) }),
                        diag: impl.diag))
                }
            case ASTKind.TYPE_CONV_EXPR =>
                if (let Some(typeConv) <- (expr as TypeConvExpr)) {
                    return FinishSynthesize(ctx, typeConv, SynTypeConvExpr(ctx, typeConv))
                }
            case ASTKind.IS_EXPR =>
                if (let Some(isExpr) <- (expr as IsExpr)) {
                    if (let Some(leftExpr) <- isExpr.leftExpr) {
                        if (Ty.IsTyCorrect(Synthesize(ctx, SynPos.EXPR_ARG, leftExpr))) {
                            SynthesizeTypeNode(ctx, isExpr.isType)
                            if (Ty.IsTyCorrect(isExpr.isType.flatMap({ typeNode => typeNode.GetTy() }))) {
                                let _ = ReplaceIdealTy(impl.typeManager, leftExpr, diag: impl.diag)
                            }
                        }
                    }
                    return FinishSynthesize(ctx, isExpr, SynIsExpr(impl.typeManager, isExpr))
                }
            case ASTKind.AS_EXPR =>
                if (let Some(asExpr) <- (expr as AsExpr)) {
                    SynthesizeTypeNode(ctx, asExpr.asType)
                    if (let Some(leftExpr2) <- asExpr.leftExpr) {
                        let _ = Synthesize(ctx, leftExpr2)
                    }
                    return FinishSynthesize(ctx, asExpr, SynAsExpr(impl.typeManager, asExpr,
                        LookupCoreEnumDecl(ctx, "Option"), diag: impl.diag))
                }
            case ASTKind.OPTIONAL_CHAIN_EXPR =>
                if (let Some(optionalChain) <- (expr as OptionalChainExpr)) {
                    return FinishSynthesize(ctx, optionalChain,
                        SynOptionalChainExpr(CheckerContext(ctx, pos), optionalChain))
                }
            case ASTKind.ARRAY_EXPR =>
                if (let Some(arrayExpr) <- (expr as ArrayExpr)) {
                    SynthesizeTypeNode(ctx, arrayExpr.typeNode)
                    if (arrayExpr.isValueArray) {
                        return FinishSynthesize(ctx, arrayExpr, SynVArrayExpr(impl.typeManager, arrayExpr,
                            checker: Some({ target: Ty, arg: FuncArg => CheckCallArgFromContext(ctx, target, arg) }),
                            diag: impl.diag))
                    }
                    return FinishSynthesize(ctx, arrayExpr, SynArrayExpr(impl.typeManager, arrayExpr,
                        impl.importManager.getOrThrow(),
                        { targetTy: Ty, arg: FuncArg => CheckCallArgFromContext(ctx, targetTy, arg) },
                        { typeNode: Type => SynthesizeNode(ctx, SynPos.NONE, typeNode) },
                        { arg: FuncArg => SynthesizeFuncArg(ctx, arg) },
                        { fd: FuncDecl => Ty.IsTyCorrect(SynthesizeDecl(ctx, fd)) }, impl.diag.getOrThrow()))
                }
            case ASTKind.POINTER_EXPR =>
                if (let Some(pointerExpr) <- (expr as PointerExpr)) {
                    return FinishSynthesize(ctx, pointerExpr, SynPointerExpr(impl.typeManager, pointerExpr,
                        typeSynthesizer: Some({ typeNode: Type => SynthesizeNode(ctx, SynPos.NONE, typeNode) }),
                        argSynthesizer: Some({ arg: FuncArg => SynthesizeFuncArg(ctx, arg) }), diag: impl.diag))
                }
            case ASTKind.LIT_CONST_EXPR =>
                if (let Some(lit) <- (expr as LitConstExpr)) {
                    var stringTy: Option<Ty> = None
                    if (let Some(manager) <- impl.importManager) {
                        if (let Some(stringDecl) <- manager.GetCoreDecl<Decl>("String")) {
                            stringTy = stringDecl.GetTy()
                        }
                    }
                    var toStringTy: Option<Ty> = None
                    if (let Some(manager2) <- impl.importManager) {
                        if (let Some(toStringDecl) <- manager2.GetCoreDecl<Decl>("ToString")) {
                            toStringTy = toStringDecl.GetTy()
                        }
                    }
                    return FinishSynthesize(ctx, lit,
                        SynLitConstExpr(lit, stringTy: stringTy, toStringTy: toStringTy,
                            typeManager: Some(impl.typeManager), ctx: Some(ctx),
                            synthesizer: Some({ block: Block => Synthesize(ctx, SynPos.EXPR_ARG, block) }),
                            checker: Some({ targetTy: Ty, partExpr: Expr => Check(ctx, targetTy, partExpr) }),
                            diag: impl.diag))
                }
            case ASTKind.TUPLE_LIT =>
                if (let Some(tupleLit) <- (expr as TupleLit)) {
                    for (child in tupleLit.children) {
                        if (!Ty.IsTyCorrect(child.GetTy())) {
                            let _ = Synthesize(ctx, SynPos.EXPR_ARG, child)
                        }
                    }
                    return FinishSynthesize(ctx, tupleLit, SynTupleLit(impl.typeManager, tupleLit))
                }
            case ASTKind.RANGE_EXPR =>
                if (let Some(rangeExpr) <- (expr as RangeExpr)) {
                    return FinishSynthesize(ctx, rangeExpr, SynRangeExpr(ctx, rangeExpr))
                }
            case ASTKind.ARRAY_LIT =>
                if (let Some(arrayLit) <- (expr as ArrayLit)) {
                    var arrayStruct: Option<StructDecl> = None
                    if (let Some(manager4) <- impl.importManager) {
                        arrayStruct = manager4.GetCoreDecl<StructDecl>("Array")
                    }
                    let arrayTy = SynArrayLit(impl.typeManager, arrayLit, arrayStruct,
                        synthesizer: Some({ child: Expr => Synthesize(ctx, SynPos.EXPR_ARG, child) }), diag: impl.diag)
                    return FinishSynthesize(ctx, arrayLit, arrayTy)
                }
            case ASTKind.SPAWN_EXPR =>
                if (let Some(spawnExpr) <- (expr as SpawnExpr)) {
                    return SynthesizeSpawnExpr(ctx, spawnExpr)
                }
            case _ => ()
        }
        // An open NameReferenceExpr can be constructed with a different kind.
        if (let Some(nameRef) <- (expr as NameReferenceExpr)) {
            return FinishSynthesize(ctx, nameRef, SynthesizeNameReference(ctx, nameRef))
        }
        CJC_ABORT()
        return FinishSynthesize(ctx, expr, expr.GetTy().getOrThrow())
    }

    internal func Check(ctx: ASTContext, target: Ty, expr: Expr, clearInferredCallTypes!: Bool = true): Bool {
        let _ = clearInferredCallTypes
        if (!Ty.IsTyCorrect(target)) {
            expr.SetTy(TypeManager.GetInvalidTy())
            typeCheckExprClearTargetType(ctx, expr)
            return false
        }
        typeCheckExprPutTargetType(ctx, expr, target)
        if (expr.TestAttr(Attribute.IS_BROKEN)) {
            expr.SetTy(TypeManager.GetInvalidTy())
            typeCheckExprClearTargetType(ctx, expr)
            return false
        }
        if (target.HasQuestTy() && !IsQuestableNode(expr)) {
            return false
        }
        GetTypeCheckCache(ctx, expr).lastKey = GetCacheKeyForChk(ctx, expr, target)
        let realTarget = impl.typeManager.TryGreedySubst(target)
        if (realTarget.IsPlaceholder() && !AcceptPlaceholderTarget(expr)) {
            let placeholder = (realTarget as GenericsTy).getOrThrow()
            let upperBounds = impl.typeManager.constraints.GetOrCreate(placeholder).ubs
            var lub: Option<Ty> = None
            if (!upperBounds.IsEmpty()) {
                let ignoredTyVars = TySet()
                for (unsolvedTyVar in impl.typeManager.GetUnsolvedTyVars()) {
                    ignoredTyVars.Add(unsolvedTyVar)
                }
                if (let ErrOrTy.TY(metTy) <- MeetAsVisibleTy(impl.typeManager, upperBounds,
                    ignoredTyVars: ignoredTyVars)) {
                    lub = Some(metTy)
                }
            }
            let checkRet = if (let Some(upperBound) <- lub) {
                Check(ctx, upperBound, expr) && impl.typeManager.IsSubtype(expr.GetTy().getOrThrow(), realTarget)
            } else {
                let _ = Synthesize(ctx, SynPos.NONE, expr)
                let _ = ReplaceIdealTy(impl.typeManager, expr, diag: impl.diag)
                impl.typeManager.IsSubtype(expr.GetTy().getOrThrow(), realTarget)
            }
            return FinishCheck(ctx, expr, checkRet)
        }
        match (expr.astKind) {
            case ASTKind.LAMBDA_EXPR =>
                if (let Some(lambda) <- (expr as LambdaExpr)) {
                    return FinishCheck(ctx, lambda, ChkLamExpr(ctx, realTarget, lambda))
                }
            case ASTKind.BLOCK =>
                if (let Some(block) <- (expr as Block)) {
                    MarkUnsafeBlockChildren(block)
                    let ok = ChkBlock(ctx, realTarget, block)
                    typeCheckExprClearTargetType(ctx, expr)
                    return ok
                }
            case ASTKind.REF_EXPR | ASTKind.MEMBER_ACCESS =>
                if (let Some(nameRef) <- (expr as NameReferenceExpr)) {
                    return CheckNameReferenceExpr(ctx, realTarget, nameRef)
                }
            case ASTKind.SUBSCRIPT_EXPR =>
                if (let Some(subscript) <- (expr as SubscriptExpr)) {
                    return FinishCheck(ctx, subscript, ChkSubscriptExpr(impl.typeManager, ctx, Some(realTarget), subscript,
                        { subscriptPos: SynPos, child: Expr => Synthesize(ctx, subscriptPos, child) },
                        { subscriptTarget: Ty, child2: Expr => Check(ctx, subscriptTarget, child2) },
                        impl.diag.getOrThrow()))
                }
            case ASTKind.ASSIGN_EXPR =>
                if (let Some(assign) <- (expr as AssignExpr)) {
                    return FinishCheck(ctx, assign, ChkAssignExpr(ctx, realTarget, assign))
                }
            case ASTKind.CALL_EXPR =>
                if (let Some(callExpr) <- (expr as CallExpr)) {
                    typeCheckExprPutTargetType(ctx, callExpr, realTarget)
                    let ok = ChkCallExpr(ctx, Some(realTarget), callExpr)
                    return FinishCheck(ctx, callExpr, ok)
                }
            case ASTKind.TRAIL_CLOSURE_EXPR =>
                if (let Some(trailingClosure) <- (expr as TrailingClosureExpr)) {
                    return FinishCheck(ctx, trailingClosure, ChkTrailingClosureExpr(ctx, realTarget, trailingClosure))
                }
            case ASTKind.IF_EXPR =>
                if (let Some(ifExpr) <- (expr as IfExpr)) {
                    return FinishCheck(ctx, ifExpr, ChkIfExpr(ctx, realTarget, ifExpr))
                }
            case ASTKind.MATCH_EXPR =>
                if (let Some(matchExpr) <- (expr as MatchExpr)) {
                    if (let None <- matchExpr.selector) {
                        let matchOk = this.ChkMatchExpr(ctx, realTarget, matchExpr)
                        if (matchOk) {
                            ctx.SkipSynForCorrectTy(matchExpr)
                        }
                        typeCheckExprClearTargetType(ctx, matchExpr)
                        return matchOk
                    }
                    let matchOk = this.ChkMatchExpr(ctx, realTarget, matchExpr)
                    if (matchOk) {
                        ctx.SkipSynForCorrectTy(matchExpr)
                    }
                    typeCheckExprClearTargetType(ctx, matchExpr)
                    return matchOk
                }
            case ASTKind.PAREN_EXPR =>
                if (let Some(parenExpr) <- (expr as ParenExpr)) {
                    return FinishCheck(ctx, parenExpr, ChkParenExpr(impl.typeManager, realTarget, parenExpr,
                        checker: Some({ targetTy: Ty, innerExpr: Expr => Check(ctx, targetTy, innerExpr) })))
                }
            case ASTKind.JUMP_EXPR =>
                if (let Some(jumpExpr) <- (expr as JumpExpr)) {
                    return FinishCheck(ctx, jumpExpr, ChkLoopControlExpr(ctx, jumpExpr))
                }
            case ASTKind.FOR_IN_EXPR =>
                if (let Some(forInExpr) <- (expr as ForInExpr)) {
                    return FinishCheck(ctx, forInExpr, ChkForInExpr(ctx, realTarget, forInExpr))
                }
            case ASTKind.WHILE_EXPR =>
                if (let Some(whileExpr) <- (expr as WhileExpr)) {
                    return FinishCheck(ctx, whileExpr, ChkWhileExpr(ctx, realTarget, whileExpr))
                }
            case ASTKind.DO_WHILE_EXPR =>
                if (let Some(doWhileExpr) <- (expr as DoWhileExpr)) {
                    return FinishCheck(ctx, doWhileExpr, ChkDoWhileExpr(ctx, realTarget, doWhileExpr))
                }
            case ASTKind.RANGE_EXPR =>
                if (let Some(rangeExpr) <- (expr as RangeExpr)) {
                    return FinishCheck(ctx, rangeExpr, ChkRangeExpr(ctx, realTarget, rangeExpr))
                }
            case ASTKind.LIT_CONST_EXPR =>
                if (let Some(lit) <- (expr as LitConstExpr)) {
                    var stringTy: Option<Ty> = None
                    var toStringTy: Option<Ty> = None
                    if (isStringLiteral(lit)) {
                        if (let Some(manager2) <- impl.importManager) {
                            if (let Some(stringDecl) <- manager2.GetCoreDecl<Decl>("String")) {
                                stringTy = stringDecl.GetTy()
                            }
                        }
                        if (let Some(manager3) <- impl.importManager) {
                            if (let Some(toStringDecl) <- manager3.GetCoreDecl<Decl>("ToString")) {
                                toStringTy = toStringDecl.GetTy()
                            }
                        }
                    }
                    let chkRet = ChkLitConstExpr(impl.typeManager, realTarget, lit, stringTy: stringTy,
                        toStringTy: toStringTy, ctx: Some(ctx),
                        synthesizer: Some({ block: Block => Synthesize(ctx, SynPos.EXPR_ARG, block) }),
                        checker: Some({ targetTy: Ty, partExpr: Expr => Check(ctx, targetTy, partExpr) }),
                        diag: impl.diag)
                    InitializeLitConstValue(lit)
                    return FinishCheck(ctx, lit, chkRet)
                }
            case ASTKind.ARRAY_LIT =>
                if (let Some(arrayLit) <- (expr as ArrayLit)) {
                    return FinishCheck(ctx, arrayLit, ChkArrayLit(ctx, realTarget, arrayLit))
                }
            case ASTKind.TUPLE_LIT =>
                if (let Some(tupleLit) <- (expr as TupleLit)) {
                    return FinishCheck(ctx, tupleLit, CheckTupleLit(ctx, realTarget, tupleLit))
                }
            case ASTKind.BINARY_EXPR =>
                if (let Some(binaryExpr) <- (expr as BinaryExpr)) {
                    return FinishCheck(ctx, binaryExpr, CheckBinaryExpr(ctx, realTarget, binaryExpr))
                }
            case ASTKind.QUOTE_EXPR =>
                if (let Some(quoteExpr) <- (expr as QuoteExpr)) {
                    return FinishCheck(ctx, quoteExpr, this.ChkQuoteExpr(ctx, realTarget, quoteExpr))
                }
            case ASTKind.INC_OR_DEC_EXPR =>
                if (let Some(incOrDec) <- (expr as IncOrDecExpr)) {
                    return FinishCheck(ctx, incOrDec, ChkIncOrDecExpr(impl.typeManager, realTarget, incOrDec,
                        { leftValue: Expr => Synthesize(ctx, SynPos.LEFT_VALUE, leftValue) },
                        { desugar: Expr => Synthesize(ctx, SynPos.UNUSED, desugar) },
                        diag: impl.diag))
                }
            case ASTKind.UNARY_EXPR =>
                if (let Some(unaryExpr) <- (expr as UnaryExpr)) {
                    return FinishCheck(ctx, unaryExpr, ChkUnaryExpr(ctx, realTarget, unaryExpr))
                }
            case ASTKind.RETURN_EXPR =>
                if (let Some(returnExpr) <- (expr as ReturnExpr)) {
                    return FinishCheck(ctx, returnExpr, Ty.IsTyCorrect(SynthesizeReturnExpr(ctx, returnExpr)))
                }
            case ASTKind.EXCLAVE_EXPR =>
                if (let Some(ex) <- (expr as ExclaveExpr)) {
                    return FinishCheck(ctx, ex, Ty.IsTyCorrect(SynthesizeExclaveExpr(ctx, ex)))
                }
            case ASTKind.INLINE_ASM_EXPR =>
                if (let Some(asmExpr) <- (expr as InlineAsmExpr)) {
                    let asmTy = SynthesizeInlineAsmExpr(ctx, asmExpr)
                    return FinishCheck(ctx, asmExpr, Ty.IsTyCorrect(asmTy) &&
                        impl.typeManager.IsSubtype(asmTy, realTarget))
                }
            case ASTKind.THROW_EXPR =>
                if (let Some(throwExpr) <- (expr as ThrowExpr)) {
                    let throwTy = SynthesizeThrowExpr(ctx, throwExpr)
                    return FinishCheck(ctx, throwExpr, Ty.IsTyCorrect(throwTy) &&
                        impl.typeManager.IsSubtype(throwTy, realTarget))
                }
            case ASTKind.TRY_EXPR =>
                if (let Some(tryExpr) <- (expr as TryExpr)) {
                    return FinishCheck(ctx, tryExpr, ChkTryExpr(ctx, realTarget, tryExpr))
                }
            case ASTKind.IF_AVAILABLE_EXPR =>
                if (let Some(ifAvailableExpr) <- (expr as IfAvailableExpr)) {
                    return FinishCheck(ctx, ifAvailableExpr, ChkIfAvailableExpr(ctx, realTarget, ifAvailableExpr))
                }
            case ASTKind.TYPE_CONV_EXPR =>
                if (let Some(typeConv) <- (expr as TypeConvExpr)) {
                    return FinishCheck(ctx, typeConv, ChkTypeConvExpr(ctx, realTarget, typeConv))
                }
            case ASTKind.SYNCHRONIZED_EXPR =>
                if (let Some(syncExpr) <- (expr as SynchronizedExpr)) {
                    var lockTy: Option<Ty> = None
                    if (let Some(manager4) <- impl.importManager) {
                        if (let Some(lockDecl) <- manager4.GetSyncDecl("Lock")) {
                            lockTy = lockDecl.GetTy()
                        }
                    }
                    return FinishCheck(ctx, syncExpr, ChkSyncExpr(impl.typeManager, syncExpr, lockTy: lockTy,
                        targetTy: Some(realTarget), diag: impl.diag,
                        checker: Some({ targetTy2: Ty, mutexExpr: Expr => Check(ctx, targetTy2, mutexExpr) }),
                        synthesizer: Some({ node: Node => SynthesizeNode(ctx, SynPos.EXPR_ARG, node) }),
                        tryChecker: Some({ targetTy3: Ty, tryExpr2: TryExpr => Check(ctx, targetTy3, tryExpr2) })))
                }
            case ASTKind.ARRAY_EXPR =>
                if (let Some(arrayExpr) <- (expr as ArrayExpr)) {
                    SynthesizeTypeNode(ctx, arrayExpr.typeNode)
                    if (arrayExpr.isValueArray) {
                        return FinishCheck(ctx, arrayExpr, ChkVArrayExpr(impl.typeManager, realTarget, arrayExpr,
                            checker: Some({ targetTy: Ty, arg: FuncArg => CheckCallArgFromContext(ctx, targetTy, arg) }),
                            diag: impl.diag))
                    }
                    return FinishCheck(ctx, arrayExpr, ChkArrayExpr(impl.typeManager, realTarget, arrayExpr,
                        impl.importManager.getOrThrow(),
                        { targetTy: Ty, arg: FuncArg => CheckCallArgFromContext(ctx, targetTy, arg) },
                        { typeNode: Type => SynthesizeNode(ctx, SynPos.NONE, typeNode) },
                        { arg: FuncArg => SynthesizeFuncArg(ctx, arg) },
                        { fd: FuncDecl => Ty.IsTyCorrect(SynthesizeDecl(ctx, fd)) }, impl.diag.getOrThrow()))
                }
            case ASTKind.POINTER_EXPR =>
                if (let Some(pointerExpr) <- (expr as PointerExpr)) {
                    return FinishCheck(ctx, pointerExpr, ChkPointerExpr(impl.typeManager, realTarget, pointerExpr,
                        typeChecker: Some({ targetTy: Ty, typeNode: Type =>
                            if (!Ty.IsTyCorrect(targetTy)) {
                                typeNode.SetTy(TypeManager.GetInvalidTy())
                                false
                            } else {
                                typeCheckExprPutTargetType(ctx, typeNode, targetTy)
                                let checkRet = if (typeNode.TestAttr(Attribute.IS_BROKEN)) {
                                    typeNode.SetTy(TypeManager.GetInvalidTy())
                                    false
                                } else if (targetTy.HasQuestTy() && !IsQuestableNode(typeNode)) {
                                    false
                                } else {
                                    let _ = SynthesizeNode(ctx, SynPos.NONE, typeNode)
                                    let _ = ReplaceIdealTy(impl.typeManager, typeNode, diag: impl.diag)
                                    impl.typeManager.IsSubtype(typeNode.GetTy() ?? TypeManager.GetInvalidTy(), targetTy)
                                }
                                typeCheckExprClearTargetType(ctx, typeNode)
                                typeNode.SetTy(impl.typeManager.TryGreedySubst(typeNode.GetTy() ?? TypeManager.GetInvalidTy()))
                                checkRet
                            }
                        }), argSynthesizer: Some({ arg: FuncArg => SynthesizeFuncArg(ctx, arg) }), diag: impl.diag))
                }
            case ASTKind.SPAWN_EXPR =>
                if (let Some(spawnExpr) <- (expr as SpawnExpr)) {
                    return FinishCheck(ctx, spawnExpr, CheckSpawnExprWithTarget(ctx, realTarget, spawnExpr))
                }
            case ASTKind.AS_EXPR =>
                if (let Some(asExpr) <- (expr as AsExpr)) {
                    SynthesizeTypeNode(ctx, asExpr.asType)
                    if (let Some(leftExpr) <- asExpr.leftExpr) {
                        let _ = Synthesize(ctx, leftExpr)
                    }
                    return FinishCheck(ctx, asExpr, ChkAsExpr(impl.typeManager, realTarget, asExpr,
                        LookupCoreEnumDecl(ctx, "Option"), diag: impl.diag))
                }
            case ASTKind.OPTIONAL_CHAIN_EXPR =>
                if (let Some(optionalChain) <- (expr as OptionalChainExpr)) {
                    return FinishCheck(ctx, optionalChain, ChkOptionalChainExpr(ctx, realTarget, optionalChain))
                }
            case _ => ()
        }
        // Preserve checking for name references with a nonstandard kind.
        if (let Some(nameRef) <- (expr as NameReferenceExpr)) {
            return CheckNameReferenceExpr(ctx, realTarget, nameRef)
        }
        let actualTy = Synthesize(ctx, expr)
        let ok = Ty.IsTyCorrect(actualTy) && impl.typeManager.IsSubtype(actualTy, realTarget)
        if (!ok && Ty.IsTyCorrect(actualTy)) {
            if (let Some(diag) <- impl.diag) { DiagMismatchedTypes(diag, expr, realTarget) }
        }
        return FinishCheck(ctx, expr, ok)
    }
}
