package cjcj::sema.InheritanceChecker

import std.collection.*
import cjcj::ast.*
import cjcj::basic.{DiagKindRefactor, MakeRange}
import cjcj::sema.*

extend StructInheritanceChecker {
    internal func CollectExtendsForDecl(decl: InheritableDecl, baseTy: Ty): ArrayList<ExtendDecl> {
        let out = ArrayList<ExtendDecl>()
        for (extendDecl in typeManager.GetDeclExtends(decl)) {
            out.add(extendDecl)
        }
        for (extendDecl in typeManager.GetAllExtendsByTy(baseTy)) {
            out.add(extendDecl)
        }
        return OrderedUniqueDecls(out)
    }

    private func AllExtendsImportedFromSamePackage(extends: ArrayList<ExtendDecl>): Bool {
        if (extends.isEmpty()) {
            return true
        }
        var packageName: Option<String> = None
        for (extendDecl in extends) {
            if (!extendDecl.TestAttr(Attribute.IMPORTED)) {
                return false
            }
            if (let Some(existing) <- packageName) {
                if (existing != extendDecl.fullPackageName) {
                    return false
                }
            } else {
                packageName = extendDecl.fullPackageName
            }
        }
        return true
    }

    private func CollectPublicNeedCheckExtends(extends: ArrayList<ExtendDecl>, out: ArrayList<ExtendDecl>): Unit {
        if (AllExtendsImportedFromSamePackage(extends)) {
            return
        }
        for (extendDecl in extends) {
            if (extendDecl.TestAttr(Attribute.PUBLIC)) {
                out.add(extendDecl)
            }
        }
    }

    internal func GetAllNeedCheckExtended(): ArrayList<ExtendDecl> {
        let out = ArrayList<ExtendDecl>()
        for (decl in OrderedUniqueDecls(typeManager.GetAllExtendedDecls())) {
            if (decl.TestAttr(Attribute.IMPORTED) && decl.TestAttr(Attribute.PUBLIC)) {
                CollectPublicNeedCheckExtends(typeManager.GetDeclExtends(decl), out)
            }
        }

        for (ty in OrderedUniqueTypes(typeManager.GetAllExtendedBuiltIn().values)) {
            CollectPublicNeedCheckExtends(typeManager.GetBuiltinTyExtends(ty), out)
        }
        return OrderedUniqueDecls(out)
    }

    private func CollectExtendByInterfaceInherit(
        otherExtends: ArrayList<ExtendDecl>,
        curDecl: ExtendDecl
    ): ArrayList<ExtendDecl> {
        let ordered = ArrayList<ExtendDecl>()
        let extendedDecl = GetOrderingExtendedDecl(curDecl)
        for (otherExtend in otherExtends) {
            if (SameDecl(otherExtend, curDecl)) {
                continue
            }
            let areAllFromOtherPkg = otherExtend.fullPackageName != pkg.fullPackageName &&
                curDecl.fullPackageName != pkg.fullPackageName && IsExtendVisibleInCurpkg(otherExtend)
            if (otherExtend.fullPackageName != curDecl.fullPackageName && !areAllFromOtherPkg) {
                if (let Some(curFile) <- curDecl.curFile) {
                    if (importManager.IsExtendAccessible(curFile, otherExtend, None)) {
                        ordered.add(otherExtend)
                    }
                }
                continue
            }
            let skipExtend = DeterminingSkipExtendByInheritanceRelationship(curDecl, otherExtend, extendedDecl)
            if ((let None <- skipExtend) || !skipExtend.getOrThrow()) {
                ordered.add(otherExtend)
            }
        }
        return OrderedUniqueDecls(ordered)
    }

    private func GetOrderingExtendedDecl(curDecl: ExtendDecl): Option<Decl> {
        if (let Some(curTy) <- curDecl.GetTy()) {
            if (let Some(decl) <- Ty.GetDeclPtrOfTy(curTy)) {
                return Some(decl)
            }
        }
        if (let Some(extendedType) <- curDecl.extendedType) {
            if (let Some(refType) <- (extendedType as RefType)) {
                if (let Some(target) <- refType.GetTarget()) {
                    return Some(GetRealTarget(target))
                }
            }
        }
        return None
    }

    private func MergeTypeSubstForExtendOrdering(target: TypeSubst, source: TypeSubst): Unit {
        var mapIdx: Int64 = 0
        while (mapIdx < source.entries.size) {
            target.Put(source.entries.KeyAt(mapIdx).value, source.entries.ValueAt(mapIdx))
            mapIdx++
        }
    }

    private func BuildCurrentToOtherExtendTypeMapping(
        curDecl: ExtendDecl,
        otherExtend: ExtendDecl,
        extendedDecl: Option<Decl>
    ): TypeSubst {
        let out = TypeSubst()
        if (let None <- extendedDecl) {
            return out
        }
        let realExtendedDecl = extendedDecl.getOrThrow()
        if (let None <- curDecl.extendedType) {
            return out
        }
        if (let None <- otherExtend.extendedType) {
            return out
        }
        let curExtendedType = curDecl.extendedType.getOrThrow()
        let otherExtendedType = otherExtend.extendedType.getOrThrow()
        if (let None <- curExtendedType.GetTy()) {
            return out
        }
        if (let None <- otherExtendedType.GetTy()) {
            return out
        }
        let curExtendedTy = curExtendedType.GetTy().getOrThrow()
        let otherExtendedTy = otherExtendedType.GetTy().getOrThrow()
        let mappingOfExtendedToCur = GenerateTypeMapping(realExtendedDecl, curExtendedTy.typeArgs)
        let mappingOfExtendedToOther = GenerateTypeMapping(realExtendedDecl, otherExtendedTy.typeArgs)
        if (let Some(originalTy) <- realExtendedDecl.GetTy()) {
            for (typeArg in originalTy.typeArgs) {
                if (let Some(genericTy) <- (typeArg as GenericsTy)) {
                    let mapping = GenerateTypeMappingByTy(
                        mappingOfExtendedToCur.Get(genericTy),
                        mappingOfExtendedToOther.Get(genericTy)
                    )
                    MergeTypeSubstForExtendOrdering(out, mapping)
                }
            }
        }
        return out
    }

    private func DeterminingSkipExtendByInheritanceRelationship(
        curDecl: ExtendDecl,
        otherExtend: ExtendDecl,
        extendedDecl: Option<Decl>
    ): Option<Bool> {
        var skipExtend: Option<Bool> = None
        var lastLeft: Option<Ty> = None
        var lastRight: Option<Ty> = None
        let curToOtherMapping = BuildCurrentToOtherExtendTypeMapping(curDecl, otherExtend, extendedDecl)
        for (curDeclSuper in curDecl.inheritedTypes) {
            if (let None <- curDeclSuper.GetTy()) {
                continue
            }
            var curDeclSuperTy = curDeclSuper.GetTy().getOrThrow()
            if (!curToOtherMapping.IsEmpty()) {
                curDeclSuperTy = typeManager.GetInstantiatedTy(curDeclSuperTy, curToOtherMapping)
            }
            var hasSubImpl: Option<Ty> = None
            var hasSuperImpl: Option<Ty> = None
            // C++ src/Sema/InheritanceChecker/StructInheritanceChecker.cpp:592-593.
            GetInheritedTypesWithSpecificImpl(
                otherExtend.inheritedTypes,
                otherExtend.specificImplementation.isSome(),
                !opts.commonPartCjos.isEmpty()
            )
            for (otherSuper in otherExtend.inheritedTypes) {
                if (let None <- otherSuper.GetTy()) {
                    continue
                }
                let otherSuperTy = otherSuper.GetTy().getOrThrow()
                if (SameTy(otherSuperTy, curDeclSuperTy)) {
                    continue
                }
                if (typeManager.IsSubtype(otherSuperTy, curDeclSuperTy)) {
                    hasSubImpl = otherSuperTy
                }
                if (typeManager.IsSubtype(curDeclSuperTy, otherSuperTy)) {
                    hasSuperImpl = otherSuperTy
                }
            }
            if (let Some(subTy) <- hasSubImpl) {
                if (let Some(superTy) <- hasSuperImpl) {
                    let builder = DiagnoseRefactor(
                        diag,
                        DiagKindRefactor.sema_extend_check_sequence_cannot_decide,
                        curDecl
                    )
                    let inherChain = subTy.String() + " <: " + curDeclSuperTy.String() + " <: " + superTy.String()
                    builder.AddNote(
                        MakeRange(otherExtend.identifier.Begin(), otherExtend.identifier.End()),
                        "conflict with this extension, beacase of '" + inherChain + "'"
                    )
                    builder.Emit()
                    return None
                }
            }
            var noRelatedImpl = false
            if (let None <- hasSubImpl) {
                noRelatedImpl = true
            }
            if (let Some(_) <- hasSuperImpl) {
                noRelatedImpl = false
            }
            if (noRelatedImpl) {
                continue
            }
            let nextSkip = if (let Some(_) <- hasSubImpl) { true } else { false }
            if (let Some(previousSkip) <- skipExtend) {
                if (previousSkip != nextSkip) {
                    let builder = DiagnoseRefactor(
                        diag,
                        DiagKindRefactor.sema_extend_check_sequence_cannot_decide,
                        curDecl
                    )
                    let lastInherit = if ((let Some(leftTy) <- lastLeft) && (let Some(rightTy) <- lastRight)) {
                        leftTy.String() + " <: " + rightTy.String()
                    } else {
                        ""
                    }
                    let currentInherit = if (let Some(subTy) <- hasSubImpl) {
                        subTy.String() + " <: " + curDeclSuperTy.String()
                    } else if (let Some(superTy) <- hasSuperImpl) {
                        curDeclSuperTy.String() + " <: " + superTy.String()
                    } else {
                        ""
                    }
                    builder.AddNote(
                        MakeRange(otherExtend.identifier.Begin(), otherExtend.identifier.End()),
                        "conflict with this extension, beacase of '" + lastInherit + "' and '" + currentInherit + "'"
                    )
                    builder.Emit()
                    return None
                }
            }
            skipExtend = nextSkip
            if (nextSkip) {
                if (let Some(subTy) <- hasSubImpl) {
                    lastLeft = subTy
                    lastRight = curDeclSuperTy
                }
            } else if (let Some(superTy) <- hasSuperImpl) {
                lastLeft = curDeclSuperTy
                lastRight = superTy
            }
        }
        return skipExtend
    }

    internal func GetVisibleExtendMembersForExtend(decl: InheritableDecl): (MemberMap, MemberMap) {
        let interfaceMembers = MemberMap()
        let extendMembers = MemberMap()
        let invisibleInterfaceMembers = MemberMap()
        let invisibleExtendMembers = MemberMap()
        if (let Some(ed) <- (decl as ExtendDecl)) {
            if (let Some(extendedType) <- ed.extendedType) {
                if (let Some(extendedTy) <- extendedType.GetTy()) {
                    let allExtends = CollectExtendByInterfaceInherit(CollectExtendsForTy(extendedTy), ed)
                    let mts = MultiTypeSubst()
                    typeManager.GenerateGenericMapping(mts, extendedTy)
                    for (otherExtend in allExtends) {
                        if (SameDecl(otherExtend, ed) || (let None <- otherExtend.extendedType)) {
                            continue
                        }
                        if (decl.fullPackageName != otherExtend.fullPackageName && !otherExtend.TestAttr(Attribute.PUBLIC)) {
                            continue
                        }
                        let visible = typeManager.CheckGenericDeclInstantiation(otherExtend, extendedTy.typeArgs)
                        if (!visible) {
                            typeManager.GenerateStructDeclGenericMapping(mts, otherExtend, extendedTy)
                        }
                        let targetInterfaceMap = if (visible) { interfaceMembers } else { invisibleInterfaceMembers }
                        let targetExtendMap = if (visible) { extendMembers } else { invisibleExtendMembers }
                        let curInterfaceMap = GetAndCheckInheritedInterfaces(otherExtend)
                        for (entry in curInterfaceMap.OrderedEntries()) {
                            entry.signature.extendDecl = otherExtend
                        }
                        MergeInheritedMembers(targetInterfaceMap, curInterfaceMap, extendedTy)
                        let typeMapping = MultiTypeSubstToTypeSubst(mts)
                        for (edMember in otherExtend.GetMemberDecls()) {
                            if (!Ty.IsTyCorrect(edMember.GetTy()) || IsInvisibleMember(edMember, decl.fullPackageName)) {
                                continue
                            }
                            let memberTy: Option<Ty> = if (let Some(ty) <- edMember.GetTy()) {
                                Some(typeManager.GetInstantiatedTy(ty, typeMapping))
                            } else {
                                None
                            }
                            let structTy: Option<Ty> = if (let Some(ty) <- otherExtend.GetTy()) {
                                Some(typeManager.GetInstantiatedTy(ty, typeMapping))
                            } else {
                                None
                            }
                            let sig = MemberSignature(
                                decl: edMember,
                                ty: memberTy,
                                structTy: structTy,
                                extendDecl: otherExtend
                            )
                            for (bounds in GetAllGenericUpperBounds(typeManager, edMember)) {
                                sig.upperBounds.add(bounds)
                            }
                            let _ = UpdateInheritedMemberIfNeeded(targetExtendMap, sig)
                        }
                    }
                    MergeInheritedMembers(interfaceMembers, extendMembers, extendedTy)
                    MergeInheritedMembers(invisibleInterfaceMembers, invisibleExtendMembers, extendedTy)
                    RemoveAbstractMembers(interfaceMembers)
                    RemoveAbstractMembers(invisibleInterfaceMembers)
                }
            }
        }
        return (interfaceMembers, invisibleInterfaceMembers)
    }

    internal func CheckExtendExportDependence(
        curDecl: InheritableDecl,
        interfaceSig: MemberSignature,
        implDecls: MemberMap
    ): Unit {
        if ((let None <- (curDecl as ExtendDecl)) || !curDecl.IsExportedDecl()) {
            return
        }
        if (let None <- interfaceSig.decl) {
            return
        }
        let interfaceDecl = interfaceSig.decl.getOrThrow()
        for (child in implDecls.Get(interfaceDecl.identifier.Val())) {
            if (let None <- child.decl) {
                continue
            }
            let childDecl = child.decl.getOrThrow()
            if (childDecl.astKind != interfaceDecl.astKind) {
                continue
            }
            var implemented = interfaceDecl.astKind == ASTKind.PROP_DECL
            if (!implemented && interfaceDecl.IsFunc()) {
                implemented = CheckImplementationRelation(interfaceSig, child)
            }
            if (!implemented) {
                continue
            }
            if (let Some(parentOuter) <- interfaceDecl.outerDecl) {
                if (let Some(childOuter) <- childDecl.outerDecl) {
                    if (parentOuter.IsExportedDecl() && !childOuter.IsExportedDecl()) {
                        let builder = DiagnoseRefactor(
                            diag,
                            DiagKindRefactor.sema_export_extend_depend_non_export_extend,
                            curDecl,
                            arguments: [interfaceDecl.identifier.Val()]
                        )
                        builder.AddNote(DeclRange(childOuter), "following extension cannot be exported")
                        builder.Emit()
                    }
                }
            }
        }
    }

    private func CollectExtendsForTy(ty: Ty): ArrayList<ExtendDecl> {
        let out = ArrayList<ExtendDecl>()
        for (extendDecl in typeManager.GetAllExtendsByTy(ty)) {
            out.add(extendDecl)
        }
        if (let Some(decl) <- Ty.GetInheritableDeclPtrOfTy(ty)) {
            for (extendDecl in typeManager.GetDeclExtends(decl)) {
                out.add(extendDecl)
            }
        }
        return OrderedUniqueDecls(out)
    }
}
