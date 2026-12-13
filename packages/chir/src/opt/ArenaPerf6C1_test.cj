package cjcj::chir.opt

import cjcj::chir.*
import cjcj::chir.ser.ArenaTestWireBytes
import std.unittest.*
import std.unittest.testmacro.*

// String equality alone cannot distinguish an interned value from a UTF-8 copy.
private func SameArenaStringStorage(a: String, b: String): Bool {
    unsafe {
        let left = acquireArrayRawData(a.rawData())
        let right = acquireArrayRawData(b.rawData())
        let same = left.pointer.toUIntNative() == right.pointer.toUIntNative()
        releaseArrayRawData(right)
        releaseArrayRawData(left)
        return same
    }
}

@Test
class ArenaPerf6C1Test {
    @TestCase
    func frozenReadersShareInternedBytesAndReleaseOnFailure(): Unit {
        let types = ChirTypeArena()
        let value = "compilation.编译.🙂"
        let id = types.strings.Intern(value)
        @Assert(types.strings.Intern(String.fromUtf8(value.toArray())), id)
        @Assert(SameArenaStringStorage(value, types.ReadString(id)))
        var signature = TypeSlot()
        signature.kind = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
        let ty = types.InternType(signature, [types.invalidType])
        var rejected = false
        try {
            types.WithReadOnlyTypes({ =>
                let tasks = Array<Future<Bool>>(8, { _ =>
                    spawn {
                        var ok = true
                        for (_ in 0..128) {
                            ok = ok && types.TypeCount() == 2 && types.TypeArgument(ty, 0) == types.invalidType &&
                                SameArenaStringStorage(value, types.ReadString(id))
                        }
                        ok
                    }
                })
                var shared = true
                for (task in tasks) { if (!task.get()) { shared = false } }
                @Expect(shared)
                @Expect(ArenaThrows<IllegalArgumentException>({ => let _ = types.WithReadOnlyTypes({ => () }) }))
                var denied = false
                try { types.strings.Intern("blocked") } catch (_: IllegalArgumentException) { denied = true }
                @Expect(denied)
                types.AddFunction(FuncSlot())
            })
        } catch (_: IllegalArgumentException) { rejected = true }
        @Expect(rejected)
        @Expect(types.AddFunction(FuncSlot()), 0u32)
        @Expect(types.strings.Intern("after join"), id + 1)
    }

    @TestCase
    func globalUseIndexReusesCleanRowsAndRefreshesBothKinds(): Unit {
        let f = OptPackageFixture()
        let caller = f.Fn("caller")
        let callee = f.Decl("callee", [], f.unit)
        let call = caller.Apply(caller.entry, callee)
        var global = GlobalSlot()
        global.typeId = f.int
        let g = f.types.AddGlobal(global)
        let value = caller.body.CreateValue(ARENA_GLOBAL, f.int, meta: g)
        let exit = caller.Exit(caller.entry, args: [value])
        f.pkg.EnsureGlobalUses()
        let calls = f.pkg.funcUses[callee]
        let loads = f.pkg.globalUses[g]
        @Assert(calls.size, 1)
        @Assert(loads.size, 1)
        for (_ in 0..8) {
            @Expect(refEq(calls, f.pkg.funcUses[callee]))
            @Expect(refEq(loads, f.pkg.globalUses[g]))
        }
        @Expect(f.pkg.globalUsesRebuildCount, 1)
        caller.body.RemoveExpr(call)
        caller.body.RemoveExpr(exit)
        let newExit = caller.Exit(caller.entry, args: [value])
        f.pkg.MarkGlobalUsesDirty()
        f.pkg.MarkGlobalUsesDirty()
        @Expect(!f.pkg.funcUses.contains(callee))
        @Expect(f.pkg.globalUses[g][0][1], newExit)
        @Expect(!refEq(loads, f.pkg.globalUses[g]))
        f.pkg.DetachBody(caller.id)
        @Expect(!f.pkg.globalUses.contains(g))
    }

