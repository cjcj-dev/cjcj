package cjcj::modules

import cjcj::ast.*
import cjcj::utils.CJC_ASSERT
import cjcj::ast.AnnotationKind as AstAnnotationKind
import std.collection.*

private func ReadFunctionModes(cfg: FuncTyConfig, info: PackageFormat_FuncTyInfo): Unit {
    let modes = info.GetParamModes()
    cfg.paramModes = Array<ASTMode>(modes.size, { i => ASTMode.FromWire(modes[i]) })
    cfg.retMode = ASTMode.FromWire(info.GetRetMode())
}

// ReferenceLoader.cpp:25-35 SetFuncParentReference.
private func SetFuncParentReference(funcDecl: FuncDecl, parentDecl: Decl): Unit {
    let body = funcDecl.funcBody.getOrThrow()
    if (parentDecl.IsClassLikeDecl()) {
        body.parentClassLike = Some((parentDecl as ClassLikeDecl).getOrThrow())
    } else if (let Some(structDecl) <- (parentDecl as StructDecl)) {
        body.parentStruct = Some(structDecl)
    } else if (let Some(enumDecl) <- (parentDecl as EnumDecl)) {
        body.parentEnum = Some(enumDecl)
    }
}

// ReferenceLoader.cpp:37-63 SetMemberDeclReference.
private func SetMemberDeclReference(member: Decl, parentDecl: Decl): Unit {
    var parentTypeDecl = parentDecl
    if (let Some(extendDecl) <- (parentDecl as ExtendDecl)) {
        if (let Some(extendedDecl) <- Ty.GetDeclPtrOfTy(extendDecl.GetTy())) {
            parentTypeDecl = extendedDecl
        }
    }
    if (let Some(propDecl) <- (member as PropDecl)) {
        for (getter in propDecl.getters) { SetFuncParentReference(getter, parentTypeDecl) }
        for (setter in propDecl.setters) { SetFuncParentReference(setter, parentTypeDecl) }
    } else if (let Some(funcDecl) <- (member as FuncDecl)) {
        SetFuncParentReference(funcDecl, parentTypeDecl)
        let body = funcDecl.funcBody.getOrThrow()
        if (body.paramLists.isEmpty()) { return }
        for (param in body.paramLists[0].params) {
            if (let Some(desugarDecl) <- param.desugarDecl) {
                SetFuncParentReference(desugarDecl, parentTypeDecl)
            }
        }
    }
}

// ReferenceLoader.cpp:66-109 Wrap2RefType.
private func Wrap2RefType(ty: Ty): Option<RefType> {
    let kind = ty.kind
    if (!(kind == TypeKind.TYPE_ENUM || kind == TypeKind.TYPE_STRUCT || kind == TypeKind.TYPE_ARRAY ||
        kind == TypeKind.TYPE_VARRAY || kind == TypeKind.TYPE_POINTER || kind == TypeKind.TYPE_CSTRING ||
        kind == TypeKind.TYPE_CLASS || kind == TypeKind.TYPE_INTERFACE || kind == TypeKind.TYPE ||
        kind == TypeKind.TYPE_GENERICS || kind == TypeKind.TYPE_NOTHING || kind == TypeKind.TYPE_INVALID)) {
        return None
    }
    var hasTypeAlias = kind == TypeKind.TYPE
    let refType = RefType()
    for (typeArg in ty.typeArgs) {
        let wrapped = WrapType(Some(typeArg)).getOrThrow()
        refType.typeArguments.add(wrapped)
        hasTypeAlias = hasTypeAlias || !Ty.IsInitialTy(wrapped.aliasTy)
    }
    refType.SetTy(ty)
    refType.ref.identifier = SrcIdentifier(ty.name)
    if (let Some(decl) <- Ty.GetDeclPtrOfTy(Some(ty))) {
        refType.ref.target = Some(decl)
        refType.ref.identifier = if ((ty as ClassThisTy).isSome()) { SrcIdentifier("This") } else { decl.identifier }
    }
    if (hasTypeAlias) { refType.aliasTy = Some(ty) }
    refType.EnableAttr(Attribute.IMPORTED)
    refType.EnableAttr(Attribute.COMPILER_ADD)
    refType.EnableAttr(Attribute.IS_CHECK_VISITED)
    return Some(refType)
}

// ReferenceLoader.cpp:111-153 WrapType.
private func WrapType(tyOpt: Option<Ty>): Option<Type> {
    let ty = tyOpt ?? return None
    var hasTypeAlias = false
    if (TypeKindIndex(ty.kind) <= TypeKindIndex(TypeKind.TYPE_BOOLEAN) && ty.kind != TypeKind.TYPE_NOTHING) {
        let primitive = PrimitiveType()
        primitive.kind = ty.kind
        primitive.str = ty.String()
        primitive.SetTy(ty)
        primitive.EnableAttr(Attribute.IMPORTED)
        primitive.EnableAttr(Attribute.COMPILER_ADD)
        primitive.EnableAttr(Attribute.IS_CHECK_VISITED)
        return Some(primitive)
    } else if (let Some(funcTy) <- (ty as FuncTy)) {
        let funcType = FuncType()
        for (i in 0..funcTy.paramTys.size) {
            let paramTy = funcTy.paramTys[i]
            let paramType = WrapType(Some(paramTy)).getOrThrow()
            paramType.resolvedMode = funcTy.ParamMode(i)
            funcType.paramTypes.add(paramType)
            hasTypeAlias = hasTypeAlias || !Ty.IsInitialTy(paramType.aliasTy)
        }
        funcType.SetTy(ty)
        let retType = WrapType(Some(funcTy.retTy)).getOrThrow()
        retType.resolvedMode = funcTy.retMode
        funcType.retType = Some(retType)
        hasTypeAlias = hasTypeAlias || !Ty.IsInitialTy(retType.aliasTy)
        funcType.EnableAttr(Attribute.IMPORTED)
        funcType.EnableAttr(Attribute.COMPILER_ADD)
        funcType.EnableAttr(Attribute.IS_CHECK_VISITED)
        if (hasTypeAlias) { funcType.aliasTy = Some(ty) }
        return Some(funcType)
    } else if (let Some(tupleTy) <- (ty as TupleTy)) {
        let tupleType = TupleType()
        for (typeArg in tupleTy.typeArgs) {
            let fieldType = WrapType(Some(typeArg)).getOrThrow()
            tupleType.fieldTypes.add(fieldType)
            hasTypeAlias = hasTypeAlias || !Ty.IsInitialTy(fieldType.aliasTy)
        }
        tupleType.SetTy(ty)
        tupleType.EnableAttr(Attribute.IMPORTED)
        tupleType.EnableAttr(Attribute.COMPILER_ADD)
        tupleType.EnableAttr(Attribute.IS_CHECK_VISITED)
        if (hasTypeAlias) { tupleType.aliasTy = Some(ty) }
        return Some(tupleType)
    }
    let refType = Wrap2RefType(ty) ?? return None
    return refType
}

