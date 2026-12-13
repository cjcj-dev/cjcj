package cjcj::chir

import std.collection.*
import std.sync.{AtomicInt64, Mutex}

// One worker handles a sequence of ordered slots. A miss creates a pool
// for just that slot, so the scheduler never determines committed type IDs.
private class ArenaOptTypeWorker {
    var pool: Option<ArenaLocalInternPool> = None
    let subtypes = HashMap<UInt64, Bool>()

    func Pool(types: ChirTypeArena): ArenaLocalInternPool {
        if (let Some(current) <- pool) { return current }
        let fresh = ArenaLocalInternPool(types)
        pool = Some(fresh)
        return fresh
    }
}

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

    public prop typeKind: TypeKind { get() { ArenaWireTypeKind(kind) } }

    public init() {}
}

public struct StrSlot {
    public var start: UInt32 = 0
    public var len: UInt32 = 0
    public var hash: Int64 = 0
}

// The owning type arena changes the phase at quiescent traversal boundaries.
class ChirTypeReadPhase {
    var readOnly = false
}

public class ChirStringTable {
    private let strings = ArrayList<String>()
    private let ids = HashMap<String, StrId>()
    private let mutex = Mutex()
    private let phase: ChirTypeReadPhase

    public init() { phase = ChirTypeReadPhase() }
    init(phase: ChirTypeReadPhase) { this.phase = phase }

    public func Intern(value: String): StrId {
        synchronized(mutex) {
            ArenaRequire(!phase.readOnly, "cannot intern a string during read-only traversal")
            if (let Some(id) <- ids.get(value)) { return id }
            ArenaRequire(strings.size < Int64(ARENA_PROVISIONAL_BIT), "arena string table exhausted")
            let id = UInt32(strings.size)
            strings.add(value)
            ids[value] = id
            return id
        }
    }

    // The package importer calls this only while the string table is read-only.
    func PreparedId(value: String): StrId {
        ids.get(value) ?? throw IllegalArgumentException("unprepared arena string: " + value)
    }

    public func Lookup(value: String): Option<StrId> {
        if (phase.readOnly) { return ids.get(value) }
        synchronized(mutex) { ids.get(value) }
    }

