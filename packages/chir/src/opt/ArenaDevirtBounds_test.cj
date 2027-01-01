package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private enum ReceiverRoute { Upcast | SameSlot | MixedSlot | EscapedSlot | OpenFamily }

@Test
class ArenaDevirtBoundsTest {
    private static let PUBLIC_FINAL = ArenaAttr(Attribute.PUBLIC) | ArenaAttr(Attribute.FINAL)

    private func Interface(f: OptPackageFixture): (ChirTypeId, FuncId) {
        let iface = f.Nominal("Op", interfaceDef: true)
        let slot = f.Decl("eval", [ArenaOptRef(f.types, iface), f.int], f.int, owner: f.types.ReadType(iface).defId,
            attrs: ArenaAttr(Attribute.ABSTRACT))
        return (iface, slot)
    }

    private func Impl(f: OptPackageFixture, cls: ChirTypeId, slot: FuncId, iface: ChirTypeId, attrs!: UInt64 = 0,
        owner!: ChirTypeId = ARENA_INVALID_ID): FuncId {
        let holder = if (owner == ARENA_INVALID_ID) { cls } else { owner }
        let method = f.Fn("eval", params: [ArenaOptRef(f.types, holder), f.int], ret: f.int,
            owner: f.types.ReadType(holder).defId, attrs: attrs)
        method.Exit(method.entry, args: [method.params[1]])
        method.Verify()
        f.Table(cls, iface, slot, method.id, attrs: attrs & ArenaAttr(Attribute.STATIC))
        return method.id
    }

    private func Invoke(fn: OptBodyFixture, block: BlockId, slot: FuncId, obj: ValId, iface: ChirTypeId, arg: ValId): ValId {
        let result = fn.Value(fn.body.ReadValue(arg).typeId)
        fn.body.AppendExpr(block, ExprKind.INVOKE, [fn.Ref(slot), obj, arg], result: result,
            payload: [0u64, UInt64(iface), 0u64, 1u64, 0u64])
        return result
    }

    private func Cast(fn: OptBodyFixture, block: BlockId, value: ValId, to: ChirTypeId): ValId {
        let result = fn.Value(to)
        fn.body.AppendExpr(block, ExprKind.CLASS_STATIC_CAST, [value], result: result)
        return result
    }

    private func ExpectCall(fn: OptBodyFixture, result: ValId, target: FuncId): Unit {
        let call = fn.body.ReadValue(result).defExpr
        @Assert(ArenaKind(fn.body, call), if (target == ARENA_INVALID_ID) { ExprKind.INVOKE } else { ExprKind.APPLY })
        if (target != ARENA_INVALID_ID) { @Expect(fn.body.ReadValue(fn.body.Operand(call, 0)).meta, target) }
        fn.Verify()
    }

    // `receiver` is an open class that importers may subclass, so only the
    // resolved method itself can prove the target.
    private func CheckMethod(methodAttrs: UInt64, direct: Bool, classAttrs!: UInt64 = 0, pkgName!: String = "arenaopt",
        defaultOwner!: Bool = false, closedWorld!: Bool = false, overridden!: Bool = false): Unit {
        let f = OptPackageFixture()
        let (iface, slot) = Interface(f)
        let cls = f.Nominal("Base", pkgName: pkgName, parents: [iface], attrs: ArenaAttr(Attribute.VIRTUAL) | classAttrs)
        let method = Impl(f, cls, slot, iface, attrs: methodAttrs,
            owner: if (defaultOwner) { iface } else { ARENA_INVALID_ID })
        if (overridden) {
            let child = f.Nominal("Child", parents: [cls])
            Impl(f, child, slot, iface, attrs: PUBLIC_FINAL)
        }
        let caller = f.Fn("caller", params: [ArenaOptRef(f.types, cls), f.int], ret: f.int)
        let result = Invoke(caller, caller.entry, slot, caller.params[0], iface, caller.params[1])
        caller.Exit(caller.entry, args: [result])
        caller.Verify()
        @Expect(ArenaDevirtualization.RunOnPackage(f.pkg, closedWorld: closedWorld, jobs: 1), if (direct) { 1 } else { 0 })
        ExpectCall(caller, result, if (direct) { method } else { ARENA_INVALID_ID })
    }

    @TestCase
    func nonOpenMethodOfOpenClassIsCalledDirectly(): Unit {
        CheckMethod(PUBLIC_FINAL, true)
        CheckMethod(PUBLIC_FINAL, true, pkgName: "other")
        CheckMethod(PUBLIC_FINAL, true, classAttrs: ArenaAttr(Attribute.ABSTRACT))
        CheckMethod(PUBLIC_FINAL | ArenaAttr(Attribute.OVERRIDE), true)
        CheckMethod(ArenaAttr(Attribute.PROTECTED) | ArenaAttr(Attribute.FINAL), true)
    }

