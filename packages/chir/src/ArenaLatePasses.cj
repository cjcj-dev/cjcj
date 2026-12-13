package cjcj::chir

import std.collection.*
import cjcj::basic.DiagKindRefactor
import cjcj::basic.LinkageToInt as BasicLinkageIndex
import cjcj::basic.Linkage as BasicLinkage
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagKind as BasicDiagKind
import cjcj::mangle.{MANGLE_CANGJIE_PREFIX as CangjieManglePrefix,
    MANGLE_FUNC_PARAM_TYPE_PREFIX as FuncParamManglePrefix, MANGLE_GLOBAL_FILE_INIT_PREFIX,
    MANGLE_GLOBAL_VARIABLE_INIT_PREFIX, MANGLE_VOID_TY_SUFFIX as VoidMangleSuffix, MangleName,
    SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION}
import cjcj::option.{GlobalOptions, SanitizerCoverageOptions, SanitizerCoverageType}
import cjcj::utils.{CFFI_FUNC_SUFFIX, OverflowStrategy, OverflowStrategyIndex}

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

private class ArenaDeclarationIndex {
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

private func ArenaCaptureFunctionMetadata(pkg: ChirArenaPackage, functions: Array<(Function, FuncId)>,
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

private func ArenaCaptureAnnotations(pkg: ChirArenaPackage, declarations: Package, functions: Array<(Function, FuncId)>): Unit {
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

public class ArenaReplaceSrcCodeImportedVal {
    public init() {}

    public func Run(pkg: ChirArenaPackage, uselessClasses!: Array<DefId> = [], uselessLambda!: Array<FuncId> = [],
        jobs!: Int64 = 1, keepForCodegen!: Bool = false): Unit {
        let dead = HashSet<FuncId>()
        let classes = HashSet<DefId>(uselessClasses)
        for (id in uselessLambda) { dead.add(id) }
        let types = pkg.typeArena
        for (id in uselessClasses) {
            let row = types.ReadDefinition(id)
            if (row.initializer != ARENA_INVALID_ID) { dead.add(row.initializer) }
            for (i in 0..row.methods.len) { dead.add(types.DeclarationIdAt(row.methods, i)) }
        }
        for (id in pkg.globals) {
            let row = types.ReadGlobal(id)
            if ((row.attrBits & ArenaAttr(Attribute.IMPORTED)) != 0 && row.initializerKind == 2) {
                dead.add(row.initializer)
            }
        }
        let retained = pkg.codegenSourceImports
        retained.clear()
        if (keepForCodegen) { SelectCodegenImports(pkg, dead, classes, jobs) }
        let detachedParams = HashMap<UInt64, ValId>()
        for (body in ArenaBodies(pkg)) {
            let id = body.FunctionId()
            var fn = types.ReadFunction(id)
            if ((fn.attrBits & ArenaAttr(Attribute.IMPORTED)) == 0 || retained.contains(id)) { continue }
            let root = body.ReadGroup(body.RootGroup())
            let span = ArenaSpan(start: root.paramStart, len: root.paramLen)
            let params = ArrayList<WireParameter>(Int64(span.len))
            let helpers = Array<FuncId>(Int64(span.len), repeat: ARENA_INVALID_ID)
            let prefix = UInt64(id) << 32
            var slot = 0u32
            for (i in 0..span.len) {
                let param = body.IdAt(span, i)
                if (pkg.wireMetadata.captureWire) { params.add(WireParameter(types, body, param, pkg.wireMetadata)) }
                let old = prefix | UInt64(param)
                let replacement = (UInt32(ARENA_PARAMETER) << 29) | slot
                detachedParams[old] = replacement
                let helper = body.ParameterDefault(param)
                helpers[Int64(i)] = helper
                // WireDeclaration allocates a helper value immediately after its parameter.
                slot += if (helper == ARENA_INVALID_ID) { 1u32 } else { 2u32 }
            }
            if (pkg.wireMetadata.captureWire) { pkg.wireMetadata.declarationParams[id] = params.toArray() }
            fn.defaultHelpers = types.StoreDeclarationIds(helpers)
            pkg.DetachBody(id)
            fn.defined = false
            types.SetFunction(id, fn)
        }
        ArenaRemapDetachedParameters(pkg, detachedParams)
        for (id in pkg.globals) {
            var row = types.ReadGlobal(id)
            if ((row.attrBits & ArenaAttr(Attribute.IMPORTED)) == 0) { continue }
            row.initializerKind = 0
            row.initializer = ARENA_INVALID_ID
            types.SetGlobal(id, row)
        }
        if (!dead.isEmpty()) {
            for (id in dead) {
                pkg.DetachBody(id)
                let row = types.ReadFunction(id)
                if (row.owner != ARENA_INVALID_ID) {
                    var owner = types.ReadDefinition(row.owner)
                    let methods = ArrayList<FuncId>()
                    for (i in 0..owner.methods.len) {
                        let method = types.DeclarationIdAt(owner.methods, i)
                        if (!dead.contains(method)) { methods.add(method) }
                    }
                    owner.methods = types.StoreDeclarationIds(methods.toArray())
                    if (dead.contains(owner.initializer)) { owner.initializer = ARENA_INVALID_ID }
                    types.SetDefinition(row.owner, owner)
                }
                types.SetFunction(id, FuncSlot())
                pkg.wireMetadata.funcs.remove(id)
            }
            pkg.EnsureGlobalUses(jobs: jobs)
            let funcUses = pkg.funcUses
            for (id in dead) {
                if (let Some(uses) <- funcUses.get(id)) {
                    for ((fn, expr) in uses) {
                        let body = pkg.GetBody(fn).getOrThrow()
                        if (!body.IsDeleted(expr)) {
                            body.Unfreeze()
                            body.RemoveExpr(expr)
                        }
                    }
                }
            }
            var index = pkg.initFuncsForConstVar.size
            while (index > 0) {
                index--
                if (dead.contains(pkg.initFuncsForConstVar[index])) { pkg.initFuncsForConstVar.remove(at: index) }
            }
            for (body in ArenaBodies(pkg)) {
                // Operand slots outlive removed calls, and CR01 resolves every function slot.
                var needsCompaction = false
                for (i in 0..body.ValueCount()) {
                    let value = body.ValueIdAt(i)
                    if (ArenaValueTag(value) == ARENA_FUNCTION && dead.contains(body.ReadValue(value).meta)) {
                        needsCompaction = true
                        break
                    }
                }
                if (needsCompaction) { CompactBody(pkg, body) }
            }
        }
        var index = pkg.definitions.size
        while (index > 0) {
            index--
            let id = pkg.definitions[index]
            if (classes.contains(id)) {
                pkg.definitions.remove(at: index)
                types.SetDefinition(id, DefSlot())
                pkg.wireMetadata.defs.remove(id)
            }
        }
    }

    private func SelectCodegenImports(pkg: ChirArenaPackage, dead: HashSet<FuncId>, deadTypes: HashSet<DefId>,
        jobs: Int64): Unit {
        let retained = pkg.codegenSourceImports
        if (pkg.srcCodeImportedFuncs.isEmpty()) { return }
        let types = pkg.typeArena
        let trustedTypes = HashMap<ChirTypeId, Bool>()
        pkg.EnsureGlobalUses(jobs: jobs)
        let uses = pkg.funcUses
        for (id in pkg.srcCodeImportedFuncs) {
            let body = pkg.GetBody(id) ?? continue
            let fn = types.ReadFunction(id)
            if (dead.contains(id) || fn.genericParams.len != 0 || fn.sourceSignature != ARENA_INVALID_ID ||
                fn.signature == ARENA_INVALID_ID || ArenaIsGenericOrThisType(types, fn.signature) ||
                !CodegenImportType(types, fn.signature, deadTypes, trustedTypes) ||
                (types.ReadType(fn.signature).flags & 3) != 0 || fn.isCFFIWrapper ||
                pkg.FunctionLinkTypeInfo(id) != BasicLinkage.EXTERNAL ||
                ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.NO_INLINE) ||
                ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.EXCLAVE) ||
                ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.SYSTEM_STACK) ||
                (fn.owner != ARENA_INVALID_ID && types.ReadDefinition(fn.owner).genericParams.len != 0)) { continue }
            let sites = uses.get(id) ?? continue
            if (!sites.any({ site =>
                let (caller, expr) = site
                let row = types.ReadFunction(caller)
                if (dead.contains(caller) || ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.IMPORTED)) { return false }
                let source = pkg.GetBody(caller).getOrThrow()
                let kind = ArenaKind(source, expr)
                if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { return false }
                let callee = source.Operand(expr, 0)
                return ArenaValueTag(callee) == ARENA_FUNCTION && source.ReadValue(callee).meta == id
            })) { continue }
            if (CanKeepCodegenBody(pkg, body, dead, deadTypes, trustedTypes)) { retained.add(id) }
        }
        if (retained.isEmpty()) { return }
        let graph = ArenaCallGraph(pkg, directOnly: true, jobs: jobs)
        for (id in retained.toArray()) {
            if (graph.IsDirectRecursive(id)) { retained.remove(id) }
        }
    }

    private func CanKeepCodegenBody(pkg: ChirArenaPackage, body: ChirFuncArena, dead: HashSet<FuncId>,
        deadTypes: HashSet<DefId>, trustedTypes: HashMap<ChirTypeId, Bool>): Bool {
        var size = 0i64
        let safeType = { id: ChirTypeId => CodegenImportType(pkg.typeArena, id, deadTypes, trustedTypes) }
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr)) { continue }
            let kind = ArenaKind(body, expr)
            if (kind == ExprKind.DEBUGEXPR) { continue }
            size++
            if (size > 40 || kind == ExprKind.SPAWN || kind == ExprKind.TRY_SPAWN || kind == ExprKind.LAMBDA ||
                kind == ExprKind.EXCLAVE || kind == ExprKind.START_REGION || kind == ExprKind.END_REGION) { return false }
            let result = body.ReadExpr(expr).result
            if (result != ARENA_INVALID_ID && !safeType(body.ReadValue(result).typeId)) { return false }
            let payload = body.Payload(expr)
            match (ArenaOpcodePayload(kind)) {
                case ArenaPayloadFormat.Type =>
                    if (!safeType(UInt32(body.WordAt(payload, 0)))) { return false }
                case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch =>
                    if (!safeType(UInt32(body.WordAt(payload, 1)))) { return false }
                    let args = ArenaSpan.Unpack(body.WordAt(payload, 0))
                    for (i in 0..args.len) { if (!safeType(body.IdAt(args, i))) { return false } }
                case ArenaPayloadFormat.Intrinsic | ArenaPayloadFormat.Instantiation =>
                    let args = ArenaSpan.Unpack(body.WordAt(payload, 0))
                    for (i in 0..args.len) { if (!safeType(body.IdAt(args, i))) { return false } }
                case _ => ()
            }
            for (i in 0..body.FirstSuccessor(expr)) {
                let value = body.Operand(expr, i)
                let row = body.ReadValue(value)
                if (!safeType(row.typeId)) { return false }
                let id = row.meta
                if (ArenaValueTag(value) == ARENA_FUNCTION &&
                    (dead.contains(id) || pkg.FunctionLinkTypeInfo(id) == BasicLinkage.INTERNAL)) { return false }
                if (ArenaValueTag(value) == ARENA_GLOBAL &&
                    pkg.GlobalLinkTypeInfo(id) == BasicLinkage.INTERNAL) { return false }
            }
        }
        for (block in 0..body.BlockCount()) {
            let catches = body.CatchTypes(block)
            for (i in 0..catches.len) { if (!safeType(body.IdAt(catches, i))) { return false } }
        }
        return size != 0
    }

    private func CodegenImportType(types: ChirTypeArena, id: ChirTypeId, dead: HashSet<DefId>,
        cache: HashMap<ChirTypeId, Bool>): Bool {
        if (id == ARENA_INVALID_ID) { return true }
        if (let Some(safe) <- cache.get(id)) { return safe }
        let ty = types.ReadType(id)
        if (ty.defId != ARENA_INVALID_ID) {
            let def = types.ReadDefinition(ty.defId)
            // Closure conversion can synthesize an environment for an imported
            // body and schedule its class for deletion independently of its uses.
            if (dead.contains(ty.defId) || def.name == ARENA_INVALID_ID ||
                def.packageName == ARENA_INVALID_ID || types.ReadString(def.packageName).isEmpty()) {
                cache[id] = false
                return false
            }
        }
        for (i in 0..ty.argLen) {
            if (!CodegenImportType(types, types.TypeArgument(id, i), dead, cache)) {
                cache[id] = false
                return false
            }
        }
        cache[id] = true
        return true
    }

    private func CompactBody(pkg: ChirArenaPackage, source: ChirFuncArena): Unit {
        let id = source.FunctionId()
        let target = ChirFuncArena(pkg.typeArena, functionId: id)
        let root = target.CreateGroup()
        target.SetRootGroup(root)
        let entry = target.CreateBlock(root)
        target.SetGroupEntry(root, entry)
        ChirArenaClone.CloneGroupInto(source, source.RootGroup(), target, entry, HashMap<ValId, ValId>())
        let values = HashMap<ValId, ValId>()
        let blocks = HashMap<BlockId, BlockId>()
        MapClonedGroup(source, source.RootGroup(), target, root, values, blocks)
        let meta = pkg.wireMetadata
        let prefix = UInt64(id) << 32
        let localLocations = HashMap<UInt64, UInt64>()
        let params = HashMap<UInt64, WireDeclExtra>()
        for (i in 0..source.ValueCount()) {
            let old = source.ValueIdAt(i)
            let key = prefix | UInt64(old)
            if (let Some(replacement) <- values.get(old)) {
                let mapped = prefix | UInt64(replacement)
                if (let Some(loc) <- meta.localLocations.get(key)) { localLocations[mapped] = loc }
                if (let Some(param) <- meta.params.get(key)) { params[mapped] = param }
            }
            meta.localLocations.remove(key)
            meta.params.remove(key)
        }
        for ((key, loc) in localLocations) { meta.localLocations[key] = loc }
        for ((key, param) in params) { meta.params[key] = param }
        let orders = HashMap<UInt64, Array<BlockId>>()
        for (i in 0..source.BlockCount()) {
            let key = prefix | UInt64(i)
            if ((let Some(order) <- meta.predecessorOrder.get(key)) && (let Some(block) <- blocks.get(i))) {
                orders[prefix | UInt64(block)] = order.map({ predecessor => blocks[predecessor] })
            }
            meta.predecessorOrder.remove(key)
        }
        for ((key, order) in orders) { meta.predecessorOrder[key] = order }
        let hosts = ArrayList<(FuncId, WireDeclExtra)>()
        for ((helper, extra) in meta.funcs) {
            if (extra.hostFunc != id) { continue }
            var mapped = extra
            mapped.hostParam = values[extra.hostParam]
            hosts.add((helper, mapped))
        }
        for ((helper, extra) in hosts) { meta.funcs[helper] = extra }
        pkg.SetBody(id, target)
    }

    private func MapClonedGroup(source: ChirBodyReader, oldId: GroupId, target: ChirBodyReader, newId: GroupId,
        values: HashMap<ValId, ValId>, blocks: HashMap<BlockId, BlockId>): Unit {
        let old = source.ReadGroup(oldId)
        let cloned = target.ReadGroup(newId)
        let oldParams = ArenaSpan(start: old.paramStart, len: old.paramLen)
        let newParams = ArenaSpan(start: cloned.paramStart, len: cloned.paramLen)
        for (i in 0..old.paramLen) { values[source.IdAt(oldParams, i)] = target.IdAt(newParams, i) }
        let oldBlocks = ArenaGroupBlocks(source, oldId)
        let newBlocks = ArenaGroupBlocks(target, newId)
        var index = if (oldId == source.RootGroup()) { 1i64 } else { 0i64 }
        for (oldBlock in oldBlocks) {
            let newBlock = if (oldId == source.RootGroup() && oldBlock == old.entry) { cloned.entry } else {
                let block = newBlocks[index]
                index++
                block
            }
            blocks[oldBlock] = newBlock
            var a = source.ReadBlock(oldBlock).firstExpr
            var b = target.ReadBlock(newBlock).firstExpr
            while (a != ARENA_INVALID_ID) {
                let result = source.ReadExpr(a).result
                if (result != ARENA_INVALID_ID) { values[result] = target.ReadExpr(b).result }
                let left = source.OwnedGroups(a)
                let right = target.OwnedGroups(b)
                for (i in 0..left.len) {
                    MapClonedGroup(source, source.IdAt(left, i), target, target.IdAt(right, i), values, blocks)
                }
                a = source.ReadLink(a).next
                b = target.ReadLink(b).next
            }
        }
    }
}

