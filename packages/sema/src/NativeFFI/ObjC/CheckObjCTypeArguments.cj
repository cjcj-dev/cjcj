package cjcj::sema.NativeFFI.ObjC

import cjcj::ast.*
import cjcj::basic.DiagKindRefactor
import cjcj::sema.GetSyntaxTypeArguments

// Upstream 1e741869, CheckObjCPointerTypeArguments.cpp.
private func ReportObjCPointerIncompatibleTypeUsage(ctx: InteropContext, typeUsage: Type): Unit {
    var errorRef: Node = typeUsage
    if ((let Some(typeArgs) <- GetSyntaxTypeArguments(typeUsage)) && !typeArgs.isEmpty()) {
        errorRef = typeArgs[0]
    }
    DiagnoseRefactor(ctx.diag, DiagKindRefactor.sema_objc_pointer_argument_must_be_objc_compatible,
        errorRef).Emit()
    typeUsage.EnableAttr(Attribute.IS_BROKEN)
}

private func ReportObjCPointerIncompatibleConstructorCall(ctx: InteropContext, callExpr: CallExpr): Unit {
    let refExpr = callExpr.baseFunc.getOrThrow()
    var errorRef: Node = refExpr
    if ((let Some(typeArgs) <- GetSyntaxTypeArguments(refExpr)) && !typeArgs.isEmpty()) {
        errorRef = typeArgs[0]
    }
    DiagnoseRefactor(ctx.diag, DiagKindRefactor.sema_objc_pointer_argument_must_be_objc_compatible,
        errorRef).Emit()
    callExpr.EnableAttr(Attribute.IS_BROKEN)
}

public class CheckObjCPointerTypeArguments <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (file in ctx.pkg.files) {
            let walker = Walker(file, visitPre: { node: Node =>
                if (!node.IsSamePackage(file.curPackage.getOrThrow())) {
                    return VisitAction.WALK_CHILDREN
                }
                if (let Some(typeUsage) <- (node as Type)) {
                    CheckTypeUsage(ctx, typeUsage)
                }
                if (let Some(constructorCall) <- (node as CallExpr)) {
                    CheckConstructorCall(ctx, constructorCall)
                }
                return VisitAction.WALK_CHILDREN
            })
            let _ = walker.Walk()
        }
    }

    private func CheckTypeUsage(ctx: InteropContext, typeUsage: Type): Unit {
        if (typeUsage.TestAttr(Attribute.COMPILER_ADD)) {
            return
        }
        let ty = typeUsage.GetTy().getOrThrow()
        if (ty.typeArgs.size != 1 || !IsObjCPointer(ty)) {
            return
        }
        let tyArg = ty.typeArgs[0]
        if (IsObjCCompatible(tyArg)) {
            return
        }
        ReportObjCPointerIncompatibleTypeUsage(ctx, typeUsage)
    }

    private func CheckConstructorCall(ctx: InteropContext, call: CallExpr): Unit {
        if (call.TestAttr(Attribute.COMPILER_ADD)) {
            return
        }
        if (call.callKind != CallKind.CALL_OBJECT_CREATION && call.callKind != CallKind.CALL_STRUCT_CREATION) {
            return
        }
        let target = call.resolvedFunction ?? return ()
        if (!target.TestAttr(Attribute.CONSTRUCTOR)) { return }

        let ty = call.GetTy().getOrThrow()
        if (ty.typeArgs.size != 1 || !IsObjCPointer(ty)) {
            return
        }
        let tyArg = ty.typeArgs[0]
        if (IsObjCCompatible(tyArg)) {
            return
        }
        ReportObjCPointerIncompatibleConstructorCall(ctx, call)
    }
}

// Upstream 1e741869, CheckObjCFuncTypeArguments.cpp:24.
private func FindIncompatibleTypeNode(_: InteropContext, tyArg: Type): Type {
    var errorRef: Type = tyArg
    if (let Some(fTy) <- (tyArg as FuncType)) {
        if (!IsObjCCompatible(fTy.retType.getOrThrow().GetTy().getOrThrow(), TypePosition.OUT)) {
            errorRef = fTy.retType.getOrThrow()
        }
        for (arg in fTy.paramTypes) {
            if (!IsObjCCompatible(arg.GetTy().getOrThrow(), TypePosition.IN)) {
                errorRef = arg
                break
            }
        }
    }
    return errorRef
}

