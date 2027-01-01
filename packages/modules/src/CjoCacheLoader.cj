package cjcj::modules

import cjcj::ast.*
import cjcj::flatbuffers.Vector
import cjcj::utils.{CJC_ASSERT, IncrementalCompilationLogger}
import cjcj::ast.AnnotationKind as AstAnnotationKind
import std.collection.*

private func HasLocalConstDecl(decl: Decl): Bool {
    let root: Node = if ((let Some(fn) <- (decl as FuncDecl)) && fn.outerDecl.isNone() &&
        !fn.TestAttr(Attribute.GENERIC)) {
        fn.funcBody ?? return false
    } else if (let Some(field) <- (decl as VarDeclAbstract)) {
        field.initializer ?? return false
    } else { return false }
    let found = [false]
    Walker(root, visitPre: { node: Node =>
        if ((let Some(local) <- (node as Decl)) && (local is VarDeclAbstract || local is FuncDecl) && local.IsConst()) {
            found[0] = true
        }
        return if (found[0]) { VisitAction.SKIP_CHILDREN } else { VisitAction.WALK_CHILDREN }
    }).Walk()
    return found[0]
}

// IncrementalLoader.cpp:29-34 IsChangedDeclMayOmitType.
private func IsChangedDeclMayOmitType(decl: Decl): Bool {
    return decl.toBeCompiled && !decl.TestAttr(Attribute.CONSTRUCTOR) &&
        (decl.astKind == ASTKind.FUNC_DECL || decl.astKind == ASTKind.VAR_DECL ||
        decl.TestAttr(Attribute.GENERIC))
}

// IncrementalLoader.cpp:36-39 DoNotLoadCache.
private func DoNotLoadCache(decl: Decl): Bool {
    return decl.astKind == ASTKind.PRIMARY_CTOR_DECL || decl.astKind == ASTKind.TYPE_ALIAS_DECL ||
        decl.astKind == ASTKind.FUNC_PARAM
}

// IncrementalLoader.cpp:139-145 CollectRemovedDecl.
private func CollectRemovedDecl(mangledName: String, needRemoved: HashSet<String>): Unit {
    needRemoved.add(mangledName)
    if (IncrementalCompilationLogger.GetInstance().IsEnable()) {
        IncrementalCompilationLogger.GetInstance().LogLn(
            "[CollectRemovedDecl] removed mangled: " + mangledName)
    }
}

