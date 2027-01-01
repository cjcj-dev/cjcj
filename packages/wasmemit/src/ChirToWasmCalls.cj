package cjcj::wasmemit

import std.collection.*
import cjcj::chir.*
import cjcj::utils.OverflowStrategy

extend ChirWasmEmitter {
    func indexVirtualMethods(): Unit {
        for (defId in pkg.definitions) {
            let def = types.ReadDefinition(defId)
            let tid = typeIdOfDef(defId)
            for (vi in 0..def.vtables.len) {
                let vt = types.ReadVTable(types.DeclarationIdAt(def.vtables, vi))
                for (mi in 0..vt.methods.len) {
                    let vm = types.ReadVirtualMethod(types.DeclarationIdAt(vt.methods, mi))
                    if (vm.implementation == ARENA_INVALID_ID) { continue }
                    let rawMname = readStr(vm.name)
                    let mname = if (rawMname.isEmpty()) { "$invoke" } else { rawMname }
                    indexDispatchCandidate(mname, tid, vm.implementation)
                    if (vt.parent != ARENA_INVALID_ID) {
                        let owner = types.ReadType(stripRef(vt.parent)).defId
                        indexDispatchCandidate(slotName(mname, owner, UInt64(mi)), tid, vm.implementation)
                    }
                }
            }
            // Also register closure-class methods directly in case vtable entry is implicit
            for (mi in 0..def.methods.len) {
                let mfid = types.DeclarationIdAt(def.methods, mi)
                let frow = types.ReadFunction(mfid)
                if (frow.isClosureConversionFunc || readStr(frow.name).contains("EL_E")) {
                    indexDispatchCandidate("$closure", tid, mfid)
                }
            }
        }
    }

    private func slotName(name: String, owner: DefId, offset: UInt64): String {
        "${owner}:${offset}:${name}"
    }

    private func dispatchKey(methodName: String, params: Array<UInt8>, results: Array<UInt8>): String {
        let key = StringBuilder()
        key.append(methodName)
        key.append("|")
        for (p in params) {
            key.append(p.toString())
            key.append(",")
        }
        key.append("->")
        for (r in results) {
            key.append(r.toString())
            key.append(",")
        }
        key.toString()
    }

    func indexDispatchCandidate(methodName: String, tid: Int32, implFid: FuncId): Unit {
        let frow = types.ReadFunction(implFid)
        let (params, results) = wasmSignatureOf(frow.signature)
        let key = dispatchKey(methodName, params, results)
        let list = match (vtableDispatchMap.get(key)) {
            case Some(l) => l
            case None =>
                let l = ArrayList<(Int32, FuncId)>()
                vtableDispatchMap[key] = l
                l
        }
        list.add((tid, implFid))
    }

    // Generic functions are compiled once, with every type parameter as an i32. A call that
    // instantiates one with a wider type would produce a module that fails validation.
    private func checkCallSignature(body: ChirBodyReader, eid: ExprId, callee: FuncId, argEnd: UInt32,
        resId: ValId, resTy: ChirTypeId): Unit {
        let row = types.ReadFunction(callee)
        let (params, results) = wasmSignatureOf(row.signature)
        var matches = params.size == Int64(argEnd) - 1
        for (i in 0..params.size where matches) {
            matches = params[i] == wasmValType(body.ReadValue(body.Operand(eid, UInt32(i + 1))).typeId)
        }
        if (matches && results.size > 0 && resId != ARENA_INVALID_ID && !isVoidType(resTy)) {
            matches = results[0] == wasmValType(resTy)
        }
        if (!matches) { errors.add("unsupported call signature: " + readStr(row.name)) }
    }

    func emitApply(
        f: WasmFuncBuilder,
        body: ChirBodyReader,
        eid: ExprId,
        resId: ValId,
        resTy: ChirTypeId,
        emitVal: (ValId) -> Unit,
        setRes: () -> Unit
    ): Unit {
        let calleeVal = body.Operand(eid, 0u32)
        let nOps = body.OperandCount(eid)
        let firstSucc = body.FirstSuccessor(eid)
        let argEnd = if (firstSucc < nOps) { firstSucc } else { nOps }

        // Direct call to a known CHIR function
        if (ArenaValueTag(calleeVal) == 4u8) { // ARENA_FUNCTION
            let calleeFid = body.ReadValue(calleeVal).meta
            if (let Some(wIdx) <- funcIndexMap.get(calleeFid)) {
                checkCallSignature(body, eid, calleeFid, argEnd, resId, resTy)
                for (i in 1u32..argEnd) {
                    emitVal(body.Operand(eid, i))
                }
                f.call(wIdx)
                setRes()
                return
            }
            // External / stdlib function
            let frow = types.ReadFunction(calleeFid)
            let fname = stripAt(readStr(frow.name))
            emitExternalCall(f, body, eid, fname, argEnd, resId, resTy, emitVal, setRes)
            return
        }

        // Indirect call via function table (first-class function value)
        let calleeTy = body.ReadValue(calleeVal).typeId
        let (pTypes, rTypes) = wasmSignatureOf(calleeTy)
        let typeIdx = mod.internType(pTypes, rTypes)
        for (i in 1u32..argEnd) {
            emitVal(body.Operand(eid, i))
        }
        emitVal(calleeVal)
        f.callIndirect(typeIdx)
        setRes()
    }

    func emitInvoke(
        f: WasmFuncBuilder,
        body: ChirBodyReader,
        eid: ExprId,
        resTy: ChirTypeId,
        emitVal: (ValId) -> Unit,
        setRes: () -> Unit
    ): Unit {
        // Operand 0 = virtual callee ref, Operand 1 = receiver object, operands 2..argEnd = args
        let nOps = body.OperandCount(eid)
        let firstSucc = body.FirstSuccessor(eid)
        let argEnd = if (firstSucc < nOps) { firstSucc } else { nOps }
        let recvId = body.Operand(eid, 1u32)
        let lRecv = f.addLocal(WASM_I32)
        emitVal(recvId); f.localSet(lRecv)
        let lTid = f.addLocal(WASM_I32)
        f.localGet(lRecv); f.i32Load(offset: 0u32); f.localSet(lTid)

        // The Wasm signature filters ABI-compatible calls. Distinct CHIR
        // overloads can lower identically, so use the vtable slot when present.
        let wantParams = Int64(argEnd) - 1
        let wantParamTypes = Array<UInt8>(wantParams, { k =>
            if (k == 0) { WASM_I32 } else { wasmValType(body.ReadValue(body.Operand(eid, UInt32(k + 1))).typeId) }
        })
        let wantRetVoid = isVoidType(resTy)
        let wantRetTy = if (wantRetVoid) { WASM_VOID } else { wasmValType(resTy) }
        let candidates = ArrayList<(Int32, FuncId)>()
        let seenPairs = HashSet<Int64>()
        let calleeVal = body.Operand(eid, 0u32)
        let calleeMeta = body.ReadValue(calleeVal).meta
        var methodName = "$invoke"
        if (calleeMeta != ARENA_INVALID_ID) {
            let method = types.ReadFunction(calleeMeta)
            let rawName = readStr(method.sourceName)
            let payload = body.Payload(eid)
            // ArenaCallPayload word 2 is the invoke overflow strategy.
            let prefix = match (body.WordAt(payload, 2u32)) {
                case 0 => ""
                case 2 => OverflowStrategyPrefix(OverflowStrategy.WRAPPING)
                case 3 => OverflowStrategyPrefix(OverflowStrategy.THROWING)
                case 4 => OverflowStrategyPrefix(OverflowStrategy.SATURATING)
                case _ =>
                    errors.add("invalid invoke overflow strategy")
                    ""
            }
            if (!rawName.isEmpty()) { methodName = prefix + rawName }
            if (method.owner != ARENA_INVALID_ID && body.WordAt(payload, 3u32) != 0) {
                methodName = slotName(methodName, method.owner, body.WordAt(payload, 4u32))
            }
        }
        let results: Array<UInt8> = if (wantRetVoid) { [] } else { [wantRetTy] }
        let key = dispatchKey(methodName, wantParamTypes, results)
        let collectCandidates = { entries: ArrayList<(Int32, FuncId)> =>
            for ((tid, implFid) in entries) {
                let pairKey = (Int64(tid) << 32) | Int64(implFid)
                if (seenPairs.add(pairKey) && funcIndexMap.contains(implFid)) {
                    candidates.add((tid, implFid))
                }
            }
        }
        if (let Some(entries) <- vtableDispatchMap.get(key)) {
            collectCandidates(entries)
        }
        // Closure-converted methods are indexed under a common key because their
        // generated source names are not stable virtual method names.
        if (let Some(entries) <- vtableDispatchMap.get(dispatchKey("$closure", wantParamTypes, results))) {
            collectCandidates(entries)
        }
        if (candidates.isEmpty()) {
            errors.add("unsupported virtual invoke (no matching vtable implementation)")
            if (!wantRetVoid) { emitDefaultConst(f, wasmValType(resTy)); setRes() }
            return
        }
        let lRes = if (!wantRetVoid) { f.addLocal(wasmValType(resTy)) } else { 0u32 }
        f.block()
        for ((tid, implFid) in candidates) {
            f.localGet(lTid); f.i32Const(tid); f.op(0x46u8)
            f.ifOp()
            f.localGet(lRecv)
            for (i in 2u32..argEnd) {
                emitVal(body.Operand(eid, i))
            }
            f.call(funcIndexMap[implFid])
            if (!wantRetVoid) { f.localSet(lRes) }
            // The if is depth 0, so depth 1 exits this block and skips the panic.
            f.br(1u32)
            f.end()
        }
        f.call(rt.fnPanicDefault)
        f.end()
        if (!wantRetVoid) {
            f.localGet(lRes)
            setRes()
        }
    }
}
