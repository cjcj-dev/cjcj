package cjcj::chir

import cjcj::basic.Linkage as BasicLinkage
import std.collection.*
import std.sync.{AtomicBool, AtomicInt64, Mutex}

public class ChirArenaPackage {
    public let typeArena: ChirTypeArena
    public let name: String
    public let globals = ArrayList<GlobalId>()
    public let definitions = ArrayList<DefId>()
    public let srcCodeImportedFuncs = ArrayList<FuncId>()
    public let codegenSourceImports = HashSet<FuncId>()
    // The BCHIR interpreter does not support GET_RTTI or GET_RTTI_STATIC.
    var nativeTypeGuards = false
    let localFrozenFuncs = HashSet<FuncId>()
    public let srcCodeImportedVars = ArrayList<GlobalId>()
    public let initFuncsForConstVar = ArrayList<FuncId>()
    public let maybeUnreachable = HashMap<UInt64, ExprId>()
    private let globalUsesDirtyFlag = AtomicBool(true)
    private var functionUseIndex = HashMap<FuncId, ArrayList<(FuncId, ExprId)>>()
    private var globalUseIndex = HashMap<GlobalId, ArrayList<(FuncId, ExprId)>>()
    public prop funcUses: HashMap<FuncId, ArrayList<(FuncId, ExprId)>> {
        get() { EnsureGlobalUses(); functionUseIndex }
    }
    public prop globalUses: HashMap<GlobalId, ArrayList<(FuncId, ExprId)>> {
        get() { EnsureGlobalUses(); globalUseIndex }
    }
    public prop initFunc: FuncId { get() { typeArena.PackageInitFuncId() } }
    public prop literalInit: FuncId { get() { typeArena.PackageLiteralInitFuncId() } }

    // The lock protects directory changes. Pass workers own their body contents.
    private let bodyMutex = Mutex()
    private let bodies = ArrayList<Option<ChirFuncArena>>()
    private var secondaryUseBodies = 0i64
    private let cachedSharedEpoch = AtomicInt64(-1)
    @When[test]
    private var rebuildCount = 0i64
    @When[test]
    prop globalUsesRebuildCount: Int64 { get() { synchronized(bodyMutex) { rebuildCount } } }
    private let functionIds = HashMap<Int64, FuncId>()
    // Keep the defining shell after its legacy body has been released.
    private let definedDeclarations = HashMap<FuncId, Function>()
    let access: UInt8
    private let phase: UInt8
    private let path: String
    private var wireGlobalIds: Option<Array<GlobalId>> = None
    private var wireFuncIds: Option<Array<FuncId>> = None
    private var wireDeclIds: Option<Array<DefId>> = None
    var wireMetadata = WireMetadata()

    // A declaration can have a row without a wire sidecar. Match the defaults
    // used by declaration projection and let the last annotation win.
    private func DeclarationAnnotation(extra: Option<WireDeclExtra>, kind: UInt8): Option<ArenaAnnotationSlot> {
        let span = (extra ?? return None).annotations
        var i = span.len
        while (i > 0) {
            i--
            let entry = wireMetadata.annotations[span.start + i]
            if (entry.kind == kind) { return entry }
        }
        return None
    }

    public func IsAutoEnvClass(id: DefId): Bool {
        let entry = DeclarationAnnotation(wireMetadata.defs.get(id), CHIRFB_ANNOTATION_IS_AUTO_ENV_CLASS) ?? return false
        return entry.bits != 0
    }

    private func LinkageOf(extra: Option<WireDeclExtra>, fallback: UInt8): BasicLinkage {
        let index = DeclarationAnnotation(extra, CHIRFB_ANNOTATION_LINK_TYPE_INFO).map({ a => a.bits }) ?? UInt64(fallback)
        return [BasicLinkage.WEAK_ODR, BasicLinkage.EXTERNAL, BasicLinkage.INTERNAL,
            BasicLinkage.LINKONCE_ODR, BasicLinkage.EXTERNAL_WEAK][Int64(index)]
    }

    public func DefinitionLinkTypeInfo(id: DefId): BasicLinkage {
        LinkageOf(wireMetadata.defs.get(id), 1)
    }

    public func WrappedRawMethod(id: FuncId): Option<FuncId> {
        let entry = DeclarationAnnotation(wireMetadata.funcs.get(id), CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD) ?? return None
        return if (entry.present) { Some(UInt32(entry.bits)) } else { None }
    }