extend CjoSignatureMaterializer {
    // IncrementalLoader.cpp:49-98 LoadCachedTypeForDecl.
    private func LoadCachedTypeForDecl(decl: PackageFormat_Decl, astDecl: Decl): Unit {
        astDecl.exportId = decl.GetExportId().getOrThrow().str()
        astDecl.mangledName = decl.GetMangledName().getOrThrow().str()
        AddDeclToImportedPackage(astDecl)
        if (let Some(funcDecl) <- (astDecl as FuncDecl)) {
            if (let Some(funcBody) <- funcDecl.funcBody) {
                if (!funcBody.paramLists.isEmpty()) {
                    let info = decl.GetInfoAsFuncInfo().getOrThrow()
                    let rawParamLists = info.GetFuncBody().getOrThrow().GetParamLists().getOrThrow()
                    let paramList = PackageFormat_FuncParamList(data.getOrThrow(),
                        rawParamLists.GetOffset(0u32))
                    let params = paramList.GetParams().getOrThrow()
                    let length = params.size()
                    CJC_ASSERT(UInt32(funcBody.paramLists[0].params.size) == length)
                    var offset: UInt32 = 0u32
                    while (offset < length) {
                        let index = params.GetUInt32(offset)
                        if (!allLoadedDecls.contains(index)) {
                            allLoadedDecls.add(index, funcBody.paramLists[0].params[Int64(offset)])
                        }
                        offset++
                    }
                }
            }
        }
        if (!astDecl.toBeCompiled && GetAttributes(decl).TestAttr(Attribute.IS_ANNOTATION)) {
            astDecl.EnableAttr(Attribute.IS_ANNOTATION)
            var found: Option<Annotation> = None
            for (annotation in astDecl.annotations) {
                if (annotation.kind == AstAnnotationKind.ANNOTATION) {
                    found = Some(annotation)
                    break
                }
            }
            CJC_ASSERT(found.isSome())
            let info = decl.GetInfoAsClassInfo().getOrThrow()
            let annotation = found.getOrThrow()
            let anno1 = info.GetAnnoTargets()
            annotation.target = if (anno1 == 0xffu8) {
                0xffffu16
            } else {
                (UInt16(info.GetAnnoTargets2()) << 7) | UInt16(anno1)
            }
            annotation.runtimeVisible = info.GetRuntimeVisible()
        }
        if (let Some(generic) <- astDecl.GetGeneric()) {
            if (let Some(genericIndex) <- decl.GetGeneric()) {
                generic.EnableAttr(Attribute.INCRE_COMPILE)
                let typeParameters = genericIndex.GetTypeParameters().getOrThrow()
                let length = typeParameters.size()
                CJC_ASSERT(UInt32(generic.typeParameters.size) == length)
                var index: UInt32 = 0u32
                while (index < length) {
                    let genericParamIndex = typeParameters.GetUInt32(index)
                    CJC_ASSERT(genericParamIndex != 0u32)
                    let genericParamDecl = generic.typeParameters[Int64(index)]
                    genericParamDecl.exportId =
                        GetFormatDeclByIndex(genericParamIndex).GetExportId().getOrThrow().str()
                    genericParamDecl.outerDecl = Some(astDecl)
                    AddDeclToImportedPackage(genericParamDecl)
                    if (!allLoadedDecls.contains(genericParamIndex)) {
                        allLoadedDecls.add(genericParamIndex, genericParamDecl)
                    }
                    index++
                }
            }
        }
    }

    // IncrementalLoader.cpp:100-114 PrepareForLoadTypeCache.
    private func PrepareForLoadTypeCache(sourcePackage: Package, reader: CjoFlatBuffer): Unit {
        var fileCount = sourcePackage.files.size
        let cachedFileCount = reader.VectorLength(reader.VectorField(reader.RootTable(), 14))
        if (cachedFileCount > fileCount) {
            fileCount = cachedFileCount
        }
        allFileIds = Array<UInt64>(fileCount, repeat: 0u64)
        var fileIndex: Int64 = 0
        while (fileIndex < sourcePackage.files.size) {
            allFileIds[fileIndex] = sourcePackage.files[fileIndex].begin.fileID
            fileIndex++
        }
    }

    // IncrementalLoader.cpp:116-136 CollectRemovedDefaultImpl.
    private func CollectRemovedDefaultImpl(astDecl: Decl, decl: PackageFormat_Decl,
        needRemoved: HashSet<String>): Unit {
        let body: Option<Vector<UInt32>> = if (astDecl.astKind == ASTKind.CLASS_DECL) {
            decl.GetInfoAsClassInfo().getOrThrow().GetBody()
        } else if (astDecl.astKind == ASTKind.INTERFACE_DECL) {
            decl.GetInfoAsInterfaceInfo().getOrThrow().GetBody()
        } else if (astDecl.astKind == ASTKind.ENUM_DECL) {
            decl.GetInfoAsEnumInfo().getOrThrow().GetBody()
        } else if (astDecl.astKind == ASTKind.STRUCT_DECL) {
            decl.GetInfoAsStructInfo().getOrThrow().GetBody()
        } else if (astDecl.astKind == ASTKind.EXTEND_DECL) {
            decl.GetInfoAsExtendInfo().getOrThrow().GetBody()
        } else {
            None
        }
        if (!astDecl.toBeCompiled || body.isNone()) {
            return
        }
        let members = body.getOrThrow()
        var offset: UInt32 = 0u32
        while (offset < members.size()) {
            let member = GetFormatDeclByIndex(members.GetUInt32(offset))
            if (member.GetMangledBeforeSema().getOrThrow().str().isEmpty() &&
                GetAttributes(member).TestAttr(Attribute.DEFAULT)) {
                CollectRemovedDecls(member, needRemoved)
            }
            offset++
        }
    }

    // IncrementalLoader.cpp:148-205 CollectRemovedDecls.
    private func CollectRemovedDecls(decl: PackageFormat_Decl, needRemoved: HashSet<String>): Unit {
        if (decl.GetKind() == MF_DECL_KIND_FUNC_DECL) {
            CollectRemovedDecl(decl.GetMangledName().getOrThrow().str(), needRemoved)
            let info = decl.GetInfoAsFuncInfo().getOrThrow()
            let paramLists = info.GetFuncBody().getOrThrow().GetParamLists().getOrThrow()
            var paramListIndex: UInt32 = 0u32
            while (paramListIndex < paramLists.size()) {
                let paramList = PackageFormat_FuncParamList(data.getOrThrow(),
                    paramLists.GetOffset(paramListIndex))
                let desugars = paramList.GetDesugars().getOrThrow()
                var desugarOffset: UInt32 = 0u32
                while (desugarOffset < desugars.size()) {
                    let desugarIndex = desugars.GetUInt32(desugarOffset)
                    if (desugarIndex != 0u32) {
                        let member = GetFormatDeclByIndex(desugarIndex)
                        CollectRemovedDecl(member.GetMangledName().getOrThrow().str(), needRemoved)
                    }
                    desugarOffset++
                }
                paramListIndex++
            }
        } else if (decl.GetKind() == MF_DECL_KIND_PROP_DECL) {
            let info = decl.GetInfoAsPropInfo().getOrThrow()
            let setters = info.GetSetters().getOrThrow()
            var setterIndex: UInt32 = 0u32
            while (setterIndex < setters.size()) {
                let setter = GetFormatDeclByIndex(setters.GetUInt32(setterIndex))
                CollectRemovedDecl(setter.GetMangledName().getOrThrow().str(), needRemoved)
                setterIndex++
            }
            let getters = info.GetGetters().getOrThrow()
            var getterIndex: UInt32 = 0u32
            while (getterIndex < getters.size()) {
                let getter = GetFormatDeclByIndex(getters.GetUInt32(getterIndex))
                CollectRemovedDecl(getter.GetMangledName().getOrThrow().str(), needRemoved)
                getterIndex++
            }
        } else if (decl.GetKind() == MF_DECL_KIND_VAR_DECL) {
            let attrs = GetAttributes(decl)
            if (attrs.TestAttr(Attribute.GLOBAL) || attrs.TestAttr(Attribute.STATIC)) {
                CollectRemovedDecl(decl.GetMangledName().getOrThrow().str(), needRemoved)
            }
        } else {
            let body: Option<Vector<UInt32>> = if (decl.GetKind() == MF_DECL_KIND_CLASS_DECL) {
                decl.GetInfoAsClassInfo().getOrThrow().GetBody()
            } else if (decl.GetKind() == MF_DECL_KIND_INTERFACE_DECL) {
                decl.GetInfoAsInterfaceInfo().getOrThrow().GetBody()
            } else if (decl.GetKind() == MF_DECL_KIND_ENUM_DECL) {
                decl.GetInfoAsEnumInfo().getOrThrow().GetBody()
            } else if (decl.GetKind() == MF_DECL_KIND_STRUCT_DECL) {
                decl.GetInfoAsStructInfo().getOrThrow().GetBody()
            } else if (decl.GetKind() == MF_DECL_KIND_EXTEND_DECL) {
                decl.GetInfoAsExtendInfo().getOrThrow().GetBody()
            } else {
                None
            }
            if (body.isNone()) {
                return
            }
            if (decl.GetKind() != MF_DECL_KIND_EXTEND_DECL) {
                CollectRemovedDecl(decl.GetMangledName().getOrThrow().str(), needRemoved)
            }
            let members = body.getOrThrow()
            var memberIndex: UInt32 = 0u32
            while (memberIndex < members.size()) {
                CollectRemovedDecls(
                    GetFormatDeclByIndex(members.GetUInt32(memberIndex)), needRemoved)
                memberIndex++
            }
        }
    }

    // IncrementalLoader.cpp:207-221 ClearInstantiatedCache.
    private func ClearInstantiatedCache(instantiatedDeclIndexes: ArrayList<UInt32>,
        needRemoved: HashSet<String>): Unit {
        for (index in instantiatedDeclIndexes) {
            let declInfo = GetFormatDeclByIndex(index)
            let genericDecl = GetDeclFromIndex(declInfo.GetGenericDecl())
            if (genericDecl.isNone() || genericDecl.getOrThrow().toBeCompiled) {
                CollectRemovedDecls(declInfo, needRemoved)
            }
        }
    }

    // IncrementalLoader.cpp:223-233 LoadDesugarDecl<MainDecl>.
    private func LoadDesugarDecl(decl: MainDecl, index: UInt32): Unit {
        if (decl.toBeCompiled) {
            return
        }
        decl.desugarDecl = LoadDecl(index).getOrThrow() as FuncDecl
        let desugarDecl = decl.desugarDecl.getOrThrow()
        desugarDecl.EnableAttr(Attribute.INCRE_COMPILE)
        desugarDecl.DisableAttr(Attribute.IMPORTED)
    }

    // IncrementalLoader.cpp:223-233 LoadDesugarDecl<MacroDecl>.
    private func LoadDesugarDecl(decl: MacroDecl, index: UInt32): Unit {
        if (decl.toBeCompiled) {
            return
        }
        decl.desugarDecl = LoadDecl(index).getOrThrow() as FuncDecl
        let desugarDecl = decl.desugarDecl.getOrThrow()
        desugarDecl.EnableAttr(Attribute.INCRE_COMPILE)
        desugarDecl.DisableAttr(Attribute.IMPORTED)
    }

    // IncrementalLoader.cpp:235-263 HasInlineDefaultParamFunc.
    private func HasInlineDefaultParamFunc(decl: PackageFormat_Decl): Bool {
        let ret = ArrayList<String>()
        if (decl.GetKind() == MF_DECL_KIND_FUNC_DECL) {
            ret.add(decl.GetMangledName().getOrThrow().str())
            let info = decl.GetInfoAsFuncInfo().getOrThrow()
            let paramLists = info.GetFuncBody().getOrThrow().GetParamLists().getOrThrow()
            var paramListIndex: UInt32 = 0u32
            while (paramListIndex < paramLists.size()) {
                let paramList = PackageFormat_FuncParamList(data.getOrThrow(),
                    paramLists.GetOffset(paramListIndex))
                let desugars = paramList.GetDesugars().getOrThrow()
                var desugarOffset: UInt32 = 0u32
                while (desugarOffset < desugars.size()) {
                    let desugarIndex = desugars.GetUInt32(desugarOffset)
                    if (desugarIndex != 0u32) {
                        let desugarDecl = GetFormatDeclByIndex(desugarIndex)
                        let attrs = GetAttributes(desugarDecl)
                        let desugarInfo = desugarDecl.GetInfoAsFuncInfo()
                        if (attrs.TestAttr(Attribute.HAS_INITIAL) &&
                            attrs.TestAttr(Attribute.IMPLICIT_ADD) && desugarInfo.isSome() &&
                            desugarInfo.getOrThrow().GetIsInline() && canInline) {
                            return true
                        }
                    }
                    desugarOffset++
                }
                paramListIndex++
            }
        }
        return false
    }

    // IncrementalLoader.cpp:266-344 LoadCachedTypeForPackage.
    public func LoadCachedTypeForPackage(sourcePackage: Package,
        mangledName2DeclMap: HashMap<String, Decl>): HashSet<String> {
        let reader = CjoFlatBuffer(data ?? [])
        if (!VerifyForData(reader, "cached type") || !CheckCjoVersion(reader, diagnose: false)) {
            return HashSet<String>()
        }
        try {
            isLoadCache = true
            SetFlatPackage(reader)
            if (!BuildDeclIndex()) { return HashSet<String>() }
            PrepareForLoadTypeCache(sourcePackage, reader)
            let logger = IncrementalCompilationLogger.GetInstance()
            logger.LogLn(
                "[LoadCachedTypeForPackage] begin collect some unfounded for incr compile to remove:")
            let instantiatedDeclIndexes = ArrayList<UInt32>()
            let genericIndexes = ArrayList<UInt32>()
            let unfounded = HashSet<String>()
            let initializerGroups = [HashMap<Int64, Decl>(), HashMap<Int64, Decl>()]
            for (wire in packageIndex.getOrThrow().EnumerateAll()) {
                let realIndex = UInt32(wire)
                let decl = GetFormatDeclByIndex(realIndex)
                if (GetAttributes(decl).TestAttr(Attribute.GENERIC_INSTANTIATED)) {
                    instantiatedDeclIndexes.add(realIndex)
                    continue
                }
                let mangle = decl.GetMangledBeforeSema().getOrThrow().str()
                let found = mangledName2DeclMap.get(mangle)
                if (found.isNone()) {
                    if (!mangle.isEmpty()) {
                        CollectRemovedDecls(decl, unfounded)
                    }
                    continue
                }
                let astDecl = found.getOrThrow()
                if (IsChangedDeclMayOmitType(astDecl) || DoNotLoadCache(astDecl)) {
                    if (astDecl.TestAttr(Attribute.GENERIC)) {
                        if (!allLoadedDecls.contains(realIndex)) {
                            allLoadedDecls.add(realIndex, astDecl)
                        }
                        genericIndexes.add(realIndex)
                    }
                    continue
                }
                if (let Some(mainDecl) <- (astDecl as MainDecl)) {
                    LoadDesugarDecl(mainDecl, realIndex)
                } else if (let Some(macroDecl) <- (astDecl as MacroDecl)) {
                    LoadDesugarDecl(macroDecl, realIndex)
                } else {
                    LoadCachedTypeForDecl(decl, astDecl)
                    CollectRemovedDefaultImpl(astDecl, decl, unfounded)
                    if (!allLoadedDecls.contains(realIndex)) {
                        allLoadedDecls.add(realIndex, astDecl)
                    }
                    let info = decl.GetInfoAsFuncInfo()
                    let bodyIndex = if (let Some(body) <- info.flatMap({ f => f.GetFuncBody() })) {
                        body.GetBodyIndex()
                    } else if (let Some(varInfo) <- decl.GetInfoAsVarInfo()) {
                        varInfo.GetInitializer()
                    } else if (let Some(varWithPatternInfo) <- decl.GetInfoAsVarWithPatternInfo()) {
                        varWithPatternInfo.GetInitializer()
                    } else if (let Some(aliasInfo) <- decl.GetInfoAsAliasInfo()) {
                        aliasInfo.GetAliasedTy()
                    } else if (let Some(paramInfo) <- decl.GetInfoAsParamInfo()) {
                        paramInfo.GetDefaultVal()
                    } else {
                        0u32
                    }
                    if (bodyIndex != 0u32 ||
                        (info.isSome() && info.getOrThrow().GetIsInline() && canInline) ||
                        HasInlineDefaultParamFunc(decl)) {
                        astDecl.toBeCompiled = true
                    }
                    if ((!astDecl.toBeCompiled || astDecl.astKind == ASTKind.VAR_DECL) && HasLocalConstDecl(astDecl)) {
                        astDecl.toBeCompiled = true
                        if (astDecl.astKind == ASTKind.VAR_DECL && !astDecl.TestAttr(Attribute.ENUM_CONSTRUCTOR) &&
                            (let Some(owner) <- astDecl.outerDecl) && owner.IsNominalDecl()) {
                            let group = if (astDecl.TestAttr(Attribute.STATIC)) { 1 } else { 0 }
                            initializerGroups[group][owner.objectId] = owner
                        }
                    }
                }
            }
            // Mark siblings only after cache loading so the wire order cannot affect restoration.
            for (group in 0..initializerGroups.size) {
                for (owner in initializerGroups[group].values()) {
                    for (member in owner.GetMemberDecls()) {
                        if (member.TestAttr(Attribute.STATIC) == (group == 1) && !member.TestAttr(Attribute.ENUM_CONSTRUCTOR) &&
                            (member.TestAttr(Attribute.CONSTRUCTOR) || member.astKind == ASTKind.VAR_DECL)) {
                            member.toBeCompiled = true
                        }
                    }
                }
            }
            ClearInstantiatedCache(instantiatedDeclIndexes, unfounded)
            for (genericIndex in genericIndexes) {
                allLoadedDecls.remove(genericIndex)
            }
            LoadRefs()
            return unfounded
        } catch (error: Exception) {
            DiscardPendingDecls()
            allLoadedDecls.clear()
            throw error
        } finally {
            isLoadCache = false
        }
    }
}
