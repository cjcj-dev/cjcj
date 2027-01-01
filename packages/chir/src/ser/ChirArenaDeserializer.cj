package cjcj::chir.ser

import cjcj::chir.*
import std.collection.*
import cjcj::flatbuffers.{FlatBufferString, Offset, Vector, Table, ReadScalar, VerifierOptions, VerifierTemplate}
import cjcj::utils.FileUtil

public class ChirArenaDeserializer {
    private static func ReadBuffer(file: String): Array<UInt8> {
        ArenaRequire(FileUtil.GetFileSize(file) < VerifierOptions().maxSize, "CR01 file exceeds buffer limit")
        let (ok, data, reason) = FileUtil.ReadBinaryFileToBuffer(file)
        if (!ok) { throw IllegalArgumentException(reason) }
        return data
    }

    public static func Deserialize(file: String): ChirArenaWirePackage {
        return Deserialize(ReadBuffer(file))
    }

    public static func Deserialize(data: CPointer<UInt8>, size: Int64): ChirArenaWirePackage {
        ArenaRequire(!data.isNull() && size >= 8 && size < VerifierOptions().maxSize, "invalid CR01 buffer")
        return Deserialize(Array<UInt8>(size, { i => unsafe { data.read(i) } }))
    }

    public static func Deserialize(data: Array<UInt8>): ChirArenaWirePackage {
        return Decode(data, None)
    }

    // Each CR01 directory numbers its own declarations from one. Intern the
    // directories before decoding types or bodies so cross-file references use
    // stable IDs. A failed input never publishes a partially loaded package.
    public static func LoadCommonChirArena(files: ArrayList<String>): ChirArenaPackage {
        ArenaRequire(!files.isEmpty(), "missing common CHIR file")
        let common = CommonArenaDirectory()
        let bodies = ArrayList<ChirFuncArena>()
        let moduleAsm = ArrayList<String>()
        let moduleAsmSymbols = ArrayList<String>()
        var first: Option<ChirArenaWirePackage> = None
        var last: Option<ChirArenaWirePackage> = None
        for (file in files) {
            let part = Decode(ReadBuffer(file), Some(common))
            ArenaRequire(part.literalInit != ARENA_INVALID_ID, "missing common CHIR literal initializer")
            if (first.isNone()) { first = Some(part) }
            last = Some(part)
            bodies.add(all: part.functions)
            moduleAsm.add(all: part.moduleAsm)
            moduleAsmSymbols.add(all: part.moduleAsmSymbols)
        }
        let header = first.getOrThrow()
        let tail = last.getOrThrow()
        let types = common.types
        let wire = ChirArenaWirePackage(header.name, types, bodies.toArray(), access: header.access,
            moduleAsm: moduleAsm.toArray(), moduleAsmSymbols: moduleAsmSymbols.toArray(),
            phase: tail.phase, path: header.path, initFunc: tail.initFunc, literalInit: tail.literalInit,
            globals: Array<GlobalId>(Int64(types.GlobalCount()), { i => UInt32(i) }),
            definitions: Array<DefId>(Int64(types.DefinitionCount()), { i => UInt32(i) }))
        wire.metadata = common.metadata
        return BuildPackage(wire)
    }

    private static func Decode(data: Array<UInt8>, common: Option<CommonArenaDirectory>): ChirArenaWirePackage {
        var options = VerifierOptions()
        ArenaRequire(data.size >= 8 && data.size < options.maxSize, "invalid CR01 buffer size")
        ArenaRequire(HasCurrentConstructorABI(data), "invalid CR01 file identifier")
        let budget = UInt32(data.size / 4)
        if (budget > options.maxTables) { options.maxTables = budget }
        let verifier = VerifierTemplate(data, opts: options)
        ArenaRequire(verifier.VerifyBuffer({ p, v => PackageFormat_CHIRPackage(data, p).Verify(v) }),
            "invalid CR01 FlatBuffer")
        return ArenaWireDecoder(data, GetCHIRPackage(data), options, common).Run()
    }

    public static func DeserializePackage(data: CPointer<UInt8>, size: Int64): ChirArenaPackage {
        let pkg = BuildPackage(Deserialize(data, size))
        // CR01 stores parameters in a body arena even for declarations. The
        // pipeline visits only definitions and recreates those parameters on export.
        let detached = HashMap<UInt64, ValId>()
        for ((id, params) in pkg.wireMetadata.declarationParams) {
            let helpers = pkg.typeArena.ReadFunction(id).defaultHelpers
            var slot = 0u32
            for (i in 0..UInt32(params.size)) {
                // The decoder allocates parameters first. WireDeclaration interleaves helpers.
                if (i != slot) {
                    let tag = UInt32(ARENA_PARAMETER) << 29
                    detached[(UInt64(id) << 32) | UInt64(tag | i)] = tag | slot
                }
                slot++
                if (pkg.typeArena.DeclarationIdAt(helpers, i) != ARENA_INVALID_ID) { slot++ }
            }
            pkg.DetachBody(id)
        }
        ArenaRemapDetachedParameters(pkg, detached)
        return pkg
    }

    public static func BuildPackage(wire: ChirArenaWirePackage): ChirArenaPackage {
        let pkg = ChirArenaPackage.BuildFromWirePackage(wire)
        for (body in wire.functions) {
            let id = body.FunctionId()
            let fn = wire.types.ReadFunction(id)
            if (!fn.defined) { CaptureDeclarationParams(pkg, body) }
            if (fn.defined && ArenaHasAttr((fn.attrBits, fn.attrHigh), Attribute.IMPORTED)) {
                pkg.srcCodeImportedFuncs.add(id)
            }
        }
        for (id in wire.globals) {
            let global = wire.types.ReadGlobal(id)
            if (global.initializer != ARENA_INVALID_ID && ArenaHasAttr((global.attrBits, global.attrHigh), Attribute.IMPORTED)) {
                pkg.srcCodeImportedVars.add(id)
            }
        }
        return pkg
    }

