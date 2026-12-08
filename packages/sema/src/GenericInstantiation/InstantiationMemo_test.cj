package cjcj::sema.GenericInstantiation

import cjcj::ast.*
import cjcj::mangle.BaseMangler
import cjcj::sema.Desugar.DesugarAfterInstantiation
import cjcj::basic.DiagnosticEngine
import cjcj::sema.*
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private class LayoutProbeTy <: Ty {
    var reads = 0
    private let onRead: () -> Unit

    init(kind: TypeKind, onRead!: () -> Unit = { => () }) {
        super(kind)
        this.onRead = onRead
    }

    public override prop typeArgs: ArrayList<Ty> {
        get() {
            reads++
            onRead()
            return super.typeArgs
        }
    }
}

private func packageWithTypes(types: Array<Ty>): Package {
    let pkg = Package()
    let file = File()
    pkg.files.add(file)
    file.curPackage = pkg
    for (ty in types) {
        let decl = VarDecl()
        decl.SetTy(ty)
        file.decls.add(decl)
    }
    return pkg
}

// Make each concrete use visible through an ordinary source reference.
private func collectUses(tm: TypeManager, fn: FuncDecl, args: Array<Ty>): MonoCatalog {
    let pkg = packageWithTypes([])
    let file = pkg.files[0]
    file.decls.add(fn)
    fn.curFile = file
    fn.isConst = true
    fn.EnableAttr(Attribute.GENERIC)
    fn.EnableAttr(Attribute.NO_MANGLE)
    for (arg in args) {
        let use = VarDecl()
        let ref = CreateRefExpr(fn)
        ref.instTys.add(arg)
        ref.SetTy(tm.GetFunctionTy([], arg))
        use.initializer = ref
        file.decls.add(use)
    }
    return CollectPackageMonoItems(pkg, tm, BaseMangler())
}

@Test
class InstantiationMemoTest {
    @TestCase
    func packageWalkDeduplicatesLayoutsAndPreservesExtensionUses(): Unit {
        let ci = CompilerInstance()
        ci.diag = DiagnosticEngine()
        let shared = LayoutProbeTy(TypeKind.TYPE_UNIT)
        let extension = ExtendDecl()
        extension.generic = Generic()
        let markUsed = LayoutProbeTy(TypeKind.TYPE_BOOLEAN, onRead: { =>
            ci.typeManager.RecordUsedGenericExtend(shared, extendDecl: extension)
        })
        let pkg = packageWithTypes([shared, shared, markUsed, shared, shared])

        CollectPackageMonoItems(pkg, ci.typeManager, BaseMangler())
        @Expect(markUsed.reads, 1)
        @Assert(ci.typeManager.GetTyUsedExtends(shared).size, 1)
        @Expect(shared.reads, 1)
        @Expect(ci.diag.getOrThrow().GetErrorCount(), 0u64)

        CollectPackageMonoItems(packageWithTypes([shared, shared]), ci.typeManager, BaseMangler())
        @Expect(shared.reads, 2)
    }

    @TestCase
    func substitutionsOfOneTemplateKeepTheirOwnSignaturesAndBindings(): Unit {
        let tm = TypeManager()
        let param = GenericParamDecl()
        let t = tm.GetGenericsTy(param)
        param.SetTy(t)
        let fn = FuncDecl()
        fn.identifier = SrcIdentifier("identity")
        let body = FuncBody()
        let generic = Generic()
        generic.typeParameters.add(param)
        body.generic = generic
        fn.funcBody = body
        let signature = tm.GetFunctionTy([t], t)
        fn.SetTy(signature)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let catalog = collectUses(tm, fn, [integer, integer, boolean])
        @Assert(catalog.funcItems.size, 2)
        for (ty in [integer, boolean]) {
            let item = catalog.FindFunc(fn, TypeSubst([(t, ty)])).getOrThrow()
            @Expect(refEq(item.instTy, tm.GetFunctionTy([ty], ty)))
            @Expect(refEq(item.genericDecl.GetTy().getOrThrow(), signature))
        }
    }

    @TestCase
    func closedSignatureWithGenericSetMembersUsesConcreteBindings(): Unit {
        let tm = TypeManager()
        let param = GenericParamDecl()
        let t = tm.GetGenericsTy(param)
        param.SetTy(t)
        let fn = FuncDecl()
        fn.identifier = SrcIdentifier("choose")
        let body = FuncBody()
        let generic = Generic()
        generic.typeParameters.add(param)
        body.generic = generic
        fn.funcBody = body
        let boolean = TypeManager.GetBoolTy()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let signature = tm.GetFunctionTy([], tm.GetTupleTy([tm.GetUnionTy([t, boolean])]))
        fn.SetTy(signature)
        @Assert(!signature.HasGeneric())
        let item = collectUses(tm, fn, [integer]).funcItems[0]
        let expected = tm.GetFunctionTy([], tm.GetTupleTy([tm.GetUnionTy([integer, boolean])]))
        @Expect(refEq(item.instTy, expected))
        @Expect(refEq(fn.GetTy().getOrThrow(), signature))
    }

