// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.BeforeTypeCheck

import std.collection.HashMap
import cjcj::ast.*
import cjcj::ast.AnnotationKind as Anno
import cjcj::basic.{DiagnosticEngine, SourceManager}
import cjcj::modules.SemaImportManager
import cjcj::sema.NativeFFI.ArkTS.Utils.*
import cjcj::utils.GetRootPackageName

private func PrepareInterface(id: InterfaceDecl, file: File, pkg: Package, diag: DiagnosticEngine,
    sources: SourceManager, imports: SemaImportManager): Unit {
    if (!CheckWrapperShape(id, diag, imports)) { return }
    let options = HashMap<String, String>()
    let status = ArkTSDeclOptions(id, options)
    if (status.problem != ArkTSOptionProblem.NONE) {
        DiagnoseArkTSOptionProblem(diag, id, options, status)
        id.EnableAttr(Attribute.IS_BROKEN)
        return
    }
    if (ResolveArkTSModule(id, options, pkg, diag).isNone()) {
        id.EnableAttr(Attribute.IS_BROKEN)
        return
    }
    if (FindArkTSJSObject(imports, file).isNone()) {
        RefuseClassLike(id, diag, "the wrapper needs the imported declaration 'ohos.ark_interop.JSObject'")
        return
    }
    let source = "interface __cj_arkts_support {\n    func " + ARKTS_CLASS_REF_ACCESSOR + "(): JSObject\n}\n"
    let holder = ParseArkTSReferenceHolder(source, id, diag, sources, imports)
    if (holder.isNone() || !(holder.getOrThrow() is InterfaceDecl) || holder.getOrThrow().GetMemberDecls().isEmpty()) {
        RefuseClassLike(id, diag, "cannot declare the wrapper reference accessor")
        return
    }
    let accessor = holder.getOrThrow().GetMemberDecls()[0]
    accessor.EnableAttr(Attribute.COMPILER_ADD)
    InsertArkTSMember(id, accessor)
    RemoveForeignModifier(id)
    for (member in id.GetMemberDecls()) {
        if (member is FuncDecl && !member.TestAttr(Attribute.CONSTRUCTOR)) { member.EnableAttr(Attribute.ABSTRACT) }
        if (let Some(pd) <- (member as PropDecl)) {
            pd.DisableAttr(Attribute.ABSTRACT)
            PreparePropertySignatures(pd, Attribute.ARKTS_INTERFACE_WRAPPER)
        }
    }
    let impl = ClassDecl()
    impl.identifier = SrcIdentifier(ArkTSInterfaceImplName(id))
    impl.identifier.SetPos(id.identifier.Begin(), id.identifier.End())
    impl.begin = id.begin
    impl.end = id.end
    impl.curFile = file
    impl.fullPackageName = pkg.fullPackageName
    impl.moduleName = GetRootPackageName(pkg.fullPackageName)
    for (attr in [Attribute.PUBLIC, Attribute.INTERNAL, Attribute.PROTECTED, Attribute.PRIVATE]) {
        if (id.TestAttr(attr)) { impl.EnableAttr(attr); break }
    }
    impl.EnableAttr(Attribute.COMPILER_ADD)
    impl.EnableAttr(Attribute.ARKTS_INTERFACE_WRAPPER)
    impl.EnableAttr(Attribute.NO_REFLECT_INFO)
    let body = ClassBody()
    body.curFile = file
    body.begin = id.begin
    body.end = id.end
    impl.body = body
    let parent = CreateRefType(id)
    parent.begin = id.begin
    parent.end = id.end
    impl.inheritedTypes.add(parent)
    if (!InsertArkTSReferenceMembers(impl, false, diag, sources, imports)) {
        RefuseClassLike(id, diag, "cannot declare the wrapper reference members")
        return
    }
    InsertArkTSMember(file, impl)
    if (impl.IsExportedDecl()) { imports.GetCjoManager().AddGeneratedDeclToDeclMap(impl) }
    id.EnableAttr(Attribute.ARKTS_INTERFACE_WRAPPER)
}

public func PrepareInterfaces(pkg: Package, diag: DiagnosticEngine, sources: SourceManager,
    imports: Option<SemaImportManager>): Unit {
    if (!PassEnabled(pkg) || imports.isNone()) { return }
    for (file in pkg.files) {
        for (decl in file.decls.toArray()) {
            if (let Some(id) <- (decl as InterfaceDecl) && !id.TestAttr(Attribute.IS_BROKEN) &&
                !IsArkTSPreparedInterface(id) && id.TestAttr(Attribute.FOREIGN) && id.HasAnno(Anno.ARKTS)) {
                PrepareInterface(id, file, pkg, diag, sources, imports.getOrThrow())
            }
        }
    }
}
