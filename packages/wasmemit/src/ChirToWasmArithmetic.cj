package cjcj::wasmemit

import cjcj::chir.*
import cjcj::utils.OverflowStrategy

extend ChirWasmEmitter {
    func emitNarrowInt32(f: WasmFuncBuilder, ty: ChirTypeId): Unit {
        match (typeKind(ty)) {
            case TypeKind.TYPE_INT8 =>
                f.i32Const(24); f.op(0x74u8) // i32.shl 24
                f.i32Const(24); f.op(0x75u8) // i32.shr_s 24
            case TypeKind.TYPE_UINT8 =>
                f.i32Const(0xFF); f.op(0x71u8) // i32.and 0xFF
            case TypeKind.TYPE_INT16 =>
                f.i32Const(16); f.op(0x74u8) // i32.shl 16
                f.i32Const(16); f.op(0x75u8) // i32.shr_s 16
            case TypeKind.TYPE_UINT16 =>
                f.i32Const(0xFFFF); f.op(0x71u8) // i32.and 0xFFFF
            case _ => ()
        }
    }

    // Finish an 8/16/32-bit integer result computed in i64 local `lWide`.
    private func emitFinishSmallInt(
        f: WasmFuncBuilder,
        ty: ChirTypeId,
        strat: OverflowStrategy,
        lWide: UInt32,
        minV: Int64,
        maxV: Int64,
        signed: Bool,
        isSubUnsigned: Bool
    ): Unit {
        if (strat == OverflowStrategy.THROWING) {
            if (signed) {
                f.localGet(lWide); f.i64Const(minV); f.op(0x53u8) // lt_s
                f.localGet(lWide); f.i64Const(maxV); f.op(0x55u8) // gt_s
                f.op(0x72u8) // i32.or
                f.ifOp(); f.call(rt.fnPanicOverflow); f.end()
            } else {
                // For unsigned: both > maxV and negative wraparound (2^64 - k) satisfy gt_u maxV!
                f.localGet(lWide); f.i64Const(maxV); f.op(0x56u8) // gt_u
                f.ifOp(); f.call(rt.fnPanicOverflow); f.end()
            }
            f.localGet(lWide); f.op(0xA7u8)
            emitNarrowInt32(f, ty)
        } else if (strat == OverflowStrategy.SATURATING) {
            if (signed) {
                f.localGet(lWide); f.i64Const(minV); f.op(0x53u8) // lt_s
                f.ifOp(bt: WASM_I32)
                f.i32Const(Int32(minV))
                f.elseOp()
                f.localGet(lWide); f.i64Const(maxV); f.op(0x55u8) // gt_s
                f.ifOp(bt: WASM_I32)
                f.i32Const(Int32(maxV))
                f.elseOp()
                f.localGet(lWide); f.op(0xA7u8)
                f.end()
                f.end()
            } else if (isSubUnsigned) {
                // Negative wraparound in u64 -> saturate to 0
                f.localGet(lWide); f.i64Const(maxV); f.op(0x56u8) // gt_u
                f.ifOp(bt: WASM_I32)
                f.i32Const(0)
                f.elseOp()
                f.localGet(lWide); f.op(0xA7u8)
                f.end()
            } else {
                f.localGet(lWide); f.i64Const(maxV); f.op(0x56u8) // gt_u
                f.ifOp(bt: WASM_I32)
                f.i32Const(i32Bits(maxV))
                f.elseOp()
                f.localGet(lWide); f.op(0xA7u8)
                f.end()
            }
        } else {
            f.localGet(lWide); f.op(0xA7u8)
            emitNarrowInt32(f, ty)
        }
    }

    // Consume two i64 operands, for both ordinary multiplication and integer powers.
    private func emitMultiply64(f: WasmFuncBuilder, signed: Bool, strat: OverflowStrategy): Unit {
        if (strat != OverflowStrategy.THROWING && strat != OverflowStrategy.SATURATING) {
            f.op(0x7Eu8)
            return
        }
        let lA = f.addLocal(WASM_I64)
        let lB = f.addLocal(WASM_I64)
        let lR = f.addLocal(WASM_I64)
        let lOv = f.addLocal(WASM_I32)
        f.localSet(lB); f.localSet(lA)
        f.localGet(lA); f.localGet(lB); f.op(0x7Eu8); f.localSet(lR)
        f.i32Const(0); f.localSet(lOv)
        if (signed) {
            // Overflow iff (a == -1 && b == INT64_MIN) || (a != 0 && a != -1 && r /_s a != b)
            f.localGet(lA); f.i64Const(-1); f.op(0x51u8)
            f.ifOp()
            f.localGet(lB); f.i64Const(Int64.Min); f.op(0x51u8)
            f.localSet(lOv)
            f.elseOp()
            f.localGet(lA); f.i64Const(0); f.op(0x52u8)
            f.ifOp()
            f.localGet(lR); f.localGet(lA); f.op(0x7Fu8) // i64.div_s (safe: a != 0 && a != -1)
            f.localGet(lB); f.op(0x52u8) // ne
            f.localSet(lOv)
            f.end()
            f.end()
            f.localGet(lOv)
            f.ifOp()
            if (strat == OverflowStrategy.SATURATING) {
                f.localGet(lA); f.localGet(lB); f.op(0x85u8)
                f.i64Const(0); f.op(0x53u8)
                f.ifOp(bt: WASM_I64)
                f.i64Const(Int64.Min)
                f.elseOp()
                f.i64Const(Int64.Max)
                f.end()
                f.localSet(lR)
            } else {
                f.call(rt.fnPanicOverflow)
            }
            f.end()
        } else {
            // Unsigned mul overflow iff a != 0 && (r /_u a) != b
            f.localGet(lA); f.i64Const(0); f.op(0x52u8)
            f.ifOp()
            f.localGet(lR); f.localGet(lA); f.op(0x80u8) // i64.div_u
            f.localGet(lB); f.op(0x52u8) // ne
            f.localSet(lOv)
            f.end()
            f.localGet(lOv)
            f.ifOp()
            if (strat == OverflowStrategy.SATURATING) {
                f.i64Const(-1); f.localSet(lR)
            } else {
                f.call(rt.fnPanicOverflow)
            }
            f.end()
        }
        f.localGet(lR)
    }

    private func emitIntegerPower(f: WasmFuncBuilder, ty: ChirTypeId, exponentTy: ChirTypeId,
        strat: OverflowStrategy): Unit {
        let wty = wasmValType(ty)
        let signed = isSignedInt(ty)
        let base = f.addLocal(wty)
        let exponent = f.addLocal(WASM_I64)
        let product = f.addLocal(wty)
        if (wasmValType(exponentTy) == WASM_I32) { f.op(0xADu8) }
        f.localSet(exponent); f.localSet(base)
        if (wty == WASM_I64) { f.i64Const(1) } else { f.i32Const(1) }
        f.localSet(product)
        let multiply = { left: UInt32 =>
            if (wty == WASM_I64) {
                f.localGet(left); f.localGet(base)
                emitMultiply64(f, signed, strat)
            } else {
                let (minV, maxV) = intBoundsI64(ty)
                let wide = f.addLocal(WASM_I64)
                let extendOp = if (signed) { 0xACu8 } else { 0xADu8 }
                f.localGet(left); f.op(extendOp); f.localGet(base); f.op(extendOp)
                f.op(0x7Eu8); f.localSet(wide)
                emitFinishSmallInt(f, ty, strat, wide, minV, maxV, signed, false)
            }
            f.localSet(left)
        }
        f.block(); f.loop()
        f.localGet(exponent); f.i64Const(1); f.op(0x83u8); f.op(0xA7u8)
        f.ifOp(); multiply(product); f.end()
        // Do not overflow on an unused square after the last set bit.
        f.localGet(exponent); f.i64Const(1); f.op(0x88u8); f.localTee(exponent)
        f.op(0x50u8); f.brIf(1u32)
        multiply(base)
        f.br(0u32); f.end(); f.end()
        f.localGet(product)
    }

    func emitNegation(f: WasmFuncBuilder, body: ChirBodyReader, eid: ExprId, emitVal: (ValId) -> Unit): Unit {
        let op0 = body.Operand(eid, 0u32)
        let ty = body.ReadValue(op0).typeId
        let wty = wasmValType(ty)
        let neverOverflow = hasNeverOverflowAnnotation(body, eid)
        let strat = if (neverOverflow) { OverflowStrategy.WRAPPING } else { overflowStrategyOf(body, eid) }
        if (wty == WASM_F64) {
            emitVal(op0); f.op(0x9Au8)
        } else if (wty == WASM_F32) {
            emitVal(op0); f.op(0x8Cu8)
        } else if (isUnsignedInt(ty) && strat == OverflowStrategy.SATURATING) {
            // Unsigned negation is 0 - x, whose saturated result is always zero.
            emitVal(op0); f.drop()
            emitDefaultConst(f, wty)
        } else if (wty == WASM_I64 && isUnsignedInt(ty) && strat == OverflowStrategy.THROWING) {
            emitVal(op0); f.i64Const(0); f.op(0x52u8) // i64.ne
            f.ifOp(); f.call(rt.fnPanicOverflow); f.end()
            f.i64Const(0)
        } else if (wty == WASM_I64) {
            if (neverOverflow) {
                f.i64Const(0); emitVal(op0); f.op(0x7Du8)
            } else {
                let lA = f.addLocal(WASM_I64)
                emitVal(op0); f.localSet(lA)
                if (isSignedInt(ty) && strat == OverflowStrategy.THROWING) {
                    f.localGet(lA); f.i64Const(Int64.Min); f.op(0x51u8)
                    f.ifOp(); f.call(rt.fnPanicOverflow); f.end()
                    f.i64Const(0); f.localGet(lA); f.op(0x7Du8)
                } else if (isSignedInt(ty) && strat == OverflowStrategy.SATURATING) {
                    f.localGet(lA); f.i64Const(Int64.Min); f.op(0x51u8)
                    f.ifOp(bt: WASM_I64)
                    f.i64Const(Int64.Max)
                    f.elseOp()
                    f.i64Const(0); f.localGet(lA); f.op(0x7Du8)
                    f.end()
                } else {
                    f.i64Const(0); f.localGet(lA); f.op(0x7Du8)
                }
            }
        } else {
            let (minV, maxV) = intBoundsI64(ty)
            let lWide = f.addLocal(WASM_I64)
            f.i64Const(0)
            emitVal(op0)
            f.op(if (isSignedInt(ty)) { 0xACu8 } else { 0xADu8 })
            f.op(0x7Du8)
            f.localSet(lWide)
            emitFinishSmallInt(f, ty, strat, lWide, minV, maxV, isSignedInt(ty), false)
        }
    }

    func emitBinaryOp(f: WasmFuncBuilder, body: ChirBodyReader, eid: ExprId, kind: ExprKind, emitVal: (ValId) -> Unit): Unit {
        let a = body.Operand(eid, 0u32)
        let b = body.Operand(eid, 1u32)
        let ty = body.ReadValue(a).typeId
        let bTy = body.ReadValue(b).typeId
        let wty = wasmValType(ty)
        let bWty = wasmValType(bTy)
        let signed = isSignedInt(ty)
        let neverOverflow = hasNeverOverflowAnnotation(body, eid)
        let strat = if (neverOverflow) { OverflowStrategy.WRAPPING } else { overflowStrategyOf(body, eid) }

        if (kind == ExprKind.EXP) {
            if (intBitWidth(ty) == 0 || !isUnsignedInt(bTy)) {
                errors.add("integer EXP requires an integer base and unsigned exponent")
                return
            }
            emitVal(a); emitVal(b)
            emitIntegerPower(f, ty, bTy, strat)
            return
        }

        // Shifts: validate shift count in b's width (0 <= b < bitWidth(a)), coerce b to wty, narrow small ints on LSHIFT
        if (kind == ExprKind.LSHIFT || kind == ExprKind.RSHIFT) {
            if (!neverOverflow) {
                let bits = intBitWidth(ty)
                let effBits: Int32 = if (bits > 0) { bits } else if (wty == WASM_I64) { 64 } else { 32 }
                let lA = f.addLocal(wty)
                let lB = f.addLocal(bWty)
                emitVal(a); f.localSet(lA)
                emitVal(b); f.localSet(lB)
                // Unsigned compare catches both negative counts and counts >= effBits
                if (bWty == WASM_I64) {
                    f.localGet(lB); f.i64Const(Int64(effBits)); f.op(0x5Au8) // i64.ge_u
                } else {
                    f.localGet(lB); f.i32Const(effBits); f.op(0x4Fu8) // i32.ge_u
                }
                f.ifOp(); f.call(rt.fnPanicOverflow); f.end()
                f.localGet(lA)
                f.localGet(lB)
            } else {
                emitVal(a)
                emitVal(b)
            }
            if (wty == WASM_I64 && bWty == WASM_I32) {
                f.op(0xADu8) // i64.extend_i32_u
            } else if (wty == WASM_I32 && bWty == WASM_I64) {
                f.op(0xA7u8) // i32.wrap_i64
            }
            if (wty == WASM_I64) {
                if (kind == ExprKind.LSHIFT) { f.op(0x86u8) }
                else { f.op(if (signed) { 0x87u8 } else { 0x88u8 }) }
            } else {
                if (kind == ExprKind.LSHIFT) {
                    f.op(0x74u8)
                    emitNarrowInt32(f, ty)
                } else {
                    f.op(if (signed) { 0x75u8 } else { 0x76u8 })
                }
            }
            return
        }

        if (wty == WASM_F64) {
            emitVal(a); emitVal(b)
            match (kind) {
                case ExprKind.ADD => f.op(0xA0u8)
                case ExprKind.SUB => f.op(0xA1u8)
                case ExprKind.MUL => f.op(0xA2u8)
                case ExprKind.DIV => f.op(0xA3u8)
                case ExprKind.EQUAL => f.op(0x61u8)
                case ExprKind.NOTEQUAL => f.op(0x62u8)
                case ExprKind.LT => f.op(0x63u8)
                case ExprKind.GT => f.op(0x64u8)
                case ExprKind.LE => f.op(0x65u8)
                case ExprKind.GE => f.op(0x66u8)
                case _ => errors.add("unsupported f64 binop: " + ExprKindName(kind))
            }
        } else if (wty == WASM_F32) {
            emitVal(a); emitVal(b)
            match (kind) {
                case ExprKind.ADD => f.op(0x92u8)
                case ExprKind.SUB => f.op(0x93u8)
                case ExprKind.MUL => f.op(0x94u8)
                case ExprKind.DIV => f.op(0x95u8)
                case ExprKind.EQUAL => f.op(0x5Bu8)
                case ExprKind.NOTEQUAL => f.op(0x5Cu8)
                case ExprKind.LT => f.op(0x5Du8)
                case ExprKind.GT => f.op(0x5Eu8)
                case ExprKind.LE => f.op(0x5Fu8)
                case ExprKind.GE => f.op(0x60u8)
                case _ => errors.add("unsupported f32 binop: " + ExprKindName(kind))
            }
        } else if (wty == WASM_I64) {
            let checkOverflow = strat == OverflowStrategy.THROWING || strat == OverflowStrategy.SATURATING
            match (kind) {
                case ExprKind.ADD =>
                    if (!checkOverflow) {
                        emitVal(a); emitVal(b); f.op(0x7Cu8)
                    } else {
                        let lA = f.addLocal(WASM_I64)
                        let lB = f.addLocal(WASM_I64)
                        let lR = f.addLocal(WASM_I64)
                        emitVal(a); f.localSet(lA)
                        emitVal(b); f.localSet(lB)
                        f.localGet(lA); f.localGet(lB); f.op(0x7Cu8); f.localSet(lR)
                        if (signed) {
                            // Overflow iff ((a ^ r) & (b ^ r)) < 0
                            f.localGet(lA); f.localGet(lR); f.op(0x85u8)
                            f.localGet(lB); f.localGet(lR); f.op(0x85u8)
                            f.op(0x83u8); f.i64Const(0); f.op(0x53u8)
                            f.ifOp()
                            if (strat == OverflowStrategy.SATURATING) {
                                f.localGet(lA); f.i64Const(0); f.op(0x53u8)
                                f.ifOp(bt: WASM_I64)
                                f.i64Const(Int64.Min)
                                f.elseOp()
                                f.i64Const(Int64.Max)
                                f.end()
                                f.localSet(lR)
                            } else {
                                f.call(rt.fnPanicOverflow)
                            }
                            f.end()
                        } else {
                            // Unsigned add overflow iff r <u a
                            f.localGet(lR); f.localGet(lA); f.op(0x54u8)
                            f.ifOp()
                            if (strat == OverflowStrategy.SATURATING) {
                                f.i64Const(-1); f.localSet(lR)
                            } else {
                                f.call(rt.fnPanicOverflow)
                            }
                            f.end()
                        }
                        f.localGet(lR)
                    }
                case ExprKind.SUB =>
                    if (!checkOverflow) {
                        emitVal(a); emitVal(b); f.op(0x7Du8)
                    } else {
                        let lA = f.addLocal(WASM_I64)
                        let lB = f.addLocal(WASM_I64)
                        let lR = f.addLocal(WASM_I64)
                        emitVal(a); f.localSet(lA)
                        emitVal(b); f.localSet(lB)
                        f.localGet(lA); f.localGet(lB); f.op(0x7Du8); f.localSet(lR)
                        if (signed) {
                            // Overflow iff ((a ^ b) & (a ^ r)) < 0
                            f.localGet(lA); f.localGet(lB); f.op(0x85u8)
                            f.localGet(lA); f.localGet(lR); f.op(0x85u8)
                            f.op(0x83u8); f.i64Const(0); f.op(0x53u8)
                            f.ifOp()
                            if (strat == OverflowStrategy.SATURATING) {
                                f.localGet(lA); f.i64Const(0); f.op(0x53u8)
                                f.ifOp(bt: WASM_I64)
                                f.i64Const(Int64.Min)
                                f.elseOp()
                                f.i64Const(Int64.Max)
                                f.end()
                                f.localSet(lR)
                            } else {
                                f.call(rt.fnPanicOverflow)
                            }
                            f.end()
                        } else {
                            // Unsigned sub overflow iff a <u b
                            f.localGet(lA); f.localGet(lB); f.op(0x54u8)
                            f.ifOp()
                            if (strat == OverflowStrategy.SATURATING) {
                                f.i64Const(0); f.localSet(lR)
                            } else {
                                f.call(rt.fnPanicOverflow)
                            }
                            f.end()
                        }
                        f.localGet(lR)
                    }
                case ExprKind.MUL =>
                    emitVal(a); emitVal(b)
                    emitMultiply64(f, signed, strat)
                case ExprKind.DIV =>
                    if (neverOverflow) {
                        emitVal(a); emitVal(b); f.op(if (signed) { 0x7Fu8 } else { 0x80u8 })
                    } else {
                        let lA = f.addLocal(WASM_I64)
                        let lB = f.addLocal(WASM_I64)
                        emitVal(a); f.localSet(lA)
                        emitVal(b); f.localSet(lB)
                        f.localGet(lB); f.op(0x50u8); f.ifOp(); f.call(rt.fnPanicDivByZero); f.end()
                        if (signed) {
                            f.localGet(lA); f.i64Const(Int64.Min); f.op(0x51u8)
                            f.localGet(lB); f.i64Const(-1); f.op(0x51u8)
                            f.op(0x71u8) // and
                            f.ifOp(bt: WASM_I64)
                            if (strat == OverflowStrategy.THROWING) {
                                f.call(rt.fnPanicOverflow); f.unreachable()
                            } else if (strat == OverflowStrategy.SATURATING) {
                                f.i64Const(Int64.Max)
                            } else {
                                f.i64Const(Int64.Min)
                            }
                            f.elseOp()
                            f.localGet(lA); f.localGet(lB); f.op(0x7Fu8)
                            f.end()
                        } else {
                            f.localGet(lA); f.localGet(lB); f.op(0x80u8)
                        }
                    }
                case ExprKind.MOD =>
                    if (neverOverflow) {
                        emitVal(a); emitVal(b); f.op(if (signed) { 0x81u8 } else { 0x82u8 })
                    } else {
                        let lA = f.addLocal(WASM_I64)
                        let lB = f.addLocal(WASM_I64)
                        emitVal(a); f.localSet(lA)
                        emitVal(b); f.localSet(lB)
                        f.localGet(lB); f.op(0x50u8); f.ifOp(); f.call(rt.fnPanicDivByZero); f.end()
                        if (signed) {
                            f.localGet(lA); f.i64Const(Int64.Min); f.op(0x51u8)
                            f.localGet(lB); f.i64Const(-1); f.op(0x51u8)
                            f.op(0x71u8)
                            f.ifOp(bt: WASM_I64)
                            f.i64Const(0)
                            f.elseOp()
                            f.localGet(lA); f.localGet(lB); f.op(0x81u8)
                            f.end()
                        } else {
                            f.localGet(lA); f.localGet(lB); f.op(0x82u8)
                        }
                    }
                case ExprKind.BITAND => emitVal(a); emitVal(b); f.op(0x83u8)
                case ExprKind.BITOR => emitVal(a); emitVal(b); f.op(0x84u8)
                case ExprKind.BITXOR => emitVal(a); emitVal(b); f.op(0x85u8)
                case ExprKind.EQUAL => emitVal(a); emitVal(b); f.op(0x51u8)
                case ExprKind.NOTEQUAL => emitVal(a); emitVal(b); f.op(0x52u8)
                case ExprKind.LT => emitVal(a); emitVal(b); f.op(if (signed) { 0x53u8 } else { 0x54u8 })
                case ExprKind.GT => emitVal(a); emitVal(b); f.op(if (signed) { 0x55u8 } else { 0x56u8 })
                case ExprKind.LE => emitVal(a); emitVal(b); f.op(if (signed) { 0x57u8 } else { 0x58u8 })
                case ExprKind.GE => emitVal(a); emitVal(b); f.op(if (signed) { 0x59u8 } else { 0x5Au8 })
                case _ => errors.add("unsupported i64 binop: " + ExprKindName(kind))
            }
        } else {
            let bits = intBitWidth(ty)
            let isSmallOrI32Int = bits > 0 && bits <= 32
            match (kind) {
                case ExprKind.ADD | ExprKind.SUB | ExprKind.MUL =>
                    if (isSmallOrI32Int) {
                        let (minV, maxV) = intBoundsI64(ty)
                        let lWide = f.addLocal(WASM_I64)
                        emitVal(a); f.op(if (signed) { 0xACu8 } else { 0xADu8 })
                        emitVal(b); f.op(if (signed) { 0xACu8 } else { 0xADu8 })
                        match (kind) {
                            case ExprKind.ADD => f.op(0x7Cu8)
                            case ExprKind.SUB => f.op(0x7Du8)
                            case _ => f.op(0x7Eu8)
                        }
                        f.localSet(lWide)
                        emitFinishSmallInt(f, ty, strat, lWide, minV, maxV, signed, !signed && kind == ExprKind.SUB)
                    } else {
                        emitVal(a); emitVal(b)
                        match (kind) {
                            case ExprKind.ADD => f.op(0x6Au8)
                            case ExprKind.SUB => f.op(0x6Bu8)
                            case _ => f.op(0x6Cu8)
                        }
                    }
                case ExprKind.DIV =>
                    if (neverOverflow) {
                        emitVal(a); emitVal(b); f.op(if (signed) { 0x6Du8 } else { 0x6Eu8 })
                    } else {
                        let lA = f.addLocal(WASM_I32)
                        let lB = f.addLocal(WASM_I32)
                        emitVal(a); f.localSet(lA)
                        emitVal(b); f.localSet(lB)
                        f.localGet(lB); f.op(0x45u8); f.ifOp(); f.call(rt.fnPanicDivByZero); f.end()
                        if (signed && isSmallOrI32Int) {
                            let (minV, maxV) = intBoundsI64(ty)
                            f.localGet(lA); f.i32Const(Int32(minV)); f.op(0x46u8)
                            f.localGet(lB); f.i32Const(-1); f.op(0x46u8)
                            f.op(0x71u8)
                            f.ifOp(bt: WASM_I32)
                            if (strat == OverflowStrategy.THROWING) {
                                f.call(rt.fnPanicOverflow); f.unreachable()
                            } else if (strat == OverflowStrategy.SATURATING) {
                                f.i32Const(Int32(maxV))
                            } else {
                                f.i32Const(Int32(minV))
                            }
                            f.elseOp()
                            f.localGet(lA); f.localGet(lB); f.op(0x6Du8)
                            f.end()
                        } else {
                            f.localGet(lA); f.localGet(lB); f.op(if (signed) { 0x6Du8 } else { 0x6Eu8 })
                        }
                    }
                case ExprKind.MOD =>
                    if (neverOverflow) {
                        emitVal(a); emitVal(b); f.op(if (signed) { 0x6Fu8 } else { 0x70u8 })
                    } else {
                        let lA = f.addLocal(WASM_I32)
                        let lB = f.addLocal(WASM_I32)
                        emitVal(a); f.localSet(lA)
                        emitVal(b); f.localSet(lB)
                        f.localGet(lB); f.op(0x45u8); f.ifOp(); f.call(rt.fnPanicDivByZero); f.end()
                        if (signed && isSmallOrI32Int) {
                            let (minV, _) = intBoundsI64(ty)
                            f.localGet(lA); f.i32Const(Int32(minV)); f.op(0x46u8)
                            f.localGet(lB); f.i32Const(-1); f.op(0x46u8)
                            f.op(0x71u8)
                            f.ifOp(bt: WASM_I32)
                            f.i32Const(0)
                            f.elseOp()
                            f.localGet(lA); f.localGet(lB); f.op(0x6Fu8)
                            f.end()
                        } else {
                            f.localGet(lA); f.localGet(lB); f.op(if (signed) { 0x6Fu8 } else { 0x70u8 })
                        }
                    }
                case ExprKind.BITAND | ExprKind.AND => emitVal(a); emitVal(b); f.op(0x71u8)
                case ExprKind.BITOR | ExprKind.OR => emitVal(a); emitVal(b); f.op(0x72u8)
                case ExprKind.BITXOR => emitVal(a); emitVal(b); f.op(0x73u8)
                case ExprKind.EQUAL => emitVal(a); emitVal(b); f.op(0x46u8)
                case ExprKind.NOTEQUAL => emitVal(a); emitVal(b); f.op(0x47u8)
                case ExprKind.LT => emitVal(a); emitVal(b); f.op(if (signed) { 0x48u8 } else { 0x49u8 })
                case ExprKind.GT => emitVal(a); emitVal(b); f.op(if (signed) { 0x4Au8 } else { 0x4Bu8 })
                case ExprKind.LE => emitVal(a); emitVal(b); f.op(if (signed) { 0x4Cu8 } else { 0x4Du8 })
                case ExprKind.GE => emitVal(a); emitVal(b); f.op(if (signed) { 0x4Eu8 } else { 0x4Fu8 })
                case _ => errors.add("unsupported i32 binop: " + ExprKindName(kind))
            }
        }
    }
}
