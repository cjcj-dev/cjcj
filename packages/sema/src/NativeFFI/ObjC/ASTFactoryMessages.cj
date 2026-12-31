package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::sema.{GenerateTypeMapping, TypeManager}
import cjcj::sema.NativeFFI.{CreateCall, CreateThisCall, CreateType, GetStringDecl, WithinFile,
    WrapReturningLambdaExpr}
import cjcj::utils.{CJC_ASSERT, CJC_NULLPTR_CHECK, GET_OBJ_C_CLASS_IDENT, CFUNC_NAME}

extend ASTFactory {
    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1784-1794.
    public func CreateObjCIsKindOfClassCall(id: Expr, cls: Expr, file: Option<File>): Expr {
        let kindOfClassDecl = bridge.GetObjCIsKindOfClassDecl().getOrThrow()
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(id))
        args.add(CreateFuncArg(cls))
        let call = CreateCallExpr(CreateRefExpr(kindOfClassDecl), args, Some(kindOfClassDecl),
            Some(TypeManager.GetBoolTy()), CallKind.CALL_DECLARED_FUNCTION)
        return WithinFile<CallExpr>(call, file)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1796-1806.
    public func CreateObjCConformsToProtocolCall(id: Expr, cls: Expr, file: Option<File>): Expr {
        let conformsToProtocolDecl = bridge.GetObjCConformsToProtocolDecl().getOrThrow()
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(id))
        args.add(CreateFuncArg(cls))
        let call = CreateCallExpr(CreateRefExpr(conformsToProtocolDecl), args, Some(conformsToProtocolDecl),
            Some(TypeManager.GetBoolTy()), CallKind.CALL_DECLARED_FUNCTION)
        return WithinFile<CallExpr>(call, file)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1931-1938.
    public func CreateGetClassCall(className: String, curFile: Option<File>): Expr {
        let getClassFuncDecl = bridge.GetGetClassDecl().getOrThrow()
        let classNameLiteral = CreateLitConstExpr(LitConstKind.STRING, className,
            GetStringDecl(importManager).GetTy().getOrThrow())
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(classNameLiteral))
        return CreateCall(Some(getClassFuncDecl), curFile, args: args).getOrThrow()
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1914-1921.
    public func CreateGetClassCall(cls: ClassLikeDecl, curFile: Option<File>): Expr {
        let classNameFunc = FindMirrorMember(GET_OBJ_C_CLASS_IDENT, cls) as FuncDecl
        CJC_NULLPTR_CHECK(classNameFunc)
        return CreateCall(classNameFunc, curFile).getOrThrow()
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1923-1929.
    public func CreateGetClassCall(ty: ClassLikeTy, curFile: Option<File>): Expr {
        let getClassFuncDecl = bridge.GetGetClassDecl().getOrThrow()
        let classNameLiteral = CreateLitConstExpr(LitConstKind.STRING, ty.name,
            GetStringDecl(importManager).GetTy().getOrThrow())
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(classNameLiteral))
        return CreateCall(Some(getClassFuncDecl), curFile, args: args).getOrThrow()
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1940-1947.
    public func CreateGetProtoCall(protoName: String, curFile: Option<File>): Expr {
        let getProtoFuncDecl = bridge.GetGetProtoDecl().getOrThrow()
        let protoNameLiteral = CreateLitConstExpr(LitConstKind.STRING, protoName,
            GetStringDecl(importManager).GetTy().getOrThrow())
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(protoNameLiteral))
        return CreateCall(Some(getProtoFuncDecl), curFile, args: args).getOrThrow()
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1773-1782.
    public func CreateObjCReleaseCall(nativeHandle: Expr): Expr {
        let releaseDecl = bridge.GetObjCReleaseDecl().getOrThrow()
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(nativeHandle))
        return CreateCallExpr(CreateRefExpr(releaseDecl), args, None,
            Some(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)),
            CallKind.CALL_DECLARED_FUNCTION)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1808-1818.
    public func CreateObjCRespondsToSelectorCall(cls: Expr, selector: Expr, file: Option<File>): Expr {
        let respondsToSelectorDecl = bridge.GetObjCRespondsToSelectorDecl().getOrThrow()
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(cls))
        args.add(CreateFuncArg(selector))
        let call = CreateCallExpr(CreateRefExpr(respondsToSelectorDecl), args, Some(respondsToSelectorDecl),
            Some(TypeManager.GetBoolTy()), CallKind.CALL_DECLARED_FUNCTION)
        return WithinFile<CallExpr>(call, file)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1820-1828.
    public func CreateGetSuperClassExpr(objCSuper: Expr, file: Option<File>): Expr {
        let getSuperClassDecl = bridge.GetGetSuperClassDecl().getOrThrow()
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(objCSuper))
        let call = CreateCallExpr(CreateRefExpr(getSuperClassDecl), args, Some(getSuperClassDecl),
            bridge.GetNativeObjCClassTy(), CallKind.CALL_DECLARED_FUNCTION)
        return WithinFile<CallExpr>(call, file)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1830-1861.
    public func CreateWithObjCSuperScope(nativeHandle: Expr, outerDecl: ClassDecl, retTy: Ty,
        bodyFactory: (Expr, Expr) -> ArrayList<Node>): Expr {
        CJC_ASSERT(IsObjCCompatible(retTy, TypePosition.OUT))
        let withObjCSuperDecl = bridge.GetWithObjCSuperDecl().getOrThrow()
        let unwrappedTy = typeMapper.Cj2CType(retTy)
        let withObjCSuperRef = CreateRefExpr(withObjCSuperDecl)
        withObjCSuperRef.instTys.add(unwrappedTy)
        withObjCSuperRef.SetTy(typeManager.GetInstantiatedTy(withObjCSuperDecl.GetTy().getOrThrow(),
            GenerateTypeMapping(withObjCSuperDecl, withObjCSuperRef.instTys)))
        withObjCSuperRef.typeArguments.add(CreateType(unwrappedTy))

        let receiverParam = WithinFile<FuncParam>(CreateFuncParam("receiver", None, None,
            bridge.GetNativeObjCIdTy()), nativeHandle.curFile)
        let receiverRef = WithinFile<RefExpr>(CreateRefExpr(receiverParam), nativeHandle.curFile)
        let objCSuperParam = WithinFile<FuncParam>(CreateFuncParam("objCSuper", None, None,
            bridge.GetNativeObjCSuperPtrTy()), nativeHandle.curFile)
        let objCSuperRef = WithinFile<RefExpr>(CreateRefExpr(objCSuperParam), nativeHandle.curFile)
        let actionParams = ArrayList<FuncParam>()
        actionParams.add(receiverParam)
        actionParams.add(objCSuperParam)

        let objcName = NameGenerator.GetObjCDeclName(outerDecl)
        let classNameExpr = CreateLitConstExpr(LitConstKind.STRING, objcName,
            GetStringDecl(importManager).GetTy().getOrThrow())
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(nativeHandle))
        args.add(CreateFuncArg(classNameExpr))
        args.add(CreateFuncArg(WrapReturningLambdaExpr(typeManager,
            bodyFactory(receiverRef, objCSuperRef), lambdaParams: actionParams)))
        let realRetTy = (withObjCSuperRef.GetTy().getOrThrow() as FuncTy).getOrThrow().retTy
        return CreateCallExpr(withObjCSuperRef, args, Some(withObjCSuperDecl), Some(realRetTy),
            CallKind.CALL_DECLARED_FUNCTION)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1949-1956.
    public func CreateRegisterNameCall(selectorExpr: Expr): CallExpr {
        let registerNameDecl = bridge.GetRegisterNameDecl().getOrThrow()
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(selectorExpr))
        return CreateCall(Some(registerNameDecl), selectorExpr.curFile, args: args).getOrThrow()
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1958-1965.
    public func CreateRegisterNameCall(selector: String, curFile: Option<File>): CallExpr {
        let selectorLiteral = CreateLitConstExpr(LitConstKind.STRING, selector,
            GetStringDecl(importManager).GetTy().getOrThrow())
        selectorLiteral.curFile = curFile
        return CreateRegisterNameCall(selectorLiteral)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1967-1974.
    public func CreateAllocCall(className: Expr): CallExpr {
        let allocDecl = bridge.GetAllocDecl().getOrThrow()
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(className))
        return CreateCall(Some(allocDecl), className.curFile, args: args).getOrThrow()
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1976-1982.
    public func CreateAllocCall(decl: Decl, curFile: Option<File>): CallExpr {
        let objcName = NameGenerator.GetObjCDeclName(decl)
        return CreateAllocCall(WithinFile<Expr>(CreateGetCachedClassAccess(objcName, curFile), curFile))
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1863-1890.
    public func CreateObjCMsgSendCall(ty: FuncTy, funcType: FuncType,
        funcArgs: ArrayList<Expr>): CallExpr {
        let msgSendDecl = bridge.GetObjCMsgSendDecl().getOrThrow()
        let msgSendRetTy = msgSendDecl.funcBody.getOrThrow().retType.getOrThrow().GetTy().getOrThrow()
        let msgSendExpr = CreateCallExpr(CreateRefExpr(msgSendDecl), ArrayList<FuncArg>(), None,
            Some(msgSendRetTy), CallKind.CALL_INVALID)
        let retTy = funcType.retType.getOrThrow().GetTy().getOrThrow()

        let cFuncDecl = importManager.GetCoreDecl<BuiltInDecl>(CFUNC_NAME).getOrThrow()
        let cFuncRefExpr = CreateRefExpr(cFuncDecl)
        cFuncRefExpr.SetTy(ty)
        cFuncRefExpr.typeArguments.add(funcType)
        let cFuncArgs = ArrayList<FuncArg>()
        cFuncArgs.add(CreateFuncArg(msgSendExpr))
        let cFuncCallExpr = CreateCallExpr(cFuncRefExpr, cFuncArgs, None, Some(ty),
            CallKind.CALL_FUNCTION_PTR)

        let msgSendCallArgs = ArrayList<FuncArg>()
        for (argExpr in funcArgs) {
            msgSendCallArgs.add(CreateFuncArg(argExpr))
        }
        return CreateCallExpr(cFuncCallExpr, msgSendCallArgs, None, Some(retTy),
            CallKind.CALL_FUNCTION_PTR)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1892-1912.
    public func CreateObjCMsgSendCall(nativeHandle: Expr, selector: String, retTy: Ty,
        args: ArrayList<Expr>): CallExpr {
        let selectorCall = CreateGetCachedSelectorAccess(selector, nativeHandle.curFile)
        let funcType = FuncType()
        funcType.retType = CreateType(retTy)
        args.add(selectorCall, at: 0)
        args.add(nativeHandle, at: 0)
        let paramTys = ArrayList<Ty>()
        for (param in args) {
            let paramTy = param.GetTy().getOrThrow()
            funcType.paramTypes.add(CreateType(paramTy))
            paramTys.add(paramTy)
        }
        let cfg = FuncTyConfig()
        cfg.isC = true
        let funcTy = typeManager.GetFunctionTy(paramTys.toArray(), retTy, cfg: cfg)
        funcType.SetTy(funcTy)
        return CreateObjCMsgSendCall(funcTy, funcType, args)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1984-1990.
    public func CreateMethodCallViaMsgSend(fd: FuncDecl, nativeHandle: Expr,
        rawArgs: ArrayList<Expr>): Expr {
        let objcName = NameGenerator.GetObjCDeclName(fd)
        let funcTy = (fd.GetTy().getOrThrow() as FuncTy).getOrThrow()
        return CreateObjCMsgSendCall(nativeHandle, objcName, typeMapper.Cj2CType(funcTy.retTy), rawArgs)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1992-2009.
    public func CreateMethodCallViaMsgSend(fd: FuncDecl, handle: Expr): Expr {
        CJC_NULLPTR_CHECK(fd.outerDecl)
        CJC_ASSERT(IsObjCCompatible(fd.outerDecl.getOrThrow().GetTy().getOrThrow()))
        CJC_NULLPTR_CHECK(fd.funcBody)
        CJC_ASSERT(!fd.funcBody.getOrThrow().paramLists.isEmpty())
        let curFile = handle.curFile
        let params = fd.funcBody.getOrThrow().paramLists[0].params
        let args = ArrayList<Expr>()
        for (param in params) {
            args.add(UnwrapEntity(WithinFile<RefExpr>(CreateRefExpr(param), curFile)))
        }
        return CreateMethodCallViaMsgSend(fd, handle, args)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2011-2024.
    public func CreateAllocInitCall(fd: FuncDecl): Expr {
        CJC_ASSERT(fd.TestAttr(Attribute.CONSTRUCTOR) || IsObjCInitMethod(fd))
        CJC_NULLPTR_CHECK(fd.outerDecl)
        CJC_ASSERT(fd.outerDecl.getOrThrow().astKind == ASTKind.CLASS_DECL)
        let mirror = (fd.outerDecl.getOrThrow() as ClassDecl).getOrThrow()
        let allocCall = CreateAllocCall(mirror, mirror.curFile)
        return CreateMethodCallViaMsgSend(fd, allocCall)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2026-2030.
    public func CreatePropGetterCallViaMsgSend(pd: PropDecl, nativeHandle: Expr): Expr {
        let objcName = nameGenerator.GetObjCGetterName(pd)
        return CreateObjCMsgSendCall(nativeHandle, objcName, typeMapper.Cj2CType(pd.GetTy().getOrThrow()),
            ArrayList<Expr>())
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2032-2037.
    public func CreatePropSetterCallViaMsgSend(pd: PropDecl, nativeHandle: Expr, arg: Expr): Expr {
        let objcName = nameGenerator.GetObjCSetterName(pd)
        let args = ArrayList<Expr>()
        args.add(arg)
        return CreateObjCMsgSendCall(nativeHandle, objcName, typeMapper.Cj2CType(pd.GetTy().getOrThrow()), args)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2039-2072.
    public func CreateFuncCallViaOpaquePointer(pointer: Expr, retTy: Ty, args: ArrayList<Expr>): Expr {
        let argTys = ArrayList<Ty>()
        for (arg in args) {
            argTys.add(arg.GetTy().getOrThrow())
        }
        let cfg = FuncTyConfig()
        cfg.isC = true
        let funcTy = typeManager.GetFunctionTy(argTys.toArray(), retTy, cfg: cfg)
        let cFuncDecl = importManager.GetCoreDecl<BuiltInDecl>(CFUNC_NAME).getOrThrow()
        let cFuncRefExpr = CreateRefExpr(cFuncDecl)
        cFuncRefExpr.SetTy(funcTy)
        cFuncRefExpr.instTys.add(funcTy)
        let cFuncArgs = ArrayList<FuncArg>()
        cFuncArgs.add(CreateFuncArg(pointer))
        let cFuncCallExpr = CreateCallExpr(cFuncRefExpr, cFuncArgs, None, Some(funcTy),
            CallKind.CALL_FUNCTION_PTR)
        let actualArgs = ArrayList<FuncArg>()
        for (arg in args) {
            actualArgs.add(CreateFuncArg(arg))
        }
        return CreateCallExpr(cFuncCallExpr, actualArgs, None, Some(retTy), CallKind.CALL_FUNCTION_PTR)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2074-2097.
    public func CreateAutoreleasePoolScope(ty: Ty, actions: ArrayList<Node>): Expr {
        CJC_ASSERT(IsObjCCompatible(ty))
        CJC_ASSERT(!actions.isEmpty())
        let autoreleasePoolDecl: FuncDecl
        let autoreleasePoolRef: RefExpr
        if (IsObjCObjectType(ty) || IsObjCBlock(ty)) {
            autoreleasePoolDecl = bridge.GetWithAutoreleasePoolObjDecl().getOrThrow()
            autoreleasePoolRef = CreateRefExpr(autoreleasePoolDecl)
        } else {
            autoreleasePoolDecl = bridge.GetWithAutoreleasePoolDecl().getOrThrow()
            let unwrappedTy = typeMapper.Cj2CType(ty)
            autoreleasePoolRef = CreateRefExpr(autoreleasePoolDecl)
            autoreleasePoolRef.instTys.add(unwrappedTy)
            autoreleasePoolRef.SetTy(typeManager.GetInstantiatedTy(autoreleasePoolDecl.GetTy().getOrThrow(),
                GenerateTypeMapping(autoreleasePoolDecl, autoreleasePoolRef.instTys)))
            autoreleasePoolRef.typeArguments.add(CreateType(unwrappedTy))
        }
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(WrapReturningLambdaExpr(typeManager, actions)))
        let retTy = (autoreleasePoolRef.GetTy().getOrThrow() as FuncTy).getOrThrow().retTy
        return CreateCallExpr(autoreleasePoolRef, args, Some(autoreleasePoolDecl), Some(retTy),
            CallKind.CALL_DECLARED_FUNCTION)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2099-2126.
    public func CreateGetInstanceVariableCall(field: PropDecl, nativeHandle: Expr): CallExpr {
        let getInstanceVariableDecl: FuncDecl
        let getInstanceVariableRef: RefExpr
        let curFile = nativeHandle.curFile
        if (IsObjCObjectType(field.GetTy().getOrThrow())) {
            getInstanceVariableDecl = bridge.GetGetInstanceVariableObjDecl().getOrThrow()
            getInstanceVariableRef = CreateRefExpr(getInstanceVariableDecl)
        } else {
            getInstanceVariableDecl = bridge.GetGetInstanceVariableDecl().getOrThrow()
            getInstanceVariableRef = CreateRefExpr(getInstanceVariableDecl)
            getInstanceVariableRef.instTys.add(typeMapper.Cj2CType(field.GetTy().getOrThrow()))
            getInstanceVariableRef.SetTy(typeManager.GetInstantiatedTy(
                getInstanceVariableDecl.GetTy().getOrThrow(),
                GenerateTypeMapping(getInstanceVariableDecl, getInstanceVariableRef.instTys)))
        }
        let objcName = NameGenerator.GetObjCDeclName(field)
        let nameExpr = WithinFile<LitConstExpr>(CreateLitConstExpr(LitConstKind.STRING, objcName,
            GetStringDecl(importManager).GetTy().getOrThrow()), curFile)
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(nativeHandle))
        args.add(CreateFuncArg(nameExpr))
        let retTy = (getInstanceVariableRef.GetTy().getOrThrow() as FuncTy).getOrThrow().retTy
        let call = CreateCallExpr(getInstanceVariableRef, args, Some(getInstanceVariableDecl), Some(retTy),
            CallKind.CALL_DECLARED_FUNCTION)
        return WithinFile<CallExpr>(call, curFile)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2128-2155.
    public func CreateSetInstanceVariableCall(field: PropDecl, nativeHandle: Expr, value: Expr): CallExpr {
        let setInstanceVariableDecl: FuncDecl
        let setInstanceVariableRef: RefExpr
        let curFile = nativeHandle.curFile
        if (IsObjCObjectType(field.GetTy().getOrThrow())) {
            setInstanceVariableDecl = bridge.GetSetInstanceVariableObjDecl().getOrThrow()
            setInstanceVariableRef = CreateRefExpr(setInstanceVariableDecl)
        } else {
            setInstanceVariableDecl = bridge.GetSetInstanceVariableDecl().getOrThrow()
            setInstanceVariableRef = CreateRefExpr(setInstanceVariableDecl)
            setInstanceVariableRef.instTys.add(typeMapper.Cj2CType(field.GetTy().getOrThrow()))
            setInstanceVariableRef.SetTy(typeManager.GetInstantiatedTy(
                setInstanceVariableDecl.GetTy().getOrThrow(),
                GenerateTypeMapping(setInstanceVariableDecl, setInstanceVariableRef.instTys)))
        }
        let objcName = NameGenerator.GetObjCDeclName(field)
        let nameExpr = WithinFile<LitConstExpr>(CreateLitConstExpr(LitConstKind.STRING, objcName,
            GetStringDecl(importManager).GetTy().getOrThrow()), curFile)
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(nativeHandle))
        args.add(CreateFuncArg(nameExpr))
        args.add(CreateFuncArg(value))
        let call = CreateCallExpr(setInstanceVariableRef, args, Some(setInstanceVariableDecl),
            Some(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)), CallKind.CALL_DECLARED_FUNCTION)
        return WithinFile<CallExpr>(call, curFile)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2231-2237.
    public func CreateMethodCallViaMsgSendSuper(fd: FuncDecl, receiver: Expr, objCSuper: Expr,
        rawArgs: ArrayList<Expr>): Expr {
        let objcName = NameGenerator.GetObjCDeclName(fd)
        let funcTy = (fd.GetTy().getOrThrow() as FuncTy).getOrThrow()
        return CreateObjCMsgSendSuperCall(receiver, objCSuper, objcName,
            typeMapper.Cj2CType(funcTy.retTy), rawArgs)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2239-2245.
    public func CreatePropGetterCallViaMsgSendSuper(pd: PropDecl, receiver: Expr, objCSuper: Expr): Expr {
        let objcName = NameGenerator.GetObjCDeclName(pd)
        return CreateObjCMsgSendSuperCall(receiver, objCSuper, objcName,
            typeMapper.Cj2CType(pd.GetTy().getOrThrow()), ArrayList<Expr>())
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2247-2258.
    public func CreatePropSetterCallViaMsgSendSuper(pd: PropDecl, receiver: Expr, objCSuper: Expr,
        value: Expr): Expr {
        var objcName = NameGenerator.GetObjCDeclName(pd)
        objcName = "set" + objcName[0..1].toAsciiUpper() + objcName[1..] + ":"
        let args = ArrayList<Expr>()
        args.add(value)
        return CreateObjCMsgSendSuperCall(receiver, objCSuper, objcName,
            typeMapper.Cj2CType(pd.GetTy().getOrThrow()), args)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2260-2280.
    public func CreateObjCMsgSendSuperCall(receiver: Expr, objCSuper: Expr, selector: String,
        retTy: Ty, rawArgs: ArrayList<Expr>): CallExpr {
        let selectorCall = CreateGetCachedSelectorAccess(selector, receiver.curFile)
        let funcType = FuncType()
        funcType.retType = CreateType(retTy)
        rawArgs.add((ASTCloner.Clone(selectorCall) as Expr).getOrThrow(), at: 0)
        rawArgs.add(receiver, at: 0)
        let paramTys = ArrayList<Ty>()
        for (param in rawArgs) {
            let paramTy = param.GetTy().getOrThrow()
            funcType.paramTypes.add(CreateType(paramTy))
            paramTys.add(paramTy)
        }
        let cfg = FuncTyConfig()
        cfg.isC = true
        let funcTy = typeManager.GetFunctionTy(paramTys.toArray(), retTy, cfg: cfg)
        funcType.SetTy(funcTy)
        return CreateObjCMsgSendSuperCall(objCSuper, selectorCall, funcTy, funcType, rawArgs)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2282-2308.
    public func CreateObjCMsgSendSuperCall(objCSuper: Expr, selector: Expr, ty: FuncTy,
        funcType: FuncType, funcArgs: ArrayList<Expr>): CallExpr {
        let msgSendSuperDecl = bridge.GetObjCMsgSendSuperDecl().getOrThrow()
        let msgSendSuperArgs = ArrayList<FuncArg>()
        msgSendSuperArgs.add(CreateFuncArg(objCSuper))
        msgSendSuperArgs.add(CreateFuncArg(selector))
        let msgSendSuperRetTy = msgSendSuperDecl.funcBody.getOrThrow().retType.getOrThrow().GetTy().getOrThrow()
        let msgSendSuperExpr = CreateCallExpr(CreateRefExpr(msgSendSuperDecl), msgSendSuperArgs, None,
            Some(msgSendSuperRetTy), CallKind.CALL_DECLARED_FUNCTION)
        let retTy = funcType.retType.getOrThrow().GetTy().getOrThrow()
        let cFuncDecl = importManager.GetCoreDecl<BuiltInDecl>(CFUNC_NAME).getOrThrow()
        let cFuncRefExpr = CreateRefExpr(cFuncDecl)
        cFuncRefExpr.SetTy(ty)
        cFuncRefExpr.typeArguments.add(funcType)
        let cFuncArgs = ArrayList<FuncArg>()
        cFuncArgs.add(CreateFuncArg(msgSendSuperExpr))
        let cFuncCallExpr = CreateCallExpr(cFuncRefExpr, cFuncArgs, None, Some(ty),
            CallKind.CALL_FUNCTION_PTR)
        let msgSendSuperCallArgs = ArrayList<FuncArg>()
        for (argExpr in funcArgs) {
            msgSendSuperCallArgs.add(CreateFuncArg(argExpr))
        }
        return CreateCallExpr(cFuncCallExpr, msgSendSuperCallArgs, None, Some(retTy),
            CallKind.CALL_FUNCTION_PTR)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2310-2319 incorrectly assigns Bool to objectGetClass.
    // Its consumer passes the result as cls to respondsToSelector (DesugarMirrors.cpp:154-156), so use the
    // called declaration's return type as the single source of truth (UPSTREAM_BUGS.md UB-007).
    public func CreateObjectGetClassCall(id: Expr, curFile: Option<File>): Expr {
        let objectGetClassDecl = bridge.GetObjectGetClassDecl().getOrThrow()
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(id))
        let retTy = (objectGetClassDecl.GetTy().getOrThrow() as FuncTy).getOrThrow().retTy
        let call = CreateCallExpr(CreateRefExpr(objectGetClassDecl), args, Some(objectGetClassDecl), Some(retTy),
            CallKind.CALL_DECLARED_FUNCTION)
        return WithinFile<CallExpr>(call, curFile)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2322-2339.
    public func CreateConvertToNSStringCall(id: Expr, classDecl: ClassDecl, curFile: Option<File>): Expr {
        let convertDecl = bridge.GetConvertToNSStringDecl().getOrThrow()
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(id))
        let nativeObjCIdTy = bridge.GetNativeObjCIdTy().getOrThrow()
        let convertCallExpr = CreateCallExpr(CreateRefExpr(convertDecl), args, Some(convertDecl),
            Some(nativeObjCIdTy), CallKind.CALL_DECLARED_FUNCTION)
        let ctorArgs = ArrayList<FuncArg>()
        ctorArgs.add(CreateFuncArg(convertCallExpr))
        let realTarget = GetBaseCtor((classDecl as ClassDecl).getOrThrow()).getOrThrow()
        let thisCall = CreateThisCall(classDecl, realTarget, realTarget.GetTy().getOrThrow(),
            curFile.getOrThrow(), ctorArgs)
        AddMarkerToCallIfNeeded(thisCall)
        return thisCall
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2341-2345.
    public func CreateDescriptionAsStringCall(id: Expr): Expr {
        let convertDecl = bridge.GetDescriptionAsStringDecl().getOrThrow()
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(id))
        return CreateCall(Some(convertDecl), convertDecl.curFile, args: args).getOrThrow()
    }
}
