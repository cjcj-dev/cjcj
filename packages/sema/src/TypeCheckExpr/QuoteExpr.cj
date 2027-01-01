package cjcj::sema.TypeCheckExpr

import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::modules.SemaImportManager
import cjcj::sema.*
import cjcj::utils.AST_PACKAGE_NAME

// A dependency of a desugared expression must be visible in the file containing the expression.
internal func HasExpressionImport(im: SemaImportManager, expr: Expr, packageName: String, names: Array<String>): Bool {
    if (expr.GetFullPackageName() == packageName) { return true }
    let file = expr.curFile ?? return false
    let pkg = file.curPackage ?? return false
    let manager = im.GetCjoManager()
    for (source in pkg.files) {
        for (spec in source.imports where !spec.hidesFromNameLookup && (refEq(file, source) || spec.IsReExport())) {
            if (manager.GetPackageNameByImport(spec) == packageName) { return true }
        }
    }
    let imports = im.GetImportsOfDecl(pkg.fullPackageName)
    let members = manager.GetPackageMembers(packageName)
    for (name in names) {
        let required = members.get(name) ?? continue
        for (member in required) {
            if (let Some(specs) <- imports.get(member)) {
                for (spec in specs where !spec.hidesFromNameLookup) {
                    if (spec.IsReExport() || (spec.curFile.map({ f => refEq(f, file) }) ?? false)) { return true }
                }
            }
            // A qualified package import binds the package, not its re-exported declarations.
            for (spec in file.imports where !spec.hidesFromNameLookup && manager.IsImportPackage(spec)) {
                let imported = im.GetPackage(manager.GetPackageNameByImport(spec)) ?? continue
                if (im.GetPackageMembersByName(imported, name).contains(member)) { return true }
            }
        }
    }
    return false
}

private func ChkIfImportLibAST(diag: BasicDiagnosticEngine, importManager: SemaImportManager, qe: QuoteExpr): Unit {
    if (HasExpressionImport(importManager, qe, AST_PACKAGE_NAME, ["Tokens"])) { return }
    DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_use_expr_without_import, qe,
        arguments: ["std.ast", "quote"]).Emit()
}

extend TypeChecker {
    func ChkQuoteExpr(ctx: ASTContext, target: Ty, qe: QuoteExpr): Bool {
        ChkIfImportLibAST(impl.diag.getOrThrow(), impl.importManager.getOrThrow(), qe)
        if (!Ty.IsTyCorrect(Synthesize(ctx, qe))) {
            return false
        }
        if (!impl.typeManager.IsSubtype(qe.GetTy().getOrThrow(), target)) {
            if (let Some(diag) <- impl.diag) {
                DiagMismatchedTypes(diag, qe, target)
            }
            qe.SetTy(TypeManager.GetInvalidTy())
            return false
        }
        if (let Some(desugar) <- qe.desugarExpr) {
            if (!Check(ctx, target, desugar)) {
                qe.SetTy(TypeManager.GetInvalidTy())
                return false
            }
        }
        return true
    }

    func SynQuoteExpr(ctx: ASTContext, qe: QuoteExpr): Ty {
        ChkIfImportLibAST(impl.diag.getOrThrow(), impl.importManager.getOrThrow(), qe)
        if (let Some(desugar) <- qe.desugarExpr) {
            qe.SetTy(Synthesize(ctx, SynPos.NONE, desugar))
        } else {
            qe.SetTy(TypeManager.GetInvalidTy())
        }
        return qe.GetTy().getOrThrow()
    }
}
