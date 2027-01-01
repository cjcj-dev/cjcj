package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::sema.*
import cjcj::sema.Desugar.*
import cjcj::utils.CORE_PACKAGE_NAME as UTILS_CORE_PACKAGE_NAME
import cjcj::utils.STD_LIB_OPTION

private func IsCoalescingLeftTyValid(impl: TypeCheckerImpl, ty: Ty): Bool {
    var realTy = ty
    if (ty.IsPlaceholder()) {
        if (let Some(genericTy) <- (ty as GenericsTy)) {
            if (let Some(manager) <- impl.importManager) {
                if (let Some(optionDecl) <- manager.GetCoreDecl<Decl>(STD_LIB_OPTION)) {
                    realTy = if (let Some(optionTy) <- optionDecl.GetTy()) {
                        impl.typeManager.ConstrainByCtor(genericTy, optionTy) ?? TypeManager.GetInvalidTy()
                    } else {
                        TypeManager.GetInvalidTy()
                    }
                } else {
                    realTy = TypeManager.GetInvalidTy()
                }
            } else {
                realTy = TypeManager.GetInvalidTy()
            }
        }
    }
    if (!Ty.IsTyCorrect(realTy) || !realTy.IsEnum()) {
        return false
    }
    let enumTy = match (realTy as EnumTy) {
        case Some(value) => value
        case None => return false
    }
    let enumDecl = match (enumTy.declPtr) {
        case Some(value) => value
        case None => return false
    }
    if (enumDecl.fullPackageName != UTILS_CORE_PACKAGE_NAME || enumTy.typeArgs.size != 1) {
        return false
    } else if (enumDecl.identifier == STD_LIB_OPTION) {
        return true
    }
    return false
}

internal func SynCoalescingExpr(impl: TypeCheckerImpl, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None): Ty {
    let typeManager = impl.typeManager
    if (let Some(leftExpr) <- be.leftExpr) {
        let leftTy = SynBinaryOperand(typeManager, leftExpr, synthesizer)
        if (!Ty.IsTyCorrect(leftTy)) {
            return BinaryInvalid(be)
        }
        var concreteLeftTy = TcReplaceIdeal(typeManager, leftExpr)
        if (!IsCoalescingLeftTyValid(impl, concreteLeftTy)) {
            let invalidTy = BinaryInvalid(be)
            if (!CanSkipDiag(leftExpr)) {
                if (let Some(diagValue) <- impl.diag) {
                    DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_invalid_coalescing, leftExpr).Emit()
                }
            }
            return invalidTy
        }
        concreteLeftTy = typeManager.TryGreedySubst(concreteLeftTy)
        leftExpr.SetTy(concreteLeftTy)
        if (concreteLeftTy.typeArgs.size != 1) {
            return BinaryInvalid(be)
        }
        let unboxedTy = concreteLeftTy.typeArgs[0]
        if (let Some(rightExpr) <- be.rightExpr) {
            if (ChkBinaryOperand(typeManager, unboxedTy, rightExpr, ctx, checker)) {
                be.SetTy(unboxedTy)
                return unboxedTy
            }
            if (let Some(diagValue) <- impl.diag) {
                DiagMismatchedTypes(diagValue, rightExpr, unboxedTy)
            }
        }
    }
    return BinaryInvalid(be)
}

internal func ChkCoalescingExpr(impl: TypeCheckerImpl, target: Ty, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None): Bool {
    let typeManager = impl.typeManager
    if (let Some(leftExpr) <- be.leftExpr) {
        let leftTy = SynBinaryOperand(typeManager, leftExpr, synthesizer)
        if (!Ty.IsTyCorrect(leftTy)) {
            let _ = BinaryInvalid(be)
            return false
        }
        var concreteLeftTy = TcReplaceIdeal(typeManager, leftExpr)
        if (!IsCoalescingLeftTyValid(impl, concreteLeftTy)) {
            let _ = BinaryInvalid(be)
            if (!CanSkipDiag(leftExpr)) {
                if (let Some(diagValue) <- impl.diag) {
                    DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_invalid_coalescing, leftExpr).Emit()
                }
            }
            return false
        }
        concreteLeftTy = typeManager.TryGreedySubst(concreteLeftTy)
        leftExpr.SetTy(concreteLeftTy)
        if (concreteLeftTy.typeArgs.size != 1) {
            let _ = BinaryInvalid(be)
            return false
        }
        let unboxedTy = concreteLeftTy.typeArgs[0]
        // C++ ChkCoalescingExpr (BinaryExpr.cpp:1187): IsSubtype(leftTy->typeArgs[0], tgtTy)
        // leaf=unboxed, root=target — allows Option-box of the unwrapped type.
        if (!typeManager.IsSubtype(unboxedTy, target)) {
            let _ = BinaryInvalid(be)
            if (Ty.IsTyCorrect(unboxedTy)) {
                if (let Some(diagValue) <- impl.diag) {
                    DiagMismatchedTypesWithFoundTy(diagValue, leftExpr, target, unboxedTy)
                }
            }
            return false
        }
        if (let Some(rightExpr) <- be.rightExpr) {
            if (ChkBinaryOperand(typeManager, target, rightExpr, ctx, checker)) {
                be.SetTy(target)
                return true
            }
            if (let Some(diagValue2) <- impl.diag) {
                DiagMismatchedTypes(diagValue2, rightExpr, target)
            }
        }
    }
    let _ = BinaryInvalid(be)
    return false
}
