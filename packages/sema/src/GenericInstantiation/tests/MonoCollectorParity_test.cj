package cjcj::sema.GenericInstantiation.tests

import std.collection.*
import std.env.{getVariable, removeVariable, setVariable}
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::compiler_unittest.{CompileSource, RequireFirstPackage, TestCompileResult}
import cjcj::frontend.{CompileStage, CompilerInstance, CompilerInvocation, DiagnosticEngine}
import cjcj::driver.HostTripleInfo
import cjcj::utils.{FileUtil, GenerateRandomHexString}
import cjcj::incremental_compilation.SemanticInfo
import cjcj::sema.{CollectChangedStructTypes, CollectCompilerAddedDeclUsage, PerformRecursiveTypesElimination, TypeManager}
import cjcj::sema.Desugar.DesugarAfterInstantiation
import cjcj::mangle.CHIRMangler
import cjcj::option.{OptimizationLevel, OutputMode}
import cjcj::sema.GenericInstantiation.*

private func monoSignature(source: Decl, ty: Ty, name: String): String {
    return "${source.objectId} ${source.identifier.Val()} ${ty.objectId} ${ty.String()} ${name}"
}

private func checkParity(code: String): MonoCatalog {
    return checkParity(CompileSource(code, stage: CompileStage.DESUGAR_AFTER_SEMA))
}

private func checkParity(result: TestCompileResult,
    arenaOnlyItem!: (MonoCatalog) -> Option<MonoItem> = { _ => None }): MonoCatalog {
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
    @Expect(Node().objectId - after - 1, 0)
    @Assert(repeated.items.size, catalog.items.size)
    for (i in 0..catalog.items.size) {
        @Expect(repeated.items[i].mangledName, catalog.items[i].mangledName)
        @Expect(refEq(repeated.items[i].genericDecl, catalog.items[i].genericDecl))
    }
    let actual = HashSet<String>()
    for (item in catalog.items) {
        @Expect(!item.instTy.HasGeneric())
        @Expect(refEq(catalog.Find(item.genericDecl, item.subst).getOrThrow(), item))
        @Expect(catalog.FindByGenericDecl(item.genericDecl).any({ found => refEq(found, item) }))
        @Expect(catalog.FindByMangledName(item.mangledName).isSome())
        @Expect(PartialInstantiation.GetInstantiatedDecl(item.genericDecl).isEmpty())
        let key = monoSignature(item.genericDecl, item.instTy, item.mangledName)
        @Expect(actual.add(key))
    }

    let arenaOnlySignature = arenaOnlyItem(catalog).map({ item =>
        monoSignature(item.genericDecl, item.instTy, item.mangledName)
    })
    let beforeLegacy = Node().objectId
    legacy.GenericInstantiatePackage(pkg)
    let legacyAllocated = Node().objectId - beforeLegacy - 1
    @Expect(legacyAllocated > 0)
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
        let matched = expected.contains(entry) || arenaOnlySignature == Some(entry)
        if (!matched) { println("absent from legacy: " + entry) }
        @Expect(matched)
    }
    println("mono items=${actual.size} legacy=${expected.size} newASTNodes=${after - before - 1} " +
        "legacyASTNodes=${legacyAllocated}")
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

private func compileImportFixture(code: String, dir: String, name: String): TestCompileResult {
    let path = FileUtil.JoinPath(dir, name + ".cj")
    let _ = FileUtil.WriteToFile(path, code)
    let invocation = CompilerInvocation()
    let opts = invocation.globalOptions
    opts.cangjieHome = getVariable("CANGJIE_HOME").getOrThrow()
    opts.executablePath = opts.cangjieHome + "/bin/cjc"
    opts.host = HostTripleInfo()
    opts.target = HostTripleInfo()
    opts.srcFiles.add(path)
    opts.importPaths.add(dir)
    opts.outputMode = OutputMode.STATIC_LIB
    opts.output = dir + "/" + name + ".a"
    opts.disableCodeGen = true
    opts.optimizationLevel = OptimizationLevel.O2
    opts.SetCompilationCachedPath()
    opts.UpdateCachedDirName(name)
    let diag = DiagnosticEngine()
    let ci = CompilerInstance(invocation, diag)
    ci.buildTrie = false
    ci.importManager.getOrThrow().SetSourceCodeImportStatus(true)
    let ok = ci.Compile(stage: CompileStage.DESUGAR_AFTER_SEMA)
    return TestCompileResult(ok, diag, ci, ci.GetSourcePackages(), path)
}

