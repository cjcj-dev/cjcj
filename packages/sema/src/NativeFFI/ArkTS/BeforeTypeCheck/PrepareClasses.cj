// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.BeforeTypeCheck

import std.collection.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as Anno
import cjcj::basic.{DiagnosticEngine, DiagKindRefactor, SourceManager}
import cjcj::modules.{SemaImportManager, GetPackageRelation, PackageRelation}
import cjcj::sema.NativeFFI.ArkTS.Utils.*

func RemoveForeignModifier(decl: Decl): Unit {
    var i = decl.modifiers.size
    while (i > 0) {
        i--
        if (decl.modifiers[i].modifier == TokenKind.FOREIGN) { decl.modifiers.remove(at: i) }
    }
}

func PreparePropertySignatures(pd: PropDecl, marker: Attribute): Unit {
    let writeOnly = pd.TestAttr(Attribute.ARKTS_WRITE_ONLY_PROP) || pd.HasAnno(Anno.ARKTS_WRITE_ONLY)
    if (writeOnly) { pd.EnableAttr(Attribute.ARKTS_WRITE_ONLY_PROP) }
    if (pd.getters.isEmpty()) { InsertPropGetterSignature(pd, marker) }
    if (pd.isVar && pd.setters.isEmpty()) { InsertPropSetterSignature(pd, marker) }
    for (getter in pd.getters) {
        if (writeOnly) { getter.DisableAttr(Attribute.PUBLIC); getter.EnableAttr(Attribute.PRIVATE) }
        if (let Some(fb) <- getter.funcBody && fb.retType.isNone() && let Some(t) <- pd.typeNode) {
            fb.retType = ASTCloner.Clone(t) as Type
        }
    }
    for (setter in pd.setters) {
        if (let Some(fb) <- setter.funcBody && !fb.paramLists.isEmpty() && !fb.paramLists[0].params.isEmpty() &&
            fb.paramLists[0].params[0].typeNode.isNone() && let Some(t) <- pd.typeNode) {
            fb.paramLists[0].params[0].typeNode = ASTCloner.Clone(t) as Type
        }
    }
}

func MemberShapeError(owner: ClassLikeDecl, member: Decl): String {
    let name = member.identifier.Val()
    if (name.startsWith(ARKTS_GENERATED_PREFIX)) { return "member name '" + name + "' is reserved for generated code" }
    let iface = owner is InterfaceDecl
    if (iface && member.TestAttr(Attribute.STATIC)) { return "static member '" + name + "' is not supported" }
    if (!iface && member.TestAttr(Attribute.PRIVATE)) { return "member '" + name + "' must not be private" }
    if (let Some(fd) <- (member as FuncDecl)) {
        if (iface && fd.TestAttr(Attribute.MUT)) { return "mut function '" + name + "' is not supported" }
        if (iface && fd.TestAttr(Attribute.OPERATOR) && name != "[]" && name != "()") {
            return "operator '" + name + "' is not supported; only index and call operators map"
        }
        if (!iface && fd.IsFinalizer()) { return "a finalizer is not supported" }
        if (let Some(fb) <- fd.funcBody) {
            if (fb.body.isSome()) { return "member '" + name + "' must not have a body" }
            for (list in fb.paramLists) {
                for (param in list.params) {
                    if (param.identifier.Val().startsWith(ARKTS_GENERATED_PREFIX)) {
                        return "parameter name '" + param.identifier.Val() + "' is reserved for generated code"
                    }
                }
            }
        } else if (iface) { return "member '" + name + "' has no signature" }
    } else if (let Some(pd) <- (member as PropDecl)) {
        if (iface && (!pd.getters.isEmpty() || !pd.setters.isEmpty())) {
            return "property '" + name + "' must not declare accessors"
        }
        if (iface && (pd.HasAnno(Anno.ARKTS_WRITE_ONLY) || pd.TestAttr(Attribute.ARKTS_WRITE_ONLY_PROP))) { return "@WriteOnly properties are not supported on a foreign interface" }
        for (accessors in [pd.getters, pd.setters]) {
            for (fd in accessors) {
                if (let Some(fb) <- fd.funcBody && fb.body.isSome()) { return "member '" + name + "' must not have a body" }
            }
        }
    } else if (iface) { return "only instance properties and functions are supported" }
    else if (member is VarDecl || member is PrimaryCtorDecl) { return "member variables and primary constructors are not supported" }
    return ""
}

func RefuseClassLike(decl: ClassLikeDecl, diag: DiagnosticEngine, reason: String): Bool {
    let kind = if (decl is ClassDecl) { DiagKindRefactor.sema_arkts_foreign_class_invalid }
        else { DiagKindRefactor.sema_arkts_foreign_interface_invalid }
    DiagnoseRefactor(diag, kind, decl, decl.identifier.Val(), reason).Emit()
    decl.EnableAttr(Attribute.IS_BROKEN)
    return false
}

