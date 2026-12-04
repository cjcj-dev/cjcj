package cjcj::sema.GenericInstantiation

import cjcj::ast.*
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

private class SubstitutionProbeTy <: Ty {
    var visits = 0

    init() { super(TypeKind.TYPE_UNIT) }

    public override func TypeArgCount(): Int64 {
        visits++
        return super.TypeArgCount()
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

@Test
class InstantiationMemoTest {
    @TestCase
    func packageWalkRepeatsLayoutOnlyAfterExtensionUseGrows(): Unit {
        let ci = CompilerInstance()
        ci.diag = DiagnosticEngine()
        let manager = GenericInstantiationManagerImpl(ci)
        let shared = LayoutProbeTy(TypeKind.TYPE_UNIT)
        let extension = ExtendDecl()
        extension.generic = Generic()
        let markUsed = LayoutProbeTy(TypeKind.TYPE_BOOLEAN, onRead: { =>
            ci.typeManager.RecordUsedGenericExtend(shared, extendDecl: extension)
        })
        let pkg = packageWithTypes([shared, shared, markUsed, shared, shared])

        manager.GenericInstantiatePackage(pkg)
        @Expect(markUsed.reads, 1)
        @Assert(ci.typeManager.GetTyUsedExtends(shared).size, 1)
        @Expect(shared.reads, 2)
        @Expect(ci.diag.getOrThrow().GetErrorCount(), 0u64)

        manager.GenericInstantiatePackage(packageWithTypes([shared, shared]))
        @Expect(shared.reads, 3)
    }

    @TestCase
    func cloneSubstitutionSharesNodeAndReferenceResultsWithinEachClone(): Unit {
        let ci = CompilerInstance()
        let manager = GenericInstantiationManagerImpl(ci)
        let pkg = packageWithTypes([])
        let probe = SubstitutionProbeTy()
        let param = GenericParamDecl()
        param.identifier = SrcIdentifier("T")
        let variable = ci.typeManager.GetGenericsTy(param)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let ref = RefExpr()
        ref.SetTy(probe)
        ref.matchedParentTy = probe
        ref.instTys.add(probe)
        ref.instTys.add(variable)
        let source = VarDecl()
        source.SetTy(variable)
        source.initializer = ref

        for (target in [integer, boolean]) {
            let mapping = TypeSubst()
            mapping.Put(variable, target)
            let before = probe.visits
            let copy = (manager.InstantiateGenericDecl(source, mapping, pkg) as VarDecl).getOrThrow()
            let copyRef = (copy.initializer.getOrThrow() as RefExpr).getOrThrow()
            @Expect(probe.visits - before, 1)
            @Expect(refEq(copy.GetTy().getOrThrow(), target))
            @Expect(refEq(copyRef.GetTy().getOrThrow(), probe))
            @Expect(refEq(copyRef.matchedParentTy.getOrThrow(), probe))
            @Assert(copyRef.instTys.size, 2)
            @Expect(refEq(copyRef.instTys[0], probe))
            @Expect(refEq(copyRef.instTys[1], target))
        }
        @Expect(refEq(ref.instTys[1], variable))
    }

    @TestCase
    func cloneNormalizesGenericFunctionTypesWithOrWithoutDefaultParamRemapping(): Unit {
        let ci = CompilerInstance()
        let tm = ci.typeManager
        let manager = GenericInstantiationManagerImpl(ci)
        let pkg = packageWithTypes([])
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
        // GetOriginalTy rebuilds the generic function and tuple with their default configuration.
        let normalized = tm.GetFunctionTy([tm.GetTupleTy([ownerTy, integer])], ownerTy)
        let expected = tm.GetInstantiatedTy(normalized, mapping)
        let withoutRemapping = manager.InstantiateGenericDecl(source, mapping, pkg).GetTy().getOrThrow()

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
        source.SetTy(tm.GetFunctionTy([tm.GetTupleTy([desugarTy, integer], isClosureTy: true)], desugarTy, cfg: cfg))
        let withRemapping = manager.InstantiateGenericDecl(source, mapping, pkg).GetTy().getOrThrow()

        @Assert(refEq(withRemapping, expected))
        @Expect(refEq(withoutRemapping, expected))
    }

    @TestCase
    func registrationsKeepPairMembershipAndFirstInsertionOrder(): Unit {
        let original = VarDecl()
        let alternate = VarDecl()
        let first = VarDecl()
        let second = VarDecl()
        PartialInstantiation.RegisterInstantiation(original, first)
        PartialInstantiation.RegisterInstantiation(original, second)
        PartialInstantiation.RegisterInstantiation(alternate, first)
        PartialInstantiation.RegisterInstantiation(original, first)
        let instances = PartialInstantiation.GetInstantiatedDecl(original)
        @Assert(instances.size, 2)
        @Expect(refEq(instances[0], first))
        @Expect(refEq(instances[1], second))
        @Expect(refEq(PartialInstantiation.GetGeneralDecl(first), alternate))
        @Expect(refEq(PartialInstantiation.GetInstantiatedDecl(alternate)[0], first))
    }

    @TestCase
    func packageCompactionKeepsConstDeclarationsInOrder(): Unit {
        let ci = CompilerInstance()
        ci.diag = DiagnosticEngine()
        let manager = GenericInstantiationManagerImpl(ci)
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
        manager.GenericInstantiatePackage(pkg)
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
    func partialInstantiationSkipsLocalVarAndFuncParamGlobalRegistrations(): Unit {
        PartialInstantiation.ResetGlobalMap()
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

        let _ = PartialInstantiation.Instantiate(owner)
        @Expect(PartialInstantiation.GetInstantiatedDecl(owner).size, 1)
        @Expect(PartialInstantiation.GetInstantiatedDecl(field).size, 1)
        @Expect(PartialInstantiation.GetInstantiatedDecl(method).size, 1)
        @Expect(PartialInstantiation.GetInstantiatedDecl(memberParam).size, 1)
        @Expect(PartialInstantiation.GetInstantiatedDecl(param).isEmpty())
        @Expect(PartialInstantiation.GetInstantiatedDecl(localVar).isEmpty())
    }
}
