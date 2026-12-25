package cjcj::lltext

import std.unittest.*
import std.unittest.testmacro.*

// LLVMAdd in llvm-c/Core.h.
private const LLVM_ADD: Int32 = 8

private func NewBlock(fn: LLGlobal, name: String): LLBlock {
    let block = LLBlock(fn.mod.ctx)
    block.name = name
    block.Attach(fn, None)
    return block
}

// max(a, b) + 7 with a branch and a phi-free early return.
private func SampleModule(): LLModule {
    let ctx = LLContext()
    let mod = LLModule(ctx, "sample")
    mod.triple = "wasm32-unknown-unknown"
    mod.SetLayout("e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-i128:128-n32:64-S128-ni:1:10:20")
    let i32 = ctx.Int(32)
    let fn = mod.AddFunction("pick", ctx.FuncOf(i32, [i32, i32], false))
    fn.gc = "cangjie"
    let builder = LLBuilder(ctx)
    let entry = NewBlock(fn, "entry")
    let left = NewBlock(fn, "left")
    let right = NewBlock(fn, "right")
    builder.block = Some(entry)
    let cond = builder.Cmp(OP_ICMP, 38, fn.args[0], fn.args[1], "cond")
    builder.Emit(OP_CONDBR, ctx.Void(), [cond, right, left], "")
    builder.block = Some(left)
    let sum = builder.Bin(LLVM_ADD, fn.args[0], ctx.ConstInt(i32, 7, false), "sum")
    builder.Emit(OP_RET, ctx.Void(), [sum], "")
    builder.block = Some(right)
    builder.Emit(OP_RET, ctx.Void(), [fn.args[1]], "")
    return mod
}

@Test
class LLPrinterTest {
    @TestCase
    func printsTargetAndGc(): Unit {
        let text = LLPrinter.Print(SampleModule())
        @Expect(text.contains("target triple = \"wasm32-unknown-unknown\""))
        @Expect(text.contains("target datalayout = \"e-m:e-p:32:32"))
        @Expect(text.contains("gc \"cangjie\""))
    }

    @TestCase
    func printsBranchTargetsInSourceOrder(): Unit {
        let text = LLPrinter.Print(SampleModule())
        @Expect(text.contains("br i1 %cond, label %left, label %right"))
        @Expect(text.contains("%sum = add i32 %0, 7"))
    }
}
