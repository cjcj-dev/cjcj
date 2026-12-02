package cjcj::sema.FFI

import cjcj::ast.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine

public func GetDefaultABI(): Attribute {
    return Attribute.C
}

public func HasAnnotationNamed(decl: Decl, name: String): Bool {
    if (let Some(annotations) <- decl.GetAnnotationsOrNone()) {
        for (anno in annotations) {
            if (anno.identifier.Val() == name) {
                return true
            }
        }
    }
    return false
}

public func SetForeignABIAttr(decl: Decl): Unit {
    if (!decl.TestAttr(Attribute.FOREIGN)) {
        return
    }
    var defaultABI = GetDefaultABI()
    if (HasAnnotationNamed(decl, "C")) {
        defaultABI = Attribute.C
    }
    decl.EnableAttr(defaultABI)
}

public func PreCheckAnnoForCFFI(decl: Decl): Unit {
    PreCheckAnnoForCFFI(decl, BasicDiagnosticEngine())
}

public func PreCheckAnnoForFFI(root: Node): Unit {
    PreCheckAnnoForFFI(root, BasicDiagnosticEngine())
}

public func PreCheckAnnoForFFI(root: Node, diag: BasicDiagnosticEngine): Unit {
    if (root.TestAttr(Attribute.IMPORTED)) {
        return
    }
    let walker = Walker(root, visitPre: { curNode: Node =>
        if (curNode.IsDecl()) {
            if (let Some(decl) <- (curNode as Decl)) {
                if (decl.IsJavaForeign() || decl.IsObjCForeign()) {
                    return VisitAction.WALK_CHILDREN
                }
                SetForeignABIAttr(decl)
                PreCheckAnnoForCFFI(decl, diag)
            }
        }
        VisitAction.WALK_CHILDREN
    })
    let _ = walker.Walk()
}

public func IsNonStaticMemberReference(target: Decl): Bool {
    return !target.TestAttr(Attribute.STATIC) &&
        (target.TestAnyAttr(Attribute.IN_CLASSLIKE, Attribute.IN_STRUCT, Attribute.IN_ENUM) ||
        target.TestAttr(Attribute.IN_EXTEND))
}

public func IsInvalidRefTargetInCFunc(target: Decl): Bool {
    if (target.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.ENUM_CONSTRUCTOR)) {
        return false
    }
    return IsNonStaticMemberReference(target)
}
