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

// A free type parameter can still match, but substitution never changes the nominal declaration or the arity of an
// already constructed type.
internal func CannotMatchArgument(expected: Ty, actual: Ty): Bool {
    if (!Ty.IsTyCorrect(expected) || !Ty.IsTyCorrect(actual) || expected.IsGeneric() || actual.IsGeneric()) {
        return false
    }
    if (!expected.HasGeneric() && !actual.HasGeneric()) {
        return !SameTy(expected, actual)
    }
    if (expected.kind != actual.kind || expected.typeArgs.size != actual.typeArgs.size) {
        return true
    }
    if (expected.IsNominal() && !SameDecl(Ty.GetDeclPtrOfTy(Some(expected)), Ty.GetDeclPtrOfTy(Some(actual)))) {
        return true
    }
    return HasUnmatchableArgument(expected.typeArgs, actual.typeArgs)
}

private func SameDecl(left: Option<Decl>, right: Option<Decl>): Bool {
    if (let Some(l) <- left && let Some(r) <- right) {
        return refEq(l, r)
    }
    return left.isNone() && right.isNone()
}

private func HasUnmatchableArgument(expected: ArrayList<Ty>, actual: ArrayList<Ty>): Bool {
    for (i in 0..expected.size where CannotMatchArgument(expected[i], actual[i])) {
        return true
    }
    return false
}

// An open base type may still carry a fixed argument that rules the extension out. Only bounds whose subject or upper
// bound depends on a type parameter are deferred.
internal func IsInapplicableExtension(typeManager: TypeManager, extendDecl: ExtendDecl, baseTy: Ty): Bool {
    if (!baseTy.HasGeneric()) {
        return !typeManager.CheckGenericDeclInstantiation(Some(extendDecl), baseTy.typeArgs)
    }
    let extendedTy = extendDecl.extendedType.flatMap({ node => node.GetTy() }) ?? return false
    if (!Ty.IsTyCorrect(extendedTy)) {
        return false
    }
    if (extendedTy.typeArgs.size == baseTy.typeArgs.size &&
        HasUnmatchableArgument(extendedTy.typeArgs, baseTy.typeArgs)) {
        return true
    }
    let generic = extendDecl.GetGeneric() ?? return false
    let mapping = GenerateTypeMapping(extendDecl, baseTy.typeArgs)
    for (constraint in generic.genericConstraints) {
        let subjectTy = constraint.refType.flatMap({ node => node.GetTy() }) ?? continue
        let subject = typeManager.GetInstantiatedTy(subjectTy, mapping)
        if (!Ty.IsTyCorrect(subject) || subject.HasGeneric()) {
            continue
        }
        for (bound in constraint.upperBounds) {
            let upper = typeManager.GetInstantiatedTy(bound.GetTy() ?? continue, mapping)
            if (Ty.IsTyCorrect(upper) && !upper.HasGeneric() && !typeManager.IsSubtype(subject, upper)) {
                return true
            }
        }
    }
    return false
}

// An intermediate generic class caches members of an ancestor's conditional extension; recheck them for this concrete
// superclass.
internal func RemoveInapplicableAncestorMembers(typeManager: TypeManager, members: MemberMap, baseTy: Ty): Unit {
    let mapping = MultiTypeSubst()
    members.RemoveIf({ signature =>
        let extendDecl = signature.decl.flatMap({ decl => decl.outerDecl as ExtendDecl }) ?? return false
        let target = extendDecl.extendedType.flatMap({ node => Ty.GetDeclPtrOfTy(node.GetTy()) }) ?? return false
        let targetTy = target.GetTy() ?? return false
        if (!Ty.IsTyCorrect(targetTy) || !targetTy.HasGeneric()) {
            return false
        }
        if (mapping.entries.isEmpty()) {
            typeManager.GenerateGenericMapping(mapping, baseTy)
        }
        let actual = typeManager.GetInstantiatedTys(targetTy, mapping)
        if (actual.values.size == 0) { return false }
        for (ty in actual.values) {
            if (!Ty.IsTyCorrect(ty) || !IsInapplicableExtension(typeManager, extendDecl, ty)) {
                return false
            }
        }
        true
    })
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