    private func FactoryName(extra: Option<WireDeclExtra>): String {
        let id = extra.map({ data => data.factory }) ?? ARENA_INVALID_ID
        return if (id == ARENA_INVALID_ID) { "none" } else { typeArena.ReadString(id) }
    }

    public func FunctionAnnotationFactory(id: FuncId): String { FactoryName(wireMetadata.funcs.get(id)) }
    public func GlobalAnnotationFactory(id: GlobalId): String { FactoryName(wireMetadata.globals.get(id)) }
    public func ConstructorAnnotationFactory(id: UInt32): String {
        if (let Some(extra) <- wireMetadata.ctors.get(id)) { return FactoryName(extra) }
        let factory = typeArena.ReadEnumConstructor(id).annoFactoryName
        return if (factory == ARENA_INVALID_ID) { "none" } else { typeArena.ReadString(factory) }
    }
    public func DefinitionAnnotationFactory(id: DefId): String { FactoryName(wireMetadata.defs.get(id)) }

    public func FunctionLinkTypeInfo(id: FuncId): BasicLinkage {
        LinkageOf(wireMetadata.funcs.get(id), typeArena.ReadFunction(id).linkage)
    }

    public func GlobalLinkTypeInfo(id: GlobalId): BasicLinkage {
        LinkageOf(wireMetadata.globals.get(id), typeArena.ReadGlobal(id).linkage)
    }

    public init(typeArena: ChirTypeArena, name!: String = "", access!: UInt8 = 0,
        phase!: UInt8 = ToCHIRPhaseIndex(ToCHIRPhase.RAW), path!: String = "") {
        this.typeArena = typeArena
        this.name = name
        this.access = access
        this.phase = phase
        this.path = path
    }

    public static func BuildFromWirePackage(wire: ChirArenaWirePackage): ChirArenaPackage {
        let pkg = ChirArenaPackage(wire.types, name: wire.name, access: wire.access, phase: wire.phase, path: wire.path)
        pkg.typeArena.SetPackageInitFuncIds(wire.initFunc, wire.literalInit)
        pkg.globals.add(all: wire.globals)
        pkg.definitions.add(all: wire.definitions)
        pkg.wireGlobalIds = Some(pkg.globals.toArray())
        pkg.wireDeclIds = Some(pkg.definitions.toArray())
        pkg.wireMetadata = wire.metadata
        for (body in wire.functions) { pkg.AddFunctionBody(body.FunctionId(), body) }
        pkg.wireFuncIds = Some(Array<FuncId>(wire.functions.size, { i => wire.functions[i].FunctionId() }))
        return pkg
    }

    // All requested wire outputs and reflection parameters have been emitted.
    // Keep only declaration queries made through the public CodeGen accessors
    // (plus function diagnostic locations when runtime call constraints exist).
    public func ReleaseWireMetadataForCodeGen(): Unit {
        MarkGlobalUsesDirty()
        if (wireMetadata.captureWire) { return }
        let constraintMask = ArenaAttr(Attribute.NO_HEAP_ALLOC) | ArenaAttr(Attribute.NO_WRITE_BARRIER) |
            ArenaAttr(Attribute.NO_WRITE_BARRIER_REC)
        var keepFuncLocations = false
        for (body in SnapshotBodies()) {
            if (let Some(fnBody) <- body) {
                if ((typeArena.ReadFunction(fnBody.FunctionId()).attrHigh & constraintMask) != 0) {
                    keepFuncLocations = true
                    break
                }
            }
        }
        let kept = WireMetadata()
        kept.captureWire = false
        for ((source, target, keepLoc) in [
            (wireMetadata.funcs, kept.funcs, keepFuncLocations),
            (wireMetadata.globals, kept.globals, false),
            (wireMetadata.defs, kept.defs, false),
            (wireMetadata.ctors, kept.ctors, false)]) {
            for ((id, extra) in source) {
                var row = WireDeclExtra()
                row.factory = extra.factory
                if (keepLoc) { row.loc = extra.loc }
                let start = kept.annotations.size
                for (i in 0..extra.annotations.len) {
                    let entry = wireMetadata.annotations[extra.annotations.start + i]
                    if (entry.kind == CHIRFB_ANNOTATION_LINK_TYPE_INFO ||
                        entry.kind == CHIRFB_ANNOTATION_IS_AUTO_ENV_CLASS ||
                        entry.kind == CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD ||
                        (keepLoc && entry.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING)) {
                        kept.annotations.Add(entry)
                    }
                }
                row.annotations = ArenaSpan(start: start, len: kept.annotations.size - start)
                if (!row.IsEmpty()) { target[id] = row }
            }
        }
        wireMetadata = kept
    }

