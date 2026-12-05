// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.BeforeTypeCheck

import std.collection.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as Anno
import cjcj::basic.{DiagnosticEngine, DiagKindRefactor}
import cjcj::modules.SemaImportManager
import cjcj::parse.IsArkTSOnlyAnnotationKind
import cjcj::sema.NativeFFI.ArkTS.Utils.*

public func DiagnoseCapabilityGate(pkg: Package, diag: DiagnosticEngine, experimentalGate: Bool): Unit {
    if (pkg.TestAttr(Attribute.IMPORTED)) { return }
    let kind = if (experimentalGate) { DiagKindRefactor.sema_arkts_requires_experimental }
        else { DiagKindRefactor.sema_arkts_requires_ohos_target }
    for (file in pkg.files) {
        Walker(file, visitPre: { node =>
            if (let Some(anno) <- (node as Annotation) && IsArkTSOnlyAnnotationKind(anno.kind)) {
                DiagnoseRefactor(diag, kind, anno).Emit()
                return VisitAction.STOP_NOW
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
    }
}

private func VisitSourceDecls(pkg: Package, visit: (Decl) -> Unit): Unit {
    if (pkg.TestAttr(Attribute.IMPORTED)) { return }
    for (file in pkg.files) {
        Walker(file, visitPre: { node =>
            if (let Some(decl) <- (node as Decl) && !decl.TestAnyAttr(Attribute.COMPILER_ADD, Attribute.IS_BROKEN)) {
                visit(decl)
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
    }
}

private func PlacementKind(decl: Decl, top: Bool): String {
    match (decl.astKind) {
        case ASTKind.FUNC_DECL =>
            if (top) { "" } else if (decl.outerDecl?.IsClassLikeDecl() ?? false) { "a class member" } else { "a local function" }
        case ASTKind.VAR_DECL =>
            if (top) { "" } else if (decl.outerDecl?.IsNominalDecl() ?? false) { "a class member" } else { "a local variable" }
        case ASTKind.STRUCT_DECL => "a struct"
        case ASTKind.TYPE_ALIAS_DECL => "a type alias"
        case ASTKind.EXTEND_DECL => "an extend"
        case ASTKind.MACRO_DECL => "a macro"
        case ASTKind.PROP_DECL | ASTKind.PRIMARY_CTOR_DECL => "a class member"
        case ASTKind.FUNC_PARAM => "a function parameter"
        case _ => ""
    }
}

private func OnlyModule(annotation: Annotation): Bool {
    if (annotation.args.size != 1 || annotation.args[0].name.Val() != "module") { return false }
    if (let Some(e) <- annotation.args[0].expr && let Some(lit) <- (e as LitConstExpr)) {
        return lit.kind == LitConstKind.STRING && !lit.stringValue.trimAscii().isEmpty()
    }
    return false
}

private func DiagnoseEntry(fd: FuncDecl, fb: FuncBody, pkg: Package, names: HashSet<String>,
    diag: DiagnosticEngine): Unit {
    let name = fd.identifier.Val()
    if (!(fb.generic?.typeParameters.isEmpty() ?? true)) {
        diag.DiagnoseRefactor(DiagKindRefactor.sema_arkts_foreign_function_generic, fd.identifier.Begin(), name).Emit()
        fd.EnableAttr(Attribute.IS_BROKEN)
        return
    }
    var reason = ""
    var annotation: Option<Annotation> = None
    for (a in fd.annotations) { if (a.kind == Anno.ARKTS) { annotation = a; break } }
    if (fb.paramLists.size != 1 || !fb.paramLists[0].params.isEmpty()) { reason = "it declares parameters" }
    else if (fb.retType.isNone() || !((fb.retType.getOrThrow() as PrimitiveType)?.str == "Unit")) {
        reason = "it does not declare an explicit 'Unit' return type"
    } else if (let Some(a) <- annotation && !a.args.isEmpty() && !OnlyModule(a)) {
        reason = "it declares options other than 'module'"
    }
    if (!reason.isEmpty()) {
        let b = DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_entry_shape_not_supported, fd, name, reason)
        b.AddNote("this release implements only the minimal entry shape: a public parameterless function with an explicit 'Unit' return type")
        b.Emit()
    } else if (let Some(a) <- annotation && OnlyModule(a)) {
        DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_option_module_only_foreign, a.args[0].expr.getOrThrow(), name).Emit()
    } else if (!names.add(name)) {
        let b = DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_entry_name_duplicated, fd, name, pkg.fullPackageName)
        b.AddNote("entry names are registered with JSModule.registerFunc")
        b.Emit()
    } else { return }
    fd.EnableAttr(Attribute.IS_BROKEN)
}

public func DiagnoseArkTSDeclarations(pkg: Package, diag: DiagnosticEngine): Unit {
    if (pkg.TestAttr(Attribute.IMPORTED)) { return }
    let roots = HashSet<Decl>()
    let entries = ArrayList<FuncDecl>()
    let names = HashSet<String>()
    for (file in pkg.files) {
        for (decl in file.decls) {
            roots.add(decl)
            if (let Some(fd) <- (decl as FuncDecl) && IsArkTSEntry(fd) && fd.TestAttr(Attribute.PUBLIC)) {
                entries.add(fd)
                if (!fd.TestAttr(Attribute.IS_BROKEN) && let Some(fb) <- fd.funcBody) {
                    DiagnoseEntry(fd, fb, pkg, names, diag)
                }
            }
        }
    }
    VisitSourceDecls(pkg, { decl =>
        if (decl.TestAnyAttr(Attribute.FOREIGN, Attribute.ARKTS_LOWERED, Attribute.ARKTS_FUNCTION_WRAPPER) ||
            decl.TestAnyAttr(Attribute.ARKTS_CLASS_WRAPPER, Attribute.ARKTS_INTERFACE_WRAPPER)) { return }
        if (let Some(annos) <- decl.GetAnnotationsOrNone()) {
            for (anno in annos) {
                if (anno.kind != Anno.ARKTS) { continue }
                let top = roots.contains(decl)
                let kind = PlacementKind(decl, top)
                if (!kind.isEmpty()) {
                    let display = if (let Some(ed) <- (decl as ExtendDecl) && let Some(t) <- ed.extendedType) {
                        t.ToString()
                    } else { decl.identifier.Val() }
                    DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_annotation_placement_invalid, anno, kind, display).Emit()
                } else if (top && (decl is FuncDecl || decl is ClassDecl || decl is InterfaceDecl || decl.astKind == ASTKind.VAR_DECL) &&
                    !(decl is FuncDecl && IsArkTSEntry((decl as FuncDecl).getOrThrow())) &&
                    CheckArkTSOptionLayer(anno).problem == ArkTSOptionProblem.NONE) {
                    for (arg in anno.args) {
                        if (arg.name.Val() != "module") { continue }
                        if (let Some(expr) <- arg.expr && let Some(lit) <- (expr as LitConstExpr) &&
                            lit.kind == LitConstKind.STRING && !ArkTSOptionValueEmpty(lit.stringValue)) {
                            DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_option_module_only_foreign, expr,
                                decl.identifier.Val()).Emit()
                        }
                        break
                    }
                }
                break
            }
        }
    })
    if (entries.isEmpty()) { return }
    var conflict = false
    for (file in pkg.files) {
        for (decl in file.decls) {
            let name = decl.identifier.Val()
            if (!decl.TestAttr(Attribute.COMPILER_ADD) && (name.startsWith(ARKTS_GENERATED_PREFIX + "entry_") ||
                name.startsWith(ARKTS_GENERATED_PREFIX + "registration_"))) {
                let b = DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_entry_generated_name_conflict, decl, name)
                b.AddNote("generated entry declarations are reserved by the compiler")
                b.Emit()
                conflict = true
            }
        }
    }
    if (conflict) { for (fd in entries) { fd.EnableAttr(Attribute.IS_BROKEN) } }
}

