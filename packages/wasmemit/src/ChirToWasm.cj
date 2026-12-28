// Direct pure-Cangjie CHIR Arena -> WebAssembly binary emitter.
package cjcj::wasmemit

import std.collection.*
import cjcj::chir.*
import cjcj::utils.OverflowStrategy

public struct WasmEmitOptions {
    public let exportMap: HashMap<String, String> // mangled/source name -> JS export name
    public let enableTailCall: Bool
    public let enableWideArithmetic: Bool
    public let enableFp16: Bool
    public let enableRelaxedSimd: Bool

    public init(
        exportMap!: HashMap<String, String> = HashMap<String, String>(),
        enableTailCall!: Bool = false,
        enableWideArithmetic!: Bool = false,
        enableFp16!: Bool = false,
        enableRelaxedSimd!: Bool = false
    ) {
        this.exportMap = exportMap
        this.enableTailCall = enableTailCall
        this.enableWideArithmetic = enableWideArithmetic
        this.enableFp16 = enableFp16
        this.enableRelaxedSimd = enableRelaxedSimd
    }
}

public struct WasmEmitResult {
    public let ok: Bool
    public let wasmBytes: Array<UInt8>
    public let exportedNames: Array<String>
    public let diagnostics: Array<String>

    public init(ok: Bool, wasmBytes: Array<UInt8>, exportedNames: Array<String>, diagnostics: Array<String>) {
        this.ok = ok
        this.wasmBytes = wasmBytes
        this.exportedNames = exportedNames
        this.diagnostics = diagnostics
    }
}

public func EmitChirPackageToWasm(pkg: ChirArenaPackage, options!: WasmEmitOptions = WasmEmitOptions()): WasmEmitResult {
    return ChirWasmEmitter(pkg.ToWirePackage(), options).Run()
}

public func EmitChirWirePackageToWasm(pkg: ChirArenaWirePackage, options!: WasmEmitOptions = WasmEmitOptions()): WasmEmitResult {
    return ChirWasmEmitter(pkg, options).Run()
}

private struct StructLayout {
    let size: UInt32
    let fieldOffsets: Array<UInt32>
    let fieldTypes: Array<ChirTypeId>
    init(size: UInt32, fieldOffsets: Array<UInt32>, fieldTypes: Array<ChirTypeId>) {
        this.size = size
        this.fieldOffsets = fieldOffsets
        this.fieldTypes = fieldTypes
    }
}

private class ChirWasmEmitter {
    private let pkg: ChirArenaWirePackage
    private let types: ChirTypeReader
    private let opts: WasmEmitOptions
    private let mod = WasmModuleBuilder()
    private let rt: WasmRuntime

    private let errors = ArrayList<String>()
    private let exportedList = ArrayList<String>()

    private let funcIndexMap = HashMap<FuncId, UInt32>()
    private let funcBuilderMap = HashMap<FuncId, WasmFuncBuilder>()
    private let funcBodyMap = HashMap<FuncId, ChirBodyReader>()
    private let funcTableSlot = HashMap<FuncId, UInt32>()
    private let globalIndexMap = HashMap<GlobalId, UInt32>()
    private let defTypeIdMap = HashMap<DefId, Int32>()
    private var nextDefTypeId: Int32 = 1
    private let defLayoutCache = HashMap<DefId, StructLayout>()
    private let stringLiteralCache = HashMap<String, (UInt32, UInt32)>() // (dataOffset, byteLen)
    private let vtableDispatchMap = HashMap<String, ArrayList<(Int32, FuncId)>>() // methodName + Wasm signature -> [(defTypeId, implFuncId)]

    init(pkg: ChirArenaWirePackage, opts: WasmEmitOptions) {
        this.pkg = pkg
        this.types = pkg.types
        this.opts = opts
        this.rt = WasmRuntime(mod)
    }

    func Run(): WasmEmitResult {
        // Assign type IDs to every nominal definition
        for (defId in pkg.definitions) {
            let _ = typeIdOfDef(defId)
        }

        // Index vtable implementations by method name and lowered Wasm signature.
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

        // Allocate globals (each CHIR global holds its address or scalar value)
        for (gid in pkg.globals) {
            let g = types.ReadGlobal(gid)
            let elemTy = stripRef(g.typeId)
            let wty = wasmValType(elemTy)
            let gIdx = mod.addGlobal(WasmGlobalEntry(wty, true))
            globalIndexMap[gid] = gIdx
        }

        // First pass: declare all defined functions in WasmModuleBuilder
        var mainFuncId: Option<FuncId> = None
        var userMainFuncId: Option<FuncId> = None
        for (body in pkg.functions) {
            let fid = body.FunctionId()
            if (body.RootGroup() == ARENA_INVALID_ID) { continue }
            let frow = types.ReadFunction(fid)
            let (params, results) = wasmSignatureOf(frow.signature)
            let (wIdx, fb) = mod.addFunc(params, results)
            funcIndexMap[fid] = wIdx
            funcBuilderMap[fid] = fb
            funcBodyMap[fid] = body
            let slot = mod.addTableFunc(wIdx)
            funcTableSlot[fid] = slot

            let fname = stripAt(readStr(frow.name))
            let sname = readStr(frow.sourceName)
            if (fname == "user.main") {
                userMainFuncId = Some(fid)
            } else if (fname.endsWith("6<main>Hv") || sname == "main") {
                mainFuncId = Some(fid)
            }
            // Register closure-converted / member functions whose param0 is Ref<Class>
            let sigRow = types.ReadType(frow.signature)
            if (sigRow.argLen >= 2u32) {
                let p0 = stripRef(types.TypeArgument(frow.signature, 0u32))
                let p0Row = types.ReadType(p0)
                if (p0Row.defId != ARENA_INVALID_ID) {
                    let dname = stripAt(readStr(types.ReadDefinition(p0Row.defId).name))
                    if (dname.startsWith("$Cl") || frow.isClosureConversionFunc || fname.contains("EL_E")) {
                        let tid = typeIdOfDef(p0Row.defId)
                        indexDispatchCandidate("$closure", tid, fid)
                    }
                }
            }
        }

        // Second pass: emit bodies for all defined functions
        for (body in pkg.functions) {
            let fid = body.FunctionId()
            if (body.RootGroup() == ARENA_INVALID_ID) { continue }
            if (let Some(fb) <- funcBuilderMap.get(fid)) {
                emitFunctionBody(fid, body, fb)
            }
        }

        // Emit wrapper `main() -> i64` that runs package init + user.main
        let chosenMain: Option<FuncId> = match (userMainFuncId) {
            case Some(id) => Some(id)
            case None => mainFuncId
        }
        if (let Some(mid) <- chosenMain) {
            let (wrapIdx, wf) = mod.addFunc([], [WASM_I64])
            if (pkg.literalInit != ARENA_INVALID_ID) {
                if (let Some(wInit) <- funcIndexMap.get(pkg.literalInit)) {
                    wf.call(wInit)
                }
            }
            if (pkg.initFunc != ARENA_INVALID_ID) {
                if (let Some(wInit) <- funcIndexMap.get(pkg.initFunc)) {
                    wf.call(wInit)
                }
            }
            let mrow = types.ReadFunction(mid)
            let (_, mres) = wasmSignatureOf(mrow.signature)
            let wMain = funcIndexMap[mid]
            wf.call(wMain)
            if (mres.isEmpty()) {
                wf.i64Const(0)
            } else if (mres[0] == WASM_I32) {
                wf.op(0xACu8) // i64.extend_i32_s
            } else if (mres[0] == WASM_F64) {
                wf.op(0xB0u8)
            } else if (mres[0] == WASM_F32) {
                wf.op(0xAEu8)
            }
            mod.addExport("main", WASM_EXPORT_FUNC, wrapIdx)
            exportedList.add("main")
        }

        // Export user-requested @JSExport functions (by exact mangled name or source name)
        for (body in pkg.functions) {
            let fid = body.FunctionId()
            if (body.RootGroup() == ARENA_INVALID_ID) { continue }
            let frow = types.ReadFunction(fid)
            let fname = stripAt(readStr(frow.name))
            let sname = readStr(frow.sourceName)
            let wIdx = funcIndexMap[fid]
            if (let Some(exportAs) <- opts.exportMap.get(fname)) {
                mod.addExport(exportAs, WASM_EXPORT_FUNC, wIdx)
                exportedList.add(exportAs)
            } else if (!sname.isEmpty()) {
                if (let Some(exportAs) <- opts.exportMap.get(sname)) {
                    mod.addExport(exportAs, WASM_EXPORT_FUNC, wIdx)
                    exportedList.add(exportAs)
                }
            }
        }

        // Always export linear memory
        mod.addExport("memory", WASM_EXPORT_MEMORY, 0u32)
        exportedList.add("memory")

        rt.finalizeHeapBase()
        if (!errors.isEmpty()) {
            return WasmEmitResult(false, Array<UInt8>(), exportedList.toArray(), errors.toArray())
        }
        return WasmEmitResult(true, mod.finish(), exportedList.toArray(), Array<String>())
    }