    private static func CaptureDeclarationParams(pkg: ChirArenaPackage, body: ChirFuncArena): Unit {
        let params = ArrayList<WireParameter>()
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            if (ArenaValueTag(value) == ARENA_PARAMETER) {
                params.add(WireParameter(pkg.typeArena, body, value, pkg.wireMetadata))
            }
        }
        pkg.wireMetadata.declarationParams[body.FunctionId()] = params.toArray()
    }

    // Bindings and selected method IDs belong to the loaded package.
    public static func ConvertCommonPrivateTypes(pkg: ChirArenaPackage, methods: HashSet<FuncId>,
        bindings: HashMap<ChirTypeId, ChirTypeId>): Unit {
        if (methods.isEmpty() || bindings.isEmpty()) { return }
        for (id in methods) { ConvertCommonFunctionTypes(pkg, id, bindings) }
        for (id in 0..pkg.FunctionCount()) {
            let body = pkg.GetBody(id) ?? continue
            var changed = false
            for (i in 0..body.ValueCount()) {
                let value = body.ValueIdAt(i)
                if (ArenaValueTag(value) != ARENA_FUNCTION) { continue }
                let slot = body.ReadValue(value)
                if (!methods.contains(slot.meta)) { continue }
                let fn = pkg.typeArena.ReadFunction(slot.meta)
                let (name, _) = body.ValueNames(value)
                if (slot.typeId == fn.signature || (name != ARENA_INVALID_ID && name != fn.name)) { continue }
                if (!changed) { body.Unfreeze() }
                body.UpdateValueType(value, fn.signature)
                changed = true
            }
            if (changed) { body.Freeze() }
        }
    }

    protected static func ConvertCommonFunctionTypes(pkg: ChirArenaPackage, id: FuncId,
        bindings: HashMap<ChirTypeId, ChirTypeId>): Unit {
        if (bindings.isEmpty()) { return }
        let types = pkg.typeArena
        let convert = { ty: ChirTypeId => ArenaOptSubstitute(types, ty, bindings) }
        let convertGenerics = { span: ArenaSpan =>
            types.StoreDeclarationIds(Array<ChirTypeId>(Int64(span.len), { i =>
                let param = types.DeclarationIdAt(span, UInt32(i))
                let mapped = convert(param)
                // A substituted parameter already has the bounds of its replacement.
                if (param == mapped) {
                    let count = types.ReadType(param).auxLen
                    let bounds = Array<ChirTypeId>(Int64(count), { j => convert(types.TypeAuxiliary(param, UInt32(j))) })
                    for (j in 0..count where bounds[Int64(j)] != types.TypeAuxiliary(param, j)) {
                        types.SetTypeAuxiliary(param, bounds)
                        break
                    }
                }
                mapped
            }))
        }
        var row = types.ReadFunction(id)
        row.signature = convert(row.signature)
        row.sourceSignature = convert(row.sourceSignature)
        row.genericParams = convertGenerics(row.genericParams)
        types.SetFunction(id, row)
        if (let Some(stored) <- pkg.wireMetadata.funcs.get(id)) {
            var extra = stored
            extra.originalSig = convert(extra.originalSig)
            extra.originalGenerics = convertGenerics(extra.originalGenerics)
            pkg.wireMetadata.funcs[id] = extra
            for (i in 0..extra.annotations.len) {
                let at = extra.annotations.start + i
                let annotation = pkg.wireMetadata.annotations[at]
                if (annotation.kind == CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE && annotation.present) {
                    pkg.wireMetadata.annotations[at] = ArenaAnnotationSlot(annotation.kind, UInt64(row.sourceSignature))
                }
            }
        }
        let body = pkg.GetBody(id) ?? return ()
        body.Unfreeze()
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            let tag = ArenaValueTag(value)
            if (tag == ARENA_LOCAL || tag == ARENA_PARAMETER || tag == ARENA_LITERAL) {
                body.UpdateValueType(value, convert(body.ReadValue(value).typeId))
            }
        }
        for (block in 0..body.BlockCount()) {
            let span = body.CatchTypes(block)
            if (span.len != 0) {
                body.SetCatchTypes(block, Array<ChirTypeId>(Int64(span.len), { i => convert(body.IdAt(span, UInt32(i))) }))
            }
        }
        for (expr in 0..body.ExprCount() where !body.IsDeleted(expr)) {
            ConvertPayload(body, expr, convert)
        }
        if (!row.defined) { CaptureDeclarationParams(pkg, body) }
        body.Freeze()
    }

    private static func ConvertPayload(body: ChirFuncArena, expr: ExprId, convert: (ChirTypeId) -> ChirTypeId): Unit {
        let span = body.Payload(expr)
        if (span.len == 0) { return }
        let kind = ArenaExprKind(body.ReadExpr(expr).kind)
        let words = Array<UInt64>(Int64(span.len), { i => body.WordAt(span, UInt32(i)) })
        let convertList = { index: Int64 =>
            let list = ArenaSpan.Unpack(words[index])
            words[index] = body.StoreIds(Array<UInt32>(Int64(list.len), { i => convert(body.IdAt(list, UInt32(i))) })).Pack()
        }
        match (ArenaOpcodePayload(kind)) {
            case ArenaPayloadFormat.Type => words[0] = UInt64(convert(UInt32(words[0])))
            case ArenaPayloadFormat.Lambda =>
                words[0] = UInt64(convert(UInt32(words[0])))
                convertList(4)
            case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch =>
                convertList(0)
                words[1] = UInt64(convert(UInt32(words[1])))
            case ArenaPayloadFormat.Intrinsic | ArenaPayloadFormat.Instantiation => convertList(0)
            case _ => return
        }
        body.SetExprPayload(expr, words)
    }
}

private class WireTable <: Table {
    init(data: Array<UInt8>, pos: Int64) { super(data, pos) }
}

// MatchCaseId postdates the generated annotation union verifier. Its scalar
// may be omitted (the schema default is -1).
func VerifyWireMatchCaseId(data: Array<UInt8>, pos: Int64, verifier: VerifierTemplate): Bool {
    let table = PackageFormat_MatchCaseId(data, pos)
    if (!table.VerifyTableStart(verifier)) { return false }
    let vt = table.GetVTable()
    if (ReadScalar(data, vt, 0u16) < 4) { return false }
    let size = Int64(ReadScalar(data, vt + 2, 0u16))
    let field = Int64(table.GetOptionalFieldOffset(CHIRFB_MATCH_CASE_ID_VT_ID))
    return size >= 4 && verifier.Verify(pos, size) &&
        (field == 0 || (field >= 4 && field + 8 <= size && table.VerifyField<Int64>(verifier, CHIRFB_MATCH_CASE_ID_VT_ID, 8))) &&
        verifier.EndTable()
}

private class WireDirectory {
    private let tags: Vector<UInt8>
    private let offsets: Vector<Offset<Any>>
    let count: UInt32

    init(tags: Option<Vector<UInt8>>, offsets: Option<Vector<Offset<Any>>>, maxTag: UInt8, verifier: VerifierTemplate) {
        this.tags = tags ?? throw IllegalArgumentException("missing CR01 union directory")
        this.offsets = offsets ?? throw IllegalArgumentException("missing CR01 union directory")
        count = this.tags.size()
        ArenaRequire(count == this.offsets.size(), "CR01 union directory length mismatch")
        for (i in 0..count) {
            let tag = this.tags.Get(i, 0u8)
            ArenaRequire(tag > 0 && tag <= maxTag, "unknown CR01 union tag")
            ArenaRequire(verifier.VerifyOffset(this.offsets.Data() + Int64(i) * 4) != 0, "invalid CR01 union pointer")
        }
    }

    func Kind(id: UInt32): UInt8 {
        ArenaRequire(id > 0 && id <= count, "CR01 reference outside directory")
        return tags.Get(id - 1, 0u8)
    }

    func Pos(id: UInt32): Int64 {
        ArenaRequire(id > 0 && id <= count, "CR01 reference outside directory")
        return (offsets.Get(id - 1) as Int64).getOrThrow()
    }

    func Expect(id: UInt32, tag: UInt8): Int64 {
        ArenaRequire(Kind(id) == tag, "unexpected CR01 union type")
        return Pos(id)
    }
}

private func WireIds(vector: Option<Vector<UInt32>>): Array<UInt32> {
    if (let Some(v) <- vector) { return Array<UInt32>(Int64(v.size()), { i => v.Get(UInt32(i), 0u32) }) }
    return []
}

private func WireOffsets<T>(vector: Option<Vector<Offset<T>>>): Array<Int64> {
    if (let Some(v) <- vector) { return Array<Int64>(Int64(v.size()), { i => (v.Get(UInt32(i)) as Int64).getOrThrow() }) }
    return []
}

private func WireWords(vector: Option<Vector<UInt64>>): Array<UInt64> {
    if (let Some(v) <- vector) { return Array<UInt64>(Int64(v.size()), { i => v.Get(UInt32(i), 0u64) }) }
    return []
}

private func WireLocation(raw: Option<PackageFormat_DebugLocation>): DebugLocation {
    if (let Some(loc) <- raw) {
        let first = loc.GetBeginPos().getOrThrow()
        let last = loc.GetEndPos().getOrThrow()
        let scope = ArrayList<Int64>()
        if (let Some(v) <- loc.GetScope()) {
            for (i in 0..v.size()) { scope.add(Int64(v.Get(i, 0i32))) }
        }
        return DebugLocation(loc.GetFilePath().getOrThrow().str(), loc.GetFileId(),
            Position(first.GetLine(), first.GetColumn()), Position(last.GetLine(), last.GetColumn()), scopeInfo: scope)
    }
    return INVALID_LOCATION
}

private class CommonArenaDirectory {
    let types = ChirTypeArena()
    let metadata = WireMetadata()
    let functions = HashMap<StrId, FuncId>()
    let globals = HashMap<StrId, GlobalId>()
    let definitions = HashMap<UInt64, DefId>()
    let binders = HashMap<StrId, UInt32>()
}

private class ArenaWireDecoder {
    let data: Array<UInt8>
    let verifier: VerifierTemplate
    let types: ChirTypeArena
    var metadata: WireMetadata
    let common: Option<CommonArenaDirectory>
    private var defIds: Array<DefId> = []
    private let previousDefs = HashSet<UInt32>()
    private let previousValues = HashSet<UInt32>()
    let values: WireDirectory
    let exprs: WireDirectory
    private let defs: WireDirectory
    private let wireTypes: WireDirectory
    private let pkg: PackageFormat_CHIRPackage
    private let typeIds = HashMap<UInt32, ChirTypeId>()
    private let pendingTypes = HashSet<UInt32>()
    private let funcIds = HashMap<UInt32, FuncId>()
    private let globalIds = HashMap<UInt32, GlobalId>()
    let liveBlocks = HashSet<UInt32>()
    let liveExpressions = HashSet<UInt32>()
    private let literals = HashMap<UInt32, ConstId>()
    private let pendingHosts = HashMap<FuncId, UInt32>()
    let parameters = HashMap<UInt32, (FuncId, ValId)>()

