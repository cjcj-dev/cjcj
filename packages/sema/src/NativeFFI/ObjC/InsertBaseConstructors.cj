package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::sema.TypeManager
import cjcj::sema.NativeFFI.{CreateSuperCall, WithinFile}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/InsertBaseCtorDecl.cpp:21-71.
public class InsertBaseCtorDecl <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (mirror in ctx.mirrors where !mirror.TestAttr(Attribute.IS_BROKEN)) {
            if (let Some(mirrorClass) <- (mirror as ClassDecl)) {
                mirrorClass.body.getOrThrow().decls.add(ctx.factory.CreateObjCMirrorBaseCtorDecl(mirrorClass))
            }
        }
        for (wrapper in ctx.mirrorInterfaceHandleWrappers where !wrapper.TestAttr(Attribute.IS_BROKEN)) {
            wrapper.body.getOrThrow().decls.add(ctx.factory.CreateBaseCtorDecl(wrapper))
        }
        for (impl in ctx.impls where !impl.TestAttr(Attribute.IS_BROKEN)) {
            let lists = ArrayList<FuncParamList>()
            lists.add(CreateFuncParamList(ArrayList<FuncParam>()))
            let ctor = CreateFuncDecl("", CreateFuncBody(lists, None, CreateBlock(ArrayList<Node>(), None), None), None)
            ctx.astTransformer.TransformToObjCImplBaseCtorDecl(ctor, impl)
            ctx.astInserter.InsertInto(impl, ctor)
        }
        for (regComp in ctx.regCompanions) {
            ctx.astInserter.InsertInto(regComp, ctx.factory.CreateBaseCtorDecl(regComp))
        }
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/InsertBaseCtorBody.cpp:25-108.
public class InsertBaseCtorBody <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (mirror in ctx.mirrors where !mirror.TestAttr(Attribute.IS_BROKEN)) {
            if (let Some(mirrorClass) <- (mirror as ClassDecl)) {
                let ctor = ctx.factory.GetGeneratedBaseCtor(mirrorClass).getOrThrow()
                let curFile = ctor.curFile
                let handleParam = WithinFile<RefExpr>(
                    CreateRefExpr(ctor.funcBody.getOrThrow().paramLists[0].params[0]), curFile)
                if (HasMirrorSuperClass(mirrorClass)) {
                    let superClass = mirrorClass.GetSuperClassDecl().getOrThrow()
                    let superCtor = ctx.factory.GetGeneratedBaseCtor(superClass).getOrThrow()
                    let superCall = CreateSuperCall(mirrorClass, superCtor, superCtor.GetTy().getOrThrow())
                    superCall.args.add(CreateFuncArg(handleParam))
                    ctx.factory.AddMarkerToCallIfNeeded(superCall)
                    ctor.funcBody.getOrThrow().body.getOrThrow().body.add(superCall)
                } else {
                    let lhs = ctx.factory.CreateNativeHandleFieldExpr(mirrorClass)
                    let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
                    ctor.funcBody.getOrThrow().body.getOrThrow().body.add(
                        CreateAssignExpr(lhs, handleParam, unitTy))
                }
            }
        }

        for (wrapper in ctx.mirrorInterfaceHandleWrappers where !wrapper.TestAttr(Attribute.IS_BROKEN)) {
            let ctor = ctx.factory.GetGeneratedBaseCtor(wrapper).getOrThrow()
            let curFile = ctor.curFile
            let handleParam = WithinFile<RefExpr>(
                CreateRefExpr(ctor.funcBody.getOrThrow().paramLists[0].params[0]), curFile)
            let lhs = ctx.factory.CreateNativeHandleFieldExpr(wrapper)
            let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
            ctor.funcBody.getOrThrow().body.getOrThrow().body.add(CreateAssignExpr(lhs, handleParam, unitTy))
        }

        for (impl in ctx.impls where !impl.TestAttr(Attribute.IS_BROKEN)) {
            let ctor = GetObjCImplBaseCtor(impl).getOrThrow()
            ctx.astTransformer.TransformToObjCImplBaseCtorBody(ctor.funcBody.getOrThrow(), impl,
                ctx.implToRegCompanion.get(impl).getOrThrow())
        }
        for (regComp in ctx.regCompanions) {
            let ctor = GetObjCImplRegCompanionBaseCtor(regComp).getOrThrow()
            ctx.astTransformer.TransformToObjCImplRegCompBaseCtorBody(ctor.funcBody.getOrThrow(), regComp)
        }
    }
}
