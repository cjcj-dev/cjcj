package cjcj::compiler_unittest.resolver_tests

import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::basic.{DiagKindRefactor, DiagnosticEngine, SourceManager}
import cjcj::compiler_unittest.RequireFirstPackage
import cjcj::parse.Parser
import cjcj::sema.{Lookup, PreCheckPackage, ReportUnusedImports, TypeManager}
import cjcj::frontend.CompileStage
import cjcj::sema.Plugin.{PluginCustomAnnoChecker, PluginCustomAnnoInfo}

@Test
class SemaHotspotContractsTest {
    @TestCase
    func hiddenOverrideOfVisibleMethodIsDiagnosed(): Unit {
        let result = CompileResolverSource("""
            package hiddenoverride
            public open class Parent {
                public open func value(): Int64 { 1 }
            }
            public class Child <: Parent {
                public override func value(): Int64 { 2 }
            }
            """, stage: CompileStage.SEMA)
        @Assert(result.ok)
        let child = FindResolverFunc(FindResolverDecl(result, "Child"), "value")
        let diag = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow().ForkForBody()
        let checker = PluginCustomAnnoChecker(diag, result.instance.faithfulSemaInstance.getOrThrow().typeManager)
        checker.CheckHideOfOverrideFunction(child, PluginCustomAnnoInfo(syscap: ""))
        @Assert(diag.TakeBodyEmissions().isEmpty())
        checker.CheckHideOfOverrideFunction(child, PluginCustomAnnoInfo(hasHideAnno: Some(true)))
        let emissions = diag.TakeBodyEmissions()
        @Assert(emissions.size, 1)
        @Expect(emissions[0].rKind == DiagKindRefactor.sema_hide_missing_hide)
    }

    @TestCase
    func variableIsInvisibleInOwnInitializer(): Unit {
        let result = CompileResolverSource("""
            package selfreference
            public func read(): Int64 {
                let x: Int64 = x
                x
            }
            """, stage: CompileStage.SEMA)
        @Expect(!result.ok)
        @Expect(result.diag.GetErrorCount() > 0u64)
    }

    @TestCase
    func variableIsInvisibleInOwnAnnotation(): Unit {
        let diag = DiagnosticEngine()
        // Parse the custom annotation directly so macro provenance cannot mask a range rejection.
        let file = Parser("""
            package selfannotation
            @Mark[x]
            public const x: Int64 = 1
            public let other = x
            """, diag, SourceManager()).EnableCustomAnno().ParseTopLevel()
        @Assert(diag.GetErrorCount(), 0u64)
        let decl = (file.decls[0] as VarDecl).getOrThrow()
        let ref = (decl.annotations[0].args[0].expr.getOrThrow() as RefExpr).getOrThrow()
        @Assert(ref.begin < decl.begin)
        let pkg = Package("selfannotation")
        pkg.files.add(file)
        let ctx = ASTContext(pkg)
        let tm = TypeManager()
        @Assert(PreCheckPackage(ctx, pkg, typeManager: tm))
        let other = (file.decls[1] as VarDecl).getOrThrow()
        let outside = other.initializer.getOrThrow()
        let visible = Lookup(tm, ctx, "x", TOPLEVEL_SCOPE_NAME, outside)
        @Assert(visible.size, 1)
        @Assert(visible[0] == decl)
        @Expect(Lookup(tm, ctx, "x", TOPLEVEL_SCOPE_NAME, ref).isEmpty())
    }

    @TestCase
    func unusedImportSurvivesSamePackageReferences(): Unit {
        let result = CompileResolverSource("""
            package localreferences
            import std.collection.ArrayList
            public func local(): Int64 { 7 }
            public func use(): Int64 { local() }
            """, stage: CompileStage.SEMA)
        @Assert(result.ok)
        let diag = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow().ForkForBody()
        let imports = result.instance.faithfulSemaInstance.getOrThrow().importManager.getOrThrow()
        let findings = ReportUnusedImports(RequireFirstPackage(result), diag, imports)
        @Assert(findings.size, 1)
        @Expect(findings[0].content.contains("ArrayList"))
        let emissions = diag.TakeBodyEmissions()
        @Assert(emissions.size, 1)
        @Expect(emissions[0].rKind == DiagKindRefactor.sema_unused_import)
    }

    @TestCase
    func genericAndNestedOptionsEachReceiveOneBox(): Unit {
        let result = CompileResolverSource("""
            package nestedoption
            public func wrap<T>(x: T, y: Option<T>): Unit {
                let first: Option<T> = x
                let second: Option<Option<T>> = y
            }
            """, stage: CompileStage.DESUGAR_AFTER_SEMA)
        @Assert(result.ok)
        let fd = (FindResolverDecl(result, "wrap") as FuncDecl).getOrThrow()
        let body = fd.funcBody.getOrThrow().body.getOrThrow()
        for (idx in 0..2) {
            let decl = (body.body[idx] as VarDecl).getOrThrow()
            let initializer = decl.initializer.getOrThrow()
            let box = (initializer.desugarExpr.getOrThrow() as CallExpr).getOrThrow()
            @Expect(box.resolvedFunction.getOrThrow().identifier.Val(), "Some")
            @Assert(box.args.size, 1)
            let payload = box.args[0].expr.getOrThrow()
            @Expect(payload.desugarExpr.isNone())
            @Expect(payload.GetTy().getOrThrow().IsCoreOptionType(), idx == 1)
            @Expect(initializer.GetTy().getOrThrow().IsCoreOptionType())
        }
    }
}
