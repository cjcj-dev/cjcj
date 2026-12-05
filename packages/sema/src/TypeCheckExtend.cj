package cjcj::sema

import std.collection.*
import std.sort.*
import cjcj::ast.*
import cjcj::sema.NativeFFI.ArkTS.{RejectArkTSDeclExtend, RejectArkTSForeignInterfaceExtend}
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.Range as BasicRange
import cjcj::utils.{CJC_ASSERT, ProfileRecorder}

private func TypeCheckExtendRange(node: Node): BasicRange {
    var rangeEnd = node.end
    if (node.begin.fileID != node.end.fileID) {
        rangeEnd = node.begin + 1
    }
    return MakeRange(node.begin, rangeEnd)
}

private func TypeCheckExtendIdentifierRange(decl: Decl): BasicRange {
    let beginPos = decl.identifier.Begin()
    if (!beginPos.IsZero()) {
        let endPos = decl.identifier.End()
        if (!endPos.IsZero()) {
            return MakeRange(beginPos, endPos)
        }
    }
    return TypeCheckExtendRange(decl)
}

private func TypeCheckExtendAccessRank(level: AccessLevel): Int64 {
    return match (level) {
        case AccessLevel.PRIVATE => 0
        case AccessLevel.INTERNAL => 1
        case AccessLevel.PROTECTED => 2
        case AccessLevel.PUBLIC => 3
    }
}

private func TypeCheckExtendMinAccess(left: AccessLevel, right: AccessLevel): AccessLevel {
    if (TypeCheckExtendAccessRank(left) < TypeCheckExtendAccessRank(right)) {
        return left
    }
    return right
}

private func TypeCheckExtendMaxAccess(left: AccessLevel, right: AccessLevel): AccessLevel {
    if (TypeCheckExtendAccessRank(left) > TypeCheckExtendAccessRank(right)) {
        return left
    }
    return right
}

private func TypeCheckExtendDeclPackageName(decl: Decl): String {
    if (!decl.fullPackageName.isEmpty()) {
        return decl.fullPackageName
    }
    if (let Some(file) <- decl.curFile) {
        if (let Some(pkg) <- file.curPackage) {
            return pkg.fullPackageName
        }
    }
    return ""
}

private func TypeCheckExtendHasSameTy(values: ArrayList<Ty>, candidate: Ty): Bool {
    for (value in values) {
        if (SameTy(value, candidate)) {
            return true
        }
    }
    return false
}

private func TypeCheckExtendAddUniqueTy(values: ArrayList<Ty>, candidate: Ty): Unit {
    if (!TypeCheckExtendHasSameTy(values, candidate)) {
        values.add(candidate)
    }
}

private func TypeCheckExtendHasSameDecl(values: ArrayList<Decl>, candidate: Decl): Bool {
    for (value in values) {
        if (TypeCheckExtendSameImportedAwareDecl(value, candidate)) {
            return true
        }
    }
    return false
}

private func TypeCheckExtendSameImportedAwareDecl(left: Decl, right: Decl): Bool {
    if (left.TestAttr(Attribute.IMPORTED) && right.TestAttr(Attribute.IMPORTED)) {
        if (!left.rawMangleName.isEmpty() || !right.rawMangleName.isEmpty()) {
            return left.rawMangleName == right.rawMangleName
        }
        if (!left.mangledName.isEmpty() || !right.mangledName.isEmpty()) {
            return left.mangledName == right.mangledName
        }
        if (!left.exportId.isEmpty() || !right.exportId.isEmpty()) {
            return left.exportId == right.exportId
        }
    }
    return SameDecl(left, right)
}

private func TypeCheckExtendAddUniqueDecl(values: ArrayList<Decl>, candidate: Decl): Unit {
    if (!TypeCheckExtendHasSameDecl(values, candidate)) {
        values.add(candidate)
    }
}

private func TypeCheckExtendFindBuiltinEntry(tm: TypeManager, ty: Ty): Option<TyExtendsEntry> {
    for (entry in tm.builtinTyToExtendMap) {
        if (SameTy(entry.ty, ty)) {
            return Some(entry)
        }
    }
    return None
}

private func TypeCheckExtendFindDeclEntry(tm: TypeManager, decl: InheritableDecl): Option<DeclExtendsEntry> {
    for (entry in tm.declToExtendMap) {
        if (TypeCheckExtendSameImportedAwareDecl(entry.decl, decl)) {
            return Some(entry)
        }
    }
    return None
}

private func TypeCheckExtendIsExtendedASTKind(typeNode: Type): Bool {
    return typeNode.astKind == ASTKind.REF_TYPE || typeNode.astKind == ASTKind.QUALIFIED_TYPE ||
        typeNode.astKind == ASTKind.PRIMITIVE_TYPE || typeNode.astKind == ASTKind.OPTION_TYPE
}

private func TypeCheckExtendDeclKey(decl: Decl): String {
    return "${decl.fullPackageName}:${decl.identifier.Val()}:${decl.begin.line}:${decl.begin.column}"
}

private func TypeCheckExtendTyKey(ty: Ty): String {
    if (let Some(decl) <- Ty.GetDeclPtrOfTy(Some(ty))) {
        return TypeCheckExtendDeclKey(decl) + ty.PrintTypeArgs()
    }
    return ty.String()
}

private func TypeCheckExtendDiagDuplicateInterface(
    diag: BasicDiagnosticEngine,
    interfaceType: Type,
    interfaceTy: Ty,
    extendedTy: Ty
): Unit {
    if (interfaceType.TestAttr(Attribute.IMPORTED)) {
        return
    }
    let builder = DiagnoseRefactor(diag,
        BasicDiagKindRefactor.sema_extend_duplicate_interface,
        interfaceType,
        arguments: [interfaceTy.String(), extendedTy.String()])
    builder.Emit()
}

private func TypeCheckExtendDiagNonExtendableCoreInterface(
    diag: BasicDiagnosticEngine,
    interfaceType: Type,
    interfaceTy: Ty
): Unit {
    if (let Some(interfaceDecl) <- Ty.GetDeclPtrOfTy(Some(interfaceTy))) {
        let name = interfaceDecl.identifier.Val()
        if (interfaceDecl.fullPackageName == "std.core" && (name == "Any" || name == "CType")) {
            let builder = DiagnoseRefactor(diag,
                BasicDiagKindRefactor.sema_interface_is_not_extendable,
                interfaceType,
                arguments: [name])
            builder.Emit()
        }
    }
}

