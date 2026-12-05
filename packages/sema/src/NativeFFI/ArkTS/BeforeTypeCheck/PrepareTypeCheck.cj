// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.BeforeTypeCheck

import std.collection.*
import cjcj::ast.*
import cjcj::basic.{DiagnosticEngine, DiagKindRefactor, SourceManager}
import cjcj::mangle.ASTMangler
import cjcj::modules.SemaImportManager
import cjcj::sema.NativeFFI.ArkTS.Utils.*

private func CalleeName(call: CallExpr): String {
    if (let Some(e) <- call.baseFunc) {
        if (let Some(re) <- (e as RefExpr)) { return re.ref.identifier.Val() }
        if (let Some(access) <- (e as MemberAccess)) { return access.field.Val() }
    }
    return ""
}

private func ArgRef(call: CallExpr, index: Int64, decl: Decl): Bool {
    if (index < call.args.size && let Some(e) <- call.args[index].expr && let Some(re) <- (e as RefExpr)) {
        return re.ref.identifier.Val() == decl.identifier.Val() && (re.ref.target.isNone() || re.ref.target == decl)
    }
    return false
}

private func CallsSource(wrapper: FuncDecl, entry: FuncDecl): Bool {
    if (let Some(fb) <- wrapper.funcBody && let Some(block) <- fb.body && block.body.size == 2 &&
        fb.paramLists.size == 1 && fb.paramLists[0].params.size == 2 && let Some(previous) <- (block.body[0] as VarDecl) &&
        let Some(guarded) <- (block.body[1] as TryExpr) && guarded.catchBlocks.isEmpty() &&
        let Some(work) <- guarded.tryBlock && work.body.size == 2 && work.body[1] is ReturnExpr &&
        let Some(cleanup) <- guarded.finallyBlock && cleanup.body.size == 1 &&
        let Some(initExpr) <- previous.initializer && let Some(enter) <- (initExpr as CallExpr) &&
        let Some(restore) <- (cleanup.body[0] as CallExpr) && let Some(call) <- (work.body[0] as CallExpr) &&
        let Some(baseExpr) <- call.baseFunc && let Some(re) <- (baseExpr as RefExpr)) {
        let enterName = CalleeName(enter)
        let restoreName = CalleeName(restore)
        return (enterName == "__cj_arkts_enter" || enterName == "__cj_arkts_enter_scope") &&
            (restoreName == "__cj_arkts_restore" || restoreName == "__cj_arkts_restore_scope") &&
            enter.args.size == 1 && restore.args.size == 1 && ArgRef(enter, 0, fb.paramLists[0].params[0]) &&
            ArgRef(restore, 0, previous) && re.ref.identifier.Val() == entry.identifier.Val() &&
            re.ref.identifier.Begin() == entry.identifier.Begin() && re.ref.identifier.End() == entry.identifier.End() &&
            (re.ref.target.isNone() || re.ref.target == entry)
    }
    return false
}

private func AlreadyGenerated(roots: HashMap<String, Decl>, entry: FuncDecl, suffix: String): Bool {
    if (let Some(a) <- roots.get(ARKTS_GENERATED_PREFIX + "entry_" + suffix) &&
        let Some(b) <- roots.get(ARKTS_GENERATED_PREFIX + "registration_" + suffix) &&
        a.curFile == entry.curFile && b.curFile == entry.curFile && a.begin == entry.begin && b.begin == entry.begin &&
        a.end == entry.end && b.end == entry.end && let Some(fd) <- (a as FuncDecl) && CallsSource(fd, entry) &&
        let Some(vd) <- (b as VarDecl) && let Some(initExpr) <- vd.initializer && let Some(call) <- (initExpr as CallExpr) &&
        call.args.size == 2 && let Some(e) <- call.args[0].expr && let Some(lit) <- (e as LitConstExpr)) {
        return lit.kind == LitConstKind.STRING && lit.stringValue == entry.identifier.Val() && ArgRef(call, 1, fd)
    }
    return false
}

public func PrepareTypeCheck(pkg: Package, diag: DiagnosticEngine, sources: SourceManager,
    imports!: Option<SemaImportManager> = None): Unit {
    if (!PassEnabled(pkg)) { return }
    DiagnoseArkTSHasThis(pkg, diag)
    DiagnoseArkTSWriteOnlyPlacement(pkg, diag)
    PrepareClasses(pkg, diag, sources, imports)
    PrepareInterfaces(pkg, diag, sources, imports)
    for (file in pkg.files) {
        for (decl in file.decls) {
            if (let Some(fd) <- (decl as FuncDecl) && IsArkTSForeignFunction(fd) && !fd.TestAttr(Attribute.IS_BROKEN)) {
                fd.EnableAttr(Attribute.ARKTS_FUNCTION_WRAPPER)
                fd.DisableAttr(Attribute.C)
                fd.DisableAttr(Attribute.NO_MANGLE)
                if (let Some(fb) <- fd.funcBody) { fb.DisableAttr(Attribute.C) }
                RemoveForeignModifier(fd)
            }
        }
    }
    DiagnoseArkTSDeclarations(pkg, diag)
    let factory = ASTFactory(diag, sources)
    let mangler = ASTMangler(pkg.fullPackageName)
    var index: Int64 = 0
    for (file in pkg.files) {
        let existing = HashMap<String, Decl>()
        for (decl in file.decls) {
            if (decl.TestAttr(Attribute.COMPILER_ADD)) { existing[decl.identifier.Val()] = decl }
        }
        for (decl in file.decls.toArray()) {
            if (let Some(fd) <- (decl as FuncDecl) && IsArkTSEntry(fd) && fd.TestAttr(Attribute.PUBLIC) &&
                !fd.TestAttr(Attribute.IS_BROKEN)) {
                let suffix = index.toString()
                index++
                if (imports.isSome() && (!FileBindsPackageName(file, ARKTS_INTEROP_FULL_PACKAGE) ||
                    !FileBindsPackageName(file, ARKTS_CONTEXT_ABI_FULL_PACKAGE))) {
                    let b = DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_foreign_support_unavailable, fd, fd.identifier.Val())
                    b.AddNote("the entry registration requires 'ohos.ark_interop' and 'cj_arkts_context_v1' imports")
                    b.Emit()
                    continue
                }
                if (AlreadyGenerated(existing, fd, suffix)) { continue }
                for (item in factory.CreateEntry(fd, suffix, ARKTS_GENERATED_PREFIX)) {
                    item.rawMangleName = mangler.Mangle(item)
                    item.toBeCompiled = true
                    file.decls.add(item)
                }
            }
        }
    }
}
