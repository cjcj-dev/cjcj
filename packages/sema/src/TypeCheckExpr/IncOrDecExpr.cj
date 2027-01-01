package cjcj::sema.TypeCheckExpr

import cjcj::ast.*
import cjcj::basic.DiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::sema.*

// The parser checks the outer suffix of ++/--. Its receiver must also satisfy
// the leftAuxExpression grammar used by compound assignment.
private func HasAssignableReceiver(left: Expr): Bool {
    var base = match (left) {
        case member: MemberAccess => member.baseExpr
        case index: SubscriptExpr => index.baseExpr
        case _ => return left is RefExpr
    }
    while (let Some(expr) <- base) {
        base = match (expr) {
            case member: MemberAccess => member.baseExpr
            case index: SubscriptExpr => index.baseExpr
            case call: CallExpr => call.baseFunc
            case optional: OptionalExpr => optional.baseExpr
            case _ => return expr is RefExpr || expr.astKind == ASTKind.PRIMITIVE_TYPE_EXPR
        }
    }
    return false
}

public func SynIncOrDecExpr(ide: IncOrDecExpr, leftSynthesizer: (Expr) -> Ty,
    desugarSynthesizer: (Expr) -> Ty, diag!: Option<BasicDiagnosticEngine> = None): Ty {
    let desugar = ide.desugarExpr ?? return TypeManager.GetInvalidTy()
    let assignExpr = (desugar as AssignExpr) ?? throw NoneValueException("Expected an increment or decrement assignment")
    let leftValue = assignExpr.leftValue.getOrThrow()
    if (!HasAssignableReceiver(leftValue)) {
        if (let Some(diagValue) <- diag) {
            let action = if (ide.op == TokenKind.INCR) { "increment" } else { "decrement" }
            DiagnoseRefactor(diagValue, DiagKindRefactor.sema_diag_report_error_message, leftValue,
                arguments: ["cannot " + action + " a non-assignable expression"]).Emit()
        }
        ide.SetTy(TypeManager.GetInvalidTy())
        return TypeManager.GetInvalidTy()
    }
    let leftTy = leftSynthesizer(leftValue)
    if (!Ty.IsTyCorrect(leftTy)) {
        ide.SetTy(TypeManager.GetInvalidTy())
    } else if (!leftTy.IsInteger()) {
        if (let Some(diagValue) <- diag) {
            DiagMismatchedTypesWithFoundTy(diagValue, leftValue, "integer type", leftTy.String(),
                note: "the base of increment or decrement expressions should be of integer type")
        }
        ide.SetTy(TypeManager.GetInvalidTy())
    } else {
        if (leftValue.astKind == ASTKind.SUBSCRIPT_EXPR && let Some(_) <- leftValue.desugarExpr &&
            let Some(subscript) <- (leftValue as SubscriptExpr)) {
            RecoverToSubscriptExpr(subscript)
        }
        ide.SetTy(desugarSynthesizer(desugar))
    }
    return ide.GetTy() ?? TypeManager.GetInvalidTy()
}

public func ChkIncOrDecExpr(typeManager: TypeManager, target: Ty, ide: IncOrDecExpr,
    leftSynthesizer: (Expr) -> Ty, desugarSynthesizer: (Expr) -> Ty,
    diag!: Option<BasicDiagnosticEngine> = None): Bool {
    let actualTy = SynIncOrDecExpr(ide, leftSynthesizer, desugarSynthesizer, diag: diag)
    if (!Ty.IsTyCorrect(actualTy)) {
        return false
    }
    if (typeManager.IsSubtype(actualTy, target)) {
        return true
    }
    if (let Some(diagValue) <- diag) {
        DiagMismatchedTypesWithFoundTy(diagValue, ide, target, actualTy,
            note: "the type of an assignment expression is always 'Unit'")
    }
    ide.SetTy(TypeManager.GetInvalidTy())
    return false
}
