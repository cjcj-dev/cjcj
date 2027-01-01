package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::sema.NativeFFI.{BodyOf, TyOf}
import cjcj::utils.CJC_ASSERT

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/InsertStringConversions.cpp:29-70.
public class InsertStringConversions <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (mirror in ctx.mirrors where !mirror.TestAttr(Attribute.IS_BROKEN)) {
            if (let Some(classDecl) <- (mirror as ClassDecl)) {
                if (IsNSString(classDecl)) {
                    let funcDecl = GetFuncMember(classDecl, IsGeneratedNSStringCtor).getOrThrow()
                    CJC_ASSERT(BodyOf(funcDecl).paramLists.size > 0)
                    let funcParams = BodyOf(funcDecl).paramLists[0].params
                    CJC_ASSERT(funcParams.size == 1)
                    let convertCall = ctx.factory.CreateConvertToNSStringCall(
                        CreateRefExpr(funcParams[0]), classDecl, classDecl.curFile)
                    BodyOf(funcDecl).body.getOrThrow().body.add(convertCall)
                }
                if (IsNSObject(classDecl)) {
                    let funcDecl = GetFuncMember(classDecl, IsGeneratedNSObjectToString).getOrThrow()
                    let nativeHandle = GetNativeHandleField(classDecl).getOrThrow()
                    let convertCall = ctx.factory.CreateDescriptionAsStringCall(CreateRefExpr(nativeHandle))
                    BodyOf(funcDecl).body.getOrThrow().body.add(convertCall)
                }
            }
        }
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/GenerateDeleteCJObjectMethod.cpp:20-67.
public class GenerateDeleteCJObjectMethod <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (impl in ctx.impls where !impl.TestAttr(Attribute.IS_BROKEN)) {
            if (HasImplSuperClass(impl)) {
                continue
            }
            ctx.genDecls.add(ctx.factory.CreateDeleteCjObject(impl))
        }
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/InsertGetObjCClass.cpp:20-52.
public class InsertGetObjCClass <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (mirror in ctx.mirrors where !mirror.TestAttr(Attribute.IS_BROKEN)) {
            if (let Some(interfaceMirror) <- (mirror as InterfaceDecl)) {
                let getObjCClassDecl = ctx.factory.CreateGetObjCClassDecl(interfaceMirror)
                let nodes = ArrayList<Node>()
                nodes.add(ctx.factory.CreateThrowStaticMethodCallOnInterfaceExpr(mirror.curFile.getOrThrow()))
                BodyOf(getObjCClassDecl).body = CreateBlock(nodes, getObjCClassDecl.GetTy())
                interfaceMirror.body.getOrThrow().decls.add(getObjCClassDecl)
            } else if (let Some(classMirror) <- (mirror as ClassDecl)) {
                let getObjCClassFunc = ctx.factory.CreateGetObjCClass(classMirror)
                classMirror.body.getOrThrow().decls.add(getObjCClassFunc)
            }
        }

        for (impl in ctx.impls where !impl.TestAttr(Attribute.IS_BROKEN)) {
            let getObjCClassFunc = ctx.factory.CreateGetObjCClass(impl)
            impl.body.getOrThrow().decls.add(getObjCClassFunc)
        }
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/GenerateObjCImplMembers.cpp:19-49.
public class GenerateObjCImplMembers <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (impl in ctx.impls where !impl.TestAttr(Attribute.IS_BROKEN)) {
            let regComp = ctx.implToRegCompanion.get(impl).getOrThrow()
            let userCtors = ArrayList<FuncDecl>()
            for (member in impl.GetMemberDeclPtrs()) {
                if (member.TestAttr(Attribute.IS_BROKEN)) { continue }
                if (let Some(fd) <- (member as FuncDecl)) {
                    if (!fd.TestAttr(Attribute.CONSTRUCTOR) || IsObjCImplBaseCtor(fd)) { continue }
                    userCtors.add(fd)
                }
            }
            for (origin in userCtors) {
                let regDataCtor = (ASTCloner.Clone(origin) as FuncDecl).getOrThrow()
                ctx.astTransformer.TransformToObjCImplRegDataCtorDecl(regDataCtor, impl, regComp)
                ctx.astInserter.InsertInto(impl, regDataCtor)
                ctx.astTransformer.TransformToObjCImplUserCtorBody(BodyOf(origin), regDataCtor,
                    impl, regComp, ctx.factory.CreateGetCachedClassAccess(
                        (TyOf(impl) as ClassLikeTy).getOrThrow(), impl.curFile))
            }
        }
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/GenerateInitCJObjectMethods.cpp:19-132.
public class GenerateInitCJObjectMethods <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (impl in ctx.impls where !impl.TestAttr(Attribute.IS_BROKEN)) {
            for (memberDecl in impl.GetMemberDeclPtrs()) {
                if (memberDecl.TestAttr(Attribute.IS_BROKEN)) {
                    continue
                }
                if (!memberDecl.TestAttr(Attribute.PUBLIC) || !memberDecl.TestAttr(Attribute.CONSTRUCTOR)) {
                    continue
                }
                let ctorDecl = (memberDecl as FuncDecl) ?? continue
                if (!IsObjCImplRegDataCtor(ctorDecl)) {
                    continue
                }
                let initCjObject = ctx.factory.CreateInitCjObjectReturningObjCSelf(impl,
                    ctx.implToRegCompanion.get(impl).getOrThrow(), ctorDecl)
                ctx.genDecls.add(initCjObject)
            }
        }
    }
}
