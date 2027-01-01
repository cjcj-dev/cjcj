package cjcj::sema.Test

import std.collection.*
import cjcj::ast.*
import cjcj::sema.{CreateThrowException, GetMemberDecl, TypeManager}
import cjcj::utils.V_COMPILER

private let RETURN_ZERO_ENTRY: String = "ReturnZero"
private let RETURN_ENTRY: String = "Return"
private let THROW_ENTRY: String = "Throw"
private let CALL_BASE_ENTRY: String = "CallBase"
private let RETURN_DEFAULT_ENTRY: String = "ReturnDefault"
private let PARAMETER_TO_MATCH_RETURN_ENTRY: String = "value"
private let PARAMETER_TO_MATCH_THROW_ENTRY: String = "e"
private let DEFAULT_VALUE_FOR_STUB_METHOD_NAME: String = "defaultValueForStub"

extend MockManager {
    private func CreateOnCallPattern(constructor: Decl, name: String, file: File): EnumPattern {
        let ty = MockTypeOf(constructor)
        let pattern = EnumPattern()
        pattern.SetTy(if (let Some(fn) <- (ty as FuncTy)) { fn.retTy } else { ty })
        pattern.constructor = mockUtils.CreateRefExprWithInstTys(constructor, ty.typeArgs, name, file)
        return pattern
    }

    // C++: Sema/Test/MockManager.cpp:424-448.
    private func CreateTypeCastForOnCallReturnValue(exprToCast: Expr, castTy: Ty): MatchExpr {
        let castType = MockUtils.CreateType(castTy)
        let varPattern = CreateVarPattern(V_COMPILER, Some(castTy))
        let varPatternRef = CreateRefExpr(varPattern.varDecl.getOrThrow())

        let matchCases = ArrayList<MatchCase>()
        let typePattern = CreateTypePattern(varPattern, castType, exprToCast)
        typePattern.matchBeforeRuntime = false
        matchCases.add(CreateMatchCase(typePattern, varPatternRef))

        let exceptionCallArgs = ArrayList<Expr>()
        exceptionCallArgs.add(CreateLitConstExpr(LitConstKind.STRING, castTy.String(),
            MockTypeOf(mockUtils.stringDecl.getOrThrow()), true))
        matchCases.add(CreateMatchCase(WildcardPattern(),
            CreateThrowException(library.mockReturnValueTypeMismatchException.getOrThrow(), exceptionCallArgs,
                exprToCast.curFile.getOrThrow(), typeManager)))

        return CreateMatchExpr(exprToCast, matchCases, castTy)
    }

    // C++: Sema/Test/MockManager.cpp:462-472.
    private func CreateOnCallReturnZeroMatchCase(originalMethod: FuncDecl, zeroValueTy: Ty,
        enumConstructor: Decl): MatchCase {
        let file = originalMethod.curFile.getOrThrow()
        let pattern = CreateOnCallPattern(enumConstructor, RETURN_ZERO_ENTRY, file)
        return CreateMatchCase(pattern, mockUtils.CreateZeroValue(zeroValueTy, file))
    }

    // C++: Sema/Test/MockManager.cpp:474-499.
    private func CreateOnCallReturnMatchCase(originalMethod: FuncDecl, retTy: Ty,
        enumConstructor: Decl): MatchCase {
        let arg = VarPattern(SrcIdentifier(PARAMETER_TO_MATCH_RETURN_ENTRY,
            INVALID_POSITION, INVALID_POSITION, false))
        arg.SetTy(typeManager.GetAnyTy())
        let argVarDecl = arg.varDecl.getOrThrow()
        argVarDecl.SetTy(typeManager.GetAnyTy())

        let pattern = CreateOnCallPattern(enumConstructor, RETURN_ENTRY, originalMethod.curFile.getOrThrow())
        pattern.patterns.add(arg)

        let refExpr = CreateRefExpr(argVarDecl)
        refExpr.curFile = originalMethod.curFile
        return CreateMatchCase(pattern, CreateTypeCastForOnCallReturnValue(refExpr, retTy))
    }

    // C++: Sema/Test/MockManager.cpp:501-523.
    private func CreateOnCallThrowMatchCase(originalMethod: FuncDecl,
        enumConstructor: Decl): MatchCase {
        let arg = VarPattern(SrcIdentifier(PARAMETER_TO_MATCH_THROW_ENTRY,
            INVALID_POSITION, INVALID_POSITION, false))
        let exceptionTy = MockTypeOf(mockUtils.exceptionClassDecl.getOrThrow())
        arg.SetTy(exceptionTy)
        let argVarDecl = arg.varDecl.getOrThrow()
        argVarDecl.SetTy(exceptionTy)

        let throwExpr = CreateThrowExpr(argVarDecl)
        throwExpr.SetTy(TypeManager.GetNothingTy())
        throwExpr.expr.getOrThrow().SetTy(exceptionTy)

        let pattern = CreateOnCallPattern(enumConstructor, THROW_ENTRY, originalMethod.curFile.getOrThrow())
        pattern.patterns.add(arg)
        return CreateMatchCase(pattern, throwExpr)
    }

    // C++: Sema/Test/MockManager.cpp:525-623.
    private func CreateOnCallCallBaseMatchCase(originalFunc: FuncDecl, mockedFunc: FuncDecl,
        enumConstructor: Decl): MatchCase {
        let mockedClass = mockedFunc.outerDecl.flatMap({ owner => owner as ClassDecl }) ??
            throw IllegalStateException("expected a mock class for CallBase")
        let objToSpyDecl = GetMemberDecl<VarDecl>(mockedClass,
            FIELD_NAME_TO_STORE_OBJ_TO_SPY, ArrayList<Ty>(), typeManager).getOrThrow()
        let mockedBody = mockedFunc.funcBody.getOrThrow()
        let callBaseArgs = ArrayList<FuncArg>()
        for (param in mockedBody.paramLists[0].params) {
            callBaseArgs.add(CreateFuncArg(CreateRefExpr(param)))
        }

        let memberAccessFuncBaseExpr = CreateMemberAccess(CreateRefExpr(objToSpyDecl), originalFunc)
        memberAccessFuncBaseExpr.SetTy(MockTypeOf(mockedFunc))
        memberAccessFuncBaseExpr.EnableAttr(Attribute.GENERATED_TO_MOCK)
        if (let Some(genericInfo) <- mockedBody.generic) {
            for (typeParam in genericInfo.typeParameters) {
                memberAccessFuncBaseExpr.instTys.add(MockTypeOf(typeParam))
            }
        }

        let retTy = MockTypeOf(mockedBody.retType.getOrThrow())
        let callBaseFunc = CreateCallExpr(memberAccessFuncBaseExpr, callBaseArgs,
            Some(originalFunc), Some(retTy), CallKind.CALL_DECLARED_FUNCTION)
        callBaseFunc.EnableAttr(Attribute.GENERATED_TO_MOCK)
        let accessorKind = MockUtils.ComputeAccessorKind(originalFunc)
        if (accessorKind == AccessorKind.METHOD || accessorKind == AccessorKind.PROP_GETTER ||
            accessorKind == AccessorKind.PROP_SETTER) {
            callBaseFunc.EnableAttr(Attribute.MOCK_SUPPORTED)
        }

        let pattern = CreateOnCallPattern(enumConstructor, CALL_BASE_ENTRY, originalFunc.curFile.getOrThrow())

        let mangledName = mockUtils.Mangle(originalFunc.outerDecl.getOrThrow())
        let spiedDecl = mockUtils.FindMockGlobalDecl(mockedClass, MockUtils.spyObjVarName + "$" + mangledName) ??
            return CreateMatchCase(pattern, callBaseFunc)
        if (!originalFunc.funcBody.getOrThrow().hasImplementation) {
            return CreateMatchCase(pattern, callBaseFunc)
        }

        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let thisRef = CreateRefExpr(SrcIdentifier("this"),
            Some(typeManager.GetClassThisTy(mockedClass, MockTypeOf(mockedClass).typeArgs.toArray())),
            DEFAULT_POSITION, ArrayList<Type>())
        thisRef.ref.target = mockedClass
        let optionDecl = mockUtils.optionDecl.getOrThrow()
        let optionTy = typeManager.GetEnumTy(optionDecl, typeArgs: [typeManager.GetAnyTy()])
        let someOuterDeclCall = CreateMockSome(optionTy, thisRef, typeManager)
        let noneRef = CreateMockNone(optionTy)

        let callBaseMatch = CreateMatchCase(pattern,
            CreateAssignExpr(CreateRefExpr(spiedDecl), someOuterDeclCall, Some(unitTy)))
        let callBaseResult = CreateVarDecl(
            "callBaseResult" + MockUtils.mockAccessorSuffix, Some(callBaseFunc), None)
        callBaseResult.curFile = mockedClass.curFile
        callBaseResult.fullPackageName = mockedClass.fullPackageName
        let callBaseResultRef = CreateRefExpr(callBaseResult)
        let trueLit = CreateLitConstExpr(LitConstKind.BOOL, "true", boolTy)
        trueLit.curFile = mockedClass.curFile
        let trueSpyCallMarkerAssign = CreateAssignExpr(CreateRefExpr(mockUtils.FindMockGlobalDecl(
            mockedClass, MockUtils.spyCallMarkerVarName).getOrThrow()), trueLit, Some(unitTy))
        let matchBody = callBaseMatch.exprOrDecls.getOrThrow()
        matchBody.body.add(trueSpyCallMarkerAssign)
        matchBody.body.add(callBaseResult)
        matchBody.body.add(CreateAssignExpr(CreateRefExpr(spiedDecl), noneRef, Some(unitTy)))
        matchBody.body.add(callBaseResultRef)
        matchBody.SetTy(retTy)
        return callBaseMatch
    }

    private func HasStubDefault(extendDecl: ExtendDecl): Bool {
        let extendedTy = MockTypeOf(extendDecl.extendedType.getOrThrow())
        for (ty in extendDecl.GetSuperInterfaceTys()) {
            let decl = Ty.GetDeclOfTy(Some(ty)) ?? continue
            let iface = (decl as InterfaceDecl) ?? continue
            let required = library.hasDefaultValueForStubDecl.getOrThrow()
            if ((iface == required || iface.genericDecl == Some(required)) && ty.typeArgs[0] == extendedTy) {
                return true
            }
        }
        return false
    }

    // C++: Sema/Test/MockManager.cpp:625-658.
    private func FindDefaultValueForStubMethod(retTy: Ty): Option<FuncDecl> {
        for (extension in typeManager.GetAllExtendsByTy(retTy)) {
            if (!HasStubDefault(extension)) { continue }
            for (member in extension.GetMemberDeclPtrs()) {
                if (let Some(fn) <- (member as FuncDecl) && fn.identifier.Val() == DEFAULT_VALUE_FOR_STUB_METHOD_NAME &&
                    fn.funcBody.getOrThrow().paramLists[0].params.isEmpty()) {
                    return Some(fn)
                }
            }
        }
        return None
    }

    // C++: Sema/Test/MockManager.cpp:660-703.
    private func CreateOnCallReturnDefaultMatchCase(originalMethod: FuncDecl, retTy: Ty,
        enumConstructor: Decl): MatchCase {
        let rhsExpr: Expr = if (let Some(defaultValueProviderDecl) <- FindDefaultValueForStubMethod(retTy)) {
            defaultForTypePresence[originalMethod] = true
            let defaultValueProviderRef = RefExpr()
            defaultValueProviderRef.ref = Reference(retTy.String())
            defaultValueProviderRef.ref.target = Ty.GetDeclOfTy(Some(retTy))
            defaultValueProviderRef.instTys.add(all: retTy.typeArgs)
            defaultValueProviderRef.SetTy(retTy)

            let defaultValueProviderMemberAccess =
                CreateMemberAccess(defaultValueProviderRef, DEFAULT_VALUE_FOR_STUB_METHOD_NAME)
            defaultValueProviderMemberAccess.SetTy(typeManager.GetFunctionTy([], retTy))
            defaultValueProviderMemberAccess.target = defaultValueProviderDecl

            let defaultValueProviderCall = CallExpr()
            defaultValueProviderCall.SetTy(retTy)
            defaultValueProviderCall.resolvedFunction = defaultValueProviderDecl
            defaultValueProviderCall.baseFunc = defaultValueProviderMemberAccess
            defaultValueProviderCall.callKind = CallKind.CALL_DECLARED_FUNCTION
            defaultValueProviderCall.curFile = originalMethod.curFile
            defaultValueProviderCall
        } else {
            defaultForTypePresence[originalMethod] = false
            let exceptionCallArgs = ArrayList<Expr>()
            let stringTy = MockTypeOf(mockUtils.stringDecl.getOrThrow())
            exceptionCallArgs.add(CreateLitConstExpr(LitConstKind.STRING, retTy.String(), stringTy, true))
            exceptionCallArgs.add(CreateLitConstExpr(LitConstKind.STRING,
                HAS_DEFAULT_VALUE_FOR_STUB_INTERFACE_NAME, stringTy, true))
            CreateThrowException(library.noDefaultValueForMockException.getOrThrow(), exceptionCallArgs,
                originalMethod.curFile.getOrThrow(), typeManager)
        }

        let pattern = CreateOnCallPattern(enumConstructor, RETURN_DEFAULT_ENTRY, originalMethod.curFile.getOrThrow())
        return CreateMatchCase(pattern, rhsExpr)
    }

    // C++: Sema/Test/MockManager.cpp:705-725.
    func CreateOnCallResultMatchCase(originalFunc: FuncDecl, mockedFunc: Option<FuncDecl>,
        enumConstructor: Decl): Option<MatchCase> {
        let id = enumConstructor.identifier.Val()
        let retTy = if (let Some(fn) <- mockedFunc) {
            MockSignatureOf(fn).retTy
        } else {
            typeManager.GetAnyTy()
        }
        if (id == RETURN_ZERO_ENTRY) {
            let zeroValueTy = if (retTy.IsAny()) {
                MockTypeOf(library.mockZeroValueDecl.getOrThrow())
            } else { retTy }
            return Some(CreateOnCallReturnZeroMatchCase(originalFunc, zeroValueTy, enumConstructor))
        } else if (id == RETURN_ENTRY) {
            return Some(CreateOnCallReturnMatchCase(originalFunc, retTy, enumConstructor))
        } else if (id == THROW_ENTRY) {
            return Some(CreateOnCallThrowMatchCase(originalFunc, enumConstructor))
        } else if (id == CALL_BASE_ENTRY && let Some(fn) <- mockedFunc) {
            return Some(CreateOnCallCallBaseMatchCase(originalFunc, fn, enumConstructor))
        } else if (id == RETURN_DEFAULT_ENTRY) {
            return Some(CreateOnCallReturnDefaultMatchCase(originalFunc, retTy, enumConstructor))
        }
        return None
    }

    // C++: Sema/Test/MockManager.cpp:1269-1312.
    func GenerateCallHandlerCases(
        staticDecl: FuncDecl, injectTo: Expr): ArrayList<MatchCase> {
        let matchCasesForOnCallReturnedValue = ArrayList<MatchCase>()
        let handlerRetTy = typeManager.GetAnyTy()
        let optionFuncRetTy = typeManager.GetEnumTy(
            mockUtils.optionDecl.getOrThrow(), typeArgs: [handlerRetTy])
        for (constructor in library.onCallEnumDecl.getOrThrow().constructors) {
            if (let Some(matchCase) <- CreateOnCallResultMatchCase(staticDecl, None, constructor)) {
                let firstExpr = (matchCase.exprOrDecls.getOrThrow().body[0] as Expr).getOrThrow()
                firstExpr.desugarExpr = CreateMockSome(optionFuncRetTy, CloneMockNode(firstExpr), typeManager)
                matchCasesForOnCallReturnedValue.add(matchCase)
            } else {
                let file = injectTo.curFile.getOrThrow()
                let pattern = CreateOnCallPattern(constructor, RETURN_ZERO_ENTRY, file)
                let none = MockOptionConstructor(optionFuncRetTy, OPTION_NONE_CTOR)
                matchCasesForOnCallReturnedValue.add(CreateMatchCase(pattern,
                    mockUtils.CreateRefExprWithInstTys(none, ArrayList<Ty>([handlerRetTy]), OPTION_NONE_CTOR, file)))
            }
        }
        return matchCasesForOnCallReturnedValue
    }
}
