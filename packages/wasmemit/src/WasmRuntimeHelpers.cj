// Self-contained Wasm runtime helpers emitted into browser-compiled modules.
// Only two host imports are required:
//   cj.print(ptr: i32, len: i32, fd: i32)
//   cj.panic(ptr: i32, len: i32)
package cjcj::wasmemit

public class WasmRuntime {
    public let mod: WasmModuleBuilder

    // Host imports
    public let impPrint: UInt32
    public let impPanic: UInt32

    // Globals
    public let gHeapPtr: UInt32

    // Static data offsets
    public let dataNewline: UInt32
    public let dataTrue: UInt32
    public let dataFalse: UInt32
    public let dataNaN: UInt32
    public let dataInf: UInt32
    public let dataNegInf: UInt32
    public let dataPanicMsg: UInt32
    public let dataOverflowMsg: UInt32
    public let dataOobMsg: UInt32
    public let dataDivByZeroMsg: UInt32

    // Runtime functions
    public let fnAlloc: UInt32
    public let fnRawArrayNew: UInt32
    public let fnStrNew: UInt32
    public let fnStrFromStatic: UInt32
    public let fnStrPrint: UInt32
    public let fnStrPrintln: UInt32
    public let fnStrConcat: UInt32
    public let fnStrEq: UInt32
    public let fnI64ToStr: UInt32
    public let fnU64ToStr: UInt32
    public let fnBoolToStr: UInt32
    public let fnF64ToStr: UInt32
    public let fnRuneToStr: UInt32
    public let fnSbInit: UInt32
    public let fnSbAppendStr: UInt32
    public let fnSbAppendI64: UInt32
    public let fnSbAppendU64: UInt32
    public let fnSbAppendF64: UInt32
    public let fnSbAppendBool: UInt32
    public let fnSbAppendRune: UInt32
    public let fnSbToStr: UInt32
    public let fnPrintlnI64: UInt32
    public let fnPrintlnF64: UInt32
    public let fnPrintlnBool: UInt32
    public let fnPanicDefault: UInt32
    public let fnPanicOverflow: UInt32
    public let fnPanicOob: UInt32
    public let fnPanicDivByZero: UInt32

    public init(mod: WasmModuleBuilder) {
        this.mod = mod
        impPrint = mod.addImportFunc("cj", "print", [WASM_I32, WASM_I32, WASM_I32], [])
        impPanic = mod.addImportFunc("cj", "panic", [WASM_I32, WASM_I32], [])

        gHeapPtr = mod.addGlobal(WasmGlobalEntry(WASM_I32, true, initI32: 65536))

        dataNewline = mod.addData([10u8], align: 1u32)
        dataTrue = mod.addData("true".toArray(), align: 1u32)
        dataFalse = mod.addData("false".toArray(), align: 1u32)
        dataNaN = mod.addData("NaN".toArray(), align: 1u32)
        dataInf = mod.addData("Inf".toArray(), align: 1u32)
        dataNegInf = mod.addData("-Inf".toArray(), align: 1u32)
        dataPanicMsg = mod.addData("runtime panic".toArray(), align: 1u32)
        dataOverflowMsg = mod.addData("OverflowException".toArray(), align: 1u32)
        dataOobMsg = mod.addData("IndexOutOfBoundsException".toArray(), align: 1u32)
        dataDivByZeroMsg = mod.addData("ArithmeticException".toArray(), align: 1u32)

        fnAlloc = emitAlloc(mod, gHeapPtr)
        fnRawArrayNew = emitRawArrayNew(mod, fnAlloc)
        fnStrNew = emitStrNew(mod, fnAlloc, fnRawArrayNew)
        fnStrFromStatic = fnStrNew
        fnStrPrint = emitStrPrint(mod, impPrint)
        fnStrPrintln = emitStrPrintln(mod, fnStrPrint, impPrint, dataNewline)
        fnStrConcat = emitStrConcat(mod, fnAlloc, fnRawArrayNew)
        fnStrEq = emitStrEq(mod)
        fnI64ToStr = emitI64ToStr(mod, fnAlloc, fnStrNew)
        fnU64ToStr = emitU64ToStr(mod, fnAlloc, fnStrNew)
        fnBoolToStr = emitBoolToStr(mod, fnStrNew, dataTrue, dataFalse)
        fnF64ToStr = emitF64ToStr(mod, fnAlloc, fnStrNew, dataNaN, dataInf, dataNegInf)
        fnRuneToStr = emitRuneToStr(mod, fnAlloc, fnStrNew)
        fnSbInit = emitSbInit(mod, fnAlloc)
        fnSbAppendStr = emitSbAppendStr(mod, fnAlloc)
        fnSbAppendI64 = emitSbAppendWrapped(mod, fnI64ToStr, fnSbAppendStr, WASM_I64)
        fnSbAppendU64 = emitSbAppendWrapped(mod, fnU64ToStr, fnSbAppendStr, WASM_I64)
        fnSbAppendF64 = emitSbAppendWrapped(mod, fnF64ToStr, fnSbAppendStr, WASM_F64)
        fnSbAppendBool = emitSbAppendWrapped(mod, fnBoolToStr, fnSbAppendStr, WASM_I32)
        fnSbAppendRune = emitSbAppendWrapped(mod, fnRuneToStr, fnSbAppendStr, WASM_I32)
        fnSbToStr = emitSbToStr(mod, fnStrNew)
        fnPrintlnI64 = emitPrintlnWrapped(mod, fnI64ToStr, fnStrPrintln, WASM_I64)
        fnPrintlnF64 = emitPrintlnWrapped(mod, fnF64ToStr, fnStrPrintln, WASM_F64)
        fnPrintlnBool = emitPrintlnWrapped(mod, fnBoolToStr, fnStrPrintln, WASM_I32)
        fnPanicDefault = emitPanicWithMsg(mod, impPanic, dataPanicMsg, 13)
        fnPanicOverflow = emitPanicWithMsg(mod, impPanic, dataOverflowMsg, 17)
        fnPanicOob = emitPanicWithMsg(mod, impPanic, dataOobMsg, 25)
        fnPanicDivByZero = emitPanicWithMsg(mod, impPanic, dataDivByZeroMsg, 19)
    }

