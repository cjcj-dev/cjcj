package cjcj::sema.NativeFFI.ObjC

import cjcj::ast.*
import cjcj::sema.NativeFFI.{BodyOf, TyOf}
import cjcj::basic.DiagKindRefactor

public class CheckInitMethod <: Handler<TypeCheckContext> {
    public func HandleImpl(ctx: TypeCheckContext): Unit {
        if (!IsObjCMirror(ctx.target)) {
            return
        }

        for (member in ctx.target.GetMemberDeclPtrs()) {
            let method = (member as FuncDecl) ?? continue
            if (!IsObjCInitMethod(method)) { continue }
            let fTy = (TyOf(method) as FuncTy) ?? continue
            let methodBody = BodyOf(method)
            let retType = methodBody.retType ?? continue
            let retTy = fTy.retTy
            let mirrorTy = method.outerDecl.getOrThrow().GetTy()
            if (let Some(mirror) <- mirrorTy) {
                if (ctx.typeManager.IsTyEqual(retTy, mirror)) {
                    continue
                }
            }

            let builder = DiagnoseRefactor(ctx.diag, DiagKindRefactor.sema_mismatched_types,
                retType)
            builder.AddMainHintArguments(Ty.ToString(mirrorTy), Ty.ToString(Some(retTy)))
            builder.Emit()
            ctx.target.EnableAttr(Attribute.IS_BROKEN)
        }
    }
}