    init(data: Array<UInt8>, pkg: PackageFormat_CHIRPackage, options: VerifierOptions,
        common: Option<CommonArenaDirectory>) {
        this.common = common
        types = common.map({ c => c.types }) ?? ChirTypeArena()
        metadata = common.map({ c => c.metadata }) ?? WireMetadata()
        this.pkg = pkg
        this.data = data
        verifier = VerifierTemplate(data, opts: options)
        values = WireDirectory(pkg.GetValues_type(), pkg.GetValues(), CHIRFB_VALUE_ELEM_MAX, verifier)
        exprs = WireDirectory(pkg.GetExprs_type(), pkg.GetExprs(), CHIRFB_EXPRESSION_ELEM_MAX, verifier)
        defs = WireDirectory(pkg.GetDefs_type(), pkg.GetDefs(), CHIRFB_CUSTOM_TYPE_DEF_ELEM_MAX, verifier)
        wireTypes = WireDirectory(pkg.GetTypes_type(), pkg.GetTypes(), CHIRFB_TYPE_ELEM_MAX, verifier)
    }

    func Run(): ChirArenaWirePackage {
        let bodies = ArrayList<ChirFuncArena>()
        let globals = ArrayList<GlobalId>()
        defIds = Array<DefId>(Int64(defs.count), { i => ReserveDefinition(UInt32(i) + 1) })
        for (i in 0..values.count) {
            let id = i + 1
            let kind = values.Kind(id)
            VerifyWireAnnotations(ValueBase(id).GetBase().getOrThrow())
            if (kind == CHIRFB_VALUE_ELEM_FUNCTION) { funcIds[id] = ReserveValue(id, true) }
            if (kind == CHIRFB_VALUE_ELEM_GLOBAL_VAR) {
                globalIds[id] = ReserveValue(id, false)
                globals.add(globalIds[id])
            }
        }
        for (i in 0..wireTypes.count) { T(i + 1) }
        for (i in 0..wireTypes.count) {
            let id = i + 1
            if (wireTypes.Kind(id) == CHIRFB_TYPE_ELEM_GENERIC_TYPE) {
                let raw = PackageFormat_GenericType(data, wireTypes.Pos(id))
                types.SetTypeAuxiliary(T(id), WireIds(raw.GetUpperBounds()).map({ t => T(t) }))
            }
        }
        for (i in 0..defs.count where !previousDefs.contains(i + 1)) { Definition(i + 1) }
        RebuildExtendInterfaces()
        for (i in 0..values.count) {
            let id = i + 1
            if (previousValues.contains(id)) { continue }
            if (funcIds.contains(id)) { FunctionDecl(id) }
            if (globalIds.contains(id)) { Global(id) }
        }
        for (i in 0..values.count) {
            let id = i + 1
            if (!funcIds.contains(id)) { continue }
            if (previousValues.contains(id)) {
                // Validate duplicate bodies and their references without replacing
                // the first definition or its per-parameter/debug metadata.
                let retained = metadata
                metadata = WireMetadata()
                WireBodyDecoder(this, id).Run()
                metadata = retained
            } else {
                bodies.add(WireBodyDecoder(this, id).Run())
            }
        }
        for (i in 0..values.count) {
            let id = i + 1
            let kind = values.Kind(id)
            if (kind == CHIRFB_VALUE_ELEM_PARAMETER) {
                ArenaRequire(parameters.contains(id), "unowned CR01 parameter")
            } else if (kind == CHIRFB_VALUE_ELEM_BLOCK) {
                ArenaRequire(liveBlocks.contains(id), "unowned CR01 block")
            }
        }
        for ((helper, wire) in pendingHosts) {
            let (fn, param) = parameters.get(wire) ?? throw IllegalArgumentException("unknown CR01 default host parameter")
            var extra = metadata.funcs[helper]
            extra.hostFunc = fn
            extra.hostParam = param
            metadata.funcs[helper] = extra
        }
        ArenaRequire(liveExpressions.size == Int64(exprs.count), "unowned CR01 expression")
        let path = if (let Some(p) <- pkg.GetPointer(CHIRFB_CHIR_PACKAGE_VT_PATH)) { FlatBufferString(data, p).str() } else { "" }
        let moduleAsm = pkg.GetModuleAsm()
        if (moduleAsm.isSome()) { metadata.hasModuleAsm = true }
        let moduleAsmSymbols = pkg.GetModuleAsmSymbols()
        if (moduleAsmSymbols.isSome()) { metadata.hasModuleAsmSymbols = true }
        let result = ChirArenaWirePackage(pkg.GetName().getOrThrow().str(), types, bodies.toArray(), globals: globals.toArray(),
            moduleAsm: WireOffsets(moduleAsm).map({ p => FlatBufferString(data, p).str() }),
            moduleAsmSymbols: WireOffsets(moduleAsmSymbols).map({ p => FlatBufferString(data, p).str() }),
            definitions: defIds, initFunc: F(pkg.GetPackageInitFunc()), literalInit: F(pkg.GetPackageLiteralInitFunc()),
            access: pkg.GetPkgAccessLevel(), phase: pkg.GetPhase(), path: path)
        result.metadata = metadata
        return result
    }

    private func ReserveDefinition(id: UInt32): DefId {
        if (let Some(c) <- common) {
            let base = PackageFormat_CustomTypeDef(data, Parent(defs.Pos(id)))
            let key = (UInt64(defs.Kind(id)) << 32) | UInt64(S(base.GetIdentifier()))
            if (let Some(existing) <- c.definitions.get(key)) {
                previousDefs.add(id)
                var row = types.ReadDefinition(existing)
                row.attrBits = row.attrBits | ArenaAttr(Attribute.PREVIOUSLY_DESERIALIZED)
                types.SetDefinition(existing, row)
                return existing
            }
            let slot = types.ReserveDefinition(DefSlot())
            c.definitions[key] = slot
            return slot
        }
        return types.ReserveDefinition(DefSlot())
    }

    private func ReserveValue(id: UInt32, function: Bool): UInt32 {
        let allocate = { => if (function) { types.AddFunction(FuncSlot()) } else { types.AddGlobal(GlobalSlot()) } }
        let c = common ?? return allocate()
        let name = S(ValueBase(id).GetIdentifier())
        let index = if (function) { c.functions } else { c.globals }
        if (let Some(existing) <- index.get(name)) {
            previousValues.add(id)
            if (function) {
                var row = types.ReadFunction(existing)
                row.attrBits = row.attrBits | ArenaAttr(Attribute.PREVIOUSLY_DESERIALIZED)
                types.SetFunction(existing, row)
            } else {
                var row = types.ReadGlobal(existing)
                row.attrBits = row.attrBits | ArenaAttr(Attribute.PREVIOUSLY_DESERIALIZED)
                types.SetGlobal(existing, row)
            }
            return existing
        }
        let slot = allocate()
        index[name] = slot
        return slot
    }

    private func LoadedAttributes(bits: UInt64): UInt64 {
        if (common.isSome()) { bits | ArenaAttr(Attribute.DESERIALIZED) } else { bits }
    }