// Upstream 1e741869, CheckObjCFuncTypeArguments.cpp.
private func ReportObjCFuncIncompatibleTypeUsage(ctx: InteropContext, typeUsage: Type): Unit {
    var errorRef: Node = typeUsage
    if ((let Some(typeArgs) <- GetSyntaxTypeArguments(typeUsage)) && !typeArgs.isEmpty()) {
        errorRef = FindIncompatibleTypeNode(ctx, typeArgs[0])
    }
    DiagnoseRefactor(ctx.diag, DiagKindRefactor.sema_objc_func_argument_must_be_objc_compatible,
        errorRef, Ty.GetDeclOfTy(typeUsage.GetTy()).getOrThrow().identifier.Val()).Emit()
    typeUsage.EnableAttr(Attribute.IS_BROKEN)
}

private func ReportObjCFuncIncompatibleConstructorCall(ctx: InteropContext, callExpr: CallExpr): Unit {
    let refExpr = callExpr.baseFunc.getOrThrow()
    var errorRef: Node = refExpr
    if ((let Some(typeArgs) <- GetSyntaxTypeArguments(refExpr)) && !typeArgs.isEmpty()) {
        errorRef = FindIncompatibleTypeNode(ctx, typeArgs[0])
    } else {
        if (!callExpr.args.isEmpty()) {
            errorRef = callExpr.args[0].expr.getOrThrow()
        }
    }
    DiagnoseRefactor(ctx.diag, DiagKindRefactor.sema_objc_func_argument_must_be_objc_compatible,
        errorRef, Ty.GetDeclOfTy(callExpr.GetTy()).getOrThrow().identifier.Val()).Emit()
    callExpr.EnableAttr(Attribute.IS_BROKEN)
}

public class CheckObjCFuncTypeArguments <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (file in ctx.pkg.files) {
            let walker = Walker(file, visitPre: { node: Node =>
                if (!node.IsSamePackage(file.curPackage.getOrThrow())) {
                    return VisitAction.WALK_CHILDREN
                }
                if (let Some(decl) <- (node as Decl)) {
                    if (IsObjCFuncOrBlock(decl)) {
                        return VisitAction.SKIP_CHILDREN
                    }
                }
                if (let Some(typeUsage) <- (node as Type)) {
                    CheckTypeUsage(ctx, typeUsage)
                }
                if (let Some(constructorCall) <- (node as CallExpr)) {
                    CheckConstructorCall(ctx, constructorCall)
                }
                return VisitAction.WALK_CHILDREN
            })
            let _ = walker.Walk()
        }
    }

    private func CheckTypeUsage(ctx: InteropContext, typeUsage: Type): Unit {
        if (typeUsage.TestAttr(Attribute.COMPILER_ADD)) {
            return
        }
        let ty = typeUsage.GetTy().getOrThrow()
        if (ty.typeArgs.size != 1 || !IsObjCFuncOrBlock(ty)) {
            return
        }
        let tyArg = ty.typeArgs[0]
        if (IsObjCCompatibleFuncTy(tyArg)) {
            return
        }
        ReportObjCFuncIncompatibleTypeUsage(ctx, typeUsage)
    }

    private func CheckConstructorCall(ctx: InteropContext, call: CallExpr): Unit {
        if (call.TestAttr(Attribute.COMPILER_ADD)) {
            return
        }
        if (call.callKind != CallKind.CALL_OBJECT_CREATION && call.callKind != CallKind.CALL_STRUCT_CREATION) {
            return
        }
        let target = call.resolvedFunction ?? return ()
        if (!target.TestAttr(Attribute.CONSTRUCTOR)) { return }

        let ty = call.GetTy().getOrThrow()
        if (ty.typeArgs.size != 1 || !IsObjCFuncOrBlock(ty)) {
            return
        }
        let tyArg = ty.typeArgs[0]
        if (IsObjCCompatibleFuncTy(tyArg)) {
            return
        }
        ReportObjCFuncIncompatibleConstructorCall(ctx, call)
    }
}