    public func Read(id: StrId): String {
        if (phase.readOnly) { return strings[ArenaIndex(id, UInt32(strings.size))] }
        synchronized(mutex) { strings[ArenaIndex(id, UInt32(strings.size))] }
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

private struct ArenaFunctionSymbol <: Hashable & Equatable<ArenaFunctionSymbol> {
    private let symbol: UInt64
    private let signature: ChirTypeId

    init(symbol: UInt64, signature: ChirTypeId) {
        this.symbol = symbol
        this.signature = signature
    }

    public operator func ==(other: ArenaFunctionSymbol): Bool {
        symbol == other.symbol && signature == other.signature
    }

    public func hashCode(): Int64 { HashCombine(symbol.hashCode(), signature.hashCode()) }
}

// Public Intern* operations deduplicate under the lock. New IDs follow insertion order.
public class ChirTypeArena <: ChirTypeReader {
    // Even epochs have clean secondary readers. The first shared edit makes the epoch odd.
    let sharedUseEpoch = AtomicInt64(0)

    func MarkSharedUsesDirty(): Unit {
        let epoch = sharedUseEpoch.load()
        if ((epoch & 1) == 0) { sharedUseEpoch.compareAndSwap(epoch, epoch + 1) }
    }

    func ObserveSharedUses(): Int64 {
        let epoch = sharedUseEpoch.load()
        if ((epoch & 1) == 0) { return epoch }
        sharedUseEpoch.compareAndSwap(epoch, epoch + 1)
        return epoch + 1
    }

    private let optWorker = ThreadLocal<ArenaOptTypeWorker>()
    private let phase = ChirTypeReadPhase()
    private prop readOnly: Bool { get() { phase.readOnly } }
    private let mutex = Mutex()
    public let strings: ChirStringTable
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
    private let funcSymbols = HashMap<ArenaFunctionSymbol, FuncId>()
    private let globalSymbols = HashMap<UInt64, GlobalId>()
    private var distinctFunctionDefinitions = false
    private let referenceOnlyDefs = HashSet<DefId>()
    private let filledDefs = HashSet<DefId>()

    public let invalidType: ChirTypeId = 0

    public init() {
        strings = ChirStringTable(phase)
        functionLocations = ArenaLocationTable(strings)
        var invalid = TypeSlot()
        invalid.kind = UInt8(TypeKindIndex(TypeKind.TYPE_INVALID))
        InternType(invalid, [])
    }

    // The phase owner enters at a quiescent point and joins all readers inside
    // body. No worker may outlive this scope.
    public func WithReadOnlyTypes<T>(body: () -> T): T {
        synchronized(mutex) {
            RequireWritable()
            phase.readOnly = true
        }
        try {
            return body()
        } finally {
            synchronized(mutex) {
                phase.readOnly = false
            }
        }
    }

    func IsReadOnly(): Bool { readOnly }

    private func RequireWritable(): Unit {
        ArenaRequire(!readOnly, "cannot mutate types during read-only traversal")
    }

    public func TypeCount(): UInt32 {
        if (readOnly) { return types.size }
        synchronized(mutex) { types.size }
    }
    public func ReadType(id: ChirTypeId): TypeSlot {
        if (readOnly) {
            var row = if (ArenaIsProvisionalId(id)) { optWorker.get().getOrThrow().pool.getOrThrow().ReadType(id) }
                else { types[id] }
            if (row.auxLen == 0 && row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) {
                if (let Some(upper) <- PendingBounds(id)) { row.auxLen = UInt32(upper.size) }
            }
            return row
        }
        synchronized(mutex) { types[id] }
    }
    public func ReadString(id: StrId): String { strings.Read(id) }
    func FunctionCount(): UInt32 {
        if (readOnly) { return funcs.size }
        synchronized(mutex) { funcs.size }
    }
    func GlobalCount(): UInt32 {
        if (readOnly) { return globals.size }
        synchronized(mutex) { globals.size }
    }
    func DefinitionCount(): UInt32 {
        if (readOnly) { return defs.size }
        synchronized(mutex) { defs.size }
    }
    public func ReadFunction(id: FuncId): FuncSlot {
        if (readOnly) { return funcs[id] }
        synchronized(mutex) { funcs[id] }
    }
    public func ReadGlobal(id: GlobalId): GlobalSlot {
        if (readOnly) { return globals[id] }
        synchronized(mutex) { globals[id] }
    }
    public func ReadDefinition(id: DefId): DefSlot {
        if (readOnly) { return defs[id] }
        synchronized(mutex) { defs[id] }
    }
    public func ReadEnumConstructor(id: UInt32): ArenaEnumConstructorSlot {
        if (readOnly) { return constructors[id] }
        synchronized(mutex) { constructors[id] }
    }
    public func AddEnumConstructor(row: ArenaEnumConstructorSlot): UInt32 {
        synchronized(mutex) { RequireWritable(); constructors.Add(row) }
    }

    public func DecodeEnumConstructorAnnoInfo(id: UInt32): AnnoInfo {
        if (readOnly) { return DecodeEnumConstructorAnnoInfoImpl(id) }
        synchronized(mutex) { DecodeEnumConstructorAnnoInfoImpl(id) }
    }

    private func DecodeEnumConstructorAnnoInfoImpl(id: UInt32): AnnoInfo {
        let row = constructors[id]
        let factory = if (row.annoFactoryName == ARENA_INVALID_ID) { "none" } else { ReadString(row.annoFactoryName) }
        let instances = ArrayList<CustomAnnoInstance>(Int64(row.annoInstances.len))
        for (i in 0..row.annoInstances.len) {
            let instance = enumConstructorAnnos[ArenaSpanIndex(row.annoInstances, i, enumConstructorAnnos.size)]
            let args = ArrayList<String>(Int64(instance.args.len))
            for (j in 0..instance.args.len) { args.add(ReadString(DeclarationIdAtImpl(instance.args, j))) }
            instances.add(CustomAnnoInstance(ReadString(instance.className), args, functionLocations.Decode(instance.loc)))
        }
        return AnnoInfo(factory, instances)
    }
    public func PackageInitFuncId(): FuncId {
        if (readOnly) { return packageInitFuncId }
        synchronized(mutex) { packageInitFuncId }
    }
    public func PackageLiteralInitFuncId(): FuncId {
        if (readOnly) { return packageLiteralInitFuncId }
        synchronized(mutex) { packageLiteralInitFuncId }
    }
    public func EncodeFunctionLocation(loc: DebugLocation): UInt64 {
        synchronized(mutex) { RequireWritable(); functionLocations.Encode(loc) }
    }
    public func DecodeFunctionLocation(packed: UInt64): DebugLocation {
        if (readOnly) { return functionLocations.Decode(packed) }
        synchronized(mutex) { functionLocations.Decode(packed) }
    }
    public func ReadConstant(id: ConstId): ConstSlot {
        if (readOnly) { return constants[id] }
        synchronized(mutex) { constants[id] }
    }
    public func ReadMember(id: UInt32): ArenaMemberSlot {
        if (readOnly) { return members[id] }
        synchronized(mutex) { members[id] }
    }
    public func ReadVTable(id: UInt32): ArenaVTableSlot {
        if (readOnly) { return vtables[id] }
        synchronized(mutex) { vtables[id] }
    }
    public func ReadVirtualMethod(id: UInt32): ArenaVirtualMethodSlot {
        if (readOnly) { return virtualMethods[id] }
        synchronized(mutex) { virtualMethods[id] }
    }

    public func TypeArgument(id: ChirTypeId, index: UInt32): ChirTypeId {
        if (readOnly) {
            if (ArenaIsProvisionalId(id)) { return optWorker.get().getOrThrow().pool.getOrThrow().TypeArgument(id, index) }
            return TypeArgumentImpl(id, index)
        }
        synchronized(mutex) { TypeArgumentImpl(id, index) }
    }

    private func TypeArgumentImpl(id: ChirTypeId, index: UInt32): ChirTypeId {
        let row = types[id]
        return arguments[ArenaSpanIndex(ArenaSpan(start: row.argStart, len: row.argLen), index, arguments.size)]
    }

    public func TypeAuxiliary(id: ChirTypeId, index: UInt32): ChirTypeId {
        if (readOnly) {
            if (let Some(upper) <- PendingBounds(id)) { return upper[Int64(index)] }
            if (ArenaIsProvisionalId(id)) { return optWorker.get().getOrThrow().pool.getOrThrow().TypeAuxiliary(id, index) }
            return TypeAuxiliaryImpl(id, index)
        }
        synchronized(mutex) { TypeAuxiliaryImpl(id, index) }
    }

    private func TypeAuxiliaryImpl(id: ChirTypeId, index: UInt32): ChirTypeId {
        let row = types[id]
        return auxiliaries[ArenaSpanIndex(ArenaSpan(start: row.auxStart, len: row.auxLen), index, auxiliaries.size)]
    }

    public func DeclarationIdAt(span: ArenaSpan, index: UInt32): UInt32 {
        if (readOnly) { return DeclarationIdAtImpl(span, index) }
        synchronized(mutex) { DeclarationIdAtImpl(span, index) }
    }

    private func DeclarationIdAtImpl(span: ArenaSpan, index: UInt32): UInt32 {
        declIds[ArenaSpanIndex(span, index, declIds.size)]
    }

    public func ReserveBinder(): UInt32 {
        synchronized(mutex) { RequireWritable(); ReserveBinderLocked() }
    }

    private func ReserveBinderLocked(): UInt32 {
        ArenaRequire(binderCount != ARENA_INVALID_ID, "arena binder table exhausted")
        let id = binderCount
        binderCount++
        return id
    }

    // Type arguments are ordered. For a function, the return type follows its
    // parameters. Mutable bounds and instantiated members live in auxiliary spans.
    public func InternType(descriptor: TypeSlot, args: Array<ChirTypeId>): ChirTypeId {
        synchronized(mutex) {
            RequireWritable()
            InternTypeLocked(descriptor, args)
        }
    }

    // The phase guard closes before any shared table is updated. Patch
    // completed slots in input order, including when another worker fails.
    func RunTypeWorkers(count: Int64, jobs: Int64, visit: (Int64, HashMap<UInt64, Bool>) -> Unit,
        patch: (Int64, ProvisionalIdMaps) -> Unit): Unit {
        let pending = Array<Option<ArenaLocalInternPool>>(count, repeat: None)
        try {
            WithReadOnlyTypes({ =>
                ArenaRunSlotWorkers(count, max(1, jobs), { _ =>
                    let worker = ArenaOptTypeWorker()
                    { i: Int64 =>
                        optWorker.set(Some(worker))
                        try {
                            visit(i, worker.subtypes)
                        } finally {
                            optWorker.set(None)
                            if (worker.pool.isSome()) {
                                pending[i] = worker.pool
                                worker.pool = None
                                // Provisional IDs are reused by the next slot.
                                worker.subtypes.clear()
                            }
                        }
                    }
                })
            })
        } finally {
            for (i in 0..count) {
                if (let Some(pool) <- pending[i]) { patch(i, pool.CommitTo(this)) }
            }
        }
    }

    func ResolveOptType(descriptor: TypeSlot, args: Array<ChirTypeId>): ChirTypeId {
        if (!readOnly) { return InternType(descriptor, args) }
        if (!args.any({ arg => ArenaIsProvisionalId(arg) })) {
            let id = LookupTypeImpl(descriptor, args)
            if (id != ARENA_INVALID_ID) { return id }
        }
        return optWorker.get().getOrThrow().Pool(this).InternLocalType(descriptor, args, None)
    }

    private func PendingBounds(id: ChirTypeId): Option<Array<ChirTypeId>> {
        let worker = optWorker.get() ?? return None
        let pool = worker.pool ?? return None
        return pool.ModalBounds(id)
    }

    func SetOptBounds(id: ChirTypeId, bounds: Array<ChirTypeId>): Unit {
        if (readOnly) { optWorker.get().getOrThrow().Pool(this).SetModalBounds(id, bounds) }
        else { SetTypeAuxiliary(id, bounds) }
    }

    private func TypeHash(descriptor: TypeSlot, args: Array<ChirTypeId>): Int64 {
        return ArenaTypeHash(descriptor, args, limit: types.size)
    }

    private func FindType(head: ChirTypeId, descriptor: TypeSlot, args: Array<ChirTypeId>): ChirTypeId {
        var id = head
        while (id != ARENA_INVALID_ID) {
            if (SameTypeKey(types[id], descriptor, args)) { return id }
            id = typeNext[id]
        }
        return ARENA_INVALID_ID
    }

    private func InternTypeLocked(descriptor: TypeSlot, args: Array<ChirTypeId>): ChirTypeId {
        let hash = TypeHash(descriptor, args)
        let head = typeHeads.get(hash) ?? ARENA_INVALID_ID
        let existing = FindType(head, descriptor, args)
        if (existing != ARENA_INVALID_ID) { return existing }
        var row = descriptor
        let span = arguments.Append(args)
        row.argStart = span.start
        row.argLen = span.len
        row.auxStart = 0
        row.auxLen = 0
        ArenaRequire(types.size < ARENA_PROVISIONAL_BIT, "arena type table exhausted")
        let id = types.Add(row)
        typeNext.Add(head)
        typeHeads[hash] = id
        return id
    }

    private func SameTypeKey(a: TypeSlot, b: TypeSlot, args: Array<ChirTypeId>): Bool {
        if (!ArenaSameTypeDescriptor(a, b) || Int64(a.argLen) != args.size) { return false }
        for (i in 0..args.size) {
            if (arguments[a.argStart + UInt32(i)] != args[i]) { return false }
        }
        return true
    }

    public func SetTypeAuxiliary(id: ChirTypeId, values: Array<ChirTypeId>): Unit {
        synchronized(mutex) {
            RequireWritable()
            SetTypeAuxiliaryLocked(id, values)
        }
    }

    private func SetTypeAuxiliaryLocked(id: ChirTypeId, values: Array<ChirTypeId>): Unit {
        var row = types[id]
        for (value in values) { ArenaIndex(value, types.size) }
        let span = auxiliaries.Append(values)
        row.auxStart = span.start
        row.auxLen = span.len
        types[id] = row
    }

    // Workers have already resolved the descriptor and ordered arguments.
    // Reuse their snapshot and bind its CHIRContext identity at the serial join.
    func CommitBodyType(ty: Type, descriptor: TypeSlot, args: Array<ChirTypeId>): (ChirTypeId, Bool) {
        synchronized(mutex) {
            RequireWritable()
            if (let Some(id) <- typeIds.get(ty.objectId)) { return (id, false) }
            var row = descriptor
            let generic = ty is GenericType
            if (generic) { row.binderId = ReserveBinderLocked() }
            let id = InternTypeLocked(row, args)
            typeIds[ty.objectId] = id
            return (id, generic)
        }
    }

    public func ImportType(ty: Type): ChirTypeId {
        synchronized(mutex) { RequireWritable(); ImportTypeLocked(ty) }
    }

    private func ImportTypeLocked(ty: Type): ChirTypeId {
        if (let Some(id) <- typeIds.get(ty.objectId)) { return id }
        var row = ArenaTypeDescriptor(ty)
        if (let Some(generic) <- (ty as GenericType)) {
            row.binderId = ReserveBinderLocked()
            row.nameId = strings.Intern(generic.GetIdentifier())
            row.auxBits = UInt64(strings.Intern(generic.GetSrcCodeIdentifier()))
        }
        let nominal = ty as CustomType
        if (let Some(custom) <- nominal) { row.defId = ReserveLegacyDefinition(custom.GetCustomTypeDef()) }
        let args = ty.GetTypeArgsRef()
        let id = InternTypeLocked(row, Array<ChirTypeId>(args.size, { i => ImportTypeLocked(args[i]) }))
        typeIds[ty.objectId] = id
        if (let Some(generic) <- (ty as GenericType)) {
            let bounds = generic.GetUpperBounds()
            SetTypeAuxiliaryLocked(id, Array<ChirTypeId>(bounds.size, { i => ImportTypeLocked(bounds[i]) }))
        }
        if (let Some(custom) <- nominal) { ImportDefinitionLocked(custom.GetCustomTypeDef()) }
        return id
    }

    public func ImportOptionalType(ty: Option<Type>): ChirTypeId {
        if (let Some(value) <- ty) { return ImportType(value) }
        return ARENA_INVALID_ID
    }

    private func ImportOptionalTypeLocked(ty: Option<Type>): ChirTypeId {
        if (let Some(value) <- ty) { return ImportTypeLocked(value) }
        return ARENA_INVALID_ID
    }

    private func StripRefs(id: ChirTypeId): ChirTypeId {
        var current = id
        while (current != ARENA_INVALID_ID && types[current].kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))) {
            let row = types[current]
            current = arguments[ArenaSpanIndex(ArenaSpan(start: row.argStart, len: row.argLen), 0, arguments.size)]
        }
        return current
    }

