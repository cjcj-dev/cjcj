package cjcj::chir

import cjcj::basic.Linkage as BasicLinkage
import std.collection.*
import std.sync.{AtomicBool, AtomicInt64, Mutex}

public class ChirArenaPackage {
    public let typeArena: ChirTypeArena
    public let name: String
    public let globals = ArrayList<GlobalId>()
    public let definitions = ArrayList<DefId>()
    public let moduleInlineAsms = ArrayList<String>()
    public let moduleInlineAsmSymbols = ArrayList<String>()
    public let appliedPluginHiddenParams = HashMap<String, HashSet<String>>()
    public let srcCodeImportedFuncs = ArrayList<FuncId>()
    public let codegenSourceImports = HashSet<FuncId>()
    // The BCHIR interpreter does not support GET_RTTI or GET_RTTI_STATIC.
    var nativeTypeGuards = false
    // Late package passes run outside ChirPassManager but share its job limit.
    var passJobs = 1i64
    let localFrozenFuncs = HashSet<FuncId>()
    private var gcLeafFunctions = HashSet<FuncId>()
    public let srcCodeImportedVars = ArrayList<GlobalId>()
    public let initFuncsForConstVar = ArrayList<FuncId>()
    public var importsInitFunc: FuncId = ARENA_INVALID_ID
    public var literalImportsInitFunc: FuncId = ARENA_INVALID_ID
    public let dependentInitPackages = ArrayList<(String, FuncId)>()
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
    let access: UInt8
    private let phase: UInt8
    private let path: String
    private var wireGlobalIds: Option<Array<GlobalId>> = None
    private var wireFuncIds: Option<Array<FuncId>> = None
    private var wireDeclIds: Option<Array<DefId>> = None
    var wireMetadata = WireMetadata()
    // Present only while declarations are frozen; see WithMethodIndex.
    var methodIndex: Option<ArenaMethodIndex> = None
    private var reflectionParameters: Option<HashMap<FuncId, Array<ArenaParameterMetadata>>> = None
    private var reflectionReleased = false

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

