package cjcj::chir

import std.collection.*
import std.sync.Mutex

public struct TypeSlot {
    public var auxBits: UInt64 = 0
    public var argStart: UInt32 = 0
    public var argLen: UInt32 = 0
    public var auxStart: UInt32 = 0
    public var auxLen: UInt32 = 0
    public var defId: DefId = ARENA_INVALID_ID
    public var binderId: UInt32 = ARENA_INVALID_ID
    public var nameId: StrId = ARENA_INVALID_ID
    public var flags: UInt16 = 0
    public var modal: UInt8 = 0
    public var kind: UInt8 = 0

    public init() {}
}

public struct StrSlot {
    public var start: UInt32 = 0
    public var len: UInt32 = 0
    public var hash: Int64 = 0
}

public class ChirStringTable {
    private let bytes = ArenaBuffer<UInt8>(0)
    private let rows = ArenaBuffer<StrSlot>(StrSlot())
    private let next = ArenaBuffer<StrId>(ARENA_INVALID_ID)
    private let heads = HashMap<Int64, StrId>()
    private let mutex = Mutex()

    public func Intern(value: String): StrId {
        let hash = value.hashCode()
        let data = value.toArray()
        synchronized(mutex) {
            var id = heads.get(hash) ?? ARENA_INVALID_ID
            while (id != ARENA_INVALID_ID) {
                let row = rows[id]
                if (Int64(row.len) == data.size && BytesEqual(row.start, data)) { return id }
                id = next[id]
            }
            let span = bytes.Append(data)
            var row = StrSlot()
            row.start = span.start
            row.len = span.len
            row.hash = hash
            id = rows.Add(row)
            next.Add(heads.get(hash) ?? ARENA_INVALID_ID)
            heads[hash] = id
            return id
        }
    }

    private func BytesEqual(start: UInt32, data: Array<UInt8>): Bool {
        for (i in 0..data.size) {
            if (data[i] != bytes[start + UInt32(i)]) { return false }
        }
        return true
    }

    public func Read(id: StrId): String {
        let data = synchronized(mutex) {
            let row = rows[id]
            Array<UInt8>(Int64(row.len), { i => bytes[row.start + UInt32(i)] })
        }
        return String.fromUtf8(data)
    }
}

public struct FuncSlot {
    public var attrBits: UInt64 = 0
    public var attrHigh: UInt64 = 0
    public var signature: ChirTypeId = ARENA_INVALID_ID
    public var sourceSignature: ChirTypeId = ARENA_INVALID_ID
    public var name: StrId = ARENA_INVALID_ID
    public var sourceName: StrId = ARENA_INVALID_ID
    public var linkageName: StrId = ARENA_INVALID_ID
    public var packageName: StrId = ARENA_INVALID_ID
    public var owner: DefId = ARENA_INVALID_ID
    public var genericDecl: FuncId = ARENA_INVALID_ID
    public var genericParams: ArenaSpan = ArenaSpan()
    public var defaultHelpers: ArenaSpan = ArenaSpan()
    public var kind: UInt8 = 0
    public var linkage: UInt8 = 0
    public var defined: Bool = false
    public var isCFFIWrapper: Bool = false
    public var propLoc: UInt64 = 0
}

public struct GlobalSlot {
    public var attrBits: UInt64 = 0
    public var attrHigh: UInt64 = 0
    public var typeId: ChirTypeId = ARENA_INVALID_ID
    public var name: StrId = ARENA_INVALID_ID
    public var sourceName: StrId = ARENA_INVALID_ID
    public var linkageName: StrId = ARENA_INVALID_ID
    public var packageName: StrId = ARENA_INVALID_ID
    public var owner: DefId = ARENA_INVALID_ID
    public var initializer: UInt32 = ARENA_INVALID_ID
    // 0 absent, 1 constant, 2 function.
    public var initializerKind: UInt8 = 0
    public var linkage: UInt8 = 0
}

