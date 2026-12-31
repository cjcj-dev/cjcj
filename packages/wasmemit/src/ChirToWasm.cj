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
    public let compactTraps: Bool
    public let requireHostAlloc: Bool

    public init(
        exportMap!: HashMap<String, String> = HashMap<String, String>(),
        enableTailCall!: Bool = false,
        enableWideArithmetic!: Bool = false,
        enableFp16!: Bool = false,
        enableRelaxedSimd!: Bool = false,
        compactTraps!: Bool = true,
        requireHostAlloc!: Bool = false
    ) {
        this.exportMap = exportMap
        this.enableTailCall = enableTailCall
        this.enableWideArithmetic = enableWideArithmetic
        this.enableFp16 = enableFp16
        this.enableRelaxedSimd = enableRelaxedSimd
        this.compactTraps = compactTraps
        this.requireHostAlloc = requireHostAlloc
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

private func scanRuntimeImportNeeds(wirePkg: ChirArenaWirePackage): (Bool, Bool) {
    let wireTypes = wirePkg.types
    let definedFuncs = HashSet<FuncId>()
    for (body in wirePkg.functions) {
        if (body.RootGroup() != ARENA_INVALID_ID) {
            let _ = definedFuncs.add(body.FunctionId())
        }
    }
    let hasAnn = { body: ChirBodyReader, eid: ExprId, annKind: UInt8, defaultVal: UInt64 =>
        let span = body.ExprAnnotations(eid)
        for (i in 0u32..span.len) {
            let slot = body.ReadAnnotation(span, i)
            if (slot.kind == annKind) { return slot.bits }
        }
        defaultVal
    }
    var needPrint = false
    var needPanic = false
    for (body in wirePkg.functions) {
        let rootId = body.RootGroup()
        if (rootId == ARENA_INVALID_ID) { continue }
        let root = body.ReadGroup(rootId)
        let blocksSpan = ArenaSpan(start: root.blockStart, len: root.blockLen)
        for (bi in 0..blocksSpan.len) {
            let blk = body.ReadBlock(body.IdAt(blocksSpan, bi))
            var eid = blk.firstExpr
            while (eid != ARENA_INVALID_ID) {
                let erow = body.ReadExpr(eid)
                let kind = match (ArenaExprKind(erow.kind)) {
                    case ExprKind.TRY_APPLY => ExprKind.APPLY
                    case ExprKind.TRY_INVOKE => ExprKind.INVOKE
                    case ExprKind.TRY_ADD => ExprKind.ADD
                    case ExprKind.TRY_SUB => ExprKind.SUB
                    case ExprKind.TRY_MUL => ExprKind.MUL
                    case ExprKind.TRY_EXP => ExprKind.EXP
                    case ExprKind.TRY_DIV => ExprKind.DIV
                    case ExprKind.TRY_MOD => ExprKind.MOD
                    case ExprKind.TRY_NEG => ExprKind.NEG
                    case ExprKind.TRY_LSHIFT => ExprKind.LSHIFT
                    case ExprKind.TRY_RSHIFT => ExprKind.RSHIFT
                    case ExprKind.TRY_NUMERIC_CAST => ExprKind.NUMERIC_CAST
                    case ExprKind.TRY_INTRINSIC => ExprKind.INTRINSIC
                    case other => other
                }
                match (kind) {
                    case ExprKind.RAISE_EXCEPTION | ExprKind.INVOKE =>
                        needPanic = true
                    case ExprKind.DIV | ExprKind.MOD | ExprKind.LSHIFT | ExprKind.RSHIFT =>
                        if (hasAnn(body, eid, CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 0u64) == 0u64) {
                            needPanic = true
                        }
                    case ExprKind.NEG | ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.EXP | ExprKind.NUMERIC_CAST =>
                        // Rune validity is independent of the arithmetic overflow strategy.
                        if (kind == ExprKind.NUMERIC_CAST && erow.result != ARENA_INVALID_ID &&
                            wireTypes.ReadType(body.ReadValue(erow.result).typeId).kind == UInt8(TypeKindIndex(TypeKind.TYPE_RUNE))) {
                            needPanic = true
                        } else if (hasAnn(body, eid, CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 0u64) == 0u64) {
                            let payload = body.Payload(eid)
                            let stratWord = if (payload.len > 0u32) { body.WordAt(payload, 0u32) } else { 0u64 }
                            if (stratWord == 1u64 || stratWord == 3u64) {
                                needPanic = true
                            }
                        }
                    case ExprKind.INTRINSIC =>
                        let ik = ArenaIntrinsicKind(UInt16(body.WordAt(body.Payload(eid), 1u32)))
                        if ((ik == IntrinsicKind.ARRAY_GET || ik == IntrinsicKind.ARRAY_SET) &&
                            hasAnn(body, eid, CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 1u64) != 0u64) {
                            needPanic = true
                        }
                    case ExprKind.APPLY =>
                        let calleeVal = body.Operand(eid, 0u32)
                        if (ArenaValueTag(calleeVal) == 4u8) {
                            let calleeFid = body.ReadValue(calleeVal).meta
                            if (!definedFuncs.contains(calleeFid)) {
                                let nameId = wireTypes.ReadFunction(calleeFid).name
                                let rawName = if (nameId == ARENA_INVALID_ID) { "" } else { wireTypes.ReadString(nameId) }
                                let fname = if (rawName.startsWith("@")) { rawName[1..] } else { rawName }
                                if (fname.startsWith("_CNat7println") || fname.startsWith("_CNat5print") ||
                                    fname.startsWith("_CNat8eprintln")) {
                                    needPrint = true
                                } else if (fname == "_CNat6StringixHl" || fname == "_CNat5ArrayIG_EixHl" ||
                                    fname == "_CNat5ArrayIG_EixHlG_") {
                                    needPanic = true
                                }
                            }
                        }
                    case _ => ()
                }
                if (needPrint && needPanic) { return (true, true) }
                eid = body.ReadLink(eid).next
            }
        }
    }
    return (needPrint, needPanic)
}

func blockTargetIndex(body: ChirBodyReader, blkValId: ValId, blockIdxMap: HashMap<BlockId, Int32>): Int32 {
    let bid = body.ReadValue(blkValId).meta
    return blockIdxMap.get(bid) ?? throw IllegalArgumentException("Missing CHIR successor block ${bid} in Wasm dispatcher")
}

private class ChirWasmEmitter {
    private let pkg: ChirArenaWirePackage
    private let types: ChirTypeReader
    private let opts: WasmEmitOptions
    private let mod = WasmModuleBuilder()
    private let rt: WasmRuntime

    private let errors = ArrayList<String>()
    private var packFloat16: Option<UInt32> = None
    private var unpackFloat16: Option<UInt32> = None

    private let funcIndexMap = HashMap<FuncId, UInt32>()
    private let funcBuilderMap = HashMap<FuncId, WasmFuncBuilder>()
    private let funcBodyMap = HashMap<FuncId, ChirBodyReader>()
    private let funcTableSlot = HashMap<FuncId, UInt32>()
    private let globalIndexMap = HashMap<GlobalId, UInt32>()
    private let defTypeIdMap = HashMap<DefId, Int32>()
    private var nextDefTypeId: Int32 = 1
    private let defLayoutCache = HashMap<DefId, StructLayout>()
    private let enumMaxPayloads = HashMap<DefId, UInt32>()
    private let subtypeDefsMap = HashMap<DefId, HashSet<DefId>>()
    private let cloneFuncMap = HashMap<ChirTypeId, UInt32>()
    private let stringLiteralCache = HashMap<String, (UInt32, UInt32)>() // (dataOffset, byteLen)
    private let vtableDispatchMap = HashMap<String, ArrayList<(Int32, FuncId)>>() // methodName + Wasm signature -> [(defTypeId, implFuncId)]

    init(pkg: ChirArenaWirePackage, opts: WasmEmitOptions) {
        this.pkg = pkg
        this.types = pkg.types
        this.opts = opts
        let (needPrint, needPanic) = scanRuntimeImportNeeds(pkg)
        this.rt = WasmRuntime(mod, compactTraps: opts.compactTraps, needPrint: needPrint, needPanic: needPanic)
    }

    private func tableSlotOf(fid: FuncId): UInt32 {
        if (let Some(slot) <- funcTableSlot.get(fid)) { return slot }
        if (let Some(wIdx) <- funcIndexMap.get(fid)) {
            let slot = mod.addTableFunc(wIdx)
            funcTableSlot[fid] = slot
            return slot
        }
        throw IllegalArgumentException("No Wasm function table entry for undefined CHIR function ${fid}")
    }

    func Run(): WasmEmitResult {
        try {
            return emitModule()
        } catch (e: IllegalArgumentException) {
            errors.add(e.message)
            return WasmEmitResult(false, Array<UInt8>(), mod.exportNames(), errors.toArray())
        }
    }

    private func emitModule(): WasmEmitResult {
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
            let (mparams, mres) = wasmSignatureOf(mrow.signature)
            let wMain = funcIndexMap[mid]
            for (pi in 0..mparams.size) {
                let pWty = mparams[pi]
                if (pWty == WASM_I32) {
                    let pTy = stripRef(types.TypeArgument(mrow.signature, UInt32(pi)))
                    let pRow = types.ReadType(pTy)
                    let isArr = pRow.defId != ARENA_INVALID_ID &&
                        stripAt(readStr(types.ReadDefinition(pRow.defId).name)) == "_CNat5ArrayIG_E"
                    if (isArr) {
                        let lRaw = wf.addLocal(WASM_I32)
                        let lArr = wf.addLocal(WASM_I32)
                        wf.i64Const(0); wf.i32Const(4); wf.call(rt.fnRawArrayNew); wf.localSet(lRaw)
                        wf.i32Const(24); wf.call(rt.fnAlloc); wf.localTee(lArr)
                        wf.localGet(lRaw); wf.i32Store(offset: 0u32)
                        wf.localGet(lArr); wf.i64Const(0); wf.i64Store(offset: 8u32)
                        wf.localGet(lArr); wf.i64Const(0); wf.i64Store(offset: 16u32)
                        wf.localGet(lArr)
                    } else {
                        emitDefaultConst(wf, pWty)
                    }
                } else {
                    emitDefaultConst(wf, pWty)
                }
            }
            wf.call(wMain)
            if (mres.isEmpty()) {
                wf.i64Const(0)
            } else if (mres[0] == WASM_I32) {
                let signature = types.ReadType(mrow.signature)
                let result = types.TypeArgument(mrow.signature, signature.argLen - 1u32)
                wf.op(if (isUnsignedInt(result)) { 0xADu8 } else { 0xACu8 })
            } else if (mres[0] == WASM_F64) {
                wf.op(0xB0u8)
            } else if (mres[0] == WASM_F32) {
                wf.op(0xAEu8)
            }
            mod.addExport("main", WASM_EXPORT_FUNC, wrapIdx)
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
            } else if (!sname.isEmpty()) {
                if (let Some(exportAs) <- opts.exportMap.get(sname)) {
                    mod.addExport(exportAs, WASM_EXPORT_FUNC, wIdx)
                }
            }
        }

        // Demand-driven allocator export: expose `cj_alloc` only when the module
        // actually allocates on linear memory or explicitly requires host allocation.
        // Allocation-free modules omit both `fnAlloc` and `gHeapPtr` completely.
        if (rt.usesHeapAlloc || opts.requireHostAlloc) {
            mod.addExport("cj_alloc", WASM_EXPORT_FUNC, rt.fnAlloc)
        }

        // Always export linear memory
        mod.addExport("memory", WASM_EXPORT_MEMORY, 0u32)

        rt.finalizeHeapBase()
        if (!errors.isEmpty()) {
            return WasmEmitResult(false, Array<UInt8>(), mod.exportNames(), errors.toArray())
        }
        return WasmEmitResult(true, mod.finish(), mod.exportNames(), Array<String>())
    }

    // ---- Type & layout helpers ---------------------------------------------

    private func typeIdOfDef(defId: DefId): Int32 {
        if (let Some(tid) <- defTypeIdMap.get(defId)) { return tid }
        let tid = nextDefTypeId
        nextDefTypeId++
        defTypeIdMap[defId] = tid
        return tid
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

    private func collectMatchingTypeIds(targetDef: DefId): Array<Int32> {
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

    private func intBitWidth(id: ChirTypeId): Int32 {
        match (typeKind(id)) {
            case TypeKind.TYPE_INT8 | TypeKind.TYPE_UINT8 => 8
            case TypeKind.TYPE_INT16 | TypeKind.TYPE_UINT16 => 16
            case TypeKind.TYPE_INT32 | TypeKind.TYPE_UINT32 |
                 TypeKind.TYPE_INT_NATIVE | TypeKind.TYPE_UINT_NATIVE => 32
            case TypeKind.TYPE_INT64 | TypeKind.TYPE_UINT64 => 64
            case _ => 0
        }
    }

    private func intBoundsI64(id: ChirTypeId): (Int64, Int64) {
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

    private func overflowStrategyOf(body: ChirBodyReader, eid: ExprId): OverflowStrategy {
        let payload = body.Payload(eid)
        if (payload.len == 0u32) { return OverflowStrategy.NA }
        match (body.WordAt(payload, 0u32)) {
            case 1 => OverflowStrategy.CHECKED
            case 2 => OverflowStrategy.WRAPPING
            case 3 => OverflowStrategy.THROWING
            case 4 => OverflowStrategy.SATURATING
            case _ => OverflowStrategy.NA
        }
    }

    private func annotationBits(body: ChirBodyReader, eid: ExprId, kind: UInt8, defaultVal: UInt64): UInt64 {
        let span = body.ExprAnnotations(eid)
        for (i in 0u32..span.len) {
            let slot = body.ReadAnnotation(span, i)
            if (slot.kind == kind) { return slot.bits }
        }
        return defaultVal
    }

    private func hasNeverOverflowAnnotation(body: ChirBodyReader, eid: ExprId): Bool {
        return annotationBits(body, eid, CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 0u64) != 0u64
    }

    private func needsArrayBoundCheck(body: ChirBodyReader, eid: ExprId): Bool {
        return annotationBits(body, eid, CHIRFB_ANNOTATION_NEED_CHECK_ARRAY_BOUND, 1u64) != 0u64
    }

    private func emitNarrowInt32(f: WasmFuncBuilder, ty: ChirTypeId): Unit {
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

    private func getOrEmitCloneFunc(aggTy: ChirTypeId): UInt32 {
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
    private func emitDerefOrInitAggregateSlot(f: WasmFuncBuilder, aggTy: ChirTypeId): Unit {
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
                let maxP: UInt32 = if (row.defId != ARENA_INVALID_ID) {
                    enumMaxPayloads.get(row.defId) ?? 3u32
                } else { 3u32 }
                let sz = 8u32 + 8u32 * maxP
                return if (sz < 32u32) { 32u32 } else { sz }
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
            case TypeKind.TYPE_VARRAY =>
                let elem = if (row.argLen > 0u32) { types.TypeArgument(baseTy, 0u32) } else { ARENA_INVALID_ID }
                let stride = fieldStorageSize(elem)
                if (idx < 0 || idx > Int64(UInt32.Max / stride)) {
                    errors.add("VArray offset exceeds wasm32 address space")
                    return (0u32, elem)
                }
                return (UInt32(idx) * stride, elem)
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
        if (root.paramLen != f.paramCount) {
            errors.add("CHIR function ${fid} has root arity ${root.paramLen}, expected ${f.paramCount}")
            return
        }

        // Map CHIR ValId -> Wasm local index
        let valToLocal = HashMap<ValId, UInt32>()
        let params = ArenaSpan(start: root.paramStart, len: root.paramLen)
        for (i in 0..params.len) {
            let pid = body.IdAt(params, i)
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
                        let slot = tableSlotOf(vrow.meta)
                        f.i32Const(i32Bits(slot))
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
                    emitTerminator(f, body, eid, kind, root, retWasmTypes, blockIdxMap, valToLocal, lBb, UInt32(nBlocks - 1 - bi), emitVal)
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
            case _ => // UNIT / other
                f.i32Const(0)
        }
    }

    private func emitTerminator(
        f: WasmFuncBuilder,
        body: ChirBodyReader,
        eid: ExprId,
        kind: ExprKind,
        root: GroupSlot,
        retWasmTypes: Array<UInt8>,
        blockIdxMap: HashMap<BlockId, Int32>,
        valToLocal: HashMap<ValId, UInt32>,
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
                emitExpr(f, body, eid, nonTry, valToLocal, emitVal, storeResultTo: body.ReadExpr(eid).result,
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

    private func packHalf(f: WasmFuncBuilder): Unit {
        if (packFloat16.isNone()) { packFloat16 = emitPackFloat16(mod) }
        f.call(packFloat16.getOrThrow())
    }

    private func unpackHalf(f: WasmFuncBuilder): Unit {
        if (unpackFloat16.isNone()) { unpackFloat16 = emitUnpackFloat16(mod) }
        f.call(unpackFloat16.getOrThrow())
    }

    private func roundFloat16(f: WasmFuncBuilder): Unit {
        packHalf(f)
        unpackHalf(f)
    }

    private func emitLoadScalar(f: WasmFuncBuilder, elemTy: ChirTypeId, offset!: UInt32 = 0u32): Unit {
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

    private func emitStoreScalar(f: WasmFuncBuilder, elemTy: ChirTypeId, offset!: UInt32 = 0u32): Unit {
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
                    // Deep-clone aggregate value to preserve value semantics for nested aggregates
                    emitVal(ptrVal)
                    f.call(getOrEmitCloneFunc(resTy))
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
                        f.i32Const(i32Bits(off)); f.op(0x6Au8)
                    }
                    if (isAggregateValueType(fty)) {
                        emitDerefOrInitAggregateSlot(f, fty)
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
                        f.i32Const(i32Bits(off)); f.op(0x6Au8)
                    }
                    if (i + 1u32 < payload.len && isAggregateValueType(fty)) {
                        emitDerefOrInitAggregateSlot(f, fty)
                    }
                    curTy = fty
                }
                let valTy = body.ReadValue(valId).typeId
                emitVal(valId)
                if (isAggregateValueType(valTy)) {
                    f.call(getOrEmitCloneFunc(valTy))
                    f.i32Store()
                } else {
                    emitStoreScalar(f, valTy)
                }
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
                setRes()

            case ExprKind.TUPLE =>
                let nOps = body.OperandCount(eid)
                let sz = byteSizeOf(resTy)
                let lPtr = f.addLocal(WASM_I32)
                f.i32Const(i32Bits(sz)); f.call(rt.fnAlloc); f.localSet(lPtr)
                // For Enum constructors (TUPLE with result type Enum), operand 0 is the tag
                if (typeKind(resTy) == TypeKind.TYPE_ENUM) {
                    for (i in 0..nOps) {
                        let opId = body.Operand(eid, i)
                        let opTy = body.ReadValue(opId).typeId
                        let off: UInt32 = if (i == 0u32) { 0u32 } else { UInt32(8 + Int64(i - 1u32) * 8) }
                        f.localGet(lPtr)
                        emitVal(opId)
                        if (i > 0u32 && isAggregateValueType(opTy)) {
                            f.call(getOrEmitCloneFunc(opTy))
                            f.i32Store(offset: off)
                        } else {
                            emitStoreScalar(f, opTy, offset: off)
                        }
                    }
                } else {
                    for (i in 0..nOps) {
                        let opId = body.Operand(eid, i)
                        let opTy = body.ReadValue(opId).typeId
                        let (off, _) = fieldOffsetAndType(resTy, Int64(i))
                        f.localGet(lPtr)
                        emitVal(opId)
                        if (isAggregateValueType(opTy)) {
                            f.call(getOrEmitCloneFunc(opTy))
                            f.i32Store(offset: off)
                        } else {
                            emitStoreScalar(f, opTy, offset: off)
                        }
                    }
                }
                f.localGet(lPtr)
                setRes()

            case ExprKind.NEG =>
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
                f.i32Const(16); f.call(rt.fnAlloc); f.localTee(lBox)
                emitVal(valId)
                if (isAggregateValueType(valTy)) {
                    f.call(getOrEmitCloneFunc(valTy))
                    f.i32Store(offset: 8u32)
                } else {
                    emitStoreScalar(f, valTy, offset: 8u32)
                }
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

    private func emitBinaryOp(f: WasmFuncBuilder, body: ChirBodyReader, eid: ExprId, kind: ExprKind, emitVal: (ValId) -> Unit): Unit {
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

    private func emitNumericCast(f: WasmFuncBuilder, body: ChirBodyReader, eid: ExprId, dstTy: ChirTypeId, emitVal: (ValId) -> Unit): Unit {
        let srcId = body.Operand(eid, 0u32)
        let srcTy = body.ReadValue(srcId).typeId
        let sw = wasmValType(srcTy)
        let dw = wasmValType(dstTy)
        let sSigned = isSignedInt(srcTy)
        let dSigned = isSignedInt(dstTy)
        let sBits = intBitWidth(srcTy)
        let dBits = intBitWidth(dstTy)
        let strat = if (hasNeverOverflowAnnotation(body, eid)) {
            OverflowStrategy.WRAPPING
        } else {
            overflowStrategyOf(body, eid)
        }

        if (sBits > 0 && typeKind(dstTy) == TypeKind.TYPE_RUNE) {
            // Compare before narrowing. Unsigned comparisons also reject sign-extended negatives.
            let scalar = f.addLocal(WASM_I64)
            emitVal(srcId)
            if (sw == WASM_I32) { f.op(if (sSigned) { 0xACu8 } else { 0xADu8 }) }
            f.localSet(scalar)
            f.localGet(scalar); f.i64Const(0x10FFFF); f.op(0x56u8) // i64.gt_u
            f.localGet(scalar); f.i64Const(0xD800); f.op(0x5Au8) // i64.ge_u
            f.localGet(scalar); f.i64Const(0xDFFF); f.op(0x58u8) // i64.le_u
            f.op(0x71u8); f.op(0x72u8) // above maximum or in the surrogate range
            f.ifOp(); f.call(rt.fnPanicOverflow); f.end()
            f.localGet(scalar); f.op(0xA7u8) // i32.wrap_i64
            return
        }

        // Integer -> Integer conversion with overflow strategy & small-int narrowing
        if (sBits > 0 && dBits > 0) {
            let checkOverflow = strat == OverflowStrategy.THROWING || strat == OverflowStrategy.CHECKED ||
                strat == OverflowStrategy.SATURATING
            if (!checkOverflow) {
                emitVal(srcId)
                if (sw == WASM_I32 && dw == WASM_I64) { f.op(if (sSigned) { 0xACu8 } else { 0xADu8 }) }
                else if (sw == WASM_I64 && dw == WASM_I32) { f.op(0xA7u8) }
                if (dw == WASM_I32) { emitNarrowInt32(f, dstTy) }
                return
            }
            let (dMin, dMax) = intBoundsI64(dstTy)
            let lSrc64 = f.addLocal(WASM_I64)
            emitVal(srcId)
            if (sw == WASM_I32) { f.op(if (sSigned) { 0xACu8 } else { 0xADu8 }) }
            f.localSet(lSrc64)

            if (sSigned && dSigned) {
                if (dBits < 64) {
                    f.localGet(lSrc64); f.i64Const(dMin); f.op(0x53u8) // lt_s
                    f.ifOp()
                    if (strat == OverflowStrategy.SATURATING) { f.i64Const(dMin); f.localSet(lSrc64) }
                    else { f.call(rt.fnPanicOverflow) }
                    f.end()
                    f.localGet(lSrc64); f.i64Const(dMax); f.op(0x55u8) // gt_s
                    f.ifOp()
                    if (strat == OverflowStrategy.SATURATING) { f.i64Const(dMax); f.localSet(lSrc64) }
                    else { f.call(rt.fnPanicOverflow) }
                    f.end()
                }
            } else if (sSigned && !dSigned) {
                f.localGet(lSrc64); f.i64Const(0); f.op(0x53u8) // lt_s
                f.ifOp()
                if (strat == OverflowStrategy.SATURATING) { f.i64Const(0); f.localSet(lSrc64) }
                else { f.call(rt.fnPanicOverflow) }
                f.end()
                if (dBits < 64) {
                    f.localGet(lSrc64); f.i64Const(dMax); f.op(0x56u8) // gt_u
                    f.ifOp()
                    if (strat == OverflowStrategy.SATURATING) { f.i64Const(dMax); f.localSet(lSrc64) }
                    else { f.call(rt.fnPanicOverflow) }
                    f.end()
                }
            } else if (!sSigned && !dSigned) {
                if (dBits < 64) {
                    f.localGet(lSrc64); f.i64Const(dMax); f.op(0x56u8) // gt_u
                    f.ifOp()
                    if (strat == OverflowStrategy.SATURATING) { f.i64Const(dMax); f.localSet(lSrc64) }
                    else { f.call(rt.fnPanicOverflow) }
                    f.end()
                }
            } else {
                // Unsigned -> Signed: check src64 >u dMax (works even for UInt64 -> Int64!)
                f.localGet(lSrc64); f.i64Const(dMax); f.op(0x56u8) // gt_u
                f.ifOp()
                if (strat == OverflowStrategy.SATURATING) { f.i64Const(dMax); f.localSet(lSrc64) }
                else { f.call(rt.fnPanicOverflow) }
                f.end()
            }

            f.localGet(lSrc64)
            if (dw == WASM_I32) {
                f.op(0xA7u8) // i32.wrap_i64
                emitNarrowInt32(f, dstTy)
            }
            return
        }

        // Float -> Integer conversion with range/NaN checks and small-int narrowing
        if (isFloat(srcTy) && dBits > 0) {
            let lF = f.addLocal(WASM_F64)
            emitVal(srcId)
            if (sw == WASM_F32) { f.op(0xBBu8) } // f64.promote_f32
            f.localSet(lF)
            if (strat == OverflowStrategy.WRAPPING) {
                // Scaling by a power of two is exact for every magnitude with integer bits.
                // Remove multiples of 2^64 before converting, then restore the sign in i64.
                let modulus = 18446744073709551616.0
                let mag = f.addLocal(WASM_I64)
                f.localGet(lF); f.op(0x99u8) // abs
                f.localGet(lF); f.op(0x99u8)
                f.f64Const(modulus); f.op(0xA3u8); f.op(0x9Du8) // trunc(abs(x) / modulus)
                f.f64Const(modulus); f.op(0xA2u8); f.op(0xA1u8)
                // NaN and Inf - Inf both become zero via i64.trunc_sat_f64_u.
                f.op(0xFCu8); f.op(0x07u8); f.localSet(mag)
                f.i64Const(0); f.localGet(mag); f.op(0x7Du8); f.localGet(mag)
                f.localGet(lF); f.f64Const(0.0); f.op(0x63u8); f.select()
                if (dw == WASM_I32) { f.op(0xA7u8); emitNarrowInt32(f, dstTy) }
                return
            }
            let (dMin, dMax) = intBoundsI64(dstTy)
            let isThrow = strat == OverflowStrategy.THROWING || strat == OverflowStrategy.CHECKED
            // NaN check
            f.localGet(lF); f.localGet(lF); f.op(0x62u8) // f64.ne
            f.ifOp(bt: dw)
            if (isThrow) {
                f.call(rt.fnPanicOverflow)
                f.unreachable()
            } else {
                emitDefaultConst(f, dw)
            }
            f.elseOp()
            // Truncate toward zero for exact range checks
            f.localGet(lF); f.op(0x9Du8); f.localSet(lF) // f64.trunc
            let minF = if (dBits == 64 && dSigned) { -9223372036854775808.0 } else { Float64(dMin) }
            let upperExclF = if (dBits == 64 && dSigned) {
                9223372036854775808.0
            } else if (dBits == 64 && !dSigned) {
                18446744073709551616.0
            } else {
                Float64(dMax) + 1.0
            }
            f.localGet(lF); f.f64Const(minF); f.op(0x63u8) // lt
            f.ifOp(bt: dw)
            if (isThrow) {
                f.call(rt.fnPanicOverflow); f.unreachable()
            } else if (dw == WASM_I64) {
                f.i64Const(dMin)
            } else {
                f.i32Const(Int32(dMin))
            }
            f.elseOp()
            f.localGet(lF); f.f64Const(upperExclF); f.op(0x66u8) // ge
            f.ifOp(bt: dw)
            if (isThrow) {
                f.call(rt.fnPanicOverflow); f.unreachable()
            } else if (dw == WASM_I64) {
                f.i64Const(dMax)
            } else {
                f.i32Const(i32Bits(dMax))
            }
            f.elseOp()
            f.localGet(lF)
            if (dw == WASM_I64) {
                f.op(if (dSigned) { 0xB0u8 } else { 0xB1u8 })
            } else {
                f.op(if (dSigned) { 0xAAu8 } else { 0xABu8 })
                emitNarrowInt32(f, dstTy)
            }
            f.end()
            f.end()
            f.end()
            return
        }

        emitVal(srcId)
        if (typeKind(dstTy) == TypeKind.TYPE_FLOAT16) {
            // Avoid double rounding a binary64 input through binary32.
            if (sw == WASM_F32) { f.op(0xBBu8) }
            else if (sw == WASM_I32) { f.op(if (sSigned) { 0xB7u8 } else { 0xB8u8 }) }
            else if (sw == WASM_I64) { f.op(if (sSigned) { 0xB9u8 } else { 0xBAu8 }) }
            roundFloat16(f)
            return
        }
        if (sw == dw) {
            if (dw == WASM_I32 && dBits > 0) { emitNarrowInt32(f, dstTy) }
            return
        }
        if (sw == WASM_I32 && dw == WASM_I64) { f.op(if (sSigned) { 0xACu8 } else { 0xADu8 }) }
        else if (sw == WASM_I64 && dw == WASM_I32) {
            f.op(0xA7u8)
            if (dBits > 0) { emitNarrowInt32(f, dstTy) }
        }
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
        // Only std.core exception/error constructors are receiver passthroughs.
        if (fname == "_CNat6Object6<init>Hv" || (fname.startsWith("_CNat") &&
            (fname.contains("Exception6<init>H") || fname.contains("Error6<init>H")))) {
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
