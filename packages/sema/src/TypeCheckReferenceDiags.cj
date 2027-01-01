package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticBuilder as BasicDiagnosticBuilder
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::macro_pkg.TestEntryConstructor
import cjcj::modules.SemaImportManager

internal func TypeCheckReferenceCheckAmbiguousImportedNonFuncs(
    diag: BasicDiagnosticEngine,
    expr: Expr,
    targets: ArrayList<Option<Decl>>,
    name: String,
    importManager: SemaImportManager
): Bool {
    let source = ArrayList<Option<Decl>>()
    let imported = ArrayList<Decl>()
    for (targetOpt in targets) {
        let target = targetOpt.getOrThrow()
        if (target.TestAttr(Attribute.IMPORTED)) {
            imported.add(target)
        } else {
            source.add(Some(target))
        }
    }
    if (!source.isEmpty() && !TypeCheckReferenceAllFuncDecl(source)) {
        return true
    }
    if (imported.size <= 1) {
        return true
    }
    var hasImportedNonFunc = false
    for (target in imported) {
        if (target.astKind != ASTKind.FUNC_DECL) {
            hasImportedNonFunc = true
            break
        }
    }
    if (!hasImportedNonFunc || TypeCheckReferenceAllMemberDecl(imported)) {
        return true
    }
    DiagAmbiguousUse(diag, expr, name, imported, importManager)
    return false
}

internal func RecommendImportForMemberAccess(
    tm: TypeManager,
    importManager: Option<SemaImportManager>,
    ma: MemberAccess,
    builder: BasicDiagnosticBuilder
): Unit {
    let manager = match (importManager) {
        case Some(m) => m
        case None => return
    }
    let baseExpr = match (ma.baseExpr) {
        case Some(b) => b
        case None => return
    }
    if (!Ty.IsTyCorrect(baseExpr.GetTy())) {
        return
    }
    let baseTy = baseExpr.GetTy().getOrThrow()
    for (ed in tm.GetAllExtendsByTy(baseTy)) {
        for (decl in ed.members) {
            if (decl.identifier == ma.field.Val()) {
                if (let Some(curFile) <- ma.curFile) {
                    if (tm.IsBodyWorker()) { throw DeferBodyToSerialException() }
                    manager.IsExtendMemberAccessible(curFile, decl, baseTy, Some(builder))
                }
            }
        }
    }
}

public func DiagMemberAccessNotFound(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ma: MemberAccess,
    importManager: Option<SemaImportManager>
): Unit {
    if (IsFieldOperator(ma.field.Val())) {
        return
    }
    if (tm.compileTestsOnly) {
        if (let Some(target) <- ma.target) {
            if (TestEntryConstructor.IsTestRegistrationFunction(target)) {
                return
            }
        }
    }
    let baseExpr = ma.baseExpr.getOrThrow()
    if (!Ty.IsTyCorrect(baseExpr.GetTy())) {
        return
    }
    let baseTy = baseExpr.GetTy().getOrThrow()
    if (ma.isExposedAccess) {
        let builder = DiagnoseRefactor(diag,
            BasicDiagKindRefactor.sema_not_found_from_generic_upper_bounds, ma,
            TypeCheckReferenceFieldRange(ma),
            arguments: [ma.field.Val(), baseTy.name])
        builder.Emit()
        return
    } else if (baseTy.IsNominal()) {
        let builder = DiagnoseRefactor(diag,
            BasicDiagKindRefactor.sema_not_member_of, ma,
            TypeCheckReferenceFieldRange(ma),
            arguments: [
                ma.field.Val(),
                TypeCheckReferenceNominalKindName(baseTy),
                TypeCheckReferenceDisplayTyName(baseTy)
            ])
        RecommendImportForMemberAccess(tm, importManager, ma, builder)
        builder.Emit()
        return
    }
    if (!ma.ShouldDiagnose(allowCompilerAdd: true)) {
        return
    }
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_undeclared_identifier, ma,
        TypeCheckReferenceFieldRange(ma),
        arguments: [ma.field.Val()])
    RecommendImportForMemberAccess(tm, importManager, ma, builder)
    builder.Emit()
}

internal func TypeCheckReferenceEmitRefNotType(
    diag: BasicDiagnosticEngine,
    usage: Node,
    name: String,
    target: Decl
): Unit {
    let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_ref_not_be_type, usage,
        arguments: [name])
    let targetPos = target.GetBegin()
    if (targetPos.IsZero()) {
        builder.AddNote("found candidate")
    } else {
        builder.AddNote(targetPos, "found candidate")
    }
    builder.Emit()
}
