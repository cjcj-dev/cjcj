package cjcj::sema.NativeFFI.ObjC

import cjcj::ast.*
import cjcj::sema.NativeFFI.TyOf
import cjcj::basic.DiagKindRefactor

public class CheckImplInheritMirror <: Handler<TypeCheckContext> {
    // C++ src/Sema/NativeFFI/ObjC/TypeCheck/CheckImplInheritMirror.cpp:19-48.
    public func HandleImpl(ctx: TypeCheckContext): Unit {
        let targetTy = TyOf(ctx.target)
        if (!IsObjCImpl(targetTy)) {
            return
        }

        // C++ TODO branch retained until hierarchy-root @ObjCImpl is supported.
        if (let Some(classTy) <- (targetTy as ClassTy)) {
            var hasOnlyMirrorSuperInterfaces = classTy.GetSuperInterfaceTys().size > 0
            for (superInterfaceTy in classTy.GetSuperInterfaceTys()) {
                if (!IsObjCMirror(superInterfaceTy)) {
                    hasOnlyMirrorSuperInterfaces = false
                    break
                }
            }

            let superClassTy = classTy.GetSuperClassTy()
            if (hasOnlyMirrorSuperInterfaces &&
                (superClassTy.isNone() || superClassTy.getOrThrow().IsObject())) {
                DiagnoseRefactor(ctx.diag,
                    DiagKindRefactor.sema_objc_impl_must_have_objc_mirror_super_class,
                    ctx.target).Emit()
                ctx.target.EnableAttr(Attribute.IS_BROKEN)
            }
        }

        if (IsValidObjCMirrorSubtype(targetTy)) {
            return
        }

        DiagnoseRefactor(ctx.diag, DiagKindRefactor.sema_objc_mirror_subtype_must_inherit_mirror,
            ctx.target).Emit()
        ctx.target.EnableAttr(Attribute.IS_BROKEN)
    }
}
