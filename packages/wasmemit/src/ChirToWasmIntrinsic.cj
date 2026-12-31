package cjcj::wasmemit

import cjcj::chir.*

extend ChirWasmEmitter {
    func emitIntrinsic(
        f: WasmFuncBuilder,
        body: ChirBodyReader,
        eid: ExprId,
        resId: ValId,
        resTy: ChirTypeId,
        emitVal: (ValId) -> Unit,
        setRes: () -> Unit
    ): Unit {
        let kind = ArenaIntrinsicKind(UInt16(body.WordAt(body.Payload(eid), 1u32)))
        match (kind) {
            case IntrinsicKind.PREINITIALIZE | IntrinsicKind.BEGIN_CATCH =>
                if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            case IntrinsicKind.ARRAY_SIZE =>
                emitVal(body.Operand(eid, 0u32))
                f.i32Load(offset: 0u32)
                f.op(0xADu8) // The raw array header stores an unsigned 32-bit length.
                setRes()
            case IntrinsicKind.ARRAY_GET =>
                let arrId = body.Operand(eid, 0u32)
                let idxId = body.Operand(eid, 1u32)
                let idxTy = body.ReadValue(idxId).typeId
                let elemSz = fieldStorageSize(resTy)
                if (!needsArrayBoundCheck(body, eid)) {
                    emitVal(arrId); f.i32Const(8); f.op(0x6Au8)
                    emitVal(idxId)
                    if (wasmValType(idxTy) == WASM_I64) { f.op(0xA7u8) }
                    f.i32Const(Int32(elemSz)); f.op(0x6Cu8); f.op(0x6Au8)
                    emitLoadScalar(f, resTy)
                    setRes()
                } else {
                    let lArr = f.addLocal(WASM_I32)
                    let lIdx = f.addLocal(WASM_I64)
                    emitVal(arrId); f.localSet(lArr)
                    emitVal(idxId)
                    if (wasmValType(idxTy) == WASM_I32) {
                        f.op(if (isSignedInt(idxTy)) { 0xACu8 } else { 0xADu8 })
                    }
                    f.localSet(lIdx)
                    f.localGet(lIdx)
                    f.localGet(lArr); f.i32Load(offset: 0u32); f.op(0xADu8) // i64.extend_i32_u
                    f.op(0x5Au8) // i64.ge_u
                    f.ifOp(); f.call(rt.fnPanicOob); f.end()
                    f.localGet(lArr); f.i32Const(8); f.op(0x6Au8)
                    f.localGet(lIdx); f.op(0xA7u8)
                    f.i32Const(Int32(elemSz)); f.op(0x6Cu8); f.op(0x6Au8)
                    emitLoadScalar(f, resTy)
                    setRes()
                }
            case IntrinsicKind.ARRAY_GET_UNCHECKED =>
                let arrId = body.Operand(eid, 0u32)
                let idxId = body.Operand(eid, 1u32)
                let elemSz = fieldStorageSize(resTy)
                emitVal(arrId); f.i32Const(8); f.op(0x6Au8)
                emitVal(idxId)
                if (wasmValType(body.ReadValue(idxId).typeId) == WASM_I64) { f.op(0xA7u8) }
                f.i32Const(Int32(elemSz)); f.op(0x6Cu8); f.op(0x6Au8)
                emitLoadScalar(f, resTy)
                setRes()
            case IntrinsicKind.ARRAY_SET =>
                let arrId = body.Operand(eid, 0u32)
                let idxId = body.Operand(eid, 1u32)
                let valId = body.Operand(eid, 2u32)
                let idxTy = body.ReadValue(idxId).typeId
                let valTy = body.ReadValue(valId).typeId
                let elemSz = fieldStorageSize(valTy)
                if (!needsArrayBoundCheck(body, eid)) {
                    emitVal(arrId); f.i32Const(8); f.op(0x6Au8)
                    emitVal(idxId)
                    if (wasmValType(idxTy) == WASM_I64) { f.op(0xA7u8) }
                    f.i32Const(Int32(elemSz)); f.op(0x6Cu8); f.op(0x6Au8)
                    emitVal(valId)
                    emitStoreScalar(f, valTy)
                    if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
                } else {
                    let lArr = f.addLocal(WASM_I32)
                    let lIdx = f.addLocal(WASM_I64)
                    emitVal(arrId); f.localSet(lArr)
                    emitVal(idxId)
                    if (wasmValType(idxTy) == WASM_I32) {
                        f.op(if (isSignedInt(idxTy)) { 0xACu8 } else { 0xADu8 })
                    }
                    f.localSet(lIdx)
                    f.localGet(lIdx)
                    f.localGet(lArr); f.i32Load(offset: 0u32); f.op(0xADu8) // i64.extend_i32_u
                    f.op(0x5Au8) // i64.ge_u
                    f.ifOp(); f.call(rt.fnPanicOob); f.end()
                    f.localGet(lArr); f.i32Const(8); f.op(0x6Au8)
                    f.localGet(lIdx); f.op(0xA7u8)
                    f.i32Const(Int32(elemSz)); f.op(0x6Cu8); f.op(0x6Au8)
                    emitVal(valId)
                    emitStoreScalar(f, valTy)
                    if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
                }
            case IntrinsicKind.ARRAY_SET_UNCHECKED =>
                let arrId = body.Operand(eid, 0u32)
                let idxId = body.Operand(eid, 1u32)
                let valId = body.Operand(eid, 2u32)
                let valTy = body.ReadValue(valId).typeId
                let elemSz = fieldStorageSize(valTy)
                emitVal(arrId); f.i32Const(8); f.op(0x6Au8)
                emitVal(idxId)
                if (wasmValType(body.ReadValue(idxId).typeId) == WASM_I64) { f.op(0xA7u8) }
                f.i32Const(Int32(elemSz)); f.op(0x6Cu8); f.op(0x6Au8)
                emitVal(valId)
                emitStoreScalar(f, valTy)
                if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            case IntrinsicKind.ABS =>
                let a = body.Operand(eid, 0u32)
                let wty = wasmValType(body.ReadValue(a).typeId)
                if (wty != WASM_I32 && wty != WASM_I64) {
                    errors.add("ABS requires an integer operand")
                    return
                }
                // Select -x when x < 0. Wasm subtraction wraps at INT_MIN like llvm.abs(x, false).
                let x = f.addLocal(wty)
                emitDefaultConst(f, wty)
                emitVal(a)
                f.localTee(x)
                f.op(if (wty == WASM_I64) { 0x7Du8 } else { 0x6Bu8 }) // sub
                f.localGet(x)
                f.localGet(x)
                emitDefaultConst(f, wty)
                f.op(if (wty == WASM_I64) { 0x53u8 } else { 0x48u8 }) // lt_s
                f.select()
                setRes()
            case IntrinsicKind.FABS =>
                let a = body.Operand(eid, 0u32)
                let wty = wasmValType(body.ReadValue(a).typeId)
                emitVal(a)
                if (wty == WASM_F64) { f.op(0x99u8) }
                else if (wty == WASM_F32) { f.op(0x8Bu8) }
                else { errors.add("FABS requires a floating-point operand"); return }
                setRes()
            case IntrinsicKind.SQRT =>
                let a = body.Operand(eid, 0u32)
                let wty = wasmValType(body.ReadValue(a).typeId)
                emitVal(a)
                if (wty == WASM_F64) { f.op(0x9Fu8) }
                else if (wty == WASM_F32) { f.op(0x91u8) }
                setRes()
            case _ =>
                errors.add("unsupported CHIR intrinsic: " + IntrinsicKindName(kind))
                if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) {
                    emitDefaultConst(f, wasmValType(resTy)); setRes()
                }
        }
    }
}
