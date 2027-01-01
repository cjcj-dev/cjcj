package cjcj::sema.InheritanceChecker

import std.collection.*
import cjcj::ast.*
import cjcj::basic.{DiagKindRefactor, MakeRange}
import cjcj::sema.*

extend StructInheritanceChecker {
    internal func DiagnoseForInheritedMember(parent: MemberSignature, child: MemberSignature): Unit {
        if (let Some(parentDecl) <- parent.decl) {
            if (let Some(childDecl) <- child.decl) {
                if (parentDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR) && childDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR)) {
                    return
                }
                if (let Some(parentOuter) <- parentDecl.outerDecl) {
                    if (let Some(childOuter) <- childDecl.outerDecl) {
                        if (SameDecl(parentOuter, childOuter)) {
                            return
                        }
                    }
                }
                CheckSameNameInheritanceInfo(parent, childDecl)
                if (childDecl.astKind != parentDecl.astKind) {
                    return
                }
                if (parentDecl.astKind == ASTKind.PROP_DECL) {
                    if (CheckPropImplRelation(parent, child)) {
                        CheckInheritanceAttributes(parent, childDecl)
                        CheckPropertyInheritance(parent, child)
                    } else {
                        CheckInheritedPropOverload(parent, child)
                    }
                } else if (parentDecl.IsFunc()) {
                    if (CheckImplementationRelation(parent, child)) {
                        CheckInheritanceAttributes(parent, childDecl)
                    }
                }
                CheckNativeFFI(parent, child)
            }
        }
    }

    private func DiagnosePropertyConflict(site: Decl, other: PropDecl): Unit {
        let kind = if (other.isVar) {
            DiagKindRefactor.sema_property_have_same_declaration_in_inherit_mut
        } else {
            DiagKindRefactor.sema_property_have_same_declaration_in_inherit_immut
        }
        DiagnoseRefactor(diag, kind, site, arguments: [other.identifier.Val()]).Emit()
    }

    internal func DiagnoseForInheritedInterfaces(interfaceSig: MemberSignature, implDecls: MemberMap): Unit {
        if (let Some(interfaceDecl) <- interfaceSig.decl) {
            for (child in implDecls.Get(interfaceDecl.identifier.Val())) {
                if (let Some(childDecl) <- child.decl) {
                    CheckSameNameInheritanceInfo(interfaceSig, childDecl)
                    if (childDecl.astKind != interfaceDecl.astKind) {
                        continue
                    }
                    if (interfaceDecl.astKind == ASTKind.PROP_DECL) {
                        if (CheckPropImplRelation(interfaceSig, child)) {
                            if (let Some(other) <- child.conflictingProp) {
                                DiagnosePropertyConflict(checkingDecls[checkingDecls.size - 1], other)
                                continue
                            }
                            CheckInheritanceForInterface(interfaceSig, child)
                            CheckPropertyInheritance(interfaceSig, child)
                        } else {
                            CheckInheritedPropOverload(interfaceSig, child)
                        }
                    } else if (interfaceDecl.IsFunc()) {
                        if (CheckImplementationRelation(interfaceSig, child)) {
                            CheckIncompleteOverrideOrImplOfExtend(interfaceSig, child)
                            CheckInheritanceForInterface(interfaceSig, child)
                            CheckMutModifierCompatible(interfaceSig, childDecl)
                        }
                    }
                    CheckNativeFFI(interfaceSig, child)
                }
            }
            if (interfaceDecl.TestAttr(Attribute.DEFAULT)) {
                interfaceDecl.EnableAttr(Attribute.INTERFACE_IMPL)
            }
        }
    }

    internal func DiagnoseForUnimplementedInterfaces(members: MemberMap, structDecl: Decl): Unit {
        if (structDecl.TestAnyAttr(Attribute.IS_BROKEN, Attribute.HAS_BROKEN) || IsExternalForeign(structDecl) ||
            structDecl.TestAnyAttr(Attribute.OBJ_C_FOREIGN, Attribute.OBJ_C_FOREIGN_INTERFACE_HANDLE_WRAPPER) ||
            structDecl.TestAttr(Attribute.JAVA_FOREIGN_SYNTHETIC_WRAPPER)) {
            return
        }
        let prefix = if (structDecl.astKind == ASTKind.EXTEND_DECL) { "extend " } else { "" }
        let structName = prefix + InheritedDisplayName(structDecl)
        let unimplementedMembers = ArrayList<MemberSignature>()
        for (entry in members.OrderedEntries()) {
            let member = entry.signature
            if (let None <- member.decl) {
                continue
            }
            let memberDecl = member.decl.getOrThrow()
            let notInheritable = memberDecl.astKind != ASTKind.PROP_DECL && !memberDecl.IsFunc()
            if (notInheritable || (let Some(_) <- member.extendDecl) || opts.compileCjd) {
                continue
            }
            if (IsBuiltInOperatorFuncInExtend(diag, typeManager, member, structDecl)) {
                continue
            }
            if (structDecl.TestAttr(Attribute.COMMON) && member.isInheritedInterface &&
                IsCommonWithoutDefault(memberDecl) && (if (let Some(outer) <- memberDecl.outerDecl) { SameDecl(outer, structDecl) } else { false })) {
                continue
            }
            var skip = false
            if (let Some(outer) <- memberDecl.outerDecl) {
                skip = IsExternalForeign(outer)
                skip = skip || (outer.TestAttr(Attribute.ABSTRACT) && memberDecl.TestAttr(Attribute.ABSTRACT) &&
                    structDecl.astKind == ASTKind.EXTEND_DECL)
            }
            skip = skip || (structDecl.astKind == ASTKind.EXTEND_DECL &&
                memberDecl.TestAttr(Attribute.ABSTRACT) && !member.isInheritedInterface)
            if (skip) {
                continue
            }
            let isAbstractClass = structDecl.TestAttr(Attribute.ABSTRACT) && structDecl.astKind == ASTKind.CLASS_DECL
            let isAbstractDecl = isAbstractClass || structDecl.astKind == ASTKind.INTERFACE_DECL
            let isStaticAbsMember = memberDecl.TestAttr(Attribute.STATIC) && memberDecl.TestAttr(Attribute.ABSTRACT)
            if (let Some(other) <- member.conflictingProp) {
                DiagnosePropertyConflict(structDecl, other)
            } else if (memberDecl.TestAttr(Attribute.ABSTRACT) && !isAbstractDecl) {
                unimplementedMembers.add(member.Clone())
            } else if (member.shouldBeImplemented) {
                DiagnoseRefactor(diag, DiagKindRefactor.sema_interface_member_must_be_implemented, structDecl, arguments: [DeclKindText(memberDecl), entry.name, structName]).Emit()
            } else if (let Some(outer) <- memberDecl.outerDecl) {
                if (!SameDecl(outer, structDecl)) {
                    if (isStaticAbsMember && isAbstractClass) {
                        DiagnoseRefactor(
                            diag,
                            DiagKindRefactor.sema_inherit_abstract_class_static_unimplement_func,
                            structDecl,
                            MakeRange(structDecl.identifier.Begin(), structDecl.identifier.End()),
                            arguments: [structName, DeclKindText(memberDecl), entry.name]
                        ).Emit()
                    } else if (!member.inconsistentTypes.IsEmpty()) {
                        DiagnoseInheritedInsconsistType(member, structDecl)
                    }
                }
            }
        }
        if (!unimplementedMembers.isEmpty()) {
            let kind = if (structDecl.IsClassLikeDecl()) {
                DiagKindRefactor.sema_class_need_abstract_modifier_or_func_need_impl
            } else {
                DiagKindRefactor.sema_need_member_implementation
            }
            let builder = diag.DiagnoseRefactor(kind, DeclRange(structDecl), arguments: [structName])
            let orderedUnimplementedMembers = ArrayList<MemberSignature>()
            for (member in unimplementedMembers) {
                AddInheritanceMemberSignatureByDeclAndTy(orderedUnimplementedMembers, member)
            }
            for (member in orderedUnimplementedMembers) {
                if (let Some(memberDecl) <- member.decl) {
                    let abstractType = if (if (let Some(outer) <- memberDecl.outerDecl) {
                        outer.astKind == ASTKind.CLASS_DECL
                    } else { false }) { "abstract" } else { "interface" }
                    let identifierName = if (CountByDecl(unimplementedMembers, memberDecl) > 1) {
                        UnimplementedIdentifier(member)
                    } else {
                        "'" + memberDecl.identifier.Val() + "'"
                    }
                    builder.AddNote(
                        DeclRange(memberDecl),
                        "unimplemented ${abstractType} ${DeclKindText(memberDecl)} ${identifierName}"
                    )
                }
            }
            builder.Emit()
        }
    }

    internal func DiagnoseForConflictInheritance(decl: InheritableDecl, members: MemberMap): Unit {
        for (name in members.Names()) {
            let found = members.Get(name)
            // Only functions and properties allow overloading; properties overload by receiver mode.
            var allFunc = true
            var allProp = true
            for (member in found) {
                if (!member.IsFunc()) {
                    allFunc = false
                }
                if (!member.IsProp()) {
                    allProp = false
                }
            }
            if (found.size > 1 && !allFunc && !allProp) {
                let builder = DiagnoseRefactor(
                    diag,
                    DiagKindRefactor.sema_inherit_super_member_kind_inconsistent,
                    decl,
                    MakeRange(decl.identifier.Begin(), decl.identifier.End()),
                    arguments: [name]
                )
                let sortedDecls = ArrayList<Decl>()
                for (member in found) {
                    if (let Some(memberDecl) <- member.decl) {
                        AddInheritanceDeclUniqueByPosition(sortedDecls, memberDecl)
                    }
                }
                for (memberDecl in sortedDecls) {
                    AddNote(builder, memberDecl,
                        MakeRange(memberDecl.identifier.Begin(), memberDecl.identifier.End()),
                        DeclKindText(memberDecl) + " member")
                }
                builder.Emit()
            } else {
                for (member in found) {
                    if (!member.inconsistentTypes.IsEmpty() && member.IsProp()) {
                        DiagnoseInheritedInsconsistType(member, decl)
                    }
                }
            }
        }
    }

    internal func DiagnoseInheritedInsconsistType(member: MemberSignature, node: Node): Unit {
        if (let Some(memberDecl) <- member.decl) {
            let typeName = if (memberDecl.astKind == ASTKind.PROP_DECL) { "type" } else { "return type" }
            var range = MakeRange(node.begin, node.end)
            if (let Some(decl) <- (node as Decl)) {
                range = MakeRange(decl.identifier.Begin(), decl.identifier.End())
            }
            let builder = DiagnoseRefactor(
                diag,
                DiagKindRefactor.sema_inherit_member_type_inconsistent,
                node,
                range,
                arguments: [typeName, DeclKindText(memberDecl), memberDecl.identifier.Val()]
            )
            builder.AddNote("conflict types are " + StringifyInconsistentTypes(member.inconsistentTypes))
            builder.Emit()
        }
    }

    internal func DiagnoseForOverriddenMember(child: MemberSignature): Unit {
        if (child.replaceOther) {
            return
        }
        if (let Some(childDecl) <- child.decl) {
            let typeText = DeclKindText(childDecl)
            if (childDecl.TestAttr(Attribute.OVERRIDE)) {
                DiagnoseRefactor(diag, DiagKindRefactor.sema_missing_overridden_func, childDecl, arguments: [typeText, childDecl.identifier.Val(), typeText]).Emit()
            } else if (childDecl.TestAttr(Attribute.REDEF) && childDecl.TestAttr(Attribute.STATIC)) {
                DiagnoseRefactor(diag, DiagKindRefactor.sema_missing_redefined_func, childDecl, childDecl.begin, arguments: [typeText, childDecl.identifier.Val(), typeText]).Emit()
            }
        }
    }
}
