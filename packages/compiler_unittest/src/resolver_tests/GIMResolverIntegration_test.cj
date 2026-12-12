package cjcj::compiler_unittest.resolver_tests

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::sema.*
import cjcj::compiler_unittest.*

@Test
public class GIMResolverIntegrationTest {
    private func VisitInvokeSites(result: TestCompileResult, check: (MemberAccess, MonoItem) -> Unit): Unit {
        let pkg = RequireFirstPackage(result)
        let visit = { decl: Decl, item: MonoItem =>
            Walker(decl, localVisits: true, visitPre: { node: Node =>
                if ((let Some(site) <- (node as MemberAccess)) && site.field.Val() == "foo") { check(site, item) }
                VisitAction.WALK_CHILDREN
            }).Walk()
        }
        for (item in pkg.monoCatalog.getOrThrow().funcItems where item.genericDecl.identifier.Val() == "invoke") {
            visit(item.genericDecl, item)
        }
    }

    @TestCase
    public func GenericCallRearrangesToConcreteMember(): Unit {
        let result = CompileResolverSource("""
            interface I { func foo(): Int64 { 1 } }
            class C <: I { public func foo(): Int64 { 2 } }
            func invoke<T>(x: T): Int64 where T <: I { x.foo() }
            main(): Int64 { invoke(C()) }
            """)
        @Assert(result.ok)
        let cls = FindResolverDecl(result, "C")
        let observed = ArrayList<MemberAccess>()
        VisitInvokeSites(result, { site, item =>
            let target = RequireFirstPackage(result).monoCatalog.getOrThrow().FindResolvedMethod(site, item.subst).getOrThrow()
            let owner = target.outerDecl.getOrThrow()
            println("RESOLVER_ASSERT call_owner=${owner.identifier.Val()}")
            @Expect(SameDecl(owner, cls))
            observed.add(site)
        })
        @Expect(!observed.isEmpty())
    }

    @TestCase
    public func GenericInterfaceCallRecordsImplementationExtend(): Unit {
        let result = CompileResolverSource("""
            interface I { func foo(): Int64 }
            class C<T> {}
            extend<T> C<T> <: I { public func foo(): Int64 { 2 } }
            func invoke<T>(x: T): Int64 where T <: I { x.foo() }
            main(): Int64 { invoke(C<Int64>()) }
            """)
        @Assert(result.ok)
        let observed = ArrayList<MemberAccess>()
        let tm = result.instance.faithfulSemaInstance.getOrThrow().typeManager
        VisitInvokeSites(result, { site, item =>
            let base = site.baseExpr.getOrThrow().GetTy().getOrThrow()
            let catalog = RequireFirstPackage(result).monoCatalog.getOrThrow()
            let impl = catalog.FindResolvedMethod(site, item.subst).getOrThrow()
            let ext = (impl.outerDecl.getOrThrow() as ExtendDecl).getOrThrow()
            let concrete = tm.GetInstantiatedTy(base, item.subst)
            @Expect(catalog.FindByGenericDecl(ext).any({ extension => refEq(extension.instTy, concrete) }))
            observed.add(site)
        })
        @Expect(!observed.isEmpty())
    }
}
