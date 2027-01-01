package cjcj::chir.opt

import cjcj::chir.*
import cjcj::basic.{Linkage as BasicLinkage, LinkageToInt as BasicLinkageIndex}
import cjcj::option.OptimizationLevel
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class ArenaGuardedDispatchTest {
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
}
