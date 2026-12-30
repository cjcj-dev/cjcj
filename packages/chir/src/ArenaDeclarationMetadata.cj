package cjcj::chir

import std.collection.*

public struct ArenaParameterMetadata {
    public let sourceName: String
    public let typeId: ChirTypeId
    public let factory: StrId

    init(sourceName: String, typeId: ChirTypeId, factory: StrId) {
        this.sourceName = sourceName
        this.typeId = typeId
        this.factory = factory
    }
}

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
        moduleAsm: wire.moduleAsm, moduleAsmSymbols: wire.moduleAsmSymbols,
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
