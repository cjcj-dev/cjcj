package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::sema.*
import cjcj::sema.Desugar.*

internal func IsFlowOperator(op: TokenKind): Bool {
    return op == TokenKind.PIPELINE || op == TokenKind.COMPOSITION
}

private func FuncDeclHasNamedParam(fd: FuncDecl): Bool {
    if (let Some(body) <- fd.funcBody) {
        if (!body.paramLists.isEmpty()) {
            for (param in body.paramLists[0].params) {
                if (param.isNamedParam) {
                    return true
                }
            }
        }
    }
    return false
}

private func RefExprTargetIsFuncDeclAndHasNamedParam(re: RefExpr): Bool {
    if (let Some(target) <- re.ref.target) {
        if (let Some(funcDecl) <- (target as FuncDecl)) {
            return FuncDeclHasNamedParam(funcDecl)
        }
    }
    return false
}

private func CheckFlowOperandsHaveNamedParam(callExpr: CallExpr, diag: Option<BasicDiagnosticEngine>): Bool {
    for (arg in callExpr.args) {
        if (let Some(argExpr) <- arg.expr) {
            if (let Some(refExpr) <- (argExpr as RefExpr)) {
                if (RefExprTargetIsFuncDeclAndHasNamedParam(refExpr)) {
                    if (let Some(diagValue) <- diag) {
                        DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_fail_flow_expr_operand_has_named_param, argExpr).Emit()
                    }
                    return true
                }
            }
        }
    }
    return false
}

internal func SynFlowExpr(typeManager: TypeManager, ctx: ASTContext, be: BinaryExpr,
    synthesizer: BinaryOperandSynthesizer, diag: Option<BasicDiagnosticEngine>): (Bool, Ty) {
    if (let Some(existingTy) <- be.GetTy()) {
        if (Ty.IsTyCorrect(existingTy)) {
            return (true, existingTy)
        }
    }
    if ((let None <- be.leftExpr) || (let None <- be.rightExpr)) {
        return (true, TypeManager.GetInvalidTy())
    }
    let leftExpr = be.leftExpr.getOrThrow()
    let rightExpr = be.rightExpr.getOrThrow()
    rightExpr.isInFlowExpr = true
    try (cs = typeManager.constraints.CommitScope()) {
        try (ds = DiagSuppressor(diag)) {
            let _ = synthesizer(leftExpr)
            let _ = synthesizer(rightExpr)
            if (ds.HasError()) {
                if (be.op == TokenKind.COMPOSITION) {
                    let invalidTy = BinaryInvalid(be)
                    ds.ReportDiag()
                    return (true, invalidTy)
                }
                leftExpr.Clear()
                rightExpr.Clear()
                typeManager.constraints.Reset()
            }
        }
        // C++ src/Sema/TypeCheckExpr/BinaryExpr.cpp:1093-1108 TypeCheckerImpl::ChkFlowExpr.
        let isThisExpr = { exp: Expr =>
            if (let Some(refExpr) <- (exp as RefExpr)) {
                if (refExpr.isAlone && refExpr.isThis) {
                    if (let Some(diagValue) <- diag) {
                        DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_flow_expressions_use_this_or_super, refExpr, arguments: [refExpr.ref.identifier.Val()]).Emit()
                    }
                    return false
                }
            }
            return true
        }
        if ((be.op == TokenKind.COMPOSITION && !isThisExpr(leftExpr)) || !isThisExpr(rightExpr)) {
            return (true, BinaryInvalid(be))
        }
        DesugarFlowExpr(ctx, be)
        if (let Some(desugar) <- be.desugarExpr) {
            var desugarTy: Option<Ty> = None
            try (ds = DiagSuppressor(diag)) {
                let synthesizedTy = synthesizer(desugar)
                if (Ty.IsTyCorrect(synthesizedTy)) {
                    ds.ReportDiag()
                    desugarTy = Some(synthesizedTy)
                } else {
                    let _ = ds.GetSuppressedDiag()
                    RecoverToBinaryExpr(be)
                    let invalidTy = BinaryInvalid(be)
                    DiagnoseForBinaryExpr(typeManager, be, Some(synthesizer), diag)
                    ds.ReportDiag()
                    return (true, invalidTy)
                }
            }
            if (let Some(callExpr) <- (desugar as CallExpr)) {
                if (CheckFlowOperandsHaveNamedParam(callExpr, diag)) {
                    RecoverToBinaryExpr(be)
                    return (true, BinaryInvalid(be))
                }
            }
            PropagateBinaryDesugarTarget(be, desugar)
            be.SetTy(desugarTy.getOrThrow())
            return (true, desugarTy.getOrThrow())
        }
    }
    return (false, TypeManager.GetInvalidTy())
}

