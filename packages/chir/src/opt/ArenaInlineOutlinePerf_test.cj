package cjcj::chir.opt

import cjcj::chir.*
import cjcj::chir.ser.ArenaTestWireBytes
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private let inlineTestAbsent = UInt64(ARENA_INVALID_ID)

private class NamedThrowFixture {
    let types: ChirTypeArena
    let pkg: ChirArenaPackage
    let unit: ChirTypeId
    let int: ChirTypeId
    let bool: ChirTypeId

    init(pkgName: String) {
        let arena = ChirTypeArena()
        types = arena
        pkg = ChirArenaPackage(arena, name: pkgName)
        unit = TyOf(arena, TypeKind.TYPE_UNIT)
        int = TyOf(arena, TypeKind.TYPE_INT64)
        bool = TyOf(arena, TypeKind.TYPE_BOOLEAN)
    }

    private static func TyOf(types: ChirTypeArena, kind: TypeKind, args!: Array<ChirTypeId> = [],
        def!: DefId = ARENA_INVALID_ID): ChirTypeId {
        var row = TypeSlot()
        row.kind = UInt8(TypeKindIndex(kind))
        row.defId = def
        return types.InternType(row, args)
    }

    func Ty(kind: TypeKind, args!: Array<ChirTypeId> = [], def!: DefId = ARENA_INVALID_ID): ChirTypeId {
        TyOf(types, kind, args: args, def: def)
    }

    func Nominal(name: String, kind!: TypeKind = TypeKind.TYPE_CLASS): ChirTypeId {
        var def = DefSlot()
        def.name = types.strings.Intern(name)
        def.sourceName = def.name
        def.packageName = types.strings.Intern(pkg.name)
        if (kind == TypeKind.TYPE_CLASS) { def.kind = 2 }
        let id = types.ReserveDefinition(def)
        def.typeId = Ty(kind, def: id)
        types.SetDefinition(id, def)
        pkg.definitions.add(id)
        return def.typeId
    }

    func Decl(name: String, params: Array<ChirTypeId>, ret: ChirTypeId,
        owner!: DefId = ARENA_INVALID_ID, kind!: FuncKind = FuncKind.DEFAULT, defined!: Bool = false): FuncId {
        var fn = FuncSlot()
        fn.name = types.strings.Intern(name)
        fn.sourceName = fn.name
        fn.packageName = types.strings.Intern(pkg.name)
        fn.signature = Ty(TypeKind.TYPE_FUNC, args: params.concat([ret]))
        fn.owner = owner
        fn.kind = UInt8(FuncKindIndex(kind))
        fn.defined = defined
        fn.linkage = UInt8(CHIRFB_LINKAGE_INTERNAL)
        return types.AddFunction(fn)
    }

    func Fn(name: String, params!: Array<ChirTypeId> = [], ret!: ChirTypeId = ARENA_INVALID_ID): OptBodyFixture {
        let finalRet = if (ret == ARENA_INVALID_ID) { unit } else { ret }
        OptBodyFixture(pkg, Decl(name, params, finalRet, defined: true), params)
    }
}

private func MakeArenaThrowFixture(pkgName: String,
    localHandler: Bool): (NamedThrowFixture, OptBodyFixture, BlockId, ExprId, ValId, UInt64) {
    let f = NamedThrowFixture(pkgName)
    let captureTy = f.int
    let msgStruct = f.Nominal("String", kind: TypeKind.TYPE_STRUCT)
    let exClass = f.Nominal("IndexOutOfBoundsException", kind: TypeKind.TYPE_CLASS)
    let exRef = ArenaOptRef(f.types, exClass)
    let msgFn = f.Decl("arrayIndexOutOfBoundsExceptionMessage", [captureTy], msgStruct)
    let ctorFn = f.Decl("IndexOutOfBoundsException.init", [exRef, msgStruct], exRef,
        owner: f.types.ReadType(exClass).defId, kind: FuncKind.CLASS_CONSTRUCTOR)

    let caller = f.Fn("guarded", params: [captureTy, f.bool], ret: f.int)
    let cold = caller.Block()
    let valid = caller.Block()
    caller.body.AppendExpr(caller.entry, ExprKind.BRANCH,
        [caller.params[1], caller.Target(cold), caller.Target(valid)], payload: [0u64])

    let callLoc = caller.body.EncodeLocation(DebugLocation("array.cj", 1, Position(42, 5), Position(42, 30)))
    let msgVal = caller.Value(msgStruct)
    let msgCall = caller.Apply(cold, msgFn, args: [caller.params[0]], result: msgVal)
    caller.body.SetExprLocation(msgCall, callLoc)
    let allocVal = caller.Value(exRef)
    caller.body.AppendExpr(cold, ExprKind.ALLOCATE, [], result: allocVal, payload: [UInt64(exClass)], loc: callLoc)
    let ctorVal = caller.Value(exRef)
    let ctorCall = caller.Apply(cold, ctorFn, args: [allocVal, msgVal], result: ctorVal)
    caller.body.SetExprLocation(ctorCall, callLoc)
    if (localHandler) {
        let handler = caller.Block()
        caller.body.SetCatchTypes(handler, [exClass])
        caller.body.AppendExpr(cold, ExprKind.RAISE_EXCEPTION, [ctorVal, caller.Target(handler)], loc: callLoc)
        let zero = ArenaOptLiteral(caller.body, f.int, LiteralKind.INT, bits: 0)
        caller.Exit(handler, args: [zero])
    } else {
        caller.body.AppendExpr(cold, ExprKind.RAISE_EXCEPTION, [ctorVal], loc: callLoc)
    }

    let okLit = ArenaOptLiteral(caller.body, f.int, LiteralKind.INT, bits: 7)
    caller.Exit(valid, args: [okLit])
    caller.Verify()
    return (f, caller, cold, msgCall, caller.params[0], callLoc)
}

@Test
class ArenaInlineOutlinePerfTest {
    @TestCase
    func recursiveIntegerGuardMapsArgumentsAndMergesNestedCalls(): Unit {
        let f = OptPackageFixture()
        let fn = f.Fn("fold", params: [f.int, f.int, f.int], ret: f.int)
        let body = fn.body
        let ret = fn.Value(ArenaOptRef(f.types, f.int))
        body.SetGroupParameters(fn.group, fn.params, returnValue: ret)
        body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: ret, payload: [UInt64(f.int)])
        let test = fn.Value(f.bool)
        body.AppendExpr(fn.entry, ExprKind.LE, [fn.params[0], fn.params[1]], result: test, payload: [0u64])
        let base = fn.Block()
        let recurse = fn.Block()
        body.AppendExpr(fn.entry, ExprKind.BRANCH, [test, fn.Target(base), fn.Target(recurse)], payload: [0u64])
        body.AppendExpr(base, ExprKind.STORE, [fn.params[2], ret])
        fn.Exit(base)
        let input = fn.Value(f.int)
        let effect = fn.Apply(recurse, f.Decl("next", [], f.int), result: input)
        let inner = fn.Value(f.int)
        let call = fn.Apply(recurse, fn.id, args: [fn.params[0], input, fn.params[1]], result: inner)
        let outer = fn.Value(f.int)
        let use = fn.Apply(recurse, fn.id, args: [inner, fn.params[1], input], result: outer)
        let store = body.AppendExpr(recurse, ExprKind.STORE, [outer, ret])
        fn.Exit(recurse)
        fn.Verify()

