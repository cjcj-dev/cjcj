package cjcj::modules

import cjcj::ast.*
import cjcj::option.GlobalOptions
import cjcj::utils.{CFUNC_NAME, CORE_PACKAGE_NAME, CPOINTER_NAME, CSTRING_NAME, CTYPE_NAME, RAW_ARRAY_NAME, VARRAY_NAME}
import std.collection.*

private func markFreestandingDecl(decl: Decl, file: File, exportId: String, mangledName: String,
    isPublic!: Bool = true, isGlobal!: Bool = true): Unit {
    decl.curFile = Some(file)
    decl.begin = file.begin
    decl.end = file.begin
    decl.fullPackageName = CORE_PACKAGE_NAME
    decl.moduleName = "std"
    decl.exportId = exportId
    decl.mangledName = mangledName
    decl.rawMangleName = mangledName
    decl.toBeCompiled = false
    decl.EnableAttr(Attribute.IMPORTED)
    decl.EnableAttr(Attribute.COMPILER_ADD)
    if (isPublic) {
        decl.EnableAttr(Attribute.PUBLIC)
    }
    if (isGlobal) {
        decl.EnableAttr(Attribute.GLOBAL)
    }
}

private func wrapPrimitiveTypeNode(ty: PrimitiveTy): PrimitiveType {
    let node = PrimitiveType()
    node.str = ty.String()
    node.SetTy(ty)
    node.EnableAttr(Attribute.IMPORTED)
    node.EnableAttr(Attribute.COMPILER_ADD)
    node.EnableAttr(Attribute.IS_CHECK_VISITED)
    return node
}

private func wrapRefTypeNode(name: String, ty: Ty, target: Option<Decl>, typeArgs!: Array<Type> = []): RefType {
    let node = RefType()
    node.ref.identifier = SrcIdentifier(name)
    node.ref.target = target
    for (arg in typeArgs) {
        node.typeArguments.add(arg)
    }
    node.SetTy(ty)
    node.EnableAttr(Attribute.IMPORTED)
    node.EnableAttr(Attribute.COMPILER_ADD)
    node.EnableAttr(Attribute.IS_CHECK_VISITED)
    return node
}

private func attachSingleGenericParam(typeManager: CjoTypeManager, owner: Decl, paramName: String,
    upperBoundDecl: Option<InterfaceDecl>, upperBoundTy: Option<Ty>): (Generic, GenericParamDecl, GenericsTy) {
    let generic = Generic()
    let gpd = GenericParamDecl()
    gpd.identifier = SrcIdentifier(paramName)
    gpd.outerDecl = Some(owner)
    gpd.fullPackageName = CORE_PACKAGE_NAME
    gpd.moduleName = "std"
    let ownerKey = if (!owner.mangledName.isEmpty()) { owner.mangledName } else { owner.identifier.Val() }
    gpd.mangledName = ownerKey + ".G0." + paramName
    gpd.rawMangleName = gpd.mangledName
    gpd.exportId = gpd.mangledName
    gpd.EnableAttr(Attribute.IMPORTED)
    gpd.EnableAttr(Attribute.COMPILER_ADD)
    let genTy = typeManager.GetGenericsTy(gpd)
    gpd.SetTy(genTy)
    generic.typeParameters.add(gpd)

    let storedBounds = HashSet<Ptr<Ty>>()
    if (let Some(ubTy) <- upperBoundTy) {
        genTy.upperBounds.add(ubTy)
        storedBounds.add(Ptr<Ty>(ubTy))
        let constraint = GenericConstraint()
        constraint.refType = Some(wrapRefTypeNode(paramName, genTy, Some(gpd)))
        let ubTarget: Option<Decl> = match (upperBoundDecl) {
            case Some(d) => Some(d)
            case None => None
        }
        constraint.upperBounds.add(wrapRefTypeNode(CTYPE_NAME, ubTy, ubTarget))
        generic.genericConstraints.add(constraint)
    }
    generic.assumptionCollection[Ptr<GenericsTy>(genTy)] = storedBounds
    owner.EnableAttr(Attribute.GENERIC)
    return (generic, gpd, genTy)
}

private func hasNamedDeclInPackage(pkg: Package, name: String): Bool {
    for (file in pkg.files) {
        for (decl in file.decls) {
            if (decl.identifier.Val() == name) {
                return true
            }
        }
    }
    return false
}

