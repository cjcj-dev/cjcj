package cjcj::compiler_unittest

import cjcj::ast.*
import cjcj::basic.{DiagCategory, DiagKindRefactor, DiagnosticEngine, Position}
import cjcj::frontend.CompileStage
import cjcj::sema.{Collector, TypeManager}
import cjcj::sema.CJMP.MPTypeCheckerImpl
import std.unittest.*
import std.unittest.testmacro.*

@Test
class DeclarationScopesAndInferenceTest {
    @TestCase
    func patternAnnotationGetsDeclarationScope(): Unit {
        let pkg = CreatePackage("collector_pattern")
        let ctx = ASTContext(pkg)
        ctx.currentScopeName = "inner"
        ctx.currentScopeLevel = 2u32
        let pattern = VarWithPatternDecl()
        let annotation = Annotation()
        pattern.annotations.add(annotation)
        Collector().BuildSymbolTable(ctx, pattern, None, buildTrie: false)
        @Expect(annotation.scopeName, "inner")
        @Expect(annotation.scopeLevel, 2u32)
    }

    @TestCase
    func propertyAnnotationGetsDeclarationScope(): Unit {
        let pkg = CreatePackage("collector_property")
        let ctx = ASTContext(pkg)
        ctx.currentScopeName = "inner"
        ctx.currentScopeLevel = 2u32
        let property = PropDecl()
        let annotation = Annotation()
        property.annotations.add(annotation)
        Collector().BuildSymbolTable(ctx, property, None, buildTrie: false)
        @Expect(annotation.scopeName, "inner")
        @Expect(annotation.scopeLevel, 2u32)
    }

    private func Nominal(name: String, count: Int64, attr: Attribute): ClassDecl {
        let cls = ClassDecl()
        let line = if (attr == Attribute.COMMON) { 1 } else { 2 }
        cls.begin = Position(1u64, line, 1)
        cls.end = Position(1u64, line, name.size + 7)
        cls.identifier = SrcIdentifier(name, cls.begin + 6, cls.end - 1, false)
        cls.body = Some(ClassBody())
        cls.EnableAttr(attr)
        if (count > 0) {
            let generic = Generic()
            for (_ in 0..count) { generic.typeParameters.add(GenericParamDecl()) }
            cls.generic = Some(generic)
            cls.EnableAttr(Attribute.GENERIC)
        }
        return cls
    }

    @TestCase
    func cjmpReportsArityBeforeChangingNominalMembers(): Unit {
        let pkg = CreatePackage("cjmp_arity")
        let file = CreateFile("cjmp_arity.cj")
        pkg.files.add(file)
        let common = Nominal("Pair", 2, Attribute.COMMON)
        let specific = Nominal("Pair", 1, Attribute.SPECIFIC)
        let member = VarDecl()
        member.identifier = SrcIdentifier("value")
        member.outerDecl = Some(common)
        common.body.getOrThrow().decls.add(member)
        file.decls.add(common)
        file.decls.add(specific)
        let diag = DiagnosticEngine()
        diag.SetIsEmitter(false)
        let checker = MPTypeCheckerImpl(TypeManager(), diag)
        checker.compilePlatform = true
        checker.PrepareTypeCheck4CJMP(pkg)
        let diagnostics = diag.GetCategoryDiagnostic(DiagCategory.SEMA)
        @Assert(diagnostics.size, 1)
        @Expect(diagnostics[0].rKind, DiagKindRefactor.sema_generic_member_type_argument_different)
        @Expect(common.TestAttr(Attribute.IS_BROKEN), true)
        @Expect(specific.TestAttr(Attribute.IS_BROKEN), true)
        @Expect(refEq(member.outerDecl.getOrThrow(), common), true)
    }

    @TestCase
    func incompatibleGenericTrailingLambdaReportsInferenceFailure(): Unit {
        let result = CompileSource("""
            package trailing_inference
            class Value {}
            class Other {}
            func consume<T>(value: T, f: (T) -> Unit): Unit {}
            public func probe(): Unit {
                consume(Value()) { x: Other => () }
            }
            """, stage: CompileStage.SEMA)
        let diagnostics = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
            .GetCategoryDiagnostic(DiagCategory.SEMA)
        @Expect(result.ok, false)
        @Assert(diagnostics.size, 1)
        @Expect(diagnostics[0].rKind, DiagKindRefactor.sema_unable_to_infer_generic_func)
    }

    @TestCase
    func genericTrailingLambdaPreservesPrimaryArgumentFailure(): Unit {
        let result = CompileSource("""
            package trailing_primary
            class Value {}
            func consume<T>(value: T, f: () -> T): Unit {}
            public func probe(): Unit {
                consume(Value().missing) { => Value() }
            }
            """, stage: CompileStage.SEMA)
        let diagnostics = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
            .GetCategoryDiagnostic(DiagCategory.SEMA)
        @Expect(result.ok, false)
        @Assert(diagnostics.size, 1)
        @Expect(diagnostics[0].rKind != DiagKindRefactor.sema_unable_to_infer_generic_func, true)
    }

    @TestCase
    func invalidMemberTypeDoesNotCascadeIntoGenericCallInference(): Unit {
        let result = CompileSource("""
            package invalid_member_argument
            func consume<T>(value: T): Unit {}
            class Holder {
                var unit = Missing.DAY
                func probe(): Unit {
                    consume(unit.toString())
                }
            }
            """, stage: CompileStage.SEMA)
        let diagnostics = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
            .GetCategoryDiagnostic(DiagCategory.SEMA)
        @Expect(result.ok, false)
        @Assert(diagnostics.size, 1)
        @Expect(diagnostics[0].rKind, DiagKindRefactor.sema_undeclared_identifier)
    }

