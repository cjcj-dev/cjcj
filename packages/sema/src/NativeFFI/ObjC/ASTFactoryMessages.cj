package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::sema.{GenerateTypeMapping, TypeManager}
import cjcj::sema.NativeFFI.{BodyOf, CloneExpr, CreateCall, CreateThisCall, CreateType, GetStringDecl, TyOf,
    WithinFile, WrapReturningLambdaExpr}
import cjcj::utils.{CJC_ASSERT, CJC_NULLPTR_CHECK, GET_OBJ_C_CLASS_IDENT, CFUNC_NAME}

extend ASTFactory {
    public func CreateObjCIsKindOfClassCall(id: Expr, cls: Expr, file: Option<File>): Expr {
        let kindOfClassDecl = bridge.GetObjCIsKindOfClassDecl().getOrThrow()
        let args = ArrayList<FuncArg>([CreateFuncArg(id), CreateFuncArg(cls)])
        let call = CreateCallExpr(CreateRefExpr(kindOfClassDecl), args, Some(kindOfClassDecl),
            Some(TypeManager.GetBoolTy()), CallKind.CALL_DECLARED_FUNCTION)
        return WithinFile<CallExpr>(call, file)
    }

    public func CreateObjCConformsToProtocolCall(id: Expr, cls: Expr, file: Option<File>): Expr {
        let conformsToProtocolDecl = bridge.GetObjCConformsToProtocolDecl().getOrThrow()
        let args = ArrayList<FuncArg>([CreateFuncArg(id), CreateFuncArg(cls)])
        let call = CreateCallExpr(CreateRefExpr(conformsToProtocolDecl), args, Some(conformsToProtocolDecl),
            Some(TypeManager.GetBoolTy()), CallKind.CALL_DECLARED_FUNCTION)
        return WithinFile<CallExpr>(call, file)
    }

    public func CreateGetClassCall(className: String, curFile: Option<File>): Expr {
        let classNameLiteral = CreateLitConstExpr(LitConstKind.STRING, className, TyOf(GetStringDecl(importManager)))
        let args = ArrayList<FuncArg>([CreateFuncArg(classNameLiteral)])
        return CreateCall(bridge.GetGetClassDecl(), curFile, args: args).getOrThrow()
    }

    public func CreateGetClassCall(cls: ClassLikeDecl, curFile: Option<File>): Expr {
        let classNameFunc = FindMirrorMember(GET_OBJ_C_CLASS_IDENT, cls) as FuncDecl
        CJC_NULLPTR_CHECK(classNameFunc)
        return CreateCall(classNameFunc, curFile).getOrThrow()
    }

    public func CreateGetClassCall(ty: ClassLikeTy, curFile: Option<File>): Expr {
        return CreateGetClassCall(ty.name, curFile)
    }

    public func CreateGetProtoCall(protoName: String, curFile: Option<File>): Expr {
        let protoNameLiteral = CreateLitConstExpr(LitConstKind.STRING, protoName, TyOf(GetStringDecl(importManager)))
        let args = ArrayList<FuncArg>([CreateFuncArg(protoNameLiteral)])
        return CreateCall(bridge.GetGetProtoDecl(), curFile, args: args).getOrThrow()
    }

    public func CreateObjCReleaseCall(nativeHandle: Expr): Expr {
        let releaseDecl = bridge.GetObjCReleaseDecl().getOrThrow()
        let args = ArrayList<FuncArg>([CreateFuncArg(nativeHandle)])
        return CreateCallExpr(CreateRefExpr(releaseDecl), args, None,
            Some(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)),
            CallKind.CALL_DECLARED_FUNCTION)
    }

    public func CreateObjCRespondsToSelectorCall(cls: Expr, selector: Expr, file: Option<File>): Expr {
        let respondsToSelectorDecl = bridge.GetObjCRespondsToSelectorDecl().getOrThrow()
        let args = ArrayList<FuncArg>([CreateFuncArg(cls), CreateFuncArg(selector)])
        let call = CreateCallExpr(CreateRefExpr(respondsToSelectorDecl), args, Some(respondsToSelectorDecl),
            Some(TypeManager.GetBoolTy()), CallKind.CALL_DECLARED_FUNCTION)
        return WithinFile<CallExpr>(call, file)
    }

    public func CreateGetSuperClassExpr(objCSuper: Expr, file: Option<File>): Expr {
        let getSuperClassDecl = bridge.GetGetSuperClassDecl().getOrThrow()
        let args = ArrayList<FuncArg>([CreateFuncArg(objCSuper)])
        let call = CreateCallExpr(CreateRefExpr(getSuperClassDecl), args, Some(getSuperClassDecl),
            bridge.GetNativeObjCClassTy(), CallKind.CALL_DECLARED_FUNCTION)
        return WithinFile<CallExpr>(call, file)
    }

    public func CreateWithObjCSuperScope(nativeHandle: Expr, outerDecl: ClassDecl, retTy: Ty,
        bodyFactory: (Expr, Expr) -> ArrayList<Node>): Expr {
        CJC_ASSERT(IsObjCCompatible(retTy, TypePosition.OUT))
        let withObjCSuperDecl = bridge.GetWithObjCSuperDecl().getOrThrow()
        let unwrappedTy = typeMapper.Cj2CType(retTy)
        let withObjCSuperRef = CreateRefExpr(withObjCSuperDecl)
        withObjCSuperRef.instTys.add(unwrappedTy)
        withObjCSuperRef.SetTy(typeManager.GetInstantiatedTy(TyOf(withObjCSuperDecl),
            GenerateTypeMapping(withObjCSuperDecl, withObjCSuperRef.instTys)))
        withObjCSuperRef.typeArguments.add(CreateType(unwrappedTy))

        let receiverParam = WithinFile<FuncParam>(CreateFuncParam("receiver", None, None,
            bridge.GetNativeObjCIdTy()), nativeHandle.curFile)
        let receiverRef = WithinFile<RefExpr>(CreateRefExpr(receiverParam), nativeHandle.curFile)
        let objCSuperParam = WithinFile<FuncParam>(CreateFuncParam("objCSuper", None, None,
            bridge.GetNativeObjCSuperPtrTy()), nativeHandle.curFile)
        let objCSuperRef = WithinFile<RefExpr>(CreateRefExpr(objCSuperParam), nativeHandle.curFile)
        let actionParams = ArrayList<FuncParam>([receiverParam, objCSuperParam])

        let objcName = NameGenerator.GetObjCDeclName(outerDecl)
        let classNameExpr = CreateLitConstExpr(LitConstKind.STRING, objcName,
            TyOf(GetStringDecl(importManager)))
        let args = ArrayList<FuncArg>([
            CreateFuncArg(nativeHandle),
            CreateFuncArg(classNameExpr),
            CreateFuncArg(WrapReturningLambdaExpr(typeManager,
                bodyFactory(receiverRef, objCSuperRef), lambdaParams: actionParams))
        ])
        let realRetTy = FunctionTypeOf(withObjCSuperRef).retTy
        return CreateCallExpr(withObjCSuperRef, args, Some(withObjCSuperDecl), Some(realRetTy),
            CallKind.CALL_DECLARED_FUNCTION)
    }

    public func CreateRegisterNameCall(selectorExpr: Expr): CallExpr {
        let args = ArrayList<FuncArg>([CreateFuncArg(selectorExpr)])
        return CreateCall(bridge.GetRegisterNameDecl(), selectorExpr.curFile, args: args).getOrThrow()
    }

    public func CreateRegisterNameCall(selector: String, curFile: Option<File>): CallExpr {
        let selectorLiteral = CreateLitConstExpr(LitConstKind.STRING, selector,
            TyOf(GetStringDecl(importManager)))
        selectorLiteral.curFile = curFile
        return CreateRegisterNameCall(selectorLiteral)
    }

    public func CreateAllocCall(className: Expr): CallExpr {
        let args = ArrayList<FuncArg>([CreateFuncArg(className)])
        return CreateCall(bridge.GetAllocDecl(), className.curFile, args: args).getOrThrow()
    }

    public func CreateAllocCall(decl: Decl, curFile: Option<File>): CallExpr {
        let objcName = NameGenerator.GetObjCDeclName(decl)
        return CreateAllocCall(WithinFile<Expr>(CreateGetCachedClassAccess(objcName, curFile), curFile))
    }

    public func CreateObjCMsgSendCall(ty: FuncTy, funcType: FuncType,
        funcArgs: ArrayList<Expr>): CallExpr {
        let msgSendDecl = bridge.GetObjCMsgSendDecl().getOrThrow()
        let msgSendRetTy = TyOf(BodyOf(msgSendDecl).retType.getOrThrow())
        let msgSendExpr = CreateCallExpr(CreateRefExpr(msgSendDecl), ArrayList<FuncArg>(), None,
            Some(msgSendRetTy), CallKind.CALL_INVALID)
        return CreateMessagePointerCall(msgSendExpr, ty, funcType, funcArgs)
    }

    private func CreateMessagePointerCall(msgSendExpr: CallExpr, ty: FuncTy, funcType: FuncType,
        funcArgs: ArrayList<Expr>): CallExpr {
        let retTy = TyOf(funcType.retType.getOrThrow())

        let cFuncDecl = importManager.GetCoreDecl<BuiltInDecl>(CFUNC_NAME).getOrThrow()
        let cFuncRefExpr = CreateRefExpr(cFuncDecl)
        cFuncRefExpr.SetTy(ty)
        cFuncRefExpr.typeArguments.add(funcType)
        let cFuncArgs = ArrayList<FuncArg>([CreateFuncArg(msgSendExpr)])
        let cFuncCallExpr = CreateCallExpr(cFuncRefExpr, cFuncArgs, None, Some(ty),
            CallKind.CALL_FUNCTION_PTR)

        let msgSendCallArgs = ArrayList<FuncArg>()
        for (argExpr in funcArgs) {
            msgSendCallArgs.add(CreateFuncArg(argExpr))
        }
        return CreateCallExpr(cFuncCallExpr, msgSendCallArgs, None, Some(retTy),
            CallKind.CALL_FUNCTION_PTR)
    }

    public func CreateObjCMsgSendCall(nativeHandle: Expr, selector: String, retTy: Ty,
        args: ArrayList<Expr>): CallExpr {
        let selectorCall = CreateGetCachedSelectorAccess(selector, nativeHandle.curFile)
        let funcType = FuncType()
        funcType.retType = CreateType(retTy)
        args.add(selectorCall, at: 0)
        args.add(nativeHandle, at: 0)
        let paramTys = ArrayList<Ty>()
        for (param in args) {
            let paramTy = TyOf(param)
            funcType.paramTypes.add(CreateType(paramTy))
            paramTys.add(paramTy)
        }
        let cfg = FuncTyConfig()
        cfg.isC = true
        let funcTy = typeManager.GetFunctionTy(paramTys.toArray(), retTy, cfg: cfg)
        funcType.SetTy(funcTy)
        return CreateObjCMsgSendCall(funcTy, funcType, args)
    }

    public func CreateMethodCallViaMsgSend(fd: FuncDecl, nativeHandle: Expr,
        rawArgs: ArrayList<Expr>): Expr {
        let objcName = NameGenerator.GetObjCDeclName(fd)
        let funcTy = FunctionTypeOf(fd)
        return CreateObjCMsgSendCall(nativeHandle, objcName, typeMapper.Cj2CType(funcTy.retTy), rawArgs)
    }

    public func CreateMethodCallViaMsgSend(fd: FuncDecl, handle: Expr): Expr {
        CJC_NULLPTR_CHECK(fd.outerDecl)
        CJC_ASSERT(IsObjCCompatible(TyOf(fd.outerDecl.getOrThrow())))
        CJC_NULLPTR_CHECK(fd.funcBody)
        CJC_ASSERT(!BodyOf(fd).paramLists.isEmpty())
        let curFile = handle.curFile
        let params = BodyOf(fd).paramLists[0].params
        let args = ArrayList<Expr>()
        for (param in params) {
            args.add(UnwrapEntity(WithinFile<RefExpr>(CreateRefExpr(param), curFile)))
        }
        return CreateMethodCallViaMsgSend(fd, handle, args)
    }

    public func CreateAllocInitCall(fd: FuncDecl): Expr {
        CJC_ASSERT(fd.TestAttr(Attribute.CONSTRUCTOR) || IsObjCInitMethod(fd))
        CJC_NULLPTR_CHECK(fd.outerDecl)
        let mirror = fd.outerDecl.flatMap({ value => value as ClassDecl }) ??
            throw NoneValueException("Expected ClassDecl")
        CJC_ASSERT(mirror.astKind == ASTKind.CLASS_DECL)
        let allocCall = CreateAllocCall(mirror, mirror.curFile)
        return CreateMethodCallViaMsgSend(fd, allocCall)
    }

    public func CreatePropGetterCallViaMsgSend(pd: PropDecl, nativeHandle: Expr): Expr {
        let objcName = nameGenerator.GetObjCGetterName(pd)
        return CreateObjCMsgSendCall(nativeHandle, objcName, typeMapper.Cj2CType(TyOf(pd)),
            ArrayList<Expr>())
    }

    public func CreatePropSetterCallViaMsgSend(pd: PropDecl, nativeHandle: Expr, arg: Expr): Expr {
        let objcName = nameGenerator.GetObjCSetterName(pd)
        let args = ArrayList<Expr>([arg])
        return CreateObjCMsgSendCall(nativeHandle, objcName, typeMapper.Cj2CType(TyOf(pd)), args)
    }

    public func CreateFuncCallViaOpaquePointer(pointer: Expr, retTy: Ty, args: ArrayList<Expr>): Expr {
        let argTys = ArrayList<Ty>()
        for (arg in args) {
            argTys.add(TyOf(arg))
        }
        let cfg = FuncTyConfig()
        cfg.isC = true
        let funcTy = typeManager.GetFunctionTy(argTys.toArray(), retTy, cfg: cfg)
        let cFuncDecl = importManager.GetCoreDecl<BuiltInDecl>(CFUNC_NAME).getOrThrow()
        let cFuncRefExpr = CreateRefExpr(cFuncDecl)
        cFuncRefExpr.SetTy(funcTy)
        cFuncRefExpr.instTys.add(funcTy)
        let cFuncArgs = ArrayList<FuncArg>([CreateFuncArg(pointer)])
        let cFuncCallExpr = CreateCallExpr(cFuncRefExpr, cFuncArgs, None, Some(funcTy),
            CallKind.CALL_FUNCTION_PTR)
        let actualArgs = ArrayList<FuncArg>()
        for (arg in args) {
            actualArgs.add(CreateFuncArg(arg))
        }
        return CreateCallExpr(cFuncCallExpr, actualArgs, None, Some(retTy), CallKind.CALL_FUNCTION_PTR)
    }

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
            autoreleasePoolRef.SetTy(typeManager.GetInstantiatedTy(TyOf(autoreleasePoolDecl),
                GenerateTypeMapping(autoreleasePoolDecl, autoreleasePoolRef.instTys)))
            autoreleasePoolRef.typeArguments.add(CreateType(unwrappedTy))
        }
        let args = ArrayList<FuncArg>([CreateFuncArg(WrapReturningLambdaExpr(typeManager, actions))])
        let retTy = FunctionTypeOf(autoreleasePoolRef).retTy
        return CreateCallExpr(autoreleasePoolRef, args, Some(autoreleasePoolDecl), Some(retTy),
            CallKind.CALL_DECLARED_FUNCTION)
    }

    public func CreateGetInstanceVariableCall(field: PropDecl, nativeHandle: Expr): CallExpr {
        let getInstanceVariableDecl: FuncDecl
        let getInstanceVariableRef: RefExpr
        let curFile = nativeHandle.curFile
        if (IsObjCObjectType(TyOf(field))) {
            getInstanceVariableDecl = bridge.GetGetInstanceVariableObjDecl().getOrThrow()
            getInstanceVariableRef = CreateRefExpr(getInstanceVariableDecl)
        } else {
            getInstanceVariableDecl = bridge.GetGetInstanceVariableDecl().getOrThrow()
            getInstanceVariableRef = CreateRefExpr(getInstanceVariableDecl)
            getInstanceVariableRef.instTys.add(typeMapper.Cj2CType(TyOf(field)))
            getInstanceVariableRef.SetTy(typeManager.GetInstantiatedTy(
                TyOf(getInstanceVariableDecl),
                GenerateTypeMapping(getInstanceVariableDecl, getInstanceVariableRef.instTys)))
        }
        let objcName = NameGenerator.GetObjCDeclName(field)
        let nameExpr = WithinFile<LitConstExpr>(CreateLitConstExpr(LitConstKind.STRING, objcName,
            TyOf(GetStringDecl(importManager))), curFile)
        let args = ArrayList<FuncArg>([CreateFuncArg(nativeHandle), CreateFuncArg(nameExpr)])
        let retTy = FunctionTypeOf(getInstanceVariableRef).retTy
        let call = CreateCallExpr(getInstanceVariableRef, args, Some(getInstanceVariableDecl), Some(retTy),
            CallKind.CALL_DECLARED_FUNCTION)
        return WithinFile<CallExpr>(call, curFile)
    }

    public func CreateSetInstanceVariableCall(field: PropDecl, nativeHandle: Expr, value: Expr): CallExpr {
        let setInstanceVariableDecl: FuncDecl
        let setInstanceVariableRef: RefExpr
        let curFile = nativeHandle.curFile
        if (IsObjCObjectType(TyOf(field))) {
            setInstanceVariableDecl = bridge.GetSetInstanceVariableObjDecl().getOrThrow()
            setInstanceVariableRef = CreateRefExpr(setInstanceVariableDecl)
        } else {
            setInstanceVariableDecl = bridge.GetSetInstanceVariableDecl().getOrThrow()
            setInstanceVariableRef = CreateRefExpr(setInstanceVariableDecl)
            setInstanceVariableRef.instTys.add(typeMapper.Cj2CType(TyOf(field)))
            setInstanceVariableRef.SetTy(typeManager.GetInstantiatedTy(
                TyOf(setInstanceVariableDecl),
                GenerateTypeMapping(setInstanceVariableDecl, setInstanceVariableRef.instTys)))
        }
        let objcName = NameGenerator.GetObjCDeclName(field)
        let nameExpr = WithinFile<LitConstExpr>(CreateLitConstExpr(LitConstKind.STRING, objcName,
            TyOf(GetStringDecl(importManager))), curFile)
        let args = ArrayList<FuncArg>([CreateFuncArg(nativeHandle), CreateFuncArg(nameExpr), CreateFuncArg(value)])
        let call = CreateCallExpr(setInstanceVariableRef, args, Some(setInstanceVariableDecl),
            Some(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)), CallKind.CALL_DECLARED_FUNCTION)
        return WithinFile<CallExpr>(call, curFile)
    }

    public func CreateMethodCallViaMsgSendSuper(fd: FuncDecl, receiver: Expr, objCSuper: Expr,
        rawArgs: ArrayList<Expr>): Expr {
        let objcName = NameGenerator.GetObjCDeclName(fd)
        let funcTy = FunctionTypeOf(fd)
        return CreateObjCMsgSendSuperCall(receiver, objCSuper, objcName,
            typeMapper.Cj2CType(funcTy.retTy), rawArgs)
    }

    public func CreatePropGetterCallViaMsgSendSuper(pd: PropDecl, receiver: Expr, objCSuper: Expr): Expr {
        let objcName = NameGenerator.GetObjCDeclName(pd)
        return CreateObjCMsgSendSuperCall(receiver, objCSuper, objcName,
            typeMapper.Cj2CType(TyOf(pd)), ArrayList<Expr>())
    }

    public func CreatePropSetterCallViaMsgSendSuper(pd: PropDecl, receiver: Expr, objCSuper: Expr,
        value: Expr): Expr {
        var objcName = NameGenerator.GetObjCDeclName(pd)
        objcName = "set" + objcName[0..1].toAsciiUpper() + objcName[1..] + ":"
        let args = ArrayList<Expr>([value])
        return CreateObjCMsgSendSuperCall(receiver, objCSuper, objcName,
            typeMapper.Cj2CType(TyOf(pd)), args)
    }

    public func CreateObjCMsgSendSuperCall(receiver: Expr, objCSuper: Expr, selector: String,
        retTy: Ty, rawArgs: ArrayList<Expr>): CallExpr {
        let selectorCall = CreateGetCachedSelectorAccess(selector, receiver.curFile)
        let funcType = FuncType()
        funcType.retType = CreateType(retTy)
        rawArgs.add(CloneExpr(selectorCall), at: 0)
        rawArgs.add(receiver, at: 0)
        let paramTys = ArrayList<Ty>()
        for (param in rawArgs) {
            let paramTy = TyOf(param)
            funcType.paramTypes.add(CreateType(paramTy))
            paramTys.add(paramTy)
        }
        let cfg = FuncTyConfig()
        cfg.isC = true
        let funcTy = typeManager.GetFunctionTy(paramTys.toArray(), retTy, cfg: cfg)
        funcType.SetTy(funcTy)
        return CreateObjCMsgSendSuperCall(objCSuper, selectorCall, funcTy, funcType, rawArgs)
    }

    public func CreateObjCMsgSendSuperCall(objCSuper: Expr, selector: Expr, ty: FuncTy,
        funcType: FuncType, funcArgs: ArrayList<Expr>): CallExpr {
        let msgSendSuperDecl = bridge.GetObjCMsgSendSuperDecl().getOrThrow()
        let msgSendSuperArgs = ArrayList<FuncArg>([CreateFuncArg(objCSuper), CreateFuncArg(selector)])
        let msgSendSuperRetTy = TyOf(BodyOf(msgSendSuperDecl).retType.getOrThrow())
        let msgSendSuperExpr = CreateCallExpr(CreateRefExpr(msgSendSuperDecl), msgSendSuperArgs, None,
            Some(msgSendSuperRetTy), CallKind.CALL_DECLARED_FUNCTION)
        return CreateMessagePointerCall(msgSendSuperExpr, ty, funcType, funcArgs)
    }

    // respondsToSelector needs the declared class result, not Bool (UB-007).
    public func CreateObjectGetClassCall(id: Expr, curFile: Option<File>): Expr {
        let objectGetClassDecl = bridge.GetObjectGetClassDecl().getOrThrow()
        let args = ArrayList<FuncArg>([CreateFuncArg(id)])
        let retTy = FunctionTypeOf(objectGetClassDecl).retTy
        let call = CreateCallExpr(CreateRefExpr(objectGetClassDecl), args, Some(objectGetClassDecl), Some(retTy),
            CallKind.CALL_DECLARED_FUNCTION)
        return WithinFile<CallExpr>(call, curFile)
    }

    public func CreateConvertToNSStringCall(id: Expr, classDecl: ClassDecl, curFile: Option<File>): Expr {
        let convertDecl = bridge.GetConvertToNSStringDecl().getOrThrow()
        let args = ArrayList<FuncArg>([CreateFuncArg(id)])
        let nativeObjCIdTy = bridge.GetNativeObjCIdTy().getOrThrow()
        let convertCallExpr = CreateCallExpr(CreateRefExpr(convertDecl), args, Some(convertDecl),
            Some(nativeObjCIdTy), CallKind.CALL_DECLARED_FUNCTION)
        let ctorArgs = ArrayList<FuncArg>([CreateFuncArg(convertCallExpr)])
        let realTarget = GetBaseCtor(classDecl).getOrThrow()
        let thisCall = CreateThisCall(classDecl, realTarget, TyOf(realTarget),
            curFile.getOrThrow(), ctorArgs)
        AddMarkerToCallIfNeeded(thisCall)
        return thisCall
    }

    public func CreateDescriptionAsStringCall(id: Expr): Expr {
        let convertDecl = bridge.GetDescriptionAsStringDecl().getOrThrow()
        let args = ArrayList<FuncArg>([CreateFuncArg(id)])
        return CreateCall(Some(convertDecl), convertDecl.curFile, args: args).getOrThrow()
    }
}