    public func finalizeHeapBase(): Unit {
        let base = mod.currentDataEnd()
        mod.setGlobalI32(gHeapPtr, Int32(if (base < 4096u32) { 4096u32 } else { base }))
    }
}

// $alloc(size: i32) -> i32 (8-byte aligned, zero-initialized)
private func emitAlloc(mod: WasmModuleBuilder, gHeapPtr: UInt32): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I32], [WASM_I32])
    let pSize = 0u32
    let lAligned = f.addLocal(WASM_I32)
    let lPtr = f.addLocal(WASM_I32)
    let lNext = f.addLocal(WASM_I32)
    let lCurPages = f.addLocal(WASM_I32)
    let lRequiredPages = f.addLocal(WASM_I32)

    // Reject size + 7 before doing the alignment arithmetic.
    f.localGet(pSize); f.i32Const(-8); f.op(0x4Bu8) // gt_u: size > UINT32_MAX - 7
    f.ifOp(); f.unreachable(); f.end()

    // aligned = max(8, (size + 7) & ~7)
    f.localGet(pSize); f.i32Const(7); f.op(0x6Au8) // add
    f.i32Const(-8); f.op(0x71u8) // and
    f.localTee(lAligned)
    f.i32Const(8); f.op(0x49u8) // lt_u
    f.ifOp()
    f.i32Const(8); f.localSet(lAligned)
    f.end()

    f.globalGet(gHeapPtr); f.localTee(lPtr)
    // Guard next = ptr + aligned against unsigned wraparound.
    f.localGet(lAligned)
    f.i32Const(-1); f.localGet(lPtr); f.op(0x6Bu8) // UINT32_MAX - ptr
    f.op(0x4Bu8) // aligned > UINT32_MAX - ptr
    f.ifOp(); f.unreachable(); f.end()
    f.localGet(lAligned); f.op(0x6Au8)
    f.localSet(lNext)

    // Compute ceil(next / 64 KiB) without next + 65535, which could wrap.
    f.memorySize(); f.localSet(lCurPages)
    f.localGet(lNext); f.i32Const(16); f.op(0x76u8) // shr_u
    f.localSet(lRequiredPages)
    f.localGet(lNext); f.i32Const(65535); f.op(0x71u8); f.i32Const(0); f.op(0x47u8) // low bits != 0
    f.ifOp()
    f.localGet(lRequiredPages); f.i32Const(1); f.op(0x6Au8); f.localSet(lRequiredPages)
    f.end()

    f.localGet(lRequiredPages); f.localGet(lCurPages); f.op(0x4Bu8) // required > current
    f.ifOp()
    // Grow exactly to the required page count. memory.grow failure traps below.
    f.localGet(lRequiredPages); f.localGet(lCurPages); f.op(0x6Bu8)
    f.memoryGrow(); f.i32Const(-1); f.op(0x46u8) // grow result == -1
    f.ifOp(); f.unreachable(); f.end()
    f.end()

    f.localGet(lNext); f.globalSet(gHeapPtr)
    // memory.fill(ptr, 0, aligned)
    f.localGet(lPtr); f.i32Const(0); f.localGet(lAligned); f.memoryFill()
    f.localGet(lPtr)
    return idx
}

// $raw_array_new(len: i64, elemSize: i32) -> i32
// Layout: [len: i32 at +0, elemSize: i32 at +4, payload at +8]
private func emitRawArrayNew(mod: WasmModuleBuilder, fnAlloc: UInt32): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I64, WASM_I32], [WASM_I32])
    let pLen = 0u32
    let pElemSize = 1u32
    let lTotal = f.addLocal(WASM_I64)
    let lPtr = f.addLocal(WASM_I32)

    // Unsigned comparison also rejects negative lengths. Both factors now
    // fit in u32, so their product plus the header fits in u64.
    f.localGet(pLen); f.i64Const(0xFFFFFFFF); f.op(0x56u8) // i64.gt_u
    f.ifOp(); f.unreachable(); f.end()
    f.localGet(pLen); f.localGet(pElemSize); f.op(0xADu8) // i64.extend_i32_u
    f.op(0x7Eu8); f.i64Const(8); f.op(0x7Cu8) // i64.mul, i64.add
    f.localTee(lTotal); f.i64Const(0xFFFFFFF8); f.op(0x56u8)
    f.ifOp(); f.unreachable(); f.end()
    f.localGet(lTotal); f.op(0xA7u8) // i32.wrap_i64
    f.call(fnAlloc)
    f.localTee(lPtr)
    f.localGet(pLen); f.op(0xA7u8); f.i32Store(offset: 0u32)
    f.localGet(lPtr); f.localGet(pElemSize); f.i32Store(offset: 4u32)
    f.localGet(lPtr)
    return idx
}

