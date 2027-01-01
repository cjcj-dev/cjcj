package cjcj::sema.Test

import std.collection.*
import cjcj::ast.*
import cjcj::sema.{AddArrayLitConstructor, CreateInitCall, FindInitDecl, GetMemberDecl, TypeManager}

private let ON_CALL_METHOD_NAME: String = "onCall"

public func GetMockLibraryAccessorKind(kind: AccessorKind): String {
    return match (kind) {
        case AccessorKind.METHOD => "Method"
        case AccessorKind.PROP => "PropertyGetter"
        case AccessorKind.PROP_GETTER => "PropertyGetter"
        case AccessorKind.PROP_SETTER => "PropertySetter"
        case AccessorKind.FIELD_GETTER => "FieldGetter"
        case AccessorKind.FIELD_SETTER => "FieldSetter"
        case AccessorKind.TOP_LEVEL_FUNCTION => "TopLevelFunction"
        case AccessorKind.STATIC_METHOD => "StaticMethod"
        case AccessorKind.STATIC_PROP_GETTER => "StaticPropertyGetter"
        case AccessorKind.STATIC_PROP_SETTER => "StaticPropertySetter"
        case AccessorKind.STATIC_FIELD_GETTER => "StaticFieldGetter"
        case AccessorKind.STATIC_FIELD_SETTER => "StaticFieldSetter"
        case AccessorKind.TOP_LEVEL_VARIABLE_GETTER => "TopLevelVariableGetter"
        case AccessorKind.TOP_LEVEL_VARIABLE_SETTER => "TopLevelVariableSetter"
    }
}

public func MockLibraryDeclKindNeedsSetterPresence(kind: AccessorKind): Bool {
    return kind == AccessorKind.FIELD_GETTER || kind == AccessorKind.PROP_GETTER
}

