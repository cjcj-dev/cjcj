package cjcj::chir

import std.collection.*
import cjcj::basic.LinkageToInt as BasicLinkageIndex

func ArenaScalarConstant(types: ChirTypeArena, typeId: ChirTypeId, kind: LiteralKind, bits: UInt64): ConstId {
    var row = ConstSlot()
    row.typeId = typeId
    row.kind = UInt8(LiteralKindIndex(kind))
    row.bits = bits
    return types.InternConstant(row)
}

func ArenaSymbolName(types: ChirTypeReader, id: StrId): String {
    if (id == ARENA_INVALID_ID) { return "" }
    let name = types.ReadString(id)
    return if (name.startsWith("@") || name.startsWith("%")) { name[1..] } else { name }
}

func ArenaFunctionDebugLocation(pkg: ChirArenaPackage, id: FuncId): DebugLocation {
    let types = pkg.typeArena
    let extra = pkg.wireMetadata.funcs.get(id) ?? WireDeclExtra()
    let packed = if (extra.loc != 0) { extra.loc } else { types.ReadFunction(id).propLoc }
    return types.DecodeFunctionLocation(packed)
}

func ArenaSetFunctionLinkage(pkg: ChirArenaPackage, id: FuncId, value: UInt8): Unit {
    let types = pkg.typeArena
    var row = types.ReadFunction(id)
    row.linkage = value
    types.SetFunction(id, row)
    let metadata = pkg.wireMetadata
    var extra = metadata.funcs.get(id) ?? WireDeclExtra()
    extra.annotations = ArenaUpdateAnnotations(metadata, extra.annotations,
        [ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO, UInt64(value))])
    metadata.funcs[id] = extra
}

// Publish a single span for the entire declaration. Existing spans can be
// shared by aliases, so only append when the completed sequence changes.
private func ArenaUpdateAnnotations(metadata: WireMetadata, previous: ArenaSpan,
    replacements: Array<ArenaAnnotationSlot>): ArenaSpan {
    if (replacements.isEmpty()) { return previous }
    if (previous.len == 0) { return metadata.annotations.Append(replacements) }
    let merged = ArrayList<ArenaAnnotationSlot>(Int64(previous.len) + replacements.size)
    for (i in 0..previous.len) {
        let entry = metadata.annotations[previous.start + i]
        if (!replacements.any({ a => a.kind == entry.kind })) { merged.add(entry) }
    }
    merged.add(all: replacements)
    if (merged.size == Int64(previous.len)) {
        var same = true
        for (i in 0..previous.len) {
            let a = metadata.annotations[previous.start + i]
            let b = merged[Int64(i)]
            if (a.kind != b.kind || a.bits != b.bits || a.present != b.present) { same = false; break }
        }
        if (same) { return previous }
    }
    return metadata.annotations.Append(merged.toArray())
}

// The generic arena importer leaves declaration-only CHIR metadata on the
// legacy shells. Capture the metadata used by the 5B passes at their boundary.
public func BuildArenaPhase5BPackage(declarations: Package, jobs!: Int64 = 1, detachLegacy!: Bool = false,
    context!: Option<CHIRContext> = None): ChirArenaPackage {
    let pkg = ChirArenaPackage.BuildFromLegacyPackageParallel(declarations, jobs, detachLegacy: detachLegacy,
        context: context)
    CaptureArenaDeclarationMetadata(pkg, declarations)
    return pkg
}

public func CaptureArenaDeclarationMetadata(pkg: ChirArenaPackage, declarations: Package): Unit {
    let functions = ArenaDeclarationFunctions(pkg, declarations)
    let canonical = ArenaCanonicalDeclarations(pkg, functions)
    ArenaCaptureAnnotations(pkg, declarations, canonical)
    ArenaCaptureFunctionMetadata(pkg, functions, canonical)
}

