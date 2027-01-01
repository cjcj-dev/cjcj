package cjcj::sema.Test

import std.collection.*
import cjcj::ast.*
import cjcj::sema.{GetMemberDecl, TypeManager}
import cjcj::utils.GetRootPackageName

extend MockManager {
    // C++: Sema/Test/MockManager.cpp:450-460.
    private func CreateMemberAssignment(member: VarDecl, rhsExpr: Expr): AssignExpr {
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        let decl = member.outerDecl.flatMap({ owner => owner as ClassDecl }) ??
            throw IllegalStateException("expected a class field in the mock constructor")
        let thisExpr = CreateRefExpr(SrcIdentifier("this", DEFAULT_POSITION, DEFAULT_POSITION, false),
            Some(typeManager.GetClassThisTy(decl, MockTypeOf(decl).typeArgs.toArray())),
            DEFAULT_POSITION, ArrayList<Type>())
        thisExpr.ref.target = decl
        return CreateAssignExpr(CreateMemberAccess(thisExpr, member), rhsExpr, Some(unitTy))
    }

    // C++: Sema/Test/MockManager.cpp:728-756.
    private func CreateEmptyConstructorDecl(mockedClass: ClassDecl, params: ArrayList<FuncParam>,
        curFile: File): FuncDecl {
        let constructorDecl = FuncDecl()
        constructorDecl.identifier = SrcIdentifier("init")
        constructorDecl.curFile = curFile
        let packageName = curFile.curPackage.getOrThrow().fullPackageName
        constructorDecl.moduleName = GetRootPackageName(packageName)
        constructorDecl.fullPackageName = packageName
        constructorDecl.outerDecl = mockedClass
        constructorDecl.EnableAttr(Attribute.CONSTRUCTOR)
        let paramTys = ArrayList<Ty>()
        for (param in params) {
            paramTys.add(MockTypeOf(param))
        }
        let signature = typeManager.GetFunctionTy(paramTys.toArray(), MockTypeOf(mockedClass))
        constructorDecl.SetTy(signature)
        constructorDecl.EnableAttr(Attribute.IN_CLASSLIKE)

        let constructorParamLists = ArrayList<FuncParamList>()
        constructorParamLists.add(CreateFuncParamList(params, None))

        let funcBody = FuncBody()
        funcBody.SetTy(signature)
        funcBody.parentClassLike = mockedClass
        funcBody.paramLists.add(all: constructorParamLists)
        funcBody.funcDecl = constructorDecl
        constructorDecl.funcBody = funcBody
        return constructorDecl
    }

    // C++: Sema/Test/MockManager.cpp:758-794.
    func CreateConstructorDecl(mockedClass: ClassDecl, membersToAssign: HashSet<String>,
        mockKind: MockKind, curFile: File): FuncDecl {
        let constructorBody = ArrayList<Node>()
        let constructorParams = ArrayList<FuncParam>()
        for (member in mockedClass.GetMemberDecls()) {
            if (let Some(memberDecl) <- (member as VarDecl)) {
                let rhsExpr: Expr = if (membersToAssign.contains(member.identifier.Val())) {
                    let constructorParam = CreateFuncParam(member.identifier.Val(), None, None, memberDecl.GetTy())
                    constructorParams.add(constructorParam)
                    CreateRefExpr(constructorParam)
                } else {
                    mockUtils.CreateZeroValue(MockTypeOf(memberDecl), curFile)
                }
                constructorBody.add(CreateMemberAssignment(memberDecl, rhsExpr))
            }
        }
        let constructorDecl = CreateEmptyConstructorDecl(mockedClass, constructorParams, curFile)
        let constructorBodyBlock = CreateBlock(constructorBody, mockedClass.GetTy())
        constructorDecl.funcBody.getOrThrow().body = constructorBodyBlock
        if (mockKind == MockKind.SPY) {
            AddAssignmentsForSuperFields(mockedClass, constructorBodyBlock)
        }
        constructorBodyBlock.body.add(CreateReturnExpr(
            CreateUnitExpr(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)), constructorDecl.funcBody))
        return constructorDecl
    }

    // C++: Sema/Test/MockManager.cpp:796-824.
    private func AddAssignmentsForSuperFields(decl: ClassDecl, block: Block): Unit {
        let objToSpyOnDecl = GetMemberDecl<VarDecl>(
            decl, FIELD_NAME_TO_STORE_OBJ_TO_SPY, ArrayList<Ty>(), typeManager).getOrThrow()
        for (superDecl in decl.GetAllSuperDecls()) {
            if (superDecl == decl) {
                continue
            }
            for (member in superDecl.GetMemberDecls()) {
                if (let Some(fieldDecl) <- (member as VarDecl)) {
                    if (let Some(_) <- (fieldDecl as PropDecl)) {
                        continue
                    }
                    let objToSpyOnRef = RefExpr()
                    objToSpyOnRef.ref = Reference(FIELD_NAME_TO_STORE_OBJ_TO_SPY)
                    objToSpyOnRef.ref.target = objToSpyOnDecl
                    objToSpyOnRef.SetTy(MockTypeOf(objToSpyOnDecl))
                    let rhsExpr = CreateMemberAccess(objToSpyOnRef, fieldDecl.identifier.Val())
                    block.body.add(CreateMemberAssignment(fieldDecl, rhsExpr))
                }
            }
        }
    }

    // C++: Sema/Test/MockManager.cpp:826-838.
    static func CreateFieldDecl(decl: ClassLikeDecl, identifier: String, ty: Ty,
        curPkg: Package): VarDecl {
        let fieldDecl = VarDecl()
        fieldDecl.identifier = SrcIdentifier(identifier)
        fieldDecl.SetTy(ty)
        fieldDecl.isMemberParam = false
        fieldDecl.outerDecl = decl
        fieldDecl.curFile = decl.curFile
        fieldDecl.moduleName = GetRootPackageName(curPkg.fullPackageName)
        fieldDecl.fullPackageName = curPkg.fullPackageName
        return fieldDecl
    }
}