    // ---- Type & layout helpers ---------------------------------------------

    private func typeIdOfDef(defId: DefId): Int32 {
        if (let Some(tid) <- defTypeIdMap.get(defId)) { return tid }
        let tid = nextDefTypeId
        nextDefTypeId++
        defTypeIdMap[defId] = tid
        return tid
    }

    private func stripAt(s: String): String {
        if (s.startsWith("@")) { s[1..] } else { s }
    }

    private func readStr(id: StrId): String {
        if (id == ARENA_INVALID_ID) { return "" }
        return types.ReadString(id)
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

    private func indexDispatchCandidate(methodName: String, tid: Int32, implFid: FuncId): Unit {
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

    private func wireTypeKind(raw: UInt8): TypeKind {
        match (raw) {
            case 1u8 => TypeKind.TYPE_INT8
            case 2u8 => TypeKind.TYPE_INT16
            case 3u8 => TypeKind.TYPE_INT32
            case 4u8 => TypeKind.TYPE_INT64
            case 5u8 => TypeKind.TYPE_INT_NATIVE
            case 6u8 => TypeKind.TYPE_UINT8
            case 7u8 => TypeKind.TYPE_UINT16
            case 8u8 => TypeKind.TYPE_UINT32
            case 9u8 => TypeKind.TYPE_UINT64
            case 10u8 => TypeKind.TYPE_UINT_NATIVE
            case 11u8 => TypeKind.TYPE_FLOAT16
            case 12u8 => TypeKind.TYPE_FLOAT32
            case 13u8 => TypeKind.TYPE_FLOAT64
            case 14u8 => TypeKind.TYPE_RUNE
            case 15u8 => TypeKind.TYPE_BOOLEAN
            case 16u8 => TypeKind.TYPE_UNIT
            case 17u8 => TypeKind.TYPE_NOTHING
            case 18u8 => TypeKind.TYPE_VOID
            case 19u8 => TypeKind.TYPE_TUPLE
            case 20u8 => TypeKind.TYPE_STRUCT
            case 21u8 => TypeKind.TYPE_ENUM
            case 22u8 => TypeKind.TYPE_FUNC
            case 23u8 => TypeKind.TYPE_CLASS
            case 24u8 => TypeKind.TYPE_RAWARRAY
            case 25u8 => TypeKind.TYPE_VARRAY
            case 26u8 => TypeKind.TYPE_CPOINTER
            case 27u8 => TypeKind.TYPE_CSTRING
            case 28u8 => TypeKind.TYPE_GENERIC
            case 29u8 => TypeKind.TYPE_REFTYPE
            case 30u8 => TypeKind.TYPE_BOXTYPE
            case 31u8 => TypeKind.TYPE_THIS
            case _ => TypeKind.TYPE_INVALID
        }
    }

    private func typeKind(id: ChirTypeId): TypeKind {
        if (id == ARENA_INVALID_ID) { return TypeKind.TYPE_INVALID }
        return wireTypeKind(types.ReadType(id).kind)
    }

    private func stripRef(id: ChirTypeId): ChirTypeId {
        if (id == ARENA_INVALID_ID) { return id }
        let row = types.ReadType(id)
        let k = wireTypeKind(row.kind)
        if (k == TypeKind.TYPE_REFTYPE && row.argLen > 0u32) {
            return types.TypeArgument(id, 0u32)
        }
        return id
    }

    private func isVoidType(id: ChirTypeId): Bool {
        if (id == ARENA_INVALID_ID) { return true }
        return typeKind(id) == TypeKind.TYPE_VOID
    }

    private func isAggregateValueType(id: ChirTypeId): Bool {
        if (id == ARENA_INVALID_ID) { return false }
        match (typeKind(id)) {
            case TypeKind.TYPE_STRUCT | TypeKind.TYPE_ENUM | TypeKind.TYPE_TUPLE | TypeKind.TYPE_VARRAY => true
            case _ => false
        }
    }

    private func isSignedInt(id: ChirTypeId): Bool {
        match (typeKind(id)) {
            case TypeKind.TYPE_INT8 | TypeKind.TYPE_INT16 | TypeKind.TYPE_INT32 |
                 TypeKind.TYPE_INT64 | TypeKind.TYPE_INT_NATIVE => true
            case _ => false
        }
    }

    private func isUnsignedInt(id: ChirTypeId): Bool {
        match (typeKind(id)) {
            case TypeKind.TYPE_UINT8 | TypeKind.TYPE_UINT16 | TypeKind.TYPE_UINT32 |
                 TypeKind.TYPE_UINT64 | TypeKind.TYPE_UINT_NATIVE | TypeKind.TYPE_RUNE | TypeKind.TYPE_BOOLEAN => true
            case _ => false
        }
    }

    private func isFloat(id: ChirTypeId): Bool {
        match (typeKind(id)) {
            case TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 | TypeKind.TYPE_FLOAT64 => true
            case _ => false
        }
    }

    private func wasmValType(id: ChirTypeId): UInt8 {
        if (id == ARENA_INVALID_ID) { return WASM_I32 }
        match (typeKind(id)) {
            case TypeKind.TYPE_INT64 | TypeKind.TYPE_UINT64 => WASM_I64
            case TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 => WASM_F32
            case TypeKind.TYPE_FLOAT64 => WASM_F64
            case _ => WASM_I32
        }
    }

    private func wasmSignatureOf(funcTyId: ChirTypeId): (Array<UInt8>, Array<UInt8>) {
        if (funcTyId == ARENA_INVALID_ID) { return ([], []) }
        let row = types.ReadType(funcTyId)
        if (row.argLen == 0u32) { return ([], []) }
        let nParams = Int64(row.argLen) - 1
        let params = Array<UInt8>(nParams, { i => wasmValType(types.TypeArgument(funcTyId, UInt32(i))) })
        let retTy = types.TypeArgument(funcTyId, UInt32(nParams))
        let results: Array<UInt8> = if (isVoidType(retTy)) { [] } else { [wasmValType(retTy)] }
        return (params, results)
    }

    private func scalarByteSize(id: ChirTypeId): UInt32 {
        if (id == ARENA_INVALID_ID) { return 4u32 }
        match (typeKind(id)) {
            case TypeKind.TYPE_INT8 | TypeKind.TYPE_UINT8 | TypeKind.TYPE_BOOLEAN => 1u32
            case TypeKind.TYPE_INT16 | TypeKind.TYPE_UINT16 | TypeKind.TYPE_FLOAT16 => 2u32
            case TypeKind.TYPE_INT64 | TypeKind.TYPE_UINT64 | TypeKind.TYPE_FLOAT64 => 8u32
            case _ => 4u32
        }
    }

    private func byteSizeOf(id: ChirTypeId): UInt32 {
        if (id == ARENA_INVALID_ID) { return 4u32 }
        let row = types.ReadType(id)
        match (wireTypeKind(row.kind)) {
            case TypeKind.TYPE_STRUCT | TypeKind.TYPE_CLASS =>
                if (row.defId != ARENA_INVALID_ID) {
                    return layoutOfDef(row.defId).size
                }
                return 8u32
            case TypeKind.TYPE_ENUM =>
                return 32u32 // tag (4) + up to 24 bytes payload
            case TypeKind.TYPE_TUPLE =>
                var off: UInt32 = 0u32
                for (i in 0..row.argLen) {
                    let ft = types.TypeArgument(id, i)
                    let sz = fieldStorageSize(ft)
                    let al = if (sz > 8u32) { 8u32 } else if (sz == 0u32) { 1u32 } else { sz }
                    off = (off + al - 1u32) & (!(al - 1u32))
                    off += sz
                }
                return if (off < 8u32) { 8u32 } else { off }
            case TypeKind.TYPE_BOXTYPE => 16u32
            case TypeKind.TYPE_VARRAY =>
                let elem = if (row.argLen > 0u32) { types.TypeArgument(id, 0u32) } else { ARENA_INVALID_ID }
                return UInt32(row.auxBits) * fieldStorageSize(elem)
            case _ => scalarByteSize(id)
        }
    }

    // Aggregates stored inside another struct/class/tuple are stored as i32 pointers (4 bytes)
    // so Field[i] / GetElementRef[i] / StoreElementRef[i] stay uniform.
    private func fieldStorageSize(id: ChirTypeId): UInt32 {
        if (isAggregateValueType(id)) { return 4u32 }
        return scalarByteSize(id)
    }

    private func layoutOfDef(defId: DefId): StructLayout {
        if (let Some(cached) <- defLayoutCache.get(defId)) { return cached }
        let def = types.ReadDefinition(defId)
        let dname = stripAt(readStr(def.name))
        // Special layout for std.core.Array<T>: [rawPtr: i32 +0, start: i64 +8, len: i64 +16] = 24
        if (dname == "_CNat5ArrayIG_E") {
            let l = StructLayout(24u32, [0u32, 8u32, 16u32], [ARENA_INVALID_ID, ARENA_INVALID_ID, ARENA_INVALID_ID])
            defLayoutCache[defId] = l
            return l
        }
        // Special layout for std.core.String: [myData: i32 +0, start: u32 +4, length: u32 +8] = 12
        if (dname == "_CNat6StringE") {
            let l = StructLayout(12u32, [0u32, 4u32, 8u32], [ARENA_INVALID_ID, ARENA_INVALID_ID, ARENA_INVALID_ID])
            defLayoutCache[defId] = l
            return l
        }
        // Special layout for std.core.StringBuilder: [buf: i32 +0, cap: i32 +4, len: i32 +8] = 16
        if (dname == "_CNat13StringBuilderE") {
            let l = StructLayout(16u32, [0u32, 4u32, 8u32], [ARENA_INVALID_ID, ARENA_INVALID_ID, ARENA_INVALID_ID])
            defLayoutCache[defId] = l
            return l
        }

        let offsets = ArrayList<UInt32>()
        let ftypes = ArrayList<ChirTypeId>()
        // Class objects start with 4-byte typeId header at offset 0
        var off: UInt32 = if (def.kind == 2u8) { 4u32 } else { 0u32 }

        // Include superclass fields if class inherits from a user class
        if (def.kind == 2u8 && def.superClass != ARENA_INVALID_ID) {
            let superTy = stripRef(def.superClass)
            let superRow = types.ReadType(superTy)
            if (superRow.defId != ARENA_INVALID_ID && superRow.defId != defId) {
                let superName = stripAt(readStr(types.ReadDefinition(superRow.defId).name))
                if (superName != "_CNat6ObjectE") {
                    let sl = layoutOfDef(superRow.defId)
                    for (i in 0..sl.fieldOffsets.size) {
                        offsets.add(sl.fieldOffsets[i])
                        ftypes.add(sl.fieldTypes[i])
                    }
                    off = sl.size
                }
            }
        }

        for (i in 0..def.members.len) {
            let m = types.ReadMember(types.DeclarationIdAt(def.members, i))
            let sz = fieldStorageSize(m.typeId)
            let al = if (sz > 8u32) { 8u32 } else if (sz == 0u32) { 1u32 } else { sz }
            off = (off + al - 1u32) & (!(al - 1u32))
            offsets.add(off)
            ftypes.add(m.typeId)
            off += sz
        }
        let total = if (off < 8u32) { 8u32 } else { (off + 7u32) & (!7u32) }
        let layout = StructLayout(total, offsets.toArray(), ftypes.toArray())
        defLayoutCache[defId] = layout
        return layout
    }

    private func fieldOffsetAndType(aggTyId: ChirTypeId, idx: Int64): (UInt32, ChirTypeId) {
        let baseTy = stripRef(aggTyId)
        let row = types.ReadType(baseTy)
        match (wireTypeKind(row.kind)) {
            case TypeKind.TYPE_STRUCT | TypeKind.TYPE_CLASS =>
                if (row.defId != ARENA_INVALID_ID) {
                    let l = layoutOfDef(row.defId)
                    if (idx >= 0 && idx < l.fieldOffsets.size) {
                        return (l.fieldOffsets[idx], l.fieldTypes[idx])
                    }
                }
                return (UInt32(idx * 8), ARENA_INVALID_ID)
            case TypeKind.TYPE_ENUM =>
                // Field 0 = tag (offset 0), Field 1+ = payload at offset 8 + (idx-1)*8
                if (idx == 0) { return (0u32, ARENA_INVALID_ID) }
                return (UInt32(8 + (idx - 1) * 8), ARENA_INVALID_ID)
            case TypeKind.TYPE_TUPLE =>
                var off: UInt32 = 0u32
                for (i in 0..Int64(row.argLen)) {
                    let ft = types.TypeArgument(baseTy, UInt32(i))
                    let sz = fieldStorageSize(ft)
                    let al = if (sz > 8u32) { 8u32 } else if (sz == 0u32) { 1u32 } else { sz }
                    off = (off + al - 1u32) & (!(al - 1u32))
                    if (i == idx) { return (off, ft) }
                    off += sz
                }
                return (off, ARENA_INVALID_ID)
            case _ =>
                return (UInt32(idx * 8), ARENA_INVALID_ID)
        }
    }

    private func internStringData(s: String): (UInt32, UInt32) {
        if (let Some(hit) <- stringLiteralCache.get(s)) { return hit }
        let bytes = s.toArray()
        let off = mod.addData(bytes, align: 1u32)
        let res = (off, UInt32(bytes.size))
        stringLiteralCache[s] = res
        return res
    }

    // ---- Function body emission --------------------------------------------

    private func emitFunctionBody(fid: FuncId, body: ChirBodyReader, f: WasmFuncBuilder): Unit {
        let frow = types.ReadFunction(fid)
        let (_, retWasmTypes) = wasmSignatureOf(frow.signature)
        let rootId = body.RootGroup()
        let root = body.ReadGroup(rootId)

        // Map CHIR ValId -> Wasm local index
        let valToLocal = HashMap<ValId, UInt32>()
        let params = ArenaSpan(start: root.paramStart, len: root.paramLen)
        for (i in 0..params.len) {
            let pid = body.IdAt(params, i)
            valToLocal[pid] = i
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
            if (!retWasmTypes.isEmpty()) { emitDefaultConst(f, retWasmTypes[0]) }
            return
        }

        // Pre-allocate locals for every instruction result in all blocks
        for (bid in blockOrder) {
            let blk = body.ReadBlock(bid)
            var eid = blk.firstExpr
            while (eid != ARENA_INVALID_ID) {
                let erow = body.ReadExpr(eid)
                if (erow.result != ARENA_INVALID_ID && !valToLocal.contains(erow.result)) {
                    let vty = body.ReadValue(erow.result).typeId
                    if (!isVoidType(vty)) {
                        valToLocal[erow.result] = f.addLocal(wasmValType(vty))
                    }
                }
                eid = body.ReadLink(eid).next
            }
        }

        // Helper: load a ValId onto Wasm stack
        let emitVal: (ValId) -> Unit = { vid =>
            if (vid == ARENA_INVALID_ID) {
                f.i32Const(0)
            } else {
                let tag = ArenaValueTag(vid)
                let vrow = body.ReadValue(vid)
                match (tag) {
                    case 2u8 => // ARENA_LITERAL
                        emitConstant(f, vrow.meta)
                    case 3u8 => // ARENA_GLOBAL
                        // A global value in CHIR has type Ref<T>; when used in Load/Store we handle specially,
                        // otherwise return global value.
                        if (let Some(gIdx) <- globalIndexMap.get(vrow.meta)) {
                            f.globalGet(gIdx)
                        } else {
                            emitDefaultConst(f, wasmValType(vrow.typeId))
                        }
                    case 4u8 => // ARENA_FUNCTION
                        let slot = funcTableSlot.get(vrow.meta) ?? 0u32
                        f.i32Const(Int32(slot))
                    case _ =>
                        if (let Some(lIdx) <- valToLocal.get(vid)) {
                            f.localGet(lIdx)
                        } else {
                            emitDefaultConst(f, wasmValType(vrow.typeId))
                        }
                }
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

        // Fallback return for Wasm validator after loop
        if (!retWasmTypes.isEmpty()) {
            emitDefaultConst(f, retWasmTypes[0])
        }
    }

    private func emitDefaultConst(f: WasmFuncBuilder, wty: UInt8): Unit {
        if (wty == WASM_I64) { f.i64Const(0) }
        else if (wty == WASM_F32) { f.f32Const(0.0f32) }
        else if (wty == WASM_F64) { f.f64Const(0.0) }
        else { f.i32Const(0) }
    }

    private func emitConstant(f: WasmFuncBuilder, constId: ConstId): Unit {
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
                    f.i32Const(Int32(BCHIRCellFromUInt64(c.bits) & 0xFFFF_FFFF))
                }
            case 3u8 => // FLOAT
                let wty = wasmValType(c.typeId)
                let fv = Float64.fromBits(c.bits)
                if (wty == WASM_F32) { f.f32Const(Float32(fv)) }
                else { f.f64ConstBits(c.bits) }
            case 4u8 => // RUNE
                f.i32Const(Int32(c.bits & 0xFFFF_FFFFu64))
            case 5u8 => // STRING
                let strVal = types.ReadString(UInt32(c.bits))
                let (off, len) = internStringData(strVal)
                f.i32Const(Int32(off))
                f.i32Const(Int32(len))
                f.call(rt.fnStrNew)
            case _ => // UNIT / other
                f.i32Const(0)
        }
    }

    private func blockTargetIndex(body: ChirBodyReader, blkValId: ValId, blockIdxMap: HashMap<BlockId, Int32>): Int32 {
        let bid = body.ReadValue(blkValId).meta
        return blockIdxMap.get(bid) ?? 0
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
                        f.i32Const(Int32(BCHIRCellFromUInt64(caseVal) & 0xFFFF_FFFF))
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
                        emitDefaultConst(f, retWasmTypes[0])
                    }
                }
                f.returnOp()
            case ExprKind.RAISE_EXCEPTION =>
                f.call(rt.fnPanicDefault)
                f.unreachable()
            case ExprKind.TRY_APPLY | ExprKind.TRY_INVOKE | ExprKind.TRY_INVOKESTATIC |
                 ExprKind.TRY_ADD | ExprKind.TRY_SUB | ExprKind.TRY_MUL | ExprKind.TRY_DIV |
                 ExprKind.TRY_MOD | ExprKind.TRY_NEG | ExprKind.TRY_EXP |
                 ExprKind.TRY_LSHIFT | ExprKind.TRY_RSHIFT | ExprKind.TRY_NUMERIC_CAST |
                 ExprKind.TRY_INTRINSIC | ExprKind.TRY_ALLOCATE | ExprKind.TRY_RAW_ARRAY_ALLOCATE =>
                // Execute the underlying non-throwing operation, then jump to normal successor
                let nonTry = nonTryEquivalent(kind)
                emitExpr(f, body, eid, nonTry, HashMap<ValId, UInt32>(), emitVal, storeResultTo: body.ReadExpr(eid).result,
                    allLocals: None)
                let normalTarget = blockTargetIndex(body, body.Operand(eid, firstSucc), blockIdxMap)
                f.i32Const(normalTarget); f.localSet(lBb)
                f.br(loopDepth)
            case _ =>
                errors.add("unsupported CHIR terminator: " + ExprKindName(kind))
                f.unreachable()
        }
    }

    private func nonTryEquivalent(kind: ExprKind): ExprKind {
        match (kind) {
            case ExprKind.TRY_APPLY => ExprKind.APPLY
            case ExprKind.TRY_INVOKE => ExprKind.INVOKE
            case ExprKind.TRY_INVOKESTATIC => ExprKind.INVOKESTATIC
            case ExprKind.TRY_ADD => ExprKind.ADD
            case ExprKind.TRY_SUB => ExprKind.SUB
            case ExprKind.TRY_MUL => ExprKind.MUL
            case ExprKind.TRY_DIV => ExprKind.DIV
            case ExprKind.TRY_MOD => ExprKind.MOD
            case ExprKind.TRY_NEG => ExprKind.NEG
            case ExprKind.TRY_EXP => ExprKind.EXP
            case ExprKind.TRY_LSHIFT => ExprKind.LSHIFT
            case ExprKind.TRY_RSHIFT => ExprKind.RSHIFT
            case ExprKind.TRY_NUMERIC_CAST => ExprKind.NUMERIC_CAST
            case ExprKind.TRY_INTRINSIC => ExprKind.INTRINSIC
            case ExprKind.TRY_ALLOCATE => ExprKind.ALLOCATE
            case ExprKind.TRY_RAW_ARRAY_ALLOCATE => ExprKind.RAW_ARRAY_ALLOCATE
            case _ => kind
        }
    }

    private func emitLoadScalar(f: WasmFuncBuilder, elemTy: ChirTypeId, offset!: UInt32 = 0u32): Unit {
        match (typeKind(elemTy)) {
            case TypeKind.TYPE_INT8 => f.i32Load8S(offset: offset)
            case TypeKind.TYPE_UINT8 | TypeKind.TYPE_BOOLEAN => f.i32Load8U(offset: offset)
            case TypeKind.TYPE_INT16 => f.i32Load16S(offset: offset)
            case TypeKind.TYPE_UINT16 => f.i32Load16U(offset: offset)
            case TypeKind.TYPE_INT64 | TypeKind.TYPE_UINT64 => f.i64Load(offset: offset)
            case TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 => f.f32Load(offset: offset)
            case TypeKind.TYPE_FLOAT64 => f.f64Load(offset: offset)
            case _ => f.i32Load(offset: offset)
        }
    }

    private func emitStoreScalar(f: WasmFuncBuilder, elemTy: ChirTypeId, offset!: UInt32 = 0u32): Unit {
        match (typeKind(elemTy)) {
            case TypeKind.TYPE_INT8 | TypeKind.TYPE_UINT8 | TypeKind.TYPE_BOOLEAN => f.i32Store8(offset: offset)
            case TypeKind.TYPE_INT16 | TypeKind.TYPE_UINT16 => f.i32Store16(offset: offset)
            case TypeKind.TYPE_INT64 | TypeKind.TYPE_UINT64 => f.i64Store(offset: offset)
            case TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 => f.f32Store(offset: offset)
            case TypeKind.TYPE_FLOAT64 => f.f64Store(offset: offset)
            case _ => f.i32Store(offset: offset)
        }
    }

    private func emitExpr(
        f: WasmFuncBuilder,
        body: ChirBodyReader,
        eid: ExprId,
        kind: ExprKind,
        valToLocal: HashMap<ValId, UInt32>,
        emitVal: (ValId) -> Unit,
        storeResultTo!: ValId = ARENA_INVALID_ID,
        allLocals!: Option<HashMap<ValId, UInt32>> = None
    ): Unit {
        let erow = body.ReadExpr(eid)
        let resId = if (storeResultTo != ARENA_INVALID_ID) { storeResultTo } else { erow.result }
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

        match (kind) {
            case ExprKind.DEBUGEXPR | ExprKind.START_REGION | ExprKind.END_REGION =>
                if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) {
                    f.i32Const(0); setRes()
                }

            case ExprKind.CONSTANT =>
                let op0 = body.Operand(eid, 0u32)
                emitVal(op0)
                setRes()

            case ExprKind.ALLOCATE =>
                let allocTy = UInt32(body.WordAt(body.Payload(eid), 0u32))
                let sz = byteSizeOf(allocTy)
                f.i32Const(Int32(sz))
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
                let ptrVal = body.Operand(eid, 0u32)
                if (ArenaValueTag(ptrVal) == 3u8) { // ARENA_GLOBAL
                    let gid = body.ReadValue(ptrVal).meta
                    if (let Some(gIdx) <- globalIndexMap.get(gid)) {
                        f.globalGet(gIdx)
                    } else {
                        emitDefaultConst(f, wasmValType(resTy))
                    }
                    setRes()
                } else if (isAggregateValueType(resTy)) {
                    // Copy aggregate bytes to preserve value semantics
                    let sz = byteSizeOf(resTy)
                    let lCopy = f.addLocal(WASM_I32)
                    f.i32Const(Int32(sz)); f.call(rt.fnAlloc); f.localTee(lCopy)
                    emitVal(ptrVal)
                    f.i32Const(Int32(sz))
                    f.memoryCopy()
                    f.localGet(lCopy)
                    setRes()
                } else {
                    emitVal(ptrVal)
                    emitLoadScalar(f, resTy)
                    setRes()
                }

            case ExprKind.STORE =>
                let valId = body.Operand(eid, 0u32)
                let dstId = body.Operand(eid, 1u32)
                let valTy = body.ReadValue(valId).typeId
                if (ArenaValueTag(dstId) == 3u8) { // ARENA_GLOBAL
                    let gid = body.ReadValue(dstId).meta
                    if (let Some(gIdx) <- globalIndexMap.get(gid)) {
                        emitVal(valId)
                        f.globalSet(gIdx)
                    }
                } else if (isAggregateValueType(valTy)) {
                    let sz = byteSizeOf(valTy)
                    emitVal(dstId)
                    emitVal(valId)
                    f.i32Const(Int32(sz))
                    f.memoryCopy()
                } else {
                    emitVal(dstId)
                    emitVal(valId)
                    emitStoreScalar(f, valTy)
                }
                if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) {
                    f.i32Const(0); setRes()
                }

            case ExprKind.GET_ELEMENT_REF =>
                let baseId = body.Operand(eid, 0u32)
                var curTy = body.ReadValue(baseId).typeId
                let payload = body.Payload(eid)
                emitVal(baseId)
                for (i in 0..payload.len) {
                    let idx = Int64(body.WordAt(payload, i))
                    let (off, fty) = fieldOffsetAndType(curTy, idx)
                    if (off != 0u32) {
                        f.i32Const(Int32(off)); f.op(0x6Au8)
                    }
                    if (i + 1u32 < payload.len && isAggregateValueType(fty)) {
                        f.i32Load()
                    }
                    curTy = fty
                }
                setRes()

            case ExprKind.STORE_ELEMENT_REF =>
                let valId = body.Operand(eid, 0u32)
                let baseId = body.Operand(eid, 1u32)
                var curTy = body.ReadValue(baseId).typeId
                let payload = body.Payload(eid)
                emitVal(baseId)
                for (i in 0..payload.len) {
                    let idx = Int64(body.WordAt(payload, i))
                    let (off, fty) = fieldOffsetAndType(curTy, idx)
                    if (off != 0u32) {
                        f.i32Const(Int32(off)); f.op(0x6Au8)
                    }
                    if (i + 1u32 < payload.len && isAggregateValueType(fty)) {
                        f.i32Load()
                    }
                    curTy = fty
                }
                let valTy = body.ReadValue(valId).typeId
                emitVal(valId)
                emitStoreScalar(f, valTy)
                if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) {
                    f.i32Const(0); setRes()
                }

            case ExprKind.FIELD =>
                let baseId = body.Operand(eid, 0u32)
                var curTy = body.ReadValue(baseId).typeId
                let payload = body.Payload(eid)
                emitVal(baseId)
                for (i in 0..payload.len) {
                    let idx = Int64(body.WordAt(payload, i))
                    let (off, fty) = fieldOffsetAndType(curTy, idx)
                    if (off != 0u32) {
                        f.i32Const(Int32(off)); f.op(0x6Au8)
                    }
                    if (i + 1u32 < payload.len) {
                        f.i32Load()
                    } else {
                        emitLoadScalar(f, resTy)
                    }
                    curTy = fty
                }
                setRes()

            case ExprKind.TUPLE =>
                let nOps = body.OperandCount(eid)
                let sz = byteSizeOf(resTy)
                let lPtr = f.addLocal(WASM_I32)
                f.i32Const(Int32(sz)); f.call(rt.fnAlloc); f.localSet(lPtr)
                // For Enum constructors (TUPLE with result type Enum), operand 0 is the tag
                if (typeKind(resTy) == TypeKind.TYPE_ENUM) {
                    for (i in 0..nOps) {
                        let opId = body.Operand(eid, i)
                        let opTy = body.ReadValue(opId).typeId
                        let off: UInt32 = if (i == 0u32) { 0u32 } else { UInt32(8 + Int64(i - 1u32) * 8) }
                        f.localGet(lPtr)
                        emitVal(opId)
                        emitStoreScalar(f, opTy, offset: off)
                    }
                } else {
                    for (i in 0..nOps) {
                        let opId = body.Operand(eid, i)
                        let opTy = body.ReadValue(opId).typeId
                        let (off, _) = fieldOffsetAndType(resTy, Int64(i))
                        f.localGet(lPtr)
                        emitVal(opId)
                        emitStoreScalar(f, opTy, offset: off)
                    }
                }
                f.localGet(lPtr)
                setRes()

            case ExprKind.NEG =>
                let op0 = body.Operand(eid, 0u32)
                let ty = body.ReadValue(op0).typeId
                let wty = wasmValType(ty)
                if (wty == WASM_F64) { emitVal(op0); f.op(0x9Au8) }
                else if (wty == WASM_F32) { emitVal(op0); f.op(0x8Cu8) }
                else if (wty == WASM_I64) { f.i64Const(0); emitVal(op0); f.op(0x7Du8) }
                else { f.i32Const(0); emitVal(op0); f.op(0x6Bu8) }
                setRes()

            case ExprKind.NOT =>
                emitVal(body.Operand(eid, 0u32))
                f.op(0x45u8) // i32.eqz
                setRes()

            case ExprKind.BITNOT =>
                let op0 = body.Operand(eid, 0u32)
                let wty = wasmValType(body.ReadValue(op0).typeId)
                emitVal(op0)
                if (wty == WASM_I64) { f.i64Const(-1); f.op(0x85u8) }
                else { f.i32Const(-1); f.op(0x73u8) }
                setRes()

            case ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.DIV | ExprKind.MOD |
                 ExprKind.LSHIFT | ExprKind.RSHIFT | ExprKind.BITAND | ExprKind.BITOR | ExprKind.BITXOR |
                 ExprKind.LT | ExprKind.GT | ExprKind.LE | ExprKind.GE | ExprKind.EQUAL | ExprKind.NOTEQUAL |
                 ExprKind.AND | ExprKind.OR =>
                emitBinaryOp(f, body, eid, kind, emitVal)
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
                f.i32Const(16); f.call(rt.fnAlloc); f.localTee(lBox)
                emitVal(valId)
                emitStoreScalar(f, valTy, offset: 8u32)
                f.localGet(lBox)
                setRes()

            case ExprKind.UNBOX_TO_VALUE =>
                let boxId = body.Operand(eid, 0u32)
                emitVal(boxId)
                emitLoadScalar(f, resTy, offset: 8u32)
                setRes()

            case ExprKind.UNBOX_TO_REF =>
                let boxId = body.Operand(eid, 0u32)
                emitVal(boxId)
                f.i32Const(8); f.op(0x6Au8)
                setRes()

            case ExprKind.INSTANCEOF =>
                let objId = body.Operand(eid, 0u32)
                let targetTy = stripRef(UInt32(body.WordAt(body.Payload(eid), 0u32)))
                let trow = types.ReadType(targetTy)
                let expectedTid: Int32 = if (trow.defId != ARENA_INVALID_ID) { typeIdOfDef(trow.defId) } else { 0i32 }
                emitVal(objId)
                f.i32Load(offset: 0u32)
                f.i32Const(expectedTid)
                f.op(0x46u8) // i32.eq
                setRes()

            case ExprKind.RAW_ARRAY_ALLOCATE =>
                let elemTy = UInt32(body.WordAt(body.Payload(eid), 0u32))
                let lenId = body.Operand(eid, 0u32)
                emitVal(lenId)
                if (wasmValType(body.ReadValue(lenId).typeId) == WASM_I32) { f.op(0xACu8) }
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
                var i = 1u32
                while (i < nOps) {
                    let elemId = body.Operand(eid, i)
                    f.localGet(lArr)
                    f.i32Const(Int32(8u32 + (i - 1u32) * elemSz)); f.op(0x6Au8)
                    emitVal(elemId)
                    emitStoreScalar(f, elemTy)
                    i++
                }
                if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }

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
                if (wasmValType(body.ReadValue(lenId).typeId) == WASM_I64) { f.op(0xA7u8) }
                f.localSet(lLen)
                f.i32Const(0); f.localSet(lIdx)
                f.block(); f.loop()
                f.localGet(lIdx); f.localGet(lLen); f.op(0x4Eu8); f.brIf(1u32)
                f.localGet(lArr); f.i32Const(8); f.op(0x6Au8)
                f.localGet(lIdx); f.i32Const(Int32(elemSz)); f.op(0x6Cu8); f.op(0x6Au8)
                emitVal(valId)
                emitStoreScalar(f, valTy)
                f.localGet(lIdx); f.i32Const(1); f.op(0x6Au8); f.localSet(lIdx)
                f.br(0u32)
                f.end(); f.end()
                if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }

            case ExprKind.APPLY =>
                emitApply(f, body, eid, resId, resTy, emitVal, setRes)

            case ExprKind.INVOKE =>
                emitInvoke(f, body, eid, resId, resTy, emitVal, setRes)

            case ExprKind.INTRINSIC =>
                emitIntrinsic(f, body, eid, resId, resTy, emitVal, setRes)

            case _ =>
                errors.add("unsupported CHIR expression: " + ExprKindName(kind))
                if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) {
                    emitDefaultConst(f, wasmValType(resTy)); setRes()
                }
        }
    }

    private func emitBinaryOp(f: WasmFuncBuilder, body: ChirBodyReader, eid: ExprId, kind: ExprKind, emitVal: (ValId) -> Unit): Unit {
        let a = body.Operand(eid, 0u32)
        let b = body.Operand(eid, 1u32)
        let ty = body.ReadValue(a).typeId
        let wty = wasmValType(ty)
        let signed = isSignedInt(ty)
        emitVal(a)
        emitVal(b)
        if (wty == WASM_F64) {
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
            match (kind) {
                case ExprKind.ADD => f.op(0x7Cu8)
                case ExprKind.SUB => f.op(0x7Du8)
                case ExprKind.MUL => f.op(0x7Eu8)
                case ExprKind.DIV => f.op(if (signed) { 0x7Fu8 } else { 0x80u8 })
                case ExprKind.MOD => f.op(if (signed) { 0x81u8 } else { 0x82u8 })
                case ExprKind.BITAND => f.op(0x83u8)
                case ExprKind.BITOR => f.op(0x84u8)
                case ExprKind.BITXOR => f.op(0x85u8)
                case ExprKind.LSHIFT => f.op(0x86u8)
                case ExprKind.RSHIFT => f.op(if (signed) { 0x87u8 } else { 0x88u8 })
                case ExprKind.EQUAL => f.op(0x51u8)
                case ExprKind.NOTEQUAL => f.op(0x52u8)
                case ExprKind.LT => f.op(if (signed) { 0x53u8 } else { 0x54u8 })
                case ExprKind.GT => f.op(if (signed) { 0x55u8 } else { 0x56u8 })
                case ExprKind.LE => f.op(if (signed) { 0x57u8 } else { 0x58u8 })
                case ExprKind.GE => f.op(if (signed) { 0x59u8 } else { 0x5Au8 })
                case _ => errors.add("unsupported i64 binop: " + ExprKindName(kind))
            }
        } else {
            match (kind) {
                case ExprKind.ADD => f.op(0x6Au8)
                case ExprKind.SUB => f.op(0x6Bu8)
                case ExprKind.MUL => f.op(0x6Cu8)
                case ExprKind.DIV => f.op(if (signed) { 0x6Du8 } else { 0x6Eu8 })
                case ExprKind.MOD => f.op(if (signed) { 0x6Fu8 } else { 0x70u8 })
                case ExprKind.BITAND | ExprKind.AND => f.op(0x71u8)
                case ExprKind.BITOR | ExprKind.OR => f.op(0x72u8)
                case ExprKind.BITXOR => f.op(0x73u8)
                case ExprKind.LSHIFT => f.op(0x74u8)
                case ExprKind.RSHIFT => f.op(if (signed) { 0x75u8 } else { 0x76u8 })
                case ExprKind.EQUAL => f.op(0x46u8)
                case ExprKind.NOTEQUAL => f.op(0x47u8)
                case ExprKind.LT => f.op(if (signed) { 0x48u8 } else { 0x49u8 })
                case ExprKind.GT => f.op(if (signed) { 0x4Au8 } else { 0x4Bu8 })
                case ExprKind.LE => f.op(if (signed) { 0x4Cu8 } else { 0x4Du8 })
                case ExprKind.GE => f.op(if (signed) { 0x4Eu8 } else { 0x4Fu8 })
                case _ => errors.add("unsupported i32 binop: " + ExprKindName(kind))
            }
        }
    }

    private func emitNumericCast(f: WasmFuncBuilder, body: ChirBodyReader, eid: ExprId, dstTy: ChirTypeId, emitVal: (ValId) -> Unit): Unit {
        let srcId = body.Operand(eid, 0u32)
        let srcTy = body.ReadValue(srcId).typeId
        let sw = wasmValType(srcTy)
        let dw = wasmValType(dstTy)
        let sSigned = isSignedInt(srcTy)
        let dSigned = isSignedInt(dstTy)
        emitVal(srcId)
        if (sw == dw) { return }
        if (sw == WASM_I32 && dw == WASM_I64) { f.op(if (sSigned) { 0xACu8 } else { 0xADu8 }) }
        else if (sw == WASM_I64 && dw == WASM_I32) { f.op(0xA7u8) }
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

    private func emitApply(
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
                var i = 1u32
                while (i < argEnd) {
                    emitVal(body.Operand(eid, i))
                    i++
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
        var i = 1u32
        while (i < argEnd) {
            emitVal(body.Operand(eid, i))
            i++
        }
        emitVal(calleeVal)
        f.callIndirect(typeIdx)
        setRes()
    }

    private func emitInvoke(
        f: WasmFuncBuilder,
        body: ChirBodyReader,
        eid: ExprId,
        resId: ValId,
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
        let key = dispatchKey(methodName, wantParamTypes,
            if (wantRetVoid) { [] } else { [wantRetTy] })
        let collectCandidates = { entries: ArrayList<(Int32, FuncId)> =>
            for ((tid, implFid) in entries) {
                let pairKey = (Int64(tid) << 32) | Int64(implFid)
                if (seenPairs.add(pairKey) && funcIndexMap.get(implFid).isSome()) {
                    candidates.add((tid, implFid))
                }
            }
        }
        if (let Some(entries) <- vtableDispatchMap.get(key)) {
            collectCandidates(entries)
        }
        // Closure-converted methods are indexed under a common key because their
        // generated source names are not stable virtual method names.
        if (let Some(entries) <- vtableDispatchMap.get(dispatchKey("$closure", wantParamTypes,
            if (wantRetVoid) { [] } else { [wantRetTy] }))) {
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
            var i = 2u32
            while (i < argEnd) {
                emitVal(body.Operand(eid, i))
                i++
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

    private func emitExternalCall(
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

        // Package init / literal init stubs for imported std packages
        if (fname.startsWith("_CGP") || fname.startsWith("_CGV")) {
            if (resId != ARENA_INVALID_ID && !isVoidType(resTy)) { f.i32Const(0); setRes() }
            return
        }
        // Object.<init> & Exception.<init>: return `this`
        if (fname == "_CNat6Object6<init>Hv" || (fname.contains("Exception") && fname.contains("<init>")) ||
            (fname.contains("Error") && fname.contains("<init>"))) {
            if (argCount >= 1) { emitVal(body.Operand(eid, 1u32)) } else { f.i32Const(0) }
            setRes()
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
            emitVal(body.Operand(eid, 1u32)); f.i32Load(offset: 8u32); f.op(0xACu8)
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
            emitVal(s); f.i32Load(offset: 0u32); f.i32Const(8); f.op(0x6Au8)
            emitVal(s); f.i32Load(offset: 4u32); f.op(0x6Au8)
            emitVal(idx); f.op(0xA7u8); f.op(0x6Au8)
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
            f.localGet(lIdx); f.localGet(lLen32); f.op(0x4Eu8); f.brIf(1u32)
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
        if (fname == "_CNat5ArrayIG_EixHl" || fname == "_CNat5ArrayIG_E12getUncheckedHl") {
            let pArr = body.Operand(eid, 1u32)
            let pIdx = body.Operand(eid, 2u32)
            let elemSz = fieldStorageSize(resTy)
            emitVal(pArr); f.i32Load(offset: 0u32); f.i32Const(8); f.op(0x6Au8)
            emitVal(pArr); f.i64Load(offset: 8u32); emitVal(pIdx); f.op(0x7Cu8)
            f.op(0xA7u8); f.i32Const(Int32(elemSz)); f.op(0x6Cu8); f.op(0x6Au8)
            emitLoadScalar(f, resTy)
            setRes(); return
        }
        if (fname == "_CNat5ArrayIG_EixHlG_" || fname == "_CNat5ArrayIG_E12setUncheckedHlG_") {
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

    private func emitIntrinsic(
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
                f.op(0xACu8) // i64.extend_i32_s
                setRes()
            case IntrinsicKind.ARRAY_GET | IntrinsicKind.ARRAY_GET_UNCHECKED =>
                let arrId = body.Operand(eid, 0u32)
                let idxId = body.Operand(eid, 1u32)
                let elemSz = fieldStorageSize(resTy)
                emitVal(arrId); f.i32Const(8); f.op(0x6Au8)
                emitVal(idxId)
                if (wasmValType(body.ReadValue(idxId).typeId) == WASM_I64) { f.op(0xA7u8) }
                f.i32Const(Int32(elemSz)); f.op(0x6Cu8); f.op(0x6Au8)
                emitLoadScalar(f, resTy)
                setRes()
            case IntrinsicKind.ARRAY_SET | IntrinsicKind.ARRAY_SET_UNCHECKED =>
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
                emitVal(a)
                if (wty == WASM_F64) { f.op(0x99u8) }
                else if (wty == WASM_F32) { f.op(0x8Bu8) }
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
