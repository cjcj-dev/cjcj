package cjcj::sema.LegalityOfUsage

import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::basic.{
    CompilerDiagnosticHandler, DiagCategory, DiagKindRefactor, DiagnosticEngine, SourceManager
}
import cjcj::parse.Parser
import cjcj::option.GlobalOptions
import cjcj::sema.{CheckDeclAttributesForPackage, Collector, PreCheckPackage, TypeManager}

@Test
public class CjmpInitializationTest {
    private func checkUninitFieldErrors(source: String): Int64 {
        let sm = SourceManager()
        let fileId = sm.AddSource("cjmp_init_test.cj", source)
        let diag = DiagnosticEngine()
        diag.SetSourceManager(sm)
        let handler = CompilerDiagnosticHandler(diag, noColor: true)
        handler.SetOutToStringStream()
        diag.RegisterHandler(handler)

        let parser = Parser(fileId, source, diag, sm)
        let opts = GlobalOptions()
        opts.experimentalMode = true
        parser.SetCompileOptions(opts)
        let file = parser.ParseTopLevel()
        let pkg = Package()
        pkg.fullPackageName = "mp"
        pkg.files.add(file)
        file.curPackage = pkg

        // Mark constructors with bodies as COMMON_WITH_DEFAULT just as CJMP common compilation does.
        for (decl in file.decls) {
            if (let Some(cd) <- (decl as ClassDecl) && let Some(body) <- cd.body) {
                for (m in body.decls) {
                    if (let Some(fd) <- (m as FuncDecl) && fd.TestAttr(Attribute.COMMON)) {
                        if (let Some(fb) <- fd.funcBody && fb.body.isSome()) {
                            fd.EnableAttr(Attribute.COMMON_WITH_DEFAULT)
                        }
                    }
                }
            }
        }

        let ctx = ASTContext(pkg)
        let collector = Collector()
        collector.BuildSymbolTable(ctx, pkg, Some(diag))
        let tm = TypeManager()
        let _ = PreCheckPackage(ctx, pkg, typeManager: tm, diag: Some(diag))
        let _ = CheckDeclAttributesForPackage(pkg, diag, opts: opts)
        CheckInitialization(ctx, diag, pkg, opts: opts)

        var count: Int64 = 0
        for (d in diag.GetCategoryDiagnostic(DiagCategory.SEMA)) {
            if (d.rKind == DiagKindRefactor.sema_class_uninitialized_field) {
                count++
            }
        }
        return count
    }

    @TestCase
    public func commonFieldWithoutInitializerAllowedInCommonConstructor(): Unit {
        let source = """
package mp

public common class A {
    public common init() {}
    public common var a: Int64
}
"""
        @Expect(checkUninitFieldErrors(source), 0)
    }

    @TestCase
    public func nonCommonFieldWithoutInitializerStillRejectedInCommonClass(): Unit {
        let source = """
package mp

public common class A {
    public common init() {}
    public common var a: Int64
    public var b: Int64
}
"""
        @Expect(checkUninitFieldErrors(source), 1)
    }
}