    func S(raw: Option<FlatBufferString>): StrId {
        return if (let Some(s) <- raw) { types.strings.Intern(s.str()) } else { ARENA_INVALID_ID }
    }
    func F(id: UInt32): FuncId {
        if (id == 0) { ARENA_INVALID_ID }
        else { funcIds.get(id) ?? throw IllegalArgumentException("invalid CR01 function ID") }
    }
    func G(id: UInt32): GlobalId {
        if (id == 0) { ARENA_INVALID_ID }
        else { globalIds.get(id) ?? throw IllegalArgumentException("invalid CR01 global ID") }
    }
    func D(id: UInt32): DefId {
        ArenaRequire(id <= defs.count, "invalid CR01 definition ID")
        return if (id == 0) { ARENA_INVALID_ID } else { defIds[Int64(id - 1)] }
    }
    func Parent(pos: Int64): Int64 { WireTable(data, pos).GetPointer(4).getOrThrow() }
    func OptionalType(id: UInt32): ChirTypeId {
        return if (id == 0) { ARENA_INVALID_ID } else { T(id) }
    }
    func T(id: UInt32): ChirTypeId {
        ArenaRequire(id > 0 && id <= wireTypes.count, "invalid CR01 type reference")
        if (let Some(t) <- typeIds.get(id)) { return t }
        ArenaRequire(!pendingTypes.contains(id), "cyclic CR01 structural type")
        pendingTypes.add(id)
        let pos = wireTypes.Pos(id)
        let tag = wireTypes.Kind(id)
        let base = PackageFormat_Type(data, if (tag == CHIRFB_TYPE_ELEM_TYPE) { pos } else { Parent(pos) })
        var row = TypeSlot()
        row.kind = base.GetKind()
        row.modal = UInt8(base.GetModal().HashIndex())
        let kind = ArenaWireTypeKind(row.kind)
        let expected = match (kind) {
            case TypeKind.TYPE_STRUCT | TypeKind.TYPE_CLASS | TypeKind.TYPE_ENUM => CHIRFB_TYPE_ELEM_CUSTOM_TYPE
            case TypeKind.TYPE_GENERIC => CHIRFB_TYPE_ELEM_GENERIC_TYPE
            case TypeKind.TYPE_FUNC => CHIRFB_TYPE_ELEM_FUNC_TYPE
            case TypeKind.TYPE_RAWARRAY => CHIRFB_TYPE_ELEM_RAW_ARRAY_TYPE
            case TypeKind.TYPE_VARRAY => CHIRFB_TYPE_ELEM_V_ARRAY_TYPE
            case TypeKind.TYPE_INVALID => throw IllegalArgumentException("invalid CR01 type kind")
            case _ => CHIRFB_TYPE_ELEM_TYPE
        }
        ArenaRequire(tag == expected, "CR01 type kind and union tag disagree")
        if (tag == CHIRFB_TYPE_ELEM_CUSTOM_TYPE) {
            let def = PackageFormat_CustomType(data, pos).GetCustomTypeDef()
            let defTag = match (kind) {
                case TypeKind.TYPE_STRUCT => CHIRFB_CUSTOM_TYPE_DEF_ELEM_STRUCT_DEF
                case TypeKind.TYPE_ENUM => CHIRFB_CUSTOM_TYPE_DEF_ELEM_ENUM_DEF
                case _ => CHIRFB_CUSTOM_TYPE_DEF_ELEM_CLASS_DEF
            }
            ArenaRequire(defs.Kind(def) == defTag, "CR01 nominal type and definition disagree")
            row.defId = D(def)
        } else if (tag == CHIRFB_TYPE_ELEM_GENERIC_TYPE) {
            let g = PackageFormat_GenericType(data, pos)
            row.nameId = S(g.GetIdentifier())
            if (let Some(c) <- common) {
                row.binderId = c.binders.get(row.nameId) ?? types.ReserveBinder()
                c.binders[row.nameId] = row.binderId
            } else { row.binderId = types.ReserveBinder() }
            row.auxBits = UInt64(S(g.GetSrcCodeIdentifier()))
        } else if (tag == CHIRFB_TYPE_ELEM_FUNC_TYPE) {
            let fn = PackageFormat_FuncType(data, pos)
            row.flags = (if (fn.GetHasVarArg()) { 1u16 } else { 0u16 }) | (if (fn.GetIsCFuncType()) { 2u16 } else { 0u16 })
        } else if (tag == CHIRFB_TYPE_ELEM_RAW_ARRAY_TYPE) {
            row.auxBits = UInt64(PackageFormat_RawArrayType(data, pos).GetDims())
        } else if (tag == CHIRFB_TYPE_ELEM_V_ARRAY_TYPE) {
            row.auxBits = UInt64(PackageFormat_VArrayType(data, pos).GetSize())
        } else { ArenaRequire(tag == CHIRFB_TYPE_ELEM_TYPE, "invalid CR01 type tag") }
        let args = WireIds(base.GetArgTys())
        let valid = match (kind) {
            case TypeKind.TYPE_FUNC => args.size > 0
            case TypeKind.TYPE_REFTYPE | TypeKind.TYPE_BOXTYPE | TypeKind.TYPE_CPOINTER |
                TypeKind.TYPE_RAWARRAY | TypeKind.TYPE_VARRAY => args.size == 1
            case TypeKind.TYPE_TUPLE | TypeKind.TYPE_STRUCT | TypeKind.TYPE_CLASS | TypeKind.TYPE_ENUM => true
            case _ => args.isEmpty()
        }
        ArenaRequire(valid, "invalid CR01 type argument count")
        let t = types.InternType(row, args.map({ arg => T(arg) }))
        typeIds[id] = t
        pendingTypes.remove(id)
        return t
    }

    func ValueBase(id: UInt32): PackageFormat_Value {
        let tag = values.Kind(id)
        let base = Parent(values.Pos(id))
        let nested = tag <= CHIRFB_VALUE_ELEM_NULL_LITERAL || tag == CHIRFB_VALUE_ELEM_FUNCTION || tag == CHIRFB_VALUE_ELEM_GLOBAL_VAR
        return PackageFormat_Value(data, if (nested) { Parent(base) } else { base })
    }

    func Constant(id: UInt32): ConstId {
        if (let Some(existing) <- literals.get(id)) { return existing }
        let pos = values.Pos(id)
        var row = ConstSlot()
        row.typeId = T(ValueBase(id).GetType())
        let (kind, bits): (UInt8, UInt64) = match (values.Kind(id)) {
            case 1 => (1u8, if (PackageFormat_BoolLiteral(data, pos).GetVal()) { 1u64 } else { 0u64 })
            case 2 => (4u8, UInt64(PackageFormat_RuneLiteral(data, pos).GetVal()))
            case 3 => (5u8, UInt64(S(PackageFormat_StringLiteral(data, pos).GetVal())))
            case 4 => (2u8, PackageFormat_IntLiteral(data, pos).GetVal())
            case 5 => (3u8, PackageFormat_FloatLiteral(data, pos).GetVal().toBits())
            case 6 => (6u8, 0u64)
            case 7 => (0u8, 0u64)
            case _ => throw IllegalArgumentException("expected CR01 literal")
        }
        row.kind = kind
        row.bits = bits
        let c = types.InternConstant(row)
        literals[id] = c
        return c
    }

    func VerifyWireAnnotations(raw: PackageFormat_Base): Unit {
        let offsets = raw.GetAnnos() ?? return
        let tags = raw.GetAnnos_type()
        for (i in 0..offsets.size()) {
            let k = tags.getOrThrow().Get(i, 0u8)
            ArenaRequire(k > 0 && k <= CHIRFB_ANNOTATION_MAX, "unknown CR01 annotation")
            let at = offsets.Data() + Int64(i) * 4
            let delta = verifier.VerifyOffset(at)
            ArenaRequire(delta != 0, "invalid CR01 annotation pointer")
            if (k == CHIRFB_ANNOTATION_MATCH_CASE_ID) {
                ArenaRequire(VerifyWireMatchCaseId(data, at + delta, verifier), "invalid CR01 MatchCaseId")
            }
        }
    }

    func Annotations(raw: PackageFormat_Base, encode: (DebugLocation) -> UInt64): Array<ArenaAnnotationSlot> {
        let offsets = raw.GetAnnos() ?? return []
        let tags = raw.GetAnnos_type()
        return Array<ArenaAnnotationSlot>(Int64(offsets.size()), { i =>
            let k = tags.getOrThrow().Get(UInt32(i), 0u8)
            let p = (offsets.Get(UInt32(i)) as Int64).getOrThrow()
            let t = WireTable(data, p)
            let flag = { value: Bool => if (value) { 1u64 } else { 0u64 } }
            var present = true
            let bits: UInt64 = match (k) {
                case 3 => encode(WireLocation(Some(PackageFormat_DebugLocation(data, p))))
                case 1 | 2 => flag(t.GetField(4, true))
                case 9 | 4 |
                    5 | 6 => flag(t.GetField(4, false))
                case 7 => UInt64(t.GetField(4, 0i16))
                case 8 => UInt64(t.GetField(4, 0u8))
                case 10 | 11 | 14 =>
                    let val = t.GetField(4, -1i64)
                    present = val != -1
                    if (present) { UInt64(val & Int64.Max) | (if (val < 0) { 1u64 << 63 } else { 0u64 }) } else { 0u64 }
                case 12 | 13 =>
                    let v = t.GetField(4, 0u32)
                    present = v != 0
                    UInt64(if (k == CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD) { F(v) } else { OptionalType(v) })
                case _ => throw IllegalArgumentException("unknown CR01 annotation")
            }
            ArenaAnnotationSlot(k, bits, present: present)
        })
    }

    func Extra(anno: Option<PackageFormat_AnnoInfo>): WireDeclExtra {
        var extra = WireDeclExtra()
        if ((let Some(info) <- anno) && info.GetMangledName().isSome()) {
            extra.factory = S(info.GetMangledName())
            extra.instances = metadata.instances.Append(WireOffsets(info.GetAnnoInstances()).map({ p =>
                let raw = PackageFormat_CustomAnnoInstance(data, p)
                var row = WireAnnoInstance()
                row.name = S(raw.GetAnnoClassName())
                row.args = Strings(raw.GetArgValues())
                row.loc = types.EncodeFunctionLocation(WireLocation(raw.GetLoc()))
                row
            }))
        }
        return extra
    }

