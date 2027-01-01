package cjcj::sema.InheritanceChecker

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor
import cjcj::sema.*
import cjcj::sema.Test.TestManager

extend StructInheritanceChecker {
    internal func CheckNativeFFI(parent: MemberSignature, child: MemberSignature): Unit {
        let parentDecl = parent.decl.getOrThrow()
        let childDecl = child.decl.getOrThrow()
        let sameStatus = parentDecl.TestAttr(Attribute.STATIC) == childDecl.TestAttr(Attribute.STATIC) &&
            parentDecl.TestAttr(Attribute.GENERIC) == childDecl.TestAttr(Attribute.GENERIC) &&
            parentDecl.astKind == childDecl.astKind
        let parentFuncTy = parent.ty.getOrThrow() as FuncTy
        let childFuncTy = child.ty.getOrThrow() as FuncTy
        let sameParams = (parentFuncTy.isNone() && childFuncTy.isNone()) ||
            (parentFuncTy.isSome() && childFuncTy.isSome() && parentDecl.IsFunc() && childDecl.IsFunc() &&
                typeManager.IsFuncParameterTypesIdentical(parentFuncTy.getOrThrow(), childFuncTy.getOrThrow()))
        if (!sameStatus || !sameParams) {
            return
        }
        if (!checkingDecls.isEmpty()) {
            let checkingDecl = checkingDecls[checkingDecls.size - 1]
            CheckForeignName(diag, typeManager, parent, child, checkingDecl)
            CheckForeignAnnotations(diag, typeManager, parent, child, checkingDecl)
        }
    }

    internal func CheckSameNameInheritanceInfo(parent: MemberSignature, child: Decl): Unit {
        if (let None <- parent.decl) {
            return
        }
        let parentDecl = parent.decl.getOrThrow()
        let name = child.identifier.Val()
        let childStatic = if (child.TestAttr(Attribute.STATIC)) { "static" } else { "non-static" }
        let parentStatic = if (parentDecl.TestAttr(Attribute.STATIC)) { "static" } else { "non-static" }
        let inheritance = if (!checkingDecls.isEmpty() && checkingDecls[0].astKind == ASTKind.EXTEND_DECL) {
            "extended type"
        } else {
            "parent class or interfaces"
        }
        if (child.TestAttr(Attribute.STATIC) != parentDecl.TestAttr(Attribute.STATIC)) {
            DiagnoseRefactor(diag, DiagKindRefactor.sema_static_and_non_static_member_cannot_have_same_name, child, arguments: [childStatic, name, parentStatic, inheritance]).Emit()
            return
        }
        if (child.astKind != parentDecl.astKind) {
            if ((let Some(_) <- parent.extendDecl) || parent.isInheritedInterface || CheckExtendMemberValid(parent, child)) {
                let builder = diag.DiagnoseRefactor(
                    DiagKindRefactor.sema_inherit_member_kind_inconsistent,
                    DeclIdentifierRange(child),
                    arguments: [DeclKindText(child), name, DeclKindText(parentDecl), inheritance]
                )
                builder.AddNote(DeclIdentifierRange(parentDecl), "found conflict here")
                builder.Emit()
            }
        } else if (parentDecl.astKind == ASTKind.VAR_DECL) {
            DiagnoseRefactor(diag, DiagKindRefactor.sema_member_variable_can_not_shadow, child, arguments: [name]).Emit()
        }
    }

    internal func CheckInheritanceAttributes(parent: MemberSignature, child: Decl): Unit {
        if (let None <- parent.decl) {
            return
        }
        let parentDecl = parent.decl.getOrThrow()
        if (child.astKind != parentDecl.astKind || (parentDecl.astKind != ASTKind.PROP_DECL && !parentDecl.IsFunc())) {
            return
        }
        let typeText = DeclKindText(parentDecl)
        let name = child.identifier.Val()
        if (!CheckExtendMemberValid(parent, child) || (!checkingDecls.isEmpty() && checkingDecls[0].astKind == ASTKind.EXTEND_DECL)) {
            return
        }
        if (!parentDecl.TestAttr(Attribute.STATIC) && child.TestAttr(Attribute.REDEF)) {
            DiagnoseRefactor(diag, DiagKindRefactor.sema_func_no_override_or_redefine_modifier, child, arguments: ["redef", typeText, name]).Emit()
        } else if (!parentDecl.TestAttr(Attribute.ABSTRACT) && !parentDecl.TestAttr(Attribute.STATIC)) {
            let notInInterface = if (let Some(parentOuter) <- parentDecl.outerDecl) {
                parentOuter.astKind != ASTKind.INTERFACE_DECL
            } else {
                true
            }
            if ((!parentDecl.TestAttr(Attribute.OPEN) && notInInterface) || TestManager.IsDeclOpenToMock(parentDecl)) {
                DiagCannotOverride(diag, child, parentDecl)
            } else if (child.TestAttr(Attribute.ABSTRACT) && notInInterface) {
                DiagnoseRefactor(diag, DiagKindRefactor.sema_invalid_override_member_in_class, child, arguments: [typeText, name, typeText]).Emit()
            } else if (child.TestAttr(Attribute.ABSTRACT) && !notInInterface) {
                // An intermediate abstract superclass can hide this redeclaration from
                // CheckInheritanceForInterface; diagnose the inherited default here.
                DiagnoseRefactor(diag, DiagKindRefactor.sema_invalid_override_or_redefine_member_in_interface, child, arguments: [typeText, name, typeText]).Emit()
            }
        }
    }

    private func CheckGenericTypeArgInfo(parent: MemberSignature, child: MemberSignature): Unit {
        if (let Some(parentDecl) <- parent.decl) {
            if (let Some(childDecl) <- child.decl) {
                let diffStatus = parentDecl.TestAttr(Attribute.STATIC) != childDecl.TestAttr(Attribute.STATIC)
                if ((let Some(_) <- parentDecl.GetGeneric()) && (let Some(_) <- childDecl.GetGeneric()) && !diffStatus) {
                    CheckGenericTypeBoundsMapped(parentDecl, childDecl, parent.upperBounds, child.upperBounds, diag, typeManager)
                }
            }
        }
    }

    internal func CheckInheritanceForInterface(interfaceSig: MemberSignature, child: MemberSignature): Unit {
        if (let Some(interfaceMember) <- interfaceSig.decl) {
            if (let Some(childDecl) <- child.decl) {
                if (childDecl.astKind != interfaceMember.astKind ||
                    (interfaceMember.astKind != ASTKind.PROP_DECL && !interfaceMember.IsFunc())) {
                    return
                }
                let typeText = DeclKindText(interfaceMember)
                if (childDecl.TestAttr(Attribute.ABSTRACT) && !interfaceMember.TestAttr(Attribute.ABSTRACT)) {
                    DiagnoseRefactor(diag, DiagKindRefactor.sema_invalid_override_or_redefine_member_in_interface, childDecl, arguments: [typeText, childDecl.identifier.Val(), typeText]).Emit()
                }
                childDecl.EnableAttr(Attribute.INTERFACE_IMPL)
                if (let Some(propDecl) <- (childDecl as PropDecl)) {
                    for (getter in propDecl.getters) {
                        getter.EnableAttr(Attribute.INTERFACE_IMPL)
                    }
                    for (setter in propDecl.setters) {
                        setter.EnableAttr(Attribute.INTERFACE_IMPL)
                    }
                }
            }
        }
    }

    internal func CheckImplementationRelation(parent: MemberSignature, child: MemberSignature): Bool {
        if (let None <- parent.decl) {
            return false
        }
        if (let None <- child.decl) {
            return false
        }
        let parentDecl = parent.decl.getOrThrow()
        let childDecl = child.decl.getOrThrow()
        if (!parentDecl.IsFunc()) {
            return false
        }
        var parentTy = parent.ty
        if (let Some(parentFunc) <- (parentDecl as FuncDecl)) {
            if (let Some(childFunc) <- (childDecl as FuncDecl)) {
                if (childFunc.TestAttr(Attribute.GENERIC) && parentDecl.TestAttr(Attribute.GENERIC)) {
                    let typeMapping = typeManager.GenerateGenericMappingFromGeneric(parentDecl, childDecl)
                    if (let Some(parentTyValue) <- parentTy) {
                        parentTy = typeManager.GetInstantiatedTy(parentTyValue, typeMapping)
                    }
                }
                if (let Some(parentFuncTy) <- FuncTyFromOption(parentTy)) {
                    if (let Some(childFuncTy) <- FuncTyFromOption(child.ty)) {
                        let sameSignature = SameModalInputs(parentFunc, childFunc) &&
                            typeManager.IsFuncParameterTypesIdentical(parentFuncTy, childFuncTy)
                        if (sameSignature) {
                            let inheritedByExtension = typeManager.HasExtensionRelation(childFuncTy.retTy, parentFuncTy.retTy)
                            let isParamListCorrect = HasParamListForParameterNameCheck(parentFunc) &&
                                HasParamListForParameterNameCheck(childFunc)
                            if (isParamListCorrect && !AreFuncParameterNameIdentical(parentFunc, childFunc)) {
                                DiagnoseParameterName(diag, parentFunc, childFunc)
                            } else if (!CheckThisTypeCompatibility(parentFunc, childFunc)) {
                                let builder = diag.DiagnoseRefactor(
                                    DiagKindRefactor.sema_inherit_not_return_this,
                                    DeclIdentifierRange(childFunc)
                                )
                                builder.AddNote(DeclIdentifierRange(parentFunc), "the overriden function")
                                builder.Emit()
                            } else if (AreReturnTypesCompatible(parentFuncTy, childFuncTy, inconsistentTypes: parent.inconsistentTypes)) {
                                var diagNode: Decl = childFunc
                                if (!checkingDecls.isEmpty()) {
                                    if (let Some(childOuter) <- childFunc.outerDecl) {
                                        if (!SameDecl(childOuter, checkingDecls[0])) {
                                            diagNode = checkingDecls[0]
                                        }
                                    }
                                }
                                CheckAccessVisibility(parentFunc, childFunc, diagNode)
                                CheckGenericTypeArgInfo(parent, child)
                            } else if (inheritedByExtension || !CheckReturnOverrideByGeneric(parentFuncTy, childFuncTy)) {
                                let builder = DiagnoseRefactor(diag, DiagKindRefactor.sema_return_type_invariance, childFunc, arguments: [childFunc.identifier.Val(), parentFuncTy.retTy.String() + parentFuncTy.retMode.Suffix()])
                                builder.AddNote(DeclRange(parentFunc), "cannot override/implement the following function")
                                builder.Emit()
                            } else {
                                var targetFunc: FuncDecl = parentFunc
                                var inconsistentTypesText = "'" + parentFuncTy.retTy.String() + parentFuncTy.retMode.Suffix() + "'"
                                if (!parent.inconsistentTypes.IsEmpty()) {
                                    targetFunc = childFunc
                                    inconsistentTypesText = StringifyInconsistentTypes(
                                        parent.inconsistentTypes,
                                        childTy: Some(childFuncTy)
                                    )
                                }
                                let builder = diag.DiagnoseRefactor(
                                    DiagKindRefactor.sema_return_type_incompatible,
                                    DeclIdentifierRange(childFunc),
                                    arguments: [childFunc.identifier.Val()]
                                )
                                builder.AddNote(
                                    DeclIdentifierRange(targetFunc),
                                    "'" + childFuncTy.retTy.String() + childFuncTy.retMode.Suffix() + "' is not a subtype of " + inconsistentTypesText
                                )
                                builder.Emit()
                            }
                            if (!childFunc.IsConst() && parentDecl.IsConst()) {
                                let inheritance = if (!checkingDecls.isEmpty() && checkingDecls[0].astKind == ASTKind.EXTEND_DECL) {
                                    "extended type"
                                } else {
                                    "parent class or interfaces"
                                }
                                let builder = diag.DiagnoseRefactor(
                                    DiagKindRefactor.sema_inherit_member_kind_inconsistent,
                                    DeclIdentifierRange(childFunc),
                                    arguments: ["non-constant function", childFunc.identifier.Val(), "'const' function", inheritance]
                                )
                                builder.AddNote(DeclIdentifierRange(parentDecl), "found 'const' function here")
                                builder.Emit()
                            }
                        }
                        return sameSignature
                    }
                }
            }
        }
        return false
    }

    internal func CheckMutModifierCompatible(parent: MemberSignature, child: Decl): Unit {
        if (let None <- parent.decl) {
            return
        }
        let parentDecl = parent.decl.getOrThrow()
        if (!parentDecl.IsFunc()) {
            return
        }
        if (let Some(parentOuter) <- parentDecl.outerDecl) {
            if (parentOuter.astKind != ASTKind.INTERFACE_DECL) {
                return
            }
        } else {
            return
        }
        var needsCheck = false
        if (let Some(outer) <- child.outerDecl) {
            if (let Some(extendDecl) <- (outer as ExtendDecl)) {
                if (let Some(ty) <- extendDecl.GetTy()) {
                    needsCheck = ty.IsStruct()
                }
            } else {
                // A sub-interface must keep the modifier as well, otherwise a struct implementing it could bypass
                // the check against the super interface.
                needsCheck = outer.astKind == ASTKind.STRUCT_DECL || outer.astKind == ASTKind.INTERFACE_DECL
            }
        }
        if (!needsCheck) {
            return
        }
        if (parentDecl.TestAttr(Attribute.MUT) != child.TestAttr(Attribute.MUT)) {
            var diagDecl: Decl = child
            if (!checkingDecls.isEmpty()) {
                if (let Some(childOuter) <- child.outerDecl) {
                    if (!SameDecl(childOuter, checkingDecls[0])) {
                        diagDecl = checkingDecls[0]
                    }
                }
            }
            let interfaceName = if (let Some(outer) <- parentDecl.outerDecl) { outer.identifier.Val() } else { "" }
            DiagnoseRefactor(diag, DiagKindRefactor.sema_incompatible_mut_modifier_between_struct_and_interface, diagDecl, arguments: [child.identifier.Val(), interfaceName]).Emit()
        }
    }

    internal func CheckAccessVisibility(parent: Decl, child: Decl, diagNode: Decl): Unit {
        var canBeImplemented = parent.TestAnyAttr(Attribute.ABSTRACT, Attribute.OPEN, Attribute.STATIC)
        if (let Some(parentOuter) <- parent.outerDecl) {
            canBeImplemented = canBeImplemented || parentOuter.astKind == ASTKind.INTERFACE_DECL
        }
        if (!canBeImplemented) {
            return
        }
        let weakVisibility =
            (parent.TestAttr(Attribute.PUBLIC) && !child.TestAttr(Attribute.PUBLIC)) ||
            (parent.TestAttr(Attribute.PROTECTED) && !child.TestAnyAttr(Attribute.PUBLIC, Attribute.PROTECTED)) ||
            (!parent.TestAnyAttr(Attribute.PUBLIC, Attribute.PROTECTED, Attribute.PRIVATE) && child.TestAttr(Attribute.PRIVATE))
        if (weakVisibility) {
            DiagWeakVisibility(diag, parent, child, diagNode)
        }
    }
}