private func checkImportedFrozenParity(libCode: String, useCode: String, expectedFunction: String): Unit {
    let dir = (getVariable("TMPDIR") ?? "/tmp") + "/mono-import-" + GenerateRandomHexString()
    let _ = FileUtil.CreateDirs(dir + "/")
    let lib = compileImportFixture(libCode, dir, "dep")
    @Assert(lib.ok)
    let data = lib.instance.ExportAST(false, RequireFirstPackage(lib))
    @Assert(FileUtil.WriteBufferToASTFile(dir + "/dep.cjo", data))
    let result = compileImportFixture(useCode, dir, "use")
    @Assert(result.ok)
    let pkg = RequireFirstPackage(result)
    let ci = result.instance.faithfulSemaInstance.getOrThrow()
    let legacy = GenericInstantiationManager(ci, result.instance.testManager.getOrThrow().GetImpl())
    legacy.ResetGenericInstantiationStage()
    let key = "CJCJ_ZERO_CLONE_GI"
    let previous = getVariable(key)
    let catalog = try {
        setVariable(key, "shadow")
        legacy.CollectShadowCatalog(pkg, ci).getOrThrow()
    } finally {
        if (let Some(value) <- previous) { setVariable(key, value) } else { removeVariable(key) }
    }
    @Expect(pkg.monoCatalog.isNone())
    @Assert(catalog.funcItems.any({ item => item.genericDecl.identifier.Val() == expectedFunction &&
        item.genericDecl.fullPackageName == "dep" }))
    legacy.GenericInstantiatePackage(pkg)
    legacy.VerifyShadowCatalog(pkg, catalog, ci)
}

