package cjcj::sema.InheritanceChecker

import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::basic.{DiagnosticEngine, DiagKindRefactor, MakeRange}
import cjcj::sema.*
import cjcj::sema.NativeFFI.{GetAnnotation, GetForeignNameAnnotation}
import cjcj::utils.CJC_ASSERT

private func GetAnnoValue(anno: Annotation): String {
    CJC_ASSERT(anno.args.size == 1)
    if (let Some(expr) <- anno.args[0].expr && let Some(lit) <- (expr as LitConstExpr)) {
        return lit.stringValue
    }
    CJC_ASSERT(false)
    return ""
}

private func DiagConflictingAnnotation(diag: DiagnosticEngine, decl: Decl, anno: Annotation,
    other: Decl, checking: Decl, java: Bool): Unit {
    let builder = if (anno.TestAttr(Attribute.COMPILER_ADD)) {
        DiagnoseRefactor(diag, DiagKindRefactor.sema_foreign_name_conflicting_derived_annotation,
            decl, MakeRange(decl.identifier.Begin(), decl.identifier.End()),
            arguments: [decl.identifier.Val(), anno.identifier.Val(), GetAnnoValue(anno)])
    } else {
        DiagnoseRefactor(diag, DiagKindRefactor.sema_foreign_name_conflicting_annotation,
            decl, MakeRange(anno.GetBegin(), decl.identifier.End()),
            arguments: [decl.identifier.Val(), anno.identifier.Val()])
    }

    let name = if (java) { "'@ForeignName'" } else { "@" + anno.identifier.Val() }
    let prefix = "Other declaration '" + other.identifier.Val() + "'"
    let range = MakeRange(other.identifier.Begin(), other.identifier.End())
    if (let Some(otherAnno) <- GetForeignNameAnnotation(other)) {
        if (otherAnno.TestAttr(Attribute.COMPILER_ADD)) {
            builder.AddNote(range, prefix + " has a different derived " + name + " '" + GetAnnoValue(otherAnno) + "'")
        } else {
            builder.AddNote(MakeRange(otherAnno.GetBegin(), other.identifier.End()),
                prefix + " has a different " + name)
        }
    } else {
        builder.AddNote(range, prefix + " doesn't have a " + name)
    }
    builder.AddNote(MakeRange(checking.identifier.Begin(), checking.identifier.End()),
        "While checking declaration '" + checking.identifier.Val() + "'")
    builder.Emit()
}

private func IsForeignOwner(owner: Decl, java: Bool): Bool {
    if (java) {
        owner.TestAnyAttr(Attribute.JAVA_FOREIGN, Attribute.JAVA_EXPORT)
    } else {
        owner.TestAnyAttr(Attribute.OBJ_C_FOREIGN, Attribute.OBJ_C_EXPORT)
    }
}

private func IsForeignNameLikeAnnotation(kind: AstAnnotationKind): Bool {
    kind == AstAnnotationKind.FOREIGN_NAME || kind == AstAnnotationKind.FOREIGN_GETTER_NAME ||
        kind == AstAnnotationKind.FOREIGN_SETTER_NAME
}

private func CheckInheritedAnnotation(diag: DiagnosticEngine, typeManager: TypeManager, kind: AstAnnotationKind,
    parent: MemberSignature, child: MemberSignature, checking: Decl, java: Bool): Unit {
    let parentDecl = parent.decl ?? return;
    let childDecl = child.decl ?? return;
    let parentOwner = parentDecl.outerDecl ?? return;
    let childOwner = childDecl.outerDecl ?? return;
    if (childOwner.TestAttr(Attribute.IMPORTED) || !parentDecl.IsFuncOrProp() ||
        !IsForeignOwner(parentOwner, java) || !IsForeignOwner(childOwner, java) ||
        SameDecl(parentOwner, childOwner)) { return }
    CJC_ASSERT(childDecl.IsFuncOrProp())

    let inherited = GetAnnotation(parentDecl, kind)
    let declared = GetAnnotation(childDecl, kind)
    if (let None <- inherited && let None <- declared) { return }
    let parentTy = parent.structTy ?? return;
    let childTy = child.structTy ?? return;
    let overrides = typeManager.IsSubtype(childTy, parentTy)
    if (overrides && let Some(anno) <- declared && !anno.TestAttr(Attribute.COMPILER_ADD)) {
        DiagnoseRefactor(diag, DiagKindRefactor.sema_foreign_name_appeared_in_child, childDecl,
            MakeRange(anno.GetBegin(), childDecl.identifier.End()), arguments: [anno.identifier.Val()]).Emit()
        return
    }

    match ((inherited, declared)) {
        case (Some(anno), None) =>
            if (overrides && !child.replaceOther) {
                let copy = (ASTCloner.Clone(anno) as Annotation) ?? return;
                copy.EnableAttr(Attribute.COMPILER_ADD)
                CopyBasicInfo(childDecl, copy)
                childDecl.annotations.add(copy)
            } else {
                DiagConflictingAnnotation(diag, parentDecl, anno, childDecl, checking, java)
            }
        case (None, Some(anno)) =>
            DiagConflictingAnnotation(diag, childDecl, anno, parentDecl, checking, java)
        case (Some(first), Some(second)) =>
            if (IsForeignNameLikeAnnotation(kind) && GetAnnoValue(first) != GetAnnoValue(second)) {
                DiagConflictingAnnotation(diag, parentDecl, first, childDecl, checking, java)
            }
        case _ => ()
    }
}

func CheckForeignName(diag: DiagnosticEngine, typeManager: TypeManager,
    parent: MemberSignature, child: MemberSignature, checkingDecl: Decl): Unit {
    CheckInheritedAnnotation(diag, typeManager, AstAnnotationKind.FOREIGN_NAME, parent, child, checkingDecl, true)
}

func CheckAnnotation(diag: DiagnosticEngine, typeManager: TypeManager, annotationKind: AstAnnotationKind,
    parent: MemberSignature, child: MemberSignature, checkingDecl: Decl): Unit {
    CheckInheritedAnnotation(diag, typeManager, annotationKind, parent, child, checkingDecl, false)
}

func CheckForeignAnnotations(diag: DiagnosticEngine, typeManager: TypeManager,
    parent: MemberSignature, child: MemberSignature, checkingDecl: Decl): Unit {
    for (kind in [AstAnnotationKind.FOREIGN_NAME, AstAnnotationKind.FOREIGN_GETTER_NAME,
        AstAnnotationKind.FOREIGN_SETTER_NAME, AstAnnotationKind.OBJ_C_OPTIONAL]) {
        CheckAnnotation(diag, typeManager, kind, parent, child, checkingDecl)
    }
}