    @TestCase
    func invalidMemberTypeDoesNotCascadeIntoChainedGenericCall(): Unit {
        let result = CompileSource("""
            package invalid_member_chain
            class Builder {
                func append<T>(value: T): Builder where T <: Hashable & Equatable<T> { this }
            }
            class Holder {
                var unit = Missing.DAY
                func probe(): Unit {
                    Builder().append(unit.toString()).append(1)
                }
            }
            """, stage: CompileStage.SEMA)
        let diagnostics = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
            .GetCategoryDiagnostic(DiagCategory.SEMA)
        @Expect(result.ok, false)
        @Assert(diagnostics.size, 1)
        @Expect(diagnostics[0].rKind, DiagKindRefactor.sema_undeclared_identifier)
    }

    @TestCase
    func conflictingValidArgumentsStillReportInferenceFailure(): Unit {
        let result = CompileSource("""
            package conflicting_arguments
            func consume<T>(value: T, values: Array<T>): Unit {}
            public func probe(): Unit {
                consume("text", [1])
            }
            """, stage: CompileStage.SEMA)
        let diagnostics = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
            .GetCategoryDiagnostic(DiagCategory.SEMA)
        @Expect(result.ok, false)
        @Assert(diagnostics.size, 1)
        @Expect(diagnostics[0].rKind, DiagKindRefactor.sema_unable_to_infer_generic_func)
    }

    @TestCase
    func mismatchedArgumentBesideLambdaStillReportsError(): Unit {
        let result = CompileSource("""
            package mismatched_argument_beside_lambda
            func consume<T>(x: Int8, f: () -> Unit): Unit {}
            public func probe(): Unit {
                consume(999, { => () })
            }
            """, stage: CompileStage.SEMA)
        let diagnostics = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
            .GetCategoryDiagnostic(DiagCategory.SEMA)
        @Expect(result.ok, false)
        @Expect(diagnostics.isEmpty(), false)
    }

    @TestCase
    func mismatchedParenthesizedLambdaStillReportsError(): Unit {
        let result = CompileSource("""
            package mismatched_parenthesized_lambda
            func consume<T>(f: (Int64) -> Int8): Unit {}
            public func probe(): Unit {
                consume(({ x: Int64 => 999 }))
            }
            """, stage: CompileStage.SEMA)
        let diagnostics = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
            .GetCategoryDiagnostic(DiagCategory.SEMA)
        @Expect(result.ok, false)
        @Expect(diagnostics.isEmpty(), false)
    }

    @TestCase
    func mismatchedLocalModeLambdaStillReportsError(): Unit {
        let result = CompileSource("""
            package mismatched_local_mode_lambda
            public class Box {}
            func consume<T>(f: (Box @local!) -> Unit): Unit {}
            public func probe(): Unit {
                consume(({ x: Box => () }))
            }
            """, stage: CompileStage.SEMA, localMode: true)
        let diagnostics = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
            .GetCategoryDiagnostic(DiagCategory.SEMA)
        @Expect(result.ok, false)
        @Expect(diagnostics.isEmpty(), false)
    }

    @TestCase
    func rejectedOverloadDoesNotHideInferenceFailure(): Unit {
        let result = CompileSource("""
            package rejected_overload
            func foo(x!: Int64, y!: String): Unit {}
            func foo<T>(x: T, y: Array<T>): Unit {}
            public func probe(): Unit {
                let s = "text"
                let a = [1]
                foo(s, a)
            }
            """, stage: CompileStage.SEMA)
        let diagnostics = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
            .GetCategoryDiagnostic(DiagCategory.SEMA)
        @Expect(result.ok, false)
        @Expect(diagnostics.isEmpty(), false)
    }

    @TestCase
    func invalidMemberTypeDoesNotCascadeThroughLambda(): Unit {
        let result = CompileSource("""
            package invalid_member_in_lambda
            func consume<T>(f: () -> T): Unit {}
            class Holder {
                var unit = Missing.DAY
                func probe(): Unit {
                    consume { => unit.toString() }
                }
            }
            """, stage: CompileStage.SEMA)
        let diagnostics = result.instance.faithfulSemaInstance.getOrThrow().diag.getOrThrow()
            .GetCategoryDiagnostic(DiagCategory.SEMA)
        @Expect(result.ok, false)
        @Assert(diagnostics.size, 1)
        @Expect(diagnostics[0].rKind, DiagKindRefactor.sema_undeclared_identifier)
    }

    @TestCase
    func compatibleGenericTrailingLambdaStillInfersType(): Unit {
        let result = CompileSource("""
            package trailing_control
            func consume<T>(value: T, f: (T) -> Unit): Unit {}
            public func probe(): Unit {
                consume(1) { x => () }
            }
            """, stage: CompileStage.SEMA)
        @Expect(result.ok, true)
    }

    @TestCase
    func parenthesizedExternalLocalReturnKeepsOrigin(): Unit {
        let result = CompileSource("""
            package trailing_return_origin
            public class Holder {}
            public func explicitReturn(value: Holder @local?): Holder @local? {
                return (value)
            }
            public func implicitReturn(value: Holder @local?): Holder @local? {
                (value)
            }
            """, stage: CompileStage.SEMA, localMode: true)
        @Expect(result.ok, true)
    }
}
