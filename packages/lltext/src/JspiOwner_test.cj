package cjcj::lltext

import std.unittest.*
import std.unittest.testmacro.*

@Test
class JspiOwnerTest {
    @TestCase
    func threadsDirectIndirectCrossPackageAndModuleFlag(): Unit {
        let ctx = LLContext()
        try {
            let mod = LLModule(ctx, "jspi.cj")
            mod.triple = "wasm32-unknown-unknown"
            let i32 = ctx.Int(32)
            let ptr = ctx.Ptr(0)
            let voidTy = ctx.Void()
            let i32ToI32 = ctx.FuncOf(i32, [i32], false)
            let ownedI32ToI32 = ctx.FuncOf(i32, [i32, ptr], false)
            let applyTy = ctx.FuncOf(i32, [ptr, i32], false)

            let host = mod.AddFunction("host", i32ToI32)
            host.attrs.Add(0xFFFFFFFF, ctx.StringAttr("wasm-import-module", "cangjie_js"))
            host.attrs.Add(0xFFFFFFFF, ctx.StringAttr("wasm-import-name", "exact_host"))
            let fiber = mod.AddFunction("exact_host.jspi.fiber", ownedI32ToI32)
            let legacy = mod.AddFunction("exact_host.jspi.legacy", i32ToI32)
            let extHelper = mod.AddFunction("ext_helper", i32ToI32)

            // plain(n) = n + 1 (does not reach suspending import)
            let plain = mod.AddFunction("plain", i32ToI32)
            Rename(plain.args[0], "n")
            let plainBB = LLBlock(ctx)
            plainBB.Attach(plain, None)
            let b = LLBuilder(ctx)
            b.block = Some(plainBB)
            let pRes = b.Bin(8, plain.args[0], ctx.ConstInt(i32, 1u64, false), "a")
            b.Emit(OP_RET, voidTy, [pRes], "")

            // helper(n) = host(n)
            let helper = mod.AddFunction("helper", i32ToI32)
            Rename(helper.args[0], "n")
            let helperBB = LLBlock(ctx)
            helperBB.Attach(helper, None)
            b.block = Some(helperBB)
            let hRes = b.Call(i32ToI32, host, [helper.args[0]], "a")
            b.Emit(OP_RET, voidTy, [hRes], "")

            // guest(n) = plain(helper(n))
            let guest = mod.AddFunction("guest", i32ToI32)
            Rename(guest.args[0], "n")
            let guestBB = LLBlock(ctx)
            guestBB.Attach(guest, None)
            b.block = Some(guestBB)
            let g1 = b.Call(i32ToI32, helper, [guest.args[0]], "a")
            let g2 = b.Call(i32ToI32, plain, [g1], "b")
            b.Emit(OP_RET, voidTy, [g2], "")

            // apply(cb, n) = cb(n) (indirect call)
            let applyFn = mod.AddFunction("apply", applyTy)
            Rename(applyFn.args[0], "cb")
            Rename(applyFn.args[1], "n")
            let applyBB = LLBlock(ctx)
            applyBB.Attach(applyFn, None)
            b.block = Some(applyBB)
            let aRes = b.Call(i32ToI32, applyFn.args[0], [applyFn.args[1]], "r")
            b.Emit(OP_RET, voidTy, [aRes], "")

            // cross(n) = ext_helper(n)
            let cross = mod.AddFunction("cross", i32ToI32)
            Rename(cross.args[0], "n")
            let crossBB = LLBlock(ctx)
            crossBB.Attach(cross, None)
            b.block = Some(crossBB)
            let cRes = b.Call(i32ToI32, extHelper, [cross.args[0]], "a")
            b.Emit(OP_RET, voidTy, [cRes], "")

            let updated = ThreadJspiOwner(mod, [guest, applyFn, cross, plain], [host], [fiber], [legacy])
            @Assert(updated.size, 4)
            @Expect(updated[0].name, "guest.jspi")
            @Expect(updated[1].name, "apply.jspi")
            @Expect(updated[2].name, "cross.jspi")
            @Expect(updated[3].name, "plain")

            let ir = LLPrinter.Print(mod)
            @Expect(ir.contains("cj.wasm.stack_switching"), true)
            @Expect(ir.contains("define i32 @guest.jspi(i32 %n, ptr %jspi.owner)"), true)
            @Expect(ir.contains("call i32 @helper.jspi(i32 %n, ptr %jspi.owner)"), true)
            @Expect(ir.contains("call i32 @plain(i32 %a)"), true)
            @Expect(ir.contains("call i32 @exact_host.jspi.fiber(i32 %n, ptr %jspi.owner)"), true)
            @Expect(ir.contains("call ptr @__cjw_jspi_lookup_owned(ptr %cb)"), true)
            @Expect(ir.contains("call ptr @__cjw_jspi_lookup_owned(ptr @ext_helper)"), true)
            @Expect(ir.contains("define linkonce_odr ptr @__cjw_jspi_lookup_owned(ptr %fp)"), true)
            @Expect(ir.contains("define weak i32 @ext_helper.jspi"), false)
            @Expect(ir.contains("@__cjw_jspi_map_head = linkonce_odr global ptr null"), true)
            @Expect(ir.contains("@.cj.wasm.jspi.pairs = internal constant"), true)
            @Expect(ir.contains("@llvm.global_ctors = appending global"), true)
            @Expect(ir.contains("@.cj.wasm.jspi.register_map"), true)
            @Expect(ir.contains("define i32 @plain.jspi"), false)
        } finally {
            ctx.Dispose()
        }
    }

