package cjcj::wasmemit

import std.collection.HashSet
import cjcj::chir.*

// Every package calls the std.core initializers, which this backend replaces with its own runtime
// helpers. They only fill in std.core's own globals, and no supported std.core call reads those.
//   _CGPatiiHv  package initializer: queues, locks, handlers and limits
//   _CGPatilHv  literal initializer: compile-time constants
private func isCoreInitializer(fname: String): Bool {
    return fname == "_CGPatiiHv" || fname == "_CGPatilHv"
}

// Length-prefixed names, as they appear in mangled symbols.
private let CORE_THROWABLES = HashSet<String>([
    "19ArithmeticException", "5Error", "9Exception",
    "23ForeignRuntimeException", "24IllegalArgumentException", "22IllegalFormatException",
    "22IllegalMemoryException", "21IllegalStateException", "28IncompatiblePackageException",
    "25IndexOutOfBoundsException", "26NegativeArraySizeException", "18NoneValueException",
    "17OverflowException", "14SpawnException", "16TimeoutException",
    "22UnimplementedException", "20UnsupportedException"
])

// These constructors store a message and a stack trace. Compiled code cannot read either: raising
// traps, handlers are rejected, and the std.core accessors are unsupported calls.
// Only init() and init(String) are accepted.
private func isCoreThrowableConstructor(fname: String): Bool {
    let prefix = "_CNat"
    if (!fname.startsWith(prefix)) { return false }
    for (suffix in ["6<init>Hv", "6<init>HRNat6StringE"]) {
        if (fname.endsWith(suffix) && fname.size > prefix.size + suffix.size) {
            return CORE_THROWABLES.contains(fname[prefix.size..fname.size - suffix.size])
        }
    }
    return false
}