// ReferenceLoader.cpp:155-170 UpdateType.
private func UpdateType(astType: Option<Type>, loadedType: Type): Type {
    let existing = astType ?? return loadedType
    if (Ty.IsTyCorrect(loadedType.GetTy())) {
        existing.SetTy(loadedType.GetTy().getOrThrow())
        existing.EnableAttr(Attribute.IS_CHECK_VISITED)
        if (existing.resolvedMode == ASTMode.NOT && loadedType.resolvedMode != ASTMode.NOT) {
            existing.resolvedMode = loadedType.resolvedMode
        }
        if (let Some(refType) <- (existing as RefType)) {
            refType.ref.target = loadedType.GetTarget()
        } else if (let Some(qualifiedType) <- (existing as QualifiedType)) {
            qualifiedType.target = loadedType.GetTarget()
        }
    }
    return existing
}

// ReferenceLoader.cpp:172-201 PostLoadReference.
func PostLoadReference(expr: Expr): Unit {
    if (let Some(callExpr) <- (expr as CallExpr)) {
        callExpr.resolvedFunction = if (let Some(target) <- callExpr.baseFunc.getOrThrow().GetTarget()) {
            target as FuncDecl
        } else { None }
    } else if (let Some(arrayExpr) <- (expr as ArrayExpr)) {
        for (arg in arrayExpr.args) { arg.SetTy(arg.expr.getOrThrow().GetTy().getOrThrow()) }
    } else if (let Some(pointerExpr) <- (expr as PointerExpr)) {
        if (let Some(arg) <- pointerExpr.arg) { arg.SetTy(arg.expr.getOrThrow().GetTy().getOrThrow()) }
    }
}

// ASTSerializeUtils.h:43-45 package-index sentinels.
const INVALID_PACKAGE_INDEX: Int32 = -1
const CURRENT_PKG_INDEX: Int32 = -2
const PKG_REFERENCE_INDEX: Int32 = -3

