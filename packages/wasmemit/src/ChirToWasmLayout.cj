package cjcj::wasmemit

import std.collection.*
import cjcj::chir.*

struct StructLayout {
    let size: UInt32
    let fieldOffsets: Array<UInt32>
    let fieldTypes: Array<ChirTypeId>
    init(size: UInt32, fieldOffsets: Array<UInt32>, fieldTypes: Array<ChirTypeId>) {
        this.size = size
        this.fieldOffsets = fieldOffsets
        this.fieldTypes = fieldTypes
    }
}

extend ChirWasmEmitter {
    func indexDefinitions(): Unit {
        // Assign type IDs to every nominal definition, collect subtype hierarchy (W4),
        // and compute enum payload capacities (W3).
        for (defId in pkg.definitions) {
            let _ = typeIdOfDef(defId)
            let def = types.ReadDefinition(defId)
            let subjectDef = if (def.extendedType != ARENA_INVALID_ID) {
                types.ReadType(stripRef(def.extendedType)).defId
            } else {
                defId
            }
            if (subjectDef != ARENA_INVALID_ID) {
                if (def.superClass != ARENA_INVALID_ID) {
                    let pDef = types.ReadType(stripRef(def.superClass)).defId
                    if (pDef != ARENA_INVALID_ID) { recordSubtype(pDef, subjectDef) }
                }
                for (pi in 0..def.parents.len) {
                    let pDef = types.ReadType(stripRef(types.DeclarationIdAt(def.parents, pi))).defId
                    if (pDef != ARENA_INVALID_ID) { recordSubtype(pDef, subjectDef) }
                }
                for (ei in 0..def.extendInterfaces.len) {
                    let pDef = types.ReadType(stripRef(types.DeclarationIdAt(def.extendInterfaces, ei))).defId
                    if (pDef != ARENA_INVALID_ID) { recordSubtype(pDef, subjectDef) }
                }
                for (vi in 0..def.vtables.len) {
                    let vt = types.ReadVTable(types.DeclarationIdAt(def.vtables, vi))
                    if (vt.parent != ARENA_INVALID_ID) {
                        let pDef = types.ReadType(stripRef(vt.parent)).defId
                        if (pDef != ARENA_INVALID_ID) { recordSubtype(pDef, subjectDef) }
                    }
                }
            }
            if (def.kind == 3u8 || (def.typeId != ARENA_INVALID_ID && typeKind(def.typeId) == TypeKind.TYPE_ENUM)) {
                var maxP: UInt32 = 0u32
                for (ci in 0..def.constructors.len) {
                    let ctor = types.ReadEnumConstructor(types.DeclarationIdAt(def.constructors, ci))
                    if (ctor.payloadTypes.len > maxP) { maxP = ctor.payloadTypes.len }
                }
                recordEnumPayloadCount(defId, maxP)
            }
        }
        // Also scan TUPLE expressions producing enums so hand-built CHIR without
        // populated DefSlot.constructors still gets exact payload sizing.
        for (body in pkg.functions) {
            let rootId = body.RootGroup()
            if (rootId == ARENA_INVALID_ID) { continue }
            let root = body.ReadGroup(rootId)
            let blocksSpan = ArenaSpan(start: root.blockStart, len: root.blockLen)
            for (bi in 0..blocksSpan.len) {
                let blk = body.ReadBlock(body.IdAt(blocksSpan, bi))
                var eid = blk.firstExpr
                while (eid != ARENA_INVALID_ID) {
                    let erow = body.ReadExpr(eid)
                    if (ArenaExprKind(erow.kind) == ExprKind.TUPLE && erow.result != ARENA_INVALID_ID) {
                        let rTy = body.ReadValue(erow.result).typeId
                        if (typeKind(rTy) == TypeKind.TYPE_ENUM) {
                            let rDef = types.ReadType(rTy).defId
                            let nOps = body.OperandCount(eid)
                            if (rDef != ARENA_INVALID_ID && nOps > 1u32) {
                                recordEnumPayloadCount(rDef, nOps - 1u32)
                            }
                        }
                    }
                    eid = body.ReadLink(eid).next
                }
            }
        }
    }

    func typeIdOfDef(defId: DefId): Int32 {
        if (let Some(tid) <- defTypeIdMap.get(defId)) { return tid }
        let tid = nextDefTypeId
        nextDefTypeId++
        defTypeIdMap[defId] = tid
        return tid
    }

    // Runtime type ID of a boxed value. Types without a definition (Int64, Bool, tuples, ...)
    // are interned, so their type identifies them; negative IDs keep them apart from definitions.
    func typeIdOfType(id: ChirTypeId): Int32 {
        let defId = types.ReadType(id).defId
        if (defId != ARENA_INVALID_ID) { typeIdOfDef(defId) } else { -1i32 - Int32(id) }
    }

    private func recordSubtype(parentDef: DefId, childDef: DefId): Unit {
        if (parentDef == childDef) { return }
        let set = match (subtypeDefsMap.get(parentDef)) {
            case Some(s) => s
            case None =>
                let s = HashSet<DefId>()
                subtypeDefsMap[parentDef] = s
                s
        }
        let _ = set.add(childDef)
    }

    func collectMatchingTypeIds(targetDef: DefId): Array<Int32> {
        let visited = HashSet<DefId>()
        let work = ArrayList<DefId>([targetDef])
        let tids = ArrayList<Int32>()
        while (!work.isEmpty()) {
            let cur = work.remove(at: work.size - 1)
            if (!visited.add(cur)) { continue }
            tids.add(typeIdOfDef(cur))
            if (let Some(children) <- subtypeDefsMap.get(cur)) {
                for (child in children) {
                    if (!visited.contains(child)) { work.add(child) }
                }
            }
        }
        return tids.toArray()
    }

    private func recordEnumPayloadCount(defId: DefId, count: UInt32): Unit {
        let prev = enumMaxPayloads.get(defId) ?? 0u32
        if (count > prev) {
            enumMaxPayloads[defId] = count
        }
    }

    func intBitWidth(id: ChirTypeId): Int32 {
        match (typeKind(id)) {
            case TypeKind.TYPE_INT8 | TypeKind.TYPE_UINT8 => 8
            case TypeKind.TYPE_INT16 | TypeKind.TYPE_UINT16 => 16
            case TypeKind.TYPE_INT32 | TypeKind.TYPE_UINT32 |
                 TypeKind.TYPE_INT_NATIVE | TypeKind.TYPE_UINT_NATIVE => 32
            case TypeKind.TYPE_INT64 | TypeKind.TYPE_UINT64 => 64
            case _ => 0
        }
    }

    func intBoundsI64(id: ChirTypeId): (Int64, Int64) {
        match (typeKind(id)) {
            case TypeKind.TYPE_INT8 => (-128, 127)
            case TypeKind.TYPE_UINT8 => (0, 255)
            case TypeKind.TYPE_INT16 => (-32768, 32767)
            case TypeKind.TYPE_UINT16 => (0, 65535)
            case TypeKind.TYPE_INT32 | TypeKind.TYPE_INT_NATIVE => (-2147483648, 2147483647)
            case TypeKind.TYPE_UINT32 | TypeKind.TYPE_UINT_NATIVE => (0, 4294967295)
            case TypeKind.TYPE_INT64 => (Int64.Min, Int64.Max)
            case TypeKind.TYPE_UINT64 => (0, -1) // unsigned max 0xFFFF_FFFF_FFFF_FFFF
            case _ => (0, 0)
        }
    }

    func wireTypeKind(raw: UInt8): TypeKind {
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

    func typeKind(id: ChirTypeId): TypeKind {
        if (id == ARENA_INVALID_ID) { return TypeKind.TYPE_INVALID }
        return wireTypeKind(types.ReadType(id).kind)
    }

    func stripRef(id: ChirTypeId): ChirTypeId {
        if (id == ARENA_INVALID_ID) { return id }
        let row = types.ReadType(id)
        let k = wireTypeKind(row.kind)
        if (k == TypeKind.TYPE_REFTYPE && row.argLen > 0u32) {
            return types.TypeArgument(id, 0u32)
        }
        return id
    }

    func isVoidType(id: ChirTypeId): Bool {
        if (id == ARENA_INVALID_ID) { return true }
        return typeKind(id) == TypeKind.TYPE_VOID
    }

    func isAggregateValueType(id: ChirTypeId): Bool {
        if (id == ARENA_INVALID_ID) { return false }
        match (typeKind(id)) {
            case TypeKind.TYPE_STRUCT | TypeKind.TYPE_ENUM | TypeKind.TYPE_TUPLE | TypeKind.TYPE_VARRAY => true
            case _ => false
        }
    }

    func isSignedInt(id: ChirTypeId): Bool {
        match (typeKind(id)) {
            case TypeKind.TYPE_INT8 | TypeKind.TYPE_INT16 | TypeKind.TYPE_INT32 |
                 TypeKind.TYPE_INT64 | TypeKind.TYPE_INT_NATIVE => true
            case _ => false
        }
    }

    func isUnsignedInt(id: ChirTypeId): Bool {
        match (typeKind(id)) {
            case TypeKind.TYPE_UINT8 | TypeKind.TYPE_UINT16 | TypeKind.TYPE_UINT32 |
                 TypeKind.TYPE_UINT64 | TypeKind.TYPE_UINT_NATIVE | TypeKind.TYPE_RUNE | TypeKind.TYPE_BOOLEAN => true
            case _ => false
        }
    }

    func isFloat(id: ChirTypeId): Bool {
        match (typeKind(id)) {
            case TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 | TypeKind.TYPE_FLOAT64 => true
            case _ => false
        }
    }

    func wasmValType(id: ChirTypeId): UInt8 {
        if (id == ARENA_INVALID_ID) { return WASM_I32 }
        match (typeKind(id)) {
            case TypeKind.TYPE_INT64 | TypeKind.TYPE_UINT64 => WASM_I64
            case TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 => WASM_F32
            case TypeKind.TYPE_FLOAT64 => WASM_F64
            case _ => WASM_I32
        }
    }

    func wasmSignatureOf(funcTyId: ChirTypeId): (Array<UInt8>, Array<UInt8>) {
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

    func byteSizeOf(id: ChirTypeId): UInt32 {
        if (id == ARENA_INVALID_ID) { return 4u32 }
        let row = types.ReadType(id)
        match (wireTypeKind(row.kind)) {
            case TypeKind.TYPE_STRUCT | TypeKind.TYPE_CLASS =>
                if (row.defId != ARENA_INVALID_ID) {
                    return layoutOfDef(row.defId).size
                }
                return 8u32
            case TypeKind.TYPE_ENUM =>
                let maxP: UInt32 = if (row.defId != ARENA_INVALID_ID) {
                    enumMaxPayloads.get(row.defId) ?? 3u32
                } else { 3u32 }
                let sz = 8u32 + 8u32 * maxP
                return if (sz < 32u32) { 32u32 } else { sz }
            case TypeKind.TYPE_TUPLE =>
                return if (row.argLen == 0u32) { 8u32 } else { row.argLen * 8u32 }
            case TypeKind.TYPE_BOXTYPE => 16u32
            case TypeKind.TYPE_VARRAY =>
                let elem = if (row.argLen > 0u32) { types.TypeArgument(id, 0u32) } else { ARENA_INVALID_ID }
                let stride = fieldStorageSize(elem)
                if (row.auxBits > UInt64(UInt32.Max / stride)) {
                    errors.add("VArray layout exceeds wasm32 address space")
                    return 0u32
                }
                return UInt32(row.auxBits) * stride
            case _ => scalarByteSize(id)
        }
    }

    // Aggregates stored inside another struct/class/tuple are stored as i32 pointers (4 bytes)
    // so Field[i] / GetElementRef[i] / StoreElementRef[i] stay uniform.
    func fieldStorageSize(id: ChirTypeId): UInt32 {
        if (isAggregateValueType(id)) { return 4u32 }
        return scalarByteSize(id)
    }

    func layoutOfDef(defId: DefId): StructLayout {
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

    func fieldOffsetAndType(aggTyId: ChirTypeId, idx: Int64): (UInt32, ChirTypeId) {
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
                // An enum value is read through its constructor tuple (tag, payload...), so tuples
                // must use the enum's eight-byte slots. No field storage exceeds eight bytes.
                let fieldTy = if (idx >= 0 && idx < Int64(row.argLen)) {
                    types.TypeArgument(baseTy, UInt32(idx))
                } else {
                    ARENA_INVALID_ID
                }
                return (UInt32(idx * 8), fieldTy)
            case TypeKind.TYPE_VARRAY =>
                let elem = if (row.argLen > 0u32) { types.TypeArgument(baseTy, 0u32) } else { ARENA_INVALID_ID }
                let stride = fieldStorageSize(elem)
                if (idx < 0 || idx > Int64(UInt32.Max / stride)) {
                    errors.add("VArray offset exceeds wasm32 address space")
                    return (0u32, elem)
                }
                return (UInt32(idx) * stride, elem)
            case TypeKind.TYPE_RAWARRAY =>
                // Elements follow the eight-byte length and element-size header.
                let elem = if (row.argLen > 0u32) { types.TypeArgument(baseTy, 0u32) } else { ARENA_INVALID_ID }
                let stride = fieldStorageSize(elem)
                if (idx < 0 || idx > Int64((UInt32.Max - 8u32) / stride)) {
                    errors.add("raw array offset exceeds wasm32 address space")
                    return (8u32, elem)
                }
                return (8u32 + UInt32(idx) * stride, elem)
            case _ =>
                return (UInt32(idx * 8), ARENA_INVALID_ID)
        }
    }
}
