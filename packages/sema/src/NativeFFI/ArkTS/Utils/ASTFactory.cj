// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.Utils

import std.collection.ArrayList
import cjcj::ast.*
import cjcj::basic.{DiagnosticEngine, SourceManager}

private func CreateQualifiedInteropType(pkgName: String, typeName: String): QualifiedType {
    let qt = QualifiedType()
    qt.baseType = CreateRefType(pkgName)
    qt.field = SrcIdentifier(typeName)
    qt.EnableAttr(Attribute.COMPILER_ADD)
    return qt
}

public class ASTFactory {
    public init(_: DiagnosticEngine, _: SourceManager) {}
    public init() {}

    public func CreateEntry(entry: FuncDecl, suffix: String, prefix: String): ArrayList<Decl> {
        let entryFuncName = prefix + "entry_" + suffix
        let ctxName = prefix + "ctx"
        let prevName = prefix + "previous"
        let regName = prefix + "registration_" + suffix

        let params = ArrayList<FuncParam>([
            CreateFuncParam(ctxName, CreateQualifiedInteropType(ARKTS_INTEROP_PACKAGE, "JSContext"), None, None),
            CreateFuncParam("_", CreateQualifiedInteropType(ARKTS_INTEROP_PACKAGE, "JSCallInfo"), None, None)
        ])

        let enterCall = CreateCallExpr(
            CreateMemberAccess(CreateRefExpr(ARKTS_CONTEXT_ABI_PACKAGE), "__cj_arkts_enter"),
            ArrayList<FuncArg>([CreateFuncArg(CreateRefExpr(ctxName))])
        )
        let prevDecl = CreateVarDecl(prevName, enterCall, None)

        let entryRef = RefExpr()
        entryRef.ref.identifier = entry.identifier
        entryRef.ref.target = entry
        entryRef.EnableAttr(Attribute.COMPILER_ADD)
        let callOriginal = CreateCallExpr(entryRef, ArrayList<FuncArg>())

        let undefCall = CreateCallExpr(
            CreateMemberAccess(CreateRefExpr(ctxName), "undefined"),
            ArrayList<FuncArg>()
        )
        let toJsValueCall = CreateCallExpr(
            CreateMemberAccess(undefCall, "toJSValue"),
            ArrayList<FuncArg>()
        )
        let returnExpr = CreateReturnExpr(toJsValueCall)

        let restoreCall = CreateCallExpr(
            CreateMemberAccess(CreateRefExpr(ARKTS_CONTEXT_ABI_PACKAGE), "__cj_arkts_restore"),
            ArrayList<FuncArg>([CreateFuncArg(CreateRefExpr(prevName))])
        )

        let tryExpr = TryExpr()
        tryExpr.EnableAttr(Attribute.COMPILER_ADD)
        tryExpr.tryBlock = CreateBlock(ArrayList<Node>([callOriginal, returnExpr]))
        tryExpr.finallyBlock = CreateBlock(ArrayList<Node>([restoreCall]))

        let wrapperBody = CreateFuncBody(
            ArrayList<FuncParamList>([CreateFuncParamList(params)]),
            CreateQualifiedInteropType(ARKTS_INTEROP_PACKAGE, "JSValue"),
            CreateBlock(ArrayList<Node>([prevDecl, tryExpr])),
            None
        )
        let wrapperDecl = CreateFuncDecl(entryFuncName, wrapperBody, None)
        wrapperDecl.EnableAttr(Attribute.GLOBAL)
        wrapperDecl.EnableAttr(Attribute.COMPILER_ADD)

        let entryNameLit = CreateLitConstExpr(LitConstKind.STRING, entry.identifier.Val())
        entryNameLit.rawString = entry.identifier.Val()
        entryNameLit.EnableAttr(Attribute.COMPILER_ADD)
        let registerCallee = CreateMemberAccess(
            CreateMemberAccess(CreateRefExpr(ARKTS_INTEROP_PACKAGE), "JSModule"),
            "registerFunc"
        )
        let registerCall = CreateCallExpr(registerCallee, ArrayList<FuncArg>([
            CreateFuncArg(entryNameLit),
            CreateFuncArg(CreateRefExpr(entryFuncName))
        ]))
        let regDecl = CreateVarDecl(regName, registerCall, None)
        regDecl.EnableAttr(Attribute.GLOBAL)
        regDecl.EnableAttr(Attribute.COMPILER_ADD)

        let decls = ArrayList<Decl>([wrapperDecl, regDecl])
        for (decl in decls) {
            Walker(decl, visitPre: { node =>
                node.curFile = entry.curFile
                node.begin = entry.begin
                node.end = entry.end
                VisitAction.WALK_CHILDREN
            }).Walk()
            decl.EnableAttr(Attribute.COMPILER_ADD)
        }
        return decls
    }
}
