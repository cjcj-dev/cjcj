package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::sema.{GenerateTypeMapping, TypeManager}
import cjcj::sema.NativeFFI.{FFICreateOptionSomeRef, FFICreateOptionNoneRef, FFIGetOptionTy,
    CreateIsPtrNullCheckCall, CreateBoolMatch, CreateCall, CreateMemberCall, CreateThisRef, CreateType, WithinFile,
    WrapReturningLambdaCall, WrapReturningLambdaExpr}
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, CJC_NULLPTR_CHECK, V_COMPILER}

// C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.h:29-35.
public enum Retain {
    | UNRETAINED
    | RETAINED
    | RETAIN_AUTORELEASED_RETURN_VALUE
}

extend ASTFactory {
    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:93-104.
    public func CreateNativeHandleExpr(entity: Expr): Expr {
        let entityTy = entity.GetTy().getOrThrow()
        CJC_ASSERT(IsObjCMirror(entityTy) || IsObjCImpl(entityTy) ||
            IsObjCMirrorInterfaceHandleWrapper(entityTy))
        let entityClassTy = (entityTy as ClassLikeTy).getOrThrow()
        let getter = GetNativeHandleGetter(entityClassTy.commonDecl.getOrThrow()).getOrThrow()
        let getterMemberAccess = WithinFile<MemberAccess>(CreateMemberAccess(entity, getter), entity.curFile)
        let getterTy = (getter.GetTy().getOrThrow() as FuncTy).getOrThrow()
        let getterCall = CreateCallExpr(getterMemberAccess, ArrayList<FuncArg>(), Some(getter),
            Some(getterTy.retTy), CallKind.CALL_DECLARED_FUNCTION)
        return WithinFile<CallExpr>(getterCall, entity.curFile)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:106-113.
    public func CreateNativeHandleExpr(ty: ClassLikeTy, curFile: Option<File>): Expr {
        CJC_ASSERT(IsObjCMirror(ty) || IsObjCImpl(ty) ||
            IsObjCMirrorInterfaceHandleWrapper(ty))
        let commonDecl: Option<Decl> = if (let Some(decl) <- ty.commonDecl) { Some(decl) } else { None }
        return CreateNativeHandleExpr(CreateThisRef(commonDecl, Some(ty), curFile))
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:115-124.
    public func CreateNativeHandleExpr(decl: ClassLikeDecl, isStatic: Bool, curFile: Option<File>): Expr {
        if (!isStatic) {
            return CreateNativeHandleExpr((decl.GetTy().getOrThrow() as ClassLikeTy).getOrThrow(), curFile)
        }
        return CreateGetClassCall(decl, curFile)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:348-388.
    public func CreateOptionMatch(selector: Expr, someBranch: (VarDecl) -> Expr,
        noneBranch: () -> Expr, ty: Ty): Expr {
        let curFile = selector.curFile.getOrThrow()
        let optionTy = selector.GetTy().getOrThrow()
        CJC_ASSERT(optionTy.IsCoreOptionType())
        let optionArgTy = optionTy.typeArgs[0]

        let varPattern = CreateVarPattern(V_COMPILER, Some(optionArgTy))
        varPattern.curFile = curFile
        let someArgVar = varPattern.varDecl.getOrThrow()
        someArgVar.curFile = curFile
        let somePattern = EnumPattern()
        somePattern.SetTy(optionTy)
        somePattern.constructor = FFICreateOptionSomeRef(importManager, typeManager, optionArgTy)
        somePattern.patterns.add(varPattern)
        somePattern.curFile = curFile
        let caseSome = CreateMatchCase(somePattern, someBranch(someArgVar))

        let nonePattern = EnumPattern()
        nonePattern.constructor = FFICreateOptionNoneRef(importManager, typeManager, optionArgTy)
        nonePattern.SetTy(nonePattern.constructor.getOrThrow().GetTy().getOrThrow())
        nonePattern.curFile = curFile
        let caseNone = CreateMatchCase(nonePattern, noneBranch())
        let cases = ArrayList<MatchCase>()
        cases.add(caseSome)
        cases.add(caseNone)
        return WithinFile<MatchExpr>(CreateMatchExpr(selector, cases, ty), curFile)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:391-394.
    public func GetObjCTy(): Ty {
        return typeManager.GetPointerTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:396-403.
    public func CreateObjCobjectNull(): Expr {
        let pointerExpr = PointerExpr()
        let typeNode = Type()
        typeNode.SetTy(GetObjCTy())
        pointerExpr.typeNode = typeNode
        pointerExpr.SetTy(typeNode.GetTy().getOrThrow())
        return pointerExpr
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:412-429.
    public func UnwrapObjCMirrorOption(entity: Expr, ty: Ty): Expr {
        let curFile = entity.curFile.getOrThrow()
        return CreateOptionMatch(entity,
            { value: VarDecl => UnwrapEntity(WithinFile<RefExpr>(CreateRefExpr(value), curFile)) },
            { => CreateObjCobjectNull() }, typeMapper.Cj2CType(ty))
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:459-479.
    public func CreateOptionalMethodGuard(msgSend: Expr, cls: Expr, selector: String,
        curFile: Option<File>): Expr {
        let baseTy = msgSend.GetTy().getOrThrow()
        let selectorCall = CreateGetCachedSelectorAccess(selector, curFile)
        let respondsToSelectorCall = CreateObjCRespondsToSelectorCall(cls, selectorCall, curFile)
        let falseBranch = WithinFile<ThrowExpr>(
            CreateThrowOptionalMethodUnimplemented(curFile.getOrThrow()), curFile)
        let boolMatch = CreateBoolMatch(respondsToSelectorCall, msgSend, falseBranch, baseTy)
        let nodes = ArrayList<Node>()
        nodes.add(boolMatch)
        return WrapReturningLambdaCall(typeManager, nodes)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:481-510.
    public func CreateMirrorConstructorCall(entity: Expr, mirrorTy: Ty): Option<Expr> {
        let curFile = entity.curFile
        let classLikeTy = (mirrorTy as ClassLikeTy) ?? return None
        if (let Some(decl) <- classLikeTy.commonDecl && decl.TestAttr(Attribute.OBJ_C_FOREIGN)) {
            let mirror = (decl as ClassDecl) ?? GetObjCMirrorInterfaceHandleWrapper(importManager, decl).getOrThrow()
            let mirrorCtor = GetBaseCtor(mirror).getOrThrow()
            let args = ArrayList<FuncArg>()
            args.add(CreateFuncArg(entity))
            let call = CreateCall(Some(mirrorCtor), curFile, args: args).getOrThrow()
            AddMarkerToCallIfNeeded(call)
            call.callKind = CallKind.CALL_OBJECT_CREATION
            call.SetTy(mirrorTy)
            return Some(call)
        }

        CJC_ABORT()
        return None
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:126-176.
    public func UnwrapEntity(expr: Expr): Expr {
        let exprTy = expr.GetTy().getOrThrow()
        if (IsObjCMirror(exprTy) || IsObjCImpl(exprTy)) {
            return CreateNativeHandleExpr(expr)
        }
        if (exprTy.IsCoreOptionType()) {
            let innerTy = exprTy.typeArgs[0]
            if (IsObjCMirror(innerTy) || IsObjCImpl(innerTy)) {
                return UnwrapObjCMirrorOption(expr, innerTy)
            }
        }
        if (IsObjCPointer(exprTy)) {
            CJC_ASSERT(exprTy.typeArgs.size == 1)
            let elementType = exprTy.typeArgs[0]
            let field = bridge.GetObjCPointerPointerField().getOrThrow()
            return CreateUnsafePointerCast(CreateMemberAccess(expr, field), typeMapper.Cj2CType(elementType))
        }
        if (IsObjCFunc(exprTy)) {
            CJC_ASSERT(exprTy.typeArgs.size == 1)
            let mappedTy = typeMapper.Cj2CType(exprTy)
            let getter = bridge.GetObjCFuncFPointerAccessor().getOrThrow()
            CJC_ASSERT(mappedTy.IsPointer())
            return CreateUnsafePointerCast(CreateMemberCall(expr, getter), mappedTy.typeArgs[0])
        }
        if (IsObjCBlock(exprTy)) {
            CJC_ASSERT(exprTy.typeArgs.size == 1)
            let mappedTy = typeMapper.Cj2CType(exprTy)
            let abiPointer = bridge.GetObjCBlockAbiPointerAccessor().getOrThrow()
            CJC_ASSERT(mappedTy.IsPointer())
            return CreateUnsafePointerCast(CreateMemberCall(expr, abiPointer), mappedTy.typeArgs[0])
        }
        CJC_ASSERT(exprTy.IsPrimitive() || exprTy.IsPointer() || Ty.IsCStructType(exprTy) ||
            exprTy.IsCFunc() || exprTy.IsCString())
        return expr
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1607-1620.
    // Upstream a51ced71, ASTFactory.cpp:1151-1173,1958-1963.
    public func ApplyRetain(expr: Expr, withRetain: Retain): Expr {
        match (withRetain) {
            case Retain.RETAINED => CreateObjCRetainCall(expr)
            case Retain.RETAIN_AUTORELEASED_RETURN_VALUE => CreateObjCRetainAutoreleasedReturnValueCall(expr)
            case Retain.UNRETAINED => expr
        }
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1622-1676.
    public func CreateNativeLambdaForBlockType(ty: Ty, curFile: Option<File>): Expr {
        let funcTy = (ty as FuncTy).getOrThrow()
        let nativeBlockABITy = bridge.GetNativeBlockABIDecl().getOrThrow().GetTy().getOrThrow()
        let cArgTys = ArrayList<Ty>()
        cArgTys.add(typeManager.GetPointerTy(nativeBlockABITy))
        for (argTy in funcTy.paramTys) {
            cArgTys.add(typeMapper.Cj2CType(argTy))
        }
        let cResultTy = typeMapper.Cj2CType(funcTy.retTy)
        let cfg = FuncTyConfig()
        cfg.isC = true
        let cFuncTy = typeManager.GetFunctionTy(cArgTys.toArray(), cResultTy, cfg: cfg)

        let lambdaParams = ArrayList<FuncParam>()
        for ((index, cTy) in cArgTys.iterator().enumerate()) {
            lambdaParams.add(CreateFuncParam("arg${index}", None, None, cTy))
        }

        let getLambdaFromBlockDecl = bridge.GetObjCGetLambdaFromBlockDecl().getOrThrow()
        let getLambdaFromBlockRef = WithinFile<RefExpr>(CreateRefExpr(getLambdaFromBlockDecl), curFile)
        getLambdaFromBlockRef.instTys.add(ty)
        let getLambdaFromBlockFuncTy =
            (getLambdaFromBlockRef.GetTy().getOrThrow() as FuncTy).getOrThrow()
        getLambdaFromBlockRef.SetTy(typeManager.GetFunctionTy(getLambdaFromBlockFuncTy.paramTys.toArray(), ty))
        let getLambdaFromBlockArgs = ArrayList<FuncArg>()
        getLambdaFromBlockArgs.add(CreateFuncArg(
            WithinFile<RefExpr>(CreateRefExpr(lambdaParams[0]), curFile)))
        let cangjieFuncExpr = CreateCallExpr(getLambdaFromBlockRef, getLambdaFromBlockArgs,
            Some(getLambdaFromBlockDecl), Some(ty), CallKind.CALL_INVALID)

        let cangjieFuncArgs = ArrayList<FuncArg>()
        for (index in 1..lambdaParams.size) {
            let paramRef = WithinFile<RefExpr>(CreateRefExpr(lambdaParams[index]), curFile)
            cangjieFuncArgs.add(CreateFuncArg(WrapEntity(paramRef, funcTy.paramTys[index - 1],
                withRetain: Retain.RETAINED)))
        }
        let resultCangjie = CreateCallExpr(cangjieFuncExpr, cangjieFuncArgs, None, Some(cResultTy),
            CallKind.CALL_INVALID)
        let body = ArrayList<Node>()
        body.add(UnwrapEntity(resultCangjie))
        let lambda = WrapReturningLambdaExpr(typeManager, body, lambdaParams: lambdaParams)
        lambda.SetTy(cFuncTy)
        return lambda
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:1678-1718.
    public func CreateObjCBlockFromLambdaCall(funcExpr: Expr): Expr {
        let curFile = funcExpr.curFile
        let funcTy = (funcExpr.GetTy().getOrThrow() as FuncTy).getOrThrow()
        let creatorFunc = bridge.GetObjCStoreLambdaAsBlockDecl().getOrThrow()
        let cFuncLambda = CreateNativeLambdaForBlockType(funcTy, curFile)
        let creatorFuncArgs = ArrayList<FuncArg>()
        creatorFuncArgs.add(CreateFuncArg(funcExpr, "", typeManager.GetAnyTy()))

        let nativeBlockABITy = bridge.GetNativeBlockABIDecl().getOrThrow().GetTy().getOrThrow()
        let cfg = FuncTyConfig()
        cfg.isC = true
        let nativeAbiErasedFuncTy = typeManager.GetFunctionTy([typeManager.GetPointerTy(nativeBlockABITy)],
            TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT), cfg: cfg)
        creatorFuncArgs.add(CreateFuncArg(CreateUnsafePointerCast(cFuncLambda, nativeAbiErasedFuncTy)))

        let cangjieBlockABITy = bridge.GetCangjieBlockABIDecl().getOrThrow().GetTy().getOrThrow()
        let pointerToAbiTy = typeManager.GetPointerTy(cangjieBlockABITy)
        let objcBlockDecl = bridge.GetObjCBlockDecl().getOrThrow()
        let instTys = ArrayList<Ty>()
        instTys.add(funcTy)
        let objcBlockTy = typeManager.GetInstantiatedTy(objcBlockDecl.GetTy().getOrThrow(),
            GenerateTypeMapping(objcBlockDecl, instTys))
        let nativeBlockExpr = CreateCallExpr(WithinFile<RefExpr>(CreateRefExpr(creatorFunc), curFile),
            creatorFuncArgs, Some(creatorFunc), Some(pointerToAbiTy), CallKind.CALL_DECLARED_FUNCTION)
        let blockConstructor = bridge.GetObjCBlockConstructorFromCangjie().getOrThrow()
        let blockConstructorRef = WithinFile<RefExpr>(CreateRefExpr(blockConstructor), curFile)
        blockConstructorRef.instTys.add(funcTy)
        blockConstructorRef.SetTy(typeManager.GetFunctionTy([pointerToAbiTy], objcBlockTy))
        let constructorArgs = ArrayList<FuncArg>()
        constructorArgs.add(CreateFuncArg(nativeBlockExpr))
        return CreateCallExpr(blockConstructorRef, constructorArgs, Some(blockConstructor), Some(objcBlockTy),
            CallKind.CALL_OBJECT_CREATION)
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2157-2169.
    public func CreateUnsafePointerCast(expr: Expr, elementType: Ty): Expr {
        let exprTy = expr.GetTy().getOrThrow()
        CJC_ASSERT(exprTy.IsPointer() || exprTy.IsCFunc())
        CJC_ASSERT(Ty.IsMetCType(elementType))
        let pointerExpr = PointerExpr()
        let pointerType = typeManager.GetPointerTy(elementType)
        CopyBasicInfo(expr, pointerExpr)
        pointerExpr.arg = CreateFuncArg(expr)
        pointerExpr.SetTy(pointerType)
        pointerExpr.typeNode = CreateType(pointerType)
        pointerExpr.EnableAttr(Attribute.COMPILER_ADD)
        return pointerExpr
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2347-2352.
    public func CreateObjCRetainCall(id: Expr): Expr {
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(id))
        return CreateCall(bridge.GetObjCRetainDecl(), id.curFile, args: args).getOrThrow()
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:2354-2359.
    public func CreateObjCRetainAutoreleasedReturnValueCall(id: Expr): Expr {
        let args = ArrayList<FuncArg>()
        args.add(CreateFuncArg(id))
        return CreateCall(bridge.GetObjCRetainAutoreleasedReturnValue(), id.curFile, args: args).getOrThrow()
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:513-541.
    public func CreateGetObjcEntityOrNullCall(entity: VarDecl, file: Option<File>): Expr {
        return CreateIsPtrNullCheckCall(importManager, typeManager, WithinFile<RefExpr>(CreateRefExpr(entity), file))
    }

    private func GetCheckedMirrorWrapper(decl: ClassLikeDecl): ClassDecl {
        let wrapper = GetObjCMirrorInterfaceHandleWrapper(importManager, decl)
        CJC_NULLPTR_CHECK(wrapper)
        wrapper.getOrThrow()
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:178-296.
    public func WrapEntity(expr: Expr, wrapTy: Ty, withRetain!: Retain = Retain.UNRETAINED): Expr {
        if (IsObjCMirror(wrapTy)) {
            CJC_ASSERT(expr.GetTy().getOrThrow().IsPointer())
            let classLikeTy = (wrapTy as ClassLikeTy).getOrThrow()
            let commonDecl = classLikeTy.commonDecl.getOrThrow()
            let mirror = (commonDecl as ClassDecl) ?? GetCheckedMirrorWrapper(commonDecl)
            let ctor = GetBaseCtor(mirror).getOrThrow()
            let retainedExpr = ApplyRetain(expr, withRetain)

            let args = ArrayList<FuncArg>()
            args.add(CreateFuncArg(retainedExpr))
            let ctorCall = CreateCallExpr(CreateRefExpr(ctor), args, Some(ctor), Some(classLikeTy),
                CallKind.CALL_OBJECT_CREATION)
            AddMarkerToCallIfNeeded(ctorCall)
            return ctorCall
        }

        if (IsObjCImpl(wrapTy)) {
            CJC_ASSERT(expr.GetTy().getOrThrow().IsPointer())
            let retained = ApplyRetain(expr, withRetain)
            let curFile = retained.curFile
            let nodes = ArrayList<Node>()
            let vd = CreateTmpVarDecl(None, retained)
            let ref = WithinFile<RefExpr>(CreateRefExpr(vd), curFile)
            nodes.add(vd)
            let registryId = CreateGetRegistryIdCall((ASTCloner.Clone(ref) as Expr).getOrThrow())
            let impl = (Ty.GetDeclOfTy(wrapTy).getOrThrow() as ClassDecl).getOrThrow()
            nodes.add(CreateObjCImplBaseCtorCall(impl, ref, registryId, curFile, Retain.UNRETAINED))
            return WrapReturningLambdaCall(typeManager, nodes)
        }

        if (IsObjCPointer(wrapTy)) {
            CJC_ASSERT(expr.GetTy().getOrThrow().IsPointer())
            CJC_ASSERT(wrapTy.typeArgs.size == 1)
            let ctor = bridge.GetObjCPointerConstructor().getOrThrow()
            let ctorRef = CreateRefExpr(ctor, expr)
            ctorRef.instTys.add(wrapTy.typeArgs[0])
            ctorRef.typeArguments.add(CreateType(wrapTy.typeArgs[0]))
            let unitPtrExpr = CreateUnsafePointerCast(expr, TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
            let args = ArrayList<FuncArg>()
            args.add(CreateFuncArg(unitPtrExpr))
            return CreateCallExpr(ctorRef, args, Some(ctor), Some(wrapTy), CallKind.CALL_STRUCT_CREATION)
        }

        if (IsObjCFunc(wrapTy)) {
            CJC_ASSERT(expr.GetTy().getOrThrow().IsPointer())
            CJC_ASSERT(wrapTy.typeArgs.size == 1)
            let ctor = bridge.GetObjCFuncConstructor().getOrThrow()
            let ctorRef = CreateRefExpr(ctor, expr)
            ctorRef.instTys.add(wrapTy.typeArgs[0])
            ctorRef.typeArguments.add(CreateType(wrapTy.typeArgs[0]))
            let cfg = FuncTyConfig()
            cfg.isC = true
            let unitFuncTy = typeManager.GetFunctionTy([], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT), cfg: cfg)
            let unitPtrExpr = CreateUnsafePointerCast(expr, unitFuncTy)
            let args = ArrayList<FuncArg>()
            args.add(CreateFuncArg(unitPtrExpr))
            return CreateCallExpr(ctorRef, args, Some(ctor), Some(wrapTy), CallKind.CALL_STRUCT_CREATION)
        }

        if (IsObjCBlock(wrapTy)) {
            CJC_ASSERT(expr.GetTy().getOrThrow().IsPointer())
            CJC_ASSERT(wrapTy.typeArgs.size == 1)
            let ctor = bridge.GetObjCBlockConstructorFromObjC().getOrThrow()
            let ctorRef = CreateRefExpr(ctor, expr)
            ctorRef.instTys.add(wrapTy.typeArgs[0])
            ctorRef.typeArguments.add(CreateType(wrapTy.typeArgs[0]))
            let args = ArrayList<FuncArg>()
            args.add(CreateFuncArg(expr))
            return CreateCallExpr(ctorRef, args, Some(ctor), Some(wrapTy), CallKind.CALL_OBJECT_CREATION)
        }

        if (wrapTy.IsCoreOptionType()) {
            if (let Some(classLikeTy) <- (wrapTy.typeArgs[0] as ClassLikeTy)) {
                if (let Some(decl) <- classLikeTy.commonDecl) {
                    if (decl.TestAnyAttr(Attribute.OBJ_C_FOREIGN, Attribute.OBJ_C_EXPORT)) {
                        return WrapObjCMirrorOption(expr, decl, expr.curFile, withRetain: withRetain)
                    }
                }
            }
        }

        let exprTy = expr.GetTy().getOrThrow()
        CJC_ASSERT(exprTy.IsPrimitive() || Ty.IsCStructType(exprTy) || exprTy.IsCFunc() || exprTy.IsCString() || exprTy.IsPointer())
        CJC_ASSERT(wrapTy.IsPrimitive() || Ty.IsCStructType(wrapTy) || wrapTy.IsCFunc() || wrapTy.IsCString() || wrapTy.IsPointer())
        return expr
    }

    // C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:432-457.
    public func WrapObjCMirrorOption(entity: Expr, mirror: ClassLikeDecl, curFile: Option<File>,
        withRetain!: Retain = Retain.UNRETAINED): Expr {
        let nodes = ArrayList<Node>()
        let baseTy = typeManager.GetPointerTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        let tmpVar = CreateTmpVarDecl(Some(CreateType(baseTy)), Some(entity))
        CopyBasicInfo(tmpVar.initializer.getOrThrow(), tmpVar)
        tmpVar.begin = entity.begin
        tmpVar.curFile = curFile
        let objcrefExpr = WithinFile<RefExpr>(CreateRefExpr(tmpVar), curFile)

        let castTy = mirror.GetTy().getOrThrow()
        let trueBranch = FFICreateOptionNoneRef(importManager, typeManager, castTy)
        let falseBranch = WrapEntity(objcrefExpr, castTy, withRetain: withRetain)

        let isInstanceCall = WithinFile<Expr>(CreateGetObjcEntityOrNullCall(tmpVar, curFile), curFile)
        let boolMatch = CreateBoolMatch(isInstanceCall, trueBranch, falseBranch, FFIGetOptionTy(importManager, typeManager, castTy))
        boolMatch.begin = entity.begin
        boolMatch.end = entity.end
        nodes.add(tmpVar)
        nodes.add(boolMatch)
        return WrapReturningLambdaCall(typeManager, nodes)
    }
}