func CheckWrapperShape(decl: ClassLikeDecl, diag: DiagnosticEngine, imports: SemaImportManager): Bool {
    if (!(decl.generic?.typeParameters.isEmpty() ?? true)) {
        DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_generic_foreign_unsupported, decl, decl.identifier.Val()).Emit()
        decl.EnableAttr(Attribute.IS_BROKEN)
        return false
    }
    if (decl.TestAttr(Attribute.SEALED)) {
        return RefuseClassLike(decl, diag, if (decl is ClassDecl) { "a sealed class is not supported" }
            else { "a sealed interface is not supported" })
    }
    for (member in decl.GetMemberDecls()) {
        let reason = MemberShapeError(decl, member)
        if (!reason.isEmpty()) { return RefuseClassLike(decl, diag, reason) }
    }
    if (decl is ClassDecl && (decl.curFile.isNone() || FindArkTSJSObject(imports, decl.curFile.getOrThrow()).isNone())) {
        return RefuseClassLike(decl, diag, "the wrapper needs the imported declaration 'ohos.ark_interop.JSObject'")
    }
    return true
}

private func ParentPath(t: Type): String {
    if (let Some(r) <- (t as RefType) && r.typeArguments.isEmpty()) { return r.ref.identifier.Val() }
    if (let Some(q) <- (t as QualifiedType) && q.typeArguments.isEmpty() && let Some(base) <- q.baseType) {
        let path = ParentPath(base)
        if (!path.isEmpty() && !q.field.Val().isEmpty()) { return path + "." + q.field.Val() }
    }
    return ""
}

private func InstallClass(cd: ClassDecl, candidates: HashMap<String, Decl>, visiting: HashSet<Decl>,
    imports: SemaImportManager, diag: DiagnosticEngine, sources: SourceManager): Bool {
    if (cd.TestAttr(Attribute.IS_BROKEN)) { return false }
    if (IsArkTSClassWrapper(cd)) { return true }
    if (!visiting.add(cd)) { return false }
    var wrapperParent = false
    let broken = ArrayList<Int64>()
    for (i in 0..cd.inheritedTypes.size) {
        let ty = cd.inheritedTypes[i]
        let path = ParentPath(ty)
        if (path.isEmpty() || cd.curFile.isNone()) { continue }
        var parent = candidates.get(path)
        if (parent.isNone() && let Some(file) <- cd.curFile) {
            if (let Some(dot) <- path.lastIndexOf(".")) {
                let (pkg, conflict) = imports.GetImportedPackageDecl(cd, path[0..dot])
                if (!conflict && let Some(p) <- pkg &&
                    let Some(member) <- imports.GetImportedDecl<Decl>(p.fullPackageName, path[dot+1..])) {
                    let relation = GetPackageRelation(cd.GetFullPackageName(), p.fullPackageName)
                    if (member.TestAttr(Attribute.PUBLIC) || relation == PackageRelation.SAME_PACKAGE ||
                        (member.TestAttr(Attribute.PROTECTED) && relation != PackageRelation.NONE) ||
                        (member.TestAttr(Attribute.INTERNAL) && relation == PackageRelation.CHILD)) { parent = member }
                }
            } else {
                let found = imports.GetImportedDeclsByName(file, path)
                if (found.size == 1) { parent = found[0] }
            }
        }
        if (let Some(p) <- parent && let Some(cls) <- (p as ClassDecl)) {
            if (IsArkTSClassWrapper(cls)) { wrapperParent = true }
            else if (candidates.get(path) == cls && IsArkTSForeignClass(cls)) {
                if (InstallClass(cls, candidates, visiting, imports, diag, sources)) { wrapperParent = true }
                if (cls.TestAttr(Attribute.IS_BROKEN)) { broken.add(i) }
            }
        }
    }
    visiting.remove(cd)
    if (!broken.isEmpty()) {
        for (i in broken.size - 1..-1 : -1) { cd.inheritedTypes.remove(at: broken[i]) }
        cd.EnableAttr(Attribute.IS_BROKEN)
        return false
    }
    if (!InsertArkTSReferenceMembers(cd, wrapperParent, diag, sources, imports)) {
        return RefuseClassLike(cd, diag, "cannot declare the wrapper reference members")
    }
    RemoveForeignModifier(cd)
    cd.EnableAttr(Attribute.ARKTS_CLASS_WRAPPER)
    return true
}

public func PrepareClasses(pkg: Package, diag: DiagnosticEngine, sources: SourceManager, imports: Option<SemaImportManager>): Unit {
    if (!PassEnabled(pkg) || imports.isNone()) { return }
    let mgr = imports.getOrThrow()
    let candidates = HashMap<String, Decl>()
    let survivors = ArrayList<ClassDecl>()
    for (file in pkg.files) {
        for (decl in file.decls) {
            if (!candidates.contains(decl.identifier.Val())) { candidates[decl.identifier.Val()] = decl }
            if (let Some(cd) <- (decl as ClassDecl) && !IsArkTSClassWrapper(cd) && cd.TestAttr(Attribute.FOREIGN) &&
                cd.HasAnno(Anno.ARKTS) && !cd.TestAttr(Attribute.IS_BROKEN) && CheckWrapperShape(cd, diag, mgr)) {
                for (member in cd.GetMemberDecls()) {
                    if (!cd.TestAttr(Attribute.ABSTRACT)) { member.DisableAttr(Attribute.ABSTRACT) }
                    if (let Some(pd) <- (member as PropDecl) && !pd.TestAttr(Attribute.COMPILER_ADD)) {
                        PreparePropertySignatures(pd, Attribute.ARKTS_CLASS_WRAPPER)
                    }
                }
                survivors.add(cd)
            }
        }
    }
    let visiting = HashSet<Decl>()
    for (cd in survivors) { InstallClass(cd, candidates, visiting, mgr, diag, sources) }
}
