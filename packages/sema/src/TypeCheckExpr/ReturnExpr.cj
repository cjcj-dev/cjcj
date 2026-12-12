package cjcj::sema.TypeCheckExpr

import cjcj::ast.*
import cjcj::sema.*

private func invalidReturnExpr(re: ReturnExpr): Ty {
    let invalidTy = TypeManager.GetInvalidTy()
    re.SetTy(invalidTy)
    return invalidTy
}

private func replaceClassThisOutsideClass(re: ReturnExpr, expr: Expr): Unit {
    if (let Some(fb) <- re.refFuncBody) {
        if (let Some(parent) <- fb.parentClassLike) {
            if (let Some(_) <- (parent as ClassDecl)) {
                return
            }
        }
    }
    if (let Some(exprTy) <- expr.GetTy()) {
        if (let Some(classThisTy) <- (exprTy as ClassThisTy)) {
            if (let Some(classDecl) <- classThisTy.decl) {
                if (let Some(classTy) <- classDecl.GetTy()) {
                    expr.SetTy(classTy)
                }
            }
        }
    }
}

private func checkReturnValue(typeManager: TypeManager, targetTy: Ty, expr: Expr): Bool {
    if (let Some(exprTy) <- expr.GetTy()) {
        if (exprTy.HasInvalidTy()) {
            return false
        }
        var actualTy = exprTy
        if (exprTy.IsIdeal()) {
            actualTy = typeManager.ReplaceIdealTy(exprTy)
            expr.SetTy(actualTy)
        }
        // C++ Check(ctx, retTy, expr) => actual <: target (ReturnExpr.cpp)
        return typeManager.IsSubtype(actualTy, targetTy)
    }
    return false
}

private func synthesizeReturnValue(typeManager: TypeManager, expr: Expr): Bool {
    if (let Some(exprTy) <- expr.GetTy()) {
        if (exprTy.HasInvalidTy()) {
            return false
        }
        if (exprTy.IsIdeal()) {
            expr.SetTy(typeManager.ReplaceIdealTy(exprTy))
        }
        return true
    }
    return false
}

public func SynReturnExpr(typeManager: TypeManager, re: ReturnExpr): Ty {
    if (let Some(fb) <- re.refFuncBody) {
        if (let Some(retTypeNode) <- fb.retType) {
            if (let Some(innerExpr) <- re.expr) {
                let _ = invalidReturnExpr(re)
                var isWellTyped = false
                if (let Some(retTy) <- retTypeNode.GetTy()) {
                    if (!retTy.HasInvalidTy() && !retTy.IsQuest()) {
                        let targetTy = if (let Some(funcDecl) <- fb.funcDecl) {
                            if (IsInstanceConstructor(funcDecl)) {
                                TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
                            } else {
                                retTy
                            }
                        } else {
                            retTy
                        }
                        isWellTyped = checkReturnValue(typeManager, targetTy, innerExpr)
                    } else {
                        isWellTyped = synthesizeReturnValue(typeManager, innerExpr)
                    }
                } else {
                    isWellTyped = synthesizeReturnValue(typeManager, innerExpr)
                }
                replaceClassThisOutsideClass(re, innerExpr)
                if (!isWellTyped) {
                    return invalidReturnExpr(re)
                }
                let nothingTy = TypeManager.GetNothingTy()
                re.SetTy(nothingTy)
                return nothingTy
            }
        }
    }
    return invalidReturnExpr(re)
}

public func ChkReturnExpr(typeManager: TypeManager, re: ReturnExpr): Bool {
    return !SynReturnExpr(typeManager, re).HasInvalidTy()
}

extend TypeChecker {
    private func replaceReturnClassThisOutsideClass(re: ReturnExpr, expr: Expr): Unit {
        if (let Some(fb) <- re.refFuncBody) {
            if (let Some(parent) <- fb.parentClassLike) {
                if (let Some(_) <- (parent as ClassDecl)) {
                    return
                }
            }
        }
        if (let Some(exprTy) <- expr.GetTy()) {
            if (let Some(classThisTy) <- (exprTy as ClassThisTy)) {
                if (let Some(classDecl) <- classThisTy.declPtr) {
                    if (let Some(classTy) <- classDecl.GetTy()) {
                        expr.SetTy(classTy)
                    }
                }
            }
        }
    }

    internal func SynthesizeReturnExpr(ctx: ASTContext, re: ReturnExpr): Ty {
        if (let None <- re.refFuncBody) {
            return TcInvalid(re)
        }
        let fb = re.refFuncBody.getOrThrow()
        if (let None <- fb.retType) {
            return TcInvalid(re)
        }
        if (let None <- re.expr) {
            return TcInvalid(re)
        }
        let innerExpr = re.expr.getOrThrow()
        re.SetTy(TypeManager.GetInvalidTy())
        var isWellTyped = true
        if (let Some(retTy) <- fb.retType.getOrThrow().GetTy()) {
            if (Ty.IsTyCorrect(retTy) && !retTy.IsQuest()) {
                let targetTy = if (let Some(funcDecl) <- fb.funcDecl) {
                    if (IsInstanceConstructor(funcDecl)) {
                        TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
                    } else {
                        retTy
                    }
                } else {
                    retTy
                }
                let slot = fb.retType.getOrThrow()
                SetExpectedResultMode(innerExpr, ExpectedReturnMode(fb, slot))
                isWellTyped = Check(ctx, targetTy, innerExpr) && isWellTyped
                if (isWellTyped) {
                    typeCheckExprPutTargetType(ctx, innerExpr, innerExpr.GetTy() ?? targetTy)
                }
            } else {
                let exprTy = Synthesize(ctx, innerExpr)
                isWellTyped = Ty.IsTyCorrect(exprTy) &&
                    ReplaceIdealTy(impl.typeManager, innerExpr, diag: impl.diag) && isWellTyped
            }
        } else {
            let exprTy2 = Synthesize(ctx, innerExpr)
            isWellTyped = Ty.IsTyCorrect(exprTy2) &&
                ReplaceIdealTy(impl.typeManager, innerExpr, diag: impl.diag) && isWellTyped
        }
        replaceReturnClassThisOutsideClass(re, innerExpr)
        if (!isWellTyped) {
            return TcInvalid(re)
        }
        let nothingTy = TypeManager.GetNothingTy()
        re.SetTy(nothingTy)
        return nothingTy
    }
}
