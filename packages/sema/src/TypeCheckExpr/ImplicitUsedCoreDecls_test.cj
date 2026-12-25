package cjcj::sema.TypeCheckExpr

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::sema.*

private func makeImportedCoreFunc(name: String, isGeneric!: Bool = false): FuncDecl {
    let fn = FuncDecl()
    fn.identifier = SrcIdentifier(name)
    fn.fullPackageName = "std.core"
    fn.EnableAttr(Attribute.IMPORTED)
    if (isGeneric) {
        fn.EnableAttr(Attribute.GENERIC)
    }
    return fn
}

private func makeImportedCoreClass(name: String, memberNames: Array<String>): (ClassDecl, ArrayList<FuncDecl>) {
    let cls = ClassDecl()
    cls.identifier = SrcIdentifier(name)
    cls.fullPackageName = "std.core"
    cls.EnableAttr(Attribute.IMPORTED)
    let body = ClassBody()
    let members = ArrayList<FuncDecl>()
    for (memberName in memberNames) {
        let member = makeImportedCoreFunc(memberName)
        member.outerDecl = Some(cls)
        body.decls.add(member)
        members.add(member)
    }
    cls.body = Some(body)
    return (cls, members)
}

private func makeEmptyUserPackage(): (Package, ASTContext) {
    let pkg = Package("demo.o0")
    let file = File()
    file.fileName = "main.cj"
    file.curPackage = pkg
    let mainFn = FuncDecl()
    mainFn.identifier = SrcIdentifier("main")
    let body = FuncBody()
    body.body = Block()
    mainFn.funcBody = body
    mainFn.curFile = file
    file.decls.add(mainFn)
    pkg.files.add(file)
    return (pkg, ASTContext(pkg))
}

