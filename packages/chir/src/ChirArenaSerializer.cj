package cjcj::chir

import std.collection.*
import cjcj::flatbuffers.{FlatBufferBuilder, DetachedBuffer, WriteFlatBufferToFile}

// A package directory gives independent session ID spaces an explicit wire order.
// Include a body-less arena for an imported function with signature parameters.
public class ChirArenaWirePackage {
    public let name: String
    public let types: ChirTypeArena
    public let functions: Array<ChirFuncArena>
    public let globals: Array<GlobalId>
    public let definitions: Array<DefId>
    public let initFunc: FuncId
    public let literalInit: FuncId
    public let access: UInt8
    public let path: String
    public let phase: UInt8

    var metadata = WireMetadata()

    public func EnumConstructorAnnoInfo(id: UInt32): AnnoInfo {
        if (let Some(extra) <- metadata.ctors.get(id)) { return metadata.Anno(types, extra) }
        return types.DecodeEnumConstructorAnnoInfo(id)
    }

    public init(name: String, types: ChirTypeArena, functions: Array<ChirFuncArena>,
        globals!: Array<GlobalId> = [], definitions!: Array<DefId> = [],
        initFunc!: FuncId = types.PackageInitFuncId(), literalInit!: FuncId = types.PackageLiteralInitFuncId(),
        access!: UInt8 = 0, phase!: UInt8 = ToCHIRPhaseIndex(ToCHIRPhase.RAW), path!: String = "") {
        this.name = name
        this.types = types
        this.functions = functions
        this.globals = globals
        this.definitions = definitions
        this.initFunc = initFunc
        this.literalInit = literalInit
        this.access = access
        this.phase = phase
        this.path = path
    }
}

// CR01 carries producer metadata beyond the arena editor's instruction schema.
// These optional package-owned rows contain only scalar IDs and spans. The
// decoder releases the input buffer before returning the package.
struct WireDeclExtra {
    var loc: UInt64 = 0
    var factory: StrId = ARENA_INVALID_ID
    var instances = ArenaSpan()
    var features = ArenaSpan()
    var annotations = ArenaSpan()
    var localCounter: UInt64 = 0
    var blockCounter: UInt64 = 0
    var groupCounter: UInt64 = 0
    var originalName: StrId = ARENA_INVALID_ID
    var originalSig: ChirTypeId = ARENA_INVALID_ID
    var originalGenerics = ArenaSpan()
    var hostFunc: FuncId = ARENA_INVALID_ID
    var hostParam: ValId = ARENA_INVALID_ID
    var annotationTargets = ArenaSpan()
    var annotationFlag = false
}

struct WireAnnoInstance {
    var name: StrId = ARENA_INVALID_ID
    var args = ArenaSpan()
    var loc: UInt64 = 0
}

class WireMetadata {
    let funcs = HashMap<FuncId, WireDeclExtra>()
    let globals = HashMap<GlobalId, WireDeclExtra>()
    let defs = HashMap<DefId, WireDeclExtra>()
    let members = HashMap<UInt32, WireDeclExtra>()
    let params = HashMap<UInt64, WireDeclExtra>()
    let ctors = HashMap<UInt32, WireDeclExtra>()
    let predecessorOrder = HashMap<UInt64, Array<BlockId>>()
    // CR01 stores the local value's own Base.loc independently of its defining expression.
    let localLocations = HashMap<UInt64, UInt64>()
    let instances = ArenaBuffer<WireAnnoInstance>(WireAnnoInstance())
    let annotations = ArenaBuffer<ArenaAnnotationSlot>(ArenaAnnotationSlot(0, 0))

    func Anno(types: ChirTypeArena, extra: WireDeclExtra): AnnoInfo {
        let list = ArrayList<CustomAnnoInstance>()
        for (i in 0..extra.instances.len) {
            let row = instances[ArenaSpanIndex(extra.instances, i, instances.size)]
            let args = WireList<String>(row.args.len, { j => types.ReadString(types.DeclarationIdAt(row.args, j)) })
            list.add(CustomAnnoInstance(types.ReadString(row.name), args, types.DecodeFunctionLocation(row.loc)))
        }
        return AnnoInfo(if (extra.factory == ARENA_INVALID_ID) { "none" } else { types.ReadString(extra.factory) }, list)
    }
}

let arenaFastNativeHighBit = 1u64 << UInt64(AttributeIndex(Attribute.FAST_NATIVE) % 64)

public class ChirArenaSerializer {
    // The frontend's plugin caller still owns declaration shells.
    public static func SerializeLegacyPackage(pkg: Package): DetachedBuffer {
        let arena = BuildArenaPhase5BPackage(pkg)
        let types = arena.typeArena
        let metadata = arena.wireMetadata
        for ((fn, id) in ArenaDeclarationFunctions(arena, pkg)) {
            AddDeclarationBody(arena, fn, id)
            var extra = metadata.funcs[id]
            extra.features = types.StoreDeclarationIds(fn.GetFeatures().toArray().map(types.strings.Intern))
            if ((let Some(method) <- fn.GetWrappedRawMethod()) && method.IsFuncWithBody()) {
                let span = extra.annotations
                let annotations = WireList<ArenaAnnotationSlot>(span.len, { i =>
                    metadata.annotations[span.start + i]
                })
                annotations.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD,
                    UInt64(types.ImportFunctionDecl(method))))
                extra.annotations = metadata.annotations.Append(annotations.toArray())
            }
            metadata.funcs[id] = extra
        }
        for (global in pkg.GetGlobalVarsRef()) {
            let id = types.PreparedGlobal(global)
            var extra = metadata.globals[id]
            extra.features = types.StoreDeclarationIds(global.GetFeatures().toArray().map(types.strings.Intern))
            metadata.globals[id] = extra
        }
        for (def in pkg.GetAllCustomTypeDef()) {
            for (method in def.GetMethods()) {
                AddDeclarationBody(arena, method, types.ImportFunctionDecl(method))
            }
            let id = types.ImportDefinition(def)
            var extra = metadata.defs[id]
            extra.loc = types.EncodeFunctionLocation(def.GetDebugLocation())
            metadata.defs[id] = extra
        }
        return Serialize(ArenaPhase5BWirePackage(arena))
    }

    private static func AddDeclarationBody(arena: ChirArenaPackage, fn: Function, id: FuncId): Unit {
        let types = arena.typeArena
        if (types.ReadFunction(id).defined) { return }
        let params = fn.GetParams()
        if (let Some(body) <- arena.GetBody(id)) {
            if (body.ValueCount() == 0 && !params.isEmpty()) {
                arena.SetBody(id, DeclarationBody(types, id, params))
            }
        } else {
            arena.AddFunctionBody(id, DeclarationBody(types, id, params))
        }
    }

    private static func DeclarationBody(types: ChirTypeArena, id: FuncId, params: ArrayList<Parameter>): ChirFuncArena {
        let body = ChirFuncArena(types, functionId: id)
        for (i in 0..params.size) {
            let param = params[i]
            let ty = types.ImportType(param.GetType().getOrThrow())
            let ordinal = UInt32(i)
            let value = body.CreateValue(ARENA_PARAMETER, ty, meta: ordinal)
            let attrs = param.SnapshotAttrs()
            body.SetValueMetadata(value, ty, attrs.GetRawAttrs(), attrs.GetHiAttrs(),
                name: types.strings.Intern(param.GetIdentifier()), sourceName: types.strings.Intern(param.GetSrcCodeIdentifier()),
                loc: body.EncodeLocation(GetDebugLocation(param)))
            // Keep the same slot order used by declaration annotations and default-helper hosts.
            if ((let Some(defaultValue) <- param.paramDftValFunc) && (let Some(defaultFunc) <- (defaultValue as Function))) {
                let helper = types.ImportFunctionDecl(defaultFunc)
                let helperValue = body.CreateValue(ARENA_FUNCTION, types.ReadFunction(helper).signature, meta: helper)
                body.SetParameterDefaultValue(value, helperValue)
            }
        }
        return body
    }

    public static func Serialize(pkg: ChirArenaWirePackage): DetachedBuffer {
        let builder = FlatBufferBuilder()
        try {
            ArenaWireWriter(pkg, builder).Run()
            return builder.Release()
        } finally { builder.close() }
    }

    public static func Serialize(pkg: ChirArenaWirePackage, file: String): Unit {
        try (data = Serialize(pkg)) { WriteFlatBufferToFile(file, data.GetBufferPointer(), data.size) }
    }
}

