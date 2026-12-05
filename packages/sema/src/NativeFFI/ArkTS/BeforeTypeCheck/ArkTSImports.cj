// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.BeforeTypeCheck

import std.collection.ArrayList
import cjcj::ast.*
import cjcj::ast.AnnotationKind as Anno
import cjcj::basic.{DiagnosticEngine, SourceManager}
import cjcj::lex.{Lexer, TokenKind}
import cjcj::sema.NativeFFI.ArkTS.Utils.*

public func FileBindsPackageName(file: File, pkg: String): Bool {
    for (spec in file.imports) {
        let content = spec.content
        if (!spec.IsImportAll() && !spec.IsImportMulti() && content.aliasName.Empty() &&
            content.GetImportedPackageName() == pkg) { return true }
    }
    return false
}

private func SourceUsesArkTSAnnotation(file: File, diag: DiagnosticEngine, sm: SourceManager): Bool {
    if (file.begin.IsZero() || !file.decls.isEmpty()) { return false }
    let src = sm.GetSource(file.begin.fileID)
    if (src.buffer.isEmpty()) { return false }
    let lexer = Lexer(file.begin.fileID, src.buffer, diag, sm)
    var afterAt = false
    var token = lexer.Next()
    while (token.kind != TokenKind.END) {
        if (token.kind != TokenKind.COMMENT) {
            if (afterAt && token.kind == TokenKind.IDENTIFIER && token.Value() == "ArkTS") { return true }
            afterAt = token.kind == TokenKind.AT
        }
        token = lexer.Next()
    }
    return false
}

private func ImportPresent(file: File, pkg: String, member: String, alias: String): Bool {
    if (member.isEmpty()) { return FileBindsPackageName(file, pkg) }
    for (spec in file.imports) {
        let c = spec.content
        if (alias.isEmpty()) {
            if (spec.IsImportSingle() && c.aliasName.Empty() && c.identifier.Val() == member &&
                c.GetImportedPackageName() == pkg + "." + member) { return true }
        } else {
            if (c.aliasName.Val() == alias) { return true }
            for (item in c.items) { if (item.aliasName.Val() == alias) { return true } }
        }
    }
    return false
}

private func MakeImport(pkg: String, member: String, alias: String): ImportSpec {
    if (!member.isEmpty()) { return CreateImportSpec(pkg, member, alias) }
    if (let Some(dot) <- pkg.lastIndexOf(".")) { return CreateImportSpec(pkg[0..dot], pkg[dot + 1..], "") }
    let spec = ImportSpec()
    spec.content.identifier = Identifier(pkg)
    spec.EnableAttr(Attribute.COMPILER_ADD)
    spec.EnableAttr(Attribute.IMPLICIT_ADD)
    spec.EnableAttr(Attribute.PRIVATE)
    return spec
}

// The caller owns the CJO search path and can resolve packages before loading them.
public func AddArkTSInteropImports(packages: ArrayList<Package>, experimental: Bool,
    diag: DiagnosticEngine, sources: Option<SourceManager>, resolvable: (String) -> Bool): Unit {
    if (!experimental) { return }
    let rows = [(ARKTS_INTEROP_FULL_PACKAGE, "", ""), (ARKTS_CONTEXT_ABI_FULL_PACKAGE, "", ""),
        (ARKTS_CORE_PACKAGE, ARKTS_CONVERSION_EXCEPTION, ""), (ARKTS_LANGUAGE_PACKAGE, ARKTS_RUNTIME_EXCEPTION, ""),
        (ARKTS_LANGUAGE_PACKAGE, ARKTS_BUSINESS_EXCEPTION, ""),
        (ARKTS_CORE_PACKAGE, ARKTS_CONVERSION_EXCEPTION, ARKTS_CONVERSION_ALIAS),
        ("std.math.numeric", "BigInt", "__cj_arkts_BigInt"), ("std.convert", "Parsable", ""),
        (ARKTS_CONTEXT_ABI_FULL_PACKAGE, ARKTS_CONTEXT_CURRENT, "")]
    for (pkg in packages) {
        if (pkg.fullPackageName == ARKTS_PRESET_PACKAGE) { continue }
        for (file in pkg.files) {
            let first = ArrayList<Annotation>()
            Walker(file, visitPre: { node =>
                if (let Some(annotation) <- (node as Annotation) && annotation.kind == Anno.ARKTS) {
                    first.add(annotation)
                    return VisitAction.STOP_NOW
                }
                VisitAction.WALK_CHILDREN
            }).Walk()
            if (first.isEmpty()) {
                let sm = sources ?? continue
                if (!SourceUsesArkTSAnnotation(file, diag, sm)) { continue }
            }
            let anchor: Node = if (!first.isEmpty() && !first[0].begin.IsZero() && !first[0].end.IsZero()) {
                first[0]
            } else { file }
            for ((name, member, alias) in rows) {
                if (pkg.fullPackageName == name || ImportPresent(file, name, member, alias) || !resolvable(name)) {
                    continue
                }
                let spec = MakeImport(name, member, alias)
                spec.begin = anchor.begin
                spec.end = anchor.end
                spec.importPos = anchor.begin
                spec.content.begin = anchor.begin
                spec.content.end = anchor.end
                spec.content.identifier.SetPos(anchor.begin, anchor.end)
                for (_ in spec.content.prefixPaths) {
                    spec.content.prefixPoses.add(anchor.begin)
                    spec.content.prefixDotPoses.add(anchor.begin)
                }
                spec.curFile = file
                spec.content.curFile = file
                spec.isCompilerInjectedImport = true
                spec.hidesFromNameLookup = !member.isEmpty()
                if (alias.isEmpty() && (member.isEmpty() || member == ARKTS_CONVERSION_EXCEPTION ||
                    member == ARKTS_RUNTIME_EXCEPTION || member == ARKTS_BUSINESS_EXCEPTION)) {
                    spec.implicitDependencyPackage = name
                }
                file.imports.add(spec)
            }
        }
    }
}
