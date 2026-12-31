package cjcj::sema.NativeFFI.ObjC

import cjcj::ast.*
import cjcj::utils.CJC_ASSERT_WITH_MSG

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/CheckMirrorTypes.cpp:19-39.
public class CheckMirrorTypes <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        let checker = HandlerFactory.Start<TypeCheckContext>(CheckAbstractClass())
            .Use(CheckMirrorInheritMirror())
            .Use(CheckInitMethod())
            .Use(CheckForeignName())
            .Use(CheckMemberTypes())
        for (mirror in ctx.mirrors) {
            let typeCheckCtx = TypeCheckContext(mirror, ctx.diag, ctx.typeMapper, ctx.typeManager)
            checker.Handle(typeCheckCtx)
        }

        let funcChecker = HandlerFactory.Start<TypeCheckContext>(CheckTopLevelFuncTypes())
        for (mirror in ctx.mirrorTopLevelFuncs) {
            let typeCheckCtx = TypeCheckContext(mirror, ctx.diag, ctx.typeMapper, ctx.typeManager)
            funcChecker.Handle(typeCheckCtx)
        }
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/CheckImplTypes.cpp:19-30.
public class CheckImplTypes <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        let checker = HandlerFactory.Start<TypeCheckContext>(CheckImplAttr())
            .Use(CheckImplInheritMirror())
            .Use(CheckForeignName())
            .Use(CheckMemberTypes())
        for (impl in ctx.impls) {
            let typeCheckCtx = TypeCheckContext(impl, ctx.diag, ctx.typeMapper, ctx.typeManager)
            checker.Handle(typeCheckCtx)
        }
        let interfaceChecker = HandlerFactory.Start<TypeCheckContext>(CheckImplAttr())
        for (decl in ctx.unannotatedMirrorSubtypeInterfaces) {
            interfaceChecker.Handle(TypeCheckContext(decl, ctx.diag, ctx.typeMapper, ctx.typeManager))
        }
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/FindMirrors.cpp:21-45.
public class FindMirrors <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (file in ctx.pkg.files) {
            for (decl in file.decls) {
                if (let Some(classLikeDecl) <- (decl as ClassLikeDecl)) {
                    if (IsObjCMirror(classLikeDecl)) {
                        ctx.mirrors.add(classLikeDecl)
                    }
                }

                if (let Some(interfaceDecl) <- (decl as InterfaceDecl)) {
                    if (!IsObjCMirror(interfaceDecl) && IsObjCMirrorSubtype(interfaceDecl)) {
                        ctx.unannotatedMirrorSubtypeInterfaces.add(interfaceDecl)
                    }
                }
                if (let Some(classDecl) <- (decl as ClassDecl)) {
                    if (IsObjCMirrorInterfaceHandleWrapper(classDecl)) {
                        CJC_ASSERT_WITH_MSG(!classDecl.TestAnyAttr(Attribute.IS_BROKEN, Attribute.HAS_BROKEN),
                            "a generated @ObjCMirror interface handle wrapper cannot be broken")
                        ctx.mirrorInterfaceHandleWrappers.add(classDecl)
                    } else if (IsObjCImpl(classDecl) ||
                        (IsObjCMirrorSubtype(classDecl) &&
                        !IsObjCMirror(classDecl))) {
                        ctx.impls.add(classDecl)
                    } else if (classDecl.TestAttr(Attribute.OBJ_C_EXPORT_REGISTRY_COMPANION)) {
                        ctx.regCompanions.add(classDecl)
                    }
                }

                if (let Some(funcDecl) <- (decl as FuncDecl)) {
                    if (IsObjCMirror(funcDecl)) {
                        ctx.mirrorTopLevelFuncs.add(funcDecl)
                    }
                }
            }
        }
    }
}