// Every directory reserves its entire ID space before references are emitted.
private class WireUnionRows {
    let tags = ArrayList<UInt8>()
    let offsets = ArrayList<UInt32>()

    func Reserve(): UInt32 {
        tags.add(0)
        offsets.add(0)
        return UInt32(tags.size)
    }

    func Set(id: UInt32, entry: (UInt8, UInt32)): Unit {
        tags[Int64(id) - 1] = entry[0]
        offsets[Int64(id) - 1] = entry[1]
    }
}

private func WireList<T>(count: UInt32, get: (UInt32) -> T): ArrayList<T> {
    return ArrayList<T>(Array<T>(Int64(count), { i => get(UInt32(i)) }))
}

private func WireId(ids: HashMap<UInt32, UInt32>, id: UInt32): UInt32 {
    if (id == ARENA_INVALID_ID) { return 0 }
    return ids.get(id) ?? throw IllegalArgumentException("missing declaration or body row in CR01 directory")
}

private class WireBodyIds {
    let body: ChirBodyReader
    let values = HashMap<UInt32, UInt32>()
    let exprs = HashMap<UInt32, UInt32>()
    let paramOwners = HashMap<ValId, ExprId>()

    init(body: ChirBodyReader) { this.body = body }
    func V(id: ValId): UInt32 { WireId(values, id) }
    func E(id: ExprId): UInt32 { WireId(exprs, id) }
    func Block(id: BlockId): UInt32 { if (id == ARENA_INVALID_ID) { 0 } else { V(body.ReadBlock(id).value) } }
    func Group(id: GroupId): UInt32 { if (id == ARENA_INVALID_ID) { 0 } else { V(body.ReadGroup(id).value) } }
    func Span(span: ArenaSpan, map: (UInt32) -> UInt32): ArrayList<UInt32> {
        WireList<UInt32>(span.len, { i => map(body.IdAt(span, i)) })
    }
}

private class ArenaWireWriter {
    private let pkg: ChirArenaWirePackage
    private let types: ChirTypeArena
    private let b: FlatBufferBuilder
    private let ts = WireUnionRows()
    private let vs = WireUnionRows()
    private let es = WireUnionRows()
    private let ds = WireUnionRows()
    private let typeIds = HashMap<ChirTypeId, UInt32>()
    private let typeOrder = ArrayList<ChirTypeId>()
    private let funcs = HashMap<UInt32, UInt32>()
    private let globals = HashMap<UInt32, UInt32>()
    private let defs = HashMap<UInt32, UInt32>()
    private let constants = HashMap<ConstId, UInt32>()
    private let bodyDirs = HashMap<FuncId, WireBodyIds>()
    private let bodies = ArrayList<WireBodyIds>()

    init(pkg: ChirArenaWirePackage, builder: FlatBufferBuilder) {
        this.pkg = pkg
        types = pkg.types
        b = builder
    }

    func Run(): Unit {
        for (id in pkg.definitions) {
            ArenaRequire(!defs.contains(id), "duplicate CR01 definition")
            defs[id] = ds.Reserve()
        }
        for (id in pkg.globals) {
            ArenaRequire(!globals.contains(id), "duplicate CR01 global")
            globals[id] = vs.Reserve()
        }
        for (body in pkg.functions) {
            ArenaRequire(refEq((body.Types() as ChirTypeArena).getOrThrow(), types) && !funcs.contains(body.FunctionId()), "invalid CR01 function directory")
            funcs[body.FunctionId()] = vs.Reserve()
            let ids = WireBodyIds(body.Freeze())
            bodies.add(ids)
            bodyDirs[body.FunctionId()] = ids
        }
        for (ids in bodies) { ReserveBody(ids) }
        for (id in pkg.definitions) { ds.Set(D(id), Definition(id)) }
        for (id in pkg.globals) { vs.Set(WireId(globals, id), Global(id)) }
        for (ids in bodies) { WriteBody(ids) }
        var i = 0
        while (i < typeOrder.size) {
            let id = typeOrder[i]
            ts.Set(typeIds[id], TypeEntry(id))
            i++
        }
        let root = CreateCHIRPackageDirect(b, Some(pkg.name), Some(pkg.path), pkg.access, Some(ts.tags), Some(ts.offsets),
            Some(vs.tags), Some(vs.offsets), Some(es.tags), Some(es.offsets), Some(ds.tags), Some(ds.offsets),
            F(pkg.initFunc), pkg.phase, F(pkg.literalInit))
        b.Finish(root, CONSTRUCTOR_ABI_CHIR_IDENTIFIER)
    }

