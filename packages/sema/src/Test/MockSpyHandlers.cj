package cjcj::sema.Test

import std.collection.*
import cjcj::ast.*
import cjcj::sema.TypeManager
import cjcj::utils.V_COMPILER

extend MockSupportManager {
    // C++: Sema/Test/MockSupportManager.cpp:478-505.
    public func GenerateSpyCallMarker(pkg: Package): Unit {
        if (pkg.files.isEmpty()) {
            return
        }

        let file = pkg.files[0]
        if (file.isCommon || file.isSpecific) {
            return
        }

        if (let Some(_) <- mockUtils.FindGlobalDecl<VarDecl>(file,
            MockUtils.spyCallMarkerVarName + MockUtils.mockAccessorSuffix)) {
            return
        }

        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let typeNode = PrimitiveType()
        typeNode.SetTy(boolTy)
        typeNode.kind = TypeKind.TYPE_BOOLEAN
        typeNode.str = boolTy.String()
        let varDecl = CreateVarDecl(
            MockUtils.spyCallMarkerVarName + MockUtils.mockAccessorSuffix,
            Some(CreateLitConstExpr(LitConstKind.BOOL, "false", boolTy, true)), Some(typeNode))
        varDecl.isVar = true
        varDecl.EnableAttr(Attribute.GLOBAL)
        mockUtils.AttachGeneratedDecl(varDecl, pkg)
    }

    // C++: Sema/Test/MockSupportManager.cpp:507-529.
    private func GenerateSpiedObjectVar(decl: Decl): Decl {
        let declTy = typeManager.GetAnyTy()
        let mangledName = mockUtils.Mangle(decl)
        let optionDeclTy = typeManager.GetEnumTy(mockUtils.optionDecl.getOrThrow(), typeArgs: [declTy])
        let noneRef = CreateMockNone(optionDeclTy)

        if (let Some(varDecl) <- mockUtils.FindGlobalDecl<VarDecl>(
            decl.curFile.getOrThrow().curPackage.getOrThrow(),
            MockUtils.spyObjVarName + "$" + mangledName + MockUtils.mockAccessorSuffix)) {
            return varDecl
        }

        let varDecl = CreateVarDecl(
            MockUtils.spyObjVarName + "$" + mangledName + MockUtils.mockAccessorSuffix,
            Some(noneRef), None)
        varDecl.isVar = true
        varDecl.EnableAttr(Attribute.GLOBAL)
        varDecl.linkage = decl.linkage
        mockUtils.AttachGeneratedDecl(varDecl, decl)
        return varDecl
    }

    // C++: Sema/Test/MockSupportManager.cpp:531-659.
    private func GenerateSpyCallHandler(funcDecl: FuncDecl, spiedObjectDecl: Decl): Unit {
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)

        if (funcDecl.TestAttr(Attribute.CONSTRUCTOR) || funcDecl.TestAttr(Attribute.STATIC)) {
            return
        }
        let function = funcDecl.funcBody ?? return;
        let body = function.body ?? return;
        if (MockUtils.IsMockAccessor(funcDecl)) {
            return
        }

        let file = funcDecl.curFile.getOrThrow()
        let spiedObjOptionTy = (MockTypeOf(spiedObjectDecl) as EnumTy).getOrThrow()
        let spiedObjTy = spiedObjOptionTy.typeArgs[0]
        let optionSpiedObjTyPattern = CreateMockSomePattern(spiedObjOptionTy, mockUtils, file)

        let spyCallMarker = mockUtils.FindGlobalDecl<Decl>(
            file.curPackage.getOrThrow(),
            MockUtils.spyCallMarkerVarName + MockUtils.mockAccessorSuffix) ?? return;

        let callBaseArgs = ArrayList<FuncArg>()
        for (param in function.paramLists[0].params) {
            callBaseArgs.add(CreateFuncArg(CreateRefExpr(param)))
        }

        let castTy = MockTypeOf(funcDecl.outerDecl.getOrThrow())
        let castType = MockUtils.CreateType(castTy)
        let varPatternForTypeCast = CreateVarPattern(V_COMPILER, Some(castTy))
        let varPatternForTypeCastRef = CreateRefExpr(varPatternForTypeCast.varDecl.getOrThrow())
        varPatternForTypeCastRef.SetTy(castTy)
        varPatternForTypeCastRef.instTys.add(castTy)

        let memberAccessFuncBaseExpr = CreateMemberAccess(varPatternForTypeCastRef, funcDecl)
        memberAccessFuncBaseExpr.EnableAttr(Attribute.GENERATED_TO_MOCK)
        if (let Some(genericInfo) <- function.generic) {
            for (typeParam in genericInfo.typeParameters) {
                memberAccessFuncBaseExpr.instTys.add(MockTypeOf(typeParam))
            }
        }
        let callMockedMember = CallExpr()
        callMockedMember.SetTy(MockSignatureOf(memberAccessFuncBaseExpr).retTy)
        callMockedMember.resolvedFunction = funcDecl
        callMockedMember.baseFunc = memberAccessFuncBaseExpr
        callMockedMember.args.add(all: callBaseArgs)
        callMockedMember.callKind = CallKind.CALL_DECLARED_FUNCTION
        callMockedMember.curFile = funcDecl.curFile
        callMockedMember.EnableAttr(Attribute.GENERATED_TO_MOCK)

        let trueLit = CreateLitConstExpr(LitConstKind.BOOL, "true", boolTy)
        trueLit.curFile = funcDecl.curFile
        let trueSpyCallMarkerAssign = CreateAssignExpr(
            CreateRefExpr(spyCallMarker), trueLit, Some(unitTy))
        trueSpyCallMarkerAssign.curFile = funcDecl.curFile
        trueSpyCallMarkerAssign.EnableAttr(Attribute.GENERATED_TO_MOCK)
        let falseLit = CreateLitConstExpr(LitConstKind.BOOL, "false", boolTy)
        falseLit.curFile = funcDecl.curFile
        let falseSpyCallMarkerAssign = CreateAssignExpr(
            CreateRefExpr(spyCallMarker), falseLit, Some(unitTy))
        falseSpyCallMarkerAssign.curFile = funcDecl.curFile
        falseSpyCallMarkerAssign.EnableAttr(Attribute.GENERATED_TO_MOCK)

        let spiedObjVarPattern = CreateVarPattern(V_COMPILER, Some(spiedObjTy))
        let spiedObjVarRef = CreateRefExpr(spiedObjVarPattern.varDecl.getOrThrow())
        optionSpiedObjTyPattern.patterns.add(spiedObjVarPattern)

        let callMockedMemberResult = CreateVarDecl(
            "callBaseResult" + MockUtils.mockAccessorSuffix, Some(callMockedMember), None)
        callMockedMemberResult.curFile = funcDecl.curFile
        callMockedMemberResult.fullPackageName = funcDecl.fullPackageName
        let callMockedMemberResultRef = CreateRefExpr(callMockedMemberResult)

        let typePattern = CreateTypePattern(varPatternForTypeCast, castType, spiedObjVarRef)
        typePattern.curFile = funcDecl.curFile
        let typeCastMatchCase = CreateMatchCase(typePattern, trueSpyCallMarkerAssign)
        let actions = typeCastMatchCase.exprOrDecls.getOrThrow()
        actions.body.add(callMockedMemberResult)
        actions.body.add(falseSpyCallMarkerAssign)
        actions.body.add(
            CreateReturnExpr(callMockedMemberResultRef, funcDecl.funcBody))

        let matchCasesTypeCast = ArrayList<MatchCase>()
        matchCasesTypeCast.add(typeCastMatchCase)
        matchCasesTypeCast.add(CreateMatchCase(WildcardPattern(), CreateUnitExpr(unitTy)))
        let typeCastMatch = CreateMatchExpr(spiedObjVarRef, matchCasesTypeCast, unitTy)

        let handlerCases = ArrayList<MatchCase>()
        handlerCases.add(CreateMatchCase(optionSpiedObjTyPattern, typeCastMatch))
        handlerCases.add(CreateMatchCase(WildcardPattern(), CreateUnitExpr(unitTy)))
        let handlerMatch = CreateMatchExpr(
            CreateRefExpr(spiedObjectDecl), handlerCases, unitTy)
        handlerMatch.curFile = funcDecl.curFile

        let falseLitBackCall = CreateLitConstExpr(LitConstKind.BOOL, "false", boolTy)
        falseLitBackCall.curFile = funcDecl.curFile
        let falseSpyCallMarkerAssignBackCall = CreateAssignExpr(
            CreateRefExpr(spyCallMarker), falseLitBackCall, Some(unitTy))
        falseSpyCallMarkerAssignBackCall.curFile = funcDecl.curFile
        falseSpyCallMarkerAssignBackCall.EnableAttr(Attribute.GENERATED_TO_MOCK)
        let callMarkerCases = ArrayList<MatchCase>()
        let truePattern = ConstPattern()
        truePattern.literal = CreateLitConstExpr(LitConstKind.BOOL, "true", boolTy, true)
        truePattern.SetTy(boolTy)
        callMarkerCases.add(CreateMatchCase(truePattern, falseSpyCallMarkerAssignBackCall))

        let falsePattern = ConstPattern()
        falsePattern.SetTy(boolTy)
        falsePattern.literal = CreateLitConstExpr(LitConstKind.BOOL, "false", boolTy, true)
        callMarkerCases.add(CreateMatchCase(falsePattern, handlerMatch))

        let spyCallMarkerMatch = CreateMatchExpr(
            CreateRefExpr(spyCallMarker), callMarkerCases, unitTy)
        body.body.add(spyCallMarkerMatch, at: 0)
    }

    // C++: Sema/Test/MockSupportManager.cpp:661-676.
    public func PrepareToSpy(decl: Decl): Unit {
        let classLikeDecl = (decl as ClassLikeDecl) ?? return;
        if (!classLikeDecl.TestAttr(Attribute.MOCK_SUPPORTED) && !(classLikeDecl is InterfaceDecl)) { return }

        let spiedObjectDecl = GenerateSpiedObjectVar(decl)
        for (member in classLikeDecl.GetMemberDecls()) {
            if (let Some(fn) <- (member as FuncDecl) && !fn.IsFinalizer()) {
                GenerateSpyCallHandler(fn, spiedObjectDecl)
            }
        }
    }
}
