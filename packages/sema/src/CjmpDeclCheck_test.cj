package cjcj::sema

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::basic.{
    CompilerDiagnosticHandler, DiagCategory, DiagKindRefactor, DiagnosticEngine, SourceManager
}
import cjcj::parse.Parser

@Test
public class CjmpDeclCheckTest {
    @TestCase
    public func abstractStaticWithBodyInCommonClassReportsBothDiagnostics(): Unit {
        let source = """
package mp

public common abstract class C1 {
    public init() {}

    public abstract static func f1(): Int64 { 0 }
    public abstract static prop p1: Int64 { get() { 0 } }
}
"""
        let sm = SourceManager()
        let fileId = sm.AddSource("cjmp_abstract_static.cj", source)
        let diag = DiagnosticEngine()
        diag.SetSourceManager(sm)
        let handler = CompilerDiagnosticHandler(diag, noColor: true)
        handler.SetOutToStringStream()
        diag.RegisterHandler(handler)

        let parser = Parser(fileId, source, diag, sm)
        let file = parser.ParseTopLevel()
        let pkg = Package()
        pkg.fullPackageName = "mp"
        pkg.files.add(file)
        file.curPackage = pkg

        let _ = CheckDeclAttributesForPackage(pkg, diag)
        let semaDiags = diag.GetCategoryDiagnostic(DiagCategory.SEMA)
        var missingBodyCount: Int64 = 0
        var abstractWithBodyCount: Int64 = 0
        for (d in semaDiags) {
            if (d.rKind == DiagKindRefactor.sema_missing_func_body) {
                missingBodyCount++
            } else if (d.rKind == DiagKindRefactor.sema_explicitly_abstract_can_not_have_body) {
                abstractWithBodyCount++
            }
        }
        @Expect(missingBodyCount, 2)
        @Expect(abstractWithBodyCount, 2)
    }

    @TestCase
    public func enumPropDoesNotOverwriteEnumGenericParamOuterDecl(): Unit {
        let source = """
package mp

public enum C<T> {
    | E1(T)
    public prop p1: Int64 { get() { 1 } }
    public static prop p2: Int64 { get() { 2 } }
}
"""
        let sm = SourceManager()
        let fileId = sm.AddSource("enum_prop_generic.cj", source)
        let diag = DiagnosticEngine()
        diag.SetSourceManager(sm)
        let _ = diag.DisableDiagnose()

        let parser = Parser(fileId, source, diag, sm)
        let file = parser.ParseTopLevel()
        let pkg = Package()
        pkg.fullPackageName = "mp"
        pkg.files.add(file)
        file.curPackage = pkg

        let ctx = ASTContext(pkg)
        let collector = Collector()
        collector.BuildSymbolTable(ctx, pkg, Some(diag))
        let tm = TypeManager()
        let _ = PreCheckPackage(ctx, pkg, typeManager: tm, diag: Some(diag))
        TypeAliasCircleCheck(Some(diag), ctx)

        var checkedEnum = false
        for (decl in pkg.files[0].decls) {
            if (let Some(enumDecl) <- (decl as EnumDecl)) {
                let generic = enumDecl.generic.getOrThrow()
                @Assert(generic.typeParameters.size, 1)
                let typeParam = generic.typeParameters[0]
                let outer = typeParam.outerDecl.getOrThrow()
                @Expect(refEq(outer, enumDecl), true)
                checkedEnum = true
            }
        }
        @Expect(checkedEnum, true)
    }
}
