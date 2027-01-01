package cjcj::sema.Test

import std.collection.*
import cjcj::ast.*
import cjcj::sema.{GetMemberDecl, TypeManager}
import cjcj::utils.V_COMPILER

private let CURRENT_STATIC_FUNC_NAME: String = "currentStatic"
private let GET_HANDLER_METHOD_NAME: String = "getHandler"

extend MockManager {
    // C++: Sema/Test/MockManager.cpp:1314-1354.
    private func GetMockedObjectHandler(objRef: RefExpr, curFile: File): Expr {
        let nothingTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_NOTHING)
        let handlerRetTy = typeManager.GetAnyTy()
        let optionDecl = mockUtils.optionDecl.getOrThrow()
        let optionFuncRetTy = typeManager.GetEnumTy(
            optionDecl, typeArgs: [handlerRetTy])
        let noneRef = CreateMockNone(optionFuncRetTy)
        let returnNoneExpr = CreateReturnExpr(noneRef)
        returnNoneExpr.SetTy(nothingTy)

        let mockedInterface = library.mockedInterfaceDecl.getOrThrow()
        let handlerTy = MockTypeOf(library.callHandlerDecl.getOrThrow())
        let mockedObjVarPattern = CreateVarPattern(
            V_COMPILER, mockedInterface.GetTy())
        let mockedObjRef = CreateRefExpr(mockedObjVarPattern.varDecl.getOrThrow())
        mockedObjRef.SetTy(MockTypeOf(mockedInterface))
        let getHandlerMethodDecl = GetMemberDecl<FuncDecl>(mockedInterface,
            GET_HANDLER_METHOD_NAME, ArrayList<Ty>(), typeManager) ??
            throw IllegalStateException("missing mock getHandler method")

        let getHandlerMa = CreateMemberAccess(
            CloneMockNode(mockedObjRef), getHandlerMethodDecl)
        let getHandlerCall = CallExpr()
        getHandlerCall.SetTy(handlerTy)
        getHandlerCall.resolvedFunction = getHandlerMethodDecl
        getHandlerCall.baseFunc = getHandlerMa
        getHandlerCall.callKind = CallKind.CALL_DECLARED_FUNCTION
        getHandlerCall.curFile = curFile

        let mockedObjTypePattern = CreateTypePattern(mockedObjVarPattern,
            CreateRefType(mockedInterface), objRef)
        mockedObjTypePattern.matchBeforeRuntime = false
        mockedObjTypePattern.needRuntimeTypeCheck = true
        let mockedCastMatchCases = ArrayList<MatchCase>()
        mockedCastMatchCases.add(CreateMatchCase(mockedObjTypePattern, getHandlerCall))
        mockedCastMatchCases.add(CreateMatchCase(WildcardPattern(), returnNoneExpr))
        let mockedObjMatch = CreateMatchExpr(
            objRef, mockedCastMatchCases, handlerTy)
        mockedObjMatch.curFile = curFile
        return mockedObjMatch
    }

    // C++: Sema/Test/MockManager.cpp:1356-1369.
    private func GetCurrentStaticHandler(curFile: File): Expr {
        let handler = library.callHandlerDecl.getOrThrow()
        let handlerTy = MockTypeOf(handler)
        let currentStaticMa = CreateMemberAccess(
            CreateRefExpr(handler), CURRENT_STATIC_FUNC_NAME)
        currentStaticMa.SetTy(typeManager.GetFunctionTy(
            [], handlerTy))
        let target = currentStaticMa.target.flatMap({ d => d as FuncDecl }) ??
            throw IllegalStateException("missing mock currentStatic method")
        let currentStaticCall = CreateCallExpr(currentStaticMa, ArrayList<FuncArg>())
        currentStaticCall.resolvedFunction = target
        currentStaticCall.callKind = CallKind.CALL_DECLARED_FUNCTION
        currentStaticCall.SetTy(handlerTy)
        currentStaticCall.curFile = curFile
        return currentStaticCall
    }

    // C++: Sema/Test/MockManager.cpp:1371-1445.
    private func GenerateCallHandlerLambda(decl: FuncDecl, injectTo: Expr,
        declForInfo: Option<FuncDecl>, funcTy: FuncTy): LambdaExpr {
        let nothingTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_NOTHING)
        let isMethod = !decl.IsStaticOrGlobal()
        let optionFuncRetTy = funcTy.retTy
        let handlerCallParams = ArrayList<FuncParam>()
        let addParam = { name: String =>
            let ty = funcTy.paramTys[handlerCallParams.size]
            let param = CreateFuncParam(name, None, None, Some(ty))
            handlerCallParams.add(param)
            let ref = RefExpr()
            ref.ref = Reference(name)
            ref.ref.target = param
            ref.SetTy(ty)
            ref.curFile = injectTo.curFile
            ref
        }
        let file = injectTo.curFile.getOrThrow()
        let handler: Expr = if (isMethod) {
            GetMockedObjectHandler(addParam("obj"), file)
        } else {
            GetCurrentStaticHandler(file)
        }
        let funcParamRef = addParam("args")
        let funcTypeParamRef = addParam("typeParams")
        let handlerCallParamLists = ArrayList<FuncParamList>()
        handlerCallParamLists.add(CreateFuncParamList(handlerCallParams, None))

        let onCallDecl = declForInfo ?? decl
        let onCallInvocation = CreateOnCallInvocation(
            funcParamRef, funcTypeParamRef, onCallDecl, None, handler)
        let matchExpr = CreateMatchExpr(onCallInvocation,
            GenerateCallHandlerCases(decl, injectTo), optionFuncRetTy)
        let handlerBodyReturn = CreateReturnExpr(matchExpr, None)
        handlerBodyReturn.SetTy(nothingTy)
        let handlerBody = ArrayList<Node>()
        handlerBody.add(handlerBodyReturn)
        return CreateLambdaExpr(CreateFuncBody(handlerCallParamLists,
            Some(MockUtils.CreateType(optionFuncRetTy)),
            Some(CreateBlock(handlerBody, Some(nothingTy))), Some(funcTy)))
    }

    // C++: Sema/Test/MockManager.cpp:1525-1571.
    func GenerateCallHandlerForStaticDecl(decl: FuncDecl, injectTo: Expr,
        declForInfo!: Option<FuncDecl> = None): Unit {
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        if (!hasCallHandler) {
            return
        }
        let isMethod = !decl.IsStaticOrGlobal()
        let handlerRetTy = typeManager.GetAnyTy()
        let optionDecl = mockUtils.optionDecl.getOrThrow()
        let arrayDecl = mockUtils.arrayDecl.getOrThrow()
        let optionFuncRetTy = typeManager.GetEnumTy(
            optionDecl, typeArgs: [handlerRetTy])
        let arrayTy = typeManager.GetStructTy(
            arrayDecl, [typeManager.GetAnyTy()])
        let toStrArrayTy = typeManager.GetStructTy(arrayDecl,
            [MockTypeOf(mockUtils.toStringDecl.getOrThrow())])
        let objectTy = typeManager.GetClassTy(mockUtils.objectDecl.getOrThrow(), [])
        let funcTy = if (isMethod) {
            typeManager.GetFunctionTy([objectTy, arrayTy, toStrArrayTy], optionFuncRetTy)
        } else {
            typeManager.GetFunctionTy([arrayTy, toStrArrayTy], optionFuncRetTy)
        }
        let optionFuncTy = typeManager.GetEnumTy(
            optionDecl, typeArgs: [funcTy])
        let lambda = GenerateCallHandlerLambda(decl, injectTo, declForInfo, funcTy)
        let handlerSomeCall = CreateMockSome(optionFuncTy, lambda, typeManager)

        let genericDecl = mockUtils.GetGenericDecl(decl)
        let mangledName = mockUtils.Mangle(genericDecl)
        let handlerDecl = mockUtils.FindMockGlobalDecl(genericDecl, mangledName)
            .flatMap({ d => d as VarDecl }) ?? throw IllegalStateException("missing mock handler for " + mangledName)
        let handlerRef = CreateRefExpr(handlerDecl)
        handlerRef.curFile = injectTo.curFile
        let handlerAssignExpr = CreateAssignExpr(handlerRef, handlerSomeCall, Some(unitTy))
        handlerAssignExpr.curFile = injectTo.curFile
        handlerAssignExpr.EnableAttr(Attribute.IMPLICIT_ADD)

        let replacedExprs = ArrayList<Node>()
        replacedExprs.add(handlerAssignExpr)
        replacedExprs.add(CloneMockNode(injectTo))
        injectTo.desugarExpr = CreateBlock(replacedExprs, injectTo.GetTy())
    }
}