    @TestCase
    func overridableOrUnprovenMethodOfOpenClassStaysVirtual(): Unit {
        CheckMethod(ArenaAttr(Attribute.PUBLIC) | ArenaAttr(Attribute.VIRTUAL), false)
        CheckMethod(PUBLIC_FINAL | ArenaAttr(Attribute.VIRTUAL), false)
        CheckMethod(ArenaAttr(Attribute.PUBLIC), false)
        CheckMethod(ArenaAttr(Attribute.FINAL), false)
        CheckMethod(PUBLIC_FINAL | ArenaAttr(Attribute.COMMON), false)
        CheckMethod(PUBLIC_FINAL | ArenaAttr(Attribute.SPECIFIC), false)
        CheckMethod(PUBLIC_FINAL, false, classAttrs: ArenaAttr(Attribute.COMMON))
        CheckMethod(PUBLIC_FINAL, false, defaultOwner: true)
        CheckMethod(ArenaAttr(Attribute.PUBLIC) | ArenaAttr(Attribute.VIRTUAL), false, closedWorld: true, overridden: true)
    }

    // The receiver is `Op`, which any package may implement. Only the operand
    // of the upcast names the locally sealed family with one implementation.
    private func CheckRoute(route: ReceiverRoute, direct: Bool): Unit {
        let f = OptPackageFixture()
        let (iface, slot) = Interface(f)
        let ref = ArenaOptRef(f.types, iface)
        let family = { name: String, attrs: UInt64 =>
            let root = f.Nominal(name, parents: [iface], attrs: ArenaAttr(Attribute.ABSTRACT) | attrs)
            f.Table(root, iface, slot, slot)
            let leaf = f.Nominal(name + "Leaf", parents: [root])
            (root, Impl(f, leaf, slot, iface))
        }
        let sealedAttr = match (route) {
            case OpenFamily => ArenaAttr(Attribute.VIRTUAL)
            case _ => ArenaAttr(Attribute.SEALED)
        }
        let (first, method) = family("First", sealedAttr)
        let (second, _) = family("Second", ArenaAttr(Attribute.SEALED))
        let escape = f.Decl("escape", [ArenaOptRef(f.types, ref)], f.unit)
        let other = match (route) {
            case MixedSlot => second
            case _ => first
        }
        let caller = f.Fn("caller", params: [ArenaOptRef(f.types, first), ArenaOptRef(f.types, other), f.int, f.bool],
            ret: f.int)
        let useSlot = match (route) {
            case SameSlot | MixedSlot | EscapedSlot => true
            case _ => false
        }
        var at = caller.entry
        var receiver = ARENA_INVALID_ID
        if (useSlot) {
            let address = caller.Value(ArenaOptRef(f.types, ref))
            caller.body.AppendExpr(at, ExprKind.ALLOCATE, [], result: address, payload: [UInt64(ref)])
            match (route) {
                case EscapedSlot => caller.Apply(at, escape, args: [address], result: caller.Value(f.unit))
                case _ => ()
            }
            let arms = [caller.Block(), caller.Block()]
            let join = caller.Block()
            caller.body.AppendExpr(at, ExprKind.BRANCH,
                [caller.params[3], caller.Target(arms[0]), caller.Target(arms[1])], payload: [0u64])
            for (i in 0..2) {
                let upcast = Cast(caller, arms[i], caller.params[i], ref)
                caller.body.AppendExpr(arms[i], ExprKind.STORE, [upcast, address])
                caller.Jump(arms[i], join)
            }
            at = join
            receiver = caller.Value(ref)
            caller.body.AppendExpr(at, ExprKind.LOAD, [address], result: receiver)
        } else { receiver = Cast(caller, at, caller.params[0], ref) }
        let result = Invoke(caller, at, slot, receiver, iface, caller.params[2])
        caller.Exit(at, args: [result])
        caller.Verify()
        @Expect(ArenaTypeAnalysis(caller.body).ConcreteType(receiver), ARENA_INVALID_ID)
        @Expect(ArenaDevirtualization.RunOnPackage(f.pkg, jobs: 1), if (direct) { 1 } else { 0 })
        ExpectCall(caller, result, if (direct) { method } else { ARENA_INVALID_ID })
    }

    @TestCase
    func upcastReceiverKeepsItsSealedFamily(): Unit {
        CheckRoute(Upcast, true)
        CheckRoute(SameSlot, true)
    }