extend CjoSignatureMaterializer {
    // ASTLoaderImpl.h:263-267 GetASTTypeKind.
    private func GetASTTypeKind(kind: UInt16): TypeKind {
        if (kind == MF_TYPE_KIND_UNIT) { return TypeKind.TYPE_UNIT }
        if (kind == MF_TYPE_KIND_INT8) { return TypeKind.TYPE_INT8 }
        if (kind == MF_TYPE_KIND_INT16) { return TypeKind.TYPE_INT16 }
        if (kind == MF_TYPE_KIND_INT32) { return TypeKind.TYPE_INT32 }
        if (kind == MF_TYPE_KIND_INT64) { return TypeKind.TYPE_INT64 }
        if (kind == MF_TYPE_KIND_INT_NATIVE) { return TypeKind.TYPE_INT_NATIVE }
        if (kind == MF_TYPE_KIND_UINT8) { return TypeKind.TYPE_UINT8 }
        if (kind == MF_TYPE_KIND_UINT16) { return TypeKind.TYPE_UINT16 }
        if (kind == MF_TYPE_KIND_UINT32) { return TypeKind.TYPE_UINT32 }
        if (kind == MF_TYPE_KIND_UINT64) { return TypeKind.TYPE_UINT64 }
        if (kind == MF_TYPE_KIND_UINT_NATIVE) { return TypeKind.TYPE_UINT_NATIVE }
        if (kind == MF_TYPE_KIND_FLOAT16) { return TypeKind.TYPE_FLOAT16 }
        if (kind == MF_TYPE_KIND_FLOAT32) { return TypeKind.TYPE_FLOAT32 }
        if (kind == MF_TYPE_KIND_FLOAT64) { return TypeKind.TYPE_FLOAT64 }
        if (kind == MF_TYPE_KIND_RUNE) { return TypeKind.TYPE_RUNE }
        if (kind == MF_TYPE_KIND_NOTHING) { return TypeKind.TYPE_NOTHING }
        if (kind == MF_TYPE_KIND_BOOL) { return TypeKind.TYPE_BOOLEAN }
        return TypeKind.TYPE_INVALID
    }

    // ReferenceLoader.cpp:269-291 LoadType.
    public func LoadType(tyIndex: UInt32): Ty {
        if (tyIndex == 0u32) { return typeManager.GetInvalidTy() }
        CheckCjoTypeIndex(tyIndex, typeCache.size)
        let index = tyIndex - 1u32
        if (let Some(ty) <- typeCache[Int64(index)]) { return ty }
        let reader = flat.getOrThrow()
        let typeObj = PackageFormat_SemaTy(reader.data, reader.VectorOffsetElement(flatAllTypes, Int64(index)))
        if (GetPrimitiveTy(index, typeObj)) { return typeCache[Int64(index)].getOrThrow() }
        let kind = typeObj.GetKind()
        if (kind == MF_TYPE_KIND_TYPE) { mayContainAliases = true }
        if (kind == MF_TYPE_KIND_GENERIC) {
            SetGenericTy(index, typeObj)
        } else if (kind == MF_TYPE_KIND_C_POINTER || kind == MF_TYPE_KIND_ARRAY || kind == MF_TYPE_KIND_V_ARRAY ||
            kind == MF_TYPE_KIND_C_STRING || kind == MF_TYPE_KIND_STRUCT || kind == MF_TYPE_KIND_ENUM ||
            kind == MF_TYPE_KIND_INTERFACE || kind == MF_TYPE_KIND_CLASS || kind == MF_TYPE_KIND_TYPE ||
            kind == MF_TYPE_KIND_TUPLE || kind == MF_TYPE_KIND_FUNC) {
            SetTypeTy(index, typeObj)
        } else {
            CacheType(index, typeManager.GetInvalidTy())
        }
        return typeCache[Int64(index)] ?? typeManager.GetInvalidTy()
    }

    private func CacheType(index: UInt32, ty: Ty): Unit {
        let slot = (typeCache, Int64(index))
        if (isLoadCache || !pendingDecls.isEmpty()) {
            pendingTypes.add(slot)
        } else {
            trackPeerType(slot)
        }
        typeCache[Int64(index)] = Some(ty)
    }

    // ReferenceLoader.cpp:293-304 GetPrimitiveTy.
    func GetPrimitiveTy(tyIndex: UInt32, typeObj: PackageFormat_SemaTy): Bool {
        if (typeObj.GetKind() >= MF_TYPE_KIND_UNIT && typeObj.GetKind() <= MF_TYPE_KIND_BOOL) {
            let astKind = GetASTTypeKind(typeObj.GetKind())
            CJC_ASSERT(astKind != TypeKind.TYPE_INVALID)
            CacheType(tyIndex, typeManager.GetPrimitiveTy(astKind))
            return true
        }
        return false
    }

    // ReferenceLoader.cpp:306-332 SetGenericTy.
    private func SetGenericTy(tyIndex: UInt32, typeObj: PackageFormat_SemaTy): Unit {
        let info = typeObj.GetInfoAsGenericTyInfo().getOrThrow()
        let decl = GetDeclFromIndex(info.GetDeclPtr()) ?? return
        let genericParamDecl = (decl as GenericParamDecl).getOrThrow()
        let genericTy = typeManager.GetGenericsTy(genericParamDecl)
        CacheType(tyIndex, genericTy)
        genericTypeCacheEpoch++
        if (isLoadCache) { return }
        let upperBounds = info.GetUpperBounds().getOrThrow()
        let upperBoundIdentities = HashSet<Ptr<Ty>>()
        for (existing in genericTy.upperBounds) { upperBoundIdentities.add(Ptr<Ty>(existing)) }
        var index: UInt32 = 0u32
        while (index < upperBounds.size()) {
            let upperTy = LoadType(upperBounds.GetUInt32(index))
            let upperKey = Ptr<Ty>(upperTy)
            if (!upperBoundIdentities.contains(upperKey)) {
                upperBoundIdentities.add(upperKey)
                genericTy.upperBounds.add(upperTy)
            }
            index++
        }
        let generic = genericParamDecl.outerDecl.getOrThrow().GetGeneric().getOrThrow()
        let storedBounds = HashSet<Ptr<Ty>>()
        for (upperTy in genericTy.upperBounds) { storedBounds.add(Ptr<Ty>(upperTy)) }
        let genericKey = Ptr<GenericsTy>(genericTy)
        if (!generic.assumptionCollection.contains(genericKey)) {
            generic.assumptionCollection[genericKey] = storedBounds
        }
    }

    // ReferenceLoader.cpp:334-344 LoadTypeArgs.
    private func LoadTypeArgs(typeObj: PackageFormat_SemaTy): Array<Ty> {
        let typeArgs = ArrayList<Ty>()
        let rawArgs = typeObj.GetTypeArgs().getOrThrow()
        var index: UInt32 = 0u32
        while (index < rawArgs.size()) {
            typeArgs.add(LoadType(rawArgs.GetUInt32(index)))
            index++
        }
        return typeArgs.toArray()
    }

    // ReferenceLoader.cpp:346-398 SetTypeTy.
    private func SetTypeTy(tyIndex: UInt32, typeObj: PackageFormat_SemaTy): Unit {
        let prevEpoch = loadingNonGenericTypeEpoch.get(tyIndex)
        if (let Some(epoch) <- prevEpoch && epoch == genericTypeCacheEpoch) {
            throw IllegalStateException(
                "FlatBuffer type index ${tyIndex + 1u32} contains a cyclic non-generic type reference")
        }
        loadingNonGenericTypeEpoch[tyIndex] = genericTypeCacheEpoch
        try {
            let kind = typeObj.GetKind()
            var ty: Ty = typeManager.GetInvalidTy()
            if (kind == MF_TYPE_KIND_C_STRING) {
                ty = typeManager.GetCStringTy()
            } else if (kind == MF_TYPE_KIND_C_POINTER) {
                let args = typeObj.GetTypeArgs().getOrThrow()
                if (args.size() != 1u32) {
                    throw IllegalStateException("FlatBuffer CPointer type index ${tyIndex + 1u32} expects 1 type argument")
                }
                ty = typeManager.GetPointerTy(LoadType(args.GetUInt32(0u32)))
            } else if (kind == MF_TYPE_KIND_ARRAY) {
                let info = typeObj.GetInfoAsArrayTyInfo().getOrThrow()
                let args = typeObj.GetTypeArgs().getOrThrow()
                if (args.size() != 1u32) {
                    throw IllegalStateException("FlatBuffer Array type index ${tyIndex + 1u32} expects 1 type argument")
                }
                ty = typeManager.GetArrayTy(LoadType(args.GetUInt32(0u32)), UInt64(info.GetDimsOrSize()))
            } else if (kind == MF_TYPE_KIND_V_ARRAY) {
                let info = typeObj.GetInfoAsArrayTyInfo().getOrThrow()
                let args = typeObj.GetTypeArgs().getOrThrow()
                if (args.size() != 1u32) {
                    throw IllegalStateException("FlatBuffer VArray type index ${tyIndex + 1u32} expects 1 type argument")
                }
                ty = typeManager.GetVArrayTy(LoadType(args.GetUInt32(0u32)), info.GetDimsOrSize())
            } else if (kind == MF_TYPE_KIND_TUPLE) {
                ty = typeManager.GetTupleTy(LoadTypeArgs(typeObj), isClosureTy: false)
            } else if (kind == MF_TYPE_KIND_FUNC) {
                let info = typeObj.GetInfoAsFuncTyInfo().getOrThrow()
                let cfg = FuncTyConfig()
                ReadFunctionModes(cfg, info)
                cfg.isC = info.GetIsC()
                cfg.hasVariableLenArg = info.GetHasVariableLenArg()
                ty = typeManager.GetFunctionTy(LoadTypeArgs(typeObj), LoadType(info.GetRetType()), cfg: cfg)
            } else {
                let info = typeObj.GetInfoAsCompositeTyInfo().getOrThrow()
                let decl = GetDeclFromIndex(info.GetDeclPtr())
                if (let None <- decl) { CacheType(tyIndex, ty); return }
                let typeArgs = LoadTypeArgs(typeObj)
                if (kind == MF_TYPE_KIND_TYPE) {
                    ty = typeManager.GetTypeAliasTy((decl.getOrThrow() as TypeAliasDecl).getOrThrow(), typeArgs)
                } else if (kind == MF_TYPE_KIND_CLASS) {
                    let classDecl = (decl.getOrThrow() as ClassDecl).getOrThrow()
                    ty = if (info.GetIsThisTy()) { typeManager.GetClassThisTy(classDecl, typeArgs) } else {
                        typeManager.GetClassTy(classDecl, typeArgs)
                    }
                } else if (kind == MF_TYPE_KIND_INTERFACE) {
                    ty = typeManager.GetInterfaceTy((decl.getOrThrow() as InterfaceDecl).getOrThrow(), typeArgs)
                } else if (kind == MF_TYPE_KIND_STRUCT) {
                    ty = typeManager.GetStructTy((decl.getOrThrow() as StructDecl).getOrThrow(), typeArgs)
                } else if (kind == MF_TYPE_KIND_ENUM) {
                    ty = typeManager.GetEnumTy((decl.getOrThrow() as EnumDecl).getOrThrow(), typeArgs: typeArgs)
                }
            }
            CacheType(tyIndex, ty)
        } finally {
            if (let Some(epoch) <- prevEpoch) {
                loadingNonGenericTypeEpoch[tyIndex] = epoch
            } else {
                loadingNonGenericTypeEpoch.remove(tyIndex)
            }
        }
    }

    // ReferenceLoader.cpp:400-430 LoadInheritedTypes.
    private func LoadInheritedTypes(declObj: PackageFormat_Decl, inheritableDecl: InheritableDecl): Unit {
        let inheritedTypes = if (let Some(_) <- (inheritableDecl as ClassDecl)) {
            declObj.GetInfoAsClassInfo().getOrThrow().GetInheritedTypes().getOrThrow()
        } else if (let Some(_) <- (inheritableDecl as InterfaceDecl)) {
            declObj.GetInfoAsInterfaceInfo().getOrThrow().GetInheritedTypes().getOrThrow()
        } else if (let Some(_) <- (inheritableDecl as EnumDecl)) {
            declObj.GetInfoAsEnumInfo().getOrThrow().GetInheritedTypes().getOrThrow()
        } else if (let Some(_) <- (inheritableDecl as StructDecl)) {
            declObj.GetInfoAsStructInfo().getOrThrow().GetInheritedTypes().getOrThrow()
        } else {
            declObj.GetInfoAsExtendInfo().getOrThrow().GetInheritedTypes().getOrThrow()
        }
        let loadedTypes = ArrayList<Type>()
        var index: UInt32 = 0u32
        while (index < inheritedTypes.size()) {
            let serializedIndex = inheritedTypes.GetUInt32(index)
            if (serializedIndex != 0u32) {
                let loadedType = WrapType(Some(LoadType(serializedIndex))).getOrThrow()
                if (!Ty.IsTyCorrect(loadedType.GetTy()) && isLoadCache) { return }
                loadedTypes.add(loadedType)
            }
            index++
        }
        var loadedIndex: Int64 = 0
        while (loadedIndex < loadedTypes.size) {
            if (loadedIndex < inheritableDecl.inheritedTypes.size) {
                inheritableDecl.inheritedTypes[loadedIndex] =
                    UpdateType(Some(inheritableDecl.inheritedTypes[loadedIndex]), loadedTypes[loadedIndex])
            } else {
                inheritableDecl.inheritedTypes.add(loadedTypes[loadedIndex])
            }
            loadedIndex++
        }
        while (inheritableDecl.inheritedTypes.size > loadedTypes.size) {
            inheritableDecl.inheritedTypes.remove(at: inheritableDecl.inheritedTypes.size - 1)
        }
    }

    // ReferenceLoader.cpp:432-453 LoadGenericConstraintsRef.
    private func LoadGenericConstraintsRef(genericRef: Option<PackageFormat_Generic>, generic: Option<Generic>): Unit {
        let astGeneric = generic ?? return
        let rawGeneric = genericRef ?? (return)
        if (astGeneric.TestAttr(Attribute.INCRE_COMPILE)) { return }
        let constraints = rawGeneric.GetConstraints().getOrThrow()
        var index: UInt32 = 0u32
        while (index < constraints.size()) {
            let rawConstraint = PackageFormat_Constraint(
                data.getOrThrow(), constraints.GetOffset(index))
            let constraint = GenericConstraint()
            constraint.begin = LoadPos(rawConstraint.GetBegin().getOrThrow())
            constraint.end = LoadPos(rawConstraint.GetEnd().getOrThrow())
            constraint.refType = Wrap2RefType(LoadType(rawConstraint.GetType()))
            let upperBounds = rawConstraint.GetUppers().getOrThrow()
            var upperIndex: UInt32 = 0u32
            while (upperIndex < upperBounds.size()) {
                constraint.upperBounds.add(WrapType(Some(
                    LoadType(upperBounds.GetUInt32(upperIndex)))).getOrThrow())
                upperIndex++
            }
            constraint.isImplicitlyIntroduced = rawConstraint.GetIsImplicitlyIntroduced()
            astGeneric.genericConstraints.add(constraint)
            index++
        }
    }

    // ReferenceLoader.cpp:455-469 LoadAnnotationBaseExpr.
    private func LoadAnnotationBaseExpr(rawAnno: PackageFormat_Anno, annotation: Annotation): Unit {
        if (annotation.kind != AstAnnotationKind.CUSTOM) { return }
        if (let Some(targetCtr) <- GetDeclFromIndex(rawAnno.GetTarget())) {
            let refExpr = RefExpr()
            refExpr.ref.target = Some(targetCtr)
            refExpr.ref.identifier = targetCtr.identifier
            refExpr.SetTy(targetCtr.GetTy().getOrThrow())
            pendingAnnotationBases.add(refExpr)
            annotation.baseExpr = Some(refExpr)
        }
    }

    // ReferenceLoader.cpp:471-500 LoadNominalDeclRef.
    private func LoadNominalDeclRef(declObj: PackageFormat_Decl, astDecl: Decl): Unit {
        if (let Some(inheritableDecl) <- (astDecl as InheritableDecl)) {
            for (member in inheritableDecl.GetMemberDeclPtrs()) {
                SetMemberDeclReference(member, inheritableDecl)
            }
            if (!inheritableDecl.toBeCompiled) { LoadInheritedTypes(declObj, inheritableDecl) }
        } else if (let Some(funcDecl) <- (astDecl as FuncDecl)) {
            let funcBody = funcDecl.funcBody.getOrThrow()
            let nonGenericCtor = funcDecl.TestAttr(Attribute.CONSTRUCTOR) && funcBody.body.isNone()
            if (!nonGenericCtor) {
                let fbObj = declObj.GetInfoAsFuncInfo().getOrThrow().GetFuncBody().getOrThrow()
                let loadedType = WrapType(Some(LoadType(fbObj.GetRetType()))).getOrThrow()
                let fbRetMode = ASTMode.FromWire(fbObj.GetRetMode())
                loadedType.resolvedMode = if (fbRetMode != ASTMode.NOT) {
                    fbRetMode
                } else if (let Some(fty) <- (funcDecl.GetTy().flatMap({ t => t as FuncTy }))) {
                    fty.retMode
                } else {
                    ASTMode.NOT
                }
                funcBody.retType = Some(UpdateType(funcBody.retType, loadedType))
            }
            if (let Some(fty) <- (funcDecl.GetTy().flatMap({ t => t as FuncTy })) && !funcBody.paramLists.isEmpty()) {
                let params = funcBody.paramLists[0].params
                for (i in 0..params.size where i < fty.paramTys.size) {
                    let paramMode = if (params[i].resolvedMode != ASTMode.NOT) {
                        params[i].resolvedMode
                    } else {
                        fty.ParamMode(i)
                    }
                    if (paramMode != ASTMode.NOT) {
                        params[i].resolvedMode = paramMode
                        if (params[i].typeNode.isNone()) {
                            params[i].typeNode = WrapType(params[i].GetTy() ?? Some(fty.paramTys[i]))
                        }
                        if (let Some(paramTypeNode) <- params[i].typeNode && paramTypeNode.resolvedMode == ASTMode.NOT) {
                            paramTypeNode.resolvedMode = paramMode
                        }
                    }
                }
            }
            funcBody.SetTy(funcDecl.GetTy().getOrThrow())
            funcBody.resolvedMode = funcDecl.resolvedMode
        }
        if (let Some(extendDecl) <- (astDecl as ExtendDecl)) {
            extendDecl.extendedType = Some(UpdateType(
                extendDecl.extendedType, WrapType(extendDecl.GetTy()).getOrThrow()))
        }
        if (astDecl.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
            astDecl.genericDecl = GetDeclFromIndex(declObj.GetGenericDecl())
        }
    }

    // ReferenceLoader.cpp:502-507 LoadTypeAliasDeclRef.
    private func LoadTypeAliasDeclRef(declObj: PackageFormat_Decl, typeAliasDecl: TypeAliasDecl): Unit {
        typeAliasDecl.typeNode = WrapType(Some(LoadType(
            declObj.GetInfoAsAliasInfo().getOrThrow().GetAliasedTy())))
    }

    // ReferenceLoader.cpp:509-521 LoadDeclDependencies.
    func LoadDeclDependencies(declObj: PackageFormat_Decl, astDecl: Decl): Unit {
        if (!deserializingCommon) { return }
        let rawDeps = declObj.GetDependencies() ?? return
        var index: UInt32 = 0u32
        while (index < rawDeps.size()) {
            let fullId = PackageFormat_FullId(data.getOrThrow(), rawDeps.GetOffset(index))
            astDecl.dependencies.add(GetDeclFromIndex(Some(fullId)))
            index++
        }
    }

    // ReferenceLoader.cpp:524-580 LoadDeclRefs.
    func LoadDeclRefs(declObj: PackageFormat_Decl, astDecl: Decl): Unit {
        // LoadType already maps missing incremental-cache entries to InvalidTy.
        astDecl.SetTy(LoadType(declObj.GetType()))
        if (!Ty.IsTyCorrect(astDecl.GetTy()) && isLoadCache) { return }
        LoadGenericConstraintsRef(declObj.GetGeneric(), astDecl.GetGeneric())
        if (let Some(rawAnnotations) <- declObj.GetAnnotations()) {
            let reader = flat.getOrThrow()
            let nodes = astDecl.annotations.iterator()
            for (index in 0..Int64(rawAnnotations.size())) {
                let table = rawAnnotations.GetOffset(UInt32(index))
                if (reader.U16Field(table, 4, 0u16) != 3u16) { continue }
                var node = nodes.next()
                while (let Some(anno) <- node && (anno.kind != AstAnnotationKind.CUSTOM ||
                    (!anno.isCompileTimeVisible && !astDecl.TestAnyAttr(Attribute.COMMON, Attribute.SPECIFIC)))) {
                    node = nodes.next()
                }
                let annotation = node ?? break
                if (annotation.identifier.Val() != reader.StringField(table, 6)) { break }
                LoadAnnotationBaseExpr(PackageFormat_Anno(reader.data, table), annotation)
            }
        }
        let kind = declObj.GetKind()
        if (kind == MF_DECL_KIND_FUNC_DECL || kind == MF_DECL_KIND_STRUCT_DECL ||
            kind == MF_DECL_KIND_ENUM_DECL || kind == MF_DECL_KIND_INTERFACE_DECL ||
            kind == MF_DECL_KIND_CLASS_DECL || kind == MF_DECL_KIND_EXTEND_DECL) {
            LoadNominalDeclRef(declObj, astDecl)
        } else if (kind == MF_DECL_KIND_TYPE_ALIAS_DECL) {
            LoadTypeAliasDeclRef(declObj, (astDecl as TypeAliasDecl).getOrThrow())
        } else if (kind == MF_DECL_KIND_VAR_WITH_PATTERN_DECL) {
            let rawPattern = declObj.GetInfoAsVarWithPatternInfo().getOrThrow().GetIrrefutablePattern().getOrThrow()
            LoadPatternRefs(rawPattern, (astDecl as VarWithPatternDecl).getOrThrow()
                .irrefutablePattern.getOrThrow())
        } else if (kind == MF_DECL_KIND_FUNC_PARAM || kind == MF_DECL_KIND_VAR_DECL ||
            kind == MF_DECL_KIND_PROP_DECL) {
            let varDecl = (astDecl as VarDeclAbstract).getOrThrow()
            let declTy = astDecl.GetTy().getOrThrow()
            if (varDecl.typeNode.isNone() &&
                (declTy.HasAliasTy() || declTy.IsFunc() || varDecl.resolvedMode != ASTMode.NOT)) {
                varDecl.typeNode = WrapType(Some(declTy))
            }
            if (let Some(typeNode) <- varDecl.typeNode && varDecl.resolvedMode != ASTMode.NOT &&
                typeNode.resolvedMode == ASTMode.NOT) {
                typeNode.resolvedMode = varDecl.resolvedMode
            }
        }
    }

    // ReferenceLoader.cpp:582-655 LoadExprRefs.
    func LoadExprRefs(exprObj: PackageFormat_Expr, expr: Expr): Unit {
        expr.SetTy(LoadType(exprObj.GetType()))
        expr.mapExpr = GetExprByIndex(exprObj.GetMapExpr())
        let kind = exprObj.GetKind()
        if (kind == MF_EXPR_KIND_MEMBER_ACCESS) {
            let info = exprObj.GetInfoAsReferenceInfo().getOrThrow()
            let member = (expr as MemberAccess).getOrThrow()
            member.target = GetDeclFromIndex(info.GetTarget())
            let instTys = info.GetInstTys().getOrThrow()
            var index: UInt32 = 0u32
            while (index < instTys.size()) {
                member.instTys.add(LoadType(instTys.GetUInt32(index)))
                index++
            }
            member.matchedParentTy = Some(LoadType(info.GetMatchedParentTy()))
        } else if (kind == MF_EXPR_KIND_REF_EXPR) {
            let info = exprObj.GetInfoAsReferenceInfo().getOrThrow()
            let refExpr = (expr as RefExpr).getOrThrow()
            refExpr.ref.target = GetDeclFromIndex(info.GetTarget())
            let instTys = info.GetInstTys().getOrThrow()
            var index: UInt32 = 0u32
            while (index < instTys.size()) {
                refExpr.instTys.add(LoadType(instTys.GetUInt32(index)))
                index++
            }
            refExpr.matchedParentTy = Some(LoadType(info.GetMatchedParentTy()))
        } else if (kind == MF_EXPR_KIND_ARRAY_LIT) {
            if (expr.TyKind() != TypeKind.TYPE_VARRAY) {
                let arrayLit = (expr as ArrayLit).getOrThrow()
                arrayLit.initFunc = if (let Some(initDecl) <-
                    GetDeclFromIndex(exprObj.GetInfoAsArrayInfo().getOrThrow().GetInitFunc())) {
                    initDecl as FuncDecl
                } else { None }
                CJC_ASSERT(arrayLit.initFunc.isSome())
            }
        } else if (kind == MF_EXPR_KIND_ARRAY_EXPR) {
            if (expr.TyKind() != TypeKind.TYPE_VARRAY) {
                let arrayExpr = (expr as ArrayExpr).getOrThrow()
                arrayExpr.initFunc = if (let Some(initDecl) <-
                    GetDeclFromIndex(exprObj.GetInfoAsArrayInfo().getOrThrow().GetInitFunc())) {
                    initDecl as FuncDecl
                } else { None }
            }
        } else if (kind == MF_EXPR_KIND_LAMBDA_EXPR) {
            (expr as LambdaExpr).getOrThrow().funcBody.getOrThrow().SetTy(expr.GetTy().getOrThrow())
        } else if (kind == MF_EXPR_KIND_LIT_CONST_EXPR) {
            let litConstExpr = (expr as LitConstExpr).getOrThrow()
            if (expr.GetTy().getOrThrow().IsString()) {
                litConstExpr.ref = Wrap2RefType(expr.GetTy().getOrThrow())
            }
            InitializeLitConstValue(litConstExpr)
        } else if (kind == MF_EXPR_KIND_JUMP_EXPR) {
            let jumpExpr = (expr as JumpExpr).getOrThrow()
            jumpExpr.refLoop = jumpExpr.mapExpr
            jumpExpr.mapExpr = None
        }
        LoadSubNodeRefs(exprObj, expr)
    }

    // ReferenceLoader.cpp:661-712 LoadSubNodeRefs.
    private func LoadSubNodeRefs(exprObj: PackageFormat_Expr, expr: Expr): Unit {
        let kind = exprObj.GetKind()
        if (kind == MF_EXPR_KIND_CALL_EXPR) {
            let callExpr = (expr as CallExpr).getOrThrow()
            let operands = exprObj.GetOperands().getOrThrow()
            CJC_ASSERT(operands.size() - 1u32 == UInt32(callExpr.args.size))
            var index: UInt32 = 1u32
            while (index < operands.size()) {
                let exprIndex = operands.GetUInt32(index)
                CJC_ASSERT(exprIndex != 0u32)
                let arg = callExpr.args[Int64(index - 1u32)]
                arg.SetTy(LoadType(GetFormatExprByIndex(exprIndex).GetType()))
                if (arg.TestAttr(Attribute.HAS_INITIAL)) {
                    arg.expr.getOrThrow().SetTy(arg.GetTy().getOrThrow())
                }
                index++
            }
        } else if (kind == MF_EXPR_KIND_TRY_EXPR) {
            let tryExpr = (expr as TryExpr).getOrThrow()
            let tryInfo = exprObj.GetInfoAsTryInfo().getOrThrow()
            let patterns = tryInfo.GetPatterns().getOrThrow()
            CJC_ASSERT(Int64(patterns.size()) == tryExpr.catchPatterns.size)
            var index: UInt32 = 0u32
            while (index < patterns.size()) {
                LoadPatternRefs(PackageFormat_Pattern(data.getOrThrow(),
                    patterns.GetOffset(index)), tryExpr.catchPatterns[Int64(index)])
                index++
            }
            if (let Some(handlerPatterns) <- tryInfo.GetHandlerPatterns()) {
                var hIdx: UInt32 = 0u32
                while (hIdx < handlerPatterns.size() && Int64(hIdx) < tryExpr.handlers.size) {
                    if (let Some(pat) <- tryExpr.handlers[Int64(hIdx)].commandPattern) {
                        LoadPatternRefs(PackageFormat_Pattern(data.getOrThrow(),
                            handlerPatterns.GetOffset(hIdx)), pat)
                    }
                    hIdx++
                }
            }
            if (let Some(handlerResTys) <- tryInfo.GetHandlerResultTys()) {
                var hIdx: UInt32 = 0u32
                while (hIdx < handlerResTys.size() && Int64(hIdx) < tryExpr.handlers.size) {
                    let tyIdx = handlerResTys.GetUInt32(hIdx)
                    if (tyIdx != 0u32) {
                        tryExpr.handlers[Int64(hIdx)].commandResultTy = Some(LoadType(tyIdx))
                    }
                    hIdx++
                }
            }
        } else if (kind == MF_EXPR_KIND_MATCH_EXPR) {
            let matchExpr = (expr as MatchExpr).getOrThrow()
            let operands = exprObj.GetOperands().getOrThrow()
            if (matchExpr.matchMode) {
                CJC_ASSERT(operands.size() - 1u32 == UInt32(matchExpr.matchCases.size))
                var index: UInt32 = 1u32
                while (index < operands.size()) {
                    LoadMatchCaseRef(operands.GetUInt32(index),
                        matchExpr.matchCases[Int64(index - 1u32)], matchExpr.selector.getOrThrow())
                    index++
                }
            } else {
                var index: UInt32 = 0u32
                while (index < operands.size()) {
                    let matchCaseObj = GetFormatExprByIndex(operands.GetUInt32(index))
                    matchExpr.matchCaseOthers[Int64(index)].SetTy(LoadType(matchCaseObj.GetType()))
                    index++
                }
            }
        } else if (kind == MF_EXPR_KIND_FOR_IN_EXPR) {
            LoadPatternRefs(exprObj.GetInfoAsForInInfo().getOrThrow().GetPattern().getOrThrow(),
                (expr as ForInExpr).getOrThrow().pattern.getOrThrow())
        }
        LoadSubNodeRefs2(exprObj, expr)
    }

    // ReferenceLoader.cpp:714-728 LoadSubNodeRefs2.
    private func LoadSubNodeRefs2(exprObj: PackageFormat_Expr, expr: Expr): Unit {
        if (exprObj.GetKind() != MF_EXPR_KIND_LET_PATTERN_DESTRUCTOR) { return }
        let letPattern = (expr as LetPatternDestructor).getOrThrow()
        let patterns = exprObj.GetInfoAsLetPatternDestructorInfo().getOrThrow().GetPatterns().getOrThrow()
        var index: UInt32 = 0u32
        while (index < patterns.size()) {
            LoadPatternRefs(PackageFormat_Pattern(data.getOrThrow(),
                patterns.GetOffset(index)), letPattern.patterns[Int64(index)])
            index++
        }
        let operands = exprObj.GetOperands().getOrThrow()
        letPattern.initializer.getOrThrow().SetTy(LoadType(GetFormatExprByIndex(
            operands.GetUInt32(0u32)).GetType()))
    }

    // ReferenceLoader.cpp:730-743 LoadMatchCaseRef.
    private func LoadMatchCaseRef(index: UInt32, matchCase: MatchCase, selector: Expr): Unit {
        let matchCaseObj = GetFormatExprByIndex(index)
        matchCase.SetTy(LoadType(matchCaseObj.GetType()))
        let patterns = matchCaseObj.GetInfoAsMatchCaseInfo().getOrThrow().GetPatterns().getOrThrow()
        CJC_ASSERT(Int64(patterns.size()) == matchCase.patterns.size)
        var patternIndex: UInt32 = 0u32
        while (patternIndex < patterns.size()) {
            let pattern = matchCase.patterns[Int64(patternIndex)]
            LoadPatternRefs(PackageFormat_Pattern(data.getOrThrow(),
                patterns.GetOffset(patternIndex)), pattern)
            pattern.ctxExpr = Some(selector)
            patternIndex++
        }
    }

    // ReferenceLoader.cpp:745-785 LoadPatternRefs.
    private func LoadPatternRefs(patternObj: PackageFormat_Pattern, pattern: Pattern): Unit {
        let types = patternObj.GetTypes().getOrThrow()
        CJC_ASSERT(types.size() >= 1u32)
        pattern.SetTy(LoadType(types.GetUInt32(0u32)))
        pattern.resolvedMode = ASTMode.FromWire(patternObj.GetTypeMode(0u32))
        let kind = patternObj.GetKind()
        if (kind == MF_PATTERN_KIND_TUPLE_PATTERN) {
            let subPatterns = patternObj.GetPatterns().getOrThrow()
            let tuplePattern = (pattern as TuplePattern).getOrThrow()
            var index: UInt32 = 0u32
            while (index < subPatterns.size()) {
                LoadPatternRefs(PackageFormat_Pattern(data.getOrThrow(),
                    subPatterns.GetOffset(index)), tuplePattern.patterns[Int64(index)])
                index++
            }
        } else if (kind == MF_PATTERN_KIND_TYPE_PATTERN) {
            let subPatterns = patternObj.GetPatterns().getOrThrow()
            let typePattern = (pattern as TypePattern).getOrThrow()
            LoadPatternRefs(PackageFormat_Pattern(data.getOrThrow(),
                subPatterns.GetOffset(0u32)), typePattern.pattern.getOrThrow())
            typePattern.typeNode = WrapType(pattern.GetTy())
            typePattern.typeNode.getOrThrow().resolvedMode = pattern.resolvedMode
        } else if (kind == MF_PATTERN_KIND_ENUM_PATTERN) {
            let subPatterns = patternObj.GetPatterns().getOrThrow()
            let enumPattern = (pattern as EnumPattern).getOrThrow()
            var index: UInt32 = 0u32
            while (index < subPatterns.size()) {
                LoadPatternRefs(PackageFormat_Pattern(data.getOrThrow(),
                    subPatterns.GetOffset(index)), enumPattern.patterns[Int64(index)])
                index++
            }
        } else if (kind == MF_PATTERN_KIND_EXCEPT_TYPE_PATTERN) {
            let subPatterns = patternObj.GetPatterns().getOrThrow()
            let exceptPattern = (pattern as ExceptTypePattern).getOrThrow()
            LoadPatternRefs(PackageFormat_Pattern(data.getOrThrow(),
                subPatterns.GetOffset(0u32)), exceptPattern.pattern.getOrThrow())
            exceptPattern.types.clear()
            var index: UInt32 = 1u32
            while (index < types.size()) {
                let typeNode = WrapType(Some(LoadType(types.GetUInt32(index)))).getOrThrow()
                typeNode.resolvedMode = ASTMode.FromWire(patternObj.GetTypeMode(index))
                exceptPattern.types.add(typeNode)
                index++
            }
        } else if (kind == MF_PATTERN_KIND_COMMAND_TYPE_PATTERN) {
            let subPatterns = patternObj.GetPatterns().getOrThrow()
            let commandPattern = (pattern as CommandTypePattern).getOrThrow()
            LoadPatternRefs(PackageFormat_Pattern(data.getOrThrow(),
                subPatterns.GetOffset(0u32)), commandPattern.pattern.getOrThrow())
            commandPattern.types.clear()
            var index: UInt32 = 1u32
            while (index < types.size()) {
                let typeNode = WrapType(Some(LoadType(types.GetUInt32(index)))).getOrThrow()
                typeNode.resolvedMode = ASTMode.FromWire(patternObj.GetTypeMode(index))
                commandPattern.types.add(typeNode)
                index++
            }
        }
    }
}