func ArenaDeclarationFunctions(pkg: ChirArenaPackage, declarations: Package): Array<(Function, FuncId)> {
    let types = pkg.typeArena
    let shells = declarations.GetGlobalFunctionsRef().clone()
    for (def in declarations.GetAllCustomTypeDef()) {
        shells.add(all: def.GetMethods())
    }
    let functions = ArrayList<(Function, FuncId)>(shells.size)
    var byName: Option<ArenaDeclarationIndex> = None
    for (fn in shells) {
        if (let Some(id) <- pkg.FindFunctionId(fn)) {
            functions.add((fn, id))
            continue
        }
        let prepared: Option<FuncId> = try { Some(types.PreparedFunction(fn)) } catch (_: NoneValueException) { None }
        if (let Some(id) <- prepared) {
            functions.add((fn, id))
            continue
        }
        // A decoded package may have IDs only for the serialized symbols.
        if (byName.isNone()) { byName = Some(ArenaDeclarationIndex(types)) }
        let id = byName.getOrThrow().Find(fn) ??
            throw IllegalStateException("missing arena function declaration: " + fn.GetIdentifier())
        functions.add((fn, id))
    }
    return functions.toArray()
}

class ArenaDeclarationIndex {
    private let types: ChirTypeArena
    private let ids = HashMap<String, ArrayList<FuncId>>()

    init(types: ChirTypeArena) {
        this.types = types
        for (id in 0..types.FunctionCount()) {
            let row = types.ReadFunction(id)
            if (row.name == ARENA_INVALID_ID) { continue }
            let mangled = ArenaDeclarationString(types, row.linkageName)
            let name = if (mangled.isEmpty()) { types.ReadString(row.name) } else { mangled }
            let candidates = ids.get(name) ?? ArrayList<FuncId>()
            if (candidates.isEmpty()) { ids[name] = candidates }
            candidates.add(id)
        }
    }

    func Find(fn: Function): Option<FuncId> {
        let mangled = fn.GetRawMangledName()
        let name = if (mangled.isEmpty()) { fn.GetIdentifier() } else { mangled }
        let candidates = ids.get(name) ?? return None
        var resolved: Option<FuncId> = None
        for (id in candidates) {
            let row = types.ReadFunction(id)
            if (ArenaDeclarationString(types, row.packageName) != fn.GetPackageName() ||
                !ArenaDeclarationTypeMatches(types, row.signature, fn.GetType(), HashMap<UInt32, Int64>(),
                    HashSet<Int64>())) { continue }
            if (resolved.isSome()) { throw IllegalStateException("ambiguous arena function declaration: " + name) }
            resolved = Some(id)
        }
        return resolved
    }
}

func ArenaCanonicalDeclarations(pkg: ChirArenaPackage, functions: Array<(Function, FuncId)>): Array<(Function, FuncId)> {
    let canonical = ArrayList<(Function, FuncId)>(functions.size)
    let indices = HashMap<FuncId, Int64>()
    for ((fn, id) in functions) {
        if (let Some(index) <- indices.get(id)) {
            let previous = canonical[index][0]
            let previousDefined = pkg.IsDefinedDeclaration(id, previous) || previous.IsFuncWithBody()
            let defined = pkg.IsDefinedDeclaration(id, fn) || fn.IsFuncWithBody()
            let paramCount = fn.GetNumOfParams()
            let previousParamCount = previous.GetNumOfParams()
            if (!previousDefined && (defined ||
                (previousParamCount == 0 && paramCount != 0) ||
                (previousParamCount == paramCount && previous.GetParamDftValHostParam().isNone() &&
                    fn.GetParamDftValHostParam().isSome()))) {
                canonical[index] = (fn, id)
            }
        } else {
            indices[id] = canonical.size
            canonical.add((fn, id))
        }
    }
    return canonical.toArray()
}

private func ArenaDeclarationString(types: ChirTypeReader, id: StrId): String {
    return if (id == ARENA_INVALID_ID) { "" } else { types.ReadString(id) }
}

