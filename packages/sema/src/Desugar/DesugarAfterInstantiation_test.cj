package cjcj::sema.Desugar

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::sema.*

// One instance of every class the kind-ordinal dispatch has to tell apart, plus plain nodes
// that satisfy none of the casts it replaced.
private func sampleNodes(): ArrayList<Node> {
    let out = ArrayList<Node>()
    out.add(VarDecl())
    out.add(PropDecl())
    out.add(FuncParam())
    out.add(ThisParam())
    out.add(MacroExpandParam())
    out.add(VarWithPatternDecl())
    out.add(FuncDecl())
    out.add(MacroExpandDecl())
    out.add(RefType())
    out.add(QualifiedType())
    out.add(PrimitiveType())
    out.add(RefExpr())
    out.add(MemberAccess())
    out.add(CallExpr())
    out.add(ArrayExpr())
    out.add(MacroExpandExpr())
    out.add(ExclaveExpr())
    out.add(Block())
    out.add(FuncBody())
    out.add(File())
    out.add(LitConstExpr(LitConstKind.INTEGER, "1"))
    return out
}

// Reference behaviour: the class casts each kind-ordinal test replaced.
private func castIsVarDecl(node: Node): Bool { return (node as VarDecl).isSome() }

private func castIsType(node: Node): Bool { return (node as Type).isSome() }

private func castIsDecl(node: Node): Bool { return (node as Decl).isSome() }

private func intLiteral(text: String): LitConstExpr {
    let literal = LitConstExpr(LitConstKind.INTEGER, text)
    literal.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64))
    return literal
}

private func importedFunc(): FuncDecl {
    let funcDecl = FuncDecl()
    funcDecl.EnableAttr(Attribute.IMPORTED)
    return funcDecl
}

private func referenceTo(decl: Decl): RefExpr {
    let reference = RefExpr()
    reference.SetTarget(Some(decl))
    return reference
}

// A package with one file holding one function whose block the tests fill in.
private class PackageFixture {
    let pkg = Package("desugar.after.instantiation")
    let file = File()
    let hostFn = FuncDecl()
    let block = Block()

    init() {
        file.fileName = "host.cj"
        file.curPackage = pkg
        hostFn.curFile = file
        let body = FuncBody()
        body.body = block
        hostFn.funcBody = body
        file.decls.add(hostFn)
        pkg.files.add(file)
    }

    func run(exportForTest: Bool, implicitUsedDecls: Option<ArrayList<Decl>>): Unit {
        DesugarAfterInstantiation(TypeManager(), ArrayList<PackageDecl>(), pkg, exportForTest: exportForTest,
            implicitUsedDecls: implicitUsedDecls)
    }
}

@Test
class DesugarAfterInstantiationTest {
    @TestCase
    func varDeclKindsAgreeWithTheCast(): Unit {
        for (node in sampleNodes()) {
            @Expect(IsVarDeclKindIndex(node.astKindIndex), castIsVarDecl(node))
        }
    }

    @TestCase
    func typeKindsAgreeWithTheCast(): Unit {
        for (node in sampleNodes()) {
            @Expect(IsTypeKindIndex(node.astKindIndex), castIsType(node))
        }
    }

    @TestCase
    func declGateAgreesWithTheCast(): Unit {
        for (node in sampleNodes()) {
            @Expect(node.IsDecl(), castIsDecl(node))
        }
    }

    @TestCase
    func referenceEdgesIncludeTargetsOutsideTheStructuralWalk(): Unit {
        let fx = PackageFixture()
        let refs: Array<Node> = [RefType(), QualifiedType(), RefExpr(), MemberAccess(), MacroExpandExpr()]
        let imported = ArrayList<Decl>()
        let extra = importedFunc()
        for (node in refs) {
            let target = importedFunc()
            node.SetTarget(target)
            fx.block.body.add(node)
            imported.add(target)
        }
        let macroDecl = MacroExpandDecl()
        macroDecl.SetTarget(extra)
        fx.block.body.add(macroDecl)
        fx.run(false, Some(ArrayList<Decl>()))
        for (target in imported) { @Expect(target.isUsedImports) }
        @Expect(!extra.isUsedImports)
    }

    @TestCase
    func typeEdgesReachImportedAliasesAndNestedNominalDeclarations(): Unit {
        let fx = PackageFixture()
        let tm = TypeManager()
        let importedAlias = TypeAliasDecl()
        importedAlias.EnableAttr(Attribute.IMPORTED)
        let importedType = StructDecl()
        importedType.EnableAttr(Attribute.IMPORTED)
        let writtenType = RefType()
        writtenType.aliasTy = tm.GetTypeAliasTy(importedAlias, [])
        let intTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let nominalTy = tm.GetStructTy(importedType, [])
        writtenType.SetTy(tm.GetFunctionTy([intTy], tm.GetTupleTy([intTy, nominalTy])))
        fx.block.body.add(writtenType)

        fx.run(false, Some(ArrayList<Decl>()))
        @Expect(importedAlias.isUsedImports)
        @Expect(importedType.isUsedImports)
    }