public struct DefSlot {
    public var attrBits: UInt64 = 0
    public var attrHigh: UInt64 = 0
    public var typeId: ChirTypeId = ARENA_INVALID_ID
    public var name: StrId = ARENA_INVALID_ID
    public var sourceName: StrId = ARENA_INVALID_ID
    public var packageName: StrId = ARENA_INVALID_ID
    public var genericDecl: DefId = ARENA_INVALID_ID
    public var initializer: FuncId = ARENA_INVALID_ID
    public var members: ArenaSpan = ArenaSpan()
    public var staticMembers: ArenaSpan = ArenaSpan()
    public var isInterface: Bool = false
    public var superClass: ChirTypeId = ARENA_INVALID_ID
    public var extendedType: ChirTypeId = ARENA_INVALID_ID
    public var parents: ArenaSpan = ArenaSpan()
    public var extendInterfaces: ArenaSpan = ArenaSpan()
    public var constructors: ArenaSpan = ArenaSpan()
    public var isExhaustive: Bool = false
    public var isCStruct: Bool = false
    public var isPacked: Bool = false
    public var hasAlignment: Bool = false
    public var alignment: Int64 = 0
    public var genericParams: ArenaSpan = ArenaSpan()
    public var methods: ArenaSpan = ArenaSpan()
    public var vtables: ArenaSpan = ArenaSpan()
    public var kind: UInt8 = 0
}

public struct ArenaEnumConstructorSlot {
    public var name: StrId = ARENA_INVALID_ID
    public var mangledName: StrId = ARENA_INVALID_ID
    public var signature: ChirTypeId = ARENA_INVALID_ID
    public var payloadTypes: ArenaSpan = ArenaSpan()
    public var annoFactoryName: StrId = ARENA_INVALID_ID
    public var annoInstances: ArenaSpan = ArenaSpan()
}

private struct EnumConstructorAnnoSlot {
    var loc: UInt64 = 0
    var className: StrId = ARENA_INVALID_ID
    var args: ArenaSpan = ArenaSpan()
}

public struct ConstSlot {
    public var bits: UInt64 = 0
    public var typeId: ChirTypeId = ARENA_INVALID_ID
    public var kind: UInt8 = 0
}

public struct ArenaMemberSlot {
    public var attrBits: UInt64 = 0
    public var attrHigh: UInt64 = 0
    public var typeId: ChirTypeId = ARENA_INVALID_ID
    public var name: StrId = ARENA_INVALID_ID
    public var linkageName: StrId = ARENA_INVALID_ID
    public var initializer: FuncId = ARENA_INVALID_ID
    public var owner: DefId = ARENA_INVALID_ID
}

public struct ArenaVTableSlot {
    public var parent: ChirTypeId = ARENA_INVALID_ID
    public var methods: ArenaSpan = ArenaSpan()
}

public struct ArenaVirtualMethodSlot {
    public var attrBits: UInt64 = 0
    public var attrHigh: UInt64 = 0
    public var name: StrId = ARENA_INVALID_ID
    public var signature: ChirTypeId = ARENA_INVALID_ID
    public var originalType: ChirTypeId = ARENA_INVALID_ID
    public var parent: ChirTypeId = ARENA_INVALID_ID
    public var returnType: ChirTypeId = ARENA_INVALID_ID
    public var implementation: FuncId = ARENA_INVALID_ID
    public var genericParams: ArenaSpan = ArenaSpan()
}

public class ChirTypeArena <: ChirTypeReader {
    public let strings = ChirStringTable()
    private let types = ArenaBuffer<TypeSlot>(TypeSlot())
    private let arguments = ArenaBuffer<ChirTypeId>(ARENA_INVALID_ID)
    private let auxiliaries = ArenaBuffer<ChirTypeId>(ARENA_INVALID_ID)
    private let typeHeads = HashMap<Int64, ChirTypeId>()
    private let typeNext = ArenaBuffer<ChirTypeId>(ARENA_INVALID_ID)
    private let typeIds = HashMap<Int64, ChirTypeId>()
    private var binderCount: UInt32 = 0