public func CheckExtendGenerics(
    diag: BasicDiagnosticEngine,
    extendDecl: ExtendDecl
): Bool {
    if (let None <- extendDecl.generic) {
        return true
    }
    if (let None <- extendDecl.extendedType) {
        return true
    }
    let extendedType = extendDecl.extendedType.getOrThrow()
    if (!Ty.IsTyCorrect(extendedType.GetTy()) || !extendedType.GetTy().getOrThrow().IsExtendable()) {
        return true
    }
    let isMovedCommon = !extendDecl.TestAttr(Attribute.IMPORTED) && extendDecl.TestAttr(Attribute.FROM_COMMON_PART) &&
        extendDecl.TestAttr(Attribute.COMMON)
    if (isMovedCommon) {
        return true
    }
    let used = extendedType.GetTy().getOrThrow().GetGenericTyArgs()
    let unused = ArrayList<String>()
    for (param in extendDecl.generic.getOrThrow().typeParameters) {
        if (let Some(paramTy) <- param.GetTy()) {
            var found = false
            for (usedTy in used) {
                if (SameTy(usedTy, paramTy)) {
                    found = true
                    break
                }
            }
            if (!found) {
                unused.add(param.identifier.Val())
            }
        }
    }
    if (unused.isEmpty()) {
        return true
    }
    var typeStr = " '" + JoinStrings(unused, "', '") + "'"
    if (unused.size > 1) {
        typeStr = "s" + typeStr
    }
    let builder = DiagnoseRefactor(diag,
        BasicDiagKindRefactor.sema_extend_generic_must_be_used,
        extendedType,
        arguments: [typeStr])
    builder.Emit()
    return false
}

public func CheckExtendedTypeValidity(
    diag: BasicDiagnosticEngine,
    extendedType: Type
): Bool {
    if (!Ty.IsTyCorrect(extendedType.GetTy())) {
        return true
    }
    let ty = extendedType.GetTy().getOrThrow()
    if (ty.IsExtendable()) {
        return true
    }
    let builder = DiagnoseRefactor(diag,
        BasicDiagKindRefactor.sema_illegal_extended_type,
        extendedType,
        arguments: [ty.String()])
    builder.Emit()
    return false
}

public func PreCheckExtend(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    extendDecl: ExtendDecl
): Bool {
    var valid = true
    if (let Some(extendedType) <- extendDecl.extendedType) {
        if (let Some(extendedTy) <- extendedType.GetTy()) {
            if (let Some(decl) <- Ty.GetDeclOfTy(Some(extendedTy))) {
                if (decl.TestAttr(Attribute.C)) {
                    let builder = DiagnoseRefactor(diag,
                        BasicDiagKindRefactor.sema_c_type_cannot_extend_interface,
                        extendedType,
                        arguments: [decl.identifier.Val()])
                    builder.Emit()
                    valid = false
                }
            }
            extendDecl.SetTy(extendedTy)
        }
    }
    var idx: Int64 = 0
    while (idx < extendDecl.inheritedTypes.size) {
        let inheritedType = extendDecl.inheritedTypes[idx]
        if (!Ty.IsTyCorrect(inheritedType.GetTy()) || inheritedType.TyKind() != TypeKind.TYPE_INTERFACE) {
            let builder = DiagnoseRefactor(diag,
                BasicDiagKindRefactor.sema_extend_not_interface,
                inheritedType)
            builder.Emit()
            ctx.DeleteInvertedIndexes(inheritedType)
            extendDecl.inheritedTypes.remove(at: idx)
            valid = false
        } else {
            idx++
        }
    }
    SetExtendExternalAttr(ctx, extendDecl)
    RejectArkTSDeclExtend(extendDecl, diag)
    RejectArkTSForeignInterfaceExtend(extendDecl, diag)
    if (let Some(extendedType) <- extendDecl.extendedType) {
        if (!CheckExtendedTypeValidity(diag, extendedType)) {
            valid = false
        }
    }
    let _ = tm
    return valid && !extendDecl.TestAttr(Attribute.IS_BROKEN)
}

public func TypeCheckExtendUpdateExtendMap(tm: TypeManager, extends: ArrayList<ExtendDecl>): Unit {
    for (extendDecl in extends) {
        var hasExtendedType = false
        if (let Some(_) <- extendDecl.extendedType) {
            hasExtendedType = true
        }
        var hasSpecificImplementation = false
        if (let Some(_) <- extendDecl.specificImplementation) {
            hasSpecificImplementation = true
        }
        if (extendDecl.isInMacroCall || !hasExtendedType || hasSpecificImplementation) {
            continue
        }
        let extendedType = extendDecl.extendedType.getOrThrow()
        if (!Ty.IsTyCorrect(extendedType.GetTy())) {
            continue
        }
        var extendTy = extendedType.GetTy().getOrThrow()
        if (!extendTy.IsExtendable() || !TypeCheckExtendIsExtendedASTKind(extendedType)) {
            continue
        }
        for (interfaceType in extendDecl.inheritedTypes) {
            if (Ty.IsTyCorrect(interfaceType.GetTy()) && interfaceType.GetTy().getOrThrow().IsClassLike()) {
                if (let Some(classLikeTy) <- (interfaceType.GetTy().getOrThrow() as ClassLikeTy)) {
                    TypeCheckExtendAddUniqueTy(classLikeTy.directSubtypes, extendTy)
                }
            }
        }
        if (extendTy.IsBuiltin()) {
            extendTy = tm.GetTyForExtendMap(extendTy)
            if (let Some(entry) <- TypeCheckExtendFindBuiltinEntry(tm, extendTy)) {
                entry.extends.add(extendDecl)
                entry.lookupOrder = None
            } else {
                let entry = TyExtendsEntry(extendTy)
                entry.extends.add(extendDecl)
                tm.builtinTyToExtendMap.add(entry)
            }
            continue
        }
        if (let Some(extendDeclPtr) <- Ty.GetDeclPtrOfTy(Some(extendTy))) {
            if (let Some(inheritableDecl) <- (extendDeclPtr as InheritableDecl)) {
                if (let Some(entry) <- TypeCheckExtendFindDeclEntry(tm, inheritableDecl)) {
                    entry.extends.add(extendDecl)
                    entry.lookupOrder = None
                } else {
                    let entry = DeclExtendsEntry(inheritableDecl)
                    entry.extends.add(extendDecl)
                    tm.AddDeclExtendsEntry(entry)
                }
                for (interfaceType in extendDecl.inheritedTypes) {
                    if (let Some(interfaceDeclPtr) <- Ty.GetDeclPtrOfTy(interfaceType.GetTy())) {
                        if (let Some(interfaceDecl) <- (interfaceDeclPtr as InterfaceDecl)) {
                            TypeCheckExtendAddUniqueDecl(interfaceDecl.subDecls, inheritableDecl)
                        }
                    }
                }
            }
        }
    }
}

private func TypeCheckExtendContainsExtend(values: ArrayList<ExtendDecl>, candidate: ExtendDecl): Bool {
    for (value in values) {
        if (TypeCheckExtendSameImportedAwareDecl(value, candidate)) {
            return true
        }
    }
    return false
}

private func TypeCheckExtendAddUniqueExtends(target: ArrayList<ExtendDecl>, source: ArrayList<ExtendDecl>): Unit {
    for (extendDecl in source) {
        if (!TypeCheckExtendContainsExtend(target, extendDecl)) {
            target.add(extendDecl)
        }
    }
}

