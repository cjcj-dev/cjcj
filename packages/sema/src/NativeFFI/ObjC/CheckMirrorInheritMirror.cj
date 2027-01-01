package cjcj::sema.NativeFFI.ObjC

import cjcj::ast.*
import cjcj::sema.NativeFFI.TyOf
import cjcj::basic.DiagKindRefactor

public class CheckMirrorInheritMirror <: Handler<TypeCheckContext> {
    // C++ src/Sema/NativeFFI/ObjC/TypeCheck/CheckMirrorInheritMirror.cpp:20-29.
    public func HandleImpl(ctx: TypeCheckContext): Unit {
        if (IsValidObjCMirror(TyOf(ctx.target))) {
            return
        }

        DiagnoseRefactor(ctx.diag, DiagKindRefactor.sema_objc_mirror_must_inherit_mirror,
            ctx.target).Emit()
        ctx.target.EnableAttr(Attribute.IS_BROKEN)
    }
}