// Wire types have their own nominal and generic IDs. Compare declaration
// identities and type arguments without importing shells into the wire arena.
private func ArenaDeclarationTypeMatches(types: ChirTypeReader, id: ChirTypeId, declaration: Option<Type>,
    wireBinders: HashMap<UInt32, Int64>, shellBinders: HashSet<Int64>): Bool {
    let ty = declaration ?? return id == ARENA_INVALID_ID
    if (id == ARENA_INVALID_ID) { return false }
    let row = types.ReadType(id)
    let args = ty.GetTypeArgsRef()
    if (row.kind != UInt8(TypeKindIndex(ty.GetTypeKind())) || row.modal != UInt8(ty.GetModalInfo().HashIndex()) ||
        Int64(row.argLen) != args.size) { return false }
    match (ty) {
        case fn: FuncType =>
            if (((row.flags & 1u16) != 0) != fn.HasVarArg() || ((row.flags & 2u16) != 0) != fn.IsCFunc()) { return false }
        case nominal: CustomType =>
            let def = types.ReadDefinition(row.defId)
            let shell = nominal.GetCustomTypeDef()
            if (ArenaDeclarationString(types, def.name) != shell.GetIdentifier() ||
                ArenaDeclarationString(types, def.packageName) != shell.GetPackageName()) { return false }
        case generic: GenericType =>
            if (ArenaDeclarationString(types, row.nameId) != generic.GetIdentifier()) { return false }
            // Match binders one-to-one across the signature. Record the pair
            // before checking bounds, which can refer back to the same binder.
            if (let Some(shellBinder) <- wireBinders.get(row.binderId)) { return shellBinder == generic.objectId }
            if (!shellBinders.add(generic.objectId)) { return false }
            wireBinders[row.binderId] = generic.objectId
            let bounds = generic.GetUpperBounds()
            if (Int64(row.auxLen) != bounds.size) { return false }
            for (i in 0..row.auxLen) {
                if (!ArenaDeclarationTypeMatches(types, types.TypeAuxiliary(id, i), Some(bounds[Int64(i)]),
                    wireBinders, shellBinders)) { return false }
            }
        case raw: RawArrayType => if (row.auxBits != raw.GetDims()) { return false }
        case array: VArrayType => if (row.auxBits != array.GetSize()) { return false }
        case _ => ()
    }
    for (i in 0..row.argLen) {
        if (!ArenaDeclarationTypeMatches(types, types.TypeArgument(id, i), Some(args[Int64(i)]),
            wireBinders, shellBinders)) { return false }
    }
    return true
}

private func ArenaDeclarationParamWidth(types: ChirTypeArena, defaults: ArenaSpan, index: UInt32): UInt32 {
    // WireDeclaration allocates the default helper value immediately after its parameter.
    return if (index < defaults.len && types.DeclarationIdAt(defaults, index) != ARENA_INVALID_ID) { 2u32 } else { 1u32 }
}

func ArenaCaptureFunctionMetadata(pkg: ChirArenaPackage, functions: Array<(Function, FuncId)>,
    canonical: Array<(Function, FuncId)>): Unit {
    for ((fn, id) in canonical) { ArenaCaptureFunctionABI(pkg, fn, id) }

    let types = pkg.typeArena
    let metadata = pkg.wireMetadata
    let ids = HashMap<Int64, FuncId>()
    for ((fn, id) in functions) { ids[fn.nodeId] = id }

    let featuresById = HashMap<FuncId, ArrayList<StrId>>()
    for ((fn, id) in functions) {
        ArenaCaptureFunctionHost(pkg, fn, id, ids)
        let declaredFeatures = fn.GetFeatures()
        if (declaredFeatures.isEmpty()) { continue }
        let features = featuresById.get(id) ?? ArrayList<StrId>()
        if (features.isEmpty()) { featuresById[id] = features }
        for (feature in declaredFeatures) {
            let featureId = types.strings.Intern(feature)
            if (!features.contains(featureId)) { features.add(featureId) }
        }
    }
    for ((id, features) in featuresById) {
        var extra = metadata.funcs.get(id) ?? WireDeclExtra()
        extra.features = types.StoreDeclarationIds(features.toArray())
        metadata.funcs[id] = extra
    }
}