extend MockManager {
    private func CreateInfoInit(decl: StructDecl, args: ArrayList<Expr>, file: File): CallExpr {
        let constructor = FindInitDecl(decl, typeManager, args) ??
            throw IllegalStateException("missing mock constructor for " + decl.identifier.Val())
        return CreateInitCall(constructor, args, file)
    }

    // C++: Sema/Test/MockManager.cpp:840-850.
    private func CreateDeclId(decl: Decl, curFile: File): CallExpr {
        let valueArgs = ArrayList<Expr>()
        let mangledName = mockUtils.Mangle(mockUtils.GetGenericDecl(decl))
        let stringTy = MockTypeOf(mockUtils.stringDecl.getOrThrow())
        valueArgs.add(CreateLitConstExpr(LitConstKind.STRING, mangledName, stringTy, true))
        valueArgs.add(CreateLitConstExpr(LitConstKind.STRING,
            MockUtils.GetOriginalIdentifierOfMockAccessor(decl), stringTy, true))
        return CreateInfoInit(library.declIdDecl.getOrThrow(), valueArgs, curFile)
    }

    // C++: Sema/Test/MockManager.cpp:852-868.
    private func CreateParamInfo(param: FuncParam, position: Int64, curFile: File): CallExpr {
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let stringTy = MockTypeOf(mockUtils.stringDecl.getOrThrow())
        let valueArgs = ArrayList<Expr>()
        valueArgs.add(CreateLitConstExpr(LitConstKind.STRING, param.identifier.Val(), stringTy, true))
        valueArgs.add(CreateLitConstExpr(LitConstKind.INTEGER, position.toString(), intTy, true))
        valueArgs.add(CreateLitConstExpr(LitConstKind.BOOL,
            if (param.isNamedParam) { "true" } else { "false" }, boolTy, true))
        valueArgs.add(CreateLitConstExpr(LitConstKind.BOOL,
            if (param.assignment.isSome()) { "true" } else { "false" }, boolTy, true))
        return CreateInfoInit(library.parameterInfoDecl.getOrThrow(), valueArgs, curFile)
    }

    // C++: Sema/Test/MockManager.cpp:870-883.
    private func CreateParamsInfo(decl: FuncDecl, curFile: File): ArrayLit {
        let paramInfoArgs = ArrayList<Expr>()
        let params = decl.funcBody.getOrThrow().paramLists[0].params
        for ((index, param) in params.iterator().enumerate()) {
            paramInfoArgs.add(CreateParamInfo(param, index + 1, curFile))
        }
        let paramInfoArray = CreateArrayLit(paramInfoArgs,
            typeManager.GetStructTy(mockUtils.arrayDecl.getOrThrow(),
                [MockTypeOf(library.parameterInfoDecl.getOrThrow())]))
        AddArrayLitConstructor(paramInfoArray)
        paramInfoArray.curFile = curFile
        return paramInfoArray
    }

    // C++: Sema/Test/MockManager.cpp:885-899.
    private func CreateTypeParamsInfo(decl: FuncDecl, curFile: File): ArrayLit {
        let typeParamInfoArgs = ArrayList<Expr>()
        let stringTy = MockTypeOf(mockUtils.stringDecl.getOrThrow())
        if (let Some(generic) <- decl.funcBody.getOrThrow().generic) {
            for (typeParam in generic.typeParameters) {
                typeParamInfoArgs.add(CreateLitConstExpr(LitConstKind.STRING,
                    typeParam.identifier.Val(), stringTy, true))
            }
        }
        let typeParamInfoArray = CreateArrayLit(typeParamInfoArgs,
            typeManager.GetStructTy(mockUtils.arrayDecl.getOrThrow(),
                [stringTy]))
        AddArrayLitConstructor(typeParamInfoArray)
        typeParamInfoArray.curFile = curFile
        return typeParamInfoArray
    }

    // C++: Sema/Test/MockManager.cpp:939-970.
    private func CreateOuterDeclInfo(funcDecl: FuncDecl, curFile: File): Expr {
        let optionDecl = mockUtils.optionDecl.getOrThrow()
        let idTy = MockTypeOf(library.declIdDecl.getOrThrow())
        let optionOuterIdDeclTy = typeManager.GetEnumTy(optionDecl, typeArgs: [idTy])
        let owner = funcDecl.outerDecl ?? return CreateMockNone(optionOuterIdDeclTy)
        let outerDecl = if (funcDecl.TestAttr(Attribute.IN_EXTEND)) {
            MockUtils.GetExtendedTypeDecl(funcDecl).getOrThrow()
        } else { owner }
        return CreateMockSome(optionOuterIdDeclTy, CreateDeclId(outerDecl, curFile), typeManager)
    }

    // C++: Sema/Test/MockManager.cpp:901-937.
    private func CreateFuncInfo(funcDecl: FuncDecl, curFile: File): CallExpr {
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let stringTy = MockTypeOf(mockUtils.stringDecl.getOrThrow())
        let positionInfo = ArrayList<Expr>()
        positionInfo.add(CreateLitConstExpr(LitConstKind.STRING,
            funcDecl.curFile.getOrThrow().fileName, stringTy, true))
        positionInfo.add(CreateLitConstExpr(LitConstKind.INTEGER,
            funcDecl.identifier.Begin().line.toString(), intTy, true))
        positionInfo.add(CreateLitConstExpr(LitConstKind.INTEGER,
            funcDecl.identifier.Begin().column.toString(), intTy, true))

        let funcInfoItems = ArrayList<Expr>()
        funcInfoItems.add(CreateDeclId(funcDecl, curFile))
        funcInfoItems.add(CreateParamsInfo(funcDecl, curFile))
        funcInfoItems.add(CreateTypeParamsInfo(funcDecl, curFile))
        funcInfoItems.add(CreateTupleLit(positionInfo, typeManager.GetTupleTy([stringTy, intTy, intTy])))
        funcInfoItems.add(CreateLitConstExpr(LitConstKind.BOOL,
            if (funcDecl.funcBody.getOrThrow().hasImplementation) { "true" } else { "false" }, boolTy, true))
        funcInfoItems.add(CreateOuterDeclInfo(funcDecl, curFile))
        funcInfoItems.add(CreateLitConstExpr(LitConstKind.BOOL,
            if (defaultForTypePresence.get(funcDecl) ?? false) { "true" } else { "false" }, boolTy, true))
        let retTy = MockSignatureOf(funcDecl).retTy
        funcInfoItems.add(CreateLitConstExpr(LitConstKind.STRING, retTy.String(), stringTy, true))
        funcInfoItems.add(CreateLitConstExpr(LitConstKind.BOOL,
            if (IsDeclAccessibleForMock(curFile.curPackage.getOrThrow(), funcDecl)) { "true" } else { "false" },
            boolTy, true))
        funcInfoItems.add(CreateDeclKind(funcDecl).getOrThrow())
        return CreateInfoInit(library.funcInfoDecl.getOrThrow(), funcInfoItems, curFile)
    }

    // C++: Sema/Test/MockManager.cpp:1025-1062.
    private func CreateCallInfo(originalFunction: FuncDecl, mockedArgsArray: Expr, typeArgsArray: Expr,
        curFile: File, objRef: Option<RefExpr>): CallExpr {
        let objectTy = MockTypeOf(mockUtils.objectDecl.getOrThrow())
        let optionDecl = mockUtils.optionDecl.getOrThrow()
        let optionObjectTy = typeManager.GetEnumTy(optionDecl, typeArgs: [objectTy])
        let instanceExpr: Expr = match (objRef) {
            case Some(receiver) => CreateMockSome(optionObjectTy, receiver, typeManager)
            case None => CreateMockNone(optionObjectTy)
        }

        let callInfoItems = ArrayList<Expr>()
        callInfoItems.add(instanceExpr)
        callInfoItems.add(typeArgsArray)
        callInfoItems.add(mockedArgsArray)
        callInfoItems.add(CreateFuncInfo(originalFunction, curFile))
        return CreateInfoInit(library.callDecl.getOrThrow(), callInfoItems, curFile)
    }

    // C++: Sema/Test/MockManager.cpp:1064-1076.
    func GetHandlerRefFromClass(decl: ClassDecl): RefExpr {
        let callHandler = GetMemberDecl<VarDecl>(
            decl, FIELD_NAME_TO_STORE_HANDLER, ArrayList<Ty>(), typeManager).getOrThrow()
        let callHandlerRef = RefExpr()
        callHandlerRef.ref = Reference(FIELD_NAME_TO_STORE_HANDLER)
        callHandlerRef.ref.target = callHandler
        callHandlerRef.SetTy(MockTypeOf(callHandler))
        callHandlerRef.curFile = decl.curFile
        return callHandlerRef
    }

    // C++: Sema/Test/MockManager.cpp:1078-1100.
    func CreateOnCallInvocation(mockedArgsArray: Expr, typeArgsArray: Expr,
        originalFunc: FuncDecl, objRef: Option<RefExpr>, handler: Expr): CallExpr {
        let curFile = handler.curFile.getOrThrow()
        let onCallArgs = ArrayList<FuncArg>()
        onCallArgs.add(CreateFuncArg(CreateCallInfo(
            originalFunc, mockedArgsArray, typeArgsArray, curFile, objRef)))
        let onCallBaseFunc = CreateMemberAccess(handler, ON_CALL_METHOD_NAME)
        let onCallFunc = CallExpr()
        onCallFunc.SetTy(MockSignatureOf(onCallBaseFunc).retTy)
        onCallFunc.resolvedFunction = onCallBaseFunc.target.flatMap({ d => d as FuncDecl }) ??
            throw IllegalStateException("missing mock onCall method")
        onCallFunc.baseFunc = onCallBaseFunc
        onCallFunc.args.add(all: onCallArgs)
        onCallFunc.callKind = CallKind.CALL_DECLARED_FUNCTION
        onCallFunc.curFile = curFile
        return onCallFunc
    }

    // C++: Sema/Test/MockManager.cpp:972-1023.
    private func CreateDeclKind(decl: FuncDecl): Option<CallExpr> {
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let declKindArgs = ArrayList<FuncArg>()
        declKindArgs.add(CreateFuncArg(CreateLitConstExpr(LitConstKind.STRING,
            MockUtils.GetOriginalIdentifierOfAccessor(decl),
            MockTypeOf(mockUtils.stringDecl.getOrThrow()), true)))

        let accessorKind = MockUtils.ComputeAccessorKind(decl)
        let libAccessorKind = GetMockLibraryAccessorKind(accessorKind)
        if (MockLibraryDeclKindNeedsSetterPresence(accessorKind)) {
            let hasSetter = if (accessorKind == AccessorKind.FIELD_GETTER) {
                mockUtils.IsGetterForMutField(decl)
            } else {
                decl.propDecl.getOrThrow().isVar
            }
            declKindArgs.add(CreateFuncArg(CreateLitConstExpr(LitConstKind.BOOL,
                if (hasSetter) { "true" } else { "false" }, boolTy, true)))
        }

        for (enumEntry in library.declKindEnumDecl.getOrThrow().constructors) {
            if (enumEntry.identifier.Val() != libAccessorKind) {
                continue
            }

            let entryRetType = MockSignatureOf(enumEntry).retTy
            let enumEntryRef = RefExpr()
            enumEntryRef.ref = Reference(libAccessorKind)
            enumEntryRef.ref.target = enumEntry
            enumEntryRef.SetTy(entryRetType)

            let enumEntryBase = CreateMemberAccess(enumEntryRef, enumEntry)
            let enumEntryCallExpr = CallExpr()
            enumEntryCallExpr.SetTy(entryRetType)
            enumEntryCallExpr.resolvedFunction = (enumEntry as FuncDecl).getOrThrow()
            enumEntryCallExpr.baseFunc = enumEntryBase
            enumEntryCallExpr.args.add(all: declKindArgs)
            enumEntryCallExpr.callKind = CallKind.CALL_DECLARED_FUNCTION
            enumEntryCallExpr.curFile = decl.curFile
            return Some(enumEntryCallExpr)
        }
        return None
    }
}
