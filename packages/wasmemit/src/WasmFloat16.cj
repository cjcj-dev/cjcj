package cjcj::wasmemit

// Scalar Wasm has no binary16 value type. Keep half values in f32 locals,
// packing them for memory and rounding conversions directly from f64.
internal func emitPackFloat16(mod: WasmModuleBuilder): UInt32 {
    let (idx, f) = mod.addFunc([WASM_F64], [WASM_I32])
    let x = 0u32
    let magnitude = f.addLocal(WASM_F64)
    let exponent = f.addLocal(WASM_I64)

    f.localGet(x); f.localGet(x); f.op(0x62u8) // NaN
    f.ifOp(); f.i32Const(0x7e00); f.returnOp(); f.end()

    // Preserve the sign, including negative zero.
    f.localGet(x); f.op(0xBDu8); f.i64Const(48); f.op(0x88u8)
    f.op(0xA7u8); f.i32Const(0x8000); f.op(0x71u8)
    f.localGet(x); f.op(0x99u8); f.localTee(magnitude) // f64.abs
    f.f64Const(65520.0); f.op(0x66u8) // halfway between 65504 and 65536
    f.ifOp(bt: WASM_I32)
    f.i32Const(0x7c00)
    f.elseOp()
    // e = max(floor(log2(abs(x))), -14) + 14. Subnormals use the
    // minimum normal spacing. Scaling by a power of two is exact.
    f.localGet(magnitude); f.f64Const(0.00006103515625); f.op(0xA5u8) // max(x, 2^-14)
    f.op(0xBDu8); f.i64Const(52); f.op(0x88u8) // extract binary64 exponent
    f.i64Const(1023 - 14); f.op(0x7Du8); f.localSet(exponent)
    // The rounded significand includes the hidden bit. Adding it to
    // e << 10 also handles a carry into the next exponent.
    f.localGet(magnitude)
    f.localGet(exponent); f.i64Const(1023 - 24); f.op(0x7Cu8)
    f.i64Const(52); f.op(0x86u8); f.op(0xBFu8) // spacing = 2^(e-24)
    f.op(0xA3u8); f.op(0x9Eu8); f.op(0xABu8) // div, nearest-even, trunc_u
    f.localGet(exponent); f.op(0xA7u8); f.i32Const(10); f.op(0x74u8)
    f.op(0x6Au8)
    f.end()
    f.op(0x72u8) // include sign
    return idx
}

internal func emitUnpackFloat16(mod: WasmModuleBuilder): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I32], [WASM_F32])
    let bits = 0u32
    let magnitude = f.addLocal(WASM_I32)
    f.localGet(bits); f.i32Const(0x7fff); f.op(0x71u8); f.localSet(magnitude)
    f.localGet(magnitude); f.i32Const(0x7c00); f.op(0x4Fu8) // infinity or NaN
    f.ifOp(bt: WASM_I32)
    f.localGet(magnitude); f.i32Const(13); f.op(0x74u8)
    f.i32Const(0x7f800000); f.op(0x72u8)
    f.elseOp()
    // Align the mantissa, then adjust the exponent bias from 15 to 127.
    // This also scales subnormals exactly without a normalization loop.
    f.localGet(magnitude); f.i32Const(13); f.op(0x74u8); f.op(0xBEu8)
    f.f32Const(Float32.fromBits(0x77800000u32)); f.op(0x94u8) // * 2^112
    f.op(0xBCu8)
    f.end()
    f.localGet(bits); f.i32Const(0x8000); f.op(0x71u8)
    f.i32Const(16); f.op(0x74u8); f.op(0x72u8); f.op(0xBEu8)
    return idx
}