        @Assert(ArenaInlineRecursiveBaseCase(body, f.types.ReadFunction(fn.id)), 2)
        fn.Verify()
        let branch = body.ReadBlock(recurse).lastExpr
        let guard = body.ReadValue(body.Operand(branch, 0)).defExpr
        @Expect(body.ReadLink(effect).next, guard)
        @Expect(body.Operand(guard, 0), fn.params[0])
        @Expect(body.Operand(guard, 1), input)
        @Expect(body.Operand(branch, 2), fn.Target(body.ReadLink(call).parent))
        let hit = body.ReadValue(body.Operand(branch, 1)).meta
        @Expect(body.Operand(body.ReadBlock(hit).firstExpr, 0), fn.params[1])
        let firstLoad = body.ReadValue(body.Operand(use, 1)).defExpr
        let secondLoad = body.ReadValue(body.Operand(store, 0)).defExpr
        @Assert(ArenaKind(body, firstLoad) == ExprKind.LOAD)
        @Assert(ArenaKind(body, secondLoad) == ExprKind.LOAD)
        @Expect(body.Operand(firstLoad, 0) != body.Operand(secondLoad, 0))
        @Expect(body.Operand(firstLoad, 0), body.Operand(body.ReadLink(call).next, 1))
        @Expect(body.Operand(secondLoad, 0), body.Operand(body.ReadLink(use).next, 1))
    }

    @TestCase
    func recursiveIntegerGuardRequiresPureNonThrowingBase(): Unit {
        for ((wrapping, effect) in [(true, false), (false, false), (true, true)]) {
            let f = OptPackageFixture()
            let fn = f.Fn("reduce", params: [f.int, f.int], ret: f.int)
            let body = fn.body
            let ret = fn.Value(ArenaOptRef(f.types, f.int))
            body.SetGroupParameters(fn.group, fn.params, returnValue: ret)
            body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: ret, payload: [UInt64(f.int)])
            let limit = fn.Value(f.int)
            body.AppendExpr(fn.entry, ExprKind.CONSTANT, [ArenaOptLiteral(body, f.int, LiteralKind.INT)], result: limit)
            let test = fn.Value(f.bool)
            body.AppendExpr(fn.entry, ExprKind.EQUAL, [fn.params[0], limit], result: test, payload: [0u64])
            let base = fn.Block()
            let recurse = fn.Block()
            body.AppendExpr(fn.entry, ExprKind.BRANCH, [test, fn.Target(base), fn.Target(recurse)], payload: [0u64])
            if (effect) { fn.Apply(base, f.Decl("observe", [], f.unit), result: fn.Value(f.unit)) }
            let one = fn.Value(f.int)
            body.AppendExpr(base, ExprKind.CONSTANT, [ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: 1)], result: one)
            let sum = fn.Value(f.int)
            body.AppendExpr(base, ExprKind.ADD, [fn.params[1], one], result: sum,
                payload: [if (wrapping) { 2u64 } else { 3u64 }])
            body.AppendExpr(base, ExprKind.STORE, [sum, ret])
            fn.Exit(base)
            let value = fn.Value(f.int)
            fn.Apply(recurse, fn.id, args: [limit, fn.params[0]], result: value)
            body.AppendExpr(recurse, ExprKind.STORE, [value, ret])
            fn.Exit(recurse)
            fn.Verify()
            let expected = if (wrapping && !effect) { 1i64 } else { 0i64 }
            @Expect(ArenaInlineRecursiveBaseCase(body, f.types.ReadFunction(fn.id)), expected)
            @Expect(fn.Count(ExprKind.ADD), 1 + expected)
            @Expect(fn.Count(ExprKind.BRANCH), 1 + expected)
            fn.Verify()
        }
    }

    @TestCase
    func recursiveGuardRequiresCallerAndEffectFreeBaseCase(): Unit {
        for ((called, withEffect) in [(true, false), (true, true), (false, false)]) {
            let f = OptPackageFixture()
            let fn = f.Fn("visit", params: [f.int, f.int])
            if (called) {
                let caller = f.Fn("start", params: [f.int, f.int])
                caller.Apply(caller.entry, fn.id, args: caller.params, result: caller.Value(f.unit))
                caller.Exit(caller.entry)
                caller.Verify()
            }
            let body = fn.body
            let ret = fn.Value(ArenaOptRef(f.types, f.unit))
            body.SetGroupParameters(fn.group, fn.params, returnValue: ret)
            body.AppendExpr(fn.entry, ExprKind.ALLOCATE, [], result: ret, payload: [UInt64(f.unit)])
            let limit = fn.Value(f.int)
            body.AppendExpr(fn.entry, ExprKind.CONSTANT, [ArenaOptLiteral(body, f.int, LiteralKind.INT, bits: 1)],
                result: limit)
            let test = fn.Value(f.bool)
            body.AppendExpr(fn.entry, ExprKind.LE, [fn.params[0], limit], result: test, payload: [0u64])
            let base = fn.Block()
            let recurse = fn.Block()
            body.AppendExpr(fn.entry, ExprKind.BRANCH, [test, fn.Target(base), fn.Target(recurse)], payload: [0u64])
            if (withEffect) { fn.Apply(base, f.Decl("observe", [], f.unit), result: fn.Value(f.unit)) }
            let call = fn.Apply(recurse, fn.id, args: [fn.params[1], limit], result: fn.Value(f.unit))
            for (block in [base, recurse]) {
                let unit = fn.Value(f.unit)
                body.AppendExpr(block, ExprKind.CONSTANT, [ArenaOptLiteral(body, f.unit, LiteralKind.UNIT)], result: unit)
                body.AppendExpr(block, ExprKind.STORE, [unit, ret])
                fn.Exit(block)
            }
            fn.Verify()
            let changed = ArenaFunctionInline(f.pkg).RunOnPackage()
            @Expect(changed, if (called && !withEffect) { 1 } else { 0 })
            if (called && !withEffect) {
                let branch = body.ReadBlock(recurse).lastExpr
                @Assert(ArenaKind(body, branch) == ExprKind.BRANCH)
                let guard = body.ReadValue(body.Operand(branch, 0)).defExpr
                @Expect(body.Operand(guard, 0), fn.params[1])
                let slow = body.ReadLink(call).parent
                @Expect(body.Operand(branch, 2), fn.Target(slow))
                @Expect(body.Operand(branch, 1), body.Operand(body.ReadBlock(slow).lastExpr, 0))
            }
            fn.Verify()
        }
    }

    @TestCase
    func largeSharedFieldCallbackBodyKeepsCallBoundary(): Unit {
        @Expect(CallbackBoundary(100, 2), true)
        @Expect(CallbackBoundary(100, 1), false)
        @Expect(CallbackBoundary(4, 2), false)
    }

    private func CallbackBoundary(size: Int64, calls: Int64): Bool {
        let f = OptPackageFixture()
        let callback = f.Ty(TypeKind.TYPE_FUNC, args: [f.int, f.int])
        let owner = f.Nominal("Visitor")
        f.Member(owner, "visit", callback)
        let params = [ArenaOptRef(f.types, owner), f.int]
        let worker = f.Fn("work", params: params, ret: f.int, owner: f.types.ReadType(owner).defId)
        var value = worker.params[1]
        for (_ in 0..2) {
            let field = worker.Value(ArenaOptRef(f.types, callback))
            worker.body.AppendExpr(worker.entry, ExprKind.GET_ELEMENT_REF, [worker.params[0]],
                result: field, payload: [0u64])
            let fn = worker.Value(callback)
            worker.body.AppendExpr(worker.entry, ExprKind.LOAD, [field], result: fn)
            let result = worker.Value(f.int)
            worker.body.AppendExpr(worker.entry, ExprKind.APPLY, [fn, value], result: result,
                payload: [0u64, inlineTestAbsent, 0u64])
            value = result
        }
        for (_ in 0..size) {
            let next = worker.Value(f.int)
            worker.body.AppendExpr(worker.entry, ExprKind.ADD, [value, worker.params[1]], result: next, payload: [0u64])
            value = next
        }
        worker.Exit(worker.entry, args: [value])
        worker.Verify()
        let caller = f.Fn("caller", params: params)
        for (_ in 0..calls) {
            caller.Apply(caller.entry, worker.id, args: caller.params, result: caller.Value(f.int))
        }
        caller.Exit(caller.entry)
        caller.Verify()
        ArenaFunctionInline(f.pkg).RunOnPackage()
        caller.Verify()
        let row = f.types.ReadFunction(worker.id)
        return ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.NO_INLINE)
    }

    @TestCase
    func wave5dInlinesBottomUpAndOutlinesDeterministically(): Unit {
        let compile = { jobs: Int64 =>
            let (f, guarded, cold, _, _, _) = MakeArenaThrowFixture("wave5d_outline", false)
            let leaf = f.Fn("leaf", ret: f.int)
            leaf.Exit(leaf.entry, args: [ArenaOptLiteral(leaf.body, f.int, LiteralKind.INT, bits: 17)])
            let middle = f.Fn("middle", ret: f.int)
            let value = middle.Value(f.int)
            middle.Apply(middle.entry, leaf.id, result: value)
            middle.Exit(middle.entry, args: [value])
            for (i in 0..8) {
                let top = f.Fn("top" + i.toString(), ret: f.int)
                let out = top.Value(f.int)
                top.Apply(top.entry, middle.id, result: out)
                top.Exit(top.entry, args: [out])
            }
            let before = f.types.FunctionCount()
            let pass = ArenaFunctionInline(f.pkg, jobs: jobs)
            @Expect(pass.RunOnPackage(), 9)
            @Expect(f.types.FunctionCount(), before + 1)
            @Expect(guarded.body.ReadBlock(cold).exprCount, 2u32)
            @Expect(pass.GetEffectMap().AffectedBy(leaf.id).size, 9)
            ArenaTestWireBytes(f.pkg)
        }
        @Expect(compile(1) == compile(8))
    }

    @TestCase
    func outlineThrowConstructionsMovesColdSuffixToNoInlineHelper(): Unit {
        let (f, caller, cold, _, captured, callLoc) = MakeArenaThrowFixture("outline_a", false)
        let beforeFuncs = f.types.FunctionCount()
        let pass = ArenaFunctionInline(f.pkg)
        let _ = pass.RunOnPackage()
        caller.Verify()

        // Cold block now contains only APPLY(helper, captured) + EXIT.
        let coldSlot = caller.body.ReadBlock(cold)
        @Assert(coldSlot.exprCount, 2u32)
        let callExpr = coldSlot.firstExpr
        let exitExpr = coldSlot.lastExpr
        @Expect(ArenaExprKind(caller.body.ReadExpr(callExpr).kind), ExprKind.APPLY)
        @Expect(ArenaExprKind(caller.body.ReadExpr(exitExpr).kind), ExprKind.EXIT)
        @Expect(caller.body.ReadExpr(callExpr).packedLoc, callLoc)
        @Expect(caller.body.FirstSuccessor(callExpr), 2u32)
        @Expect(caller.body.Operand(callExpr, 1), captured)

        // Newly created helper has NO_INLINE, INTERNAL linkage, Nothing return, package-scoped name.
        @Assert(f.types.FunctionCount(), beforeFuncs + 1)
        let helperId = caller.body.ReadValue(caller.body.Operand(callExpr, 0)).meta
        let helperRow = f.types.ReadFunction(helperId)
        let helperName = f.types.ReadString(helperRow.name)
        @Expect(helperName.contains(".throw.outline_a."))
        @Expect(!helperName.contains("#") && helperName.contains(".block."))
        @Expect(ArenaOptAttr(helperRow.attrBits, helperRow.attrHigh, Attribute.NO_INLINE))
        @Expect(ArenaOptAttr(helperRow.attrBits, helperRow.attrHigh, Attribute.COMPILER_ADD))
        @Expect(ArenaOptAttr(helperRow.attrBits, helperRow.attrHigh, Attribute.NO_REFLECT_INFO))
        @Expect(ArenaOptAttr(helperRow.attrBits, helperRow.attrHigh, Attribute.NO_DEBUG_INFO))
        @Expect(helperRow.linkage, UInt8(LinkageToInt(Linkage.INTERNAL)))
        let sig = f.types.ReadType(helperRow.signature)
        @Assert(sig.argLen, 2u32)
        @Expect(ArenaOptKind(f.types, f.types.TypeArgument(helperRow.signature, 0), TypeKind.TYPE_INT64))
        @Expect(ArenaOptKind(f.types, f.types.TypeArgument(helperRow.signature, 1), TypeKind.TYPE_NOTHING))

        // Outlined helper body holds the 4 throw-construction expressions and verifies cleanly.
        let helperBody = f.pkg.GetBody(helperId).getOrThrow()
        helperBody.Freeze(verify: true)
        let helperEntry = helperBody.ReadBlock(helperBody.ReadGroup(helperBody.RootGroup()).entry)
        @Expect(helperEntry.exprCount, 4u32)
        @Expect(ArenaExprKind(helperBody.ReadExpr(helperEntry.lastExpr).kind), ExprKind.RAISE_EXCEPTION)
        @Expect(caller.Count(ExprKind.RAISE_EXCEPTION), 0)
        @Expect(caller.Count(ExprKind.BRANCH), 1)

        // Package-scoped names prevent cross-package helper collisions.
        let (f2, caller2, cold2, _, _, _) = MakeArenaThrowFixture("outline_b", false)
        let _ = ArenaFunctionInline(f2.pkg).RunOnPackage()
        let helper2Id = caller2.body.ReadValue(caller2.body.Operand(caller2.body.ReadBlock(cold2).firstExpr, 0)).meta
        @Expect(helperName != f2.types.ReadString(f2.types.ReadFunction(helper2Id).name))

        // Second pass is idempotent: neither caller nor helper is outlined again.
        let countAfterFirst = f.types.FunctionCount()
        let _ = ArenaFunctionInline(f.pkg).RunOnPackage()
        @Expect(f.types.FunctionCount(), countAfterFirst)
        @Expect(caller.body.ReadBlock(cold).exprCount, 2u32)
        caller.Verify()
    }

    @TestCase
    func outlinedHelpersDeduplicateIdenticalConstructionsAcrossCallers(): Unit {
        let f = NamedThrowFixture("dedup_throw")
        let msg = f.Nominal("Message", kind: TypeKind.TYPE_STRUCT)
        let ex = f.Nominal("Failure")
        let ref = ArenaOptRef(f.types, ex)
        let makeMsg = f.Decl("make_msg", [f.int], msg)
        let makeOtherMsg = f.Decl("make_other_msg", [f.int], msg)
        let ctor = f.Decl("init", [ref, msg], ref, owner: f.types.ReadType(ex).defId, kind: FuncKind.CLASS_CONSTRUCTOR)

        let buildThrowCaller = { name: String, msgCallee: FuncId =>
            let fn = f.Fn(name, params: [f.int, f.bool])
            let cold = fn.Block()
            let ok = fn.Block()
            fn.body.AppendExpr(fn.entry, ExprKind.BRANCH,
                [fn.params[1], fn.Target(cold), fn.Target(ok)], payload: [0u64])
            let m = fn.Value(msg)
            fn.Apply(cold, msgCallee, args: [fn.params[0]], result: m)
            let alloc = fn.Value(ref)
            fn.body.AppendExpr(cold, ExprKind.ALLOCATE, [], result: alloc, payload: [UInt64(ex)])
            let err = fn.Value(ref)
            fn.Apply(cold, ctor, args: [alloc, m], result: err)
            fn.body.AppendExpr(cold, ExprKind.RAISE_EXCEPTION, [err])
            fn.body.AppendExpr(ok, ExprKind.EXIT, [])
            (fn, cold)
        }
        let (callerA, coldA) = buildThrowCaller("caller_a", makeMsg)
        let (callerB, coldB) = buildThrowCaller("caller_b", makeMsg)
        let (callerD, coldD) = buildThrowCaller("caller_d", makeMsg)
        let (callerC, coldC) = buildThrowCaller("caller_c", makeOtherMsg)
        // Warning-location annotations differ per call site (or may be absent) and must not defeat dedup.
        let locA = callerA.body.EncodeLocation(DebugLocation("a.cj", 1u32, Position(10, 2), Position(10, 9)))
        let locB = callerB.body.EncodeLocation(DebugLocation("a.cj", 1u32, Position(20, 2), Position(20, 9)))
        ArenaSetExprAnnotation(callerA.body, callerA.body.ReadBlock(coldA).firstExpr,
            CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, locA)
        ArenaSetExprAnnotation(callerB.body, callerB.body.ReadBlock(coldB).firstExpr,
            CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, locB)
        let beforeFuncs = f.types.FunctionCount()
        let _ = ArenaFunctionInline(f.pkg).RunOnPackage()

        // callerA, callerB, and unannotated callerD share one helper; callerC gets a distinct helper.
        @Assert(f.types.FunctionCount(), beforeFuncs + 2)
        let helperA = callerA.body.ReadValue(callerA.body.Operand(callerA.body.ReadBlock(coldA).firstExpr, 0)).meta
        let helperB = callerB.body.ReadValue(callerB.body.Operand(callerB.body.ReadBlock(coldB).firstExpr, 0)).meta
        let helperD = callerD.body.ReadValue(callerD.body.Operand(callerD.body.ReadBlock(coldD).firstExpr, 0)).meta
        let helperC = callerC.body.ReadValue(callerC.body.Operand(callerC.body.ReadBlock(coldC).firstExpr, 0)).meta
        @Expect(helperA, helperB)
        @Expect(helperA, helperD)
        @Expect(helperA != helperC, true)
        callerA.Verify()
        callerB.Verify()
        callerD.Verify()
        callerC.Verify()
    }

    @TestCase
    func outlinedHelpersSkipDedupWhenDisabledForIncremental(): Unit {
        let f = NamedThrowFixture("dedup_disabled")
        let msg = f.Nominal("Message", kind: TypeKind.TYPE_STRUCT)
        let ex = f.Nominal("Failure")
        let ref = ArenaOptRef(f.types, ex)
        let ctor = f.Decl("init", [ref, msg], ref, owner: f.types.ReadType(ex).defId, kind: FuncKind.CLASS_CONSTRUCTOR)
        let makeMsg = f.Decl("message_shared", [f.int], msg)
        let buildThrowCaller = { name: String =>
            let fn = f.Fn(name, params: [f.int, f.bool])
            let cold = fn.Block()
            let ok = fn.Block()
            fn.body.AppendExpr(fn.entry, ExprKind.BRANCH,
                [fn.params[1], fn.Target(cold), fn.Target(ok)], payload: [0u64])
            let m = fn.Value(msg)
            fn.Apply(cold, makeMsg, args: [fn.params[0]], result: m)
            let alloc = fn.Value(ref)
            fn.body.AppendExpr(cold, ExprKind.ALLOCATE, [], result: alloc, payload: [UInt64(ex)])
            let err = fn.Value(ref)
            fn.Apply(cold, ctor, args: [alloc, m], result: err)
            fn.body.AppendExpr(cold, ExprKind.RAISE_EXCEPTION, [err])
            fn.body.AppendExpr(ok, ExprKind.EXIT, [])
            (fn, cold)
        }
        let (callerA, coldA) = buildThrowCaller("inc_caller_a")
        let (callerB, coldB) = buildThrowCaller("inc_caller_b")
        let beforeFuncs = f.types.FunctionCount()
        let _ = ArenaFunctionInline(f.pkg, policy: ArenaInlinePolicy(dedupThrowHelpers: false)).RunOnPackage()
        @Assert(f.types.FunctionCount(), beforeFuncs + 2)
        let helperA = callerA.body.ReadValue(callerA.body.Operand(callerA.body.ReadBlock(coldA).firstExpr, 0)).meta
        let helperB = callerB.body.ReadValue(callerB.body.Operand(callerB.body.ReadBlock(coldB).firstExpr, 0)).meta
        @Expect(helperA != helperB, true)
    }

    @TestCase
    func outlinedHelpersDistinguishBlocksWithTheSameLabel(): Unit {
        let f = NamedThrowFixture("duplicate_labels")
        let msg = f.Nominal("Message", kind: TypeKind.TYPE_STRUCT)
        let ex = f.Nominal("Failure")
        let ref = ArenaOptRef(f.types, ex)
        let ctor = f.Decl("init", [ref, msg], ref, owner: f.types.ReadType(ex).defId, kind: FuncKind.CLASS_CONSTRUCTOR)
        let caller = f.Fn("caller", params: [f.int, f.int, f.bool])
        let blocks = [caller.Block(), caller.Block()]
        caller.body.AppendExpr(caller.entry, ExprKind.BRANCH,
            [caller.params[2], caller.Target(blocks[0]), caller.Target(blocks[1])], payload: [0u64])
        for (i in 0..blocks.size) {
            let block = blocks[i]
            // Inlined copies keep their source block labels and can capture different values.
            caller.body.SetValueMetadata(caller.Target(block), ARENA_INVALID_ID, 0, 0, name: f.types.strings.Intern("#6"))
            let message = caller.Value(msg)
            let makeMsg = f.Decl("message" + i.toString(), Array<ChirTypeId>(i + 1, repeat: f.int), msg)
            caller.Apply(block, makeMsg, args: caller.params[0..i + 1], result: message)
            let allocation = caller.Value(ref)
            caller.body.AppendExpr(block, ExprKind.ALLOCATE, [], result: allocation, payload: [UInt64(ex)])
            let error = caller.Value(ref)
            caller.Apply(block, ctor, args: [allocation, message], result: error)
            caller.body.AppendExpr(block, ExprKind.RAISE_EXCEPTION, [error])
        }
        caller.Verify()
        let _ = ArenaFunctionInline(f.pkg).RunOnPackage()
        let names = ArrayList<StrId>()
        for (i in 0..blocks.size) {
            let block = blocks[i]
            let call = caller.body.ReadBlock(block).firstExpr
            let fn = f.types.ReadFunction(caller.body.ReadValue(caller.body.Operand(call, 0)).meta)
            @Expect(f.types.ReadType(fn.signature).argLen, UInt32(i + 2))
            names.add(fn.name)
        }
        @Expect(names[0] != names[1])
    }

    @TestCase
    func outlineThrowConstructionsPreservesLocalHandlersAndAggregateCaptures(): Unit {
        // Local handler on RAISE_EXCEPTION must NOT be outlined.
        let f1 = NamedThrowFixture("outline_ctrl_handler")
        let msgStruct = f1.Nominal("String", kind: TypeKind.TYPE_STRUCT)
        let exClass = f1.Nominal("IndexOutOfBoundsException", kind: TypeKind.TYPE_CLASS)
        let exRef = ArenaOptRef(f1.types, exClass)
        let msgFn = f1.Decl("msg", [f1.int], msgStruct)
        let ctorFn = f1.Decl("init", [exRef, msgStruct], exRef,
            owner: f1.types.ReadType(exClass).defId, kind: FuncKind.CLASS_CONSTRUCTOR)
        let caught = f1.Fn("caught", params: [f1.int], ret: f1.int)
        let handler = caught.Block()
        caught.body.SetCatchTypes(handler, [exClass])
        let m = caught.Value(msgStruct)
        let _ = caught.Apply(caught.entry, msgFn, args: [caught.params[0]], result: m)
        let a = caught.Value(exRef)
        caught.body.AppendExpr(caught.entry, ExprKind.ALLOCATE, [], result: a, payload: [UInt64(exClass)])
        let c = caught.Value(exRef)
        let _ = caught.Apply(caught.entry, ctorFn, args: [a, m], result: c)
        caught.body.AppendExpr(caught.entry, ExprKind.RAISE_EXCEPTION, [c, caught.Target(handler)])
        caught.Exit(handler, args: [caught.params[0]])
        caught.Verify()

        let funcsBefore1 = f1.types.FunctionCount()
        let _ = ArenaFunctionInline(f1.pkg).RunOnPackage()
        @Expect(f1.types.FunctionCount(), funcsBefore1)
        @Expect(caught.body.ReadBlock(caught.entry).exprCount, 4u32)
        @Expect(caught.Count(ExprKind.RAISE_EXCEPTION), 1)
        caught.Verify()

        // Non-scalar (tuple) capture must NOT be outlined.
        let f2 = NamedThrowFixture("outline_ctrl_agg")
        let tupleTy = f2.Ty(TypeKind.TYPE_TUPLE, args: [f2.int, f2.int])
        let msgStruct2 = f2.Nominal("String", kind: TypeKind.TYPE_STRUCT)
        let exClass2 = f2.Nominal("OverflowException", kind: TypeKind.TYPE_CLASS)
        let exRef2 = ArenaOptRef(f2.types, exClass2)
        let msgFn2 = f2.Decl("msgAgg", [tupleTy], msgStruct2)
        let ctorFn2 = f2.Decl("init", [exRef2, msgStruct2], exRef2,
            owner: f2.types.ReadType(exClass2).defId, kind: FuncKind.CLASS_CONSTRUCTOR)
        let aggCaller = f2.Fn("aggCaller", params: [tupleTy], ret: f2.int)
        let m2 = aggCaller.Value(msgStruct2)
        let _ = aggCaller.Apply(aggCaller.entry, msgFn2, args: [aggCaller.params[0]], result: m2)
        let a2 = aggCaller.Value(exRef2)
        aggCaller.body.AppendExpr(aggCaller.entry, ExprKind.ALLOCATE, [], result: a2, payload: [UInt64(exClass2)])
        let c2 = aggCaller.Value(exRef2)
        let _ = aggCaller.Apply(aggCaller.entry, ctorFn2, args: [a2, m2], result: c2)
        aggCaller.body.AppendExpr(aggCaller.entry, ExprKind.RAISE_EXCEPTION, [c2])
        aggCaller.Verify()

        let funcsBefore2 = f2.types.FunctionCount()
        let _ = ArenaFunctionInline(f2.pkg).RunOnPackage()
        @Expect(f2.types.FunctionCount(), funcsBefore2)
        @Expect(aggCaller.body.ReadBlock(aggCaller.entry).exprCount, 4u32)
        aggCaller.Verify()
    }

    @TestCase
    func preserveThrowBoundaryMarksAcyclicNothingHelpersNoInline(): Unit {
        let f = OptPackageFixture()
        let failure = f.Nominal("Failure")
        let exRef = ArenaOptRef(f.types, failure)
        let nothing = f.Ty(TypeKind.TYPE_NOTHING)

        // Acyclic multi-block Nothing-returning throw helper (entry -> GOTO -> raise).
        let helper = f.Fn("fail", params: [exRef], ret: nothing)
        let throwing = helper.Block()
        helper.Jump(helper.entry, throwing)
        helper.body.AppendExpr(throwing, ExprKind.RAISE_EXCEPTION, [helper.params[0]])
        helper.Verify()

        // Locally caught throw helper must NOT be marked NO_INLINE.
        let localCatch = f.Fn("localCatch", params: [exRef], ret: nothing)
        let localHandler = localCatch.Block()
        localCatch.body.SetCatchTypes(localHandler, [failure])
        localCatch.body.AppendExpr(localCatch.entry, ExprKind.RAISE_EXCEPTION,
            [localCatch.params[0], localCatch.Target(localHandler)])
        localCatch.Exit(localHandler)
        localCatch.Verify()

        let caller = f.Fn("caller", params: [exRef], ret: nothing)
        let _ = caller.Apply(caller.entry, helper.id, args: [caller.params[0]], result: caller.Value(nothing))
        caller.Exit(caller.entry)
        caller.Verify()

        let caught = f.Fn("caught", params: [exRef], ret: f.unit)
        let normal = caught.Block()
        let handler = caught.Block()
        caught.body.SetCatchTypes(handler, [failure])
        caught.body.AppendExpr(caught.entry, ExprKind.TRY_APPLY,
            [caught.Ref(helper.id), caught.params[0], caught.Target(normal), caught.Target(handler)],
            result: caught.Value(nothing), payload: [0u64, inlineTestAbsent, 0u64])
        caught.Exit(normal)
        caught.Exit(handler)
        caught.Verify()

        @Expect(ArenaFunctionInline(f.pkg).RunOnPackage(), 0)
        let helperRow = f.types.ReadFunction(helper.id)
        let localRow = f.types.ReadFunction(localCatch.id)
        @Expect(ArenaOptAttr(helperRow.attrBits, helperRow.attrHigh, Attribute.NO_INLINE))
        @Expect(!ArenaOptAttr(localRow.attrBits, localRow.attrHigh, Attribute.NO_INLINE))
        @Expect(caller.Count(ExprKind.APPLY), 1)
        @Expect(caught.Count(ExprKind.TRY_APPLY), 1)
        helper.Verify()
        caller.Verify()
        caught.Verify()
    }

    @TestCase
    func castKindInlinesAcrossRefSubClassToRefSuperClass(): Unit {
        let f = OptPackageFixture()
        let superCls = f.Nominal("Super")
        let subCls = f.Nominal("Sub", parents: [superCls])
        let superRef = ArenaOptRef(f.types, superCls)
        let subRef = ArenaOptRef(f.types, subCls)

        let callee = f.Fn("idSuper", params: [superRef], ret: superRef)
        callee.Exit(callee.entry, args: [callee.params[0]])
        callee.Verify()

        let caller = f.Fn("caller", params: [subRef], ret: superRef)
        let res = caller.Value(superRef)
        let _ = caller.Apply(caller.entry, callee.id, args: [caller.params[0]], result: res)
        caller.Exit(caller.entry, args: [res])
        caller.Verify()

        @Assert(ArenaFunctionInline(f.pkg).RunOnPackage(), 1)
        @Expect(caller.Count(ExprKind.APPLY), 0)
        @Expect(caller.Count(ExprKind.CLASS_STATIC_CAST) >= 1)
        caller.Verify()
    }

    @TestCase
    func directRecursionGuardInlinesAcrossVirtualSCCAndRejectsDirectCycle(): Unit {
        let f = OptPackageFixture()
        let iface = f.Nominal("I", interfaceDef: true)
        let cls = f.Nominal("C", parents: [iface])
        let ifaceRef = ArenaOptRef(f.types, iface)
        let clsRef = ArenaOptRef(f.types, cls)
        let slot = f.Decl("run", [ifaceRef], f.unit, owner: f.types.ReadType(iface).defId)
        let helper = f.Fn("helper", params: [ifaceRef])
        let method = f.Fn("run", params: [clsRef, ifaceRef], owner: f.types.ReadType(cls).defId)
        f.Table(cls, iface, slot, method.id)

        // method -> (direct) helper -> (virtual INVOKE I.run -> possible target method)
        helper.Invoke(slot, helper.params[0], ifaceRef, helper.Value(f.unit))
        helper.Exit(helper.entry)
        helper.Verify()
        let _ = method.Apply(method.entry, helper.id, args: [method.params[1]])
        method.Exit(method.entry)
        method.Verify()

        let graph = ArenaCallGraph(f.pkg)
        @Expect(graph.IsRecursive(helper.id))
        @Expect(!graph.IsDirectRecursive(helper.id))

        @Assert(ArenaFunctionInline(f.pkg).RunOnPackage(), 1)
        @Expect(method.Count(ExprKind.APPLY), 0)
        @Expect(method.Count(ExprKind.INVOKE), 1)
        method.Verify()
    }

    @TestCase
    func whitelistedInlinesDoNotDrainPerCallerBudget(): Unit {
        let f = OptPackageFixture()
        let arrayTy = f.Nominal("Array", pkgName: "std.core", kind: TypeKind.TYPE_STRUCT)
        let arrIdx = f.Fn("[]", params: [arrayTy, f.int], ret: f.int, pkgName: "std.core",
            owner: f.types.ReadType(arrayTy).defId)
        arrIdx.Exit(arrIdx.entry, args: [arrIdx.params[1]])
        arrIdx.Verify()

        let ordinary = f.Fn("ordinaryId", params: [f.int], ret: f.int)
        for (i in 0..9) {
            let literal = ArenaOptLiteral(ordinary.body, f.int, LiteralKind.INT, bits: UInt64(i))
            ordinary.body.AppendExpr(ordinary.entry, ExprKind.CONSTANT, [literal], result: ordinary.Value(f.int))
        }
        ordinary.Exit(ordinary.entry, args: [ordinary.params[0]])
        ordinary.Verify()

        // The 66 whitelisted calls leave room for both ordinary calls.
        let caller = f.Fn("caller", params: [arrayTy, f.int], ret: f.int)
        var cur = caller.params[1]
        for (_ in 0..66) {
            let next = caller.Value(f.int)
            let _ = caller.Apply(caller.entry, arrIdx.id, args: [caller.params[0], cur], result: next)
            cur = next
        }
        for (_ in 0..2) {
            let next = caller.Value(f.int)
            let _ = caller.Apply(caller.entry, ordinary.id, args: [cur], result: next)
            cur = next
        }
        caller.Exit(caller.entry, args: [cur])
        caller.Verify()

        // The same ordinary callee hits the 64-inline cap on its own.
        let capped = f.Fn("capped", params: [f.int], ret: f.int)
        var ccur = capped.params[0]
        for (_ in 0..66) {
            let next = capped.Value(f.int)
            let _ = capped.Apply(capped.entry, ordinary.id, args: [ccur], result: next)
            ccur = next
        }
        capped.Exit(capped.entry, args: [ccur])
        capped.Verify()

        let total = ArenaFunctionInline(f.pkg).RunOnPackage()
        @Expect(total, 132)
        @Expect(caller.Count(ExprKind.APPLY), 0)
        @Expect(capped.Count(ExprKind.APPLY), 2)
        caller.Verify()
        capped.Verify()
    }

    @TestCase
    func tinyVoidCallInlinesInsideALargeBlock(): Unit {
        let f = OptPackageFixture()
        let tiny = f.Fn("tiny")
        tiny.Exit(tiny.entry)
        tiny.Verify()

        let caller = f.Fn("caller")
        let literal = ArenaOptLiteral(caller.body, f.int, LiteralKind.INT, bits: 1)
        for (_ in 0..10000) {
            caller.body.AppendExpr(caller.entry, ExprKind.CONSTANT, [literal], result: caller.Value(f.int))
        }
        caller.Apply(caller.entry, tiny.id)
        caller.Exit(caller.entry)
        caller.Verify()

        @Expect(ArenaFunctionInline(f.pkg).RunOnPackage(), 1)
        @Expect(caller.Count(ExprKind.APPLY), 0)
        @Expect(caller.Count(ExprKind.GOTO), 0)
        caller.Verify()
    }

    @TestCase
    func genericOwnerBindingFallsBackToReceiverAndWalksSupertypeChain(): Unit {
        let f = OptPackageFixture()
        var binder = TypeSlot()
        binder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        binder.binderId = 99
        let genericT = f.types.InternType(binder, [])

        var baseDef = DefSlot()
        baseDef.name = f.types.strings.Intern("Base")
        baseDef.sourceName = baseDef.name
        baseDef.packageName = f.types.strings.Intern("phase5d")
        baseDef.kind = 2
        baseDef.genericParams = f.types.StoreDeclarationIds([genericT])
        let baseDefId = f.types.ReserveDefinition(baseDef)
        let baseGenericTy = f.Ty(TypeKind.TYPE_CLASS, args: [genericT], def: baseDefId)
        baseDef.typeId = baseGenericTy
        f.types.SetDefinition(baseDefId, baseDef)
        f.pkg.definitions.add(baseDefId)

        let baseIntTy = f.Ty(TypeKind.TYPE_CLASS, args: [f.int], def: baseDefId)
        var subDef = DefSlot()
        subDef.name = f.types.strings.Intern("Sub")
        subDef.sourceName = subDef.name
        subDef.packageName = f.types.strings.Intern("phase5d")
        subDef.kind = 2
        subDef.superClass = baseIntTy
        let subDefId = f.types.ReserveDefinition(subDef)
        let subTy = f.Ty(TypeKind.TYPE_CLASS, def: subDefId)
        subDef.typeId = subTy
        f.types.SetDefinition(subDefId, subDef)
        f.pkg.definitions.add(subDefId)

        let baseRefT = ArenaOptRef(f.types, baseGenericTy)
        let subRef = ArenaOptRef(f.types, subTy)

        let method = f.Fn("echo", params: [baseRefT, genericT], ret: genericT, owner: baseDefId)
        method.Exit(method.entry, args: [method.params[1]])
        method.Verify()

        // APPLY has thisType = ARENA_INVALID_ID; inliner must recover receiver Ref<Sub>,
        // walk Sub -> Base<Int64> to bind T=Int64, and cast Ref<Sub> -> Ref<Base<Int64>>.
        let caller = f.Fn("caller", params: [subRef, f.int], ret: f.int)
        let res = caller.Value(f.int)
        let _ = caller.Apply(caller.entry, method.id, args: [caller.params[0], caller.params[1]], result: res)
        caller.Exit(caller.entry, args: [res])
        caller.Verify()

        @Assert(ArenaFunctionInline(f.pkg).RunOnPackage(), 1)
        @Expect(caller.Count(ExprKind.APPLY), 0)
        @Expect(caller.Count(ExprKind.CLASS_STATIC_CAST), 1)
        caller.Verify()
    }

    @TestCase
    func rangePropagationWithUnreachableRemovalDeletesDeadThrowBlock(): Unit {
        let f = OptPackageFixture()
        let exClass = f.Nominal("IndexOutOfBoundsException")
        let exRef = ArenaOptRef(f.types, exClass)
        let fn = f.Fn("bounded", params: [f.int], ret: f.int)
        let deadThrow = fn.Block()
        let liveRet = fn.Block()
        let ten = fn.Value(f.int)
        let tenLit = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: 10)
        fn.body.AppendExpr(fn.entry, ExprKind.CONSTANT, [tenLit], result: ten)
        let zero = fn.Value(f.int)
        let zeroLit = ArenaOptLiteral(fn.body, f.int, LiteralKind.INT, bits: 0)
        fn.body.AppendExpr(fn.entry, ExprKind.CONSTANT, [zeroLit], result: zero)
        let cond = fn.Value(f.bool)
        fn.body.AppendExpr(fn.entry, ExprKind.LT, [ten, zero], result: cond, payload: [0u64])
        fn.body.AppendExpr(fn.entry, ExprKind.BRANCH, [cond, fn.Target(deadThrow), fn.Target(liveRet)], payload: [0u64])

        let alloc = fn.Value(exRef)
        fn.body.AppendExpr(deadThrow, ExprKind.ALLOCATE, [], result: alloc, payload: [UInt64(exClass)])
        fn.body.AppendExpr(deadThrow, ExprKind.RAISE_EXCEPTION, [alloc])
        fn.Exit(liveRet, args: [fn.params[0]])
        fn.Verify()
        fn.body.Unfreeze()

        let rangeChanged = ArenaRangePropagation.RunOnPackage(f.pkg, 2)
        @Expect(rangeChanged >= 1)
        let small = ArenaSmallOpts(f.pkg, jobs: 2)
        let removed = small.RunRemoveUnreachableBlocks()
        @Expect(removed >= 1)
        let _ = small.RunMergeBlocks()
        @Expect(fn.Count(ExprKind.RAISE_EXCEPTION), 0)
        @Expect(fn.Count(ExprKind.BRANCH), 0)
        fn.Verify()
    }

    @TestCase
    func modalQualifiedGenericParamSubstitutesCalleeGenericWithoutLeakingBinder(): Unit {
        let f = OptPackageFixture()
        let calleeName = f.types.strings.Intern("T")
        let callerName = f.types.strings.Intern("CallerT")

        var calleeBinder = TypeSlot()
        calleeBinder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        calleeBinder.nameId = calleeName
        calleeBinder.binderId = f.types.ReserveBinder()
        let calleeT = f.types.InternType(calleeBinder, [])

        var calleeModalBinder = TypeSlot()
        calleeModalBinder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        calleeModalBinder.nameId = calleeName
        calleeModalBinder.binderId = f.types.ReserveBinder()
        calleeModalBinder.modal = 2u8
        let calleeTModal = f.types.InternType(calleeModalBinder, [])
        @Assert(calleeT != calleeTModal)

        var callerBinder = TypeSlot()
        callerBinder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        callerBinder.nameId = callerName
        callerBinder.binderId = f.types.ReserveBinder()
        let callerT = f.types.InternType(callerBinder, [])

        let callee = f.Fn("appendValue", params: [calleeTModal], ret: f.int, generics: [calleeT])
        let casted = callee.Value(f.int)
        callee.body.AppendExpr(callee.entry, ExprKind.CAST_TO_CONCRETE, [callee.params[0]], result: casted)
        callee.Exit(callee.entry, args: [casted])
        callee.Verify()

        let caller = f.Fn("toString", params: [callerT], ret: f.int, generics: [callerT])
        let res = caller.Value(f.int)
        let _ = caller.Apply(caller.entry, callee.id, args: [caller.params[0]], result: res, generics: [callerT])
        caller.Exit(caller.entry, args: [res])
        caller.Verify()

        @Assert(ArenaFunctionInline(f.pkg).RunOnPackage(), 1)
        @Expect(caller.Count(ExprKind.APPLY), 0)
        @Expect(caller.Count(ExprKind.CAST_TO_CONCRETE), 1)
        let castExpr = caller.First(ExprKind.CAST_TO_CONCRETE)
        @Expect(caller.body.Operand(castExpr, 0), caller.params[0])
        for (i in 0u32..caller.body.ValueCount()) {
            let valTy = caller.body.ReadValue(caller.body.ValueIdAt(i)).typeId
            @Expect(valTy != calleeT)
            @Expect(valTy != calleeTModal)
            if (valTy != ARENA_INVALID_ID) {
                let row = f.types.ReadType(valTy)
                if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) {
                    @Expect(row.binderId != calleeBinder.binderId)
                    @Expect(row.binderId != calleeModalBinder.binderId)
                }
            }
        }
        caller.Verify()
    }

    @TestCase
    func castKindRejectsDistinctGenericToGenericInline(): Unit {
        let f = OptPackageFixture()
        var binderA = TypeSlot()
        binderA.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        binderA.nameId = f.types.strings.Intern("A")
        binderA.binderId = f.types.ReserveBinder()
        let genA = f.types.InternType(binderA, [])

        var binderB = TypeSlot()
        binderB.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        binderB.nameId = f.types.strings.Intern("B")
        binderB.binderId = f.types.ReserveBinder()
        let genB = f.types.InternType(binderB, [])

        // Callee has an unbound distinct generic parameter B; inliner must NOT cast A -> B.
        let callee = f.Fn("unboundTarget", params: [genB], ret: f.int)
        let casted = callee.Value(f.int)
        callee.body.AppendExpr(callee.entry, ExprKind.CAST_TO_CONCRETE, [callee.params[0]], result: casted)
        callee.Exit(callee.entry, args: [casted])
        callee.Verify()

        let caller = f.Fn("callerA", params: [genA], ret: f.int, generics: [genA])
        let res = caller.Value(f.int)
        let _ = caller.Apply(caller.entry, callee.id, args: [caller.params[0]], result: res)
        caller.Exit(caller.entry, args: [res])
        caller.Verify()

        @Expect(ArenaFunctionInline(f.pkg).RunOnPackage(), 0)
        @Expect(caller.Count(ExprKind.APPLY), 1)
        @Expect(caller.Count(ExprKind.CAST_TO_CONCRETE), 0)
        caller.Verify()
    }

    @TestCase
    func genericOwnerStaticCalleeWithoutThisTypeDoesNotInline(): Unit {
        let f = OptPackageFixture()
        var ownerBinder = TypeSlot()
        ownerBinder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        ownerBinder.nameId = f.types.strings.Intern("OwnerT")
        ownerBinder.binderId = f.types.ReserveBinder()
        let ownerT = f.types.InternType(ownerBinder, [])

        var ownerDef = DefSlot()
        ownerDef.name = f.types.strings.Intern("GenericBox")
        ownerDef.sourceName = ownerDef.name
        ownerDef.packageName = f.types.strings.Intern("phase5d")
        ownerDef.kind = 2
        ownerDef.genericParams = f.types.StoreDeclarationIds([ownerT])
        let ownerDefId = f.types.ReserveDefinition(ownerDef)
        ownerDef.typeId = f.Ty(TypeKind.TYPE_CLASS, args: [ownerT], def: ownerDefId)
        f.types.SetDefinition(ownerDefId, ownerDef)
        f.pkg.definitions.add(ownerDefId)

        let staticAttr = 1u64 << AttributeIndex(Attribute.STATIC)
        let callee = f.Fn("staticHelper", params: [f.int], ret: f.int, owner: ownerDefId, attrs: staticAttr)
        callee.Exit(callee.entry, args: [callee.params[0]])
        callee.Verify()

        let caller = f.Fn("caller", params: [f.int], ret: f.int)
        let res = caller.Value(f.int)
        let _ = caller.Apply(caller.entry, callee.id, args: [caller.params[0]], result: res)
        caller.Exit(caller.entry, args: [res])
        caller.Verify()

        @Expect(ArenaFunctionInline(f.pkg).RunOnPackage(), 0)
        @Expect(caller.Count(ExprKind.APPLY), 1)
        caller.Verify()
    }

    @TestCase
    func castKindRejectsMismatchedNonZeroRefDepthForGenericAndAllowsZeroToRefClass(): Unit {
        // Positive arm: Generic (depth 0) -> Ref<Class> (depth 1) is allowed via CAST_TO_CONCRETE.
        let fPos = OptPackageFixture()
        var posBinder = TypeSlot()
        posBinder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        posBinder.nameId = fPos.types.strings.Intern("T")
        posBinder.binderId = fPos.types.ReserveBinder()
        let posGen = fPos.types.InternType(posBinder, [])
        let cls = fPos.Nominal("Obj")
        let clsRef = ArenaOptRef(fPos.types, cls)

        let posCallee = fPos.Fn("acceptObj", params: [clsRef], ret: clsRef)
        posCallee.Exit(posCallee.entry, args: [posCallee.params[0]])
        posCallee.Verify()

        let posCaller = fPos.Fn("passGen", params: [posGen], ret: clsRef, generics: [posGen])
        let posRes = posCaller.Value(clsRef)
        let _ = posCaller.Apply(posCaller.entry, posCallee.id, args: [posCaller.params[0]], result: posRes)
        posCaller.Exit(posCaller.entry, args: [posRes])
        posCaller.Verify()

        @Assert(ArenaFunctionInline(fPos.pkg).RunOnPackage(), 1)
        @Expect(posCaller.Count(ExprKind.APPLY), 0)
        @Expect(posCaller.Count(ExprKind.CAST_TO_CONCRETE), 1)
        posCaller.Verify()

        // Negative arm: Ref<Generic> (depth 1) -> Concrete (depth 0) must be rejected.
        let fNeg = OptPackageFixture()
        var negBinder = TypeSlot()
        negBinder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        negBinder.nameId = fNeg.types.strings.Intern("T")
        negBinder.binderId = fNeg.types.ReserveBinder()
        let negGen = fNeg.types.InternType(negBinder, [])
        let negGenRef = ArenaOptRef(fNeg.types, negGen)

        let negCallee = fNeg.Fn("acceptInt", params: [fNeg.int], ret: fNeg.int)
        negCallee.Exit(negCallee.entry, args: [negCallee.params[0]])
        negCallee.Verify()

        let negCaller = fNeg.Fn("passGenRef", params: [negGenRef], ret: fNeg.int, generics: [negGen])
        let negRes = negCaller.Value(fNeg.int)
        let _ = negCaller.Apply(negCaller.entry, negCallee.id, args: [negCaller.params[0]], result: negRes)
        negCaller.Exit(negCaller.entry, args: [negRes])
        negCaller.Verify()

        @Expect(ArenaFunctionInline(fNeg.pkg).RunOnPackage(), 0)
        @Expect(negCaller.Count(ExprKind.APPLY), 1)
        @Expect(negCaller.Count(ExprKind.CAST_TO_CONCRETE), 0)
        negCaller.Verify()
    }

    @TestCase
    func inliningGenericClassStaticCastToInterfaceRefBoxesValueAndKeepsConcreteUpcast(): Unit {
        let f = OptPackageFixture()
        var tBinder = TypeSlot()
        tBinder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        tBinder.nameId = f.types.strings.Intern("T")
        tBinder.binderId = f.types.ReserveBinder()
        let genT = f.types.InternType(tBinder, [])

        let eqId = f.types.ReadType(f.Nominal("Equatable", interfaceDef: true)).defId
        var eqDef = f.types.ReadDefinition(eqId)
        eqDef.genericParams = f.types.StoreDeclarationIds([genT])
        let eqGen = f.Ty(TypeKind.TYPE_CLASS, args: [genT], def: eqId)
        eqDef.typeId = eqGen
        f.types.SetDefinition(eqId, eqDef)
        let eqGenRef = ArenaOptRef(f.types, eqGen)
        let eqIntRef = ArenaOptRef(f.types, f.Ty(TypeKind.TYPE_CLASS, args: [f.int], def: eqId))

        // Exact RangeIterator<T>.next() pattern: ClassStaticCast(T -> Ref<Equatable<T>>).
        let callee = f.Fn("boxViaCast", params: [genT], ret: eqGenRef, generics: [genT])
        let castVal = callee.Value(eqGenRef)
        callee.body.AppendExpr(callee.entry, ExprKind.CLASS_STATIC_CAST, [callee.params[0]], result: castVal)
        callee.Exit(callee.entry, args: [castVal])
        callee.Verify()

        let caller = f.Fn("callerInt", params: [f.int], ret: eqIntRef)
        let res = caller.Value(eqIntRef)
        let _ = caller.Apply(caller.entry, callee.id, args: [caller.params[0]], result: res, generics: [f.int])
        caller.Exit(caller.entry, args: [res])
        caller.Verify()

        // Concrete control: Ref<Sub> -> Ref<Super> ClassStaticCast must remain CLASS_STATIC_CAST.
        let superCls = f.Nominal("SuperCast")
        let subCls = f.Nominal("SubCast", parents: [superCls])
        let superRef = ArenaOptRef(f.types, superCls)
        let subRef = ArenaOptRef(f.types, subCls)
        let upcastCallee = f.Fn("upcast", params: [subRef], ret: superRef)
        let upVal = upcastCallee.Value(superRef)
        upcastCallee.body.AppendExpr(upcastCallee.entry, ExprKind.CLASS_STATIC_CAST, [upcastCallee.params[0]], result: upVal)
        upcastCallee.Exit(upcastCallee.entry, args: [upVal])
        upcastCallee.Verify()

        let upcastCaller = f.Fn("callerUpcast", params: [subRef], ret: superRef)
        let upRes = upcastCaller.Value(superRef)
        let _ = upcastCaller.Apply(upcastCaller.entry, upcastCallee.id, args: [upcastCaller.params[0]], result: upRes)
        upcastCaller.Exit(upcastCaller.entry, args: [upRes])
        upcastCaller.Verify()

        @Assert(ArenaFunctionInline(f.pkg).RunOnPackage(), 2)
        @Expect(caller.Count(ExprKind.APPLY), 0)
        @Expect(caller.Count(ExprKind.BOX), 1)
        @Expect(caller.Count(ExprKind.CLASS_STATIC_CAST), 0)
        caller.Verify()

        @Expect(upcastCaller.Count(ExprKind.APPLY), 0)
        @Expect(upcastCaller.Count(ExprKind.BOX), 0)
        @Expect(upcastCaller.Count(ExprKind.CLASS_STATIC_CAST), 1)
        upcastCaller.Verify()
    }

    @TestCase
    func inliningGenericClassStaticCastHandlesRefValueLoadBoxAndInterfaceUnbox(): Unit {
        let f = OptPackageFixture()
        var tBinder = TypeSlot()
        tBinder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        tBinder.nameId = f.types.strings.Intern("T")
        tBinder.binderId = f.types.ReserveBinder()
        let genT = f.types.InternType(tBinder, [])
        let genRef = ArenaOptRef(f.types, genT)
        let intRef = ArenaOptRef(f.types, f.int)

        let eqId = f.types.ReadType(f.Nominal("Equatable2", interfaceDef: true)).defId
        var eqDef = f.types.ReadDefinition(eqId)
        eqDef.genericParams = f.types.StoreDeclarationIds([genT])
        let eqGen = f.Ty(TypeKind.TYPE_CLASS, args: [genT], def: eqId)
        eqDef.typeId = eqGen
        f.types.SetDefinition(eqId, eqDef)
        let eqGenRef = ArenaOptRef(f.types, eqGen)
        let eqIntRef = ArenaOptRef(f.types, f.Ty(TypeKind.TYPE_CLASS, args: [f.int], def: eqId))

        // Arm 1: Ref<T> -> Ref<Equatable<T>> instantiated with Int64 inserts LOAD + BOX.
        let loadBoxCallee = f.Fn("loadAndBox", params: [genRef], ret: eqGenRef, generics: [genT])
        let boxedVal = loadBoxCallee.Value(eqGenRef)
        loadBoxCallee.body.AppendExpr(loadBoxCallee.entry, ExprKind.CLASS_STATIC_CAST, [loadBoxCallee.params[0]],
            result: boxedVal)
        loadBoxCallee.Exit(loadBoxCallee.entry, args: [boxedVal])
        loadBoxCallee.Verify()

        let loadBoxCaller = f.Fn("callerLoadBox", params: [intRef], ret: eqIntRef)
        let lbRes = loadBoxCaller.Value(eqIntRef)
        let _ = loadBoxCaller.Apply(loadBoxCaller.entry, loadBoxCallee.id, args: [loadBoxCaller.params[0]],
            result: lbRes, generics: [f.int])
        loadBoxCaller.Exit(loadBoxCaller.entry, args: [lbRes])
        loadBoxCaller.Verify()

        // Arm 2: Ref<Equatable<T>> -> T instantiated with Int64 rewrites to UNBOX_TO_VALUE.
        let unboxCallee = f.Fn("unboxVal", params: [eqGenRef], ret: genT, generics: [genT])
        let unboxedVal = unboxCallee.Value(genT)
        unboxCallee.body.AppendExpr(unboxCallee.entry, ExprKind.CLASS_STATIC_CAST, [unboxCallee.params[0]],
            result: unboxedVal)
        unboxCallee.Exit(unboxCallee.entry, args: [unboxedVal])
        unboxCallee.Verify()

        let unboxCaller = f.Fn("callerUnbox", params: [eqIntRef], ret: f.int)
        let ubRes = unboxCaller.Value(f.int)
        let _ = unboxCaller.Apply(unboxCaller.entry, unboxCallee.id, args: [unboxCaller.params[0]],
            result: ubRes, generics: [f.int])
        unboxCaller.Exit(unboxCaller.entry, args: [ubRes])
        unboxCaller.Verify()

        @Assert(ArenaFunctionInline(f.pkg).RunOnPackage(), 2)
        @Expect(loadBoxCaller.Count(ExprKind.APPLY), 0)
        @Assert(loadBoxCaller.Count(ExprKind.BOX), 1)
        @Expect(loadBoxCaller.Count(ExprKind.CLASS_STATIC_CAST), 0)
        let boxExpr = loadBoxCaller.First(ExprKind.BOX)
        let boxInput = loadBoxCaller.body.Operand(boxExpr, 0)
        let loadExpr = loadBoxCaller.body.ReadValue(boxInput).defExpr
        @Assert(loadExpr != ARENA_INVALID_ID)
        @Expect(ArenaExprKind(loadBoxCaller.body.ReadExpr(loadExpr).kind), ExprKind.LOAD)
        @Expect(loadBoxCaller.body.Operand(loadExpr, 0), loadBoxCaller.params[0])
        @Expect(loadBoxCaller.body.ReadValue(boxInput).typeId, f.int)
        loadBoxCaller.Verify()

        @Expect(unboxCaller.Count(ExprKind.APPLY), 0)
        @Expect(unboxCaller.Count(ExprKind.UNBOX_TO_VALUE), 1)
        @Expect(unboxCaller.Count(ExprKind.CLASS_STATIC_CAST), 0)
        unboxCaller.Verify()
    }

    @TestCase
    func devirtualizationCloneRewritesGenericClassStaticCastToBox(): Unit {
        let f = OptPackageFixture()
        let types = f.types
        var binder = TypeSlot()
        binder.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        binder.binderId = types.ReserveBinder()
        binder.nameId = types.strings.Intern("I")
        let ifaceBinder = types.InternType(binder, [])
        binder.binderId = types.ReserveBinder()
        binder.nameId = types.strings.Intern("T")
        let iterBinder = types.InternType(binder, [])

        let eqId = types.ReadType(f.Nominal("EquatableDevirt", interfaceDef: true)).defId
        var eqDef = types.ReadDefinition(eqId)
        eqDef.genericParams = types.StoreDeclarationIds([iterBinder])
        let eqGen = f.Ty(TypeKind.TYPE_CLASS, args: [iterBinder], def: eqId)
        eqDef.typeId = eqGen
        types.SetDefinition(eqId, eqDef)
        let eqGenRef = ArenaOptRef(types, eqGen)
        let eqIntRef = ArenaOptRef(types, f.Ty(TypeKind.TYPE_CLASS, args: [f.int], def: eqId))

        let ifaceId = types.ReadType(f.Nominal("IteratorDevirt", interfaceDef: true)).defId
        let rawIface = f.Ty(TypeKind.TYPE_CLASS, def: ifaceId, args: [ifaceBinder])
        var ifaceDef = types.ReadDefinition(ifaceId)
        ifaceDef.typeId = rawIface
        ifaceDef.genericParams = types.StoreDeclarationIds([ifaceBinder])
        types.SetDefinition(ifaceId, ifaceDef)

        let iterId = types.ReadType(f.Nominal("RangeIteratorDevirt", attrs: ArenaAttr(Attribute.VIRTUAL))).defId
        let rawIter = f.Ty(TypeKind.TYPE_CLASS, def: iterId, args: [iterBinder])
        var iterDef = types.ReadDefinition(iterId)
        iterDef.typeId = rawIter
        iterDef.genericParams = types.StoreDeclarationIds([iterBinder])
        iterDef.parents = types.StoreDeclarationIds([f.Ty(TypeKind.TYPE_CLASS, def: ifaceId, args: [iterBinder])])
        types.SetDefinition(iterId, iterDef)

        let intIface = f.Ty(TypeKind.TYPE_CLASS, def: ifaceId, args: [f.int])
        let intIter = f.Ty(TypeKind.TYPE_CLASS, def: iterId, args: [f.int])
        let raw = f.Fn("frozenNext", params: [ArenaOptRef(types, rawIter), iterBinder], ret: eqGenRef,
            owner: iterId, pkgName: "std.core", attrs: ArenaAttr(Attribute.IMPORTED))
        f.pkg.srcCodeImportedFuncs.add(raw.id)
        let boxed = raw.Value(eqGenRef)
        raw.body.AppendExpr(raw.entry, ExprKind.CLASS_STATIC_CAST, [raw.params[1]], result: boxed)
        raw.Exit(raw.entry, args: [boxed])
        raw.Verify()

        let slot = f.Decl("next", [ArenaOptRef(types, intIface), f.int], eqIntRef, owner: ifaceId)
        f.Table(rawIter, f.Ty(TypeKind.TYPE_CLASS, def: ifaceId, args: [iterBinder]), slot, raw.id)

        let caller = f.Fn("iterate", params: [f.int], ret: eqIntRef)
        let receiver = caller.Value(ArenaOptRef(types, intIter))
        caller.body.AppendExpr(caller.entry, ExprKind.ALLOCATE, [], result: receiver, payload: [UInt64(intIter)])
        let res = caller.Value(eqIntRef)
        caller.body.AppendExpr(caller.entry, ExprKind.INVOKE, [caller.Ref(slot), receiver, caller.params[0]],
            result: res, payload: [0u64, UInt64(intIface), 0u64, 1u64, 0u64])
        caller.Exit(caller.entry, args: [res])
        caller.Verify()

        let (changed, candidates) = ArenaDevirtualization.RunOnPackageWithCandidates(f.pkg, jobs: 1,
            inlineFrozen: false)
        @Assert(candidates)
        @Assert(changed, 1)
        var cloneId = ARENA_INVALID_ID
        for (id in 0u32..types.FunctionCount()) {
            if (types.ReadFunction(id).genericDecl == raw.id) { cloneId = id }
        }
        @Assert(cloneId != ARENA_INVALID_ID)
        let clone = f.pkg.GetBody(cloneId).getOrThrow()
        var boxCount = 0i64
        var castCount = 0i64
        for (e in 0u32..clone.ExprCount()) {
            if (clone.IsDeleted(e)) { continue }
            let k = ArenaExprKind(clone.ReadExpr(e).kind)
            if (k == ExprKind.BOX) { boxCount++ }
            if (k == ExprKind.CLASS_STATIC_CAST) { castCount++ }
        }
        @Expect(boxCount, 1)
        @Expect(castCount, 0)
        clone.Freeze(verify: true)
        caller.Verify()
    }
}