private func HasThisPlacement(decl: Decl): String {
    match (decl.astKind) {
        case ASTKind.FUNC_DECL => "a function that is not an '@ArkTS' foreign function"
        case ASTKind.CLASS_DECL => "a class declaration"
        case ASTKind.INTERFACE_DECL => "an interface declaration"
        case ASTKind.STRUCT_DECL => "a struct declaration"
        case ASTKind.ENUM_DECL => "an enum declaration"
        case ASTKind.VAR_DECL => "a variable declaration"
        case ASTKind.PROP_DECL => "a property declaration"
        case ASTKind.FUNC_PARAM => "a function parameter"
        case ASTKind.TYPE_ALIAS_DECL => "a type alias"
        case _ => "this declaration"
    }
}

private func IsTypeReference(expr: Option<Expr>): Bool {
    if (let Some(e) <- expr) {
        if (e is RefExpr) { return true }
        if (let Some(access) <- (e as MemberAccess)) { return IsTypeReference(access.baseExpr) }
    }
    return false
}

public func DiagnoseArkTSHasThis(pkg: Package, diag: DiagnosticEngine): Unit {
    let names = HashMap<String, Int64>()
    for (file in pkg.files) {
        for (decl in file.decls) {
            if (decl is FuncDecl && !decl.TestAnyAttr(Attribute.IS_BROKEN, Attribute.COMPILER_ADD)) {
                let name = decl.identifier.Val()
                names[name] = (names.get(name) ?? 0) + 1
            }
        }
    }
    VisitSourceDecls(pkg, { decl =>
        if (!decl.HasAnno(Anno.ARKTS_HAS_THIS)) { return }
        for (anno in decl.annotations) {
            if (anno.kind != Anno.ARKTS_HAS_THIS || anno.TestAttr(Attribute.IS_BROKEN)) { continue }
            if (decl.TestAttr(Attribute.ARKTS_FUNCTION_WRAPPER)) { decl.EnableAttr(Attribute.ARKTS_HAS_THIS); break }
            if (!(decl is FuncDecl) || !IsArkTSForeignFunction((decl as FuncDecl).getOrThrow())) {
                DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_has_this_placement_invalid, anno, HasThisPlacement(decl)).Emit()
            } else if (IsGlobalVar(decl)) {
                DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_has_this_global_var_conflict, anno).Emit()
            } else if (anno.args.size == 1 && anno.args[0].name.Empty() && IsTypeReference(anno.args[0].expr)) {
                if ((names.get(decl.identifier.Val()) ?? 0) <= 1) { decl.EnableAttr(Attribute.ARKTS_HAS_THIS); break }
                DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_has_this_overload_conflict, anno, decl.identifier.Val()).Emit()
                decl.EnableAttr(Attribute.IS_BROKEN)
            }
            anno.EnableAttr(Attribute.IS_BROKEN)
            break
        }
    })
}

