package cjcj::sema

import cjcj::ast.*
import cjcj::utils.{TaskQueue, TaskResult}
import std.collection.ArrayList
import std.time.MonoTime
import std.unittest.*
import std.unittest.testmacro.*

foreign {
    func CJ_MCC_getTypeByQualifiedName(name: CString): CPointer<UInt8>
}

// Native TypeInfo prefix through its immediate reference bitmap.
@C
private struct SubtypeKeyTypeInfo {
    var name: CPointer<UInt8> = CPointer<UInt8>()
    var kind: UInt8 = 0
    var flags: UInt8 = 0
    var fieldCount: UInt16 = 0
    var size: UInt32 = 0
    var bitmap: UIntNative = 0
}

@Test
class TyArenaTest {
    @TestCase
    func funcTyDoesNotEagerlyAllocateTypeArgs(): Unit {
        let tm = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let fn = tm.GetFunctionTy([integer], boolean)
        let ty: Ty = fn
        @Expect(!fn.HasStoredTypeArgs())
        @Expect(ty.HasTypeArgs() && ty.TypeArgCount() == 2)
        let initial = ty.typeArgs
        @Expect(refEq(initial[0], integer) && refEq(initial[1], boolean))
        fn.retTy = integer
        fn.paramTys[0] = boolean
        let current = ty.typeArgs
        @Expect(refEq(current[0], boolean) && refEq(current[1], integer))
        @Expect(refEq(ty.TypeArgAt(0), boolean) && refEq(ty.TypeArgAt(1), integer))
        @Expect(!fn.HasStoredTypeArgs())
    }

    @TestCase
    func workerLocalCacheRejectsPostPublicationMutationAndForeignOwner(): Unit {
        let parent = TypeManager()
        let worker = parent.ForkForBodyLight(1)
        let foreignManager = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let local = worker.GetTupleTy([integer])
        let other = foreignManager.GetTupleTy([TypeManager.GetBoolTy()])
        @Expect(local.tyId == other.tyId)
        let fn = worker.GetFunctionTy([local], integer)
        @Expect(refEq(worker.GetFunctionTy([local], integer), fn))
        fn.isC = true
        let native = worker.GetFunctionTy([local], integer)
        @Expect(!refEq(native, fn) && !native.isC)
        let scope = TyVarScope(worker)
        native.retTy = worker.AllocTyVar()
        let fresh = worker.GetFunctionTy([local], integer)
        @Expect(!refEq(fresh, native) && refEq(fresh.retTy, integer))
        let foreignArg = worker.GetFunctionTy([other], integer)
        @Expect(!refEq(foreignArg, fresh) && refEq(foreignArg.paramTys[0], other))
        @Expect(worker.GetTyArgument(foreignArg, 0) != local.tyId)
        @Expect(!worker.IsSubtype(other, local))
        scope.Close()
    }

    @TestCase
    func subtypeIdCacheIsolatesFlagsAndForeignOwners(): Unit {
        let parent = TypeManager()
        let tm = parent.ForkForBodyLight(1)
        let foreignManager = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let decl = EnumDecl()
        decl.fullPackageName = "std.core"
        decl.identifier = SrcIdentifier("Option")
        let option = tm.GetEnumTy(decl, typeArgs: [integer])
        let other = foreignManager.GetEnumTy(decl, typeArgs: [boolean])
        @Assert(option.tyId == other.tyId)
        @Expect(!tm.IsSubtype(integer, option, implicitBoxed: false))
        @Expect(!tm.IsSubtype(integer, option, allowOptionBox: false))
        @Expect(tm.IsSubtype(integer, option))
        @Expect(!tm.IsSubtype(integer, other))
        @Expect(tm.IsSubtype(integer, option))
        tm.ClearSubtypeCache()
        @Expect(!tm.IsSubtype(integer, other))
        @Expect(tm.IsSubtype(integer, option))
        parent.Clear()
        let reused = parent.GetEnumTy(decl, typeArgs: [boolean])
        @Expect(reused.tyId == option.tyId && !tm.IsSubtype(integer, reused))

        try (name = unsafe { LibC.mallocCString("cjcj/sema:SubtypeIdKey") }.asResource()) {
            let ptr = unsafe { CJ_MCC_getTypeByQualifiedName(name.value) }
            @Assert(!ptr.isNull())
            let info = unsafe { CPointer<SubtypeKeyTypeInfo>(ptr).read() }
            @Expect(info.fieldCount, 3u16)
            @Expect(info.flags & 1u8, 0u8)
            @Expect(info.bitmap, UIntNative(1) << (sizeOf<UIntNative>() * 8 - 1))
        }
    }

    @TestCase
    func functionSubtypeFallbackKeepsABoundedCache(): Unit {
        let tm = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let rootConfig = FuncTyConfig()
        rootConfig.retMode = ASTMode.FULL
        let root = tm.GetFunctionTy([integer], integer, cfg: rootConfig)
        let first = tm.GetFunctionTy([integer], integer)
        @Expect(!tm.IsSubtype(first, root))
        @Expect(tm.SemaQueryCacheSize(), 1)
        for (i in 0..2048) {
            let leaf = tm.GetFunctionTy([integer], tm.GetVArrayTy(integer, i))
            @Expect(!tm.IsSubtype(leaf, root))
        }
        @Expect(tm.SemaQueryCacheSize() <= 1024)
        @Expect(!tm.IsSubtype(first, root))
        @Expect(tm.IsSubtype(first, first))
    }

