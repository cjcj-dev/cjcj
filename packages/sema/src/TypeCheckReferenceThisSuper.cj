package cjcj::sema

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine

public func CheckThisOrSuperInInitializer(
    diag: BasicDiagnosticEngine,
    node: Node,
    re: RefExpr
): Bool {
    if (node.astKind != ASTKind.VAR_DECL) {
        return true
    }
    if (node.TestAttr(Attribute.STATIC)) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_this_or_super_not_allowed_to_initialize_static_member, re, arguments: [re.ref.identifier.Val()])
        builder.Emit()
        return false
    }
    if (re.isSuper || (re.isThis && re.isAlone)) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_this_or_super_not_allowed_to_initialize_non_static_member, re, arguments: [re.ref.identifier.Val()])
        builder.Emit()
        return false
    }
    return true
}

internal func CheckUsageOfThis(
    diag: BasicDiagnosticEngine,
    ctx: ASTContext,
    re: RefExpr
): Bool {
    if (let None <- TypeCheckReferenceGetCurInheritableDecl(ctx, re.scopeName)) {
        return true
    }
    let outerDecl = TypeCheckReferenceGetCurInheritableDecl(ctx, re.scopeName).getOrThrow()
    let curFuncBodyOpt = TypeCheckReferenceGetCurFuncBody(ctx, re.scopeName)
    var valid = true
    if (let Some(curFuncBody) <- curFuncBodyOpt) {
        if (curFuncBody.TestAttr(Attribute.STATIC)) {
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_static_members_cannot_call_members, re, re.begin, arguments: [re.ref.identifier.Val()])
            builder.Emit()
            valid = false
        }
    }
    if (outerDecl.astKind == ASTKind.INTERFACE_DECL) {
        if (let Some(_) <- re.callOrPattern) {
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_illegal_this_in_interface, re)
            builder.Emit()
            valid = false
        }
    }

    let outMostFuncSymbolOpt = ScopeManager.GetOutMostSymbol(ctx, SymbolKind.FUNC_LIKE, re.scopeName)
    var outMostFuncOpt: Option<FuncDecl> = None
    if (let Some(outMostFuncSymbol) <- outMostFuncSymbolOpt) {
        if (let Some(outMostNode) <- outMostFuncSymbol.node) {
            outMostFuncOpt = outMostNode as FuncDecl
        }
    }
    var insideConstructor = false
    if (let Some(outMostFunc) <- outMostFuncOpt) {
        insideConstructor = IsInstanceConstructor(outMostFunc)
        var lambdaOrNestedFuncInMutFunc = false
        if (let Some(curFuncBody) <- curFuncBodyOpt) {
            lambdaOrNestedFuncInMutFunc = IsNestedInMutFunc(curFuncBody, outMostFunc)
        }
        if (lambdaOrNestedFuncInMutFunc) {
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_capture_this_or_instance_field_in_func, re, arguments: [
                    re.ref.identifier.Val(),
                    "mutable function '" + outMostFunc.identifier.Val() + "'"
                ])
            builder.Emit()
            valid = false
        }
        let referenceNotAllowed = re.isAlone &&
            (outMostFunc.TestAttr(Attribute.MUT) || outMostFunc.IsFinalizer() ||
            (insideConstructor && IsInheritableClass(outerDecl)))
        if (referenceNotAllowed) {
            let info = if (outMostFunc.TestAttr(Attribute.MUT)) {
                "mutable function '" + outMostFunc.identifier.Val() + "'"
            } else if (outMostFunc.IsFinalizer()) {
                "finalizer"
            } else {
                "constructor of " + (if (outerDecl.TestAttr(Attribute.OPEN)) { "open" } else { "abstract" }) + " class"
            }
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_use_this_as_an_expression_in_func, re, arguments: [info])
            builder.Emit()
            valid = false
        }
    }

    var referenceInStruct = false
    if (outerDecl.astKind == ASTKind.STRUCT_DECL) {
        if (let None <- re.callOrPattern) {
            referenceInStruct = true
        }
    }
    if (referenceInStruct) {
        var notInConstructor = false
        if (let Some(curFuncBody) <- curFuncBodyOpt) {
            if (let Some(curFuncDecl) <- curFuncBody.funcDecl) {
                notInConstructor = !curFuncDecl.TestAttr(Attribute.CONSTRUCTOR)
            } else {
                notInConstructor = true
            }
        }
        if (notInConstructor && insideConstructor) {
            DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_illegal_capture_this, re, arguments: ["struct"]).Emit()
            valid = false
        }
        var inInvalidCtx = false
        if (let None <- curFuncBodyOpt) {
            inInvalidCtx = true
        } else if (let Some(outMostFuncSymbol) <- outMostFuncSymbolOpt) {
            if (outMostFuncSymbol.astKind == ASTKind.LAMBDA_EXPR) {
                inInvalidCtx = true
            }
        }
        if (inInvalidCtx) {
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_illegal_this_outside_struct_constructor, re)
            builder.Emit()
            valid = false
        }
    }
    var referenceInInitializer = false
    if (let None <- curFuncBodyOpt) {
        referenceInInitializer = !ctx.currentCheckingNodes.isEmpty()
    }
    if (referenceInInitializer) {
        let currentNode = ctx.currentCheckingNodes[ctx.currentCheckingNodes.size - 1]
        valid = CheckThisOrSuperInInitializer(diag, currentNode, re) && valid
    }
    CheckInvalidRefInCFunc(ctx, re, diag)
    return valid
}

internal func CheckUsageOfSuper(
    diag: BasicDiagnosticEngine,
    ctx: ASTContext,
    re: RefExpr
): Bool {
    if (let None <- GetCurInheritableDecl(ctx, re.scopeName)) {
        return true
    }
    let outerDecl = GetCurInheritableDecl(ctx, re.scopeName).getOrThrow()
    let curFuncBodyOpt = GetCurFuncBody(ctx, re.scopeName)
    var valid = true
    if (let Some(curFuncBody) <- curFuncBodyOpt) {
        if (curFuncBody.TestAttr(Attribute.STATIC)) {
            let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_static_members_cannot_call_members, re, re.begin, arguments: [re.ref.identifier.Val()])
            builder.Emit()
            valid = false
        }
    }
    if (outerDecl.astKind == ASTKind.INTERFACE_DECL) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_use_super_in_interface, re, re.begin)
        builder.Emit()
        valid = false
    }
    if (outerDecl.astKind == ASTKind.EXTEND_DECL) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_extend_use_super, re)
        builder.Emit()
        valid = false
    } else if (outerDecl.astKind != ASTKind.CLASS_DECL) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_super_use_error_inside_non_class, re, re.begin)
        builder.Emit()
        valid = false
    } else if (re.isAlone) {
        let builder = DiagnoseRefactor(diag, BasicDiagKindRefactor.sema_illegal_super_alone, re)
        builder.Emit()
        valid = false
    }
    var referenceInInitializer = false
    if (let None <- curFuncBodyOpt) {
        referenceInInitializer = !ctx.currentCheckingNodes.isEmpty()
    }
    if (referenceInInitializer) {
        let currentNode = ctx.currentCheckingNodes[ctx.currentCheckingNodes.size - 1]
        valid = CheckThisOrSuperInInitializer(diag, currentNode, re) && valid
    }
    CheckInvalidRefInCFunc(ctx, re, diag)
    return valid
}