    func ShouldUpdateInvokeType(previous: ChirTypeId, replacement: ChirTypeId): Bool {
        if (readOnly) { return ShouldUpdateInvokeTypeImpl(previous, replacement) }
        synchronized(mutex) { ShouldUpdateInvokeTypeImpl(previous, replacement) }
    }

    private func ShouldUpdateInvokeTypeImpl(previous: ChirTypeId, replacement: ChirTypeId): Bool {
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
                    let parent = types[declIds[ArenaSpanIndex(parents, UInt32(i), declIds.size)]].defId
                    if (parent == types[updated].defId) { return false }
                    if (parent != ARENA_INVALID_ID) { pending.add(parent) }
                }
            }
        }
        return true
    }

    // Keep the decoded directory IDs used by retained bodies while publishing
    // declaration changes made by specific-part lowering.
    func RefreshCommonDeclarations(common: ChirArenaPackage, pkg: Package): Unit {
        synchronized(mutex) {
            RequireWritable()
            distinctFunctionDefinitions = true
            let published = HashSet<DefId>()
            for (def in pkg.GetAllCustomTypeDef()) {
                if (let Some(id) <- defIds.get(def.nodeId)) {
                    filledDefs.remove(id)
                    published.add(id)
                }
            }
            let removed = ArrayList<DefId>()
            for (id in common.definitions where !published.contains(id)) {
                referenceOnlyDefs.add(id)
                filledDefs.remove(id)
                removed.add(id)
            }
            for (fn in pkg.GetGlobalFunctionsRef()) {
                let id = funcIds.get(fn.nodeId) ?? continue
                let previous = funcs[id]
                if (ReadString(previous.name) != fn.GetIdentifier()) { continue }
                let defined = fn.IsFuncWithBody() || common.HasBody(id)
                var row = previous
                row.owner = ARENA_INVALID_ID
                funcs[id] = row
                FillFunctionDecl(fn, id, ImportOptionalTypeLocked(fn.GetType()), defined)
                let key = ArenaFunctionSymbol(SymbolKey(fn.GetPackageName(), fn.GetIdentifier(), fn.GetRawMangledName()),
                    funcs[id].signature)
                funcSymbols[key] = id
            }
            for (global in pkg.GetGlobalVarsRef()) {
                let id = globalIds.get(global.nodeId) ?? continue
                if (ReadString(globals[id].name) != global.GetIdentifier()) { continue }
                FillGlobalDecl(global, id)
                globalSymbols[SymbolKey(global.GetPackageName(), global.GetIdentifier(), global.GetRawMangledName())] = id
            }
            ImportPackageDecls(pkg, distinctDefinitions: true)
            // An extend removed by CJMP merging still needs a directory slot
            // when a retained declaration refers to it.
            for (id in removed where !filledDefs.contains(id)) { defs[id] = DefSlot() }
        }
    }

    public func ImportPackageDecls(pkg: Package, distinctDefinitions!: Bool = false): Unit {
        synchronized(mutex) {
            RequireWritable()
            if (distinctDefinitions) { distinctFunctionDefinitions = true }
            let declarations = pkg.GetAllCustomTypeDef()
            for (def in declarations) { referenceOnlyDefs.remove(ReserveLegacyDefinition(def)) }
            for (def in declarations) { ImportDefinitionLocked(def) }
            for (fn in pkg.GetGlobalFunctionsRef()) { ImportFunctionDeclLocked(fn) }
            for (global in pkg.GetGlobalVarsRef()) { ImportGlobalLocked(global) }
            packageInitFuncId = if (let Some(fn) <- pkg.GetPackageInitFunc()) { ImportFunctionDeclLocked(fn) }
                else { ARENA_INVALID_ID }
            packageLiteralInitFuncId = if (let Some(fn) <- pkg.GetPackageLiteralInitFunc()) { ImportFunctionDeclLocked(fn) }
                else { ARENA_INVALID_ID }
        }
    }

    public func ImportConstant(literal: LiteralValue): ConstId {
        synchronized(mutex) { RequireWritable(); ImportConstantLocked(literal) }
    }

    private func ImportConstantLocked(literal: LiteralValue): ConstId {
        if (let Some(id) <- constIds.get(literal.nodeId)) { return id }
        var row = ConstSlot()
        row.typeId = ImportOptionalTypeLocked(literal.GetType())
        row.kind = UInt8(LiteralKindIndex(literal.literalKind))
        row.bits = ArenaLiteralBits(literal, { value => strings.Intern(value) })
        let id = InternConstantLocked(row)
        constIds[literal.nodeId] = id
        return id
    }

    public func InternConstant(row: ConstSlot): ConstId {
        synchronized(mutex) { RequireWritable(); InternConstantLocked(row) }
    }

    private func InternConstantLocked(row: ConstSlot): ConstId {
        let hash = ArenaConstantHash(row)
        let head = constantHeads.get(hash) ?? ARENA_INVALID_ID
        let existing = FindConstant(row, head)
        if (existing != ARENA_INVALID_ID) { return existing }
        ArenaRequire(constants.size < ARENA_PROVISIONAL_BIT, "arena constant table exhausted")
        let id = constants.Add(row)
        constantNext.Add(head)
        constantHeads[hash] = id
        return id
    }

    func LookupConstant(row: ConstSlot): ConstId {
        if (readOnly) { return FindConstant(row, constantHeads.get(ArenaConstantHash(row)) ?? ARENA_INVALID_ID) }
        synchronized(mutex) { FindConstant(row, constantHeads.get(ArenaConstantHash(row)) ?? ARENA_INVALID_ID) }
    }

    private func FindConstant(row: ConstSlot, head: ConstId): ConstId {
        var id = head
        while (id != ARENA_INVALID_ID) {
            if (ArenaSameConstant(constants[id], row)) { return id }
            id = constantNext[id]
        }
        return ARENA_INVALID_ID
    }

    func LookupType(row: TypeSlot, args: Array<ChirTypeId>): ChirTypeId {
        if (!readOnly) { synchronized(mutex) { return LookupTypeImpl(row, args) } }
        return LookupTypeImpl(row, args)
    }

    private func LookupTypeImpl(row: TypeSlot, args: Array<ChirTypeId>): ChirTypeId {
        return FindType(typeHeads.get(TypeHash(row, args)) ?? ARENA_INVALID_ID, row, args)
    }

    private func SymbolKey(pkg: String, name: String, linkageName: String): UInt64 {
        let symbol = if (linkageName.isEmpty()) { name } else { linkageName }
        return (UInt64(strings.Intern(pkg)) << 32) | UInt64(strings.Intern(symbol))
    }

    public func ImportFunctionDecl(fn: Function): FuncId {
        synchronized(mutex) { RequireWritable(); ImportFunctionDeclLocked(fn) }
    }

    private func ImportFunctionDeclLocked(fn: Function): FuncId {
        if (let Some(id) <- funcIds.get(fn.nodeId)) { return id }
        let signature = ImportOptionalTypeLocked(fn.GetType())
        // Importing a signature can visit a nominal definition and its methods.
        if (let Some(id) <- funcIds.get(fn.nodeId)) { return id }
        let key = ArenaFunctionSymbol(SymbolKey(fn.GetPackageName(), fn.GetIdentifier(), fn.GetRawMangledName()),
            signature)
        let defined = fn.IsFuncWithBody()
        var id = funcSymbols.get(key) ?? ARENA_INVALID_ID
        if (id == ARENA_INVALID_ID) {
            id = funcs.Add(FuncSlot())
            funcSymbols[key] = id
        } else if (distinctFunctionDefinitions && defined && funcs[id].defined) {
            id = funcs.Add(FuncSlot())
        } else if (funcs[id].defined || (!defined && (fn.GetNumOfParams() == 0 || funcs[id].defaultHelpers.len != 0))) {
            funcIds[fn.nodeId] = id
            return id
        }
        funcIds[fn.nodeId] = id
        FillFunctionDecl(fn, id, signature, defined)
        return id
    }

    private func FillFunctionDecl(fn: Function, id: FuncId, signature: ChirTypeId, defined: Bool): Unit {
        var row = FuncSlot()
        row.owner = funcs[id].owner
        row.defined = defined
        row.signature = signature
        funcs[id] = row

        let attrs = fn.SnapshotAttrs()
        row.attrBits = attrs.GetRawAttrs()
        row.attrHigh = attrs.GetHiAttrs()
        if (let Some(sig) <- fn.GetOverrideSrcFuncType()) { row.sourceSignature = ImportTypeLocked(sig) }
        row.name = strings.Intern(fn.GetIdentifier())
        row.sourceName = strings.Intern(fn.GetSrcCodeIdentifier())
        row.linkageName = strings.Intern(fn.GetRawMangledName())
        row.packageName = strings.Intern(fn.GetPackageName())
        row.kind = UInt8(FuncKindIndex(fn.GetFuncKind()))
        row.linkage = UInt8(LinkageToInt(fn.GetLinkage()))
        row.isCFFIWrapper = fn.IsCFFIWrapper()
        row.propLoc = functionLocations.Encode(fn.GetPropLocation())
        if (let Some(owner) <- fn.GetParentCustomTypeDef()) { row.owner = ImportDefinitionLocked(owner) }
        if (let Some(decl) <- fn.GetGenericDecl()) { row.genericDecl = ImportFunctionDeclLocked(decl) }
        row.genericParams = ImportGenericParams(fn.GetGenericTypeParams())
        let params = fn.GetParams()
        row.defaultHelpers = declIds.Append(Array<FuncId>(params.size, { i => ImportDefaultHelper(params[i]) }))
        funcs[id] = row
    }

    private func ImportDefaultHelper(param: Parameter): FuncId {
        if ((let Some(value) <- param.paramDftValFunc) && (let Some(fn) <- (value as Function))) {
            return ImportFunctionDeclLocked(fn)
        }
        return ARENA_INVALID_ID
    }

    private func ImportGenericParams(params: ArrayList<GenericType>): ArenaSpan {
        return declIds.Append(Array<ChirTypeId>(params.size, { i => ImportType(params[i]) }))
    }

    public func ImportGlobal(global: GlobalVar): GlobalId {
        synchronized(mutex) { RequireWritable(); ImportGlobalLocked(global) }
    }

    private func ImportGlobalLocked(global: GlobalVar): GlobalId {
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
        FillGlobalDecl(global, id)
        return id
    }

    private func FillGlobalDecl(global: GlobalVar, id: GlobalId): Unit {
        var row = GlobalSlot()
        let attrs = global.SnapshotAttrs()
        row.attrBits = attrs.GetRawAttrs()
        row.attrHigh = attrs.GetHiAttrs()
        row.typeId = ImportOptionalTypeLocked(global.GetType())
        row.name = strings.Intern(global.GetIdentifier())
        row.sourceName = strings.Intern(global.GetSrcCodeIdentifier())
        row.linkageName = strings.Intern(global.GetRawMangledName())
        row.packageName = strings.Intern(global.GetPackageName())
        row.linkage = UInt8(LinkageToInt(global.GetLinkage()))
        if (let Some(owner) <- global.GetParentCustomTypeDef()) { row.owner = ImportDefinitionLocked(owner) }
        if (let Some(value) <- global.GetInitializer()) {
            row.initializerKind = 1
            row.initializer = ImportConstantLocked(value)
        } else if (let Some(fn) <- global.GetInitFunc()) {
            row.initializerKind = 2
            row.initializer = ImportFunctionDeclLocked(fn)
        }
        globals[id] = row
    }

    public func AddFunction(row: FuncSlot): FuncId {
        synchronized(mutex) { RequireWritable(); funcs.Add(row) }
    }

    public func SetFunction(id: FuncId, row: FuncSlot): Unit {
        synchronized(mutex) { RequireWritable(); funcs[id] = row }
    }

    public func AddGlobal(row: GlobalSlot): GlobalId {
        synchronized(mutex) { RequireWritable(); globals.Add(row) }
    }

    public func SetGlobal(id: GlobalId, row: GlobalSlot): Unit {
        synchronized(mutex) { RequireWritable(); globals[id] = row }
    }

    public func AddMember(row: ArenaMemberSlot): UInt32 {
        synchronized(mutex) { RequireWritable(); members.Add(row) }
    }

    public func AddVTable(row: ArenaVTableSlot): UInt32 {
        synchronized(mutex) { RequireWritable(); vtables.Add(row) }
    }

    public func AddVirtualMethod(row: ArenaVirtualMethodSlot): UInt32 {
        synchronized(mutex) { RequireWritable(); virtualMethods.Add(row) }
    }

    public func ReserveDefinition(row: DefSlot): DefId {
        synchronized(mutex) { RequireWritable(); defs.Add(row) }
    }

    public func SetDefinition(id: DefId, row: DefSlot): Unit {
        synchronized(mutex) { RequireWritable(); defs[id] = row }
    }

    public func StoreDeclarationIds(ids: Array<UInt32>): ArenaSpan {
        synchronized(mutex) { RequireWritable(); declIds.Append(ids) }
    }

    public func SetPackageInitFuncIds(initFunc: FuncId, literalInit: FuncId): Unit {
        synchronized(mutex) {
            RequireWritable()
            if (initFunc != ARENA_INVALID_ID) { ArenaIndex(initFunc, funcs.size) }
            if (literalInit != ARENA_INVALID_ID) { ArenaIndex(literalInit, funcs.size) }
            packageInitFuncId = initFunc
            packageLiteralInitFuncId = literalInit
        }
    }

    public func UpdateDefVTable(def: DefId, tables: Array<UInt32>): Unit {
        synchronized(mutex) {
            RequireWritable()
            var row = defs[def]
            for (table in tables) { ArenaIndex(table, vtables.size) }
            row.vtables = declIds.Append(tables)
            defs[def] = row
        }
    }

    public func AddDefMethod(def: DefId, method: FuncId): Unit {
        synchronized(mutex) {
            RequireWritable()
            var row = defs[def]
            ArenaIndex(method, funcs.size)
            let previous = row.methods
            let ids = Array<FuncId>(Int64(previous.len) + 1, { i =>
                if (i == Int64(previous.len)) { method } else { declIds[previous.start + UInt32(i)] }
            })
            row.methods = declIds.Append(ids)
            defs[def] = row
        }
    }

    public func UpdateMemberType(member: UInt32, typeId: ChirTypeId): Unit {
        synchronized(mutex) {
            RequireWritable()
            ArenaIndex(typeId, types.size)
            var row = members[member]
            row.typeId = typeId
            members[member] = row
        }
    }

    // Package import prepares these entries in source order, then gives body
    // workers read-only access until every worker joins.
    func PreparedType(ty: Type): ChirTypeId { typeIds.get(ty.objectId).getOrThrow() }
    func PreparedFunction(fn: Function): FuncId { funcIds.get(fn.nodeId).getOrThrow() }
    func PreparedGlobal(global: GlobalVar): GlobalId { globalIds.get(global.nodeId).getOrThrow() }
    func PreparedConstant(literal: LiteralValue): ConstId { constIds.get(literal.nodeId).getOrThrow() }

    func BindProjectedTypes(handles: Array<Type>): Unit {
        synchronized(mutex) {
            RequireWritable()
            for (i in 0..handles.size) {
                let key = handles[i].objectId
                if (!typeIds.contains(key)) { typeIds[key] = UInt32(i) }
            }
        }
    }

    public func BoundType(ty: Type): Option<ChirTypeId> {
        if (readOnly) { return typeIds.get(ty.objectId) }
        synchronized(mutex) { typeIds.get(ty.objectId) }
    }
    func IsReferenceOnlyDefinition(id: DefId): Bool {
        if (readOnly) { return referenceOnlyDefs.contains(id) }
        synchronized(mutex) { referenceOnlyDefs.contains(id) }
    }
    public func BoundDefinition(def: CustomTypeDef): Option<DefId> {
        if (readOnly) { return defIds.get(def.nodeId) }
        synchronized(mutex) { defIds.get(def.nodeId) }
    }
    public func BoundFunction(fn: Function): Option<FuncId> {
        if (readOnly) { return funcIds.get(fn.nodeId) }
        synchronized(mutex) { funcIds.get(fn.nodeId) }
    }
    public func BoundGlobal(global: GlobalVar): Option<GlobalId> {
        if (readOnly) { return globalIds.get(global.nodeId) }
        synchronized(mutex) { globalIds.get(global.nodeId) }
    }

    // Projected declarations already have directory entries. Bind their identities
    // before a consumer can recursively import their signatures or members.
    public func BindFunctionShell(fn: Function, id: FuncId): Unit {
        synchronized(mutex) {
            RequireWritable()
            ArenaIndex(id, funcs.size)
            BindShellId(funcIds, fn.nodeId, id)
        }
    }

    public func BindGlobalShell(global: GlobalVar, id: GlobalId): Unit {
        synchronized(mutex) {
            RequireWritable()
            ArenaIndex(id, globals.size)
            BindShellId(globalIds, global.nodeId, id)
        }
    }

    public func BindDefShell(def: CustomTypeDef, id: DefId): Unit {
        synchronized(mutex) {
            RequireWritable()
            ArenaIndex(id, defs.size)
            BindShellId(defIds, def.nodeId, id)
            filledDefs.add(id)
        }
    }

    public func BindGenericType(ty: GenericType, id: ChirTypeId): Unit {
        synchronized(mutex) {
            RequireWritable()
            ArenaRequire(types[id].kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)), "expected generic type slot")
            BindShellId(typeIds, ty.objectId, id)
        }
    }

    private func BindShellId(ids: HashMap<Int64, UInt32>, objectId: Int64, id: UInt32): Unit {
        if (let Some(existing) <- ids.get(objectId) && existing != id) {
            throw IllegalStateException("shell already bound to arena ID ${existing}, cannot bind to ${id}")
        }
        ids[objectId] = id
    }

    private func ReserveLegacyDefinition(def: CustomTypeDef): DefId {
        if (let Some(id) <- defIds.get(def.nodeId)) { return id }
        var row = DefSlot()
        row.kind = UInt8(CustomDefKindIndex(def.GetCustomKind()))
        row.name = strings.Intern(def.GetIdentifier())
        row.sourceName = strings.Intern(def.GetSrcCodeIdentifier())
        row.packageName = strings.Intern(def.GetPackageName())
        let id = defs.Add(row)
        defIds[def.nodeId] = id
        referenceOnlyDefs.add(id)
        return id
    }

    public func ImportDefinition(def: CustomTypeDef): DefId {
        synchronized(mutex) { RequireWritable(); ImportDefinitionLocked(def) }
    }

    private func ImportDefinitionLocked(def: CustomTypeDef): DefId {
        let id = ReserveLegacyDefinition(def)
        if (filledDefs.contains(id)) { return id }
        filledDefs.add(id)
        var row = defs[id]
        let attrs = def.SnapshotAttrs()
        row.attrBits = attrs.GetRawAttrs()
        row.attrHigh = attrs.GetHiAttrs()
        row.typeId = ImportOptionalTypeLocked(def.GetType())
        row.genericParams = ImportGenericParams(def.GetGenericTypeParamsOrStored())
        if (let Some(decl) <- def.GetGenericDecl()) { row.genericDecl = ImportDefinitionLocked(decl) }
        if (let Some(initFn) <- def.GetVarInitializationFunc()) { row.initializer = ImportFunctionDeclLocked(initFn) }
        if (let Some(cls) <- (def as ClassDef)) {
            row.isInterface = cls.IsInterface()
            if (let Some(parent) <- cls.GetSuperClassTy()) { row.superClass = ImportTypeLocked(parent) }
        }
        if (def is ExtendDef) { row.extendedType = row.typeId }
        let parentTypes = def.GetSuperTypesInCurDef()
        row.parents = declIds.Append(Array<ChirTypeId>(parentTypes.size, { i => ImportTypeLocked(parentTypes[i]) }))
        let interfaces = ArrayList<ChirTypeId>()
        for (extension in def.GetExtends()) {
            for (interfaceType in extension.GetImplementedInterfaceTys()) { interfaces.add(ImportTypeLocked(interfaceType)) }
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
        row.staticMembers = declIds.Append(Array<GlobalId>(staticMembers.size, { i => ImportGlobalLocked(staticMembers[i]) }))
        let methods = def.GetMethods()
        row.methods = declIds.Append(Array<FuncId>(methods.size, { i => ImportFunctionDeclLocked(methods[i]) }))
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
        if (let Some(signature) <- ctor.funcType) { row.signature = ImportTypeLocked(signature) }
        let payload = ctor.payloadTypes
        row.payloadTypes = declIds.Append(Array<ChirTypeId>(payload.size, { i => ImportTypeLocked(payload[i]) }))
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
        return constructors.Add(row)
    }

    private func ImportMember(member: MemberVarInfo): UInt32 {
        var row = ArenaMemberSlot()
        row.typeId = ImportTypeLocked(member.ty)
        row.name = strings.Intern(member.name)
        row.linkageName = strings.Intern(member.rawMangledName)
        let attrs = member.attributeInfo.GetBits()
        row.attrBits = attrs.GetRawAttrs()
        row.attrHigh = attrs.GetHiAttrs()
        if (let Some(fn) <- member.initializerFunc) { row.initializer = ImportFunctionDeclLocked(fn) }
        if (let Some(owner) <- member.outerDef) { row.owner = ImportDefinitionLocked(owner) }
        return members.Add(row)
    }

    private func ImportVTable(table: VTableInType): UInt32 {
        var row = ArenaVTableSlot()
        if (let Some(parent) <- table.GetSrcParentType()) { row.parent = ImportTypeLocked(parent) }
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
        row.signature = ImportTypeLocked(method.GetMethodSigType())
        row.originalType = ImportTypeLocked(method.GetOriginalFuncType())
        row.parent = ImportTypeLocked(method.GetInstParentType())
        row.returnType = ImportTypeLocked(method.GetMethodInstRetType())
        if (let Some(fn) <- method.GetVirtualMethod()) { row.implementation = ImportFunctionDeclLocked(fn) }
        row.genericParams = ImportGenericParams(method.GetGenericTypeParams())
        return virtualMethods.Add(row)
    }
}