    public func ToWirePackage(): ChirArenaWirePackage {
        return ProjectWirePackage(includeFunctionDeclarations: true)
    }

    func ProjectWirePackage(includeFunctionDeclarations!: Bool): ChirArenaWirePackage {
        let ids = synchronized(bodyMutex) { wireFuncIds } ?? Array<FuncId>(Int64(typeArena.FunctionCount()), { i => UInt32(i) })
        let bodySlots = SnapshotBodies()
        let getBody = { id: FuncId =>
            if (Int64(id) < bodySlots.size) { bodySlots[Int64(id)] } else { None<ChirFuncArena> }
        }
        let functions = if (includeFunctionDeclarations) {
            Array<ChirFuncArena>(ids.size, { i => getBody(ids[i]) ?? WireDeclaration(ids[i]) })
        } else {
            let defined = ArrayList<ChirFuncArena>()
            for (id in ids) {
                if (let Some(body) <- getBody(id)) {
                    if (typeArena.ReadFunction(id).defined) { defined.add(body) }
                } else {
                    ArenaRequire(!typeArena.ReadFunction(id).defined, "cannot serialize a detached function body")
                }
            }
            defined.toArray()
        }
        let globalIds = if (let Some(catalog) <- wireGlobalIds) { catalog.clone() }
            else { Array<GlobalId>(Int64(typeArena.GlobalCount()), { i => UInt32(i) }) }
        let declIds = synchronized(bodyMutex) { wireDeclIds?.clone() } ??
            Array<DefId>(Int64(typeArena.DefinitionCount()), { i => UInt32(i) })
        let wire = ChirArenaWirePackage(name, typeArena, functions, globals: globalIds, definitions: declIds,
            access: access, phase: phase, path: path)
        wire.metadata = wireMetadata
        return wire
    }

    private func WireDeclaration(id: FuncId): ChirFuncArena {
        let row = typeArena.ReadFunction(id)
        ArenaRequire(!row.defined, "cannot serialize a detached function body")
        let body = ChirFuncArena(typeArena, functionId: id)
        if (row.signature == ARENA_INVALID_ID) { return body }
        let sig = typeArena.ReadType(row.signature)
        let declared = wireMetadata.declarationParams.get(id)
        let count = if (let Some(params) <- declared) { UInt32(params.size) } else { max(1u32, sig.argLen) - 1 }
        for (i in 0..count) {
            let stored = declared.map({ params => params[Int64(i)] })
            let ty = if (let Some(param) <- stored) { param.typeId } else { typeArena.TypeArgument(row.signature, i) }
            let param = body.CreateValue(ARENA_PARAMETER, ty, meta: i)
            if (let Some(info) <- stored) {
                body.SetValueMetadata(param, ty, info.attrBits, info.attrHigh, name: info.name, sourceName: info.sourceName,
                    loc: body.EncodeLocation(typeArena.DecodeFunctionLocation(info.loc)))
                if (info.annotations.len != 0) {
                    body.SetValueAnnotations(param, Array<ArenaAnnotationSlot>(Int64(info.annotations.len), { i =>
                        let entry = wireMetadata.annotations[info.annotations.start + UInt32(i)]
                        let bits = if (entry.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING) {
                            body.EncodeLocation(typeArena.DecodeFunctionLocation(entry.bits))
                        } else if (entry.kind == ARENA_ANNOTATION_FACTORY_INFO) {
                            let ids = ArenaSpan.Unpack(entry.bits)
                            body.StoreIds(Array<GlobalId>(Int64(ids.len),
                                { j => typeArena.DeclarationIdAt(ids, UInt32(j)) })).Pack()
                        } else { entry.bits }
                        ArenaAnnotationSlot(entry.kind, bits, present: entry.present)
                    }))
                }
            }
            if (i >= row.defaultHelpers.len) { continue }
            let helper = typeArena.DeclarationIdAt(row.defaultHelpers, i)
            if (helper != ARENA_INVALID_ID) {
                let value = body.CreateValue(ARENA_FUNCTION, typeArena.ReadFunction(helper).signature, meta: helper)
                body.SetParameterDefaultValue(param, value)
            }
        }
        return body
    }

