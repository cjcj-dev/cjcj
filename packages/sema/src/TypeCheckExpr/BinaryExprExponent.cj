package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::sema.*
import cjcj::sema.Desugar.*

private func ChkExpoExprExponent(typeManager: TypeManager, exponent: Expr, exTys: ArrayList<Ty>,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None, diag!: Option<BasicDiagnosticEngine> = None): Bool {
    var isWellTyped = true
    let pass = ArrayList<Bool>()
    try (cs = typeManager.constraints.CommitScope()) {
        for (ty in exTys) {
            try (ds = DiagSuppressor(diag)) {
                pass.add(ChkBinaryOperand(typeManager, ty, exponent, ctx, checker))
            }
        }
        typeManager.constraints.Reset()
    }

    var answers: Int64 = 0
    for (value in pass) {
        if (value) {
            answers++
        }
    }
    if (answers > 1) {
        if (let Some(diagValue) <- diag) {
            DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_ambiguous_expo_right_operand_type, exponent).Emit()
        }
        isWellTyped = false
    } else if (answers == 1) {
        var idx: Int64 = 0
        while (!pass[idx]) {
            idx++
        }
        let ty = exTys[idx]
        isWellTyped = ChkBinaryOperand(typeManager, ty, exponent, ctx, checker)
    } else {
        isWellTyped = false
        if (CanSkipDiag(exponent)) {
            let _ = SynBinaryOperand(typeManager, exponent, synthesizer)
        } else {
            var tgtTyStr = ""
            if (exTys.size == 1) {
                tgtTyStr = exTys[0].String()
            } else {
                var idx2: Int64 = 0
                while (idx2 < exTys.size - 1) {
                    tgtTyStr += exTys[idx2].String() + "' or '"
                    idx2++
                }
                tgtTyStr += exTys[exTys.size - 1].String()
            }
            if (let Some(diagValue2) <- diag) {
                DiagMismatchedTypesWithFoundTy(diagValue2, exponent, tgtTyStr,
                    Ty.ToString(exponent.GetTy()), note: "the type of the right operand must be " +
                    tgtTyStr + " in this case")
            }
        }
    }
    return isWellTyped
}

func CheckExponentByBaseTy(impl: TypeCheckerImpl, baseTy: Ty, base: Expr, exponent: Expr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None, diag!: Option<BasicDiagnosticEngine> = None): Bool {
    let typeManager = impl.typeManager
    let i64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
    let u64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UINT64)
    let f64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_FLOAT64)
    var isExponentWellTyped = true
    if (baseTy.IsPlaceholder()) {
        let validCombos = ArrayList<(Ty, Ty)>()
        validCombos.add((i64Ty, u64Ty))
        validCombos.add((f64Ty, i64Ty))
        validCombos.add((f64Ty, f64Ty))
        let _ = SynBinaryOperand(typeManager, exponent, synthesizer)
        let _ = TcReplaceIdeal(typeManager, exponent)
        if (!Ty.IsTyCorrect(exponent.GetTy())) {
            isExponentWellTyped = false
        } else {
            match (impl.PickConstaintFromTys(baseTy, exponent.GetTy().getOrThrow(), validCombos, true)) {
                case MatchResult.UNIQUE => ()
                case MatchResult.AMBIGUOUS => isExponentWellTyped = false
                case MatchResult.NONE => isExponentWellTyped = false
            }
        }
    }
    if (isExponentWellTyped && typeManager.IsSubtype(baseTy, i64Ty)) {
        let exponentTys = ArrayList<Ty>()
        exponentTys.add(u64Ty)
        isExponentWellTyped = ChkExpoExprExponent(typeManager, exponent, exponentTys, ctx: ctx,
            synthesizer: synthesizer, checker: checker, diag: diag)
    } else if (isExponentWellTyped && typeManager.IsSubtype(baseTy, f64Ty)) {
        let exponentTys = ArrayList<Ty>()
        exponentTys.add(i64Ty)
        exponentTys.add(f64Ty)
        isExponentWellTyped = ChkExpoExprExponent(typeManager, exponent, exponentTys, ctx: ctx,
            synthesizer: synthesizer, checker: checker, diag: diag)
    } else {
        isExponentWellTyped = false
        if (Ty.IsTyCorrect(baseTy)) {
            if (let Some(diagValue) <- diag) {
                DiagMismatchedTypesWithFoundTy(diagValue, base, "Int64' or 'Float64", baseTy.String(),
                    note: "the type of the left operand of an exponentiation expression must be either 'Int64' or 'Float64'")
            }
        }
        let _ = SynBinaryOperand(typeManager, exponent, synthesizer)
    }
    return isExponentWellTyped
}