private func hasBuiltInDeclInPackage(pkg: Package, kind: BuiltInType): Bool {
    for (file in pkg.files) {
        for (decl in file.decls) {
            if (let Some(bid) <- (decl as BuiltInDecl)) {
                if (bid.IsType(kind)) {
                    return true
                }
            }
        }
    }
    return false
}

private func hasCPointerExtendInPackage(pkg: Package): Bool {
    for (file in pkg.files) {
        for (decl in file.decls) {
            if (let Some(ext) <- (decl as ExtendDecl)) {
                if (let Some(ty) <- ext.GetTy()) {
                    if (ty.IsPointer()) {
                        return true
                    }
                }
            }
        }
    }
    return false
}

private func hasCStringExtendInPackage(pkg: Package): Bool {
    for (file in pkg.files) {
        for (decl in file.decls) {
            if (let Some(ext) <- (decl as ExtendDecl)) {
                if (let Some(ty) <- ext.GetTy()) {
                    if (ty.IsCString()) {
                        return true
                    }
                }
            }
        }
    }
    return false
}

private func registerFreestandingExport(exportMap: HashMap<String, Decl>, decl: Decl): Unit {
    if (decl.astKind == ASTKind.EXTEND_DECL) {
        return
    }
    let key = if (decl.exportId.isEmpty()) { decl.identifier.Val() } else { decl.exportId }
    if (!exportMap.contains(key)) {
        exportMap[key] = decl
    }
}

private func createFreestandingParam(file: File, name: String, paramTy: Ty, paramTypeNode: Type): FuncParam {
    let param = FuncParam()
    param.identifier = SrcIdentifier(name)
    markFreestandingDecl(param, file, "", "", isPublic: false, isGlobal: false)
    param.typeNode = Some(paramTypeNode)
    param.SetTy(paramTy)
    return param
}

private func createFreestandingExtendMethod(typeManager: CjoTypeManager, file: File, parent: ExtendDecl,
    parentTargetDecl: Decl, name: String, exportId: String, mangledName: String,
    params: Array<(String, Ty, Type)>, retTy: Ty, retTypeNode: Type,
    isUnsafe!: Bool = false, opKind!: TokenKind = TokenKind.ILLEGAL): FuncDecl {
    let fn = FuncDecl()
    fn.identifier = SrcIdentifier(name)
    markFreestandingDecl(fn, file, exportId, mangledName, isPublic: true, isGlobal: false)
    fn.EnableAttr(Attribute.INTRINSIC)
    fn.EnableAttr(Attribute.IN_EXTEND)
    if (isUnsafe) {
        fn.EnableAttr(Attribute.UNSAFE)
    }
    if (opKind != TokenKind.ILLEGAL) {
        fn.EnableAttr(Attribute.OPERATOR)
        fn.op = opKind
    }
    fn.outerDecl = Some(parent)
    fn.scopeLevel = 2u32

    let paramList = FuncParamList()
    let paramTys = ArrayList<Ty>()
    for ((pName, pTy, pNode) in params) {
        let fp = createFreestandingParam(file, pName, pTy, pNode)
        fp.outerDecl = Some(fn)
        paramList.params.add(fp)
        paramTys.add(pTy)
    }
    let funcTy = typeManager.GetFunctionTy(paramTys.toArray(), retTy, cfg: FuncTyConfig())
    let body = FuncBody()
    body.paramLists.add(paramList)
    body.retType = Some(retTypeNode)
    body.funcDecl = Some(fn)
    body.SetTy(funcTy)
    if (let Some(classLike) <- (parentTargetDecl as ClassLikeDecl)) {
        body.parentClassLike = Some(classLike)
    }
    fn.funcBody = Some(body)
    fn.SetTy(funcTy)
    parent.members.add(fn)
    return fn
}

