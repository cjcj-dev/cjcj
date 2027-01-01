package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::basic.Warningln
import cjcj::sema.NativeFFI.{BodyOf, GetCangjieLibName, GetForeignNameAnnotation, TyOf}
import cjcj::utils.{CJC_ASSERT, FileUtil, OBJECT_NAME}

public class Transpiler {
    private static let DEFAULT_OUTPUT_DIR: String = "objc-gen"
    private static let DEFAULT_OUTPUT_DIR_WARNING: String =
        "default value objc-gen of Objective-C generated sources directory will be changed in" +
        " next Cangjie SDK release"

    private let sourceBody = StringBuilder()
    private let headerBody = StringBuilder()
    private let dependenciesStream = StringBuilder()
    private let sourceImport = StringBuilder()
    private let headerImport = StringBuilder()
    private let staticReferences = StringBuilder()
    private let funcInitialization = StringBuilder()
    private let initialize = StringBuilder()
    private let ctors = StringBuilder()
    private let defaultFuncImpls = StringBuilder()

    private let dependencies = HashSet<Decl>()
    private let typedefs = HashSet<String>()

    private let outputFilePath: String
    private let cjLibOutputPath: String
    private let decl: Decl
    private let ctx: InteropContext

    public init(ctx: InteropContext, declArg: Decl, outputFilePath: String,
        cjLibOutputPath: String) {
        this.ctx = ctx
        this.decl = declArg
        this.outputFilePath = if (outputFilePath.isEmpty()) { DEFAULT_OUTPUT_DIR } else { outputFilePath }
        this.cjLibOutputPath = cjLibOutputPath
        if (outputFilePath.isEmpty()) {
            Warningln(DEFAULT_OUTPUT_DIR_WARNING)
        }
    }

