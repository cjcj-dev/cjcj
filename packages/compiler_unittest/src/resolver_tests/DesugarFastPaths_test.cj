package cjcj::compiler_unittest.resolver_tests

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::basic.{DiagnosticBuilder, DiagnosticEngine}
import cjcj::compiler_unittest.RequireFirstPackage
import cjcj::frontend.CompileStage
import cjcj::mangle.BaseMangler
import cjcj::modules.{SemaCjoManager, SemaImportManager}
import cjcj::option.MaybeString
import cjcj::sema.*
import cjcj::sema.Desugar.AddOptionBox
import cjcj::sema.NativeFFI.Java.JavaInteropManager

private class EmptySemaImportManager <: SemaImportManager {
    private let diag = DiagnosticEngine()

    public func GetPackageDecl(_: String): Option<PackageDecl> { return None }
    public func GetDiagnosticEngine(): DiagnosticEngine { return diag }
    public func ExportDeclsWithContent(_: Bool, _: Package): Unit {}
    public func GetCjoManager(): SemaCjoManager { throw IllegalStateException("unexpected CJO access") }
    public func GetAllImportedPackages(_: Bool): ArrayList<PackageDecl> { return ArrayList<PackageDecl>() }
    public func GetPackage(_: String): Option<Package> { return None }
    public func GetDepPkgCjoPaths(): HashMap<String, String> { return HashMap<String, String>() }
    public func GetImportedDecl<T>(_: String, _: String): Option<T> where T <: Decl { return None }
    public func GetAstDecl<T>(_: String): Option<T> where T <: Decl { return None }
    public func GetCoreDecl<T>(_: String): Option<T> where T <: Decl { return None }
    public func GetSyncDecl(_: String): Option<Decl> { return None }
    public func GetImportedPackageDecl(_: Node, _: String): (Option<PackageDecl>, Bool) { return (None, false) }
    public func GetAllImportedDecls(_: File): ArrayList<Decl> { return ArrayList<Decl>() }
    public func GetUsedMacroDecls(_: File): HashMap<String, ArrayList<Decl>> { return HashMap<String, ArrayList<Decl>>() }
    public func GetImportedDeclsByName(_: File, _: String): ArrayList<Decl> { return ArrayList<Decl>() }
    public func GetPackageMembersByName(_: Package, _: String): ArrayList<Decl> { return ArrayList<Decl>() }
    public func GetImportsOfDecl(_: String): HashMap<Decl, ArrayList<ImportSpec>> {
        return HashMap<Decl, ArrayList<ImportSpec>>()
    }
    public func IsExtendAccessible(_: File, _: ExtendDecl, _: Option<DiagnosticBuilder>): Bool { return false }
    public func IsExtendMemberAccessible(_: File, _: Decl, _: Ty, _: Option<DiagnosticBuilder>): Bool { return false }
}

private func makeClassDecl(name: String, file: File): ClassDecl {
    let decl = ClassDecl()
    decl.identifier = SrcIdentifier(name)
    decl.curFile = file
    return decl
}

