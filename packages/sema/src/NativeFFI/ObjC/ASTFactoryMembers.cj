package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::basic.Linkage
import cjcj::sema.{CreateThrowException, GenerateTypeMapping, TypeManager}
import cjcj::sema.NativeFFI.{BodyOf, CloneExpr, CreateCall, CreateThisRef, CreateType, CreateUnitType, GetStringDecl,
    INIT_IDENT, TyOf, WithinFile}
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, CJC_NULLPTR_CHECK, GET_OBJ_C_CLASS_IDENT, NATIVE_HANDLE_GETTER_IDENT,
    NATIVE_HANDLE_IDENT, NATIVE_HANDLE_MARKER, REGISTRY_ID_IDENT}

private let FINALIZER_IDENT: String = "~init"

private let INTERNAL_CTOR_PARAMS: Int64 = 2

extend ASTFactory {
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

    public func GetGeneratedBaseCtor(decl: Decl): Option<FuncDecl> {
        CJC_ASSERT(decl.astKind == ASTKind.CLASS_DECL)
        let declTy = TyOf(decl)
        CJC_ASSERT(IsObjCMirror(declTy) || IsObjCImpl(declTy) ||
            IsObjCMirrorInterfaceHandleWrapper(declTy))
        if (IsObjCImpl(decl)) {
            let impl = (decl as ClassDecl) ?? throw NoneValueException("Expected implementation class")
            let superClass = impl.GetSuperClassDecl()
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

    // Deduplicate by identity while preserving inheritance discovery order.
    public func GetAllParentCtors(target: ClassDecl): ArrayList<FuncDecl> {
        let result = ArrayList<FuncDecl>()
        let seen = HashSet<Decl>()
        for (superDecl in target.GetAllSuperDecls()) {
            for (decl in superDecl.GetMemberDecls()) {
                if (IsGeneratedMember(decl) || !decl.TestAttr(Attribute.CONSTRUCTOR)) { continue }
                // The primary constructor has already been lowered to init.
                if (decl.astKind != ASTKind.FUNC_DECL) { continue }
                if (let Some(funcDecl) <- (decl as FuncDecl) && let Some(_) <- funcDecl.funcBody && seen.add(funcDecl)) {
                    result.add(funcDecl)
                }
            }
        }
        return result
    }

    public func CreateThrowOptionalMethodUnimplemented(file: File): ThrowExpr {
        let exceptionDecl = bridge.GetObjCOptionalMethodUnimplementedExceptionDecl()
        CJC_NULLPTR_CHECK(exceptionDecl)
        return CreateThrowException(exceptionDecl.getOrThrow(), ArrayList<Expr>(), file, typeManager)
    }

    public func CreateThrowUnreachableCodeExpr(file: File): ThrowExpr {
        let exceptionDecl = bridge.GetObjCUnreachableCodeExceptionDecl()
        CJC_NULLPTR_CHECK(exceptionDecl)
        return CreateThrowException(exceptionDecl.getOrThrow(), ArrayList<Expr>(), file, typeManager)
    }

    public func CreateObjCInitException(file: File, cls: ClassLikeDecl): ThrowExpr {
        let exceptionDecl = bridge.GetObjCInitException()
        CJC_NULLPTR_CHECK(exceptionDecl)
        let argTy = TyOf(GetStringDecl(importManager))
        let className = NameGenerator.GetObjCDeclName(cls)
        let message = "Initialization error: expected " + className + ", got nil."
        let arg = CreateLitConstExpr(LitConstKind.STRING, message, argTy)
        let args = ArrayList<Expr>([arg])
        return CreateThrowException(exceptionDecl.getOrThrow(), args, file, typeManager)
    }

    public func CreateThrowStaticMethodCallOnInterfaceExpr(file: File): ThrowExpr {
        let exceptionDecl = bridge.GetObjCStaticMethodCallOnIntefaceExceptionDecl()
        CJC_NULLPTR_CHECK(exceptionDecl)
        return CreateThrowException(exceptionDecl.getOrThrow(), ArrayList<Expr>(), file, typeManager)
    }

    public func CreateBaseCtorDecl(target: ClassDecl): FuncDecl {
        return CreateBaseCtorDecl(target, false)
    }

    public func CreateObjCMirrorBaseCtorDecl(target: ClassDecl): FuncDecl {
        return CreateBaseCtorDecl(target, true)
    }

    private func CreateBaseCtorDecl(target: ClassDecl, withMarker: Bool): FuncDecl {
        let nativeObjCIdTy = bridge.GetNativeObjCIdTy().getOrThrow()
        let param = CreateFuncParam(NATIVE_HANDLE_IDENT, CreateType(nativeObjCIdTy), None, nativeObjCIdTy)
        let ctorParams = ArrayList<FuncParam>([param])
        if (withMarker) {
            let markerTy = bridge.GetNativeObjCIdMarkerTy().getOrThrow()
            ctorParams.add(CreateFuncParam(NATIVE_HANDLE_MARKER, CreateType(markerTy), None, markerTy))
        }
        let paramTys = ArrayList<Ty>()
        for (p in ctorParams) { paramTys.add(TyOf(p)) }
        let ctorFuncTy = typeManager.GetFunctionTy(paramTys.toArray(), TyOf(target))
        // Reuse constructor parameters to preserve references from the body.
        let paramList = CreateFuncParamList(ctorParams, None)
        let ctorNodes = ArrayList<Node>()
        let paramLists = ArrayList<FuncParamList>([paramList])
        let ctorFuncBody = CreateFuncBody(paramLists, CreateRefType(target),
            CreateBlock(ctorNodes, target.GetTy()), ctorFuncTy)
        let ctor = CreateFuncDecl(INIT_IDENT, ctorFuncBody, ctorFuncTy)
        BodyOf(ctor).funcDecl = ctor
        ctor.constructorCall = ConstructorCall.NONE
        BodyOf(ctor).parentClassLike = target
        ctor.EnableAttr(Attribute.PUBLIC)
        ctor.EnableAttr(Attribute.CONSTRUCTOR)
        PutDeclToClassLikeBody(ctor, target)
        return ctor
    }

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

    public func IsGeneratedNativeHandleField(decl: Decl): Bool {
        return decl.identifier.Val() == NATIVE_HANDLE_IDENT
    }

    public func IsGeneratedGetObjCClassFunction(decl: Decl): Bool {
        return decl.identifier.Val() == GET_OBJ_C_CLASS_IDENT
    }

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
        let args = ArrayList<FuncArg>([CreateFuncArg(expr)])
        let retTy = TyOf(BodyOf(putToRegistryDecl).retType.getOrThrow())
        return CreateCallExpr(CreateRefExpr(putToRegistryDecl), args, Some(putToRegistryDecl), Some(retTy),
            CallKind.CALL_DECLARED_FUNCTION)
    }

    public func CreateRemoveFromRegistryCall(registryId: Expr): CallExpr {
        let removeFromRegistryDecl = bridge.GetRemoveFromRegistryDecl().getOrThrow()
        let args = ArrayList<FuncArg>([CreateFuncArg(registryId)])
        let retTy = TyOf(BodyOf(removeFromRegistryDecl).retType.getOrThrow())
        return CreateCallExpr(CreateRefExpr(removeFromRegistryDecl), args, Some(removeFromRegistryDecl), Some(retTy),
            CallKind.CALL_DECLARED_FUNCTION)
    }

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

    public func CreateNativeHandleGetterDecl(target: ClassLikeDecl): FuncDecl {
        let nativeObjCIdTy = bridge.GetNativeObjCIdTy().getOrThrow()
        let getterParamList = CreateFuncParamList(ArrayList<FuncParam>())
        let paramLists = ArrayList<FuncParamList>([getterParamList])
        let getterFuncBody = CreateFuncBody(paramLists, CreateType(nativeObjCIdTy),
            CreateBlock(ArrayList<Node>(), nativeObjCIdTy), nativeObjCIdTy)
        let getterDecl = CreateFuncDecl(NATIVE_HANDLE_GETTER_IDENT, getterFuncBody,
            typeManager.GetFunctionTy([], nativeObjCIdTy))
        BodyOf(getterDecl).funcDecl = getterDecl
        BodyOf(getterDecl).parentClassLike = target
        getterDecl.EnableAttr(Attribute.PUBLIC)
        getterDecl.EnableAttr(Attribute.INITIALIZED)
        getterDecl.EnableAttr(Attribute.IS_CHECK_VISITED)
        getterDecl.isObjCGeneratedMember = true
        PutDeclToClassLikeBody(getterDecl, target)
        return getterDecl
    }

    public func CreateNativeHandleFieldExpr(target: ClassDecl): Expr {
        let nativeHandleDecl = GetNativeHandleField(target).getOrThrow()
        let thisRef = CreateThisRef(target, TyOf(target), target.curFile.getOrThrow())
        return CreateMemberAccess(thisRef, nativeHandleDecl)
    }

    public func CreateGetFromRegistryByIdCall(registryId: Expr, typeArg: Type): CallExpr {
        let registryDecl = bridge.GetGetFromRegistryByIdDecl().getOrThrow()
        let registryRef = CreateRefExpr(registryDecl)
        let ty = TyOf(typeArg)
        CJC_ASSERT(IsObjCImpl(ty))
        registryRef.instTys.add(ty)
        registryRef.SetTy(typeManager.GetInstantiatedTy(TyOf(registryDecl),
            GenerateTypeMapping(registryDecl, registryRef.instTys)))
        registryRef.typeArguments.add(typeArg)
        let args = ArrayList<FuncArg>([CreateFuncArg(registryId)])
        return CreateCallExpr(registryRef, args, Some(registryDecl), Some(ty), CallKind.CALL_DECLARED_FUNCTION)
    }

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

    public func CreateGetObjCClassDecl(target: ClassLikeDecl): FuncDecl {
        let nativeObjCClassTy = bridge.GetNativeObjCClassTy().getOrThrow()
        let paramLists = ArrayList<FuncParamList>([FuncParamList()])
        let _ = CreateGetCachedClassAccess(ClassLikeTypeOf(target), target.curFile)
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
        BodyOf(classDecl).funcDecl = classDecl
        classDecl.linkage = Linkage.EXTERNAL
        BodyOf(classDecl).parentClassLike = target
        PutDeclToClassLikeBody(classDecl, target)
        return classDecl
    }

    public func CreateGetObjCClass(target: ClassLikeDecl): FuncDecl {
        let targetTy = (TyOf(target) as ClassTy) ?? throw NoneValueException("Expected ClassTy")
        let getClassCall = CreateGetCachedClassAccess(targetTy, target.curFile)
        let classDecl = CreateGetObjCClassDecl(target)
        let nodes = ArrayList<Node>([getClassCall])
        BodyOf(classDecl).body = CreateBlock(nodes)
        return classDecl
    }

    public func CreateInitCjObjectReturningObjCSelf(target: ClassDecl, regComp: ClassDecl, ctor: FuncDecl): FuncDecl {
        let curFile = ctor.curFile
        let nativeObjCIdTy = bridge.GetNativeObjCIdTy().getOrThrow()
        let wrapperParamList = FuncParamList()
        let wrapperParams = wrapperParamList.params
        let selfParam = CreateFuncParam(NATIVE_HANDLE_IDENT, None, None, nativeObjCIdTy)
        let selfRef = CreateRefExpr(selfParam)
        wrapperParams.add(selfParam)
        let ctorParams = BodyOf(ctor).paramLists[0].params
        for (i in 1..ctorParams.size) {
            let param = ctorParams[i]
            wrapperParams.add(CreateFuncParam(param.identifier.Val(), None, None,
                typeMapper.Cj2CType(TyOf(param))))
        }
        let wrapperParamTys = ArrayList<Ty>()
        for (param in wrapperParams) {
            wrapperParamTys.add(TyOf(param))
        }
        let cfg = FuncTyConfig()
        cfg.isC = true
        let wrapperTy = typeManager.GetFunctionTy(wrapperParamTys.toArray(), nativeObjCIdTy, cfg: cfg)
        let wrapperParamLists = ArrayList<FuncParamList>([wrapperParamList])

        let ctorCallArgs = ArrayList<FuncArg>()
        let regCtor = GetObjCImplRegCompanionBaseCtor(regComp).getOrThrow()
        let regInstance = CreateCall(regCtor, curFile.getOrThrow(), CloneExpr(selfRef))
        let tupleTy = typeManager.GetTupleTy([nativeObjCIdTy, TyOf(regComp)])
        let elements = ArrayList<Expr>([CloneExpr(selfRef), regInstance])
        ctorCallArgs.add(CreateFuncArg(CreateTupleLit(elements, tupleTy)))
        for (i in 1..ctorParams.size) {
            let paramRef = WithinFile<RefExpr>(CreateRefExpr(wrapperParams[i]), curFile)
            ctorCallArgs.add(CreateFuncArg(WrapEntity(paramRef, TyOf(ctorParams[i]))))
        }
        let ctorCall = WithinFile<CallExpr>(CreateCallExpr(CreateRefExpr(ctor), ctorCallArgs, Some(ctor),
            target.GetTy(), CallKind.CALL_OBJECT_CREATION), curFile)
        let bodyNodes = ArrayList<Node>([
            CreateObjCRetainAutoreleasedReturnValueCall(WithinFile<RefExpr>(selfRef, curFile)),
            UnwrapEntity(ctorCall)
        ])
        let wrapperBody = CreateFuncBody(wrapperParamLists, None,
            CreateBlock(bodyNodes, nativeObjCIdTy), wrapperTy)
        let wrapper = CreateFuncDecl(nameGenerator.GenerateInitCjObjectName(ctor), wrapperBody, wrapperTy)
        wrapper.moduleName = ctor.moduleName
        wrapper.fullPackageName = ctor.fullPackageName
        wrapper.EnableAttr(Attribute.C)
        wrapper.EnableAttr(Attribute.GLOBAL)
        wrapper.EnableAttr(Attribute.PUBLIC)
        wrapper.EnableAttr(Attribute.NO_MANGLE)
        BodyOf(wrapper).funcDecl = wrapper
        PutDeclToFile(wrapper, ctor.curFile.getOrThrow())
        return wrapper
    }

    public func CreateDeleteCjObject(target: Decl): FuncDecl {
        let registryIdTy = bridge.GetRegistryIdTy().getOrThrow()
        let param = CreateFuncParam(REGISTRY_ID_IDENT, CreateType(registryIdTy), None, registryIdTy)
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        let paramRef = CreateRefExpr(param)
        let cfg = FuncTyConfig()
        cfg.isC = true
        let funcTy = typeManager.GetFunctionTy([TyOf(param)], unitTy, cfg: cfg)
        let removeFromRegistryCall = CreateRemoveFromRegistryCall(paramRef)
        let funcNodes = ArrayList<Node>([removeFromRegistryCall])
        let funcParams = ArrayList<FuncParam>([param])
        let paramLists = ArrayList<FuncParamList>()
        // Body references already target this parameter; do not clone it.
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
        BodyOf(result).funcDecl = result
        PutDeclToFile(result, target.curFile.getOrThrow())
        return result
    }
}