// $str_new(srcPtr: i32, len: i32) -> i32
// String struct layout (12 bytes): [rawPtr: i32 at +0, start: i32 at +4, len: i32 at +8]
// RawArray<UInt8> layout: [len: i32 at +0, elemSize=1 at +4, bytes at +8]
private func emitStrNew(mod: WasmModuleBuilder, fnAlloc: UInt32, fnRawArrayNew: UInt32): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I32, WASM_I32], [WASM_I32])
    let pSrc = 0u32
    let pLen = 1u32
    let lRaw = f.addLocal(WASM_I32)
    let lStr = f.addLocal(WASM_I32)

    f.localGet(pLen); f.op(0xADu8) // i64.extend_i32_u
    f.i32Const(1); f.call(fnRawArrayNew); f.localSet(lRaw)

    // copy bytes if len > 0
    f.localGet(pLen); f.i32Const(0); f.op(0x4Bu8) // gt_u
    f.ifOp()
    f.localGet(lRaw); f.i32Const(8); f.op(0x6Au8)
    f.localGet(pSrc)
    f.localGet(pLen)
    f.memoryCopy()
    f.end()

    f.i32Const(12); f.call(fnAlloc); f.localTee(lStr)
    f.localGet(lRaw); f.i32Store(offset: 0u32)
    f.localGet(lStr); f.i32Const(0); f.i32Store(offset: 4u32)
    f.localGet(lStr); f.localGet(pLen); f.i32Store(offset: 8u32)
    f.localGet(lStr)
    return idx
}

// $str_print(s: i32, fd: i32)
private func emitStrPrint(mod: WasmModuleBuilder, impPrint: UInt32): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I32, WASM_I32], [])
    let pStr = 0u32
    let pFd = 1u32
    f.localGet(pStr); f.i32Load(offset: 0u32) // rawPtr
    f.i32Const(8); f.op(0x6Au8)
    f.localGet(pStr); f.i32Load(offset: 4u32) // start
    f.op(0x6Au8)
    f.localGet(pStr); f.i32Load(offset: 8u32) // len
    f.localGet(pFd)
    f.call(impPrint)
    return idx
}

// $str_println(s: i32)
private func emitStrPrintln(mod: WasmModuleBuilder, fnStrPrint: UInt32, impPrint: UInt32, dataNewline: UInt32): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I32], [])
    f.localGet(0u32); f.i32Const(1); f.call(fnStrPrint)
    f.i32Const(Int32(dataNewline)); f.i32Const(1); f.i32Const(1); f.call(impPrint)
    return idx
}

// $str_concat(a: i32, b: i32) -> i32
private func emitStrConcat(mod: WasmModuleBuilder, fnAlloc: UInt32, fnRawArrayNew: UInt32): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I32, WASM_I32], [WASM_I32])
    let pA = 0u32
    let pB = 1u32
    let lLenA = f.addLocal(WASM_I32)
    let lLenB = f.addLocal(WASM_I32)
    let lTotal = f.addLocal(WASM_I32)
    let lRaw = f.addLocal(WASM_I32)
    let lStr = f.addLocal(WASM_I32)

    f.localGet(pA); f.i32Load(offset: 8u32); f.localSet(lLenA)
    f.localGet(pB); f.i32Load(offset: 8u32); f.localSet(lLenB)
    // Add in i64 and let raw_array_new check both length and header.
    f.localGet(lLenA); f.op(0xADu8); f.localGet(lLenB); f.op(0xADu8); f.op(0x7Cu8)
    f.i32Const(1); f.call(fnRawArrayNew); f.localTee(lRaw)
    f.i32Load(offset: 0u32); f.localSet(lTotal)

    f.localGet(lLenA); f.i32Const(0); f.op(0x4Bu8)
    f.ifOp()
    f.localGet(lRaw); f.i32Const(8); f.op(0x6Au8)
    f.localGet(pA); f.i32Load(offset: 0u32); f.i32Const(8); f.op(0x6Au8)
    f.localGet(pA); f.i32Load(offset: 4u32); f.op(0x6Au8)
    f.localGet(lLenA); f.memoryCopy()
    f.end()

    f.localGet(lLenB); f.i32Const(0); f.op(0x4Bu8)
    f.ifOp()
    f.localGet(lRaw); f.i32Const(8); f.op(0x6Au8); f.localGet(lLenA); f.op(0x6Au8)
    f.localGet(pB); f.i32Load(offset: 0u32); f.i32Const(8); f.op(0x6Au8)
    f.localGet(pB); f.i32Load(offset: 4u32); f.op(0x6Au8)
    f.localGet(lLenB); f.memoryCopy()
    f.end()

    f.i32Const(12); f.call(fnAlloc); f.localTee(lStr)
    f.localGet(lRaw); f.i32Store(offset: 0u32)
    f.localGet(lStr); f.i32Const(0); f.i32Store(offset: 4u32)
    f.localGet(lStr); f.localGet(lTotal); f.i32Store(offset: 8u32)
    f.localGet(lStr)
    return idx
}