internal func SynExpoExpr(impl: TypeCheckerImpl, be: BinaryExpr, ctx: Option<ASTContext>,
    synthesizer: Option<BinaryOperandSynthesizer>, checker: Option<BinaryOperandChecker>,
    diag: Option<BasicDiagnosticEngine>): Ty {
    let typeManager = impl.typeManager
    if ((let None <- be.leftExpr) || (let None <- be.rightExpr)) {
        return BinaryInvalid(be)
    }
    let leftExpr = be.leftExpr.getOrThrow()
    let rightExpr = be.rightExpr.getOrThrow()
    let _ = SynBinaryOperand(typeManager, leftExpr, synthesizer)
    let _ = TcReplaceIdeal(typeManager, leftExpr)
    let baseTy = leftExpr.GetTy() ?? TypeManager.GetInvalidTy()
    let isExponentWellTyped = CheckExponentByBaseTy(impl, baseTy, leftExpr, rightExpr, ctx: ctx,
        synthesizer: synthesizer, checker: checker, diag: diag)
    if (Ty.IsTyCorrect(leftExpr.GetTy()) && isExponentWellTyped) {
        let resultTy = leftExpr.GetTy().getOrThrow()
        be.SetTy(resultTy)
        return resultTy
    }
    return BinaryInvalid(be)
}

private func ChkExpoExprBase(typeManager: TypeManager, be: BinaryExpr, baseTy: Ty,
    ctx!: Option<ASTContext> = None, checker!: Option<BinaryOperandChecker> = None,
    diag!: Option<BasicDiagnosticEngine> = None): Bool {
    if ((let None <- be.leftExpr) || (let None <- be.rightExpr)) {
        return false
    }
    let leftExpr = be.leftExpr.getOrThrow()
    let noteMsg = "the context requires this exponentiation expression to be of type '" + baseTy.String() +
        "'; the type of the left operand must also be '" + baseTy.String() + "' in this case"
    if (!ChkBinaryOperand(typeManager, baseTy, leftExpr, ctx, checker)) {
        if (!CanSkipDiag(leftExpr)) {
            if (let Some(diagValue) <- diag) {
                DiagMismatchedTypes(diagValue, leftExpr, baseTy, note: noteMsg)
            }
        }
        return false
    }
    return true
}

internal func ChkExpoExpr(typeManager: TypeManager, target: Ty, be: BinaryExpr,
    ctx!: Option<ASTContext> = None, synthesizer!: Option<BinaryOperandSynthesizer> = None,
    checker!: Option<BinaryOperandChecker> = None, diag!: Option<BasicDiagnosticEngine> = None): Bool {
    if ((let None <- be.leftExpr) || (let None <- be.rightExpr)) {
        let _ = BinaryInvalid(be)
        return false
    }
    let i64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
    let f64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_FLOAT64)
    let u64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UINT64)
    let rightExpr = be.rightExpr.getOrThrow()
    var isBaseWellTyped = false
    var isExponentWellTyped = false
    let i64Compatible = typeManager.IsSubtype(i64Ty, target)
    let f64Compatible = typeManager.IsSubtype(f64Ty, target)
    var maybeF64 = f64Compatible
    try (cs = typeManager.constraints.CommitScope()) {
        if (i64Compatible) {
            try (ds = DiagSuppressor(diag)) {
                isBaseWellTyped = ChkExpoExprBase(typeManager, be, i64Ty, ctx: ctx, checker: checker, diag: diag)
                let exponentTys = ArrayList<Ty>()
                exponentTys.add(u64Ty)
                isExponentWellTyped = ChkExpoExprExponent(typeManager, rightExpr, exponentTys, ctx: ctx,
                    synthesizer: synthesizer, checker: checker, diag: diag)
                maybeF64 = maybeF64 && !(isBaseWellTyped && isExponentWellTyped)
                if (!maybeF64) {
                    ds.ReportDiag()
                } else {
                    typeManager.constraints.Reset()
                }
            }
        }
        if (maybeF64) {
            isBaseWellTyped = ChkExpoExprBase(typeManager, be, f64Ty, ctx: ctx, checker: checker, diag: diag)
            let exponentTys = ArrayList<Ty>()
            exponentTys.add(i64Ty)
            exponentTys.add(f64Ty)
            isExponentWellTyped = ChkExpoExprExponent(typeManager, rightExpr, exponentTys, ctx: ctx,
                synthesizer: synthesizer, checker: checker, diag: diag)
        }
        if (!i64Compatible && !f64Compatible) {
            if (let Some(diagValue) <- diag) {
                DiagnoseRefactor(diagValue, BasicDiagKindRefactor.sema_incompatible_expo_target_type, be, arguments: [target.String()]).Emit()
            }
        }
        if (isBaseWellTyped && isExponentWellTyped) {
            be.SetTy(be.leftExpr.getOrThrow().GetTy().getOrThrow())
            return true
        }
    }
    let _ = BinaryInvalid(be)
    return false
}