    @TestCase
    func mixedEscapedOrOpenReceiverBoundStaysVirtual(): Unit {
        CheckRoute(MixedSlot, false)
        CheckRoute(EscapedSlot, false)
        CheckRoute(OpenFamily, false)
    }

    // `outer` learns the receiver of the call inside `run` only after `run` is
    // inlined by the late pass itself.
    private func CheckRevisit(exact: Bool, inlineDirect!: Bool = true): Unit {
        let f = OptPackageFixture()
        let (iface, slot) = Interface(f)
        let ref = ArenaOptRef(f.types, iface)
        let leaf = f.Nominal("Leaf", parents: [iface])
        Impl(f, leaf, slot, iface)
        let runner = f.Nominal("Runner", interfaceDef: true)
        let runnerRef = ArenaOptRef(f.types, runner)
        let runSlot = f.Decl("run", [runnerRef, ref, f.int], f.int, owner: f.types.ReadType(runner).defId,
            attrs: ArenaAttr(Attribute.ABSTRACT))
        let task = f.Nominal("Task", parents: [runner])
        let taskRef = ArenaOptRef(f.types, task)
        let run = f.Fn("run", params: [taskRef, ref, f.int], ret: f.int, owner: f.types.ReadType(task).defId)
        run.Exit(run.entry, args: [Invoke(run, run.entry, slot, run.params[1], iface, run.params[2])])
        run.Verify()
        f.Table(task, runner, runSlot, run.id)

        let outer = f.Fn("outer", params: [taskRef, ref, f.int], ret: f.int)
        let argument = if (exact) {
            let object = outer.Value(ArenaOptRef(f.types, leaf))
            outer.body.AppendExpr(outer.entry, ExprKind.ALLOCATE, [], result: object, payload: [UInt64(leaf)])
            Cast(outer, outer.entry, object, ref)
        } else { outer.params[1] }
        let result = outer.Value(f.int)
        outer.body.AppendExpr(outer.entry, ExprKind.INVOKE, [outer.Ref(runSlot), outer.params[0], argument, outer.params[2]],
            result: result, payload: [0u64, UInt64(runner), 0u64, 1u64, 0u64])
        outer.Exit(outer.entry, args: [result])
        outer.Verify()

        ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, jobs: 1, inlineFrozen: true, inlineDirect: inlineDirect)
        let resolved = exact && inlineDirect
        // Without late inlining `run` stays a direct call and `outer` has no dispatch.
        @Expect(outer.Count(ExprKind.INVOKE), if (resolved || !inlineDirect) { 0 } else { 1 })
        @Expect(outer.Count(ExprKind.APPLY), if (inlineDirect) { 0 } else { 1 })
        @Expect(run.Count(ExprKind.INVOKE), 1)
        outer.Verify()
        run.Verify()
    }

    @TestCase
    func dispatchExposedByLateInliningIsResolvedAndInlined(): Unit { CheckRevisit(true) }

    @TestCase
    func lateInliningKeepsUnprovenDispatchVirtual(): Unit {
        CheckRevisit(false)
        CheckRevisit(true, inlineDirect: false)
    }

    // A proven target does not make its body available: another package's
    // method without an exported body is called directly but never inlined.
    @TestCase
    func resolvedCallToBodylessMethodIsNotInlined(): Unit {
        let f = OptPackageFixture()
        let (iface, slot) = Interface(f)
        let leaf = f.Nominal("Leaf", pkgName: "other", parents: [iface])
        let method = f.Decl("eval", [ArenaOptRef(f.types, leaf), f.int], f.int, pkgName: "other",
            owner: f.types.ReadType(leaf).defId, attrs: PUBLIC_FINAL)
        f.Table(leaf, iface, slot, method)
        let caller = f.Fn("caller", params: [ArenaOptRef(f.types, leaf), f.int], ret: f.int)
        let result = Invoke(caller, caller.entry, slot, caller.params[0], iface, caller.params[1])
        caller.Exit(caller.entry, args: [result])
        caller.Verify()
        ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, jobs: 1, inlineFrozen: true, inlineDirect: true)
        @Expect(caller.Count(ExprKind.APPLY), 1)
        ExpectCall(caller, result, method)
    }

    // When a devirtualized call targets a generic template whose package-local
    // monomorphized instance already exists with matching concrete signature,
    // devirtualization retargets directly to the monomorphized instance AND
    // preserves the concrete receiver `thisType` in payload word 1 (including
    // for TRY_APPLY with successor blocks).
    @TestCase
    func devirtualizationRetargetsExistingMonoAndPreservesThisType(): Unit {
        let f = OptPackageFixture()
        let tParam = f.types.InternGenericType("T", "mono.T")
        let ifaceRaw = f.Nominal("BoxIface", interfaceDef: true)
        let ifaceId = f.types.ReadType(ifaceRaw).defId
        var ifaceRow = f.types.ReadDefinition(ifaceId)
        ifaceRow.genericParams = f.types.StoreDeclarationIds([tParam])
        let ifaceDef = f.types.GetClassTy(ifaceId, [tParam])
        ifaceRow.typeId = ifaceDef
        f.types.SetDefinition(ifaceId, ifaceRow)
        let ifaceInt = f.types.GetClassTy(ifaceId, [f.int])
        let slot = f.Decl("get", [ArenaOptRef(f.types, ifaceDef), f.int], tParam,
            owner: ifaceId, attrs: ArenaAttr(Attribute.ABSTRACT) | ArenaAttr(Attribute.GENERIC))

        let boxRaw = f.Nominal("Box", parents: [ifaceDef])
        let boxId = f.types.ReadType(boxRaw).defId
        var boxRow = f.types.ReadDefinition(boxId)
        boxRow.genericParams = f.types.StoreDeclarationIds([tParam])
        let boxDef = f.types.GetClassTy(boxId, [tParam])
        boxRow.typeId = boxDef
        f.types.SetDefinition(boxId, boxRow)
        let boxInt = f.types.GetClassTy(boxId, [f.int])
        let genericImpl = f.Decl("get", [ArenaOptRef(f.types, boxDef), f.int], tParam,
            owner: boxId,
            attrs: PUBLIC_FINAL | ArenaAttr(Attribute.GENERIC) | ArenaAttr(Attribute.IMPORTED))
        f.Table(boxDef, ifaceDef, slot, genericImpl)

        // Package-local monomorphized instance of genericImpl for Box<Int64>.
        let monoImpl = f.Fn("get_Int64", params: [ArenaOptRef(f.types, boxInt), f.int], ret: f.int,
            owner: boxId,
            attrs: ArenaAttr(Attribute.GENERIC_INSTANTIATED) | ArenaAttr(Attribute.NO_INLINE))
        var monoRow = f.types.ReadFunction(monoImpl.id)
        monoRow.genericDecl = genericImpl
        f.types.SetFunction(monoImpl.id, monoRow)
        monoImpl.Exit(monoImpl.entry, args: [monoImpl.params[1]])
        monoImpl.Verify()

        // Case 1: ordinary INVOKE -> APPLY retargeted to monoImpl with thisType == boxInt.
        let caller = f.Fn("caller", params: [ArenaOptRef(f.types, boxInt), f.int], ret: f.int)
        let res = caller.Value(f.int)
        caller.body.AppendExpr(caller.entry, ExprKind.INVOKE, [caller.Ref(slot), caller.params[0], caller.params[1]],
            result: res, payload: [0u64, UInt64(ifaceInt), 0u64, 1u64, 0u64])
        caller.Exit(caller.entry, args: [res])
        caller.Verify()

        // Case 2: TRY_INVOKE -> TRY_APPLY retargeted to monoImpl with thisType == boxInt.
        let tryCaller = f.Fn("tryCaller", params: [ArenaOptRef(f.types, boxInt), f.int], ret: f.int)
        let normal = tryCaller.Block()
        let unwind = tryCaller.Block()
        let tryRes = tryCaller.Value(f.int)
        tryCaller.body.AppendExpr(tryCaller.entry, ExprKind.TRY_INVOKE,
            [tryCaller.Ref(slot), tryCaller.params[0], tryCaller.params[1], tryCaller.Target(normal), tryCaller.Target(unwind)],
            result: tryRes, payload: [0u64, UInt64(ifaceInt), 0u64, 1u64, 0u64])
        tryCaller.Exit(normal, args: [tryRes])
        tryCaller.Exit(unwind, args: [tryRes])
        tryCaller.Verify()

        ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, jobs: 1, inlineFrozen: true, inlineDirect: false)
        let callExpr = caller.body.ReadValue(res).defExpr
        @Assert(ArenaKind(caller.body, callExpr), ExprKind.APPLY)
        @Expect(caller.body.ReadValue(caller.body.Operand(callExpr, 0)).meta, monoImpl.id)
        @Expect(UInt32(ArenaOptWords(caller.body, callExpr)[1]), boxInt)
        caller.Verify()

        let tryCallExpr = tryCaller.body.ReadValue(tryRes).defExpr
        @Assert(ArenaKind(tryCaller.body, tryCallExpr), ExprKind.TRY_APPLY)
        @Expect(tryCaller.body.ReadValue(tryCaller.body.Operand(tryCallExpr, 0)).meta, monoImpl.id)
        @Expect(UInt32(ArenaOptWords(tryCaller.body, tryCallExpr)[1]), boxInt)
        tryCaller.Verify()
    }
}
