package cjcj::sema.Test

import std.collection.*
import cjcj::ast.*
import cjcj::sema.TypeManager
import cjcj::utils.CJC_ASSERT

extend MockSupportManager {
    // C++: Sema/Test/MockSupportManager.cpp:949-965.
    private func GenerateFieldGetterAccessorBody(fieldDecl: VarDecl,
        funcBody: FuncBody, kind: AccessorKind): ArrayList<Node> {
        let retExpr: Expr = if (kind == AccessorKind.TOP_LEVEL_VARIABLE_GETTER) {
            CreateRefExpr(fieldDecl)
        } else {
            let refExpr = CreateRefForFieldAccess(fieldDecl.outerDecl.getOrThrow(), kind)
            CreateMemberAccess(refExpr, fieldDecl.identifier.Val())
        }

        let bodyNodes = ArrayList<Node>()
        bodyNodes.add(CreateReturnExpr(retExpr, Some(funcBody)))
        return bodyNodes
    }

    // C++: Sema/Test/MockSupportManager.cpp:967-985.
    private func GenerateFieldSetterAccessorBody(fieldDecl: VarDecl, setterParam: FuncParam,
        funcBody: FuncBody, kind: AccessorKind): ArrayList<Node> {
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        let retExpr: Expr = if (kind == AccessorKind.TOP_LEVEL_VARIABLE_SETTER) {
            CreateRefExpr(fieldDecl)
        } else {
            let refExpr = CreateRefForFieldAccess(fieldDecl.outerDecl.getOrThrow(), kind)
            CreateMemberAccess(refExpr, fieldDecl.identifier.Val())
        }

        let bodyNodes = ArrayList<Node>()
        bodyNodes.add(CreateReturnExpr(
            CreateAssignExpr(retExpr, CreateRefExpr(setterParam), Some(unitTy)), Some(funcBody)))
        return bodyNodes
    }

    // C++: Sema/Test/MockSupportManager.cpp:987-1015.
    private func CreateFieldAccessorDecl(fieldDecl: VarDecl,
        accessorTy: FuncTy, kind: AccessorKind): FuncDecl {
        let accessorDecl = FuncDecl()
        accessorDecl.curFile = fieldDecl.curFile
        accessorDecl.begin = fieldDecl.begin
        accessorDecl.end = fieldDecl.end
        accessorDecl.keywordPos = fieldDecl.keywordPos
        accessorDecl.identifier.SetPos(fieldDecl.identifier.Begin(), fieldDecl.identifier.End())
        accessorDecl.moduleName = fieldDecl.moduleName
        accessorDecl.fullPackageName = fieldDecl.fullPackageName
        if (let Some(outerDecl) <- fieldDecl.outerDecl) {
            if (let Some(classDecl) <- (outerDecl as ClassDecl)) {
                accessorDecl.outerDecl = classDecl
            }
        }
        accessorDecl.SetTy(accessorTy)
        accessorDecl.identifier = SrcIdentifier(MockUtils.BuildMockAccessorIdentifier(fieldDecl, kind),
            fieldDecl.identifier.Begin(), fieldDecl.identifier.End(), false)
        if (fieldDecl.IsStaticOrGlobal()) {
            MockSupportManager.MarkMockAccessorWithAttributes(accessorDecl, GetAccessLevel(fieldDecl))
            accessorDecl.linkage = fieldDecl.linkage
        } else {
            MockSupportManager.MarkMockAccessorWithAttributes(accessorDecl, AccessLevel.PUBLIC)
            accessorDecl.linkage = Linkage.EXTERNAL
        }
        return accessorDecl
    }

    // C++: Sema/Test/MockSupportManager.cpp:1079-1143.
    private func GenerateVarDeclAccessor(fieldDecl: VarDecl, kind: AccessorKind): FuncDecl {
        CJC_ASSERT(IsFieldOrVariable(kind))
        let isGetter = MockUtils.IsGeneratedGetter(kind)
        let fieldTy = MockTypeOf(fieldDecl)
        let accessorTy = if (isGetter) {
            typeManager.GetFunctionTy([], fieldTy)
        } else {
            typeManager.GetFunctionTy([fieldTy],
                TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        }
        let body = ArrayList<Node>()
        let accessorParams = ArrayList<FuncParam>()
        let fieldType: Type = if (let Some(typeNode) <- fieldDecl.typeNode) {
            CloneMockNode(typeNode)
        } else {
            MockUtils.CreateType(fieldTy)
        }

        let accessorDecl = CreateFieldAccessorDecl(fieldDecl, accessorTy, kind)
        let accessorBody = FuncBody()
        accessorDecl.funcBody = accessorBody
        if (isGetter) {
            body.add(all: GenerateFieldGetterAccessorBody(fieldDecl, accessorBody, kind))
        } else {
            let setterParam = CreateFuncParam("newValue", Some(fieldType), None, fieldDecl.GetTy())
            setterParam.outerDecl = accessorDecl
            setterParam.moduleName = fieldDecl.moduleName
            setterParam.fullPackageName = fieldDecl.fullPackageName
            setterParam.curFile = fieldDecl.curFile
            body.add(all: GenerateFieldSetterAccessorBody(fieldDecl, setterParam, accessorBody, kind))
            accessorParams.add(setterParam)
        }

        let accessorParamLists = ArrayList<FuncParamList>()
        accessorParamLists.add(CreateFuncParamList(accessorParams, None))
        let retType: Type = if (isGetter) {
            fieldType
        } else {
            MockUtils.CreateType(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        }

        if (IsStaticField(kind)) {
            accessorDecl.EnableAttr(Attribute.STATIC)
        }
        if (IsTopLevelField(kind)) {
            accessorDecl.EnableAttr(Attribute.GLOBAL)
        }
        accessorBody.SetTy(accessorTy)
        if (let Some(outerDecl) <- fieldDecl.outerDecl) {
            accessorBody.parentClassLike = (outerDecl as ClassDecl).getOrThrow()
        }
        accessorBody.funcDecl = accessorDecl
        accessorBody.paramLists.add(all: accessorParamLists)
        accessorBody.body = CreateBlock(body, Some(accessorTy))
        accessorBody.retType = retType
        if (fieldTy.IsStruct() && kind == AccessorKind.FIELD_SETTER) {
            accessorDecl.EnableAttr(Attribute.MUT)
        }
        accessorDecl.mangledName = mockUtils.Mangle(accessorDecl)
        return accessorDecl
    }

    // C++: Sema/Test/MockSupportManager.cpp:469-476.
    func GenerateVarDeclAccessors(fieldDecl: VarDecl,
        getterKind: AccessorKind, setterKind: AccessorKind): Unit {
        mockUtils.AttachGeneratedDecl(GenerateVarDeclAccessor(fieldDecl, getterKind))
        if (fieldDecl.isVar) {
            mockUtils.AttachGeneratedDecl(GenerateVarDeclAccessor(fieldDecl, setterKind))
        }
        fieldDecl.EnableAttr(Attribute.MOCK_SUPPORTED)
    }
}