@Test
class DesugarFastPathsTest {
    @TestCase
    func nonOptionAddOptionBoxLeavesTypeManagerQueryCachesEmpty(): Unit {
        let tm = TypeManager()
        let pkg = Package("autobox.nocache")
        let file = File()
        file.curPackage = pkg
        file.fileName = "main.cj"

        let baseDecl = makeClassDecl("Base", file)
        let subDecl = makeClassDecl("Sub", file)
        let baseTy = tm.GetClassTy(baseDecl, Array<Ty>())
        let subTy = tm.GetClassTy(subDecl, Array<Ty>())
        baseDecl.SetTy(baseTy)
        subDecl.SetTy(subTy)

        // Build non-Option VarDecl, AssignExpr, and CallExpr (with args, no desugarArgs).
        let initRef = RefExpr()
        initRef.SetTy(subTy)
        let varDecl = VarDecl()
        varDecl.SetTy(baseTy)
        varDecl.initializer = initRef

        let lhs = RefExpr()
        lhs.SetTy(baseTy)
        let rhs = RefExpr()
        rhs.SetTy(subTy)
        let assignExpr = AssignExpr()
        assignExpr.leftValue = lhs
        assignExpr.rightExpr = rhs
        assignExpr.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))

        let fnTy = tm.GetFunctionTy([baseTy], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))
        let callee = RefExpr()
        callee.SetTy(fnTy)
        let argExpr = RefExpr()
        argExpr.SetTy(subTy)
        let callExpr = CreateCallExpr(callee, ArrayList<FuncArg>([CreateFuncArg(argExpr)]))
        callExpr.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT))

        let fnDecl = FuncDecl()
        let fnBody = FuncBody()
        let block = Block()
        block.body.add(varDecl)
        block.body.add(assignExpr)
        block.body.add(callExpr)
        fnBody.body = block
        fnDecl.funcBody = fnBody
        file.decls.add(baseDecl)
        file.decls.add(subDecl)
        file.decls.add(fnDecl)
        pkg.files.add(file)

        tm.ReleaseSemaQueryCaches()
        @Assert(tm.SemaQueryCacheSize(), 0)

        AddOptionBox(tm, pkg)
        // Fast-path NeedBoxOption must skip CheckTypeCompatibility for non-Option targets,
        // keeping TypeManager query caches completely empty (0 entries).
        @Expect(tm.SemaQueryCacheSize(), 0)
        @Expect(initRef.desugarExpr.isNone(), true)
        @Expect(rhs.desugarExpr.isNone(), true)
        @Expect(argExpr.desugarExpr.isNone(), true)

        // Positive control: calling CheckTypeCompatibility on the same non-Option class pair
        // DOES populate TypeManager query caches, proving the cache size metric is live.
        let _ = tm.CheckTypeCompatibility(subTy, baseTy, implicitBoxed: false, isGeneric: false)
        @Expect(tm.SemaQueryCacheSize() > 0, true)
    }

    @TestCase
    func endToEndDesugarFusedCoalescingOptionBoxAndOverflow(): Unit {
        let source = """
            package desugarfastpaths

            public func takesOpt(x: ?Int64): ?Int64 {
                x
            }

            public func useOptionAndCoalescing(a: ?Int64, cond: Bool): Int64 {
                let boxed: ?Int64 = 7
                let fromCall: ?Int64 = takesOpt(9)
                let fromIf: ?Int64 = if (cond) { 11 } else { None }
                let merged = (a ?? (fromIf ?? 3)) + (boxed ?? 0) + (fromCall ?? 0)
                merged
            }

            @OverflowWrapping
            public func nestedOverflow(x: Int64): Int64 {
                let a = x + 1
                let sat = @OverflowSaturating { y: Int64 =>
                    let inner = { z: Int64 => y * z }
                    inner(2)
                }
                let b = a - sat(x)
                b
            }
            """
        let result = CompileResolverSource(source, jobs: 2u64, stage: CompileStage.DESUGAR_AFTER_SEMA)
        @Assert(result.ok)
        let pkg = RequireFirstPackage(result)

        // Verify coalescing BinaryExprs were desugared during the fused PerformDesugarAfterTypeCheck pass.
        let coalescingCounts = [0, 0]
        Walker(pkg, walkExprDesugar: false, visitPre: { node: Node =>
            if (let Some(bin) <- (node as BinaryExpr)) {
                if (bin.op == TokenKind.COALESCING) {
                    coalescingCounts[0]++
                    if (bin.desugarExpr.isSome()) {
                        coalescingCounts[1]++
                    }
                }
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
        @Expect(coalescingCounts[0] >= 4, true)
        @Expect(coalescingCounts[1], coalescingCounts[0])

        // Verify Option auto-boxing still wrapped CallExpr arg `9` and VarDecl `7` in Some(...).
        let useFn = (FindResolverDecl(result, "useOptionAndCoalescing") as FuncDecl).getOrThrow()
        let boxedCallArg = [false]
        Walker(useFn, walkExprDesugar: false, visitPre: { node: Node =>
            if (let Some(call) <- (node as CallExpr)) {
                if (call.desugarExpr.isNone() && call.args.size == 1) {
                    if (let Some(argExpr) <- call.args[0].expr) {
                        if (let Some(lit) <- (argExpr as LitConstExpr)) {
                            if (lit.stringValue == "9" && lit.desugarExpr.isSome()) {
                                boxedCallArg[0] = true
                            }
                        }
                    }
                }
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
        @Expect(boxedCallArg[0], true)
    }

    @TestCase
    func javaInteropFastSkipPreservesCrossFileJavaMirrorDiagnostics(): Unit {
        let tm = TypeManager()
        let diag = DiagnosticEngine()
        let importManager = EmptySemaImportManager()
        let mangler = BaseMangler()

        // Case 1: Pure Cangjie package with no Java decls fast-skips CheckTypes (no Walker run).
        let cleanPkg = Package("pure.cj")
        let cleanFile = File()
        cleanFile.curPackage = cleanPkg
        cleanFile.fileName = "clean.cj"
        let normalClass = makeClassDecl("Normal", cleanFile)
        normalClass.SetTy(tm.GetClassTy(normalClass, Array<Ty>()))
        cleanFile.decls.add(normalClass)
        cleanPkg.files.add(cleanFile)
        @Assert(normalClass.visitedByWalkerID, 0u32)

        let cleanMgr = JavaInteropManager(importManager, tm, diag, mangler, MaybeString(), "", "")
        cleanMgr.CheckImplRedefinition(cleanPkg)
        cleanMgr.CheckTypes(cleanFile)
        cleanMgr.DesugarPackage(cleanPkg, { _: Node => () })
        @Expect(diag.GetErrorCount(), 0u64)
        @Expect(normalClass.visitedByWalkerID, 0u32)

        // Case 2: Cross-file @JavaMirror in file 1 must NOT be skipped when checking file 0,
        // and missing interoplib diagnostic must still fire in DesugarPackage.
        let javaDiag = DiagnosticEngine()
        let javaPkg = Package("java.crossfile")
        let userFile = File()
        userFile.curPackage = javaPkg
        userFile.fileName = "user.cj"
        let mirrorFile = File()
        mirrorFile.curPackage = javaPkg
        mirrorFile.fileName = "mirror.cj"

        let mirrorClass = makeClassDecl("JMirror", mirrorFile)
        mirrorClass.EnableAttr(Attribute.JAVA_FOREIGN)
        let mirrorTy = tm.GetClassTy(mirrorClass, Array<Ty>())
        mirrorClass.SetTy(mirrorTy)
        mirrorFile.decls.add(mirrorClass)

        let genericBox = makeClassDecl("MyGeneric", userFile)
        let genericRef = RefType()
        genericRef.ref.identifier = SrcIdentifier("MyGeneric")
        genericRef.ref.target = genericBox
        let mirrorArgType = RefType()
        mirrorArgType.SetTy(mirrorTy)
        genericRef.typeArguments.add(mirrorArgType)
        let boxTy = tm.GetClassTy(genericBox, [mirrorTy])
        genericRef.SetTy(boxTy)

        let varDecl = VarDecl()
        varDecl.identifier = SrcIdentifier("bad")
        varDecl.typeNode = genericRef
        varDecl.SetTy(boxTy)
        varDecl.curFile = userFile
        userFile.decls.add(varDecl)

        javaPkg.files.add(userFile)
        javaPkg.files.add(mirrorFile)

        let javaMgr = JavaInteropManager(importManager, tm, javaDiag, mangler, MaybeString(), "", "")
        javaMgr.CheckImplRedefinition(javaPkg)
        javaMgr.CheckTypes(userFile)
        javaMgr.CheckTypes(mirrorFile)
        // Cross-file generic instantiation with @JavaMirror in userFile must be diagnosed!
        @Expect(varDecl.visitedByWalkerID != 0u32, true)
        @Expect(javaDiag.GetErrorCount() >= 1u64, true)
        let beforeDesugarErrors = javaDiag.GetErrorCount()
        javaMgr.DesugarPackage(javaPkg, { _: Node => () })
        // Missing interoplib diagnostic must still fire when hasMirrorOrImpl is true!
        @Expect(javaDiag.GetErrorCount() > beforeDesugarErrors, true)
    }
}
