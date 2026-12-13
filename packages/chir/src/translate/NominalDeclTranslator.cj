package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*

import cjcj::utils.{CJC_ASSERT}
import cjcj::option.{EnvironmentType, GlobalOptions}
import cjcj::mangle.{DecimalToManglingNumber, MANGLE_COUNT_PREFIX}
import cjcj::mangle.MANGLE_SUFFIX as MANGLE_ANNOTATION_SUFFIX
import cjcj::basic.Linkage as BasicLinkage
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
import cjcj::ast.FuncParam as AstFuncParam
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
    private let builder: CHIRBuilder
    private let chirTy: CHIRType
    private let globalSymbolTable: FaithfulAST2CHIRNodeMap
    private let deserializedVals: HashMap<String, Value>
    private let opts: GlobalOptions
    private let isSourceImport: (AstDecl) -> Bool
    private let annoFactoryFuncs: ArrayList<(AstDecl, Function)>
    private let isComputingAnnos: Bool
    private let initFuncsForAnnoFactory: ArrayList<Function>
    private let memberInitializers: ArrayList<(AstDecl, Function)>
    private let annotationFuncMap = HashMap<AstDecl, AnnoInfo>()
    private var genericFuncMap = GenericFuncMap()
    private prop mergingSpecific: Bool { get() { opts.IsCompilingCJMPSpecific() } }

    init(builder: CHIRBuilder, chirTy: CHIRType, globals: FaithfulAST2CHIRNodeMap,
        deserializedVals!: HashMap<String, Value>, opts!: GlobalOptions = GlobalOptions(),
        isSourceImport!: (AstDecl) -> Bool = { decl => decl.IsConst() },
        annoFactoryFuncs!: ArrayList<(AstDecl, Function)> = ArrayList<(AstDecl, Function)>(),
        isComputingAnnos!: Bool = false, initFuncsForAnnoFactory!: ArrayList<Function> = ArrayList<Function>(),
        memberInitializers!: ArrayList<(AstDecl, Function)> = ArrayList<(AstDecl, Function)>()) {
        this.builder = builder
        this.chirTy = chirTy
        this.globalSymbolTable = globals
        this.deserializedVals = deserializedVals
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

    public func TranslateCustomAnnoInstanceSig(expr: AstExpr, funcDef: Function, index: Int64): GlobalVar {
        var name = funcDef.GetIdentifierWithoutPrefix()
        CJC_ASSERT(name.size > 3)
        name = name[0..3] + "O" + name[4..]
        name += MANGLE_COUNT_PREFIX
        name += DecimalToManglingNumber(index.toString())
        let varName = name + MANGLE_ANNOTATION_SUFFIX
        let globalVar = builder.CreateGlobalVar(builder.context.GetRefTy(chirTy.TranslateType(RequireAstTy(expr))),
            varName, srcCodeIdentifier: varName, packageName: funcDef.GetPackageName())
        globalVar.EnableAttr(Attribute.COMPILER_ADD)
        globalVar.EnableAttr(Attribute.CONST)
        globalVar.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        let initName = name + "iiHv"
        let initFunc = builder.CreateFunction(builder.context.GetFuncTy(ArrayList<Type>(), builder.context.GetUnitTy()),
            initName, srcCodeIdentifier: initName, packageName: funcDef.GetPackageName())
        initFunc.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initFunc.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        initFunc.EnableAttr(Attribute.CONST)
        initFunc.EnableAttr(Attribute.COMPILER_ADD)
        initFunc.EnableAttr(Attribute.INITIALIZER)
        initFunc.EnableAttr(Attribute.NO_INLINE)
        initFunc.EnableAttr(Attribute.NO_REFLECT_INFO)
        initFuncsForAnnoFactory.add(initFunc)
        initFunc.InitBody(builder.CreateBlockGroup(initFunc))
        globalVar.SetInitFunc(initFunc)
        return globalVar
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateAnnotation.cpp:70-80.
    public func TranslateAnnotationsArraySig(annotations: AstArrayLit, funcDef: Function): ArrayList<GlobalVar> {
        let result = ArrayList<GlobalVar>()
        var index: Int64 = 0
        for (child in annotations.children) {
            if (!(isComputingAnnos && child.TestAttr(AstAttribute.NO_REFLECT_INFO))) {
                result.add(TranslateCustomAnnoInstanceSig(child, funcDef, index))
            }
            index++
        }
        return result
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateAnnotation.cpp:175-237.
    public func CreateAnnoFactoryFuncSig(decl: AstDecl, parent: Option<CustomTypeDef>): AnnoInfo {
        let annotations = decl.annotationsArray
        if (decl.TestAttr(AstAttribute.IMPORTED) || annotations.isNone() ||
            annotations.getOrThrow().children.isEmpty() || decl.TestAttr(AstAttribute.SPECIFIC) ||
            opts.disableReflection) {
            return AnnoInfo()
        }
        if (opts.target.env == EnvironmentType.OHOS && parent.isSome() &&
            parent.getOrThrow().GetCustomKind() == CustomDefKind.TYPE_ENUM) {
            return AnnoInfo()
        }
        if (let Some(info) <- annotationFuncMap.get(decl)) {
            return info
        }
        let annotationsArray = annotations.getOrThrow()
        let returnType = chirTy.TranslateType(RequireAstTy(annotationsArray))
        let funcType = builder.context.GetFuncTy(ArrayList<Type>(), returnType)
        let loc = TranslateLocation(annotationsArray.children[0])
        let mangledName = GenerateAnnotationFuncMangleName(decl.mangledName)
        if (opts.chirDebugOptimizer) {
            println("The annotation factory function of " + GetIdentifierToPrint(decl) + " in the line " +
                decl.begin.line.toString() + " is " + mangledName)
        }
        let funcDef = builder.CreateFunction(funcType, mangledName, srcCodeIdentifier: mangledName,
            packageName: decl.fullPackageName)
        funcDef.SetDebugLocation(loc)
        funcDef.SetFuncKind(FuncKind.ANNOFACTORY_FUNC)
        funcDef.EnableAttr(Attribute.CONST)
        funcDef.EnableAttr(Attribute.COMPILER_ADD)
        funcDef.InitBody(builder.CreateBlockGroup(funcDef))
        annoFactoryFuncs.add((decl, funcDef))
        if (let Some(parentDef) <- parent) {
            parentDef.AddMethod(funcDef)
            funcDef.EnableAttr(Attribute.STATIC)
        }
        funcDef.Set<AnnoFactoryInfo, ArrayList<GlobalVar>>(TranslateAnnotationsArraySig(annotationsArray, funcDef))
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
            annoInstances.add(CustomAnnoInstance(annoClassDecl.identifier.GetRawText(), paramValues,
                TranslateLocation(element)))
        }
        let annoInfo = AnnoInfo(mangledName, annoInstances)
        annotationFuncMap[decl] = annoInfo
        return annoInfo
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/Translator.h:424-427.
    private func CreateAnnotationInfo(decl: AstDecl, value: GlobalValue,
        parent: Option<CustomTypeDef>): Unit {
        value.SetAnnoInfo(CreateAnnoFactoryFuncSig(decl, parent))
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/Translator.h:424-427.
    private func CreateAnnotationInfo(decl: AstDecl, value: CustomTypeDef,
        parent: Option<CustomTypeDef>): Unit {
        value.SetAnnoInfo(CreateAnnoFactoryFuncSig(decl, parent))
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateAnnotation.cpp:242-245.
    public func CreateParamAnnotationInfo(astParam: AstFuncParam, chirParam: Parameter,
        parent: Option<CustomTypeDef>): Unit {
        chirParam.SetAnnoInfo(CreateAnnoFactoryFuncSig(astParam, parent))
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateAnnotation.cpp:247-262.
    public func CreateAnnoFactoryFuncsForFuncDecl(funcDecl: AstFuncDecl,
        parent: Option<CustomTypeDef>): Unit {
        if (funcDecl.TestAttr(AstAttribute.IMPORTED)) {
            return
        }
        let funcBody = funcDecl.funcBody.getOrThrow()
        CJC_ASSERT(!funcBody.paramLists.isEmpty())
        let params = funcBody.paramLists[0].params
        let funcDef = (globalSymbolTable.Get(funcDecl) as Function).getOrThrow()
        let annotatedDecl: AstDecl = if (let Some(propDecl) <- funcDecl.propDecl) {
            propDecl
        } else {
            funcDecl
        }
        CreateAnnotationInfo(annotatedDecl, funcDef, parent)
        let offset: Int64 = if (params.size == funcDef.GetNumOfParams()) { 0 } else { 1 }
        var index: Int64 = 0
        while (index < params.size) {
            CreateParamAnnotationInfo(params[index], funcDef.GetParam(index + offset), parent)
            index++
        }
    }

    public func CreateClassStructDeclVarInit(decl: AstDecl): Unit {
        CJC_ASSERT(decl.astKind == ASTKind.CLASS_DECL || decl.astKind == ASTKind.STRUCT_DECL)
        let def = chirTy.GetGlobalNominalCache(decl)
        def.SetVarInitializationFunc(TranslateVarsInit(decl))
    }

    private func ClearOrCreateVarInitFunc(decl: AstDecl): Option<Function> {
        let postfix = "$varInit"
        let outerDecl = decl.outerDecl ?? decl
        if (outerDecl.TestAttr(AstAttribute.IMPORTED) ||
            !outerDecl.TestAnyAttr(AstAttribute.COMMON, AstAttribute.SPECIFIC)) {
            return None
        }

        let mangledName = decl.mangledName + postfix
        let returnType = if (refEq(decl, outerDecl)) {
            builder.context.GetUnitTy()
        } else if ((let Some(varDecl) <- (decl as AstVarDecl)) &&
            (let Some(initializer) <- varDecl.initializer)) {
            chirTy.TranslateType(RequireAstTy(initializer))
        } else {
            chirTy.TranslateType(RequireAstTy(decl))
        }
        let funcDef = if (let Some(cachedFunc) <-
            TryGetFromCache<Function>(GLOBAL_VALUE_PREFIX + mangledName, deserializedVals)) {
            // The specific initializer can have a different concrete type from the common initializer.
            let oldType = TranslatorAST.RequireFuncType(cachedFunc.GetType().getOrThrow())
            cachedFunc.SetType(builder.context.GetFuncTy(oldType.GetParamTypes(), returnType,
                hasVarLenParam: oldType.HasVarArg(), isCFunc: oldType.IsCFunc(), modal: oldType.GetModalInfo()))
            ChirArenaImporter.ReleaseLegacyBody(cachedFunc)
            cachedFunc.SetDebugLocation(DebugLocation())
            cachedFunc
        } else {
            let identifier = decl.identifier.Val() + postfix
            let rawMangledName = decl.rawMangleName + postfix
            let packageName = outerDecl.fullPackageName
            let params = ArrayList<Type>()
            var funcType = builder.context.GetFuncTy(params, returnType)
            funcType = AdjustVarInitType(funcType, outerDecl, builder, chirTy)
            let loc = TranslateLocationWithoutScope(builder.context, decl.begin, decl.end)
            let customTypeDef = chirTy.GetGlobalNominalCache(outerDecl)
            let newFunc = builder.CreateFunction(funcType, mangledName, srcCodeIdentifier: identifier,
                rawMangledName: rawMangledName, packageName: packageName)
            newFunc.SetDebugLocation(loc)
            customTypeDef.AddMethod(newFunc)
            newFunc.SetFuncKind(FuncKind.INSTANCEVAR_INIT)
            newFunc.EnableAttr(Attribute.PRIVATE)
            newFunc.EnableAttr(Attribute.COMPILER_ADD)
            newFunc.EnableAttr(Attribute.MUT)
            let thisParam = builder.CreateParameter(funcType.GetParamTypes()[0], loc, newFunc)
            thisParam.SetSrcCodeIdentifier("this")
            newFunc
        }
        funcDef.InitBody(builder.CreateBlockGroup(funcDef))
        memberInitializers.add((decl, funcDef))
        return Some(funcDef)
    }

    func TranslateVarInit(field: AstVarDecl): Option<Function> {
        if (field.initializer.isNone()) { return None }
        return ClearOrCreateVarInitFunc(field)
    }

    private func TranslateVarsInit(decl: AstDecl): Option<Function> {
        let fn = ClearOrCreateVarInitFunc(decl) ?? return None
        let def = chirTy.GetGlobalNominalCache(decl)
        let members = def.GetDirectInstanceVars()
        let byName = HashMap<String, MemberVarInfo>()
        for (member in members) { byName[member.name] = member }
        for (item in AstGetVarsInitializationOrderWithPositions(decl)) {
            let field = item.decl.getOrThrow()
            if (ShouldTranslateMember(decl, field)) {
                byName[field.identifier.Val()].initializerFunc = TranslateVarInit(field)
            }
        }
        def.SetDirectInstanceVars(members)
        return Some(fn)
    }

    private func Visit(structDecl: AstStructDecl): Unit {
        let def = RequireStructDef(chirTy.GetGlobalNominalCache(structDecl))
        // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateStructDecl.cpp:21-22.
        CreateAnnotationInfo(structDecl, def, Some(def))
        if (let Some(astTy) <- structDecl.GetTy()) {
            def.SetType(TranslatorAST.RequireStructType(chirTy.TranslateType(astTy)))
        }
        def.SetLinkTypeInfo(if (structDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) {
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
        let def = RequireClassDef(chirTy.GetGlobalNominalCache(classDecl))
        TranslateClassLikeDecl(def, classDecl)
    }

    private func Visit(interfaceDecl: AstInterfaceDecl): Unit {
        let def = RequireClassDef(chirTy.GetGlobalNominalCache(interfaceDecl))
        def.EnableAttr(Attribute.ABSTRACT)
        TranslateClassLikeDecl(def, interfaceDecl)
    }

    // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateEnumDecl.cpp:16-32.
    private func SkipConstructorInSpecificMerging(enumDef: EnumDef, newCtor: AstDecl): Bool {
        CJC_ASSERT(newCtor.astKind == ASTKind.VAR_DECL || newCtor.astKind == ASTKind.FUNC_DECL)
        if (!enumDef.TestAttr(Attribute.DESERIALIZED)) {
            return false
        }
        for (ctor in enumDef.GetCtors()) {
            if (ctor.mangledName == newCtor.mangledName) {
                return true
            }
        }
        return false
    }

    private func Visit(enumDecl: AstEnumDecl): Unit {
        let def = RequireEnumDef(chirTy.GetGlobalNominalCache(enumDecl))
        CreateAnnotationInfo(enumDecl, def, Some(def))
        def.SetNonExhaustive(enumDecl.hasEllipsis)
        if (let Some(astTy) <- enumDecl.GetTy()) {
            def.SetType(RequireEnumType(chirTy.TranslateType(astTy)))
        }
        def.SetLinkTypeInfo(if (enumDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) {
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
            let payloadTypes = ArrayList<Type>()
            if (let Some(funcCtor) <- (ctor as AstFuncDecl)) {
                if (let Some(ctorTy) <- funcCtor.GetTy()) {
                    if (let Some(funcTy) <- (ctorTy as AstFuncTy)) {
                        for (paramTy in funcTy.paramTys) {
                            payloadTypes.add(chirTy.TranslateType(paramTy))
                        }
                    }
                }
            }
            var ctorFuncType: Option<FuncType> = None
            if (let Some(customTy) <- def.GetType()) {
                if (let Some(enumTy) <- (customTy as EnumType)) {
                    ctorFuncType = Some(builder.context.GetFuncTy(payloadTypes, enumTy))
                }
            }
            def.AddCtor(EnumCtorInfo(ctor.identifier.Val(), payloadTypes,
                mangledName: ctor.mangledName, funcType: ctorFuncType,
                annoInfo: CreateAnnoFactoryFuncSig(ctor, Some(def))))
        }
        for (member in enumDecl.members) {
            if (!ShouldTranslateMember(enumDecl, member)) {
                continue
            }
            TranslateMemberDecl(def, member)
        }
    }

    private func Visit(extendDecl: AstExtendDecl): Unit {
        let def = RequireExtendDef(chirTy.GetGlobalNominalCache(extendDecl))
        let extendedType = extendDecl.extendedType ??
            throw IllegalStateException("faithful AST2CHIR ExtendDecl has no extendedType")
        let translated = chirTy.TranslateType(extendedType)
        let extendedTy = if (let Some(refTy) <- (translated as RefType)) {
            refTy.GetBaseType()
        } else {
            translated
        }
        def.SetExtendedType(extendedTy)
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
                    chirTy.FillGenericArgType((paramTy as AstGenericsTy).getOrThrow())
                }
            }
        }
    }

    private func TranslateClassLikeDecl(def: ClassDef, decl: AstClassLikeDecl): Unit {
        // C++: CHIR/AST2CHIR/TranslateASTNode/TranslateClassDecl.cpp:48-52.
        CreateAnnotationInfo(decl, def, Some(def))
        if (let Some(astTy) <- decl.GetTy()) {
            let classTy = UnwrapClassType(chirTy.TranslateType(astTy))
            def.SetType(classTy)
        }
        let isImportedInstantiated = decl.TestAttr(AstAttribute.IMPORTED) &&
            decl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)
        def.SetLinkTypeInfo(if (isImportedInstantiated) {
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

    private func SetClassSuperClass(def: ClassDef, decl: AstClassLikeDecl): Unit {
        if (def.GetSuperClassTy().isSome()) {
            return
        }
        if (let Some(astTy) <- decl.GetTy()) {
            if (let Some(classTy) <- (astTy as AstClassTy)) {
                if (let Some(superAstTy) <- classTy.GetSuperClassTy()) {
                    def.SetSuperClassTy(UnwrapClassType(chirTy.TranslateType(superAstTy)))
                }
            }
        }
    }

    private func SetClassImplementedInterface(def: CustomTypeDef, decl: AstInheritableDecl): Unit {
        for (superInterfaceTy in decl.GetStableSuperInterfaceTys()) {
            def.AddImplementedInterfaceTy(UnwrapClassType(chirTy.TranslateType(superInterfaceTy)))
        }
    }

    private func TranslateMemberDecl(def: CustomTypeDef, member: AstDecl): Unit {
        if (let Some(propDecl) <- (member as AstPropDecl)) {
            AddPropertyAccessors(def, propDecl)
        } else if (let Some(varDecl) <- (member as AstVarDecl)) {
            AddMemberVarDecl(def, varDecl)
        } else if (let Some(funcDecl) <- (member as AstFuncDecl)) {
            if (let Some(extendDef) <- (def as ExtendDef)) {
                AddExtendMethodAndDefaultParamMethods(extendDef, funcDecl)
            } else if (let Some(classDef) <- (def as ClassDef)) {
                TranslateClassLikeMemberFuncDecl(classDef, funcDecl)
            } else {
                AddMemberMethodToCustomTypeDef(def, funcDecl)
            }
        }
    }

    private func AddMethodIfPresent(def: CustomTypeDef, funcDecl: AstFuncDecl): Unit {
        if (let Some(value) <- globalSymbolTable.TryGet(funcDecl)) {
            if (let Some(fn) <- (value as Function)) {
                def.AddMethod(fn)
            }
        }
    }

    private func AddDefaultParamMethods(def: CustomTypeDef, funcDecl: AstFuncDecl): Unit {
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
                    if (let Some(fn) <- (value as Function)) {
                        def.AddMethod(fn)
                    }
                }
            }
        }
    }

    private func AddMemberMethodToCustomTypeDef(def: CustomTypeDef, funcDecl: AstFuncDecl): Unit {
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

    private func TranslateClassLikeMemberFuncDecl(classDef: ClassDef, funcDecl: AstFuncDecl): Unit {
        if (SkipMemberFuncInSpecificMerging(classDef, funcDecl)) {
            return
        }
        AddMemberMethodToCustomTypeDef(classDef, funcDecl)
    }

    private func SkipMemberFuncInSpecificMerging(classDef: ClassDef, funcDecl: AstFuncDecl): Bool {
        if (!opts.IsCompilingCJMPSpecific() || !classDef.TestAttr(Attribute.DESERIALIZED)) {
            return false
        }
        for (method in classDef.GetMethods()) {
            if (method.GetIdentifierWithoutPrefix() == funcDecl.mangledName) {
                if (let Some(instFuncs) <- genericFuncMap.Get(funcDecl)) {
                    AddMemberFunctionGenericInstantiations(classDef, instFuncs, funcDecl)
                }
                return true
            }
        }
        return false
    }

    private func AddMemberFunctionGenericInstantiations(def: CustomTypeDef, instFuncs: ArrayList<AstFuncDecl>,
        originalDecl: AstFuncDecl): Unit {
        let originalOuterDecl = originalDecl.outerDecl.getOrThrow()
        for (instFunc in instFuncs) {
            CJC_ASSERT(instFunc.outerDecl.getOrThrow() == originalOuterDecl)
            AddMethodIfPresent(def, instFunc)
            AddDefaultParamMethods(def, instFunc)
        }
    }

    private func AddExtendMethodAndDefaultParamMethods(def: ExtendDef, funcDecl: AstFuncDecl): Unit {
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

    private func AddExtendGenericFuncInstantiations(def: ExtendDef, genericFunc: AstFuncDecl,
        originalDecl: AstFuncDecl): Unit {
        let originalOuterDecl = originalDecl.outerDecl.getOrThrow()
        if (let Some(instFuncs) <- genericFuncMap.Get(genericFunc)) {
            for (instFunc in instFuncs) {
                CJC_ASSERT(instFunc.outerDecl.getOrThrow() == originalOuterDecl)
                AddMethodIfPresent(def, instFunc)
            }
        }
    }

    private func AddPropertyAccessors(def: CustomTypeDef, propDecl: AstPropDecl): Unit {
        if (let Some(classDef) <- (def as ClassDef)) {
            for (getter in propDecl.getters) {
                TranslateClassLikeMemberFuncDecl(classDef, getter)
            }
            for (setter in propDecl.setters) {
                TranslateClassLikeMemberFuncDecl(classDef, setter)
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

    private func AddMemberVarDecl(def: CustomTypeDef, decl: AstVarDecl): Unit {
        if (decl.TestAttr(AstAttribute.SPECIFIC) && !def.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
            return
        }
        if (decl.TestAttr(AstAttribute.STATIC)) {
            let globalVar = (globalSymbolTable.Get(decl) as GlobalVar).getOrThrow()
            def.AddStaticMemberVar(globalVar)
            if (!decl.TestAttr(AstAttribute.IMPORTED) || isSourceImport(decl)) {
                CreateAnnotationInfo(decl, globalVar, Some(def))
            }
            return
        }
        let memberTy = chirTy.TranslateType(decl)
        let memberInfo = MemberVarInfo(decl.identifier.Val(), memberTy, isStatic: false,
            isReadOnly: decl.IsConst(), rawMangledName: decl.rawMangleName)
        memberInfo.attributeInfo = BuildVarDeclAttr(decl)
        memberInfo.loc = TranslateLocation(decl)
        memberInfo.annoInfo = CreateAnnoFactoryFuncSig(decl, Some(def))
        memberInfo.outerDef = Some(def)
        let memberVars = def.GetDirectInstanceVars()
        var index: Int64 = 0
        while (index < memberVars.size) {
            if (memberVars[index].TestAttr(Attribute.DESERIALIZED) &&
                memberVars[index].name == decl.identifier.Val()) {
                memberVars[index] = memberInfo
                def.SetDirectInstanceVars(memberVars)
                return
            }
            index++
        }
        def.AddInstanceVar(memberInfo)
    }

    public func TranslateLocation(node: AstNode): DebugLocation {
        return TranslateLocation(node.begin, node.end)
    }
    public func TranslateLocation(beginPos: AstPosition, endPos: AstPosition): DebugLocation {
        match (beginPos.GetStatus()) {
            case AstPositionStatus.IGNORE => return TranslateFileLocation(beginPos.fileID)
            case _ => ()
        }
        var loc = TranslateLocationWithoutScope(builder.context, beginPos, endPos)
        loc.SetScopeInfo(ArrayList<Int64>([0]))
        return loc
    }

    public func TranslateFileLocation(fileID: UInt64): DebugLocation {
        let fileId = UInt32(fileID)
        return DebugLocation(builder.context.GetSourceFileName(fileId), fileId, Position(), Position())
    }

    private func UnwrapClassType(ty: Type): ClassType {
        if (let Some(refTy) <- (ty as RefType)) {
            if (let Some(classTy) <- (refTy.GetBaseType() as ClassType)) {
                return classTy
            }
        }
        if (let Some(classTy) <- (ty as ClassType)) {
            return classTy
        }
        throw IllegalStateException("faithful AST2CHIR expected class type, got ${ty.ToString()}")
    }
    private func RequireAstTy(node: AstNode): AstTy {
        return node.GetTy() ??
            throw IllegalStateException("faithful AST2CHIR requires Sema type for ${ASTKindName(node.astKind)}")
    }
    private func RequireStructDef(def: CustomTypeDef): StructDef {
        return (def as StructDef) ?? throw IllegalStateException("faithful AST2CHIR expected StructDef")
    }

    private func RequireClassDef(def: CustomTypeDef): ClassDef {
        return (def as ClassDef) ?? throw IllegalStateException("faithful AST2CHIR expected ClassDef")
    }

    private func RequireEnumDef(def: CustomTypeDef): EnumDef {
        return (def as EnumDef) ?? throw IllegalStateException("faithful AST2CHIR expected EnumDef")
    }

    private func RequireExtendDef(def: CustomTypeDef): ExtendDef {
        return (def as ExtendDef) ?? throw IllegalStateException("faithful AST2CHIR expected ExtendDef")
    }

    private func RequireEnumType(ty: Type): EnumType {
        return (ty as EnumType) ?? throw IllegalStateException("faithful AST2CHIR expected EnumType")
    }

}