    private let funcs = ArenaBuffer<FuncSlot>(FuncSlot())
    private let globals = ArenaBuffer<GlobalSlot>(GlobalSlot())
    private let defs = ArenaBuffer<DefSlot>(DefSlot())
    private let constructors = ArenaBuffer<ArenaEnumConstructorSlot>(ArenaEnumConstructorSlot())
    private let enumConstructorAnnos = ArenaBuffer<EnumConstructorAnnoSlot>(EnumConstructorAnnoSlot())
    private let functionLocations: ArenaLocationTable
    private var packageInitFuncId: FuncId = ARENA_INVALID_ID
    private var packageLiteralInitFuncId: FuncId = ARENA_INVALID_ID
    private let constants = ArenaBuffer<ConstSlot>(ConstSlot())
    private let members = ArenaBuffer<ArenaMemberSlot>(ArenaMemberSlot())
    private let vtables = ArenaBuffer<ArenaVTableSlot>(ArenaVTableSlot())
    private let virtualMethods = ArenaBuffer<ArenaVirtualMethodSlot>(ArenaVirtualMethodSlot())
    private let declIds = ArenaBuffer<UInt32>(ARENA_INVALID_ID)
    private let funcIds = HashMap<Int64, FuncId>()
    private let globalIds = HashMap<Int64, GlobalId>()
    private let defIds = HashMap<Int64, DefId>()
    private let constIds = HashMap<Int64, ConstId>()
    private let constantHeads = HashMap<Int64, ConstId>()
    private let constantNext = ArenaBuffer<ConstId>(ARENA_INVALID_ID)
    private let funcSymbols = HashMap<UInt64, FuncId>()
    private let globalSymbols = HashMap<UInt64, GlobalId>()
    private let filledDefs = HashSet<DefId>()

    public let invalidType: ChirTypeId = 0

    public init() {
        functionLocations = ArenaLocationTable(strings)
        var invalid = TypeSlot()
        invalid.kind = UInt8(TypeKindIndex(TypeKind.TYPE_INVALID))
        InternType(invalid, [])
    }

    public func TypeCount(): UInt32 { types.size }
    public func ReadType(id: ChirTypeId): TypeSlot { types[id] }
    public func ReadString(id: StrId): String { strings.Read(id) }
    public func ReadFunction(id: FuncId): FuncSlot { funcs[id] }
    public func ReadGlobal(id: GlobalId): GlobalSlot { globals[id] }
    public func ReadDefinition(id: DefId): DefSlot { defs[id] }
    public func ReadEnumConstructor(id: UInt32): ArenaEnumConstructorSlot { constructors[id] }
    public func AddEnumConstructor(row: ArenaEnumConstructorSlot): UInt32 { constructors.Add(row) }

    public func DecodeEnumConstructorAnnoInfo(id: UInt32): AnnoInfo {
        let row = ReadEnumConstructor(id)
        let factory = if (row.annoFactoryName == ARENA_INVALID_ID) { "none" } else { ReadString(row.annoFactoryName) }
        let instances = ArrayList<CustomAnnoInstance>(Int64(row.annoInstances.len))
        for (i in 0..row.annoInstances.len) {
            let instance = enumConstructorAnnos[ArenaSpanIndex(row.annoInstances, i, enumConstructorAnnos.size)]
            let args = ArrayList<String>(Int64(instance.args.len))
            for (j in 0..instance.args.len) { args.add(ReadString(DeclarationIdAt(instance.args, j))) }
            instances.add(CustomAnnoInstance(ReadString(instance.className), args, functionLocations.Decode(instance.loc)))
        }
        return AnnoInfo(factory, instances)
    }
    public func PackageInitFuncId(): FuncId { packageInitFuncId }
    public func PackageLiteralInitFuncId(): FuncId { packageLiteralInitFuncId }
    public func EncodeFunctionLocation(loc: DebugLocation): UInt64 { functionLocations.Encode(loc) }
    public func DecodeFunctionLocation(packed: UInt64): DebugLocation { functionLocations.Decode(packed) }
    public func ReadConstant(id: ConstId): ConstSlot { constants[id] }
    public func ReadMember(id: UInt32): ArenaMemberSlot { members[id] }
    public func ReadVTable(id: UInt32): ArenaVTableSlot { vtables[id] }
    public func ReadVirtualMethod(id: UInt32): ArenaVirtualMethodSlot { virtualMethods[id] }

    public func TypeArgument(id: ChirTypeId, index: UInt32): ChirTypeId {
        let row = ReadType(id)
        return arguments[ArenaSpanIndex(ArenaSpan(start: row.argStart, len: row.argLen), index, arguments.size)]
    }

