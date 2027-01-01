package cjcj::sema.InheritanceChecker

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor
import cjcj::sema.*

extend StructInheritanceChecker {
    // The signature types are instantiated for the checked declaration; those of the declarations are not.
    private func HasSameDataType(parent: MemberSignature, child: MemberSignature): Bool {
        let parentTy = parent.ty ?? return false
        let childTy = child.ty ?? return false
        return typeManager.IsTyEqual(parentTy, childTy)
    }

    // Properties of one name with different modes are overloads: neither implements the other.
    // Static properties cannot be overloaded by mode.
    internal func CheckPropImplRelation(parent: MemberSignature, child: MemberSignature): Bool {
        let parentProp = (parent.decl.getOrThrow() as PropDecl) ?? return false
        let childProp = (child.decl.getOrThrow() as PropDecl) ?? return false
        if (parentProp.TestAttr(Attribute.STATIC) && childProp.TestAttr(Attribute.STATIC)) {
            return true
        }
        return PropertyMode(parentProp) == PropertyMode(childProp)
    }

    internal func CheckInheritedPropOverload(parent: MemberSignature, child: MemberSignature): Unit {
        let parentDecl = parent.decl.getOrThrow()
        let childDecl = child.decl.getOrThrow()
        // Instance properties can be overloaded by mode, but only with one data type.
        if (HasSameDataType(parent, child) && !parentDecl.TestAttr(Attribute.STATIC) && !childDecl.TestAttr(Attribute.STATIC)) {
            return
        }
        let builder = DiagnoseRefactor(diag, DiagKindRefactor.sema_property_override_implement_type_diff, childDecl)
        builder.AddNote(DeclIdentifierRange(parentDecl), "'${parentDecl.identifier.Val()}' is previously declared here")
        builder.Emit()
    }

    private func PropHasConcreteAccessor(propDecl: PropDecl, needGetter: Bool): Bool {
        if (propDecl.TestAttr(Attribute.ABSTRACT)) {
            return false
        }
        let accessors = if (needGetter) { propDecl.getters } else { propDecl.setters }
        if (accessors.isEmpty()) {
            return false
        }
        let accessor = accessors[0]
        if (accessor.TestAttr(Attribute.ABSTRACT)) {
            return false
        }
        if (accessor.TestAttr(Attribute.IMPORTED)) {
            return true
        }
        if (let Some(body) <- accessor.funcBody) {
            return body.body.isSome()
        }
        return false
    }

    private func HasInheritedConcreteAccessor(parentProp: PropDecl, childProp: PropDecl, needGetter: Bool): Bool {
        if (PropHasConcreteAccessor(parentProp, needGetter)) {
            return true
        }
        let roots = ArrayList<InheritableDecl>()
        if (let Some(parentOuter) <- parentProp.outerDecl.flatMap({ o => o as InheritableDecl })) {
            roots.add(parentOuter)
        }
        if (let Some(childOuter) <- childProp.outerDecl.flatMap({ o => o as InheritableDecl })) {
            if (!roots.any({ r => SameDecl(r, childOuter) })) {
                roots.add(childOuter)
            }
        }
        if (!checkingDecls.isEmpty()) {
            let curDecl = checkingDecls[checkingDecls.size - 1]
            if (!roots.any({ r => SameDecl(r, curDecl) })) {
                roots.add(curDecl)
            }
        }
        let isStatic = childProp.TestAttr(Attribute.STATIC)
        let propName = childProp.identifier.Val()
        let childMode = PropertyMode(childProp)
        for (root in roots) {
            for (superDecl in root.GetAllSuperDecls()) {
                if (let Some(childOuter) <- childProp.outerDecl) {
                    if (SameDecl(superDecl, childOuter)) {
                        continue
                    }
                }
                for (member in superDecl.GetMemberDecls()) {
                    if (let Some(candidate) <- (member as PropDecl)) {
                        if (SameDecl(candidate, childProp)) {
                            continue
                        }
                        if (candidate.isVar && candidate.identifier.Val() == propName &&
                            candidate.TestAttr(Attribute.STATIC) == isStatic &&
                            (isStatic || PropertyMode(candidate) == childMode) &&
                            !IsInvisibleMember(candidate, childProp.fullPackageName) &&
                            PropHasConcreteAccessor(candidate, needGetter)) {
                            return true
                        }
                    }
                }
            }
        }
        return false
    }

    internal func CheckPropertyInheritance(parent: MemberSignature, childSig: MemberSignature): Unit {
        if (let None <- parent.decl) {
            return
        }
        let parentDecl = parent.decl.getOrThrow()
        let child = childSig.decl.getOrThrow()
        if (parentDecl.astKind != ASTKind.PROP_DECL) {
            return
        }
        if (let Some(parentProp) <- (parentDecl as PropDecl)) {
            if (let Some(childProp) <- (child as PropDecl)) {
                // The mode of an instance property is also its receiver mode, so copy types are exempt only when static.
                var isStaticCopy = false
                if (childProp.TestAttr(Attribute.STATIC) && (let Some(ty) <- childSig.ty)) {
                    isStaticCopy = typeManager.IsModalCopyType(ty)
                }
                let sameMode = isStaticCopy || PropertyMode(parentProp) == PropertyMode(childProp)
                if (!HasSameDataType(parent, childSig) || !sameMode || !parent.inconsistentTypes.IsEmpty()) {
                    DiagnoseRefactor(diag, DiagKindRefactor.sema_property_override_implement_type_diff, child).Emit()
                }
                if (childProp.isVar != parentProp.isVar) {
                    let kind = if (parentProp.isVar) {
                        DiagKindRefactor.sema_property_have_same_declaration_in_inherit_mut
                    } else {
                        DiagKindRefactor.sema_property_have_same_declaration_in_inherit_immut
                    }
                    DiagnoseRefactor(diag, kind, childProp,
                        arguments: [childProp.identifier.Val()]).Emit()
                } else if (childProp.isVar && (childProp.getters.isEmpty() || childProp.setters.isEmpty()) &&
                    parentProp.TestAnyAttr(Attribute.DEFAULT, Attribute.ABSTRACT)) {
                    let missingGetter = childProp.getters.isEmpty() &&
                        !HasInheritedConcreteAccessor(parentProp, childProp, true)
                    let missingSetter = childProp.setters.isEmpty() &&
                        !HasInheritedConcreteAccessor(parentProp, childProp, false)
                    if (missingGetter || missingSetter) {
                        DiagnoseRefactor(diag, DiagKindRefactor.sema_property_must_implement_both, childProp,
                            arguments: [childProp.identifier.Val()]).Emit()
                    }
                }
            }
        }
        CheckAccessVisibility(parentDecl, child, child)
    }
}
