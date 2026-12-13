// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.Interop

import std.collection.{ArrayList, HashSet}
import cjcj::ast.*
import cjcj::ast.AnnotationKind as Anno
import cjcj::basic.{DiagnosticEngine, DiagKindRefactor}

public func CheckAnnoRawValue(decl: Decl, annotation: Annotation, diag: DiagnosticEngine): Unit {
    if (!CapabilityEnabled()) { return }
    if (let Some(owner) <- decl.outerDecl && owner is EnumDecl &&
        (owner.HasAnno(Anno.ARKTS) || owner.TestAttr(Attribute.ARKTS)) && decl.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
        if (owner.TestAttr(Attribute.ARKTS_LOWERED) && let Some(fd) <- (decl as FuncDecl) &&
            let Some(fb) <- fd.funcBody) {
            for (list in fb.paramLists) {
                if (!list.params.isEmpty()) {
                    DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_raw_value_payload_ctor, annotation,
                        decl.identifier.Val()).Emit()
                    break
                }
            }
        }
        return
    }
    DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_raw_value_misplaced, annotation, decl.identifier.Val()).Emit()
}

public func ArkTSWriteOnlyProp(decl: Decl): Bool {
    return decl.TestAttr(Attribute.ARKTS_WRITE_ONLY_PROP) || decl.HasAnno(Anno.ARKTS_WRITE_ONLY)
}

public func ArkTSWriteOnlyTargetProp(usage: Node, readThroughLeftValue!: Bool = false): Option<PropDecl> {
    if (!CapabilityEnabled() || (!(usage is MemberAccess) && !(usage is RefExpr)) ||
        (!readThroughLeftValue && usage.TestAttr(Attribute.LEFT_VALUE)) || usage.TestAttr(Attribute.COMPILER_ADD)) {
        return None
    }
    if (let Some(target) <- usage.GetTarget()) {
        var property = target as PropDecl
        if (let Some(fd) <- (target as FuncDecl)) { property = fd.propDecl }
        if (property?.outerDecl?.TestAttr(Attribute.ARKTS_CLASS_WRAPPER) ?? false) { return property }
    }
    return None
}

private func DiagnoseWriteOnlyRead(usage: Node, diag: DiagnosticEngine, readThroughLeftValue: Bool): Unit {
    if (let Some(property) <- ArkTSWriteOnlyTargetProp(usage, readThroughLeftValue: readThroughLeftValue) &&
        ArkTSWriteOnlyProp(property)) {
        DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_write_only_read, usage, property.identifier.Val()).Emit()
    }
}

public func CheckArkTSWriteOnlyCompoundTarget(usage: Node, diag: DiagnosticEngine): Unit {
    DiagnoseWriteOnlyRead(usage, diag, true)
}

public func CheckArkTSWriteOnlyRead(usage: Node, diag: DiagnosticEngine): Unit {
    DiagnoseWriteOnlyRead(usage, diag, false)
}

public func CheckArkTSWriteOnlyUsage(usage: Node, diag: DiagnosticEngine): Unit {
    CheckArkTSWriteOnlyRead(usage, diag)
}

public func ApplyArkTSHasThisType(fd: FuncDecl, diag: DiagnosticEngine): Unit {
    if (!fd.TestAttr(Attribute.ARKTS_HAS_THIS)) { return }
    var at: Node = fd
    for (anno in fd.annotations) {
        if (anno.kind == Anno.ARKTS_HAS_THIS) {
            if (anno.TestAttr(Attribute.IS_BROKEN)) { return }
            at = anno
            break
        }
    }
    DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_has_this_not_supported, at).Emit()
}

public func IsArkTSWrapperDesugarReturn(re: ReturnExpr): Bool {
    if (let Some(fb) <- re.refFuncBody && let Some(fd) <- fb.funcDecl) {
        return fd.TestAttr(Attribute.HAS_INITIAL) && (fd.ownerFunc?.TestAttr(Attribute.ARKTS_FUNCTION_WRAPPER) ?? false)
    }
    return false
}

public func RejectArkTSDeclExtend(ed: ExtendDecl, diag: DiagnosticEngine): Unit {
    if (!ed.TestAttr(Attribute.IS_BROKEN) && let Some(t) <- ed.extendedType && let Some(d) <- Ty.GetDeclOfTy(t.GetTy()) &&
        !d.TestAttr(Attribute.IS_BROKEN) && (d.HasAnno(Anno.ARKTS) || d.TestAttr(Attribute.ARKTS))) {
        DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_decl_cannot_be_extended, ed, d.identifier.Val()).Emit()
        ed.EnableAttr(Attribute.IS_BROKEN)
    }
}

public func ArkTSParent(t: Type): Option<Decl> {
    var target = Ty.GetDeclPtrOfTy(t.GetTy())
    let seen = HashSet<Decl>()
    while (let Some(d) <- target) {
        if (!seen.add(d)) { return None }
        if (let Some(alias) <- (d as TypeAliasDecl)) { target = Ty.GetDeclPtrOfTy(alias.typeNode?.GetTy() ?? None) }
        else { return d }
    }
    return None
}

public func ArkTSForeignAncestor(decl: InheritableDecl): Option<Decl> {
    let pending = ArrayList<InheritableDecl>([decl])
    let seen = HashSet<Decl>()
    while (!pending.isEmpty()) {
        let current = pending.remove(at: pending.size - 1)
        if (!seen.add(current)) { continue }
        for (t in current.inheritedTypes) {
            if (let Some(p) <- ArkTSParent(t)) {
                if (IsArkTSPreparedInterface(p)) { return p }
                if (let Some(parent) <- (p as InheritableDecl)) { pending.add(parent) }
            }
        }
    }
    return None
}

public func RejectArkTSForeignInterfaceExtend(ed: ExtendDecl, diag: DiagnosticEngine): Unit {
    if (!ed.TestAttr(Attribute.IS_BROKEN) && let Some(ancestor) <- ArkTSForeignAncestor(ed)) {
        let ty = ed.extendedType?.GetTy() ?? None
        let target = Ty.GetDeclPtrOfTy(ty)
        if (target?.TestAttr(Attribute.IS_BROKEN) ?? false) { return }
        let name = target?.identifier.Val() ?? if (Ty.IsTyCorrect(ty)) { Ty.ToString(ty) } else { "<extend>" }
        DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_foreign_interface_impl_invalid, ed, name, ancestor.identifier.Val()).Emit()
        ed.EnableAttr(Attribute.IS_BROKEN)
    }
}
