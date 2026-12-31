package cjcj::sema.NativeFFI.ObjC

import cjcj::ast.*

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/GenerateWrappers.cpp:19-167.
public class GenerateWrappers <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (impl in ctx.impls where !impl.TestAttr(Attribute.IS_BROKEN)) {
            for (member in impl.GetMemberDecls()) {
                if (member.TestAnyAttr(Attribute.IS_BROKEN, Attribute.CONSTRUCTOR) ||
                    !member.TestAttr(Attribute.PUBLIC) || IsGeneratedMember(member)) { continue }
                match (member) {
                    case method: FuncDecl => ctx.genDecls.add(ctx.factory.CreateMethodWrapper(method, impl))
                    case property: PropDecl =>
                        ctx.genDecls.add(ctx.factory.CreateGetterWrapper(property, impl))
                        if (property.isVar) { ctx.genDecls.add(ctx.factory.CreateSetterWrapper(property, impl)) }
                    case field: VarDecl =>
                        ctx.genDecls.add(ctx.factory.CreateGetterWrapper(field, impl))
                        if (field.isVar) { ctx.genDecls.add(ctx.factory.CreateSetterWrapper(field, impl)) }
                    case _ => ()
                }
            }
        }
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/GenerateGlueCode.cpp:20-92.
public class GenerateGlueCode <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (impl in ctx.impls) {
            if (impl.TestAnyAttr(Attribute.IS_BROKEN, Attribute.HAS_BROKEN)) {
                continue
            }
            Transpiler(ctx, impl, ctx.outputObjCGenDir, ctx.cjLibOutputPath).Generate()
        }
    }
}

// C++ src/Sema/NativeFFI/ObjC/AfterTypeCheck/Interop/DrainGeneratedDecls.cpp:17-24.
public class DrainGeneratedDecls <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (decl in ctx.genDecls) {
            decl.curFile.getOrThrow().decls.add(decl)
        }
        for ((_, decl) in ctx.declarationCache.cachedClassDecls) { decl.curFile.getOrThrow().decls.add(decl) }
        for ((_, decl) in ctx.declarationCache.cachedSelectorDecls) { decl.curFile.getOrThrow().decls.add(decl) }
        ctx.genDecls.clear()
        ctx.declarationCache.Clear()
    }
}