    private func Strings(v: Option<Vector<Offset<FlatBufferString>>>): ArenaSpan {
        types.StoreDeclarationIds(WireOffsets(v).map({ p => types.strings.Intern(FlatBufferString(data, p).str()) }))
    }

    private func DeclExtra(base: PackageFormat_Base, anno: Option<PackageFormat_AnnoInfo>): WireDeclExtra {
        var extra = Extra(anno)
        extra.loc = types.EncodeFunctionLocation(WireLocation(base.GetLoc()))
        extra.annotations = metadata.annotations.Append(Annotations(base, { l => types.EncodeFunctionLocation(l) }))
        return extra
    }

    private func FunctionDecl(id: UInt32): Unit {
        let fn = PackageFormat_Function(data, values.Pos(id))
        let base = fn.GetBase().getOrThrow()
        let val = base.GetBase().getOrThrow()
        var row = FuncSlot()
        row.linkage = UInt8(LinkageToInt(Linkage.EXTERNAL))
        row.name = S(val.GetIdentifier())
        row.signature = T(val.GetType())
        row.sourceName = S(base.GetSrcCodeIdentifier())
        row.linkageName = S(base.GetRawMangledName())
        row.packageName = S(base.GetPackageName())
        row.owner = D(base.GetField(CHIRFB_GLOBAL_VALUE_VT_DECLAREDPARENT, 0u32))
        let attrs = val.GetBase().getOrThrow()
        row.attrBits = LoadedAttributes(attrs.GetAttributes())
        row.attrHigh = attrs.GetAttributesHigh()
        row.defined = fn.GetBody() != 0
        row.kind = fn.GetFuncKind()
        row.isCFFIWrapper = fn.GetIsCFFIWrapper()
        let wireCffiKind = fn.GetCFFIWrapperKind()
        if (wireCffiKind != CFFI_WRAPPER_NONE) {
            row.cffiWrapperKind = wireCffiKind
        } else if (row.isCFFIWrapper) {
            row.cffiWrapperKind = CFFI_WRAPPER_PUBLIC_STUB
        }
        row.isAnnoInit = fn.GetIsAnnoInit()
        let isCtorKind = row.kind == UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) ||
            row.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_CLASS_CONSTRUCTOR)) ||
            row.kind == UInt8(FuncKindIndex(FuncKind.STRUCT_CONSTRUCTOR)) ||
            row.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_STRUCT_CONSTRUCTOR))
        row.isStaticInit = fn.GetIsStaticInit() ||
            (isCtorKind && row.sourceName != ARENA_INVALID_ID && types.ReadString(row.sourceName) == "static.init")
        row.isClosureConversionFunc = fn.GetIsClosureConversionFunc()
        row.closureAdapterKind = fn.GetClosureAdapterKind()
        row.propLoc = types.EncodeFunctionLocation(WireLocation(fn.GetPropLoc()))
        row.genericDecl = F(fn.GetGenericDecl())
        row.genericParams = types.StoreDeclarationIds(WireIds(fn.GetGenericTypeParams()).map({ t => T(t) }))
        row.defaultHelpers = types.StoreDeclarationIds(WireIds(fn.GetParams()).map({ p =>
            let helper = PackageFormat_Parameter(data, values.Expect(p, CHIRFB_VALUE_ELEM_PARAMETER)).GetParamDftValFunc()
            if (funcIds.contains(helper)) { F(helper) } else { ARENA_INVALID_ID }
        }))
        var extra = DeclExtra(attrs, base.GetAnnoInfo())
        extra.features = Strings(base.GetFeatures())
        extra.localCounter = fn.GetLocalId()
        extra.blockCounter = fn.GetBlockId()
        extra.groupCounter = fn.GetBlockGroupId()
        if (let Some(sig) <- fn.GetOriginalLambdaInfo()) {
            extra.originalSig = T(sig.GetFuncType())
            extra.originalName = S(sig.GetFuncName())
            extra.originalGenerics = types.StoreDeclarationIds(WireIds(sig.GetGenericTypeParams()).map({ t => T(t) }))
        }
        if (fn.GetParamDftValHostParam() != 0) {
            pendingHosts[F(id)] = fn.GetParamDftValHostParam()
        }
        for (j in 0..extra.annotations.len) {
            let a = metadata.annotations[ArenaSpanIndex(extra.annotations, j, metadata.annotations.size)]
            if (a.kind == CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE && a.present) { row.sourceSignature = UInt32(a.bits) }
            if (a.kind == CHIRFB_ANNOTATION_LINK_TYPE_INFO) { row.linkage = UInt8(a.bits) }
        }
        if (fn.GetIsFastNative()) { row.attrHigh |= arenaFastNativeHighBit }
        metadata.funcs[F(id)] = extra
        types.SetFunction(F(id), row)
    }

    private func Global(id: UInt32): Unit {
        let raw = PackageFormat_GlobalVar(data, values.Pos(id))
        let base = raw.GetBase().getOrThrow()
        let v = base.GetBase().getOrThrow()
        var row = GlobalSlot()
        row.linkage = UInt8(LinkageToInt(Linkage.EXTERNAL))
        row.name = S(v.GetIdentifier())
        row.typeId = T(v.GetType())
        row.sourceName = S(base.GetSrcCodeIdentifier())
        row.linkageName = S(base.GetRawMangledName())
        row.packageName = S(base.GetPackageName())
        row.owner = D(base.GetField(CHIRFB_GLOBAL_VALUE_VT_DECLAREDPARENT, 0u32))
        let attrs = v.GetBase().getOrThrow()
        row.attrBits = LoadedAttributes(attrs.GetAttributes())
        row.attrHigh = attrs.GetAttributesHigh()
        let initId = raw.GetInitializer()
        if (initId != 0) {
            let fn = funcIds.contains(initId)
            row.initializerKind = if (fn) { 2u8 } else { 1u8 }
            row.initializer = if (fn) { F(initId) } else { Constant(initId) }
        }
        var extra = DeclExtra(attrs, base.GetAnnoInfo())
        extra.features = Strings(base.GetFeatures())
        for (j in 0..extra.annotations.len) {
            let a = metadata.annotations[ArenaSpanIndex(extra.annotations, j, metadata.annotations.size)]
            if (a.kind == CHIRFB_ANNOTATION_LINK_TYPE_INFO) { row.linkage = UInt8(a.bits) }
        }
        metadata.globals[G(id)] = extra
        types.SetGlobal(G(id), row)
    }

    private func Definition(id: UInt32): Unit {
        let pos = defs.Pos(id)
        let base = PackageFormat_CustomTypeDef(data, Parent(pos))
        let attrs = base.GetBase().getOrThrow()
        VerifyWireAnnotations(attrs)
        var extra = DeclExtra(attrs, base.GetAnnoInfo())
        var row = DefSlot()
        row.kind = base.GetField(CHIRFB_CUSTOM_TYPE_DEF_VT_KIND, 0u8)
        ArenaRequire(row.kind < 4 && [2u8, 1u8, 3u8, 4u8][Int64(row.kind)] == defs.Kind(id),
            "CR01 definition kind and union tag disagree")
        row.name = S(base.GetIdentifier())
        row.sourceName = S(base.GetSrcCodeIdentifier())
        row.packageName = S(base.GetPackageName())
        row.typeId = OptionalType(base.GetType())
        row.attrBits = LoadedAttributes(attrs.GetAttributes())
        row.attrHigh = attrs.GetAttributesHigh()
        row.genericDecl = D(base.GetGenericDecl())
        row.methods = types.StoreDeclarationIds(WireIds(base.GetMethods()).map({ f => F(f) }))
        row.staticMembers = types.StoreDeclarationIds(WireIds(base.GetStaticMemberVars()).map({ g => G(g) }))
        row.initializer = F(base.GetInstanceVarInitFunc())
        row.members = types.StoreDeclarationIds(WireOffsets(base.GetInstanceMemberVars()).map({ p =>
            let raw = PackageFormat_MemberVarInfo(data, p)
            var member = ArenaMemberSlot()
            member.name = S(raw.GetName())
            member.linkageName = S(raw.GetRawMangledName())
            member.typeId = T(raw.GetType())
            member.attrBits = LoadedAttributes(raw.GetAttributes())
            member.attrHigh = raw.GetAttributesHigh()
            member.initializer = F(raw.GetInitializerFunc())
            member.owner = D(raw.GetOuterDef())
            var m = Extra(raw.GetAnnoInfo())
            m.loc = types.EncodeFunctionLocation(WireLocation(raw.GetLoc()))
            let memberId = types.AddMember(member)
            metadata.members[memberId] = m
            memberId
        }))
        row.vtables = types.StoreDeclarationIds(WireOffsets(base.GetVtable()).map({ p =>
            let raw = PackageFormat_VTableInType(data, p)
            var vt = ArenaVTableSlot()
            vt.parent = T(raw.GetSrcParentType())
            vt.methods = types.StoreDeclarationIds(WireOffsets(raw.GetVirtualMethods()).map({ m =>
                let method = PackageFormat_VirtualMethodInfo(data, m)
                var entry = ArenaVirtualMethodSlot()
                entry.name = S(method.GetFuncName())
                entry.signature = T(method.GetSigType())
                entry.originalType = T(method.GetOriginalType())
                entry.parent = T(method.GetParentType())
                entry.returnType = T(method.GetReturnType())
                entry.implementation = F(method.GetInstance())
                entry.attrBits = method.GetAttributes()
                entry.attrHigh = method.GetAttributesHigh()
                entry.genericParams = types.StoreDeclarationIds(WireIds(method.GetMethodGenericTypeParams()).map({ t => T(t) }))
                types.AddVirtualMethod(entry)
            }))
            types.AddVTable(vt)
        }))
        let parents = ArrayList<ChirTypeId>()
        match (defs.Kind(id)) {
            case 1 =>
                let raw = PackageFormat_EnumDef(data, pos)
                row.isExhaustive = !raw.GetNonExhaustive()
                row.constructors = types.StoreDeclarationIds(WireOffsets(raw.GetCtors()).map({ p =>
                    let ctor = PackageFormat_EnumCtorInfo(data, p)
                    var info = ArenaEnumConstructorSlot()
                    info.name = S(ctor.GetSrcCodeName())
                    info.mangledName = S(ctor.GetMangledName())
                    let signature = OptionalType(ctor.GetFuncType())
                    info.signature = signature
                    if (signature != ARENA_INVALID_ID) {
                        let sig = types.ReadType(signature)
                        ArenaRequire(ArenaWireTypeKind(sig.kind) == TypeKind.TYPE_FUNC, "invalid CR01 enum constructor signature")
                        info.payloadTypes = types.StoreDeclarationIds(Array<ChirTypeId>(Int64(sig.argLen) - 1,
                            { i => types.TypeArgument(signature, UInt32(i)) }))
                    }
                    let anno = if (let Some(ap) <- ctor.GetPointer(CHIRFB_ENUM_CTOR_INFO_VT_ANNOINFO)) {
                        Extra(Some(PackageFormat_AnnoInfo(data, ap)))
                    } else { WireDeclExtra() }
                    info.annoFactoryName = anno.factory
                    let ctorId = types.AddEnumConstructor(info)
                    metadata.ctors[ctorId] = anno
                    ctorId
                }))
            case 2 =>
                let raw = PackageFormat_StructDef(data, pos)
                row.isCStruct = raw.GetIsCStruct()
                row.isPacked = raw.GetIsPacked()
                row.alignment = raw.GetAlignment()
                row.hasAlignment = row.alignment > 0
            case 3 =>
                let cls = PackageFormat_ClassDef(data, pos)
                row.isInterface = !cls.GetIsClass()
                extra.annotationFlag = cls.GetField(CHIRFB_CLASS_DEF_VT_ISANNOTATION, false)
                if (let Some(targets) <- cls.GetAnnotationTargets()) {
                    extra.annotationTargets = Some(types.StoreDeclarationIds(WireIds(targets).map({ v => G(v) })))
                }
                let sup = cls.GetSuperClass()
                row.superClass = OptionalType(sup)
                if (sup != 0) {
                    let parent = types.ReadType(row.superClass)
                    ArenaRequire(ArenaWireTypeKind(parent.kind) == TypeKind.TYPE_CLASS, "invalid CR01 superclass type")
                    // T validated the class definition ID. Its arena row may still be pending.
                    ArenaRequire(PackageFormat_ClassDef(data, defs.Pos(PackageFormat_CustomType(data, wireTypes.Pos(sup)).GetCustomTypeDef())).GetIsClass(),
                        "CR01 superclass is an interface")
                    parents.add(row.superClass)
                }
            case 4 =>
                let ext = PackageFormat_ExtendDef(data, pos)
                row.extendedType = T(ext.GetExtendedType())
                row.genericParams = types.StoreDeclarationIds(WireIds(ext.GetGenericParams()).map({ t => T(t) }))
            case _ => throw IllegalArgumentException("unrepresentable arena definition")
        }
        if (defs.Kind(id) != CHIRFB_CUSTOM_TYPE_DEF_ELEM_EXTEND_DEF && row.typeId != ARENA_INVALID_ID &&
            ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.GENERIC)) {
            let typeId = row.typeId
            let nominal = types.ReadType(typeId)
            ArenaRequire(nominal.defId == D(id), "invalid CR01 generic nominal definition type")
            row.genericParams = types.StoreDeclarationIds(Array<ChirTypeId>(Int64(nominal.argLen), { i =>
                let arg = types.TypeArgument(typeId, UInt32(i))
                ArenaRequire(ArenaWireTypeKind(types.ReadType(arg).kind) == TypeKind.TYPE_GENERIC,
                    "invalid CR01 nominal generic parameter")
                arg
            }))
        }
        for (t in WireIds(base.GetImplementedInterfaces())) { parents.add(T(t)) }
        row.parents = types.StoreDeclarationIds(parents.toArray())
        metadata.defs[D(id)] = extra
        types.SetDefinition(D(id), row)
    }

    private func RebuildExtendInterfaces(): Unit {
        for (id in 0u32..types.DefinitionCount()) {
            var row = types.ReadDefinition(id)
            if (row.extendedType != ARENA_INVALID_ID) { continue }
            let extensions = types.ExtendsOf(id)
            if (extensions.isEmpty() && row.extendInterfaces.len < 2) { continue }
            let interfaces = ArrayList<ChirTypeId>()
            let seen = HashSet<ChirTypeId>()
            let merge = { span: ArenaSpan =>
                for (i in 0u32..span.len) {
                    let ty = types.DeclarationIdAt(span, i)
                    if (seen.add(ty)) { interfaces.add(ty) }
                }
            }
            merge(row.extendInterfaces)
            for (ext in extensions) { merge(types.ReadDefinition(ext).parents) }
            row.extendInterfaces = types.StoreDeclarationIds(interfaces.toArray())
            types.SetDefinition(id, row)
        }
    }

    func ExprBase(id: UInt32): PackageFormat_Expression {
        let pos = exprs.Pos(id)
        let tag = exprs.Kind(id)
        let base = if (tag == CHIRFB_EXPRESSION_ELEM_EXPRESSION) { pos }
            else if (tag == CHIRFB_EXPRESSION_ELEM_APPLY_BASE || tag == CHIRFB_EXPRESSION_ELEM_INVOKE_BASE ||
                tag == CHIRFB_EXPRESSION_ELEM_INTRINSIC_BASE) { Parent(Parent(pos)) } else { Parent(pos) }
        return PackageFormat_Expression(data, base)
    }
}