private func TypeCheckExtendCollectRelatedExtends(tm: TypeManager, decl: InheritableDecl): ArrayList<ExtendDecl> {
    let out = ArrayList<ExtendDecl>()
    TypeCheckExtendAddUniqueExtends(out, tm.GetDeclExtends(decl))
    if (let Some(classDecl) <- (decl as ClassDecl)) {
        var current = classDecl.GetSuperClassDecl()
        while (let Some(superClass) <- current) {
            TypeCheckExtendAddUniqueExtends(out, tm.GetDeclExtends(superClass))
            current = superClass.GetSuperClassDecl()
        }
    }
    return out
}

public func CheckExtendOrphanRule(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    extendDecl: ExtendDecl
): Bool {
    if (let Some(pkg) <- ctx.curPackage) {
        if (pkg.TestAttr(Attribute.IMPORTED)) {
            return true
        }
    }
    if (let None <- extendDecl.extendedType) {
        return true
    }
    let extendedType = extendDecl.extendedType.getOrThrow()
    if (!Ty.IsTyCorrect(extendedType.GetTy())) {
        return true
    }
    let extendedTy = extendedType.GetTy().getOrThrow()
    let extendedTypeTarget = Ty.GetInheritableDeclPtrOfTy(Some(extendedTy))
    let otherPackageExtendInterfaceTy = TySet()
    if (let Some(target) <- extendedTypeTarget) {
        if (let Some(targetTy) <- target.GetTy()) {
            tm.CopyAllSuperTysTo(targetTy, otherPackageExtendInterfaceTy, withExtended: false)
        }
    }
    let extends = if (let Some(target) <- extendedTypeTarget) {
        TypeCheckExtendCollectRelatedExtends(tm, target)
    } else {
        tm.GetAllExtendsByTy(extendedTy)
    }
    for (relatedExtend in extends) {
        if (relatedExtend.fullPackageName == ctx.fullPackageName) {
            continue
        }
        var typeMapping = TypeSubst()
        if (let Some(relatedTy) <- relatedExtend.GetTy()) {
            typeMapping = InverseMapping(GenerateTypeMapping(extendDecl, relatedTy.typeArgs))
        }
        for (inheritedType in relatedExtend.inheritedTypes) {
            if (let Some(inheritedTy) <- inheritedType.GetTy()) {
                let allSuperTys = tm.GetAllSuperTys(inheritedTy)
                for (superTy in allSuperTys.values) {
                    otherPackageExtendInterfaceTy.Add(tm.GetInstantiatedTy(superTy, typeMapping))
                }
            }
        }
    }
    var isImportedExtendedType = extendedTy.IsBuiltin()
    if (let Some(target) <- extendedTypeTarget) {
        if (target.fullPackageName != ctx.fullPackageName) {
            isImportedExtendedType = true
        }
    }
    let externalDecls = TySet()
    for (inheritedType in extendDecl.inheritedTypes) {
        if (let Some(inheritedTy) <- inheritedType.GetTy()) {
            let allSuperTys = tm.GetAllSuperTys(inheritedTy)
            for (superTy in allSuperTys.values) {
                if (let Some(decl) <- Ty.GetDeclPtrOfTy(Some(superTy))) {
                    if (decl.fullPackageName != ctx.fullPackageName &&
                        !otherPackageExtendInterfaceTy.Contains(superTy)) {
                        externalDecls.Add(superTy)
                    }
                }
            }
        }
    }
    if (isImportedExtendedType && !externalDecls.values.isEmpty()) {
        let extendedTypeName = if (let Some(target) <- extendedTypeTarget) {
            target.identifier.Val()
        } else {
            extendedTy.String()
        }
        let extendedKind = if (let Some(_) <- extendedTypeTarget) { "imported" } else { "primitive" }
        let builder = DiagnoseRefactor(diag,
            BasicDiagKindRefactor.sema_type_cannot_extend_imported_interface,
            extendedType,
            arguments: [extendedKind, extendedTypeName])
        builder.AddNote("used external interface: " + Ty.GetTypesToStr(externalDecls.values, " "))
        builder.Emit()
        return false
    }
    return true
}

private func TypeCheckExtendCheckDefImplWithoutOutsideGeneric(
    diag: BasicDiagnosticEngine,
    inheritedDecl: Decl,
    extendDecl: ExtendDecl
): Bool {
    if (let None <- (inheritedDecl as InterfaceDecl)) {
        return true
    }
    let interfaceDecl = (inheritedDecl as InterfaceDecl).getOrThrow()
    if (let None <- interfaceDecl.generic) {
        return true
    }
    let generic = interfaceDecl.generic.getOrThrow()
    if (generic.typeParameters.isEmpty()) {
        return true
    }
    let outerGenericParamTys = ArrayList<Ty>()
    for (typeParam in generic.typeParameters) {
        if (let Some(paramTy) <- typeParam.GetTy()) {
            outerGenericParamTys.add(paramTy)
        }
    }
    if (outerGenericParamTys.isEmpty()) {
        return true
    }
    var valid = true
    for (member in interfaceDecl.GetMemberDecls()) {
        if (!member.TestAttr(Attribute.DEFAULT) || !Ty.IsTyCorrect(member.GetTy())) {
            continue
        }
        let usedGenericTypeParamTys = member.GetTy().getOrThrow().GetGenericTyArgs()
        var usedOutsideGeneric = false
        for (outerTy in outerGenericParamTys) {
            if (TypeCheckExtendHasSameTy(usedGenericTypeParamTys, outerTy)) {
                usedOutsideGeneric = true
                break
            }
        }
        if (!usedOutsideGeneric) {
            let typeName = if (let Some(extendedTy) <- extendDecl.GetTy()) {
                "extend " + extendedTy.String()
            } else {
                "extend"
            }
            let builder = diag.DiagnoseRefactor(
                BasicDiagKindRefactor.sema_extend_member_cannot_shadow,
                TypeCheckExtendIdentifierRange(member),
                arguments: [member.identifier.Val(), typeName])
            builder.Emit()
            valid = false
        }
    }
    return valid
}

public func TypeCheckExtendCheckDupDefImplByDiffTypArgs(
    diag: BasicDiagnosticEngine,
    extendDecls: ArrayList<ExtendDecl>,
    extendDecl: ExtendDecl
): Bool {
    let directlyImplementedInterfaces = ArrayList<Decl>()
    for (otherExtend in extendDecls) {
        if (SameDecl(otherExtend, extendDecl)) {
            continue
        }
        for (inheritedType in otherExtend.inheritedTypes) {
            if (let Some(inheritedDecl) <- Ty.GetDeclPtrOfTy(inheritedType.GetTy())) {
                TypeCheckExtendAddUniqueDecl(directlyImplementedInterfaces, inheritedDecl)
            }
        }
    }
    var valid = true
    for (inheritedType in extendDecl.inheritedTypes) {
        if (let Some(inheritedDecl) <- Ty.GetDeclPtrOfTy(inheritedType.GetTy())) {
            if (TypeCheckExtendHasSameDecl(directlyImplementedInterfaces, inheritedDecl)) {
                if (!TypeCheckExtendCheckDefImplWithoutOutsideGeneric(diag, inheritedDecl, extendDecl)) {
                    valid = false
                }
            }
        }
    }
    return valid
}