func ArenaTypeDescriptor(ty: Type): TypeSlot {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(ty.GetTypeKind()))
    row.modal = UInt8(ty.GetModalInfo().HashIndex())
    if (let Some(fn) <- (ty as FuncType)) {
        row.flags = (if (fn.HasVarArg()) { 1u16 } else { 0u16 }) | (if (fn.IsCFunc()) { 2u16 } else { 0u16 })
    }
    if (let Some(array) <- (ty as RawArrayType)) { row.auxBits = array.GetDims() }
    if (let Some(array) <- (ty as VArrayType)) { row.auxBits = array.GetSize() }
    return row
}

func ArenaLiteralBits(literal: LiteralValue, intern: (String) -> StrId): UInt64 {
    return match (literal) {
        case value: BoolLiteral => if (value.GetVal()) { 1u64 } else { 0u64 }
        case value: IntLiteral => value.GetUnsignedVal()
        case value: FloatLiteral => value.GetVal().toBits()
        case value: RuneLiteral => UInt64(UInt32(value.GetVal()))
        case value: StringLiteral => UInt64(intern(value.GetVal()))
        case _ => 0u64
    }
}

func ArenaConstantHash(row: ConstSlot): Int64 {
    HashCombine(HashCombine(Int64(row.kind), Int64(row.typeId)), row.bits.hashCode())
}

