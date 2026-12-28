package cjcj::compiler_unittest.GenericInstantiation

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::compiler_unittest.{CompileSource, RequireFirstPackage}
import cjcj::frontend.CompileStage
import cjcj::mangle.CHIRMangler
import cjcj::option.OptimizationLevel
import cjcj::sema.GenericInstantiation.{CollectPackageMonoItems, InstantiationPolicy}

private func collectCalls(source: String, callerName: String): ArrayList<(MonoItem, MonoItem)> {
    let result = CompileSource(source, stage: CompileStage.DESUGAR_AFTER_SEMA)
    @Assert(result.ok)
    let pkg = RequireFirstPackage(result)
    let ci = result.instance.faithfulSemaInstance.getOrThrow()
    ci.globalOptions.optimizationLevel = OptimizationLevel.O2
    let mangler = CHIRMangler(false)
    mangler.CollectLocalDecls(mangler.PrepareContextForPackage(pkg), pkg)
    let catalog = CollectPackageMonoItems(pkg, ci.typeManager, mangler, policy: InstantiationPolicy(ci.globalOptions))
    let calls = ArrayList<(MonoItem, MonoItem)>()
    for (item in catalog.funcItems where item.genericDecl.identifier.Val() == callerName) {
        Walker(item.genericDecl, localVisits: true, visitPre: { n: Node =>
            if ((let Some(call) <- (n as CallExpr)) && (let Some(ref) <- call.baseFunc) &&
                (let Some(callee) <- catalog.FindCallee(ref, item.subst))) {
                calls.add((item, callee))
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
    }
    return calls
}

@Test
class ReentrantBindingsTest {
    @TestCase
    func arrayMapBindsConstructorAndCallbackToResultElement(): Unit {
        // The installed Array.map body need not call the indexed constructor.
        // Keep both calls visible in the same specialization, with T != U.
        let calls = collectCalls("""
            class Marker {}
            struct Row {
                let id: UInt32
                let ty: Marker
                init(id: UInt32, ty: Marker) { this.id = id; this.ty = ty }
            }
            extend<T> Array<T> {
                func mapByIndex<U>(transform: (T) -> U): Array<U> {
                    if (this.size == 0) { return this.map(transform) }
                    Array<U>(this.size, { i => transform(this[i]) })
                }
            }
            func ids(input: Array<Row>): Array<UInt32> { input.mapByIndex({ row => row.id }) }
            """, "mapByIndex")
        var count = 0
        var maps = 0
        for ((_, callee) in calls) {
            if (callee.genericDecl.identifier.Val() == "map") {
                let sig = (callee.instTy as FuncTy).getOrThrow()
                let callback = (sig.paramTys[0] as FuncTy).getOrThrow()
                @Expect(callback.paramTys[0].name, "Row")
                @Expect(callback.retTy.kind == TypeKind.TYPE_UINT32)
                @Expect(sig.retTy.typeArgs[0].kind == TypeKind.TYPE_UINT32)
                maps++
            }
            if (!IsInstanceConstructor(callee.genericDecl)) { continue }
            let owner = callee.ownerMono.getOrThrow().instTy
            if (owner.name != "Array") { continue }
            @Expect(owner.typeArgs[0].kind == TypeKind.TYPE_UINT32)
            let params = (callee.instTy as FuncTy).getOrThrow().paramTys
            @Expect((params[1] as FuncTy).getOrThrow().retTy.kind == TypeKind.TYPE_UINT32)
            count++
        }
        @Expect(maps, 1)
        @Expect(count, 1)
    }

    @TestCase
    func boxTransformCallsConstructorAndMethodOnResultBox(): Unit {
        let calls = collectCalls("""
            struct Box<A> {
                let value: A
                init(x: A) { value = x }
                func copy(): Box<A> { this }
                func transform<B>(f: (A) -> B): Box<B> { Box<B>(f(value)).copy() }
            }
            func test(x: Box<Int64>): Box<Bool> { x.transform({ v => v == 7 }) }
            """, "transform")
        var count = 0
        for ((_, callee) in calls where IsInstanceConstructor(callee.genericDecl) ||
            callee.genericDecl.identifier.Val() == "copy") {
            @Expect(callee.ownerMono.getOrThrow().instTy.typeArgs[0].kind == TypeKind.TYPE_BOOLEAN)
            count++
        }
        @Expect(count, 2)
    }

    @TestCase
    func recursiveCallUsesSwappedTypeArguments(): Unit {
        let calls = collectCalls("""
            struct Box<A> {
                let value: A
                init(value: A) { this.value = value }
                func recur<B>(b: B, stop: Bool): Unit {
                    if (!stop) { Box<B>(b).recur<A>(value, true) }
                }
            }
            func test(x: Box<Int64>): Unit { x.recur<Bool>(true, false) }
            """, "recur")
        var constructors = 0
        var recursive = 0
        for ((caller, callee) in calls) {
            let before = caller.ownerMono.getOrThrow().instTy.typeArgs[0]
            let after = (caller.instTy as FuncTy).getOrThrow().paramTys[0]
            @Expect(before.kind != after.kind)
            @Expect(refEq(callee.ownerMono.getOrThrow().instTy.typeArgs[0], after))
            if (IsInstanceConstructor(callee.genericDecl)) {
                constructors++
            } else {
                @Expect(refEq(callee.genericDecl, caller.genericDecl))
                @Expect(refEq((callee.instTy as FuncTy).getOrThrow().paramTys[0], before))
                recursive++
            }
        }
        @Expect(constructors, 2)
        @Expect(recursive, 2)
    }
}