    @TestCase
    func threadsDirectAndIndirectInvokesWithPhiUpdates(): Unit {
        let ctx = LLContext()
        try {
            let mod = LLModule(ctx, "jspi_invoke.cj")
            let i32 = ctx.Int(32)
            let ptr = ctx.Ptr(0)
            let voidTy = ctx.Void()
            let i32ToI32 = ctx.FuncOf(i32, [i32], false)
            let pers = mod.AddFunction("cjw_personality", ctx.FuncOf(i32, Array<LLType>(), true))
            let extFn = mod.AddFunction("ext_may_throw", i32ToI32)

            let caller = mod.AddFunction("invoke_caller", ctx.FuncOf(i32, [ptr, i32], false))
            caller.SetPersonality(Some(pers))
            Rename(caller.args[0], "cb")
            Rename(caller.args[1], "x")

            let entryBB = LLBlock(ctx); entryBB.name = "entry"; entryBB.Attach(caller, None)
            let midBB = LLBlock(ctx); midBB.name = "mid"; midBB.Attach(caller, None)
            let doneBB = LLBlock(ctx); doneBB.name = "done"; doneBB.Attach(caller, None)
            let lpadBB = LLBlock(ctx); lpadBB.name = "lpad"; lpadBB.Attach(caller, None)

            let b = LLBuilder(ctx)
            b.block = Some(entryBB)
            let v1 = b.Invoke(i32ToI32, extFn, [caller.args[1]], midBB, lpadBB, "v1")

            b.block = Some(midBB)
            let v2 = b.Invoke(i32ToI32, caller.args[0], [v1], doneBB, lpadBB, "v2")

            b.block = Some(doneBB)
            let phiDone = b.Emit(OP_PHI, i32, Array<LLValue>(), "res")
            phiDone.AddOp(v2)
            phiDone.phiBlocks.add(midBB)
            b.Emit(OP_RET, voidTy, [phiDone], "")

            b.block = Some(lpadBB)
            let phiUnw = b.Emit(OP_PHI, i32, Array<LLValue>(), "tag")
            phiUnw.AddOp(ctx.ConstInt(i32, 1u64, false))
            phiUnw.phiBlocks.add(entryBB)
            phiUnw.AddOp(ctx.ConstInt(i32, 2u64, false))
            phiUnw.phiBlocks.add(midBB)
            let lpTy = ctx.StructOf([ptr, i32], false)
            let lp = b.Emit(OP_LANDINGPAD, lpTy, Array<LLValue>(), "lp")
            lp.cleanup = true
            b.Emit(OP_RET, voidTy, [phiUnw], "")

            let updated = ThreadJspiOwner(mod, [caller], Array<LLGlobal>(), Array<LLGlobal>(), Array<LLGlobal>())
            @Expect(updated[0].name, "invoke_caller.jspi")
            let ir = LLPrinter.Print(mod)
            @Expect(ir.contains("call ptr @__cjw_jspi_lookup_owned(ptr @ext_may_throw)"), true)
            @Expect(ir.contains("define weak i32 @ext_may_throw.jspi"), false)
            @Expect(ir.contains("call ptr @__cjw_jspi_lookup_owned(ptr %cb)"), true)
            @Expect(ir.contains("jspi.ind.owned"), true)
            @Expect(ir.contains("jspi.ind.orig"), true)
            @Expect(ir.contains("jspi.ind.merge"), true)
            @Expect(ir.contains("personality ptr @cjw_personality"), true)
        } finally {
            ctx.Dispose()
        }
    }
}