public class ArenaEraseDebugExpr {
    public init() {}

    public func RunOnPackage(pkg: ChirArenaPackage, jobs!: Int64 = 1): Unit {
        let _ = MapPassInputs<ChirFuncArena, Unit>(ArenaBodies(pkg), jobs, { body => RunOnFunc(body) })
    }

    public func RunOnFunc(body: ChirFuncArena): Unit {
        body.Unfreeze()
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr) || ArenaExprKind(body.ReadExpr(expr).kind) != ExprKind.DEBUGEXPR) { continue }
            let operand = body.Operand(expr, 0)
            let row = body.ReadValue(operand)
            let constant = if (ArenaValueTag(operand) == ARENA_LOCAL && row.defExpr != ARENA_INVALID_ID) {
                ArenaExprKind(body.ReadExpr(row.defExpr).kind) == ExprKind.CONSTANT
            } else { (row.attrBits & ArenaAttr(Attribute.CONST)) != 0 }
            if (ArenaValueTag(operand) == ARENA_GLOBAL || ArenaValueTag(operand) == ARENA_FUNCTION ||
                ArenaValueTag(operand) == ARENA_LITERAL || constant) {
                body.RemoveExpr(expr)
            }
        }
    }
}

public class ArenaCFFIFuncWrapper {
    public init() {}