    @TestCase
    func wrappedEditedPlaceholderFunctionStaysLocal(): Unit {
        let parent = TypeManager()
        let worker = parent.ForkForBodyLight(1)
        let scope = TyVarScope(worker)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let fn = FuncTy([integer], worker.AllocTyVar())
        fn.retTy = integer
        let wrapper = TupleTy([fn])
        @Expect(wrapper.HasPlaceholder())
        let tuple = worker.GetTupleTy([wrapper])
        @Expect(tuple.tyId == TyId.INVALID)
        @Expect(!refEq(tuple, parent.GetTupleTy([wrapper])))
        scope.Close()
    }

    @TestCase
    func nestedPlaceholderInFuncRetTupleStaysLocalAfterRetReplacement(): Unit {
        let parent = TypeManager()
        let worker = parent.ForkForBodyLight(1)
        let scope = TyVarScope(worker)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let fn = worker.GetFunctionTy([integer], TupleTy([worker.AllocTyVar()]))
        @Assert(fn.isEphemeralInterned)
        fn.retTy = integer
        let wrapper = TupleTy([fn])
        @Expect(wrapper.HasPlaceholder())
        @Expect(worker.GetTupleTy([wrapper]).tyId == TyId.INVALID)
        scope.Close()
    }

    @TestCase
    func bareFuncKindBaseTyHasTypeArgsReturnsFalse(): Unit {
        @Expect(!Ty(TypeKind.TYPE_FUNC).HasTypeArgs())
        @Expect(Ty(TypeKind.TYPE_FUNC).TypeArgCount() == 0)
    }

    @TestCase
    func subtypeIdCacheDetectsInPlaceOptionArgMutation(): Unit {
        let tm = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let decl = EnumDecl()
        decl.fullPackageName = "std.core"
        decl.identifier = SrcIdentifier("Option")
        let option = tm.GetEnumTy(decl, typeArgs: [integer])
        @Assert(tm.IsSubtype(integer, option))
        option.typeArgs[0] = TypeManager.GetBoolTy()
        @Expect(!tm.IsSubtype(integer, option))
    }

    @TestCase
    func sharedTypeManagerConcurrentFactoriesDisableLocalCache(): Unit {
        let shared = TypeManager()
        @Expect(!shared.AllowsLocalCache)
        @Expect(!shared.ForkForBody(0).AllowsLocalCache)
        @Expect(shared.ForkForBodyLight(1).AllowsLocalCache)
    }

    @TestCase
    func workerLocalCacheRetainsOriginalDescriptorAcrossCollision(): Unit {
        let parent = TypeManager()
        let worker = parent.ForkForBodyLight(1)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let array = worker.GetArrayTy(integer, 1u64)
        let dims = (1u64 << 60) + 1u64
        array.dims = dims
        let other = worker.GetArrayTy(integer, dims)
        @Expect(!refEq(array, other))
        @Expect(refEq(parent.GetArrayTy(integer, dims), other))
    }

