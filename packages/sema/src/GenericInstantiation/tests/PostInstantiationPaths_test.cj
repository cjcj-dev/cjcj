package cjcj::sema.GenericInstantiation.tests

import cjcj::ast.*
import cjcj::basic.{DiagnosticBuilder, DiagnosticEngine}
import cjcj::modules.{SemaCjoManager, SemaImportManager}
import cjcj::option.GlobalOptions
import cjcj::sema.TypeManager
import cjcj::sema.Desugar.DesugarAfterInstantiation
import cjcj::sema.Test.TestManager
import cjcj::utils.UNITTEST_MOCK_INTERNAL_PACKAGE_NAME
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private class MockImports <: SemaImportManager {
    let diag = DiagnosticEngine()
    private let hasMockInternal: Bool

    init(hasMockInternal: Bool) { this.hasMockInternal = hasMockInternal }

    public func GetPackageDecl(name: String): Option<PackageDecl> {
        if (!hasMockInternal || name != UNITTEST_MOCK_INTERNAL_PACKAGE_NAME) { return None }
        return PackageDecl(Package(UNITTEST_MOCK_INTERNAL_PACKAGE_NAME))
    }

    public func GetDiagnosticEngine(): DiagnosticEngine { return diag }
    public func ExportDeclsWithContent(_: Bool, _: Package): Unit { throw IllegalStateException("unexpected export") }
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

private class ImportTypeProbe <: Ty {
    var walks = 0

    init(child: Ty) {
        super(TypeKind.TYPE_TUPLE, args: [child])
    }

    public override func TypeArgAt(i: Int64): Ty {
        walks++
        return super.TypeArgAt(i)
    }
}

@Test
class PostInstantiationPathsTest {
    @TestCase
    func handlesMockCreationOnlyWithImportOrPackageSupport(): Unit {
        for ((imported, supported) in [(false, false), (true, false), (false, true)]) {
            let pkg = Package("consumer")
            let file = File()
            pkg.files.add(file)
            let funcDecl = FuncDecl()
            funcDecl.identifier = SrcIdentifier("mockFactory")
            let body = FuncBody()
            body.generic = Generic()
            funcDecl.funcBody = body
            funcDecl.EnableAttr(Attribute.CONTAINS_MOCK_CREATION_CALL)
            file.decls.add(funcDecl)
            if (supported) { pkg.EnableAttr(Attribute.MOCK_SUPPORTED) }

            let imports = MockImports(imported)
            let mgr = TestManager(imports, TypeManager(), imports.diag, GlobalOptions())
            mgr.HandleCreateMock(pkg)
            @Expect(imports.diag.GetErrorCount(), if (imported || supported) { 1u64 } else { 0u64 })
        }
    }

    @TestCase
    func memoizesSharedTypeAndMarksItsImportedArgument(): Unit {
        let tm = TypeManager()
        let imported = ClassDecl()
        imported.EnableAttr(Attribute.IMPORTED)
        let importedTy = tm.GetClassTy(imported, [])
        imported.SetTy(importedTy)
        let probe = ImportTypeProbe(importedTy)
        let pkg = Package("consumer")
        let file = File()
        pkg.files.add(file)
        let unused = FuncDecl()
        unused.EnableAttr(Attribute.IMPORTED)
        pkg.srcImportedNonGenericDecls.add(unused)
        for (_ in 0..3) {
            let decl = VarDecl()
            decl.SetTy(probe)
            file.decls.add(decl)
        }

        DesugarAfterInstantiation(tm, ArrayList<PackageDecl>(), pkg, implicitUsedDecls: ArrayList<Decl>())
        @Expect(imported.isUsedImports)
        @Expect(!unused.isUsedImports)
        @Expect(pkg.srcImportedNonGenericDecls.isEmpty())
        @Expect(probe.walks, 1)
    }
}
