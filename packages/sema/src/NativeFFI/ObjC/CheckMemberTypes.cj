package cjcj::sema.NativeFFI.ObjC

import cjcj::ast.*
import cjcj::sema.NativeFFI.TyOf
import cjcj::basic.DiagKindRefactor

public class CheckMemberTypes <: Handler<TypeCheckContext> {
    public func HandleImpl(ctx: TypeCheckContext): Unit {
        let isImpl = IsObjCImpl(TyOf(ctx.target))
        for (decl in ctx.target.GetMemberDeclPtrs()) {
            if (isImpl && !decl.TestAttr(Attribute.PUBLIC)) {
                continue
            }

            match (decl) {
                case fd: FuncDecl where fd.astKind == ASTKind.FUNC_DECL => CheckFuncTypes(fd, ctx)
                case pd: PropDecl => CheckPropTypes(pd, ctx)
                case vd: VarDecl where vd.astKind == ASTKind.VAR_DECL => CheckVarTypes(vd, ctx)
                case _ => ()
            }
        }
    }

    private func CheckPropTypes(pd: PropDecl, ctx: TypeCheckContext): Unit {
        if (IsObjCCompatible(TyOf(pd))) {
            return
        }

        let kind = if (!IsObjCImpl(TyOf(pd.outerDecl.getOrThrow())) &&
            pd.TestAttr(Attribute.DESUGARED_FOREIGN_FIELD)) {
            DiagKindRefactor.sema_objc_interop_field_must_be_objc_compatible
        } else { DiagKindRefactor.sema_objc_interop_prop_must_be_objc_compatible }
        let builder = DiagnoseRefactor(ctx.diag, kind,
            pd.typeNode.getOrThrow(), GetDeclInteropName(ctx))
        builder.AddMainHintArguments(Ty.ToString(pd.GetTy()))
        builder.Emit()
        pd.EnableAttr(Attribute.IS_BROKEN)
        let outerDecl = pd.outerDecl.getOrThrow()
        outerDecl.EnableAttr(Attribute.HAS_BROKEN)
        outerDecl.EnableAttr(Attribute.IS_BROKEN)
    }

    private func CheckVarTypes(vd: VarDecl, ctx: TypeCheckContext): Unit {
        if (IsObjCCompatible(TyOf(vd))) {
            return
        }

        let builder = DiagnoseRefactor(ctx.diag, DiagKindRefactor.sema_objc_interop_field_must_be_objc_compatible,
            vd.typeNode.getOrThrow(), GetDeclInteropName(ctx))
        builder.AddMainHintArguments(Ty.ToString(vd.GetTy()))
        builder.Emit()
        vd.EnableAttr(Attribute.IS_BROKEN)
        let outerDecl = vd.outerDecl.getOrThrow()
        outerDecl.EnableAttr(Attribute.HAS_BROKEN)
        outerDecl.EnableAttr(Attribute.IS_BROKEN)
    }

    private func CheckFuncTypes(fd: FuncDecl, ctx: TypeCheckContext): Unit {
        let body = fd.funcBody ?? return ()
        if (IsGeneratedMember(fd)) { return }

        if (!fd.TestAttr(Attribute.CONSTRUCTOR)) {
            CheckFuncRetType(fd, body, ctx)
        }

        CheckFuncParamTypes(fd, body, ctx)
    }

    private func CheckFuncRetType(fd: FuncDecl, funcBody: FuncBody, ctx: TypeCheckContext): Unit {
        if (let Some(retType) <- funcBody.retType) {
            if (!IsObjCCompatible(TyOf(retType), TypePosition.OUT)) {
                let builder = DiagnoseRefactor(ctx.diag,
                    DiagKindRefactor.sema_objc_interop_method_ret_must_be_objc_compatible,
                    retType, GetDeclInteropName(ctx))
                builder.AddMainHintArguments(retType.ToString())
                builder.Emit()

                fd.EnableAttr(Attribute.IS_BROKEN)
                let outerDecl = fd.outerDecl.getOrThrow()
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)
            }
        }
    }

    private func CheckFuncParamTypes(fd: FuncDecl, body: FuncBody, ctx: TypeCheckContext): Unit {
        let errKind = if (fd.TestAttr(Attribute.CONSTRUCTOR)) {
            DiagKindRefactor.sema_objc_interop_ctor_param_must_be_objc_compatible
        } else {
            DiagKindRefactor.sema_objc_interop_method_param_must_be_objc_compatible
        }

        for (paramList in body.paramLists) {
            for (param in paramList.params) {
                if (IsObjCCompatible(TyOf(param), TypePosition.IN)) {
                    continue
                }

                fd.EnableAttr(Attribute.IS_BROKEN)
                let outerDecl = fd.outerDecl.getOrThrow()
                outerDecl.EnableAttr(Attribute.HAS_BROKEN)
                outerDecl.EnableAttr(Attribute.IS_BROKEN)

                let builder = DiagnoseRefactor(ctx.diag, errKind, param, GetDeclInteropName(ctx))
                builder.AddMainHintArguments(Ty.ToString(param.GetTy()))
                builder.Emit()
            }
        }
    }

    private func GetDeclInteropName(ctx: TypeCheckContext): String {
        return if (IsObjCImpl(TyOf(ctx.target))) { "exported '@ObjC'" } else { "'@ObjC' foreign" }
    }
}
