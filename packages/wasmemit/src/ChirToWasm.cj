// Direct pure-Cangjie CHIR Arena -> WebAssembly binary emitter.
package cjcj::wasmemit

import std.collection.*
import cjcj::chir.*

public struct WasmEmitOptions {
    public let exportMap: HashMap<String, String> // mangled/source name -> JS export name
    public let exactExports: Bool
    public let executable: Bool
    public let enableTailCall: Bool
    public let enableWideArithmetic: Bool
    public let enableFp16: Bool
    public let enableRelaxedSimd: Bool
    public let compactTraps: Bool
    public let requireHostAlloc: Bool

    public init(
        exportMap!: HashMap<String, String> = HashMap<String, String>(),
        exactExports!: Bool = false,
        executable!: Bool = true,
        enableTailCall!: Bool = false,
        enableWideArithmetic!: Bool = false,
        enableFp16!: Bool = false,
        enableRelaxedSimd!: Bool = false,
        compactTraps!: Bool = true,
        requireHostAlloc!: Bool = false
    ) {
        this.exportMap = exportMap
        this.exactExports = exactExports
        this.executable = executable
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
    return EmitChirWirePackageToWasm(pkg.ToWirePackage(), options: options)
}

public func EmitChirWirePackageToWasm(pkg: ChirArenaWirePackage, options!: WasmEmitOptions = WasmEmitOptions()): WasmEmitResult {
    // The import scan also reads operands, before any function body is emitted.
    try {
        return ChirWasmEmitter(pkg, options).Run()
    } catch (e: IllegalArgumentException) {
        return WasmEmitResult(false, [], [], [e.message])
    }
}

// One instance owns the module and all indices shared by the lowering passes.
class ChirWasmEmitter {
    let pkg: ChirArenaWirePackage
    let types: ChirTypeReader
    let opts: WasmEmitOptions
    let mod = WasmModuleBuilder()
    let rt: WasmRuntime

    let errors = ArrayList<String>()
    var packFloat16: Option<UInt32> = None
    var unpackFloat16: Option<UInt32> = None

    let funcIndexMap = HashMap<FuncId, UInt32>()
    let funcBuilderMap = HashMap<FuncId, WasmFuncBuilder>()
    let funcTableSlot = HashMap<FuncId, UInt32>()
    let globalIndexMap = HashMap<GlobalId, UInt32>()
    let defTypeIdMap = HashMap<DefId, Int32>()
    var nextDefTypeId: Int32 = 1
    let defLayoutCache = HashMap<DefId, StructLayout>()
    let enumMaxPayloads = HashMap<DefId, UInt32>()
    let subtypeDefsMap = HashMap<DefId, HashSet<DefId>>()
    let cloneFuncMap = HashMap<ChirTypeId, UInt32>()
    let stringLiteralCache = HashMap<String, (UInt32, UInt32)>() // (dataOffset, byteLen)
    let vtableDispatchMap = HashMap<String, ArrayList<(Int32, FuncId)>>() // methodName + Wasm signature -> [(defTypeId, implFuncId)]

    init(pkg: ChirArenaWirePackage, opts: WasmEmitOptions) {
        this.pkg = pkg
        this.types = pkg.types
        this.opts = opts
        let (needPrint, needPanic) = scanRuntimeImportNeeds(pkg)
        this.rt = WasmRuntime(mod, compactTraps: opts.compactTraps, needPrint: needPrint, needPanic: needPanic)
    }
}

extend ChirWasmEmitter {
    func globalIndex(gid: GlobalId): UInt32 {
        globalIndexMap.get(gid) ?? throw IllegalArgumentException("No Wasm index for CHIR global ${gid}")
    }

    func Run(): WasmEmitResult {
        indexDefinitions()
        indexVirtualMethods()

        // Allocate globals (each CHIR global holds its address or scalar value)
        for (gid in pkg.globals) {
            if (gid >= pkg.types.GlobalCount() || globalIndexMap.contains(gid)) {
                throw IllegalArgumentException("Invalid or duplicate CHIR global ${gid}")
            }
            let g = types.ReadGlobal(gid)
            if (g.typeId >= types.TypeCount()) { throw IllegalArgumentException("Invalid type of CHIR global ${gid}") }
            let elemTy = stripRef(g.typeId)
            let wty = wasmValType(elemTy)
            let gIdx = mod.addGlobal(WasmGlobalEntry(wty, true))
            globalIndexMap[gid] = gIdx
        }

        // Declare every function before emitting bodies so forward calls have stable indices.
        let chosenMain = declareFunctions()
        for (body in pkg.functions) {
            let fid = body.FunctionId()
            if (body.RootGroup() == ARENA_INVALID_ID) { continue }
            let fb = funcBuilderMap.get(fid) ?? throw IllegalArgumentException("Missing Wasm body for CHIR function ${fid}")
            emitFunctionBody(fid, body, fb)
        }

        if (opts.executable) {
            if (let Some(mid) <- chosenMain) { emitMainWrapper(mid) }
        }
        emitExports()

        rt.finalizeHeapBase()
        if (!errors.isEmpty()) {
            return WasmEmitResult(false, Array<UInt8>(), mod.exportNames(), errors.toArray())
        }
        return WasmEmitResult(true, mod.finish(), mod.exportNames(), Array<String>())
    }

    private func declareFunctions(): Option<FuncId> {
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
        if (let Some(mid) <- userMainFuncId) { return Some(mid) }
        return mainFuncId
    }

    // The exported main runs package initialization and returns an i64.
    private func emitMainWrapper(mid: FuncId): Unit {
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

    private func emitExports(): Unit {
        let resolved = HashSet<String>()
        // Export user-requested @JSExport functions (by exact mangled name or source name)
        for (body in pkg.functions) {
            let fid = body.FunctionId()
            if (body.RootGroup() == ARENA_INVALID_ID) { continue }
            let frow = types.ReadFunction(fid)
            let fname = stripAt(readStr(frow.name))
            let sname = readStr(frow.sourceName)
            let wIdx = funcIndexMap[fid]
            if (let Some(exportAs) <- opts.exportMap.get(fname)) {
                resolved.add(fname)
                mod.addExport(exportAs, WASM_EXPORT_FUNC, wIdx)
            } else if (!opts.exactExports && !sname.isEmpty()) {
                if (let Some(exportAs) <- opts.exportMap.get(sname)) {
                    mod.addExport(exportAs, WASM_EXPORT_FUNC, wIdx)
                }
            }
        }
        if (opts.exactExports) {
            for ((name, alias) in opts.exportMap where !resolved.contains(name)) {
                errors.add("Missing CHIR function '${name}' for JS export '${alias}'")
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
    }

    func stripAt(s: String): String {
        if (s.startsWith("@")) { s[1..] } else { s }
    }

    func readStr(id: StrId): String {
        if (id == ARENA_INVALID_ID) { return "" }
        return types.ReadString(id)
    }
}
