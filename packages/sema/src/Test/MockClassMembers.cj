package cjcj::sema.Test

import std.collection.*
import cjcj::ast.*
import cjcj::sema.{TypeManager, TypeSubst}
import cjcj::utils.CJC_ASSERT

extend MockManager {
    // A generated override owns its signature and body. Only source-level identity
    // and declaration attributes are needed from the member it implements.
    private static func InitMockMember(member: Decl, original: Decl, owner: ClassDecl): Unit {
        CopyBasicInfo(original, member)
        member.CloneAttrs(original)
        member.DisableAttr(Attribute.IMPORTED)
        member.DisableAttr(Attribute.SRC_IMPORTED)
        member.toBeCompiled = true
        member.EnableAttr(Attribute.COMPILER_ADD)
        member.identifier = SrcIdentifier(original.identifier.Val(), original.identifier.Begin(),
            original.identifier.End(), original.identifier.IsRaw())
        member.outerDecl = owner
        member.moduleName = owner.moduleName
        member.fullPackageName = owner.fullPackageName
        member.curFile = owner.curFile
        member.SetTy(MockTypeOf(original))
    }

    // C++: Sema/Test/MockManager.cpp:284-326.
    func AddMockedInterface(mockedDecl: ClassDecl, handlerFieldDecl: VarDecl): Unit {
        let nothingTy = TypeManager.GetNothingTy()
        let mockedInterface = library.mockedInterfaceDecl.getOrThrow()
        mockedDecl.inheritedTypes.add(CreateRefType(mockedInterface))
        mockedInterface.subDecls.add(mockedDecl)
        let interfaceMembers = mockedInterface.GetMemberDecls()
        CJC_ASSERT(interfaceMembers.size == 1)
        let getHandlerMethodDecl = (interfaceMembers[0] as FuncDecl).getOrThrow()
        CJC_ASSERT(getHandlerMethodDecl.identifier.Val() == "getHandler")

        let getHandlerMethod = FuncDecl()
        InitMockMember(getHandlerMethod, getHandlerMethodDecl, mockedDecl)
        let getHandlerMethodBody = FuncBody()
        let returnExpr = CreateReturnExpr(CreateRefExpr(handlerFieldDecl), Some(getHandlerMethodBody))
        returnExpr.SetTy(nothingTy)
        let getHandlerMethodBlock = Block()
        getHandlerMethodBlock.SetTy(nothingTy)
        getHandlerMethodBlock.body.add(returnExpr)

        getHandlerMethodBody.SetTy(MockTypeOf(getHandlerMethod))
        getHandlerMethodBody.funcDecl = getHandlerMethod
        getHandlerMethodBody.retType = CreateRefType(library.callHandlerDecl.getOrThrow())
        getHandlerMethodBody.paramLists.add(CreateFuncParamList(ArrayList<FuncParam>()))
        getHandlerMethodBody.parentClassLike = mockedDecl
        getHandlerMethodBody.body = getHandlerMethodBlock

        getHandlerMethod.EnableAttr(Attribute.OVERRIDE)
        getHandlerMethod.DisableAttr(Attribute.ABSTRACT)
        getHandlerMethod.EnableAttr(Attribute.IN_CLASSLIKE)
        getHandlerMethod.linkage = Linkage.EXTERNAL
        getHandlerMethod.funcBody = getHandlerMethodBody
        mockedDecl.body.getOrThrow().decls.add(getHandlerMethod)
    }

    // C++: Sema/Test/MockManager.cpp:328-342.
    func FindOverridesInSuperDecl(superDecl: ClassLikeDecl, member: Decl,
        foundOverrides: HashSet<Decl>): Unit {
        for (anotherSuperDecl in superDecl.GetAllSuperDecls()) {
            if (anotherSuperDecl == superDecl) {
                continue
            }
            for (superMember in anotherSuperDecl.GetMemberDecls()) {
                if (typeManager.PairIsOverrideOrImpl(member, superMember)) {
                    foundOverrides.add(superMember)
                    break
                }
            }
        }
    }

    // C++: Sema/Test/MockManager.cpp:1158-1202.
    private func CreateMockedMethodWithoutBody(originalMethod: FuncDecl, mockedDecl: ClassDecl,
        classGenericSubsts: ArrayList<TypeSubst>): FuncDecl {
        let mockedMethod = FuncDecl()
        InitMockMember(mockedMethod, originalMethod, mockedDecl)
        mockedMethod.op = originalMethod.op
        mockedMethod.isGetter = originalMethod.isGetter
        mockedMethod.isSetter = originalMethod.isSetter
        mockedMethod.hasVariableLenArg = originalMethod.hasVariableLenArg
        mockedMethod.variadicArgIndex = originalMethod.variadicArgIndex
        let mockedMethodBody = FuncBody()
        mockedMethod.funcBody = mockedMethodBody
        mockUtils.AddGenericIfNeeded(originalMethod, mockedMethod)
        let substs = ArrayList<TypeSubst>(classGenericSubsts)
        let originalBody = originalMethod.funcBody.getOrThrow()
        MockUtils.PrependFuncGenericSubst(originalBody.generic, mockedMethodBody.generic, substs)
        let funcTy = mockUtils.GetInstantiatedTy(MockTypeOf(originalMethod), substs)
        let retTy = (funcTy as FuncTy).getOrThrow().retTy
        mockedMethodBody.parentClassLike = mockedDecl
        mockedMethodBody.funcDecl = mockedMethod
        mockedMethodBody.SetTy(funcTy)
        mockedMethodBody.retType = MockUtils.CreateType(retTy)

        let mockedMethodParams = ArrayList<FuncParam>()
        for (param in originalBody.paramLists[0].params) {
            let funcParam = CreateFuncParam(param.identifier.Val(), None, None,
                Some(mockUtils.GetInstantiatedTy(MockTypeOf(param), substs)))
            funcParam.outerDecl = mockedMethod
            funcParam.curFile = mockedDecl.curFile
            mockedMethodParams.add(funcParam)
        }
        mockedMethodBody.paramLists.add(CreateFuncParamList(mockedMethodParams, None))

        mockedMethod.SetTy(funcTy)
        mockedMethod.linkage = Linkage.EXTERNAL
        mockedMethod.EnableAttr(Attribute.OVERRIDE)
        mockedMethod.DisableAttr(Attribute.ABSTRACT)
        mockedMethod.EnableAttr(Attribute.IN_CLASSLIKE)
        mockedMethod.EnableAttr(Attribute.OPEN)
        mockedMethod.mangledName = mockUtils.Mangle(mockedMethod)
        return mockedMethod
    }

    // C++: Sema/Test/MockManager.cpp:1102-1116.
    private func CreateStaticMethodStub(originalMethod: FuncDecl, mockedDecl: ClassDecl,
        classGenericSubsts: ArrayList<TypeSubst>): FuncDecl {
        let mockedMethod = CreateMockedMethodWithoutBody(originalMethod, mockedDecl, classGenericSubsts)
        let body = mockedMethod.funcBody.getOrThrow()
        let retTy = MockTypeOf(body.retType.getOrThrow())
        let nodes = ArrayList<Node>()
        nodes.add(CreateIllegalMockCallException(
            originalMethod.curFile.getOrThrow(), typeManager, importManager))
        let block = CreateBlock(nodes)
        block.SetTy(retTy)
        body.body = block
        return mockedMethod
    }

    // C++: Sema/Test/MockManager.cpp:1118-1156.
    private func CreateMockedMethod(originalMethod: FuncDecl, mockedDecl: ClassDecl,
        classGenericSubsts: ArrayList<TypeSubst>): Option<FuncDecl> {
        if (MockUtils.IsMockAccessorRequired(originalMethod)) {
            return None
        }
        let mockedMethod = CreateMockedMethodWithoutBody(originalMethod, mockedDecl, classGenericSubsts)
        let mockedMethodBody = mockedMethod.funcBody.getOrThrow()
        let retTy = MockTypeOf(mockedMethodBody.retType.getOrThrow())

        let thisRef = CreateRefExpr(SrcIdentifier("this"),
            Some(typeManager.GetClassThisTy(mockedDecl, MockTypeOf(mockedDecl).typeArgs.toArray())),
            DEFAULT_POSITION, ArrayList<Type>())
        thisRef.ref.target = mockedDecl

        let matchCasesForOnCallReturnedValue = ArrayList<MatchCase>()
        for (constructor in library.onCallEnumDecl.getOrThrow().constructors) {
            if (let Some(matchCase) <-
                CreateOnCallResultMatchCase(originalMethod, Some(mockedMethod), constructor)) {
                matchCasesForOnCallReturnedValue.add(matchCase)
            }
        }

        let mockedMethodBodyNodes = ArrayList<Node>()
        mockedMethodBodyNodes.add(CreateReturnExpr(CreateMatchExpr(CreateOnCallInvocation(
            mockUtils.WrapCallArgsIntoArray(mockedMethod), mockUtils.WrapCallTypeArgsIntoArray(mockedMethod),
            originalMethod, Some(thisRef), GetHandlerRefFromClass(mockedDecl)),
            matchCasesForOnCallReturnedValue, retTy), Some(mockedMethodBody)))
        let block = CreateBlock(mockedMethodBodyNodes)
        block.SetTy(retTy)
        mockedMethodBody.body = block
        mockedMethod.linkage = Linkage.INTERNAL
        return Some(mockedMethod)
    }

    // C++: Sema/Test/MockManager.cpp:1204-1238.
    private func CreateMockedProp(originalProp: PropDecl, mockedDecl: ClassDecl,
        classGenericSubsts: ArrayList<TypeSubst>): Option<PropDecl> {
        if (MockUtils.IsMockAccessorRequired(originalProp)) {
            return None
        }
        let mockedProp = PropDecl()
        InitMockMember(mockedProp, originalProp, mockedDecl)
        let propTy = mockUtils.GetInstantiatedTy(MockTypeOf(originalProp), classGenericSubsts)
        mockedProp.SetTy(propTy)
        mockedProp.typeNode = MockUtils.CreateType(propTy)
        mockedProp.isVar = originalProp.isVar
        mockedProp.EnableAttr(Attribute.OVERRIDE)
        mockedProp.DisableAttr(Attribute.ABSTRACT)
        mockedProp.EnableAttr(Attribute.IN_CLASSLIKE)

        for (getter in originalProp.getters) {
            if (let Some(mockedGetter) <- CreateMockedMethod(getter, mockedDecl, classGenericSubsts)) {
                mockedGetter.propDecl = mockedProp
                mockedProp.getters.add(mockedGetter)
            }
        }
        for (setter in originalProp.setters) {
            if (let Some(mockedSetter) <- CreateMockedMethod(setter, mockedDecl, classGenericSubsts)) {
                mockedSetter.propDecl = mockedProp
                mockedProp.setters.add(mockedSetter)
            }
        }
        mockedProp.linkage = Linkage.INTERNAL
        return Some(mockedProp)
    }

    // C++: Sema/Test/MockManager.cpp:1240-1267.
    func AddMockedMemberIfNeeded(mockedDecl: ClassDecl, member: Decl,
        classGenericSubsts: ArrayList<TypeSubst>): Unit {
        if (member.TestAttr(Attribute.CONSTRUCTOR)) {
            return
        }
        let generated: Decl = match (member) {
            case fn: FuncDecl =>
                if (fn.TestAttr(Attribute.STATIC)) {
                    if (fn.funcBody.getOrThrow().hasImplementation) { return }
                    CreateStaticMethodStub(fn, mockedDecl, classGenericSubsts)
                } else {
                    CreateMockedMethod(fn, mockedDecl, classGenericSubsts) ?? return;
                }
            case propDecl: PropDecl =>
                if (propDecl.TestAttr(Attribute.STATIC)) { return }
                CreateMockedProp(propDecl, mockedDecl, classGenericSubsts) ?? return;
            case _ => return
        }
        mockedDecl.body.getOrThrow().decls.add(generated)
    }
}