    public static func BuildFromLegacyPackage(pkg: Package): ChirArenaPackage {
        let arena = BuildFromLegacyPackageParallel(pkg, 1)
        for (body in arena.bodies) {
            if (let Some(fn) <- body) {
                try {
                    fn.Freeze()
                } catch (e: IllegalArgumentException) {
                    let row = arena.typeArena.ReadFunction(fn.FunctionId())
                    throw IllegalArgumentException("cannot freeze " + arena.typeArena.ReadString(row.name) +
                        " for CodeGen: " + e.message)
                }
            }
        }
        return arena
    }

    public static func BuildFromLegacyPackageParallel(pkg: Package, threadNum: Int64, detachLegacy!: Bool = false,
        context!: Option<CHIRContext> = None): ChirArenaPackage {
        // Legacy callers still pass a context. Import now owns its type arena.
        let _ = context
        ArenaRequire(threadNum > 0, "arena import needs at least one worker")
        let types = ChirTypeArena()
        types.ImportPackageDecls(pkg, distinctDefinitions: true)
        let arena = ChirArenaPackage(types, name: pkg.GetName(), access: UInt8(AccessLevelIndex(pkg.GetPackageAccessLevel())))
        arena.ImportPackageMetadata(pkg)
        let work = ArrayList<Function>()
        // Ordered pre-registration followed by read-only Prepared* lookups
        // gives every worker count the same shared IDs.
        for (fn in pkg.GetGlobalFuncsWithBody()) {
            if (arena.functionIds.contains(fn.nodeId)) { continue }
            arena.functionIds[fn.nodeId] = types.ImportFunctionDecl(fn)
            ChirArenaImporter.PrepareFunction(fn, arena)
            work.add(fn)
        }

        let imported = Array<Option<ChirFuncArena>>(work.size, repeat: None)
        types.WithReadOnlyTypes({ =>
            ArenaRunSlotWorkers(work.size, threadNum, { _ =>
                { i: Int64 => imported[i] = ChirArenaImporter.ImportPreparedFunction(work[i], arena) }
            })
        })
        for (i in 0..imported.size) {
            let body = imported[i].getOrThrow()
            let id = body.FunctionId()
            arena.AddFunctionBody(id, body)
            arena.RecordDefinedDeclaration(id, work[i])
        }
        // Release the input only after every body has been imported and published.
        if (detachLegacy) {
            for (fn in work) { ChirArenaImporter.ReleaseLegacyBody(fn) }
        }
        return arena
    }

    private func ImportPackageMetadata(pkg: Package): Unit {
        let seenGlobals = HashSet<GlobalId>()
        let seenDefs = HashSet<DefId>()
        let seenFuncs = HashSet<FuncId>()
        let seenConstInits = HashSet<FuncId>()
        for (global in pkg.GetGlobalVarsRef()) {
            let id = typeArena.ImportGlobal(global)
            if (seenGlobals.contains(id)) { continue }
            seenGlobals.add(id)
            globals.add(id)
            if (global.IsSrcCodeImported()) { srcCodeImportedVars.add(id) }
            if (global.TestAttr(Attribute.CONST) && (let Some(initializer) <- global.GetInitFunc())) {
                let initId = typeArena.ImportFunctionDecl(initializer)
                if (!seenConstInits.contains(initId)) {
                    seenConstInits.add(initId)
                    initFuncsForConstVar.add(initId)
                }
            }
        }
        for (def in pkg.GetAllCustomTypeDef()) {
            let id = typeArena.ImportDefinition(def)
            if (seenDefs.contains(id)) { continue }
            seenDefs.add(id)
            definitions.add(id)
        }
        for (fn in pkg.GetGlobalFunctionsRef()) {
            if (!fn.IsSrcCodeImported()) { continue }
            let id = typeArena.ImportFunctionDecl(fn)
            if (!seenFuncs.contains(id)) {
                seenFuncs.add(id)
                srcCodeImportedFuncs.add(id)
            }
        }
    }

    public func RegisterFunctionId(fn: Function, id: FuncId): Unit {
        typeArena.ReadFunction(id)
        synchronized(bodyMutex) {
            if ((let Some(active) <- functionIds.get(fn.nodeId)) && active != id) {
                throw IllegalStateException("clear the registered function ID before rebinding it")
            }
            functionIds[fn.nodeId] = id
            if (fn.IsFuncWithBody()) { definedDeclarations[id] = fn }
        }
    }