private func ArenaCaptureFunctionABI(pkg: ChirArenaPackage, fn: Function, id: FuncId): Unit {
    let types = pkg.typeArena
    let metadata = pkg.wireMetadata
    var row = types.ReadFunction(id)
    // An explicit empty list suppresses signature-based parameter synthesis.
    if (metadata.captureWire && !row.defined && !pkg.HasBody(id)) {
        metadata.declarationParams[id] = Array<WireParameter>(fn.GetNumOfParams(), { i =>
            WireParameter(types, fn.GetParam(i), metadata)
        })
    }
    row.linkage = UInt8(BasicLinkageIndex(fn.GetLinkTypeInfo()))
    types.SetFunction(id, row)
    var extra = metadata.funcs.get(id) ?? WireDeclExtra()
    let entries = ArrayList<ArenaAnnotationSlot>(0)
    // CFFI wrappers consult declaration linkage before operand linkage.
    let preserve = metadata.captureWire || extra.annotations.len != 0
    if (preserve || (row.signature != ARENA_INVALID_ID && (types.ReadType(row.signature).flags & 2) != 0)) {
        entries.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO, UInt64(row.linkage)))
    }
    let skip = SkipKindIndex(fn.GetSkipCheck())
    if (preserve || skip != 0) { entries.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(skip))) }
    if (let Some(raw) <- fn.GetWrappedRawMethod()) {
        let rawId = pkg.FindFunctionId(raw) ?? types.BoundFunction(raw) ?? types.ImportFunctionDecl(raw)
        entries.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD, UInt64(rawId)))
    }
    let warning = fn.GetDebugLocationInfoForWarning()
    if (ToRangeIfNotZero(warning)[0]) {
        entries.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING,
            types.EncodeFunctionLocation(warning)))
    }
    extra.annotations = ArenaUpdateAnnotations(metadata, extra.annotations, entries.toArray())
    extra.loc = types.EncodeFunctionLocation(fn.GetDebugLocation())
    extra.localCounter = fn.localId
    extra.blockCounter = fn.blockId
    extra.groupCounter = fn.blockGroupId
    if (let Some(info) <- fn.originalLambdaInfo) {
        extra.originalSig = types.ImportType(info.funcType)
        extra.originalName = types.strings.Intern(info.funcName)
        extra.originalGenerics = types.StoreDeclarationIds(info.genericTypeParams.toArray().map({ t => types.ImportType(t) }))
    }
    if (!extra.IsEmpty()) { metadata.funcs[id] = extra } else { metadata.funcs.remove(id) }
}

private func ArenaCaptureFunctionHost(pkg: ChirArenaPackage, fn: Function, id: FuncId,
    ids: HashMap<Int64, FuncId>): Unit {
    let types = pkg.typeArena
    var extra = pkg.wireMetadata.funcs.get(id) ?? WireDeclExtra()
    if (extra.hostFunc == ARENA_INVALID_ID && (let Some(host) <- fn.GetParamDftValHostFunc()) &&
        (let Some(param) <- fn.GetParamDftValHostParam())) {
        let hostId = ids.get(host.nodeId) ?? pkg.FindFunctionId(host) ?? types.PreparedFunction(host)
        let defaults = types.ReadFunction(hostId).defaultHelpers
        let params = host.GetParams()
        var slot = 0u32
        for (i in 0..params.size) {
            if (refEq(params[i], param)) {
                extra.hostFunc = hostId
                extra.hostParam = if ((let Some(body) <- pkg.GetBody(hostId)) && body.RootGroup() != ARENA_INVALID_ID) {
                    let root = body.ReadGroup(body.RootGroup())
                    body.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), UInt32(i))
                } else { (UInt32(ARENA_PARAMETER) << 29) | slot }
                pkg.wireMetadata.funcs[id] = extra
                return
            }
            slot += ArenaDeclarationParamWidth(types, defaults, UInt32(i))
        }
    }
}