private func TypeCheckExtendMergeTypeSubstNoConflict(target: TypeSubst, source: TypeSubst): Bool {
    var idx: Int64 = 0
    while (idx < source.entries.size) {
        let tyVar = source.entries.KeyAt(idx)
        let ty = source.entries.ValueAt(idx)
        if (let Some(existing) <- target.Get(tyVar.value)) {
            if (!SameTy(existing, ty)) {
                return false
            }
        } else {
            target.Put(tyVar.value, ty)
        }
        idx++
    }
    return true
}

private func TypeCheckExtendCheckSpecializationExtendDupInstantiation(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    extendedDeclTy: Ty,
    compareExtend: ExtendDecl,
    beComparedDecl: InheritableDecl,
    instantMapping: TypeSubst,
    checkParent: Bool
): Bool {
    var valid = true
    for (compareSuperInterface in compareExtend.inheritedTypes) {
        if (let None <- compareSuperInterface.GetTy()) {
            continue
        }
        let compareTy = compareSuperInterface.GetTy().getOrThrow()
        if (compareTy.HasGeneric() || compareTy.typeArgs.isEmpty()) {
            continue
        }
        let allSuperTys = TySet()
        for (inheritedType in beComparedDecl.inheritedTypes) {
            if (let Some(inheritedTy) <- inheritedType.GetTy()) {
                if (checkParent) {
                    tm.CopyAllSuperTysTo(inheritedTy, allSuperTys)
                } else {
                    allSuperTys.Add(inheritedTy)
                }
            }
        }
        for (beComparedSuperInterfaceTy in allSuperTys.values) {
            if (beComparedSuperInterfaceTy.kind != TypeKind.TYPE_INTERFACE ||
                !beComparedSuperInterfaceTy.HasGeneric()) {
                continue
            }
            let instantTy = tm.GetInstantiatedTy(beComparedSuperInterfaceTy, instantMapping)
            if (!SameTy(instantTy, compareTy)) {
                continue
            }
            let builder = DiagnoseRefactor(diag,
                BasicDiagKindRefactor.sema_extend_duplicate_interface,
                compareSuperInterface,
                arguments: [compareTy.String(), extendedDeclTy.String()])
            builder.AddNote(MakeRange(beComparedDecl.begin, beComparedDecl.end),
                "it may be an instantiated version of the following declaration")
            builder.Emit()
            valid = false
        }
    }
    return valid
}

public func TypeCheckExtendCheckSpecializationExtend(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    extendedDecl: InheritableDecl,
    extendDecl: ExtendDecl,
    otherExtendDecls: ArrayList<ExtendDecl>
): Bool {
    if (let None <- extendedDecl.GetTy()) {
        return true
    }
    let extendedDeclTy = extendedDecl.GetTy().getOrThrow()
    if (!extendedDeclTy.HasGeneric()) {
        return true
    }
    if (let None <- extendDecl.extendedType) {
        return true
    }
    let extendedType = extendDecl.extendedType.getOrThrow()
    if (!Ty.IsTyCorrect(extendedType.GetTy())) {
        return true
    }
    let orig2specMapping = GenerateTypeMapping(extendedDecl, extendedType.GetTy().getOrThrow().typeArgs)
    var valid = TypeCheckExtendCheckSpecializationExtendDupInstantiation(
        diag, tm, extendedDeclTy, extendDecl, extendedDecl, orig2specMapping, true)
    for (otherExtend in otherExtendDecls) {
        if (SameDecl(otherExtend, extendDecl)) {
            continue
        }
        if (let None <- otherExtend.GetTy()) {
            continue
        }
        if (!otherExtend.GetTy().getOrThrow().HasGeneric()) {
            continue
        }
        if (let None <- otherExtend.extendedType) {
            continue
        }
        let otherExtendedType = otherExtend.extendedType.getOrThrow()
        if (!Ty.IsTyCorrect(otherExtendedType.GetTy())) {
            continue
        }
        let orig2genericMapping = GenerateTypeMapping(extendedDecl, otherExtendedType.GetTy().getOrThrow().typeArgs)
        let instantMapping = TypeSubst()
        var needCheck = true
        for (typeArg in extendedDeclTy.typeArgs) {
            if (let Some(tyArgGen) <- (typeArg as GenericsTy)) {
                let mapping = GenerateTypeMappingByTy(orig2genericMapping.Get(tyArgGen), orig2specMapping.Get(tyArgGen))
                if (!TypeCheckExtendMergeTypeSubstNoConflict(instantMapping, mapping)) {
                    needCheck = false
                    break
                }
            }
        }
        if (needCheck) {
            if (!TypeCheckExtendCheckSpecializationExtendDupInstantiation(
                diag, tm, extendedDeclTy, extendDecl, otherExtend, instantMapping, false)) {
                valid = false
            }
        }
    }
    return valid
}

private func TypeCheckExtendFindCoreExtend(extends: ArrayList<ExtendDecl>): Option<ExtendDecl> {
    for (extendDecl in extends) {
        if (extendDecl.fullPackageName == "std.core") {
            return Some(extendDecl)
        }
    }
    return None
}

public func TypeCheckExtendCheckBuiltinPointerSpecializations(
    diag: BasicDiagnosticEngine,
    tm: TypeManager
): Bool {
    var valid = true
    for (entry in tm.builtinTyToExtendMap) {
        if (!entry.ty.IsPointer()) {
            continue
        }
        if (let Some(coreExtend) <- TypeCheckExtendFindCoreExtend(entry.extends)) {
            for (extendDecl in entry.extends) {
                if (SameDecl(coreExtend, extendDecl)) {
                    continue
                }
                if (!TypeCheckExtendCheckSpecializationExtend(diag, tm, coreExtend, extendDecl, entry.extends)) {
                    valid = false
                }
            }
        }
    }
    return valid
}

public func TypeCheckExtendBuildMap(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    extends: ArrayList<ExtendDecl>
): Unit {
    for (extendDecl in extends) {
        PreCheckExtend(diag, tm, ctx, extendDecl)
    }
    TypeCheckExtendUpdateExtendMap(tm, extends)
    TypeCheckExtendCheckDuplicateInterfaces(diag, tm, extends)
    TypeCheckExtendCheckBuiltinPointerSpecializations(diag, tm)
}

public func TypeCheckExtendCheckDuplicateInterfaces(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    extends: ArrayList<ExtendDecl>
): Bool {
    let _ = extends
    var valid = true
    for (entry in tm.builtinTyToExtendMap) {
        if (!TypeCheckExtendCheckInterfacesForTy(diag, tm, entry.ty, entry.extends)) {
            valid = false
        }
    }
    for (entry in tm.declToExtendMap) {
        if (let Some(baseTy) <- entry.decl.GetTy()) {
            if (!TypeCheckExtendCheckInterfacesForTy(diag, tm, baseTy, entry.extends)) {
                valid = false
            }
        }
    }
    return valid
}