    public func RunOnPackage(pkg: ChirArenaPackage, declarations!: Option<Package> = None, jobs!: Int64 = 1): Unit {
        let types = pkg.typeArena
        if (let Some(shells) <- declarations) {
            let functions = ArenaDeclarationFunctions(pkg, shells)
            ArenaCaptureFunctionMetadata(pkg, functions, ArenaCanonicalDeclarations(pkg, functions))
        }
        let bodies = HashMap<FuncId, ChirFuncArena>()
        let linkage = HashMap<FuncId, UInt8>()
        for (body in ArenaBodies(pkg)) {
            bodies[body.FunctionId()] = body
            for (i in 0..body.ValueCount()) {
                let value = body.ValueIdAt(i)
                if (ArenaValueTag(value) != ARENA_FUNCTION) { continue }
                let id = body.ReadValue(value).meta
                let span = body.ValueAnnotations(value)
                for (j in 0..span.len) {
                    let annotation = body.ReadAnnotation(span, j)
                    if (annotation.kind == CHIRFB_ANNOTATION_LINK_TYPE_INFO && annotation.present) {
                        linkage[id] = UInt8(annotation.bits)
                    }
                }
            }
        }
        // Creating a wrapper adds a direct call to the function already being
        // processed. Rewriting its uses only targets the newly allocated ID.
        var funcUses: Option<HashMap<FuncId, ArrayList<(FuncId, ExprId)>>> = None
        for (id in 0..types.FunctionCount()) {
            let row = types.ReadFunction(id)
            if (row.signature == ARENA_INVALID_ID || row.isCFFIWrapper ||
                (types.ReadType(row.signature).flags & 2) == 0) { continue }
            let extra = pkg.wireMetadata.funcs.get(id) ?? WireDeclExtra()
            var link = linkage.get(id) ?? row.linkage
            for (i in 0..extra.annotations.len) {
                let annotation = pkg.wireMetadata.annotations[extra.annotations.start + i]
                if (annotation.kind == CHIRFB_ANNOTATION_LINK_TYPE_INFO && annotation.present) {
                    link = UInt8(annotation.bits)
                }
            }
            let external = link == UInt8(LinkageToInt(Linkage.EXTERNAL))
            let local = row.defined && bodies.contains(id)
            if (!local && (!external || (row.attrBits & ArenaAttr(Attribute.ABSTRACT)) != 0)) { continue }
            if (funcUses.isNone()) {
                pkg.EnsureGlobalUses(jobs: jobs)
                funcUses = Some(pkg.funcUses)
            }
            let uses = funcUses.getOrThrow().get(id) ?? ArrayList<(FuncId, ExprId)>()
            let allApply = uses.all({ use => IsDirectCall(bodies[use[0]], use[1], id) })
            if (local && !external && allApply) { continue }
            let isForeign = !local && (row.attrBits & ArenaAttr(Attribute.FOREIGN)) != 0
            let packageName = ArenaSymbolName(types, row.packageName)
            let imported = !packageName.isEmpty() && packageName != pkg.name
            let wrapper = CreateWrapper(pkg, id, row, external, isForeign, imported)
            if ((local && !allApply) || (!local && imported)) {
                RewriteUses(types, bodies, id, wrapper, uses, replaceDirect: !local)
            }
        }
    }

    private func IsDirectCall(body: ChirBodyReader, expr: ExprId, id: FuncId): Bool {
        let kind = ArenaExprKind(body.ReadExpr(expr).kind)
        if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { return false }
        let callee = body.Operand(expr, 0)
        return ArenaValueTag(callee) == ARENA_FUNCTION && body.ReadValue(callee).meta == id
    }

    private func RewriteUses(types: ChirTypeReader, bodies: HashMap<FuncId, ChirFuncArena>, id: FuncId,
        wrapper: FuncId, uses: ArrayList<(FuncId, ExprId)>, replaceDirect!: Bool): Unit {
        let wrapperType = types.ReadFunction(wrapper).signature
        let replacements = HashMap<FuncId, ValId>()
        for ((fn, expr) in uses) {
            let body = bodies[fn]
            if (!replaceDirect && IsDirectCall(body, expr, id)) { continue }
            body.Unfreeze()
            for (i in 0..body.FirstSuccessor(expr)) {
                let operand = body.Operand(expr, i)
                if (ArenaValueTag(operand) != ARENA_FUNCTION || body.ReadValue(operand).meta != id) { continue }
                let replacement = replacements.get(fn) ?? body.CreateValue(ARENA_FUNCTION, wrapperType, meta: wrapper)
                replacements[fn] = replacement
                body.ReplaceOperand(expr, i, replacement)
            }
        }
    }