private func findMemberAccess(result: TestCompileResult, name: String): MemberAccess {
    let access = Box<Option<MemberAccess>>(None)
    Walker(RequireFirstPackage(result).files[0], localVisits: true, visitPre: { node: Node =>
        if ((let Some(member) <- (node as MemberAccess)) && member.field.Val() == name) {
            access.value = member
            return VisitAction.STOP_NOW
        }
        VisitAction.WALK_CHILDREN
    }).Walk()
    return access.value.getOrThrow()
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
    func firstFileExtendParity(): Unit {
        let result = CompileSource("""
            class Holder<T> {}
            extend<T> Holder<T> { func first(): Int64 { 1 } }
            extend Holder<Int64> { func second(): Int64 { 2 } }
            main(): Int64 { Holder<Int64>().first() }
            """, stage: CompileStage.DESUGAR_AFTER_SEMA)
        @Assert(result.ok)
        let pkg = RequireFirstPackage(result)
        let first = pkg.files[0]
        let sourceExtends = first.decls.toArray().filter({ decl => decl is ExtendDecl && decl.GetGeneric().isNone() })
        @Assert(sourceExtends.size, 1)
        let ext = (sourceExtends[0] as ExtendDecl).getOrThrow()
        let sourceMangler = CHIRMangler(false)
        sourceMangler.CollectLocalDecls(sourceMangler.PrepareContextForPackage(pkg), pkg)
        let sourceName = sourceMangler.Mangle(ext)
        let ci = result.instance.faithfulSemaInstance.getOrThrow()
        ci.globalOptions.optimizationLevel = OptimizationLevel.O2
        let unprepared = CollectPackageMonoItems(pkg, ci.typeManager, CHIRMangler(false),
            policy: InstantiationPolicy(ci.globalOptions))
        let catalog = checkParity(result)
        let reference = CHIRMangler(false)
        let ctx = reference.PrepareContextForPackage(pkg)
        reference.CollectLocalDecls(ctx, pkg)
        @Expect(ctx.GetIndexOfExtend(first, ext).getOrThrow(), 0)
        @Expect(reference.Mangle(ext), sourceName)
        let items = catalog.nominalItems.toArray().filter({ item => item.genericDecl is ExtendDecl })
        @Assert(items.size, 1)
        let clone = (PartialInstantiation.GetInstantiatedDecl(items[0].genericDecl)[0] as ExtendDecl).getOrThrow()
        @Expect(ctx.GetIndexOfExtend(first, clone).getOrThrow(), 1)
        @Expect(items[0].mangledName, reference.Mangle(clone))
        @Expect(items[0].mangledName != sourceName)
        @Expect(unprepared.Find(items[0].genericDecl, items[0].subst).getOrThrow().mangledName, items[0].mangledName)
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
        let result = CompileSource("""
            interface Counted { func count(): Int64 }
            class Counter<T> {}
            extend<T> Counter<T> <: Counted { public func count(): Int64 { 2 } }
            func invoke<T>(x: T): Int64 where T <: Counted { x.count() }
            main(): Int64 { invoke(Counter<Int64>()) }
            """, stage: CompileStage.DESUGAR_AFTER_SEMA)
        @Assert(result.ok)
        let call = findMemberAccess(result, "count")
        let catalog = checkParity(result)
        let invoke = catalog.funcItems.toArray().filter({ item => item.genericDecl.identifier.Val() == "invoke" })[0]
        let impl = catalog.FindResolvedMethod(call, invoke.subst).getOrThrow()
        @Expect(impl.outerDecl.getOrThrow() is ExtendDecl)
        var extensions = 0
        for (item in catalog.nominalItems) {
            if (item.genericDecl is ExtendDecl) { extensions++ }
        }
        @Expect(extensions, 1)
    }

    @TestCase
    func recordsNonExposedVirtualCall(): Unit {
        let result = CompileSource("""
            interface Counted { func count(): Int64 }
            struct Counter <: Counted { public func count(): Int64 { 2 } }
            func invoke(x: Counted): Int64 { x.count() }
            func identity<T>(x: T): T { x }
            main(): Int64 { identity(invoke(Counter())) }
            """, stage: CompileStage.DESUGAR_AFTER_SEMA)
        @Assert(result.ok)
        let call = findMemberAccess(result, "count")
        let target = call.GetTarget().getOrThrow()
        @Assert(!call.isExposedAccess && !target.TestAttr(Attribute.GENERIC) && IsVirtualMember(target))
        let catalog = checkParity(result)
        @Expect(refEq(catalog.FindResolvedMethod(call, TypeSubst()).getOrThrow(), target))
    }

    @TestCase
    func virtualResolutionUsesMatchedParent(): Unit {
        let result = CompileSource("""
            interface Reader<T> { static func read(x: T): Int64 }
            open class Both <: Reader<Int64> & Reader<Bool> {
                public static func read(x: Int64): Int64 { x }
                public static func read(x: Bool): Int64 { 0 }
            }
            func invoke<T, U>(x: U): Int64 where T <: Reader<U> { T.read(x) }
            main(): Int64 { invoke<Both, Int64>(7) + invoke<Both, Bool>(true) }
            """, stage: CompileStage.DESUGAR_AFTER_SEMA)
        @Assert(result.ok)
        let call = findMemberAccess(result, "read")
        @Assert(call.matchedParentTy.isSome())
        let catalog = checkParity(result)
        let invocations = catalog.funcItems.toArray().filter({ item => item.genericDecl.identifier.Val() == "invoke" })
        @Assert(invocations.size, 2)
        for (item in invocations) {
            let impl = catalog.FindResolvedMethod(call, item.subst).getOrThrow()
            @Expect(impl.outerDecl.getOrThrow().identifier.Val(), "Both")
            let expected = (item.instTy as FuncTy).getOrThrow().paramTys[0]
            let actual = (impl.GetTy().getOrThrow() as FuncTy).getOrThrow().paramTys[0]
            @Expect(refEq(actual, expected))
        }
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

    @TestCase
    func discoversImportedTypeExtendInSpecialization(): Unit {
        let result = CompileSource("""
            import std.collection.ArrayList
            extend<T> ArrayList<T> {
                func probe(): Int64 { 7 }
            }
            extend<T> CPointer<T> where T <: CType {
                func probePointer(): Int64 { 2 }
            }
            func indirect<T>(x: ArrayList<T>): Int64 { x.probe() }
            func pointer<T>(x: CPointer<T>): Int64 where T <: CType { x.probePointer() }
            public func usePointer(x: CPointer<Int64>): Int64 { pointer(x) }
            main(): Int64 { indirect(ArrayList<Int64>()) }
            """, stage: CompileStage.DESUGAR_AFTER_SEMA)
        @Assert(result.ok)
        result.instance.faithfulSemaInstance.getOrThrow().typeManager.ClearRecordUsedExtends()
        let catalog = checkParity(result)
        @Expect(catalog.funcItems.any({ item => item.genericDecl.identifier.Val() == "probe" }))
        @Expect(catalog.funcItems.any({ item => item.genericDecl.identifier.Val() == "probePointer" }))
    }

    @TestCase
    func exposedDiamondDefault(): Unit {
        let result = CompileSource("""
            interface Root {
                func value(): Int64
                func value(this @local?): Int64 { 0 }
                func project<U>(x: U): U
            }
            interface Left <: Root {}
            interface Right <: Root { func value(this @local?): Int64 { 1 } }
            struct Leaf <: Left & Right {
                public func value(): Int64 { 2 }
                public func project<U>(x: U): U { x }
            }
            func read<T>(x: T @local?): Int64 where T <: Right { x.value() }
            func projectLeaf<T>(x: T): Int64 where T <: Right { x.project<Int64>(7) }
            main(): Int64 {
                let _ = Leaf().project<Bool>(true)
                read(Leaf()) + projectLeaf(Leaf())
            }
            """, localMode: true, stage: CompileStage.DESUGAR_AFTER_SEMA)
        @Assert(result.ok)
        let exposed = HashMap<String, MemberAccess>()
        Walker(RequireFirstPackage(result).files[0], visitPre: { n: Node =>
            if ((let Some(ma) <- (n as MemberAccess)) && ma.isExposedAccess) { exposed[ma.field.Val()] = ma }
            VisitAction.WALK_CHILDREN
        }).Walk()
        @Assert(exposed.contains("value") && exposed.contains("project"))
        // The legacy collector omits the specialization reached through Right.
        let catalog = checkParity(result, arenaOnlyItem: { found =>
            let caller = found.funcItems.toArray()
                .filter({ item => item.genericDecl.identifier.Val() == "projectLeaf" })[0]
            found.FindCallee(exposed["project"], caller.subst)
        })
        for (item in catalog.funcItems) {
            let fn = item.genericDecl.identifier.Val()
            if (fn == "read" || fn == "projectLeaf") {
                let field = if (fn == "read") { "value" } else { "project" }
                let impl = catalog.FindResolvedMethod(exposed[field], item.subst).getOrThrow()
                @Expect(impl.outerDecl.getOrThrow().identifier.Val(), if (fn == "read") { "Right" } else { "Leaf" })
            }
        }
        let projectTypes = ArrayList<TypeKind>()
        for (item in catalog.funcItems where item.genericDecl.identifier.Val() == "project") {
            @Expect(item.genericDecl.outerDecl.getOrThrow().identifier.Val(), "Leaf")
            projectTypes.add((item.instTy as FuncTy).getOrThrow().retTy.kind)
        }
        @Expect(projectTypes.size, 2)
        @Expect(projectTypes.contains(TypeKind.TYPE_BOOLEAN))
        @Expect(projectTypes.contains(TypeKind.TYPE_INT64))
    }

    @TestCase
    func propertyAccessors(): Unit {
        let catalog = checkParity("""
            class Cell<T> {
                var stored: T
                init(x: T) { stored = x }
                public mut prop value: T { get() { stored } set(x) { stored = x } }
            }
            main(): Int64 { let c = Cell<Int64>(1); c.value = 2; c.value }
            """)
        var getters = 0
        var setters = 0
        for (item in catalog.funcItems) {
            let fn = (item.genericDecl as FuncDecl).getOrThrow()
            if (fn.propDecl.isSome()) {
                if (fn.isGetter) { getters++ } else { setters++ }
            }
        }
        @Expect(getters, 1)
        @Expect(setters, 1)
    }

    @TestCase
    func importedFrozenLocalFunctionParity(): Unit {
        checkImportedFrozenParity("""
            package dep
            @Frozen
            public func wrap<T>(x: T): T {
                func localValue(y: T): T { y }
                localValue(x)
            }
            """, "import dep.*\nmain(): Int64 { wrap<Int64>(7) }", "localValue")
    }

    @TestCase
    func importedFrozenExtendMethodParity(): Unit {
        checkImportedFrozenParity("""
            package dep
            public struct Token { public init() {} }
            extend Token {
                @Frozen
                private func project<T>(x: T): T { x }
                @Frozen
                public func dispatch<T>(x: T): T { this.project<T>(x) }
            }
            """, "import dep.*\nmain(): Int64 { Token().dispatch<Int64>(7) }", "project")
    }

    @TestCase
    func importedDefaultHelperAndConst(): Unit {
        let dir = (getVariable("TMPDIR") ?? "/tmp") + "/mono-import-" + GenerateRandomHexString()
        let _ = FileUtil.CreateDirs(dir + "/")
        let lib = compileImportFixture("""
            package dep
            public const func seed(): Int64 { 7 }
            @Frozen
            public func id<T>(x: T): T { x }
            @Frozen
            public func read(x!: Int64 = id<Int64>(seed())): Int64 { x }
            """, dir, "dep")
        @Assert(lib.ok)
        let data = lib.instance.ExportAST(false, RequireFirstPackage(lib))
        @Assert(FileUtil.WriteBufferToASTFile(dir + "/dep.cjo", data))
        let result = compileImportFixture("import dep.*\nmain(): Int64 { read() }", dir, "use")
        let catalog = checkParity(result)
        @Expect(catalog.funcItems.any({ item => item.genericDecl.identifier.Val() == "id" }))
        @Expect(catalog.usedSrcImportedDecls.any({ decl => decl.TestAttr(Attribute.HAS_INITIAL) }))
        @Expect(catalog.usedSrcImportedDecls.any({ decl => decl.IsConst() }))
    }

    @TestCase
    func frozenMangledAliases(): Unit {
        let result = CompileSource("""
            func plain(buf: Array<Byte>): Unit {
                unsafe { let p: CPointerHandle<Byte> = acquireArrayRawData(buf); releaseArrayRawData(p) }
            }
            func localHandle(buf: Array<Byte> @local?): Unit {
                unsafe {
                    let p: CPointerHandle<Byte> @local? = acquireArrayRawData(buf)
                    releaseArrayRawData(p)
                }
            }
            main() { let a = [1u8]; plain(a); localHandle(a) }
            """, localMode: true, stage: CompileStage.DESUGAR_AFTER_SEMA)
        let catalog = checkParity(result)
        var aliases = 0
        for (item in catalog.funcItems where item.genericDecl.identifier.Val() == "acquireArrayRawData") {
            if (let Some(first) <- catalog.aliasMap.get(MonoKey(item.genericDecl, item.subst))) {
                @Expect(!SameDecl(first.genericDecl, item.genericDecl))
                @Expect(refEq(catalog.FindByMangledName(item.mangledName).getOrThrow(), first))
                aliases++
            }
        }
        @Expect(aliases, 1)
    }

    @TestCase
    func privateTypesInAnotherFile(): Unit {
        let result = CompileSource("""
            private class Token<T> {}
            private class Reader {
                func read<T>(x: T): ?T { Some(x) }
            }
            main() { let _ = Reader().read(Token<Int64>()) }
            """, stage: CompileStage.DESUGAR_AFTER_SEMA)
        @Assert(result.ok)
        let pkg = RequireFirstPackage(result)
        let first = File()
        first.fileName = "Inst.cj"
        first.curPackage = pkg
        pkg.files.add(first, at: 0)
        let _ = checkParity(result)
    }

    @TestCase
    func catalogOnlyImportAndIncrementalUsage(): Unit {
        let tm = TypeManager()
        let pkg = Package("consumer")
        pkg.files.add(File())
        let argument = ClassDecl()
        argument.rawMangleName = "Foreign"
        argument.EnableAttr(Attribute.IMPORTED)
        let argTy = tm.GetClassTy(argument, [])
        argument.SetTy(argTy)
        let storage = StructDecl()
        storage.EnableAttr(Attribute.IMPORTED)
        let param = tm.GetGenericsTy(GenericParamDecl())
        storage.SetTy(tm.GetStructTy(storage, [param]))
        let inst = tm.GetStructTy(storage, [argTy])
        let catalog = MonoCatalog()
        catalog.Add(MonoItem(storage, TypeSubst([(param, argTy)]), "StorageForeign", inst, None))
        let helper = FuncDecl()
        let unused = FuncDecl()
        for (fn in [helper, unused]) {
            fn.EnableAttr(Attribute.SRC_IMPORTED)
            pkg.srcImportedNonGenericDecls.add(fn)
            pkg.inlineFuncDecls.add(fn)
        }
        catalog.usedSrcImportedDecls.add(helper)
        pkg.monoCatalog = catalog
        let changed = HashSet<Decl>()
        changed.add(storage)
        @Expect(CollectChangedStructTypes(pkg, changed).contains(inst))
        DesugarAfterInstantiation(tm, ArrayList<PackageDecl>(), pkg, implicitUsedDecls: ArrayList<Decl>())
        @Expect(argument.isUsedImports && storage.isUsedImports)
        @Expect(pkg.srcImportedNonGenericDecls.size, 1)
        @Expect(pkg.inlineFuncDecls.size, 1)
        @Expect(refEq(pkg.inlineFuncDecls[0], helper))
        @Expect(!unused.TestAttr(Attribute.SRC_IMPORTED))
        let usage = SemanticInfo()
        CollectCompilerAddedDeclUsage(pkg, usage)
        @Expect(usage.compilerAddedUsages["Foreign"].contains("StorageForeign"))
    }

    @TestCase
    func recursiveGenericEnumBoxesOnlyConcreteTypes(): Unit {
        let result = CompileSource("""
            enum Chain<T> { | End | More(Link<T>) }
            struct Link<T> {
                let next: Chain<T>
                init(x: Chain<T>) { next = x }
            }
            main() { let x = Link<Int64>(Chain<Int64>.End) }
            """, stage: CompileStage.DESUGAR_AFTER_SEMA)
        @Assert(result.ok)
        let pkg = RequireFirstPackage(result)
        let ci = result.instance.faithfulSemaInstance.getOrThrow()
        ci.globalOptions.optimizationLevel = OptimizationLevel.O2
        let catalog = CollectPackageMonoItems(pkg, ci.typeManager, CHIRMangler(false), policy: InstantiationPolicy(ci.globalOptions))
        let packages = ArrayList<PackageDecl>()
        packages.add(PackageDecl(pkg))
        let link = (pkg.files[0].decls[1] as StructDecl).getOrThrow()
        let field = link.GetMemberDecls()[0]
        let genericField = field.GetTy().getOrThrow()
        PerformRecursiveTypesElimination(packages, ci.typeManager)
        var boxed = 0
        for (item in catalog.nominalItems where item.genericDecl is EnumDecl) {
            if ((item.instTy as EnumTy).getOrThrow().hasCorrespondRefEnumTy) { boxed++ }
        }
        @Expect(boxed, 1)
        @Expect(refEq(field.GetTy().getOrThrow(), genericField))
        @Expect(genericField.HasGeneric())
        @Expect(!(genericField as EnumTy).getOrThrow().hasCorrespondRefEnumTy)
    }
}