private func ArenaCaptureAnno(pkg: ChirArenaPackage, extra: WireDeclExtra, info: AnnoInfo): WireDeclExtra {
    let types = pkg.typeArena
    var row = extra
    let name = info.GetAnnoFactoryFuncMangledName()
    row.factory = if (name == "none") { ARENA_INVALID_ID } else { types.strings.Intern(name) }
    row.instances = pkg.wireMetadata.instances.Append(info.GetCustomAnnoInstances().toArray().map({ anno =>
        var instance = WireAnnoInstance()
        instance.name = types.strings.Intern(anno.GetAnnoClassName())
        instance.loc = types.EncodeFunctionLocation(anno.GetDebugLocation())
        instance.args = types.StoreDeclarationIds(anno.GetArgValues().toArray().map({ arg => types.strings.Intern(arg) }))
        instance
    }))
    return row
}

func ArenaCaptureAnnotations(pkg: ChirArenaPackage, declarations: Package, functions: Array<(Function, FuncId)>): Unit {
    let types = pkg.typeArena
    let metadata = pkg.wireMetadata
    for (def in declarations.GetAllCustomTypeDef()) {
        let id = types.ImportDefinition(def)
        let row = types.ReadDefinition(id)
        var extra = metadata.defs.get(id) ?? WireDeclExtra()
        extra.loc = types.EncodeFunctionLocation(def.GetDebugLocation())
        extra.annotations = metadata.CaptureBaseAnnotations(types, def)
        if (let Some(info) <- def.GetAnnoInfoIfPresent()) { extra = ArenaCaptureAnno(pkg, extra, info) }
        if ((let Some(cls) <- (def as ClassDef)) && cls.IsAnnotation()) {
            extra.annotationFlag = true
            extra.annotationTargets = types.StoreDeclarationIds(cls.GetAnnotationTargets().toArray().map({ global =>
                types.ImportGlobal(global)
            }))
        }
        if (!extra.IsEmpty()) { metadata.defs[id] = extra } else { metadata.defs.remove(id) }
        let members = def.GetDirectInstanceVars()
        for (i in 0..members.size) {
            let member = types.DeclarationIdAt(row.members, UInt32(i))
            var extra = metadata.members.get(member) ?? WireDeclExtra()
            extra.loc = types.EncodeFunctionLocation(members[i].loc)
            if (let Some(info) <- members[i].GetAnnoInfoIfPresent()) { extra = ArenaCaptureAnno(pkg, extra, info) }
            if (!extra.IsEmpty()) { metadata.members[member] = extra } else { metadata.members.remove(member) }
        }
    }
    for (global in declarations.GetGlobalVarsRef()) {
        let id = types.PreparedGlobal(global)
        var extra = metadata.globals.get(id) ?? WireDeclExtra()
        if (let Some(info) <- global.GetAnnoInfoIfPresent()) { extra = ArenaCaptureAnno(pkg, extra, info) }
        extra.loc = types.EncodeFunctionLocation(global.GetDebugLocation())
        extra.features = types.StoreDeclarationIds(global.GetFeatures().toArray().map(types.strings.Intern))
        let entries = ArrayList<ArenaAnnotationSlot>(0)
        let warning = types.EncodeFunctionLocation(global.GetDebugLocationInfoForWarning())
        let skip = SkipKindIndex(global.GetSkipCheck())
        let link = UInt8(BasicLinkageIndex(global.GetLinkTypeInfo()))
        let preserve = metadata.captureWire || extra.annotations.len != 0
        if (preserve || warning != 0) {
            entries.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, warning))
        }
        if (preserve || skip != 0) { entries.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(skip))) }
        if (preserve || link != types.ReadGlobal(id).linkage) {
            entries.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO, UInt64(link)))
        }
        extra.annotations = ArenaUpdateAnnotations(metadata, extra.annotations, entries.toArray())
        if (!extra.IsEmpty()) { metadata.globals[id] = extra } else { metadata.globals.remove(id) }
    }
    ArenaCaptureFunctionAnnotations(pkg, functions)
}