    private func CreateWrapper(pkg: ChirArenaPackage, id: FuncId, raw: FuncSlot, external: Bool,
        isForeign: Bool, imported: Bool): FuncId {
        let types = pkg.typeArena
        let rawExtra = pkg.wireMetadata.funcs.get(id) ?? WireDeclExtra()
        let lambda = raw.kind == UInt8(FuncKindIndex(FuncKind.LAMBDA))
        ArenaRequire(imported || !lambda || rawExtra.originalSig != ARENA_INVALID_ID,
            "CFFI lambda wrapper requires the original lambda signature")
        var name = ArenaSymbolName(types, raw.sourceName)
        if (lambda) {
            name = ArenaSymbolName(types, raw.name)
            if (let Some(pos) <- name.indexOf(CFFI_FUNC_SUFFIX)) {
                name = name[0..pos] + name[pos + CFFI_FUNC_SUFFIX.size..]
            }
        }
        let rawPackage = ArenaSymbolName(types, raw.packageName)
        let packageName = if (rawPackage.isEmpty()) { pkg.name } else { rawPackage }
        if (isForeign || (external && (raw.attrBits & ArenaAttr(Attribute.PRIVATE)) != 0)) {
            name = packageName + ":" + name
        }
        var wrapper = FuncSlot()
        wrapper.signature = raw.signature
        wrapper.name = types.strings.Intern("@" + name)
        wrapper.sourceName = types.strings.Intern(name)
        wrapper.linkageName = types.strings.Intern("")
        wrapper.packageName = types.strings.Intern(packageName)
        wrapper.isCFFIWrapper = true
        wrapper.defined = !imported
        wrapper.kind = if (imported) { 0 } else { raw.kind }
        wrapper.genericParams = if (imported) { raw.genericParams } else { ArenaSpan() }
        wrapper.attrBits = ArenaAttr(if (imported) { Attribute.IMPORTED } else { Attribute.COMPILER_ADD })
        wrapper.linkage = UInt8(LinkageToInt(if (external) { Linkage.EXTERNAL } else { Linkage.INTERNAL }))
        let wrapperId = types.AddFunction(wrapper)
        ArenaSetFunctionLinkage(pkg, wrapperId, wrapper.linkage)
        if (imported) {
            ArenaPublishDeclaration(pkg, wrapperId)
            return wrapperId
        }
        var extra = pkg.wireMetadata.funcs[wrapperId]
        extra.loc = rawExtra.loc
        if (lambda) {
            extra.originalSig = rawExtra.originalSig
            extra.originalName = raw.sourceName
            extra.originalGenerics = raw.genericParams
        }
        pkg.wireMetadata.funcs[wrapperId] = extra
        var updated = raw
        updated.attrBits |= ArenaAttr(Attribute.NO_INLINE)
        types.SetFunction(id, updated)
        ArenaSetFunctionLinkage(pkg, id, UInt8(LinkageToInt(Linkage.INTERNAL)))
        let (body, block, params) = ArenaCreateFunctionBody(pkg, wrapperId)
        let loc = body.EncodeLocation(ArenaFunctionDebugLocation(pkg, id))
        let result = ArenaEmitCall(body, block, id, params, loc: loc)
        let retType = body.ReadValue(result).typeId
        let storage = body.CreateValue(ARENA_LOCAL, ArenaRefType(types, retType))
        body.AppendExpr(block, ExprKind.ALLOCATE, [], result: storage, payload: [UInt64(retType)])
        body.SetGroupParameters(body.RootGroup(), params, returnValue: storage)
        body.AppendExpr(block, ExprKind.STORE, [result, storage])
        body.AppendExpr(block, ExprKind.EXIT, [])
        pkg.AddFunctionBody(wrapperId, body)
        return wrapperId
    }
}

public class ArenaAnnotationChecker {
    private let pkg: ChirArenaPackage
    private let diag: BasicDiagnosticEngine
    private let targets = HashMap<String, HashSet<String>>()

    public init(pkg: ChirArenaPackage, diag: BasicDiagnosticEngine) {
        this.pkg = pkg
        this.diag = diag
    }

    public func Run(declarations!: Option<Package> = None, jobs!: Int64 = 1): Bool {
        targets.clear()
        if (let Some(shells) <- declarations) {
            ArenaCaptureAnnotations(pkg, shells, ArenaCanonicalDeclarations(pkg, ArenaDeclarationFunctions(pkg, shells)))
        }
        CheckWire(jobs)
        return diag.GetErrorCount() == 0
    }

    private func CalculateTarget(global: GlobalId): String {
        let uses = pkg.globalUses.get(global).getOrThrow()
        ArenaRequire(uses.size == 1, "annotation target must have one initializer")
        let (owner, expr) = uses[0]
        let body = pkg.GetBody(owner).getOrThrow()
        let types = pkg.typeArena
        ArenaRequire(ArenaExprKind(body.ReadExpr(expr).kind) == ExprKind.STORE &&
            body.ReadValue(body.Operand(expr, 1)).meta == global, "annotation target must be initialized by a store")
        let value = body.ReadValue(body.Operand(expr, 0))
        let def = types.ReadDefinition(types.ReadType(value.typeId).defId)
        ArenaRequire(def.kind == UInt8(CustomDefKindIndex(CustomDefKind.TYPE_ENUM)) &&
            types.ReadString(def.sourceName) == "AnnotationKind" && types.ReadString(def.packageName) == "std.core",
            "annotation target must be an AnnotationKind")
        let cast = value.defExpr
        ArenaRequire(ArenaExprKind(body.ReadExpr(cast).kind) == ExprKind.CLASS_STATIC_CAST, "annotation target cast expected")
        let index = ArenaConstOf(body, body.Operand(cast, 0)).getOrThrow()
        let ctor = types.ReadEnumConstructor(types.DeclarationIdAt(def.constructors, UInt32(index.bits)))
        return types.ReadString(ctor.name)
    }

    private func CheckWire(jobs: Int64): Unit {
        let types = pkg.typeArena
        let metadata = pkg.wireMetadata
        for ((id, extra) in metadata.defs) {
            if (!extra.annotationFlag) { continue }
            let declared = HashSet<String>()
            if (extra.annotationTargets.len != 0) { pkg.EnsureGlobalUses(jobs: jobs) }
            for (i in 0..extra.annotationTargets.len) {
                declared.add(CalculateTarget(types.DeclarationIdAt(extra.annotationTargets, i)))
            }
            targets[types.ReadString(types.ReadDefinition(id).sourceName)] = declared
        }
        for (id in pkg.definitions) {
            let row = types.ReadDefinition(id)
            if ((row.attrBits & ArenaAttr(Attribute.IMPORTED)) != 0) { continue }
            Check(metadata.Anno(types, metadata.defs.get(id) ?? WireDeclExtra()), if (row.kind == 3) { "Extension" } else { "Type" })
            for (i in 0..row.members.len) {
                let member = types.DeclarationIdAt(row.members, i)
                Check(metadata.Anno(types, metadata.members.get(member) ?? WireDeclExtra()), "MemberVariable")
            }
            for (i in 0..row.constructors.len) {
                let ctor = types.DeclarationIdAt(row.constructors, i)
                let info = if (let Some(extra) <- metadata.ctors.get(ctor)) { metadata.Anno(types, extra) }
                    else { types.DecodeEnumConstructorAnnoInfo(ctor) }
                Check(info, "EnumConstructor")
            }
        }
        for (id in pkg.globals) {
            let row = types.ReadGlobal(id)
            if (row.initializerKind == 0 || (row.attrBits & ArenaAttr(Attribute.IMPORTED)) != 0) { continue }
            Check(metadata.Anno(types, metadata.globals.get(id) ?? WireDeclExtra()),
                if (row.owner == ARENA_INVALID_ID) { "GlobalVariable" } else { "MemberVariable" })
        }
        for (id in 0..types.FunctionCount()) {
            let row = types.ReadFunction(id)
            if ((row.attrBits & ArenaAttr(Attribute.IMPORTED)) != 0) { continue }
            Check(metadata.Anno(types, metadata.funcs.get(id) ?? WireDeclExtra()), FunctionTarget(row))
        }
        for ((key, extra) in metadata.params) {
            let row = types.ReadFunction(UInt32(key >> 32))
            if (row.name != ARENA_INVALID_ID && (row.attrBits & ArenaAttr(Attribute.IMPORTED)) == 0) {
                Check(metadata.Anno(types, extra), "Parameter")
            }
        }
    }