// $str_eq(a: i32, b: i32) -> i32
private func emitStrEq(mod: WasmModuleBuilder): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I32, WASM_I32], [WASM_I32])
    let pA = 0u32
    let pB = 1u32
    let lLen = f.addLocal(WASM_I32)
    let lPtrA = f.addLocal(WASM_I32)
    let lPtrB = f.addLocal(WASM_I32)
    let lIdx = f.addLocal(WASM_I32)

    f.localGet(pA); f.i32Load(offset: 8u32); f.localTee(lLen)
    f.localGet(pB); f.i32Load(offset: 8u32); f.op(0x47u8) // ne
    f.ifOp()
    f.i32Const(0); f.returnOp()
    f.end()

    f.localGet(pA); f.i32Load(offset: 0u32); f.i32Const(8); f.op(0x6Au8)
    f.localGet(pA); f.i32Load(offset: 4u32); f.op(0x6Au8); f.localSet(lPtrA)
    f.localGet(pB); f.i32Load(offset: 0u32); f.i32Const(8); f.op(0x6Au8)
    f.localGet(pB); f.i32Load(offset: 4u32); f.op(0x6Au8); f.localSet(lPtrB)

    f.i32Const(0); f.localSet(lIdx)
    f.block()
    f.loop()
    f.localGet(lIdx); f.localGet(lLen); f.op(0x4Eu8) // ge_s
    f.brIf(1u32)
    f.localGet(lPtrA); f.localGet(lIdx); f.op(0x6Au8); f.i32Load8U()
    f.localGet(lPtrB); f.localGet(lIdx); f.op(0x6Au8); f.i32Load8U()
    f.op(0x47u8) // ne
    f.ifOp()
    f.i32Const(0); f.returnOp()
    f.end()
    f.localGet(lIdx); f.i32Const(1); f.op(0x6Au8); f.localSet(lIdx)
    f.br(0u32)
    f.end()
    f.end()
    f.i32Const(1)
    return idx
}

// $i64_to_str(v: i64) -> i32
private func emitI64ToStr(mod: WasmModuleBuilder, fnAlloc: UInt32, fnStrNew: UInt32): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I64], [WASM_I32])
    let pV = 0u32
    let lBuf = f.addLocal(WASM_I32)
    let lPos = f.addLocal(WASM_I32)
    let lNeg = f.addLocal(WASM_I32)
    let lU = f.addLocal(WASM_I64)

    f.i32Const(32); f.call(fnAlloc); f.localSet(lBuf)
    f.i32Const(32); f.localSet(lPos)

    f.localGet(pV); f.i64Const(0); f.op(0x51u8) // i64.eq 0
    f.ifOp()
    f.localGet(lBuf); f.i32Const(48); f.i32Store8(offset: 0u32)
    f.localGet(lBuf); f.i32Const(1); f.call(fnStrNew); f.returnOp()
    f.end()

    f.localGet(pV); f.i64Const(0); f.op(0x53u8) // lt_s
    f.ifOp()
    f.i32Const(1); f.localSet(lNeg)
    f.i64Const(0); f.localGet(pV); f.op(0x7Du8) // sub (wrapping handles Int64.Min as unsigned!)
    f.localSet(lU)
    f.elseOp()
    f.i32Const(0); f.localSet(lNeg)
    f.localGet(pV); f.localSet(lU)
    f.end()

    f.block()
    f.loop()
    f.localGet(lU); f.op(0x50u8) // i64.eqz
    f.brIf(1u32)
    f.localGet(lPos); f.i32Const(1); f.op(0x6Bu8); f.localSet(lPos)
    f.localGet(lBuf); f.localGet(lPos); f.op(0x6Au8)
    f.localGet(lU); f.i64Const(10); f.op(0x82u8) // rem_u
    f.op(0xA7u8) // i32.wrap_i64
    f.i32Const(48); f.op(0x6Au8)
    f.i32Store8()
    f.localGet(lU); f.i64Const(10); f.op(0x80u8) // div_u
    f.localSet(lU)
    f.br(0u32)
    f.end()
    f.end()

    f.localGet(lNeg)
    f.ifOp()
    f.localGet(lPos); f.i32Const(1); f.op(0x6Bu8); f.localSet(lPos)
    f.localGet(lBuf); f.localGet(lPos); f.op(0x6Au8)
    f.i32Const(45); f.i32Store8() // '-'
    f.end()

    f.localGet(lBuf); f.localGet(lPos); f.op(0x6Au8)
    f.i32Const(32); f.localGet(lPos); f.op(0x6Bu8)
    f.call(fnStrNew)
    return idx
}

// $u64_to_str(v: i64) -> i32
private func emitU64ToStr(mod: WasmModuleBuilder, fnAlloc: UInt32, fnStrNew: UInt32): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I64], [WASM_I32])
    let pV = 0u32
    let lBuf = f.addLocal(WASM_I32)
    let lPos = f.addLocal(WASM_I32)
    let lU = f.addLocal(WASM_I64)

    f.i32Const(32); f.call(fnAlloc); f.localSet(lBuf)
    f.i32Const(32); f.localSet(lPos)
    f.localGet(pV); f.localSet(lU)

    f.localGet(lU); f.op(0x50u8)
    f.ifOp()
    f.localGet(lBuf); f.i32Const(48); f.i32Store8(offset: 0u32)
    f.localGet(lBuf); f.i32Const(1); f.call(fnStrNew); f.returnOp()
    f.end()

    f.block()
    f.loop()
    f.localGet(lU); f.op(0x50u8)
    f.brIf(1u32)
    f.localGet(lPos); f.i32Const(1); f.op(0x6Bu8); f.localSet(lPos)
    f.localGet(lBuf); f.localGet(lPos); f.op(0x6Au8)
    f.localGet(lU); f.i64Const(10); f.op(0x82u8)
    f.op(0xA7u8); f.i32Const(48); f.op(0x6Au8); f.i32Store8()
    f.localGet(lU); f.i64Const(10); f.op(0x80u8); f.localSet(lU)
    f.br(0u32)
    f.end()
    f.end()

    f.localGet(lBuf); f.localGet(lPos); f.op(0x6Au8)
    f.i32Const(32); f.localGet(lPos); f.op(0x6Bu8)
    f.call(fnStrNew)
    return idx
}

