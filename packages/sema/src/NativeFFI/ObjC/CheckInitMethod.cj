package cjcj::sema.NativeFFI.ObjC

import cjcj::ast.*
import cjcj::sema.NativeFFI.{BodyOf, TyOf}
import cjcj::basic.DiagKindRefactor

public class CheckInitMethod <: Handler<TypeCheckContext> {
    // C++ src/Sema/NativeFFI/ObjC/TypeCheck/CheckInitMethod.cpp:20-46.
    public func HandleImpl(ctx: TypeCheckContext): Unit {
        if (!IsObjCMirror(ctx.target)) {
            return
        }

        for (member in ctx.target.GetMemberDeclPtrs()) {
            let methodOpt = member as FuncDecl
            if (methodOpt.isNone() || !IsObjCInitMethod(methodOpt.getOrThrow())) { continue }
            let method = methodOpt.getOrThrow()
            let fTy = TyOf(method) as FuncTy
            let methodBody = BodyOf(method)
            if (fTy.isNone() || methodBody.retType.isNone()) {
                continue
            }
            let retTy = fTy.getOrThrow().retTy
            let mirrorTy = method.outerDecl.getOrThrow().GetTy()
            if (let Some(mirror) <- mirrorTy) {
                if (ctx.typeManager.IsTyEqual(retTy, mirror)) {
                    continue
                }
            }

            let builder = DiagnoseRefactor(ctx.diag, DiagKindRefactor.sema_mismatched_types,
                methodBody.retType.getOrThrow())
            builder.AddMainHintArguments(Ty.ToString(mirrorTy), Ty.ToString(Some(retTy)))
            builder.Emit()
            ctx.target.EnableAttr(Attribute.IS_BROKEN)
        }
    }
}
