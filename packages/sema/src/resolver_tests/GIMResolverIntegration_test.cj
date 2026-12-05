package cjcj::sema.resolver_tests

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::sema.*
import cjcj::compiler_unittest.*

@Test
public class GIMResolverIntegrationTest {
    private func VisitInvokeSites(result: TestCompileResult, check: (MemberAccess, Option<MonoItem>) -> Unit): Unit {
        let pkg = RequireFirstPackage(result)
        let visit = { decl: Decl, item: Option<MonoItem> =>
            Walker(decl, localVisits: true, visitPre: { node: Node =>
                if ((let Some(site) <- (node as MemberAccess)) && site.field.Val() == "foo") { check(site, item) }
                VisitAction.WALK_CHILDREN
            }).Walk()
        }
        if (let Some(catalog) <- pkg.monoCatalog) {
            for (item in catalog.funcItems where item.genericDecl.identifier.Val() == "invoke") {
                visit(item.genericDecl, item)
            }
        } else {
            for (decl in pkg.genericInstantiatedDecls where decl.identifier.Val() == "invoke") { visit(decl, None) }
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
            let target = if (let Some(inst) <- item) {
                RequireFirstPackage(result).monoCatalog.getOrThrow().FindResolvedMethod(site, inst.subst).getOrThrow()
            } else { site.GetTarget().getOrThrow() }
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
            if (let Some(inst) <- item) {
                let catalog = RequireFirstPackage(result).monoCatalog.getOrThrow()
                let impl = catalog.FindResolvedMethod(site, inst.subst).getOrThrow()
                let ext = (impl.outerDecl.getOrThrow() as ExtendDecl).getOrThrow()
                let concrete = tm.GetInstantiatedTy(base, inst.subst)
                @Expect(catalog.FindByGenericDecl(ext).any({ extension => refEq(extension.instTy, concrete) }))
            } else {
                let used = tm.GetTyUsedExtends(base)
                println("RESOLVER_ASSERT recorded_extends=${used.size}")
                @Expect(!used.isEmpty())
            }
            observed.add(site)
        })
        @Expect(!observed.isEmpty())
    }
}