    func RecordDefinedDeclaration(id: FuncId, fn: Function): Unit {
        synchronized(bodyMutex) { definedDeclarations[id] = fn }
    }

    func IsDefinedDeclaration(id: FuncId, fn: Function): Bool {
        synchronized(bodyMutex) {
            let defined = definedDeclarations.get(id) ?? return false
            return refEq(defined, fn)
        }
    }

    public func ClearFunctionId(fn: Function): Unit {
        synchronized(bodyMutex) {
            if ((let Some(id) <- functionIds.remove(fn.nodeId)) &&
                (let Some(defined) <- definedDeclarations.get(id)) && refEq(defined, fn)) {
                definedDeclarations.remove(id)
            }
        }
    }

    public func FindFunctionId(fn: Function): Option<FuncId> {
        synchronized(bodyMutex) { functionIds.get(fn.nodeId) }
    }

    public func FunctionCount(): UInt32 { typeArena.FunctionCount() }

    public func GetBody(id: FuncId): Option<ChirFuncArena> {
        synchronized(bodyMutex) {
            if (Int64(id) >= bodies.size) { return None }
            return bodies[Int64(id)]
        }
    }

    // Parallel pass workers own body contents and never edit the directory.
    func SnapshotBodies(): Array<Option<ChirFuncArena>> {
        synchronized(bodyMutex) { bodies.toArray() }
    }

    public func HasBody(id: FuncId): Bool { GetBody(id).isSome() }

    func AddDefinition(id: DefId): Unit {
        synchronized(bodyMutex) {
            if (let Some(catalog) <- wireDeclIds) {
                if (catalog.contains(id)) { return }
                wireDeclIds = Some(catalog.concat([id]))
            }
            definitions.add(id)
        }
    }

    public func SetBody(id: FuncId, body: ChirFuncArena): Unit { PublishBody(id, body, true) }

    public func AddFunctionBody(id: FuncId, body: ChirFuncArena): Unit { PublishBody(id, body, false) }

    private func PublishBody(id: FuncId, body: ChirFuncArena, replace: Bool): Unit {
        ArenaRequire(id != ARENA_INVALID_ID && id == body.FunctionId() &&
            refEq((body.Types() as ChirTypeArena).getOrThrow(), typeArena), "body belongs to another function or package")
        typeArena.ReadFunction(id)
        synchronized(bodyMutex) {
            while (bodies.size <= Int64(id)) { bodies.add(None) }
            ArenaRequire(replace || bodies[Int64(id)].isNone(), "arena function body is already present")
            if ((let Some(catalog) <- wireFuncIds) && !replace && !catalog.contains(id)) { wireFuncIds = Some(catalog.concat([id])) }
            if (let Some(previous) <- bodies[Int64(id)]) {
                if (!previous.DetachUseIndex(globalUsesDirtyFlag)) { secondaryUseBodies-- }
            }
            if (!body.AttachUseIndex(globalUsesDirtyFlag)) { secondaryUseBodies++ }
            bodies[Int64(id)] = Some(body)
            globalUsesDirtyFlag.store(true)
        }
    }

    public func DetachBody(id: FuncId): Unit {
        synchronized(bodyMutex) {
            if (Int64(id) < bodies.size) {
                if (let Some(previous) <- bodies[Int64(id)]) {
                    if (!previous.DetachUseIndex(globalUsesDirtyFlag)) { secondaryUseBodies-- }
                }
                bodies[Int64(id)] = None
                globalUsesDirtyFlag.store(true)
            }
        }
    }

    // Passes can request a rebuild directly after a batch of edits.
    public func MarkGlobalUsesDirty(): Unit {
        synchronized(bodyMutex) {
            globalUsesDirtyFlag.store(true)
            // Readers may still own a snapshot of the previous pass.
            if (!functionUseIndex.isEmpty()) { functionUseIndex = HashMap<FuncId, ArrayList<(FuncId, ExprId)>>() }
            if (!globalUseIndex.isEmpty()) { globalUseIndex = HashMap<GlobalId, ArrayList<(FuncId, ExprId)>>() }
        }
    }

    public func EnsureGlobalUses(jobs!: Int64 = 1): Unit {
        if (!UsesNeedRebuild()) { return }
        synchronized(bodyMutex) {
            if (UsesNeedRebuild()) { RebuildGlobalUsesLocked(jobs) }
        }
    }