private class WireBodyDecoder {
    private let dec: ArenaWireDecoder
    private let owner: UInt32
    private let body: ChirFuncArena
    private let values = HashMap<UInt32, ValId>()
    private let exprs = HashMap<UInt32, ExprId>()
    private let blocks = ArrayList<(UInt32, BlockId)>()
    private let order = ArrayList<(BlockId, UInt32)>()
    private let groupOrder = ArrayList<(UInt32, UInt32)>()
    private let defaults = ArrayList<(ValId, UInt32)>()

    init(dec: ArenaWireDecoder, owner: UInt32) {
        this.dec = dec
        this.owner = owner
        body = ChirFuncArena(dec.types, functionId: dec.F(owner))
    }

    func Run(): ChirFuncArena {
        let raw = PackageFormat_Function(dec.data, dec.values.Pos(owner))
        let root = raw.GetBody()
        if (root != 0) {
            groupOrder.add((root, 0))
            var i = 0
            while (i < groupOrder.size) {
                let (wire, parent) = groupOrder[i]
                ReserveGroup(wire, parent)
                i++
            }
            let g = body.ReadValue(values[root]).meta
            body.SetRootGroup(g)
            body.SetGroupParameters(g, Parameters(raw.GetParams(), 0), returnValue: V(raw.GetRetVal()))
        } else { Parameters(raw.GetParams(), 0) }
        for ((block, wire) in order) { DecodeExpr(block, wire) }
        for ((v, helper) in defaults) { body.SetParameterDefaultValue(v, V(helper)) }
        for ((wire, id) in blocks) { CheckPredecessors(wire, id) }
        body.Freeze()
        return body
    }

