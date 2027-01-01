package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*

import cjcj::utils.{CJC_ASSERT}
import cjcj::option.{EnvironmentType, GlobalOptions}
import cjcj::mangle.{DecimalToManglingNumber, MANGLE_COUNT_PREFIX}
import cjcj::mangle.MANGLE_SUFFIX as MANGLE_ANNOTATION_SUFFIX
import cjcj::basic.{Linkage as BasicLinkage, LinkageToInt as BasicLinkageIndex}
import cjcj::ast.ASTKind
import cjcj::ast.GetVarsInitializationOrderWithPositions as AstGetVarsInitializationOrderWithPositions
import cjcj::ast.ASTKindName
import cjcj::ast.ArrayLit as AstArrayLit
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.CallExpr as AstCallExpr
import cjcj::ast.ClassDecl as AstClassDecl
import cjcj::ast.ClassLikeDecl as AstClassLikeDecl
import cjcj::ast.ClassTy as AstClassTy
import cjcj::ast.Decl as AstDecl
import cjcj::ast.EnumDecl as AstEnumDecl
import cjcj::ast.ExtendDecl as AstExtendDecl
import cjcj::ast.Expr as AstExpr
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.FuncTy as AstFuncTy
import cjcj::ast.GenericsTy as AstGenericsTy
import cjcj::ast.InterfaceDecl as AstInterfaceDecl
import cjcj::ast.InheritableDecl as AstInheritableDecl
import cjcj::ast.LitConstExpr as AstLitConstExpr
import cjcj::ast.Node as AstNode
import cjcj::ast.Position as AstPosition
import cjcj::ast.PositionStatus as AstPositionStatus
import cjcj::ast.PropDecl as AstPropDecl
import cjcj::ast.StructDecl as AstStructDecl
import cjcj::ast.Ty as AstTy
import cjcj::ast.VarDecl as AstVarDecl

private func GetIdentifierToPrint(decl: AstDecl): String {
    if (let Some(propDecl) <- (decl as AstPropDecl)) {
        if (!propDecl.getters.isEmpty()) {
            return propDecl.getters[0].identifier.Val()
        }
    }
    return decl.identifier.Val()
}


class NominalDeclTranslator {
    private let driver: ArenaAST2CHIR
    private prop arena: ChirArenaPackage { get() { driver.arena } }
    private prop types: ChirTypeArena { get() { driver.types } }
    private let chirTy: ArenaCHIRType
    private let globalSymbolTable: FaithfulAST2CHIRNodeMap
    private let deserializedFuncs: HashMap<String, FuncId>
    private let opts: GlobalOptions
    private let isSourceImport: (AstDecl) -> Bool
    private let annoFactoryFuncs: ArrayList<(AstDecl, FuncId)>
    private let isComputingAnnos: Bool
    private let initFuncsForAnnoFactory: ArrayList<FuncId>
    private let memberInitializers: ArrayList<(AstDecl, FuncId)>
    private let annotationFuncMap = HashMap<AstDecl, AnnoInfo>()
    private var genericFuncMap = GenericFuncMap()
    private prop mergingSpecific: Bool { get() { opts.IsCompilingCJMPSpecific() } }

    init(driver: ArenaAST2CHIR, chirTy: ArenaCHIRType, globals: FaithfulAST2CHIRNodeMap,
        deserializedFuncs!: HashMap<String, FuncId>, opts!: GlobalOptions = GlobalOptions(),
        isSourceImport!: (AstDecl) -> Bool = { decl => decl.IsConst() },
        annoFactoryFuncs!: ArrayList<(AstDecl, FuncId)> = ArrayList<(AstDecl, FuncId)>(),
        isComputingAnnos!: Bool = false, initFuncsForAnnoFactory!: ArrayList<FuncId> = ArrayList<FuncId>(),
        memberInitializers!: ArrayList<(AstDecl, FuncId)> = ArrayList<(AstDecl, FuncId)>()) {
        this.driver = driver
        this.chirTy = chirTy
        this.globalSymbolTable = globals
        this.deserializedFuncs = deserializedFuncs
        this.opts = opts
        this.isSourceImport = isSourceImport
        this.annoFactoryFuncs = annoFactoryFuncs
        this.isComputingAnnos = isComputingAnnos
        this.initFuncsForAnnoFactory = initFuncsForAnnoFactory
        this.memberInitializers = memberInitializers
    }

    func Translate(decl: AstDecl): Unit {
        match (decl) {
            case d: AstStructDecl => Visit(d)
            case d: AstClassDecl => Visit(d)
            case d: AstInterfaceDecl => Visit(d)
            case d: AstEnumDecl => Visit(d)
            case d: AstExtendDecl => Visit(d)
            case _ => throw IllegalStateException("unexpected nominal declaration")
        }
    }

