package cjcj::chir.opt

import cjcj::chir.*
import cjcj::basic.{Linkage as BasicLinkage, LinkageToInt as BasicLinkageIndex}
import cjcj::option.OptimizationLevel
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private class ArenaIteratorDispatchFixture {
    let f: OptPackageFixture
    let interfaceBinder: ChirTypeId
    let iteratorBinder: ChirTypeId
    let rawInterface: ChirTypeId
    let rawIterator: ChirTypeId
    let interfaceId: DefId
    let iteratorId: DefId
    let slot: FuncId

    init(pkgName!: String = "phase5d") {
        f = OptPackageFixture(pkgName: pkgName)
        let types = f.types
        var binder = TypeSlot()
        binder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        binder.binderId = 0
        binder.nameId = types.strings.Intern("I")
        interfaceBinder = types.InternType(binder, [])
        binder.binderId = 1
        binder.nameId = types.strings.Intern("T")
        iteratorBinder = types.InternType(binder, [])
        interfaceId = types.ReadType(f.Nominal("Iterator", interfaceDef: true)).defId
        rawInterface = f.Ty(TypeKind.TYPE_CLASS, def: interfaceId, args: [interfaceBinder])
        var iface = types.ReadDefinition(interfaceId)
        iface.typeId = rawInterface
        iface.genericParams = types.StoreDeclarationIds([interfaceBinder])
        types.SetDefinition(interfaceId, iface)

        iteratorId = types.ReadType(f.Nominal("ArrayIterator", attrs: ArenaAttr(Attribute.VIRTUAL))).defId
        rawIterator = f.Ty(TypeKind.TYPE_CLASS, def: iteratorId, args: [iteratorBinder])
        var iterator = types.ReadDefinition(iteratorId)
        iterator.typeId = rawIterator
        iterator.genericParams = types.StoreDeclarationIds([iteratorBinder])
        iterator.parents = types.StoreDeclarationIds([f.Ty(TypeKind.TYPE_CLASS, def: interfaceId, args: [iteratorBinder])])
        types.SetDefinition(iteratorId, iterator)
        slot = f.Decl("next", [ArenaOptRef(types, rawInterface)], f.int, owner: interfaceId,
            attrs: ArenaAttr(Attribute.ABSTRACT))
    }

    func Interface(arg: ChirTypeId): ChirTypeId { f.Ty(TypeKind.TYPE_CLASS, def: interfaceId, args: [arg]) }
    func Iterator(arg: ChirTypeId): ChirTypeId { f.Ty(TypeKind.TYPE_CLASS, def: iteratorId, args: [arg]) }
    func Table(impl: FuncId): Unit { f.Table(rawIterator, Interface(iteratorBinder), slot, impl) }
}

private func ArenaDevirtTestAllocate(fn: OptBodyFixture, typeId: ChirTypeId): ValId {
    let value = fn.Value(ArenaOptRef((fn.body.Types() as ChirTypeArena).getOrThrow(), typeId))
    fn.body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: value, payload: [UInt64(typeId)])
    return value
}

private func ArenaDevirtTestCast(fn: OptBodyFixture, value: ValId, to: ChirTypeId): ValId {
    let result = fn.Value(to)
    fn.body.AppendExpr(fn.entry, ExprKind.CLASS_STATIC_CAST, [value], result: result)
    return result
}

private func ArenaDevirtTestOverride(f: OptPackageFixture, cls: ChirTypeId, parent: ChirTypeId, slot: FuncId): FuncId {
    let method = f.Fn(f.types.ReadString(f.types.ReadFunction(slot).sourceName),
        params: [ArenaOptRef(f.types, cls), f.int], ret: f.int, owner: f.types.ReadType(cls).defId)
    method.Exit(method.entry, args: [method.params[1]])
    method.Verify()
    f.Table(cls, parent, slot, method.id)
    return method.id
}

@Test
class ArenaDevirtPerfTest {
    @TestCase
    func exactFactoryReturnRequiresInternalLinkage(): Unit {
        let f = OptPackageFixture()
        let iface = f.Nominal("Collection", interfaceDef: true)
        let cls = f.Nominal("Keys", parents: [iface])
        let ref = ArenaOptRef(f.types, iface)
        let factory = f.Fn("keys", ret: ref)
        let allocation = ArenaDevirtTestAllocate(factory, cls)
        factory.Exit(factory.entry, args: [ArenaDevirtTestCast(factory, allocation, ref)])
        factory.Verify()

        let caller = f.Fn("collect", ret: ref)
        let result = caller.Value(ref)
        caller.Apply(caller.entry, factory.id, result: result)
        caller.Exit(caller.entry, args: [result])
        caller.Verify()

        for (linkage in [BasicLinkage.INTERNAL, BasicLinkage.EXTERNAL]) {
            var row = f.types.ReadFunction(factory.id)
            row.linkage = UInt8(BasicLinkageIndex(linkage))
            f.types.SetFunction(factory.id, row)
            let facts = ArenaTypeAnalysis(caller.body, subtypes: HashMap<UInt64, Bool>(),
                factoryReturns: ArenaFactoryReturns(f.pkg))
            @Expect(facts.ConcreteType(result), if (linkage == BasicLinkage.INTERNAL) { cls } else { ARENA_INVALID_ID })
        }
    }

    @TestCase
    func guardedInterfaceCallsKeepFallbackAndMergeResults(): Unit {
        CheckGuardedDispatch(2, true, 2)
        CheckGuardedDispatch(4, true, 4)
    }

    @TestCase
    func guardedOverridesKeepBaseDispatchAndRequireLocalFinalLeaves(): Unit {
        CheckGuardedDispatch(2, true, 2, classRoot: true)
        CheckGuardedDispatch(2, false, 0, classRoot: true)
        CheckGuardedDispatch(2, true, 0, classRoot: true, openLeaf: true)
        CheckGuardedDispatch(2, true, 0, classRoot: true, foreignLeaf: true)
    }

    @TestCase
    func guardedSingleUseDispatcherInlinesIntoCaller(): Unit {
        CheckGuardedDispatch(4, true, 4, inlineCaller: true)
    }

    // Open world: a single visible implementor gets an exact TypeInfo guard
    // (GET_RTTI == GET_RTTI_STATIC, one pointer compare) with the original
    // INVOKE as the miss path, so receivers of other (possibly external)
    // subtypes still dispatch virtually.
    @TestCase
    func openWorldGuardsTheSingleLocalImplementorAndKeepsFallback(): Unit {
        CheckGuardedDispatch(1, false, 1)
        CheckGuardedDispatch(1, false, 1, classRoot: true)
        CheckGuardedDispatch(1, false, 1, openLeaf: true)
        CheckGuardedDispatch(1, false, 1, classRoot: true, openLeaf: true)
    }