private func populateMissingFreestandingCoreDecls(typeManager: CjoTypeManager, pkg: Package,
    exportMap: HashMap<String, Decl>): Unit {
    if (pkg.files.isEmpty()) {
        let file = CreateFile("freestanding_core.cj")
        file.curPackage = Some(pkg)
        pkg.files.add(file)
    }
    let file = pkg.files[0]

    // 1. sealed interface CType {}
    var ctypeDeclOpt: Option<InterfaceDecl> = None
    for (f in pkg.files) {
        for (d in f.decls) {
            if (d.identifier.Val() == CTYPE_NAME && (d as InterfaceDecl).isSome()) {
                ctypeDeclOpt = d as InterfaceDecl
                break
            }
        }
    }
    let ctypeDecl: InterfaceDecl = if (let Some(existing) <- ctypeDeclOpt) {
        existing
    } else {
        let decl = InterfaceDecl()
        decl.identifier = SrcIdentifier(CTYPE_NAME)
        decl.body = InterfaceBody()
        markFreestandingDecl(decl, file, CTYPE_NAME, "_CNat5CTypeE")
        decl.EnableAttr(Attribute.SEALED)
        decl.EnableAttr(Attribute.ABSTRACT)
        decl.SetTy(typeManager.GetInterfaceTy(decl, Array<Ty>()))
        file.decls.add(decl)
        registerFreestandingExport(exportMap, decl)
        decl
    }
    let ctypeTy = ctypeDecl.GetTy() ?? typeManager.GetInterfaceTy(ctypeDecl, Array<Ty>())

    // 2. BuiltInDecls: CPointer<T>, VArray<T>, CFunc<T>, CString, RawArray<T>
    var cpointerDeclOpt: Option<BuiltInDecl> = None
    for (f in pkg.files) {
        for (d in f.decls) {
            if (let Some(bid) <- (d as BuiltInDecl)) {
                if (bid.IsType(BuiltInType.POINTER)) {
                    cpointerDeclOpt = Some(bid)
                    break
                }
            }
        }
    }
    let cpointerDecl: BuiltInDecl = if (let Some(existing) <- cpointerDeclOpt) {
        existing
    } else {
        let decl = BuiltInDecl(BuiltInType.POINTER)
        decl.identifier = SrcIdentifier(CPOINTER_NAME)
        markFreestandingDecl(decl, file, CPOINTER_NAME, "_CNat8CPointerE")
        let (generic, _, genTy) = attachSingleGenericParam(
            typeManager, decl, "T", Some(ctypeDecl), Some(ctypeTy))
        decl.generic = Some(generic)
        decl.SetTy(typeManager.GetPointerTy(genTy))
        file.decls.add(decl)
        registerFreestandingExport(exportMap, decl)
        decl
    }

    if (!hasBuiltInDeclInPackage(pkg, BuiltInType.VARRAY)) {
        let decl = BuiltInDecl(BuiltInType.VARRAY)
        decl.identifier = SrcIdentifier(VARRAY_NAME)
        markFreestandingDecl(decl, file, VARRAY_NAME, "_CNat6VArrayE")
        let (generic, _, genTy) = attachSingleGenericParam(typeManager, decl, "T", None, None)
        decl.generic = Some(generic)
        decl.SetTy(typeManager.GetVArrayTy(genTy, 0))
        file.decls.add(decl)
        registerFreestandingExport(exportMap, decl)
    }

    if (!hasBuiltInDeclInPackage(pkg, BuiltInType.CFUNC)) {
        let decl = BuiltInDecl(BuiltInType.CFUNC)
        decl.identifier = SrcIdentifier(CFUNC_NAME)
        markFreestandingDecl(decl, file, CFUNC_NAME, "_CNat5CFuncE")
        let (generic, _, _) = attachSingleGenericParam(typeManager, decl, "T", None, None)
        decl.generic = Some(generic)
        let cfg = FuncTyConfig()
        cfg.isC = true
        decl.SetTy(typeManager.GetFunctionTy(Array<Ty>(), typeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT), cfg: cfg))
        file.decls.add(decl)
        registerFreestandingExport(exportMap, decl)
    }

    var cstringDeclOpt: Option<BuiltInDecl> = None
    for (f in pkg.files) {
        for (d in f.decls) {
            if (let Some(bid) <- (d as BuiltInDecl)) {
                if (bid.IsType(BuiltInType.CSTRING)) {
                    cstringDeclOpt = Some(bid)
                    break
                }
            }
        }
    }
    let cstringDecl: BuiltInDecl = if (let Some(existing) <- cstringDeclOpt) {
        existing
    } else {
        let decl = BuiltInDecl(BuiltInType.CSTRING)
        decl.identifier = SrcIdentifier(CSTRING_NAME)
        markFreestandingDecl(decl, file, CSTRING_NAME, "_CNat7CStringE")
        decl.SetTy(typeManager.GetCStringTy())
        file.decls.add(decl)
        registerFreestandingExport(exportMap, decl)
        decl
    }

    if (!hasBuiltInDeclInPackage(pkg, BuiltInType.ARRAY)) {
        let decl = BuiltInDecl(BuiltInType.ARRAY)
        decl.identifier = SrcIdentifier(RAW_ARRAY_NAME)
        markFreestandingDecl(decl, file, RAW_ARRAY_NAME, "_CNat8RawArrayE", isPublic: false)
        let (generic, _, genTy) = attachSingleGenericParam(typeManager, decl, "T", None, None)
        decl.generic = Some(generic)
        decl.SetTy(typeManager.GetArrayTy(genTy, 1u64))
        file.decls.add(decl)
        registerFreestandingExport(exportMap, decl)
    }

    // 3. Standard primitive aliases: Byte = UInt8, Int = Int64, UInt = UInt64
    let aliases: Array<(String, TypeKind, String)> = [
        ("Byte", TypeKind.TYPE_UINT8, "_CNat4ByteE"),
        ("Int", TypeKind.TYPE_INT64, "_CNat3IntE"),
        ("UInt", TypeKind.TYPE_UINT64, "_CNat4UIntE")
    ]
    for ((aliasName, targetKind, mangle) in aliases) {
        if (!hasNamedDeclInPackage(pkg, aliasName)) {
            let aliasDecl = TypeAliasDecl()
            aliasDecl.identifier = SrcIdentifier(aliasName)
            markFreestandingDecl(aliasDecl, file, aliasName, mangle)
            let targetTy = typeManager.GetPrimitiveTy(targetKind)
            aliasDecl.typeNode = Some(wrapPrimitiveTypeNode(targetTy))
            aliasDecl.SetTy(typeManager.GetTypeAliasTy(aliasDecl, Array<Ty>()))
            file.decls.add(aliasDecl)
            registerFreestandingExport(exportMap, aliasDecl)
        }
    }

    // 4. Freestanding builtin generic intrinsics: sizeOf<T>(), alignOf<T>(), zeroValue<T>()
    let uintNativeTy = typeManager.GetPrimitiveTy(TypeKind.TYPE_UINT_NATIVE)
    let int64Ty = typeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
    let boolTy = typeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
    let unitTy = typeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
    let uint8Ty = typeManager.GetPrimitiveTy(TypeKind.TYPE_UINT8)

    for ((fnName, mangle) in [("sizeOf", "_CNat6sizeOfIG_Hv"), ("alignOf", "_CNat7alignOfIG_Hv")]) {
        if (!hasNamedDeclInPackage(pkg, fnName)) {
            let fn = FuncDecl()
            fn.identifier = SrcIdentifier(fnName)
            markFreestandingDecl(fn, file, fnName, mangle)
            fn.EnableAttr(Attribute.INTRINSIC)
            let (generic, _, _) = attachSingleGenericParam(
                typeManager, fn, "T", Some(ctypeDecl), Some(ctypeTy))
            let funcTy = typeManager.GetFunctionTy(Array<Ty>(), uintNativeTy, cfg: FuncTyConfig())
            let body = FuncBody()
            body.paramLists.add(FuncParamList())
            body.retType = Some(wrapPrimitiveTypeNode(uintNativeTy))
            body.generic = Some(generic)
            body.funcDecl = Some(fn)
            body.SetTy(funcTy)
            fn.funcBody = Some(body)
            fn.SetTy(funcTy)
            file.decls.add(fn)
            registerFreestandingExport(exportMap, fn)
        }
    }

    if (!hasNamedDeclInPackage(pkg, "zeroValue")) {
        let fn = FuncDecl()
        fn.identifier = SrcIdentifier("zeroValue")
        markFreestandingDecl(fn, file, "zeroValue", "_CNat9zeroValueIG_Hv")
        fn.EnableAttr(Attribute.INTRINSIC)
        fn.EnableAttr(Attribute.UNSAFE)
        let (generic, gpd, genTy) = attachSingleGenericParam(typeManager, fn, "T", None, None)
        let funcTy = typeManager.GetFunctionTy(Array<Ty>(), genTy, cfg: FuncTyConfig())
        let body = FuncBody()
        body.paramLists.add(FuncParamList())
        body.retType = Some(wrapRefTypeNode("T", genTy, Some(gpd)))
        body.generic = Some(generic)
        body.funcDecl = Some(fn)
        body.SetTy(funcTy)
        fn.funcBody = Some(body)
        fn.SetTy(funcTy)
        file.decls.add(fn)
        registerFreestandingExport(exportMap, fn)
    }

    // 5. extend<T> CPointer<T> with zero-runtime @Intrinsic member methods
    if (!hasCPointerExtendInPackage(pkg)) {
        let ext = ExtendDecl()
        ext.bodyScope = Some(DummyBody())
        markFreestandingDecl(ext, file, "", "_CNat8CPointerIG_E", isPublic: false)
        let (generic, gpd, genTy) = attachSingleGenericParam(typeManager, ext, "T", None, None)
        ext.generic = Some(generic)
        let ptrTy = typeManager.GetPointerTy(genTy)
        ext.SetTy(ptrTy)
        let tNodeForExt = wrapRefTypeNode("T", genTy, Some(gpd))
        ext.extendedType = Some(wrapRefTypeNode(CPOINTER_NAME, ptrTy, Some(cpointerDecl), typeArgs: [tNodeForExt]))

        let makePtrTypeNode = { =>
            wrapRefTypeNode(CPOINTER_NAME, ptrTy, Some(cpointerDecl),
                typeArgs: [wrapRefTypeNode("T", genTy, Some(gpd))])
        }
        let makeTTypeNode = { => wrapRefTypeNode("T", genTy, Some(gpd)) }

        let _ = createFreestandingExtendMethod(typeManager, file, ext, cpointerDecl,
            "isNull", "_CNatXPG_6isNullHv", "_CNatXPG_6isNullHv",
            [], boolTy, wrapPrimitiveTypeNode(boolTy))
        let _ = createFreestandingExtendMethod(typeManager, file, ext, cpointerDecl,
            "isNotNull", "_CNatXPG_9isNotNullHv", "_CNatXPG_9isNotNullHv",
            [], boolTy, wrapPrimitiveTypeNode(boolTy))
        let _ = createFreestandingExtendMethod(typeManager, file, ext, cpointerDecl,
            "toUIntNative", "_CNatXPG_12toUIntNativeHv", "_CNatXPG_12toUIntNativeHv",
            [], uintNativeTy, wrapPrimitiveTypeNode(uintNativeTy))
        let _ = createFreestandingExtendMethod(typeManager, file, ext, cpointerDecl,
            "read", "_CNatXPG_4readHv", "_CNatXPG_4readHv",
            [], genTy, makeTTypeNode(), isUnsafe: true)
        let _ = createFreestandingExtendMethod(typeManager, file, ext, cpointerDecl,
            "read", "_CNatXPG_4readHl", "_CNatXPG_4readHl",
            [("idx", int64Ty, wrapPrimitiveTypeNode(int64Ty))], genTy, makeTTypeNode(), isUnsafe: true)
        let _ = createFreestandingExtendMethod(typeManager, file, ext, cpointerDecl,
            "write", "_CNatXPG_5writeHG_", "_CNatXPG_5writeHG_",
            [("value", genTy, makeTTypeNode())], unitTy, wrapPrimitiveTypeNode(unitTy), isUnsafe: true)
        let _ = createFreestandingExtendMethod(typeManager, file, ext, cpointerDecl,
            "write", "_CNatXPG_5writeHlG_", "_CNatXPG_5writeHlG_",
            [("idx", int64Ty, wrapPrimitiveTypeNode(int64Ty)), ("value", genTy, makeTTypeNode())],
            unitTy, wrapPrimitiveTypeNode(unitTy), isUnsafe: true)
        let _ = createFreestandingExtendMethod(typeManager, file, ext, cpointerDecl,
            "+", "_CNatXPG_plHl", "_CNatXPG_plHl",
            [("offset", int64Ty, wrapPrimitiveTypeNode(int64Ty))], ptrTy, makePtrTypeNode(),
            isUnsafe: true, opKind: TokenKind.ADD)
        let _ = createFreestandingExtendMethod(typeManager, file, ext, cpointerDecl,
            "-", "_CNatXPG_miHl", "_CNatXPG_miHl",
            [("offset", int64Ty, wrapPrimitiveTypeNode(int64Ty))], ptrTy, makePtrTypeNode(),
            isUnsafe: true, opKind: TokenKind.SUB)

        file.decls.add(ext)
    }

    // 6. extend CString { getChars(), isNull(), isNotNull() }
    if (!hasCStringExtendInPackage(pkg)) {
        let ext = ExtendDecl()
        ext.bodyScope = Some(DummyBody())
        markFreestandingDecl(ext, file, "", "_CNat7CStringE", isPublic: false)
        let cstrTy = typeManager.GetCStringTy()
        ext.SetTy(cstrTy)
        ext.extendedType = Some(wrapRefTypeNode(CSTRING_NAME, cstrTy, Some(cstringDecl)))
        let u8PtrTy = typeManager.GetPointerTy(uint8Ty)
        let u8PtrNode = wrapRefTypeNode(CPOINTER_NAME, u8PtrTy, Some(cpointerDecl),
            typeArgs: [wrapPrimitiveTypeNode(uint8Ty)])
        let _ = createFreestandingExtendMethod(typeManager, file, ext, cstringDecl,
            "getChars", "_CNatXk8getCharsHv", "_CNatXk8getCharsHv",
            [], u8PtrTy, u8PtrNode)
        let _ = createFreestandingExtendMethod(typeManager, file, ext, cstringDecl,
            "isNull", "_CNatXk6isNullHv", "_CNatXk6isNullHv",
            [], boolTy, wrapPrimitiveTypeNode(boolTy))
        let _ = createFreestandingExtendMethod(typeManager, file, ext, cstringDecl,
            "isNotNull", "_CNatXk9isNotNullHv", "_CNatXk9isNotNullHv",
            [], boolTy, wrapPrimitiveTypeNode(boolTy))
        file.decls.add(ext)
    }

    // Register all extend members (e.g. CPointer<T>.read/write/toUIntNative/+/- and CString.*)
    // and generic parameters into exportMap so cross-package .cjo deserialization (such as
    // @Frozen function bodies in -O2 builds) resolves FullId(std.core, exportId) targets
    // instead of leaving intrinsic call bases with target = None.
    for (f in pkg.files) {
        for (d in f.decls) {
            if (let Some(generic) <- d.generic) {
                for (gpd in generic.typeParameters) {
                    if (!gpd.exportId.isEmpty()) {
                        registerFreestandingExport(exportMap, gpd)
                    }
                }
            }
            if (let Some(fn) <- (d as FuncDecl)) {
                if (let Some(body) <- fn.funcBody) {
                    if (let Some(generic) <- body.generic) {
                        for (gpd in generic.typeParameters) {
                            if (!gpd.exportId.isEmpty()) {
                                registerFreestandingExport(exportMap, gpd)
                            }
                        }
                    }
                }
            }
            if (let Some(ext) <- (d as ExtendDecl)) {
                for (member in ext.members) {
                    registerFreestandingExport(exportMap, member)
                }
            }
        }
    }
}