private func TypeCheckExtendCollectInheritedInterfaces(tm: TypeManager, baseTy: Ty): TySet {
    let out = TySet()
    if (let Some(extendedDecl) <- Ty.GetInheritableDeclPtrOfTy(Some(baseTy))) {
        for (inheritedType in extendedDecl.inheritedTypes) {
            if (let Some(inheritedTy) <- inheritedType.GetTy()) {
                let superTys = tm.GetAllSuperTys(inheritedTy)
                for (superTy in superTys.values) {
                    if (superTy.IsInterface()) {
                        out.Add(superTy)
                    }
                }
            }
        }
    }
    return out
}

private func TypeCheckExtendInterfaceGroupIndex(keys: ArrayList<String>, key: String): Int64 {
    for (idx in 0..keys.size) {
        if (keys[idx] == key) {
            return idx
        }
    }
    return -1
}

private func TypeCheckExtendRecordInterfaceType(
    keys: ArrayList<String>,
    interfaceTys: ArrayList<Ty>,
    interfaceTypes: ArrayList<ArrayList<Type>>,
    interfaceTy: Ty,
    interfaceType: Type
): Unit {
    let key = TypeCheckExtendTyKey(interfaceTy)
    let idx = TypeCheckExtendInterfaceGroupIndex(keys, key)
    if (idx >= 0) {
        interfaceTypes[idx].add(interfaceType)
        return
    }
    keys.add(key)
    interfaceTys.add(interfaceTy)
    let values = ArrayList<Type>()
    values.add(interfaceType)
    interfaceTypes.add(values)
}

private func TypeCheckExtendIsLaterType(left: Type, right: Type): Bool {
    if (left.begin.fileID != right.begin.fileID) {
        return left.begin.fileID > right.begin.fileID
    }
    if (left.begin != right.begin) {
        return left.begin > right.begin
    }
    if (left.end.fileID != right.end.fileID) {
        return left.end.fileID > right.end.fileID
    }
    return left.end > right.end
}

private func TypeCheckExtendLatestType(values: ArrayList<Type>): Option<Type> {
    if (values.isEmpty()) {
        return None
    }
    var latest = values[0]
    for (idx in 1..values.size) {
        if (TypeCheckExtendIsLaterType(values[idx], latest)) {
            latest = values[idx]
        }
    }
    return Some(latest)
}

private func TypeCheckExtendCheckInterfacesForTy(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    baseTy: Ty,
    extends: ArrayList<ExtendDecl>
): Bool {
    var valid = true
    let inheritedInterfaces = TypeCheckExtendCollectInheritedInterfaces(tm, baseTy)
    let interfaceKeys = ArrayList<String>()
    let interfaceTys = ArrayList<Ty>()
    let interfaceTypes = ArrayList<ArrayList<Type>>()
    let promotion = Promotion(tm)
    for (extendDecl in extends) {
        if (let None <- extendDecl.extendedType) {
            continue
        }
        var typeMapping = MultiTypeSubst()
        let extendedType = extendDecl.extendedType.getOrThrow()
        if (Ty.IsTyCorrect(extendedType.GetTy())) {
            typeMapping = promotion.GetPromoteTypeMapping(baseTy, extendedType.GetTy().getOrThrow())
        }
        for (interfaceType in extendDecl.inheritedTypes) {
            if (!Ty.IsTyCorrect(interfaceType.GetTy())) {
                continue
            }
            let interfaceTy = tm.GetBestInstantiatedTy(interfaceType.GetTy().getOrThrow(), typeMapping)
            if (!interfaceTy.IsInterface()) {
                continue
            }
            TypeCheckExtendDiagNonExtendableCoreInterface(diag, interfaceType, interfaceTy)
            TypeCheckExtendRecordInterfaceType(interfaceKeys, interfaceTys, interfaceTypes, interfaceTy, interfaceType)
        }
    }
    for (idx in 0..interfaceKeys.size) {
        if (inheritedInterfaces.Contains(interfaceTys[idx]) || interfaceTypes[idx].size > 1) {
            if (let Some(interfaceType) <- TypeCheckExtendLatestType(interfaceTypes[idx])) {
                if (!interfaceType.TestAttr(Attribute.IMPORTED)) {
                    TypeCheckExtendDiagDuplicateInterface(diag, interfaceType, interfaceTys[idx], baseTy)
                    valid = false
                }
            }
        }
    }
    return valid
}

public func SetExtendExternalAttr(ctx: ASTContext, extendDecl: ExtendDecl): Unit {
    if (let None <- extendDecl.extendedType) {
        return
    }
    let extendedType = extendDecl.extendedType.getOrThrow()
    var extendedTypeTarget = Ty.GetDeclPtrOfTy(extendedType.GetTy())
    if (let None <- extendedTypeTarget) {
        extendedTypeTarget = GetRealTarget(extendedType.GetTarget())
    }
    var hasExtendedTypeTarget = false
    var importedExtendedTarget = false
    if (let Some(target) <- extendedTypeTarget) {
        hasExtendedTypeTarget = true
        importedExtendedTarget = target.TestAttr(Attribute.IMPORTED)
    }
    if ((!hasExtendedTypeTarget || importedExtendedTarget) && extendDecl.inheritedTypes.isEmpty()) {
        return
    }
    var accessLevel = AccessLevel.PUBLIC
    if (let Some(target) <- extendedTypeTarget) {
        accessLevel = GetAccessLevel(target)
    }
    if (let Some(generic) <- extendDecl.generic) {
        for (constraint in generic.genericConstraints) {
            for (upperBound in constraint.upperBounds) {
                if (let Some(decl) <- GetRealTarget(upperBound.GetTarget())) {
                    accessLevel = TypeCheckExtendMinAccess(accessLevel, GetAccessLevel(decl))
                }
            }
        }
    }
    var differentPackage = ctx.fullPackageName != "std.core"
    if (let Some(target) <- extendedTypeTarget) {
        differentPackage = TypeCheckExtendDeclPackageName(target) != ctx.fullPackageName
    }
    if (differentPackage) {
        var interfaceAccessLevel = AccessLevel.PRIVATE
        for (interfaceType in extendDecl.inheritedTypes) {
            if (let Some(decl) <- interfaceType.GetTarget()) {
                interfaceAccessLevel = TypeCheckExtendMaxAccess(interfaceAccessLevel, GetAccessLevel(decl))
            } else {
                return
            }
        }
        accessLevel = TypeCheckExtendMinAccess(accessLevel, interfaceAccessLevel)
    }
    extendDecl.EnableAttr(GetAttrByAccessLevel(accessLevel))
}

