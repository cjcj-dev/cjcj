package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::basic.Linkage
import cjcj::sema.{CreateThrowException, GenerateTypeMapping, TypeManager}
import cjcj::sema.NativeFFI.{CreateCall, CreateThisRef, CreateType, CreateUnitType, GetStringDecl, WithinFile,
    INIT_IDENT}
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, CJC_NULLPTR_CHECK, GET_OBJ_C_CLASS_IDENT, NATIVE_HANDLE_GETTER_IDENT,
    NATIVE_HANDLE_IDENT, NATIVE_HANDLE_MARKER, REGISTRY_ID_IDENT}

// C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:38.
private let FINALIZER_IDENT: String = "~init"

// Upstream 0d3c5230, ASTFactory.cpp:39: pointer + ObjC-incompatible marker.
private let INTERNAL_CTOR_PARAMS: Int64 = 2

extend ASTFactory {
    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1449-1470.
    public func IsGeneratedBaseCtor(decl: Decl): Bool {
        let ctor = (decl as FuncDecl) ?? return false
        if (!ctor.TestAttr(Attribute.CONSTRUCTOR)) { return false }
        let body = ctor.funcBody ?? return false
        if (body.paramLists.isEmpty()) { return false }
        let params = body.paramLists[0].params
        match (params.size) {
            case 1 => params[0].identifier == NATIVE_HANDLE_IDENT
            case _ => params.size == INTERNAL_CTOR_PARAMS && params[0].identifier == NATIVE_HANDLE_IDENT &&
                params[1].identifier == NATIVE_HANDLE_MARKER
        }
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1500-1520.
    public func GetGeneratedBaseCtor(decl: Decl): Option<FuncDecl> {
        CJC_ASSERT(decl.astKind == ASTKind.CLASS_DECL)
        let declTy = decl.GetTy().getOrThrow()
        CJC_ASSERT(IsObjCMirror(declTy) || IsObjCImpl(declTy) ||
            IsObjCMirrorInterfaceHandleWrapper(declTy))
        if (IsObjCImpl(decl)) {
            let superClass = (decl as ClassDecl).getOrThrow().GetSuperClassDecl()
            CJC_NULLPTR_CHECK(superClass)
            return GetGeneratedBaseCtor(superClass.getOrThrow())
        }
        for (member in decl.GetMemberDeclPtrs()) {
            if (let Some(funcDecl) <- (member as FuncDecl) && IsGeneratedBaseCtor(funcDecl)) {
                return Some(funcDecl)
            }
        }
        CJC_ABORT()
        return None
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1343-1370.
    // C++ std::set<Ptr<FuncDecl>> uses an unstable pointer-address order. Cangjie keeps identity uniqueness
    // through HashSet<Decl> and exposes the deterministic inheritance discovery order; consumers must not rely on it.
    public func GetAllParentCtors(target: ClassDecl): ArrayList<FuncDecl> {
        let result = ArrayList<FuncDecl>()
        let seen = HashSet<Decl>()
        for (superDecl in target.GetAllSuperDecls()) {
            for (decl in superDecl.GetMemberDecls()) {
                if (IsGeneratedMember(decl) || !decl.TestAttr(Attribute.CONSTRUCTOR)) { continue }
                if (decl.astKind != ASTKind.FUNC_DECL) {
                    // C++ skips the primary constructor, which is already desugared to init.
                    continue
                }
                let funcDecl = (decl as FuncDecl).getOrThrow()
                if (let None <- funcDecl.funcBody) {
                    continue
                }
                if (!seen.contains(funcDecl)) {
                    seen.add(funcDecl)
                    result.add(funcDecl)
                }
            }
        }
        return result
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1322-1327.
    public func CreateThrowOptionalMethodUnimplemented(file: File): ThrowExpr {
        let exceptionDecl = bridge.GetObjCOptionalMethodUnimplementedExceptionDecl()
        CJC_NULLPTR_CHECK(exceptionDecl)
        return CreateThrowException(exceptionDecl.getOrThrow(), ArrayList<Expr>(), file, typeManager)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1329-1334.
    public func CreateThrowUnreachableCodeExpr(file: File): ThrowExpr {
        let exceptionDecl = bridge.GetObjCUnreachableCodeExceptionDecl()
        CJC_NULLPTR_CHECK(exceptionDecl)
        return CreateThrowException(exceptionDecl.getOrThrow(), ArrayList<Expr>(), file, typeManager)
    }

    // Upstream 39ad854f, ASTFactory.cpp:998-1012.
    public func CreateObjCInitException(file: File, cls: ClassLikeDecl): ThrowExpr {
        let exceptionDecl = bridge.GetObjCInitException()
        CJC_NULLPTR_CHECK(exceptionDecl)
        let argTy = GetStringDecl(importManager).GetTy().getOrThrow()
        let className = NameGenerator.GetObjCDeclName(cls)
        let message = "Initialization error: expected " + className + ", got nil."
        let arg = CreateLitConstExpr(LitConstKind.STRING, message, argTy)
        let args = ArrayList<Expr>()
        args.add(arg)
        return CreateThrowException(exceptionDecl.getOrThrow(), args, file, typeManager)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1336-1341.
    public func CreateThrowStaticMethodCallOnInterfaceExpr(file: File): ThrowExpr {
        let exceptionDecl = bridge.GetObjCStaticMethodCallOnIntefaceExceptionDecl()
        CJC_NULLPTR_CHECK(exceptionDecl)
        return CreateThrowException(exceptionDecl.getOrThrow(), ArrayList<Expr>(), file, typeManager)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1372-1402.
    public func CreateBaseCtorDecl(target: ClassDecl): FuncDecl {
        return CreateBaseCtorDecl(target, false)
    }

    public func CreateObjCMirrorBaseCtorDecl(target: ClassDecl): FuncDecl {
        return CreateBaseCtorDecl(target, true)
    }

    private func CreateBaseCtorDecl(target: ClassDecl, withMarker: Bool): FuncDecl {
        let nativeObjCIdTy = bridge.GetNativeObjCIdTy().getOrThrow()
        let param = CreateFuncParam(NATIVE_HANDLE_IDENT, CreateType(nativeObjCIdTy), None, nativeObjCIdTy)
        let ctorParams = ArrayList<FuncParam>()
        ctorParams.add(param)
        if (withMarker) {
            let markerTy = bridge.GetNativeObjCIdMarkerTy().getOrThrow()
            ctorParams.add(CreateFuncParam(NATIVE_HANDLE_MARKER, CreateType(markerTy), None, markerTy))
        }
        let paramTys = ArrayList<Ty>()
        for (p in ctorParams) { paramTys.add(p.GetTy().getOrThrow()) }
        let ctorFuncTy = typeManager.GetFunctionTy(paramTys.toArray(), target.GetTy().getOrThrow())
        // C++ ASTFactory.cpp:1096 moves ctor params; cloning would split later body refs.
        let paramList = CreateFuncParamList(ctorParams, None)
        let ctorNodes = ArrayList<Node>()
        let paramLists = ArrayList<FuncParamList>()
        paramLists.add(paramList)
        let ctorFuncBody = CreateFuncBody(paramLists, CreateRefType(target),
            CreateBlock(ctorNodes, target.GetTy()), ctorFuncTy)
        let ctor = CreateFuncDecl(INIT_IDENT, ctorFuncBody, ctorFuncTy)
        ctor.funcBody.getOrThrow().funcDecl = ctor
        ctor.constructorCall = ConstructorCall.NONE
        ctor.funcBody.getOrThrow().parentClassLike = target
        ctor.EnableAttr(Attribute.PUBLIC)
        ctor.EnableAttr(Attribute.CONSTRUCTOR)
        PutDeclToClassLikeBody(ctor, target)
        return ctor
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1404-1425.
    // Upstream 0d3c5230, ASTFactory.cpp:1352-1355,1528-1540.
    public func CreateNativeHandleMarker(): RefExpr {
        return CreateRefExpr(bridge.GetNativeObjCIdMarkerInstance().getOrThrow())
    }

    public func AddMarkerToCallIfNeeded(callExpr: CallExpr): Unit {
        let ctor = callExpr.resolvedFunction.getOrThrow()
        CJC_ASSERT(ctor.TestAttr(Attribute.CONSTRUCTOR))
        if (HasNativeObjCIdMarkerParam(ctor)) {
            callExpr.args.add(CreateFuncArg(CreateNativeHandleMarker()))
        }
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1434-1437.
    public func IsGeneratedNativeHandleField(decl: Decl): Bool {
        return decl.identifier.Val() == NATIVE_HANDLE_IDENT
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1439-1442.
    public func IsGeneratedGetObjCClassFunction(decl: Decl): Bool {
        return decl.identifier.Val() == GET_OBJ_C_CLASS_IDENT
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1500-1503.
    public func IsGeneratedNativeHandleGetter(decl: Decl): Bool {
        return decl.identifier.Val() == NATIVE_HANDLE_GETTER_IDENT
    }

    public func CreateObjCImplBaseCtorCall(impl: ClassDecl, nativeHandle: Expr, registryId: Expr,
        curFile: Option<File>, withRetain: Retain): CallExpr {
        let ctor = GetObjCImplBaseCtor(impl).getOrThrow()
        let handle = ApplyRetain(WithinFile<Expr>(nativeHandle, curFile), withRetain)
        let call = CreateCall(ctor, curFile.getOrThrow(), handle, registryId)
        AddMarkerToCallIfNeeded(call)
        return call
    }

    public func CreateGetRegistryIdCall(id: Expr): Expr {
        return CreateCall(bridge.GetGetRegistryIdDecl().getOrThrow(), id.curFile.getOrThrow(), id)
    }

    public func CreatePutToRegistryCall(expr: Expr): CallExpr {
        let putToRegistryDecl = bridge.GetPutToRegistryDecl().getOrThrow()
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(expr))
        let retTy = putToRegistryDecl.funcBody.getOrThrow().retType.getOrThrow().GetTy().getOrThrow()
        return CreateCallExpr(CreateRefExpr(putToRegistryDecl), args, Some(putToRegistryDecl), Some(retTy),
            CallKind.CALL_DECLARED_FUNCTION)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1760-1771.
    public func CreateRemoveFromRegistryCall(registryId: Expr): CallExpr {
        let removeFromRegistryDecl = bridge.GetRemoveFromRegistryDecl().getOrThrow()
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(registryId))
        let retTy = removeFromRegistryDecl.funcBody.getOrThrow().retType.getOrThrow().GetTy().getOrThrow()
        return CreateCallExpr(CreateRefExpr(removeFromRegistryDecl), args, Some(removeFromRegistryDecl), Some(retTy),
            CallKind.CALL_DECLARED_FUNCTION)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2178-2193.
    public func CreateFinalizer(target: ClassDecl): FuncDecl {
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        let funcBody = CreateFuncBody(ArrayList<FuncParamList>(), None,
            CreateBlock(ArrayList<Node>(), unitTy), unitTy)
        funcBody.paramLists.add(FuncParamList())
        let nativeHandleExpr = CreateNativeHandleFieldExpr(target)
        funcBody.body.getOrThrow().body.add(CreateObjCReleaseCall(nativeHandleExpr))
        let funcDecl = CreateFuncDecl(FINALIZER_IDENT, funcBody,
            typeManager.GetFunctionTy([], unitTy))
        PutDeclToClassLikeBody(funcDecl, target)
        funcDecl.EnableAttr(Attribute.PRIVATE)
        funcDecl.EnableAttr(Attribute.FINALIZER)
        funcDecl.EnableAttr(Attribute.DOES_NOT_THROW)
        funcDecl.linkage = Linkage.EXTERNAL
        funcBody.funcDecl = funcDecl
        return funcDecl
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2207-2222.
    public func CreateNativeHandleGetterDecl(target: ClassLikeDecl): FuncDecl {
        let nativeObjCIdTy = bridge.GetNativeObjCIdTy().getOrThrow()
        let getterParamList = CreateFuncParamList(ArrayList<FuncParam>())
        let paramLists = ArrayList<FuncParamList>()
        paramLists.add(getterParamList)
        let getterFuncBody = CreateFuncBody(paramLists, CreateType(nativeObjCIdTy),
            CreateBlock(ArrayList<Node>(), nativeObjCIdTy), nativeObjCIdTy)
        let getterDecl = CreateFuncDecl(NATIVE_HANDLE_GETTER_IDENT, getterFuncBody,
            typeManager.GetFunctionTy([], nativeObjCIdTy))
        getterDecl.funcBody.getOrThrow().funcDecl = getterDecl
        getterDecl.funcBody.getOrThrow().parentClassLike = target
        getterDecl.EnableAttr(Attribute.PUBLIC)
        getterDecl.EnableAttr(Attribute.INITIALIZED)
        getterDecl.EnableAttr(Attribute.IS_CHECK_VISITED)
        getterDecl.isObjCGeneratedMember = true
        PutDeclToClassLikeBody(getterDecl, target)
        return getterDecl
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2224-2229.
    public func CreateNativeHandleFieldExpr(target: ClassDecl): Expr {
        let nativeHandleDecl = GetNativeHandleField(target).getOrThrow()
        let thisRef = CreateThisRef(target, target.GetTy().getOrThrow(), target.curFile.getOrThrow())
        return CreateMemberAccess(thisRef, nativeHandleDecl)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1741-1759.
    public func CreateGetFromRegistryByIdCall(registryId: Expr, typeArg: Type): CallExpr {
        let registryDecl = bridge.GetGetFromRegistryByIdDecl().getOrThrow()
        let registryRef = CreateRefExpr(registryDecl)
        let ty = typeArg.GetTy().getOrThrow()
        CJC_ASSERT(IsObjCImpl(ty))
        registryRef.instTys.add(ty)
        registryRef.SetTy(typeManager.GetInstantiatedTy(registryDecl.GetTy().getOrThrow(),
            GenerateTypeMapping(registryDecl, registryRef.instTys)))
        registryRef.typeArguments.add(typeArg)
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(registryId))
        return CreateCallExpr(registryRef, args, Some(registryDecl), Some(ty), CallKind.CALL_DECLARED_FUNCTION)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:543-557.
    public func CreateNativeHandleField(target: ClassDecl): VarDecl {
        let nativeHandleTy = bridge.GetNativeObjCIdTy().getOrThrow()
        let nativeHandleField = CreateVarDecl(NATIVE_HANDLE_IDENT, None, CreateType(nativeHandleTy))
        nativeHandleField.SetTy(nativeHandleTy)
        nativeHandleField.EnableAttr(Attribute.PUBLIC)
        nativeHandleField.EnableAttr(Attribute.INITIALIZED)
        nativeHandleField.isObjCGeneratedMember = true
        PutDeclToClassLikeBody(nativeHandleField, target)
        return nativeHandleField
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:559-581.
    public func CreateGetObjCClassDecl(target: ClassLikeDecl): FuncDecl {
        let nativeObjCClassTy = bridge.GetNativeObjCClassTy().getOrThrow()
        let paramLists = ArrayList<FuncParamList>()
        paramLists.add(FuncParamList())
        let _ = CreateGetCachedClassAccess((target.GetTy().getOrThrow() as ClassLikeTy).getOrThrow(), target.curFile)
        let wrapperBody = CreateFuncBody(paramLists, CreateType(nativeObjCClassTy),
            CreateBlock(ArrayList<Node>(), nativeObjCClassTy), nativeObjCClassTy)
        let classDecl = CreateFuncDecl(GET_OBJ_C_CLASS_IDENT, wrapperBody,
            typeManager.GetFunctionTy([], nativeObjCClassTy))
        classDecl.moduleName = target.moduleName
        classDecl.fullPackageName = target.fullPackageName
        classDecl.EnableAttr(Attribute.PUBLIC)
        classDecl.EnableAttr(Attribute.STATIC)
        classDecl.EnableAttr(Attribute.IS_CHECK_VISITED)
        classDecl.isObjCGeneratedMember = true
        classDecl.funcBody.getOrThrow().funcDecl = classDecl
        classDecl.linkage = Linkage.EXTERNAL
        classDecl.funcBody.getOrThrow().parentClassLike = target
        PutDeclToClassLikeBody(classDecl, target)
        return classDecl
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:583-590.
    public func CreateGetObjCClass(target: ClassLikeDecl): FuncDecl {
        let targetTy = (target.GetTy().getOrThrow() as ClassTy).getOrThrow()
        let getClassCall = CreateGetCachedClassAccess(targetTy, target.curFile)
        let classDecl = CreateGetObjCClassDecl(target)
        let nodes = ArrayList<Node>()
        nodes.add(getClassCall)
        classDecl.funcBody.getOrThrow().body = CreateBlock(nodes)
        return classDecl
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:699-748.
    public func CreateInitCjObjectReturningObjCSelf(target: ClassDecl, regComp: ClassDecl, ctor: FuncDecl): FuncDecl {
        let curFile = ctor.curFile
        let nativeObjCIdTy = bridge.GetNativeObjCIdTy().getOrThrow()
        let wrapperParamList = FuncParamList()
        let wrapperParams = wrapperParamList.params
        let selfParam = CreateFuncParam(NATIVE_HANDLE_IDENT, None, None, nativeObjCIdTy)
        let selfRef = CreateRefExpr(selfParam)
        wrapperParams.add(selfParam)
        let ctorParams = ctor.funcBody.getOrThrow().paramLists[0].params
        for (i in 1..ctorParams.size) {
            let param = ctorParams[i]
            wrapperParams.add(CreateFuncParam(param.identifier.Val(), None, None,
                typeMapper.Cj2CType(param.GetTy().getOrThrow())))
        }
        let wrapperParamTys = ArrayList<Ty>()
        for (param in wrapperParams) {
            wrapperParamTys.add(param.GetTy().getOrThrow())
        }
        let cfg = FuncTyConfig()
        cfg.isC = true
        let wrapperTy = typeManager.GetFunctionTy(wrapperParamTys.toArray(), nativeObjCIdTy, cfg: cfg)
        let wrapperParamLists = ArrayList<FuncParamList>()
        wrapperParamLists.add(wrapperParamList)

        let ctorCallArgs = ArrayList<FuncArg>()
        let regCtor = GetObjCImplRegCompanionBaseCtor(regComp).getOrThrow()
        let regInstance = CreateCall(regCtor, curFile.getOrThrow(), (ASTCloner.Clone(selfRef) as Expr).getOrThrow())
        let tupleTy = typeManager.GetTupleTy([nativeObjCIdTy, regComp.GetTy().getOrThrow()])
        let elements = ArrayList<Expr>()
        elements.add((ASTCloner.Clone(selfRef) as Expr).getOrThrow())
        elements.add(regInstance)
        ctorCallArgs.add(CreateFuncArg(CreateTupleLit(elements, tupleTy)))
        for (i in 1..ctorParams.size) {
            let paramRef = WithinFile<RefExpr>(CreateRefExpr(wrapperParams[i]), curFile)
            ctorCallArgs.add(CreateFuncArg(WrapEntity(paramRef, ctorParams[i].GetTy().getOrThrow())))
        }
        let ctorCall = WithinFile<CallExpr>(CreateCallExpr(CreateRefExpr(ctor), ctorCallArgs, Some(ctor),
            target.GetTy(), CallKind.CALL_OBJECT_CREATION), curFile)
        let bodyNodes = ArrayList<Node>()
        bodyNodes.add(CreateObjCRetainAutoreleasedReturnValueCall(WithinFile<RefExpr>(selfRef, curFile)))
        bodyNodes.add(UnwrapEntity(ctorCall))
        let wrapperBody = CreateFuncBody(wrapperParamLists, None,
            CreateBlock(bodyNodes, nativeObjCIdTy), wrapperTy)
        let wrapper = CreateFuncDecl(nameGenerator.GenerateInitCjObjectName(ctor), wrapperBody, wrapperTy)
        wrapper.moduleName = ctor.moduleName
        wrapper.fullPackageName = ctor.fullPackageName
        wrapper.EnableAttr(Attribute.C)
        wrapper.EnableAttr(Attribute.GLOBAL)
        wrapper.EnableAttr(Attribute.PUBLIC)
        wrapper.EnableAttr(Attribute.NO_MANGLE)
        wrapper.funcBody.getOrThrow().funcDecl = wrapper
        PutDeclToFile(wrapper, ctor.curFile.getOrThrow())
        return wrapper
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:781-832.
    public func CreateDeleteCjObject(target: Decl): FuncDecl {
        let registryIdTy = bridge.GetRegistryIdTy().getOrThrow()
        let param = CreateFuncParam(REGISTRY_ID_IDENT, CreateType(registryIdTy), None, registryIdTy)
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        let paramRef = CreateRefExpr(param)
        let cfg = FuncTyConfig()
        cfg.isC = true
        let funcTy = typeManager.GetFunctionTy([param.GetTy().getOrThrow()], unitTy, cfg: cfg)
        let removeFromRegistryCall = CreateRemoveFromRegistryCall(paramRef)
        let funcNodes = ArrayList<Node>()
        funcNodes.add(removeFromRegistryCall)
        let funcParams = ArrayList<FuncParam>()
        funcParams.add(param)
        let paramLists = ArrayList<FuncParamList>()
        // Body RefExprs already target `param`. C++ moves it into the list; do not clone.
        paramLists.add(CreateFuncParamList(funcParams, None))
        let funcBody = CreateFuncBody(paramLists, CreateUnitType(target.curFile),
            CreateBlock(funcNodes, unitTy), funcTy)
        let funcName = nameGenerator.GenerateDeleteCjObjectName(target)
        let result = CreateFuncDecl(funcName, funcBody, funcTy)
        result.moduleName = target.moduleName
        result.fullPackageName = target.fullPackageName
        result.EnableAttr(Attribute.C)
        result.EnableAttr(Attribute.GLOBAL)
        result.EnableAttr(Attribute.PUBLIC)
        result.EnableAttr(Attribute.NO_MANGLE)
        result.funcBody.getOrThrow().funcDecl = result
        PutDeclToFile(result, target.curFile.getOrThrow())
        return result
    }
}
