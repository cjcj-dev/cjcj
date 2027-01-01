package cjcj::sema.TypeCheckExpr

import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::sema.*

private let INOUT_TEMP_VALUE: String = "temporary value"
private let INOUT_IMMUTABLE: String = "is a immutable variable"

extend TypeChecker {
    private func DiagnoseNonCTypeInout(arg: FuncArg, ty: Ty): Unit {
        let diag = impl.diag ?? return ()
        var element = ty
        while (let Some(array) <- (element as VArrayTy) && !array.typeArgs.isEmpty()) {
            element = array.typeArgs[0]
        }
        if (element.IsUnit()) {
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_inout_modify_cstring_or_zerosized,
                arg, "zero-sized type").Emit()
        } else {
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_inout_modify_non_ctype, arg).Emit()
        }
    }

    internal func SynthesizeFuncArg(ctx: ASTContext, arg: FuncArg): Ty {
        if (let Some(expr) <- arg.expr) {
            let _ = Synthesize(ctx, SynPos.EXPR_ARG, expr)
            if (arg.withInout) {
                if (!Ty.IsTyCorrect(expr.GetTy()) || !ChkInoutFuncArg(arg)) {
                    arg.SetTy(TypeManager.GetInvalidTy())
                } else if (!Ty.IsMetCType(expr.GetTy().getOrThrow())) {
                    DiagnoseNonCTypeInout(arg, expr.GetTy().getOrThrow())
                    arg.SetTy(TypeManager.GetInvalidTy())
                } else if (expr.GetTy().getOrThrow().IsCString()) {
                    if (let Some(diagValue2) <- impl.diag) {
                        DiagnoseRefactor(diagValue2,
                            BasicDiagKindRefactor.sema_inout_modify_cstring_or_zerosized,
                            arg, "type 'CString'").Emit()
                    }
                    arg.SetTy(TypeManager.GetInvalidTy())
                } else if (let Some(varrayTy) <- (expr.GetTy().getOrThrow() as VArrayTy)) {
                    arg.SetTy(impl.typeManager.GetPointerTy(varrayTy.typeArgs[0]))
                } else {
                    arg.SetTy(impl.typeManager.GetPointerTy(expr.GetTy().getOrThrow()))
                }
            } else {
                arg.SetTy(expr.GetTy() ?? TypeManager.GetInvalidTy())
            }
        } else {
            arg.SetTy(TypeManager.GetInvalidTy())
        }
        return arg.GetTy() ?? TypeManager.GetInvalidTy()
    }

    internal func CheckCallArgFromContext(ctx: ASTContext, target: Ty, arg: FuncArg): Bool {
        return CheckWithCache(ctx, target, arg)
    }

    // The result of a builtin call argument is final: no later pass re-checks it, unlike overload probing.
    // CheckWithCache restores only the FuncArg, so an argument cleared by a lambda body re-check would keep
    // an untyped subtree.
    internal func CheckBuiltinCallArg(ctx: ASTContext, target: Ty, arg: FuncArg): Bool {
        return CheckWithEffectiveCache(ctx, target, arg, true)
    }

    internal func ChkFuncArg(ctx: ASTContext, target: Ty, arg: FuncArg): Bool {
        if (let None <- arg.expr) {
            arg.SetTy(TypeManager.GetInvalidTy())
            return false
        }
        if (arg.withInout) {
            return ChkFuncArgWithInout(ctx, target, arg)
        }
        let expr = arg.expr.getOrThrow()
        if (!Check(ctx, target, expr)) {
            arg.SetTy(TypeManager.GetInvalidTy())
            return false
        }
        arg.SetTy(expr.GetTy() ?? TypeManager.GetInvalidTy())
        arg.checkedMode = CacheResultMode(ctx, arg)
        return true
    }

    private func ChkFuncArgWithInout(ctx: ASTContext, target: Ty, arg: FuncArg): Bool {
        let expr = arg.expr.getOrThrow()
        var realTarget = target
        var exprTy = expr.GetTy() ?? TypeManager.GetInvalidTy()
        if (!Ty.IsTyCorrect(exprTy)) {
            exprTy = Synthesize(ctx, SynPos.EXPR_ARG, expr)
        }
        let argTy = exprTy as VArrayTy
        let ptrParamTy = target as PointerTy
        let varrParamTy = target as VArrayTy
        if (let Some(argVArray) <- argTy) {
            if (let Some(ptrTy) <- ptrParamTy) {
                if (!ptrTy.typeArgs.isEmpty()) {
                    realTarget = impl.typeManager.GetVArrayTy(ptrTy.typeArgs[0], argVArray.size)
                }
            } else if (let Some(_) <- varrParamTy) {
                realTarget = target
            }
        } else if (let Some(ptrTy2) <- ptrParamTy) {
            if (!ptrTy2.typeArgs.isEmpty()) {
                realTarget = ptrTy2.typeArgs[0]
            }
        }
        if (!Ty.IsTyCorrect(exprTy) || !impl.typeManager.IsSubtype(exprTy, realTarget)) {
            if (Ty.IsTyCorrect(exprTy)) {
                if (let Some(diagValue) <- impl.diag) {
                    DiagMismatchedTypes(diagValue, expr, realTarget)
                }
            }
            arg.SetTy(TypeManager.GetInvalidTy())
            return false
        }
        if (!ChkInoutFuncArg(arg)) {
            arg.SetTy(TypeManager.GetInvalidTy())
            return false
        }
        if (!Ty.IsMetCType(exprTy)) {
            DiagnoseNonCTypeInout(arg, exprTy)
            arg.SetTy(TypeManager.GetInvalidTy())
            return false
        }
        if (exprTy.IsCString()) {
            if (let Some(diagValue) <- impl.diag) {
                DiagnoseRefactor(diagValue,
                    BasicDiagKindRefactor.sema_inout_modify_cstring_or_zerosized,
                    arg, "type 'CString'").Emit()
            }
            arg.SetTy(TypeManager.GetInvalidTy())
            return false
        }
        // An 'inout' argument is passed as an address, so a by-value parameter can never receive it.
        // Only variadic extras are checked against 'CType' itself, and those do accept an address.
        if (ptrParamTy.isNone() && varrParamTy.isNone() && !(target == impl.typeManager.GetCTypeTy())) {
            if (let Some(diagValue) <- impl.diag) {
                DiagMismatchedTypesWithFoundTy(diagValue, arg, target.String(),
                    impl.typeManager.GetPointerTy(exprTy).String())
            }
            arg.SetTy(TypeManager.GetInvalidTy())
            return false
        }
        let pointerArgTy = if (let Some(vArrayTarget) <- (realTarget as VArrayTy)) {
            vArrayTarget.typeArgs[0]
        } else {
            realTarget
        }
        arg.SetTy(impl.typeManager.GetPointerTy(pointerArgTy))
        return true
    }

    private func ChkInoutFuncArg(arg: FuncArg): Bool {
        let expr = arg.expr.getOrThrow()
        match (expr.astKind) {
            case ASTKind.REF_EXPR =>
                return ChkInoutRefExpr((expr as RefExpr).getOrThrow(), isBase: false)
            case ASTKind.MEMBER_ACCESS =>
                return ChkInoutMemberAccess((expr as MemberAccess).getOrThrow())
            case ASTKind.LIT_CONST_EXPR =>
                if (let Some(diagValue) <- impl.diag) {
                    let builder = diagValue.DiagnoseRefactor(BasicDiagKindRefactor.sema_inout_must_be_var_variable,
                        MakeRange(expr.begin, expr.end))
                    builder.AddMainHintArguments("literal")
                    builder.Emit()
                }
                return false
            case _ =>
                if (let Some(diagValue2) <- impl.diag) {
                    let builder2 = diagValue2.DiagnoseRefactor(BasicDiagKindRefactor.sema_inout_must_be_var_variable,
                        MakeRange(expr.begin, expr.end))
                    builder2.AddMainHintArguments(INOUT_TEMP_VALUE)
                    builder2.Emit()
                }
                return false
        }
    }

    private func ChkInoutRefExpr(refExpr: RefExpr, isBase!: Bool = false): Bool {
        let target = GetRealTarget(refExpr.GetTarget())
        let thisOrSuper = refExpr.isThis || refExpr.isSuper
        if (isBase && thisOrSuper) {
            return true
        }
        let targetIsVarOrParam = if (let Some(targetDecl) <- target) {
            targetDecl.astKind == ASTKind.VAR_DECL || targetDecl.astKind == ASTKind.FUNC_PARAM
        } else {
            false
        }
        if (thisOrSuper || !targetIsVarOrParam) {
            if (let Some(diagValue) <- impl.diag) {
                let builder = diagValue.DiagnoseRefactor(BasicDiagKindRefactor.sema_inout_must_be_var_variable,
                    MakeRange(refExpr.begin, refExpr.end))
                builder.AddMainHintArguments("not a variable")
                builder.Emit()
            }
            return false
        }
        let varDecl = (target.getOrThrow() as VarDeclAbstract).getOrThrow()
        if (!varDecl.isVar) {
            if (let Some(diagValue2) <- impl.diag) {
                let builder2 = diagValue2.DiagnoseRefactor(BasicDiagKindRefactor.sema_inout_must_be_var_variable,
                    MakeRange(refExpr.begin, refExpr.end))
                builder2.AddMainHintArguments(INOUT_IMMUTABLE)
                builder2.Emit()
            }
            return false
        }
        if (let Some(outerDecl) <- varDecl.outerDecl) {
            if (outerDecl.IsNominalDecl() && outerDecl.astKind != ASTKind.STRUCT_DECL &&
                !varDecl.TestAttr(Attribute.STATIC)) {
                if (let Some(diagValue3) <- impl.diag) {
                    let builder3 = diagValue3.DiagnoseRefactor(BasicDiagKindRefactor.sema_inout_modify_heap_variable,
                        MakeRange(refExpr.begin, refExpr.end))
                    builder3.Emit()
                }
                return false
            }
        }
        return true
    }

    private func ChkInoutMemberAccess(memberAccess: MemberAccess): Bool {
        if (let Some(desugar) <- memberAccess.desugarExpr) {
            if (desugar.astKind == ASTKind.LIT_CONST_EXPR) {
                if (let Some(diagValue) <- impl.diag) {
                    let builder = diagValue.DiagnoseRefactor(BasicDiagKindRefactor.sema_inout_must_be_var_variable,
                        MakeRange(memberAccess.begin, memberAccess.end))
                    builder.AddMainHintArguments(INOUT_IMMUTABLE)
                    builder.Emit()
                }
                return false
            }
        }
        let target = memberAccess.GetTarget()
        if (let None <- target) {
            return false
        }
        var meetConstraints = true
        if (target.getOrThrow().astKind == ASTKind.VAR_DECL) {
            let varDecl = (target.getOrThrow() as VarDecl).getOrThrow()
            if (!varDecl.isVar) {
                if (let Some(diagValue2) <- impl.diag) {
                    let builder2 = diagValue2.DiagnoseRefactor(BasicDiagKindRefactor.sema_inout_must_be_var_variable,
                        MakeRange(memberAccess.field.Begin(), memberAccess.field.End()))
                    builder2.AddMainHintArguments(INOUT_IMMUTABLE)
                    builder2.Emit()
                }
                meetConstraints = false
            }
            if (varDecl.TestAttr(Attribute.STATIC)) {
                return meetConstraints
            }
        } else {
            if (let Some(diagValue3) <- impl.diag) {
                let builder3 = diagValue3.DiagnoseRefactor(BasicDiagKindRefactor.sema_inout_must_be_var_variable,
                    MakeRange(memberAccess.begin, memberAccess.end))
                if (target.getOrThrow().astKind == ASTKind.FUNC_DECL) {
                    builder3.AddMainHintArguments("function declaration")
                } else {
                    builder3.AddMainHintArguments(INOUT_TEMP_VALUE)
                }
                builder3.Emit()
            }
            meetConstraints = false
        }
        let baseExpr = match (memberAccess.baseExpr) {
            case Some(value) => value
            case None => return false
        }
        if (Ty.IsTyCorrect(baseExpr.GetTy()) && (baseExpr.GetTy().getOrThrow()).IsClassLike()) {
            if (let Some(diagValue4) <- impl.diag) {
                let builder4 = diagValue4.DiagnoseRefactor(BasicDiagKindRefactor.sema_inout_modify_heap_variable,
                    MakeRange(baseExpr.begin, baseExpr.end))
                builder4.Emit()
            }
            return false
        }
        if (let Some(baseRef) <- (baseExpr as RefExpr)) {
            // A package qualifier is not a variable; the accessed member was checked above.
            if (let Some(baseTarget) <- GetRealTarget(baseExpr.GetTarget()) &&
                baseTarget.astKind == ASTKind.PACKAGE_DECL) {
                return meetConstraints
            }
            return ChkInoutRefExpr(baseRef, isBase: true) && meetConstraints
        }
        if (let Some(baseMember) <- (baseExpr as MemberAccess)) {
            if (let Some(beTarget) <- GetRealTarget(baseExpr.GetTarget())) {
                if (beTarget.astKind != ASTKind.PACKAGE_DECL) {
                    return ChkInoutMemberAccess(baseMember) && meetConstraints
                }
            }
            return meetConstraints
        }
        if (let Some(diagValue5) <- impl.diag) {
            let builder5 = diagValue5.DiagnoseRefactor(BasicDiagKindRefactor.sema_inout_must_be_var_variable,
                MakeRange(baseExpr.begin, baseExpr.end))
            builder5.AddMainHintArguments(INOUT_TEMP_VALUE)
            builder5.Emit()
        }
        return false
    }
}