public func TypeCheckExtendCheckImmutExtendInheritMutSuper(
    diag: BasicDiagnosticEngine,
    inheritedType: Type,
    extendDecl: ExtendDecl
): Bool {
    if (!Ty.IsTyCorrect(extendDecl.GetTy()) || !extendDecl.GetTy().getOrThrow().IsImmutableType()) {
        return true
    }
    if (let None <- inheritedType.GetTarget()) {
        return true
    }
    let target = inheritedType.GetTarget().getOrThrow()
    if (target.astKind != ASTKind.INTERFACE_DECL || target.TestAttr(Attribute.IN_REFERENCE_CYCLE)) {
        return true
    }
    if (let None <- (target as InterfaceDecl)) {
        return true
    }
    let interfaceDecl = (target as InterfaceDecl).getOrThrow()
    for (member in interfaceDecl.GetMemberDecls()) {
        if (member.astKind == ASTKind.PROP_DECL && member.TestAttr(Attribute.MUT)) {
            let builder = DiagnoseRefactor(diag,
                BasicDiagKindRefactor.sema_interface_is_not_extendable,
                extendDecl,
                arguments: [interfaceDecl.identifier.Val()])
            builder.AddNote("interface '" + interfaceDecl.identifier.Val() +
                "' contains mutable member '" + member.identifier.Val() + "'")
            builder.Emit()
            return false
        }
    }
    for (parentType in interfaceDecl.inheritedTypes) {
        if (!TypeCheckExtendCheckImmutExtendInheritMutSuper(diag, parentType, extendDecl)) {
            return false
        }
    }
    return true
}

func DiagJavaDeclCannotBeExtendedWithInterface(diag: BasicDiagnosticEngine, extendDecl: ExtendDecl): Unit {
    let extendedType = extendDecl.extendedType.getOrThrow()
    let extendedTy = extendedType.GetTy().getOrThrow()
    let diagKind = if (IsMirror(extendedTy)) {
        BasicDiagKindRefactor.sema_java_mirror_cannot_be_extended_with_interface
    } else {
        BasicDiagKindRefactor.sema_java_impl_cannot_be_extended_with_interface
    }
    diag.DiagnoseRefactor(diagKind, TypeCheckExtendRange(extendDecl)).Emit()
}

public func CheckExtendDecl(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    extendDecl: ExtendDecl,
    synthesizeType: (Type) -> Ty,
    synthesizeMember: (Decl) -> Ty
): Bool {
    let checked = [true]
    CheckExtendDeclAfterBodies(diag, tm, ctx, extendDecl, synthesizeType, synthesizeMember,
        CheckAfterBodies, onChecked: { valid => checked[0] = valid })
    return checked[0]
}

public func CheckExtendDeclAfterBodies(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    extendDecl: ExtendDecl,
    synthesizeType: (Type) -> Ty,
    synthesizeMember: (Decl) -> Ty,
    afterBodies: (() -> Unit) -> Unit,
    onChecked!: (Bool) -> Unit = { _ => }
): Unit {
    if (extendDecl.TestAttr(Attribute.IS_CHECK_VISITED)) {
        onChecked(true)
        return
    }
    extendDecl.EnableAttr(Attribute.IS_CHECK_VISITED)
    if (let None <- extendDecl.extendedType) {
        onChecked(true)
        return
    }
    let extendedType = extendDecl.extendedType.getOrThrow()
    let _ = synthesizeType(extendedType)
    let extendedDecl = extendedType.GetTarget()
    var valid = true
    var idx: Int64 = 0
    while (idx < extendDecl.inheritedTypes.size) {
        let inheritedType = extendDecl.inheritedTypes[idx]
        if (!Ty.IsTyCorrect(synthesizeType(inheritedType))) {
            ctx.DeleteInvertedIndexes(inheritedType)
            extendDecl.inheritedTypes.remove(at: idx)
            valid = false
            continue
        }
        if (let Some(decl) <- extendedDecl) {
            if (!TypeCheckClassLikeCheckSealedInheritance(diag, decl, inheritedType)) {
                valid = false
            }
            if (!TypeCheckClassLikeCheckThreadContextInheritance(diag, decl, inheritedType)) {
                valid = false
            }
        }
        if (!TypeCheckExtendCheckImmutExtendInheritMutSuper(diag, inheritedType, extendDecl)) {
            valid = false
        }
        idx++
    }
    let membersValid = [true]
    for (member in extendDecl.members) {
        let _ = synthesizeMember(member)
        afterBodies({ =>
            if (Ty.IsTyCorrect(extendDecl.GetTy()) && extendDecl.GetTy().getOrThrow().IsImmutableType()) {
                if (let Some(funcDecl) <- (member as FuncDecl)) {
                    if (!extendDecl.GetTy().getOrThrow().IsEnum() && IsIndexAssignmentOperator(funcDecl)) {
                        DiagnoseRefactor(diag,
                            BasicDiagKindRefactor.sema_immutable_type_extend_assignment_index_operator,
                            funcDecl,
                            TypeCheckExtendIdentifierRange(funcDecl)).Emit()
                        membersValid[0] = false
                    }
                }
                if (let Some(propDecl) <- (member as PropDecl)) {
                    if (propDecl.isVar) {
                        if (let Some(modifier) <- FindModifier(propDecl, TokenKind.MUT)) {
                            DiagnoseRefactor(diag,
                                BasicDiagKindRefactor.sema_immutable_type_illegal_property,
                                modifier).Emit()
                        }
                        membersValid[0] = false
                    }
                }
            }
        })
    }
    let inheritedTypesValid = valid
    afterBodies({ =>
        if (let Some(decl) <- extendedDecl) {
            if (let Some(inheritableDecl) <- (decl as InheritableDecl)) {
                let extends = tm.GetDeclExtends(inheritableDecl)
                if (!TypeCheckExtendCheckDupDefImplByDiffTypArgs(diag, extends, extendDecl)) {
                    membersValid[0] = false
                }
            }
        }
        onChecked(inheritedTypesValid && membersValid[0])
    })
}