    public func TypeAuxiliary(id: ChirTypeId, index: UInt32): ChirTypeId {
        let row = ReadType(id)
        return auxiliaries[ArenaSpanIndex(ArenaSpan(start: row.auxStart, len: row.auxLen), index, auxiliaries.size)]
    }

    public func DeclarationIdAt(span: ArenaSpan, index: UInt32): UInt32 {
        declIds[ArenaSpanIndex(span, index, declIds.size)]
    }

    public func ReserveBinder(): UInt32 {
        ArenaRequire(binderCount != ARENA_INVALID_ID, "arena binder table exhausted")
        let id = binderCount
        binderCount++
        return id
    }

    // Type arguments are ordered. For a function, the return type follows its
    // parameters. Mutable bounds and instantiated members live in auxiliary spans.
    public func InternType(descriptor: TypeSlot, args: Array<ChirTypeId>): ChirTypeId {
        var hash = HashCombine(Int64(descriptor.kind), Int64(descriptor.modal))
        hash = HashCombine(hash, Int64(descriptor.flags))
        hash = HashCombine(hash, descriptor.auxBits.hashCode())
        hash = HashCombine(hash, Int64(descriptor.defId))
        hash = HashCombine(hash, Int64(descriptor.binderId))
        hash = HashCombine(hash, Int64(descriptor.nameId))
        for (arg in args) {
            ArenaIndex(arg, types.size)
            hash = HashCombine(hash, Int64(arg))
        }
        let head = typeHeads.get(hash) ?? ARENA_INVALID_ID
        var id = head
        while (id != ARENA_INVALID_ID) {
            if (SameTypeKey(types[id], descriptor, args)) { return id }
            id = typeNext[id]
        }
        var row = descriptor
        let span = arguments.Append(args)
        row.argStart = span.start
        row.argLen = span.len
        row.auxStart = 0
        row.auxLen = 0
        id = types.Add(row)
        typeNext.Add(head)
        typeHeads[hash] = id
        return id
    }

    private func SameTypeKey(a: TypeSlot, b: TypeSlot, args: Array<ChirTypeId>): Bool {
        if (a.kind != b.kind || a.modal != b.modal || a.flags != b.flags || a.auxBits != b.auxBits ||
            a.defId != b.defId || a.binderId != b.binderId || a.nameId != b.nameId || Int64(a.argLen) != args.size) {
            return false
        }
        for (i in 0..args.size) {
            if (arguments[a.argStart + UInt32(i)] != args[i]) { return false }
        }
        return true
    }

    public func SetTypeAuxiliary(id: ChirTypeId, values: Array<ChirTypeId>): Unit {
        var row = types[id]
        for (value in values) { ArenaIndex(value, types.size) }
        let span = auxiliaries.Append(values)
        row.auxStart = span.start
        row.auxLen = span.len
        types[id] = row
    }

    public func ImportType(ty: Type): ChirTypeId {
        if (let Some(id) <- typeIds.get(ty.objectId)) { return id }
        var row = TypeSlot()
        row.kind = UInt8(TypeKindIndex(ty.GetTypeKind()))
        row.modal = UInt8(ty.GetModalInfo().HashIndex())
        if (let Some(fn) <- (ty as FuncType)) {
            row.flags = (if (fn.HasVarArg()) { 1u16 } else { 0u16 }) | (if (fn.IsCFunc()) { 2u16 } else { 0u16 })
        }
        if (let Some(array) <- (ty as RawArrayType)) { row.auxBits = array.GetDims() }
        if (let Some(array) <- (ty as VArrayType)) { row.auxBits = array.GetSize() }
        if (let Some(generic) <- (ty as GenericType)) {
            row.binderId = ReserveBinder()
            row.nameId = strings.Intern(generic.GetIdentifier())
            row.auxBits = UInt64(strings.Intern(generic.GetSrcCodeIdentifier()))
        }
        let nominal = ty as CustomType
        if (let Some(custom) <- nominal) { row.defId = ReserveLegacyDefinition(custom.GetCustomTypeDef()) }
        let args = ty.GetTypeArgsRef()
        let id = InternType(row, Array<ChirTypeId>(args.size, { i => ImportType(args[i]) }))
        typeIds[ty.objectId] = id
        if (let Some(generic) <- (ty as GenericType)) {
            let bounds = generic.GetUpperBounds()
            SetTypeAuxiliary(id, Array<ChirTypeId>(bounds.size, { i => ImportType(bounds[i]) }))
        }
        if (let Some(custom) <- nominal) { ImportDefinition(custom.GetCustomTypeDef()) }
        return id
    }

