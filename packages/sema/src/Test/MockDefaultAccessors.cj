package cjcj::sema.Test

import std.collection.*
import cjcj::ast.*
import cjcj::sema.{GenerateTypeMapping, TypeSubst}
import cjcj::mangle.ManglerContext
import cjcj::utils.CJC_ASSERT

extend MockSupportManager {
    // C++: Sema/Test/MockSupportManager.cpp:1769-1817.
    private func CloneFuncDecl(fromDecl: FuncDecl, toDecl: FuncDecl,
        curFile!: Option<File> = None, fullPackageName!: String = ""): ArrayList<Ty> {
        CopyBasicInfo(fromDecl, toDecl)
        toDecl.CloneAttrs(fromDecl)
        toDecl.linkage = fromDecl.linkage
        toDecl.fullPackageName = fromDecl.fullPackageName
        toDecl.identifier = SrcIdentifier(fromDecl.identifier.Val(), fromDecl.identifier.Begin(),
            fromDecl.identifier.End(), fromDecl.identifier.IsRaw())
        toDecl.outerDecl = fromDecl.outerDecl
        if (let Some(file) <- curFile) {
            toDecl.curFile = file
        }
        if (!fullPackageName.isEmpty()) {
            toDecl.fullPackageName = fullPackageName
        }

        let toBody = FuncBody()
        toDecl.funcBody = toBody
        let genericTys = mockUtils.AddGenericIfNeeded(fromDecl, toDecl)
        let typeSubsts = GenerateTypeMapping(fromDecl, genericTys)
        let signature = (typeManager.GetInstantiatedTy(MockTypeOf(fromDecl), typeSubsts) as FuncTy).getOrThrow()
        toDecl.SetTy(signature)
        let fromBody = fromDecl.funcBody.getOrThrow()
        toBody.SetTy(signature)
        toBody.retType = MockUtils.CreateType(signature.retTy)
        toBody.funcDecl = toDecl

        let paramList = FuncParamList()
        CopyBasicInfo(fromBody.paramLists[0], paramList)
        for (param in fromBody.paramLists[0].params) {
            let clonedParam = FuncParam()
            CopyBasicInfo(param, clonedParam)
            clonedParam.CloneAttrs(param)
            let paramTy = typeManager.GetInstantiatedTy(MockTypeOf(param), typeSubsts)
            clonedParam.SetTy(paramTy)
            clonedParam.typeNode = MockUtils.CreateType(paramTy)
            clonedParam.outerDecl = toDecl
            clonedParam.identifier = SrcIdentifier(param.identifier.Val(), param.identifier.Begin(),
                param.identifier.End(), param.identifier.IsRaw())
            clonedParam.curFile = toDecl.curFile
            clonedParam.fullPackageName = toDecl.fullPackageName
            paramList.params.add(clonedParam)
        }
        toBody.paramLists.add(paramList)
        return genericTys
    }

    private func FindDefaultAccessor(original: FuncDecl): Option<FuncDecl> {
        if (!original.TestAttr(Attribute.DEFAULT)) { return None }
        let owner = original.outerDecl.flatMap({ decl => decl as InterfaceDecl }) ?? return None
        let file = owner.curFile ?? return None
        let accessors = mockUtils.FindGlobalDecl<InterfaceDecl>(file,
            owner.identifier.Val() + MockUtils.defaultAccessorSuffix) ?? return None
        return mockUtils.FindMemberDecl<FuncDecl>(accessors,
            mockUtils.Mangle(original) + MockUtils.defaultAccessorSuffix)
    }

    private func FindDefaultAccessorImplementation(baseTy: Ty, accessor: FuncDecl): Option<FuncDecl> {
        if (let Some(extension) <- typeManager.GetExtendDeclByMember(accessor, baseTy)) {
            return mockUtils.FindMemberDecl<FuncDecl>(extension, accessor.identifier.Val())
        }
        let owner = Ty.GetDeclOfTy(baseTy) ?? return None
        return mockUtils.FindMemberDecl<FuncDecl>(owner, accessor.identifier.Val())
    }

    // A call and a reference to a default method use the same instantiated accessor.
    // Static calls through a generic receiver keep the interface accessor.
    private func DefaultAccessorReference(source: NameReferenceExpr, original: FuncDecl,
        outerTy: Option<Ty>): Option<(NameReferenceExpr, FuncDecl)> {
        let accessor = FindDefaultAccessor(original) ?? return None
        let receiver: Option<Expr> = match (source) {
            case member: MemberAccess => Some(member.baseExpr ?? return None)
            case _: RefExpr => None
            case _ => return None
        }
        let baseTy = match (receiver) {
            case Some(base) => base.GetTy() ?? return None
            case None => outerTy ?? return None
        }
        let target = if (original.TestAttr(Attribute.STATIC)) {
            if (source is MemberAccess && baseTy is GenericsTy) {
                accessor
            } else {
                FindDefaultAccessorImplementation(baseTy, accessor) ?? return None
            }
        } else {
            if (!IsClassLikeOrGeneric(baseTy)) { return None }
            accessor
        }
        let replacement: NameReferenceExpr = if (let Some(base) <- receiver) {
            let clone = (ASTCloner.Clone(base) as Expr) ?? return None
            CreateMemberAccess(clone, target)
        } else {
            CreateRefExpr(target)
        }
        CopyBasicInfo(source, replacement)
        replacement.EnableAttr(Attribute.GENERATED_TO_MOCK)
        let mapping = if (let Some(types) <- source.GetInstantiationTypesOrNone()) {
            if (!types.isEmpty()) { replacement.instTys.add(all: types) }
            GenerateTypeMapping(target, types)
        } else {
            TypeSubst()
        }
        let ty = target.GetTy() ?? return None
        replacement.SetTy(typeManager.GetInstantiatedTy(ty, mapping))
        return (replacement, target)
    }

    private func ReplaceInterfaceDefaultFuncInCall(node: Node, outerTy: Option<Ty>): Unit {
        let source = (node as Expr) ?? return;
        let call = (ExtractLastDesugaredExpr(source) as CallExpr) ?? return;
        if (call.TestAttr(Attribute.GENERATED_TO_MOCK)) { return }
        let original = call.resolvedFunction ?? return;
        let base = call.baseFunc.flatMap({ expr => expr as NameReferenceExpr }) ?? return;
        let (replacement, target) = DefaultAccessorReference(base, original, outerTy) ?? return;
        let clone = (ASTCloner.Clone(call) as CallExpr) ?? return;
        clone.baseFunc = replacement
        clone.resolvedFunction = target
        call.desugarExpr = clone
    }

    public func ReplaceInterfaceDefaultFunc(
        originalExpr: Expr, outerTy: Option<Ty>, isInMockAnnotatedLambda: Bool): Unit {
        let expr = (ExtractLastDesugaredExpr(originalExpr) as NameReferenceExpr) ?? return;
        if (expr.TestAttr(Attribute.GENERATED_TO_MOCK)) { return }
        if (let Some(call) <- expr.callOrPattern) {
            if (!isInMockAnnotatedLambda) { ReplaceInterfaceDefaultFuncInCall(call, outerTy) }
            return
        }
        let original = expr.GetTarget().flatMap({ decl => decl as FuncDecl }) ?? return;
        if (let None <- original.outerDecl) { return }
        CJC_ASSERT(!isInMockAnnotatedLambda)
        if (let Some((replacement, _)) <- DefaultAccessorReference(expr, original, outerTy)) {
            expr.desugarExpr = replacement
        }
    }

    // C++: Sema/Test/MockSupportManager.cpp:1818-1867.
    func PrepareInterfaceDecl(interfaceDecl: InterfaceDecl): Unit {
        if (interfaceDecl.TestAttr(Attribute.GENERIC)) {
            return
        }

        let funcDeclsWithDefault = ArrayList<FuncDecl>()
        for (decl in interfaceDecl.GetMemberDecls()) {
            if (let Some(funcDecl) <- (decl as FuncDecl)) {
                if (funcDecl.TestAttr(Attribute.DEFAULT)) {
                    funcDeclsWithDefault.add(funcDecl)
                }
            }
        }

        if (funcDeclsWithDefault.isEmpty()) {
            return
        }

        let accessorInterface = InterfaceDecl()
        CopyBasicInfo(interfaceDecl, accessorInterface)
        accessorInterface.CloneAttrs(interfaceDecl)
        accessorInterface.identifier.SetValue(
            interfaceDecl.identifier.Val() + MockUtils.defaultAccessorSuffix)
        accessorInterface.SetTy(typeManager.GetInterfaceTy(accessorInterface, []))
        accessorInterface.fullPackageName = interfaceDecl.fullPackageName
        accessorInterface.linkage = interfaceDecl.linkage

        let body = InterfaceBody()
        accessorInterface.body = body
        CopyBasicInfo(interfaceDecl.body.getOrThrow(), body)

        for (funcDecl in funcDeclsWithDefault) {
            let accessorDecl = FuncDecl()
            let _ = CloneFuncDecl(funcDecl, accessorDecl)
            accessorDecl.outerDecl = accessorInterface
            accessorDecl.funcBody.getOrThrow().parentClassLike = accessorInterface
            accessorDecl.identifier.SetValue(
                mockUtils.Mangle(funcDecl) + MockUtils.defaultAccessorSuffix)

            CJC_ASSERT(accessorDecl.TestAttr(Attribute.DEFAULT))
            accessorDecl.DisableAttr(Attribute.DEFAULT)
            accessorDecl.EnableAttr(Attribute.ABSTRACT)

            mockUtils.AttachGeneratedDecl(accessorDecl)
        }

        interfaceDecl.EnableAttr(Attribute.MOCK_SUPPORTED)
        interfaceDecl.inheritedTypes.add(MockUtils.CreateType(MockTypeOf(accessorInterface)))
        mockUtils.AttachGeneratedDecl(accessorInterface)
    }

    // C++: Sema/Test/MockSupportManager.cpp:1869-1972.
    public func PrepareClassLikeWithDefaults(classLikeDecl: ClassLikeDecl, interfaceDecl: InterfaceDecl,
        originalExtendDecl: Option<ExtendDecl>): Unit {
        let accessorInterfaceDecl = mockUtils.FindGlobalDecl<InterfaceDecl>(
            interfaceDecl.curFile.getOrThrow(),
            interfaceDecl.identifier.Val() + MockUtils.defaultAccessorSuffix) ?? return;
        if (classLikeDecl.TestAttr(Attribute.GENERIC)) {
            return
        }

        if (let Some(extendDecl) <- originalExtendDecl) {
            extendDecl.inheritedTypes.add(MockUtils.CreateType(MockTypeOf(accessorInterfaceDecl)))
            let pkgName = ManglerContext.ReduceUnitTestPackageName(extendDecl.fullPackageName)
            let manglerCtx = mockUtils.mangler.manglerCtxTable[pkgName]
            manglerCtx.SaveExtend2CurFile(extendDecl.curFile.getOrThrow(), extendDecl)
        }

        let outerDecl: Decl = if (let Some(extendDecl) <- originalExtendDecl) {
            extendDecl
        } else {
            classLikeDecl
        }
        let accessors = accessorInterfaceDecl.GetMemberDecls().iterator()
        for (original in interfaceDecl.GetMemberDeclPtrs()) {
            let originalFunc = (original as FuncDecl) ?? continue
            if (!originalFunc.TestAttr(Attribute.DEFAULT)) { continue }
            let accessor = accessors.next() ?? break
            let accessorDecl = (accessor as FuncDecl).getOrThrow()
            CJC_ASSERT(accessorDecl.identifier.Val() ==
                mockUtils.Mangle(originalFunc) + MockUtils.defaultAccessorSuffix)
            let accessorImplDecl = FuncDecl()
            let implTypeParamsTy = CloneFuncDecl(accessorDecl, accessorImplDecl,
                curFile: outerDecl.curFile, fullPackageName: outerDecl.fullPackageName)
            accessorImplDecl.identifier = accessorDecl.identifier
            accessorImplDecl.outerDecl = outerDecl
            if (accessorDecl.TestAttr(Attribute.STATIC)) {
                accessorImplDecl.EnableAttr(Attribute.REDEF)
            } else {
                CJC_ASSERT(accessorImplDecl.TestAttr(Attribute.ABSTRACT))
            }
            accessorImplDecl.DisableAttr(Attribute.ABSTRACT)
            accessorImplDecl.EnableAttr(Attribute.GENERATED_TO_MOCK)

            let implBody = accessorImplDecl.funcBody.getOrThrow()
            let args = ArrayList<FuncArg>()
            for (param in implBody.paramLists[0].params) {
                args.add(CreateFuncArg(CreateRefExpr(param)))
            }
            let receiver = if (accessorDecl.TestAttr(Attribute.STATIC)) {
                CreateRefExpr(classLikeDecl)
            } else {
                CreateThisRefForMockSupport(classLikeDecl)
            }
            let nameRefExpr: NameReferenceExpr = if (classLikeDecl == interfaceDecl) {
                CreateRefExpr(originalFunc)
            } else {
                CreateMemberAccess(receiver, originalFunc)
            }
            nameRefExpr.SetTy(typeManager.GetInstantiatedTy(MockTypeOf(originalFunc),
                GenerateTypeMapping(originalFunc, implTypeParamsTy)))
            nameRefExpr.instTys.add(all: implTypeParamsTy)
            nameRefExpr.EnableAttr(Attribute.GENERATED_TO_MOCK)
            let retTy = MockTypeOf(implBody.retType.getOrThrow())
            let callExpr = CreateCallExpr(nameRefExpr, args, Some(originalFunc),
                Some(retTy), CallKind.CALL_DECLARED_FUNCTION)
            callExpr.EnableAttr(Attribute.GENERATED_TO_MOCK)
            let body = Block()
            body.SetTy(retTy)
            body.body.add(CreateReturnExpr(callExpr))
            implBody.body = body
            PrepareStaticDecl(accessorImplDecl)
            mockUtils.AttachGeneratedDecl(accessorImplDecl)
        }
        CJC_ASSERT(accessors.next().isNone())
    }
}