    private func ReserveGroup(wire: UInt32, parent: UInt32): Unit {
        ArenaRequire(!values.contains(wire), "cycle or shared CR01 block group")
        let raw = PackageFormat_BlockGroup(dec.data, dec.values.Expect(wire, CHIRFB_VALUE_ELEM_BLOCK_GROUP))
        ArenaRequire(raw.GetOwnedExpression() == parent && raw.GetOwnedFunc() == (if (parent == 0) { owner } else { 0u32 }), "CR01 group owner mismatch")
        let g = body.CreateGroup()
        Register(wire, body.ReadGroup(g).value, ARENA_INVALID_ID)
        for (b in WireIds(raw.GetBlocks())) {
            let block = PackageFormat_Block(dec.data, dec.values.Expect(b, CHIRFB_VALUE_ELEM_BLOCK))
            ArenaRequire(block.GetParentGroup() == wire && !values.contains(b), "CR01 block owner mismatch")
            let id = body.CreateBlock(g)
            ArenaRequire(dec.liveBlocks.add(b), "shared CR01 block")
            Register(b, body.ReadBlock(id).value, ARENA_INVALID_ID)
            blocks.add((b, id))
            if (block.GetIsLandingPadBlock()) {
                body.SetCatchTypes(id, WireIds(block.GetExceptionCatchList()).map({ t => dec.T(t) }))
            }
            for (e in WireIds(block.GetExprs())) {
                let base = dec.ExprBase(e)
                ArenaRequire(base.GetOwner() == b && dec.liveExpressions.add(e), "CR01 expression owner mismatch")
                exprs[e] = UInt32(order.size)
                order.add((id, e))
                for (child in Groups(base)) { groupOrder.add((child, e)) }
            }
        }
        if (raw.GetEntryBlock() != 0) {
            let entryVal = values.get(raw.GetEntryBlock()) ?? throw IllegalArgumentException("invalid CR01 entry block ID")
            ArenaRequire(ArenaValueTag(entryVal) == ARENA_BLOCK, "CR01 entry block is not a block")
            let entryBlock = body.ReadValue(entryVal).meta
            ArenaRequire(body.ReadBlock(entryBlock).group == g, "CR01 entry block outside group")
            body.SetGroupEntry(g, entryBlock)
        }
    }

    private func CheckPredecessors(wire: UInt32, id: BlockId): Unit {
        let raw = PackageFormat_Block(dec.data, dec.values.Pos(wire))
        let preds = WireIds(raw.GetPredecessors())
        let row = body.ReadBlock(id)
        ArenaRequire(preds.size == Int64(row.predLen), "CR01 predecessor count mismatch")
        let expected = HashSet<BlockId>()
        for (i in 0..row.predLen) { expected.add(body.Predecessor(id, i)) }
        var reordered = false
        let ordered = preds.map({ p =>
            ArenaRequire(dec.values.Kind(p) == CHIRFB_VALUE_ELEM_BLOCK, "invalid CR01 predecessor")
            let value = values.get(p) ?? throw IllegalArgumentException("CR01 predecessor outside function")
            let pred = body.ReadValue(value).meta
            ArenaRequire(body.ReadBlock(pred).group == row.group && expected.remove(pred), "CR01 predecessor mismatch")
            pred
        })
        for (i in 0..row.predLen) {
            if (ordered[Int64(i)] != body.Predecessor(id, i)) { reordered = true; break }
        }
        if (reordered) { dec.metadata.predecessorOrder[(UInt64(body.FunctionId()) << 32) | UInt64(id)] = ordered }
    }

    private func Groups(raw: PackageFormat_Expression): Array<UInt32> {
        if (let Some(p) <- raw.GetPointer(CHIRFB_EXPRESSION_VT_BLOCKGROUPS)) {
            return WireIds(Some(Vector<UInt32>(dec.data, p)))
        }
        return []
    }

    private func Parameters(raw: Option<Vector<UInt32>>, lambda: UInt32): Array<ValId> {
        let ids = WireIds(raw)
        return Array<ValId>(ids.size, { i =>
            let p = ids[i]
            let param = PackageFormat_Parameter(dec.data, dec.values.Expect(p, CHIRFB_VALUE_ELEM_PARAMETER))
            let function = if (lambda == 0) { owner } else { 0u32 }
            ArenaRequire(param.GetOwnedFunc() == function && param.GetOwnedLambda() == lambda, "CR01 parameter owner mismatch")
            let v = body.CreateValue(ARENA_PARAMETER, dec.T(dec.ValueBase(p).GetType()), meta: UInt32(i))
            Register(p, v, dec.S(param.GetSrcCodeIdentifier()))
            ArenaRequire(!dec.parameters.contains(p), "shared CR01 parameter")
            dec.parameters[p] = (body.FunctionId(), v)
            if (let Some(anno) <- param.GetAnnoInfo()) {
                dec.metadata.params[(UInt64(body.FunctionId()) << 32) | UInt64(v)] = dec.Extra(Some(anno))
            }
            if (param.GetParamDftValFunc() != 0) { defaults.add((v, param.GetParamDftValFunc())) }
            v
        })
    }

    private func Register(wire: UInt32, id: ValId, source: StrId): Unit {
        let v = dec.ValueBase(wire)
        let base = v.GetBase().getOrThrow()
        values[wire] = id
        body.SetValueMetadata(id, dec.OptionalType(v.GetType()), base.GetAttributes(), base.GetAttributesHigh(), name: dec.S(v.GetIdentifier()),
            sourceName: source, loc: body.EncodeLocation(WireLocation(base.GetLoc())))
        let annos = dec.Annotations(base, { l => body.EncodeLocation(l) })
        if (annos.size > 0) { body.SetValueAnnotations(id, annos) }
    }

    private func V(wire: UInt32): ValId {
        if (wire == 0) { return ARENA_INVALID_ID }
        if (let Some(v) <- values.get(wire)) { return v }
        let ty = dec.T(dec.ValueBase(wire).GetType())
        let pos = dec.values.Pos(wire)
        var source = ARENA_INVALID_ID
        let v = match (dec.values.Kind(wire)) {
            case 1 | 2 | 3 | 4 | 5 | 6 | 7 => body.CreateValue(ARENA_LITERAL, ty, meta: dec.Constant(wire))
            case 9 =>
                let local = PackageFormat_LocalVar(dec.data, pos)
                source = dec.S(local.GetSrcCodeIdentifier())
                body.CreateValue(ARENA_LOCAL, ty, meta: if (local.GetIsRetVal()) { 1u32 } else { 0u32 })
            case 10 =>
                source = dec.types.ReadGlobal(dec.G(wire)).sourceName
                body.CreateValue(ARENA_GLOBAL, ty, meta: dec.G(wire))
            case 11 =>
                source = dec.types.ReadFunction(dec.F(wire)).sourceName
                body.CreateValue(ARENA_FUNCTION, ty, meta: dec.F(wire))
            case _ => throw IllegalArgumentException("CR01 operand belongs to another body")
        }
        Register(wire, v, source)
        return v
    }

    private func DecodeOperands(wire: Array<UInt32>): Array<ValId> {
        var firstSuccessor = wire.size
        while (firstSuccessor > 0 && dec.values.Kind(wire[firstSuccessor - 1]) == CHIRFB_VALUE_ELEM_BLOCK) {
            firstSuccessor--
        }
        let operands = Array<ValId>(wire.size, repeat: ARENA_INVALID_ID)
        for (i in 0..firstSuccessor) { operands[i] = V(wire[i]) }
        for (i in firstSuccessor..wire.size) {
            operands[i] = values.get(wire[i]) ?? throw IllegalArgumentException("CR01 successor outside function")
        }
        return operands
    }