    private func T(id: ChirTypeId): UInt32 {
        if (id == ARENA_INVALID_ID) { return 0 }
        ArenaRequire(id != types.invalidType && id < types.TypeCount(), "invalid CR01 type reference")
        if (let Some(wire) <- typeIds.get(id)) { return wire }
        let wire = ts.Reserve()
        typeIds[id] = wire
        typeOrder.add(id)
        return wire
    }
    private func F(id: FuncId): UInt32 { WireId(funcs, id) }
    private func D(id: DefId): UInt32 { WireId(defs, id) }
    private func S(id: StrId): String { if (id == ARENA_INVALID_ID) { "" } else { types.ReadString(id) } }
    private func Decl(span: ArenaSpan, map: (UInt32) -> UInt32): ArrayList<UInt32> {
        WireList<UInt32>(span.len, { i => map(types.DeclarationIdAt(span, i)) })
    }

    private func ReserveBody(ids: WireBodyIds): Unit {
        let body = ids.body
        for (i in 0..body.GroupCount()) {
            let group = body.ReadGroup(i)
            if ((group.flags & ARENA_GROUP_FLAG_DELETED) != 0) { continue }
            let params = ArenaSpan(start: group.paramStart, len: group.paramLen)
            for (j in 0..params.len) { ids.paramOwners[body.IdAt(params, j)] = group.ownerExpr }
        }
        let declaration = body.RootGroup() == ARENA_INVALID_ID
        // A removed instruction can leave its result slot in the value arena.
        // Only reachable locals have a defining expression representable in CR01.
        for (i in 0..body.ValueCount()) {
            let v = body.ValueIdAt(i)
            if (ArenaValueTag(v) == ARENA_LOCAL && body.ReadValue(v).defExpr == ARENA_INVALID_ID) { continue }
            let meta = body.ReadValue(v).meta
            match (ArenaValueTag(v)) {
                case 4 => ids.values[v] = F(meta)
                case 3 => ids.values[v] = WireId(globals, meta)
                case 5 => if (body.ReadBlock(meta).group != ARENA_INVALID_ID) { ids.values[v] = vs.Reserve() }
                case 6 => if ((body.ReadGroup(meta).flags & ARENA_GROUP_FLAG_DELETED) == 0) { ids.values[v] = vs.Reserve() }
                case 1 => if (ids.paramOwners.contains(v) || (declaration && meta != ARENA_DETACHED_PARAMETER)) {
                    ids.values[v] = vs.Reserve()
                }
                case _ => ids.values[v] = vs.Reserve()
            }
        }
        for (i in 0..body.ExprCount()) { if (!body.IsDeleted(i)) { ids.exprs[i] = es.Reserve() } }
    }

    private func TypeEntry(id: ChirTypeId): (UInt8, UInt32) {
        let row = types.ReadType(id)
        let args = WireList<UInt32>(row.argLen, { i => T(types.TypeArgument(id, i)) })
        let modal = match (row.modal) {
            case 0 => ModalInfo()
            case 1 => ModalInfo(CHIRMode.MAYBE)
            case 2 => ModalInfo(CHIRMode.MUST)
            case _ => throw IllegalArgumentException("invalid arena type modal")
        }
        let base = CreateTypeDirect(b, row.kind, Some(args), modal)
        return match (ArenaWireTypeKind(row.kind)) {
            case TypeKind.TYPE_FUNC => (CHIRFB_TYPE_ELEM_FUNC_TYPE, CreateFuncType(b, base, (row.flags & 2) != 0, (row.flags & 1) != 0))
            case TypeKind.TYPE_STRUCT | TypeKind.TYPE_ENUM | TypeKind.TYPE_CLASS =>
                (CHIRFB_TYPE_ELEM_CUSTOM_TYPE, CreateCustomType(b, base, D(row.defId)))
            case TypeKind.TYPE_RAWARRAY => (CHIRFB_TYPE_ELEM_RAW_ARRAY_TYPE, CreateRawArrayType(b, base, UInt32(row.auxBits)))
            case TypeKind.TYPE_VARRAY => (CHIRFB_TYPE_ELEM_V_ARRAY_TYPE, CreateVArrayType(b, base, Int64(row.auxBits)))
            case TypeKind.TYPE_GENERIC =>
                let bounds = WireList<UInt32>(row.auxLen, { i => T(types.TypeAuxiliary(id, i)) })
                (CHIRFB_TYPE_ELEM_GENERIC_TYPE, CreateGenericTypeDirect(b, base, Some(S(row.nameId)),
                    Some(S(UInt32(row.auxBits))), Some(bounds)))
            case _ => (CHIRFB_TYPE_ELEM_TYPE, base)
        }
    }

    private func Location(loc: DebugLocation): UInt32 {
        let first = loc.GetBeginPos()
        let last = loc.GetEndPos()
        return CreateDebugLocationDirect(b, Some(loc.GetAbsPath()), loc.GetFileID(), CreatePos(b, first.line, first.column),
            CreatePos(b, last.line, last.column), Some(loc.GetScopeInfo()))
    }

    private func Anno(info: AnnoInfo): UInt32 {
        let instances = ArrayList<UInt32>()
        for (v in info.GetCustomAnnoInstances()) {
            let args = ArrayList<UInt32>()
            for (arg in v.GetArgValues()) { args.add(b.CreateSharedString(arg)) }
            instances.add(CreateCustomAnnoInstanceDirect(b, Some(v.GetAnnoClassName()), Some(args), Location(v.GetDebugLocation())))
        }
        return CreateAnnoInfoDirect(b, Some(info.GetAnnoFactoryFuncMangledName()), Some(instances))
    }

    private func BaseRow(bits: UInt64): UInt32 {
        CreateBaseDirect(b, Some(ArrayList<UInt8>()), Some(ArrayList<UInt32>()), Location(INVALID_LOCATION), bits)
    }

    private func BodyBase(body: ChirBodyReader, attrs: UInt64, loc: UInt64, span: ArenaSpan): UInt32 {
        return BaseAnnotations(attrs, Location(body.DecodeLocation(loc)), span.len, { i => body.ReadAnnotation(span, i) },
            { l => body.DecodeLocation(l) })
    }

    private func DeclBase(attrs: UInt64, extra: WireDeclExtra, sourceSignature!: ChirTypeId = ARENA_INVALID_ID): UInt32 {
        let pool = pkg.metadata.annotations
        return BaseAnnotations(attrs, Location(types.DecodeFunctionLocation(extra.loc)), extra.annotations.len,
            { i => pool[ArenaSpanIndex(extra.annotations, i, pool.size)] }, { l => types.DecodeFunctionLocation(l) },
            sourceSignature: sourceSignature)
    }