private func emitBoolToStr(mod: WasmModuleBuilder, fnStrNew: UInt32, dataTrue: UInt32, dataFalse: UInt32): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I32], [WASM_I32])
    f.localGet(0u32)
    f.ifOp(bt: WASM_I32)
    f.i32Const(Int32(dataTrue)); f.i32Const(4); f.call(fnStrNew)
    f.elseOp()
    f.i32Const(Int32(dataFalse)); f.i32Const(5); f.call(fnStrNew)
    f.end()
    return idx
}

// $f64_to_str(v: f64) -> i32 (formats with 6 fractional digits for all finite Float64)
private func emitF64ToStr(mod: WasmModuleBuilder, fnAlloc: UInt32, fnStrNew: UInt32,
    dataNaN: UInt32, dataInf: UInt32, dataNegInf: UInt32): UInt32 {
    let (idx, f) = mod.addFunc([WASM_F64], [WASM_I32])
    let pV = 0u32
    let lBuf = f.addLocal(WASM_I32)
    let lPos = f.addLocal(WASM_I32)
    let lV = f.addLocal(WASM_F64)
    let lIntF = f.addLocal(WASM_F64)
    let lInt = f.addLocal(WASM_I64)
    let lFrac = f.addLocal(WASM_I64)
    let lTmp = f.addLocal(WASM_I32)
    let lNeg = f.addLocal(WASM_I32)
    let lBits = f.addLocal(WASM_I64)
    let lMant = f.addLocal(WASM_I64)
    let lShift = f.addLocal(WASM_I32)
    let lDigits = f.addLocal(WASM_I32)
    let lNumDigits = f.addLocal(WASM_I32)
    let lIdx = f.addLocal(WASM_I32)
    let lCarry = f.addLocal(WASM_I32)
    let lVal = f.addLocal(WASM_I32)
    let lOut = f.addLocal(WASM_I32)
    let lOutPos = f.addLocal(WASM_I32)

    // NaN check: v != v
    f.localGet(pV); f.localGet(pV); f.op(0x62u8) // f64.ne
    f.ifOp()
    f.i32Const(Int32(dataNaN)); f.i32Const(3); f.call(fnStrNew); f.returnOp()
    f.end()

    // Inf checks
    f.localGet(pV); f.f64ConstBits(0x7FF0000000000000u64); f.op(0x61u8)
    f.ifOp()
    f.i32Const(Int32(dataInf)); f.i32Const(3); f.call(fnStrNew); f.returnOp()
    f.end()
    f.localGet(pV); f.f64ConstBits(0xFFF0000000000000u64); f.op(0x61u8)
    f.ifOp()
    f.i32Const(Int32(dataNegInf)); f.i32Const(4); f.call(fnStrNew); f.returnOp()
    f.end()

    f.localGet(pV); f.f64Const(0.0); f.op(0x63u8) // lt
    f.ifOp()
    f.i32Const(1); f.localSet(lNeg)
    f.localGet(pV); f.op(0x9Au8); f.localSet(lV) // f64.neg
    f.elseOp()
    f.i32Const(0); f.localSet(lNeg)
    f.localGet(pV); f.localSet(lV)
    f.end()

    // Big-decimal path for magnitudes >= 2^63 (all IEEE-754 f64 >= 2^52 are exact integers).
    f.localGet(lV); f.f64ConstBits(0x43E0000000000000u64); f.op(0x66u8) // f64.ge 2^63
    f.ifOp()
    f.localGet(lV); f.op(0xBDu8); f.localSet(lBits) // i64.reinterpret_f64
    // shift = ((bits >> 52) & 0x7FF) - 1023 - 52
    f.localGet(lBits); f.i64Const(52); f.op(0x88u8) // i64.shr_u
    f.i64Const(0x7FF); f.op(0x83u8) // i64.and
    f.op(0xA7u8) // i32.wrap_i64
    f.i32Const(1075); f.op(0x6Bu8) // i32.sub (1023 + 52)
    f.localSet(lShift)
    // mant = (bits & 0x000FFFFFFFFFFFFF) | 0x0010000000000000
    f.localGet(lBits); f.i64Const(0x000FFFFFFFFFFFFF); f.op(0x83u8)
    f.i64Const(0x0010000000000000); f.op(0x84u8)
    f.localSet(lMant)

    f.i32Const(320); f.call(fnAlloc); f.localSet(lDigits)
    f.i32Const(0); f.localSet(lNumDigits)
    f.block(); f.loop()
    f.localGet(lMant); f.op(0x50u8); f.brIf(1u32) // eqz
    f.localGet(lDigits); f.localGet(lNumDigits); f.op(0x6Au8)
    f.localGet(lMant); f.i64Const(10); f.op(0x82u8); f.op(0xA7u8)
    f.i32Store8()
    f.localGet(lMant); f.i64Const(10); f.op(0x80u8); f.localSet(lMant)
    f.localGet(lNumDigits); f.i32Const(1); f.op(0x6Au8); f.localSet(lNumDigits)
    f.br(0u32)
    f.end(); f.end()

    // Repeatedly double the decimal digit array lShift times
    f.block(); f.loop()
    f.localGet(lShift); f.i32Const(0); f.op(0x4Cu8); f.brIf(1u32) // le_s
    f.i32Const(0); f.localSet(lCarry)
    f.i32Const(0); f.localSet(lIdx)
    f.block(); f.loop()
    f.localGet(lIdx); f.localGet(lNumDigits); f.op(0x4Eu8); f.brIf(1u32) // ge_s
    f.localGet(lDigits); f.localGet(lIdx); f.op(0x6Au8); f.i32Load8U()
    f.i32Const(1); f.op(0x74u8) // shl 1
    f.localGet(lCarry); f.op(0x6Au8); f.localSet(lVal)
    f.localGet(lVal); f.i32Const(10); f.op(0x4Eu8) // ge_s
    f.ifOp()
    f.localGet(lDigits); f.localGet(lIdx); f.op(0x6Au8)
    f.localGet(lVal); f.i32Const(10); f.op(0x6Bu8)
    f.i32Store8()
    f.i32Const(1); f.localSet(lCarry)
    f.elseOp()
    f.localGet(lDigits); f.localGet(lIdx); f.op(0x6Au8)
    f.localGet(lVal)
    f.i32Store8()
    f.i32Const(0); f.localSet(lCarry)
    f.end()
    f.localGet(lIdx); f.i32Const(1); f.op(0x6Au8); f.localSet(lIdx)
    f.br(0u32)
    f.end(); f.end()
    f.localGet(lCarry)
    f.ifOp()
    f.localGet(lDigits); f.localGet(lNumDigits); f.op(0x6Au8)
    f.localGet(lCarry); f.i32Store8()
    f.localGet(lNumDigits); f.i32Const(1); f.op(0x6Au8); f.localSet(lNumDigits)
    f.end()
    f.localGet(lShift); f.i32Const(1); f.op(0x6Bu8); f.localSet(lShift)
    f.br(0u32)
    f.end(); f.end()

    // Format [optional '-'] + digits[n-1..0] + ".000000"
    f.localGet(lNumDigits); f.i32Const(8); f.op(0x6Au8); f.call(fnAlloc); f.localSet(lOut)
    f.i32Const(0); f.localSet(lOutPos)
    f.localGet(lNeg)
    f.ifOp()
    f.localGet(lOut); f.localGet(lOutPos); f.op(0x6Au8); f.i32Const(45); f.i32Store8()
    f.localGet(lOutPos); f.i32Const(1); f.op(0x6Au8); f.localSet(lOutPos)
    f.end()
    f.localGet(lNumDigits); f.i32Const(1); f.op(0x6Bu8); f.localSet(lIdx)
    f.block(); f.loop()
    f.localGet(lIdx); f.i32Const(0); f.op(0x48u8); f.brIf(1u32) // lt_s
    f.localGet(lOut); f.localGet(lOutPos); f.op(0x6Au8)
    f.localGet(lDigits); f.localGet(lIdx); f.op(0x6Au8); f.i32Load8U()
    f.i32Const(48); f.op(0x6Au8); f.i32Store8()
    f.localGet(lOutPos); f.i32Const(1); f.op(0x6Au8); f.localSet(lOutPos)
    f.localGet(lIdx); f.i32Const(1); f.op(0x6Bu8); f.localSet(lIdx)
    f.br(0u32)
    f.end(); f.end()
    f.localGet(lOut); f.localGet(lOutPos); f.op(0x6Au8); f.i32Const(46); f.i32Store8()
    f.localGet(lOutPos); f.i32Const(1); f.op(0x6Au8); f.localSet(lOutPos)
    f.i32Const(0); f.localSet(lTmp)
    f.block(); f.loop()
    f.localGet(lTmp); f.i32Const(6); f.op(0x4Eu8); f.brIf(1u32)
    f.localGet(lOut); f.localGet(lOutPos); f.op(0x6Au8); f.i32Const(48); f.i32Store8()
    f.localGet(lOutPos); f.i32Const(1); f.op(0x6Au8); f.localSet(lOutPos)
    f.localGet(lTmp); f.i32Const(1); f.op(0x6Au8); f.localSet(lTmp)
    f.br(0u32)
    f.end(); f.end()
    f.localGet(lOut); f.localGet(lOutPos); f.call(fnStrNew); f.returnOp()
    f.end()

    // Normal path: 0 <= lV < 2^63. Split integer and fractional parts so
    // multiplying fractional part by 1e6 never overflows i64.
    f.localGet(lV); f.op(0x9Cu8); f.localTee(lIntF) // f64.floor
    f.op(0xB1u8); f.localSet(lInt) // i64.trunc_f64_u
    f.localGet(lV); f.localGet(lIntF); f.op(0xA1u8) // f64.sub
    f.f64Const(1000000.0); f.op(0xA2u8) // f64.mul
    f.f64Const(0.5); f.op(0xA0u8) // f64.add
    f.op(0xB1u8); f.localTee(lFrac) // i64.trunc_f64_u
    f.i64Const(1000000); f.op(0x5Au8) // i64.ge_u
    f.ifOp()
    f.localGet(lFrac); f.i64Const(1000000); f.op(0x7Du8); f.localSet(lFrac)
    f.localGet(lInt); f.i64Const(1); f.op(0x7Cu8); f.localSet(lInt)
    f.end()

    f.i32Const(64); f.call(fnAlloc); f.localSet(lBuf)
    f.i32Const(64); f.localSet(lPos)

    // Write 6 fractional digits from right to left
    f.i32Const(0); f.localSet(lTmp)
    f.block()
    f.loop()
    f.localGet(lTmp); f.i32Const(6); f.op(0x4Eu8); f.brIf(1u32)
    f.localGet(lPos); f.i32Const(1); f.op(0x6Bu8); f.localSet(lPos)
    f.localGet(lBuf); f.localGet(lPos); f.op(0x6Au8)
    f.localGet(lFrac); f.i64Const(10); f.op(0x82u8); f.op(0xA7u8); f.i32Const(48); f.op(0x6Au8)
    f.i32Store8()
    f.localGet(lFrac); f.i64Const(10); f.op(0x80u8); f.localSet(lFrac)
    f.localGet(lTmp); f.i32Const(1); f.op(0x6Au8); f.localSet(lTmp)
    f.br(0u32)
    f.end()
    f.end()

    // Decimal point
    f.localGet(lPos); f.i32Const(1); f.op(0x6Bu8); f.localSet(lPos)
    f.localGet(lBuf); f.localGet(lPos); f.op(0x6Au8); f.i32Const(46); f.i32Store8() // '.'

    // Integer part
    f.localGet(lInt); f.op(0x50u8)
    f.ifOp()
    f.localGet(lPos); f.i32Const(1); f.op(0x6Bu8); f.localSet(lPos)
    f.localGet(lBuf); f.localGet(lPos); f.op(0x6Au8); f.i32Const(48); f.i32Store8()
    f.elseOp()
    f.block()
    f.loop()
    f.localGet(lInt); f.op(0x50u8); f.brIf(1u32)
    f.localGet(lPos); f.i32Const(1); f.op(0x6Bu8); f.localSet(lPos)
    f.localGet(lBuf); f.localGet(lPos); f.op(0x6Au8)
    f.localGet(lInt); f.i64Const(10); f.op(0x82u8); f.op(0xA7u8); f.i32Const(48); f.op(0x6Au8)
    f.i32Store8()
    f.localGet(lInt); f.i64Const(10); f.op(0x80u8); f.localSet(lInt)
    f.br(0u32)
    f.end()
    f.end()
    f.end()

    f.localGet(lNeg)
    f.ifOp()
    f.localGet(lPos); f.i32Const(1); f.op(0x6Bu8); f.localSet(lPos)
    f.localGet(lBuf); f.localGet(lPos); f.op(0x6Au8); f.i32Const(45); f.i32Store8()
    f.end()

    f.localGet(lBuf); f.localGet(lPos); f.op(0x6Au8)
    f.i32Const(64); f.localGet(lPos); f.op(0x6Bu8)
    f.call(fnStrNew)
    return idx
}