    private func FunctionTarget(row: FuncSlot): String {
        if (row.owner == ARENA_INVALID_ID) { return "GlobalFunction" }
        if (row.kind >= 4 && row.kind <= 7) { return "Init" }
        if (row.kind == 1 || row.kind == 2) { return "MemberProperty" }
        return "MemberFunction"
    }

    private func Check(info: AnnoInfo, target: String): Unit {
        for (annotation in info.GetCustomAnnoInstances()) {
            let name = annotation.GetAnnoClassName()
            let allowed = targets.get(name).getOrThrow()
            if (allowed.isEmpty() || allowed.contains(target)) { continue }
            let subject = match (target) {
                case "Type" => "type"
                case "Extension" => "extend"
                case "MemberVariable" => "member variable"
                case "EnumConstructor" => "enum constructor"
                case "GlobalVariable" => "global variable"
                case "GlobalFunction" => "global function"
                case "Init" => "init"
                case "MemberProperty" => "member property"
                case "MemberFunction" => "member function"
                case _ => "parameter"
            }
            diag.DiagnoseRefactor(DiagKindRefactor.chir_annotation_not_applicable,
                ToRangeIfNotZero(annotation.GetDebugLocation())[1], name, subject).Emit()
        }
    }
}

public class ArenaSanitizerCoverage {
    private let option: SanitizerCoverageOptions

    public init(options: GlobalOptions) { option = options.sancovOption }

    public func RunOnPackage(pkg: ChirArenaPackage, diag: BasicDiagnosticEngine, isDebug!: Bool = false): Bool {
        let coverage = option.inline8bitCounters || option.inlineBoolFlag || option.tracePCGuard
        let selected = option.coverageType == SanitizerCoverageType.SCK_FUNCTION ||
            option.coverageType == SanitizerCoverageType.SCK_BB
        if (!coverage && option.pcTable) {
            diag.Diagnose(BasicDiagKind.chir_sancov_illegal_usage_of_pc_table).Emit()
            return false
        }
        if ((coverage && option.coverageType == SanitizerCoverageType.SCK_NONE) || (!coverage && selected)) {
            diag.Diagnose(BasicDiagKind.chir_sancov_illegal_usage_of_level).Emit()
            return false
        }
        if (coverage || option.traceCmp || option.traceMemCmp || option.stackDepth) {
            ArenaCoverageRun(pkg, option, isDebug).Run()
        }
        return true
    }
}

private class ArenaCoverageRun {
    private let pkg: ChirArenaPackage
    private let types: ChirTypeArena
    private let option: SanitizerCoverageOptions
    private let debug: Bool
    private let runtime = HashMap<String, FuncId>()
    private let instrumented = ArrayList<(String, DebugLocation)>()
    private var counter: UInt64 = 0
    private let unit: ChirTypeId
    private let u64: ChirTypeId
    private let i64: ChirTypeId

    init(pkg: ChirArenaPackage, option: SanitizerCoverageOptions, debug: Bool) {
        this.pkg = pkg
        types = pkg.typeArena
        this.option = option
        this.debug = debug
        unit = ArenaPrimitive(types, TypeKind.TYPE_UNIT)
        u64 = ArenaPrimitive(types, TypeKind.TYPE_UINT64)
        i64 = ArenaPrimitive(types, TypeKind.TYPE_INT64)
    }