public func TypeCheckExtendCheckDecl(
    diag: BasicDiagnosticEngine,
    tm: TypeManager,
    ctx: ASTContext,
    extendDecl: ExtendDecl
): Bool {
    if (extendDecl.TestAttr(Attribute.IS_CHECK_VISITED)) {
        return true
    }
    extendDecl.EnableAttr(Attribute.IS_CHECK_VISITED)
    var valid = PreCheckExtend(diag, tm, ctx, extendDecl)
    if (!CheckExtendOrphanRule(diag, tm, ctx, extendDecl)) {
        valid = false
    }
    var extendedDecl: Option<Decl> = None
    if (let Some(extendedType) <- extendDecl.extendedType) {
        extendedDecl = extendedType.GetTarget()
    }
    for (inheritedType in extendDecl.inheritedTypes) {
        if (let Some(decl) <- extendedDecl) {
            if (!TypeCheckClassLikeCheckSealedInheritance(diag, decl, inheritedType)) {
                valid = false
            }
            if (!TypeCheckClassLikeCheckThreadContextInheritance(diag, decl, inheritedType)) {
                valid = false
            }
        }
        if (!TypeCheckExtendCheckImmutExtendInheritMutSuper(diag, inheritedType, extendDecl)) {
            valid = false
        }
    }
    for (member in extendDecl.members) {
        if (Ty.IsTyCorrect(extendDecl.GetTy()) && extendDecl.GetTy().getOrThrow().IsImmutableType()) {
            if (let Some(funcDecl) <- (member as FuncDecl)) {
                if (!extendDecl.GetTy().getOrThrow().IsEnum() && IsIndexAssignmentOperator(funcDecl)) {
                    let builder = DiagnoseRefactor(diag,
                        BasicDiagKindRefactor.sema_immutable_type_extend_assignment_index_operator,
                        funcDecl,
                        TypeCheckExtendIdentifierRange(funcDecl))
                    builder.Emit()
                    valid = false
                }
            }
            if (let Some(propDecl) <- (member as PropDecl)) {
                if (propDecl.isVar) {
                    if (let Some(modifier) <- FindModifier(propDecl, TokenKind.MUT)) {
                        let builder = DiagnoseRefactor(diag,
                            BasicDiagKindRefactor.sema_immutable_type_illegal_property,
                            modifier)
                        builder.Emit()
                    }
                    valid = false
                }
            }
        }
    }
    if (let Some(decl) <- extendedDecl) {
        if (let Some(inheritableDecl) <- (decl as InheritableDecl)) {
            let extends = tm.GetDeclExtends(inheritableDecl)
            if (!TypeCheckExtendCheckDupDefImplByDiffTypArgs(diag, extends, extendDecl)) {
                valid = false
            }
        }
    }
    return valid
}

