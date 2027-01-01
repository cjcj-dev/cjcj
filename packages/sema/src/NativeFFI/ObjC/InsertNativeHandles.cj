package cjcj::sema.NativeFFI.ObjC

import cjcj::ast.*
import cjcj::sema.NativeFFI.BodyOf
import cjcj::utils.CJC_ABORT

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/InsertNativeHandleGetterDecl.cpp:20-90.
public class InsertNativeHandleGetterDecl <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (mirror in ctx.mirrors where !mirror.TestAttr(Attribute.IS_BROKEN)) {
            if (HasMirrorSuperClass(mirror)) { continue }
            if (let Some(_) <- GetNativeHandleGetter(mirror)) { continue }
            match (mirror) {
                case cls: ClassDecl => cls.body.getOrThrow().decls.add(ctx.factory.CreateNativeHandleGetterDecl(cls))
                case iface: InterfaceDecl => iface.body.getOrThrow().decls.add(ctx.factory.CreateNativeHandleGetterDecl(iface))
                case _ => CJC_ABORT()
            }
        }

        for (wrapper in ctx.mirrorInterfaceHandleWrappers where !wrapper.TestAttr(Attribute.IS_BROKEN)) {
            if (let Some(_) <- GetNativeHandleGetter(wrapper)) { continue }
            wrapper.body.getOrThrow().decls.add(ctx.factory.CreateNativeHandleGetterDecl(wrapper))
        }
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/InsertFinalizer.cpp:21-94.
public class InsertFinalizer <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (mirror in ctx.mirrors where !mirror.TestAttr(Attribute.IS_BROKEN)) {
            if (let Some(mirrorClass) <- (mirror as ClassDecl)) {
                mirrorClass.body.getOrThrow().decls.add(ctx.factory.CreateFinalizer(mirrorClass))
            }
        }

        for (wrapper in ctx.mirrorInterfaceHandleWrappers where !wrapper.TestAttr(Attribute.IS_BROKEN)) {
            wrapper.body.getOrThrow().decls.add(ctx.factory.CreateFinalizer(wrapper))
        }

        for (impl in ctx.impls where !impl.TestAttr(Attribute.IS_BROKEN)) {
            impl.body.getOrThrow().decls.add(ctx.factory.CreateFinalizer(impl))
        }
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/InsertNativeHandleGetterBody.cpp:22-83.
public class InsertNativeHandleGetterBody <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (mirror in ctx.mirrors where !mirror.TestAttr(Attribute.IS_BROKEN)) {
            if (HasMirrorSuperClass(mirror)) {
                continue
            }
            if (let Some(mirrorClass) <- (mirror as ClassDecl)) {
                let getterDecl = GetNativeHandleGetter(mirrorClass).getOrThrow()
                let nativeHandleFieldExpr = ctx.factory.CreateNativeHandleFieldExpr(mirrorClass)
                BodyOf(getterDecl).body.getOrThrow().body.add(nativeHandleFieldExpr)
            }
        }
        for (wrapper in ctx.mirrorInterfaceHandleWrappers where !wrapper.TestAttr(Attribute.IS_BROKEN)) {
            let getterDecl = GetNativeHandleGetter(wrapper).getOrThrow()
            let nativeHandleFieldExpr = ctx.factory.CreateNativeHandleFieldExpr(wrapper)
            BodyOf(getterDecl).body.getOrThrow().body.add(nativeHandleFieldExpr)
        }
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/InsertNativeHandleField.cpp:19-72.
public class InsertNativeHandleField <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (mirror in ctx.mirrors where !mirror.TestAttr(Attribute.IS_BROKEN)) {
            let mirrorClass = (mirror as ClassDecl) ?? continue
            if (HasMirrorSuperClass(mirrorClass)) { continue }
            mirrorClass.body.getOrThrow().decls.add(ctx.factory.CreateNativeHandleField(mirrorClass))
        }
        for (wrapper in ctx.mirrorInterfaceHandleWrappers where !wrapper.TestAttr(Attribute.IS_BROKEN)) {
            wrapper.body.getOrThrow().decls.add(ctx.factory.CreateNativeHandleField(wrapper))
        }
    }
}
