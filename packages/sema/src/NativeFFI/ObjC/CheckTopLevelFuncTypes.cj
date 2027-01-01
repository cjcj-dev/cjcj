package cjcj::sema.NativeFFI.ObjC

import cjcj::ast.*
import cjcj::sema.NativeFFI.{BodyOf, TyOf}
import cjcj::basic.DiagKindRefactor

public class CheckTopLevelFuncTypes <: Handler<TypeCheckContext> {
    // C++ src/Sema/NativeFFI/ObjC/TypeCheck/CheckTopLevelFuncTypes.cpp:19-43.
    public func HandleImpl(ctx: TypeCheckContext): Unit {
        let fdOpt = ctx.target as FuncDecl
        let fd = fdOpt ?? return ()

        let funcDecl = fd
        let funcBody = BodyOf(funcDecl)
        for (paramList in funcBody.paramLists) {
            for (param in paramList.params) {
                if (!IsObjCCompatible(TyOf(param), TypePosition.IN)) {
                    let builder = DiagnoseRefactor(ctx.diag,
                        DiagKindRefactor.sema_objc_interop_toplevel_param_must_be_objc_compatible,
                        param.typeNode.getOrThrow(), funcDecl.identifier.Val())
                    builder.AddMainHintArguments(param.typeNode.getOrThrow().ToString())
                    builder.Emit()
                    funcDecl.EnableAttr(Attribute.IS_BROKEN)
                }
            }
        }
        if (let Some(retType) <- funcBody.retType) {
            if (!IsObjCCompatible(TyOf(retType), TypePosition.OUT)) {
                let builder = DiagnoseRefactor(ctx.diag,
                    DiagKindRefactor.sema_objc_interop_toplevel_ret_must_be_objc_compatible,
                    retType, funcDecl.identifier.Val())
                builder.AddMainHintArguments(retType.ToString())
                builder.Emit()
                funcDecl.EnableAttr(Attribute.IS_BROKEN)
            }
        }
    }
}