    private func BaseAnnotations(attrs: UInt64, loc: UInt32, count: UInt32, read: (UInt32) -> ArenaAnnotationSlot,
        location: (UInt64) -> DebugLocation, sourceSignature!: ChirTypeId = ARENA_INVALID_ID): UInt32 {
        let tags = ArrayList<UInt8>()
        let annos = ArrayList<UInt32>()
        for (i in 0..count) {
            let a = read(i)
            let number = if (a.present) { BCHIRCellFromUInt64(a.bits) } else { -1 }
            let offset = match (a.kind) {
                case 1 /* ANNOTATION_NEED_CHECK_ARRAY_BOUND */ => CreateNeedCheckArrayBound(b, a.bits != 0)
                case 2 /* ANNOTATION_NEED_CHECK_CAST */ => CreateNeedCheckCast(b, a.bits != 0)
                case 3 /* ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING */ => Location(location(a.bits))
                case 7 /* ANNOTATION_LINK_TYPE_INFO */ => CreateLinkTypeInfo(b, Int16(a.bits))
                case 8 /* ANNOTATION_SKIP_CHECK */ => CreateSkipCheck(b, UInt8(a.bits))
                case 12 /* ANNOTATION_WRAPPED_RAW_METHOD */ => CreateWrappedRawMethod(b, F(UInt32(a.bits)))
                case 9 /* ANNOTATION_NEVER_OVERFLOW_INFO */ => CreateNeverOverflowInfo(b, a.bits != 0)
                case 4 /* ANNOTATION_GENERATED_FROM_FOR_IN */ => CreateGeneratedFromForIn(b, a.bits != 0)
                case 5 /* ANNOTATION_IS_AUTO_ENV_CLASS */ => CreateIsAutoEnvClass(b, a.bits != 0)
                case 6 /* ANNOTATION_IS_CAPTURED_CLASS_IN_CC */ => CreateIsCapturedClassInCC(b, a.bits != 0)
                case 10 /* ANNOTATION_ENUM_CASE_INDEX */ => CreateEnumCaseIndex(b, number)
                case 11 /* ANNOTATION_VIR_METHOD_OFFSET */ => CreateVirMethodOffset(b, number)
                case 14 /* ANNOTATION_MATCH_CASE_ID */ => CreateMatchCaseId(b, number)
                case 13 /* ANNOTATION_OVERRIDE_SRC_FUNC_TYPE */ => CreateOverrideSrcFuncType(b, T(UInt32(a.bits)))
                case 15 => continue // AnnoFactoryInfo has no CR01 union arm.
                case _ => throw IllegalArgumentException("unknown arena annotation")
            }
            tags.add(a.kind)
            annos.add(offset)
        }
        if (sourceSignature != ARENA_INVALID_ID && !tags.contains(CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE)) {
            tags.add(CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE)
            annos.add(CreateOverrideSrcFuncType(b, T(sourceSignature)))
        }
        return CreateBaseDirect(b, Some(tags), Some(annos), loc, attrs)
    }

    private func GlobalBase(kind: UInt8, name: StrId, source: StrId, linkage: StrId, packageName: StrId,
        ty: ChirTypeId, owner: DefId, attrs: UInt64, extra: WireDeclExtra, sourceSignature!: ChirTypeId = ARENA_INVALID_ID): UInt32 {
        let base = CreateValueDirect(b, DeclBase(attrs, extra, sourceSignature: sourceSignature), T(ty), Some(S(name)), kind)
        return CreateGlobalValueDirect(b, base, Some(S(source)), Some(S(linkage)), Some(S(packageName)), D(owner),
            Some(Decl(extra.features, { v => b.CreateSharedString(S(v)) })), Anno(pkg.metadata.Anno(types, extra)))
    }

    private func Global(id: GlobalId): (UInt8, UInt32) {
        let row = types.ReadGlobal(id)
        let base = GlobalBase(1, row.name, row.sourceName, row.linkageName, row.packageName, row.typeId, row.owner, row.attrBits,
            pkg.metadata.globals.get(id) ?? WireDeclExtra())
        let initId = match (row.initializerKind) {
            case 0 => 0u32
            case 1 =>
                if (!constants.contains(row.initializer)) {
                    let c = types.ReadConstant(row.initializer)
                    let v = CreateValueDirect(b, BaseRow(0), T(c.typeId), Some(""), 0)
                    let wire = vs.Reserve()
                    vs.Set(wire, Literal(c, v))
                    constants[row.initializer] = wire
                }
                constants[row.initializer]
            case 2 => F(row.initializer)
            case _ => throw IllegalArgumentException("invalid arena initializer")
        }
        return (CHIRFB_VALUE_ELEM_GLOBAL_VAR, CreateGlobalVar(b, base, initId))
    }

    private func Literal(c: ConstSlot, base: UInt32): (UInt8, UInt32) {
        return match (c.kind) {
            case 0 => (CHIRFB_VALUE_ELEM_NULL_LITERAL, CreateNullLiteral(b, CreateLiteralValue(b, base, 6)))
            case 1 => (CHIRFB_VALUE_ELEM_BOOL_LITERAL, CreateBoolLiteral(b, CreateLiteralValue(b, base, 0), c.bits != 0))
            case 2 => (CHIRFB_VALUE_ELEM_INT_LITERAL, CreateIntLiteral(b, CreateLiteralValue(b, base, 2), c.bits))
            case 3 => (CHIRFB_VALUE_ELEM_FLOAT_LITERAL, CreateFloatLiteral(b, CreateLiteralValue(b, base, 3), Float64.fromBits(c.bits)))
            case 4 => (CHIRFB_VALUE_ELEM_RUNE_LITERAL, CreateRuneLiteral(b, CreateLiteralValue(b, base, 1), UInt32(c.bits)))
            case 5 => (CHIRFB_VALUE_ELEM_STRING_LITERAL, CreateStringLiteral(b, CreateLiteralValue(b, base, 4), b.CreateSharedString(S(UInt32(c.bits)))))
            case 6 => (CHIRFB_VALUE_ELEM_UNIT_LITERAL, CreateUnitLiteral(b, CreateLiteralValue(b, base, 5)))
            case _ => throw IllegalArgumentException("invalid arena literal kind")
        }
    }

