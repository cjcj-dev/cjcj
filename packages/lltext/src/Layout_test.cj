package cjcj::lltext

import std.unittest.*
import std.unittest.testmacro.*

@Test
class TargetLayoutTest {
    @TestCase
    func wasm32StringAndPackedRecordsDistinguishPreferredAlignment(): Unit {
        let ctx = LLContext()
        try {
            let wasm = LLLayout("e-m:e-p:32:32-p10:8:8-p20:8:8-i64:64-n32:64-S128-ni:1:10:20")
            let string = ctx.StructOf([ctx.Ptr(1), ctx.Int(32), ctx.Int(32)], false)
            @Expect(wasm.Align(string), 4u64)
            @Expect(wasm.PrefAlign(string), 8u64)
            @Expect(wasm.AllocSize(string), 12u64)
            @Expect(wasm.StructLayout(string)[0][2], 8u64)
            @Expect(wasm.PtrSize(10), 1u64)
            let packed = ctx.StructOf([ctx.Int(8), ctx.Ptr(1)], true)
            @Expect(wasm.Align(packed), 1u64)
            @Expect(wasm.PrefAlign(packed), 8u64)
            @Expect(wasm.AllocSize(packed), 5u64)
        } finally { ctx.Dispose() }
    }

    @TestCase
    func overridesKeepStorageSeparateFromAllocation(): Unit {
        let ctx = LLContext()
        try {
            let layout = LLLayout("e-p:32:32:64-a:64:128-f64:32:64-i8:8:32")
            let record = ctx.StructOf([ctx.Ptr(0), ctx.Int(32), ctx.Int(32)], false)
            @Expect(layout.PrefAlign(ctx.Ptr(0)), 8u64)
            @Expect(layout.Align(record), 8u64)
            @Expect(layout.PrefAlign(record), 16u64)
            @Expect(layout.StoreSize(record), 12u64)
            @Expect(layout.AllocSize(record), 16u64)
            @Expect(layout.Align(ctx.Simple(TK_DOUBLE, "double")), 4u64)
            @Expect(layout.PrefAlign(ctx.ArrayOf(ctx.Int(8), 3)), 4u64)
            @Expect(LLLayout("").PrefAlign(ctx.Int(64)), 8u64)
        } finally { ctx.Dispose() }
    }

    @TestCase
    func arm32AggregateAndVectorOverrides(): Unit {
        let ctx = LLContext()
        try {
            let arm = LLLayout("e-m:e-p:32:32-Fi8-i64:64-v128:64:128-a:0:32-n32-S64")
            let string = ctx.StructOf([ctx.Ptr(1), ctx.Int(32), ctx.Int(32)], false)
            @Expect(arm.PrefAlign(string), 4u64)
            let vec = ctx.VectorOf(ctx.Int(32), 4)
            let record = ctx.StructOf([ctx.Int(8), vec, ctx.Int(8)], false)
            @Expect(arm.Align(vec), 8u64)
            @Expect(arm.PrefAlign(vec), 16u64)
            @Expect(arm.StructLayout(record)[0][1], 8u64)
            @Expect(arm.AllocSize(record), 32u64)
        } finally { ctx.Dispose() }
    }
}