@Test
class ImplicitUsedCoreDeclsTest {
    @TestCase
    func marksAllCodeGenImplicitCoreDeclsAndOverloadsWithoutFrozenBodies(): Unit {
        let ci = CompilerInstance()
        ci.diag = Some(BasicDiagnosticEngine())
        let (pkg, ctx) = makeEmptyUserPackage()
        ci.sourcePackages.add(pkg)
        ci.pkgCtxMap[pkg] = ctx

        let coreMap = HashMap<String, ArrayList<Decl>>()
        let implicitMap = HashMap<String, Decl>()

        let addPublic = { name: String, decl: Decl =>
            if (!coreMap.contains(name)) {
                coreMap[name] = ArrayList<Decl>()
            }
            coreMap[name].add(decl)
        }

        let (oomCls, oomMembers) = makeImportedCoreClass("OutOfMemoryError", ["init"])
        let (errCls, errMembers) = makeImportedCoreClass("Error", ["printStackTrace"])
        let (excCls, excMembers) = makeImportedCoreClass("Exception", ["init", "printStackTrace"])
        let (oobCls, oobMembers) = makeImportedCoreClass("IndexOutOfBoundsException", ["init"])
        let (negCls, negMembers) = makeImportedCoreClass("NegativeArraySizeException", ["init"])
        let (spawnCls, spawnMembers) = makeImportedCoreClass("SpawnException", ["init"])
        let (threadCls, threadMembers) = makeImportedCoreClass("Thread", ["setRuntimeCJThreadHandle"])
        let (unrelatedCls, unrelatedMembers) = makeImportedCoreClass("UnrelatedCoreHelper", ["init"])

        addPublic("OutOfMemoryError", oomCls)
        addPublic("Error", errCls)
        addPublic("Exception", excCls)
        addPublic("IndexOutOfBoundsException", oobCls)
        addPublic("NegativeArraySizeException", negCls)
        addPublic("SpawnException", spawnCls)
        addPublic("Thread", threadCls)
        addPublic("UnrelatedCoreHelper", unrelatedCls)

        let atexitFn = makeImportedCoreFunc("CJ_CORE_ExecAtexitCallbacks")
        addPublic("CJ_CORE_ExecAtexitCallbacks", atexitFn)

        // Place generic eprintln<T> before eprintln(String) to prove all overloads are retained.
        let eprintlnGeneric = makeImportedCoreFunc("eprintln", isGeneric: true)
        let eprintlnString = makeImportedCoreFunc("eprintln")
        addPublic("eprintln", eprintlnGeneric)
        addPublic("eprintln", eprintlnString)

        let getArgsFn = makeImportedCoreFunc("getCommandLineArgs")
        let handleExcFn = makeImportedCoreFunc("handleException")
        let resetFailFn = makeImportedCoreFunc("reportResetFailureV1")
        let overflowMsgFn = makeImportedCoreFunc("createOverflowExceptionMsg")
        let arithMsgFn = makeImportedCoreFunc("createArithmeticExceptionMsg")
        for (fn in [getArgsFn, handleExcFn, resetFailFn, overflowMsgFn, arithMsgFn]) {
            fn.EnableAttr(Attribute.IMPLICIT_USED)
            implicitMap[fn.identifier.Val()] = fn
        }

        ci.resolvedPackageMemberDeclsMap["std.core"] = coreMap
        ci.resolvedImplicitPackageMemberDeclsMap["std.core"] = implicitMap

        let checker = TypeChecker(Some(ci))
        checker.PerformDesugarAfterInstantiation(ctx, pkg)

        @Expect(oomCls.isUsedImports)
        @Expect(oomMembers[0].isUsedImports)
        @Expect(errCls.isUsedImports)
        @Expect(errMembers[0].isUsedImports)
        @Expect(excCls.isUsedImports)
        @Expect(excMembers[0].isUsedImports)
        @Expect(excMembers[1].isUsedImports)
        @Expect(oobCls.isUsedImports)
        @Expect(oobMembers[0].isUsedImports)
        @Expect(negCls.isUsedImports)
        @Expect(negMembers[0].isUsedImports)
        @Expect(spawnCls.isUsedImports)
        @Expect(spawnMembers[0].isUsedImports)
        @Expect(threadCls.isUsedImports)
        @Expect(threadMembers[0].isUsedImports)

        @Expect(atexitFn.isUsedImports)
        @Expect(eprintlnGeneric.isUsedImports)
        @Expect(eprintlnString.isUsedImports)
        @Expect(getArgsFn.isUsedImports)
        @Expect(handleExcFn.isUsedImports)
        @Expect(resetFailFn.isUsedImports)
        @Expect(overflowMsgFn.isUsedImports)
        @Expect(arithMsgFn.isUsedImports)

        // Negative control: unrelated std.core decls must stay unused at -O0/-O1.
        @Expect(!unrelatedCls.isUsedImports)
        @Expect(!unrelatedMembers[0].isUsedImports)
    }

    @TestCase
    func fallsBackToCorePackageDeclsAndCollectsAllOverloads(): Unit {
        let ci = CompilerInstance()
        ci.diag = Some(BasicDiagnosticEngine())
        let (pkg, ctx) = makeEmptyUserPackage()
        ci.sourcePackages.add(pkg)
        ci.pkgCtxMap[pkg] = ctx

        let corePkg = Package("std.core")
        let coreFile = File()
        coreFile.fileName = "core.cj"
        coreFile.curPackage = corePkg

        let (oomCls, oomMembers) = makeImportedCoreClass("OutOfMemoryError", ["init"])
        let eprintlnGeneric = makeImportedCoreFunc("eprintln", isGeneric: true)
        let eprintlnString = makeImportedCoreFunc("eprintln")
        let handleExcFn = makeImportedCoreFunc("handleException")
        handleExcFn.EnableAttr(Attribute.IMPLICIT_USED)

        coreFile.decls.add(oomCls)
        coreFile.decls.add(eprintlnGeneric)
        coreFile.decls.add(eprintlnString)
        coreFile.exportedInternalDecls.add(handleExcFn)
        corePkg.files.add(coreFile)
        ci.packageDecls.add(PackageDecl(corePkg))

        let checker = TypeChecker(Some(ci))
        checker.PerformDesugarAfterInstantiation(ctx, pkg)

        @Expect(oomCls.isUsedImports)
        @Expect(oomMembers[0].isUsedImports)
        @Expect(eprintlnGeneric.isUsedImports)
        @Expect(eprintlnString.isUsedImports)
        @Expect(handleExcFn.isUsedImports)
    }
}