private func ArenaCaptureFunctionAnnotations(pkg: ChirArenaPackage, functions: Array<(Function, FuncId)>): Unit {
    let types = pkg.typeArena
    let metadata = pkg.wireMetadata
    for ((fn, id) in functions) {
        if (let Some(info) <- fn.GetAnnoInfoIfPresent()) {
            let extra = ArenaCaptureAnno(pkg, metadata.funcs.get(id) ?? WireDeclExtra(), info)
            if (!extra.IsEmpty()) { metadata.funcs[id] = extra } else { metadata.funcs.remove(id) }
        }
        let body = pkg.GetBody(id)
        let defaults = types.ReadFunction(id).defaultHelpers
        var slot = 0u32
        for (i in 0..fn.GetNumOfParams()) {
            let param = if ((let Some(fnBody) <- body) && fnBody.RootGroup() != ARENA_INVALID_ID) {
                let root = fnBody.ReadGroup(fnBody.RootGroup())
                fnBody.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), UInt32(i))
            } else { (UInt32(ARENA_PARAMETER) << 29) | slot }
            let key = (UInt64(id) << 32) | UInt64(param)
            if (let Some(info) <- fn.GetParam(i).GetAnnoInfoIfPresent()) {
                let extra = ArenaCaptureAnno(pkg, metadata.params.get(key) ?? WireDeclExtra(), info)
                if (!extra.IsEmpty()) { metadata.params[key] = extra } else { metadata.params.remove(key) }
            }
            slot += ArenaDeclarationParamWidth(types, defaults, UInt32(i))
        }
    }
}

// Keep stable arena IDs while projecting the live declarations, including
// additions made after opening a CR01 directory.
public func ArenaPhase5BWirePackage(pkg: ChirArenaPackage, phase!: Option<UInt8> = None): ChirArenaWirePackage {
    return ArenaProjectLiveWirePackage(pkg, phase, includeFunctionDeclarations: true)
}

func ArenaProjectLiveWirePackage(pkg: ChirArenaPackage, phase: Option<UInt8>,
    includeFunctionDeclarations!: Bool): ChirArenaWirePackage {
    let wire = pkg.ProjectWirePackage(includeFunctionDeclarations: includeFunctionDeclarations)
    let types = pkg.typeArena
    let functions = ArrayList<ChirFuncArena>(wire.functions.size)
    for (body in wire.functions) {
        if (types.ReadFunction(body.FunctionId()).name != ARENA_INVALID_ID) { functions.add(body) }
    }
    let definitions = ArrayList<DefId>(wire.definitions.size)
    for (id in wire.definitions) {
        if (types.ReadDefinition(id).name != ARENA_INVALID_ID) { definitions.add(id) }
    }
    let globals = ArrayList<GlobalId>(wire.globals)
    let seen = HashSet<GlobalId>(wire.globals)
    for (id in pkg.globals) {
        if (seen.add(id)) { globals.add(id) }
    }
    let result = ChirArenaWirePackage(wire.name, types, functions.toArray(), globals: globals.toArray(),
        definitions: definitions.toArray(), initFunc: wire.initFunc, literalInit: wire.literalInit,
        access: wire.access, phase: phase ?? wire.phase, path: wire.path)
    result.metadata = wire.metadata
    return result
}

