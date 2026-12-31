package cjcj::wasmemit

import cjcj::chir.*
import cjcj::utils.OverflowStrategy

extend ChirWasmEmitter {
    func emitNumericCast(f: WasmFuncBuilder, body: ChirBodyReader, eid: ExprId, dstTy: ChirTypeId, emitVal: (ValId) -> Unit): Unit {
        let srcId = body.Operand(eid, 0u32)
        let srcTy = body.ReadValue(srcId).typeId
        let sw = wasmValType(srcTy)
        let dw = wasmValType(dstTy)
        let sSigned = isSignedInt(srcTy)
        let dSigned = isSignedInt(dstTy)
        let sBits = intBitWidth(srcTy)
        let dBits = intBitWidth(dstTy)
        let strat = if (hasNeverOverflowAnnotation(body, eid)) {
            OverflowStrategy.WRAPPING
        } else {
            overflowStrategyOf(body, eid)
        }

        if (sBits > 0 && typeKind(dstTy) == TypeKind.TYPE_RUNE) {
            // Compare before narrowing. Unsigned comparisons also reject sign-extended negatives.
            let scalar = f.addLocal(WASM_I64)
            emitVal(srcId)
            if (sw == WASM_I32) { f.op(if (sSigned) { 0xACu8 } else { 0xADu8 }) }
            f.localSet(scalar)
            f.localGet(scalar); f.i64Const(0x10FFFF); f.op(0x56u8) // i64.gt_u
            f.localGet(scalar); f.i64Const(0xD800); f.op(0x5Au8) // i64.ge_u
            f.localGet(scalar); f.i64Const(0xDFFF); f.op(0x58u8) // i64.le_u
            f.op(0x71u8); f.op(0x72u8) // above maximum or in the surrogate range
            f.ifOp(); f.call(rt.fnPanicOverflow); f.end()
            f.localGet(scalar); f.op(0xA7u8) // i32.wrap_i64
            return
        }

        // Integer -> Integer conversion with overflow strategy & small-int narrowing
        if (sBits > 0 && dBits > 0) {
            let checkOverflow = strat == OverflowStrategy.THROWING || strat == OverflowStrategy.CHECKED ||
                strat == OverflowStrategy.SATURATING
            if (!checkOverflow) {
                emitVal(srcId)
                if (sw == WASM_I32 && dw == WASM_I64) { f.op(if (sSigned) { 0xACu8 } else { 0xADu8 }) }
                else if (sw == WASM_I64 && dw == WASM_I32) { f.op(0xA7u8) }
                if (dw == WASM_I32) { emitNarrowInt32(f, dstTy) }
                return
            }
            let (dMin, dMax) = intBoundsI64(dstTy)
            let lSrc64 = f.addLocal(WASM_I64)
            emitVal(srcId)
            if (sw == WASM_I32) { f.op(if (sSigned) { 0xACu8 } else { 0xADu8 }) }
            f.localSet(lSrc64)

            if (sSigned && dSigned) {
                if (dBits < 64) {
                    f.localGet(lSrc64); f.i64Const(dMin); f.op(0x53u8) // lt_s
                    f.ifOp()
                    if (strat == OverflowStrategy.SATURATING) { f.i64Const(dMin); f.localSet(lSrc64) }
                    else { f.call(rt.fnPanicOverflow) }
                    f.end()
                    f.localGet(lSrc64); f.i64Const(dMax); f.op(0x55u8) // gt_s
                    f.ifOp()
                    if (strat == OverflowStrategy.SATURATING) { f.i64Const(dMax); f.localSet(lSrc64) }
                    else { f.call(rt.fnPanicOverflow) }
                    f.end()
                }
            } else if (sSigned && !dSigned) {
                f.localGet(lSrc64); f.i64Const(0); f.op(0x53u8) // lt_s
                f.ifOp()
                if (strat == OverflowStrategy.SATURATING) { f.i64Const(0); f.localSet(lSrc64) }
                else { f.call(rt.fnPanicOverflow) }
                f.end()
                if (dBits < 64) {
                    f.localGet(lSrc64); f.i64Const(dMax); f.op(0x56u8) // gt_u
                    f.ifOp()
                    if (strat == OverflowStrategy.SATURATING) { f.i64Const(dMax); f.localSet(lSrc64) }
                    else { f.call(rt.fnPanicOverflow) }
                    f.end()
                }
            } else if (!sSigned && !dSigned) {
                if (dBits < 64) {
                    f.localGet(lSrc64); f.i64Const(dMax); f.op(0x56u8) // gt_u
                    f.ifOp()
                    if (strat == OverflowStrategy.SATURATING) { f.i64Const(dMax); f.localSet(lSrc64) }
                    else { f.call(rt.fnPanicOverflow) }
                    f.end()
                }
            } else {
                // Unsigned -> Signed: check src64 >u dMax (works even for UInt64 -> Int64!)
                f.localGet(lSrc64); f.i64Const(dMax); f.op(0x56u8) // gt_u
                f.ifOp()
                if (strat == OverflowStrategy.SATURATING) { f.i64Const(dMax); f.localSet(lSrc64) }
                else { f.call(rt.fnPanicOverflow) }
                f.end()
            }

            f.localGet(lSrc64)
            if (dw == WASM_I32) {
                f.op(0xA7u8) // i32.wrap_i64
                emitNarrowInt32(f, dstTy)
            }
            return
        }

        // Float -> Integer conversion with range/NaN checks and small-int narrowing
        if (isFloat(srcTy) && dBits > 0) {
            let lF = f.addLocal(WASM_F64)
            emitVal(srcId)
            if (sw == WASM_F32) { f.op(0xBBu8) } // f64.promote_f32
            f.localSet(lF)
            if (strat == OverflowStrategy.WRAPPING) {
                // Scaling by a power of two is exact for every magnitude with integer bits.
                // Remove multiples of 2^64 before converting, then restore the sign in i64.
                let modulus = 18446744073709551616.0
                let mag = f.addLocal(WASM_I64)
                f.localGet(lF); f.op(0x99u8) // abs
                f.localGet(lF); f.op(0x99u8)
                f.f64Const(modulus); f.op(0xA3u8); f.op(0x9Du8) // trunc(abs(x) / modulus)
                f.f64Const(modulus); f.op(0xA2u8); f.op(0xA1u8)
                // NaN and Inf - Inf both become zero via i64.trunc_sat_f64_u.
                f.op(0xFCu8); f.op(0x07u8); f.localSet(mag)
                f.i64Const(0); f.localGet(mag); f.op(0x7Du8); f.localGet(mag)
                f.localGet(lF); f.f64Const(0.0); f.op(0x63u8); f.select()
                if (dw == WASM_I32) { f.op(0xA7u8); emitNarrowInt32(f, dstTy) }
                return
            }
            let (dMin, dMax) = intBoundsI64(dstTy)
            let isThrow = strat == OverflowStrategy.THROWING || strat == OverflowStrategy.CHECKED
            // NaN check
            f.localGet(lF); f.localGet(lF); f.op(0x62u8) // f64.ne
            f.ifOp(bt: dw)
            if (isThrow) {
                f.call(rt.fnPanicOverflow)
                f.unreachable()
            } else {
                emitDefaultConst(f, dw)
            }
            f.elseOp()
            // Truncate toward zero for exact range checks
            f.localGet(lF); f.op(0x9Du8); f.localSet(lF) // f64.trunc
            let minF = if (dBits == 64 && dSigned) { -9223372036854775808.0 } else { Float64(dMin) }
            let upperExclF = if (dBits == 64 && dSigned) {
                9223372036854775808.0
            } else if (dBits == 64 && !dSigned) {
                18446744073709551616.0
            } else {
                Float64(dMax) + 1.0
            }
            f.localGet(lF); f.f64Const(minF); f.op(0x63u8) // lt
            f.ifOp(bt: dw)
            if (isThrow) {
                f.call(rt.fnPanicOverflow); f.unreachable()
            } else if (dw == WASM_I64) {
                f.i64Const(dMin)
            } else {
                f.i32Const(Int32(dMin))
            }
            f.elseOp()
            f.localGet(lF); f.f64Const(upperExclF); f.op(0x66u8) // ge
            f.ifOp(bt: dw)
            if (isThrow) {
                f.call(rt.fnPanicOverflow); f.unreachable()
            } else if (dw == WASM_I64) {
                f.i64Const(dMax)
            } else {
                f.i32Const(i32Bits(dMax))
            }
            f.elseOp()
            f.localGet(lF)
            if (dw == WASM_I64) {
                f.op(if (dSigned) { 0xB0u8 } else { 0xB1u8 })
            } else {
                f.op(if (dSigned) { 0xAAu8 } else { 0xABu8 })
                emitNarrowInt32(f, dstTy)
            }
            f.end()
            f.end()
            f.end()
            return
        }

        emitVal(srcId)
        if (typeKind(dstTy) == TypeKind.TYPE_FLOAT16) {
            // Avoid double rounding a binary64 input through binary32.
            if (sw == WASM_F32) { f.op(0xBBu8) }
            else if (sw == WASM_I32) { f.op(if (sSigned) { 0xB7u8 } else { 0xB8u8 }) }
            else if (sw == WASM_I64) { f.op(if (sSigned) { 0xB9u8 } else { 0xBAu8 }) }
            roundFloat16(f)
            return
        }
        if (sw == dw) {
            if (dw == WASM_I32 && dBits > 0) { emitNarrowInt32(f, dstTy) }
            return
        }
        if (sw == WASM_I32 && dw == WASM_I64) { f.op(if (sSigned) { 0xACu8 } else { 0xADu8 }) }
        else if (sw == WASM_I64 && dw == WASM_I32) {
            f.op(0xA7u8)
            if (dBits > 0) { emitNarrowInt32(f, dstTy) }
        }
        else if (sw == WASM_I32 && dw == WASM_F32) { f.op(if (sSigned) { 0xB2u8 } else { 0xB3u8 }) }
        else if (sw == WASM_I64 && dw == WASM_F32) { f.op(if (sSigned) { 0xB4u8 } else { 0xB5u8 }) }
        else if (sw == WASM_F64 && dw == WASM_F32) { f.op(0xB6u8) }
        else if (sw == WASM_I32 && dw == WASM_F64) { f.op(if (sSigned) { 0xB7u8 } else { 0xB8u8 }) }
        else if (sw == WASM_I64 && dw == WASM_F64) { f.op(if (sSigned) { 0xB9u8 } else { 0xBAu8 }) }
        else if (sw == WASM_F32 && dw == WASM_F64) { f.op(0xBBu8) }
        else if (sw == WASM_F32 && dw == WASM_I32) { f.op(if (dSigned) { 0xA8u8 } else { 0xA9u8 }) }
        else if (sw == WASM_F64 && dw == WASM_I32) { f.op(if (dSigned) { 0xAAu8 } else { 0xABu8 }) }
        else if (sw == WASM_F32 && dw == WASM_I64) { f.op(if (dSigned) { 0xAEu8 } else { 0xAFu8 }) }
        else if (sw == WASM_F64 && dw == WASM_I64) { f.op(if (dSigned) { 0xB0u8 } else { 0xB1u8 }) }
    }
}
