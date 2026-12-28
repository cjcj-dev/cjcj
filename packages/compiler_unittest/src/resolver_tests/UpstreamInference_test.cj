package cjcj::compiler_unittest.resolver_tests

import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::compiler_unittest.*
import cjcj::frontend.CompileStage
import cjcj::sema.{OverrideFunctionResolver, ResolveNames, ResolveTypeAlias, TypeManager}

@Test
class UpstreamInferenceTest {
    @TestCase func cyclicInheritanceTerminatesOverrideLookup(): Unit {
        let result = CompileResolverSource("""
            interface CA<T> <: CB<CA<T>> { func a(): Int64 }
            interface CB<T> <: CA<CB<T>> { func a(): Int64 }
            """, stage: CompileStage.SEMA)
        @Assert(!result.ok)
        @Expect(result.diag.GetErrorCount(), 1u64)
        let ca = FindResolverDecl(result, "CA")
        let member = FindResolverFunc(ca, "a")
        let resolver = OverrideFunctionResolver(result.instance.faithfulSemaInstance.getOrThrow().typeManager)
        let tops = resolver.GetTopOverriddenFuncs(ca.GetTy().getOrThrow(), member)
        @Assert(tops.size, 1)
        @Expect(tops.contains(member))
    }

    @TestCase func rejectedMemberAliasKeepsUnresolvedRhs(): Unit {
        let result = CompileResolverSource("class C { type E = C.E }", stage: CompileStage.SEMA)
        @Assert(!result.ok)
        @Expect(result.diag.GetErrorCount(), 1u64)
        let aliases = ArrayList<TypeAliasDecl>()
        Walker(RequireFirstPackage(result), visitPre: { node: Node =>
            if (let Some(alias) <- (node as TypeAliasDecl)) { aliases.add(alias) }
            VisitAction.WALK_CHILDREN
        }).Walk()
        @Assert(aliases.size, 1)
        @Assert(aliases[0].TestAttr(Attribute.IS_BROKEN))
        // The driver may stop after the parse diagnostic. Exercise the resolver
        // on the retained recovery tree as a tooling client can do.
        let manager = TypeManager()
        let context = ASTContext(RequireFirstPackage(result))
        ResolveTypeAlias(manager, context)
        ResolveNames(manager, context)
        let rhs = aliases[0].typeNode.getOrThrow()
        @Expect(Ty.IsInitialTy(rhs.GetTy()))
        @Expect(rhs.GetTarget().isNone())
    }

    @TestCase func genericTrailingClosureCandidate(): Unit {
        // Overloading does not make an unbounded T a declared function type.
        let source = """
            func take<T>(value: T): T { value }
            func take(value: Int64): Int64 { value }
            func run(): Int64 {
                let f = take { => 17 }
                f()
            }
            """
        let rejected = CompileResolverSource(source, stage: CompileStage.SEMA)
        @Expect(!rejected.ok)
        @Expect(rejected.diag.GetErrorCount(), 1u64)
        let functional = source.replace("value: T): T", "value: () -> T): () -> T")
        @Expect(CompileResolverSource(functional, stage: CompileStage.SEMA).ok)
    }

    @TestCase func defaultParameterInReinferredLambda(): Unit {
        let result = CompileResolverSource("""
            let f = { x =>
                let n: Int64 = x
                func local(v!: Int64 = n): Int64 { v }
                local()
            }
            """, stage: CompileStage.SEMA)
        @Expect(result.ok)
    }

    @TestCase func localGenericInReinferredLambda(): Unit {
        let result = CompileResolverSource("""
            let f = { x =>
                let n: Int64 = x
                func local<T>(v: T): T { v }
                local(n)
            }
            """, stage: CompileStage.SEMA)
        @Expect(result.ok)
    }

    @TestCase func nestedGenericCannotSolveOuterCall(): Unit {
        let result = CompileResolverSource("""
            class Holder<T> { func add(item: T): Unit {} }
            func apply<T>(f: (Holder<T>) -> Unit): Unit { f(Holder<T>()) }
            func check() {
                apply { h =>
                    func local<U>(u: U) { h.add(u) }
                }
            }
            """, stage: CompileStage.SEMA)
        @Expect(!result.ok)
        @Expect(result.diag.GetErrorCount(), 1u64)

        let outer = CompileResolverSource("""
            class Holder<T> { func add(item: T): Unit {} }
            func apply<T>(f: (Holder<T>) -> Unit): Unit { f(Holder<T>()) }
            func check<U>(u: U): Unit {
                apply { h => h.add(u) }
            }
            """, stage: CompileStage.SEMA)
        @Expect(outer.ok)
    }
}