func ArenaSameConstant(a: ConstSlot, b: ConstSlot): Bool {
    a.kind == b.kind && a.typeId == b.typeId && a.bits == b.bits
}

func ArenaTypeHash(descriptor: TypeSlot, args: Array<ChirTypeId>, limit!: UInt32 = ARENA_INVALID_ID): Int64 {
    var hash = HashCombine(Int64(descriptor.kind), Int64(descriptor.modal))
    hash = HashCombine(hash, Int64(descriptor.flags))
    hash = HashCombine(hash, descriptor.auxBits.hashCode())
    hash = HashCombine(hash, Int64(descriptor.defId))
    hash = HashCombine(hash, Int64(descriptor.binderId))
    hash = HashCombine(hash, Int64(descriptor.nameId))
    for (arg in args) {
        ArenaIndex(arg, limit)
        hash = HashCombine(hash, Int64(arg))
    }
    return hash
}

func ArenaSameTypeDescriptor(a: TypeSlot, b: TypeSlot): Bool {
    a.kind == b.kind && a.modal == b.modal && a.flags == b.flags && a.auxBits == b.auxBits &&
        a.defId == b.defId && a.binderId == b.binderId && a.nameId == b.nameId
}

private let arenaWireTypeKinds = [
    TypeKind.TYPE_INVALID, TypeKind.TYPE_INT8, TypeKind.TYPE_INT16, TypeKind.TYPE_INT32,
    TypeKind.TYPE_INT64, TypeKind.TYPE_INT_NATIVE, TypeKind.TYPE_UINT8, TypeKind.TYPE_UINT16,
    TypeKind.TYPE_UINT32, TypeKind.TYPE_UINT64, TypeKind.TYPE_UINT_NATIVE, TypeKind.TYPE_FLOAT16,
    TypeKind.TYPE_FLOAT32, TypeKind.TYPE_FLOAT64, TypeKind.TYPE_RUNE, TypeKind.TYPE_BOOLEAN,
    TypeKind.TYPE_UNIT, TypeKind.TYPE_NOTHING, TypeKind.TYPE_VOID, TypeKind.TYPE_TUPLE,
    TypeKind.TYPE_STRUCT, TypeKind.TYPE_ENUM, TypeKind.TYPE_FUNC, TypeKind.TYPE_CLASS,
    TypeKind.TYPE_RAWARRAY, TypeKind.TYPE_VARRAY, TypeKind.TYPE_CPOINTER, TypeKind.TYPE_CSTRING,
    TypeKind.TYPE_GENERIC, TypeKind.TYPE_REFTYPE, TypeKind.TYPE_BOXTYPE, TypeKind.TYPE_THIS
]