    private func CheckFunction(arg: Decl): Bool {
        if (IsGeneratedMember(arg)) {
            return false
        }
        if (!arg.TestAttr(Attribute.PUBLIC)) {
            return false
        }
        if (arg.astKind == ASTKind.FUNC_DECL &&
            !arg.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.FINALIZER)) {
            return true
        }
        return false
    }

    private func CheckCtor(arg: FuncDecl): Bool {
        return arg.TestAttr(Attribute.PUBLIC) && !IsGeneratedMember(arg) && arg.TestAttr(Attribute.CONSTRUCTOR)
    }

    private func CheckProp(arg: Decl): Bool {
        if (arg.astKind != ASTKind.VAR_DECL && arg.astKind != ASTKind.PROP_DECL) {
            return false
        }
        if (!arg.TestAttr(Attribute.PUBLIC)) {
            return false
        }
        if (ctx.factory.IsGeneratedNativeHandleField(arg)) {
            return false
        }
        return true
    }

    private func CollectDependencies(ty: Ty): Unit {
        if (IsObjCObjectType(ty)) {
            if (IsObjCId(ty)) {
                return
            }
            if (!ty.IsCoreOptionType()) {
                let declTy = Ty.GetDeclOfTy(Some(ty)).getOrThrow()
                if (declTy.identifier.Val() != NameGenerator.GetObjCDeclName(decl)) {
                    dependencies.add(declTy)
                }
            }
        }
        for (typeArg in ty.typeArgs) {
            CollectDependencies(typeArg)
        }
    }

    private func FormatCJLibName(): String {
        var cjLibName = GetCangjieLibName(cjLibOutputPath, decl.fullPackageName, trimmed: false)
        if (!cjLibName.startsWith("lib")) {
            cjLibName = "lib" + cjLibName
        }
        let sharedLibraryExtension = ctx.sharedLibraryExtension
        if (let Some(extIdx) <- cjLibName.lastIndexOf(".")) {
            if (cjLibName[extIdx..] != sharedLibraryExtension) {
                cjLibName += sharedLibraryExtension
            }
        } else {
            cjLibName += sharedLibraryExtension
        }
        return cjLibName
    }

    private func ProcessPreamble(metainfo: EmittableObjCClassMetainfo,
        hasImplicitImplParent: Bool): Unit {
        Emitter.EmitFileImport(sourceImport, metainfo.className)
        Emitter.EmitSourceImport(sourceImport)
        Emitter.EmitHeaderImport(headerImport)
        for (interfaceName in metainfo.interfaces) {
            Emitter.EmitFileImport(headerImport, interfaceName)
        }
        Emitter.EmitInterfaceDeclaration(headerBody, metainfo)
        Emitter.EmitFileImport(headerImport, metainfo.superclassName)
        Emitter.EmitImplementationDeclaration(sourceBody, metainfo)
        Emitter.EmitSyntheticHeaderFunctionDecls(headerBody)
        if (!hasImplicitImplParent) {
            Emitter.EmitSyntheticRefsDealloc(headerBody)
        }
    }

    private func ProcessSuffix(cjLibName: String, metainfo: EmittableObjCClassMetainfo,
        hasImplicitImplParent: Bool): Unit {
        Emitter.EmitAdditionalStaticReferences(staticReferences)
        if (!hasImplicitImplParent) {
            let deleteCJObjectMangledName = ctx.nameGenerator.GenerateDeleteCjObjectName(decl)
            Emitter.EmitDeleteCJObject(defaultFuncImpls, deleteCJObjectMangledName)
            Emitter.EmitDeleteCJObjectInitialization(funcInitialization, deleteCJObjectMangledName)
            Emitter.EmitDealloc(defaultFuncImpls)
        }
        Emitter.EmitInitialize(initialize, cjLibName, metainfo)
    }

    private func ProcessMemberDecls(metainfo: EmittableObjCClassMetainfo,
        classDecl: ClassDecl): Unit {
        let generatedCtors = ArrayList<ArrayList<String>>()
        for (declPtr in decl.GetMemberDecls()) {
            match (declPtr) {
                case funcDecl: FuncDecl where funcDecl.astKind == ASTKind.FUNC_DECL =>
                    if (CheckFunction(funcDecl)) {
                        let funcMeta = GetObjCFuncMetainfo(funcDecl)
                        Emitter.EmitObjCFuncHeaderFunctionDecl(headerBody, funcMeta)
                        Emitter.EmitObjCFuncInitialization(funcInitialization, funcMeta)
                        Emitter.EmitDefaultFunctionImplementation(defaultFuncImpls, funcMeta)
                        CollectDependencies(TyOf(funcDecl))
                    }
                    if (CheckCtor(funcDecl) && let Some(body) <- funcDecl.funcBody && body.retType.isSome()) {
                        let funcMeta = GetObjCCtorMetainfo(classDecl, funcDecl)
                        Emitter.EmitCtor(ctors, funcMeta, metainfo)
                        Emitter.EmitObjCFuncInitialization(funcInitialization, funcMeta)
                        Emitter.EmitObjCFuncHeaderFunctionDecl(headerBody, funcMeta)
                        CollectDependencies(TyOf(funcDecl))
                        generatedCtors.add(funcMeta.selectorComponents)
                    }
                case propDecl: VarDecl =>
                    if (CheckProp(propDecl)) {
                        let propMeta = GetObjCPropMetainfoFromProp(propDecl)
                        Emitter.EmitObjCFuncInitialization(funcInitialization, propMeta.getter)
                        Emitter.EmitDefaultFunctionImplementation(defaultFuncImpls, propMeta.getter)
                        Emitter.EmitProperty(headerBody, propMeta)
                        Emitter.EmitObjCFuncHeaderFunctionDecl(headerBody, propMeta.getter)
                        if (propMeta.isReadwrite) {
                            Emitter.EmitObjCFuncInitialization(funcInitialization, propMeta.setter)
                            Emitter.EmitDefaultFunctionImplementation(defaultFuncImpls, propMeta.setter)
                            Emitter.EmitObjCFuncHeaderFunctionDecl(headerBody, propMeta.setter)
                        }
                        CollectDependencies(TyOf(propDecl))
                    }
                case _ => ()
            }
        }

        for (declPtr in ctx.genDecls) {
            if (declPtr.curFile != decl.curFile || !declPtr.TestAttr(Attribute.C) ||
                declPtr.TestAttr(Attribute.FOREIGN)) {
                continue
            }
            if (let Some(fd) <- (declPtr as FuncDecl) && CheckFunction(fd)) {
                Emitter.EmitObjCFuncStaticReference(staticReferences, GetObjCFuncMetainfo(fd, mangled: true))
            }
        }

        for (dependency in dependencies) {
            let identifier = NameGenerator.GetObjCDeclName(dependency)
            if (dependency.astKind == ASTKind.INTERFACE_DECL) {
                Emitter.EmitForwardDeclarationProtocol(dependenciesStream, identifier)
            } else {
                Emitter.EmitForwardDeclaration(dependenciesStream, identifier)
            }
            Emitter.EmitFileImport(sourceImport, identifier)
        }
        for (typedef in typedefs) {
            Emitter.EmitTypedef(headerImport, typedef)
        }

        for (ctor in ctx.factory.GetAllParentCtors(classDecl)) {
            if (!ctor.TestAttr(Attribute.PUBLIC) && ctor.outerDecl != Some(decl)) {
                continue
            }
            if (IsGeneratedMember(ctor)) {
                continue
            }
            let funcBody = BodyOf(ctor)
            if (funcBody.paramLists[0].params.size > 1 &&
                NameGenerator.GetUserDefinedObjCName(ctor).isNone()) {
                continue
            }
            let selectorComponents = ctx.nameGenerator.GetObjCDeclSelectorComponents(ctor)
            if (generatedCtors.contains(selectorComponents)) {
                continue
            }
            var funcMeta = GetObjCFuncMetainfo(ctor)
            funcMeta.retType = ObjCParamMapper.ID_TYPE
            Emitter.EmitDoesNotRecognizeSelectorCtor(ctors, funcMeta)
            Emitter.EmitObjCFuncHeaderFunctionDecl(headerBody, funcMeta)
            generatedCtors.add(selectorComponents)
        }
    }

    public func Generate(): Unit {
        let cjLibName = FormatCJLibName()
        let classDecl = (decl as ClassDecl) ?? throw NoneValueException("Expected Objective-C class")
        let metainfo = GetObjCClassMetainfo(classDecl)
        let hasImplicitImplParent = HasImplSuperClass(classDecl)
        ProcessPreamble(metainfo, hasImplicitImplParent)
        ProcessMemberDecls(metainfo, classDecl)
        ProcessSuffix(cjLibName, metainfo, hasImplicitImplParent)
        WriteToFile()
    }

    private func GetObjCClassMetainfo(classDecl: ClassDecl): EmittableObjCClassMetainfo {
        let className = NameGenerator.GetObjCDeclName(classDecl)
        let superclassName = if (let Some(parent) <- classDecl.GetSuperClassDecl() &&
            parent.identifier.Val() != OBJECT_NAME) {
            NameGenerator.GetObjCDeclName(parent)
        } else {
            ""
        }
        let isFinal = !decl.IsOpen()
        let interfaceNames = ArrayList<String>()
        for (interfaceTy in classDecl.GetSuperInterfaceTys()) {
            if (!IsObjCId(interfaceTy)) {
                interfaceNames.add(NameGenerator.GetObjCDeclName(interfaceTy.decl.getOrThrow()))
            }
        }
        var result = EmittableObjCClassMetainfo()
        result.className = className
        result.superclassName = superclassName
        result.isFinal = isFinal
        result.interfaces = interfaceNames
        return result
    }

    private func GetObjCPropMetainfoFromProp(varDecl: VarDecl): EmittableObjCPropMetainfo {
        var result = EmittableObjCPropMetainfo()
        result.isStatic = varDecl.TestAttr(Attribute.STATIC)
        result.`type` = ObjCParamMapper.MapCJTypeToObjCType(typedefs, TyOf(varDecl))
        result.isReadwrite = varDecl.isVar
        result.name = NameGenerator.GetObjCDeclName(varDecl)
        let varTy = TyOf(varDecl)
        let bridge = IsObjCObjectType(varTy) || IsObjCBlock(varTy)
        result.getter = ObjCParamMapper.GetGetterForProp(result, ctx.nameGenerator.GetObjCGetterName(varDecl),
            ctx.nameGenerator.GetFieldGetterWrapperName(varDecl), bridge)
        if (result.isReadwrite) {
            result.setter = ObjCParamMapper.GetSetterForProp(result, varTy,
                ctx.nameGenerator.GetObjCSetterName(varDecl),
                ctx.nameGenerator.GetFieldSetterWrapperName(varDecl))
        }
        return result
    }

    private func GetObjCFuncMetainfo(funcDecl: FuncDecl, mangled!: Bool = false): EmittableObjCFuncMetainfo {
        var result = EmittableObjCFuncMetainfo()
        result.isStatic = funcDecl.TestAttr(Attribute.STATIC)
        result.selectorComponents = ctx.nameGenerator.GetObjCDeclSelectorComponents(funcDecl)
        result.mangledIdentifier = if (mangled) {
            funcDecl.identifier.Val()
        } else {
            ctx.nameGenerator.GenerateMethodWrapperName(funcDecl)
        }
        result.identifier = result.selectorComponents[0]
        let retTy = FunctionTypeOf(funcDecl).retTy
        result.retType = ObjCParamMapper.MapCJTypeToObjCType(typedefs, retTy)
        let funcBody = BodyOf(funcDecl)
        result.paramsDecl = ObjCParamMapper.GenerateFuncParamLists(typedefs, funcBody.paramLists,
            result.selectorComponents, format: FunctionListFormat.DECLARATION,
            `type`: if (result.isStatic) { ObjCFunctionType.STATIC } else { ObjCFunctionType.INSTANCE },
            hasForeignNameAnno: GetForeignNameAnnotation(funcDecl).isSome())
        let params = funcBody.paramLists[0].params
        result.paramStaticRef = if (params.isEmpty()) {
            "()"
        } else {
            JoinVec<FuncParam>(params,
                {param: FuncParam => ObjCParamMapper.MapCJTypeToObjCType(typedefs, TyOf(param))},
                sep: ",", pre: "(", suf: ")", force: false)
        }
        result.callingParams = JoinVec<FuncParam>(params,
            {param: FuncParam => param.identifier.Val()}, sep: ", ", pre: ", ", suf: "", force: false)
        result.convertedParams = ObjCParamMapper.ConvertParamsListToArgsListToString(funcBody.paramLists,
            !result.isStatic)
        result.bridge = IsObjCObjectType(retTy) || IsObjCBlock(retTy)
        return result
    }

    private func GetObjCCtorMetainfo(owner: ClassDecl, funcDecl: FuncDecl): EmittableObjCFuncMetainfo {
        var result = EmittableObjCFuncMetainfo()
        let ctor = GetObjCImplRegDataCtor(owner, funcDecl).getOrThrow()
        let selectorComponents = ctx.nameGenerator.GetObjCDeclSelectorComponents(funcDecl)
        CJC_ASSERT(!selectorComponents.isEmpty())
        let cjWrapperName = ctx.nameGenerator.GenerateInitCjObjectName(ctor)
        result.isStatic = funcDecl.TestAttr(Attribute.STATIC)
        result.selectorComponents = selectorComponents
        result.mangledIdentifier = cjWrapperName
        result.identifier = selectorComponents[0]
        result.retType = ObjCParamMapper.ID_TYPE
        let funcBody = BodyOf(funcDecl)
        result.paramsDecl = ObjCParamMapper.GenerateFuncParamLists(typedefs, funcBody.paramLists,
            selectorComponents, format: FunctionListFormat.DECLARATION,
            `type`: if (result.isStatic) { ObjCFunctionType.STATIC } else { ObjCFunctionType.INSTANCE },
            hasForeignNameAnno: GetForeignNameAnnotation(funcDecl).isSome())
        let params = funcBody.paramLists[0].params
        result.paramStaticRef = JoinVec<FuncParam>(params,
            {param: FuncParam => ObjCParamMapper.MapCJTypeToObjCType(typedefs, TyOf(param))},
            sep: ",", pre: "(", suf: ")", force: false)
        result.callingParams = JoinVec<FuncParam>(params,
            {param: FuncParam => ObjCParamMapper.GenerateArgumentCast(TyOf(param),
                param.identifier.Val())}, sep: ", ", pre: ", ", suf: "", force: false)
        result.bridge = false
        return result
    }

    private func WriteToFile(): Unit {
        WriteToHeader(Emitter.GENERATED_FILE_PREAMBULE + headerImport.toString() + dependenciesStream.toString() + headerBody.toString() + Emitter.END)
        WriteToSource(Emitter.GENERATED_FILE_PREAMBULE + sourceImport.toString() + staticReferences.toString() + sourceBody.toString() +
            ctors.toString() + initialize.toString() + defaultFuncImpls.toString() + Emitter.END)
    }

    private func WriteToHeader(content: String): Unit {
        let objCDeclName = NameGenerator.GetObjCDeclName(decl)
        FileUtil.WriteToFile(FileUtil.JoinPath(outputFilePath, objCDeclName + ".h"), content)
    }

    private func WriteToSource(content: String): Unit {
        let objCDeclName = NameGenerator.GetObjCDeclName(decl)
        FileUtil.WriteToFile(FileUtil.JoinPath(outputFilePath, objCDeclName + ".m"), content)
    }
}