public func ValidateArkTSHasThisTypes(pkg: Package, diag: DiagnosticEngine, imports: Option<SemaImportManager>): Unit {
    if (!PassEnabled(pkg)) { return }
    VisitSourceDecls(pkg, { decl =>
        if (!decl.TestAttr(Attribute.ARKTS_HAS_THIS)) { return }
        for (anno in decl.annotations) {
            if (anno.kind == Anno.ARKTS_HAS_THIS && !anno.TestAttr(Attribute.IS_BROKEN) && anno.args.size == 1 &&
                anno.args[0].name.Empty() && let Some(e) <- anno.args[0].expr) {
                if (ArkTSClassifyType(e.GetTy(), imports: imports).kind != ArkTSTypeKind.REFERENCE) {
                    DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_has_this_type_unsupported, anno.args[0], e.ToString()).Emit()
                    anno.EnableAttr(Attribute.IS_BROKEN)
                }
                break
            }
        }
    })
}

public func DiagnoseArkTSWriteOnlyPlacement(pkg: Package, diag: DiagnosticEngine): Unit {
    VisitSourceDecls(pkg, { decl =>
        if (decl.TestAnyAttr(Attribute.ENUM_CONSTRUCTOR, Attribute.ARKTS_CLASS_WRAPPER, Attribute.ARKTS_INTERFACE_WRAPPER) ||
            decl.TestAnyAttr(Attribute.ARKTS_FUNCTION_WRAPPER, Attribute.ARKTS_LOWERED) ||
            !decl.HasAnno(Anno.ARKTS_WRITE_ONLY)) { return }
        let owner = decl.outerDecl
        let reason = if (!(decl is PropDecl)) { "only a property member can be annotated with '@WriteOnly'" }
            else if (owner.isNone() || !(owner.getOrThrow() is ClassLikeDecl) || !owner.getOrThrow().HasAnno(Anno.ARKTS)) {
                "only a member of an '@ArkTS' class or interface can be annotated with '@WriteOnly'"
            } else if (!(decl as PropDecl).getOrThrow().isVar) { "a write-only property must be declared as 'mut prop'" }
            else { "" }
        if (reason.isEmpty()) { return }
        for (anno in decl.annotations) {
            if (anno.kind == Anno.ARKTS_WRITE_ONLY && !anno.TestAttr(Attribute.IS_BROKEN)) {
                DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_write_only_placement_invalid, anno, reason).Emit()
                anno.EnableAttr(Attribute.IS_BROKEN)
                if (let Some(o) <- owner && ((o is ClassDecl && IsArkTSForeignClass((o as ClassDecl).getOrThrow())) ||
                    (o is InterfaceDecl && IsArkTSForeignInterface((o as InterfaceDecl).getOrThrow())))) {
                    o.EnableAttr(Attribute.IS_BROKEN)
                }
                break
            }
        }
    })
}
