package cjcj::sema.Test

import std.collection.*
import cjcj::ast.*
import cjcj::sema.{GetUsableGetterForProperty, GetUsableSetterForProperty, GenerateTypeMapping, TypeManager}
import cjcj::utils.CJC_ASSERT

extend MockSupportManager {
    // C++: Sema/Test/MockSupportManager.cpp:1040-1077.
    private func CreateForeignFunctionAccessorBody(funcDecl: FuncDecl,
        accessorFuncParamLists: ArrayList<FuncParamList>, funcTy: FuncTy, funcBody: FuncBody): FuncBody {
        let nothingTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_NOTHING)

        let args = ArrayList<FuncArg>()
        for (paramList in accessorFuncParamLists) {
            for (param in paramList.params) {
                let funcArg = CreateFuncArg(CreateRefExpr(param))
                if (let Some(varray) <- funcArg.GetTy().flatMap({ ty => ty as VArrayTy })) {
                    funcArg.withInout = true
                    funcArg.SetTy(typeManager.GetPointerTy(varray.typeArgs[0]))
                }
                args.add(funcArg)
            }
        }

        let accessorFuncRetStmt = CreateReturnExpr(CreateCallExpr(
            CreateRefExpr(funcDecl), args, None, Some(funcTy.retTy), CallKind.CALL_INVALID))
        accessorFuncRetStmt.SetTy(nothingTy)
        let accessorFuncBodyStmts = ArrayList<Node>()
        accessorFuncBodyStmts.add(accessorFuncRetStmt)
        let accessorFuncBodyBlock = CreateBlock(accessorFuncBodyStmts, Some(nothingTy))
        return CreateFuncBody(accessorFuncParamLists,
            Some(CloneMockNode(funcBody.retType.getOrThrow())),
            Some(accessorFuncBodyBlock), Some(funcTy))
    }

    // C++: Sema/Test/MockSupportManager.cpp:1017-1038.
    func CreateForeignFunctionAccessorDecl(funcDecl: FuncDecl): FuncDecl {
        CJC_ASSERT(IsExternalForeign(funcDecl))
        let funcBody = funcDecl.funcBody.getOrThrow()
        CJC_ASSERT(funcDecl.TyKind() == TypeKind.TYPE_FUNC)
        let funcTy = MockSignatureOf(funcDecl)

        let accessorFuncParamLists = ArrayList<FuncParamList>()
        for (paramList in funcBody.paramLists) {
            let accessorParamList = ArrayList<FuncParam>()
            for (paramDecl in paramList.params) {
                let accessorParamDecl = CreateFuncParam(paramDecl.identifier.Val(),
                    Some(CloneMockNode(paramDecl.typeNode.getOrThrow())),
                    None, paramDecl.GetTy())
                accessorParamList.add(accessorParamDecl)
            }
            accessorFuncParamLists.add(CreateFuncParamList(accessorParamList, None))
        }

        let accessorName = MockUtils.GetForeignAccessorName(funcDecl) + MockUtils.mockAccessorSuffix
        let accessorDecl = CreateFuncDecl(accessorName,
            Some(CreateForeignFunctionAccessorBody(funcDecl, accessorFuncParamLists, funcTy, funcBody)), Some(funcTy))
        accessorDecl.EnableAttr(Attribute.GLOBAL)
        accessorDecl.EnableAttr(Attribute.UNSAFE)
        accessorDecl.EnableAttr(Attribute.NO_MANGLE)
        return accessorDecl
    }

    // C++: Sema/Test/MockSupportManager.cpp:743-814.
    private func GenerateErasedFuncAccessor(methodDecl: FuncDecl): FuncDecl {
        CJC_ASSERT(methodDecl.outerDecl.map({ owner => owner is ClassDecl }) ?? false)
        let methodAccessor = CloneMockNode(methodDecl)
        let _ = mockUtils.AddGenericIfNeeded(methodDecl, methodAccessor)
        let accessorBody = methodAccessor.funcBody.getOrThrow()

        let typeParamTys = ArrayList<Ty>()
        let memberAccessOriginal = CreateRefExpr(methodDecl)
        if (let Some(generic) <- accessorBody.generic) {
            generic.genericConstraints.clear()
            for (typeParam in generic.typeParameters) {
                typeParam.outerDecl = methodAccessor
                let ty = MockTypeOf(typeParam)
                typeParamTys.add(ty)
                memberAccessOriginal.instTys.add(ty)
            }
        }

        let typeSubst = GenerateTypeMapping(methodDecl, typeParamTys)
        let signature = MockSignatureOf(methodDecl)
        let originalFuncTy = (typeManager.GetInstantiatedTy(signature, typeSubst) as FuncTy).getOrThrow()
        let erasedTy = MockUtils.EraseFuncTypes(signature, typeManager)
        methodAccessor.SetTy(erasedTy)
        memberAccessOriginal.SetTy(originalFuncTy)

        let mockedMethodArgRefs = ArrayList<FuncArg>()
        for (param in accessorBody.paramLists[0].params) {
            let originalTy = typeManager.GetInstantiatedTy(MockTypeOf(param), typeSubst)
            param.SetTy(typeManager.GetAnyTy())
            param.typeNode = MockUtils.CreateType(typeManager.GetAnyTy())
            param.outerDecl = methodAccessor
            param.DisableAttr(Attribute.HAS_INITIAL)
            param.desugarDecl = None

            let refExpr = CreateRefExpr(param)
            refExpr.curFile = param.curFile
            let arg = mockUtils.CreateTypeCastOrThrow(refExpr, originalTy, "internal error")
            mockedMethodArgRefs.add(CreateFuncArg(arg))
        }

        let callOriginalMethod = CallExpr()
        callOriginalMethod.SetTy(originalFuncTy.retTy)
        callOriginalMethod.resolvedFunction = methodDecl
        callOriginalMethod.baseFunc = memberAccessOriginal
        callOriginalMethod.args.add(all: mockedMethodArgRefs)
        callOriginalMethod.callKind = CallKind.CALL_DECLARED_FUNCTION
        callOriginalMethod.curFile = methodDecl.curFile

        let block = accessorBody.body.getOrThrow()
        block.body.clear()
        block.body.add(CreateReturnExpr(callOriginalMethod, Some(accessorBody)))
        accessorBody.funcDecl = methodAccessor
        accessorBody.SetTy(erasedTy)
        block.SetTy(erasedTy)
        accessorBody.retType.getOrThrow().SetTy(typeManager.GetAnyTy())

        methodAccessor.propDecl = None
        methodAccessor.isSetter = false
        methodAccessor.isGetter = false
        methodAccessor.identifier.SetValue(
            MockUtils.BuildMockAccessorIdentifier(methodDecl, AccessorKind.METHOD, forErased: true))
        methodAccessor.mangledName = mockUtils.Mangle(methodAccessor)
        MockSupportManager.MarkMockAccessorWithAttributes(methodAccessor, AccessLevel.PUBLIC)
        methodAccessor.linkage = Linkage.EXTERNAL
        return methodAccessor
    }

    // C++: Sema/Test/MockSupportManager.cpp:816-919.
    private func GenerateFuncAccessor(methodDecl: FuncDecl): FuncDecl {
        let needEraseTypes = MockSupportManager.NeedEraseAccessorTypes(methodDecl)
        CJC_ASSERT(methodDecl.outerDecl.map({ owner => owner is ClassDecl }) ?? false)
        let methodAccessor = CloneMockNode(methodDecl)
        let _ = mockUtils.AddGenericIfNeeded(methodDecl, methodAccessor)
        let accessorBody = methodAccessor.funcBody.getOrThrow()
        let erasedAccessor: Option<FuncDecl> = if (needEraseTypes) {
            Some(GenerateErasedFuncAccessor(methodDecl))
        } else {
            None
        }

        let typeParamTys = ArrayList<Ty>()
        let memberAccessOriginal = CreateRefExpr(erasedAccessor ?? methodDecl)
        if (let Some(generic) <- accessorBody.generic) {
            for (typeParam in generic.typeParameters) {
                typeParam.outerDecl = methodAccessor
                let ty = MockTypeOf(typeParam)
                typeParamTys.add(ty)
                memberAccessOriginal.instTys.add(ty)
            }
        }

        let typeSubst = GenerateTypeMapping(methodDecl, typeParamTys)
        let originalFuncTy = (typeManager.GetInstantiatedTy(
            MockTypeOf(methodDecl), typeSubst) as FuncTy).getOrThrow()
        methodAccessor.SetTy(originalFuncTy)
        memberAccessOriginal.SetTy(erasedAccessor.flatMap({ fn => fn.GetTy() }) ?? originalFuncTy)

        let mockedMethodArgRefs = ArrayList<FuncArg>()
        let accessorParams = accessorBody.paramLists[0].params
        for ((paramIndex, param) in accessorParams.iterator().enumerate()) {
            let paramTy = typeManager.GetInstantiatedTy(MockTypeOf(param), typeSubst)
            param.SetTy(paramTy)
            param.typeNode = MockUtils.CreateType(paramTy)
            param.outerDecl = methodAccessor
            let refExpr = CreateRefExpr(param)
            refExpr.curFile = param.curFile
            if (let Some(_) <- param.desugarDecl) {
                let originalParam = methodDecl.funcBody.getOrThrow().paramLists[0].params[paramIndex]
                let defaultAccessor = GenerateFuncAccessor(originalParam.desugarDecl.getOrThrow())
                defaultAccessor.ownerFunc = methodAccessor
                param.desugarDecl = defaultAccessor
            }
            mockedMethodArgRefs.add(CreateFuncArg(refExpr))
        }

        let callOriginalMethod = CallExpr()
        if (let Some(erased) <- erasedAccessor) {
            callOriginalMethod.SetTy(typeManager.GetAnyTy())
            callOriginalMethod.resolvedFunction = erased
        } else {
            callOriginalMethod.SetTy(originalFuncTy.retTy)
            callOriginalMethod.resolvedFunction = methodDecl
        }
        callOriginalMethod.baseFunc = memberAccessOriginal
        callOriginalMethod.args.add(all: mockedMethodArgRefs)
        callOriginalMethod.callKind = CallKind.CALL_DECLARED_FUNCTION
        callOriginalMethod.curFile = methodDecl.curFile

        let retValueExpr: Expr = if (needEraseTypes) {
            mockUtils.CreateTypeCastOrZeroValue(callOriginalMethod, originalFuncTy.retTy)
        } else {
            callOriginalMethod
        }
        let block = accessorBody.body.getOrThrow()
        block.body.clear()
        block.body.add(CreateReturnExpr(retValueExpr, Some(accessorBody)))
        accessorBody.funcDecl = methodAccessor
        accessorBody.SetTy(originalFuncTy)
        block.SetTy(originalFuncTy)
        accessorBody.retType.getOrThrow().SetTy(originalFuncTy.retTy)
        methodAccessor.identifier.SetValue(
            MockUtils.BuildMockAccessorIdentifier(methodDecl, AccessorKind.METHOD))
        methodAccessor.mangledName = mockUtils.Mangle(methodAccessor)

        if (needEraseTypes) {
            MockSupportManager.MarkMockAccessorWithAttributes(methodAccessor, GetAccessLevel(methodDecl))
            methodAccessor.linkage = methodDecl.linkage
        } else {
            MockSupportManager.MarkMockAccessorWithAttributes(methodAccessor, AccessLevel.PUBLIC)
            methodAccessor.linkage = Linkage.EXTERNAL
            methodDecl.linkage = Linkage.EXTERNAL
        }

        for (param in accessorParams) {
            if (let Some(desugarDecl) <- param.desugarDecl) {
                desugarDecl.mangledName = ""
                desugarDecl.mangledName = mockUtils.Mangle(desugarDecl)
            }
        }
        if (let Some(erased) <- erasedAccessor) { mockUtils.AttachGeneratedDecl(erased) }
        return methodAccessor
    }

    // C++: Sema/Test/MockSupportManager.cpp:921-947.
    private func GeneratePropAccessor(propDecl: PropDecl): PropDecl {
        let propAccessor = CloneMockNode(propDecl)
        CJC_ASSERT(propDecl.outerDecl.map({ owner => owner is ClassDecl }) ?? false)

        let propGetter = GenerateFuncAccessor(GetUsableGetterForProperty(propDecl).getOrThrow())
        propGetter.propDecl = propAccessor
        propAccessor.getters.clear()
        propAccessor.getters.add(propGetter)
        propAccessor.setters.clear()
        if (propDecl.isVar) {
            let propSetter = GenerateFuncAccessor(GetUsableSetterForProperty(propDecl).getOrThrow())
            propSetter.propDecl = propAccessor
            propAccessor.setters.add(propSetter)
        }
        propAccessor.identifier.SetValue(
            MockUtils.BuildMockAccessorIdentifier(propDecl, AccessorKind.PROP))
        propAccessor.mangledName = mockUtils.Mangle(propAccessor)
        if (MockSupportManager.NeedEraseAccessorTypes(propDecl)) {
            MockSupportManager.MarkMockAccessorWithAttributes(propAccessor, GetAccessLevel(propDecl))
            propAccessor.linkage = propDecl.linkage
        } else {
            MockSupportManager.MarkMockAccessorWithAttributes(propAccessor, AccessLevel.PUBLIC)
            propAccessor.linkage = Linkage.EXTERNAL
        }
        return propAccessor
    }

    // C++: Sema/Test/MockSupportManager.cpp:678-730.
    public func GenerateAccessors(decl: Decl): Unit {
        if (!MockUtils.CanMock(decl)) {
            return
        }
        if (let Some(varDecl) <- (decl as VarDecl)) {
            if (varDecl.TestAttr(Attribute.GLOBAL)) {
                GenerateVarDeclAccessors(varDecl,
                    AccessorKind.TOP_LEVEL_VARIABLE_GETTER, AccessorKind.TOP_LEVEL_VARIABLE_SETTER)
                return
            }
        }

        let classDecl = (decl as ClassDecl) ?? return;
        for (member in MockUtils.ListExistingMembers(classDecl)) {
            if (member.TestAttr(Attribute.CONSTRUCTOR)) {
                continue
            }
            if (member.TestAttr(Attribute.STATIC)) {
                if (let Some(fieldDecl) <- (member as VarDecl)) {
                    if (!(member is PropDecl)) {
                        GenerateVarDeclAccessors(fieldDecl,
                            AccessorKind.STATIC_FIELD_GETTER, AccessorKind.STATIC_FIELD_SETTER)
                    }
                }
                continue
            }
            if (let Some(funcDecl) <- (member as FuncDecl)) {
                if (funcDecl.IsFinalizer() || funcDecl.isFrozen || funcDecl.IsConst()) {
                    continue
                }
            }
            if (let Some(propDecl) <- (member as PropDecl)) {
                if (let Some(getter) <- GetUsableGetterForProperty(propDecl)) {
                    if (getter.isFrozen) {
                        continue
                    }
                }
            }
            if (!MockUtils.IsMockAccessorRequired(member)) {
                continue
            }

            if (let Some(propDecl) <- (member as PropDecl)) {
                mockUtils.AttachGeneratedDecl(GeneratePropAccessor(propDecl))
            } else if (let Some(methodDecl) <- (member as FuncDecl)) {
                mockUtils.AttachGeneratedDecl(GenerateFuncAccessor(methodDecl))
            } else if (let Some(fieldDecl) <- (member as VarDecl)) {
                GenerateVarDeclAccessors(fieldDecl,
                    AccessorKind.FIELD_GETTER, AccessorKind.FIELD_SETTER)
            }
        }
    }
}