    @TestCase
    func specializationNormalizesGenericFunctionAndTupleTypesForDefaultHelper(): Unit {
        let ci = CompilerInstance()
        let tm = ci.typeManager
        let ownerParam = GenericParamDecl()
        ownerParam.identifier = SrcIdentifier("T")
        let ownerTy = tm.GetGenericsTy(ownerParam)
        ownerParam.SetTy(ownerTy)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let mapping = TypeSubst([(ownerTy, integer)])
        let cfg = FuncTyConfig()
        cfg.isClosureTy = true
        cfg.noCast = true

        let param = FuncParam()
        let params = FuncParamList()
        params.params.add(param)
        let body = FuncBody()
        let ownerGeneric = Generic()
        ownerGeneric.typeParameters.add(ownerParam)
        body.generic = ownerGeneric
        body.paramLists.add(params)
        let source = FuncDecl()
        source.funcBody = body
        source.SetTy(tm.GetFunctionTy([tm.GetTupleTy([ownerTy, integer], isClosureTy: true)], ownerTy, cfg: cfg))
        // Specialization rebuilds the function and tuple with their ordinary calling convention.
        let normalized = tm.GetFunctionTy([tm.GetTupleTy([ownerTy, integer])], ownerTy)
        let expected = tm.GetInstantiatedTy(normalized, mapping)
        let withoutRemapping = collectUses(tm, source, [integer]).FindFunc(source, mapping).getOrThrow().instTy

        let desugarParam = GenericParamDecl()
        desugarParam.identifier = SrcIdentifier("DefaultT")
        let desugarTy = tm.GetGenericsTy(desugarParam)
        desugarParam.SetTy(desugarTy)
        let desugarGeneric = Generic()
        desugarGeneric.typeParameters.add(desugarParam)
        let desugarBody = FuncBody()
        desugarBody.generic = desugarGeneric
        let desugarDecl = FuncDecl()
        desugarDecl.funcBody = desugarBody
        param.desugarDecl = desugarDecl
        desugarDecl.SetTy(tm.GetFunctionTy([tm.GetTupleTy([desugarTy, integer], isClosureTy: true)], desugarTy, cfg: cfg))
        desugarDecl.EnableAttr(Attribute.NO_MANGLE)
        let catalog = collectUses(tm, source, [integer])
        let host = catalog.FindFunc(source, mapping).getOrThrow()
        let withRemapping = catalog.DefaultHelper(host, desugarDecl).getOrThrow().instTy

        @Assert(refEq(withRemapping, expected))
        @Expect(refEq(withoutRemapping, expected))
    }

    @TestCase
    func registrationsKeepPairMembershipAndFirstInsertionOrder(): Unit {
        let catalog = MonoCatalog()
        let tm = TypeManager()
        let t = tm.GetGenericsTy(GenericParamDecl())
        let a = FuncDecl()
        let b = FuncDecl()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let first = MonoItem(a, TypeSubst([(t, integer)]), "first", integer, None)
        let second = MonoItem(a, TypeSubst([(t, boolean)]), "second", boolean, None)
        let alternate = MonoItem(b, first.subst, "first", integer, None)
        for (item in [first, second, alternate, first]) { catalog.Add(item) }
        let instances = catalog.FindByGenericDecl(a)
        @Assert(instances.size, 2)
        @Expect(refEq(instances[0], first))
        @Expect(refEq(instances[1], second))
        @Expect(refEq(catalog.aliasMap.get(MonoKey(b, first.subst)).getOrThrow(), first))
        @Expect(refEq(catalog.FindByGenericDecl(b)[0], alternate))
    }