    public func SetGenericFuncMap(funcMap: GenericFuncMap): Unit {
        genericFuncMap = GenericFuncMap(funcMap)
    }

    public func TranslateCustomAnnoInstanceSig(expr: AstExpr, funcDef: FuncId, index: Int64): GlobalId {
        var name = ArenaSymbolName(types, types.ReadFunction(funcDef).name)
        CJC_ASSERT(name.size > 3)
        name = name[0..3] + "O" + name[4..]
        name += MANGLE_COUNT_PREFIX
        name += DecimalToManglingNumber(index.toString())
        let varName = name + MANGLE_ANNOTATION_SUFFIX
        let globalVar = driver.DeclareGlobal(types.GetRefTy(chirTy.TranslateType(RequireAstTy(expr))),
            varName, srcCodeIdentifier: varName, packageName: types.ReadString(types.ReadFunction(funcDef).packageName))
        var global = types.ReadGlobal(globalVar)
        global.attrBits = ArenaAttr(Attribute.COMPILER_ADD) | ArenaAttr(Attribute.CONST)
        global.linkage = UInt8(BasicLinkageIndex(BasicLinkage.INTERNAL))
        types.SetGlobal(globalVar, global)
        let initName = name + "iiHv"
        let initFunc = driver.DeclareFunction(types.GetFuncTy([], types.GetUnitTy()),
            initName, srcCodeIdentifier: initName, packageName: types.ReadString(types.ReadFunction(funcDef).packageName))
        var row = types.ReadFunction(initFunc)
        row.kind = UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))
        row.linkage = UInt8(BasicLinkageIndex(BasicLinkage.INTERNAL))
        row.attrBits = ArenaAttr(Attribute.CONST) | ArenaAttr(Attribute.COMPILER_ADD) |
            ArenaAttr(Attribute.INITIALIZER) | ArenaAttr(Attribute.NO_INLINE) | ArenaAttr(Attribute.NO_REFLECT_INFO)
        row.defined = true
        row.isAnnoInit = true
        types.SetFunction(initFunc, row)
        initFuncsForAnnoFactory.add(initFunc)
        driver.SetGlobalInit(globalVar, initFunc)
        return globalVar
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateAnnotation.cpp:70-80.
    public func TranslateAnnotationsArraySig(annotations: AstArrayLit, funcDef: FuncId): ArrayList<GlobalId> {
        let result = ArrayList<GlobalId>()
        for ((index, child) in annotations.children.iterator().enumerate()) {
            if (!(isComputingAnnos && child.TestAttr(AstAttribute.NO_REFLECT_INFO))) {
                result.add(TranslateCustomAnnoInstanceSig(child, funcDef, index))
            }
        }
        return result
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateAnnotation.cpp:175-237.
    public func CreateAnnoFactoryFuncSig(decl: AstDecl, parent: Option<DefId>,
        generateFactory!: Bool = true): AnnoInfo {
        let annotationsArray = decl.annotationsArray ?? return AnnoInfo()
        if (decl.TestAttr(AstAttribute.IMPORTED) || annotationsArray.children.isEmpty() ||
            decl.TestAttr(AstAttribute.SPECIFIC)) {
            return AnnoInfo()
        }
        if (let Some(info) <- annotationFuncMap.get(decl)) {
            return info
        }
        // Annotation targets are a language rule, so the instances are recorded even when no factory is emitted.
        let isOhosEnumMember = opts.target.env == EnvironmentType.OHOS && match (parent) {
            case Some(parentDef) =>
                types.ReadDefinition(parentDef).kind == UInt8(CustomDefKindIndex(CustomDefKind.TYPE_ENUM))
            case None => false
        }
        let mangledName = if (generateFactory && !opts.disableReflection && !isOhosEnumMember) {
            DeclareAnnotationFactory(decl, annotationsArray, parent)
        } else {
            "none"
        }
        let annoInfo = AnnoInfo(mangledName, CollectAnnotationInstances(annotationsArray))
        annotationFuncMap[decl] = annoInfo
        return annoInfo
    }

    private func DeclareAnnotationFactory(decl: AstDecl, annotationsArray: AstArrayLit, parent: Option<DefId>): String {
        let returnType = chirTy.TranslateType(RequireAstTy(annotationsArray))
        let funcType = types.GetFuncTy([], returnType)
        let loc = TranslateLocation(annotationsArray.children[0])
        let mangledName = GenerateAnnotationFuncMangleName(decl.mangledName)
        if (opts.chirDebugOptimizer) {
            println("The annotation factory function of " + GetIdentifierToPrint(decl) + " in the line " +
                decl.begin.line.toString() + " is " + mangledName)
        }
        let funcDef = driver.DeclareFunction(funcType, mangledName, srcCodeIdentifier: mangledName,
            packageName: decl.fullPackageName)
        driver.SetFunctionLocation(funcDef, loc)
        var row = types.ReadFunction(funcDef)
        row.kind = UInt8(FuncKindIndex(FuncKind.ANNOFACTORY_FUNC))
        row.attrBits = ArenaAttr(Attribute.CONST) | ArenaAttr(Attribute.COMPILER_ADD)
        row.defined = true
        if (parent.isSome()) { row.attrBits |= ArenaAttr(Attribute.STATIC) }
        types.SetFunction(funcDef, row)
        if (let Some(parentDef) <- parent) { driver.AddMethod(parentDef, funcDef) }
        annoFactoryFuncs.add((decl, funcDef))
        let instances = TranslateAnnotationsArraySig(annotationsArray, funcDef)
        let span = types.StoreDeclarationIds(instances.toArray())
        arena.wireMetadata.funcs[funcDef] = WithAnnotations(arena, arena.wireMetadata.funcs[funcDef],
            [ArenaAnnotationSlot(ARENA_ANNOTATION_FACTORY_INFO, span.Pack())])
        return mangledName
    }

    private func CollectAnnotationInstances(annotationsArray: AstArrayLit): ArrayList<CustomAnnoInstance> {
        let annoInstances = ArrayList<CustomAnnoInstance>()
        var allLiteralArgs = true
        for (element in annotationsArray.children) {
            let callExpr = (element as AstCallExpr).getOrThrow()
            let callee = callExpr.resolvedFunction.getOrThrow().funcBody.getOrThrow()
            let annoClassDecl = callee.parentClassLike.getOrThrow()
            let paramValues = ArrayList<String>()
            for (arg in callExpr.args) {
                let argValue = arg.expr.getOrThrow()
                if (let Some(literal) <- (argValue as AstLitConstExpr)) {
                    paramValues.add(literal.rawString)
                } else {
                    allLiteralArgs = false
                    break
                }
            }
            if (!allLiteralArgs) {
                annoInstances.clear()
                break
            }
            // Match the declaration's sourceName, including for backtick identifiers.
            annoInstances.add(CustomAnnoInstance(annoClassDecl.identifier.Val(), paramValues,
                TranslateLocation(element)))
        }
        return annoInstances
    }

    private func SetDefinitionLinkage(id: DefId, link: BasicLinkage): Unit {
        let extra = arena.wireMetadata.defs.get(id) ?? WireDeclExtra()
        arena.wireMetadata.defs[id] = WithAnnotations(arena, extra,
            [ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO, UInt64(BasicLinkageIndex(link)))])
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateAnnotation.cpp:247-262.
    public func CreateAnnoFactoryFuncsForFuncDecl(funcDecl: AstFuncDecl,
        parent: Option<DefId>): Unit {
        if (funcDecl.TestAttr(AstAttribute.IMPORTED)) {
            return
        }
        let funcBody = funcDecl.funcBody.getOrThrow()
        CJC_ASSERT(!funcBody.paramLists.isEmpty())
        let params = funcBody.paramLists[0].params
        let funcDef = globalSymbolTable.Get(funcDecl).FunctionId().getOrThrow()
        let annotatedDecl: AstDecl = if (let Some(propDecl) <- funcDecl.propDecl) {
            propDecl
        } else {
            funcDecl
        }
        // Foreign declarations are target-checked but never own a runtime annotation factory.
        let generateFactory = !funcDecl.TestAttr(AstAttribute.FOREIGN)
        SaveAnnotations(arena, arena.wireMetadata.funcs, funcDef,
            CreateAnnoFactoryFuncSig(annotatedDecl, parent, generateFactory: generateFactory))
        let offset: Int64 = if (params.size == Int64(types.ReadFunction(funcDef).defaultHelpers.len)) { 0 } else { 1 }
        for ((index, param) in params.iterator().enumerate()) {
            driver.SaveParamAnnotations(funcDef, UInt32(index + offset),
                CreateAnnoFactoryFuncSig(param, parent, generateFactory: generateFactory))
        }
    }

    public func CreateClassStructDeclVarInit(decl: AstDecl): Unit {
        CJC_ASSERT(decl.astKind == ASTKind.CLASS_DECL || decl.astKind == ASTKind.STRUCT_DECL)
        let def = chirTy.GetGlobalNominalCache(decl)
        let initializer = TranslateVarsInit(decl)
        var row = types.ReadDefinition(def)
        row.initializer = initializer ?? ARENA_INVALID_ID
        types.SetDefinition(def, row)
    }

    private func ClearOrCreateVarInitFunc(decl: AstDecl): Option<FuncId> {
        let postfix = "$varInit"
        let outerDecl = decl.outerDecl ?? decl
        if (outerDecl.TestAttr(AstAttribute.IMPORTED) ||
            !outerDecl.TestAnyAttr(AstAttribute.COMMON, AstAttribute.SPECIFIC)) {
            return None
        }

        let mangledName = decl.mangledName + postfix
        let returnType = if (refEq(decl, outerDecl)) {
            types.GetUnitTy()
        } else if ((let Some(varDecl) <- (decl as AstVarDecl)) &&
            (let Some(initializer) <- varDecl.initializer)) {
            chirTy.TranslateType(RequireAstTy(initializer))
        } else {
            chirTy.TranslateType(RequireAstTy(decl))
        }
        let funcDef = if (let Some(cachedFunc) <-
            deserializedFuncs.get(GLOBAL_VALUE_PREFIX + mangledName)) {
            // The specific initializer can have a different concrete type from the common initializer.
            var row = types.ReadFunction(cachedFunc)
            let sig = row.signature
            row.signature = types.WithModal(types.GetFuncTy(ParamTypesOf(types, sig), returnType,
                hasVarArg: HasVarArg(types, sig), isCFunc: IsCFunc(types, sig)), types.ReadType(sig).modal)
            row.defined = true
            types.SetFunction(cachedFunc, row)
            // A defined common initializer stores its receiver in the body being replaced.
            let receiver = types.TypeArgument(row.signature, 0)
            driver.SetParameters(cachedFunc, [WireParameter(receiver, types.InternString("%0"),
                types.InternString("this"), 0)])
            driver.DiscardCommonBody(cachedFunc)
            driver.SetFunctionLocation(cachedFunc, DebugLocation())
            cachedFunc
        } else {
            let identifier = decl.identifier.Val() + postfix
            let rawMangledName = decl.rawMangleName + postfix
            let packageName = outerDecl.fullPackageName
            let owner = chirTy.TranslateType(RequireAstTy(outerDecl))
            let receiver = if (outerDecl.astKind == ASTKind.STRUCT_DECL) { types.GetRefTy(owner) } else { owner }
            let funcType = types.GetFuncTy([receiver], returnType)
            let loc = TranslateLocationWithoutScope(types, decl.begin, decl.end)
            let customTypeDef = chirTy.GetGlobalNominalCache(outerDecl)
            let newFunc = driver.DeclareFunction(funcType, mangledName, srcCodeIdentifier: identifier,
                rawMangledName: rawMangledName, packageName: packageName)
            driver.SetFunctionLocation(newFunc, loc)
            var row = types.ReadFunction(newFunc)
            row.kind = UInt8(FuncKindIndex(FuncKind.INSTANCEVAR_INIT))
            row.attrBits = ArenaAttr(Attribute.PRIVATE) | ArenaAttr(Attribute.COMPILER_ADD) | ArenaAttr(Attribute.MUT)
            row.defined = true
            types.SetFunction(newFunc, row)
            driver.AddMethod(customTypeDef, newFunc)
            driver.SetParameters(newFunc, [WireParameter(receiver, types.InternString("%0"),
                types.InternString("this"), types.EncodeFunctionLocation(loc))])
            newFunc
        }
        memberInitializers.add((decl, funcDef))
        return Some(funcDef)
    }

    func TranslateVarInit(field: AstVarDecl): Option<FuncId> {
        if (field.initializer.isNone()) { return None }
        return ClearOrCreateVarInitFunc(field)
    }

    private func TranslateVarsInit(decl: AstDecl): Option<FuncId> {
        let fn = ClearOrCreateVarInitFunc(decl) ?? return None
        let def = chirTy.GetGlobalNominalCache(decl)
        let members = DeclarationIds(types, types.ReadDefinition(def).members)
        let byName = HashMap<String, Int64>()
        for (i in 0..members.size) { byName[types.ReadString(types.ReadMember(members[i]).name)] = i }
        for (item in AstGetVarsInitializationOrderWithPositions(decl)) {
            let field = item.decl.getOrThrow()
            if (!ShouldTranslateMember(decl, field)) { continue }
            let index = byName[field.identifier.Val()]
            let old = members[index]
            var member = types.ReadMember(old)
            member.initializer = TranslateVarInit(field) ?? ARENA_INVALID_ID
            members[index] = types.AddMember(member)
            if (let Some(extra) <- arena.wireMetadata.members.get(old)) {
                arena.wireMetadata.members[members[index]] = extra
            }
        }
        var row = types.ReadDefinition(def)
        row.members = types.StoreDeclarationIds(members)
        types.SetDefinition(def, row)
        return Some(fn)
    }

    private func Visit(structDecl: AstStructDecl): Unit {
        let def = chirTy.GetGlobalNominalCache(structDecl)
        // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateStructDecl.cpp:21-22.
        SaveAnnotations(arena, arena.wireMetadata.defs, def, CreateAnnoFactoryFuncSig(structDecl, Some(def)))
        SetDefinitionLinkage(def, if (structDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) {
            BasicLinkage.INTERNAL
        } else {
            structDecl.linkage
        })
        SetClassImplementedInterface(def, structDecl)
        for (member in structDecl.GetMemberDeclPtrs()) {
            if (!ShouldTranslateMember(structDecl, member)) {
                continue
            }
            TranslateMemberDecl(def, member)
        }
    }

    private func Visit(classDecl: AstClassDecl): Unit {
        let def = chirTy.GetGlobalNominalCache(classDecl)
        TranslateClassLikeDecl(def, classDecl)
    }

    private func Visit(interfaceDecl: AstInterfaceDecl): Unit {
        let def = chirTy.GetGlobalNominalCache(interfaceDecl)
        var row = types.ReadDefinition(def)
        row.attrBits |= ArenaAttr(Attribute.ABSTRACT)
        types.SetDefinition(def, row)
        TranslateClassLikeDecl(def, interfaceDecl)
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateEnumDecl.cpp:16-32.
    private func SkipConstructorInSpecificMerging(enumDef: DefId, newCtor: AstDecl): Bool {
        CJC_ASSERT(newCtor.astKind == ASTKind.VAR_DECL || newCtor.astKind == ASTKind.FUNC_DECL)
        if (!HasDefAttr(types.ReadDefinition(enumDef), Attribute.DESERIALIZED)) {
            return false
        }
        for (id in DeclarationIds(types, types.ReadDefinition(enumDef).constructors)) {
            if (types.ReadString(types.ReadEnumConstructor(id).mangledName) == newCtor.mangledName) {
                return true
            }
        }
        return false
    }

    private func Visit(enumDecl: AstEnumDecl): Unit {
        let def = chirTy.GetGlobalNominalCache(enumDecl)
        SaveAnnotations(arena, arena.wireMetadata.defs, def, CreateAnnoFactoryFuncSig(enumDecl, Some(def)))
        let constructors = ArrayList<UInt32>(DeclarationIds(types, types.ReadDefinition(def).constructors))
        SetDefinitionLinkage(def, if (enumDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) {
            BasicLinkage.INTERNAL
        } else {
            enumDecl.linkage
        })
        SetClassImplementedInterface(def, enumDecl)
        for (ctor in enumDecl.constructors) {
            CJC_ASSERT(ctor.astKind == ASTKind.VAR_DECL || ctor.astKind == ASTKind.FUNC_DECL)
            if (mergingSpecific && SkipConstructorInSpecificMerging(def, ctor)) {
                continue
            }
            let payloadTypes = ArrayList<ChirTypeId>()
            if (let Some(funcCtor) <- (ctor as AstFuncDecl)) {
                if (let Some(ctorTy) <- funcCtor.GetTy()) {
                    if (let Some(funcTy) <- (ctorTy as AstFuncTy)) {
                        for (paramTy in funcTy.paramTys) {
                            payloadTypes.add(chirTy.TranslateType(paramTy))
                        }
                    }
                }
            }
            var row = ArenaEnumConstructorSlot()
            row.name = types.InternString(ctor.identifier.Val())
            row.mangledName = types.InternString(ctor.mangledName)
            row.payloadTypes = types.StoreDeclarationIds(payloadTypes.toArray())
            row.signature = types.GetFuncTy(payloadTypes.toArray(), types.ReadDefinition(def).typeId)
            constructors.add(types.AddEnumConstructor(row, CreateAnnoFactoryFuncSig(ctor, Some(def))))
        }
        var enumRow = types.ReadDefinition(def)
        enumRow.constructors = types.StoreDeclarationIds(constructors.toArray())
        types.SetDefinition(def, enumRow)
        for (member in enumDecl.members) {
            if (!ShouldTranslateMember(enumDecl, member)) {
                continue
            }
            TranslateMemberDecl(def, member)
        }
    }

    private func Visit(extendDecl: AstExtendDecl): Unit {
        let def = chirTy.GetGlobalNominalCache(extendDecl)
        let extendedType = extendDecl.extendedType ??
            throw IllegalStateException("faithful AST2CHIR ExtendDecl has no extendedType")
        let translated = chirTy.TranslateType(extendedType)
        var row = types.ReadDefinition(def)
        row.extendedType = StripRef(types, translated)
        row.typeId = row.extendedType
        types.SetDefinition(def, row)
        for (member in extendDecl.members) {
            if (member.IsCommonMatchedWithSpecific()) {
                continue
            }
            TranslateMemberDecl(def, member)
        }
        SetClassImplementedInterface(def, extendDecl)
        if (extendDecl.TestAttr(AstAttribute.GENERIC)) {
            let genericDecl = extendDecl.GetGeneric().getOrThrow()
            for (genericTy in genericDecl.typeParameters) {
                if (let Some(paramTy) <- genericTy.GetTy()) {
                    chirTy.TranslateType(paramTy)
                    chirTy.FillGenericArgType((paramTy as AstGenericsTy).getOrThrow())
                }
            }
        }
    }

    private func TranslateClassLikeDecl(def: DefId, decl: AstClassLikeDecl): Unit {
        // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateClassDecl.cpp:48-52.
        SaveAnnotations(arena, arena.wireMetadata.defs, def, CreateAnnoFactoryFuncSig(decl, Some(def)))
        let isImportedInstantiated = decl.TestAttr(AstAttribute.IMPORTED) &&
            decl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)
        SetDefinitionLinkage(def, if (isImportedInstantiated) {
            BasicLinkage.INTERNAL
        } else {
            decl.linkage
        })
        let needInitialSuperClassSetup = !mergingSpecific || !decl.TestAttr(AstAttribute.SPECIFIC) ||
            decl.TestAttr(AstAttribute.IMPORTED) || decl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)
        if (needInitialSuperClassSetup) {
            SetClassSuperClass(def, decl)
            SetClassImplementedInterface(def, decl)
        }
        for (member in decl.GetMemberDeclPtrs()) {
            if (!ShouldTranslateMember(decl, member)) {
                continue
            }
            TranslateMemberDecl(def, member)
        }
    }

    private func DeclaredInDifferentFiles(left: AstDecl, right: AstDecl): Bool {
        if (let Some(leftFile) <- left.curFile) {
            if (let Some(rightFile) <- right.curFile) {
                return !refEq(leftFile, rightFile)
            }
        }
        return false
    }

    internal func ShouldTranslateMember(decl: AstDecl, member: AstDecl): Bool {
        if (!mergingSpecific) {
            return true
        }
        if (decl.TestAttr(AstAttribute.IMPORTED)) {
            return true
        }
        if (!decl.TestAttr(AstAttribute.SPECIFIC)) {
            return true
        }
        if (decl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) {
            return true
        }
        let justIntroducedSpecific = !decl.TestAttr(AstAttribute.IMPORTED) &&
            decl.TestAttr(AstAttribute.SPECIFIC)
        if (mergingSpecific && justIntroducedSpecific && DeclaredInDifferentFiles(decl, member)) {
            return false
        }
        return true
    }

    private func SetClassSuperClass(def: DefId, decl: AstClassLikeDecl): Unit {
        var row = types.ReadDefinition(def)
        if (row.superClass != ARENA_INVALID_ID) {
            return
        }
        if (let Some(astTy) <- decl.GetTy()) {
            if (let Some(classTy) <- (astTy as AstClassTy)) {
                if (let Some(superAstTy) <- classTy.GetSuperClassTy()) {
                    row.superClass = StripAllRefs(types, chirTy.TranslateType(superAstTy))
                    types.SetDefinition(def, row)
                }
            }
        }
    }

    private func SetClassImplementedInterface(def: DefId, decl: AstInheritableDecl): Unit {
        var row = types.ReadDefinition(def)
        let parents = ArrayList<ChirTypeId>(DeclarationIds(types, row.parents))
        if (row.superClass != ARENA_INVALID_ID && !parents.contains(row.superClass)) { parents.add(row.superClass) }
        for (superInterfaceTy in decl.GetStableSuperInterfaceTys()) {
            let ty = StripAllRefs(types, chirTy.TranslateType(superInterfaceTy))
            if (!parents.contains(ty)) { parents.add(ty) }
        }
        row.parents = types.StoreDeclarationIds(parents.toArray())
        types.SetDefinition(def, row)
    }

    private func TranslateMemberDecl(def: DefId, member: AstDecl): Unit {
        if (let Some(propDecl) <- (member as AstPropDecl)) {
            AddPropertyAccessors(def, propDecl)
        } else if (let Some(varDecl) <- (member as AstVarDecl)) {
            AddMemberVarDecl(def, varDecl)
        } else if (let Some(funcDecl) <- (member as AstFuncDecl)) {
            if (types.ReadDefinition(def).kind == UInt8(CustomDefKindIndex(CustomDefKind.TYPE_EXTEND))) {
                AddExtendMethodAndDefaultParamMethods(def, funcDecl)
            } else if (types.ReadDefinition(def).kind == UInt8(CustomDefKindIndex(CustomDefKind.TYPE_CLASS))) {
                TranslateClassLikeMemberFuncDecl(def, funcDecl)
            } else {
                AddMemberMethodToCustomTypeDef(def, funcDecl)
            }
        }
    }

    private func AddMethodIfPresent(def: DefId, funcDecl: AstFuncDecl): Unit {
        if (let Some(value) <- globalSymbolTable.TryGet(funcDecl)) {
            if (let Some(fn) <- value.FunctionId()) {
                driver.AddMethod(def, fn)
            }
        }
    }

    private func AddDefaultParamMethods(def: DefId, funcDecl: AstFuncDecl): Unit {
        let body = match (funcDecl.funcBody) {
            case Some(value2) => value2
            case None => return
        }
        if (body.paramLists.isEmpty()) {
            return
        }
        for (param in body.paramLists[0].params) {
            if (let Some(desugarDecl) <- param.desugarDecl) {
                if (let Some(value) <- globalSymbolTable.TryGet(desugarDecl)) {
                    if (let Some(fn) <- value.FunctionId()) {
                        driver.AddMethod(def, fn)
                    }
                }
            }
        }
    }

    private func AddMemberMethodToCustomTypeDef(def: DefId, funcDecl: AstFuncDecl): Unit {
        if (TranslatorAST.IsStaticInit(funcDecl)) {
            return
        }
        AddMethodIfPresent(def, funcDecl)
        AddDefaultParamMethods(def, funcDecl)
        if (let Some(instFuncs) <- genericFuncMap.Get(funcDecl)) {
            AddMemberFunctionGenericInstantiations(def, instFuncs, funcDecl)
        }
        CreateAnnoFactoryFuncsForFuncDecl(funcDecl, Some(def))
    }

    private func TranslateClassLikeMemberFuncDecl(classDef: DefId, funcDecl: AstFuncDecl): Unit {
        if (SkipMemberFuncInSpecificMerging(classDef, funcDecl)) {
            return
        }
        AddMemberMethodToCustomTypeDef(classDef, funcDecl)
    }

    private func SkipMemberFuncInSpecificMerging(classDef: DefId, funcDecl: AstFuncDecl): Bool {
        if (!opts.IsCompilingCJMPSpecific() || !HasDefAttr(types.ReadDefinition(classDef), Attribute.DESERIALIZED)) {
            return false
        }
        for (method in DeclarationIds(types, types.ReadDefinition(classDef).methods)) {
            if (ArenaSymbolName(types, types.ReadFunction(method).name) == funcDecl.mangledName) {
                if (let Some(instFuncs) <- genericFuncMap.Get(funcDecl)) {
                    AddMemberFunctionGenericInstantiations(classDef, instFuncs, funcDecl)
                }
                return true
            }
        }
        return false
    }

    private func AddMemberFunctionGenericInstantiations(def: DefId, instFuncs: ArrayList<AstFuncDecl>,
        originalDecl: AstFuncDecl): Unit {
        let originalOuterDecl = originalDecl.outerDecl.getOrThrow()
        for (instFunc in instFuncs) {
            CJC_ASSERT(instFunc.outerDecl.getOrThrow() == originalOuterDecl)
            AddMethodIfPresent(def, instFunc)
            AddDefaultParamMethods(def, instFunc)
        }
    }

    private func AddExtendMethodAndDefaultParamMethods(def: DefId, funcDecl: AstFuncDecl): Unit {
        AddMethodIfPresent(def, funcDecl)
        let body = match (funcDecl.funcBody) {
            case Some(value) => value
            case None =>
                AddExtendGenericFuncInstantiations(def, funcDecl, funcDecl)
                CreateAnnoFactoryFuncsForFuncDecl(funcDecl, Some(def))
                return
        }
        if (!body.paramLists.isEmpty()) {
            for (param in body.paramLists[0].params) {
                if (let Some(desugarDecl) <- param.desugarDecl) {
                    AddMethodIfPresent(def, desugarDecl)
                    AddExtendGenericFuncInstantiations(def, desugarDecl, funcDecl)
                }
            }
        }
        AddExtendGenericFuncInstantiations(def, funcDecl, funcDecl)
        CreateAnnoFactoryFuncsForFuncDecl(funcDecl, Some(def))
    }

    private func AddExtendGenericFuncInstantiations(def: DefId, genericFunc: AstFuncDecl,
        originalDecl: AstFuncDecl): Unit {
        let originalOuterDecl = originalDecl.outerDecl.getOrThrow()
        if (let Some(instFuncs) <- genericFuncMap.Get(genericFunc)) {
            for (instFunc in instFuncs) {
                CJC_ASSERT(instFunc.outerDecl.getOrThrow() == originalOuterDecl)
                AddMethodIfPresent(def, instFunc)
            }
        }
    }

    private func AddPropertyAccessors(def: DefId, propDecl: AstPropDecl): Unit {
        if (types.ReadDefinition(def).kind == UInt8(CustomDefKindIndex(CustomDefKind.TYPE_CLASS))) {
            for (getter in propDecl.getters) {
                TranslateClassLikeMemberFuncDecl(def, getter)
            }
            for (setter in propDecl.setters) {
                TranslateClassLikeMemberFuncDecl(def, setter)
            }
        } else {
            for (getter in propDecl.getters) {
                AddMethodIfPresent(def, getter)
                CreateAnnoFactoryFuncsForFuncDecl(getter, Some(def))
            }
            for (setter in propDecl.setters) {
                AddMethodIfPresent(def, setter)
                CreateAnnoFactoryFuncsForFuncDecl(setter, Some(def))
            }
        }
    }

    private func AddMemberVarDecl(def: DefId, decl: AstVarDecl): Unit {
        var row = types.ReadDefinition(def)
        if (decl.TestAttr(AstAttribute.SPECIFIC) && !HasDefAttr(row, Attribute.GENERIC_INSTANTIATED)) { return }
        if (decl.TestAttr(AstAttribute.STATIC)) {
            let id = globalSymbolTable.Get(decl).GlobalIdOf().getOrThrow()
            var global = types.ReadGlobal(id)
            global.owner = def
            types.SetGlobal(id, global)
            row.staticMembers = types.StoreDeclarationIds(DeclarationIds(types, row.staticMembers).concat([id]))
            types.SetDefinition(def, row)
            if (!decl.TestAttr(AstAttribute.IMPORTED) || isSourceImport(decl)) {
                SaveAnnotations(arena, arena.wireMetadata.globals, id, CreateAnnoFactoryFuncSig(decl, Some(def)))
            }
            return
        }
        var member = ArenaMemberSlot()
        let attrs = BuildVarDeclAttr(decl).GetBits()
        member.typeId = chirTy.TranslateType(decl)
        member.attrBits = attrs.GetRawAttrs()
        member.attrHigh = attrs.GetHiAttrs()
        member.name = types.InternString(decl.identifier.Val())
        member.linkageName = types.InternString(decl.rawMangleName)
        member.owner = def
        let id = types.AddMember(member)
        let members = DeclarationIds(types, row.members)
        var replaced = false
        for (i in 0..members.size) {
            let old = types.ReadMember(members[i])
            if (ArenaOptAttr(old.attrBits, old.attrHigh, Attribute.DESERIALIZED) && old.name == member.name) {
                members[i] = id
                replaced = true
                break
            }
        }
        row.members = types.StoreDeclarationIds(if (replaced) { members } else { members.concat([id]) })
        types.SetDefinition(def, row)
        var extra = WireDeclExtra()
        extra.loc = types.EncodeFunctionLocation(TranslateLocation(decl))
        arena.wireMetadata.members[id] = extra
        SaveAnnotations(arena, arena.wireMetadata.members, id, CreateAnnoFactoryFuncSig(decl, Some(def)))
    }

    public func TranslateLocation(node: AstNode): DebugLocation {
        return TranslateLocation(node.begin, node.end)
    }
    public func TranslateLocation(beginPos: AstPosition, endPos: AstPosition): DebugLocation {
        match (beginPos.GetStatus()) {
            case AstPositionStatus.IGNORE => return TranslateFileLocation(beginPos.fileID)
            case _ => ()
        }
        var loc = TranslateLocationWithoutScope(types, beginPos, endPos)
        loc.SetScopeInfo(ArrayList<Int64>([0]))
        return loc
    }

    public func TranslateFileLocation(fileID: UInt64): DebugLocation {
        let fileId = UInt32(fileID)
        return DebugLocation(types.GetSourceFileName(fileId), fileId, Position(), Position())
    }

    private func RequireAstTy(node: AstNode): AstTy {
        return node.GetTy() ??
            throw IllegalStateException("faithful AST2CHIR requires Sema type for ${ASTKindName(node.astKind)}")
    }
}
