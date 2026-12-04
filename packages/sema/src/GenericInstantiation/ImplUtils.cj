package cjcj::sema.GenericInstantiation

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*
import cjcj::sema.Test.TestManager

private let TYPE_KIND_FIRST = UInt8(ASTKindIndex(ASTKind.TYPE))
private let TYPE_KIND_LAST = UInt8(ASTKindIndex(ASTKind.INVALID_TYPE))

internal func IsTypeKindIndex(kind: UInt8): Bool {
    return kind >= TYPE_KIND_FIRST && kind <= TYPE_KIND_LAST
}

public func GetDeclTy(decl: Decl): Option<Ty> {
    if (decl.astKind == ASTKind.EXTEND_DECL) {
        if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            if (let Some(extendedType) <- extendDecl.extendedType) {
                return extendedType.GetTy()
            }
        }
    }
    return decl.GetTy()
}

public func GetOuterStructDecl(decl: Decl): Option<Decl> {
    var outerDecl = decl.outerDecl
    while (let Some(currentDecl) <- outerDecl) {
        if (currentDecl.IsNominalDecl()) {
            return currentDecl
        }
        outerDecl = currentDecl.outerDecl
    }
    return None
}

public func IsGenericInGenericStruct(decl: Decl): Bool {
    if (let Some(outerDecl) <- GetOuterStructDecl(decl)) {
        if (let Some(_) <- outerDecl.generic) {
            if (outerDecl.IsNominalDecl()) {
                if (let Some(_) <- decl.GetGeneric()) {
                    return true
                }
            }
        }
    }
    return false
}

public func GetRealIndexingMembers(decls: ArrayList<Decl>, inGenericDecl!: Bool = true): ArrayList<Decl> {
    let out = ArrayList<Decl>()
    for (member in decls) {
        if (inGenericDecl && member.astKind == ASTKind.PRIMARY_CTOR_DECL) {
            continue
        }
        if (TestManager.IsDeclGeneratedForTest(member)) {
            continue
        }
        out.add(member)
    }
    return out
}

public func NeedSwitchContext(decl: Decl): Bool {
    if (decl.IsNominalDecl()) {
        return true
    }
    if (let Some(outerDecl) <- GetOuterStructDecl(decl)) {
        if (outerDecl.IsNominalDecl()) {
            if (let Some(_) <- decl.GetGeneric()) {
                return true
            }
            if (decl.TestAttr(Attribute.IMPORTED)) {
                return true
            }
        }
    }
    return false
}

private func GimHasExtendDecl(values: ArrayList<ExtendDecl>, candidate: ExtendDecl): Bool {
    for (value in values) {
        if (SameDecl(value, candidate)) {
            return true
        }
    }
    return false
}

private func GimAddUniqueExtends(target: ArrayList<ExtendDecl>, source: ArrayList<ExtendDecl>): Unit {
    for (extendDecl in source) {
        if (!GimHasExtendDecl(target, extendDecl)) {
            target.add(extendDecl)
        }
    }
}

public func CollectAllRelatedExtends(typeManager: TypeManager, boxedDecl: InheritableDecl): ArrayList<ExtendDecl> {
    if (boxedDecl.astKind != ASTKind.CLASS_DECL) {
        return typeManager.GetDeclExtends(boxedDecl)
    }
    let out = ArrayList<ExtendDecl>()
    if (let Some(classDecl) <- (boxedDecl as ClassDecl)) {
        GimAddUniqueExtends(out, typeManager.GetDeclExtends(classDecl))
        var current = classDecl.GetSuperClassDecl()
        while (let Some(superClass) <- current) {
            GimAddUniqueExtends(out, typeManager.GetDeclExtends(superClass))
            current = superClass.GetSuperClassDecl()
        }
    }
    return out
}
