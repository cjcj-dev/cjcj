package cjcj::wasmemit

import std.collection.*
import cjcj::chir.*

func blockTargetIndex(body: ChirBodyReader, blkValId: ValId, blockIdxMap: HashMap<BlockId, Int32>): Int32 {
    let bid = body.ReadValue(blkValId).meta
    return blockIdxMap.get(bid) ?? throw IllegalArgumentException("Missing CHIR successor block ${bid} in Wasm dispatcher")
}

extend ChirWasmEmitter {
    private func tableSlotOf(fid: FuncId): UInt32 {
        if (let Some(slot) <- funcTableSlot.get(fid)) { return slot }
        if (let Some(wIdx) <- funcIndexMap.get(fid)) {
            let slot = mod.addTableFunc(wIdx)
            funcTableSlot[fid] = slot
            return slot
        }
        throw IllegalArgumentException("No Wasm function table entry for undefined CHIR function ${fid}")
    }

    private func internStringData(s: String): (UInt32, UInt32) {
        if (let Some(hit) <- stringLiteralCache.get(s)) { return hit }
        let bytes = s.toArray()
        let off = mod.addData(bytes, align: 1u32)
        let res = (off, UInt32(bytes.size))
        stringLiteralCache[s] = res
        return res
    }

    func emitFunctionBody(fid: FuncId, body: ChirBodyReader, f: WasmFuncBuilder): Unit {
        let frow = types.ReadFunction(fid)
        let (_, retWasmTypes) = wasmSignatureOf(frow.signature)
        let rootId = body.RootGroup()
        let root = body.ReadGroup(rootId)
        if (root.paramLen != f.paramCount) {
            errors.add("CHIR function ${fid} has root arity ${root.paramLen}, expected ${f.paramCount}")
            return
        }

        // Map CHIR ValId -> Wasm local index
        let valToLocal = HashMap<ValId, UInt32>()
        let params = ArenaSpan(start: root.paramStart, len: root.paramLen)
        for (i in 0..params.len) {
            let pid = body.IdAt(params, i)
            if (ArenaValueTag(pid) != ARENA_PARAMETER || valToLocal.contains(pid)) {
                throw IllegalArgumentException("Invalid CHIR parameter ${pid} in function ${fid}")
            }
            valToLocal[pid] = i
            if (typeKind(body.ReadValue(pid).typeId) == TypeKind.TYPE_FLOAT16) {
                f.localGet(i); f.op(0xBBu8); roundFloat16(f); f.localSet(i)
            }
        }

        // Collect all blocks in root group (entry block first!)
        let blocksSpan = ArenaSpan(start: root.blockStart, len: root.blockLen)
        let blockOrder = ArrayList<BlockId>()
        let blockIdxMap = HashMap<BlockId, Int32>()
        if (root.entry != ARENA_INVALID_ID) {
            blockIdxMap[root.entry] = 0
            blockOrder.add(root.entry)
        }
        for (i in 0..blocksSpan.len) {
            let bid = body.IdAt(blocksSpan, i)
            if (!blockIdxMap.contains(bid)) {
                blockIdxMap[bid] = Int32(blockOrder.size)
                blockOrder.add(bid)
            }
        }
        if (blockOrder.isEmpty()) {
            if (!retWasmTypes.isEmpty()) { throw IllegalArgumentException("CHIR function ${fid} has no return block") }
            return
        }

        // Pre-allocate locals for every instruction result in all blocks
        for (bid in blockOrder) {
            let blk = body.ReadBlock(bid)
            var eid = blk.firstExpr
            while (eid != ARENA_INVALID_ID) {
                let erow = body.ReadExpr(eid)
                if (erow.result != ARENA_INVALID_ID) {
                    if (ArenaValueTag(erow.result) != ARENA_LOCAL || valToLocal.contains(erow.result)) {
                        throw IllegalArgumentException("Invalid CHIR result ${erow.result} in function ${fid}")
                    }
                    let vty = body.ReadValue(erow.result).typeId
                    if (vty >= types.TypeCount()) { throw IllegalArgumentException("Invalid CHIR result type ${vty}") }
                    if (!isVoidType(vty)) {
                        valToLocal[erow.result] = f.addLocal(wasmValType(vty))
                    }
                }
                eid = body.ReadLink(eid).next
            }
        }

        // Helper: load a ValId onto Wasm stack
        let emitVal: (ValId) -> Unit = { vid =>
            if (vid == ARENA_INVALID_ID) { throw IllegalArgumentException("Invalid CHIR value in function ${fid}") }
            let tag = ArenaValueTag(vid)
            let vrow = body.ReadValue(vid)
            if (tag == ARENA_LITERAL) {
                emitConstant(f, vrow.meta)
            } else if (tag == ARENA_GLOBAL) {
                f.globalGet(globalIndex(vrow.meta))
            } else if (tag == ARENA_FUNCTION) {
                f.i32Const(i32Bits(tableSlotOf(vrow.meta)))
            } else {
                let index = valToLocal.get(vid) ??
                    throw IllegalArgumentException("Undefined CHIR value ${vid} in function ${fid}")
                f.localGet(index)
            }
        }

        // State-machine loop + br_table for arbitrary CFG
        let nBlocks = blockOrder.size
        let lBb = f.addLocal(WASM_I32)
        f.i32Const(0); f.localSet(lBb)

        f.loop() // $dispatch
        for (_ in 0..nBlocks) { f.block() }
        let targets = Array<UInt32>(nBlocks, { i => UInt32(i) })
        f.localGet(lBb)
        f.brTable(targets, UInt32(nBlocks - 1))

        for (bi in 0..nBlocks) {
            f.end() // closes block $bi -> execution lands here for block bi
            let bid = blockOrder[bi]
            let blk = body.ReadBlock(bid)
            var eid = blk.firstExpr
            var terminated = false
            while (eid != ARENA_INVALID_ID) {
                let erow = body.ReadExpr(eid)
                let kind = ArenaExprKind(erow.kind)
                if (body.IsTerminator(eid)) {
                    emitTerminator(f, body, eid, kind, root, retWasmTypes, blockIdxMap, lBb, UInt32(nBlocks - 1 - bi), emitVal)
                    terminated = true
                    break
                } else {
                    emitExpr(f, body, eid, kind, valToLocal, emitVal)
                }
                eid = body.ReadLink(eid).next
            }
            if (!terminated) {
                // Fallthrough safeguard
                f.unreachable()
            }
        }
        f.end() // end $dispatch loop

        // No dispatcher path can fall through the loop.
        f.unreachable()
    }

    func emitDefaultConst(f: WasmFuncBuilder, wty: UInt8): Unit {
        if (wty == WASM_I64) { f.i64Const(0) }
        else if (wty == WASM_F32) { f.f32Const(0.0f32) }
        else if (wty == WASM_F64) { f.f64Const(0.0) }
        else { f.i32Const(0) }
    }

    private func emitConstant(f: WasmFuncBuilder, constId: ConstId): Unit {
        if (constId == ARENA_INVALID_ID) { throw IllegalArgumentException("Missing CHIR constant ID") }
        let c = types.ReadConstant(constId)
        match (c.kind) {
            case 0u8 => // NULL
                emitDefaultConst(f, wasmValType(c.typeId))
            case 1u8 => // BOOL
                f.i32Const(if (c.bits == 0u64) { 0 } else { 1 })
            case 2u8 => // INT
                let wty = wasmValType(c.typeId)
                if (wty == WASM_I64) {
                    f.i64Const(BCHIRCellFromUInt64(c.bits))
                } else {
                    f.i32Const(i32Bits(BCHIRCellFromUInt64(c.bits)))
                }
            case 3u8 => // FLOAT
                let wty = wasmValType(c.typeId)
                let fv = Float64.fromBits(c.bits)
                if (typeKind(c.typeId) == TypeKind.TYPE_FLOAT16) { f.f32Const(Float32(Float16(fv))) }
                else if (wty == WASM_F32) { f.f32Const(Float32(fv)) }
                else { f.f64ConstBits(c.bits) }
            case 4u8 => // RUNE
                f.i32Const(i32Bits(BCHIRCellFromUInt64(c.bits)))
            case 5u8 => // STRING
                let strVal = types.ReadString(UInt32(c.bits))
                let (off, len) = internStringData(strVal)
                f.i32Const(i32Bits(off))
                f.i32Const(i32Bits(len))
                f.call(rt.fnStrNew)
            case 6u8 => f.i32Const(0) // UNIT
            case _ => throw IllegalArgumentException("Unknown CHIR literal kind ${c.kind}")
        }
    }

    // Dropping the edge to a handler would compile a program that skips its catch and finally blocks.
    private func rejectExceptionHandler(f: WasmFuncBuilder, body: ChirBodyReader): Unit {
        let row = types.ReadFunction(body.FunctionId())
        let sourceName = readStr(row.sourceName)
        let name = if (sourceName.isEmpty()) { stripAt(readStr(row.name)) } else { sourceName }
        let message = "unsupported exception handling in function '${name}': " +
            "the fast Wasm backend cannot run catch or finally blocks; use the LLVM Wasm backend"
        if (!errors.contains(message)) { errors.add(message) }
        f.unreachable()
    }

    private func emitTerminator(
        f: WasmFuncBuilder,
        body: ChirBodyReader,
        eid: ExprId,
        kind: ExprKind,
        root: GroupSlot,
        retWasmTypes: Array<UInt8>,
        blockIdxMap: HashMap<BlockId, Int32>,
        lBb: UInt32,
        loopDepth: UInt32,
        emitVal: (ValId) -> Unit
    ): Unit {
        let firstSucc = body.FirstSuccessor(eid)
        match (kind) {
            case ExprKind.GOTO =>
                let target = blockTargetIndex(body, body.Operand(eid, firstSucc), blockIdxMap)
                f.i32Const(target); f.localSet(lBb)
                f.br(loopDepth)
            case ExprKind.BRANCH =>
                let condVal = body.Operand(eid, 0u32)
                let tIdx = blockTargetIndex(body, body.Operand(eid, firstSucc), blockIdxMap)
                let fIdx = blockTargetIndex(body, body.Operand(eid, firstSucc + 1u32), blockIdxMap)
                f.i32Const(tIdx)
                f.i32Const(fIdx)
                emitVal(condVal)
                f.select()
                f.localSet(lBb)
                f.br(loopDepth)
            case ExprKind.MULTIBRANCH =>
                let condVal = body.Operand(eid, 0u32)
                let condTy = body.ReadValue(condVal).typeId
                let condWty = wasmValType(condTy)
                let lCond = f.addLocal(condWty)
                emitVal(condVal); f.localSet(lCond)
                let defaultTarget = blockTargetIndex(body, body.Operand(eid, firstSucc), blockIdxMap)
                f.i32Const(defaultTarget); f.localSet(lBb)
                let payload = body.Payload(eid)
                let opCount = body.OperandCount(eid)
                var i = firstSucc + 1u32
                while (i < opCount) {
                    let caseVal = body.WordAt(payload, i - firstSucc)
                    let target = blockTargetIndex(body, body.Operand(eid, i), blockIdxMap)
                    f.localGet(lCond)
                    if (condWty == WASM_I64) {
                        f.i64Const(BCHIRCellFromUInt64(caseVal))
                        f.op(0x51u8) // i64.eq
                    } else {
                        f.i32Const(i32Bits(BCHIRCellFromUInt64(caseVal)))
                        f.op(0x46u8) // i32.eq
                    }
                    f.ifOp()
                    f.i32Const(target); f.localSet(lBb)
                    f.br(loopDepth + 1u32)
                    f.end()
                    i++
                }
                f.br(loopDepth)
            case ExprKind.EXIT =>
                if (!retWasmTypes.isEmpty()) {
                    if (root.returnValue != ARENA_INVALID_ID) {
                        let retSlotTy = body.ReadValue(root.returnValue).typeId
                        let retElemTy = stripRef(retSlotTy)
                        emitVal(root.returnValue)
                        if (typeKind(retSlotTy) == TypeKind.TYPE_REFTYPE && !isAggregateValueType(retElemTy)) {
                            emitLoadScalar(f, retElemTy)
                        }
                    } else {
                        throw IllegalArgumentException("Missing CHIR return value in function ${body.FunctionId()}")
                    }
                }
                f.returnOp()
            case ExprKind.RAISE_EXCEPTION =>
                // A raise inside a try block names its handler as a successor.
                if (body.OperandCount(eid) > firstSucc) {
                    rejectExceptionHandler(f, body)
                } else {
                    f.call(rt.fnPanicDefault)
                    f.unreachable()
                }
            case ExprKind.TRY_APPLY | ExprKind.TRY_INVOKE | ExprKind.TRY_INVOKESTATIC |
                 ExprKind.TRY_ADD | ExprKind.TRY_SUB | ExprKind.TRY_MUL | ExprKind.TRY_DIV |
                 ExprKind.TRY_MOD | ExprKind.TRY_NEG | ExprKind.TRY_EXP |
                 ExprKind.TRY_LSHIFT | ExprKind.TRY_RSHIFT | ExprKind.TRY_NUMERIC_CAST |
                 ExprKind.TRY_INTRINSIC | ExprKind.TRY_ALLOCATE | ExprKind.TRY_RAW_ARRAY_ALLOCATE =>
                rejectExceptionHandler(f, body)
            case _ =>
                errors.add("unsupported CHIR terminator: " + ExprKindName(kind))
                f.unreachable()
        }
    }
}