func ArenaWireTypeKind(index: UInt8): TypeKind {
    return arenaWireTypeKinds[ArenaIndex(UInt32(index), UInt32(arenaWireTypeKinds.size))]
}

func ArenaOptWithModal(types: ChirTypeArena, id: ChirTypeId, modal: UInt8): ChirTypeId {
    if (id == ARENA_INVALID_ID) { return id }
    var row = types.ReadType(id)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE)) ||
        row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_BOXTYPE))) {
        let inner = types.TypeArgument(id, 0)
        let updated = ArenaOptWithModal(types, inner, modal)
        return if (updated == inner) { id } else { types.ResolveOptType(row, [updated]) }
    }
    if (row.modal == modal) { return id }
    let args = Array<ChirTypeId>(Int64(row.argLen), { i => types.TypeArgument(id, UInt32(i)) })
    row.modal = modal
    let interned = types.ResolveOptType(row, args)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)) && row.auxLen != 0 &&
        types.ReadType(interned).auxLen == 0) {
        types.SetOptBounds(interned, Array<ChirTypeId>(Int64(row.auxLen), { i =>
            types.TypeAuxiliary(id, UInt32(i))
        }))
    }
    return interned
}

func ArenaOptSameTypeIgnoringModal(types: ChirTypeReader, a: ChirTypeId, b: ChirTypeId): Bool {
    if (a == b) { return true }
    if (a == ARENA_INVALID_ID || b == ARENA_INVALID_ID) { return false }
    let left = types.ReadType(a)
    let right = types.ReadType(b)
    if (left.kind != right.kind || left.defId != right.defId || left.flags != right.flags ||
        left.auxBits != right.auxBits || left.argLen != right.argLen) { return false }
    if (left.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) {
        let same = if (left.nameId != ARENA_INVALID_ID || right.nameId != ARENA_INVALID_ID) {
            left.nameId == right.nameId
        } else {
            left.binderId == right.binderId
        }
        if (!same) { return false }
    }
    for (i in 0..left.argLen) {
        if (!ArenaOptSameTypeIgnoringModal(types, types.TypeArgument(a, i), types.TypeArgument(b, i))) {
            return false
        }
    }
    return true
}

