package cjcj::sema.InheritanceChecker

import std.collection.*
import cjcj::ast.*
import cjcj::sema.*

private func IsInterfaceMember(member: MemberSignature): Bool {
    let outerDecl = member.decl.flatMap({ decl => decl.outerDecl }) ?? return false
    return outerDecl.astKind == ASTKind.INTERFACE_DECL
}

extend StructInheritanceChecker {
    internal func RemoveAbstractMembers(members: MemberMap): Unit {
        members.RemoveIf({ signature => signature.decl.map({ decl => decl.TestAttr(Attribute.ABSTRACT) }) ?? false })
    }

    public func ComputeInconsistentTypes(
        child: MemberSignature,
        parent: MemberSignature,
        updated: MemberSignature,
        status: (Bool, Bool),
        inconsistentTypes: ModalTySet
    ): Bool {
        let parentTy = FuncTyFromOption(parent.ty)
        let childTy = FuncTyFromOption(child.ty)
        if (let Some(parentFuncTy) <- parentTy) {
            if (let Some(childFuncTy) <- childTy) {
                var hasConsistentReturnTy = true
                if (status[0]) {
                    let parentAbstract = parent.decl.map({ decl => decl.TestAttr(Attribute.ABSTRACT) }) ?? false
                    let childAbstract = child.decl.map({ decl => decl.TestAttr(Attribute.ABSTRACT) }) ?? false
                    let isValidOverride = parentAbstract || !childAbstract
                    hasConsistentReturnTy = isValidOverride && AreReturnTypesCompatible(parentFuncTy, childFuncTy)
                    let bothInterfaceMember = status[1] && IsInterfaceMember(child) && IsInterfaceMember(parent)
                    let needUpdateTy = bothInterfaceMember && (!parentAbstract || childAbstract) &&
                        AreReturnTypesCompatible(childFuncTy, parentFuncTy)
                    hasConsistentReturnTy = hasConsistentReturnTy || needUpdateTy
                    if (needUpdateTy) {
                        updated.ty = parentFuncTy
                    }
                }
                if (!hasConsistentReturnTy) {
                    SetPossibleInconsistentType(parent, child, inconsistentTypes)
                }
                return hasConsistentReturnTy
            }
        }
        return true
    }

    // Properties of one name and mode have to agree on the type.
    private func ComputeInconsistentPropTypes(child: MemberSignature, parent: MemberSignature, inconsistentTypes: ModalTySet): Unit {
        let parentTy = parent.ty ?? return ()
        let childTy = child.ty ?? return ()
        if (!Ty.IsTyCorrect(parentTy) || !Ty.IsTyCorrect(childTy)) { return }
        if (!typeManager.IsTyEqual(parentTy, childTy)) {
            SetPossibleInconsistentType(parent, child, inconsistentTypes)
        }
    }

    private func AcceptsConstraints(required: MemberSignature, candidate: MemberSignature): Bool {
        let req = required.decl.getOrThrow()
        let impl = candidate.decl.getOrThrow()
        if (req.IsConst() && !impl.IsConst()) { return false }
        if (required.upperBounds.size != candidate.upperBounds.size) { return false }
        if (required.upperBounds.isEmpty()) { return true }
        let mapping = typeManager.GenerateGenericMappingFromGeneric(req, impl)
        for (i in 0..candidate.upperBounds.size) {
            for (bound in candidate.upperBounds[i].values) {
                if (bound.IsAny()) { continue }
                if (!required.upperBounds[i].values.any({ ty =>
                    typeManager.IsSubtype(typeManager.GetInstantiatedTy(ty, mapping), bound)
                })) { return false }
            }
        }
        return true
    }

    public func UpdateInheritedMemberIfNeeded(
        inheritedMembers: MemberMap,
        child: MemberSignature,
        inheritedInterfaces!: Bool = false
    ): MemberSignature {
        let childDecl = child.decl ?? return child
        let updated = child.Clone()
        var needImplement = inheritedInterfaces
        if (let Some(outer) <- childDecl.outerDecl) {
            needImplement = needImplement || outer.astKind == ASTKind.INTERFACE_DECL
        }
        let inconsistentTypes = ModalTySet()
        for (entry in inheritedMembers.GetEntries(childDecl.identifier.Val())) {
            let parent = entry.signature.Clone()
            if (let None <- parent.decl) {
                continue
            }
            let parentDecl = parent.decl.getOrThrow()
            if (parentDecl.astKind != childDecl.astKind || !SameModalInputs(parentDecl, childDecl)) {
                continue
            }
            let bothInterfaces = InterfaceOuter(parentDecl).isSome() && InterfaceOuter(childDecl).isSome()
            let parentDefault = parent.hasInheritedDefault || HasDefaultImpl(parentDecl)
            let childDefault = child.hasInheritedDefault || HasDefaultImpl(childDecl)
            let conflict = if (inheritedInterfaces) {
                parent.shouldBeImplemented || child.shouldBeImplemented || (parentDefault && childDefault)
            } else if (childDecl.TestAttr(Attribute.ABSTRACT)) {
                parent.shouldBeImplemented
            } else {
                !IsRelationExtend(child) && parentDefault && HasDefaultImpl(childDecl)
            }
            var replaceParent = parentDecl.TestAttr(Attribute.ABSTRACT) || !childDecl.TestAttr(Attribute.ABSTRACT)
            var shouldUpdate = true
            var inconsistentType = needImplement && TyOptionsDiffer(parent.ty, child.ty)
            if (parentDecl.IsFunc()) {
                if (childDecl.TestAttr(Attribute.GENERIC) && parentDecl.TestAttr(Attribute.GENERIC)) {
                    let typeMapping = typeManager.GenerateGenericMappingFromGeneric(parentDecl, childDecl)
                    if (let Some(parentTy) <- parent.ty) {
                        parent.ty = typeManager.GetInstantiatedTy(parentTy, typeMapping)
                    }
                }
                let parentFuncTy = FuncTyFromOption(parent.ty)
                let childFuncTy = FuncTyFromOption(child.ty)
                let sameStatus = parentDecl.TestAttr(Attribute.STATIC) == childDecl.TestAttr(Attribute.STATIC) &&
                    childDecl.TestAttr(Attribute.GENERIC) == parentDecl.TestAttr(Attribute.GENERIC)
                shouldUpdate = false
                if (let Some(parentFt) <- parentFuncTy) {
                    if (let Some(childFt) <- childFuncTy) {
                        shouldUpdate = sameStatus && typeManager.IsFuncParameterTypesIdentical(parentFt, childFt)
                    }
                }
                let consistent = ComputeInconsistentTypes(
                    child,
                    parent,
                    updated,
                    (shouldUpdate, inheritedInterfaces),
                    inconsistentTypes
                )
                inconsistentType = inconsistentType && !consistent
                if (shouldUpdate && bothInterfaces && (inheritedInterfaces ||
                    parentDecl.TestAttr(Attribute.ABSTRACT) || childDecl.TestAttr(Attribute.ABSTRACT))) {
                    let required = if (replaceParent) { parent } else { child }
                    let candidate = if (replaceParent) { child } else { parent }
                    if (!AcceptsConstraints(required, candidate)) {
                        if (required.decl.getOrThrow().TestAttr(Attribute.ABSTRACT) &&
                            AreReturnTypesCompatible(FuncTyFromOption(candidate.ty).getOrThrow(),
                                FuncTyFromOption(required.ty).getOrThrow()) && AcceptsConstraints(candidate, required)) {
                            replaceParent = !replaceParent
                            updated.ty = child.ty
                        } else {
                            if (conflict) { entry.signature.shouldBeImplemented = true }
                            shouldUpdate = false
                        }
                    }
                }
            } else if (parentDecl.astKind == ASTKind.PROP_DECL) {
                // Both have the same mode here. A different type is a conflict, not an override.
                ComputeInconsistentPropTypes(child, parent, inconsistentTypes)
                shouldUpdate = !TyOptionsDiffer(parent.ty, child.ty)
                if (!inconsistentTypes.IsEmpty()) {
                    UpdateInconsistentTypesForInheritance(entry.signature, parent, inconsistentTypes)
                }
            } else if (inconsistentType) {
                SetPossibleInconsistentType(parent, child, inconsistentTypes)
            }
            CheckNativeFFI(parent, child)
            if (shouldUpdate) {
                // A more specific modal default stays selected, whichever interface is merged first.
                let keepParent = OverridesModalDefault(parent, childDecl)
                if (replaceParent && !keepParent) {
                    entry.signature = updated.Clone()
                }
                entry.signature.hasInheritedDefault = inheritedInterfaces && (parentDefault || childDefault)
                if (inheritedInterfaces && bothInterfaces && parentDecl.IsFunc()) {
                    let a = (parentDecl.outerDecl.getOrThrow() as InterfaceDecl).getOrThrow()
                    let b = (childDecl.outerDecl.getOrThrow() as InterfaceDecl).getOrThrow()
                    if (parentDecl.TestAttr(Attribute.MUT) != childDecl.TestAttr(Attribute.MUT) &&
                        !refEq(a, b) && !a.GetAllSuperDecls().contains(b) && !b.GetAllSuperDecls().contains(a)) {
                        entry.signature.conflictingMutFunc = if (refEq(entry.signature.decl.getOrThrow(), parentDecl)) {
                            child.decl
                        } else { parent.decl }
                    } else if (entry.signature.conflictingMutFunc.isNone()) {
                        entry.signature.conflictingMutFunc = parent.conflictingMutFunc ?? child.conflictingMutFunc
                    }
                }
                if (parentDecl.astKind == ASTKind.PROP_DECL && (inheritedInterfaces ||
                    (bothInterfaces && parent.extendDecl.isSome() && child.extendDecl.isSome()))) {
                    let first = (parentDecl as PropDecl).getOrThrow()
                    let second = (childDecl as PropDecl).getOrThrow()
                    if (first.isVar != second.isVar) {
                        entry.signature.conflictingProp = if (replaceParent) { first } else { second }
                    } else if (parent.conflictingProp.isSome()) {
                        entry.signature.conflictingProp = parent.conflictingProp
                    } else {
                        entry.signature.conflictingProp = child.conflictingProp
                    }
                }
                entry.signature.replaceOther = true
                if (needImplement && (!parent.inconsistentTypes.IsEmpty() || inconsistentType)) {
                    UpdateInconsistentTypesForInheritance(entry.signature, parent, inconsistentTypes)
                }
                MergeUpperBoundsForInheritance(typeManager, entry.signature, parent, inheritedInterfaces)
                MergeUpperBoundsForInheritance(typeManager, entry.signature, child, inheritedInterfaces)
                if ((let None <- parent.extendDecl) || (let None <- child.extendDecl)) {
                    entry.signature.extendDecl = None
                }
                entry.signature.isInheritedInterface = child.isInheritedInterface && inheritedInterfaces
                let relationExtend = IsRelationExtend(child)
                let modalConflicts = ArrayList<Decl>()
                if (HasModalInputs(childDecl) && !IsConcreteMember(parentDecl) && !IsConcreteMember(childDecl) &&
                    (keepParent || entry.signature.isInheritedInterface || !relationExtend)) {
                    // Another interface contributes a default: only a default overriding all the others settles them.
                    let defaults = if (entry.signature.isInheritedInterface || !relationExtend) {
                        MergeModalDefaults(parent, child)
                    } else {
                        GetModalDefaults(parent)
                    }
                    if (defaults.size > 1) { modalConflicts.add(all: defaults) }
                    entry.signature.shouldBeImplemented = !modalConflicts.isEmpty()
                } else {
                    // A member of the declaration itself or of its superclass implements whatever was inherited.
                    entry.signature.shouldBeImplemented = conflict
                }
                entry.signature.modalConflicts.clear()
                entry.signature.modalConflicts.add(all: modalConflicts)
                return entry.signature
            }
        }
        inheritedMembers.Add(childDecl.identifier.Val(), updated)
        return updated
    }

    private func IsRelationExtend(child: MemberSignature): Bool {
        if (checkingDecls.isEmpty()) {
            return true
        }
        if (checkingDecls[0].astKind != ASTKind.EXTEND_DECL) {
            return true
        }
        if (let Some(childExtend) <- child.extendDecl) {
            if (let Some(curExtend) <- (checkingDecls[0] as ExtendDecl)) {
                return typeManager.IsExtendInheritRelation(curExtend, childExtend)[0]
            }
        }
        return true
    }

    public func MergeInheritedMembers(
        members: MemberMap,
        otherMembers: MemberMap,
        structTy: Ty,
        inheritedInterfaces!: Bool = false
    ): Unit {
        if (otherMembers.IsEmpty()) {
            return
        }
        let mts = MultiTypeSubst()
        typeManager.GenerateGenericMapping(mts, structTy)
        let typeMapping = MultiTypeSubstToTypeSubst(mts)
        let source: Iterable<MemberMapEntry> = if (refEq(members, otherMembers)) {
            // The destination can grow during the merge. Freeze the traversal
            // for callers that pass the same map as source and destination.
            let snapshot = ArrayList<MemberMapEntry>(otherMembers.Size())
            for (entry in otherMembers.OrderedEntries()) { snapshot.add(entry) }
            snapshot
        } else {
            otherMembers.OrderedEntries()
        }
        for (entry in source) {
            if (typeMapping.IsEmpty() && !inheritedInterfaces) {
                let _ = UpdateInheritedMemberIfNeeded(members, entry.signature, inheritedInterfaces: false)
                continue
            }
            let memberSig = entry.signature.Clone()
            if (inheritedInterfaces) {
                memberSig.isInheritedInterface = true
            }
            if (!typeMapping.IsEmpty()) {
                if (let Some(ty) <- memberSig.ty) {
                    memberSig.ty = typeManager.GetInstantiatedTy(ty, typeMapping)
                }
                if (let Some(sigStructTy) <- memberSig.structTy) {
                    memberSig.structTy = typeManager.GetInstantiatedTy(sigStructTy, typeMapping)
                }
                UpdateUpperBoundsSetForInheritance(typeManager, memberSig.upperBounds, typeMapping)
            }
            let _ = UpdateInheritedMemberIfNeeded(members, memberSig, inheritedInterfaces: inheritedInterfaces)
        }
    }

    internal func AreReturnTypesCompatible(parentTy: FuncTy, childTy: FuncTy, inconsistentTypes!: ModalTySet = ModalTySet()): Bool {
        // Modes count for copy types too: an override must keep the signature callers see.
        for (value in inconsistentTypes.values) {
            if (!childTy.retMode.IsSubMode(value.mode) ||
                !typeManager.IsSubtype(childTy.retTy, value.ty, implicitBoxed: false)) {
                return false
            }
        }
        if (!CheckReturnOverrideByGeneric(parentTy, childTy)) {
            return false
        }
        return childTy.retMode.IsSubMode(parentTy.retMode) &&
            typeManager.IsSubtype(childTy.retTy, parentTy.retTy, implicitBoxed: false)
    }

    internal func CheckReturnOverrideByGeneric(parentTy: FuncTy, childTy: FuncTy): Bool {
        if (!Ty.IsTyCorrect(childTy.retTy) || !Ty.IsTyCorrect(parentTy.retTy)) {
            return true
        }
        if (!childTy.retTy.IsGeneric() || SameTy(parentTy.retTy, childTy.retTy)) {
            return true
        }
        if (let Some(genericTy) <- (childTy.retTy as GenericsTy)) {
            if (genericTy.upperBounds.isEmpty()) {
                return false
            }
            for (upper in genericTy.upperBounds) {
                if (!upper.IsInterface() && !upper.IsGeneric()) {
                    return true
                }
            }
        }
        return false
    }
}