internal func SynFlowExpr(typeManager: TypeManager, ctx: ASTContext, be: BinaryExpr,
    synthesizer!: Option<BinaryOperandSynthesizer> = None,
    diag!: Option<BasicDiagnosticEngine> = None): Ty {
    let syn = synthesizer ?? return BinaryInvalid(be)
    let desugarResult = SynFlowExpr(typeManager, ctx, be, syn, diag)
    if (desugarResult[0]) {
        return desugarResult[1]
    }
    let _ = BinaryInvalid(be)
    DiagnoseForBinaryExpr(typeManager, be, synthesizer, diag)
    return TypeManager.GetInvalidTy()
}

internal func ChkFlowExpr(typeManager: TypeManager, ctx: ASTContext, target: Ty, be: BinaryExpr,
    synthesizer: BinaryOperandSynthesizer, checker: BinaryOperandChecker,
    diag: Option<BasicDiagnosticEngine>): Bool {
    if (let Some(existingTy) <- be.GetTy()) {
        if (Ty.IsTyCorrect(existingTy)) {
            return typeManager.CheckTypeCompatibility(existingTy, target) != TypeCompatibility.INCOMPATIBLE
        }
    }
    if ((let None <- be.leftExpr) || (let None <- be.rightExpr)) {
        return false
    }
    let leftExpr = be.leftExpr.getOrThrow()
    let rightExpr = be.rightExpr.getOrThrow()
    rightExpr.isInFlowExpr = true
    try (cs = typeManager.constraints.CommitScope()) {
        try (ds = DiagSuppressor(diag)) {
            let _ = synthesizer(leftExpr)
            let _ = synthesizer(rightExpr)
            if (ds.HasError()) {
                if (be.op == TokenKind.COMPOSITION) {
                    let _ = BinaryInvalid(be)
                    ds.ReportDiag()
                    return false
                }
                leftExpr.Clear()
                rightExpr.Clear()
                typeManager.constraints.Reset()
            }
        }
        // C++ src/Sema/TypeCheckExpr/BinaryExpr.cpp:1093-1108 TypeCheckerImpl::ChkFlowExpr.
        let isThisExpr = { exp: Expr =>
            if (let Some(refExpr) <- (exp as RefExpr)) {
                if (refExpr.isAlone && refExpr.isThis) {
                    if (let Some(diagValue) <- diag) {
                        DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_flow_expressions_use_this_or_super, refExpr, arguments: [refExpr.ref.identifier.Val()]).Emit()
                    }
                    return false
                }
            }
            return true
        }
        if ((be.op == TokenKind.COMPOSITION && !isThisExpr(leftExpr)) || !isThisExpr(rightExpr)) {
            let _ = BinaryInvalid(be)
            return false
        }
        DesugarFlowExpr(ctx, be)
        let desugar = be.desugarExpr.getOrThrow()
        try (ds = DiagSuppressor(diag)) {
            if (!checker(target, desugar)) {
                let _ = ds.GetSuppressedDiag()
                RecoverToBinaryExpr(be)
                let _ = BinaryInvalid(be)
                DiagnoseForBinaryExpr(typeManager, be, Some(synthesizer), diag)
                ds.ReportDiag()
                return false
            }
            ds.ReportDiag()
        }
        let callExpr = (desugar as CallExpr).getOrThrow()
        if (CheckFlowOperandsHaveNamedParam(callExpr, diag)) {
            RecoverToBinaryExpr(be)
            let _ = BinaryInvalid(be)
            return false
        }
        PropagateBinaryDesugarTarget(be, desugar)
        be.SetTy(TcTyOrInvalid(desugar))
        return true
    }
    return false
}