    // The TRY_INVOKE is the first candidate, so it takes one of the eight
    // open-world guard slots; its handler survives on both the arm and the
    // fallback.
    @TestCase
    func openWorldGuardsStopAtEightIncludingExceptionalEdges(): Unit {
        let f = OptPackageFixture()
        f.pkg.nativeTypeGuards = true
        let root = f.Nominal("Op", interfaceDef: true)
        let ref = ArenaOptRef(f.types, root)
        let slot = f.Decl("eval", [ref, f.int], f.int, owner: f.types.ReadType(root).defId)
        let cls = f.Nominal("Impl", parents: [root])
        let method = f.Fn("eval", params: [ArenaOptRef(f.types, cls), f.int], ret: f.int,
            owner: f.types.ReadType(cls).defId)
        let caller = f.Fn("apply", params: [ref, f.int], ret: f.int)
        method.Exit(method.entry, args: [method.params[1]])
        method.Verify()
        f.Table(cls, root, slot, method.id)
        let normal = caller.Block()
        let handler = caller.Block()
        caller.body.SetCatchTypes(handler, [f.int])
        let payload = [0u64, UInt64(ref), 0u64, 1u64, 0u64]
        let value = caller.Value(f.int)
        let exceptional = caller.body.AppendExpr(caller.entry, ExprKind.TRY_INVOKE,
            [caller.Ref(slot), caller.params[0], caller.params[1], caller.Target(normal), caller.Target(handler)],
            result: value, payload: payload)
        var last = value
        for (_ in 0..9) {
            let previous = last
            last = caller.Value(f.int)
            caller.body.AppendExpr(normal, ExprKind.INVOKE, [caller.Ref(slot), caller.params[0], previous],
                result: last, payload: payload)
        }
        caller.Exit(normal, args: [last])
        caller.Exit(handler, args: [caller.params[1]])
        caller.Verify()
        ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, jobs: 1, inlineDirect: true)
        @Expect(caller.Count(ExprKind.GET_RTTI), 8)
        @Expect(caller.Count(ExprKind.APPLY), 7)
        @Expect(caller.Count(ExprKind.TRY_APPLY), 1)
        @Expect(caller.Count(ExprKind.INVOKE), 9)
        @Expect(caller.Count(ExprKind.TRY_INVOKE), 1)
        @Expect(ArenaKind(caller.body, exceptional), ExprKind.TRY_INVOKE)
        @Expect(caller.body.Operand(exceptional, 4), caller.Target(handler))
        @Expect(caller.body.Operand(caller.First(ExprKind.TRY_APPLY), 4), caller.Target(handler))
        caller.Verify()
    }

    // Closed world: a TRY_INVOKE over two to four final local leaves becomes
    // one GET_RTTI, a TRY_APPLY per leaf and the original TRY_INVOKE as the
    // miss path. Every call keeps the original handler; the normal edge goes
    // straight to the original successor for a dead result, or through a
    // per-call STORE block and a LOAD join for a used one.
    @TestCase
    func guardedTryInvokeKeepsHandlerAndMergesNormalEdge(): Unit {
        CheckGuardedTryDispatch(2, true)
        CheckGuardedTryDispatch(4, true)
        CheckGuardedTryDispatch(3, false)
        CheckGuardedTryDispatch(5, true, guarded: false)
    }

    // The production pipeline also inlines the TRY_APPLY arms and the
    // single-use dispatcher; both bodies must stay valid with the handler.
    @TestCase
    func guardedTryInvokeDispatcherInlinesIntoCaller(): Unit {
        CheckGuardedTryDispatch(2, true, inlineCaller: true)
        CheckGuardedTryDispatch(3, false, inlineCaller: true)
    }

    private func CheckGuardedTryDispatch(count: Int64, used: Bool, guarded!: Bool = true,
        inlineCaller!: Bool = false, closedWorld!: Bool = true, foreignRoot!: Bool = false): Unit {
        let f = OptPackageFixture()
        f.pkg.nativeTypeGuards = true
        let root = f.Nominal("Op", interfaceDef: true, pkgName: if (foreignRoot) { "other" } else { f.pkg.name })
        let ref = ArenaOptRef(f.types, root)
        let slot = f.Decl("eval", [ref, f.int], f.int, owner: f.types.ReadType(root).defId)
        for (i in 0..count) {
            let cls = f.Nominal("Impl${i}", parents: [root])
            let method = f.Fn("eval", params: [ArenaOptRef(f.types, cls), f.int], ret: f.int,
                owner: f.types.ReadType(cls).defId)
            method.Exit(method.entry, args: [method.params[1]])
            method.Verify()
            f.Table(cls, root, slot, method.id)
        }
        let caller = f.Fn("apply", params: [ref, f.int], ret: f.int)
        let normal = caller.Block()
        let handler = caller.Block()
        caller.body.SetCatchTypes(handler, [f.int])
        let value = caller.Value(f.int)
        let call = caller.body.AppendExpr(caller.entry, ExprKind.TRY_INVOKE,
            [caller.Ref(slot), caller.params[0], caller.params[1], caller.Target(normal), caller.Target(handler)],
            result: value, payload: [0u64, UInt64(ref), 0u64, 1u64, 0u64])
        let exit = caller.Exit(normal, args: [if (used) { value } else { caller.params[1] }])
        caller.Exit(handler, args: [caller.params[1]])
        caller.Verify()
        if (inlineCaller) {
            let outer = f.Fn("outer", params: [ref, f.int], ret: f.int)
            let returned = outer.Value(f.int)
            let apply = outer.Apply(outer.entry, caller.id, args: outer.params, result: returned)
            outer.Exit(outer.entry, args: [returned])
            outer.Verify()
            ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, closedWorld: closedWorld,
                jobs: 2, inlineDirect: true, inlineFrozen: true)
            @Expect(outer.body.IsDeleted(apply))
            @Expect(outer.Count(ExprKind.GET_RTTI), 1)
            @Expect(outer.Count(ExprKind.TRY_INVOKE), 1)
            @Expect(caller.Count(ExprKind.TRY_INVOKE), 1)
            outer.Verify()
            caller.Verify()
            return
        }
        ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, closedWorld: closedWorld, jobs: 2, inlineDirect: true)
        let body = caller.body
        let guards = if (guarded) { count } else { 0 }
        @Expect(caller.Count(ExprKind.TRY_INVOKE), 1)
        @Expect(ArenaKind(body, call), ExprKind.TRY_INVOKE)
        @Expect(body.ReadValue(body.Operand(call, 0)).meta, slot)
        @Expect(body.Operand(call, 1), caller.params[0])
        @Expect(body.Operand(call, 2), caller.params[1])
        @Expect(body.Operand(call, 4), caller.Target(handler))
        @Expect(caller.Count(ExprKind.GET_RTTI), if (guarded) { 1 } else { 0 })
        @Expect(caller.Count(ExprKind.GET_RTTI_STATIC), guards)
        @Expect(caller.Count(ExprKind.BRANCH), guards)
        @Expect(caller.Count(ExprKind.TRY_APPLY), guards)
        @Expect(caller.Count(ExprKind.APPLY), 0)
        @Expect(caller.Count(ExprKind.INVOKE), 0)
        @Expect(caller.Count(ExprKind.STORE), if (guarded && used) { guards + 1 } else { 0 })
        if (!guarded) {
            @Expect(body.Operand(call, 3), caller.Target(normal))
            caller.Verify()
            return
        }
        @Expect(body.Operand(caller.First(ExprKind.GET_RTTI), 0), caller.params[0])
        // The fallback TRY_INVOKE sits on the miss edge of the last guard.
        let fallback = body.ReadBlock(body.ReadLink(call).parent).value
        var misses = 0
        let calls = ArrayList<ExprId>([call])
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr)) { continue }
            if (ArenaKind(body, expr) == ExprKind.BRANCH && body.Operand(expr, 2) == fallback) { misses++ }
            if (ArenaKind(body, expr) != ExprKind.TRY_APPLY) { continue }
            calls.add(expr)
            let callee = f.types.ReadFunction(body.ReadValue(body.Operand(expr, 0)).meta)
            let cast = body.ReadValue(body.Operand(expr, 1))
            @Expect(ArenaKind(body, cast.defExpr), ExprKind.CLASS_STATIC_CAST)
            @Expect(cast.typeId, f.types.TypeArgument(callee.signature, 0))
            @Expect(body.Operand(cast.defExpr, 0), caller.params[0])
            @Expect(body.Operand(expr, 2), caller.params[1])
            @Expect(body.Operand(expr, 4), caller.Target(handler))
            if (!used) { @Expect(body.Operand(expr, 3), caller.Target(normal)) }
        }
        @Expect(misses, 1)
        if (used) {
            let merged = body.Operand(exit, 0)
            let load = body.ReadValue(merged).defExpr
            @Expect(ArenaKind(body, load), ExprKind.LOAD)
            let join = body.ReadBlock(body.ReadLink(load).parent).value
            let resume = body.ReadLink(load).next
            @Expect(ArenaKind(body, resume), ExprKind.GOTO)
            @Expect(body.Operand(resume, 0), caller.Target(normal))
            @Expect(body.ReadLink(exit).parent, normal)
            // Each normal edge stores its own call result and reaches the join.
            for (site in calls) {
                let landing = body.Operand(site, 3)
                @Expect(landing != caller.Target(normal))
                var stored = 0
                for (expr in 0..body.ExprCount()) {
                    if (body.IsDeleted(expr) || ArenaKind(body, expr) != ExprKind.STORE ||
                        body.Operand(expr, 0) != body.ReadExpr(site).result) { continue }
                    stored++
                    @Expect(body.ReadBlock(body.ReadLink(expr).parent).value, landing)
                    @Expect(body.Operand(expr, 1), body.Operand(load, 0))
                    let next = body.ReadLink(expr).next
                    @Expect(ArenaKind(body, next), ExprKind.GOTO)
                    @Expect(body.Operand(next, 0), join)
                }
                @Expect(stored, 1)
            }
        }
        caller.Verify()
    }

    @TestCase
    func openWorldGuardedHitArmInlinesIntoCaller(): Unit {
        CheckGuardedDispatch(1, false, 1, inlineCaller: true)
    }

    @TestCase
    func openWorldPolymorphicForeignPrivateAndInterpretedSitesStayVirtual(): Unit {
        CheckGuardedDispatch(2, false, 0, classRoot: true)
        CheckGuardedDispatch(1, false, 0, foreignLeaf: true)
        CheckGuardedDispatch(1, false, 0, native: false)
        CheckGuardedDispatch(1, false, 0, privateLeaf: true)
        CheckGuardedDispatch(1, false, 0, exportedCaller: true)
    }

    @TestCase
    func separateCompilationAndWideDispatchStayVirtual(): Unit {
        CheckGuardedDispatch(2, false, 0, classRoot: true)
        CheckGuardedDispatch(5, true, 0)
        CheckGuardedDispatch(5, false, 0)
        CheckGuardedDispatch(2, true, 0, native: false)
        CheckGuardedDispatch(2, true, 0, classRoot: true, openLeaf: true)
    }

    // Interface sites take up to four RTTI arms in either world, also when the
    // interface itself is imported. A leaf the arms cannot name (open in
    // closed world, foreign, private in open world) is skipped, not fatal: its
    // receivers reach the original INVOKE/TRY_INVOKE.
    @TestCase
    func interfaceSitesGuardUpToFourLocalClassesInEitherWorld(): Unit {
        CheckGuardedDispatch(2, false, 2)
        CheckGuardedDispatch(4, false, 4)
        CheckGuardedDispatch(2, true, 2, foreignRoot: true)
        CheckGuardedDispatch(3, false, 3, foreignRoot: true)
        CheckGuardedDispatch(2, true, 1, openLeaf: true)
        CheckGuardedDispatch(2, false, 1, foreignLeaf: true)
        CheckGuardedDispatch(2, false, 1, privateLeaf: true)
        CheckGuardedDispatch(3, false, 3, inlineCaller: true)
        CheckGuardedTryDispatch(2, true, closedWorld: false)
        CheckGuardedTryDispatch(4, false, closedWorld: false)
        CheckGuardedTryDispatch(3, true, closedWorld: false, foreignRoot: true)
        CheckGuardedTryDispatch(5, true, guarded: false, closedWorld: false)
    }

    // Boxed struct and enum receivers, a default-only class and a foreign class
    // get no arm: their TypeInfo never equals a guarded class, so they reach the
    // original INVOKE. A `mut` struct method takes `&Struct`, which must never
    // turn into an interface-to-struct CLASS_STATIC_CAST.
    @TestCase
    func interfaceGuardsSkipValueTypeDefaultOnlyAndForeignImplementors(): Unit {
        CheckInterfaceSkips(true, 1)
        CheckInterfaceSkips(true, 2)
        CheckInterfaceSkips(true, 4)
        CheckInterfaceSkips(true, 5)
        CheckInterfaceSkips(false, 0)
        CheckInterfaceSkips(false, 2)
        CheckInterfaceSkips(false, 0, extras: false)
        CheckInterfaceSkips(false, 1, extras: false)
    }

    // A generic interface instantiation is never guarded.
    @TestCase
    func genericInterfaceSiteStaysVirtual(): Unit {
        for (closedWorld in [true, false]) {
            let f = OptPackageFixture()
            f.pkg.nativeTypeGuards = true
            let root = f.Nominal("Box", interfaceDef: true)
            let rootDef = f.types.ReadType(root).defId
            let applied = f.Ty(TypeKind.TYPE_CLASS, def: rootDef, args: [f.int])
            let ref = ArenaOptRef(f.types, applied)
            let slot = f.Decl("eval", [ref, f.int], f.int, owner: rootDef)
            for (i in 0..2) {
                let cls = f.Nominal("Impl${i}", parents: [applied])
                ArenaDevirtTestOverride(f, cls, applied, slot)
            }
            let caller = f.Fn("apply", params: [ref, f.int], ret: f.int)
            let result = caller.Value(f.int)
            let invoke = caller.body.AppendExpr(caller.entry, ExprKind.INVOKE,
                [caller.Ref(slot), caller.params[0], caller.params[1]], result: result,
                payload: [0u64, UInt64(ref), 0u64, 1u64, 0u64])
            caller.Exit(caller.entry, args: [result])
            caller.Verify()
            ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, closedWorld: closedWorld, jobs: 2,
                inlineDirect: true)
            @Expect(!caller.body.IsDeleted(invoke))
            @Expect(caller.Count(ExprKind.GET_RTTI), 0)
            @Expect(caller.Count(ExprKind.APPLY), 0)
            caller.Verify()
        }
    }

    private func CheckInterfaceSkips(closedWorld: Bool, classes: Int64, extras!: Bool = true): Unit {
        let f = OptPackageFixture()
        f.pkg.nativeTypeGuards = true
        let root = f.Nominal("Op", interfaceDef: true)
        let ref = ArenaOptRef(f.types, root)
        let slot = f.Decl("eval", [ref, f.int], f.int, owner: f.types.ReadType(root).defId)
        let named = HashSet<UInt64>()
        let mutable = f.Nominal("Cell", kind: TypeKind.TYPE_STRUCT, parents: [root])
        ArenaDevirtTestOverride(f, mutable, root, slot)
        for (i in 0..classes) {
            let cls = f.Nominal("Impl${i}", parents: [root])
            ArenaDevirtTestOverride(f, cls, root, slot)
            named.add(UInt64(cls))
        }
        if (extras) {
            let plain = f.Nominal("Pair", kind: TypeKind.TYPE_STRUCT, parents: [root])
            let byValue = f.Fn("eval", params: [plain, f.int], ret: f.int, owner: f.types.ReadType(plain).defId)
            byValue.Exit(byValue.entry, args: [byValue.params[1]])
            byValue.Verify()
            f.Table(plain, root, slot, byValue.id)
            let tag = f.Nominal("Tag", kind: TypeKind.TYPE_ENUM, parents: [root])
            ArenaDevirtTestOverride(f, tag, root, slot)
            let inherited = f.Nominal("Plain", parents: [root])
            f.Table(inherited, root, slot, slot)
            let remote = f.Nominal("Remote", parents: [root], pkgName: "other")
            ArenaDevirtTestOverride(f, remote, root, slot)
        }
        let caller = f.Fn("apply", params: [ref, f.int], ret: f.int)
        let result = caller.Value(f.int)
        let invoke = caller.body.AppendExpr(caller.entry, ExprKind.INVOKE,
            [caller.Ref(slot), caller.params[0], caller.params[1]], result: result,
            payload: [0u64, UInt64(ref), 0u64, 1u64, 0u64])
        caller.Exit(caller.entry, args: [result])
        caller.Verify()
        ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, closedWorld: closedWorld, jobs: 2,
            inlineDirect: true)
        let body = caller.body
        let guards = if (classes <= 4) { classes } else { 0 }
        @Expect(!body.IsDeleted(invoke))
        @Expect(caller.Count(ExprKind.INVOKE), 1)
        @Expect(body.ReadValue(body.Operand(invoke, 0)).meta, slot)
        @Expect(body.Operand(invoke, 1), caller.params[0])
        @Expect(caller.Count(ExprKind.GET_RTTI), if (guards == 0) { 0 } else { 1 })
        @Expect(caller.Count(ExprKind.GET_RTTI_STATIC), guards)
        @Expect(caller.Count(ExprKind.BRANCH), guards)
        @Expect(caller.Count(ExprKind.APPLY), guards)
        @Expect(caller.Count(ExprKind.CLASS_STATIC_CAST), guards)
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr)) { continue }
            match (ArenaKind(body, expr)) {
                case ExprKind.GET_RTTI_STATIC => @Expect(named.contains(ArenaOptWords(body, expr)[0]))
                case ExprKind.CLASS_STATIC_CAST =>
                    let target = ArenaOptValueType(f.types, body.ReadValue(body.ReadExpr(expr).result).typeId)
                    @Expect(named.contains(UInt64(target)))
                    @Expect(body.Operand(expr, 0), caller.params[0])
                case ExprKind.APPLY =>
                    let callee = f.types.ReadFunction(body.ReadValue(body.Operand(expr, 0)).meta)
                    @Expect(named.contains(UInt64(f.types.ReadDefinition(callee.owner).typeId)))
                    @Expect(body.Operand(expr, 2), caller.params[1])
                case _ => ()
            }
        }
        caller.Verify()
    }

    @TestCase
    func lateInliningReportsBodiesForSelectiveCleanup(): Unit {
        let f = OptPackageFixture()
        f.pkg.nativeTypeGuards = true
        let root = f.Nominal("Op", interfaceDef: true)
        let ref = ArenaOptRef(f.types, root)
        let slot = f.Decl("eval", [ref, f.int], f.int, owner: f.types.ReadType(root).defId)
        let cls = f.Nominal("Impl", parents: [root])
        let method = f.Fn("eval", params: [ArenaOptRef(f.types, cls), f.int], ret: f.int,
            owner: f.types.ReadType(cls).defId)
        method.Exit(method.entry, args: [method.params[1]])
        f.Table(cls, root, slot, method.id)
        let caller = f.Fn("apply", params: [ref, f.int], ret: f.int)
        let result = caller.Value(f.int)
        caller.body.AppendExpr(caller.entry, ExprKind.INVOKE, [caller.Ref(slot), caller.params[0], caller.params[1]],
            result: result, payload: [0u64, UInt64(ref), 0u64, 1u64, 0u64])
        caller.Exit(caller.entry, args: [result])
        let outer = f.Fn("outer", params: [ref, f.int], ret: f.int)
        let returned = outer.Value(f.int)
        outer.Apply(outer.entry, caller.id, args: outer.params, result: returned)
        outer.Exit(outer.entry, args: [returned])
        // Not touched by devirtualization, but every cleanup pass could change it.
        let idle = f.Fn("idle", params: [f.int], ret: f.int)
        let unused = idle.Value(ArenaOptRef(f.types, f.int))
        idle.body.AppendExpr(idle.entry, ExprKind.ALLOCATE, [], result: unused, payload: [UInt64(f.int)])
        idle.body.AppendExpr(idle.entry, ExprKind.STORE, [idle.params[0], unused])
        let next = idle.body.CreateBlock(idle.body.RootGroup())
        idle.body.AppendExpr(idle.entry, ExprKind.GOTO, [idle.body.ReadBlock(next).value])
        idle.Exit(next, args: [idle.params[0]])
        idle.Verify()

        let changed = HashSet<FuncId>()
        ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, jobs: 2, inlineDirect: true, inlineFrozen: true,
            changedBodies: changed)
        @Expect(changed.contains(caller.id))
        @Expect(changed.contains(outer.id))
        @Expect(changed.contains(idle.id), false)
        @Expect(changed.contains(method.id), false)

        let jumps = outer.Count(ExprKind.GOTO)
        let selected = { id: FuncId => changed.contains(id) }
        let small = ArenaSmallOpts(f.pkg, jobs: 2)
        @Expect(small.RunMergeBlocks(selected: selected) > 0)
        ArenaLocalOptRunner.RunOnPackage(f.pkg, 2, selected: selected)
        @Expect(outer.Count(ExprKind.GOTO) < jumps)
        @Expect(outer.Count(ExprKind.INVOKE), 1)
        @Expect(idle.Count(ExprKind.GOTO), 1)
        @Expect(idle.Count(ExprKind.ALLOCATE), 1)
        outer.Verify()
        caller.Verify()

        small.RunMergeBlocks()
        ArenaLocalOptRunner.RunOnPackage(f.pkg, 2)
        @Expect(idle.Count(ExprKind.GOTO), 0)
        @Expect(idle.Count(ExprKind.ALLOCATE), 0)
        idle.Verify()
    }

    private func LateCallsLeft(level: OptimizationLevel): Int64 {
        let f = OptPackageFixture()
        let root = f.Nominal("Op", interfaceDef: true)
        let ref = ArenaOptRef(f.types, root)
        let slot = f.Decl("eval", [ref, f.int], f.int, owner: f.types.ReadType(root).defId)
        let cls = f.Nominal("Impl", parents: [root])
        let implRef = ArenaOptRef(f.types, cls)
        let method = f.Fn("eval", params: [implRef, f.int], ret: f.int, owner: f.types.ReadType(cls).defId)
        method.Exit(method.entry, args: [method.params[1]])
        f.Table(cls, root, slot, method.id)
        let caller = f.Fn("apply", params: [implRef, f.int], ret: f.int)
        var last = caller.params[1]
        for (_ in 0..25) {
            let receiver = caller.Value(ref)
            caller.body.AppendExpr(caller.entry, ExprKind.CLASS_STATIC_CAST, [caller.params[0]], result: receiver)
            let result = caller.Value(f.int)
            caller.body.AppendExpr(caller.entry, ExprKind.INVOKE, [caller.Ref(slot), receiver, last],
                result: result, payload: [0u64, UInt64(ref), 0u64, 1u64, 0u64])
            last = result
        }
        caller.Exit(caller.entry, args: [last])
        caller.Verify()
        ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, closedWorld: true, jobs: 2, inlineDirect: true,
            inlineFrozen: true, optimizationLevel: level)
        caller.Verify()
        @Expect(caller.Count(ExprKind.INVOKE), 0)
        return caller.Count(ExprKind.APPLY)
    }

    @TestCase
    func lateInliningUsesTheRequestedOptimizationLevel(): Unit {
        @Expect(LateCallsLeft(OptimizationLevel.O2), 0)
        // Size levels stop after 20 calls in one caller.
        @Expect(LateCallsLeft(OptimizationLevel.Os), 5)
    }

    private func CheckGuardedDispatch(count: Int64, executable: Bool, guards: Int64,
        native!: Bool = true, openLeaf!: Bool = false, inlineCaller!: Bool = false,
        classRoot!: Bool = false, foreignLeaf!: Bool = false, privateLeaf!: Bool = false,
        exportedCaller!: Bool = false, foreignRoot!: Bool = false): Unit {
        let f = OptPackageFixture()
        f.pkg.nativeTypeGuards = native
        let root = if (classRoot) { f.Nominal("Op", attrs: ArenaAttr(Attribute.VIRTUAL)) }
            else { f.Nominal("Op", interfaceDef: true, pkgName: if (foreignRoot) { "other" } else { f.pkg.name }) }
        let ref = ArenaOptRef(f.types, root)
        let slot = f.Decl("eval", [ref, f.int], f.int, owner: f.types.ReadType(root).defId)
        if (classRoot) { f.Table(root, root, slot, slot) }
        for (i in 0..count) {
            var attrs = if (openLeaf && i == 0) { ArenaAttr(Attribute.VIRTUAL) } else { 0u64 }
            if (privateLeaf && i == 0) { attrs |= ArenaAttr(Attribute.PRIVATE) }
            let pkgName = if (foreignLeaf && i == 0) { "other" } else { f.pkg.name }
            let cls = f.Nominal("Impl${i}", parents: [root], attrs: attrs, pkgName: pkgName)
            let method = f.Fn("eval", params: [ArenaOptRef(f.types, cls), f.int], ret: f.int,
                owner: f.types.ReadType(cls).defId)
            method.Exit(method.entry, args: [method.params[1]])
            method.Verify()
            f.Table(cls, root, slot, method.id)
        }
        let caller = f.Fn("apply", params: [ref, f.int], ret: f.int)
        if (exportedCaller) {
            var row = f.types.ReadFunction(caller.id)
            row.linkage = UInt8(BasicLinkageIndex(BasicLinkage.EXTERNAL))
            f.types.SetFunction(caller.id, row)
        }
        let result = caller.Value(f.int)
        let invoke = caller.body.AppendExpr(caller.entry, ExprKind.INVOKE,
            [caller.Ref(slot), caller.params[0], caller.params[1]], result: result,
            payload: [0u64, UInt64(ref), 0u64, 1u64, 0u64])
        let exit = caller.Exit(caller.entry, args: [result])
        caller.Verify()
        if (inlineCaller) {
            let outer = f.Fn("outer", params: [ref, f.int], ret: f.int)
            let returned = outer.Value(f.int)
            let call = outer.Apply(outer.entry, caller.id, args: outer.params, result: returned)
            outer.Exit(outer.entry, args: [returned])
            outer.Verify()
            ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, closedWorld: executable,
                jobs: 2, inlineDirect: true, inlineFrozen: true)
            @Expect(outer.body.IsDeleted(call))
            @Expect(outer.Count(ExprKind.GET_RTTI_STATIC), guards)
            @Expect(outer.Count(ExprKind.INVOKE), 1)
            if (!executable) { @Expect(outer.Count(ExprKind.APPLY), 0) }
            outer.Verify()
            caller.Verify()
            return
        }
        ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, closedWorld: executable,
            jobs: 2, inlineDirect: true)
        @Expect(caller.Count(ExprKind.INVOKE), 1)
        @Expect(caller.body.ReadValue(caller.body.Operand(invoke, 0)).meta, slot)
        @Expect(caller.body.Operand(invoke, 1), caller.params[0])
        @Expect(caller.Count(ExprKind.BRANCH), guards)
        @Expect(caller.Count(ExprKind.APPLY), guards)
        if (guards != 0) {
            @Expect(caller.Count(ExprKind.GET_RTTI), 1)
            @Expect(caller.Count(ExprKind.GET_RTTI_STATIC), guards)
            @Expect(caller.Count(ExprKind.EQUAL), guards)
            let typeInfo = caller.body.ReadExpr(caller.First(ExprKind.GET_RTTI)).result
            @Expect(ArenaOptKind(f.types, caller.body.ReadValue(typeInfo).typeId, TypeKind.TYPE_CPOINTER))
            @Expect(caller.Count(ExprKind.STORE), guards + 1)
            if (guards == 1) {
                let body = caller.body
                let expected = caller.First(ExprKind.GET_RTTI_STATIC)
                let eq = caller.First(ExprKind.EQUAL)
                let branch = caller.First(ExprKind.BRANCH)
                let hit = caller.First(ExprKind.APPLY)
                let target = f.types.ReadFunction(body.ReadValue(body.Operand(hit, 0)).meta)
                @Expect(body.Operand(caller.First(ExprKind.GET_RTTI), 0), caller.params[0])
                @Expect(ArenaOptWords(body, expected)[0], UInt64(f.types.ReadDefinition(target.owner).typeId))
                @Expect(body.Operand(eq, 0), typeInfo)
                @Expect(body.Operand(eq, 1), body.ReadExpr(expected).result)
                @Expect(body.Operand(branch, 0), body.ReadExpr(eq).result)
                @Expect(body.Operand(branch, 1), body.ReadBlock(body.ReadLink(hit).parent).value)
                @Expect(body.Operand(branch, 2), body.ReadBlock(body.ReadLink(invoke).parent).value)
                @Expect(body.Operand(invoke, 2), caller.params[1])
            }
            let merged = caller.body.Operand(exit, 0)
            @Expect(ArenaKind(caller.body, caller.body.ReadValue(merged).defExpr), ExprKind.LOAD)
            for (expr in 0..caller.body.ExprCount()) {
                if (caller.body.IsDeleted(expr) || ArenaKind(caller.body, expr) != ExprKind.APPLY) { continue }
                let callee = f.types.ReadFunction(caller.body.ReadValue(caller.body.Operand(expr, 0)).meta)
                let cast = caller.body.ReadValue(caller.body.Operand(expr, 1))
                @Expect(cast.typeId, f.types.TypeArgument(callee.signature, 0))
                @Expect(caller.body.Operand(cast.defExpr, 0), caller.params[0])
                @Expect(caller.body.Operand(expr, 2), caller.params[1])
            }
        } else {
            @Expect(!caller.body.IsDeleted(invoke))
        }
        caller.Verify()
    }

    @TestCase
    func concretePrimitiveBoxDispatchUsesTheValueReceiver(): Unit {
        let f = OptPackageFixture()
        let iface = f.Nominal("Countable", interfaceDef: true)
        let ifaceRef = ArenaOptRef(f.types, iface)
        let ext = f.Nominal("IntCountable", kind: TypeKind.TYPE_STRUCT)
        let extId = f.types.ReadType(ext).defId
        var definition = f.types.ReadDefinition(extId)
        definition.extendedType = f.int
        f.types.SetDefinition(extId, definition)
        let slot = f.Decl("position", [ifaceRef], f.int, owner: f.types.ReadType(iface).defId,
            attrs: ArenaAttr(Attribute.ABSTRACT))
        let method = f.Decl("position", [f.int], f.int, owner: extId)
        f.Table(ext, iface, slot, method)

        let caller = f.Fn("position", params: [f.int])
        let boxed = caller.Value(ifaceRef)
        let box = caller.body.AppendExpr(caller.entry, ExprKind.BOX, [caller.params[0]], result: boxed)
        let result = caller.Value(f.int)
        caller.Invoke(slot, boxed, iface, result)
        caller.Exit(caller.entry)
        caller.Verify()

        let dynamic = f.Fn("positionDynamic", params: [ifaceRef])
        dynamic.Invoke(slot, dynamic.params[0], iface, dynamic.Value(f.int))
        dynamic.Exit(dynamic.entry)

        @Assert(ArenaDevirtualization.RunOnPackage(f.pkg, jobs: 2), 1)
        @Expect(caller.body.IsDeleted(box))
        let apply = caller.body.ReadValue(result).defExpr
        @Assert(ArenaKind(caller.body, apply), ExprKind.APPLY)
        @Expect(caller.body.ReadValue(caller.body.Operand(apply, 0)).meta, method)
        @Expect(caller.body.Operand(apply, 1), caller.params[0])
        @Expect(dynamic.Count(ExprKind.INVOKE), 1)
        caller.Verify()
        dynamic.Verify()
    }

    @TestCase
    func sharedBoxDispatchReadsTheBoxAtEachCall(): Unit {
        let f = OptPackageFixture()
        let iface = f.Nominal("Readable", interfaceDef: true)
        let ifaceRef = ArenaOptRef(f.types, iface)
        let record = f.Nominal("Record", kind: TypeKind.TYPE_STRUCT)
        f.Member(record, "value", f.int)
        let slot = f.Decl("read", [ifaceRef], f.int, owner: f.types.ReadType(iface).defId,
            attrs: ArenaAttr(Attribute.ABSTRACT))
        let method = f.Decl("read", [record], f.int, owner: f.types.ReadType(record).defId)
        f.Table(record, iface, slot, method)
        let passBox = f.Decl("passBox", [ifaceRef], f.unit)

        let caller = f.Fn("caller", params: [record])
        let boxed = caller.Value(ifaceRef)
        let box = caller.body.AppendExpr(caller.entry, ExprKind.BOX, [caller.params[0]], result: boxed)
        let before = caller.Value(f.int)
        let after = caller.Value(f.int)
        caller.Invoke(slot, boxed, iface, before)
        let escape = caller.Apply(caller.entry, passBox, args: [boxed])
        caller.Invoke(slot, boxed, iface, after)
        caller.Exit(caller.entry)
        caller.Verify()

        @Assert(ArenaDevirtualization.RunOnPackage(f.pkg, jobs: 2), 2)
        @Expect(!caller.body.IsDeleted(box))
        for (result in [before, after]) {
            let apply = caller.body.ReadValue(result).defExpr
            @Assert(ArenaKind(caller.body, apply), ExprKind.APPLY)
            @Expect(caller.body.ReadValue(caller.body.Operand(apply, 0)).meta, method)
            let unbox = caller.body.ReadValue(caller.body.Operand(apply, 1)).defExpr
            @Assert(ArenaKind(caller.body, unbox), ExprKind.UNBOX_TO_VALUE)
            @Expect(caller.body.Operand(unbox, 0), boxed)
            @Expect(caller.body.ReadLink(apply).prev, unbox)
        }
        @Expect(caller.body.Operand(escape, 1), boxed)
        caller.Verify()
    }

    @TestCase
    func boxedGenericExtensionRequiresAnUnconstrainedMatch(): Unit {
        for (constrained in [false, true]) {
            let f = OptPackageFixture()
            let types = f.types
            let iface = f.Nominal("Readable", interfaceDef: true)
            let ifaceRef = ArenaOptRef(types, iface)
            let owner = types.ReadType(f.Nominal("Record", kind: TypeKind.TYPE_STRUCT)).defId
            let ext = f.Nominal("RecordExtension", kind: TypeKind.TYPE_STRUCT)
            let extId = types.ReadType(ext).defId
            var binder = TypeSlot()
            binder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
            binder.binderId = 0
            binder.nameId = types.strings.Intern("T")
            let param = types.InternType(binder, [])
            if (constrained) { types.SetTypeAuxiliary(param, [ArenaOptRef(types, iface)]) }
            let pattern = f.Ty(TypeKind.TYPE_STRUCT, def: owner, args: [param])
            let concrete = f.Ty(TypeKind.TYPE_STRUCT, def: owner, args: [f.int])
            var definition = types.ReadDefinition(extId)
            definition.extendedType = pattern
            definition.genericParams = types.StoreDeclarationIds([param])
            types.SetDefinition(extId, definition)
            let slot = f.Decl("read", [ifaceRef], f.int, owner: types.ReadType(iface).defId,
                attrs: ArenaAttr(Attribute.ABSTRACT))
            let method = f.Decl("read", [pattern], f.int, owner: extId)
            f.Table(ext, iface, slot, method)
            let caller = f.Fn("caller", params: [concrete])
            let box = caller.Value(ifaceRef)
            caller.body.AppendExpr(caller.entry, ExprKind.BOX, [caller.params[0]], result: box)
            let result = caller.Value(f.int)
            caller.Invoke(slot, box, iface, result)
            caller.Exit(caller.entry)
            caller.Verify()

            @Expect(ArenaDevirtualization.RunOnPackage(f.pkg, jobs: 2), if (constrained) { 0i64 } else { 1i64 })
            let call = caller.body.ReadValue(result).defExpr
            @Expect(ArenaKind(caller.body, call), if (constrained) { ExprKind.INVOKE } else { ExprKind.APPLY })
            if (!constrained) { @Expect(caller.body.Operand(call, 1), caller.params[0]) }
            caller.Verify()
        }
    }

    @TestCase
    func closedWorldFindsImplementationThroughAnInterfaceDiamond(): Unit {
        let f = OptPackageFixture()
        let base = f.Nominal("Base", interfaceDef: true)
        let left = f.Nominal("Left", interfaceDef: true, parents: [base])
        let right = f.Nominal("Right", interfaceDef: true, parents: [base])
        let implementation = f.Nominal("Implementation", parents: [left, right])
        let baseRef = ArenaOptRef(f.types, base)
        let implementationRef = ArenaOptRef(f.types, implementation)
        let slot = f.Decl("read", [baseRef], f.int, owner: f.types.ReadType(base).defId,
            attrs: ArenaAttr(Attribute.ABSTRACT))
        let method = f.Decl("read", [implementationRef], f.int, owner: f.types.ReadType(implementation).defId)
        f.Table(implementation, base, slot, method)
        let caller = f.Fn("read", params: [baseRef])
        let result = caller.Value(f.int)
        caller.Invoke(slot, caller.params[0], base, result)
        caller.Exit(caller.entry)
        caller.Verify()
        let (skipped, hasInstantiated) = ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, instantiatedOnly: true, jobs: 2)
        @Expect(skipped, 0)
        @Expect(!hasInstantiated)
        let (rewritten, hasCandidates) = ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, closedWorld: true, jobs: 2)
        @Expect(rewritten, 1)
        @Expect(hasCandidates)
        let apply = caller.body.ReadValue(result).defExpr
        @Assert(ArenaKind(caller.body, apply), ExprKind.APPLY)
        @Expect(caller.body.ReadValue(caller.body.Operand(apply, 0)).meta, method)
        caller.Verify()
    }

    @TestCase
    func iteratorReferenceUpcastDispatchesDirectly(): Unit {
        let fixture = ArenaIteratorDispatchFixture()
        let f = fixture.f
        let iterator = fixture.Iterator(f.int)
        let iface = fixture.Interface(f.int)
        let ifaceRef = ArenaOptRef(f.types, iface)
        let method = f.Decl("next", [ArenaOptRef(f.types, fixture.rawIterator)], f.int, owner: fixture.iteratorId)
        fixture.Table(method)
        let caller = f.Fn("iterate")
        let allocated = ArenaDevirtTestAllocate(caller, iterator)
        let receiver = ArenaDevirtTestCast(caller, allocated, ifaceRef)
        let result = caller.Value(f.int)
        let invoke = caller.Invoke(fixture.slot, receiver, iface, result)
        caller.Exit(caller.entry)
        caller.Verify()

        @Expect(ArenaTypeAnalysis(caller.body).ConcreteType(allocated), iterator)
        @Assert(ArenaDevirtualization.RunOnPackage(f.pkg, jobs: 1), 1)
        @Assert(caller.body.IsDeleted(invoke))
        let apply = caller.body.ReadValue(result).defExpr
        @Assert(ArenaExprKind(caller.body.ReadExpr(apply).kind), ExprKind.APPLY)
        @Expect(caller.body.ReadValue(caller.body.Operand(apply, 0)).meta, method)
        @Expect(caller.body.ReadValue(caller.body.Operand(apply, 1)).typeId, ArenaOptRef(f.types, iterator))
        caller.Verify()
    }

    @TestCase
    func wave5dDispatchCommitsMissingSpecializedResultType(): Unit {
        let d = ArenaIteratorDispatchFixture()
        let f = d.f
        let iface = d.Interface(f.int)
        let iterator = d.Iterator(f.int)
        let boxed = f.Ty(TypeKind.TYPE_BOXTYPE, args: [d.iteratorBinder])
        let method = f.Decl("next", [ArenaOptRef(f.types, d.rawIterator)], ArenaOptRef(f.types, boxed),
            owner: d.iteratorId)
        d.Table(method)
        let caller = f.Fn("iterate")
        let allocated = ArenaDevirtTestAllocate(caller, iterator)
        let receiver = ArenaDevirtTestCast(caller, allocated, ArenaOptRef(f.types, iface))
        let result = caller.Value(f.int)
        let invoke = caller.Invoke(d.slot, receiver, iface, result)
        caller.Exit(caller.entry)
        caller.Verify()
        let desc = f.types.ReadType(boxed)
        f.types.WithReadOnlyTypes({ =>
            @Expect(f.types.LookupType(desc, [f.int]), ARENA_INVALID_ID)
        })
        @Assert(ArenaDevirtualization.RunOnPackage(f.pkg, jobs: 8), 1)
        @Expect(f.types.LookupType(desc, [f.int]) != ARENA_INVALID_ID)
        @Expect(!caller.body.hasProvisionalIds)
        @Expect(caller.body.IsDeleted(invoke))
        @Expect(caller.Count(ExprKind.APPLY), 1)
        @Expect(ArenaExprKind(caller.body.ReadExpr(caller.body.ReadValue(result).defExpr).kind), ExprKind.UNBOX_TO_VALUE)
        caller.Verify()
    }

    @TestCase
    func exactTypeSurvivesLocalSlotButNotOpaqueCallReturn(): Unit {
        let d = ArenaIteratorDispatchFixture()
        let f = d.f
        let iterator = d.Iterator(f.int)
        let iface = d.Interface(f.int)
        let ifaceRef = ArenaOptRef(f.types, iface)
        let method = f.Decl("next", [ArenaOptRef(f.types, d.rawIterator)], f.int, owner: d.iteratorId)
        d.Table(method)
        let factory = f.Fn("iterator", ret: ifaceRef)
        var factoryDecl = f.types.ReadFunction(factory.id)
        factoryDecl.linkage = UInt8(BasicLinkageIndex(BasicLinkage.EXTERNAL))
        f.types.SetFunction(factory.id, factoryDecl)
        let raw = ArenaDevirtTestAllocate(factory, iterator)
        let cast = ArenaDevirtTestCast(factory, raw, ifaceRef)
        let returnSlot = ArenaDevirtTestAllocate(factory, ifaceRef)
        factory.body.SetGroupParameters(factory.group, [], returnValue: returnSlot)
        factory.body.AppendExpr(factory.entry, ExprKind.STORE, [cast, returnSlot])
        factory.Exit(factory.entry)
        factory.Verify()

        let caller = f.Fn("iterate")
        let result = caller.Value(ifaceRef)
        caller.Apply(caller.entry, factory.id, result: result)
        let fromCall = caller.Value(f.int)
        caller.Invoke(d.slot, result, iface, fromCall)
        let local = ArenaDevirtTestAllocate(caller, ArenaOptRef(f.types, iterator))
        let allocated = ArenaDevirtTestAllocate(caller, iterator)
        caller.body.AppendExpr(caller.entry, ExprKind.STORE, [allocated, local])
        let loaded = caller.Value(ArenaOptRef(f.types, iterator))
        caller.body.AppendExpr(caller.entry, ExprKind.LOAD, [local], result: loaded)
        let fromLocal = caller.Value(f.int)
        // The receiver's vtable belongs to Iterator<Int64>.
        caller.Invoke(d.slot, loaded, iface, fromLocal)
        caller.Exit(caller.entry)
        caller.Verify()

        // An externally linked factory's implementation can be replaced. The
        // exact type from a local allocation still flows through the private slot.
        let analysis = ArenaTypeAnalysis(caller.body)
        @Expect(analysis.ConcreteType(loaded), iterator)
        @Expect(analysis.ConcreteType(result), ARENA_INVALID_ID)
        @Assert(ArenaDevirtualization.RunOnPackage(f.pkg, jobs: 1), 1)
        let apply = caller.body.ReadValue(fromLocal).defExpr
        @Assert(ArenaExprKind(caller.body.ReadExpr(apply).kind), ExprKind.APPLY)
        @Expect(caller.body.ReadValue(caller.body.Operand(apply, 0)).meta, method)
        let viaCall = caller.body.ReadValue(fromCall).defExpr
        @Expect(ArenaExprKind(caller.body.ReadExpr(viaCall).kind), ExprKind.INVOKE)
        caller.Verify()
    }

    @TestCase
    func closedWorldResolvesGenericInterfaceAndIgnoresDisjointInstantiation(): Unit {
        let d = ArenaIteratorDispatchFixture()
        let f = d.f
        let iface = d.Interface(f.int)
        let iterator = d.Iterator(f.int)
        let method = f.Decl("next", [ArenaOptRef(f.types, d.rawIterator)], f.int, owner: d.iteratorId)
        d.Table(method)
        let other = f.Nominal("BoolIterator", parents: [d.Interface(f.bool)])
        let otherMethod = f.Decl("next", [ArenaOptRef(f.types, other)], f.int, owner: f.types.ReadType(other).defId)
        f.Table(other, d.Interface(f.bool), d.slot, otherMethod)
        let caller = f.Fn("iterate", params: [ArenaOptRef(f.types, iface)])
        let result = caller.Value(f.int)
        let invoke = caller.Invoke(d.slot, caller.params[0], iface, result)
        caller.Exit(caller.entry)
        caller.Verify()

        @Assert(ArenaDevirtualization.RunOnPackage(f.pkg, closedWorld: false, jobs: 2), 0)
        @Expect(!caller.body.IsDeleted(invoke))
        @Assert(ArenaDevirtualization.RunOnPackage(f.pkg, closedWorld: true, jobs: 2), 1)
        let apply = caller.body.ReadValue(result).defExpr
        @Assert(ArenaExprKind(caller.body.ReadExpr(apply).kind), ExprKind.APPLY)
        @Expect(caller.body.ReadValue(caller.body.Operand(apply, 0)).meta, method)
        @Expect(caller.body.ReadValue(caller.body.Operand(apply, 1)).typeId, ArenaOptRef(f.types, iterator))
        caller.Verify()
    }

    @TestCase
    func heterogeneousStoresWrongGenericUpcastAndOpenInterfaceStayVirtual(): Unit {
        let d = ArenaIteratorDispatchFixture()
        let f = d.f
        let iface = d.Interface(f.int)
        let ifaceRef = ArenaOptRef(f.types, iface)
        let iterator = d.Iterator(f.int)
        let other = f.Nominal("LiteralIterator", parents: [iface])
        d.Table(f.Decl("next", [ArenaOptRef(f.types, d.rawIterator)], f.int, owner: d.iteratorId))
        f.Table(other, iface, d.slot,
            f.Decl("next", [ArenaOptRef(f.types, other)], f.int, owner: f.types.ReadType(other).defId))
        let caller = f.Fn("iterate", params: [f.bool, ifaceRef])
        let local = ArenaDevirtTestAllocate(caller, ifaceRef)
        let left = ArenaDevirtTestCast(caller, ArenaDevirtTestAllocate(caller, iterator), ifaceRef)
        let right = ArenaDevirtTestCast(caller, ArenaDevirtTestAllocate(caller, other), ifaceRef)
        let wrong = ArenaDevirtTestCast(caller, ArenaDevirtTestAllocate(caller, d.Iterator(f.bool)), ifaceRef)
        let mismatch = caller.Invoke(d.slot, wrong, iface, caller.Value(f.int))
        let open = caller.Invoke(d.slot, caller.params[1], iface, caller.Value(f.int))
        let yes = caller.Block()
        let no = caller.Block()
        let join = caller.Block()
        caller.body.AppendExpr(caller.entry, ExprKind.BRANCH,
            [caller.params[0], caller.Target(yes), caller.Target(no)], payload: [0u64])
        for ((block, value) in [(yes, left), (no, right)]) {
            caller.body.AppendExpr(block, ExprKind.STORE, [value, local])
            caller.Jump(block, join)
        }
        let receiver = caller.Value(ifaceRef)
        caller.body.AppendExpr(join, ExprKind.LOAD, [local], result: receiver)
        let invoke = caller.body.AppendExpr(join, ExprKind.INVOKE, [caller.Ref(d.slot), receiver],
            result: caller.Value(f.int), payload: [0u64, UInt64(iface), 0u64, 1u64, 0u64])
        caller.Exit(join)
        caller.Verify()

        let analysis = ArenaTypeAnalysis(caller.body)
        @Expect(analysis.ConcreteType(receiver), ARENA_INVALID_ID)
        @Expect(analysis.ConcreteType(wrong), ARENA_INVALID_ID)
        @Assert(ArenaDevirtualization.RunOnPackage(f.pkg, closedWorld: false, jobs: 1), 0)
        for (call in [invoke, mismatch, open]) { @Expect(!caller.body.IsDeleted(call)) }
        caller.Verify()
    }

    @TestCase
    func immutableGlobalAndFieldStayVirtualWithoutInterproceduralFacts(): Unit {
        let d = ArenaIteratorDispatchFixture()
        let f = d.f
        let iface = d.Interface(f.int)
        let ifaceRef = ArenaOptRef(f.types, iface)
        let iterator = d.Iterator(f.int)
        let method = f.Decl("next", [ArenaOptRef(f.types, d.rawIterator)], f.int, owner: d.iteratorId)
        d.Table(method)
        let holder = f.Nominal("Holder")
        let holderRef = ArenaOptRef(f.types, holder)
        let owner = f.types.ReadType(holder).defId
        f.Member(holder, "iterator", ifaceRef)
        var member = f.types.ReadMember(f.types.DeclarationIdAt(f.types.ReadDefinition(owner).members, 0))
        member.attrBits = ArenaAttr(Attribute.READONLY)
        var holderDef = f.types.ReadDefinition(owner)
        holderDef.members = f.types.StoreDeclarationIds([f.types.AddMember(member)])
        f.types.SetDefinition(owner, holderDef)
        let ctor = f.Fn("holderInit", params: [holderRef], owner: owner, kind: FuncKind.CLASS_CONSTRUCTOR)
        let stored = ArenaDevirtTestCast(ctor, ArenaDevirtTestAllocate(ctor, iterator), ifaceRef)
        ctor.body.AppendExpr(ctor.entry, ExprKind.STORE_ELEMENT_REF, [stored, ctor.params[0]], payload: [0u64])
        ctor.Exit(ctor.entry)
        ctor.Verify()

        let initializer = f.Fn("globalInit", kind: FuncKind.GLOBALVAR_INIT)
        var global = GlobalSlot()
        global.name = f.types.strings.Intern("iteratorGlobal")
        global.sourceName = global.name
        global.typeId = ArenaOptRef(f.types, ifaceRef)
        global.attrBits = ArenaAttr(Attribute.READONLY)
        global.initializerKind = 2
        global.initializer = initializer.id
        let globalId = f.types.AddGlobal(global)
        f.pkg.globals.add(globalId)
        let globalValue = initializer.body.CreateValue(ARENA_GLOBAL, global.typeId, meta: globalId)
        let initialized = ArenaDevirtTestCast(initializer, ArenaDevirtTestAllocate(initializer, iterator), ifaceRef)
        initializer.body.AppendExpr(initializer.entry, ExprKind.STORE, [initialized, globalValue])
        initializer.Exit(initializer.entry)
        initializer.Verify()

        let caller = f.Fn("iterate", params: [holderRef])
        let field = caller.Value(global.typeId)
        caller.body.AppendExpr(caller.entry, ExprKind.GET_ELEMENT_REF, [caller.params[0]], result: field, payload: [0u64])
        let fromField = caller.Value(ifaceRef)
        caller.body.AppendExpr(caller.entry, ExprKind.LOAD, [field], result: fromField)
        let fromGlobal = caller.Value(ifaceRef)
        let g = caller.body.CreateValue(ARENA_GLOBAL, global.typeId, meta: globalId)
        caller.body.AppendExpr(caller.entry, ExprKind.LOAD, [g], result: fromGlobal)
        for (receiver in [fromField, fromGlobal]) { caller.Invoke(d.slot, receiver, iface, caller.Value(f.int)) }
        caller.Exit(caller.entry)
        caller.Verify()

        // Field and global facts would need interprocedural summaries; the local-only
        // analysis treats both loads as Top, so the dispatch stays virtual (fail closed).
        let analysis = ArenaTypeAnalysis(caller.body)
        @Expect(analysis.ConcreteType(fromField), ARENA_INVALID_ID)
        @Expect(analysis.ConcreteType(fromGlobal), ARENA_INVALID_ID)
        @Assert(ArenaDevirtualization.RunOnPackage(f.pkg, jobs: 2), 0)
        @Expect(caller.Count(ExprKind.APPLY), 0)
        @Expect(caller.Count(ExprKind.INVOKE), 2)
        caller.Verify()
    }

    @TestCase
    func rawMethodUsesCompatibleArgumentsAndCastsTryReturnOnSuccessEdge(): Unit {
        let f = OptPackageFixture()
        let iface = f.Nominal("Factory", interfaceDef: true)
        let impl = f.Nominal("FactoryImpl", parents: [iface])
        let base = f.Nominal("Result", attrs: ArenaAttr(Attribute.VIRTUAL))
        let child = f.Nominal("ConcreteResult", parents: [base])
        let baseRef = ArenaOptRef(f.types, base)
        let childRef = ArenaOptRef(f.types, child)
        let ifaceRef = ArenaOptRef(f.types, iface)
        let implRef = ArenaOptRef(f.types, impl)
        let owner = f.types.ReadType(impl).defId
        let slot = f.Decl("make", [ifaceRef, childRef], baseRef, owner: f.types.ReadType(iface).defId)
        let method = f.Decl("make", [implRef, baseRef], childRef, owner: owner)
        let wrapper = f.Decl("wrapper", [implRef, childRef], baseRef, owner: owner)
        var extra = WireDeclExtra()
        extra.annotations = f.pkg.wireMetadata.annotations.Append([
            ArenaAnnotationSlot(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD, UInt64(method))])
        f.pkg.wireMetadata.funcs[wrapper] = extra
        f.Table(impl, iface, slot, wrapper)
        let caller = f.Fn("caller", params: [implRef, childRef])
        let result = caller.Value(baseRef)
        let normal = caller.Block()
        let handler = caller.Block()
        caller.body.SetCatchTypes(handler, [f.int])
        caller.body.AppendExpr(caller.entry, ExprKind.TRY_INVOKE,
            [caller.Ref(slot), caller.params[0], caller.params[1], caller.Target(normal), caller.Target(handler)],
            result: result, payload: [0u64, UInt64(iface), 0u64, 1u64, 0u64])
        caller.Exit(normal, args: [result])
        caller.Exit(handler)
        caller.Verify()

        @Assert(ArenaDevirtualization.RunOnPackage(f.pkg, jobs: 1), 1)
        let call = caller.First(ExprKind.TRY_APPLY)
        @Assert(call != ARENA_INVALID_ID)
        let converted = caller.body.Operand(call, 2)
        @Expect(caller.body.ReadValue(converted).typeId, baseRef)
        @Expect(caller.body.ReadValue(caller.body.Operand(call, 0)).meta, method)
        @Expect(caller.body.Operand(call, 4), caller.Target(handler))
        let cast = caller.body.ReadValue(result).defExpr
        @Expect(ArenaExprKind(caller.body.ReadExpr(cast).kind), ExprKind.CLASS_STATIC_CAST)
        @Expect(caller.body.ReadBlock(caller.body.ReadLink(cast).parent).value, caller.body.Operand(call, 3))
        caller.Verify()
    }

    @TestCase
    func inheritedFrozenStaticUsesCallSiteReceiver(): Unit {
        let d = ArenaIteratorDispatchFixture()
        let f = d.f
        let parent = d.Iterator(f.int)
        let iface = d.Interface(f.int)
        let left = f.Nominal("Left", parents: [parent])
        let right = f.Nominal("Right", parents: [parent])
        let staticBit = ArenaAttr(Attribute.STATIC)
        let slot = f.Decl("receiver", [], f.int, owner: d.interfaceId, attrs: staticBit)
        let raw = f.Fn("receiver", ret: f.int, owner: d.iteratorId,
            attrs: staticBit | ArenaAttr(Attribute.IMPORTED))
        f.pkg.srcCodeImportedFuncs.add(raw.id)
        let self = f.Ty(TypeKind.TYPE_THIS)
        let rtti = raw.Value(f.int)
        raw.body.AppendExpr(raw.entry, ExprKind.GET_RTTI_STATIC, [], result: rtti, payload: [UInt64(self)])
        raw.Exit(raw.entry, args: [rtti])
        for (receiver in [left, right]) { f.Table(receiver, iface, slot, raw.id, attrs: staticBit) }
        let caller = f.Fn("caller")
        for (receiver in [left, right, left]) {
            let value = caller.Value(f.int)
            caller.body.AppendExpr(caller.entry, ExprKind.GET_RTTI_STATIC, [], result: value, payload: [UInt64(receiver)])
            caller.Invoke(slot, value, iface, caller.Value(f.int), staticCall: true)
        }
        caller.Exit(caller.entry)
        @Assert(ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, jobs: 1, inlineFrozen: false)[0], 3)
        let calls = [left, right, left]
        var i: Int64 = 0
        var first = ARENA_INVALID_ID
        var e = caller.body.ReadBlock(caller.entry).firstExpr
        while (e != ARENA_INVALID_ID) {
            if (ArenaKind(caller.body, e) == ExprKind.APPLY) {
                let target = caller.body.ReadValue(caller.body.Operand(e, 0)).meta
                @Assert(f.types.ReadFunction(target).genericDecl, raw.id)
                let body = f.pkg.GetBody(target).getOrThrow()
                let lookup = body.ReadBlock(body.ReadGroup(body.RootGroup()).entry).firstExpr
                @Expect(body.WordAt(body.Payload(lookup), 0), UInt64(calls[i]))
                if (i == 0) { first = target }
                else { @Expect(target == first, calls[i] == left) }
                i++
            }
            e = caller.body.ReadLink(e).next
        }
        @Expect(i, calls.size)
        caller.Verify()
    }

    @TestCase
    func frozenMethodSpecializesAndRunsSecondDevirtualizationBeforeImportStripping(): Unit {
        CheckFrozen(false)
        CheckFrozen(true)
    }

    @TestCase
    func boundedOwnerKeepsImportedGenericCall(): Unit {
        CheckFrozen(false, bounded: true)
    }

    private func CheckFrozen(inlineInstance: Bool, bounded!: Bool = false): Unit {
        let d = ArenaIteratorDispatchFixture()
        let f = d.f
        let readable = f.Nominal("Readable", interfaceDef: true)
        if (bounded) { f.types.SetTypeAuxiliary(d.iteratorBinder, [ArenaOptRef(f.types, readable)]) }
        let packet = f.Nominal("Packet", parents: [readable])
        let read = f.Decl("read", [ArenaOptRef(f.types, readable)], f.int, owner: f.types.ReadType(readable).defId)
        let packetRef = ArenaOptRef(f.types, packet)
        let implementation = f.Decl("read", [packetRef], f.int, owner: f.types.ReadType(packet).defId)
        f.Table(packet, readable, read, implementation)

        let iface = d.Interface(packet)
        let iterator = d.Iterator(packet)
        let ifaceRef = ArenaOptRef(f.types, iface)
        // The AST-to-arena producer puts imported @Frozen source bodies in this list.
        let raw = f.Fn("frozenNext", params: [ArenaOptRef(f.types, d.rawIterator),
            ArenaOptRef(f.types, d.iteratorBinder)], ret: f.int, owner: d.iteratorId, pkgName: "std.core",
            attrs: ArenaAttr(Attribute.IMPORTED))
        f.pkg.srcCodeImportedFuncs.add(raw.id)
        let next = f.Decl("nextWithPacket", [ifaceRef, packetRef], f.int, owner: d.interfaceId)
        f.Table(d.rawIterator, d.Interface(d.iteratorBinder), next, raw.id)
        let readResult = raw.Value(f.int)
        raw.Invoke(read, raw.params[1], readable, readResult)
        raw.Exit(raw.entry, args: [readResult])
        raw.Verify()

        let caller = f.Fn("iterate", params: [packetRef], ret: f.int)
        let receiver = ArenaDevirtTestAllocate(caller, iterator)
        let result = caller.Value(f.int)
        caller.body.AppendExpr(caller.entry, ExprKind.INVOKE, [caller.Ref(next), receiver, caller.params[0]],
            result: result, payload: [0u64, UInt64(iface), 0u64, 1u64, 0u64])
        caller.Exit(caller.entry, args: [result])
        caller.Verify()

        let (changed, candidates) = ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, jobs: 2,
            inlineFrozen: inlineInstance)
        @Assert(candidates)
        var clone = ARENA_INVALID_ID
        for (id in 0..f.types.FunctionCount()) {
            if (f.types.ReadFunction(id).genericDecl == raw.id) { clone = id }
        }
        if (bounded) {
            @Assert(changed, 1)
            @Expect(clone, ARENA_INVALID_ID)
            let call = caller.First(ExprKind.APPLY)
            @Assert(call != ARENA_INVALID_ID)
            @Expect(caller.body.ReadValue(caller.body.Operand(call, 0)).meta, raw.id)
            @Expect(f.types.ReadType(d.iteratorBinder).auxLen, 1)
            caller.Verify()
            return
        }
        @Assert(changed, 2)
        @Assert(clone != ARENA_INVALID_ID)
        let instance = f.pkg.GetBody(clone).getOrThrow()
        let header = f.types.ReadFunction(clone)
        @Expect(header.linkage, UInt8(BasicLinkageIndex(BasicLinkage.INTERNAL)))
        @Expect(!ArenaOptAttr(header.attrBits, header.attrHigh, Attribute.IMPORTED))
        @Expect(f.types.TypeArgument(header.signature, 1), packetRef)
        let entry = instance.ReadGroup(instance.RootGroup()).entry
        let call = instance.ReadBlock(entry).firstExpr
        @Assert(ArenaExprKind(instance.ReadExpr(call).kind), ExprKind.APPLY)
        @Expect(instance.ReadValue(instance.Operand(call, 0)).meta, implementation)
        @Expect(caller.Count(ExprKind.INVOKE), 0)
        let apply = caller.First(ExprKind.APPLY)
        @Assert(apply != ARENA_INVALID_ID)
        @Expect(caller.body.ReadValue(caller.body.Operand(apply, 0)).meta,
            if (inlineInstance) { implementation } else { clone })

        ArenaReplaceSrcCodeImportedVal().Run(f.pkg)
        @Expect(!f.pkg.HasBody(raw.id))
        @Expect(f.pkg.HasBody(clone))
        caller.Verify()
    }

    @TestCase
    func concreteClassExtensionRequiresAnUnconstrainedMatch(): Unit {
        checkConcreteExtensions([0, 1, 2, 3])
    }

    @TestCase
    func boundedTableRejectsUnconstrainedSiblingMethod(): Unit {
        checkConcreteExtensions([4])
    }

    private func checkConcreteExtensions(modes: Array<Int64>): Unit {
        // Same bounds discipline as boxed values: a non-boxed exact class receiver must
        // not dispatch to a conditional extension whose binder carries a bound.
        // mode 0: unconstrained extension (positive control, 1 rewrite).
        // mode 1: `where` bound on the extension's binder (0 rewrites).
        // mode 2: unconstrained extension table whose implementation is owned by
        //         a bounded sibling extension, as MergeSibling produces (0 rewrites).
        // mode 3: the same sibling shape without the `where` bound on S (positive
        //         control for mode 2, 1 rewrite).
        // mode 4: same unbounded sibling method as mode 3, but only the table
        //         owner has a bound. Only ExactTarget can reject this table.
        for (mode in modes) {
            let boundedTable = mode == 1 || mode == 4
            let constrained = boundedTable || mode == 2
            let f = OptPackageFixture()
            let types = f.types
            let iface = f.Nominal("Readable", interfaceDef: true)
            let ifaceRef = ArenaOptRef(types, iface)
            let owner = types.ReadType(f.Nominal("Cell")).defId
            // `class Cell<T> <: Readable`: Cell carries its own generic parameter
            // (a binder distinct from the extension's) and the Readable parent,
            // so Cell<Int64> passes Resolve's subtype gate and the call reaches
            // ExactTarget in both arms.
            var cellBinder = TypeSlot()
            cellBinder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
            cellBinder.binderId = 1
            cellBinder.nameId = types.strings.Intern("CellT")
            let cellParam = types.InternType(cellBinder, [])
            var cellDef = types.ReadDefinition(owner)
            cellDef.typeId = f.Ty(TypeKind.TYPE_CLASS, def: owner, args: [cellParam])
            cellDef.genericParams = types.StoreDeclarationIds([cellParam])
            cellDef.parents = types.StoreDeclarationIds([iface])
            types.SetDefinition(owner, cellDef)
            let ext = f.Nominal("CellExtension")
            let extId = types.ReadType(ext).defId
            var binder = TypeSlot()
            binder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
            binder.binderId = 0
            binder.nameId = types.strings.Intern("T")
            let param = types.InternType(binder, [])
            if (boundedTable) { types.SetTypeAuxiliary(param, [ifaceRef]) }
            let pattern = f.Ty(TypeKind.TYPE_CLASS, def: owner, args: [param])
            let concrete = f.Ty(TypeKind.TYPE_CLASS, def: owner, args: [f.int])
            var definition = types.ReadDefinition(extId)
            definition.extendedType = pattern
            definition.genericParams = types.StoreDeclarationIds([param])
            types.SetDefinition(extId, definition)
            let slot = f.Decl("read", [ifaceRef], f.int, owner: types.ReadType(iface).defId,
                attrs: ArenaAttr(Attribute.ABSTRACT))
            var implOwner = extId
            // The implementation's `this` parameter must be expressed in its own
            // owner's binder, otherwise the sibling arm fails for an unrelated reason.
            var methodSelf = pattern
            if (mode >= 2) {
                let sibling = types.ReadType(f.Nominal("CellSiblingExtension")).defId
                var siblingBinder = TypeSlot()
                siblingBinder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
                siblingBinder.binderId = 2
                siblingBinder.nameId = types.strings.Intern("S")
                let siblingParam = types.InternType(siblingBinder, [])
                if (mode == 2) { types.SetTypeAuxiliary(siblingParam, [ifaceRef]) }
                var siblingDef = types.ReadDefinition(sibling)
                siblingDef.extendedType = f.Ty(TypeKind.TYPE_CLASS, def: owner, args: [siblingParam])
                siblingDef.genericParams = types.StoreDeclarationIds([siblingParam])
                types.SetDefinition(sibling, siblingDef)
                implOwner = sibling
                methodSelf = siblingDef.extendedType
            }
            let method = f.Decl("read", [ArenaOptRef(types, methodSelf)], f.int, owner: implOwner)
            f.Table(ext, iface, slot, method)
            let caller = f.Fn("caller")
            let receiver = ArenaDevirtTestAllocate(caller, concrete)
            let result = caller.Value(f.int)
            caller.Invoke(slot, receiver, iface, result)
            caller.Exit(caller.entry)
            caller.Verify()

            @Expect(ArenaTypeAnalysis(caller.body).ConcreteType(receiver), concrete)
            @Expect(ArenaOptSubtype(types, concrete, iface), true)
            let rewrites = ArenaDevirtualization.RunOnPackage(f.pkg, jobs: 2)
            let call = caller.body.ReadValue(result).defExpr
            if (constrained) {
                @Expect(rewrites, 0i64)
                @Expect(ArenaKind(caller.body, call), ExprKind.INVOKE)
            } else {
                @Expect(rewrites, 1i64)
                @Expect(ArenaKind(caller.body, call), ExprKind.APPLY)
                @Expect(caller.body.ReadValue(caller.body.Operand(call, 0)).meta, method)
            }
            caller.Verify()
        }
    }

    @TestCase
    func verifyDevirtRewriteFailsClosed(): Unit {
        let f = OptPackageFixture()
        let base = f.Nominal("Base", interfaceDef: true)
        let impl = f.Nominal("Impl", parents: [base])
        let baseRef = ArenaOptRef(f.types, base)
        let implRef = ArenaOptRef(f.types, impl)
        let implDef = f.types.ReadType(impl).defId
        let slot = f.Decl("read", [baseRef], f.int, owner: f.types.ReadType(base).defId,
            attrs: ArenaAttr(Attribute.ABSTRACT))
        let method = f.Decl("read", [implRef], f.int, owner: implDef)
        let wide = f.Decl("readWide", [implRef, f.int], f.int, owner: implDef)
        let abstractImpl = f.Decl("readAbstract", [implRef], f.int, owner: implDef,
            attrs: ArenaAttr(Attribute.ABSTRACT))
        f.Table(impl, base, slot, method)
        let caller = f.Fn("caller", params: [baseRef])
        let invoke = caller.Invoke(slot, caller.params[0], base, caller.Value(f.int))
        caller.Exit(caller.entry)
        caller.Verify()

        let subtypes = HashMap<UInt64, Bool>()
        // Positive control: a concrete, well-formed target passes.
        @Expect(VerifyDevirtRewrite(f.types, caller.body, invoke, method, impl, false, subtypes), true)
        // Invalid and out-of-range targets.
        @Expect(VerifyDevirtRewrite(f.types, caller.body, invoke, ARENA_INVALID_ID, impl, false, subtypes), false)
        @Expect(VerifyDevirtRewrite(f.types, caller.body, invoke, UInt32(f.types.FunctionCount()), impl, false,
            subtypes), false)
        // Abstract targets (the interface slot itself and an abstract member).
        @Expect(VerifyDevirtRewrite(f.types, caller.body, invoke, slot, impl, false, subtypes), false)
        @Expect(VerifyDevirtRewrite(f.types, caller.body, invoke, abstractImpl, impl, false, subtypes), false)
        // Arity mismatch between call operands and the target signature.
        @Expect(VerifyDevirtRewrite(f.types, caller.body, invoke, wide, impl, false, subtypes), false)
        // Non-function (tuple) and out-of-range signature ids fail closed instead of
        // being accepted or throwing.
        let tupleSig = f.Decl("readTuple", [implRef], f.int, owner: implDef)
        var tupleRow = f.types.ReadFunction(tupleSig)
        tupleRow.signature = f.Ty(TypeKind.TYPE_TUPLE, args: [implRef, f.int])
        f.types.SetFunction(tupleSig, tupleRow)
        @Expect(VerifyDevirtRewrite(f.types, caller.body, invoke, tupleSig, impl, false, subtypes), false)
        let wildSig = f.Decl("readWild", [implRef], f.int, owner: implDef)
        var wildRow = f.types.ReadFunction(wildSig)
        wildRow.signature = f.types.TypeCount() + 1000u32
        f.types.SetFunction(wildSig, wildRow)
        @Expect(VerifyDevirtRewrite(f.types, caller.body, invoke, wildSig, impl, false, subtypes), false)
        // A receiver that is not proven.
        @Expect(VerifyDevirtRewrite(f.types, caller.body, invoke, method, ARENA_INVALID_ID, false, subtypes), false)
        // The vtable owner is checked independently of the implementation owner:
        // a bounded extension table (`extend<T> T where T <: Base`) dispatching to
        // the unconstrained class implementation must fail closed, while the same
        // table without the `where` bound (and an omitted table owner) passes.
        var boundedExtDef = ARENA_INVALID_ID
        var unboundedExtDef = ARENA_INVALID_ID
        for (bounded in [true, false]) {
            var extBinder = TypeSlot()
            extBinder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
            extBinder.binderId = if (bounded) { 7 } else { 8 }
            extBinder.nameId = f.types.strings.Intern(if (bounded) { "BoundedT" } else { "FreeT" })
            let extParam = f.types.InternType(extBinder, [])
            if (bounded) { f.types.SetTypeAuxiliary(extParam, [baseRef]) }
            let extDef = f.types.ReadType(f.Nominal(if (bounded) { "BoundedExt" } else { "FreeExt" })).defId
            var extRow = f.types.ReadDefinition(extDef)
            extRow.extendedType = extParam
            extRow.genericParams = f.types.StoreDeclarationIds([extParam])
            f.types.SetDefinition(extDef, extRow)
            if (bounded) { boundedExtDef = extDef } else { unboundedExtDef = extDef }
        }
        @Expect(f.types.ReadType(f.types.DeclarationIdAt(f.types.ReadDefinition(boundedExtDef).genericParams, 0)).auxLen != 0)
        @Expect(f.types.ReadType(f.types.DeclarationIdAt(f.types.ReadDefinition(unboundedExtDef).genericParams, 0)).auxLen, 0)
        @Expect(VerifyDevirtRewrite(f.types, caller.body, invoke, method, impl, false, subtypes,
            tableOwner: boundedExtDef), false)
        @Expect(VerifyDevirtRewrite(f.types, caller.body, invoke, method, impl, false, subtypes,
            tableOwner: unboundedExtDef), true)
        @Expect(VerifyDevirtRewrite(f.types, caller.body, invoke, method, impl, false, subtypes,
            tableOwner: implDef), true)
        @Expect(ArenaDevirtOwnerApplies(f.types, boundedExtDef, impl), false)
        @Expect(ArenaDevirtOwnerApplies(f.types, unboundedExtDef, impl), true)
        @Expect(ArenaDevirtOwnerApplies(f.types, ARENA_INVALID_ID, impl), true)
        @Expect(!caller.body.IsDeleted(invoke))
        caller.Verify()
    }

    @TestCase
    func finalClassReceiverDevirtualizesAndVirtualClassStaysVirtual(): Unit {
        for (virtualClass in [false, true]) {
            let f = OptPackageFixture()
            let base = f.Nominal("Shape", interfaceDef: true)
            let leaf = if (virtualClass) {
                f.Nominal("OpenShape", parents: [base], attrs: ArenaAttr(Attribute.VIRTUAL))
            } else {
                f.Nominal("Square", parents: [base])
            }
            let leafRef = ArenaOptRef(f.types, leaf)
            let slot = f.Decl("area", [ArenaOptRef(f.types, base)], f.int, owner: f.types.ReadType(base).defId,
                attrs: ArenaAttr(Attribute.ABSTRACT))
            let method = f.Decl("area", [leafRef], f.int, owner: f.types.ReadType(leaf).defId)
            f.Table(leaf, base, slot, method)
            let caller = f.Fn("caller", params: [leafRef])
            let result = caller.Value(f.int)
            let invoke = caller.Invoke(slot, caller.params[0], base, result)
            caller.Exit(caller.entry)
            caller.Verify()

            @Expect(ArenaTypeAnalysis(caller.body).ConcreteType(caller.params[0]),
                if (virtualClass) { ARENA_INVALID_ID } else { leaf })
            @Expect(ArenaDevirtualization.RunOnPackage(f.pkg, closedWorld: false, jobs: 1),
                if (virtualClass) { 0i64 } else { 1i64 })
            @Expect(caller.body.IsDeleted(invoke), !virtualClass)
            if (!virtualClass) {
                let apply = caller.body.ReadValue(result).defExpr
                @Assert(ArenaKind(caller.body, apply), ExprKind.APPLY)
                @Expect(caller.body.ReadValue(caller.body.Operand(apply, 0)).meta, method)
            }
            caller.Verify()
        }
    }

    // Sealed families. Sema only lets the declaring package inherit a `sealed`
    // type, so a local sealed root whose descendants are all non-open (or
    // sealed) is closed even in open world and its single target is called
    // directly, without a guard. An open leaf can still be subclassed by
    // importers, so open world keeps the exact TypeInfo guard and the INVOKE
    // fallback for it; closed world calls either leaf directly.
    @TestCase
    func sealedFamilyCallsAFinalLeafDirectlyAndGuardsAnOpenLeafInOpenWorld(): Unit {
        CheckSealedFamily(false, false, false, direct: true)
        CheckSealedFamily(false, true, false, guarded: true)
        CheckSealedFamily(true, false, false, direct: true)
        CheckSealedFamily(true, true, false, direct: true)
        // A sealed abstract middle class keeps the family closed.
        let sealedMiddle = ArenaAttr(Attribute.ABSTRACT) | ArenaAttr(Attribute.SEALED)
        CheckSealedFamily(false, false, false, middle: Some(sealedMiddle), direct: true)
    }

    // An open leaf whose method is overridden again below it is never called
    // directly: closed world sees two targets and refuses the non-final leaf as
    // a guard, and open world guards at most one visible leaf.
    @TestCase
    func sealedFamilyWithOverridingGrandchildStaysVirtual(): Unit {
        CheckSealedFamily(true, true, true)
        CheckSealedFamily(false, true, true)
    }

    // Open world fails closed whenever `sealed` does not prove the family:
    // a non-sealed abstract middle class (implicitly open) or a CJMP / imported
    // root keeps the guard; a root from another package or a private leaf (an
    // importer could inline the call) stays virtual.
    @TestCase
    func sealedFamilyWithoutALocalProofKeepsTheGuardOrStaysVirtual(): Unit {
        CheckSealedFamily(false, false, false, middle: Some(ArenaAttr(Attribute.ABSTRACT)), guarded: true)
        CheckSealedFamily(false, false, false, rootAttrs: ArenaAttr(Attribute.COMMON), guarded: true)
        CheckSealedFamily(false, false, false, rootAttrs: ArenaAttr(Attribute.SPECIFIC), guarded: true)
        CheckSealedFamily(false, false, false, rootAttrs: ArenaAttr(Attribute.IMPORTED), guarded: true)
        CheckSealedFamily(false, false, false, familyPkg: "other")
        CheckSealedFamily(false, false, false, leafAttrs: ArenaAttr(Attribute.PRIVATE))
    }

    private func CheckSealedFamily(closedWorld: Bool, openLeaf: Bool, grandchild: Bool,
        guarded!: Bool = false, direct!: Bool = false, middle!: Option<UInt64> = None, rootAttrs!: UInt64 = 0,
        leafAttrs!: UInt64 = 0, familyPkg!: String = "phase5d"): Unit {
        let f = OptPackageFixture()
        f.pkg.nativeTypeGuards = true
        let root = f.Nominal("Shape", pkgName: familyPkg,
            attrs: ArenaAttr(Attribute.ABSTRACT) | ArenaAttr(Attribute.SEALED) | rootAttrs)
        let rootRef = ArenaOptRef(f.types, root)
        let slot = f.Decl("area", [rootRef, f.int], f.int, owner: f.types.ReadType(root).defId,
            attrs: ArenaAttr(Attribute.ABSTRACT), pkgName: familyPkg)
        f.Table(root, root, slot, slot)
        let parent = if (let Some(attrs) <- middle) {
            let mid = f.Nominal("Polygon", pkgName: familyPkg, parents: [root], attrs: attrs)
            f.Table(mid, root, slot, slot)
            mid
        } else { root }
        let leafOpen = if (openLeaf) { ArenaAttr(Attribute.VIRTUAL) } else { 0u64 }
        let leaf = f.Nominal("Square", pkgName: familyPkg, parents: [parent], attrs: leafOpen | leafAttrs)
        let leafMethod = ArenaDevirtTestOverride(f, leaf, root, slot)
        if (grandchild) {
            let tile = f.Nominal("Tile", parents: [leaf])
            ArenaDevirtTestOverride(f, tile, root, slot)
        }
        let caller = f.Fn("apply", params: [rootRef, f.int], ret: f.int)
        let result = caller.Value(f.int)
        let invoke = caller.body.AppendExpr(caller.entry, ExprKind.INVOKE,
            [caller.Ref(slot), caller.params[0], caller.params[1]], result: result,
            payload: [0u64, UInt64(rootRef), 0u64, 1u64, 0u64])
        caller.Exit(caller.entry, args: [result])
        caller.Verify()
        // Guards need the late (inlineDirect) pass; a direct call is checked
        // before inlining so its target stays observable.
        ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, closedWorld: closedWorld, jobs: 1,
            inlineDirect: !direct)
        let body = caller.body
        @Expect(body.IsDeleted(invoke), direct)
        @Expect(caller.Count(ExprKind.INVOKE), if (direct) { 0 } else { 1 })
        @Expect(caller.Count(ExprKind.GET_RTTI), if (guarded) { 1 } else { 0 })
        @Expect(caller.Count(ExprKind.GET_RTTI_STATIC), if (guarded) { 1 } else { 0 })
        @Expect(caller.Count(ExprKind.APPLY), if (guarded || direct) { 1 } else { 0 })
        if (guarded) {
            @Assert(caller.Count(ExprKind.GET_RTTI_STATIC), 1)
            @Expect(ArenaOptWords(body, caller.First(ExprKind.GET_RTTI_STATIC))[0], UInt64(leaf))
            @Expect(body.Operand(invoke, 1), caller.params[0])
        }
        if (guarded || direct) {
            @Assert(caller.Count(ExprKind.APPLY), 1)
            let apply = caller.First(ExprKind.APPLY)
            @Expect(body.ReadValue(body.Operand(apply, 0)).meta, leafMethod)
            @Expect(body.Operand(apply, 2), caller.params[1])
        }
        caller.Verify()
    }

    // A class that implements an interface method only through the interface's
    // default body: its vtable row names the interface-owned function itself
    // (the deserializer copies the default instance into the row). Every
    // devirtualized form must call that default, never a class method.
    @TestCase
    func defaultOnlyImplementationDevirtualizesToTheInterfaceDefault(): Unit {
        // Exact final receiver, open world: direct call with an upcast receiver.
        CheckDefaultOnly(false, 1, 0, exactReceiver: true, direct: true)
        // Interface receiver, closed world, sole implementor.
        CheckDefaultOnly(true, 1, 0, direct: true)
        // Two default-only implementors agree on the same target.
        CheckDefaultOnly(true, 2, 0, direct: true)
    }

    // A guard only names a leaf-owned override, so an inherited default stays
    // virtual. In a mixed family the override gets an arm and the default-only
    // class reaches the INVOKE fallback. A foreign implementor keeps reaching
    // its own override through the INVOKE.
    @TestCase
    func defaultOnlyImplementationWithoutProofStaysVirtual(): Unit {
        CheckDefaultOnly(false, 1, 0)
        CheckDefaultOnly(true, 1, 1, guarded: true)
        CheckDefaultOnly(false, 1, 1, guarded: true)
        CheckDefaultOnly(false, 1, 0, remote: true)
    }

    private func CheckDefaultOnly(closedWorld: Bool, defaults: Int64, overrides: Int64,
        exactReceiver!: Bool = false, direct!: Bool = false, remote!: Bool = false, guarded!: Bool = false): Unit {
        let f = OptPackageFixture()
        f.pkg.nativeTypeGuards = true
        let iface = f.Nominal("Named", interfaceDef: true)
        let ifaceDef = f.types.ReadType(iface).defId
        let ifaceRef = ArenaOptRef(f.types, iface)
        let fallback = f.Fn("rank", params: [ifaceRef, f.int], ret: f.int, owner: ifaceDef)
        fallback.Exit(fallback.entry, args: [fallback.params[1]])
        fallback.Verify()
        var first = ARENA_INVALID_ID
        for (i in 0..defaults) {
            let cls = f.Nominal("Plain${i}", parents: [iface])
            f.Table(cls, iface, fallback.id, fallback.id)
            if (i == 0) { first = cls }
        }
        var overriding = ARENA_INVALID_ID
        for (i in 0..overrides) {
            let cls = f.Nominal("Custom${i}", parents: [iface])
            overriding = ArenaDevirtTestOverride(f, cls, iface, fallback.id)
        }
        if (remote) {
            let cls = f.Nominal("Remote", parents: [iface], pkgName: "other")
            overriding = ArenaDevirtTestOverride(f, cls, iface, fallback.id)
        }
        let receiver = if (exactReceiver) { ArenaOptRef(f.types, first) } else { ifaceRef }
        let caller = f.Fn("apply", params: [receiver, f.int], ret: f.int)
        let result = caller.Value(f.int)
        let invoke = caller.body.AppendExpr(caller.entry, ExprKind.INVOKE,
            [caller.Ref(fallback.id), caller.params[0], caller.params[1]], result: result,
            payload: [0u64, UInt64(ifaceRef), 0u64, 1u64, 0u64])
        caller.Exit(caller.entry, args: [result])
        caller.Verify()
        ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, closedWorld: closedWorld, jobs: 1,
            inlineDirect: !direct)
        let body = caller.body
        @Expect(body.IsDeleted(invoke), direct)
        @Expect(caller.Count(ExprKind.INVOKE), if (direct) { 0 } else { 1 })
        @Expect(caller.Count(ExprKind.GET_RTTI), if (guarded) { 1 } else { 0 })
        @Expect(caller.Count(ExprKind.APPLY), if (direct || guarded) { 1 } else { 0 })
        if (direct) {
            @Assert(caller.Count(ExprKind.APPLY), 1)
            let apply = caller.First(ExprKind.APPLY)
            @Expect(body.ReadValue(body.Operand(apply, 0)).meta, fallback.id)
            @Expect(body.ReadValue(body.Operand(apply, 0)).meta != overriding, true)
            let self = body.ReadValue(body.Operand(apply, 1))
            @Expect(self.typeId, ifaceRef)
            if (exactReceiver) {
                @Expect(ArenaKind(body, self.defExpr), ExprKind.CLASS_STATIC_CAST)
                @Expect(body.Operand(self.defExpr, 0), caller.params[0])
            } else {
                @Expect(body.Operand(apply, 1), caller.params[0])
            }
            @Expect(body.Operand(apply, 2), caller.params[1])
        } else {
            @Expect(body.ReadValue(body.Operand(invoke, 0)).meta, fallback.id)
            @Expect(body.Operand(invoke, 1), caller.params[0])
            if (guarded) {
                @Assert(caller.Count(ExprKind.GET_RTTI_STATIC), 1)
                let arm = caller.First(ExprKind.APPLY)
                @Expect(body.ReadValue(body.Operand(arm, 0)).meta, overriding)
                @Expect(ArenaOptWords(body, caller.First(ExprKind.GET_RTTI_STATIC))[0],
                    UInt64(f.types.ReadDefinition(f.types.ReadFunction(overriding).owner).typeId))
            }
        }
        caller.Verify()
    }

    // Regression: multi-CGU codegen promotes cross-CGU INTERNAL `$devirt$` clones to
    // weak/linkonce global symbols within a package. Two distinct packages that
    // devirtualize the same imported generic method at the same `FunctionCount()` must
    // emit distinct package-qualified symbol names so the linker cannot merge
    // ABI-incompatible instantiations (e.g. value-type sret vs reference return).
    @TestCase
    func devirtualizedGenericClonesCarryDistinctPackageTagsAcrossPackages(): Unit {
        let buildCloneName = { pkgName: String =>
            let d = ArenaIteratorDispatchFixture(pkgName: pkgName)
            let f = d.f
            let iterator = d.Iterator(f.int)
            let iface = d.Interface(f.int)
            let method = f.Fn("next", params: [ArenaOptRef(f.types, d.rawIterator)], ret: d.iteratorBinder,
                owner: d.iteratorId, attrs: ArenaAttr(Attribute.IMPORTED))
            let out = method.Value(d.iteratorBinder)
            method.body.AppendExpr(method.entry, ExprKind.ALLOCATE, [], result: out, payload: [UInt64(d.iteratorBinder)])
            method.Exit(method.entry, args: [out])
            method.Verify()
            f.pkg.srcCodeImportedFuncs.add(method.id)
            d.Table(method.id)
            let caller = f.Fn("iterate")
            let allocated = ArenaDevirtTestAllocate(caller, iterator)
            let receiver = ArenaDevirtTestCast(caller, allocated, ArenaOptRef(f.types, iface))
            let result = caller.Value(f.int)
            caller.Invoke(d.slot, receiver, iface, result)
            caller.Exit(caller.entry)
            caller.Verify()
            @Assert(ArenaDevirtualization.RunOnPackage(f.pkg, jobs: 1), 1)
            let apply = caller.First(ExprKind.APPLY)
            let clonedId = caller.body.ReadValue(caller.body.Operand(apply, 0)).meta
            @Assert(clonedId != method.id)
            return f.types.ReadString(f.types.ReadFunction(clonedId).name)
        }
        let nameA = buildCloneName("cjcj::parse")
        let nameB = buildCloneName("cjcj::incremental_compilation")
        @Expect(nameA.contains("$devirt$"))
        @Expect(nameB.contains("$devirt$"))
        @Expect(nameA != nameB)
        @Expect(nameA.contains("$Pcjcj_3a_3aparse"))
        @Expect(nameB.contains("$Pcjcj_3a_3aincremental_5fcompilation"))
    }

    @TestCase
    func closedWorldAbstractClassGuardsAreExhaustiveAndDropFallbackInvoke(): Unit {
        for (throwing in [false, true]) {
            let f = OptPackageFixture()
            f.pkg.nativeTypeGuards = true
            let root = f.Nominal("Expr", attrs: ArenaAttr(Attribute.ABSTRACT) | ArenaAttr(Attribute.VIRTUAL))
            let ref = ArenaOptRef(f.types, root)
            let slot = f.Decl("eval", [ref, f.int], f.int, owner: f.types.ReadType(root).defId,
                attrs: ArenaAttr(Attribute.ABSTRACT))
            f.Table(root, root, slot, slot)
            let num = f.Nominal("Num", parents: [root])
            let add = f.Nominal("Add", parents: [root])
            let numEval = ArenaDevirtTestOverride(f, num, root, slot)
            let addEval = ArenaDevirtTestOverride(f, add, root, slot)
            let caller = f.Fn("run", params: [ref, f.int], ret: f.int)
            let result = caller.Value(f.int)
            if (throwing) {
                let normal = caller.Block()
                let handler = caller.Block()
                caller.body.SetCatchTypes(handler, [f.int])
                caller.body.AppendExpr(caller.entry, ExprKind.TRY_INVOKE,
                    [caller.Ref(slot), caller.params[0], caller.params[1], caller.Target(normal), caller.Target(handler)],
                    result: result, payload: [0u64, UInt64(ref), 0u64, 1u64, 0u64])
                caller.Exit(normal, args: [result])
                caller.Exit(handler, args: [caller.params[1]])
            } else {
                caller.body.AppendExpr(caller.entry, ExprKind.INVOKE,
                    [caller.Ref(slot), caller.params[0], caller.params[1]], result: result,
                    payload: [0u64, UInt64(ref), 0u64, 1u64, 0u64])
                caller.Exit(caller.entry, args: [result])
            }
            caller.Verify()
            ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, closedWorld: true, jobs: 1, inlineDirect: true)
            @Expect(caller.Count(ExprKind.INVOKE), 0)
            @Expect(caller.Count(ExprKind.TRY_INVOKE), 0)
            @Expect(caller.Count(ExprKind.GET_RTTI), 1)
            @Expect(caller.Count(ExprKind.GET_RTTI_STATIC), 1)
            @Expect(caller.Count(ExprKind.BRANCH), 1)
            @Expect(caller.Count(if (throwing) { ExprKind.TRY_APPLY } else { ExprKind.APPLY }), 2)
            let callees = HashSet<FuncId>()
            let expectedKind = if (throwing) { ExprKind.TRY_APPLY } else { ExprKind.APPLY }
            for (expr in 0..caller.body.ExprCount()) {
                if (!caller.body.IsDeleted(expr) && ArenaKind(caller.body, expr) == expectedKind) {
                    callees.add(caller.body.ReadValue(caller.body.Operand(expr, 0)).meta)
                }
            }
            @Expect(callees.contains(numEval))
            @Expect(callees.contains(addEval))
            caller.Verify()
        }
    }

    @TestCase
    func nonEscapingLocalRawArrayNarrowsMonomorphicAndBimorphicDispatch(): Unit {
        let f = OptPackageFixture()
        f.pkg.nativeTypeGuards = true
        let root = f.Nominal("Shape", attrs: ArenaAttr(Attribute.VIRTUAL))
        let ref = ArenaOptRef(f.types, root)
        let baseArea = f.Fn("area", params: [ref, f.int], ret: f.int, owner: f.types.ReadType(root).defId)
        baseArea.Exit(baseArea.entry, args: [baseArea.params[1]])
        baseArea.Verify()
        f.Table(root, root, baseArea.id, baseArea.id)
        let sq = f.Nominal("Sq", parents: [root])
        let circ = f.Nominal("Circ", parents: [root])
        let tri = f.Nominal("Tri", parents: [root])
        let hex = f.Nominal("Hex", parents: [root])
        let leaf = f.Nominal("Leaf", parents: [root])
        let sqArea = ArenaDevirtTestOverride(f, sq, root, baseArea.id)
        let circArea = ArenaDevirtTestOverride(f, circ, root, baseArea.id)
        let _ = ArenaDevirtTestOverride(f, tri, root, baseArea.id)
        let _ = ArenaDevirtTestOverride(f, hex, root, baseArea.id)
        // Leaf inherits Shape.area directly.
        f.Table(leaf, root, baseArea.id, baseArea.id)

        let rawTy = f.Ty(TypeKind.TYPE_RAWARRAY, args: [ref])
        let rawRefTy = ArenaOptRef(f.types, rawTy)
        let escapeDecl = f.Decl("escape", [rawRefTy], f.unit)

        // 1. Monomorphic local RawArray (Sq) in a 5-leaf hierarchy -> direct APPLY Sq.area
        let mono = f.Fn("mono", params: [f.int], ret: f.int)
        let two = mono.Value(f.int)
        mono.body.AppendExpr(mono.entry, ExprKind.CONSTANT, [ArenaOptLiteral(mono.body, f.int, LiteralKind.INT, bits: 2)], result: two)
        let mRaw = mono.Value(rawRefTy)
        mono.body.AppendExpr(mono.entry, ExprKind.RAW_ARRAY_ALLOCATE, [two], result: mRaw, payload: [UInt64(ref)])
        let sqObj = ArenaDevirtTestCast(mono, ArenaDevirtTestAllocate(mono, sq), ref)
        mono.body.AppendExpr(mono.entry, ExprKind.RAW_ARRAY_INIT_BY_VALUE, [mRaw, two, sqObj], result: mono.Value(f.unit))
        let mElem = mono.Value(ref)
        mono.body.AppendExpr(mono.entry, ExprKind.INTRINSIC, [mRaw, mono.params[0]], result: mElem,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET_UNCHECKED))])
        let mRes = mono.Value(f.int)
        mono.body.AppendExpr(mono.entry, ExprKind.INVOKE, [mono.Ref(baseArea.id), mElem, mono.params[0]], result: mRes,
            payload: [0u64, UInt64(ref), 0u64, 1u64, 0u64])
        mono.Exit(mono.entry, args: [mRes])
        mono.Verify()

        // 2. Inherited-method local RawArray (Leaf) -> direct APPLY Shape.area
        let inh = f.Fn("inherited", params: [f.int], ret: f.int)
        let iTwo = inh.Value(f.int)
        inh.body.AppendExpr(inh.entry, ExprKind.CONSTANT, [ArenaOptLiteral(inh.body, f.int, LiteralKind.INT, bits: 2)], result: iTwo)
        let iRaw = inh.Value(rawRefTy)
        inh.body.AppendExpr(inh.entry, ExprKind.RAW_ARRAY_ALLOCATE, [iTwo], result: iRaw, payload: [UInt64(ref)])
        let leafObj = ArenaDevirtTestCast(inh, ArenaDevirtTestAllocate(inh, leaf), ref)
        inh.body.AppendExpr(inh.entry, ExprKind.RAW_ARRAY_INIT_BY_VALUE, [iRaw, iTwo, leafObj], result: inh.Value(f.unit))
        let iElem = inh.Value(ref)
        inh.body.AppendExpr(inh.entry, ExprKind.INTRINSIC, [iRaw, inh.params[0]], result: iElem,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET_UNCHECKED))])
        let iRes = inh.Value(f.int)
        inh.body.AppendExpr(inh.entry, ExprKind.INVOKE, [inh.Ref(baseArea.id), iElem, inh.params[0]], result: iRes,
            payload: [0u64, UInt64(ref), 0u64, 1u64, 0u64])
        inh.Exit(inh.entry, args: [iRes])
        inh.Verify()

        // 3. Bimorphic local RawArray ({Sq, Circ}) -> exhaustive guard: 1 BRANCH, 2 APPLY, 0 INVOKE
        let bi = f.Fn("bi", params: [f.int], ret: f.int)
        let bTwo = bi.Value(f.int)
        bi.body.AppendExpr(bi.entry, ExprKind.CONSTANT, [ArenaOptLiteral(bi.body, f.int, LiteralKind.INT, bits: 2)], result: bTwo)
        let bRaw = bi.Value(rawRefTy)
        bi.body.AppendExpr(bi.entry, ExprKind.RAW_ARRAY_ALLOCATE, [bTwo], result: bRaw, payload: [UInt64(ref)])
        let bSq = ArenaDevirtTestCast(bi, ArenaDevirtTestAllocate(bi, sq), ref)
        let bCirc = ArenaDevirtTestCast(bi, ArenaDevirtTestAllocate(bi, circ), ref)
        bi.body.AppendExpr(bi.entry, ExprKind.RAW_ARRAY_LITERAL_INIT, [bRaw, bSq, bCirc], result: bi.Value(f.unit))
        let bElem = bi.Value(ref)
        bi.body.AppendExpr(bi.entry, ExprKind.INTRINSIC, [bRaw, bi.params[0]], result: bElem,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET_UNCHECKED))])
        let bRes = bi.Value(f.int)
        bi.body.AppendExpr(bi.entry, ExprKind.INVOKE, [bi.Ref(baseArea.id), bElem, bi.params[0]], result: bRes,
            payload: [0u64, UInt64(ref), 0u64, 1u64, 0u64])
        bi.Exit(bi.entry, args: [bRes])
        bi.Verify()

        // 4. Negative counterexample: escaped RawArray must stay virtual (1 INVOKE)
        let esc = f.Fn("escaped", params: [f.int], ret: f.int)
        let eTwo = esc.Value(f.int)
        esc.body.AppendExpr(esc.entry, ExprKind.CONSTANT, [ArenaOptLiteral(esc.body, f.int, LiteralKind.INT, bits: 2)], result: eTwo)
        let eRaw = esc.Value(rawRefTy)
        esc.body.AppendExpr(esc.entry, ExprKind.RAW_ARRAY_ALLOCATE, [eTwo], result: eRaw, payload: [UInt64(ref)])
        let eSq = ArenaDevirtTestCast(esc, ArenaDevirtTestAllocate(esc, sq), ref)
        esc.body.AppendExpr(esc.entry, ExprKind.RAW_ARRAY_INIT_BY_VALUE, [eRaw, eTwo, eSq], result: esc.Value(f.unit))
        esc.Apply(esc.entry, escapeDecl, args: [eRaw], result: esc.Value(f.unit))
        let eElem = esc.Value(ref)
        esc.body.AppendExpr(esc.entry, ExprKind.INTRINSIC, [eRaw, esc.params[0]], result: eElem,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET_UNCHECKED))])
        let eRes = esc.Value(f.int)
        esc.body.AppendExpr(esc.entry, ExprKind.INVOKE, [esc.Ref(baseArea.id), eElem, esc.params[0]], result: eRes,
            payload: [0u64, UInt64(ref), 0u64, 1u64, 0u64])
        esc.Exit(esc.entry, args: [eRes])
        esc.Verify()

        // 5. Negative counterexample: partially initialized RawArray (only index 0 of 2 set) stays virtual
        let part = f.Fn("partial", params: [f.int], ret: f.int)
        let pTwo = part.Value(f.int)
        let pZero = part.Value(f.int)
        part.body.AppendExpr(part.entry, ExprKind.CONSTANT, [ArenaOptLiteral(part.body, f.int, LiteralKind.INT, bits: 2)], result: pTwo)
        part.body.AppendExpr(part.entry, ExprKind.CONSTANT, [ArenaOptLiteral(part.body, f.int, LiteralKind.INT, bits: 0)], result: pZero)
        let pRaw = part.Value(rawRefTy)
        part.body.AppendExpr(part.entry, ExprKind.RAW_ARRAY_ALLOCATE, [pTwo], result: pRaw, payload: [UInt64(ref)])
        let pSq = ArenaDevirtTestCast(part, ArenaDevirtTestAllocate(part, sq), ref)
        part.body.AppendExpr(part.entry, ExprKind.INTRINSIC, [pRaw, pZero, pSq], result: part.Value(f.unit),
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_SET))])
        let pElem = part.Value(ref)
        part.body.AppendExpr(part.entry, ExprKind.INTRINSIC, [pRaw, part.params[0]], result: pElem,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET_UNCHECKED))])
        let pRes = part.Value(f.int)
        part.body.AppendExpr(part.entry, ExprKind.INVOKE, [part.Ref(baseArea.id), pElem, part.params[0]], result: pRes,
            payload: [0u64, UInt64(ref), 0u64, 1u64, 0u64])
        part.Exit(part.entry, args: [pRes])
        part.Verify()

        ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, closedWorld: true, jobs: 1, inlineDirect: true)

        @Expect(mono.Count(ExprKind.INVOKE), 0)
        @Expect(mono.Count(ExprKind.APPLY), 1)
        @Expect(mono.body.ReadValue(mono.body.Operand(mono.First(ExprKind.APPLY), 0)).meta, sqArea)
        mono.Verify()

        @Expect(inh.Count(ExprKind.INVOKE), 0)
        @Expect(inh.Count(ExprKind.APPLY), 1)
        @Expect(inh.body.ReadValue(inh.body.Operand(inh.First(ExprKind.APPLY), 0)).meta, baseArea.id)
        inh.Verify()

        @Expect(bi.Count(ExprKind.INVOKE), 0)
        @Expect(bi.Count(ExprKind.GET_RTTI), 1)
        @Expect(bi.Count(ExprKind.GET_RTTI_STATIC), 1)
        @Expect(bi.Count(ExprKind.BRANCH), 1)
        @Expect(bi.Count(ExprKind.APPLY), 2)
        let biCallees = HashSet<FuncId>()
        for (expr in 0..bi.body.ExprCount()) {
            if (!bi.body.IsDeleted(expr) && ArenaKind(bi.body, expr) == ExprKind.APPLY) {
                biCallees.add(bi.body.ReadValue(bi.body.Operand(expr, 0)).meta)
            }
        }
        @Expect(biCallees.contains(sqArea))
        @Expect(biCallees.contains(circArea))
        bi.Verify()

        @Expect(esc.Count(ExprKind.INVOKE), 1)
        @Expect(esc.Count(ExprKind.GET_RTTI), 0)
        esc.Verify()

        @Expect(part.Count(ExprKind.INVOKE), 1)
        @Expect(part.Count(ExprKind.GET_RTTI), 0)
        part.Verify()
    }
}