    @TestCase
    func packageCompactionKeepsConstDeclarationsInOrder(): Unit {
        let ci = CompilerInstance()
        ci.diag = DiagnosticEngine()
        let pkg = packageWithTypes([])
        let first = FuncDecl()
        let last = FuncDecl()
        let discarded = FuncDecl()
        for (decl in [first, last]) {
            decl.isConst = true
            decl.SetTy(ci.typeManager.GetFunctionTy([], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)))
        }
        discarded.EnableAttr(Attribute.SRC_IMPORTED)
        for (decl in [discarded, first, discarded, last, discarded]) {
            pkg.srcImportedNonGenericDecls.add(decl)
            pkg.inlineFuncDecls.add(decl)
        }
        CollectPackageMonoItems(pkg, ci.typeManager, BaseMangler())
        DesugarAfterInstantiation(ci.typeManager, ArrayList<PackageDecl>(), pkg, implicitUsedDecls: ArrayList<Decl>())
        @Assert(pkg.srcImportedNonGenericDecls.size, 2)
        @Assert(pkg.inlineFuncDecls.size, 2)
        @Expect(refEq(pkg.srcImportedNonGenericDecls[0], first))
        @Expect(refEq(pkg.srcImportedNonGenericDecls[1], last))
        @Expect(refEq(pkg.inlineFuncDecls[0], first))
        @Expect(refEq(pkg.inlineFuncDecls[1], last))
        @Expect(!discarded.TestAttr(Attribute.SRC_IMPORTED))
    }

    @TestCase
    func usedExtendIndexRetainsStructuralMatchesAcrossPublication(): Unit {
        let tm = TypeManager()
        let worker = tm.ForkForBody(1u64)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let canonical = tm.GetArrayTy(integer, 1u64)
        let raw = ArrayTy(integer, 1u64)
        let first = ExtendDecl()
        let second = ExtendDecl()
        first.generic = Generic()
        second.generic = Generic()

        @Expect(worker.GetTyUsedExtends(canonical).isEmpty())
        worker.RecordUsedGenericExtend(raw, extendDecl: first)
        @Expect(refEq(worker.GetTyUsedExtends(canonical)[0], first))
        worker.RecordUsedGenericExtend(canonical, extendDecl: second)
        let publish = worker.TakeBodyUsage()
        @Expect(worker.GetTyUsedExtends(canonical).isEmpty())

        publish(tm)
        let extensions = tm.GetTyUsedExtends(canonical)
        @Assert(extensions.size, 2)
        @Expect(refEq(extensions[0], first))
        @Expect(refEq(extensions[1], second))
        tm.ClearRecordUsedExtends()
        @Expect(tm.GetTyUsedExtends(canonical).isEmpty())
    }

    @TestCase
    func catalogIndexesOnlySpecializedDeclarations(): Unit {
        let owner = ClassDecl()
        let field = VarDecl()
        field.outerDecl = owner
        field.EnableAttr(Attribute.IN_CLASSLIKE)
        let memberParam = FuncParam()
        memberParam.isMemberParam = true
        memberParam.outerDecl = owner
        let param = FuncParam()
        let localVar = VarDecl()
        let bodyBlock = Block()
        bodyBlock.body.add(localVar)
        let params = FuncParamList()
        params.params.add(memberParam)
        params.params.add(param)
        let funcBody = FuncBody()
        funcBody.paramLists.add(params)
        funcBody.body = bodyBlock
        let method = FuncDecl()
        method.outerDecl = owner
        method.isConst = true
        method.funcBody = funcBody
        let classBody = ClassBody()
        classBody.decls.add(field)
        classBody.decls.add(method)
        owner.body = classBody

        let tm = TypeManager()
        let formal = GenericParamDecl()
        let t = tm.GetGenericsTy(formal)
        formal.SetTy(t)
        let generic = Generic()
        generic.typeParameters.add(formal)
        funcBody.generic = generic
        method.SetTy(tm.GetFunctionTy([], t))
        // Reach the method as a generic function of a non-generic owner.
        let catalog = collectUses(tm, method, [TypeManager.GetBoolTy()])
        @Assert(catalog.FindByGenericDecl(method).size, 1)
        for (decl in [field, memberParam, param, localVar]) {
            @Expect(catalog.FindByGenericDecl(decl).isEmpty())
        }
    }

    @TestCase
    func specializationPreservesNestedCFuncAndVariadicFlags(): Unit {
        let ci = CompilerInstance()
        let tm = ci.typeManager
        let paramDecl = GenericParamDecl()
        paramDecl.identifier = SrcIdentifier("T")
        let t = tm.GetGenericsTy(paramDecl)
        paramDecl.SetTy(t)
        let int32Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT32)
        let ptrT = tm.GetPointerTy(t)
        let ptrInt32 = tm.GetPointerTy(int32Ty)

        let cCfg = FuncTyConfig()
        cCfg.isC = true
        cCfg.hasVariableLenArg = true
        let openCFunc = tm.GetFunctionTy([ptrT], int32Ty, cfg: cCfg)

        let generic = Generic()
        generic.typeParameters.add(paramDecl)
        let body = FuncBody()
        body.generic = generic
        let apply = FuncDecl()
        apply.funcBody = body
        apply.SetTy(tm.GetFunctionTy([openCFunc, ptrT], int32Ty))

        let mapping = TypeSubst([(t, int32Ty)])
        let instTy = collectUses(tm, apply, [int32Ty]).FindFunc(apply, mapping).getOrThrow().instTy
        let instFn = (instTy as FuncTy).getOrThrow()
        @Assert(instFn.paramTys.size, 2)
        let nestedFn = (instFn.paramTys[0] as FuncTy).getOrThrow()
        @Expect(nestedFn.isC)
        @Expect(nestedFn.hasVariableLenArg)
        @Expect(refEq(nestedFn.paramTys[0], ptrInt32))
    }
}