func ArenaOptSameType(types: ChirTypeReader, a: ChirTypeId, b: ChirTypeId): Bool {
    if (a == b) { return true }
    if (a == ARENA_INVALID_ID || b == ARENA_INVALID_ID) { return false }
    let left = types.ReadType(a)
    var right = types.ReadType(b)
    // Importing a modal variant and applying its modal during substitution can
    // produce separate binders for the same named generic.
    if (left.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)) && left.nameId != ARENA_INVALID_ID) {
        right.binderId = left.binderId
    }
    if (!ArenaSameTypeDescriptor(left, right) || left.argLen != right.argLen) { return false }
    for (i in 0..left.argLen) {
        if (!ArenaOptSameType(types, types.TypeArgument(a, i), types.TypeArgument(b, i))) { return false }
    }
    return true
}

func ArenaOptSubstitute(types: ChirTypeArena, id: ChirTypeId, bindings: HashMap<ChirTypeId, ChirTypeId>): ChirTypeId {
    if (id == ARENA_INVALID_ID || bindings.isEmpty()) { return id }
    if (let Some(mapped) <- bindings.get(id)) { return mapped }
    let row = types.ReadType(id)
    if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)) && row.nameId != ARENA_INVALID_ID) {
        var fallback = ARENA_INVALID_ID
        for ((from, to) in bindings) {
            let candidate = types.ReadType(from)
            if (candidate.kind == row.kind && candidate.nameId == row.nameId && candidate.auxBits == row.auxBits) {
                if (candidate.modal == 0) {
                    return if (row.modal != 0) { ArenaOptWithModal(types, to, row.modal) } else { to }
                }
                if (fallback == ARENA_INVALID_ID) { fallback = to }
            }
        }
        if (fallback != ARENA_INVALID_ID) {
            return if (row.modal != 0) { ArenaOptWithModal(types, fallback, row.modal) } else { fallback }
        }
    }
    if (row.argLen == 0) { return id }
    let args = Array<ChirTypeId>(Int64(row.argLen), { i =>
        ArenaOptSubstitute(types, types.TypeArgument(id, UInt32(i)), bindings)
    })
    for (i in 0..row.argLen) {
        if (args[Int64(i)] != types.TypeArgument(id, i)) { return types.ResolveOptType(row, args) }
    }
    return id
}