    private func UsesNeedRebuild(): Bool {
        if (globalUsesDirtyFlag.load()) { return true }
        let epoch = cachedSharedEpoch.load()
        return epoch >= 0 && epoch != typeArena.sharedUseEpoch.load()
    }

    // Run after body editors have joined. Each reference occurrence gets an entry.
    public func RebuildGlobalUses(jobs!: Int64 = 1): Unit {
        synchronized(bodyMutex) { RebuildGlobalUsesLocked(jobs) }
    }

    private func RebuildGlobalUsesLocked(jobs: Int64): Unit {
        globalUsesDirtyFlag.store(true)
        functionUseIndex.clear()
        globalUseIndex.clear()
        let functionCount = UInt64(typeArena.FunctionCount())
        if (jobs <= 1 || bodies.size <= 1) {
            for (entry in bodies) {
                let body = entry ?? continue
                WalkGlobalUses(body, functionCount, { isFunction, symbol, expr =>
                    RecordUse(isFunction, symbol, body.FunctionId(), expr)
                })
            }
        } else {
            let rows = Array<Option<ArrayList<(Bool, UInt32, ExprId)>>>(bodies.size, repeat: None)
            ArenaRunSlotWorkers(rows.size, jobs, { _ =>
                { i: Int64 =>
                    if (let Some(body) <- bodies[i]) {
                        let uses = ArrayList<(Bool, UInt32, ExprId)>()
                        WalkGlobalUses(body, functionCount, { isFunction, symbol, expr =>
                            uses.add((isFunction, symbol, expr))
                        })
                        if (!uses.isEmpty()) { rows[i] = Some(uses) }
                    }
                }
            })
            // Publish occurrences in the same function, expression and operand order as the serial walk.
            for (i in 0..rows.size) {
                if (let Some(uses) <- rows[i]) {
                    for ((isFunction, symbol, expr) in uses) { RecordUse(isFunction, symbol, UInt32(i), expr) }
                }
            }
        }
        cachedSharedEpoch.store(if (secondaryUseBodies == 0) { -1 } else { typeArena.ObserveSharedUses() })
        @When[test]
        let _ = rebuildCount++
        globalUsesDirtyFlag.store(false)
    }

    private func WalkGlobalUses(body: ChirFuncArena, functionCount: UInt64,
        visit: (Bool, UInt32, ExprId) -> Unit): Unit {
        let spawnKind = UInt8(ExprKindIndex(ExprKind.SPAWN))
        let trySpawnKind = UInt8(ExprKindIndex(ExprKind.TRY_SPAWN))
        for (expr in 0..body.ExprCount()) {
            let row = body.ReadExpr(expr)
            if ((row.flags & ARENA_DELETED) != 0) { continue }
            for (operand in 0..body.FirstSuccessor(expr)) {
                let value = body.Operand(expr, operand)
                let tag = ArenaValueTag(value)
                if (tag == ARENA_FUNCTION || tag == ARENA_GLOBAL) {
                    visit(tag == ARENA_FUNCTION, body.ReadValue(value).meta, expr)
                }
            }
            if (row.kind == spawnKind || row.kind == trySpawnKind) {
                let execute = body.WordAt(body.Payload(expr), 0)
                if (execute < functionCount) { visit(true, UInt32(execute), expr) }
            }
            let annotations = body.ExprAnnotations(expr)
            for (j in 0..annotations.len) {
                let entry = body.ReadAnnotation(annotations, j)
                if (!entry.present) { continue }
                if (entry.kind == CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD && entry.bits < functionCount) {
                    visit(true, UInt32(entry.bits), expr)
                } else if (entry.kind == ARENA_ANNOTATION_FACTORY_INFO) {
                    let ids = ArenaSpan.Unpack(entry.bits)
                    for (k in 0..ids.len) { visit(false, body.IdAt(ids, k), expr) }
                }
            }
        }
    }

    private func RecordUse(isFunction: Bool, symbol: UInt32, owner: FuncId, expr: ExprId): Unit {
        let index = if (isFunction) { functionUseIndex } else { globalUseIndex }
        let uses = index.get(symbol) ?? ArrayList<(FuncId, ExprId)>()
        if (uses.isEmpty()) { index[symbol] = uses }
        uses.add((owner, expr))
    }
}
