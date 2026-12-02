package cjcj::sema.GenericInstantiation.tests

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::compiler_unittest.{CompileSource, RequireFirstPackage}
import cjcj::frontend.CompileStage
import cjcj::mangle.CHIRMangler
import cjcj::option.OptimizationLevel
import cjcj::sema.GenericInstantiation.*

private func monoSignature(source: Decl, ty: Ty, name: String): String {
    return "${source.objectId} ${source.identifier.Val()} ${ty.objectId} ${ty.String()} ${name}"
}

private func checkParity(code: String): MonoCatalog {
    let result = CompileSource(code, stage: CompileStage.DESUGAR_AFTER_SEMA)
    @Assert(result.ok)
    let pkg = RequireFirstPackage(result)
    let ci = result.instance.faithfulSemaInstance.getOrThrow()
    ci.globalOptions.optimizationLevel = OptimizationLevel.O2
    let legacy = GenericInstantiationManager(ci, result.instance.testManager.getOrThrow().GetImpl())
    legacy.ResetGenericInstantiationStage()
    let mangler = CHIRMangler(false)
    mangler.CollectLocalDecls(mangler.PrepareContextForPackage(pkg), pkg)

    // Every constructor of Node reserves exactly one ID. This bounds allocations
    // by both clone implementations without instrumenting either production path.
    let before = Node().objectId
    let catalog = CollectPackageMonoItems(pkg, ci.typeManager, mangler)
    let after = Node().objectId
    @Expect(after - before - 1, 0)
    @Expect(refEq(pkg.monoCatalog.getOrThrow(), catalog))
    @Expect(pkg.genericInstantiatedDecls.isEmpty())
    let repeated = CollectPackageMonoItems(pkg, ci.typeManager, mangler)
    @Assert(repeated.items.size, catalog.items.size)
    for (i in 0..catalog.items.size) {
        @Expect(repeated.items[i].mangledName, catalog.items[i].mangledName)
        @Expect(refEq(repeated.items[i].genericDecl, catalog.items[i].genericDecl))
    }
    let actual = HashSet<String>()
    for (item in catalog.items) {
        @Expect(!item.instTy.HasGeneric())
        @Expect(refEq(catalog.Find(item.genericDecl, item.subst).getOrThrow(), item))
        @Expect(PartialInstantiation.GetInstantiatedDecl(item.genericDecl).isEmpty())
        let key = monoSignature(item.genericDecl, item.instTy, item.mangledName)
        @Expect(actual.add(key))
    }

    legacy.GenericInstantiatePackage(pkg)
    let expected = HashSet<String>()
    let reference = CHIRMangler(false)
    reference.CollectLocalDecls(reference.PrepareContextForPackage(pkg), pkg)
    for (root in pkg.genericInstantiatedDecls) {
        Walker(root, localVisits: true, visitPre: { node: Node =>
            if (node.TestAttr(Attribute.GENERIC)) { return VisitAction.SKIP_CHILDREN }
            if ((let Some(decl) <- (node as Decl)) && (decl.IsNominalDecl() || decl is FuncDecl)) {
                let ty = GetDeclTy(decl).getOrThrow()
                var original = PartialInstantiation.GetGeneralDecl(decl)
                // Generic methods of a specialized class have an intermediate,
                // partially instantiated declaration in the legacy manager.
                while (original.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
                    original = PartialInstantiation.GetGeneralDecl(original)
                }
                expected.add(monoSignature(original, ty, reference.Mangle(decl)))
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
    }
    @Expect(!expected.isEmpty())
    for (entry in expected) {
        if (!actual.contains(entry)) { println("missing from catalog: " + entry) }
        @Expect(actual.contains(entry))
    }
    for (entry in actual) {
        if (!expected.contains(entry)) { println("absent from legacy: " + entry) }
        @Expect(expected.contains(entry))
    }
    println("mono items=${actual.size} legacy=${expected.size} newASTNodes=${after - before - 1}")
    return catalog
}

@Test
class MonoCollectorTest {
    @TestCase
    func directAndRecursiveFunctions(): Unit {
        let catalog = checkParity("""
            func id<T>(x: T): T { x }
            func again<T>(x: T, stop: Bool): T {
                if (stop) { x } else { again<T>(x, true) }
            }
            func unused<T>(x: T): T { x }
            main(): Int64 { id<Int64>(again<Int64>(id<Int64>(3), true)) }
            """)
        @Expect(catalog.funcItems.size, 2)
    }

    @TestCase
    func transitiveGenericParity(): Unit {
        let catalog = checkParity("""
            import std.collection.{HashMap, ArrayList}
            func id<T>(x: T): T { x }
            func tag<T>(): Int64 { 1 }
            func wrap<T>(xs: Array<T>): Array<T> {
                let tagValue = tag<HashMap<String, ArrayList<T>>>()
                id<Array<T>>(xs)
            }
            main(): Int64 { wrap<Int64>([2])[0] + wrap<Array<Int64>>([[2]])[0][0] }
            """)
        var found = false
        for (item in catalog.funcItems) {
            if (item.genericDecl.identifier.Val() == "id") { found = true }
        }
        @Expect(found)
    }

    @TestCase
    func nominalMembersAndRecursiveNode(): Unit {
        let catalog = checkParity("""
            struct Box<T> {
                let value: T
                init(v: T) { value = v }
                func get(): T { value }
                func project<U>(other: U): U { other }
            }
            class Node<T> {
                func selfNode(): Node<T> { this }
            }
            enum Choice<T> { | Value(T)
                func number(): Int64 { 4 }
            }
            main(): Int64 {
                let n = Node<Int64>().selfNode()
                Box<Int64>(3).get() + Box<Bool>(true).project<Int64>(4) + Choice<Int64>.Value(2).number()
            }
            """)
        @Expect(catalog.nominalItems.size >= 3)
        for (item in catalog.funcItems) {
            if (item.genericDecl.identifier.Val() == "selfNode") {
                @Expect(item.ownerMono.getOrThrow().genericDecl.identifier.Val(), "Node")
            }
        }
    }

    @TestCase
    func constrainedExtend(): Unit {
        let catalog = checkParity("""
            interface Marker {}
            class Marked <: Marker {}
            class Plain {}
            class Holder<T> {}
            extend<T> Holder<T> where T <: Marker {
                func answer(): Int64 { 7 }
            }
            main(): Int64 {
                let unused = Holder<Plain>()
                Holder<Marked>().answer()
            }
            """)
        var extensions = 0
        for (item in catalog.nominalItems) {
            if (item.genericDecl is ExtendDecl) { extensions++ }
        }
        @Expect(extensions, 1)
    }

    @TestCase
    func interfaceCallSelectsImplementationExtend(): Unit {
        let catalog = checkParity("""
            interface Counted { func count(): Int64 }
            class Counter<T> {}
            extend<T> Counter<T> <: Counted { public func count(): Int64 { 2 } }
            func invoke<T>(x: T): Int64 where T <: Counted { x.count() }
            main(): Int64 { invoke(Counter<Int64>()) }
            """)
        var extensions = 0
        for (item in catalog.nominalItems) {
            if (item.genericDecl is ExtendDecl) { extensions++ }
        }
        @Expect(extensions, 1)
    }

    @TestCase
    func genericDefaultArgument(): Unit {
        let catalog = checkParity("""
            func choose<T>(x: T, fallback!: ?T = None): T { x }
            main(): Int64 { choose<Int64>(7) }
            """)
        @Expect(catalog.funcItems.size >= 2)
    }
}