private func emitRuneToStr(mod: WasmModuleBuilder, fnAlloc: UInt32, fnStrNew: UInt32): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I32], [WASM_I32])
    let pR = 0u32
    let lBuf = f.addLocal(WASM_I32)
    let lLen = f.addLocal(WASM_I32)

    // Rune is a Unicode scalar value; encode it as UTF-8 before constructing
    // the String so the runtime length remains a byte length.
    f.localGet(pR); f.i32Const(0x10FFFF); f.op(0x4Bu8) // gt_u
    f.ifOp(); f.unreachable(); f.end()
    // Surrogates are not Unicode scalar values.
    f.localGet(pR); f.i32Const(0xD800); f.op(0x6Bu8)
    f.i32Const(0x800); f.op(0x49u8) // (r - 0xD800) < 0x800 unsigned
    f.ifOp(); f.unreachable(); f.end()
    f.i32Const(8); f.call(fnAlloc); f.localSet(lBuf)
    f.localGet(pR); f.i32Const(0x80); f.op(0x49u8) // lt_u
    f.ifOp()
    f.localGet(lBuf); f.localGet(pR); f.i32Store8(offset: 0u32)
    f.i32Const(1); f.localSet(lLen)
    f.elseOp()
    f.localGet(pR); f.i32Const(0x800); f.op(0x49u8) // lt_u
    f.ifOp()
    f.localGet(lBuf)
    f.localGet(pR); f.i32Const(6); f.op(0x76u8); f.i32Const(0xC0); f.op(0x72u8)
    f.i32Store8(offset: 0u32)
    f.localGet(lBuf)
    f.localGet(pR); f.i32Const(0x3F); f.op(0x71u8); f.i32Const(0x80); f.op(0x72u8)
    f.i32Store8(offset: 1u32)
    f.i32Const(2); f.localSet(lLen)
    f.elseOp()
    f.localGet(pR); f.i32Const(0x10000); f.op(0x49u8) // lt_u
    f.ifOp()
    f.localGet(lBuf)
    f.localGet(pR); f.i32Const(12); f.op(0x76u8); f.i32Const(0xE0); f.op(0x72u8)
    f.i32Store8(offset: 0u32)
    f.localGet(lBuf)
    f.localGet(pR); f.i32Const(6); f.op(0x76u8); f.i32Const(0x3F); f.op(0x71u8)
    f.i32Const(0x80); f.op(0x72u8); f.i32Store8(offset: 1u32)
    f.localGet(lBuf)
    f.localGet(pR); f.i32Const(0x3F); f.op(0x71u8); f.i32Const(0x80); f.op(0x72u8)
    f.i32Store8(offset: 2u32)
    f.i32Const(3); f.localSet(lLen)
    f.elseOp()
    f.localGet(lBuf)
    f.localGet(pR); f.i32Const(18); f.op(0x76u8); f.i32Const(0xF0); f.op(0x72u8)
    f.i32Store8(offset: 0u32)
    f.localGet(lBuf)
    f.localGet(pR); f.i32Const(12); f.op(0x76u8); f.i32Const(0x3F); f.op(0x71u8)
    f.i32Const(0x80); f.op(0x72u8); f.i32Store8(offset: 1u32)
    f.localGet(lBuf)
    f.localGet(pR); f.i32Const(6); f.op(0x76u8); f.i32Const(0x3F); f.op(0x71u8)
    f.i32Const(0x80); f.op(0x72u8); f.i32Store8(offset: 2u32)
    f.localGet(lBuf)
    f.localGet(pR); f.i32Const(0x3F); f.op(0x71u8); f.i32Const(0x80); f.op(0x72u8)
    f.i32Store8(offset: 3u32)
    f.i32Const(4); f.localSet(lLen)
    f.end()
    f.end()
    f.end()

    f.localGet(lBuf); f.localGet(lLen); f.call(fnStrNew)
    return idx
}