func ArenaPublishDeclaration(pkg: ChirArenaPackage, id: FuncId): Unit {
    let types = pkg.typeArena
    let row = types.ReadFunction(id)
    let decl = ChirFuncArena(types, functionId: id)
    for (i in 0..(types.ReadType(row.signature).argLen - 1)) {
        decl.CreateValue(ARENA_PARAMETER, types.TypeArgument(row.signature, i), meta: i)
    }
    pkg.AddFunctionBody(id, decl)
}

func ArenaCreateFunctionBody(pkg: ChirArenaPackage, fn: FuncId): (ChirFuncArena, BlockId, Array<ValId>) {
    let types = pkg.typeArena
    let row = types.ReadFunction(fn)
    let body = ChirFuncArena(types, functionId: fn)
    let root = body.CreateGroup()
    body.SetRootGroup(root)
    let block = body.CreateBlock(root)
    body.SetGroupEntry(root, block)
    let params = Array<ValId>(Int64(types.ReadType(row.signature).argLen - 1), { i =>
        body.CreateValue(ARENA_PARAMETER, types.TypeArgument(row.signature, UInt32(i)), meta: UInt32(i))
    })
    body.SetGroupParameters(root, params)
    return (body, block, params)
}

func ArenaEmitCall(body: ChirFuncArena, block: BlockId, fn: FuncId, args: Array<ValId>,
    before!: ExprId = ARENA_INVALID_ID, loc!: UInt64 = 0, receiver!: ChirTypeId = ARENA_INVALID_ID,
    instTypes!: Array<ChirTypeId> = [], resultType!: ChirTypeId = ARENA_INVALID_ID): ValId {
    let types = body.Types()
    let row = types.ReadFunction(fn)
    let callee = body.CreateValue(ARENA_FUNCTION, row.signature, meta: fn)
    let retType = if (resultType == ARENA_INVALID_ID) { ArenaFuncResult(types, row.signature) } else { resultType }
    let result = body.CreateValue(ARENA_LOCAL, retType)
    let operands = [callee].concat(args)
    let payload = [body.StoreIds(instTypes).Pack(), UInt64(receiver), 0u64]
    if (before == ARENA_INVALID_ID) {
        body.AppendExpr(block, ExprKind.APPLY, operands, result: result, payload: payload, loc: loc)
    } else {
        body.InsertBefore(before, ExprKind.APPLY, operands, result: result, payload: payload, loc: loc)
    }
    return result
}

func ArenaDropFunctionBody(pkg: ChirArenaPackage, id: FuncId): Unit {
    pkg.DetachBody(id)
    var row = pkg.typeArena.ReadFunction(id)
    row.defined = false
    pkg.typeArena.SetFunction(id, row)
}

// Move parameter records together because the old and new slot ranges can overlap.
func ArenaRemapDetachedParameters(pkg: ChirArenaPackage, detachedParams: HashMap<UInt64, ValId>): Unit {
    if (detachedParams.isEmpty()) { return }
    let params = HashMap<UInt64, WireDeclExtra>()
    for ((old, replacement) in detachedParams) {
        if (let Some(extra) <- pkg.wireMetadata.params.get(old)) {
            params[(old & 0xffffffff00000000u64) | UInt64(replacement)] = extra
            pkg.wireMetadata.params.remove(old)
        }
    }
    for ((key, extra) in params) { pkg.wireMetadata.params[key] = extra }
    let hosts = ArrayList<(FuncId, WireDeclExtra)>()
    for ((helper, extra) in pkg.wireMetadata.funcs) {
        if (extra.hostFunc == ARENA_INVALID_ID) { continue }
        let key = (UInt64(extra.hostFunc) << 32) | UInt64(extra.hostParam)
        if (let Some(param) <- detachedParams.get(key)) {
            var mapped = extra
            mapped.hostParam = param
            hosts.add((helper, mapped))
        }
    }
    for ((id, extra) in hosts) { pkg.wireMetadata.funcs[id] = extra }
}
