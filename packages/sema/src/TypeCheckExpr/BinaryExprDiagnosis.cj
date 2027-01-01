package cjcj::sema.TypeCheckExpr

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::sema.*
import cjcj::sema.Desugar.*

internal func DiagnoseForBinaryExpr(typeManager: TypeManager, be: BinaryExpr,
    synthesizer: Option<BinaryOperandSynthesizer>, diag: Option<BasicDiagnosticEngine>): Unit {
    let pivotStack = ArrayList<BinaryExpr>()
    pivotStack.add(be)
    while (true) {
        let pivot = pivotStack[pivotStack.size - 1]
        if (Ty.IsTyCorrect(pivot.GetTy()) || !pivot.ShouldDiagnose(allowCompilerAdd: true)) {
            return
        }
        let leftExpr = pivot.leftExpr ?? return ()
        let rightExpr = pivot.rightExpr ?? return ()
        if (Ty.IsInitialTy(leftExpr.GetTy())) {
            try (ds = DiagSuppressor(diag)) {
                let _ = SynBinaryOperand(typeManager, leftExpr, synthesizer)
            }
        }
        if (!Ty.IsTyCorrect(leftExpr.GetTy())) {
            if (let Some(newPivot) <- GetChildBinaryExpr(leftExpr)) {
                pivotStack.add(newPivot)
                continue
            }
            if (!Ty.IsTyCorrect(SynBinaryOperand(typeManager, leftExpr, synthesizer))) {
                let _ = SynBinaryOperand(typeManager, rightExpr, synthesizer)
                return
            }
        }
        if (Ty.IsInitialTy(rightExpr.GetTy())) {
            try (ds2 = DiagSuppressor(diag)) {
                let _ = SynBinaryOperand(typeManager, rightExpr, synthesizer)
            }
        }
        if (!Ty.IsTyCorrect(rightExpr.GetTy())) {
            if (let Some(newPivot2) <- GetChildBinaryExpr(rightExpr)) {
                pivotStack.add(newPivot2)
                continue
            }
            if (!Ty.IsTyCorrect(SynBinaryOperand(typeManager, rightExpr, synthesizer))) {
                return
            }
        }
        break
    }
    while (pivotStack.size > 1) {
        let pivot = pivotStack[pivotStack.size - 1]
        pivotStack.remove(at: pivotStack.size - 1)
        if (!Ty.IsTyCorrect(SynBinaryOperand(typeManager, pivot, synthesizer))) {
            return
        }
    }
    let finalPivot = pivotStack[pivotStack.size - 1]
    let finalLeft = finalPivot.leftExpr ?? return ()
    let finalRight = finalPivot.rightExpr ?? return ()
    let _ = SynBinaryOperand(typeManager, finalLeft, synthesizer)
    let _ = SynBinaryOperand(typeManager, finalRight, synthesizer)
    if (ReplaceIdealTy(typeManager, finalLeft, diag: diag) && ReplaceIdealTy(typeManager, finalRight, diag: diag)) {
        if (let Some(diagValue) <- diag) {
            DiagInvalidBinaryExpr(diagValue, finalPivot)
        }
    }
}
