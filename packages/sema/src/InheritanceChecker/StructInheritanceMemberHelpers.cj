package cjcj::sema.InheritanceChecker

import std.collection.*
import cjcj::ast.*
import cjcj::modules.{GetPackageRelation, PackageRelation}
import cjcj::sema.*

private func IsAstVisibleInRelation(node: Node, relation: PackageRelation): Bool {
    return node.TestAttr(Attribute.PUBLIC) || relation == PackageRelation.SAME_PACKAGE ||
        (node.TestAttr(Attribute.PROTECTED) && relation != PackageRelation.NONE) ||
        (node.TestAttr(Attribute.INTERNAL) &&
            (relation == PackageRelation.CHILD || relation == PackageRelation.SAME_PACKAGE))
}

internal func IsInvisibleMember(member: Decl, currentPkg: String): Bool {
    if (member.TestAttr(Attribute.PRIVATE)) {
        return true
    }
    let relation = GetPackageRelation(currentPkg, member.fullPackageName)
    return !IsAstVisibleInRelation(member, relation) && !member.TestAttr(Attribute.PROTECTED)
}

internal func RemoveMembersShouldNotInherit(members: MemberMap): Unit {
    members.RemoveIf({ signature => signature.decl.map({ decl => decl.TestAttr(Attribute.PRIVATE) }) ?? false })
}

internal func RemoveInvisibleMember(members: MemberMap, currentPkg: String): Unit {
    members.RemoveIf({ signature => signature.decl.map({ decl => IsInvisibleMember(decl, currentPkg) }) ?? false })
}

internal func AreFuncParameterNameIdentical(parent: FuncDecl, child: FuncDecl): Bool {
    if (let Some(parentBody) <- parent.funcBody) {
        if (let Some(childBody) <- child.funcBody) {
            if (parentBody.paramLists.isEmpty() || childBody.paramLists.isEmpty()) {
                return true
            }
            let parentParams = parentBody.paramLists[0].params
            let childParams = childBody.paramLists[0].params
            if (parentParams.size != childParams.size) {
                return false
            }
            for (idx in 0..parentParams.size) {
                if (parentParams[idx].isNamedParam != childParams[idx].isNamedParam) {
                    return false
                }
                if (parentParams[idx].isNamedParam && parentParams[idx].identifier != childParams[idx].identifier) {
                    return false
                }
            }
        }
    }
    return true
}

internal func HasParamListForParameterNameCheck(funcDecl: FuncDecl): Bool {
    if (let Some(body) <- funcDecl.funcBody) {
        return !body.paramLists.isEmpty()
    }
    return false
}

private func HasCommonDecl(decls: ArrayList<ClassLikeDecl>): Bool {
    for (decl in decls) {
        if (decl.TestAttr(Attribute.COMMON)) {
            return true
        }
    }
    return false
}

private func NeedRecheck(decl: InheritableDecl): Bool {
    let superDecls = decl.GetAllSuperDecls()
    let extendedSuperDecls = ArrayList<ClassLikeDecl>()
    if (let Some(extendDecl) <- (decl as ExtendDecl)) {
        if (let Some(extendedType) <- extendDecl.extendedType) {
            if (let Some(extendedTarget) <- extendedType.GetTarget()) {
                let realTarget = GetRealTarget(extendedTarget)
                if (realTarget.TestAttr(Attribute.SPECIFIC)) {
                    return true
                }
                if (let Some(targetInheritable) <- (realTarget as InheritableDecl)) {
                    for (superDecl in targetInheritable.GetAllSuperDecls()) {
                        extendedSuperDecls.add(superDecl)
                    }
                }
            }
        }
    }
    return HasCommonDecl(superDecls) || HasCommonDecl(extendedSuperDecls)
}

internal func NeedCheck(node: Node): Bool {
    if (!node.IsNominalDecl()) {
        return false
    }
    if (node.TestAttr(Attribute.IMPORTED)) {
        return false
    }
    if (node.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
        return false
    }
    if (node.TestAttr(Attribute.FROM_COMMON_PART)) {
        if (node.TestAttr(Attribute.COMMON)) {
            return false
        }
        if (let Some(inheritable) <- (node as InheritableDecl)) {
            return NeedRecheck(inheritable)
        }
        return false
    }
    return true
}