    @TestCase
    func builtinIdsIncludeZeroAndDistinguishSentinels(): Unit {
        let manager = TypeManager()
        let invalid = TypeManager.GetInvalidTy()
        let quest = TypeManager.GetQuestTy()
        let initial = Ty.GetInitialTy()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let cstring = TypeManager.GetCStringTy()
        @Expect(invalid.tyId.raw, 0u32)
        let values: Array<Ty> = [invalid, quest, initial, integer, cstring, manager.GetAnyTy()]
        for (i in 0..values.size) {
            let value = values[i]
            let slot = manager.GetTySlot(value)
            @Expect(value.tyId != TyId.INVALID)
            @Expect(slot.kind, value.kindIndex)
            @Expect(slot.payload, UInt64(value.kindIndex))
            @Expect(slot.argLen, 0u32)
            @Expect(slot.modeLen, 0u32)
            @Expect(slot.returnTyId, TyId.INVALID.raw)
            for (j in 0..i) { @Expect(value.tyId != values[j].tyId) }
        }
        @Expect(refEq(integer, TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)))
        @Expect(refEq(cstring, TypeManager.GetCStringTy()))
    }

    @TestCase
    func repeatedHitsConstructNoTypeObjects(): Unit {
        let tm = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let owner = ClassDecl()
        let args: Array<Ty> = [integer, boolean]
        let fn = tm.GetFunctionTy(args, boolean)
        let tuple = tm.GetTupleTy(args)
        let nominal = tm.GetClassTy(owner, args)
        let pointer = tm.GetPointerTy(integer)
        let vector = tm.GetVArrayTy(boolean, 13)
        let before = QuestTy().objectId
        for (_ in 0..32) {
            let gotFunc = tm.GetFunctionTy(args, boolean)
            let gotTuple = tm.GetTupleTy(args)
            let gotClass = tm.GetClassTy(owner, args)
            @Expect(refEq(gotFunc, fn) && gotFunc.tyId == fn.tyId)
            @Expect(refEq(gotTuple, tuple) && gotTuple.tyId == tuple.tyId)
            @Expect(refEq(gotClass, nominal) && gotClass.tyId == nominal.tyId)
            @Expect(refEq(tm.GetPointerTy(integer), pointer))
            @Expect(refEq(tm.GetVArrayTy(boolean, 13), vector))
        }
        let after = QuestTy().objectId
        @Expect(after - before, 1)
        @Expect(fn.paramTys.capacity, args.size)
        @Expect(fn.typeArgs.capacity, args.size + 1)
    }

    @TestCase
    func concurrentMissesPublishOneObjectAndSlot(): Unit {
        let parent = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let owner = ClassDecl()
        let args: Array<Ty> = [integer]
        let queue = TaskQueue(4)
        let pending = ArrayList<TaskResult<Array<Ty>>>(16)
        let before = QuestTy().objectId
        for (i in 0..16) {
            let worker = if (i % 2 == 0) { parent } else { parent.ForkForBody(UInt64(i)) }
            pending.add(queue.AddTask<Array<Ty>>({ =>
                let fn = worker.GetFunctionTy(args, integer)
                let tuple = worker.GetTupleTy(args)
                let nominal = worker.GetClassTy(owner, args)
                for (_ in 0..16) {
                    let _ = worker.GetFunctionTy(args, integer)
                    let _ = worker.GetTupleTy(args)
                    let _ = worker.GetClassTy(owner, args)
                }
                [fn, tuple, nominal]
            }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        let after = QuestTy().objectId
        @Expect(after - before, 4)
        let expected = pending[0].get()
        for (worker in 1..pending.size) {
            let actual = pending[worker].get()
            for (i in 0..expected.size) {
                @Expect(refEq(actual[i], expected[i]))
                @Expect(actual[i].tyId == expected[i].tyId)
            }
        }
        for (value in expected) { @Expect(parent.GetTyArgument(value, 0) == integer.tyId) }
    }

    @TestCase
    func orderedArgumentsAndReturnRoundTrip(): Unit {
        let tm = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let args: Array<Ty> = [integer, boolean]
        let reversed: Array<Ty> = [boolean, integer]
        let fn = tm.GetFunctionTy(args, integer)
        let tuple = tm.GetTupleTy(args)
        let closure = tm.GetTupleTy(args, isClosureTy: true)
        @Expect(fn.tyId != tm.GetFunctionTy(reversed, integer).tyId)
        @Expect(fn.tyId != tm.GetFunctionTy(args, boolean).tyId)
        @Expect(tuple.tyId != tm.GetTupleTy(reversed).tyId)
        @Expect(tuple.tyId != closure.tyId)
        let sig = tm.GetTySlot(fn)
        @Expect(sig.kind, fn.kindIndex)
        @Expect(sig.flags, 0u16)
        @Expect(sig.argLen, UInt32(fn.paramTys.size))
        @Expect(sig.returnTyId, fn.retTy.tyId.raw)
        @Expect(sig.modeLen, 0u32)
        @Expect(refEq(fn.typeArgs[args.size], fn.retTy))
        for (i in 0..args.size) {
            @Expect(refEq(fn.typeArgs[i], fn.paramTys[i]))
            @Expect(tm.GetTyArgument(fn, i) == fn.paramTys[i].tyId)
            @Expect(tm.GetTyArgument(tuple, i) == tuple.typeArgs[i].tyId)
        }
        let tupleSlot = tm.GetTySlot(tuple)
        @Expect(tupleSlot.kind, tuple.kindIndex)
        @Expect(tupleSlot.returnTyId, TyId.INVALID.raw)
        @Expect(tupleSlot.argLen, UInt32(tuple.typeArgs.size))
        @Expect(tupleSlot.payload, UInt64(tuple.typeArgs.size))
        @Expect(tm.GetTySlot(closure).flags, TySlot.CLOSURE)
    }

    @TestCase
    func functionModesAndAbiArePartOfTheDescriptor(): Unit {
        let tm = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let args: Array<Ty> = [integer, boolean]
        let plain = tm.GetFunctionTy(args, integer)
        let cfg = FuncTyConfig()
        cfg.paramModes = [ASTMode.NOT, ASTMode.NOT]
        @Expect(refEq(tm.GetFunctionTy(args, integer, cfg: cfg), plain))

        cfg.paramModes = [ASTMode.FULL, ASTMode.NOT]
        let parameter = tm.GetFunctionTy(args, integer, cfg: cfg)
        cfg.paramModes = [ASTMode.NOT, ASTMode.FULL]
        let otherPosition = tm.GetFunctionTy(args, integer, cfg: cfg)
        cfg.paramModes = [ASTMode.NOT, ASTMode.NOT]
        cfg.retMode = ASTMode.HALF
        let result = tm.GetFunctionTy(args, integer, cfg: cfg)

        cfg.retMode = ASTMode.NOT
        cfg.isC = true
        let c = tm.GetFunctionTy(args, integer, cfg: cfg)
        cfg.hasVariableLenArg = true
        let variadic = tm.GetFunctionTy(args, integer, cfg: cfg)
        cfg.hasVariableLenArg = false
        cfg.isC = false
        cfg.isClosureTy = true
        let closure = tm.GetFunctionTy(args, integer, cfg: cfg)
        cfg.isClosureTy = false
        cfg.noCast = true
        let noCast = tm.GetFunctionTy(args, integer, cfg: cfg)
        cfg.noCast = false
        cfg.retMode = ASTMode.FULL
        let fullResult = tm.GetFunctionTy(args, integer, cfg: cfg)

        let distinct = [plain, parameter, otherPosition, result, c, variadic, closure, noCast, fullResult]
        for (i in 0..distinct.size) {
            let fn = distinct[i]
            for (j in 0..i) {
                @Expect(!refEq(fn, distinct[j]))
                @Expect(fn.tyId != distinct[j].tyId)
            }
            @Expect(refEq(fn, tm.GetFunctionTy(args, integer, cfg: fn.CopyConfig())))
            let slot = tm.GetTySlot(fn)
            let flags = (if (fn.isC) { TySlot.C_FUNCTION } else { 0u16 }) |
                (if (fn.isClosureTy) { TySlot.CLOSURE } else { 0u16 }) |
                (if (fn.hasVariableLenArg) { TySlot.VARIADIC } else { 0u16 }) |
                (if (fn.noCast) { TySlot.NO_CAST } else { 0u16 })
            @Expect(slot.flags, flags)
            if (slot.modeLen != 0u32) {
                @Expect(slot.modeLen, UInt32(fn.paramTys.size + 1))
                for (j in 0..fn.paramTys.size) { @Expect(tm.GetTyMode(fn, j), fn.ParamMode(j).WireValue()) }
                @Expect(tm.GetTyMode(fn, fn.paramTys.size), fn.retMode.WireValue())
            }
        }

        let noParameters: Array<Ty> = []
        cfg.paramModes = []
        let retOnly = tm.GetFunctionTy(noParameters, integer, cfg: cfg)
        @Expect(tm.GetTySlot(retOnly).modeLen, 1u32)
        @Expect(tm.GetTyMode(retOnly, 0), ASTMode.FULL.WireValue())
        cfg.paramModes = [ASTMode.FULL]
        var rejected = false
        try {
            let _ = tm.GetFunctionTy(args, integer, cfg: cfg)
        } catch (_: IllegalArgumentException) {
            rejected = true
        }
        @Expect(rejected)
    }

    @TestCase
    func workerPlaceholdersAndTheirCompoundsStayLocal(): Unit {
        let parent = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let marker = parent.GetTupleTy([integer])
        let worker = parent.ForkForBodyLight(1)
        let outer = TyVarScope(worker)
        let outerVar = worker.AllocTyVar(needSolving: true)
        let outerTuple = worker.GetTupleTy([outerVar])
        let scope = TyVarScope(worker)
        let v = worker.AllocTyVar(needSolving: true)
        let decl = v.decl.getOrThrow()
        let tuple = worker.GetTupleTy([v])
        let union = worker.GetUnionTy([tuple, integer])
        let nested = worker.GetTupleTy([union])
        let fn = worker.GetFunctionTy([integer], nested)
        @Expect(v.IsPlaceholder() && v.tyId == TyId.INVALID)
        @Expect(tuple.tyId == TyId.INVALID && nested.tyId == TyId.INVALID && fn.tyId == TyId.INVALID)
        @Expect(refEq(tuple, worker.GetTupleTy([v])))
        @Expect(refEq(fn, worker.GetFunctionTy([integer], nested)))
        scope.Close()
        @Expect(refEq(outerTuple, worker.GetTupleTy([outerVar])))

        let generic = parent.GetGenericsTy(decl)
        @Expect(!refEq(generic, v) && !generic.IsPlaceholder())
        @Expect(generic.tyId.raw, marker.tyId.raw + 1u32)
        @Expect(!refEq(tuple, parent.GetTupleTy([v])))

        let nextScope = TyVarScope(worker)
        let reused = worker.AllocTyVar(needSolving: true)
        @Expect(refEq(reused, v))
        @Expect(!refEq(tuple, worker.GetTupleTy([reused])))
        @Expect(!refEq(fn, worker.GetFunctionTy([integer], nested)))
        nextScope.Close()
        outer.Close()
        worker.Clear()
    }

    @TestCase
    func mutatedFunctionPlaceholderStaysLocal(): Unit {
        let parent = TypeManager()
        let worker = parent.ForkForBodyLight(1)
        let scope = TyVarScope(worker)
        let v = worker.AllocTyVar(needSolving: true)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let fn = FuncTy([integer], integer)
        fn.retTy = v
        let tuple = worker.GetTupleTy([fn])
        @Expect(tuple.tyId == TyId.INVALID)
        @Expect(!refEq(parent.GetTupleTy([fn]), tuple))

        fn.retTy = integer
        fn.paramTys[0] = v
        let paramTuple = worker.GetTupleTy([fn])
        @Expect(paramTuple.tyId == TyId.INVALID)
        @Expect(!refEq(parent.GetTupleTy([fn]), paramTuple))

        let replaced = FuncTy([integer], v)
        replaced.retTy = integer
        let snapshotTuple = worker.GetTupleTy([replaced])
        @Expect(snapshotTuple.tyId == TyId.INVALID)
        @Expect(!refEq(parent.GetTupleTy([replaced]), snapshotTuple))
        scope.Close()
    }

    @TestCase
    func sharedFunctionDagStaysCanonical(): Unit {
        let manager = TypeManager()
        let start = MonoTime.now()
        var ty: Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        for (_ in 0..30) {
            ty = manager.GetFunctionTy([ty], ty)
        }
        let tuple = manager.GetTupleTy([ty])
        @Expect(tuple.tyId != TyId.INVALID)
        @Expect(refEq(manager.GetTupleTy([ty]), tuple))
        @Expect((MonoTime.now() - start).toNanoseconds() < 1_000_000_000)
    }

    @TestCase
    func nestedFunctionTupleMissesAfterPlaceholderReuse(): Unit {
        let parent = TypeManager()
        let worker = parent.ForkForBodyLight(1)
        let scope = TyVarScope(worker)
        let v = worker.AllocTyVar(needSolving: true)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let fn = FuncTy([integer], integer)
        fn.retTy = v
        let w1 = worker.GetTupleTy([fn])
        let p1 = parent.GetTupleTy([fn])
        @Expect(w1.Contains(v))
        @Expect(refEq(worker.GetTupleTy([fn]), w1) && refEq(parent.GetTupleTy([fn]), p1))
        scope.Close()

        let nextScope = TyVarScope(worker)
        let reused = worker.AllocTyVar(needSolving: true)
        @Expect(refEq(reused, v))
        @Expect(!refEq(worker.GetTupleTy([fn]), w1))
        @Expect(!refEq(parent.GetTupleTy([fn]), p1))
        nextScope.Close()
    }

    @TestCase
    func canonicalTupleWithMutableFunctionMissesAfterPlaceholderReuse(): Unit {
        let parent = TypeManager()
        let worker = parent.ForkForBodyLight(1)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let fn = FuncTy([parent.GetGenericsTy(GenericParamDecl())], integer)
        let inner = worker.GetTupleTy([fn])
        @Expect(inner.tyId != TyId.INVALID)

        let scope = TyVarScope(worker)
        let v = worker.AllocTyVar(needSolving: true)
        fn.retTy = v
        let old = worker.GetTupleTy([inner])
        let pOld = parent.GetTupleTy([inner])
        @Expect(inner.HasPlaceholder() && old.tyId == TyId.INVALID && pOld.tyId == TyId.INVALID)
        scope.Close()

        let nextScope = TyVarScope(worker)
        @Expect(refEq(worker.AllocTyVar(needSolving: true), v))
        @Expect(!refEq(worker.GetTupleTy([inner]), old))
        @Expect(!refEq(parent.GetTupleTy([inner]), pOld))
        nextScope.Close()
    }

    @TestCase
    func scopeCloseForgetsEveryPlaceholderAndKeepsOthers(): Unit {
        let worker = TypeManager().ForkForBodyLight(1)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let outer = TyVarScope(worker)
        let live = worker.AllocTyVar()
        let kept = worker.GetTupleTy([live, integer])
        let scope = TyVarScope(worker)
        let vars = [worker.AllocTyVar(), worker.AllocTyVar(), worker.AllocTyVar()]
        let stale = vars.map({ v => worker.GetTupleTy([v, integer]) })
        let mixed = worker.GetTupleTy([live, vars[2]])
        for (i in 0..vars.size) { @Expect(refEq(worker.GetTupleTy([vars[i], integer]), stale[i])) }
        scope.Close()
        for (i in 0..vars.size) { @Expect(!refEq(worker.GetTupleTy([vars[i], integer]), stale[i])) }
        @Expect(!refEq(worker.GetTupleTy([live, vars[2]]), mixed))
        @Expect(refEq(worker.GetTupleTy([live, integer]), kept))
        // Closing an empty scope must not disturb the live types either.
        TyVarScope(worker).Close()
        @Expect(refEq(worker.GetTupleTy([live, integer]), kept))
        outer.Close()
        @Expect(!refEq(worker.GetTupleTy([live, integer]), kept))
    }

    @TestCase
    func ephemeralIdentityTracksPlaceholdersEnteringRawChildren(): Unit {
        let worker = TypeManager().ForkForBodyLight(1)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let scope = TyVarScope(worker)
        let v = worker.AllocTyVar()
        let inner = worker.AllocTyVar()
        let raw = TupleTy([integer])
        let plain = worker.GetTupleTy([raw, v])
        @Expect(refEq(worker.GetTupleTy([raw, v]), plain))
        raw.typeArgs[0] = inner
        let changed = worker.GetTupleTy([raw, v])
        @Expect(!refEq(changed, plain))
        @Expect(refEq(worker.GetTupleTy([raw, v]), changed))
        scope.Close()
    }

    @TestCase
    func canonicalTupleWithMutatedRawChildMissesAfterPlaceholderReuse(): Unit {
        let parent = TypeManager()
        let worker = parent.ForkForBodyLight(1)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let raw = TupleTy([integer])
        let inner = worker.GetTupleTy([raw])
        @Expect(inner.tyId != TyId.INVALID)

        let scope = TyVarScope(worker)
        let v = worker.AllocTyVar(needSolving: true)
        raw.typeArgs[0] = FuncTy([integer], v)
        let old = worker.GetTupleTy([inner])
        let pOld = parent.GetTupleTy([inner])
        @Expect(inner.Contains(v) && inner.HasPlaceholder())
        @Expect(old.tyId == TyId.INVALID && pOld.tyId == TyId.INVALID)
        scope.Close()

        let nextScope = TyVarScope(worker)
        @Expect(refEq(worker.AllocTyVar(needSolving: true), v))
        @Expect(!refEq(worker.GetTupleTy([inner]), old))
        @Expect(!refEq(parent.GetTupleTy([inner]), pOld))
        nextScope.Close()
    }

    @TestCase
    @OverflowWrapping
    func ephemeralProxyRejectsPlaceholderFingerprintCollision(): Unit {
        let parent = TypeManager()
        let worker = parent.ForkForBodyLight(1)
        let outer = TyVarScope(worker)
        let original = worker.AllocTyVar()
        let replacement = worker.AllocTyVar()
        let scope = TyVarScope(worker)
        let v = worker.AllocTyVar()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let fn = FuncTy([integer], v)
        fn.paramTys[0] = original
        let fingerprint = fn.PlaceholderGenerationSnapshot()[0]
        let p1 = parent.GetTupleTy([fn])
        @Expect(refEq(parent.GetTupleTy([fn]), p1))
        scope.Close()

        let nextScope = TyVarScope(worker)
        @Expect(refEq(worker.AllocTyVar(), v))
        // In the two-pair fingerprint, v's generation has weight factor squared.
        let factor = 1315423911u64
        replacement.placeholderGeneration = original.placeholderGeneration - factor * factor +
            (UInt64(original.objectId) - UInt64(replacement.objectId)) * factor
        fn.paramTys[0] = replacement
        @Expect(fn.PlaceholderGenerationSnapshot()[0], fingerprint)
        @Expect(!refEq(parent.GetTupleTy([fn]), p1))
        nextScope.Close()
        outer.Close()
    }

    @TestCase
    @OverflowWrapping
    func genericTypeArgsProxyRejectsPlaceholderFingerprintCollision(): Unit {
        let parent = TypeManager()
        let worker = parent.ForkForBodyLight(1)
        let outer = TyVarScope(worker)
        let original = worker.AllocTyVar()
        let replacement = worker.AllocTyVar()
        let scope = TyVarScope(worker)
        let v = worker.AllocTyVar()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let fn = FuncTy([integer], v)
        fn.paramTys[0] = original
        let g = GenericsTy("G", GenericParamDecl())
        g.typeArgs.add(fn)
        let fingerprint = g.PlaceholderGenerationSnapshot()[0]
        let p1 = parent.GetTupleTy([g])
        @Expect(p1.tyId == TyId.INVALID && refEq(parent.GetTupleTy([g]), p1))
        scope.Close()

        let nextScope = TyVarScope(worker)
        @Expect(refEq(worker.AllocTyVar(), v))
        let factor = 1315423911u64
        replacement.placeholderGeneration = original.placeholderGeneration - factor * factor +
            (UInt64(original.objectId) - UInt64(replacement.objectId)) * factor
        fn.paramTys[0] = replacement
        @Expect(g.PlaceholderGenerationSnapshot()[0], fingerprint)
        @Expect(!refEq(parent.GetTupleTy([g]), p1))
        nextScope.Close()
        outer.Close()
    }

    @TestCase
    func parentTupleMissesAfterWorkerReusesPlaceholder(): Unit {
        let parent = TypeManager()
        let worker = parent.ForkForBodyLight(1)
        let scope = TyVarScope(worker)
        let v = worker.AllocTyVar(needSolving: true)
        let original = parent.GetTupleTy([v])
        scope.Close()

        let nextScope = TyVarScope(worker)
        let reused = worker.AllocTyVar(needSolving: true)
        @Expect(refEq(reused, v))
        @Expect(!refEq(parent.GetTupleTy([reused]), original))
        nextScope.Close()
    }

    @TestCase
    func idealReplacementKeepsEphemeralKeysStable(): Unit {
        let worker = TypeManager().ForkForBodyLight(1)
        let scope = TyVarScope(worker)
        let v = worker.AllocTyVar(needSolving: true)
        let ideal = TypeManager.GetPrimitiveTy(TypeKind.TYPE_IDEAL_INT)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let original = worker.GetTupleTy([v, ideal])
        let replacement = worker.ReplaceIdealTy(original)
        @Expect(refEq(original.typeArgs[1], ideal))
        @Expect(refEq(worker.GetTupleTy([v, ideal]), original))
        @Expect(refEq(replacement.typeArgs[1], integer))
        @Expect(refEq(worker.GetTupleTy([v, integer]), replacement))
        scope.Close()
    }

    @TestCase
    func workerIdealReplacementPreservesSharedCompositeIdentity(): Unit {
        let worker = TypeManager().ForkForBodyLight(1)
        let ideal = TypeManager.GetPrimitiveTy(TypeKind.TYPE_IDEAL_INT)
        let array = ArrayTy(ideal, 1u64)
        let tuple = TupleTy([array, array])
        let results = BodyTypeckResults(VarDecl(), 0, 0, 0, [])

        WithParallelBodySema({ =>
            results.Run<Unit>({ =>
                let replacement = worker.ReplaceIdealTy(tuple)
                @Expect(!refEq(replacement, tuple))
                @Expect(refEq(replacement.typeArgs[0], replacement.typeArgs[1]))
                @Expect(!refEq(replacement.typeArgs[0], array))
                @Expect(replacement.typeArgs[0].typeArgs[0].kind, TypeKind.TYPE_INT64)
                @Expect(refEq(tuple.typeArgs[0], array) && refEq(tuple.typeArgs[1], array))
                @Expect(refEq(array.typeArgs[0], ideal))
            })
        })
    }

    @TestCase
    func mutatedCanonicalUnionIsNotReused(): Unit {
        let parent = TypeManager()
        let worker = parent.ForkForBodyLight(1)
        let scope = TyVarScope(worker)
        let v = worker.AllocTyVar(needSolving: true)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let u = (worker.GetUnionTy([integer, boolean]) as UnionTy).getOrThrow()
        u.tys[0] = v
        let p = (parent.GetUnionTy([integer, boolean]) as UnionTy).getOrThrow()
        @Expect(!refEq(p, u) && !p.HasPlaceholder())
        @Expect(p.tys.size == 2 && refEq(p.tys[0], integer) && refEq(p.tys[1], boolean))
        scope.Close()
    }

    @TestCase
    func mutatedCanonicalTupleClosureIsNotReused(): Unit {
        let parent = TypeManager()
        let worker = parent.ForkForBodyLight(1)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let t = worker.GetTupleTy([integer])
        t.isClosureTy = true
        let p = parent.GetTupleTy([integer])
        @Expect(!refEq(p, t) && !p.isClosureTy)
    }

    @TestCase
    func mutatedCanonicalUnionWithQuestTyIsNotReused(): Unit {
        let parent = TypeManager()
        let worker = parent.ForkForBodyLight(1)
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let u = worker.GetUnionTy([integer, boolean])
        u.typeArgs.add(QuestTy())
        let p = parent.GetUnionTy([integer, boolean])
        @Expect(!refEq(p, u) && !p.HasQuestTy())
    }

    @TestCase
    func hasIdealTyTerminatesOnSelfReferentialUnion(): Unit {
        let u = UnionTy([TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64), TypeManager.GetBoolTy()])
        u.typeArgs.add(u)
        @Expect(!u.HasIdealTy())
    }

    @TestCase
    func functionHitRejectsPostPublicationMutation(): Unit {
        let manager = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let original = manager.GetFunctionTy([integer], integer)
        original.isC = true
        let native = manager.GetFunctionTy([integer], integer)
        @Expect(!refEq(native, original) && !native.IsCFunc())
        @Expect(refEq(native, manager.GetFunctionTy([integer], integer)))

        native.hasVariableLenArg = true
        let fixedLength = manager.GetFunctionTy([integer], integer)
        @Expect(!refEq(fixedLength, native) && !fixedLength.hasVariableLenArg)
        fixedLength.isClosureTy = true
        let plain = manager.GetFunctionTy([integer], integer)
        @Expect(!refEq(plain, fixedLength) && !plain.isClosureTy)
        plain.noCast = true
        let castable = manager.GetFunctionTy([integer], integer)
        @Expect(!refEq(castable, plain) && !castable.noCast)
    }

    @TestCase
    func foldedArrayRankMustFitUInt64(): Unit {
        let tm = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let inner = tm.GetArrayTy(integer, 1u64)
        @Expect(refEq(tm.GetArrayTy(inner, UInt64.Max - 1u64), tm.GetArrayTy(integer, UInt64.Max)))
        @Expect(!Ty.IsTyCorrect(tm.GetArrayTy(inner, UInt64.Max)))
    }

    @TestCase
    func arrayInterningPreservesFullWidthDimensions(): Unit {
        let manager = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let array = manager.GetArrayTy(integer, UInt64.Max)
        @Expect(manager.GetTySlot(array).payload, UInt64.Max)
        @Expect(refEq(array, manager.GetArrayTy(integer, UInt64.Max)))
    }

    @TestCase
    func nominalOwnersAndBindersRoundTrip(): Unit {
        let tm = TypeManager()
        let a = ClassDecl()
        let b = ClassDecl()
        a.identifier = SrcIdentifier("Owner")
        b.identifier = SrcIdentifier("Owner")
        let g = GenericParamDecl()
        let h = GenericParamDecl()
        g.identifier = SrcIdentifier("T")
        h.identifier = SrcIdentifier("T")
        let t = tm.GetGenericsTy(g)
        let u = tm.GetGenericsTy(h)
        @Expect(refEq(t, tm.GetGenericsTy(g)))
        @Expect(!refEq(t, u) && t.tyId != u.tyId)
        @Expect(tm.GetTySlot(t).payload, UInt64(g.objectId))
        @Expect(tm.GetTySlot(u).payload, UInt64(h.objectId))
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let args: Array<Ty> = [t, integer]
        let actual = tm.GetClassTy(a, args)
        let thisTy = tm.GetClassThisTy(a, args)
        let another = tm.GetClassTy(b, args)
        for (different in [thisTy, another, tm.GetClassTy(a, [u, integer]), tm.GetClassTy(a, [integer, t])]) {
            @Expect(!refEq(actual, different) && actual.tyId != different.tyId)
        }
        @Expect(tm.GetTySlot(thisTy).flags, TySlot.CLASS_THIS)
        let interf = InterfaceDecl()
        let structure = StructDecl()
        let enumDecl = EnumDecl()
        let alias = TypeAliasDecl()
        let ordinaryEnum = tm.GetEnumTy(enumDecl, typeArgs: args)
        let refEnum = tm.GetRefEnumTy(enumDecl, args)
        @Expect(!refEq(ordinaryEnum, refEnum) && ordinaryEnum.tyId != refEnum.tyId)
        @Expect(tm.GetTySlot(refEnum).flags, TySlot.REF_ENUM)
        let types: Array<Ty> = [actual, thisTy, another, tm.GetInterfaceTy(interf, args),
            tm.GetStructTy(structure, args), ordinaryEnum, refEnum, tm.GetTypeAliasTy(alias, args)]
        let decls: Array<Decl> = [a, a, b, interf, structure, enumDecl, enumDecl, alias]
        for (i in 0..types.size) {
            let ty = types[i]
            let slot = tm.GetTySlot(ty)
            @Expect(slot.kind, ty.kindIndex)
            @Expect(slot.payload, UInt64(decls[i].objectId))
            @Expect(slot.argLen, UInt32(ty.typeArgs.size))
            @Expect(slot.returnTyId, TyId.INVALID.raw)
            @Expect(slot.modeLen, 0u32)
            for (j in 0..ty.typeArgs.size) { @Expect(tm.GetTyArgument(ty, j) == ty.typeArgs[j].tyId) }
        }
        let body = tm.ForkForBody(1)
        let alloc = body.AllocTyVar()
        @Expect(alloc.tyId != t.tyId && alloc.tyId != u.tyId)
        @Expect(refEq(body.GetClassTy(a, args), actual))
        body.Clear()
        @Expect(refEq(tm.GetClassTy(a, args), actual))
    }

    @TestCase
    func poolGrowthSetOrderAndForeignIdentity(): Unit {
        let tm = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolean = TypeManager.GetBoolTy()
        let first = tm.GetArrayTy(integer, 1u64 << 42)
        let foreignTy = TypeManager().GetArrayTy(integer, 1u64 << 42)
        @Expect(first.tyId == foreignTy.tyId)
        let x = tm.GetTupleTy([first])
        let y = tm.GetTupleTy([foreignTy])
        @Expect(!refEq(x, y) && x.tyId != y.tyId)
        @Expect(tm.GetTyArgument(x, 0) == first.tyId)
        @Expect(tm.GetTyArgument(y, 0) != first.tyId)
        @Expect(refEq(tm.GetTupleTy([foreignTy]), y))
        let raw = ArrayTy(integer, 1u64 << 42)
        @Expect(!refEq(tm.GetTupleTy([raw]), x))
        @Expect(raw.tyId == TyId.INVALID)
        @Expect(tm.GetTySlot(first).payload, first.dims)

        for (size in [Int64.Min, -1, 0, Int64.Max]) {
            let vector = tm.GetVArrayTy(integer, size)
            @Expect(vector.size, size)
            @Expect(Int64(tm.GetTySlot(vector).argLen), 1)
            @Expect(tm.GetTyArgument(vector, 0) == integer.tyId)
            @Expect(refEq(tm.GetVArrayTy(integer, size), vector))
        }
        @Expect(tm.GetTySlot(tm.GetVArrayTy(integer, Int64.Min)).payload, 1u64 << 63)
        @Expect(tm.GetTySlot(tm.GetVArrayTy(integer, -1)).payload, UInt64.Max)

        let union = tm.GetUnionTy([integer, boolean, integer])
        let intersection = tm.GetIntersectionTy([boolean, integer])
        @Expect(refEq(tm.GetUnionTy([boolean, integer, integer]), union))
        @Expect(!refEq(tm.GetUnionTy([boolean, integer, boolean]), union))
        @Expect(refEq(tm.GetIntersectionTy([integer, boolean]), intersection))
        @Expect(tm.GetTyArgument(union, 0) == integer.tyId)
        @Expect(tm.GetTyArgument(intersection, 0) == boolean.tyId)
        for (i in 0..128) {
            let vector = tm.GetVArrayTy(integer, i)
            let cfg = FuncTyConfig()
            cfg.paramModes = [ASTMode.FULL]
            let sig = tm.GetFunctionTy([vector], first, cfg: cfg)
            @Expect(tm.GetTyArgument(sig, 0) == vector.tyId)
            @Expect(tm.GetTyMode(sig, 0), ASTMode.FULL.WireValue())
        }
        @Expect(tm.GetTyArgument(x, 0) == first.tyId)
        @Expect(tm.GetTySlot(first).payload, first.dims)
        tm.Clear()
        let fresh = tm.GetArrayTy(integer, 1u64 << 42)
        @Expect(!refEq(fresh, first))
        @Expect(!refEq(tm.GetTupleTy([first]), tm.GetTupleTy([fresh])))
    }

    @TestCase
    func idealReplacementKeepsCanonicalKeysStable(): Unit {
        let tm = TypeManager()
        let integer = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let ideal = TypeManager.GetPrimitiveTy(TypeKind.TYPE_IDEAL_INT)
        let original = tm.GetTupleTy([ideal], isClosureTy: true)
        let replacement = tm.ReplaceIdealTy(original)
        @Expect(refEq(original, tm.GetTupleTy([ideal], isClosureTy: true)))
        @Expect(refEq(original.typeArgs[0], ideal))
        @Expect(tm.GetTyArgument(original, 0) == ideal.tyId)
        @Expect(refEq(replacement, tm.GetTupleTy([integer], isClosureTy: true)))
    }

    @TestCase
    func parentHasIdealTyIsFalseAfterNonInternedChildReplaceIdealTy(): Unit {
        let tm = TypeManager()
        let ideal = TypeManager.GetPrimitiveTy(TypeKind.TYPE_IDEAL_INT)
        let nonInternedChild = ArrayTy(ideal, 1)
        @Assert(nonInternedChild.tyId == TyId.INVALID && !nonInternedChild.isEphemeralInterned)
        let parent = tm.GetTupleTy([nonInternedChild])
        @Expect(nonInternedChild.HasIdealTy())
        @Expect(parent.HasIdealTy())
        let replaced = tm.ReplaceIdealTy(parent)
        // ReplaceIdealComposite mutates nonInternedChild in place and returns parent itself.
        @Expect(refEq(replaced, parent))
        @Expect(!nonInternedChild.HasIdealTy())
        @Expect(!parent.HasIdealTy())
    }
}
