package cjcj::sema.NativeFFI.ObjC

import std.collection.HashMap
import cjcj::ast.*
import cjcj::utils.CJC_NULLPTR_CHECK

private func IsObjCClass(decl: ClassDecl): Bool {
    return IsObjCImpl(decl) || IsObjCMirror(decl)
}

private func HasBrokenObjCSuperClass(decl: ClassDecl): Bool {
    var parent = decl.GetSuperClassDecl()
    while (let Some(value) <- parent) {
        if (!IsObjCClass(value)) {
            break
        }
        if (value.TestAttr(Attribute.IS_BROKEN)) {
            return true
        }
        parent = value.GetSuperClassDecl()
    }
    return false
}

private func MarkIfParentIsBroken(decl: ClassDecl): Unit {
    if (decl.TestAttr(Attribute.IS_BROKEN)) {
        return
    }
    if (HasBrokenObjCSuperClass(decl)) {
        decl.EnableAttr(Attribute.IS_BROKEN)
    }
}

public class PropagateBrokenToSubtypes <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (mirror in ctx.mirrors) {
            if (let Some(cd) <- (mirror as ClassDecl)) {
                MarkIfParentIsBroken(cd)
            }
        }
        for (impl in ctx.impls) {
            MarkIfParentIsBroken(impl)
        }
    }
}

private func GetRegistryCompanionDecl(regCompByName: HashMap<String, ClassDecl>,
    impl: ClassDecl): Option<ClassDecl> {
    return regCompByName.get(NameGenerator.GenerateRegistryCompanionName(impl))
}

public class MapImplToRegCompanion <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        let regCompanionsByName = HashMap<String, ClassDecl>()
        for (regComp in ctx.regCompanions) {
            regCompanionsByName[regComp.identifier.Val()] = regComp
        }
        for (impl in ctx.impls) {
            if (impl.TestAttr(Attribute.IS_BROKEN)) {
                continue
            }
            let regCompanion = GetRegistryCompanionDecl(regCompanionsByName, impl)
            CJC_NULLPTR_CHECK(regCompanion)
            ctx.implToRegCompanion[impl] = regCompanion.getOrThrow()
        }
    }
}

private func ReplaceSuperClassDecl(target: ClassDecl, newSuperClass: ClassDecl): Unit {
    for (i in 0..target.inheritedTypes.size) {
        if (let Some(ty) <- target.inheritedTypes[i].GetTy()) {
            if (ty.kind == TypeKind.TYPE_CLASS) {
                target.inheritedTypes[i] = CreateRefType(newSuperClass)
                return
            }
        }
    }
}

public class RestoreRegCompanionsTypeHierarchy <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (impl in ctx.impls) {
            if (impl.TestAttr(Attribute.IS_BROKEN)) {
                continue
            }
            let implParent = impl.GetSuperClassDecl() ?? continue
            if (!IsObjCImpl(implParent)) { continue }
            let parentRegCompanion = ctx.GetRegCompanion(implParent) ?? continue
            let regCompanion = ctx.GetRegCompanion(impl) ?? continue
            ReplaceSuperClassDecl(regCompanion, parentRegCompanion)
            parentRegCompanion.subDecls.add(regCompanion)
        }
    }
}

public class InsertObjCImplRegCompanionField <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (impl in ctx.impls) {
            if (impl.TestAttr(Attribute.IS_BROKEN)) {
                continue
            }
            let regCompanion = ctx.implToRegCompanion.get(impl).getOrThrow()
            let field = CreateVarDecl("")
            ctx.astTransformer.TransformToObjCImplRegCompanionField(field, regCompanion)
            ctx.astInserter.InsertInto(impl, field)
        }
    }
}

public class RestoreCurFile <: Handler<InteropContext> {
    public func HandleImpl(ctx: InteropContext): Unit {
        for (file in ctx.pkg.files) { AddCurFile(file, file: Some(file)) }
    }
}