extend TypeCheckerImpl {
    // C++ src/Sema/TypeCheckExtend.cpp:275-312 TypeCheckerImpl::PreCheckAllExtendInterface.
    func PreCheckAllExtendInterface(): Unit {
        try (recorder = ProfileRecorder("PreCheck", "PreCheckAllExtendInterface")) {
            let builtinKeys = StableTys()
            for (entry in typeManager.builtinTyToExtendMap) {
                let _ = builtinKeys.Add(entry.ty)
            }
            for (builtinTy in builtinKeys.values) {
                let extends = ArrayList<ExtendDecl>()
                for (entry in typeManager.builtinTyToExtendMap) {
                    if (entry.ty == builtinTy) {
                        for (extendDecl in entry.extends) {
                            extends.add(extendDecl)
                        }
                        break
                    }
                }
                sort(extends, by: { left: ExtendDecl, right: ExtendDecl =>
                    if (CompNodeByPos(left, right)) {
                        Ordering.LT
                    } else if (CompNodeByPos(right, left)) {
                        Ordering.GT
                    } else {
                        Ordering.EQ
                    }
                }, stable: true)
                CheckExtendInterfaces(builtinTy, extends)
                if (builtinTy.IsPointer()) {
                    var extendDeclInCore: Option<ExtendDecl> = None
                    for (extendDecl in extends) {
                        if (extendDecl.fullPackageName == "std.core") {
                            extendDeclInCore = Some(extendDecl)
                            break
                        }
                    }
                    for (extendDecl in extends) {
                        if ((let None <- extendDeclInCore) || extendDecl == extendDeclInCore.getOrThrow()) {
                            continue
                        }
                        CheckSpecializationExtend(extendDeclInCore.getOrThrow(), extendDecl, extends)
                    }
                }
            }
            let extendedDecls = typeManager.GetAllExtendedDecls()
            sort(extendedDecls, by: { left: InheritableDecl, right: InheritableDecl =>
                if (CompNodeByPos(left, right)) {
                    Ordering.LT
                } else if (CompNodeByPos(right, left)) {
                    Ordering.GT
                } else {
                    Ordering.EQ
                }
            }, stable: true)
            for (extendedDecl in extendedDecls) {
                CJC_ASSERT(extendedDecl.GetTy().isSome())
                let extends = ArrayList<ExtendDecl>()
                for (extendDecl in typeManager.GetDeclExtends(extendedDecl)) {
                    extends.add(extendDecl)
                }
                sort(extends, by: { left: ExtendDecl, right: ExtendDecl =>
                    if (CompNodeByPos(left, right)) {
                        Ordering.LT
                    } else if (CompNodeByPos(right, left)) {
                        Ordering.GT
                    } else {
                        Ordering.EQ
                    }
                }, stable: true)
                CheckExtendInterfaces(extendedDecl.GetTy().getOrThrow(), extends)
                for (extendDecl in extends) {
                    CheckSpecializationExtend(extendedDecl, extendDecl, extends)
                }
            }
        }
    }

    // C++ src/Sema/TypeCheckExtend.cpp:129-187 TypeCheckerImpl::CheckExtendInterfaces.
    func CheckExtendInterfaces(ty: Ty, extendDecls: ArrayList<ExtendDecl>): Unit {
        let inheritInterfaces = HashSet<Ty>()
        if (let Some(extendedDeclValue) <- Ty.GetDeclPtrOfTy(Some(ty))) {
            if (let Some(extendedDecl) <- (extendedDeclValue as InheritableDecl)) {
                for (inheritedType in extendedDecl.inheritedTypes) {
                    if (let Some(inheritedTy) <- inheritedType.GetTy()) {
                        typeManager.ForEachSuperTy(inheritedTy, {superTy: Ty =>
                            if (superTy.IsInterface()) {
                                inheritInterfaces.add(superTy)
                            }
                        })
                    }
                }
            }
        }
        let extendInterfaces = HashMap<Ty, ArrayList<Type>>()
        let promotion = Promotion(typeManager)
        for (extendDecl in extendDecls) {
            if (let None <- extendDecl.extendedType) {
                continue
            }
            var typeMapping = MultiTypeSubst()
            let extendedType = extendDecl.extendedType.getOrThrow()
            if (let Some(extendedTy) <- extendedType.GetTy()) {
                typeMapping = promotion.GetPromoteTypeMapping(ty, extendedTy)
            }
            for (interfaceType in extendDecl.inheritedTypes) {
                let instantiateTy = typeManager.GetBestInstantiatedTy(
                    interfaceType.GetTy().getOrThrow(), typeMapping)
                if (!instantiateTy.IsInterface()) {
                    continue
                }
                let interfaceTy = (instantiateTy as InterfaceTy).getOrThrow()
                if (!extendInterfaces.contains(interfaceTy)) {
                    extendInterfaces[interfaceTy] = ArrayList<Type>()
                }
                extendInterfaces[interfaceTy].add(interfaceType)
                if (let Some(interfaceDecl) <- interfaceTy.declPtr) {
                    let interfaceName = interfaceDecl.identifier.Val()
                    if (interfaceDecl.fullPackageName == "std.core" &&
                        (interfaceName == "Any" || interfaceName == "CType")) {
                        DiagnoseRefactor(diag.getOrThrow(),
                            BasicDiagKindRefactor.sema_interface_is_not_extendable, interfaceType,
                            arguments: [interfaceName]).Emit()
                    }
                }
            }
        }
        let keys = StableTys()
        for (interfaceTy in extendInterfaces.keys()) {
            let _ = keys.Add(interfaceTy)
        }
        for (interfaceTy in keys.values) {
            let typeSet = extendInterfaces[interfaceTy]
            sort(typeSet, by: { left: Type, right: Type =>
                if (CompNodeByPos(left, right)) {
                    Ordering.LT
                } else if (CompNodeByPos(right, left)) {
                    Ordering.GT
                } else {
                    Ordering.EQ
                }
            }, stable: true)
            if (inheritInterfaces.contains(interfaceTy) || typeSet.size > 1) {
                CJC_ASSERT(!typeSet.isEmpty())
                let typeNode = typeSet[typeSet.size - 1]
                if (!typeNode.TestAttr(Attribute.IMPORTED)) {
                    DiagnoseRefactor(diag.getOrThrow(),
                        BasicDiagKindRefactor.sema_extend_duplicate_interface, typeNode,
                        arguments: [interfaceTy.String(), ty.String()]).Emit()
                }
            }
        }
    }

    // C++ src/Sema/TypeCheckExtend.cpp:237-273 TypeCheckerImpl::CheckSpecializationExtendDupImstantation.
    func CheckSpecializationExtendDupImstantation(extendedDeclTy: Ty, compareExtend: ExtendDecl,
        beComparedDecl: InheritableDecl, instantMapping: TypeSubst, checkParent!: Bool = false): Unit {
        for (compareSuperInterface in compareExtend.inheritedTypes) {
            let compareSuperInterfaceTy = compareSuperInterface.GetTy().getOrThrow()
            if (compareSuperInterfaceTy.HasGeneric() || compareSuperInterfaceTy.typeArgs.isEmpty()) {
                continue
            }
            let allSuperTys = HashSet<Ty>()
            for (inheritedType in beComparedDecl.inheritedTypes) {
                if (let Some(inheritedTy) <- inheritedType.GetTy()) {
                    if (checkParent) {
                        typeManager.ForEachSuperTy(inheritedTy, {superTy: Ty => allSuperTys.add(superTy); ()})
                    } else {
                        allSuperTys.add(inheritedTy)
                    }
                }
            }
            for (beComparedSuperInterfaceTy in allSuperTys) {
                if (beComparedSuperInterfaceTy.kind != TypeKind.TYPE_INTERFACE ||
                    !beComparedSuperInterfaceTy.HasGeneric()) {
                    continue
                }
                let instantTy = typeManager.GetInstantiatedTy(beComparedSuperInterfaceTy, instantMapping)
                if (!(instantTy == compareSuperInterfaceTy)) {
                    continue
                }
                let builder = DiagnoseRefactor(diag.getOrThrow(),
                    BasicDiagKindRefactor.sema_extend_duplicate_interface, compareSuperInterface,
                    arguments: [compareSuperInterfaceTy.String(), extendedDeclTy.String()])
                builder.AddNote(MakeRange(beComparedDecl.begin, beComparedDecl.end),
                    "it may be an instantiated version of the following declaration")
                builder.Emit()
            }
        }
    }

    // C++ src/Sema/TypeCheckExtend.cpp:195-235 TypeCheckerImpl::CheckSpecializationExtend.
    func CheckSpecializationExtend(extendedDecl: InheritableDecl, extendDecl: ExtendDecl,
        otherExtendDecls: ArrayList<ExtendDecl>): Unit {
        if (let Some(extendedDeclTyValue) <- extendedDecl.GetTy()) {
            if (!extendedDeclTyValue.HasGeneric()) {
                return
            }
        }
        let extendedDeclTy = extendedDecl.GetTy().getOrThrow()
        let orig2specMapping = GenerateTypeMapping(
            extendedDecl, extendDecl.extendedType.getOrThrow().GetTy().getOrThrow().typeArgs)
        CheckSpecializationExtendDupImstantation(
            extendedDeclTy, extendDecl, extendedDecl, orig2specMapping, checkParent: true)
        for (otherExtendDecl in otherExtendDecls) {
            if (let None <- otherExtendDecl.GetTy()) {
                continue
            }
            let otherExtendDeclTy = otherExtendDecl.GetTy().getOrThrow()
            if (!otherExtendDeclTy.HasGeneric()) {
                continue
            }
            let orig2genericMapping = GenerateTypeMapping(
                extendedDecl, otherExtendDecl.extendedType.getOrThrow().GetTy().getOrThrow().typeArgs)
            let instantMapping = TypeSubst()
            var needCheck = true
            for (typeArg in extendedDeclTy.typeArgs) {
                let tyArgGen = (typeArg as GenericsTy).getOrThrow()
                let mapping = GenerateTypeMappingByTy(orig2genericMapping.Get(tyArgGen), orig2specMapping.Get(tyArgGen))
                var mapIdx: Int64 = 0
                while (mapIdx < mapping.entries.size) {
                    let tyVarPtr = mapping.entries.KeyAt(mapIdx)
                    let mappedTy = mapping.entries.ValueAt(mapIdx)
                    let tyVar = tyVarPtr.value
                    if (let Some(existingTy) <- instantMapping.Get(tyVar)) {
                        if (!(existingTy == mappedTy)) {
                            needCheck = false
                            break
                        }
                    } else {
                        instantMapping.Put(tyVar, mappedTy)
                    }
                    mapIdx++
                }
            }
            if (needCheck) {
                CheckSpecializationExtendDupImstantation(
                    extendedDeclTy, extendDecl, otherExtendDecl, instantMapping)
            }
        }
    }

    // C++ src/Sema/TypeCheckExtend.cpp:436-452 TypeCheckerImpl::CheckExtendRules.
    public func CheckExtendRules(ctx: ASTContext): Unit {
        let pkg = ctx.curPackage.getOrThrow()
        if (pkg.TestAttr(Attribute.IMPORTED)) {
            return
        }
        for (sym in GetSymsByASTKind(ctx, ASTKind.EXTEND_DECL, order: SearchOrder.POS_ASC)) {
            let node = sym.node ?? continue
            let extendDecl = (node as ExtendDecl) ?? continue
            let extendedType = extendDecl.extendedType ?? continue
            if (!Ty.IsTyCorrect(extendedType.GetTy())) {
                continue
            }
            let diagnosticEngine = diag.getOrThrow()
            let _ = CheckExtendOrphanRule(diagnosticEngine, typeManager, ctx, extendDecl)
            let _ = CheckExtendGenerics(diagnosticEngine, extendDecl)
        }
    }
}

private func IsIndexAssignmentOperator(funcDecl: FuncDecl): Bool {
    if (funcDecl.op != TokenKind.LSQUARE) {
        return false
    }
    if (let None <- funcDecl.funcBody) {
        return false
    }
    let body = funcDecl.funcBody.getOrThrow()
    if (body.paramLists.isEmpty()) {
        return false
    }
    let params = body.paramLists[0].params
    if (params.isEmpty()) {
        return false
    }
    return params[params.size - 1].isNamedParam
}