    public func IsCapturedClass(id: DefId): Bool {
        let entry = DeclarationAnnotation(wireMetadata.defs.get(id), CHIRFB_ANNOTATION_IS_CAPTURED_CLASS_IN_CC) ??
            return false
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

    // Freezes declarations, indexes their methods and runs body, which must join
    // every worker it starts.
    func WithMethodIndex<T>(body: () -> T): T {
        typeArena.WithReadOnlyTypes({ =>
            methodIndex = ArenaMethodIndex(this)
            try { body() } finally { methodIndex = None }
        })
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
    public func MemberAnnotationFactory(id: UInt32): String { FactoryName(wireMetadata.members.get(id)) }

    private func DeclarationLocation(extra: Option<WireDeclExtra>): DebugLocation {
        typeArena.DecodeFunctionLocation(extra.map({ row => row.loc }) ?? 0u64)
    }

    public func FunctionLocation(id: FuncId): DebugLocation { DeclarationLocation(wireMetadata.funcs.get(id)) }
    public func GlobalLocation(id: GlobalId): DebugLocation { DeclarationLocation(wireMetadata.globals.get(id)) }
    public func DefinitionLocation(id: DefId): DebugLocation { DeclarationLocation(wireMetadata.defs.get(id)) }
    public func MemberLocation(id: UInt32): DebugLocation { DeclarationLocation(wireMetadata.members.get(id)) }
    public func ConstructorLocation(id: UInt32): DebugLocation { DeclarationLocation(wireMetadata.ctors.get(id)) }

    public func FunctionOriginalName(id: FuncId): StrId {
        wireMetadata.funcs.get(id).map({ row => row.originalName }) ?? ARENA_INVALID_ID
    }

    public func FunctionOriginalSignature(id: FuncId): ChirTypeId {
        wireMetadata.funcs.get(id).map({ row => row.originalSig }) ?? ARENA_INVALID_ID
    }

    public func FunctionOriginalGenerics(id: FuncId): ArenaSpan {
        wireMetadata.funcs.get(id).map({ row => row.originalGenerics }) ?? ArenaSpan()
    }

    // Share the compact snapshot made before declaration-only bodies are detached.
    public func BindReflectionParameters(parameters: HashMap<FuncId, Array<ArenaParameterMetadata>>): Unit {
        reflectionParameters = Some(parameters)
    }

    public func FunctionParameters(id: FuncId): Array<ArenaParameterMetadata> {
        if (let Some(parameters) <- reflectionParameters) {
            return parameters.get(id) ?? Array<ArenaParameterMetadata>()
        }
        if (wireMetadata.captureWire && !reflectionReleased) { return ReadWireParameters(id) }
        return Array<ArenaParameterMetadata>()
    }

    private func ReadWireParameters(id: FuncId): Array<ArenaParameterMetadata> {
        let current = GetBody(id)
        if (current.isNone() && typeArena.ReadFunction(id).defined) { return Array<ArenaParameterMetadata>() }
        let body = current ?? WireDeclaration(id)
        let values = if (body.RootGroup() != ARENA_INVALID_ID) {
            ArenaOptParameters(body, body.ReadGroup(body.RootGroup()))
        } else {
            let params = ArrayList<ValId>()
            for (i in 0..body.ValueCount()) {
                let value = body.ValueIdAt(i)
                if (ArenaValueTag(value) == ARENA_PARAMETER) { params.add(value) }
            }
            params.toArray()
        }
        return values.map({ value =>
            let (_, source) = body.ValueNames(value)
            let name = if (source == ARENA_INVALID_ID) { "" } else { typeArena.ReadString(source) }
            let key = (UInt64(id) << 32) | UInt64(value)
            let factory = wireMetadata.params.get(key).map({ extra => extra.factory }) ?? ARENA_INVALID_ID
            ArenaParameterMetadata(name, body.ReadValue(value).typeId, factory)
        })
    }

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

    public func Clone(): ChirArenaPackage {
        let clonedTypes = typeArena.Clone()
        let copy = ChirArenaPackage(clonedTypes, name: name, access: access, phase: phase, path: path)
        copy.globals.add(all: globals)
        copy.definitions.add(all: definitions)
        copy.moduleInlineAsms.add(all: moduleInlineAsms)
        copy.moduleInlineAsmSymbols.add(all: moduleInlineAsmSymbols)
        for ((k, set) in appliedPluginHiddenParams) {
            copy.appliedPluginHiddenParams[k] = HashSet<String>(set)
        }
        copy.srcCodeImportedFuncs.add(all: srcCodeImportedFuncs)
        copy.codegenSourceImports.add(all: codegenSourceImports)
        copy.nativeTypeGuards = nativeTypeGuards
        copy.localFrozenFuncs.add(all: localFrozenFuncs)
        copy.srcCodeImportedVars.add(all: srcCodeImportedVars)
        copy.initFuncsForConstVar.add(all: initFuncsForConstVar)
        copy.importsInitFunc = importsInitFunc
        copy.literalImportsInitFunc = literalImportsInitFunc
        copy.dependentInitPackages.add(all: dependentInitPackages)
        for ((k, v) in maybeUnreachable) { copy.maybeUnreachable[k] = v }
        copy.wireGlobalIds = wireGlobalIds.map({ ids => ids.clone() })
        copy.wireFuncIds = wireFuncIds.map({ ids => ids.clone() })
        copy.wireDeclIds = wireDeclIds.map({ ids => ids.clone() })
        copy.wireMetadata = wireMetadata.Clone()
        if (let Some(refParams) <- reflectionParameters) {
            let clonedRef = HashMap<FuncId, Array<ArenaParameterMetadata>>()
            for ((k, v) in refParams) { clonedRef[k] = v.clone() }
            copy.reflectionParameters = Some(clonedRef)
        }
        copy.reflectionReleased = reflectionReleased
        let snapshot = SnapshotBodies()
        for (i in 0..snapshot.size) {
            if (let Some(body) <- snapshot[i]) {
                copy.AddFunctionBody(UInt32(i), body.Clone(clonedTypes))
            }
        }
        return copy
    }

    public static func BuildFromWirePackage(wire: ChirArenaWirePackage): ChirArenaPackage {
        let pkg = ChirArenaPackage(wire.types, name: wire.name, access: wire.access, phase: wire.phase, path: wire.path)
        pkg.typeArena.SetPackageInitFuncIds(wire.initFunc, wire.literalInit)
        pkg.globals.add(all: wire.globals)
        pkg.definitions.add(all: wire.definitions)
        pkg.moduleInlineAsms.add(all: wire.moduleAsm)
        pkg.moduleInlineAsmSymbols.add(all: wire.moduleAsmSymbols)
        pkg.wireGlobalIds = Some(pkg.globals.toArray())
        pkg.wireDeclIds = Some(pkg.definitions.toArray())
        pkg.wireMetadata = wire.metadata
        for (body in wire.functions) { pkg.AddFunctionBody(body.FunctionId(), body) }
        pkg.wireFuncIds = Some(Array<FuncId>(wire.functions.size, { i => wire.functions[i].FunctionId() }))
        return pkg
    }

    private func NeedsRuntimeConstraintLocations(): Bool {
        let constraintMask = ArenaAttr(Attribute.NO_HEAP_ALLOC) | ArenaAttr(Attribute.NO_WRITE_BARRIER) |
            ArenaAttr(Attribute.NO_WRITE_BARRIER_REC)
        for (body in SnapshotBodies()) {
            if (let Some(fnBody) <- body) {
                if ((typeArena.ReadFunction(fnBody.FunctionId()).attrHigh & constraintMask) != 0) {
                    return true
                }
            }
        }
        return false
    }

    // Full wire packages still need their complete serialization directory.
    public func ReleaseWireMetadataForCodeGen(keepFuncLocations!: Bool = false, keepLocations!: Bool = false,
        keepDebugOriginals!: Bool = false, keepReflection!: Bool = false, keepWarnings!: Bool = false): Unit {
        MarkGlobalUsesDirty()
        reflectionReleased = !keepReflection
        if (!keepReflection) { reflectionParameters = None }
        if (keepReflection && reflectionParameters.isNone()) {
            let parameters = HashMap<FuncId, Array<ArenaParameterMetadata>>()
            for (id in 0..FunctionCount()) {
                let params = ReadWireParameters(id)
                if (!params.isEmpty()) { parameters[id] = params }
            }
            reflectionParameters = Some(parameters)
        }
        if (wireMetadata.captureWire) { return }
        let runtimeDiagnostics = keepWarnings || NeedsRuntimeConstraintLocations()
        let kept = WireMetadata()
        kept.captureWire = false
        for ((source, target) in [(wireMetadata.funcs, kept.funcs), (wireMetadata.globals, kept.globals),
            (wireMetadata.defs, kept.defs), (wireMetadata.ctors, kept.ctors)]) {
            let isFunction = refEq(source, wireMetadata.funcs)
            let keepLoc = keepLocations || (isFunction && (keepFuncLocations || runtimeDiagnostics))
            let keepCaptured = (keepDebugOriginals || keepLocations) && refEq(source, wireMetadata.defs)
            for ((id, extra) in source) {
                var row = WireDeclExtra()
                row.factory = extra.factory
                if (keepLoc) { row.loc = extra.loc }
                if (isFunction && keepDebugOriginals) {
                    row.originalName = extra.originalName
                    row.originalSig = extra.originalSig
                    row.originalGenerics = extra.originalGenerics
                }
                let start = kept.annotations.size
                for (i in 0..extra.annotations.len) {
                    let entry = wireMetadata.annotations[extra.annotations.start + i]
                    if (entry.kind == CHIRFB_ANNOTATION_LINK_TYPE_INFO ||
                        entry.kind == CHIRFB_ANNOTATION_IS_AUTO_ENV_CLASS ||
                        entry.kind == CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD ||
                        (keepCaptured && entry.kind == CHIRFB_ANNOTATION_IS_CAPTURED_CLASS_IN_CC) ||
                        (isFunction && runtimeDiagnostics &&
                            entry.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING)) {
                        kept.annotations.Add(entry)
                    }
                }
                row.annotations = ArenaSpan(start: start, len: kept.annotations.size - start)
                if (!row.IsEmpty()) { target[id] = row }
            }
        }
        if (keepLocations || keepReflection) {
            for ((id, extra) in wireMetadata.members) {
                var row = WireDeclExtra()
                if (keepLocations) { row.loc = extra.loc }
                if (keepReflection) { row.factory = extra.factory }
                if (!row.IsEmpty()) { kept.members[id] = row }
            }
        }
        wireMetadata = kept
    }

    // Call after ReleaseWireMetadataForCodeGen has saved the reflection parameters.
    public func FreezeCodeGenBodies(): Unit {
        for (id in 0..FunctionCount()) {
            let row = typeArena.ReadFunction(id)
            if (row.name == ARENA_INVALID_ID || !row.defined) {
                DetachBody(id)
            } else if (let Some(body) <- GetBody(id)) {
                body.Freeze()
            }
        }
        gcLeafFunctions = ArenaGCLeafProver(this).Run()
    }

    // Code generation detaches bodies and declares functions in parallel, so the proof is made once at freeze.
    public func IsProvenGCLeaf(id: FuncId): Bool { gcLeafFunctions.contains(id) }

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
            moduleAsm: moduleInlineAsms.toArray(), moduleAsmSymbols: moduleInlineAsmSymbols.toArray(),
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

    func UsesNeedRebuild(): Bool {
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
