// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.Utils

import std.collection.ArrayList
import cjcj::ast.*
import cjcj::basic.{DiagnosticEngine, SourceManager}
import cjcj::parse.Parser
import cjcj::parse.ScopeKind as ParserScope

public func ArkTSEntryWrapperSource(suffix: String, prefix!: String = ARKTS_GENERATED_PREFIX): String {
    return "func " + prefix + "entry_" + suffix + "(\n    " + prefix +
        "ctx: ark_interop.JSContext,\n    _: ark_interop.JSCallInfo\n): ark_interop.JSValue {\n    let " + prefix +
        "previous = cj_arkts_context_v1.__cj_arkts_enter(" + prefix +
        "ctx)\n    try {\n        " + prefix + "original()\n        return " + prefix +
        "ctx.undefined().toJSValue()\n    } finally {\n        cj_arkts_context_v1.__cj_arkts_restore(" + prefix +
        "previous)\n    }\n}\n\nlet " + prefix + "registration_" + suffix +
        " = ark_interop.JSModule.registerFunc(\"__entry_name__\", " + prefix + "entry_" + suffix + ")\n"
}

public class ASTFactory {
    private let diag: DiagnosticEngine
    private let sources: SourceManager

    public init(diag: DiagnosticEngine, sources: SourceManager) {
        this.diag = diag
        this.sources = sources
    }

    public func CreateEntry(entry: FuncDecl, suffix: String, prefix: String): ArrayList<Decl> {
        let parser = Parser(ArkTSEntryWrapperSource(suffix, prefix: prefix), diag, sources, pos: entry.begin)
        if (let Some(file) <- entry.curFile) { parser.SetCurFile(file) }
        let decls = parser.ParseTopLevel().decls
        for (decl in decls) {
            Walker(decl, visitPre: { node =>
                node.curFile = entry.curFile
                node.begin = entry.begin
                node.end = entry.end
                if (let Some(lit) <- (node as LitConstExpr) && lit.stringValue == "__entry_name__") {
                    lit.stringValue = entry.identifier.Val()
                }
                if (let Some(re) <- (node as RefExpr) && re.ref.identifier.Val() == prefix + "original") {
                    re.ref.identifier = entry.identifier
                    re.ref.target = entry
                }
                VisitAction.WALK_CHILDREN
            }).Walk()
            decl.EnableAttr(Attribute.COMPILER_ADD)
        }
        return decls
    }

    public func CreateForeignBody(fd: FuncDecl, code: String): Option<Block> {
        let errors = diag.GetErrorCount()
        let parser = Parser(code, diag, sources, pos: fd.begin)
        if (let Some(file) <- fd.curFile) { parser.SetCurFile(file) }
        let decl = parser.ParseDecl(ParserScope.TOPLEVEL)
        if (diag.GetErrorCount() == errors && let Some(wrapper) <- (decl as FuncDecl) &&
            let Some(fb) <- wrapper.funcBody) { return fb.body }
        return None
    }
}
