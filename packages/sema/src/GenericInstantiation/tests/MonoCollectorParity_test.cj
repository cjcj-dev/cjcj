package cjcj::sema.GenericInstantiation.tests

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::compiler_unittest.{CompileSource, RequireFirstPackage, TestCompileResult}
import cjcj::frontend.CompileStage
import cjcj::mangle.CHIRMangler
import cjcj::option.OptimizationLevel
import cjcj::sema.GenericInstantiation.*

private func monoSignature(source: Decl, ty: Ty, name: String): String {
    return "${source.objectId} ${source.identifier.Val()} ${ty.objectId} ${ty.String()} ${name}"
}

private func checkParity(code: String): MonoCatalog {
    return checkParity(CompileSource(code, stage: CompileStage.DESUGAR_AFTER_SEMA))
}

private func checkParity(result: TestCompileResult): MonoCatalog {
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
                // A method or local function may first have been copied as part
                // of its enclosing specialization and then specialized itself.
                while (IsInDeclWithAttribute(original, Attribute.GENERIC_INSTANTIATED)) {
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

// Sample the call stack when the collector visits this type's layout.
private class StackDepthTy <: Ty {
    var depth = 0

    init() { super(TypeKind.TYPE_UNIT) }

    public override prop typeArgs: ArrayList<Ty> {
        get() {
            if (depth == 0) { depth = Exception().getStackTrace().size }
            return super.typeArgs
        }
    }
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
    func deepAcyclicGenericChain(): Unit {
        let count = 400
        let source = ArrayList<String>()
        for (i in 0..count - 1) {
            source.add("func f${i}<T>(x: T): T { f${i + 1}<T>(x) }")
        }
        source.add("func f${count - 1}<T>(x: T): T { x }")
        source.add("main(): Int64 { f0<Int64>(1) }")
        let code = String.join(source.toArray(), delimiter: "\n")
        let result = CompileSource(code, stage: CompileStage.DESUGAR_AFTER_SEMA)
        @Assert(result.ok)
        let pkg = RequireFirstPackage(result)
        let ci = result.instance.faithfulSemaInstance.getOrThrow()
        ci.globalOptions.optimizationLevel = OptimizationLevel.O2
        let mangler = CHIRMangler(false)
        mangler.CollectLocalDecls(mangler.PrepareContextForPackage(pkg), pkg)
        let first = StackDepthTy()
        let last = StackDepthTy()
        let decls = pkg.files[0].decls
        (decls[0] as FuncDecl).getOrThrow().funcBody.getOrThrow().SetTy(first)
        (decls[count - 1] as FuncDecl).getOrThrow().funcBody.getOrThrow().SetTy(last)
        let before = Node().objectId
        let catalog = CollectPackageMonoItems(pkg, ci.typeManager, mangler,
            policy: InstantiationPolicy(ci.globalOptions))
        let after = Node().objectId
        @Expect(after - before - 1, 0)
        println("chain items=${catalog.items.size} stack depths=${first.depth},${last.depth} newASTNodes=${after - before - 1}")
        @Assert(first.depth > 0)
        @Expect(last.depth, first.depth)
        @Assert(catalog.items.size, count)
        for (i in 0..count) {
            @Expect(catalog.items[i].genericDecl.identifier.Val(), "f${i}")
        }
    }

    @TestCase
    func nestedLexicalGenericParity(): Unit {
        let catalog = checkParity("""
            func outer<T>(x: T): T {
                func inner<U>(a: T, b: U): T { a }
                inner<Int64>(inner<Bool>(x, true), 0)
            }
            main(): Int64 { if (outer<Bool>(true)) { outer<Int64>(7) } else { 0 } }
            """)
        @Expect(catalog.funcItems.size, 6)
        var checked = 0
        for (item in catalog.funcItems where item.genericDecl.identifier.Val() == "inner") {
            @Expect(item.subst.entries.size, 2)
            let signature = (item.instTy as FuncTy).getOrThrow()
            @Expect(refEq(signature.retTy, signature.paramTys[0]))
            if (signature.retTy.kind == TypeKind.TYPE_INT64 && signature.paramTys[1].kind == TypeKind.TYPE_BOOLEAN) {
                checked++
            }
        }
        @Expect(checked, 1)
    }

    @TestCase
    func indirectLocalGenericOrdinalParity(): Unit {
        let catalog = checkParity("""
            func outer<T>(x: T): T {
                func inner<U>(a: T, b: U): T { a }
                func via<V>(a: T, b: V): T { inner<Int64>(a, 0) }
                let y = via<Bool>(x, true)
                inner<Bool>(y, true)
            }
            main(): Int64 { outer<Int64>(7) }
            """)
        @Expect(catalog.funcItems.size, 4)
    }

    @TestCase
    func sameNamedFileExtendParity(): Unit {
        let result = CompileSource("""
            class Holder<T> {}
            extend<T> Holder<T> { func first(): Int64 { 1 } }
            extend Holder<Int64> { func second(): Int64 { 2 } }
            main(): Int64 { Holder<Int64>().first() }
            """, stage: CompileStage.DESUGAR_AFTER_SEMA)
        @Assert(result.ok)
        let pkg = RequireFirstPackage(result)
        let first = pkg.files[0]
        // CompileSource type-checks one file. Place its concrete extend in a
        // same-named file before either implementation builds a mangler context.
        let later = File()
        later.fileName = first.fileName
        later.curPackage = pkg
        pkg.files.add(later)
        var pos = 0
        while (!(first.decls[pos] is ExtendDecl && first.decls[pos].GetGeneric().isNone())) { pos++ }
        let ext = (first.decls[pos] as ExtendDecl).getOrThrow()
        first.decls.remove(at: pos)
        later.decls.add(ext)
        Walker(ext, localVisits: true, visitPre: { node: Node =>
            node.curFile = later
            VisitAction.WALK_CHILDREN
        }).Walk()

        let catalog = checkParity(result)
        let reference = CHIRMangler(false)
        let ctx = reference.PrepareContextForPackage(pkg)
        reference.CollectLocalDecls(ctx, pkg)
        @Expect(ctx.GetIndexOfExtend(later, ext).getOrThrow(), 0)
        var checked = 0
        for (item in catalog.nominalItems where item.genericDecl is ExtendDecl) {
            let clone = (PartialInstantiation.GetInstantiatedDecl(item.genericDecl)[0] as ExtendDecl).getOrThrow()
            @Expect(ctx.GetIndexOfExtend(first, clone).getOrThrow(), 1)
            @Expect(item.mangledName, reference.Mangle(clone))
            checked++
        }
        @Expect(checked, 1)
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
    func localDefaultHelperCapturesOuterType(): Unit {
        let catalog = checkParity("""
            func outer<T>(x: T): T {
                func inner<U>(a: T, b: U, fallback!: ?T = None): T { a }
                inner<Bool>(x, true)
            }
            main(): Int64 { outer<Int64>(7) }
            """)
        var helpers = 0
        for (item in catalog.funcItems where item.genericDecl.identifier.Val() == "fallback.2") {
            let signature = (item.instTy as FuncTy).getOrThrow()
            @Expect(signature.paramTys[0].kind == TypeKind.TYPE_INT64)
            @Expect(signature.paramTys[1].kind == TypeKind.TYPE_BOOLEAN)
            @Expect(signature.retTy.typeArgs[0].kind == TypeKind.TYPE_INT64)
            helpers++
        }
        @Expect(helpers, 1)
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