    public func ImportOptionalType(ty: Option<Type>): ChirTypeId {
        if (let Some(value) <- ty) { return ImportType(value) }
        return ARENA_INVALID_ID
    }

    private func StripRefs(id: ChirTypeId): ChirTypeId {
        var current = id
        while (current != ARENA_INVALID_ID && types[current].kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))) {
            current = TypeArgument(current, 0)
        }
        return current
    }

    func ShouldUpdateInvokeType(previous: ChirTypeId, replacement: ChirTypeId): Bool {
        let old = StripRefs(previous)
        let updated = StripRefs(replacement)
        if (old == updated || old == ARENA_INVALID_ID || updated == ARENA_INVALID_ID) { return false }
        let classKind = UInt8(TypeKindIndex(TypeKind.TYPE_CLASS))
        if (types[old].kind != classKind || types[updated].kind != classKind) { return false }
        let seen = HashSet<DefId>()
        let pending = ArrayList<DefId>()
        pending.add(types[old].defId)
        while (!pending.isEmpty()) {
            let def = pending.remove(at: pending.size - 1)
            if (seen.contains(def)) { continue }
            seen.add(def)
            let row = defs[def]
            for (parents in [row.parents, row.extendInterfaces]) {
                for (i in 0..Int64(parents.len)) {
                    let parent = types[DeclarationIdAt(parents, UInt32(i))].defId
                    if (parent == types[updated].defId) { return false }
                    if (parent != ARENA_INVALID_ID) { pending.add(parent) }
                }
            }
        }
        return true
    }

    public func ImportPackageDecls(pkg: Package): Unit {
        let declarations = pkg.GetAllCustomTypeDef()
        for (def in declarations) { ReserveLegacyDefinition(def) }
        for (def in declarations) { ImportDefinition(def) }
        for (fn in pkg.GetGlobalFunctionsRef()) { ImportFunctionDecl(fn) }
        for (global in pkg.GetGlobalVarsRef()) { ImportGlobal(global) }
        packageInitFuncId = if (let Some(fn) <- pkg.GetPackageInitFunc()) { ImportFunctionDecl(fn) }
            else { ARENA_INVALID_ID }
        packageLiteralInitFuncId = if (let Some(fn) <- pkg.GetPackageLiteralInitFunc()) { ImportFunctionDecl(fn) }
            else { ARENA_INVALID_ID }
    }

    public func ImportConstant(literal: LiteralValue): ConstId {
        if (let Some(id) <- constIds.get(literal.nodeId)) { return id }
        var row = ConstSlot()
        row.typeId = ImportOptionalType(literal.GetType())
        row.kind = UInt8(LiteralKindIndex(literal.literalKind))
        row.bits = match (literal) {
            case value: BoolLiteral => if (value.GetVal()) { 1u64 } else { 0u64 }
            case value: IntLiteral => value.GetUnsignedVal()
            case value: FloatLiteral => value.GetVal().toBits()
            case value: RuneLiteral => UInt64(UInt32(value.GetVal()))
            case value: StringLiteral => UInt64(strings.Intern(value.GetVal()))
            case _ => 0u64
        }
        let id = InternConstant(row)
        constIds[literal.nodeId] = id
        return id
    }

    public func InternConstant(row: ConstSlot): ConstId {
        let hash = HashCombine(HashCombine(Int64(row.kind), Int64(row.typeId)), row.bits.hashCode())
        let head = constantHeads.get(hash) ?? ARENA_INVALID_ID
        var id = head
        while (id != ARENA_INVALID_ID) {
            let existing = constants[id]
            if (existing.kind == row.kind && existing.typeId == row.typeId && existing.bits == row.bits) { return id }
            id = constantNext[id]
        }
        id = constants.Add(row)
        constantNext.Add(head)
        constantHeads[hash] = id
        return id
    }

    private func SymbolKey(pkg: String, name: String, linkageName: String): UInt64 {
        let symbol = if (linkageName.isEmpty()) { name } else { linkageName }
        return (UInt64(strings.Intern(pkg)) << 32) | UInt64(strings.Intern(symbol))
    }

    public func ImportFunctionDecl(fn: Function): FuncId {
        if (let Some(id) <- funcIds.get(fn.nodeId)) { return id }
        let key = SymbolKey(fn.GetPackageName(), fn.GetIdentifier(), fn.GetRawMangledName())
        var id = funcSymbols.get(key) ?? ARENA_INVALID_ID
        if (id == ARENA_INVALID_ID) {
            id = funcs.Add(FuncSlot())
            funcSymbols[key] = id
        } else if (funcs[id].defined || !fn.IsFuncWithBody()) {
            funcIds[fn.nodeId] = id
            return id
        }
        funcIds[fn.nodeId] = id
        var row = FuncSlot()
        row.defined = fn.IsFuncWithBody()
        funcs[id] = row

        let attrs = fn.SnapshotAttrs()
        row.attrBits = attrs.GetRawAttrs()
        row.attrHigh = attrs.GetHiAttrs()
        row.signature = ImportOptionalType(fn.GetType())
        if (let Some(sig) <- fn.GetOverrideSrcFuncType()) { row.sourceSignature = ImportType(sig) }
        row.name = strings.Intern(fn.GetIdentifier())
        row.sourceName = strings.Intern(fn.GetSrcCodeIdentifier())
        row.linkageName = strings.Intern(fn.GetRawMangledName())
        row.packageName = strings.Intern(fn.GetPackageName())
        row.kind = UInt8(FuncKindIndex(fn.GetFuncKind()))
        row.linkage = UInt8(LinkageToInt(fn.GetLinkage()))
        row.isCFFIWrapper = fn.IsCFFIWrapper()
        row.propLoc = EncodeFunctionLocation(fn.GetPropLocation())
        if (let Some(owner) <- fn.GetParentCustomTypeDef()) { row.owner = ImportDefinition(owner) }
        if (let Some(decl) <- fn.GetGenericDecl()) { row.genericDecl = ImportFunctionDecl(decl) }
        row.genericParams = ImportGenericParams(fn.GetGenericTypeParamsRef())
        let params = fn.GetParams()
        row.defaultHelpers = declIds.Append(Array<FuncId>(params.size, { i => ImportDefaultHelper(params[i]) }))
        funcs[id] = row
        return id
    }

    func ImportDefaultHelper(param: Parameter): FuncId {
        if ((let Some(value) <- param.paramDftValFunc) && (let Some(fn) <- (value as Function))) {
            return ImportFunctionDecl(fn)
        }
        return ARENA_INVALID_ID
    }

    private func ImportGenericParams(params: ArrayList<GenericType>): ArenaSpan {
        return declIds.Append(Array<ChirTypeId>(params.size, { i => ImportType(params[i]) }))
    }

    public func ImportGlobal(global: GlobalVar): GlobalId {
        if (let Some(id) <- globalIds.get(global.nodeId)) { return id }
        let key = SymbolKey(global.GetPackageName(), global.GetIdentifier(), global.GetRawMangledName())
        var id = globalSymbols.get(key) ?? ARENA_INVALID_ID
        if (id == ARENA_INVALID_ID) {
            id = globals.Add(GlobalSlot())
            globalSymbols[key] = id
        } else if (globals[id].initializerKind != 0 || global.GetInitializerValue().isNone()) {
            globalIds[global.nodeId] = id
            return id
        }
        globalIds[global.nodeId] = id
        var row = GlobalSlot()
        let attrs = global.SnapshotAttrs()
        row.attrBits = attrs.GetRawAttrs()
        row.attrHigh = attrs.GetHiAttrs()
        row.typeId = ImportOptionalType(global.GetType())
        row.name = strings.Intern(global.GetIdentifier())
        row.sourceName = strings.Intern(global.GetSrcCodeIdentifier())
        row.linkageName = strings.Intern(global.GetRawMangledName())
        row.packageName = strings.Intern(global.GetPackageName())
        row.linkage = UInt8(LinkageToInt(global.GetLinkage()))
        if (let Some(owner) <- global.GetParentCustomTypeDef()) { row.owner = ImportDefinition(owner) }
        if (let Some(value) <- global.GetInitializer()) {
            row.initializerKind = 1
            row.initializer = ImportConstant(value)
        } else if (let Some(fn) <- global.GetInitFunc()) {
            row.initializerKind = 2
            row.initializer = ImportFunctionDecl(fn)
        }
        globals[id] = row
        return id
    }

    public func AddFunction(row: FuncSlot): FuncId { funcs.Add(row) }

    public func SetFunction(id: FuncId, row: FuncSlot): Unit { funcs[id] = row }

    public func AddGlobal(row: GlobalSlot): GlobalId { globals.Add(row) }

    public func SetGlobal(id: GlobalId, row: GlobalSlot): Unit { globals[id] = row }

    public func AddMember(row: ArenaMemberSlot): UInt32 { members.Add(row) }

    public func AddVTable(row: ArenaVTableSlot): UInt32 { vtables.Add(row) }

    public func AddVirtualMethod(row: ArenaVirtualMethodSlot): UInt32 { virtualMethods.Add(row) }

    public func ReserveDefinition(row: DefSlot): DefId { defs.Add(row) }

    public func SetDefinition(id: DefId, row: DefSlot): Unit { defs[id] = row }

    public func StoreDeclarationIds(ids: Array<UInt32>): ArenaSpan { declIds.Append(ids) }

    private func ReserveLegacyDefinition(def: CustomTypeDef): DefId {
        if (let Some(id) <- defIds.get(def.nodeId)) { return id }
        var row = DefSlot()
        row.kind = UInt8(CustomDefKindIndex(def.GetCustomKind()))
        row.name = strings.Intern(def.GetIdentifier())
        row.sourceName = strings.Intern(def.GetSrcCodeIdentifier())
        row.packageName = strings.Intern(def.GetPackageName())
        let id = ReserveDefinition(row)
        defIds[def.nodeId] = id
        return id
    }

    public func ImportDefinition(def: CustomTypeDef): DefId {
        let id = ReserveLegacyDefinition(def)
        if (filledDefs.contains(id)) { return id }
        filledDefs.add(id)
        var row = defs[id]
        let attrs = def.SnapshotAttrs()
        row.attrBits = attrs.GetRawAttrs()
        row.attrHigh = attrs.GetHiAttrs()
        row.typeId = ImportOptionalType(def.GetType())
        row.genericParams = ImportGenericParams(def.GetGenericTypeParamsRef())
        if (let Some(decl) <- def.GetGenericDecl()) { row.genericDecl = ImportDefinition(decl) }
        if (let Some(initFn) <- def.GetVarInitializationFunc()) { row.initializer = ImportFunctionDecl(initFn) }
        if (let Some(cls) <- (def as ClassDef)) {
            row.isInterface = cls.IsInterface()
            if (let Some(parent) <- cls.GetSuperClassTy()) { row.superClass = ImportType(parent) }
        }
        if (def is ExtendDef) { row.extendedType = row.typeId }
        let parentTypes = def.GetSuperTypesInCurDef()
        row.parents = declIds.Append(Array<ChirTypeId>(parentTypes.size, { i => ImportType(parentTypes[i]) }))
        let interfaces = ArrayList<ChirTypeId>()
        for (extension in def.GetExtends()) {
            for (interfaceType in extension.GetImplementedInterfaceTys()) { interfaces.add(ImportType(interfaceType)) }
        }
        row.extendInterfaces = declIds.Append(interfaces.toArray())
        if (let Some(structDef) <- (def as StructDef)) {
            row.isCStruct = structDef.IsCStruct()
            row.isPacked = structDef.IsPacked()
            if (let Some(alignment) <- structDef.GetAlignment()) {
                row.hasAlignment = true
                row.alignment = alignment
            }
        } else if (let Some(enumDef) <- (def as EnumDef)) {
            row.isExhaustive = enumDef.IsExhaustive()
            let ctors = enumDef.GetCtors()
            row.constructors = declIds.Append(Array<UInt32>(ctors.size, { i => ImportEnumConstructor(ctors[i]) }))
        }
        let variables = def.GetDirectInstanceVars()
        row.members = declIds.Append(Array<UInt32>(variables.size, { i => ImportMember(variables[i]) }))
        let staticMembers = def.GetStaticMemberVars()
        row.staticMembers = declIds.Append(Array<GlobalId>(staticMembers.size, { i => ImportGlobal(staticMembers[i]) }))
        let methods = def.GetMethods()
        row.methods = declIds.Append(Array<FuncId>(methods.size, { i => ImportFunctionDecl(methods[i]) }))
        if (let Some(tables) <- def.GetVTableIfPresent()) {
            let ordered = tables.GetTypeVTables()
            row.vtables = declIds.Append(Array<UInt32>(ordered.size, { i => ImportVTable(ordered[i]) }))
        }
        defs[id] = row
        return id
    }

    private func ImportEnumConstructor(ctor: EnumCtorInfo): UInt32 {
        var row = ArenaEnumConstructorSlot()
        row.name = strings.Intern(ctor.name)
        row.mangledName = strings.Intern(ctor.mangledName)
        if (let Some(signature) <- ctor.funcType) { row.signature = ImportType(signature) }
        let payload = ctor.payloadTypes
        row.payloadTypes = declIds.Append(Array<ChirTypeId>(payload.size, { i => ImportType(payload[i]) }))
        row.annoFactoryName = strings.Intern(ctor.annoInfo.GetAnnoFactoryFuncMangledName())
        let instances = ctor.annoInfo.GetCustomAnnoInstances()
        row.annoInstances = enumConstructorAnnos.Append(Array<EnumConstructorAnnoSlot>(instances.size, { i =>
            let instance = instances[i]
            let args = instance.GetArgValues()
            var annotation = EnumConstructorAnnoSlot()
            annotation.className = strings.Intern(instance.GetAnnoClassName())
            annotation.args = declIds.Append(Array<StrId>(args.size, { j => strings.Intern(args[j]) }))
            annotation.loc = functionLocations.Encode(instance.GetDebugLocation())
            annotation
        }))
        return AddEnumConstructor(row)
    }

    private func ImportMember(member: MemberVarInfo): UInt32 {
        var row = ArenaMemberSlot()
        row.typeId = ImportType(member.ty)
        row.name = strings.Intern(member.name)
        row.linkageName = strings.Intern(member.rawMangledName)
        let attrs = member.attributeInfo.GetBits()
        row.attrBits = attrs.GetRawAttrs()
        row.attrHigh = attrs.GetHiAttrs()
        if (let Some(fn) <- member.initializerFunc) { row.initializer = ImportFunctionDecl(fn) }
        if (let Some(owner) <- member.outerDef) { row.owner = ImportDefinition(owner) }
        return members.Add(row)
    }

    private func ImportVTable(table: VTableInType): UInt32 {
        var row = ArenaVTableSlot()
        if (let Some(parent) <- table.GetSrcParentType()) { row.parent = ImportType(parent) }
        let methods = table.GetVirtualMethods()
        row.methods = declIds.Append(Array<UInt32>(methods.size, { i => ImportVirtualMethod(methods[i]) }))
        return vtables.Add(row)
    }

    private func ImportVirtualMethod(method: VirtualMethodInfo): UInt32 {
        var row = ArenaVirtualMethodSlot()
        let attrs = method.GetAttributeInfo().GetBits()
        row.attrBits = attrs.GetRawAttrs()
        row.attrHigh = attrs.GetHiAttrs()
        row.name = strings.Intern(method.GetMethodName())
        row.signature = ImportType(method.GetMethodSigType())
        row.originalType = ImportType(method.GetOriginalFuncType())
        row.parent = ImportType(method.GetInstParentType())
        row.returnType = ImportType(method.GetMethodInstRetType())
        if (let Some(fn) <- method.GetVirtualMethod()) { row.implementation = ImportFunctionDecl(fn) }
        row.genericParams = ImportGenericParams(method.GetGenericTypeParams())
        return virtualMethods.Add(row)
    }
}