    private func WriteBody(ids: WireBodyIds): Unit {
        let body = ids.body
        let row = types.ReadFunction(body.FunctionId())
        let stored = pkg.metadata.funcs.get(body.FunctionId())
        let extra = stored ?? WireDeclExtra()
        let base = GlobalBase(4, row.name, row.sourceName, row.linkageName, row.packageName, row.signature, row.owner, row.attrBits, extra,
            sourceSignature: row.sourceSignature)
        let root = body.RootGroup()
        let group = if (root == ARENA_INVALID_ID) { GroupSlot() } else { body.ReadGroup(root) }
        let params = ids.Span(ArenaSpan(start: group.paramStart, len: group.paramLen), { v => ids.V(v) })
        for (i in 0..body.ValueCount()) {
            let v = body.ValueIdAt(i)
            let tag = ArenaValueTag(v)
            if (tag == ARENA_FUNCTION || tag == ARENA_GLOBAL || !ids.values.contains(v)) { continue }
            if (root == ARENA_INVALID_ID && tag == ARENA_PARAMETER) { params.add(ids.V(v)) }
            vs.Set(ids.V(v), BodyValue(ids, v))
        }
        let original = if (extra.originalSig == ARENA_INVALID_ID) { 0u32 } else {
            CreateFuncSigInfoDirect(b, Some(S(extra.originalName)), T(extra.originalSig), Some(Decl(extra.originalGenerics, { t => T(t) })))
        }
        var host = 0u32
        if (extra.hostFunc != ARENA_INVALID_ID) {
            host = bodyDirs[extra.hostFunc].V(extra.hostParam)
        }
        let functionOffset = CreateFunctionDirect(b, base, F(row.genericDecl), row.kind, (row.attrHigh & arenaFastNativeHighBit) != 0,
            row.isCFFIWrapper, original, Some(Decl(row.genericParams, { t => T(t) })), host, ids.Group(root), Some(params),
            ids.V(group.returnValue), Location(types.DecodeFunctionLocation(row.propLoc)), if (stored.isSome()) { extra.localCounter } else { UInt64(body.ValueCount()) },
            if (stored.isSome()) { extra.blockCounter } else { UInt64(body.BlockCount()) },
            if (stored.isSome()) { extra.groupCounter } else { UInt64(body.GroupCount()) })
        vs.Set(F(body.FunctionId()), (CHIRFB_VALUE_ELEM_FUNCTION, functionOffset))
        for (i in 0..body.ExprCount()) { if (!body.IsDeleted(i)) { es.Set(ids.E(i), ExpressionEntry(ids, i)) } }
    }

    private func BodyValue(ids: WireBodyIds, id: ValId): (UInt8, UInt32) {
        let body = ids.body
        let row = body.ReadValue(id)
        let tag = ArenaValueTag(id)
        let names = body.ValueNames(id)
        let loc = pkg.metadata.localLocations.get((UInt64(body.FunctionId()) << 32) | UInt64(id)) ?? body.ValueLocation(id)
        let base = CreateValueDirect(b, BodyBase(body, row.attrBits, loc, body.ValueAnnotations(id)),
            T(row.typeId), Some(S(names[0])), [3u8, 2u8, 0u8, 1u8, 4u8, 5u8, 6u8][Int64(tag)])
        return match (tag) {
            case 0 => (CHIRFB_VALUE_ELEM_LOCAL_VAR, CreateLocalVarDirect(b, base, ids.E(row.defExpr), row.meta == 1, Some(S(names[1]))))
            case 2 => Literal(types.ReadConstant(row.meta), base)
            case 1 =>
                let owner = ids.paramOwners.get(id) ?? ARENA_INVALID_ID
                (CHIRFB_VALUE_ELEM_PARAMETER, CreateParameterDirect(b, base,
                    if (owner == ARENA_INVALID_ID) { F(body.FunctionId()) } else { 0u32 }, ids.E(owner), Some(S(names[1])),
                    Anno(pkg.metadata.Anno(types, pkg.metadata.params.get((UInt64(body.FunctionId()) << 32) | UInt64(id)) ?? WireDeclExtra())), ids.V(body.ParameterDefaultValue(id))))
            case 5 =>
                let block = body.ReadBlock(row.meta)
                let instrs = ArrayList<UInt32>()
                var e = block.firstExpr
                while (e != ARENA_INVALID_ID) { instrs.add(ids.E(e)); e = body.ReadLink(e).next }
                let order = pkg.metadata.predecessorOrder.get((UInt64(body.FunctionId()) << 32) | UInt64(row.meta))
                let preds = WireList<UInt32>(block.predLen, { i =>
                    ids.Block(if (let Some(saved) <- order) { saved[Int64(i)] } else { body.Predecessor(row.meta, i) })
                })
                (CHIRFB_VALUE_ELEM_BLOCK, CreateBlockDirect(b, base, ids.Group(block.group), Some(instrs), Some(preds),
                    (block.flags & ARENA_LANDING_PAD) != 0, Some(ids.Span(body.CatchTypes(row.meta), { t => T(t) }))))
            case 6 =>
                let g = body.ReadGroup(row.meta)
                let order = ids.Span(ArenaSpan(start: g.blockStart, len: g.blockLen), { v => ids.Block(v) })
                (CHIRFB_VALUE_ELEM_BLOCK_GROUP, CreateBlockGroupDirect(b, base, ids.Block(g.entry), Some(order),
                    if (g.ownerExpr == ARENA_INVALID_ID) { F(body.FunctionId()) } else { 0u32 }, ids.E(g.ownerExpr)))
            case _ => throw IllegalArgumentException("invalid arena value tag")
        }
    }