    private func DecodeExpr(block: BlockId, wire: UInt32): Unit {
        let raw = dec.ExprBase(wire)
        let pos = dec.exprs.Pos(wire)
        let tag = dec.exprs.Kind(wire)
        let base = raw.GetBase().getOrThrow()
        let groupIds = Groups(raw)
        dec.VerifyWireAnnotations(base)
        let groups = groupIds.map({ g =>
            let val = values.get(g) ?? throw IllegalArgumentException("invalid CR01 owned group ID")
            body.ReadValue(val).meta
        })
        var kind = ArenaReadWireOpcode(raw.GetKind(), tag)
        let operands = WireIds(raw.GetOperands())
        if ((kind == ExprKind.INVOKE || kind == ExprKind.TRY_INVOKE) && operands.size >= 2 &&
            dec.values.Kind(operands[1]) == CHIRFB_VALUE_ELEM_LOCAL_VAR) {
            let def = PackageFormat_LocalVar(dec.data, dec.values.Pos(operands[1])).GetAssociatedExpr()
            if (def != 0) {
                let k = dec.ExprBase(def).GetKind()
                if (k == CHIRFB_CHIR_EXPR_KIND_GET_RTTI_STATIC || k == CHIRFB_CHIR_EXPR_KIND_GET_RTTI) {
                    kind = if (kind == ExprKind.INVOKE) { ExprKind.INVOKESTATIC } else { ExprKind.TRY_INVOKESTATIC }
                }
            }
        }
        if (kind == ExprKind.LAMBDA) {
            let lambda = PackageFormat_Lambda(dec.data, pos)
            ArenaRequire(groups.size == 1 && lambda.GetField(CHIRFB_LAMBDA_VT_BODY, 0u32) == groupIds[0], "CR01 lambda body mismatch")
            body.SetGroupParameters(groups[0], Parameters(lambda.GetParams(), wire), returnValue: V(lambda.GetRetVal()))
        }
        // Successors occupy an ordered suffix of the operand vector. Keep every
        // occurrence, including two switch cases which name the same block.
        let args = DecodeOperands(operands)
        let local = raw.GetField(CHIRFB_EXPRESSION_VT_RESULTLOCALVAR, 0u32)
        let result = V(local)
        let resultTy = dec.OptionalType(raw.GetResultTy())
        if (local != 0) {
            let value = PackageFormat_LocalVar(dec.data, dec.values.Expect(local, CHIRFB_VALUE_ELEM_LOCAL_VAR))
            ArenaRequire(value.GetAssociatedExpr() == wire && body.ReadValue(result).typeId == resultTy,
                "CR01 result local and expression disagree")
        }
        let loc = body.EncodeLocation(WireLocation(base.GetLoc()))
        if (result != ARENA_INVALID_ID) {
            let rawLoc = body.ValueLocation(result)
            if (body.DecodeLocation(rawLoc) != body.DecodeLocation(loc)) {
                dec.metadata.localLocations[(UInt64(body.FunctionId()) << 32) | UInt64(result)] = rawLoc
            }
        }
        let id = body.AppendExpr(block, kind, args, result: result, loc: loc,
            payload: Payload(pos, tag))
        ArenaRequire(id == exprs[wire], "CR01 expression reservation mismatch")
        if (groups.size > 0) { body.SetOwnedGroups(id, groups) }
        body.SetExprAttributes(id, base.GetAttributes(), base.GetAttributesHigh())
        let annos = dec.Annotations(base, { l => body.EncodeLocation(l) })
        if (annos.size > 0) { body.SetExprAnnotations(id, annos) }
    }

    private func Payload(pos: Int64, tag: UInt8): Array<UInt64> {
        let data = dec.data
        let typeList = { v: Option<Vector<UInt32>> => body.StoreIds(WireIds(v).map({ t => dec.T(t) })).Pack() }
        let names = { v: Option<Vector<Offset<FlatBufferString>>> =>
            body.StoreIds(WireOffsets(v).map({ p => dec.types.strings.Intern(FlatBufferString(data, p).str()) })).Pack()
        }
        let overflow = { v: UInt8 =>
            ArenaRequire(v <= 3, "invalid CR01 overflow strategy")
            if (v == 0) { 0u64 } else { UInt64(v) + 1 }
        }
        return match (tag) {
            case 1 => []
            case 2 => [UInt64(dec.T(PackageFormat_AllocateBase(data, pos).GetAllocatedType()))]
            case 3 =>
                let raw = PackageFormat_ApplyBase(data, pos)
                let call = raw.GetBase().getOrThrow()
                [typeList(call.GetInstantiatedTypeArgs()), UInt64(dec.OptionalType(call.GetObjType())), if (raw.GetIsSuperCall()) { 1u64 } else { 0u64 }]
            case 4 => [overflow(PackageFormat_BinaryExpressionBase(data, pos).GetOverflowStrategy())]
            case 5 => [UInt64(PackageFormat_Branch(data, pos).GetSourceExpr())]
            case 6 => [UInt64(dec.S(PackageFormat_Debug(data, pos).GetSrcCodeName()))]
            case 7 => WireWords(PackageFormat_Field(data, pos).GetPath())
            case 8 => [names(PackageFormat_FieldByName(data, pos).GetFieldNames())]
            case 9 => [names(PackageFormat_GetElementByName(data, pos).GetFieldNames())]
            case 10 => WireWords(PackageFormat_GetElementRef(data, pos).GetPath())
            case 11 => [typeList(PackageFormat_GetInstantiateValue(data, pos).GetInstantiateTypes())]
            case 12 => [UInt64(dec.T(PackageFormat_GetRTTIStatic(data, pos).GetRttiType()))]
            case 13 => [UInt64(dec.T(PackageFormat_InstanceOf(data, pos).GetTargetType()))]
            case 14 =>
                let raw = PackageFormat_IntrinsicBase(data, pos)
                [typeList(raw.GetBase().getOrThrow().GetInstantiatedTypeArgs()), UInt64(raw.GetIntrinsicKind())]
            case 15 =>
                let raw = PackageFormat_InvokeBase(data, pos)
                let call = raw.GetBase().getOrThrow()
                [typeList(call.GetInstantiatedTypeArgs()), UInt64(dec.OptionalType(call.GetObjType())), overflow(raw.GetOverflowStrategy()), 0, 0]
            case 16 =>
                let raw = PackageFormat_Lambda(data, pos)
                let flags = (if (raw.GetIsLocalFunc()) { 1u64 } else { 0u64 }) | (if (raw.GetIsCompileTimeValue()) { 2u64 } else { 0u64 })
                let decl = raw.GetGenericDecl()
                [UInt64(dec.OptionalType(raw.GetFuncTy())), UInt64(dec.S(raw.GetIdentifier())), UInt64(dec.S(raw.GetSrcCodeName())),
                    flags, typeList(raw.GetGenericTypeParams()), UInt64(V(raw.GetParamDftValHostParam())),
                    UInt64(if (decl == 0) { ARENA_INVALID_ID }
                        else { exprs.get(decl) ?? throw IllegalArgumentException("invalid CR01 lambda generic decl ID") })]
            case 17 =>
                let raw = PackageFormat_MultiBranch(data, pos)
                let cases = WireWords(raw.GetCaseValues())
                Array<UInt64>(cases.size + 1, { i => if (i == 0) { UInt64(raw.GetSourceExpr()) } else { cases[i - 1] } })
            case 18 => [overflow(PackageFormat_NumericCastBase(data, pos).GetOverflowStrategy())]
            case 19 => [UInt64(dec.T(PackageFormat_RawArrayAllocateBase(data, pos).GetElementType()))]
            case 20 =>
                let closure = dec.F(PackageFormat_SpawnBase(data, pos).GetExecuteClosure())
                let name = if (closure == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { dec.types.ReadFunction(closure).name }
                [UInt64(closure), UInt64(name)]
            case 21 => [names(PackageFormat_StoreElementByName(data, pos).GetFieldNames())]
            case 22 => WireWords(PackageFormat_StoreElementRef(data, pos).GetPath())
            case 23 => [overflow(PackageFormat_UnaryExpressionBase(data, pos).GetOverflowStrategy())]
            case 24 =>
                let raw = PackageFormat_InlineAsm(data, pos)
                [UInt64(dec.S(raw.GetAsmTemplate())), UInt64(dec.S(raw.GetConstraints())), raw.GetFlags()]
            case _ => throw IllegalArgumentException("unknown CR01 expression tag")
        }
    }
}

private let readWireOpcodes = BuildReadWireOpcodes()

private func BuildReadWireOpcodes(): HashMap<UInt8, (ExprKind, UInt8)> {
    let result = HashMap<UInt8, (ExprKind, UInt8)>()
    for (i in 1..ExprKindIndex(ExprKind.INLINE_ASM) + 1) {
        let kind = ArenaExprKind(UInt8(i))
        if (kind == ExprKind.FORIN_RANGE || kind == ExprKind.FORIN_ITER || kind == ExprKind.FORIN_CLOSED_RANGE ||
            kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC) { continue }
        let (wire, tag) = ArenaWireOpcode(kind)
        result[wire] = (kind, tag)
    }
    return result
}

private func ArenaReadWireOpcode(opcode: UInt8, tag: UInt8): ExprKind {
    let (kind, expected) = readWireOpcodes.get(opcode) ?? throw IllegalArgumentException("invalid CR01 opcode")
    ArenaRequire(expected == tag, "CR01 opcode and union tag disagree")
    return kind
}
