package cjcj::sema.Test

import std.collection.*
import cjcj::ast.*
import cjcj::sema.TypeManager
import cjcj::utils.{V_COMPILER, TEST_ENTRY_NAME}

extend MockSupportManager {
    // C++: Sema/Test/MockSupportManager.cpp:335-395.
    private func GenerateHandlerMatchCases(funcDecl: FuncDecl, optionFuncTyPattern: EnumPattern,
        handlerCallExpr: CallExpr, resultTy: EnumTy): ArrayList<MatchCase> {
        let nothingTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_NOTHING)
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        let handlerRetTy = resultTy.typeArgs[0]
        let file = funcDecl.curFile.getOrThrow()
        let handlerResultCases = ArrayList<MatchCase>()
        let handlerResultPattern = CreateMockSomePattern(resultTy, mockUtils, file)
        let handlerResultVarPattern = CreateVarPattern(V_COMPILER, Some(handlerRetTy))
        let handlerResultRef = CreateRefExpr(handlerResultVarPattern.varDecl.getOrThrow())
        handlerResultRef.SetTy(handlerRetTy)
        handlerResultPattern.patterns.add(handlerResultVarPattern)

        let castTy = MockSignatureOf(funcDecl).retTy
        let castType = MockUtils.CreateType(castTy)
        let varPatternForTypeCast = CreateVarPattern(V_COMPILER, Some(castTy))
        let varPatternForTypeCastRef = CreateRefExpr(varPatternForTypeCast.varDecl.getOrThrow())
        varPatternForTypeCastRef.SetTy(castTy)
        varPatternForTypeCastRef.instTys.add(castTy)
        let matchCasesTypeCast = ArrayList<MatchCase>()
        let retExprWithCastedType = CreateReturnExpr(varPatternForTypeCastRef)
        retExprWithCastedType.SetTy(nothingTy)
        let typePattern = CreateTypePattern(varPatternForTypeCast, castType, handlerResultRef)
        typePattern.curFile = funcDecl.curFile
        let typeCastMatchCase = CreateMatchCase(typePattern, retExprWithCastedType)
        let zeroValueRet = CreateReturnExpr(
            mockUtils.CreateZeroValue(castTy, file))
        zeroValueRet.SetTy(nothingTy)
        if (!castTy.IsNothing()) {
            matchCasesTypeCast.add(typeCastMatchCase)
        }
        matchCasesTypeCast.add(CreateMatchCase(WildcardPattern(), zeroValueRet))
        let retExpr = CreateMatchExpr(handlerResultRef, matchCasesTypeCast, nothingTy)
        handlerResultCases.add(CreateMatchCase(handlerResultPattern, retExpr))
        handlerResultCases.add(CreateMatchCase(WildcardPattern(), CreateUnitExpr(unitTy)))

        let handlerCases = ArrayList<MatchCase>()
        handlerCases.add(CreateMatchCase(optionFuncTyPattern,
            CreateMatchExpr(handlerCallExpr, handlerResultCases, unitTy)))
        handlerCases.add(CreateMatchCase(WildcardPattern(), CreateUnitExpr(unitTy)))
        return handlerCases
    }

    // C++: Sema/Test/MockSupportManager.cpp:397-468.
    func PrepareStaticDecl(decl: Decl): Unit {
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        let funcDecl = (decl as FuncDecl) ?? return;
        if (funcDecl.identifier.Val() == TEST_ENTRY_NAME) {
            return
        }
        let function = funcDecl.funcBody ?? return;
        let body = function.body ?? return;
        let isMethod = decl.outerDecl.isSome() && !decl.IsStaticOrGlobal()

        let optionDecl = mockUtils.optionDecl ?? return;
        let arrayDecl = mockUtils.arrayDecl ?? return;
        let objectDecl = mockUtils.objectDecl ?? return;
        let toStringTy = mockUtils.toStringDecl.flatMap({ d => d.GetTy() }) ?? return;
        let handlerRetTy = typeManager.GetAnyTy()
        let optionFuncRetTy = typeManager.GetEnumTy(optionDecl, typeArgs: [handlerRetTy])
        let arrayTy = typeManager.GetStructTy(arrayDecl, [typeManager.GetAnyTy()])
        let toStrArrayTy = typeManager.GetStructTy(arrayDecl,
            [toStringTy])
        let objectTy = typeManager.GetClassTy(objectDecl, [])
        let funcTy = if (isMethod) {
            typeManager.GetFunctionTy([objectTy, arrayTy, toStrArrayTy], optionFuncRetTy)
        } else {
            typeManager.GetFunctionTy([arrayTy, toStrArrayTy], optionFuncRetTy)
        }
        let optionFuncTy = typeManager.GetEnumTy(optionDecl, typeArgs: [funcTy])
        let noneCtor = CreateMockNone(optionFuncTy)
        noneCtor.curFile = decl.curFile

        let varMangledName = mockUtils.Mangle(decl)
        let varDecl = CreateVarDecl(varMangledName + MockUtils.mockAccessorSuffix, Some(noneCtor), None)
        varDecl.isVar = true
        varDecl.EnableAttr(Attribute.GLOBAL)
        let varDeclRef = CreateRefExpr(varDecl)
        varDeclRef.SetTy(optionFuncTy)
        mockUtils.AttachGeneratedDecl(varDecl, decl)

        let optionFuncTyPattern = CreateMockSomePattern(optionFuncTy, mockUtils, decl.curFile.getOrThrow())
        let optionFuncTyVarPattern = CreateVarPattern(V_COMPILER, Some(funcTy))
        let varPatternRef = CreateRefExpr(optionFuncTyVarPattern.varDecl.getOrThrow())
        varPatternRef.SetTy(funcTy)
        optionFuncTyPattern.patterns.add(optionFuncTyVarPattern)

        let handlerCallArgs = ArrayList<FuncArg>()
        if (isMethod) {
            handlerCallArgs.add(CreateFuncArg(CreateThisRefForMockSupport(objectDecl)))
        }
        handlerCallArgs.add(CreateFuncArg(mockUtils.WrapCallArgsIntoArray(funcDecl)))
        handlerCallArgs.add(CreateFuncArg(mockUtils.WrapCallTypeArgsIntoArray(funcDecl)))
        let handlerCallExpr = CreateCallExpr(varPatternRef, handlerCallArgs, None,
            Some(optionFuncRetTy), CallKind.CALL_INVALID)
        handlerCallExpr.callKind = CallKind.CALL_FUNCTION_PTR
        let handlerCases = GenerateHandlerMatchCases(funcDecl, optionFuncTyPattern, handlerCallExpr, optionFuncRetTy)
        let handlerMatch = CreateMatchExpr(varDeclRef, handlerCases, unitTy)
        handlerMatch.curFile = funcDecl.curFile
        body.body.add(handlerMatch, at: 0)
        decl.EnableAttr(Attribute.MOCK_SUPPORTED)
    }
}