extend ImportManager {
    func PrepareFreestandingCorePackage(opts: GlobalOptions, pkgs: ArrayList<Package>): Unit {
        if (!opts.freestanding) {
            return
        }
        for (pkg in pkgs) {
            if (pkg.fullPackageName == CORE_PACKAGE_NAME) {
                return
            }
        }
        if (!FindCjoPath(CORE_PACKAGE_NAME).isEmpty()) {
            return
        }
        let corePkg = CreatePackage(CORE_PACKAGE_NAME)
        corePkg.EnableAttr(Attribute.IMPORTED)
        corePkg.EnableAttr(Attribute.TOOL_ADD)
        let exportMap = HashMap<String, Decl>()
        populateMissingFreestandingCoreDecls(typeManager, corePkg, exportMap)
        exportIdDeclMaps[CORE_PACKAGE_NAME] = exportMap
        let _ = CJO_EXPORT_EPOCH.fetchAdd(1)
        AddImportedPackageIfMissing(corePkg)
    }

    func SupplementFreestandingCorePackageIfNeeded(opts: GlobalOptions): Unit {
        if (!opts.freestanding) {
            return
        }
        if (let Some(corePkg) <- GetPackage(CORE_PACKAGE_NAME)) {
            if (!corePkg.TestAttr(Attribute.IMPORTED)) {
                return
            }
            let exportMap = if (let Some(existing) <- exportIdDeclMaps.get(CORE_PACKAGE_NAME)) {
                existing
            } else {
                let created = HashMap<String, Decl>()
                exportIdDeclMaps[CORE_PACKAGE_NAME] = created
                created
            }
            populateMissingFreestandingCoreDecls(typeManager, corePkg, exportMap)
            let _ = CJO_EXPORT_EPOCH.fetchAdd(1)
            RebuildSourcePackageDeclMap(CORE_PACKAGE_NAME)
        }
    }
}
