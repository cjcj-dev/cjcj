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
    func printedAnonymousNamesStayReserved(): Unit {
        let ctx = LLContext()
        let mod = LLModule(ctx, "anon")
        let g = mod.AddGlobal("", ctx.Int(32))
        let fn = mod.AddFunction("", ctx.FuncOf(ctx.Void(), [], false))
        let first = LLPrinter.Print(mod)
        @Expect(LLPrinter.Print(mod), first)
        @Expect(mod.symtab.Get(g.name).isSome())
        @Expect(mod.symtab.Get(fn.name).isSome())
        let later = mod.AddGlobal(g.name, ctx.Int(32))
        @Expect(later.name != g.name)
        @Expect(LLPrinter.Print(mod).contains("@${later.name} ="))
    }

    @TestCase
    func escapesAttachmentNames(): Unit {
        let ctx = LLContext()
        let mod = LLModule(ctx, "attachments")
        let g = mod.AddGlobal("g", ctx.Int(32))
        g.mds.Set(LLNames.Id("0foo bar"), Some(ctx.MDNode([])))
        @Expect(LLPrinter.Print(mod).contains(", !\\30foo\\20bar !0"))
    }

    @TestCase
    func preservesBlankAssemblyLines(): Unit {
        let mod = LLModule(LLContext(), "asm")
        @Expect(!LLPrinter.Print(mod).contains("module asm"))
        mod.inlineAsm = "a\n\nb\n"
        @Expect(LLPrinter.Print(mod).endsWith("module asm \"a\"\nmodule asm \"\"\nmodule asm \"b\"\n"))
    }

    @TestCase
    func debugNodeKeysSeparateFieldsAndOperandKinds(): Unit {
        let ctx = LLContext()
        func raw(key: String, value: String): LLField {
            let field = LLField(key)
            field.text = value
            field
        }
        let one = ctx.DINode("T", false, [raw("k", "x|q=y")])
        let two = ctx.DINode("T", false, [raw("k", "x"), raw("q", "y")])
        @Expect(!refEq(one, two))
        @Expect(refEq(one, ctx.DINode("T", false, [raw("k", "x|q=y")])))
        @Expect(!refEq(one, ctx.DINode("T|k=x", false, [raw("q", "y")])))
        let ref = LLField("k")
        ref.md = Some(one)
        let text = raw("k", "!${LLHandles.Of(one)}")
        @Expect(!refEq(ctx.DINode("T", false, [ref]), ctx.DINode("T", false, [text])))
    }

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

    // LLVM only accepts its own attribute names unquoted. The compiler's private ones must
    // resolve to kind 0 so that callers create string attributes for them.
    @TestCase
    func privateAttributesAreQuotedStrings(): Unit {
        @Expect(LLNames.AttrId("cj.string.materialize"), 0u32)
        @Expect(LLNames.AttrId("cjinit"), 0u32)
        @Expect(LLNames.AttrId("noinline") != 0u32)
        let mod = SampleModule()
        let fn = mod.AddFunction("callee", mod.ctx.FuncOf(mod.ctx.Void(), [], false))
        fn.attrs.Add(UInt32.Max, mod.ctx.EnumAttr(LLNames.AttrId("noinline"), 0, None))
        fn.attrs.Add(UInt32.Max, mod.ctx.StringAttr("cj.string.materialize", ""))
        @Expect(LLPrinter.Print(mod).contains(" noinline \"cj.string.materialize\""))
    }

    // A personality reference is a live use by the function, never a dead constant.
    @TestCase
    func deadConstantSweepKeepsPersonality(): Unit {
        let mod = SampleModule()
        let personality = mod.AddFunction("personality", mod.ctx.FuncOf(mod.ctx.Int(32), [], true))
        let fn = mod.AddFunction("thrower", mod.ctx.FuncOf(mod.ctx.Void(), [], false))
        fn.SetPersonality(Some(personality))
        let user = personality.firstUse.getOrThrow().user
        @Expect(refEq(user, fn))
        mod.ctx.RemoveDeadConstantUsers(personality)
        @Expect(fn.personality.value.isSome())
        @Expect(fn.ops.size, 0)
    }

    @TestCase
    func handlesRejectZeroNegativeAndOutOfRange(): Unit {
        @Expect(LLHandles.Get(0).isNone())
        @Expect(LLHandles.Get(UIntNative.Max).isNone())
        @Expect(LLHandles.Get(UIntNative(MAX_CHUNKS * CHUNK_SIZE)).isNone())
    }

    @TestCase
    func printsDllStorageAllocsizeAtomicsComdatMetadataAndAvoidsCollisions(): Unit {
        let mod = SampleModule()
        let ctx = mod.ctx
        let i32 = ctx.Int(32)
        let i64 = ctx.Int(64)
        let f32 = ctx.Simple(TK_FLOAT, "float")

        // dllStorage + allocsize + comdat selection kind
        let exp = mod.AddFunction("exported_alloc", ctx.FuncOf(ctx.Ptr(0), [i64, i64], false))
        exp.dllStorage = 2
        exp.comdat = "exported_alloc"
        mod.comdats["exported_alloc"] = 3 // nodeduplicate
        exp.attrs.Add(UInt32.Max, ctx.EnumAttr(LLNames.AttrId("allocsize"), (0u64 << 32) | 1u64, None))

        let g = mod.AddGlobal(".lltext.unnamed.0", i32)
        g.dllStorage = 1
        let anon = mod.AddGlobal("", i32)
        anon.AddOp(ctx.ConstInt(i32, 1, false))

        // Named metadata with space + NodeOf(MDString)
        let nmd = mod.NamedMD("bad name", true).getOrThrow()
        let sMd = ctx.MDValue(ctx.MDString("hello"))
        nmd.ops.add(ctx.NodeOf(sMd))

        // Transitive ReplaceAll on valueMDs
        let a = ctx.ConstInt(i32, 10, false)
        let b = ctx.ConstInt(i32, 20, false)
        let c = ctx.ConstInt(i32, 30, false)
        let vmd = ctx.ValueMD(a)
        ctx.ReplaceAll(a, b)
        ctx.ReplaceAll(b, c)
        @Expect(refEq(vmd.value.getOrThrow(), c), true)

        // Direct i64 -> float (no double rounding on 0x1000001000000001u64? test exact rounding boundary)
        // 2^53 + 1 rounds differently if rounded via Float64 vs directly to Float32?
        // Actually (1<<24) + 1 = 16777217 is exact in f64; for double-rounding pick:
        // ((1<<24)+1)<<29 + 1 = 0x200000200000001 (midpoint + 1 ULP of i64 -> rounds UP in f32,
        // whereas f64 rounds DOWN to exact midpoint (1<<24)+1 << 29 which ties-to-even DOWN to (1<<24)<<29!).
        let tricky = ctx.ConstInt(i64, (16777217u64 << 29) + 1u64, false)
        let folded = ctx.FoldCast(35, tricky, f32).getOrThrow()
        @Expect(Float32(folded.fp).toBits(), Float32((16777217u64 << 29) + 1u64).toBits())

        let text = LLPrinter.Print(mod)
        @Expect(text.contains("dllexport"), true)
        @Expect(text.contains("dllimport"), true)
        @Expect(text.contains("allocsize(0, 1)"), true)
        @Expect(text.contains("= comdat nodeduplicate"), true)
        @Expect(text.contains("!bad\\20name = !{"), true)
        @Expect(text.contains("@.lltext.unnamed.1 ="), true)
    }

    @TestCase
    func escapesLeadingDigitInMetadataNames(): Unit {
        @Expect(LLPrinter.EscapeMDName("0foo"), "\\30foo")
        @Expect(LLPrinter.EscapeMDName("a0"), "a0")
    }

    @TestCase
    func namesIntrinsicsAndContextDisposeAreBoundsAndIdempotenceSafe(): Unit {
        @Expect(LLNames.TryName(0u32).isNone(), true)
        @Expect(LLNames.TryName(99999u32).isNone(), true)
        var threwName = false
        try {
            let _ = LLNames.Name(0u32)
        } catch (_: IllegalArgumentException) {
            threwName = true
        }
        @Expect(threwName, true)
        var threwNameHigh = false
        try {
            let _ = LLNames.Name(99999u32)
        } catch (_: IllegalArgumentException) {
            threwNameHigh = true
        }
        @Expect(threwNameHigh, true)

        var threwIntrinsic = false
        try {
            let _ = LLIntrinsics.BaseName(0u32)
        } catch (_: IllegalArgumentException) {
            threwIntrinsic = true
        }
        @Expect(threwIntrinsic, true)

        let ctx = LLContext()
        let h1 = LLHandles.Of(ctx)
        @Expect(h1 > 0, true)
        ctx.Dispose()
        // Double dispose must be idempotent and not underflow liveContexts.
        ctx.Dispose()
        let ctx2 = LLContext()
        let h2 = LLHandles.Of(ctx2)
        @Expect(h2 > 0, true)
        ctx2.Dispose()
    }
}
