// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.Utils

import cjcj::ast.*
import cjcj::basic.{DiagnosticEngine, SourceManager}
import cjcj::modules.SemaImportManager
import cjcj::parse.Parser
import cjcj::basic.Position
import cjcj::utils.GetRootPackageName

public func FindArkTSJSObject(imports: SemaImportManager, file: File): Option<Decl> {
    for (decl in imports.GetImportedDeclsByName(file, "JSObject")) {
        if (decl.fullPackageName == ARKTS_INTEROP_FULL_PACKAGE) { return decl }
    }
    return None
}

public func ParseArkTSReferenceHolder(code: String, anchor: Decl, diag: DiagnosticEngine,
    sources: SourceManager, imports: SemaImportManager): Option<Decl> {
    let errors = diag.GetErrorCount()
    if (let Some(file) <- anchor.curFile) {
        let holder = Parser(code, diag, sources, pos: anchor.begin).SetCurFile(file).ParseTopLevel()
        if (holder.decls.isEmpty() || errors != diag.GetErrorCount()) { return None }
        if (let Some(jsObject) <- FindArkTSJSObject(imports, file)) {
            Walker(holder.decls[0], visitPre: { node =>
                if (let Some(rt) <- (node as RefType) && rt.ref.target.isNone() && rt.ref.identifier.Val() == "JSObject") {
                    rt.ref.target = jsObject
                    if (let Some(ty) <- jsObject.GetTy()) { rt.SetTy(ty) }
                }
                VisitAction.WALK_CHILDREN
            }).Walk()
            return holder.decls[0]
        }
    }
    return None
}

public func InsertArkTSReferenceMembers(cd: ClassDecl, wrapperParent: Bool, diag: DiagnosticEngine,
    sources: SourceManager, imports: SemaImportManager): Bool {
    var code = "class __cj_arkts_support {\n"
    if (!wrapperParent) { code += "    private var " + ARKTS_CLASS_REF_FIELD + ": JSObject\n" }
    for (thunk in [false, true]) {
        let ty = if (thunk) { "() -> JSObject" } else { "JSObject" }
        code += "    public init(" + ARKTS_CLASS_CTOR_PARAM + ": " + ty + ", _: Unit) {\n"
        if (wrapperParent) { code += "        super(" + ARKTS_CLASS_CTOR_PARAM + ", ())\n" }
        else {
            let value = ARKTS_CLASS_CTOR_PARAM + if (thunk) { "()" } else { "" }
            code += "        this." + ARKTS_CLASS_REF_FIELD + " = " + value + "\n"
        }
        code += "    }\n"
    }
    if (!wrapperParent) {
        code += "    public func " + ARKTS_CLASS_REF_ACCESSOR + "(): JSObject {\n        return this." +
            ARKTS_CLASS_REF_FIELD + "\n    }\n"
    }
    if (let Some(holder) <- ParseArkTSReferenceHolder(code + "}\n", cd, diag, sources, imports) &&
        let Some(cls) <- (holder as ClassDecl) && let Some(body) <- cls.body) {
        for (member in body.decls) {
            member.EnableAttr(Attribute.COMPILER_ADD)
            InsertArkTSMember(cd, member)
        }
        return true
    }
    return false
}

private func BindGenerated(decl: Decl, file: Option<File>, pkg: String, pos: Position): Unit {
    let moduleName = GetRootPackageName(pkg)
    Walker(decl, visitPre: { node =>
        node.curFile = file
        node.begin = pos
        node.end = pos
        if (let Some(d) <- (node as Decl)) {
            d.fullPackageName = pkg
            d.moduleName = moduleName
            if (d.identifier.ZeroPos()) { d.identifier.SetPos(pos, pos) }
        }
        VisitAction.WALK_CHILDREN
    }).Walk()
}

public func InsertArkTSMember(owner: ClassLikeDecl, decl: Decl): Unit {
    decl.outerDecl = owner
    decl.EnableAttr(Attribute.IN_CLASSLIKE)
    if (let Some(fd) <- (decl as FuncDecl) && let Some(fb) <- fd.funcBody) { fb.parentClassLike = owner }
    BindGenerated(decl, owner.curFile, owner.GetFullPackageName(), owner.end)
    owner.GetMemberDecls().add(decl)
}

public func InsertArkTSMember(file: File, decl: Decl): Unit {
    BindGenerated(decl, file, file.curPackage?.fullPackageName ?? decl.fullPackageName, file.end)
    file.decls.add(decl)
}
