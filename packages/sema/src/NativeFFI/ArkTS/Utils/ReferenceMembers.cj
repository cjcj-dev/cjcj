// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.Utils

import std.collection.ArrayList
import cjcj::ast.*
import cjcj::basic.{DiagnosticEngine, Position, SourceManager}
import cjcj::modules.SemaImportManager
import cjcj::utils.GetRootPackageName

public func FindArkTSJSObject(imports: SemaImportManager, file: File): Option<Decl> {
    for (decl in imports.GetImportedDeclsByName(file, "JSObject")) {
        if (decl.fullPackageName == ARKTS_INTEROP_FULL_PACKAGE) { return decl }
    }
    return None
}

public func CreateArkTSJSObjectType(jsObject: Decl): RefType {
    let rt = CreateRefType("JSObject")
    rt.ref.target = jsObject
    if (let Some(ty) <- jsObject.GetTy()) { rt.SetTy(ty) }
    return rt
}

public func CreateArkTSReferenceAccessor(owner: InterfaceDecl, imports: SemaImportManager): Option<FuncDecl> {
    let file = owner.curFile ?? return None
    let jsObject = FindArkTSJSObject(imports, file) ?? return None
    let fb = CreateFuncBody(ArrayList<FuncParamList>([CreateFuncParamList(ArrayList<FuncParam>())]),
        CreateArkTSJSObjectType(jsObject), None, None)
    let fd = CreateFuncDecl(ARKTS_CLASS_REF_ACCESSOR, fb, None)
    fd.EnableAttr(Attribute.PUBLIC)
    fd.EnableAttr(Attribute.ABSTRACT)
    fd.EnableAttr(Attribute.COMPILER_ADD)
    return fd
}

public func InsertArkTSReferenceMembers(cd: ClassDecl, wrapperParent: Bool, _: DiagnosticEngine,
    _: SourceManager, imports: SemaImportManager): Bool {
    let file = cd.curFile ?? return false
    let jsObject = FindArkTSJSObject(imports, file) ?? return false
    if (!wrapperParent) {
        let field = VarDecl()
        field.identifier = SrcIdentifier(ARKTS_CLASS_REF_FIELD)
        field.isVar = true
        field.typeNode = CreateArkTSJSObjectType(jsObject)
        field.EnableAttr(Attribute.PRIVATE)
        field.EnableAttr(Attribute.COMPILER_ADD)
        InsertArkTSMember(cd, field)
    }
    for (thunk in [false, true]) {
        let paramType: Type = if (thunk) {
            let ft = FuncType()
            ft.retType = CreateArkTSJSObjectType(jsObject)
            ft.EnableAttr(Attribute.COMPILER_ADD)
            ft
        } else {
            CreateArkTSJSObjectType(jsObject)
        }
        let params = ArrayList<FuncParam>([
            CreateFuncParam(ARKTS_CLASS_CTOR_PARAM, paramType, None, None),
            CreateFuncParam("_", PrimitiveType("Unit"), None, None)
        ])
        let stmt: Node = if (wrapperParent) {
            CreateCallExpr(CreateRefExpr("super"), ArrayList<FuncArg>([
                CreateFuncArg(CreateRefExpr(ARKTS_CLASS_CTOR_PARAM)),
                CreateFuncArg(CreateUnitExpr())
            ]))
        } else {
            let rhs: Expr = if (thunk) {
                CreateCallExpr(CreateRefExpr(ARKTS_CLASS_CTOR_PARAM), ArrayList<FuncArg>())
            } else {
                CreateRefExpr(ARKTS_CLASS_CTOR_PARAM)
            }
            CreateAssignExpr(CreateMemberAccess(CreateRefExpr("this"), ARKTS_CLASS_REF_FIELD), rhs)
        }
        let ctorBody = CreateFuncBody(ArrayList<FuncParamList>([CreateFuncParamList(params)]), None,
            CreateBlock(ArrayList<Node>([stmt])), None)
        let ctor = CreateFuncDecl("init", ctorBody, None)
        ctor.EnableAttr(Attribute.PUBLIC)
        ctor.EnableAttr(Attribute.CONSTRUCTOR)
        ctor.EnableAttr(Attribute.COMPILER_ADD)
        InsertArkTSMember(cd, ctor)
    }
    if (!wrapperParent) {
        let accessorBody = CreateFuncBody(
            ArrayList<FuncParamList>([CreateFuncParamList(ArrayList<FuncParam>())]),
            CreateArkTSJSObjectType(jsObject),
            CreateBlock(ArrayList<Node>([
                CreateReturnExpr(CreateMemberAccess(CreateRefExpr("this"), ARKTS_CLASS_REF_FIELD))
            ])),
            None
        )
        let accessor = CreateFuncDecl(ARKTS_CLASS_REF_ACCESSOR, accessorBody, None)
        accessor.EnableAttr(Attribute.PUBLIC)
        accessor.EnableAttr(Attribute.COMPILER_ADD)
        InsertArkTSMember(cd, accessor)
    }
    return true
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