    func Run(): Unit {
        for (id in 0..types.FunctionCount()) {
            let row = types.ReadFunction(id)
            if (!row.defined) { runtime[ArenaSymbolName(types, row.name)] = id }
        }
        let marks = ArrayList<(String, String, ChirTypeId, GlobalId)>()
        let bodies = ArenaBodies(pkg)
        for (body in bodies) {
            let fn = types.ReadFunction(body.FunctionId())
            let suffix = SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION + FuncParamManglePrefix + VoidMangleSuffix
            if (fn.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) ||
                (fn.attrBits & ArenaAttr(Attribute.COMPILER_ADD)) != 0 || types.ReadString(fn.packageName) != pkg.name ||
                types.ReadString(fn.name).endsWith(suffix)) { continue }
            body.Unfreeze()
            if (option.traceCmp || option.traceMemCmp) {
                for (expr in 0..body.ExprCount()) {
                    if (body.IsDeleted(expr)) { continue }
                    if (option.traceCmp) { TraceComparison(body, expr) }
                    if (option.traceMemCmp) { TraceMemoryComparison(body, expr) }
                }
            }
            let root = body.RootGroup()
            for (block in ArenaGroupBlocks(body, root)) {
                let entry = block == body.ReadGroup(root).entry
                if (!entry && option.coverageType == SanitizerCoverageType.SCK_FUNCTION) { continue }
                let anchor = body.ReadBlock(block).firstExpr
                if (anchor == ARENA_INVALID_ID) { continue }
                if (marks.isEmpty()) { CreateCounters(marks) }
                if (option.pcTable) {
                    var expr = anchor
                    var loc = types.DecodeFunctionLocation(fn.propLoc)
                    while (expr != ARENA_INVALID_ID) {
                        let candidate = body.DecodeLocation(body.ReadExpr(expr).packedLoc)
                        if (!candidate.IsInvalidPos()) { loc = candidate; break }
                        expr = body.ReadLink(expr).next
                    }
                    instrumented.add((types.ReadString(fn.sourceName), loc))
                }
                for ((name, _, element, global) in marks) {
                    InstrumentCounter(body, block, anchor, name, element, global)
                }
                if (option.stackDepth && entry) {
                    let hook = Foreign("__cj_sancov_update_stack_depth", [], unit)
                    ArenaEmitCall(body, block, hook, [], before: anchor)
                }
                counter++
            }
        }
        if (marks.isEmpty()) { return }
        let inits = ArrayList<FuncId>()
        for ((name, ctor, element, global) in marks) { inits.add(CreateCounterInit(name, ctor, element, global)) }
        if (option.pcTable && !instrumented.isEmpty()) { inits.add(CreatePCTable()) }
        RegisterInitializers(inits)
    }

    private func Desc(kind: TypeKind, elem: ChirTypeId): ChirTypeId {
        var row = TypeSlot()
        row.kind = UInt8(TypeKindIndex(kind))
        if (kind == TypeKind.TYPE_RAWARRAY) { row.auxBits = 1 }
        return types.InternType(row, [elem])
    }

    private func Signature(args: Array<ChirTypeId>, result: ChirTypeId, isForeign: Bool): ChirTypeId {
        var row = TypeSlot()
        row.kind = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
        row.flags = if (isForeign) { 2 } else { 0 }
        return types.InternType(row, args.concat([result]))
    }

    private func Foreign(name: String, args: Array<ChirTypeId>, result: ChirTypeId): FuncId {
        if (let Some(id) <- runtime.get(name)) { return id }
        var row = FuncSlot()
        row.signature = Signature(args, result, true)
        row.name = types.strings.Intern("@" + name)
        row.sourceName = types.strings.Intern(name)
        row.linkageName = types.strings.Intern("")
        row.packageName = types.strings.Intern(pkg.name)
        row.attrBits = ArenaAttr(Attribute.IMPORTED) | ArenaAttr(Attribute.FOREIGN)
        row.linkage = UInt8(LinkageToInt(Linkage.EXTERNAL))
        let id = types.AddFunction(row)
        runtime[name] = id
        ArenaSetFunctionLinkage(pkg, id, row.linkage)
        ArenaPublishDeclaration(pkg, id)
        return id
    }

    private func CreateCounters(out: ArrayList<(String, String, ChirTypeId, GlobalId)>): Unit {
        if (option.tracePCGuard) {
            CreateCounter(out, "sancov$_pc_guard", "__cj_sancov_pc_guard_ctor", TypeKind.TYPE_UINT32)
        }
        if (option.inline8bitCounters) {
            CreateCounter(out, "sancov$_8bit_counters", "__cj_sancov_8bit_counters_ctor", TypeKind.TYPE_UINT8)
        }
        if (option.inlineBoolFlag) {
            CreateCounter(out, "sancov$_bool_flag", "__cj_sancov_bool_flag_ctor", TypeKind.TYPE_BOOLEAN)
        }
    }

    private func CreateCounter(out: ArrayList<(String, String, ChirTypeId, GlobalId)>, name: String,
        ctor: String, kind: TypeKind): Unit {
        let element = ArenaPrimitive(types, kind)
        var global = GlobalSlot()
        global.name = types.strings.Intern("@" + name)
        global.sourceName = types.strings.Intern(name)
        global.linkageName = types.strings.Intern("")
        global.packageName = types.strings.Intern(pkg.name)
        global.typeId = ArenaRefType(types, Desc(TypeKind.TYPE_CPOINTER, element))
        global.attrBits = ArenaAttr(Attribute.READONLY) | ArenaAttr(Attribute.COMPILER_ADD)
        let id = types.AddGlobal(global)
        pkg.globals.add(id)
        out.add((name, ctor, element, id))
    }

    private func Emit(body: ChirFuncArena, block: BlockId, kind: ExprKind, args: Array<ValId>, result: ChirTypeId,
        before!: ExprId = ARENA_INVALID_ID, payload!: Array<UInt64> = [], loc!: UInt64 = 0): ValId {
        let value = body.CreateValue(ARENA_LOCAL, result)
        if (before == ARENA_INVALID_ID) {
            body.AppendExpr(block, kind, args, result: value, payload: payload, loc: loc)
        } else {
            body.InsertBefore(before, kind, args, result: value, payload: payload, loc: loc)
        }
        return value
    }

    private func Intrinsic(body: ChirFuncArena, block: BlockId, kind: IntrinsicKind, args: Array<ValId>,
        result: ChirTypeId, element: ChirTypeId, before!: ExprId = ARENA_INVALID_ID, loc!: UInt64 = 0): ValId {
        return Emit(body, block, ExprKind.INTRINSIC, args, result, before: before,
            payload: [body.StoreIds([element]).Pack(), UInt64(ArenaIntrinsicOrdinal(kind))], loc: loc)
    }

    private func InstrumentCounter(body: ChirFuncArena, block: BlockId, anchor: ExprId, name: String,
        element: ChirTypeId, global: GlobalId): Unit {
        let decl = types.ReadGlobal(global)
        let pointer = types.TypeArgument(decl.typeId, 0)
        let storage = body.CreateValue(ARENA_GLOBAL, decl.typeId, meta: global)
        let addr = Emit(body, block, ExprKind.LOAD, [storage], pointer, before: anchor)
        let offset = ArenaConstant(body, block, ArenaScalarConstant(types, i64, LiteralKind.INT, counter), before: anchor)
        if (name == "sancov$_pc_guard") {
            let item = Intrinsic(body, block, IntrinsicKind.CPOINTER_ADD, [addr, offset], pointer, element, before: anchor)
            let hook = Foreign("__sanitizer_cov_trace_pc_guard", [pointer], unit)
            ArenaEmitCall(body, block, hook, [item], before: anchor)
            return
        }
        let boolean = name == "sancov$_bool_flag"
        let one = ArenaScalarConstant(types, element, if (boolean) { LiteralKind.BOOL } else { LiteralKind.INT }, 1)
        let value = if (boolean) {
            ArenaConstant(body, block, one, before: anchor)
        } else {
            let old = Intrinsic(body, block, IntrinsicKind.CPOINTER_READ, [addr, offset], element, element, before: anchor)
            let increment = ArenaConstant(body, block, one, before: anchor)
            Emit(body, block, ExprKind.ADD, [old, increment], element, before: anchor,
                payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))])
        }
        Intrinsic(body, block, IntrinsicKind.CPOINTER_WRITE, [addr, offset, value], unit, element, before: anchor)
    }

    private func TraceComparison(body: ChirFuncArena, expr: ExprId): Unit {
        let kind = ArenaExprKind(body.ReadExpr(expr).kind)
        let loc = body.ReadExpr(expr).packedLoc
        let block = body.ReadLink(expr).parent
        if (kind == ExprKind.MULTIBRANCH) { TraceSwitch(body, block, expr, loc); return }
        if (![ExprKind.LT, ExprKind.GT, ExprKind.LE, ExprKind.GE, ExprKind.EQUAL, ExprKind.NOTEQUAL].contains(kind)) {
            return
        }
        let lhs = body.Operand(expr, 0)
        let rhs = body.Operand(expr, 1)
        let lhsType = body.ReadValue(lhs).typeId
        let (target, width) = match (ArenaWireTypeKind(types.ReadType(lhsType).kind)) {
            case TypeKind.TYPE_INT8 | TypeKind.TYPE_UINT8 => (TypeKind.TYPE_UINT8, "1")
            case TypeKind.TYPE_INT16 | TypeKind.TYPE_UINT16 => (TypeKind.TYPE_UINT16, "2")
            case TypeKind.TYPE_INT32 | TypeKind.TYPE_UINT32 => (TypeKind.TYPE_UINT32, "4")
            case TypeKind.TYPE_INT64 | TypeKind.TYPE_UINT64 => (TypeKind.TYPE_UINT64, "8")
            case _ => return
        }
        let unsigned = ArenaPrimitive(types, target)
        let name = "__sanitizer_cov_trace_const_cmp" + width
        let hook = Foreign(name, [unsigned, unsigned], unit)
        let args = [Cast(body, block, lhs, unsigned, expr, loc), Cast(body, block, rhs, unsigned, expr, loc)]
        ArenaEmitCall(body, block, hook, args, before: expr, loc: loc)
        if (debug) { println("[SanitizerCoverage] Add trace compares" + ToPosInfo(body.DecodeLocation(loc)) + ".") }
    }

    private func Cast(body: ChirFuncArena, block: BlockId, value: ValId, target: ChirTypeId, before: ExprId, loc: UInt64): ValId {
        if (body.ReadValue(value).typeId == target) { return value }
        return Emit(body, block, ExprKind.NUMERIC_CAST, [value], target, before: before,
            loc: loc, payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.NA))])
    }

    private func TraceSwitch(body: ChirFuncArena, block: BlockId, expr: ExprId, loc: UInt64): Unit {
        let condition = body.Operand(expr, 0)
        let kind = types.ReadType(body.ReadValue(condition).typeId).kind
        if ((kind < 1 || kind > UInt8(TypeKindIndex(TypeKind.TYPE_UINT_NATIVE))) &&
            kind != UInt8(TypeKindIndex(TypeKind.TYPE_RUNE))) { return }
        let cases = body.Payload(expr)
        let words = Array<UInt64>(Int64(cases.len + 1), { i =>
            if (i == 0) { UInt64(cases.len - 1) } else if (i == 1) { 64u64 }
            else { body.WordAt(cases, UInt32(i - 1)) }
        })
        let values = words.map({ value =>
            ArenaConstant(body, block, ArenaScalarConstant(types, u64, LiteralKind.INT, value), before: expr)
        })
        let ptr = RawPointer(body, block, u64, values, before: expr, loc: loc)
        let hook = Foreign("__sanitizer_cov_trace_switch", [u64, body.ReadValue(ptr).typeId], unit)
        ArenaEmitCall(body, block, hook, [Cast(body, block, condition, u64, expr, loc), ptr], before: expr, loc: loc)
    }

    private func RawPointer(body: ChirFuncArena, block: BlockId, element: ChirTypeId, values: Array<ValId>,
        before!: ExprId = ARENA_INVALID_ID, loc!: UInt64 = 0): ValId {
        let size = ArenaConstant(body, block, ArenaScalarConstant(types, i64, LiteralKind.INT, UInt64(values.size)), before: before)
        let array = Emit(body, block, ExprKind.RAW_ARRAY_ALLOCATE, [size], ArenaRefType(types, Desc(TypeKind.TYPE_RAWARRAY, element)),
            payload: [UInt64(element)], before: before, loc: loc)
        Emit(body, block, ExprKind.RAW_ARRAY_LITERAL_INIT, [array].concat(values), unit, before: before, loc: loc)
        return Intrinsic(body, block, IntrinsicKind.ARRAY_ACQUIRE_RAW_DATA, [array], Desc(TypeKind.TYPE_CPOINTER, element),
            element, before: before, loc: loc)
    }

    private func TraceMemoryComparison(body: ChirFuncArena, expr: ExprId): Unit {
        if (ArenaExprKind(body.ReadExpr(expr).kind) != ExprKind.APPLY || body.FirstSuccessor(expr) < 3) { return }
        let callee = body.Operand(expr, 0)
        let name = if (ArenaValueTag(callee) == ARENA_FUNCTION) {
            types.ReadString(types.ReadFunction(body.ReadValue(callee).meta).sourceName)
        } else {
            let source = body.ValueNames(callee)[1]
            if (source == ARENA_INVALID_ID) { return }
            types.ReadString(source)
        }
        var a = body.Operand(expr, 1)
        var b = body.Operand(expr, 2)
        var ty = body.ReadValue(a).typeId
        let block = body.ReadLink(expr).parent
        let loc = body.ReadExpr(expr).packedLoc
        let byte = ArenaPrimitive(types, TypeKind.TYPE_UINT8)
        let length = ArenaPrimitive(types, TypeKind.TYPE_UINT32)
        let memoryHook = "__cj_sanitizer_weak_hook_memcmp"
        var hook = memoryHook
        var cString = false
        var string = false
        if (ArenaTypeIs(types, ty, TypeKind.TYPE_CSTRING)) {
            cString = true
            hook = match (name) {
                case "startsWith" => memoryHook
                case "endsWith" => "__cj_sanitizer_weak_hook_strncmp"
                case "equals" | "compare" => "__cj_sanitizer_weak_hook_strcmp"
                case "equalsLower" => "__cj_sanitizer_weak_hook_strcasecmp"
                case _ => return
            }
        } else {
            let base = ArenaStripRefs(types, ty)
            let nominal = types.ReadType(base).defId
            if (nominal == ARENA_INVALID_ID) { return }
            let def = types.ReadDefinition(nominal)
            let owner = types.ReadString(def.packageName)
            let source = types.ReadString(def.sourceName)
            if (owner == "std.core" && source == "String") {
                if (!["==", "startsWith", "endsWith", "indexOf", "replace", "contains"].contains(name) ||
                    body.ReadValue(b).typeId != ty) { return }
                string = true
            } else if (owner == "std.collection" && source == "ArrayList" && name == "==") {
                let arrayType = ArenaLayoutTypes(types, base)[0]
                ty = arrayType
                let ref = ArenaRefType(types, arrayType)
                let load = { arg: ValId =>
                    let field = Emit(body, block, ExprKind.GET_ELEMENT_REF, [arg], ref,
                        payload: [0], before: expr, loc: loc)
                    Emit(body, block, ExprKind.LOAD, [field], arrayType, before: expr, loc: loc)
                }
                a = load(a)
                b = load(b)
            } else if (owner != "std.core" || source != "Array" || name != "==") {
                return
            }
        }

        let args = ArrayList<ValId>()
        let element = if (cString || string) { byte } else { types.TypeArgument(ty, 0) }
        let pointer = Desc(TypeKind.TYPE_CPOINTER, element)
        let ptrType = if (hook == memoryHook) {
            Desc(TypeKind.TYPE_CPOINTER, ArenaPrimitive(types, TypeKind.TYPE_VOID))
        } else { pointer }
        for (value in [a, b]) {
            let addr = if (cString) {
                Emit(body, block, ExprKind.INTRINSIC, [value], pointer, before: expr, loc: loc,
                    payload: [0, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.CSTRING_CONVERT_CSTR_TO_PTR))])
            } else {
                let raw = Emit(body, block, ExprKind.FIELD, [value], ArenaRefType(types, Desc(TypeKind.TYPE_RAWARRAY, element)),
                    payload: [0], before: expr, loc: loc)
                let start = Emit(body, block, ExprKind.FIELD, [value], if (string) { length } else { i64 },
                    payload: [1], before: expr, loc: loc)
                let data = Intrinsic(body, block, IntrinsicKind.ARRAY_ACQUIRE_RAW_DATA, [raw], pointer, element,
                    before: expr, loc: loc)
                Intrinsic(body, block, IntrinsicKind.CPOINTER_ADD, [data, Cast(body, block, start, i64, expr, loc)],
                    pointer, element, before: expr, loc: loc)
            }
            args.add(if (ptrType == pointer) { addr } else {
                Emit(body, block, ExprKind.INTRINSIC, [addr], ptrType, before: expr, loc: loc,
                    payload: [0, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.CPOINTER_INIT1))])
            })
        }
        if (hook == memoryHook || hook == "__cj_sanitizer_weak_hook_strncmp") {
            let size = if (cString) {
                let sizeOf = runtime.get(FUNC_MANGLE_NAME_CSTRING_SIZE).getOrThrow()
                ArenaEmitCall(body, block, sizeOf, [a], receiver: ty, before: expr, loc: loc)
            } else if (string) {
                Emit(body, block, ExprKind.FIELD, [a], length, payload: [2], before: expr, loc: loc)
            } else {
                let size = Emit(body, block, ExprKind.FIELD, [a], i64, payload: [2], before: expr, loc: loc)
                let width = Intrinsic(body, block, IntrinsicKind.SIZE_OF, [], i64, element, before: expr, loc: loc)
                Emit(body, block, ExprKind.MUL, [size, width], i64, before: expr, loc: loc,
                    payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.WRAPPING))])
            }
            args.add(Cast(body, block, size, length, expr, loc))
        }
        let params = args.toArray()
        let id = Foreign(hook, params.map({ value => body.ReadValue(value).typeId }), unit)
        ArenaEmitCall(body, block, id, params, before: expr, loc: loc)
        if (debug) { println("[SanitizerCoverage] Add trace Memory Compare" + ToPosInfo(body.DecodeLocation(loc)) + ".") }
    }

    private func CreateInit(mangle: String, name: String): (FuncId, ChirFuncArena, BlockId) {
        let symbol = CangjieManglePrefix + mangle + MangleName("default") + MangleName("0." + name) +
            FuncParamManglePrefix + VoidMangleSuffix
        var row = FuncSlot()
        row.name = types.strings.Intern("@" + symbol)
        row.sourceName = types.strings.Intern(symbol)
        row.linkageName = types.strings.Intern("")
        row.packageName = types.strings.Intern(pkg.name)
        row.signature = Signature([], ArenaPrimitive(types, TypeKind.TYPE_VOID), false)
        row.defined = true
        row.kind = UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))
        row.attrBits = ArenaAttr(Attribute.NO_INLINE) | ArenaAttr(Attribute.NO_REFLECT_INFO) |
            ArenaAttr(Attribute.COMPILER_ADD)
        row.linkage = UInt8(LinkageToInt(Linkage.INTERNAL))
        let id = types.AddFunction(row)
        ArenaSetFunctionLinkage(pkg, id, row.linkage)
        let (body, block, _) = ArenaCreateFunctionBody(pkg, id)
        return (id, body, block)
    }

    private func CreateCounterInit(name: String, ctor: String, element: ChirTypeId, global: GlobalId): FuncId {
        let (id, body, block) = CreateInit(MANGLE_GLOBAL_VARIABLE_INIT_PREFIX, name)
        let count = ArenaConstant(body, block, ArenaScalarConstant(types, u64, LiteralKind.INT, counter))
        let pointer = Desc(TypeKind.TYPE_CPOINTER, element)
        let hook = Foreign(ctor, [u64], pointer)
        let value = ArenaEmitCall(body, block, hook, [count])
        var row = types.ReadGlobal(global)
        let storage = body.CreateValue(ARENA_GLOBAL, row.typeId, meta: global)
        body.AppendExpr(block, ExprKind.STORE, [value, storage])
        body.AppendExpr(block, ExprKind.EXIT, [])
        row.initializerKind = 2
        row.initializer = id
        types.SetGlobal(global, row)
        pkg.AddFunctionBody(id, body)
        return id
    }

    private func CreatePCTable(): FuncId {
        let (id, body, block) = CreateInit(MANGLE_GLOBAL_VARIABLE_INIT_PREFIX, "pc_table")
        let malloc = runtime.get(FUNC_MANGLE_NAME_MALLOC_CSTRING).getOrThrow()
        let fn = types.ReadFunction(malloc)
        let cstring = ArenaFuncResult(types, fn.signature)
        let string = types.TypeArgument(fn.signature, 0)
        let receiver = if (fn.owner == ARENA_INVALID_ID) { ARENA_INVALID_ID }
            else { ArenaRefType(types, types.ReadDefinition(fn.owner).typeId) }
        let asCString = { text: String =>
            let literal = UInt64(types.strings.Intern(text))
            let value = ArenaConstant(body, block, ArenaScalarConstant(types, string, LiteralKind.STRING, literal))
            ArenaEmitCall(body, block, malloc, [value], receiver: receiver)
        }
        let name = asCString(pkg.name)
        let names = Array<ValId>(instrumented.size, { i => asCString(instrumented[i][0]) })
        let files = Array<ValId>(instrumented.size, { i => asCString(instrumented[i][1].GetAbsPath()) })
        let lines = Array<ValId>(instrumented.size, { i =>
            let line = UInt64(instrumented[i][1].GetBeginPos().line)
            ArenaConstant(body, block, ArenaScalarConstant(types, u64, LiteralKind.INT, line))
        })
        let count = ArenaConstant(body, block, ArenaScalarConstant(types, u64, LiteralKind.INT, UInt64(instrumented.size)))
        let args = [name, count, RawPointer(body, block, cstring, names), RawPointer(body, block, cstring, files),
            RawPointer(body, block, u64, lines)]
        let hook = Foreign("__cj_sancov_pcs_init", args.map({ v => body.ReadValue(v).typeId }), unit)
        ArenaEmitCall(body, block, hook, args)
        body.AppendExpr(block, ExprKind.EXIT, [])
        pkg.AddFunctionBody(id, body)
        return id
    }

    private func RegisterInitializers(initializers: ArrayList<FuncId>): Unit {
        let packageInit = pkg.GetBody(pkg.initFunc).getOrThrow()
        let (id, body, block) = CreateInit(MANGLE_GLOBAL_FILE_INIT_PREFIX, "sancov")
        for (fn in initializers) { ArenaEmitCall(body, block, fn, []) }
        body.AppendExpr(block, ExprKind.EXIT, [])
        pkg.AddFunctionBody(id, body)
        packageInit.Unfreeze()
        for (expr in 0..packageInit.ExprCount()) {
            if (packageInit.IsDeleted(expr) || ArenaExprKind(packageInit.ReadExpr(expr).kind) != ExprKind.STORE) { continue }
            let location = packageInit.Operand(expr, 1)
            if (ArenaValueTag(location) != ARENA_GLOBAL ||
                types.ReadString(types.ReadGlobal(packageInit.ReadValue(location).meta).sourceName) != GV_PKG_INIT_ONCE_FLAG) {
                continue
            }
            let parent = packageInit.ReadLink(expr).parent
            ArenaEmitCall(packageInit, parent, id, [], before: packageInit.ReadBlock(parent).lastExpr)
            return
        }
    }
}

