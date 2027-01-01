package cjcj::sema.InheritanceChecker

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor
import cjcj::sema.*

extend StructInheritanceChecker {
    internal func CheckIncompleteOverrideOrImplOfExtend(interfaceSig: MemberSignature, child: MemberSignature): Unit {
        if (checkingDecls.isEmpty()) {
            return
        }
        if (let None <- interfaceSig.decl) {
            return
        }
        if (let None <- child.decl) {
            return
        }
        let interfaceDecl = interfaceSig.decl.getOrThrow()
        let childDecl = child.decl.getOrThrow()
        if (let None <- childDecl.outerDecl) {
            return
        }
        let childOuter = childDecl.outerDecl.getOrThrow()
        if (let None <- (childOuter as ExtendDecl)) {
            return
        }
        let childOuterExtend = (childOuter as ExtendDecl).getOrThrow()
        if (let None <- childOuterExtend.extendedType) {
            return
        }
        let extendedType = childOuterExtend.extendedType.getOrThrow()
        if (let None <- extendedType.GetTarget()) {
            return
        }
        let childOuterDecl = extendedType.GetTarget().getOrThrow()
        if (IsExtendImplementationInCurrentCheck(childOuterDecl)) {
            return
        }
        if (let None <- childOuterDecl.GetTy()) {
            return
        }
        let childOuterTy = childOuterDecl.GetTy().getOrThrow()
        if (!childOuterTy.HasGeneric()) {
            return
        }
        if (childOuterDecl.astKind != ASTKind.CLASS_DECL) {
            return
        }
        let checkingDecl = checkingDecls[0]
        if (let None <- checkingDecl.GetTy()) {
            return
        }
        if (let None <- (checkingDecl.GetTy().getOrThrow() as ClassTy)) {
            return
        }
        let currentClassTy = (checkingDecl.GetTy().getOrThrow() as ClassTy).getOrThrow()
        let mapping = MultiTypeSubst()
        typeManager.GenerateGenericMapping(mapping, currentClassTy)
        let instantiatedSupers = typeManager.GetInstantiatedTys(childOuterTy, mapping)
        for (instTy in instantiatedSupers.values) {
            if (!typeManager.CheckGenericDeclInstantiation(Some(childOuterExtend), instTy.typeArgs)) {
                CheckIncompleteOverrideOrImplOfExtendImpl(interfaceDecl, childDecl, childOuterDecl)
                return
            }
        }
    }

    private func IsExtendImplementationInCurrentCheck(childOuterDecl: Decl): Bool {
        if (checkingDecls.isEmpty()) {
            return false
        }
        let checkingDecl = checkingDecls[0]
        if (SameDecl(checkingDecl, childOuterDecl)) {
            return true
        }
        if (let Some(childOuterTy) <- childOuterDecl.GetTy()) {
            for (extendDecl in typeManager.GetAllExtendsByTy(childOuterTy)) {
                if (SameDecl(extendDecl, checkingDecl)) {
                    return true
                }
            }
        }
        return false
    }

    private func CheckIncompleteOverrideOrImplOfExtendImpl(
        interfaceDecl: Decl,
        childDecl: Decl,
        childOuterDecl: Decl
    ): Unit {
        if (checkingDecls.isEmpty()) {
            return
        }
        let checkingDecl = checkingDecls[0]
        let funcOrProp = if (childDecl.astKind == ASTKind.FUNC_DECL) { "function" } else { "prop" }
        let memberStr = funcOrProp + " '" + childDecl.identifier.Val() + "' in '" +
            childOuterDecl.identifier.Val() + "''s extension"
        let interfaceName = if (let Some(interfaceOuter) <- interfaceDecl.outerDecl) {
            interfaceOuter.identifier.Val()
        } else {
            ""
        }
        let interfaceBeOverridden = "interface '" + interfaceName + "'"
        if (interfaceDecl.TestAttr(Attribute.DEFAULT)) {
            let builder = diag.DiagnoseRefactor(
                DiagKindRefactor.sema_cannot_override,
                DeclRange(checkingDecl),
                arguments: [funcOrProp, childDecl.identifier.Val()]
            )
            builder.AddNote(
                DeclIdentifierRange(childDecl),
                "member " + memberStr + " conflict with that in " + interfaceBeOverridden
            )
            builder.Emit()
        } else {
            let prefix = if (checkingDecl.astKind == ASTKind.EXTEND_DECL) { "extend " } else { "" }
            let classNameOverride = prefix + InheritedDisplayName(checkingDecl)
            let builder = DiagnoseRefactor(diag, DiagKindRefactor.sema_interface_member_must_be_implemented_in_struct, checkingDecl, arguments: [
                    funcOrProp,
                    childDecl.identifier.Val(),
                    classNameOverride
                ])
            builder.AddNote(
                DeclIdentifierRange(childDecl),
                "member " + memberStr + " may not be visible to '" + classNameOverride + "'"
            )
            builder.Emit()
        }
    }

    private func IsExtendedDefaultImpl(parent: MemberSignature, child: Decl): Bool {
        if (let Some(parentDecl) <- parent.decl) {
            if (!SameModalInputs(child, parentDecl)) { return false }
            if ((parentDecl.astKind != ASTKind.FUNC_DECL && parentDecl.astKind != ASTKind.PROP_DECL) ||
                !HasDefaultImpl(parentDecl)) {
                return false
            }
            if (let Some(parentOuter) <- parentDecl.outerDecl) {
                if (parentOuter.astKind != ASTKind.INTERFACE_DECL) {
                    return false
                }
                if (let Some(childOuter) <- child.outerDecl) {
                    if (childOuter.astKind == ASTKind.EXTEND_DECL) {
                        return false
                    }
                    if (let Some(childTy) <- childOuter.GetTy()) {
                        if (let Some(parentTy) <- parentOuter.GetTy()) {
                            return typeManager.HasExtensionRelation(childTy, parentTy)
                        }
                    }
                }
            }
        }
        return false
    }

    internal func CheckExtendMemberValid(parent: MemberSignature, child: Decl): Bool {
        if (let Some(parentDecl) <- parent.decl) {
            if (let Some(_) <- parent.extendDecl) {
                if (!parentDecl.TestAnyAttr(Attribute.DEFAULT, Attribute.IN_EXTEND) && child.TestAttr(Attribute.IN_EXTEND)) {
                    return true
                }
                let typeName = if (let Some(outer) <- child.outerDecl) {
                    "extend " + InheritedDisplayName(outer)
                } else {
                    "extend"
                }
                DiagnoseRefactor(
                    diag,
                    DiagKindRefactor.sema_extend_member_cannot_shadow,
                    child,
                    DeclIdentifierRange(child),
                    arguments: [child.identifier.Val(), typeName]
                ).Emit()
            } else {
                let isExtendedDefault = IsExtendedDefaultImpl(parent, child)
                let parentOuterIsExtend = if (let Some(outer) <- parentDecl.outerDecl) {
                    outer.astKind == ASTKind.EXTEND_DECL
                } else {
                    false
                }
                if (isExtendedDefault || parentOuterIsExtend) {
                    let builder = DiagnoseRefactor(
                        diag,
                        DiagKindRefactor.sema_extend_function_cannot_overridden,
                        child,
                        DeclIdentifierRange(child),
                        arguments: [DeclKindText(parentDecl), child.identifier.Val()]
                    )
                    if (!isExtendedDefault) {
                        AddNote(
                            builder,
                            parentDecl,
                            DeclIdentifierRange(parentDecl),
                            "overridden definition of '" + child.identifier.Val() + "' is here"
                        )
                    }
                    builder.Emit()
                } else if (if (let Some(outer) <- child.outerDecl) { outer.astKind == ASTKind.EXTEND_DECL } else { false }) {
                    let typeName = if (let Some(outer) <- child.outerDecl) {
                        InheritedTypeString(outer)
                    } else {
                        ""
                    }
                    let builder = DiagnoseRefactor(
                        diag,
                        DiagKindRefactor.sema_extend_member_cannot_shadow,
                        child,
                        DeclIdentifierRange(child),
                        arguments: [child.identifier.Val(), typeName]
                    )
                    AddNote(
                        builder,
                        parentDecl,
                        DeclIdentifierRange(parentDecl),
                        "shadowed definition of '" + child.identifier.Val() + "' is here"
                    )
                    builder.Emit()
                } else {
                    return true
                }
            }
            return false
        }
        return true
    }
}
