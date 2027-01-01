package cjcj::sema.InheritanceChecker

import std.collection.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor
import cjcj::sema.*
import cjcj::sema.NativeFFI.Java.GenerateJavaForeignAbstractStub
import cjcj::sema.NativeFFI.ObjC.GenerateObjCForeignAbstractStub

extend StructInheritanceChecker {
    public func Check(): Unit {
        if (pkg.TestAnyAttr(Attribute.IMPORTED, Attribute.TOOL_ADD)) {
            return
        }
        let nominalDecls = ArrayList<InheritableDecl>()
        let extendDecls = ArrayList<ExtendDecl>()
        let walker = Walker(pkg, visitPre: { node: Node =>
            if (!NeedCheck(node)) {
                return VisitAction.WALK_CHILDREN
            }
            if (node.TestAttr(Attribute.IS_BROKEN) || !Ty.IsTyCorrect(node.GetTy())) {
                return VisitAction.SKIP_CHILDREN
            }
            if (let Some(inheritable) <- (node as InheritableDecl)) {
                if (let Some(extendDecl) <- (node as ExtendDecl)) {
                    if (IsExtendVisibleInCurpkg(extendDecl)) {
                        extendDecls.add(extendDecl)
                    }
                } else {
                    nominalDecls.add(inheritable)
                }
            }
            return VisitAction.SKIP_CHILDREN
        })
        walker.Walk()
        let localCount = extendDecls.size
        for (decl in GetAllNeedCheckExtended()) {
            if (!decl.TestAttr(Attribute.IS_BROKEN) && Ty.IsTyCorrect(decl.GetTy()) && IsExtendVisibleInCurpkg(decl)) {
                extendDecls.add(decl)
            }
        }
        for (decl in nominalDecls) {
            CheckMembersWithInheritedDecls(decl)
        }
        for (decl in extendDecls) {
            CheckMembersWithInheritedDecls(decl)
        }
        // A different extension may supply the interface. Wait for all implementations.
        for (i in 0..localCount) {
            let ext = extendDecls[i]
            let ty = ext.GetTy() ?? continue
            if (!ty.IsStruct() || !ty.IsImmutableType()) { continue }
            for (member in ext.members) {
                if (!member.IsFunc() || !member.TestAttr(Attribute.MUT) ||
                    member.TestAttr(Attribute.INTERFACE_IMPL)) { continue }
                let modifiers = member.GetModifiersOrNone() ?? continue
                for (modifier in modifiers) {
                    if (modifier.modifier == TokenKind.MUT) {
                        DiagnoseRefactor(diag, DiagKindRefactor.sema_invalid_mut_modifier_extend_of_struct,
                            modifier, ty.String()).Emit()
                    }
                }
            }
        }
        CheckAllUpperBoundsConfliction()
        CheckInstDupFuncsInNominalDecls(this)
        GenerateJavaForeignAbstractStub(structInheritedMembers)
        GenerateObjCForeignAbstractStub(structInheritedMembers)
    }

    public func CheckInstWithCStructTypeArg(node: Node): Unit {
        CheckInstWithCStructTypeArgImpl(this, node)
    }

    public func GetStoredMembersForDecl(decl: InheritableDecl): MemberMap {
        if (let Some(members) <- structInheritedMembers.get(decl)) {
            return members
        }
        return MemberMap()
    }

    public func CheckMembersWithInheritedDecls(decl: InheritableDecl): Unit {
        if (structInheritedMembers.contains(decl)) {
            return
        }
        checkingDecls.add(decl)
        let interfaceMembers = GetAndCheckInheritedInterfaces(decl)
        let instanceMembers = GetAndCheckInheritedMembers(decl)
        let visiblePair = GetVisibleExtendMembersForExtend(decl)
        let visibleExtendMembers = visiblePair[0]
        let invisibleMembers = visiblePair[1]
        if (let Some(declTy) <- decl.GetTy()) {
            MergeInheritedMembers(visibleExtendMembers, instanceMembers, declTy)
        }
        for (entry in interfaceMembers.OrderedEntries()) {
            CheckExtendExportDependence(decl, entry.signature, visibleExtendMembers)
        }
        for (member in decl.GetMemberDecls()) {
            if (!Ty.IsTyCorrect(member.GetTy()) || (let None <- member.outerDecl) ||
                member.TestAttr(Attribute.CONSTRUCTOR)) {
                continue
            }
            let memberSig = MemberSignature(
                decl: member,
                ty: member.GetTy(),
                structTy: decl.GetTy(),
                extendDecl: None
            )
            for (bounds in GetAllGenericUpperBounds(typeManager, member)) {
                memberSig.upperBounds.add(bounds)
            }
            for (parent in visibleExtendMembers.Get(member.identifier.Val())) {
                DiagnoseForInheritedMember(parent, memberSig)
            }
            for (parent in invisibleMembers.Get(member.identifier.Val())) {
                DiagnoseForInheritedMember(parent, memberSig)
            }
            let updatedSig = UpdateInheritedMemberIfNeeded(visibleExtendMembers, memberSig)
            let _ = updatedSig
        }
        for (entry in interfaceMembers.OrderedEntries()) {
            entry.signature.isInheritedInterface = true
            DiagnoseForInheritedInterfaces(entry.signature, visibleExtendMembers)
        }
        if (let Some(declTy) <- decl.GetTy()) {
            MergeInheritedMembers(interfaceMembers, visibleExtendMembers, declTy)
        }
        for (entry in interfaceMembers.OrderedEntries()) {
            DiagnoseForOverriddenMember(entry.signature)
        }
        DiagnoseForUnimplementedInterfaces(interfaceMembers, decl)
        RemoveMembersShouldNotInherit(interfaceMembers)
        checkingDecls.remove(at: checkingDecls.size - 1)
        for (entry in interfaceMembers.OrderedEntries()) {
            entry.signature.isInheritedInterface = false
            entry.signature.extendDecl = None
        }
        structInheritedMembers[decl] = interfaceMembers
    }

    internal func GetAndCheckInheritedInterfaces(decl: InheritableDecl): MemberMap {
        let interfaceTys = ArrayList<Ty>()
        for (typeNode in decl.inheritedTypes) {
            if (let Some(inheritedTy) <- typeNode.GetTy()) {
                if (let Some(baseDecl) <- Ty.GetInheritableDeclPtrOfTy(inheritedTy)) {
                    if (baseDecl.astKind == ASTKind.INTERFACE_DECL && !baseDecl.TestAttr(Attribute.IN_REFERENCE_CYCLE)) {
                        CheckMembersWithInheritedDecls(baseDecl)
                        interfaceTys.add(inheritedTy)
                    }
                }
            }
        }
        let members = MemberMap()
        for (interfaceTy in OrderedUniqueTypes(interfaceTys)) {
            if (let Some(interfaceDecl) <- Ty.GetInheritableDeclPtrOfTy(interfaceTy)) {
                MergeInheritedMembers(members, GetStoredMembersForDecl(interfaceDecl), interfaceTy, inheritedInterfaces: true)
            }
        }
        DiagnoseForConflictInheritance(decl, members)
        return members
    }

    internal func GetInheritedSuperMembers(
        decl: InheritableDecl,
        baseTy: Ty,
        curFile: File,
        ignoreExtends!: Bool = false
    ): MemberMap {
        let members = MemberMap()
        MergeInheritedMembers(members, GetStoredMembersForDecl(decl), baseTy)
        if (let Some(currentPkg) <- curFile.curPackage) {
            RemoveInvisibleMember(members, currentPkg.fullPackageName)
        }
        if (baseTy.IsClass()) {
            RemoveInapplicableAncestorMembers(typeManager, members, baseTy)
        }
        if (ignoreExtends) {
            return members
        }
        for (extendDecl in CollectExtendsForDecl(decl, baseTy)) {
            if ((let None <- extendDecl.extendedType) || !Ty.IsTyCorrect(extendDecl.extendedType.getOrThrow().GetTy())) {
                continue
            }
            if (!importManager.IsExtendAccessible(curFile, extendDecl, None)) {
                continue
            }
            if (IsInapplicableExtension(typeManager, extendDecl, baseTy)) {
                continue
            }
            CheckMembersWithInheritedDecls(extendDecl)
            if (structInheritedMembers.contains(extendDecl)) {
                let allVisibleMember = GetStoredMembersForDecl(extendDecl).Clone()
                if (let Some(currentPkg) <- curFile.curPackage) {
                    RemoveInvisibleMember(allVisibleMember, currentPkg.fullPackageName)
                }
                let applicable = typeManager.CheckExtendWithConstraint(baseTy, Some(extendDecl))
                allVisibleMember.RemoveIf({ entry =>
                    let isProp = entry.decl.map({ d => d.astKind == ASTKind.PROP_DECL }) ?? false
                    if (isProp) { entry.extendDecl = Some(extendDecl) }
                    isProp && !applicable
                })
                MergeInheritedMembers(members, allVisibleMember, baseTy)
            }
        }
        for (entry in members.OrderedEntries()) { entry.signature.extendDecl = None }
        return members
    }

    private func GetAndCheckInheritedMembers(decl: InheritableDecl): MemberMap {
        if (!Ty.IsTyCorrect(decl.GetTy())) {
            return MemberMap()
        }
        if (let Some(classDecl) <- (decl as ClassDecl)) {
            if (let Some(superDecl) <- classDecl.GetSuperClassDecl()) {
                if (let Some(declTy) <- classDecl.GetTy()) {
                    if (let Some(classTy) <- (declTy as ClassTy)) {
                        if (let Some(superTy) <- classTy.GetSuperClassTy()) {
                            return GetInheritedMembersFromBase(decl, superDecl, superTy)
                        }
                    }
                }
            }
        } else if (let Some(extendDecl) <- (decl as ExtendDecl)) {
            if (let Some(extendedType) <- extendDecl.extendedType) {
                if (let Some(extendedTy) <- extendedType.GetTy()) {
                    if (let Some(baseDecl) <- Ty.GetInheritableDeclPtrOfTy(extendedTy)) {
                        return GetInheritedMembersFromBase(decl, baseDecl, extendedTy)
                    }
                }
            }
        }
        return MemberMap()
    }

    private func GetInheritedMembersFromBase(
        decl: InheritableDecl,
        baseDecl: InheritableDecl,
        baseTy: Ty
    ): MemberMap {
        var effectiveBaseDecl = baseDecl
        if (let Some(specificDecl) <- baseDecl.specificImplementation) {
            if (let Some(specificInheritable) <- (specificDecl as InheritableDecl)) {
                effectiveBaseDecl = specificInheritable
            }
        }
        if (effectiveBaseDecl.TestAttr(Attribute.IN_REFERENCE_CYCLE)) {
            return MemberMap()
        }
        CheckMembersWithInheritedDecls(effectiveBaseDecl)
        if (let Some(curFile) <- decl.curFile) {
            return GetInheritedSuperMembers(
                effectiveBaseDecl,
                baseTy,
                curFile,
                ignoreExtends: decl.astKind == ASTKind.EXTEND_DECL
            )
        }
        return MemberMap()
    }
}