    private func Definition(id: DefId): (UInt8, UInt32) {
        let row = types.ReadDefinition(id)
        let extra = pkg.metadata.defs.get(id) ?? WireDeclExtra()
        let members = Decl(row.members, { m =>
            let field = types.ReadMember(m)
            let meta = pkg.metadata.members.get(m) ?? WireDeclExtra()
            CreateMemberVarInfoDirect(b, Some(S(field.name)), Some(S(field.linkageName)), T(field.typeId), field.attrBits,
                Location(types.DecodeFunctionLocation(meta.loc)), Anno(pkg.metadata.Anno(types, meta)), F(field.initializer), D(field.owner))
        })
        let vtable = Decl(row.vtables, { t =>
            let table = types.ReadVTable(t)
            let methods = Decl(table.methods, { m =>
                let method = types.ReadVirtualMethod(m)
                CreateVirtualMethodInfoDirect(b, Some(S(method.name)), T(method.signature),
                    Some(Decl(method.genericParams, { v => T(v) })), F(method.implementation), method.attrBits,
                    T(method.originalType), T(method.parent), T(method.returnType))
            })
            CreateVTableInTypeDirect(b, T(table.parent), Some(methods))
        })
        let interfaces = ArrayList<UInt32>()
        let superClass = T(row.superClass)
        for (i in 0..row.parents.len) {
            let parent = types.DeclarationIdAt(row.parents, i)
            if (parent != row.superClass) { interfaces.add(T(parent)) }
        }
        let base = CreateCustomTypeDefDirect(b, DeclBase(row.attrBits, extra), row.kind, D(id), Some(S(row.sourceName)),
            Some(S(row.name)), Some(S(row.packageName)), T(row.typeId), D(row.genericDecl), Some(Decl(row.methods, { v => F(v) })),
            Some(interfaces), Some(members), Some(Decl(row.staticMembers, { v => WireId(globals, v) })), Anno(pkg.metadata.Anno(types, extra)), Some(vtable), F(row.initializer))
        return match (row.kind) {
            case 0 => (CHIRFB_CUSTOM_TYPE_DEF_ELEM_STRUCT_DEF, CreateStructDef(b, base, row.isCStruct,
                if (row.hasAlignment) { row.alignment } else { 0 }, row.isPacked))
            case 1 =>
                let ctors = Decl(row.constructors, { c =>
                    let ctor = types.ReadEnumConstructor(c)
                    CreateEnumCtorInfoDirect(b, Some(S(ctor.name)), Some(S(ctor.mangledName)), T(ctor.signature),
                        Anno(pkg.EnumConstructorAnnoInfo(c)))
                })
                (CHIRFB_CUSTOM_TYPE_DEF_ELEM_ENUM_DEF, CreateEnumDefDirect(b, base, Some(ctors), !row.isExhaustive))
            case 2 => (CHIRFB_CUSTOM_TYPE_DEF_ELEM_CLASS_DEF, CreateClassDefDirect(b, base, !row.isInterface, extra.annotationFlag,
                if (extra.annotationFlag) { Some(Decl(extra.annotationTargets, { v => WireId(globals, v) })) } else { None }, superClass))
            case 3 => (CHIRFB_CUSTOM_TYPE_DEF_ELEM_EXTEND_DEF, CreateExtendDefDirect(b, base, T(row.extendedType),
                Some(Decl(row.genericParams, { t => T(t) }))))
            case _ => throw IllegalArgumentException("invalid arena definition kind")
        }
    }

    private func ExpressionEntry(ids: WireBodyIds, id: ExprId): (UInt8, UInt32) {
        let body = ids.body
        let row = body.ReadExpr(id)
        let (opcode, tag) = ArenaWireOpcode(ArenaExprKind(row.kind))
        let groups = ids.Span(body.OwnedGroups(id), { v => ids.Group(v) })
        let args = WireList<UInt32>(body.OperandCount(id), { i => ids.V(body.Operand(id, i)) })
        let base = CreateExpressionDirect(b, BodyBase(body, body.ExprAttributes(id)[0], row.packedLoc, body.ExprAnnotations(id)),
            opcode, Some(args), Some(groups), ids.Block(body.ReadLink(id).parent), ids.V(row.result),
            if (row.result == ARENA_INVALID_ID) { 0u32 } else { T(body.ReadValue(row.result).typeId) })
        let span = body.Payload(id)
        let word = { i: UInt32 => body.WordAt(span, i) }
        let tys = { i: UInt32 => ids.Span(ArenaSpan.Unpack(word(i)), { v => T(v) }) }
        let path = { => WireList<UInt64>(span.len, word) }
        let names = { =>
            let s = ArenaSpan.Unpack(word(0))
            b.CreateVectorOfStrings(WireList<String>(s.len, { i => S(body.IdAt(s, i)) }))
        }
        let offset = match (tag) {
            case 1 /* EXPRESSION_ELEM_EXPRESSION */ => base
            case 23 /* EXPRESSION_ELEM_UNARY_EXPRESSION_BASE */ => CreateUnaryExpressionBase(b, base, WireOverflow(word(0)))
            case 4 /* EXPRESSION_ELEM_BINARY_EXPRESSION_BASE */ => CreateBinaryExpressionBase(b, base, WireOverflow(word(0)))
            case 18 /* EXPRESSION_ELEM_NUMERIC_CAST_BASE */ => CreateNumericCastBase(b, base, WireOverflow(word(0)))
            case 2 /* EXPRESSION_ELEM_ALLOCATE_BASE */ => CreateAllocateBase(b, base, T(UInt32(word(0))))
            case 13 /* EXPRESSION_ELEM_INSTANCE_OF */ => CreateInstanceOf(b, base, T(UInt32(word(0))))
            case 12 /* EXPRESSION_ELEM_GET_RTTI_STATIC */ => CreateGetRTTIStatic(b, base, T(UInt32(word(0))))
            case 19 /* EXPRESSION_ELEM_RAW_ARRAY_ALLOCATE_BASE */ => CreateRawArrayAllocateBase(b, base, T(UInt32(word(0))))
            case 6 /* EXPRESSION_ELEM_DEBUG */ => CreateDebugDirect(b, base, Some(S(UInt32(word(0)))))
            case 7 /* EXPRESSION_ELEM_FIELD */ => CreateFieldDirect(b, base, Some(path()))
            case 10 /* EXPRESSION_ELEM_GET_ELEMENT_REF */ => CreateGetElementRefDirect(b, base, Some(path()))
            case 22 /* EXPRESSION_ELEM_STORE_ELEMENT_REF */ => CreateStoreElementRefDirect(b, base, Some(path()))
            case 8 /* EXPRESSION_ELEM_FIELD_BY_NAME */ => CreateFieldByName(b, base, names())
            case 21 /* EXPRESSION_ELEM_STORE_ELEMENT_BY_NAME */ => CreateStoreElementByName(b, base, names())
            case 9 /* EXPRESSION_ELEM_GET_ELEMENT_BY_NAME */ => CreateGetElementByName(b, base, names())
            case 11 /* EXPRESSION_ELEM_GET_INSTANTIATE_VALUE */ => CreateGetInstantiateValueDirect(b, base, Some(tys(0)))
            case 5 /* EXPRESSION_ELEM_BRANCH */ => CreateBranch(b, base, UInt8(word(0)))
            case 17 /* EXPRESSION_ELEM_MULTI_BRANCH */ => CreateMultiBranchDirect(b, base,
                Some(WireList<UInt64>(span.len - 1, { i => word(i + 1) })), sourceExpr: UInt8(word(0)))
            case 20 /* EXPRESSION_ELEM_SPAWN_BASE */ => CreateSpawnBase(b, base, F(UInt32(word(0))))
            case 3 /* EXPRESSION_ELEM_APPLY_BASE */ =>
                CreateApplyBase(b, CreateFuncCallDirect(b, base, Some(tys(0)), T(UInt32(word(1)))), word(2) != 0)
            case 15 /* EXPRESSION_ELEM_INVOKE_BASE */ =>
                CreateInvokeBase(b, CreateFuncCallDirect(b, base, Some(tys(0)), T(UInt32(word(1)))), WireOverflow(word(2)))
            case 14 /* EXPRESSION_ELEM_INTRINSIC_BASE */ =>
                CreateIntrinsicBase(b, CreateFuncCallDirect(b, base, Some(tys(0)), 0), UInt16(word(1)))
            case 16 /* EXPRESSION_ELEM_LAMBDA */ =>
                CreateLambdaDirect(b, base, T(UInt32(word(0))), (word(3) & 1) != 0, Some(S(UInt32(word(1)))),
                    Some(S(UInt32(word(2)))), Some(ids.Span(body.LambdaParameters(id), { v => ids.V(v) })),
                    Some(tys(4)), groups[0], ids.V(body.LambdaReturnValue(id)), (word(3) & 2) != 0,
                    ids.V(UInt32(word(5))), ids.E(UInt32(word(6))))
            case _ => throw IllegalArgumentException("invalid CR01 instruction union tag")
        }
        return (tag, offset)
    }
}

