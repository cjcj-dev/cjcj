package cjcj::modules

import cjcj::ast.*
import cjcj::utils.CJC_ASSERT
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::flatbuffers.{Offset, Vector}
import std.collection.*

private func ReadFunctionModes(cfg: FuncTyConfig, info: PackageFormat_FuncTyInfo): Unit {
    let modes = info.GetParamModes()
    cfg.paramModes = Array<ASTMode>(modes.size, { i => ASTMode.FromWire(modes[i]) })
    cfg.retMode = ASTMode.FromWire(info.GetRetMode())
}

// ReferenceLoader.cpp:25-35 SetFuncParentReference.
private func SetFuncParentReference(funcDecl: FuncDecl, parentDecl: Decl): FuncBody {
    let body = funcDecl.funcBody.getOrThrow()
    match (parentDecl) {
        case parent: ClassLikeDecl where parent.IsClassLikeDecl() => body.parentClassLike = Some(parent)
        case parent: StructDecl => body.parentStruct = Some(parent)
        case parent: EnumDecl => body.parentEnum = Some(parent)
        case _ => ()
    }
    body
}

// ReferenceLoader.cpp:37-63 SetMemberDeclReference.
private func SetMemberDeclReference(member: Decl, parentDecl: Decl): Unit {
    let parentTypeDecl = if (let Some(extension) <- (parentDecl as ExtendDecl)) {
        Ty.GetDeclPtrOfTy(extension.GetTy()) ?? parentDecl
    } else {
        parentDecl
    }
    if (let Some(propDecl) <- (member as PropDecl)) {
        for (getter in propDecl.getters) { SetFuncParentReference(getter, parentTypeDecl) }
        for (setter in propDecl.setters) { SetFuncParentReference(setter, parentTypeDecl) }
    } else if (let Some(funcDecl) <- (member as FuncDecl)) {
        let body = SetFuncParentReference(funcDecl, parentTypeDecl)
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
    match (kind) {
        case TypeKind.TYPE_ENUM | TypeKind.TYPE_STRUCT | TypeKind.TYPE_ARRAY | TypeKind.TYPE_VARRAY |
            TypeKind.TYPE_POINTER | TypeKind.TYPE_CSTRING | TypeKind.TYPE_CLASS | TypeKind.TYPE_INTERFACE |
            TypeKind.TYPE | TypeKind.TYPE_GENERICS | TypeKind.TYPE_NOTHING | TypeKind.TYPE_INVALID => ()
        case _ => return None
    }
    var hasTypeAlias = kind == TypeKind.TYPE
    let refType = RefType()
    for (typeArg in ty.typeArgs) {
        let wrapped = RequireWrappedType(typeArg)
        refType.typeArguments.add(wrapped)
        hasTypeAlias = hasTypeAlias || !Ty.IsInitialTy(wrapped.aliasTy)
    }
    refType.SetTy(ty)
    refType.ref.identifier = SrcIdentifier(ty.name)
    if (let Some(decl) <- Ty.GetDeclPtrOfTy(Some(ty))) {
        refType.ref.target = Some(decl)
        refType.ref.identifier = if (ty is ClassThisTy) { SrcIdentifier("This") } else { decl.identifier }
    }
    if (hasTypeAlias) { refType.aliasTy = Some(ty) }
    MarkImportedType(refType)
    Some(refType)
}

private func MarkImportedType(node: Type): Unit {
    node.EnableAttr(Attribute.IMPORTED)
    node.EnableAttr(Attribute.COMPILER_ADD)
    node.EnableAttr(Attribute.IS_CHECK_VISITED)
}

// Nested types are required even when the enclosing declaration's type is optional.
private func RequireWrappedType(ty: Ty): Type {
    WrapType(ty) ?? throw NoneValueException("Cannot wrap imported type ${ty.name}")
}

// ReferenceLoader.cpp:111-153 WrapType.
private func WrapType(ty: Ty): Option<Type> {
    var hasTypeAlias = false
    if (TypeKindIndex(ty.kind) <= TypeKindIndex(TypeKind.TYPE_BOOLEAN) && ty.kind != TypeKind.TYPE_NOTHING) {
        let primitive = PrimitiveType()
        primitive.kind = ty.kind
        primitive.str = ty.String()
        primitive.SetTy(ty)
        MarkImportedType(primitive)
        return Some(primitive)
    } else if (let Some(funcTy) <- (ty as FuncTy)) {
        let funcType = FuncType()
        for ((i, paramTy) in funcTy.paramTys.enumerate()) {
            let paramType = RequireWrappedType(paramTy)
            paramType.resolvedMode = funcTy.ParamMode(i)
            funcType.paramTypes.add(paramType)
            hasTypeAlias = hasTypeAlias || !Ty.IsInitialTy(paramType.aliasTy)
        }
        funcType.SetTy(ty)
        let retType = RequireWrappedType(funcTy.retTy)
        retType.resolvedMode = funcTy.retMode
        funcType.retType = Some(retType)
        hasTypeAlias = hasTypeAlias || !Ty.IsInitialTy(retType.aliasTy)
        MarkImportedType(funcType)
        if (hasTypeAlias) { funcType.aliasTy = Some(ty) }
        return Some(funcType)
    } else if (let Some(tupleTy) <- (ty as TupleTy)) {
        let tupleType = TupleType()
        for (typeArg in tupleTy.typeArgs) {
            let fieldType = RequireWrappedType(typeArg)
            tupleType.fieldTypes.add(fieldType)
            hasTypeAlias = hasTypeAlias || !Ty.IsInitialTy(fieldType.aliasTy)
        }
        tupleType.SetTy(ty)
        MarkImportedType(tupleType)
        if (hasTypeAlias) { tupleType.aliasTy = Some(ty) }
        return Some(tupleType)
    }
    let refType = Wrap2RefType(ty) ?? return None
    Some(refType)
}

// ReferenceLoader.cpp:155-170 UpdateType.
private func UpdateType(astType: Option<Type>, loadedType: Type): Type {
    let existing = astType ?? return loadedType
    if (let Some(ty) <- loadedType.GetTy() && Ty.IsTyCorrect(ty)) {
        existing.SetTy(ty)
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

private func SetArgumentType(arg: FuncArg): Unit {
    let ty = arg.expr.flatMap({ expr => expr.GetTy() }) ?? throw NoneValueException("Missing argument type")
    arg.SetTy(ty)
}

// ReferenceLoader.cpp:172-201 PostLoadReference.
func PostLoadReference(expr: Expr): Unit {
    if (let Some(callExpr) <- (expr as CallExpr)) {
        callExpr.resolvedFunction = callExpr.baseFunc.getOrThrow().GetTarget().flatMap({ target => target as FuncDecl })
    } else if (let Some(arrayExpr) <- (expr as ArrayExpr)) {
        for (arg in arrayExpr.args) { SetArgumentType(arg) }
    } else if (let Some(pointerExpr) <- (expr as PointerExpr)) {
        if (let Some(arg) <- pointerExpr.arg) { SetArgumentType(arg) }
    }
}

// ASTSerializeUtils.h:43-45 package-index sentinels.
const INVALID_PACKAGE_INDEX: Int32 = -1
const CURRENT_PKG_INDEX: Int32 = -2
const PKG_REFERENCE_INDEX: Int32 = -3

extend CjoSignatureMaterializer {
    // ASTLoaderImpl.h:263-267 GetASTTypeKind.
    private func GetASTTypeKind(kind: UInt16): TypeKind {
        match {
            case kind == MF_TYPE_KIND_UNIT => TypeKind.TYPE_UNIT
            case kind == MF_TYPE_KIND_INT8 => TypeKind.TYPE_INT8
            case kind == MF_TYPE_KIND_INT16 => TypeKind.TYPE_INT16
            case kind == MF_TYPE_KIND_INT32 => TypeKind.TYPE_INT32
            case kind == MF_TYPE_KIND_INT64 => TypeKind.TYPE_INT64
            case kind == MF_TYPE_KIND_INT_NATIVE => TypeKind.TYPE_INT_NATIVE
            case kind == MF_TYPE_KIND_UINT8 => TypeKind.TYPE_UINT8
            case kind == MF_TYPE_KIND_UINT16 => TypeKind.TYPE_UINT16
            case kind == MF_TYPE_KIND_UINT32 => TypeKind.TYPE_UINT32
            case kind == MF_TYPE_KIND_UINT64 => TypeKind.TYPE_UINT64
            case kind == MF_TYPE_KIND_UINT_NATIVE => TypeKind.TYPE_UINT_NATIVE
            case kind == MF_TYPE_KIND_FLOAT16 => TypeKind.TYPE_FLOAT16
            case kind == MF_TYPE_KIND_FLOAT32 => TypeKind.TYPE_FLOAT32
            case kind == MF_TYPE_KIND_FLOAT64 => TypeKind.TYPE_FLOAT64
            case kind == MF_TYPE_KIND_RUNE => TypeKind.TYPE_RUNE
            case kind == MF_TYPE_KIND_NOTHING => TypeKind.TYPE_NOTHING
            case kind == MF_TYPE_KIND_BOOL => TypeKind.TYPE_BOOLEAN
            case _ => TypeKind.TYPE_INVALID
        }
    }

    // ReferenceLoader.cpp:269-291 LoadType.
    public func LoadType(tyIndex: UInt32): Ty {
        if (tyIndex == 0u32) { return typeManager.GetInvalidTy() }
        CheckCjoTypeIndex(tyIndex, typeCache.size)
        let index = tyIndex - 1u32
        if (let Some(ty) <- typeCache[Int64(index)]) { return ty }
        let reader = flat.getOrThrow()
        let typeObj = PackageFormat_SemaTy(reader.data, reader.VectorOffsetElement(flatAllTypes, Int64(index)))
        let kind = typeObj.GetKind()
        if (kind >= MF_TYPE_KIND_UNIT && kind <= MF_TYPE_KIND_BOOL) {
            let astKind = GetASTTypeKind(kind)
            CJC_ASSERT(astKind != TypeKind.TYPE_INVALID)
            let primitive = typeManager.GetPrimitiveTy(astKind)
            CacheType(index, primitive)
            return primitive
        }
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
        for (index in 0u32..upperBounds.size()) {
            let upperTy = LoadType(upperBounds.GetUInt32(index))
            let upperKey = Ptr<Ty>(upperTy)
            if (!upperBoundIdentities.contains(upperKey)) {
                upperBoundIdentities.add(upperKey)
                genericTy.upperBounds.add(upperTy)
            }
        }
        let generic = genericParamDecl.outerDecl.flatMap({ outer => outer.GetGeneric() }).getOrThrow()
        let genericKey = Ptr<GenericsTy>(genericTy)
        if (!generic.assumptionCollection.contains(genericKey)) {
            let storedBounds = HashSet<Ptr<Ty>>()
            for (upperTy in genericTy.upperBounds) { storedBounds.add(Ptr<Ty>(upperTy)) }
            generic.assumptionCollection[genericKey] = storedBounds
        }
    }

    // ReferenceLoader.cpp:334-344 LoadTypeArgs.
    private func LoadTypeArgs(typeObj: PackageFormat_SemaTy): Array<Ty> {
        let args = typeObj.GetTypeArgs().getOrThrow()
        Array<Ty>(Int64(args.size()), { i => LoadType(args.GetUInt32(UInt32(i))) })
    }

    private func LoadSingleTypeArg(index: UInt32, obj: PackageFormat_SemaTy, name: String): Ty {
        let args = obj.GetTypeArgs().getOrThrow()
        if (args.size() != 1u32) {
            throw IllegalStateException("FlatBuffer ${name} type index ${index + 1u32} expects 1 type argument")
        }
        LoadType(args.GetUInt32(0u32))
    }

    private func LoadCompositeTy(kind: UInt16, obj: PackageFormat_SemaTy): Ty {
        let info = obj.GetInfoAsCompositeTyInfo().getOrThrow()
        let decl = GetDeclFromIndex(info.GetDeclPtr()) ?? return typeManager.GetInvalidTy()
        let args = LoadTypeArgs(obj)
        match (decl) {
            case alias: TypeAliasDecl where kind == MF_TYPE_KIND_TYPE => typeManager.GetTypeAliasTy(alias, args)
            case cls: ClassDecl where kind == MF_TYPE_KIND_CLASS =>
                if (info.GetIsThisTy()) { typeManager.GetClassThisTy(cls, args) } else { typeManager.GetClassTy(cls, args) }
            case iface: InterfaceDecl where kind == MF_TYPE_KIND_INTERFACE => typeManager.GetInterfaceTy(iface, args)
            case st: StructDecl where kind == MF_TYPE_KIND_STRUCT => typeManager.GetStructTy(st, args)
            case en: EnumDecl where kind == MF_TYPE_KIND_ENUM => typeManager.GetEnumTy(en, typeArgs: args)
            case _ => throw NoneValueException("Declaration does not match composite type kind ${kind}")
        }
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
            let ty: Ty = match {
                case kind == MF_TYPE_KIND_C_STRING => typeManager.GetCStringTy()
                case kind == MF_TYPE_KIND_C_POINTER =>
                    typeManager.GetPointerTy(LoadSingleTypeArg(tyIndex, typeObj, "CPointer"))
                case kind == MF_TYPE_KIND_ARRAY || kind == MF_TYPE_KIND_V_ARRAY =>
                    let info = typeObj.GetInfoAsArrayTyInfo().getOrThrow()
                    if (kind == MF_TYPE_KIND_ARRAY) {
                        let element = LoadSingleTypeArg(tyIndex, typeObj, "Array")
                        typeManager.GetArrayTy(element, UInt64(info.GetDimsOrSize()))
                    } else {
                        let element = LoadSingleTypeArg(tyIndex, typeObj, "VArray")
                        typeManager.GetVArrayTy(element, info.GetDimsOrSize())
                    }
                case kind == MF_TYPE_KIND_TUPLE => typeManager.GetTupleTy(LoadTypeArgs(typeObj), isClosureTy: false)
                case kind == MF_TYPE_KIND_FUNC =>
                    let info = typeObj.GetInfoAsFuncTyInfo().getOrThrow()
                    let cfg = FuncTyConfig()
                    ReadFunctionModes(cfg, info)
                    cfg.isC = info.GetIsC()
                    cfg.hasVariableLenArg = info.GetHasVariableLenArg()
                    typeManager.GetFunctionTy(LoadTypeArgs(typeObj), LoadType(info.GetRetType()), cfg: cfg)
                case _ => LoadCompositeTy(kind, typeObj)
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
        let rawTypes = match (inheritableDecl) {
            case _: ClassDecl => declObj.GetInfoAsClassInfo().flatMap({ info => info.GetInheritedTypes() })
            case _: InterfaceDecl => declObj.GetInfoAsInterfaceInfo().flatMap({ info => info.GetInheritedTypes() })
            case _: EnumDecl => declObj.GetInfoAsEnumInfo().flatMap({ info => info.GetInheritedTypes() })
            case _: StructDecl => declObj.GetInfoAsStructInfo().flatMap({ info => info.GetInheritedTypes() })
            case _ => declObj.GetInfoAsExtendInfo().flatMap({ info => info.GetInheritedTypes() })
        }
        let inheritedTypes = rawTypes ?? throw NoneValueException("Missing inherited types")
        // Check the entire cache entry before changing any existing syntax nodes.
        let loadedTypes = ArrayList<Type>()
        for (index in 0u32..inheritedTypes.size()) {
            let serializedIndex = inheritedTypes.GetUInt32(index)
            if (serializedIndex == 0u32) { continue }
            let loadedType = RequireWrappedType(LoadType(serializedIndex))
            if (isLoadCache && !Ty.IsTyCorrect(loadedType.GetTy())) { return }
            loadedTypes.add(loadedType)
        }
        let existing = inheritableDecl.inheritedTypes
        for ((index, loaded) in loadedTypes.enumerate()) {
            if (index < existing.size) {
                existing[index] = UpdateType(Some(existing[index]), loaded)
            } else {
                existing.add(loaded)
            }
        }
        while (existing.size > loadedTypes.size) { existing.remove(at: existing.size - 1) }
    }

    // ReferenceLoader.cpp:432-453 LoadGenericConstraintsRef.
    private func LoadGenericConstraintsRef(genericRef: Option<PackageFormat_Generic>, generic: Option<Generic>): Unit {
        let astGeneric = generic ?? return
        let rawGeneric = genericRef ?? (return)
        if (astGeneric.TestAttr(Attribute.INCRE_COMPILE)) { return }
        let constraints = rawGeneric.GetConstraints().getOrThrow()
        for (index in 0u32..constraints.size()) {
            let rawConstraint = PackageFormat_Constraint(constraints.data, constraints.GetOffset(index))
            let constraint = GenericConstraint()
            constraint.begin = LoadPos(rawConstraint.GetBegin().getOrThrow())
            constraint.end = LoadPos(rawConstraint.GetEnd().getOrThrow())
            constraint.refType = Wrap2RefType(LoadType(rawConstraint.GetType()))
            let upperBounds = rawConstraint.GetUppers().getOrThrow()
            for (upperIndex in 0u32..upperBounds.size()) {
                constraint.upperBounds.add(RequireWrappedType(LoadType(upperBounds.GetUInt32(upperIndex))))
            }
            constraint.isImplicitlyIntroduced = rawConstraint.GetIsImplicitlyIntroduced()
            astGeneric.genericConstraints.add(constraint)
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

    private func LoadFunctionRef(declObj: PackageFormat_Decl, decl: FuncDecl, ty: Ty): Unit {
        let body = decl.funcBody.getOrThrow()
        let signature = ty as FuncTy
        if (!decl.TestAttr(Attribute.CONSTRUCTOR) || body.body.isSome()) {
            let rawBody = declObj.GetInfoAsFuncInfo().flatMap({ info => info.GetFuncBody() }).getOrThrow()
            let result = RequireWrappedType(LoadType(rawBody.GetRetType()))
            let mode = ASTMode.FromWire(rawBody.GetRetMode())
            result.resolvedMode = if (mode == ASTMode.NOT) { signature?.retMode ?? ASTMode.NOT } else { mode }
            body.retType = Some(UpdateType(body.retType, result))
        }
        if (let Some(fty) <- signature && !body.paramLists.isEmpty()) {
            for ((i, param) in body.paramLists[0].params.enumerate() where i < fty.paramTys.size) {
                let mode = if (param.resolvedMode == ASTMode.NOT) { fty.ParamMode(i) } else { param.resolvedMode }
                if (mode == ASTMode.NOT) { continue }
                param.resolvedMode = mode
                if (param.typeNode.isNone()) {
                    param.typeNode = WrapType(param.GetTy() ?? fty.paramTys[i])
                }
                if (let Some(node) <- param.typeNode && node.resolvedMode == ASTMode.NOT) {
                    node.resolvedMode = mode
                }
            }
        }
        body.SetTy(ty)
        body.resolvedMode = decl.resolvedMode
    }

    // ReferenceLoader.cpp:471-500 LoadNominalDeclRef.
    private func LoadNominalDeclRef(declObj: PackageFormat_Decl, astDecl: Decl, ty: Ty): Unit {
        if (let Some(inheritableDecl) <- (astDecl as InheritableDecl)) {
            for (member in inheritableDecl.GetMemberDeclPtrs()) {
                SetMemberDeclReference(member, inheritableDecl)
            }
            if (!inheritableDecl.toBeCompiled) { LoadInheritedTypes(declObj, inheritableDecl) }
        } else if (let Some(funcDecl) <- (astDecl as FuncDecl)) {
            LoadFunctionRef(declObj, funcDecl, ty)
        }
        if (let Some(extendDecl) <- (astDecl as ExtendDecl)) {
            extendDecl.extendedType = Some(UpdateType(extendDecl.extendedType, RequireWrappedType(ty)))
        }
        if (astDecl.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
            astDecl.genericDecl = GetDeclFromIndex(declObj.GetGenericDecl())
        }
    }

    // ReferenceLoader.cpp:502-507 LoadTypeAliasDeclRef.
    private func LoadTypeAliasDeclRef(declObj: PackageFormat_Decl, typeAliasDecl: TypeAliasDecl): Unit {
        let info = declObj.GetInfoAsAliasInfo().getOrThrow()
        typeAliasDecl.typeNode = WrapType(LoadType(info.GetAliasedTy()))
    }

    // ReferenceLoader.cpp:509-521 LoadDeclDependencies.
    func LoadDeclDependencies(declObj: PackageFormat_Decl, astDecl: Decl): Unit {
        if (!deserializingCommon) { return }
        let rawDeps = declObj.GetDependencies() ?? (return)
        for (index in 0u32..rawDeps.size()) {
            let fullId = PackageFormat_FullId(rawDeps.data, rawDeps.GetOffset(index))
            astDecl.dependencies.add(GetDeclFromIndex(Some(fullId)))
        }
    }

    // ReferenceLoader.cpp:524-580 LoadDeclRefs.
    func LoadDeclRefs(declObj: PackageFormat_Decl, astDecl: Decl): Unit {
        // LoadType already maps missing incremental-cache entries to InvalidTy.
        let declTy = LoadType(declObj.GetType())
        astDecl.SetTy(declTy)
        if (isLoadCache && !Ty.IsTyCorrect(declTy)) { return }
        LoadGenericConstraintsRef(declObj.GetGeneric(), astDecl.GetGeneric())
        if (let Some(rawAnnotations) <- declObj.GetAnnotations()) {
            let reader = flat.getOrThrow()
            let nodes = astDecl.annotations.iterator()
            for (index in 0u32..rawAnnotations.size()) {
                let table = rawAnnotations.GetOffset(index)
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
            LoadNominalDeclRef(declObj, astDecl, declTy)
        } else if (kind == MF_DECL_KIND_TYPE_ALIAS_DECL) {
            LoadTypeAliasDeclRef(declObj, (astDecl as TypeAliasDecl).getOrThrow())
        } else if (kind == MF_DECL_KIND_VAR_WITH_PATTERN_DECL) {
            let rawPattern = declObj.GetInfoAsVarWithPatternInfo().flatMap({ info => info.GetIrrefutablePattern() })
            let pattern = (astDecl as VarWithPatternDecl).flatMap({ decl => decl.irrefutablePattern })
            LoadPatternRefs(rawPattern.getOrThrow(), pattern.getOrThrow())
        } else if (kind == MF_DECL_KIND_FUNC_PARAM || kind == MF_DECL_KIND_VAR_DECL ||
            kind == MF_DECL_KIND_PROP_DECL) {
            let varDecl = (astDecl as VarDeclAbstract).getOrThrow()
            if (varDecl.typeNode.isNone() &&
                (declTy.HasAliasTy() || declTy.IsFunc() || varDecl.resolvedMode != ASTMode.NOT)) {
                varDecl.typeNode = WrapType(declTy)
            }
            if (let Some(typeNode) <- varDecl.typeNode && varDecl.resolvedMode != ASTMode.NOT &&
                typeNode.resolvedMode == ASTMode.NOT) {
                typeNode.resolvedMode = varDecl.resolvedMode
            }
        }
    }

    private func LoadReferenceTypes(info: PackageFormat_ReferenceInfo, expr: NameReferenceExpr): Unit {
        let args = info.GetInstTys().getOrThrow()
        for (index in 0u32..args.size()) {
            expr.instTys.add(LoadType(args.GetUInt32(index)))
        }
        expr.matchedParentTy = Some(LoadType(info.GetMatchedParentTy()))
    }

    // ReferenceLoader.cpp:582-655 LoadExprRefs.
    func LoadExprRefs(exprObj: PackageFormat_Expr, expr: Expr): Unit {
        let ty = LoadType(exprObj.GetType())
        expr.SetTy(ty)
        expr.mapExpr = GetExprByIndex(exprObj.GetMapExpr())
        let kind = exprObj.GetKind()
        match {
            case kind == MF_EXPR_KIND_MEMBER_ACCESS || kind == MF_EXPR_KIND_REF_EXPR =>
                let info = exprObj.GetInfoAsReferenceInfo().getOrThrow()
                let target = GetDeclFromIndex(info.GetTarget())
                match (expr) {
                    case member: MemberAccess where kind == MF_EXPR_KIND_MEMBER_ACCESS =>
                        member.target = target
                        LoadReferenceTypes(info, member)
                    case ref: RefExpr where kind == MF_EXPR_KIND_REF_EXPR =>
                        ref.ref.target = target
                        LoadReferenceTypes(info, ref)
                    case _ => throw NoneValueException("Expected name reference")
                }
            case (kind == MF_EXPR_KIND_ARRAY_LIT || kind == MF_EXPR_KIND_ARRAY_EXPR) && ty.kind != TypeKind.TYPE_VARRAY =>
                let info = exprObj.GetInfoAsArrayInfo().getOrThrow()
                let initFunc = GetDeclFromIndex(info.GetInitFunc()).flatMap({ decl => decl as FuncDecl })
                match (expr) {
                    case literal: ArrayLit where kind == MF_EXPR_KIND_ARRAY_LIT =>
                        literal.initFunc = initFunc
                        CJC_ASSERT(initFunc.isSome())
                    case array: ArrayExpr where kind == MF_EXPR_KIND_ARRAY_EXPR => array.initFunc = initFunc
                    case _ => throw NoneValueException("Expected array expression")
                }
            case kind == MF_EXPR_KIND_LAMBDA_EXPR =>
                let body = (expr as LambdaExpr).flatMap({ lambda => lambda.funcBody }).getOrThrow()
                body.SetTy(ty)
            case kind == MF_EXPR_KIND_LIT_CONST_EXPR =>
                let literal = (expr as LitConstExpr).getOrThrow()
                if (ty.IsString()) { literal.ref = Wrap2RefType(ty) }
                InitializeLitConstValue(literal)
            case kind == MF_EXPR_KIND_JUMP_EXPR =>
                let jump = (expr as JumpExpr).getOrThrow()
                jump.refLoop = jump.mapExpr
                jump.mapExpr = None
            case kind == MF_EXPR_KIND_CALL_EXPR => LoadCallRefs(exprObj, (expr as CallExpr).getOrThrow())
            case kind == MF_EXPR_KIND_TRY_EXPR => LoadTryRefs(exprObj, (expr as TryExpr).getOrThrow())
            case kind == MF_EXPR_KIND_MATCH_EXPR => LoadMatchRefs(exprObj, (expr as MatchExpr).getOrThrow())
            case kind == MF_EXPR_KIND_FOR_IN_EXPR =>
                let raw = exprObj.GetInfoAsForInInfo().flatMap({ info => info.GetPattern() })
                let pattern = (expr as ForInExpr).flatMap({ loop => loop.pattern })
                LoadPatternRefs(raw.getOrThrow(), pattern.getOrThrow())
            case kind == MF_EXPR_KIND_LET_PATTERN_DESTRUCTOR =>
                LoadLetPatternRefs(exprObj, (expr as LetPatternDestructor).getOrThrow())
            case _ => ()
        }
    }

    // ReferenceLoader.cpp:661-712 LoadSubNodeRefs.
    private func LoadCallRefs(obj: PackageFormat_Expr, call: CallExpr): Unit {
        let operands = obj.GetOperands().getOrThrow()
        CJC_ASSERT(operands.size() - 1u32 == UInt32(call.args.size))
        // Operand zero is the callee.
        for (index in 1u32..operands.size()) {
            let exprIndex = operands.GetUInt32(index)
            CJC_ASSERT(exprIndex != 0u32)
            let arg = call.args[Int64(index - 1u32)]
            let ty = LoadType(GetFormatExprByIndex(exprIndex).GetType())
            arg.SetTy(ty)
            if (arg.TestAttr(Attribute.HAS_INITIAL)) { arg.expr.getOrThrow().SetTy(ty) }
        }
    }

    private func LoadTryRefs(obj: PackageFormat_Expr, expr: TryExpr): Unit {
        let info = obj.GetInfoAsTryInfo().getOrThrow()
        let patterns = info.GetPatterns().getOrThrow()
        CJC_ASSERT(Int64(patterns.size()) == expr.catchPatterns.size)
        LoadPatternList(patterns, expr.catchPatterns)
        if (let Some(rawPatterns) <- info.GetHandlerPatterns()) {
            for ((i, handler) in expr.handlers.enumerate()) {
                if (UInt32(i) >= rawPatterns.size()) { break }
                if (let Some(pattern) <- handler.commandPattern) {
                    LoadPatternRefs(PatternAt(rawPatterns, UInt32(i)), pattern)
                }
            }
        }
        if (let Some(results) <- info.GetHandlerResultTys()) {
            for ((i, handler) in expr.handlers.enumerate()) {
                if (UInt32(i) >= results.size()) { break }
                let index = results.GetUInt32(UInt32(i))
                if (index != 0u32) { handler.commandResultTy = Some(LoadType(index)) }
            }
        }
    }

    private func LoadMatchRefs(obj: PackageFormat_Expr, expr: MatchExpr): Unit {
        let operands = obj.GetOperands().getOrThrow()
        if (expr.matchMode) {
            CJC_ASSERT(operands.size() - 1u32 == UInt32(expr.matchCases.size))
            for (index in 1u32..operands.size()) {
                LoadMatchCaseRef(operands.GetUInt32(index), expr.matchCases[Int64(index - 1u32)],
                    expr.selector.getOrThrow())
            }
        } else {
            for (index in 0u32..operands.size()) {
                let rawCase = GetFormatExprByIndex(operands.GetUInt32(index))
                expr.matchCaseOthers[Int64(index)].SetTy(LoadType(rawCase.GetType()))
            }
        }
    }

    // ReferenceLoader.cpp:714-728 LoadSubNodeRefs2.
    private func LoadLetPatternRefs(obj: PackageFormat_Expr, expr: LetPatternDestructor): Unit {
        let patterns = obj.GetInfoAsLetPatternDestructorInfo().flatMap({ info => info.GetPatterns() })
        LoadPatternList(patterns.getOrThrow(), expr.patterns)
        let operands = obj.GetOperands().getOrThrow()
        let initializer = GetFormatExprByIndex(operands.GetUInt32(0u32))
        expr.initializer.getOrThrow().SetTy(LoadType(initializer.GetType()))
    }

    // ReferenceLoader.cpp:730-743 LoadMatchCaseRef.
    private func LoadMatchCaseRef(index: UInt32, matchCase: MatchCase, selector: Expr): Unit {
        let obj = GetFormatExprByIndex(index)
        matchCase.SetTy(LoadType(obj.GetType()))
        let patterns = obj.GetInfoAsMatchCaseInfo().flatMap({ info => info.GetPatterns() }).getOrThrow()
        CJC_ASSERT(Int64(patterns.size()) == matchCase.patterns.size)
        for (i in 0u32..patterns.size()) {
            let pattern = matchCase.patterns[Int64(i)]
            LoadPatternRefs(PatternAt(patterns, i), pattern)
            pattern.ctxExpr = Some(selector)
        }
    }

    private func PatternAt(raw: Vector<Offset<Any>>, index: UInt32): PackageFormat_Pattern {
        PackageFormat_Pattern(raw.data, raw.GetOffset(index))
    }

    private func LoadPatternList(raw: Vector<Offset<Any>>, patterns: ArrayList<Pattern>): Unit {
        for (i in 0u32..raw.size()) {
            LoadPatternRefs(PatternAt(raw, i), patterns[Int64(i)])
        }
    }

    private func LoadHandlerPattern(obj: PackageFormat_Pattern, types: Vector<UInt32>,
        child: Option<Pattern>, alternatives: ArrayList<Type>): Unit {
        LoadPatternRefs(PatternAt(obj.GetPatterns().getOrThrow(), 0u32), child.getOrThrow())
        alternatives.clear()
        // The first entry is the pattern's own type.
        for (index in 1u32..types.size()) {
            let node = RequireWrappedType(LoadType(types.GetUInt32(index)))
            node.resolvedMode = ASTMode.FromWire(obj.GetTypeMode(index))
            alternatives.add(node)
        }
    }

    // ReferenceLoader.cpp:745-785 LoadPatternRefs.
    private func LoadPatternRefs(obj: PackageFormat_Pattern, pattern: Pattern): Unit {
        let types = obj.GetTypes().getOrThrow()
        CJC_ASSERT(types.size() >= 1u32)
        let ty = LoadType(types.GetUInt32(0u32))
        pattern.SetTy(ty)
        pattern.resolvedMode = ASTMode.FromWire(obj.GetTypeMode(0u32))
        let kind = obj.GetKind()
        match {
            case kind == MF_PATTERN_KIND_TUPLE_PATTERN =>
                LoadPatternList(obj.GetPatterns().getOrThrow(), (pattern as TuplePattern).getOrThrow().patterns)
            case kind == MF_PATTERN_KIND_ENUM_PATTERN =>
                LoadPatternList(obj.GetPatterns().getOrThrow(), (pattern as EnumPattern).getOrThrow().patterns)
            case kind == MF_PATTERN_KIND_TYPE_PATTERN =>
                let typed = (pattern as TypePattern).getOrThrow()
                LoadPatternRefs(PatternAt(obj.GetPatterns().getOrThrow(), 0u32), typed.pattern.getOrThrow())
                let node = RequireWrappedType(ty)
                node.resolvedMode = pattern.resolvedMode
                typed.typeNode = Some(node)
            case kind == MF_PATTERN_KIND_EXCEPT_TYPE_PATTERN =>
                let handler = (pattern as ExceptTypePattern).getOrThrow()
                LoadHandlerPattern(obj, types, handler.pattern, handler.types)
            case kind == MF_PATTERN_KIND_COMMAND_TYPE_PATTERN =>
                let handler = (pattern as CommandTypePattern).getOrThrow()
                LoadHandlerPattern(obj, types, handler.pattern, handler.types)
            case _ => ()
        }
    }
}