// StringBuilder layout: [bufPtr: i32 at +0, cap: i32 at +4, len: i32 at +8]
private func emitSbInit(mod: WasmModuleBuilder, fnAlloc: UInt32): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I32, WASM_I64], [WASM_I32])
    let pSb = 0u32
    let pCap = 1u32
    let lCap = f.addLocal(WASM_I32)
    f.localGet(pCap); f.op(0xA7u8); f.localTee(lCap)
    f.i32Const(32); f.op(0x48u8) // lt_s
    f.ifOp()
    f.i32Const(32); f.localSet(lCap)
    f.end()
    f.localGet(pSb); f.localGet(lCap); f.call(fnAlloc); f.i32Store(offset: 0u32)
    f.localGet(pSb); f.localGet(lCap); f.i32Store(offset: 4u32)
    f.localGet(pSb); f.i32Const(0); f.i32Store(offset: 8u32)
    f.localGet(pSb)
    return idx
}

private func emitSbAppendStr(mod: WasmModuleBuilder, fnAlloc: UInt32): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I32, WASM_I32], [])
    let pSb = 0u32
    let pStr = 1u32
    let lSlen = f.addLocal(WASM_I32)
    let lCurLen = f.addLocal(WASM_I32)
    let lNewLen = f.addLocal(WASM_I32)
    let lCap = f.addLocal(WASM_I32)
    let lNewBuf = f.addLocal(WASM_I32)

    f.localGet(pStr); f.i32Load(offset: 8u32); f.localTee(lSlen)
    f.op(0x45u8) // eqz
    f.ifOp(); f.returnOp(); f.end()

    f.localGet(pSb); f.i32Load(offset: 8u32); f.localSet(lCurLen)
    f.localGet(lCurLen); f.localGet(lSlen); f.op(0x6Au8); f.localTee(lNewLen)
    f.localGet(lCurLen); f.op(0x49u8) // unsigned sum wrapped
    f.ifOp(); f.unreachable(); f.end()
    f.localGet(pSb); f.i32Load(offset: 4u32); f.localSet(lCap)

    f.localGet(lNewLen); f.localGet(lCap); f.op(0x4Bu8) // gt_u
    f.ifOp()
    // Double capacity, or add slack if doubling would still be too small.
    f.localGet(lCap); f.i32Const(0x7FFFFFFF); f.op(0x4Bu8)
    f.ifOp(); f.unreachable(); f.end()
    f.localGet(lCap); f.i32Const(2); f.op(0x6Cu8); f.localSet(lCap)
    f.localGet(lCap); f.localGet(lNewLen); f.op(0x49u8) // lt_u
    f.ifOp()
    f.localGet(lNewLen); f.i32Const(-33); f.op(0x4Bu8) // newLen > UINT32_MAX - 32
    f.ifOp(); f.unreachable(); f.end()
    f.localGet(lNewLen); f.i32Const(32); f.op(0x6Au8); f.localSet(lCap)
    f.end()
    f.localGet(lCap); f.call(fnAlloc); f.localSet(lNewBuf)
    f.localGet(lCurLen); f.i32Const(0); f.op(0x4Bu8)
    f.ifOp()
    f.localGet(lNewBuf); f.localGet(pSb); f.i32Load(offset: 0u32); f.localGet(lCurLen); f.memoryCopy()
    f.end()
    f.localGet(pSb); f.localGet(lNewBuf); f.i32Store(offset: 0u32)
    f.localGet(pSb); f.localGet(lCap); f.i32Store(offset: 4u32)
    f.end()

    // copy string bytes into buf + curLen
    f.localGet(pSb); f.i32Load(offset: 0u32); f.localGet(lCurLen); f.op(0x6Au8)
    f.localGet(pStr); f.i32Load(offset: 0u32); f.i32Const(8); f.op(0x6Au8)
    f.localGet(pStr); f.i32Load(offset: 4u32); f.op(0x6Au8)
    f.localGet(lSlen); f.memoryCopy()
    f.localGet(pSb); f.localGet(lNewLen); f.i32Store(offset: 8u32)
    return idx
}

