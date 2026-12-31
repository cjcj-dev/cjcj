package cjcj::chir.translate

import cjcj::chir.*
import cjcj::chir.ser.ChirArenaDeserializer
import std.collection.*
import cjcj::ast.ASTKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.Decl as AstDecl
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.GenericsTy as AstGenericsTy
import cjcj::utils.{CJC_ASSERT, ProfileRecorder}

extend ArenaAST2CHIR {
    func TranslateAllCustomTypeTy(): Unit {
        let translatedGenericDecls = ArrayList<AstDecl>()
        let translatedGenericDeclSet = HashSet<AstDecl>()
        for (decl in importedNominalDecls) {
            if (let Some(_) <- TranslateCustomTypeTyIfReady(decl) && decl.TestAttr(AstAttribute.GENERIC)) {
                CollectDeclToList(decl, translatedGenericDecls, translatedGenericDeclSet)
            }
        }
        for (decl in genericNominalDecls) {
            if (let Some(_) <- TranslateCustomTypeTyIfReady(decl)) {
                CollectDeclToList(decl, translatedGenericDecls, translatedGenericDeclSet)
            }
        }
        for (decl in nominalDecls) { let _ = TranslateCustomTypeTyIfReady(decl) }
        for (decl in translatedGenericDecls) {
            AttachCustomTypeGenericParams(decl)
            if (let Some(ty) <- decl.GetTy()) {
                for (arg in ty.typeArgs) {
                    if (let Some(genericTy) <- (arg as AstGenericsTy)) {
                        chirType.FillGenericArgType(genericTy)
                    }
                }
            }
        }
        for (decl in importedGenericInstantiatedNominalDecls) { TranslateCustomTypeTyIfReady(decl) }
    }

    private func CollectCommonMatchedDecls(declContainers: ArrayList<ArrayList<AstDecl>>): ArrayList<AstDecl> {
        let commonDecls = ArrayList<AstDecl>()
        for (container in declContainers) {
            for (decl in container) {
                if (decl.IsCommonMatchedWithSpecific() && decl.astKind == ASTKind.EXTEND_DECL) {
                    commonDecls.add(decl)
                }
            }
        }
        return commonDecls
    }

    private func BuildGenericTypeMapping(commonDecls: ArrayList<AstDecl>): HashMap<ChirTypeId, ChirTypeId> {
        let mapping = HashMap<ChirTypeId, ChirTypeId>()
        for (decl in commonDecls where decl.TestAttr(AstAttribute.GENERIC)) {
            let common = decl.GetGeneric() ?? throw IllegalStateException("missing common generic parameters")
            let implementation = decl.specificImplementation ?? throw IllegalStateException("missing specific implementation")
            let specific = implementation.GetGeneric() ?? throw IllegalStateException("missing specific generic parameters")
            let params = common.typeParameters
            CJC_ASSERT(params.size == specific.typeParameters.size && !params.isEmpty())
            for (idx in 0..params.size) {
                let from = RequireAstTy(params[idx])
                let to = RequireAstTy(specific.typeParameters[idx])
                if (from.IsGeneric() && to.IsGeneric()) {
                    let commonType = chirType.TranslateType(from)
                    mapping[commonType] = chirType.TranslateType(to)
                }
            }
        }
        return mapping
    }

    private func RequireCommonInput(): ChirArenaPackage {
        commonInput ?? throw IllegalStateException("missing common CHIR input")
    }

    private func ConvertSpecificMemberMethods(mapping: HashMap<ChirTypeId, ChirTypeId>): Unit {
        let common = RequireCommonInput()
        let methods = HashSet<FuncId>()
        for (id in arena.definitions) {
            let row = types.ReadDefinition(id)
            if (row.extendedType == ARENA_INVALID_ID || !HasDefAttr(row, Attribute.SPECIFIC)) { continue }
            for (fn in DeclarationIds(types, row.methods)) {
                let fnRow = types.ReadFunction(fn)
                if (!HasFunctionAttr(fnRow, Attribute.DESERIALIZED) || !fnRow.defined) { continue }
                methods.add(fn)
            }
        }
        ChirArenaDeserializer.ConvertCommonPrivateTypes(common, methods, mapping)
        for (id in methods) { UpdateParameterTypes(id) }
    }

    private func UpdateParameterTypes(fn: FuncId): Unit {
        let params = arena.wireMetadata.declarationParams.get(fn) ?? return
        let signature = types.ReadFunction(fn).signature
        for (i in 0..params.size) {
            let old = params[i]
            params[i] = WireParameter(types.TypeArgument(signature, UInt32(i)), old.name, old.sourceName, old.loc,
                attrBits: old.attrBits, attrHigh: old.attrHigh, annotations: old.annotations)
        }
    }

    func ConvertImportedCommonTypes(fn: FuncId, mapping: HashMap<ChirTypeId, ChirTypeId>): Unit {
        ChirArenaDeserializer.ConvertCommonFunctionTypes(RequireCommonInput(), fn, mapping)
        UpdateParameterTypes(fn)
    }

    func DiscardCommonBody(fn: FuncId): Unit {
        if (let Some(common) <- commonInput) { common.DetachBody(fn) }
    }

    private func CollectMethodNames(extendDef: DefId): HashSet<String> {
        let names = HashSet<String>()
        for (method in DeclarationIds(types, types.ReadDefinition(extendDef).methods)) {
            names.add(types.ReadString(types.ReadFunction(method).name))
        }
        return names
    }

    private func ProcessExtends(extends: ArrayList<DefId>): ArrayList<DefId> {
        let commonExtends = ArrayList<DefId>()
        let specificExtends = ArrayList<DefId>()
        for (ed in extends) {
            if (HasDefAttr(types.ReadDefinition(ed), Attribute.COMMON)) {
                commonExtends.add(ed)
            } else if (HasDefAttr(types.ReadDefinition(ed), Attribute.SPECIFIC)) {
                specificExtends.add(ed)
            }
        }

        let specificMethodNames = HashSet<String>()
        for (specificEd in specificExtends) {
            let names = CollectMethodNames(specificEd)
            for (name in names) {
                specificMethodNames.add(name)
            }
        }

        let commonToRemove = HashSet<DefId>()
        for (commonEd in commonExtends) {
            for (method in DeclarationIds(types, types.ReadDefinition(commonEd).methods)) {
                if (specificMethodNames.contains(types.ReadString(types.ReadFunction(method).name))) {
                    commonToRemove.add(commonEd)
                    break
                }
            }
        }

        var idx: Int64 = 0
        while (idx < extends.size) {
            if (commonToRemove.contains(extends[idx])) {
                extends.remove(at: idx)
            } else {
                idx++
            }
        }
        return extends
    }

    private func ProcessExtendsByCommonDecl(extends: ArrayList<DefId>,
        commonDecls: ArrayList<AstDecl>): ArrayList<DefId> {
        let commonDeclMangledNames = HashSet<String>()
        for (commonDecl in commonDecls) {
            commonDeclMangledNames.add(commonDecl.mangledName)
        }

        var idx: Int64 = 0
        while (idx < extends.size) {
            let ed = extends[idx]
            if (HasDefAttr(types.ReadDefinition(ed), Attribute.COMMON) &&
                commonDeclMangledNames.contains(ArenaSymbolName(types, types.ReadDefinition(ed).name))) {
                extends.remove(at: idx)
            } else {
                idx++
            }
        }
        return extends
    }

    private func RemoveUnusedCJMPExtends(commonDecls: ArrayList<AstDecl>): Unit {
        let local = ArrayList<DefId>()
        let imported = ArrayList<DefId>()
        for (id in arena.definitions) {
            let def = types.ReadDefinition(id)
            if (def.extendedType == ARENA_INVALID_ID) { continue }
            if (HasDefAttr(def, Attribute.IMPORTED)) { imported.add(id) } else { local.add(id) }
        }
        let keep = HashSet<DefId>(ProcessExtendsByCommonDecl(local, commonDecls))
        keep.add(all: ProcessExtends(imported))
        let removed = HashSet<DefId>()
        arena.definitions.removeIf({ id =>
            var row = types.ReadDefinition(id)
            if (row.extendedType == ARENA_INVALID_ID || keep.contains(id)) { return false }
            removed.add(id)
            row.extendedType = ARENA_INVALID_ID
            row.name = ARENA_INVALID_ID
            types.SetDefinition(id, row)
            true
        })
        if (removed.isEmpty()) { return }
        // CR01 omits tombstoned definitions but retains their live declarations.
        for (id in 0..types.FunctionCount()) {
            var fn = types.ReadFunction(id)
            if (removed.contains(fn.owner)) {
                fn.owner = ARENA_INVALID_ID
                types.SetFunction(id, fn)
            }
        }
        for (id in 0..types.GlobalCount()) {
            var global = types.ReadGlobal(id)
            if (removed.contains(global.owner)) {
                global.owner = ARENA_INVALID_ID
                types.SetGlobal(id, global)
            }
        }
    }

    private func ProcessCommonAndSpecificExtends(): Unit {
        if (!opts.IsCompilingCJMPSpecific()) {
            return
        }
        let commonDecls = CollectCommonMatchedDecls(ArrayList<ArrayList<AstDecl>>([
            importedNominalDecls, importedGenericInstantiatedNominalDecls, nominalDecls, genericNominalDecls]))
        let commonGenericTy2specificGenericTy = BuildGenericTypeMapping(commonDecls)
        if (!commonGenericTy2specificGenericTy.isEmpty()) {
            ConvertSpecificMemberMethods(commonGenericTy2specificGenericTy)
        }
        RemoveUnusedCJMPExtends(commonDecls)
    }

    private func ProcessClassStructVarInits(trans: NominalDeclTranslator): Unit {
        if (!opts.IsCompilingCJMP()) {
            return
        }
        let declContainers = ArrayList<ArrayList<AstDecl>>([
            importedNominalDecls, importedGenericInstantiatedNominalDecls, nominalDecls, genericNominalDecls])
        for (container in declContainers) {
            for (decl in container) {
                if (decl.TestAttr(AstAttribute.FROM_COMMON_PART)) {
                    continue
                }
                if (decl.astKind == ASTKind.CLASS_DECL || decl.astKind == ASTKind.STRUCT_DECL) {
                    trans.CreateClassStructDeclVarInit(decl)
                }
            }
        }
    }

    private func ParentIsOtherExtendGrandParent(parent: ChirTypeId, curDef: DefId): Bool {
        let work = ArrayList<ChirTypeId>()
        let seen = HashSet<ChirTypeId>()
        for (id in ArenaExtensions(types, types.ReadDefinition(curDef).extendedType) where id != curDef) {
            for (ty in DeclarationIds(types, types.ReadDefinition(id).parents)) {
                work.add(all: ArenaParents(types, ty))
            }
        }
        while (!work.isEmpty()) {
            let ty = work.remove(at: work.size - 1)
            if (!seen.add(ty)) { continue }
            if (parent == ty) { return true }
            if (DefOf(types, ty) == DefOf(types, parent)) {
                let args = TypeArgsOf(types, ty)
                let actual = TypeArgsOf(types, parent)
                var matches = args.size == actual.size
                for (i in 0..args.size where matches) {
                    if (args[i] != actual[i] && !IsGeneric(types, args[i]) && !IsGeneric(types, actual[i])) {
                        matches = false
                    }
                }
                if (matches) { return true }
            }
            work.add(all: ArenaParents(types, ty))
        }
        return false
    }

    private func UpdateExtendParent(): Unit {
        try (recorder = ProfileRecorder("TranslateNominalDecls", "UpdateExtendParent")) {
            for (id in arena.definitions) {
                var row = types.ReadDefinition(id)
                if (row.extendedType == ARENA_INVALID_ID) { continue }
                let parents = DeclarationIds(types, row.parents)
                let kept = parents.filter({ parent => !ParentIsOtherExtendGrandParent(parent, id) })
                if (kept.size != parents.size) {
                    row.parents = types.StoreDeclarationIds(kept)
                    types.SetDefinition(id, row)
                }
            }
        }
    }

    private func GenericParams(decl: AstDecl, fillBounds: Bool): ArenaSpan {
        let generic = decl.GetGeneric() ?? return ArenaSpan()
        let params = ArrayList<ChirTypeId>()
        let binders = ArrayList<AstGenericsTy>()
        for (param in generic.typeParameters) {
            let binder = param.GetTy().flatMap({ ty => ty as AstGenericsTy }) ?? continue
            let id = chirType.TranslateType(binder)
            if (!params.contains(id)) { params.add(id) }
            binders.add(binder)
        }
        if (fillBounds) {
            for (binder in binders) { chirType.FillGenericArgType(binder) }
        }
        return types.StoreDeclarationIds(params.toArray())
    }

    private func AttachCustomTypeGenericParams(decl: AstDecl): Unit {
        let def = chirType.GetGlobalNominalCache(decl)
        var row = types.ReadDefinition(def)
        row.genericParams = GenericParams(decl, false)
        types.SetDefinition(def, row)
    }

    func AttachFunctionGenericParams(funcDecl: AstFuncDecl, fn: FuncId): Unit {
        var row = types.ReadFunction(fn)
        row.genericParams = GenericParams(funcDecl, true)
        types.SetFunction(fn, row)
    }

    private func TranslateCustomTypeTyIfReady(decl: AstDecl): Option<ChirTypeId> {
        if (decl.astKind == ASTKind.STRUCT_DECL || decl.astKind == ASTKind.CLASS_DECL ||
            decl.astKind == ASTKind.INTERFACE_DECL || decl.astKind == ASTKind.ENUM_DECL) {
            if (let Some(ty) <- decl.GetTy()) {
                let translated = chirType.TranslateType(ty)
                let id = chirType.GetGlobalNominalCache(decl)
                var row = types.ReadDefinition(id)
                row.typeId = StripAllRefs(types, translated)
                types.SetDefinition(id, row)
                return Some(translated)
            }
        }
        return None
    }

    func TranslateNominalDecls(instances: ArrayList<AstDecl>): Unit {
        let trans = CreateNominalTranslator()
        try (recorder = ProfileRecorder("TranslateNominalDecls", "SetGenericFuncMap")) {
            let _ = recorder
            if (!usesMono) { trans.SetGenericFuncMap(BuildGenericFuncMap(instances)) }
        }
        TranslateVecDecl(importedNominalDecls, trans)
        TranslateVecDecl(importedGenericInstantiatedNominalDecls, trans)
        TranslateVecDecl(nominalDecls, trans)
        TranslateVecDecl(genericNominalDecls, trans)
        ProcessCommonAndSpecificExtends()
        UpdateExtendParent()
        SetExtendInfo()
        ProcessClassStructVarInits(trans)
    }

    private func BuildGenericFuncMap(instances: ArrayList<AstDecl>): GenericFuncMap {
        let genericFuncMap = GenericFuncMap()
        for (decl in instances) {
            if (decl.astKind != ASTKind.FUNC_DECL) { continue }
            if (let None <- decl.outerDecl) { continue }
            let funcDecl = RequireFuncDecl(decl)
            let genericFunc = RequireFuncDecl(funcDecl.genericDecl ??
                throw IllegalStateException("missing generic function declaration"))
            genericFuncMap.Add(genericFunc, funcDecl)

            let funcBody = funcDecl.funcBody ?? throw IllegalStateException("missing instantiated function body")
            let genericFuncBody = genericFunc.funcBody ?? throw IllegalStateException("missing generic function body")
            CJC_ASSERT(!funcBody.paramLists.isEmpty())
            CJC_ASSERT(!genericFuncBody.paramLists.isEmpty())
            let funcParams = funcBody.paramLists[0].params
            let genericParams = genericFuncBody.paramLists[0].params
            CJC_ASSERT(funcParams.size == genericParams.size)
            for (idx in 0..funcParams.size) {
                let desugared = funcParams[idx].desugarDecl ?? continue
                if (desugared.astKind != ASTKind.FUNC_DECL) { continue }
                let generic = genericParams[idx].desugarDecl ?? continue
                genericFuncMap.Add(RequireFuncDecl(generic), RequireFuncDecl(desugared))
            }
        }
        return genericFuncMap
    }

    func SetExtendInfo(): Unit {
        for (id in arena.definitions) {
            var row = types.ReadDefinition(id)
            if (row.extendedType != ARENA_INVALID_ID) { continue }
            let extensions = types.ExtendsOf(id)
            if (extensions.isEmpty() && row.extendInterfaces.len < 2) { continue }
            // Imported specializations can carry interfaces absent from the extension index.
            let interfaces = ArrayList<ChirTypeId>()
            let seen = HashSet<ChirTypeId>()
            let merge = { span: ArenaSpan =>
                for (ty in DeclarationIds(types, span) where seen.add(ty)) { interfaces.add(ty) }
            }
            merge(row.extendInterfaces)
            for (ext in extensions) { merge(types.ReadDefinition(ext).parents) }
            row.extendInterfaces = types.StoreDeclarationIds(interfaces.toArray())
            types.SetDefinition(id, row)
        }
    }

    private func TranslateVecDecl(decls: ArrayList<AstDecl>, trans: NominalDeclTranslator): Unit {
        for (decl in decls) {
            if (noNeedToTranslateDecls.contains(decl)) {
                continue
            }
            trans.Translate(decl)
        }
    }

    func CreateNominalTranslator(): NominalDeclTranslator {
        NominalDeclTranslator(this, chirType, globalCache, deserializedFuncs: deserializedFuncs, opts: opts,
            isSourceImport: { decl => IsSrcCodeImportedGlobalDecl(decl) },
            annoFactoryFuncs: annoFactoryFuncs, isComputingAnnos: isComputingAnnos,
            initFuncsForAnnoFactory: initFuncsForAnnoFactory, memberInitializers: memberInitializers)
    }
}
