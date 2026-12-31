package cjcj::sema.NativeFFI.ObjC

import std.collection.*
import cjcj::ast.*
import cjcj::sema.TypeManager
import cjcj::sema.NativeFFI.{CreateType, CreateUnitType, WithinFile}
import cjcj::utils.{CJC_ASSERT, NATIVE_HANDLE_IDENT, REGISTRY_ID_IDENT}

// C++ src/Sema/NativeFFI/ObjC/Utils/ASTFactory.cpp:37.
private let VALUE_IDENT: String = "value"

extend ASTFactory {
    private func WrapperType(params: ArrayList<FuncParam>, result: Ty): FuncTy {
        let paramTys = ArrayList<Ty>(params.size)
        for (param in params) { paramTys.add(param.GetTy().getOrThrow()) }
        let cfg = FuncTyConfig()
        cfg.isC = true
        typeManager.GetFunctionTy(paramTys.toArray(), result, cfg: cfg)
    }

    private func CreateWrapper(member: Decl, name: String, params: FuncParamList, nodes: ArrayList<Node>,
        ty: FuncTy, result: Type): FuncDecl {
        let paramLists = ArrayList<FuncParamList>()
        paramLists.add(params)
        let body = CreateFuncBody(paramLists, result, CreateBlock(nodes, ty.retTy), ty)
        let wrapper = CreateFuncDecl(name, body, ty)
        wrapper.moduleName = member.moduleName
        wrapper.fullPackageName = member.fullPackageName
        wrapper.EnableAttr(Attribute.C)
        wrapper.EnableAttr(Attribute.GLOBAL)
        wrapper.EnableAttr(Attribute.PUBLIC)
        wrapper.EnableAttr(Attribute.NO_MANGLE)
        body.funcDecl = wrapper
        PutDeclToFile(wrapper, member.curFile.getOrThrow())
        wrapper
    }

    // Upstream a51ced71 ASTFactory.cpp:670-907: ObjC wrappers reconstruct the impl receiver.
    public func CreateGetterWrapper(pd: PropDecl, impl: ClassDecl): FuncDecl {
        let wrapperParamList = FuncParamList()
        let wrapperParams = wrapperParamList.params
        var objTmpVarDecl: Option<VarDecl> = None
        let getter = pd.getters[0]
        let propGetterExpr: MemberAccess
        if (pd.TestAttr(Attribute.STATIC)) {
            propGetterExpr = CreateMemberAccess(WithinFile<RefExpr>(CreateRefExpr(impl), pd.curFile), getter)
        } else {
            let registryIdTy = bridge.GetRegistryIdTy().getOrThrow()
            let registryIdParam = CreateFuncParam(REGISTRY_ID_IDENT, CreateType(registryIdTy), None, registryIdTy)
            wrapperParams.add(registryIdParam)
            let nativeObjCIdTy = bridge.GetNativeObjCIdTy().getOrThrow()
            let selfParam = CreateFuncParam(NATIVE_HANDLE_IDENT, None, None, nativeObjCIdTy)
            let getFromRegistryCall = CreateObjCImplBaseCtorCall(impl, CreateRefExpr(selfParam),
                CreateRefExpr(registryIdParam), pd.curFile, Retain.RETAIN_AUTORELEASED_RETURN_VALUE)
            wrapperParams.add(selfParam)
            let temp = CreateTmpVarDecl(CreateRefType(impl), getFromRegistryCall)
            objTmpVarDecl = Some(temp)
            propGetterExpr = CreateMemberAccess(CreateRefExpr(temp), getter)
        }
        propGetterExpr.curFile = pd.curFile
        propGetterExpr.begin = pd.GetBegin()
        propGetterExpr.end = pd.GetEnd()
        let propGetterCall = CreateCallExpr(propGetterExpr, ArrayList<FuncArg>(), Some(getter), pd.GetTy(),
            CallKind.CALL_DECLARED_FUNCTION)
        let wrapperTy = WrapperType(wrapperParams, typeMapper.Cj2CType(pd.GetTy().getOrThrow()))
        let wrapperNodes = ArrayList<Node>()
        if (let Some(temp) <- objTmpVarDecl) { wrapperNodes.add(temp) }
        var unwrappedGetterCall = UnwrapEntity(propGetterCall)
        if (IsObjCObjectType(pd.GetTy().getOrThrow())) {
            unwrappedGetterCall = CreateObjCRetainCall(unwrappedGetterCall)
        }
        wrapperNodes.add(unwrappedGetterCall)
        CreateWrapper(pd, nameGenerator.GeneratePropGetterWrapperName(pd), wrapperParamList,
            wrapperNodes, wrapperTy, CreateType(wrapperTy.retTy))
    }

    public func CreateSetterWrapper(pd: PropDecl, impl: ClassDecl): FuncDecl {
        let registryIdTy = bridge.GetRegistryIdTy().getOrThrow()
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        let convertedPropTy = typeMapper.Cj2CType(pd.GetTy().getOrThrow())
        let setterParam = CreateFuncParam(VALUE_IDENT, CreateType(convertedPropTy), None, convertedPropTy)

        let wrapperParamList = FuncParamList()
        let wrapperParams = wrapperParamList.params
        let wrapperNodes = ArrayList<Node>()
        let setter = pd.setters[0]
        let originParams = setter.funcBody.getOrThrow().paramLists[0].params
        let propSetterExpr: Expr
        var objTmpVarDecl: Option<Decl> = None
        if (pd.TestAttr(Attribute.STATIC)) {
            wrapperParams.add(setterParam)
            propSetterExpr = CreateMemberAccess(WithinFile<RefExpr>(CreateRefExpr(impl), pd.curFile), setter)
        } else {
            let registryIdParam = CreateFuncParam(REGISTRY_ID_IDENT, CreateType(registryIdTy), None, registryIdTy)
            let nativeObjCIdTy = bridge.GetNativeObjCIdTy().getOrThrow()
            let selfParam = CreateFuncParam(NATIVE_HANDLE_IDENT, None, None, nativeObjCIdTy)
            let getFromRegistryCall = CreateObjCImplBaseCtorCall(impl, CreateRefExpr(selfParam),
                CreateRefExpr(registryIdParam), pd.curFile, Retain.RETAIN_AUTORELEASED_RETURN_VALUE)
            let temp = CreateTmpVarDecl(CreateRefType(impl), getFromRegistryCall)
            objTmpVarDecl = Some(temp)
            wrapperParams.add(registryIdParam)
            wrapperParams.add(selfParam)
            wrapperParams.add(setterParam)
            propSetterExpr = CreateMemberAccess(CreateRefExpr(temp), setter)
        }
        propSetterExpr.curFile = pd.curFile
        propSetterExpr.begin = pd.GetBegin()
        propSetterExpr.end = pd.GetEnd()
        CJC_ASSERT(wrapperParams.size <= 3)
        let wrapperParam = wrapperParams[wrapperParams.size - 1]
        let originParam = originParams[originParams.size - 1]
        let wrappedParamRef = WrapEntity(CreateRefExpr(wrapperParam), originParam.GetTy().getOrThrow())
        let setterArgs = ArrayList<FuncArg>()
        setterArgs.add(CreateFuncArg(wrappedParamRef, wrapperParam.identifier.Val(), originParam.GetTy()))
        let wrapperTy = WrapperType(wrapperParams, unitTy)
        let setterCall = CreateCallExpr(propSetterExpr, setterArgs, Some(setter), Some(unitTy),
            CallKind.CALL_DECLARED_FUNCTION)
        if (let Some(temp) <- objTmpVarDecl) { wrapperNodes.add(temp) }
        wrapperNodes.add(setterCall)
        CreateWrapper(pd, nameGenerator.GetPropSetterWrapperName(pd), wrapperParamList,
            wrapperNodes, wrapperTy, CreateUnitType(pd.curFile))
    }

    public func CreateSetterWrapper(field: VarDecl, impl: ClassDecl): FuncDecl {
        let registryIdTy = bridge.GetRegistryIdTy().getOrThrow()
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        let convertedFieldTy = typeMapper.Cj2CType(field.GetTy().getOrThrow())
        let setterParam = CreateFuncParam(VALUE_IDENT, CreateType(convertedFieldTy), None, convertedFieldTy)
        let setterParamRef = CreateRefExpr(setterParam)

        let wrapperParamList = FuncParamList()
        let wrapperParams = wrapperParamList.params
        let wrapperNodes = ArrayList<Node>()
        let lhs: MemberAccess
        if (field.TestAttr(Attribute.STATIC)) {
            lhs = CreateMemberAccess(WithinFile<RefExpr>(CreateRefExpr(impl), field.curFile), field)
        } else {
            let registryIdParam = CreateFuncParam(REGISTRY_ID_IDENT, CreateType(registryIdTy), None, registryIdTy)
            wrapperParams.add(registryIdParam)
            let nativeObjCIdTy = bridge.GetNativeObjCIdTy().getOrThrow()
            let selfParam = CreateFuncParam(NATIVE_HANDLE_IDENT, None, None, nativeObjCIdTy)
            wrapperParams.add(selfParam)
            let getFromRegistryCall = CreateObjCImplBaseCtorCall(impl, CreateRefExpr(selfParam),
                CreateRefExpr(registryIdParam), field.curFile, Retain.RETAIN_AUTORELEASED_RETURN_VALUE)
            let objTmpVarDecl = CreateTmpVarDecl(CreateRefType(impl), getFromRegistryCall)
            lhs = CreateMemberAccess(CreateRefExpr(objTmpVarDecl), field)
            wrapperNodes.add(objTmpVarDecl)
        }
        let assignFieldExpr = CreateAssignExpr(lhs, WrapEntity(setterParamRef, field.GetTy().getOrThrow()), unitTy)
        assignFieldExpr.curFile = field.curFile
        assignFieldExpr.begin = field.GetBegin()
        assignFieldExpr.end = field.GetEnd()
        wrapperNodes.add(assignFieldExpr)
        wrapperParams.add(setterParam)
        let wrapperTy = WrapperType(wrapperParams, unitTy)
        CreateWrapper(field, nameGenerator.GetFieldSetterWrapperName(field), wrapperParamList,
            wrapperNodes, wrapperTy, CreateUnitType(field.curFile))
    }

    public func CreateGetterWrapper(field: VarDecl, impl: ClassDecl): FuncDecl {
        let wrapperParamList = FuncParamList()
        let wrapperParams = wrapperParamList.params
        var objTmpVarDecl: Option<VarDecl> = None
        let fieldExpr: MemberAccess
        if (field.TestAttr(Attribute.STATIC)) {
            fieldExpr = CreateMemberAccess(WithinFile<RefExpr>(CreateRefExpr(impl), field.curFile), field)
        } else {
            let registryIdTy = bridge.GetRegistryIdTy().getOrThrow()
            let registryIdParam = CreateFuncParam(REGISTRY_ID_IDENT, CreateType(registryIdTy), None, registryIdTy)
            wrapperParams.add(registryIdParam)
            let nativeObjCIdTy = bridge.GetNativeObjCIdTy().getOrThrow()
            let selfParam = CreateFuncParam(NATIVE_HANDLE_IDENT, None, None, nativeObjCIdTy)
            wrapperParams.add(selfParam)
            let call = CreateObjCImplBaseCtorCall(impl, CreateRefExpr(selfParam), CreateRefExpr(registryIdParam),
                field.curFile, Retain.RETAIN_AUTORELEASED_RETURN_VALUE)
            let temp = CreateTmpVarDecl(CreateRefType(impl), call)
            objTmpVarDecl = Some(temp)
            fieldExpr = CreateMemberAccess(CreateRefExpr(temp), field)
        }
        fieldExpr.curFile = field.curFile
        fieldExpr.begin = field.GetBegin()
        fieldExpr.end = field.GetEnd()
        let wrapperTy = WrapperType(wrapperParams, typeMapper.Cj2CType(field.GetTy().getOrThrow()))
        let wrapperNodes = ArrayList<Node>()
        if (let Some(temp) <- objTmpVarDecl) { wrapperNodes.add(temp) }
        var unwrappedFieldExpr = UnwrapEntity(fieldExpr)
        if (IsObjCObjectType(field.GetTy().getOrThrow())) {
            unwrappedFieldExpr = CreateObjCRetainCall(unwrappedFieldExpr)
        }
        wrapperNodes.add(unwrappedFieldExpr)
        CreateWrapper(field, nameGenerator.GetFieldGetterWrapperName(field), wrapperParamList,
            wrapperNodes, wrapperTy, CreateType(wrapperTy.retTy))
    }

    public func CreateMethodWrapper(method: FuncDecl, impl: ClassDecl): FuncDecl {
        let wrapperParamList = FuncParamList()
        let wrapperParams = wrapperParamList.params
        let methodBody = method.funcBody.getOrThrow()
        let methodRetType = methodBody.retType.getOrThrow()
        let methodRetTy = methodRetType.GetTy().getOrThrow()
        var objTmpVarDecl: Option<VarDecl> = None
        let methodExpr: MemberAccess
        if (method.TestAttr(Attribute.STATIC)) {
            let staticRefExpr = CreateRefExpr(method.outerDecl.getOrThrow())
            methodExpr = CreateMemberAccess(WithinFile<RefExpr>(staticRefExpr, method.curFile), method)
        } else {
            let registryIdTy = bridge.GetRegistryIdTy().getOrThrow()
            let registryIdParam = CreateFuncParam(REGISTRY_ID_IDENT, CreateType(registryIdTy), None, registryIdTy)
            wrapperParams.add(registryIdParam)
            let nativeObjCIdTy = bridge.GetNativeObjCIdTy().getOrThrow()
            let selfParam = CreateFuncParam(NATIVE_HANDLE_IDENT, None, None, nativeObjCIdTy)
            wrapperParams.add(selfParam)
            let registryCall = CreateObjCImplBaseCtorCall(impl, CreateRefExpr(selfParam),
                CreateRefExpr(registryIdParam), method.curFile, Retain.RETAIN_AUTORELEASED_RETURN_VALUE)
            let temp = CreateTmpVarDecl(CreateRefType(impl), registryCall)
            if (method.TestAttr(Attribute.MUT)) { temp.isVar = true }
            objTmpVarDecl = Some(temp)
            methodExpr = CreateMemberAccess(CreateRefExpr(temp), method)
            methodExpr.SetTy(typeManager.GetFunctionTy([], methodRetTy))
        }

        let originParams = methodBody.paramLists[0].params
        for (param in originParams) {
            let finalTy = param.GetTy().getOrThrow()
            let convertedParamTy = typeMapper.Cj2CType(finalTy)
            wrapperParams.add(CreateFuncParam(param.identifier.GetRawText(),
                CreateType(convertedParamTy), None, convertedParamTy))
        }
        let wrapperTy = WrapperType(wrapperParams, typeMapper.Cj2CType(methodRetTy))
        methodExpr.curFile = method.curFile
        methodExpr.begin = method.GetBegin()
        methodExpr.end = method.GetEnd()
        let methodArgs = ArrayList<FuncArg>()
        let firstParamIndex: Int64 = if (method.TestAttr(Attribute.STATIC)) { 0 } else { 2 }
        for (index in firstParamIndex..wrapperParams.size) {
            let wrapperParam = wrapperParams[index]
            let originParam = originParams[index - firstParamIndex]
            let finalTy = originParam.GetTy().getOrThrow()
            let wrappedParam = WrapEntity(WithinFile<RefExpr>(CreateRefExpr(wrapperParam), method.curFile), finalTy)
            methodArgs.add(CreateFuncArg(wrappedParam, wrapperParam.identifier.Val(), finalTy))
        }

        let methodCall = CreateCallExpr(methodExpr, methodArgs, Some(method), Some(methodRetTy),
            CallKind.CALL_DECLARED_FUNCTION)
        let wrapperNodes = ArrayList<Node>()
        if (let Some(temp) <- objTmpVarDecl) { wrapperNodes.add(temp) }
        var unwrappedMethodCall = UnwrapEntity(methodCall)
        if (IsObjCObjectType(methodCall.GetTy().getOrThrow())) {
            unwrappedMethodCall = CreateObjCRetainCall(unwrappedMethodCall)
        }
        wrapperNodes.add(unwrappedMethodCall)
        CreateWrapper(method, nameGenerator.GenerateMethodWrapperName(method), wrapperParamList,
            wrapperNodes, wrapperTy, CreateType(wrapperTy.retTy))
    }
}