    @TestCase
    func referenceInstantiationTypesMarkImportedStructs(): Unit {
        let tm = TypeManager()
        let sizeTy = tm.GetFunctionTy([], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UINT_NATIVE))
        let references: Array<NameReferenceExpr> = [RefExpr(), MemberAccess()]
        for (reference in references) {
            let fx = PackageFixture()
            let sockAddr = StructDecl()
            sockAddr.identifier = SrcIdentifier("SockAddrIn")
            sockAddr.EnableAttr(Attribute.IMPORTED)
            reference.SetTy(sizeTy)
            reference.instantiationTypes.add(tm.GetStructTy(sockAddr, []))
            fx.block.body.add(reference)

            @Assert(!sockAddr.isUsedImports)
            fx.run(false, Some(ArrayList<Decl>()))
            @Expect(sockAddr.isUsedImports)
        }
    }

    @TestCase
    func marksOnlyInitializedVarDeclsDefaultUnderEveryPackageRoot(): Unit {
        let fx = PackageFixture()
        let localWithInit = VarDecl()
        localWithInit.initializer = intLiteral("1")
        let localBare = VarDecl()
        let instantiatedWithInit = VarDecl()
        instantiatedWithInit.initializer = intLiteral("2")
        let importedWithInit = VarDecl()
        importedWithInit.initializer = intLiteral("3")
        fx.block.body.add(localWithInit)
        fx.block.body.add(localBare)
        fx.pkg.genericInstantiatedDecls.add(instantiatedWithInit)
        fx.pkg.srcImportedNonGenericDecls.add(importedWithInit)

        fx.run(false, None)

        @Expect(localWithInit.TestAttr(Attribute.DEFAULT))
        @Expect(!localBare.TestAttr(Attribute.DEFAULT))
        @Expect(instantiatedWithInit.TestAttr(Attribute.DEFAULT))
        @Expect(importedWithInit.TestAttr(Attribute.DEFAULT))
        @Expect(!fx.hostFn.TestAttr(Attribute.FOR_TEST))
        // Without the implicit-used list the used-import pass does not run at all.
        @Expect(fx.pkg.srcImportedNonGenericDecls.size, 1)
    }

    @TestCase
    func exportForTestMarksForeignAndExtendMembersOnly(): Unit {
        let fx = PackageFixture()
        let localWithInit = VarDecl()
        localWithInit.initializer = intLiteral("1")
        fx.block.body.add(localWithInit)
        let foreignFn = FuncDecl()
        foreignFn.EnableAttr(Attribute.FOREIGN)
        let privateForeignFn = FuncDecl()
        privateForeignFn.EnableAttr(Attribute.FOREIGN)
        privateForeignFn.EnableAttr(Attribute.PRIVATE)
        let extendDecl = ExtendDecl()
        let extendMember = FuncDecl()
        extendMember.outerDecl = extendDecl
        let addedExtendDecl = ExtendDecl()
        addedExtendDecl.EnableAttr(Attribute.COMPILER_ADD)
        let addedExtendMember = FuncDecl()
        addedExtendMember.outerDecl = addedExtendDecl
        fx.file.decls.add(foreignFn)
        fx.file.decls.add(privateForeignFn)
        fx.file.decls.add(extendMember)
        fx.file.decls.add(addedExtendMember)

        fx.run(true, None)

        @Expect(localWithInit.TestAttr(Attribute.DEFAULT))
        @Expect(foreignFn.TestAttr(Attribute.FOR_TEST))
        @Expect(!privateForeignFn.TestAttr(Attribute.FOR_TEST))
        // An extend member exports its extend, not itself.
        @Expect(extendDecl.TestAttr(Attribute.FOR_TEST))
        @Expect(!extendMember.TestAttr(Attribute.FOR_TEST))
        @Expect(!addedExtendDecl.TestAttr(Attribute.FOR_TEST))
        @Expect(!fx.hostFn.TestAttr(Attribute.FOR_TEST))
    }

    @TestCase
    func plainRunLeavesForeignFunctionsUnexported(): Unit {
        let fx = PackageFixture()
        let foreignFn = FuncDecl()
        foreignFn.EnableAttr(Attribute.FOREIGN)
        fx.file.decls.add(foreignFn)

        fx.run(false, None)

        @Expect(!foreignFn.TestAttr(Attribute.FOR_TEST))
    }

    @TestCase
    func keepsOnlyReferencedSourceImportedDeclsInOrder(): Unit {
        let fx = PackageFixture()
        let firstUsed = importedFunc()
        let unused = importedFunc()
        let secondUsed = importedFunc()
        // Literals sharing one type come first so the references are reached after the type memo
        // has already answered for that type.
        fx.block.body.add(intLiteral("1"))
        fx.block.body.add(intLiteral("2"))
        fx.block.body.add(referenceTo(secondUsed))
        fx.block.body.add(intLiteral("3"))
        fx.block.body.add(referenceTo(firstUsed))
        fx.block.body.add(referenceTo(firstUsed))
        fx.pkg.srcImportedNonGenericDecls.add(firstUsed)
        fx.pkg.srcImportedNonGenericDecls.add(unused)
        fx.pkg.srcImportedNonGenericDecls.add(secondUsed)
        fx.pkg.inlineFuncDecls.add(unused)
        fx.pkg.inlineFuncDecls.add(secondUsed)

        fx.run(false, Some(ArrayList<Decl>()))

        @Expect(firstUsed.isUsedImports)
        @Expect(secondUsed.isUsedImports)
        @Expect(!unused.isUsedImports)
        @Expect(fx.pkg.srcImportedNonGenericDecls.size, 2)
        @Expect(refEq(fx.pkg.srcImportedNonGenericDecls[0], firstUsed))
        @Expect(refEq(fx.pkg.srcImportedNonGenericDecls[1], secondUsed))
        @Expect(fx.pkg.inlineFuncDecls.size, 1)
        @Expect(refEq(fx.pkg.inlineFuncDecls[0], secondUsed))
    }

    @TestCase
    func followsReferencesThroughImportedBodies(): Unit {
        let fx = PackageFixture()
        let outer = importedFunc()
        let inner = importedFunc()
        let innermost = importedFunc()
        let untouched = importedFunc()
        let innerBlock = Block()
        innerBlock.body.add(referenceTo(innermost))
        let innerBody = FuncBody()
        innerBody.body = innerBlock
        inner.funcBody = innerBody
        let outerBlock = Block()
        outerBlock.body.add(referenceTo(inner))
        // A cycle back to the function being walked must terminate.
        outerBlock.body.add(referenceTo(outer))
        let outerBody = FuncBody()
        outerBody.body = outerBlock
        outer.funcBody = outerBody
        fx.block.body.add(referenceTo(outer))

        fx.run(false, Some(ArrayList<Decl>()))

        @Expect(outer.isUsedImports)
        @Expect(inner.isUsedImports)
        @Expect(innermost.isUsedImports)
        @Expect(!untouched.isUsedImports)
    }

    @TestCase
    func marksImplicitDeclsOuterDeclsAndImportedGenerics(): Unit {
        let fx = PackageFixture()
        let implicitFn = importedFunc()
        let implicitOuter = importedFunc()
        implicitFn.outerDecl = implicitOuter
        let genericFn = importedFunc()
        let instantiated = FuncDecl()
        instantiated.EnableAttr(Attribute.GENERIC_INSTANTIATED)
        instantiated.genericDecl = genericFn
        fx.pkg.genericInstantiatedDecls.add(instantiated)
        let implicitDecls = ArrayList<Decl>()
        implicitDecls.add(implicitFn)

        fx.run(false, Some(implicitDecls))

        @Expect(implicitFn.isUsedImports)
        @Expect(implicitOuter.isUsedImports)
        @Expect(genericFn.isUsedImports)
        // The instantiation itself lives in this package and is never an import.
        @Expect(!instantiated.isUsedImports)
    }

    @TestCase
    func resolvedCalleeAndArrayInitFunctionAreMarked(): Unit {
        let fx = PackageFixture()
        let callee = importedFunc()
        let initFn = importedFunc()
        let call = CallExpr()
        call.resolvedFunction = callee
        let arrayExpr = ArrayExpr()
        arrayExpr.initFunc = initFn
        fx.block.body.add(call)
        fx.block.body.add(arrayExpr)

        fx.run(false, Some(ArrayList<Decl>()))

        @Expect(callee.isUsedImports)
        @Expect(initFn.isUsedImports)
    }

    @TestCase
    func emptyPackageIsLeftAlone(): Unit {
        let pkg = Package("desugar.after.instantiation.empty")
        let orphan = importedFunc()
        pkg.srcImportedNonGenericDecls.add(orphan)

        DesugarAfterInstantiation(TypeManager(), ArrayList<PackageDecl>(), pkg,
            implicitUsedDecls: Some(ArrayList<Decl>()))

        @Expect(pkg.srcImportedNonGenericDecls.size, 1)
        @Expect(!orphan.isUsedImports)
    }
}
