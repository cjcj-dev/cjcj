package cjcj::wasmemit

import cjcj::chir.*

extend ChirWasmEmitter {
    func getOrEmitCloneFunc(aggTy: ChirTypeId): UInt32 {
        if (let Some(existing) <- cloneFuncMap.get(aggTy)) { return existing }
        let (fnIdx, cf) = mod.addFunc([WASM_I32], [WASM_I32])
        cloneFuncMap[aggTy] = fnIdx
        let pSrc = 0u32
        let lDst = cf.addLocal(WASM_I32)

        // Null pointer stays null
        cf.localGet(pSrc); cf.op(0x45u8) // i32.eqz
        cf.ifOp()
        cf.i32Const(0); cf.returnOp()
        cf.end()

        let sz = byteSizeOf(aggTy)
        cf.i32Const(i32Bits(sz)); cf.call(rt.fnAlloc); cf.localTee(lDst)
        cf.localGet(pSrc)
        cf.i32Const(i32Bits(sz))
        cf.memoryCopy()

        let row = types.ReadType(aggTy)
        match (wireTypeKind(row.kind)) {
            case TypeKind.TYPE_STRUCT =>
                if (row.defId != ARENA_INVALID_ID) {
                    let layout = layoutOfDef(row.defId)
                    for (i in 0..layout.fieldTypes.size) {
                        let fty = layout.fieldTypes[i]
                        if (isAggregateValueType(fty)) {
                            let off = layout.fieldOffsets[i]
                            let childClone = getOrEmitCloneFunc(fty)
                            cf.localGet(lDst)
                            cf.localGet(lDst); cf.i32Load(offset: off); cf.call(childClone)
                            cf.i32Store(offset: off)
                        }
                    }
                }
            case TypeKind.TYPE_TUPLE =>
                for (i in 0..Int64(row.argLen)) {
                    let fty = types.TypeArgument(aggTy, UInt32(i))
                    if (isAggregateValueType(fty)) {
                        let (off, _) = fieldOffsetAndType(aggTy, i)
                        let childClone = getOrEmitCloneFunc(fty)
                        cf.localGet(lDst)
                        cf.localGet(lDst); cf.i32Load(offset: off); cf.call(childClone)
                        cf.i32Store(offset: off)
                    }
                }
            case TypeKind.TYPE_VARRAY =>
                let elem = if (row.argLen > 0u32) { types.TypeArgument(aggTy, 0u32) } else { ARENA_INVALID_ID }
                if (isAggregateValueType(elem) && sz != 0u32) {
                    let childClone = getOrEmitCloneFunc(elem)
                    let lIdx = cf.addLocal(WASM_I32)
                    let lAddr = cf.addLocal(WASM_I32)
                    cf.i32Const(0); cf.localSet(lIdx)
                    cf.block(); cf.loop()
                    cf.localGet(lIdx); cf.i32Const(Int32(row.auxBits)); cf.op(0x4Eu8); cf.brIf(1u32)
                    cf.localGet(lDst); cf.localGet(lIdx); cf.i32Const(4); cf.op(0x6Cu8); cf.op(0x6Au8)
                    cf.localTee(lAddr)
                    cf.localGet(lAddr); cf.i32Load(); cf.call(childClone)
                    cf.i32Store()
                    cf.localGet(lIdx); cf.i32Const(1); cf.op(0x6Au8); cf.localSet(lIdx)
                    cf.br(0u32)
                    cf.end(); cf.end()
                }
            case TypeKind.TYPE_ENUM =>
                if (row.defId != ARENA_INVALID_ID) {
                    let def = types.ReadDefinition(row.defId)
                    if (def.constructors.len > 0u32) {
                        let lTag = cf.addLocal(WASM_I32)
                        cf.localGet(lDst); cf.i32Load(offset: 0u32); cf.localSet(lTag)
                        for (ci in 0..def.constructors.len) {
                            let ctor = types.ReadEnumConstructor(types.DeclarationIdAt(def.constructors, ci))
                            var hasAggPayload = false
                            for (pi in 0..ctor.payloadTypes.len) {
                                if (isAggregateValueType(types.DeclarationIdAt(ctor.payloadTypes, pi))) {
                                    hasAggPayload = true
                                    break
                                }
                            }
                            if (!hasAggPayload) { continue }
                            cf.localGet(lTag); cf.i32Const(Int32(ci)); cf.op(0x46u8)
                            cf.ifOp()
                            for (pi in 0..ctor.payloadTypes.len) {
                                let pty = types.DeclarationIdAt(ctor.payloadTypes, pi)
                                if (isAggregateValueType(pty)) {
                                    let off = UInt32(8 + Int64(pi) * 8)
                                    let childClone = getOrEmitCloneFunc(pty)
                                    cf.localGet(lDst)
                                    cf.localGet(lDst); cf.i32Load(offset: off); cf.call(childClone)
                                    cf.i32Store(offset: off)
                                }
                            }
                            cf.end()
                        }
                    }
                }
            case _ => ()
        }

        cf.localGet(lDst)
        return fnIdx
    }

    // Consume an i32 slot address holding a nested aggregate pointer on the stack,
    // lazily allocating a zeroed aggregate if the slot is null, and push the non-null pointer.
    func emitDerefOrInitAggregateSlot(f: WasmFuncBuilder, aggTy: ChirTypeId): Unit {
        let lSlot = f.addLocal(WASM_I32)
        let lPtr = f.addLocal(WASM_I32)
        f.localTee(lSlot)
        f.i32Load()
        f.localTee(lPtr)
        f.op(0x45u8) // i32.eqz
        f.ifOp()
        f.localGet(lSlot)
        f.i32Const(i32Bits(byteSizeOf(aggTy)))
        f.call(rt.fnAlloc)
        f.localTee(lPtr)
        f.i32Store()
        f.end()
        f.localGet(lPtr)
    }

    private func packHalf(f: WasmFuncBuilder): Unit {
        let index = packFloat16 ?? emitPackFloat16(mod)
        packFloat16 = Some(index)
        f.call(index)
    }

    private func unpackHalf(f: WasmFuncBuilder): Unit {
        let index = unpackFloat16 ?? emitUnpackFloat16(mod)
        unpackFloat16 = Some(index)
        f.call(index)
    }

    func roundFloat16(f: WasmFuncBuilder): Unit {
        packHalf(f)
        unpackHalf(f)
    }

    func emitLoadScalar(f: WasmFuncBuilder, elemTy: ChirTypeId, offset!: UInt32 = 0u32): Unit {
        match (typeKind(elemTy)) {
            case TypeKind.TYPE_INT8 => f.i32Load8S(offset: offset)
            case TypeKind.TYPE_UINT8 | TypeKind.TYPE_BOOLEAN => f.i32Load8U(offset: offset)
            case TypeKind.TYPE_INT16 => f.i32Load16S(offset: offset)
            case TypeKind.TYPE_UINT16 => f.i32Load16U(offset: offset)
            case TypeKind.TYPE_INT64 | TypeKind.TYPE_UINT64 => f.i64Load(offset: offset)
            case TypeKind.TYPE_FLOAT16 =>
                f.i32Load16U(offset: offset)
                unpackHalf(f)
            case TypeKind.TYPE_FLOAT32 => f.f32Load(offset: offset)
            case TypeKind.TYPE_FLOAT64 => f.f64Load(offset: offset)
            case _ => f.i32Load(offset: offset)
        }
    }

    func emitStoreScalar(f: WasmFuncBuilder, elemTy: ChirTypeId, offset!: UInt32 = 0u32): Unit {
        match (typeKind(elemTy)) {
            case TypeKind.TYPE_INT8 | TypeKind.TYPE_UINT8 | TypeKind.TYPE_BOOLEAN => f.i32Store8(offset: offset)
            case TypeKind.TYPE_INT16 | TypeKind.TYPE_UINT16 => f.i32Store16(offset: offset)
            case TypeKind.TYPE_INT64 | TypeKind.TYPE_UINT64 => f.i64Store(offset: offset)
            case TypeKind.TYPE_FLOAT16 =>
                f.op(0xBBu8)
                packHalf(f)
                f.i32Store16(offset: offset)
            case TypeKind.TYPE_FLOAT32 => f.f32Store(offset: offset)
            case TypeKind.TYPE_FLOAT64 => f.f64Store(offset: offset)
            case _ => f.i32Store(offset: offset)
        }
    }

    func emitLoad(f: WasmFuncBuilder, body: ChirBodyReader, eid: ExprId, resTy: ChirTypeId,
        emitVal: (ValId) -> Unit): Unit {
        let ptrVal = body.Operand(eid, 0u32)
        if (ArenaValueTag(ptrVal) == 3u8) { // ARENA_GLOBAL
            let gid = body.ReadValue(ptrVal).meta
            if (let Some(gIdx) <- globalIndexMap.get(gid)) {
                f.globalGet(gIdx)
            } else {
                emitDefaultConst(f, wasmValType(resTy))
            }
        } else if (isAggregateValueType(resTy)) {
            // Deep-clone aggregate value to preserve value semantics for nested aggregates
            emitVal(ptrVal)
            f.call(getOrEmitCloneFunc(resTy))
        } else {
            emitVal(ptrVal)
            emitLoadScalar(f, resTy)
        }
    }

    func emitStore(f: WasmFuncBuilder, body: ChirBodyReader, eid: ExprId, emitVal: (ValId) -> Unit): Unit {
        let valId = body.Operand(eid, 0u32)
        let dstId = body.Operand(eid, 1u32)
        let valTy = body.ReadValue(valId).typeId
        if (ArenaValueTag(dstId) == 3u8) { // ARENA_GLOBAL
            let gid = body.ReadValue(dstId).meta
            if (let Some(gIdx) <- globalIndexMap.get(gid)) {
                emitVal(valId)
                if (isAggregateValueType(valTy)) { f.call(getOrEmitCloneFunc(valTy)) }
                f.globalSet(gIdx)
            }
        } else if (isAggregateValueType(valTy)) {
            let sz = byteSizeOf(valTy)
            let lCloned = f.addLocal(WASM_I32)
            emitVal(valId)
            f.call(getOrEmitCloneFunc(valTy))
            f.localSet(lCloned)
            emitVal(dstId)
            f.localGet(lCloned)
            f.i32Const(i32Bits(sz))
            f.memoryCopy()
        } else {
            emitVal(dstId)
            emitVal(valId)
            emitStoreScalar(f, valTy)
        }
    }

    // A store replaces the final slot. A reference to an aggregate needs the
    // object in that slot, so it follows the last pointer as well.
    func emitElementRef(f: WasmFuncBuilder, body: ChirBodyReader, eid: ExprId, baseId: ValId,
        emitVal: (ValId) -> Unit, forStore!: Bool): Unit {
        var curTy = body.ReadValue(baseId).typeId
        let payload = body.Payload(eid)
        emitVal(baseId)
        for (i in 0..payload.len) {
            let (offset, fieldTy) = fieldOffsetAndType(curTy, Int64(body.WordAt(payload, i)))
            if (offset != 0u32) {
                f.i32Const(i32Bits(offset)); f.op(0x6Au8)
            }
            if ((!forStore || i + 1u32 < payload.len) && isAggregateValueType(fieldTy)) {
                emitDerefOrInitAggregateSlot(f, fieldTy)
            }
            curTy = fieldTy
        }
    }

    func emitField(f: WasmFuncBuilder, body: ChirBodyReader, eid: ExprId, resTy: ChirTypeId,
        emitVal: (ValId) -> Unit): Unit {
        let baseId = body.Operand(eid, 0u32)
        var curTy = body.ReadValue(baseId).typeId
        let payload = body.Payload(eid)
        emitVal(baseId)
        for (i in 0..payload.len) {
            let idx = Int64(body.WordAt(payload, i))
            let (off, fty) = fieldOffsetAndType(curTy, idx)
            if (off != 0u32) {
                f.i32Const(i32Bits(off)); f.op(0x6Au8)
            }
            if (i + 1u32 < payload.len) {
                f.i32Load()
            } else if (isAggregateValueType(resTy)) {
                f.i32Load()
                f.call(getOrEmitCloneFunc(resTy))
            } else {
                emitLoadScalar(f, resTy)
            }
            curTy = fty
        }
    }

    // The stack holds a destination address followed by the value to store.
    func emitStoreValue(f: WasmFuncBuilder, ty: ChirTypeId, offset!: UInt32 = 0u32): Unit {
        if (isAggregateValueType(ty)) {
            f.call(getOrEmitCloneFunc(ty))
            f.i32Store(offset: offset)
        } else {
            emitStoreScalar(f, ty, offset: offset)
        }
    }

    func emitTuple(f: WasmFuncBuilder, body: ChirBodyReader, eid: ExprId, resTy: ChirTypeId,
        emitVal: (ValId) -> Unit): Unit {
        let nOps = body.OperandCount(eid)
        let size = byteSizeOf(resTy)
        let ptr = f.addLocal(WASM_I32)
        f.i32Const(i32Bits(size)); f.call(rt.fnAlloc); f.localSet(ptr)
        // Enum constructors store a scalar tag followed by eight-byte payload slots.
        let isEnum = typeKind(resTy) == TypeKind.TYPE_ENUM
        for (i in 0..nOps) {
            let opId = body.Operand(eid, i)
            let opTy = body.ReadValue(opId).typeId
            let offset = if (isEnum) { UInt32(Int64(i) * 8) } else { fieldOffsetAndType(resTy, Int64(i))[0] }
            f.localGet(ptr)
            emitVal(opId)
            if (isEnum && i == 0u32) {
                emitStoreScalar(f, opTy, offset: offset)
            } else {
                emitStoreValue(f, opTy, offset: offset)
            }
        }
        f.localGet(ptr)
    }
}
