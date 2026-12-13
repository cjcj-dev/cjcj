package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*

func DeclarationIds(types: ChirTypeReader, span: ArenaSpan): Array<UInt32> {
    Array<UInt32>(Int64(span.len), { i => types.DeclarationIdAt(span, UInt32(i)) })
}

func DeclReceiverType(row: DefSlot): ChirTypeId {
    if (row.extendedType == ARENA_INVALID_ID) { row.typeId } else { row.extendedType }
}

func FindDefinition(arena: ChirArenaPackage, pkg: String, name: String): Option<DefId> {
    let types = arena.typeArena
    for (id in arena.definitions) {
        let row = types.ReadDefinition(id)
        if (types.ReadString(row.packageName) == pkg && types.ReadString(row.sourceName) == name) { return id }
    }
    return None
}

func HasFunctionAttr(row: FuncSlot, attr: Attribute): Bool { ArenaOptAttr(row.attrBits, row.attrHigh, attr) }
func HasDefAttr(row: DefSlot, attr: Attribute): Bool { ArenaOptAttr(row.attrBits, row.attrHigh, attr) }

func ReturnsReceiver(row: FuncSlot): Bool {
    !HasFunctionAttr(row, Attribute.STATIC) && !HasFunctionAttr(row, Attribute.FOREIGN) &&
        (row.kind == UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) ||
        row.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_CLASS_CONSTRUCTOR)))
}

func IsConstructorRow(row: FuncSlot): Bool {
    !HasFunctionAttr(row, Attribute.STATIC) &&
        (row.kind == UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) ||
        row.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_CLASS_CONSTRUCTOR)) ||
        row.kind == UInt8(FuncKindIndex(FuncKind.STRUCT_CONSTRUCTOR)) ||
        row.kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_STRUCT_CONSTRUCTOR)))
}

func IsOptionLayout(types: ChirTypeReader, def: DefSlot): Bool {
    if (!def.isExhaustive || def.constructors.len != 2) { return false }
    let a = types.ReadEnumConstructor(types.DeclarationIdAt(def.constructors, 0)).payloadTypes.len
    let b = types.ReadEnumConstructor(types.DeclarationIdAt(def.constructors, 1)).payloadTypes.len
    return (a == 0 && b == 1) || (a == 1 && b == 0)
}

func LinkDefaultHelper(arena: ChirArenaPackage, host: FuncId, index: UInt32, helper: FuncId): Unit {
    let types = arena.typeArena
    var row = types.ReadFunction(host)
    let defaults = DeclarationIds(types, row.defaultHelpers)
    defaults[Int64(index)] = helper
    row.defaultHelpers = types.StoreDeclarationIds(defaults)
    types.SetFunction(host, row)
    // A new helper shifts every later parameter in a wire declaration.
    RefreshDefaultHosts(arena, host, row.defaultHelpers)
}

func RefreshDefaultHosts(arena: ChirArenaPackage, host: FuncId, defaults: ArenaSpan): Unit {
    for (i in 0..defaults.len) {
        let helper = arena.typeArena.DeclarationIdAt(defaults, i)
        if (helper == ARENA_INVALID_ID) { continue }
        var extra = arena.wireMetadata.funcs.get(helper) ?? WireDeclExtra()
        extra.hostFunc = host
        extra.hostParam = ParameterValue(arena, host, i)
        arena.wireMetadata.funcs[helper] = extra
    }
}

func ParameterValue(arena: ChirArenaPackage, host: FuncId, index: UInt32): ValId {
    if (let Some(body) <- arena.GetBody(host) && body.RootGroup() != ARENA_INVALID_ID) {
        let root = body.ReadGroup(body.RootGroup())
        if (index >= root.paramLen) { return ARENA_INVALID_ID }
        return body.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), index)
    }
    // Wire declarations allocate a helper value immediately after its parameter.
    let defaults = arena.typeArena.ReadFunction(host).defaultHelpers
    var slot = index
    for (i in 0..min(index, defaults.len) where arena.typeArena.DeclarationIdAt(defaults, i) != ARENA_INVALID_ID) {
        slot++
    }
    return (UInt32(ARENA_PARAMETER) << 29) | slot
}

func WithAnnotations(arena: ChirArenaPackage, old: WireDeclExtra, entries: Array<ArenaAnnotationSlot>): WireDeclExtra {
    var extra = old
    let annotations = arena.wireMetadata.annotations
    let merged = ArrayList<ArenaAnnotationSlot>()
    for (i in 0..old.annotations.len) {
        let entry = annotations[old.annotations.start + i]
        if (!entries.any({ a => a.kind == entry.kind })) { merged.add(entry) }
    }
    merged.add(all: entries)
    extra.annotations = annotations.Append(merged.toArray())
    return extra
}

func SaveAnnotations<K>(arena: ChirArenaPackage, table: HashMap<K, WireDeclExtra>, id: K, info: AnnoInfo): Unit
    where K <: Hashable & Equatable<K> {
    if (!info.IsAvailable()) { return }
    let types = arena.typeArena
    var extra = table.get(id) ?? WireDeclExtra()
    let name = info.GetAnnoFactoryFuncMangledName()
    extra.factory = if (name == "none") { ARENA_INVALID_ID } else { types.InternString(name) }
    extra.instances = arena.wireMetadata.instances.Append(info.GetCustomAnnoInstances().toArray().map({ anno =>
        var instance = WireAnnoInstance()
        instance.name = types.InternString(anno.GetAnnoClassName())
        instance.loc = types.EncodeFunctionLocation(anno.GetDebugLocation())
        instance.args = types.StoreDeclarationIds(anno.GetArgValues().toArray().map(types.InternString))
        instance
    }))
    table[id] = extra
}