private func emitSbAppendWrapped(mod: WasmModuleBuilder, fnToStr: UInt32, fnSbAppendStr: UInt32, valTy: UInt8): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I32, valTy], [])
    f.localGet(0u32)
    f.localGet(1u32); f.call(fnToStr)
    f.call(fnSbAppendStr)
    return idx
}

private func emitSbToStr(mod: WasmModuleBuilder, fnStrNew: UInt32): UInt32 {
    let (idx, f) = mod.addFunc([WASM_I32], [WASM_I32])
    f.localGet(0u32); f.i32Load(offset: 0u32)
    f.localGet(0u32); f.i32Load(offset: 8u32)
    f.call(fnStrNew)
    return idx
}

private func emitPrintlnWrapped(mod: WasmModuleBuilder, fnToStr: UInt32, fnStrPrintln: UInt32, valTy: UInt8): UInt32 {
    let (idx, f) = mod.addFunc([valTy], [])
    f.localGet(0u32); f.call(fnToStr); f.call(fnStrPrintln)
    return idx
}

private func emitPanicWithMsg(mod: WasmModuleBuilder, impPanic: UInt32, dataMsg: UInt32, msgLen: Int32): UInt32 {
    let (idx, f) = mod.addFunc([], [])
    f.i32Const(Int32(dataMsg)); f.i32Const(msgLen); f.call(impPanic)
    f.unreachable()
    return idx
}
