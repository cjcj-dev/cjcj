package cjcj::wasmemit

import std.collection.*
import cjcj::chir.*
import cjcj::utils.OverflowStrategy

extend ChirWasmEmitter {
    func emitExpr(
        f: WasmFuncBuilder,
        body: ChirBodyReader,
        eid: ExprId,
        kind: ExprKind,
        valToLocal: HashMap<ValId, UInt32>,
        emitVal: (ValId) -> Unit
    ): Unit {
        let resId = body.ReadExpr(eid).result
        let resTy = if (resId != ARENA_INVALID_ID) { body.ReadValue(resId).typeId } else { ARENA_INVALID_ID }
        let setRes: () -> Unit = { =>
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) {
                if (let Some(lIdx) <- valToLocal.get(resId)) {
                    f.localSet(lIdx)
                } else {
                    f.drop()
                }
            }
        }

        let setUnitResult: () -> Unit = { =>
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) {
                f.i32Const(0)
                setRes()
            }
        }

        // Checked arithmetic returns an Option even when overflow is proven impossible.
        // A scalar result or a panic would silently change its ABI or failure semantics.
        match (kind) {
            case ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.DIV | ExprKind.MOD |
                 ExprKind.NEG | ExprKind.EXP =>
                if (overflowStrategyOf(body, eid) == OverflowStrategy.CHECKED) {
                    errors.add("checked arithmetic requires Option lowering: " + ExprKindName(kind))
                    return
                }
            case _ => ()
        }

        match (kind) {
            case ExprKind.DEBUGEXPR | ExprKind.START_REGION | ExprKind.END_REGION =>
                setUnitResult()

            case ExprKind.CONSTANT =>
                let op0 = body.Operand(eid, 0u32)
                emitVal(op0)
                setRes()

            case ExprKind.ALLOCATE =>
                let allocTy = UInt32(body.WordAt(body.Payload(eid), 0u32))
                let sz = byteSizeOf(allocTy)
                f.i32Const(i32Bits(sz))
                f.call(rt.fnAlloc)
                // If allocating a class, stamp its typeId in offset 0
                let arow = types.ReadType(allocTy)
                if (wireTypeKind(arow.kind) == TypeKind.TYPE_CLASS && arow.defId != ARENA_INVALID_ID) {
                    let tid = typeIdOfDef(arow.defId)
                    let lPtr = f.addLocal(WASM_I32)
                    f.localTee(lPtr)
                    f.i32Const(tid)
                    f.i32Store(offset: 0u32)
                    f.localGet(lPtr)
                }
                setRes()

            case ExprKind.LOAD =>
                emitLoad(f, body, eid, resTy, emitVal)
                setRes()

            case ExprKind.STORE =>
                emitStore(f, body, eid, emitVal)
                setUnitResult()

            case ExprKind.GET_ELEMENT_REF =>
                emitElementRef(f, body, eid, body.Operand(eid, 0u32), emitVal, forStore: false)
                setRes()

            case ExprKind.STORE_ELEMENT_REF =>
                let valId = body.Operand(eid, 0u32)
                emitElementRef(f, body, eid, body.Operand(eid, 1u32), emitVal, forStore: true)
                let valTy = body.ReadValue(valId).typeId
                emitVal(valId)
                emitStoreValue(f, valTy)
                setUnitResult()

            case ExprKind.FIELD =>
                emitField(f, body, eid, resTy, emitVal)
                setRes()

            case ExprKind.TUPLE =>
                emitTuple(f, body, eid, resTy, emitVal)
                setRes()

            case ExprKind.NEG =>
                emitNegation(f, body, eid, emitVal)
                setRes()

            case ExprKind.NOT =>
                emitVal(body.Operand(eid, 0u32))
                f.op(0x45u8) // i32.eqz
                setRes()

            case ExprKind.BITNOT =>
                let op0 = body.Operand(eid, 0u32)
                let ty = body.ReadValue(op0).typeId
                let wty = wasmValType(ty)
                emitVal(op0)
                if (wty == WASM_I64) {
                    f.i64Const(-1); f.op(0x85u8)
                } else {
                    f.i32Const(-1); f.op(0x73u8)
                    emitNarrowInt32(f, ty)
                }
                setRes()

            case ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.DIV | ExprKind.MOD | ExprKind.EXP |
                 ExprKind.LSHIFT | ExprKind.RSHIFT | ExprKind.BITAND | ExprKind.BITOR | ExprKind.BITXOR |
                 ExprKind.LT | ExprKind.GT | ExprKind.LE | ExprKind.GE | ExprKind.EQUAL | ExprKind.NOTEQUAL |
                 ExprKind.AND | ExprKind.OR =>
                emitBinaryOp(f, body, eid, kind, emitVal)
                if (typeKind(resTy) == TypeKind.TYPE_FLOAT16) {
                    f.op(0xBBu8)
                    roundFloat16(f)
                }
                setRes()

            case ExprKind.NUMERIC_CAST =>
                emitNumericCast(f, body, eid, resTy, emitVal)
                setRes()

            case ExprKind.CLASS_STATIC_CAST | ExprKind.CAST_TO_GENERIC | ExprKind.CAST_TO_CONCRETE =>
                emitVal(body.Operand(eid, 0u32))
                setRes()

            case ExprKind.BOX =>
                let valId = body.Operand(eid, 0u32)
                let valTy = body.ReadValue(valId).typeId
                let lBox = f.addLocal(WASM_I32)
                f.i32Const(16); f.call(rt.fnAlloc); f.localSet(lBox)
                // Virtual calls and type tests on the box read its type ID at offset 0.
                let boxedDef = types.ReadType(valTy).defId
                if (boxedDef != ARENA_INVALID_ID) {
                    f.localGet(lBox); f.i32Const(typeIdOfDef(boxedDef)); f.i32Store(offset: 0u32)
                }
                f.localGet(lBox)
                emitVal(valId)
                emitStoreValue(f, valTy, offset: 8u32)
                f.localGet(lBox)
                setRes()

            case ExprKind.UNBOX_TO_VALUE =>
                let boxId = body.Operand(eid, 0u32)
                emitVal(boxId)
                if (isAggregateValueType(resTy)) {
                    f.i32Load(offset: 8u32)
                    f.call(getOrEmitCloneFunc(resTy))
                } else {
                    emitLoadScalar(f, resTy, offset: 8u32)
                }
                setRes()

            case ExprKind.UNBOX_TO_REF =>
                let boxId = body.Operand(eid, 0u32)
                let elemTy = stripRef(resTy)
                emitVal(boxId)
                f.i32Const(8); f.op(0x6Au8)
                if (isAggregateValueType(elemTy)) {
                    emitDerefOrInitAggregateSlot(f, elemTy)
                }
                setRes()

            case ExprKind.INSTANCEOF =>
                let objId = body.Operand(eid, 0u32)
                let targetTy = stripRef(UInt32(body.WordAt(body.Payload(eid), 0u32)))
                let trow = types.ReadType(targetTy)
                let tids: Array<Int32> = if (trow.defId != ARENA_INVALID_ID) {
                    collectMatchingTypeIds(trow.defId)
                } else { [0i32] }
                let lObj = f.addLocal(WASM_I32)
                let lTid = f.addLocal(WASM_I32)
                emitVal(objId); f.localSet(lObj)
                f.localGet(lObj); f.op(0x45u8) // i32.eqz (null check)
                f.ifOp(bt: WASM_I32)
                f.i32Const(0)
                f.elseOp()
                f.localGet(lObj); f.i32Load(offset: 0u32); f.localSet(lTid)
                f.localGet(lTid); f.i32Const(tids[0]); f.op(0x46u8)
                for (i in 1..tids.size) {
                    f.localGet(lTid); f.i32Const(tids[i]); f.op(0x46u8)
                    f.op(0x72u8) // i32.or
                }
                f.end()
                setRes()

            case ExprKind.RAW_ARRAY_ALLOCATE =>
                let elemTy = UInt32(body.WordAt(body.Payload(eid), 0u32))
                let lenId = body.Operand(eid, 0u32)
                emitVal(lenId)
                let lenTy = body.ReadValue(lenId).typeId
                if (wasmValType(lenTy) == WASM_I32) {
                    f.op(if (isSignedInt(lenTy)) { 0xACu8 } else { 0xADu8 })
                }
                f.i32Const(Int32(fieldStorageSize(elemTy)))
                f.call(rt.fnRawArrayNew)
                setRes()

            case ExprKind.RAW_ARRAY_LITERAL_INIT =>
                let arrId = body.Operand(eid, 0u32)
                let arrTy = stripRef(body.ReadValue(arrId).typeId)
                let arrRow = types.ReadType(arrTy)
                let elemTy = if (arrRow.argLen > 0u32) { types.TypeArgument(arrTy, 0u32) } else { ARENA_INVALID_ID }
                let elemSz = fieldStorageSize(elemTy)
                let nOps = body.OperandCount(eid)
                let lArr = f.addLocal(WASM_I32)
                emitVal(arrId); f.localSet(lArr)
                for (i in 1u32..nOps) {
                    let elemId = body.Operand(eid, i)
                    f.localGet(lArr)
                    f.i32Const(Int32(8u32 + (i - 1u32) * elemSz)); f.op(0x6Au8)
                    emitVal(elemId)
                    emitStoreScalar(f, elemTy)
                }
                setUnitResult()

            case ExprKind.RAW_ARRAY_INIT_BY_VALUE =>
                let arrId = body.Operand(eid, 0u32)
                let lenId = body.Operand(eid, 1u32)
                let valId = body.Operand(eid, 2u32)
                let valTy = body.ReadValue(valId).typeId
                let elemSz = fieldStorageSize(valTy)
                let lArr = f.addLocal(WASM_I32)
                let lLen = f.addLocal(WASM_I32)
                let lIdx = f.addLocal(WASM_I32)
                emitVal(arrId); f.localSet(lArr)
                emitVal(lenId)
                if (wasmValType(body.ReadValue(lenId).typeId) == WASM_I64) {
                    f.i64Const(0xFFFFFFFF); f.op(0x56u8) // i64.gt_u
                    f.ifOp(); f.unreachable(); f.end()
                    emitVal(lenId); f.op(0xA7u8)
                }
                f.localSet(lLen)
                f.i32Const(0); f.localSet(lIdx)
                f.block(); f.loop()
                f.localGet(lIdx); f.localGet(lLen); f.op(0x4Fu8); f.brIf(1u32) // i32.ge_u
                f.localGet(lArr); f.i32Const(8); f.op(0x6Au8)
                f.localGet(lIdx); f.i32Const(Int32(elemSz)); f.op(0x6Cu8); f.op(0x6Au8)
                emitVal(valId)
                emitStoreScalar(f, valTy)
                f.localGet(lIdx); f.i32Const(1); f.op(0x6Au8); f.localSet(lIdx)
                f.br(0u32)
                f.end(); f.end()
                setUnitResult()

            case ExprKind.APPLY =>
                emitApply(f, body, eid, resId, resTy, emitVal, setRes)

            case ExprKind.INVOKE =>
                emitInvoke(f, body, eid, resTy, emitVal, setRes)

            case ExprKind.INTRINSIC =>
                emitIntrinsic(f, body, eid, resId, resTy, emitVal, setRes)

            case _ =>
                errors.add("unsupported CHIR expression: " + ExprKindName(kind))
                if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) {
                    emitDefaultConst(f, wasmValType(resTy)); setRes()
                }
        }
    }
}