    @TestCase
    func directInsertBeforeKeepsLeafAndDCERefreshesCachedUses(): Unit {
        let f = OptPackageFixture()
        let entry = f.Fn("entry", kind: FuncKind.MAIN_ENTRY)
        let leaf = f.Fn("leaf", attrs: 1u64 << AttributeIndex(Attribute.PRIVATE))
        leaf.Exit(leaf.entry)
        let exit = entry.Exit(entry.entry)
        let unreachable = entry.Block()
        let deadCallee = f.Decl("deadCallee", [], f.unit)
        entry.Apply(unreachable, deadCallee)
        entry.Exit(unreachable)
        let target = entry.Ref(leaf.id)
        f.pkg.EnsureGlobalUses()
        @Assert(!f.pkg.funcUses.contains(leaf.id))
        @Assert(f.pkg.funcUses.contains(deadCallee))
        @Assert(f.pkg.globalUsesRebuildCount, 1)

        let call = entry.body.InsertBefore(exit, ExprKind.APPLY, [target],
            payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
        ArenaSmallOpts(f.pkg).RunUselessFuncElimination()
        @Assert(f.pkg.HasBody(leaf.id))
        @Assert(f.pkg.funcUses[leaf.id][0][1], call)
        @Assert(f.pkg.globalUsesRebuildCount, 2)
        @Assert(ArenaCFGSimplify.RunDCE(entry.body) > 0)
        f.pkg.EnsureGlobalUses()
        @Expect(!f.pkg.funcUses.contains(deadCallee))
        @Expect(f.pkg.funcUses[leaf.id][0][1], call)
        @Expect(f.pkg.globalUsesRebuildCount, 3)

        let view = ChirArenaPackage(f.types)
        view.AddFunctionBody(entry.id, entry.body)
        @Assert(view.funcUses.contains(leaf.id))
        entry.body.RemoveExpr(call)
        @Expect(!view.funcUses.contains(leaf.id))
        @Expect(!f.pkg.funcUses.contains(leaf.id))
        view.SetBody(entry.id, ChirFuncArena(f.types, functionId: entry.id))
        view.EnsureGlobalUses()
        let before = view.globalUsesRebuildCount
        entry.body.RemoveExpr(exit)
        view.EnsureGlobalUses()
        @Expect(view.globalUsesRebuildCount, before)
    }

    @TestCase
    func importedValueRemovalUsesOneIndexForAllDeletedCalls(): Unit {
        let f = OptPackageFixture()
        let caller = f.Fn("caller")
        let dead = Array<FuncId>(4, { i => f.Decl("dead" + i.toString(), [], f.unit) })
        let calls = Array<ExprId>(dead.size, { i => caller.Apply(caller.entry, dead[i]) })
        caller.Exit(caller.entry)
        ArenaReplaceSrcCodeImportedVal().Run(f.pkg, uselessLambda: dead)
        @Expect(f.pkg.globalUsesRebuildCount, 1)
        for (call in calls) { @Expect(caller.body.IsDeleted(call)) }
        @Expect(f.pkg.funcUses.isEmpty())
        @Expect(f.pkg.globalUsesRebuildCount, 2)
    }

    @TestCase
    func deadChainDropsDuplicateEdgesAndKeepsLiveAndRecursiveBodies(): Unit {
        let f = OptPackageFixture()
        let attr = 1u64 << AttributeIndex(Attribute.PRIVATE)
        let c = f.Fn("C", attrs: attr)
        let b = f.Fn("B", attrs: attr)
        let a = f.Fn("A", attrs: attr)
        let exported = f.Fn("exported", attrs: attr)
        var row = f.types.ReadFunction(exported.id)
        row.linkage = UInt8(CHIRFB_LINKAGE_EXTERNAL)
        f.types.SetFunction(exported.id, row)
        let live = f.Fn("live", attrs: attr)
        let recursive = f.Fn("recursive", attrs: attr)
        a.Apply(a.entry, b.id)
        a.Apply(a.entry, b.id)
        b.Apply(b.entry, c.id)
        exported.Apply(exported.entry, live.id)
        recursive.Apply(recursive.entry, recursive.id)
        for (fn in [a, b, c, exported, live, recursive]) { fn.Exit(fn.entry) }
        let opt = ArenaSmallOpts(f.pkg)
        @Expect(opt.RunUselessFuncElimination(), 3)
        for (fn in [a, b, c]) {
            @Expect(!f.pkg.HasBody(fn.id))
            @Expect(!f.types.ReadFunction(fn.id).defined)
        }
        for (fn in [exported, live, recursive]) { @Expect(f.pkg.HasBody(fn.id)) }
        @Expect(opt.RunUselessFuncElimination(), 0)
    }

    @TestCase
    func arrayListMissSkipsCallGraphDispatchNameInterning(): Unit {
        let f = OptPackageFixture()
        let owner = f.Nominal("Receiver")
        let method = f.Decl("add", [owner], f.int, owner: f.types.ReadType(owner).defId)
        let fn = f.Fn("caller", params: [owner])
        let call = fn.Invoke(method, fn.params[0], owner, fn.Value(f.int))
        fn.body.SetExprPayload(call, [0u64, UInt64(owner), 2u64, 1u64, 0u64])
        fn.Exit(fn.entry)
        let before = f.types.strings.Intern("before")
        @Expect(ArenaSmallOpts(f.pkg).RunArrayListOpt(), 0)
        let after = f.types.strings.Intern("after")
        @Expect(after, before + 1)
        // Positive control: dispatch resolution interns the overflow-prefixed name.
        ArenaCallGraph(f.pkg)
        @Expect(f.types.strings.Intern("control"), after + 2)
    }

    private func RewrittenArrays(jobs: Int64): Array<UInt8> {
        let f = OptPackageFixture()
        let sideEffect = f.Decl("sideEffect", [], f.unit)
        for (i in 0..8) {
            let item = f.Nominal("Item" + i.toString(), kind: TypeKind.TYPE_STRUCT)
            f.Member(item, "number", f.int)
            let raw = f.Ty(TypeKind.TYPE_RAWARRAY, args: [item])
            let fn = f.Fn("caller" + i.toString(), params: [raw, f.int])
            let element = fn.Value(item)
            fn.body.AppendExpr(fn.entry, ExprKind.INTRINSIC, fn.params, result: element,
                payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET_UNCHECKED))])
            let unit = fn.Value(f.unit)
            fn.Apply(fn.entry, sideEffect, result: unit)
            let field = fn.Value(f.int)
            fn.body.AppendExpr(fn.entry, ExprKind.FIELD, [element], result: field, payload: [0u64])
            fn.Exit(fn.entry, args: [unit])
        }
        let opt = ArenaSmallOpts(f.pkg, jobs: jobs)
        @Expect(opt.RunGetRefToArrayElem(), 8)
        @Expect(opt.RunUnitUnify(), 8)
        return ArenaTestWireBytes(f.pkg)
    }

    @TestCase
    func parallelEditsAssignTheSameReferenceTypesAndLiteralsAsSerial(): Unit {
        @Expect(RewrittenArrays(4), RewrittenArrays(1))
    }

    @TestCase
    func modifiedBodyRunsFullVerifierWhenEnabled(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("malformed")
        let tail = fn.Block()
        fn.Jump(fn.entry, tail)
        fn.Exit(tail)
        fn.body.CreateGroup()
        let result = try {
            ArenaSmallOpts(f.pkg, jobs: 2).RunMergeBlocks()
            ""
        } catch (e: IllegalArgumentException) { e.message }
        @Expect(result, if (ChirArenaVerifier.ShouldVerifyByDefault()) { "unreachable arena group" } else { "" })
        @Expect(f.types.strings.Read(f.types.strings.Intern("after")), "after")
    }

    @TestCase
    func unitToVoidFinalizesEveryModifiedBodyAfterVerifyFailure(): Unit {
        let f = OptPackageFixture()
        for (i in 0..3) {
            let fn = f.Fn("init" + i.toString(), kind: FuncKind.GLOBALVAR_INIT)
            fn.Exit(fn.entry)
            // Two malformed bodies guarantee a failure before the last finalization in any set order.
            if (i < 2) { fn.body.CreateGroup() }
            let key = (UInt64(fn.id) << 32) | UInt64(fn.entry)
            f.pkg.wireMetadata.predecessorOrder[key] = []
        }
        let result = try {
            ArenaSmallOpts(f.pkg).RunUnit2Void()
            ""
        } catch (e: IllegalArgumentException) { e.message }
        @Expect(result, if (ChirArenaVerifier.ShouldVerifyByDefault()) { "unreachable arena group" } else { "" })
        @Expect(f.pkg.wireMetadata.predecessorOrder.size, 0)
    }

    @TestCase
    func parallelMergeCompressesReverseNumberedChains(): Unit {
        let f = OptPackageFixture()
        let functions = Array<OptBodyFixture>(12, { i => f.Fn("chain" + i.toString()) })
        let exits = Array<ExprId>(functions.size, { i =>
            let fn = functions[i]
            var head = fn.Block()
            let exit = fn.Exit(head)
            for (_ in 0..9) {
                let pred = fn.Block()
                fn.Jump(pred, head)
                head = pred
            }
            fn.Jump(fn.entry, head)
            exit
        })
        let opt = ArenaSmallOpts(f.pkg, jobs: 4)
        @Expect(opt.RunMergeBlocks(), 120)
        @Expect(opt.RunMergeBlocks(), 0)
        for (i in 0..functions.size) {
            let fn = functions[i]
            @Expect(fn.body.ReadGroup(fn.group).blockLen, 1u32)
            @Expect(fn.body.ReadBlock(fn.entry).firstExpr, exits[i])
            @Expect(fn.body.ReadBlock(fn.entry).lastExpr, exits[i])
            @Expect(fn.body.ReadLink(exits[i]).parent, fn.entry)
            fn.Verify()
        }
    }
}