// Plugin response directories can reorder functions and blocks. Rebind translation
// metadata by symbol and block identifier before the rules passes consume it.
public func RebindArenaPipelineMetadata(before: ChirArenaPackage, after: ChirArenaPackage,
    declarations: Package): Unit {
    let types = after.typeArena
    let index = ArenaDeclarationIndex(types)
    let functions = HashMap<FuncId, Function>()
    for ((fn, id) in ArenaCanonicalDeclarations(before, ArenaDeclarationFunctions(before, declarations))) {
        functions[id] = fn
    }
    let old = before.typeArena
    after.initFuncsForConstVar.clear()
    for (id in before.initFuncsForConstVar) {
        let fn = functions.get(id) ?? continue
        if (let Some(newId) <- index.Find(fn)) { after.initFuncsForConstVar.add(newId) }
    }
    for ((key, expr) in before.maybeUnreachable) {
        let id = UInt32(key >> 32)
        let prior = before.GetBody(id) ?? continue
        let fn = functions.get(id) ?? continue
        let newId = index.Find(fn) ?? continue
        let current = after.GetBody(newId) ?? continue
        let block = UInt32(key & 0xffff_ffff)
        let origin = prior.ReadLink(expr).parent
        let name = ArenaSymbolName(old, prior.ValueNames(prior.ReadBlock(block).value)[0])
        let originName = ArenaSymbolName(old, prior.ValueNames(prior.ReadBlock(origin).value)[0])
        var target = ARENA_INVALID_ID
        var terminator = ARENA_INVALID_ID
        for (candidate in 0..current.BlockCount()) {
            let row = current.ReadBlock(candidate)
            let label = ArenaSymbolName(types, current.ValueNames(row.value)[0])
            if (label == name) { target = candidate }
            if (label == originName) { terminator = row.lastExpr }
        }
        if (target != ARENA_INVALID_ID && terminator != ARENA_INVALID_ID) {
            after.maybeUnreachable[(UInt64(newId) << 32) | UInt64(target)] = terminator
        }
    }
}