extend TypeChecker {
    // C++ src/Sema/TypeCheckExpr/BinaryExpr.cpp:1068-1135 TypeCheckerImpl::ChkFlowExpr.
    internal func ChkFlowExpr(ctx: ASTContext, target: Option<Ty>, be: BinaryExpr): Bool {
        if (let Some(existingTy) <- be.GetTy()) {
            if (Ty.IsTyCorrect(existingTy)) {
                return target.isNone() || impl.typeManager.CheckTypeCompatibility(existingTy,
                    target.getOrThrow()) != TypeCompatibility.INCOMPATIBLE
            }
        }
        let rightExpr = be.rightExpr.getOrThrow()
        let leftExpr = be.leftExpr.getOrThrow()
        rightExpr.isInFlowExpr = true
        try (cs = impl.typeManager.constraints.CommitScope()) {
            try (ds = DiagSuppressor(impl.diag)) {
                let _ = SynthesizeWithNegCache(ctx, SynPos.EXPR_ARG, leftExpr)
                let _ = SynthesizeWithNegCache(ctx, SynPos.EXPR_ARG, rightExpr)
                if (ds.HasError()) {
                    if (be.op == TokenKind.COMPOSITION) {
                        be.SetTy(TypeManager.GetInvalidTy())
                        ds.ReportDiag()
                        return false
                    }
                    leftExpr.Clear()
                    rightExpr.Clear()
                    impl.typeManager.constraints.Reset()
                }
            }
            let isThisExpr = { expr: Expr =>
                if (let Some(refExpr) <- (expr as RefExpr)) {
                    if (refExpr.isAlone && refExpr.isThis) {
                        if (let Some(diag) <- impl.diag) {
                            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_flow_expressions_use_this_or_super, refExpr, arguments: [refExpr.ref.identifier.Val()]).Emit()
                        }
                        return false
                    }
                }
                return true
            }
            if ((be.op == TokenKind.COMPOSITION && !isThisExpr(leftExpr)) || !isThisExpr(rightExpr)) {
                be.SetTy(TypeManager.GetInvalidTy())
                return false
            }
            DesugarFlowExpr(ctx, be)
            let desugar = be.desugarExpr.getOrThrow()
            let callExpr = (desugar as CallExpr).getOrThrow()
            try (ds = DiagSuppressor(impl.diag)) {
                if (!ChkCallExpr(ctx, target, callExpr)) {
                    let _ = ds.GetSuppressedDiag()
                    RecoverToBinaryExpr(be)
                    be.SetTy(TypeManager.GetInvalidTy())
                    DiagnoseForBinaryExpr(impl.typeManager, be,
                        Some({ operand: Expr => SynthesizeWithNegCache(ctx, SynPos.EXPR_ARG, operand) }), impl.diag)
                    ds.ReportDiag()
                    return false
                }
                ds.ReportDiag()
            }
            if (CheckFlowOperandsHaveNamedParam(callExpr, impl.diag)) {
                RecoverToBinaryExpr(be)
                be.SetTy(TypeManager.GetInvalidTy())
                return false
            }
            be.SetTy(desugar.GetTy().getOrThrow())
            return true
        }
        return false
    }

    // C++ src/Sema/TypeCheckExpr/BinaryExpr.cpp:1137-1143 TypeCheckerImpl::SynFlowExpr.
    internal func SynFlowExpr(ctx: ASTContext, be: BinaryExpr): Ty {
        if (!ChkFlowExpr(ctx, None, be)) {
            be.SetTy(TypeManager.GetInvalidTy())
        }
        return be.GetTy().getOrThrow()
    }
}