private func WireOverflow(value: UInt64): UInt8 {
    ArenaRequire(value == 0 || (value >= 2 && value <= 4), "overflow strategy unavailable in CR01")
    return if (value == 0) { 0u8 } else { UInt8(value - 1) }
}

// The CR01 opcode and the union discriminator are independent enumerations.
func ArenaWireOpcode(kind: ExprKind): (UInt8, UInt8) {
    return match (kind) {
        case ExprKind.GOTO => (CHIRFB_CHIR_EXPR_KIND_GOTO, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.BRANCH => (CHIRFB_CHIR_EXPR_KIND_BRANCH, CHIRFB_EXPRESSION_ELEM_BRANCH)
        case ExprKind.MULTIBRANCH => (CHIRFB_CHIR_EXPR_KIND_MULTI_BRANCH, CHIRFB_EXPRESSION_ELEM_MULTI_BRANCH)
        case ExprKind.EXIT => (CHIRFB_CHIR_EXPR_KIND_EXIT, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.TRY_APPLY => (CHIRFB_CHIR_EXPR_KIND_TRY_APPLY, CHIRFB_EXPRESSION_ELEM_APPLY_BASE)
        case ExprKind.TRY_INVOKE | ExprKind.TRY_INVOKESTATIC => (CHIRFB_CHIR_EXPR_KIND_TRY_INVOKE, CHIRFB_EXPRESSION_ELEM_INVOKE_BASE)
        case ExprKind.RAISE_EXCEPTION => (CHIRFB_CHIR_EXPR_KIND_RAISE_EXCEPTION, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.TRY_NEG => (CHIRFB_CHIR_EXPR_KIND_TRY_NEG, CHIRFB_EXPRESSION_ELEM_UNARY_EXPRESSION_BASE)
        case ExprKind.TRY_ADD => (CHIRFB_CHIR_EXPR_KIND_TRY_ADD, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.TRY_SUB => (CHIRFB_CHIR_EXPR_KIND_TRY_SUB, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.TRY_MUL => (CHIRFB_CHIR_EXPR_KIND_TRY_MUL, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.TRY_DIV => (CHIRFB_CHIR_EXPR_KIND_TRY_DIV, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.TRY_MOD => (CHIRFB_CHIR_EXPR_KIND_TRY_MOD, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.TRY_EXP => (CHIRFB_CHIR_EXPR_KIND_TRY_EXP, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.TRY_LSHIFT => (CHIRFB_CHIR_EXPR_KIND_TRY_L_SHIFT, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.TRY_RSHIFT => (CHIRFB_CHIR_EXPR_KIND_TRY_R_SHIFT, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.TRY_SPAWN => (CHIRFB_CHIR_EXPR_KIND_TRY_SPAWN, CHIRFB_EXPRESSION_ELEM_SPAWN_BASE)
        case ExprKind.TRY_NUMERIC_CAST => (CHIRFB_CHIR_EXPR_KIND_TRY_NUMERIC_CAST, CHIRFB_EXPRESSION_ELEM_NUMERIC_CAST_BASE)
        case ExprKind.TRY_INTRINSIC => (CHIRFB_CHIR_EXPR_KIND_TRY_INTRINSIC, CHIRFB_EXPRESSION_ELEM_INTRINSIC_BASE)
        case ExprKind.TRY_ALLOCATE => (CHIRFB_CHIR_EXPR_KIND_TRY_ALLOCATE, CHIRFB_EXPRESSION_ELEM_ALLOCATE_BASE)
        case ExprKind.TRY_RAW_ARRAY_ALLOCATE => (CHIRFB_CHIR_EXPR_KIND_TRY_RAW_ARRAY_ALLOCATE, CHIRFB_EXPRESSION_ELEM_RAW_ARRAY_ALLOCATE_BASE)
        case ExprKind.NEG => (CHIRFB_CHIR_EXPR_KIND_NEG, CHIRFB_EXPRESSION_ELEM_UNARY_EXPRESSION_BASE)
        case ExprKind.NOT => (CHIRFB_CHIR_EXPR_KIND_NOT, CHIRFB_EXPRESSION_ELEM_UNARY_EXPRESSION_BASE)
        case ExprKind.BITNOT => (CHIRFB_CHIR_EXPR_KIND_BIT_NOT, CHIRFB_EXPRESSION_ELEM_UNARY_EXPRESSION_BASE)
        case ExprKind.ADD => (CHIRFB_CHIR_EXPR_KIND_ADD, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.SUB => (CHIRFB_CHIR_EXPR_KIND_SUB, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.MUL => (CHIRFB_CHIR_EXPR_KIND_MUL, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.DIV => (CHIRFB_CHIR_EXPR_KIND_DIV, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.MOD => (CHIRFB_CHIR_EXPR_KIND_MOD, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.EXP => (CHIRFB_CHIR_EXPR_KIND_EXP, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.LSHIFT => (CHIRFB_CHIR_EXPR_KIND_L_SHIFT, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.RSHIFT => (CHIRFB_CHIR_EXPR_KIND_R_SHIFT, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.BITAND => (CHIRFB_CHIR_EXPR_KIND_BIT_AND, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.BITOR => (CHIRFB_CHIR_EXPR_KIND_BIT_OR, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.BITXOR => (CHIRFB_CHIR_EXPR_KIND_BIT_XOR, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.LT => (CHIRFB_CHIR_EXPR_KIND_LT, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.GT => (CHIRFB_CHIR_EXPR_KIND_GT, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.LE => (CHIRFB_CHIR_EXPR_KIND_LE, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.GE => (CHIRFB_CHIR_EXPR_KIND_GE, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.EQUAL => (CHIRFB_CHIR_EXPR_KIND_EQUAL, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.NOTEQUAL => (CHIRFB_CHIR_EXPR_KIND_NOT_EQUAL, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.AND => (CHIRFB_CHIR_EXPR_KIND_AND, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.OR => (CHIRFB_CHIR_EXPR_KIND_OR, CHIRFB_EXPRESSION_ELEM_BINARY_EXPRESSION_BASE)
        case ExprKind.CLASS_STATIC_CAST => (CHIRFB_CHIR_EXPR_KIND_STATIC_CAST, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.NUMERIC_CAST => (CHIRFB_CHIR_EXPR_KIND_NUMERIC_CAST, CHIRFB_EXPRESSION_ELEM_NUMERIC_CAST_BASE)
        case ExprKind.BOX => (CHIRFB_CHIR_EXPR_KIND_BOX, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.UNBOX_TO_VALUE => (CHIRFB_CHIR_EXPR_KIND_UNBOX_TO_VALUE, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.UNBOX_TO_REF => (CHIRFB_CHIR_EXPR_KIND_UNBOX_TO_REF, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.CAST_TO_GENERIC => (CHIRFB_CHIR_EXPR_KIND_CAST_TO_GENERIC, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.CAST_TO_CONCRETE => (CHIRFB_CHIR_EXPR_KIND_CAST_TO_CONCRETE, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.ALLOCATE => (CHIRFB_CHIR_EXPR_KIND_ALLOCATE, CHIRFB_EXPRESSION_ELEM_ALLOCATE_BASE)
        case ExprKind.LOAD => (CHIRFB_CHIR_EXPR_KIND_LOAD, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.STORE => (CHIRFB_CHIR_EXPR_KIND_STORE, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.GET_ELEMENT_BY_NAME => (CHIRFB_CHIR_EXPR_KIND_GET_ELEMENT_BY_NAME, CHIRFB_EXPRESSION_ELEM_GET_ELEMENT_BY_NAME)
        case ExprKind.GET_ELEMENT_REF => (CHIRFB_CHIR_EXPR_KIND_GET_ELEMENT_REF, CHIRFB_EXPRESSION_ELEM_GET_ELEMENT_REF)
        case ExprKind.STORE_ELEMENT_BY_NAME => (CHIRFB_CHIR_EXPR_KIND_STORE_ELEMENT_BY_NAME, CHIRFB_EXPRESSION_ELEM_STORE_ELEMENT_BY_NAME)
        case ExprKind.STORE_ELEMENT_REF => (CHIRFB_CHIR_EXPR_KIND_STORE_ELEMENT_REF, CHIRFB_EXPRESSION_ELEM_STORE_ELEMENT_REF)
        case ExprKind.FIELD => (CHIRFB_CHIR_EXPR_KIND_FIELD, CHIRFB_EXPRESSION_ELEM_FIELD)
        case ExprKind.FIELD_BY_NAME => (CHIRFB_CHIR_EXPR_KIND_FIELD_BY_NAME, CHIRFB_EXPRESSION_ELEM_FIELD_BY_NAME)
        case ExprKind.RAW_ARRAY_ALLOCATE => (CHIRFB_CHIR_EXPR_KIND_RAW_ARRAY_ALLOCATE, CHIRFB_EXPRESSION_ELEM_RAW_ARRAY_ALLOCATE_BASE)
        case ExprKind.RAW_ARRAY_LITERAL_INIT => (CHIRFB_CHIR_EXPR_KIND_RAW_ARRAY_LITERAL_INIT, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.RAW_ARRAY_INIT_BY_VALUE => (CHIRFB_CHIR_EXPR_KIND_RAW_ARRAY_INIT_BY_VALUE, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.VARRAY => (CHIRFB_CHIR_EXPR_KIND_V_ARRAY_EXPR, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.VARRAY_BUILDER => (CHIRFB_CHIR_EXPR_KIND_V_ARRAY_BUILDER, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.CONSTANT => (CHIRFB_CHIR_EXPR_KIND_CONSTANT, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.DEBUGEXPR => (CHIRFB_CHIR_EXPR_KIND_DEBUG, CHIRFB_EXPRESSION_ELEM_DEBUG)
        case ExprKind.TUPLE => (CHIRFB_CHIR_EXPR_KIND_TUPLE, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.INSTANCEOF => (CHIRFB_CHIR_EXPR_KIND_INSTANCE_OF, CHIRFB_EXPRESSION_ELEM_INSTANCE_OF)
        case ExprKind.GET_EXCEPTION => (CHIRFB_CHIR_EXPR_KIND_GET_EXCEPTION, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.SPAWN => (CHIRFB_CHIR_EXPR_KIND_SPAWN, CHIRFB_EXPRESSION_ELEM_SPAWN_BASE)
        case ExprKind.LAMBDA => (CHIRFB_CHIR_EXPR_KIND_LAMBDA, CHIRFB_EXPRESSION_ELEM_LAMBDA)
        case ExprKind.GET_INSTANTIATE_VALUE => (CHIRFB_CHIR_EXPR_KIND_GET_INSTANTIATE_VALUE, CHIRFB_EXPRESSION_ELEM_GET_INSTANTIATE_VALUE)
        case ExprKind.APPLY => (CHIRFB_CHIR_EXPR_KIND_APPLY, CHIRFB_EXPRESSION_ELEM_APPLY_BASE)
        case ExprKind.INVOKE | ExprKind.INVOKESTATIC => (CHIRFB_CHIR_EXPR_KIND_INVOKE, CHIRFB_EXPRESSION_ELEM_INVOKE_BASE)
        case ExprKind.INTRINSIC => (CHIRFB_CHIR_EXPR_KIND_INTRINSIC, CHIRFB_EXPRESSION_ELEM_INTRINSIC_BASE)
        case ExprKind.GET_RTTI => (CHIRFB_CHIR_EXPR_KIND_GET_RTTI, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.GET_RTTI_STATIC => (CHIRFB_CHIR_EXPR_KIND_GET_RTTI_STATIC, CHIRFB_EXPRESSION_ELEM_GET_RTTI_STATIC)
        case ExprKind.START_REGION => (CHIRFB_CHIR_EXPR_KIND_START_REGION, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.END_REGION => (CHIRFB_CHIR_EXPR_KIND_END_REGION, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case ExprKind.EXCLAVE => (CHIRFB_CHIR_EXPR_KIND_EXCLAVE, CHIRFB_EXPRESSION_ELEM_EXPRESSION)
        case _ => throw IllegalArgumentException("instruction has no CR01 opcode")
    }
}