extend ChirWasmEmitter {
    func emitExternalCall(
        f: WasmFuncBuilder,
        body: ChirBodyReader,
        eid: ExprId,
        fname: String,
        argEnd: UInt32,
        resId: ValId,
        resTy: ChirTypeId,
        emitVal: (ValId) -> Unit,
        setRes: () -> Unit
    ): Unit {
        let argCount = Int64(argEnd) - 1

        if (isCoreInitializer(fname)) {
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname.startsWith("_CGP") || fname.startsWith("_CGV")) {
            errors.add("unsupported external call: ${fname} (the fast Wasm backend cannot run imported initializers; " +
                "use the LLVM Wasm backend)")
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { emitDefaultConst(f, wasmValType(resTy)); setRes() }
            return
        }
        if (fname == "_CNat6Object6<init>Hv" || isCoreThrowableConstructor(fname)) {
            if (!isVoidType(resTy)) {
                if (argCount >= 1) { emitVal(body.Operand(eid, 1u32)) } else { f.i32Const(0) }
                setRes()
            }
            return
        }

        // println / print / eprintln
        if (fname == "_CNat7printlnHRNat6StringE") {
            emitVal(body.Operand(eid, 1u32)); f.call(rt.fnStrPrintln)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat5printHRNat6StringE") {
            emitVal(body.Operand(eid, 1u32)); f.i32Const(1); f.call(rt.fnStrPrint)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat8eprintlnHRNat6StringE") {
            emitVal(body.Operand(eid, 1u32)); f.i32Const(2); f.call(rt.fnStrPrint)
            f.i32Const(Int32(rt.dataNewline)); f.i32Const(1); f.i32Const(2); f.call(rt.impPrint)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat7printlnHv") {
            f.i32Const(Int32(rt.dataNewline)); f.i32Const(1); f.i32Const(1); f.call(rt.impPrint)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat7printlnHl" || fname == "_CNat7printlnHq") {
            emitVal(body.Operand(eid, 1u32))
            if (wasmValType(body.ReadValue(body.Operand(eid, 1u32)).typeId) == WASM_I32) { f.op(0xACu8) }
            f.call(rt.fnPrintlnI64)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat7printlnHi" || fname == "_CNat7printlnHs" || fname == "_CNat7printlnHa") {
            emitVal(body.Operand(eid, 1u32)); f.op(0xACu8); f.call(rt.fnPrintlnI64)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat7printlnHd" || fname == "_CNat7printlnHf") {
            emitVal(body.Operand(eid, 1u32))
            if (wasmValType(body.ReadValue(body.Operand(eid, 1u32)).typeId) == WASM_F32) { f.op(0xBBu8) }
            f.call(rt.fnPrintlnF64)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat7printlnHb") {
            emitVal(body.Operand(eid, 1u32)); f.call(rt.fnPrintlnBool)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }

        // StringBuilder
        if (fname == "_CNat13StringBuilder6<init>Hl") {
            emitVal(body.Operand(eid, 1u32))
            emitVal(body.Operand(eid, 2u32))
            f.call(rt.fnSbInit)
            setRes()
            return
        }
        if (fname == "_CNat13StringBuilder6<init>Hv") {
            emitVal(body.Operand(eid, 1u32))
            f.i64Const(32)
            f.call(rt.fnSbInit)
            setRes()
            return
        }
        if (fname == "_CNat13StringBuilder6appendHRNat6StringE") {
            emitVal(body.Operand(eid, 1u32))
            emitVal(body.Operand(eid, 2u32))
            f.call(rt.fnSbAppendStr)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat13StringBuilder6appendHl" || fname == "_CNat13StringBuilder6appendHq") {
            emitVal(body.Operand(eid, 1u32))
            emitVal(body.Operand(eid, 2u32))
            if (wasmValType(body.ReadValue(body.Operand(eid, 2u32)).typeId) == WASM_I32) { f.op(0xACu8) }
            f.call(rt.fnSbAppendI64)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat13StringBuilder6appendHi" || fname == "_CNat13StringBuilder6appendHs" || fname == "_CNat13StringBuilder6appendHa") {
            emitVal(body.Operand(eid, 1u32))
            emitVal(body.Operand(eid, 2u32)); f.op(0xACu8)
            f.call(rt.fnSbAppendI64)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat13StringBuilder6appendHm" || fname == "_CNat13StringBuilder6appendHr") {
            emitVal(body.Operand(eid, 1u32))
            emitVal(body.Operand(eid, 2u32))
            if (wasmValType(body.ReadValue(body.Operand(eid, 2u32)).typeId) == WASM_I32) { f.op(0xADu8) }
            f.call(rt.fnSbAppendU64)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat13StringBuilder6appendHj" || fname == "_CNat13StringBuilder6appendHt" || fname == "_CNat13StringBuilder6appendHh") {
            emitVal(body.Operand(eid, 1u32))
            emitVal(body.Operand(eid, 2u32)); f.op(0xADu8)
            f.call(rt.fnSbAppendU64)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat13StringBuilder6appendHd" || fname == "_CNat13StringBuilder6appendHf" || fname == "_CNat13StringBuilder6appendHDh") {
            emitVal(body.Operand(eid, 1u32))
            emitVal(body.Operand(eid, 2u32))
            if (wasmValType(body.ReadValue(body.Operand(eid, 2u32)).typeId) == WASM_F32) { f.op(0xBBu8) }
            f.call(rt.fnSbAppendF64)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat13StringBuilder6appendHb") {
            emitVal(body.Operand(eid, 1u32))
            emitVal(body.Operand(eid, 2u32))
            f.call(rt.fnSbAppendBool)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat13StringBuilder6appendHc") {
            emitVal(body.Operand(eid, 1u32))
            emitVal(body.Operand(eid, 2u32))
            f.call(rt.fnSbAppendRune)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat13StringBuilder8toStringHv") {
            emitVal(body.Operand(eid, 1u32))
            f.call(rt.fnSbToStr)
            setRes()
            return
        }

        // String operations
        if (fname == "_CNat6StringplHRNatY0_E" || fname == "_CNat6StringplHRNat6StringE") {
            emitVal(body.Operand(eid, 1u32)); emitVal(body.Operand(eid, 2u32))
            f.call(rt.fnStrConcat); setRes(); return
        }
        if (fname == "_CNat6StringeqHRNatY0_E" || fname == "_CNat6StringeqHRNat6StringE") {
            emitVal(body.Operand(eid, 1u32)); emitVal(body.Operand(eid, 2u32))
            f.call(rt.fnStrEq); setRes(); return
        }
        if (fname == "_CNat6StringneHRNatY0_E" || fname == "_CNat6StringneHRNat6StringE") {
            emitVal(body.Operand(eid, 1u32)); emitVal(body.Operand(eid, 2u32))
            f.call(rt.fnStrEq); f.op(0x45u8); setRes(); return
        }
        if (fname == "_CNat6String4sizepgHv") {
            emitVal(body.Operand(eid, 1u32)); f.i32Load(offset: 8u32); f.op(0xADu8) // i64.extend_i32_u
            setRes(); return
        }
        if (fname == "_CNat6String7isEmptyHv") {
            emitVal(body.Operand(eid, 1u32)); f.i32Load(offset: 8u32); f.op(0x45u8)
            setRes(); return
        }
        if (fname == "_CNat6String8toStringHv") {
            emitVal(body.Operand(eid, 1u32)); setRes(); return
        }
        if (fname == "_CNat6StringixHl") {
            let s = body.Operand(eid, 1u32)
            let idx = body.Operand(eid, 2u32)
            let lStr = f.addLocal(WASM_I32)
            let lIdx = f.addLocal(WASM_I64)
            emitVal(s); f.localSet(lStr)
            emitVal(idx); f.localSet(lIdx)
            // Unsigned i64 bounds check: idx >=_u u64(len) -> IndexOutOfBoundsException
            f.localGet(lIdx)
            f.localGet(lStr); f.i32Load(offset: 8u32); f.op(0xADu8) // i64.extend_i32_u
            f.op(0x5Au8) // i64.ge_u
            f.ifOp(); f.call(rt.fnPanicOob); f.end()
            f.localGet(lStr); f.i32Load(offset: 0u32); f.i32Const(8); f.op(0x6Au8)
            f.localGet(lStr); f.i32Load(offset: 4u32); f.op(0x6Au8)
            f.localGet(lIdx); f.op(0xA7u8); f.op(0x6Au8)
            f.i32Load8U()
            setRes(); return
        }

        // Primitive toString
        if (fname.startsWith("_CNatXl") && fname.contains("8toStringHv")) {
            emitVal(body.Operand(eid, 1u32)); f.call(rt.fnI64ToStr); setRes(); return
        }
        if ((fname.startsWith("_CNatXi") || fname.startsWith("_CNatXs") || fname.startsWith("_CNatXa") || fname.startsWith("_CNatXq")) && fname.contains("8toStringHv")) {
            emitVal(body.Operand(eid, 1u32)); f.op(0xACu8); f.call(rt.fnI64ToStr); setRes(); return
        }
        if (fname.startsWith("_CNatXr") && fname.contains("8toStringHv")) {
            emitVal(body.Operand(eid, 1u32)); f.op(0xADu8); f.call(rt.fnU64ToStr); setRes(); return
        }
        if (fname.startsWith("_CNatXm") && fname.contains("8toStringHv")) {
            emitVal(body.Operand(eid, 1u32)); f.call(rt.fnU64ToStr); setRes(); return
        }
        if ((fname.startsWith("_CNatXd") || fname.startsWith("_CNatXf")) && fname.contains("8toStringHv")) {
            emitVal(body.Operand(eid, 1u32))
            if (wasmValType(body.ReadValue(body.Operand(eid, 1u32)).typeId) == WASM_F32) { f.op(0xBBu8) }
            f.call(rt.fnF64ToStr); setRes(); return
        }
        if (fname.startsWith("_CNatXb") && fname.contains("8toStringHv")) {
            emitVal(body.Operand(eid, 1u32)); f.call(rt.fnBoolToStr); setRes(); return
        }
        if (fname.startsWith("_CNatXc") && fname.contains("8toStringHv")) {
            emitVal(body.Operand(eid, 1u32)); f.call(rt.fnRuneToStr); setRes(); return
        }

        // Array<T> intrinsics: struct layout [rawPtr: i32 +0, start: i64 +8, len: i64 +16]
        if (fname == "_CNat5ArrayIG_E6<init>HA0_G_ll") {
            let pThis = body.Operand(eid, 1u32)
            emitVal(pThis); emitVal(body.Operand(eid, 2u32)); f.i32Store(offset: 0u32)
            emitVal(pThis); emitVal(body.Operand(eid, 3u32)); f.i64Store(offset: 8u32)
            emitVal(pThis); emitVal(body.Operand(eid, 4u32)); f.i64Store(offset: 16u32)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat5ArrayIG_E6<init>HlG_") {
            let pThis = body.Operand(eid, 1u32)
            let pLen = body.Operand(eid, 2u32)
            let pItem = body.Operand(eid, 3u32)
            let itemTy = body.ReadValue(pItem).typeId
            let elemSz = fieldStorageSize(itemTy)
            let lRaw = f.addLocal(WASM_I32)
            let lLen32 = f.addLocal(WASM_I32)
            let lIdx = f.addLocal(WASM_I32)
            emitVal(pLen); f.i32Const(Int32(elemSz)); f.call(rt.fnRawArrayNew); f.localSet(lRaw)
            emitVal(pLen); f.op(0xA7u8); f.localSet(lLen32)
            f.i32Const(0); f.localSet(lIdx)
            f.block(); f.loop()
            f.localGet(lIdx); f.localGet(lLen32); f.op(0x4Fu8); f.brIf(1u32) // i32.ge_u
            f.localGet(lRaw); f.i32Const(8); f.op(0x6Au8)
            f.localGet(lIdx); f.i32Const(Int32(elemSz)); f.op(0x6Cu8); f.op(0x6Au8)
            emitVal(pItem); emitStoreScalar(f, itemTy)
            f.localGet(lIdx); f.i32Const(1); f.op(0x6Au8); f.localSet(lIdx)
            f.br(0u32)
            f.end(); f.end()
            emitVal(pThis); f.localGet(lRaw); f.i32Store(offset: 0u32)
            emitVal(pThis); f.i64Const(0); f.i64Store(offset: 8u32)
            emitVal(pThis); emitVal(pLen); f.i64Store(offset: 16u32)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNatXRNat5ArrayIG_E4sizepgHv" || fname == "_CNat5ArrayIG_E4sizepgHv") {
            emitVal(body.Operand(eid, 1u32)); f.i64Load(offset: 16u32); setRes(); return
        }
        if (fname == "_CNatXRNat5ArrayIG_E7isEmptyHv") {
            emitVal(body.Operand(eid, 1u32)); f.i64Load(offset: 16u32); f.op(0x50u8); setRes(); return
        }
        if (fname == "_CNat5ArrayIG_EixHl") {
            let pArr = body.Operand(eid, 1u32)
            let pIdx = body.Operand(eid, 2u32)
            let elemSz = fieldStorageSize(resTy)
            let lArr = f.addLocal(WASM_I32)
            let lIdx = f.addLocal(WASM_I64)
            emitVal(pArr); f.localSet(lArr)
            emitVal(pIdx); f.localSet(lIdx)
            f.localGet(lIdx)
            f.localGet(lArr); f.i64Load(offset: 16u32)
            f.op(0x5Au8) // i64.ge_u
            f.ifOp(); f.call(rt.fnPanicOob); f.end()
            f.localGet(lArr); f.i32Load(offset: 0u32); f.i32Const(8); f.op(0x6Au8)
            f.localGet(lArr); f.i64Load(offset: 8u32); f.localGet(lIdx); f.op(0x7Cu8)
            f.op(0xA7u8); f.i32Const(Int32(elemSz)); f.op(0x6Cu8); f.op(0x6Au8)
            emitLoadScalar(f, resTy)
            setRes(); return
        }
        if (fname == "_CNat5ArrayIG_E12getUncheckedHl") {
            let pArr = body.Operand(eid, 1u32)
            let pIdx = body.Operand(eid, 2u32)
            let elemSz = fieldStorageSize(resTy)
            emitVal(pArr); f.i32Load(offset: 0u32); f.i32Const(8); f.op(0x6Au8)
            emitVal(pArr); f.i64Load(offset: 8u32); emitVal(pIdx); f.op(0x7Cu8)
            f.op(0xA7u8); f.i32Const(Int32(elemSz)); f.op(0x6Cu8); f.op(0x6Au8)
            emitLoadScalar(f, resTy)
            setRes(); return
        }
        if (fname == "_CNat5ArrayIG_EixHlG_") {
            let pArr = body.Operand(eid, 1u32)
            let pIdx = body.Operand(eid, 2u32)
            let pVal = body.Operand(eid, 3u32)
            let valTy = body.ReadValue(pVal).typeId
            let elemSz = fieldStorageSize(valTy)
            let lArr = f.addLocal(WASM_I32)
            let lIdx = f.addLocal(WASM_I64)
            emitVal(pArr); f.localSet(lArr)
            emitVal(pIdx); f.localSet(lIdx)
            f.localGet(lIdx)
            f.localGet(lArr); f.i64Load(offset: 16u32)
            f.op(0x5Au8) // i64.ge_u
            f.ifOp(); f.call(rt.fnPanicOob); f.end()
            f.localGet(lArr); f.i32Load(offset: 0u32); f.i32Const(8); f.op(0x6Au8)
            f.localGet(lArr); f.i64Load(offset: 8u32); f.localGet(lIdx); f.op(0x7Cu8)
            f.op(0xA7u8); f.i32Const(Int32(elemSz)); f.op(0x6Cu8); f.op(0x6Au8)
            emitVal(pVal)
            emitStoreScalar(f, valTy)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        if (fname == "_CNat5ArrayIG_E12setUncheckedHlG_") {
            let pArr = body.Operand(eid, 1u32)
            let pIdx = body.Operand(eid, 2u32)
            let pVal = body.Operand(eid, 3u32)
            let valTy = body.ReadValue(pVal).typeId
            let elemSz = fieldStorageSize(valTy)
            emitVal(pArr); f.i32Load(offset: 0u32); f.i32Const(8); f.op(0x6Au8)
            emitVal(pArr); f.i64Load(offset: 8u32); emitVal(pIdx); f.op(0x7Cu8)
            f.op(0xA7u8); f.i32Const(Int32(elemSz)); f.op(0x6Cu8); f.op(0x6Au8)
            emitVal(pVal)
            emitStoreScalar(f, valTy)
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }

        errors.add("unsupported external call: " + fname)
        if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) {
            emitDefaultConst(f, wasmValType(resTy)); setRes()
        }
    }
}
