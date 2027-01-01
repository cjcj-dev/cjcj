package cjcj::chir

import std.collection.*
import std.sync.{AtomicInt64, Mutex}

// One worker handles a sequence of ordered slots. A miss creates a pool
// for just that slot, so the scheduler never determines committed type IDs.
private class ArenaOptTypeWorker {
    var pool: Option<ArenaLocalInternPool> = None
    let subtypes = HashMap<UInt64, Bool>()
    let vtableAncestors = HashMap<ChirTypeId, ArrayList<ChirTypeId>>()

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

    public func Lookup(value: String): Option<StrId> {
        if (phase.readOnly) { return ids.get(value) }
        synchronized(mutex) { ids.get(value) }
    }

    public func Read(id: StrId): String {
        if (phase.readOnly) { return strings[ArenaIndex(id, UInt32(strings.size))] }
        synchronized(mutex) { strings[ArenaIndex(id, UInt32(strings.size))] }
    }

    func Clone(newPhase: ChirTypeReadPhase): ChirStringTable {
        synchronized(mutex) {
            let copy = ChirStringTable(newPhase)
            copy.strings.add(all: strings)
            for ((k, v) in ids) { copy.ids[k] = v }
            return copy
        }
    }
}

public const CLOSURE_ADAPTER_NONE: UInt8 = 0
public const CLOSURE_ADAPTER_SLOW_WRAPPER: UInt8 = 1
public const CLOSURE_ADAPTER_FACTORY: UInt8 = 2

public const CFFI_WRAPPER_NONE: UInt8 = 0
public const CFFI_WRAPPER_PUBLIC_STUB: UInt8 = 1
public const CFFI_WRAPPER_PKG_WRAPPER: UInt8 = 2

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
    public var cffiWrapperKind: UInt8 = CFFI_WRAPPER_NONE
    public var closureAdapterKind: UInt8 = CLOSURE_ADAPTER_NONE
    public var isAnnoInit: Bool = false
    public var isClosureConversionFunc: Bool = false
    public var isStaticInit: Bool = false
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

func ArenaDescriptor(kind: TypeKind, defId!: DefId = ARENA_INVALID_ID, bits!: UInt64 = 0): TypeSlot {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(kind))
    row.defId = defId
    row.auxBits = bits
    return row
}

private func ArenaLiteral(kind: LiteralKind, ty: ChirTypeId, bits: UInt64): ConstSlot {
    var row = ConstSlot()
    row.kind = UInt8(LiteralKindIndex(kind))
    row.typeId = ty
    row.bits = bits
    return row
}

// Declarations intern directly. Body workers resolve against the frozen prefix
// first, then assign provisional IDs in their own pool.
public abstract class ChirTypeInterner <: ChirTypeReader {
    protected init() {}

    public func ResolveOptType(descriptor: TypeSlot, args: Array<ChirTypeId>): ChirTypeId
    public func InternString(value: String): StrId
    public func InternConstant(row: ConstSlot): ConstId
    public func InternGenericType(name: String, sourceName: String): ChirTypeId
    public func SetGenericBounds(id: ChirTypeId, bounds: Array<ChirTypeId>): Unit

    public func WithModal(id: ChirTypeId, modal: UInt8): ChirTypeId { ArenaOptWithModal(this, id, modal) }
    public func GetBuiltinTy(kind: TypeKind): ChirTypeId { ResolveOptType(ArenaDescriptor(kind), []) }
    public func GetUnitTy(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_UNIT) }
    public func GetBoolTy(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_BOOLEAN) }
    public func GetNothingTy(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_NOTHING) }
    public func GetInt8Ty(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_INT8) }
    public func GetInt16Ty(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_INT16) }
    public func GetInt32Ty(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_INT32) }
    public func GetInt64Ty(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_INT64) }
    public func GetIntNativeTy(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_INT_NATIVE) }
    public func GetUInt8Ty(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_UINT8) }
    public func GetUInt16Ty(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_UINT16) }
    public func GetUInt32Ty(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_UINT32) }
    public func GetUInt64Ty(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_UINT64) }
    public func GetUIntNativeTy(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_UINT_NATIVE) }
    public func GetFloat16Ty(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_FLOAT16) }
    public func GetFloat32Ty(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_FLOAT32) }
    public func GetFloat64Ty(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_FLOAT64) }
    public func GetRuneTy(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_RUNE) }
    public func GetCStringTy(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_CSTRING) }
    public func GetVoidTy(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_VOID) }
    public func GetThisTy(): ChirTypeId { GetBuiltinTy(TypeKind.TYPE_THIS) }

    public func GetRefTy(base: ChirTypeId): ChirTypeId { ResolveOptType(ArenaDescriptor(TypeKind.TYPE_REFTYPE), [base]) }
    public func GetBoxTy(base: ChirTypeId): ChirTypeId { ResolveOptType(ArenaDescriptor(TypeKind.TYPE_BOXTYPE), [base]) }
    public func GetCPointerTy(elem: ChirTypeId): ChirTypeId {
        ResolveOptType(ArenaDescriptor(TypeKind.TYPE_CPOINTER), [elem])
    }

    public func GetTupleTy(elems: Array<ChirTypeId>): ChirTypeId {
        ResolveOptType(ArenaDescriptor(TypeKind.TYPE_TUPLE), elems)
    }

    public func GetRawArrayTy(elem: ChirTypeId, dims: UInt64): ChirTypeId {
        ResolveOptType(ArenaDescriptor(TypeKind.TYPE_RAWARRAY, bits: dims), [elem])
    }

    public func GetVArrayTy(elem: ChirTypeId, size: UInt64): ChirTypeId {
        ResolveOptType(ArenaDescriptor(TypeKind.TYPE_VARRAY, bits: size), [elem])
    }

    public func GetClassTy(defId: DefId, typeArgs: Array<ChirTypeId>): ChirTypeId {
        ResolveOptType(ArenaDescriptor(TypeKind.TYPE_CLASS, defId: defId), typeArgs)
    }

    public func GetStructTy(defId: DefId, typeArgs: Array<ChirTypeId>): ChirTypeId {
        ResolveOptType(ArenaDescriptor(TypeKind.TYPE_STRUCT, defId: defId), typeArgs)
    }

    public func GetEnumTy(defId: DefId, typeArgs: Array<ChirTypeId>): ChirTypeId {
        ResolveOptType(ArenaDescriptor(TypeKind.TYPE_ENUM, defId: defId), typeArgs)
    }

    public func GetFuncTy(paramTypes: Array<ChirTypeId>, retType: ChirTypeId, isCFunc!: Bool = false,
        hasVarArg!: Bool = false): ChirTypeId {
        var row = ArenaDescriptor(TypeKind.TYPE_FUNC)
        row.flags = (if (hasVarArg) { 1u16 } else { 0u16 }) | (if (isCFunc) { 2u16 } else { 0u16 })
        return ResolveOptType(row, paramTypes.concat([retType]))
    }

    public func InternIntConstant(ty: ChirTypeId, value: Int64): ConstId {
        let bits = if (value < 0) { UInt64(value - Int64.Min) + 0x8000000000000000u64 } else { UInt64(value) }
        InternUIntConstant(ty, bits)
    }

    public func InternUIntConstant(ty: ChirTypeId, value: UInt64): ConstId {
        InternConstant(ArenaLiteral(LiteralKind.INT, ty, value))
    }

    public func InternFloatConstant(ty: ChirTypeId, value: Float64): ConstId {
        InternConstant(ArenaLiteral(LiteralKind.FLOAT, ty, value.toBits()))
    }

    public func InternBoolConstant(ty: ChirTypeId, value: Bool): ConstId {
        InternConstant(ArenaLiteral(LiteralKind.BOOL, ty, if (value) { 1u64 } else { 0u64 }))
    }

    public func InternRuneConstant(ty: ChirTypeId, value: Rune): ConstId {
        InternConstant(ArenaLiteral(LiteralKind.RUNE, ty, UInt64(UInt32(value))))
    }

    public func InternStringConstant(ty: ChirTypeId, value: String): ConstId {
        InternConstant(ArenaLiteral(LiteralKind.STRING, ty, UInt64(InternString(value))))
    }

    public func InternUnitConstant(ty: ChirTypeId): ConstId { InternConstant(ArenaLiteral(LiteralKind.UNIT, ty, 0)) }
    public func InternNullConstant(ty: ChirTypeId): ConstId { InternConstant(ArenaLiteral(LiteralKind.NULL, ty, 0)) }
}

// Collects one definition's methods so its immutable span is written once. A span
// that was already read keeps its contents: later publications either fill the
// unused tail of the builder's own region or move to a larger region.
class DefMethodBuilder {
    let ids = ArrayList<FuncId>()
    var span: ArenaSpan
    private var capacity: UInt32

    init(previous: ArenaSpan, declIds: ArenaBuffer<UInt32>) {
        span = previous
        capacity = previous.len
        for (i in 0..previous.len) { ids.add(declIds[previous.start + i]) }
    }

    func Holds(methods: ArenaSpan): Bool {
        methods.start == span.start && methods.len == span.len && Int64(methods.len) == ids.size
    }

    func Publish(declIds: ArenaBuffer<UInt32>): ArenaSpan {
        let size = UInt32(ids.size)
        var first = span.len
        var start = span.start
        if (size > capacity) {
            // The usual single publication is exact; only repeated ones reserve slack.
            capacity = if (span.len == 0) { size } else { max(size, span.len * 2) }
            start = declIds.Reserve(capacity)
            first = 0
        }
        for (i in first..size) { declIds[start + i] = ids[Int64(i)] }
        span = ArenaSpan(start: start, len: size)
        return span
    }
}

// Public Intern* operations deduplicate under the lock. New IDs follow insertion order.
public class ChirTypeArena <: ChirTypeInterner {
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
    private let phase: ChirTypeReadPhase
    private prop readOnly: Bool { get() { phase.readOnly } }
    private let mutex = Mutex()
    public let strings: ChirStringTable
    private var types = ArenaBuffer<TypeSlot>(TypeSlot())
    private var arguments = ArenaBuffer<ChirTypeId>(ARENA_INVALID_ID)
    private var auxiliaries = ArenaBuffer<ChirTypeId>(ARENA_INVALID_ID)
    private let typeHeads = HashMap<Int64, ChirTypeId>()
    private var typeNext = ArenaBuffer<ChirTypeId>(ARENA_INVALID_ID)
    private let genericTypes = HashMap<StrId, ChirTypeId>()
    private var binderCount: UInt32 = 0

    private var funcs = ArenaBuffer<FuncSlot>(FuncSlot())
    private var globals = ArenaBuffer<GlobalSlot>(GlobalSlot())
    private var objectDef: DefId = ARENA_INVALID_ID
    private var anyDef: DefId = ARENA_INVALID_ID
    private let sourceFileNames = HashMap<UInt32, String>()
    private let extendsByDef = HashMap<DefId, ArrayList<DefId>>()
    private let extendsByBuiltinKind = HashMap<UInt8, ArrayList<DefId>>()
    private var extensionsDirty = false
    private var defs = ArenaBuffer<DefSlot>(DefSlot())
    private var constructors = ArenaBuffer<ArenaEnumConstructorSlot>(ArenaEnumConstructorSlot())
    private var enumConstructorAnnos = ArenaBuffer<EnumConstructorAnnoSlot>(EnumConstructorAnnoSlot())
    private let functionLocations: ArenaLocationTable
    private var packageInitFuncId: FuncId = ARENA_INVALID_ID
    private var packageLiteralInitFuncId: FuncId = ARENA_INVALID_ID
    private var constants = ArenaBuffer<ConstSlot>(ConstSlot())
    private var members = ArenaBuffer<ArenaMemberSlot>(ArenaMemberSlot())
    private var vtables = ArenaBuffer<ArenaVTableSlot>(ArenaVTableSlot())
    private var virtualMethods = ArenaBuffer<ArenaVirtualMethodSlot>(ArenaVirtualMethodSlot())
    private var declIds = ArenaBuffer<UInt32>(ARENA_INVALID_ID)
    // Methods added since the last read-only phase, guarded by mutex.
    private let methodBuilders = HashMap<DefId, DefMethodBuilder>()
    private let constantHeads = HashMap<Int64, ConstId>()
    private var constantNext = ArenaBuffer<ConstId>(ARENA_INVALID_ID)
    // Coalesced imports share an ABI declaration but bind their own generic parameters.
    private let aliasGenerics = HashMap<UInt64, ArenaSpan>()

    public let invalidType: ChirTypeId = 0

    public init() {
        super()
        phase = ChirTypeReadPhase()
        strings = ChirStringTable(phase)
        functionLocations = ArenaLocationTable(strings)
        var invalid = TypeSlot()
        invalid.kind = UInt8(TypeKindIndex(TypeKind.TYPE_INVALID))
        InternType(invalid, [])
    }

    private init(phase: ChirTypeReadPhase, strings: ChirStringTable, functionLocations: ArenaLocationTable) {
        super()
        this.phase = phase
        this.strings = strings
        this.functionLocations = functionLocations
    }

    public func Clone(): ChirTypeArena {
        synchronized(mutex) {
            PublishAllMethods()
            let newPhase = ChirTypeReadPhase()
            let newStrings = strings.Clone(newPhase)
            let newLocations = functionLocations.Clone(newStrings)
            let copy = ChirTypeArena(newPhase, newStrings, newLocations)
            copy.types = types.Clone()
            copy.arguments = arguments.Clone()
            copy.auxiliaries = auxiliaries.Clone()
            for ((k, v) in typeHeads) { copy.typeHeads[k] = v }
            copy.typeNext = typeNext.Clone()
            for ((k, v) in genericTypes) { copy.genericTypes[k] = v }
            copy.binderCount = binderCount
            copy.funcs = funcs.Clone()
            copy.globals = globals.Clone()
            copy.objectDef = objectDef
            copy.anyDef = anyDef
            for ((k, v) in sourceFileNames) { copy.sourceFileNames[k] = v }
            for ((k, v) in extendsByDef) {
                let list = ArrayList<DefId>()
                list.add(all: v)
                copy.extendsByDef[k] = list
            }
            for ((k, v) in extendsByBuiltinKind) {
                let list = ArrayList<DefId>()
                list.add(all: v)
                copy.extendsByBuiltinKind[k] = list
            }
            copy.extensionsDirty = extensionsDirty
            copy.defs = defs.Clone()
            copy.constructors = constructors.Clone()
            copy.enumConstructorAnnos = enumConstructorAnnos.Clone()
            copy.packageInitFuncId = packageInitFuncId
            copy.packageLiteralInitFuncId = packageLiteralInitFuncId
            copy.constants = constants.Clone()
            copy.members = members.Clone()
            copy.vtables = vtables.Clone()
            copy.virtualMethods = virtualMethods.Clone()
            copy.declIds = declIds.Clone()
            for ((k, v) in constantHeads) { copy.constantHeads[k] = v }
            copy.constantNext = constantNext.Clone()
            for ((k, v) in aliasGenerics) { copy.aliasGenerics[k] = v }
            return copy
        }
    }

    // The phase owner enters at a quiescent point and joins all readers inside
    // body. No worker may outlive this scope.
    public func WithReadOnlyTypes<T>(body: () -> T): T {
        synchronized(mutex) {
            RequireWritable()
            IndexExtensions()
            PublishAllMethods()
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

    // Provisional IDs belong to the active worker's existing pool. Reads must not create one.
    private func ProvisionalPool(): ArenaLocalInternPool {
        optWorker.get().flatMap({ worker => worker.pool }).getOrThrow()
    }

    public func ReadType(id: ChirTypeId): TypeSlot {
        if (readOnly) {
            var row = if (ArenaIsProvisionalId(id)) { ProvisionalPool().ReadType(id) } else { types[id] }
            if (row.auxLen == 0 && row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) {
                if (let Some(upper) <- PendingBounds(id)) { row.auxLen = UInt32(upper.size) }
            }
            return row
        }
        synchronized(mutex) { types[id] }
    }
    public func ReadString(id: StrId): String { strings.Read(id) }
    public func FunctionCount(): UInt32 {
        if (readOnly) { return funcs.size }
        synchronized(mutex) { funcs.size }
    }
    public func GlobalCount(): UInt32 {
        if (readOnly) { return globals.size }
        synchronized(mutex) { globals.size }
    }
    public func DefinitionCount(): UInt32 {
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
        synchronized(mutex) {
            if (let Some(builder) <- methodBuilders.get(id)) { PublishMethods(id, builder) }
            defs[id]
        }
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
            if (ArenaIsProvisionalId(id)) { return ProvisionalPool().TypeArgument(id, index) }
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
            if (ArenaIsProvisionalId(id)) { return ProvisionalPool().TypeAuxiliary(id, index) }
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

    public override func InternString(value: String): StrId { strings.Intern(value) }

    func LookupGeneric(name: StrId): Option<ChirTypeId> {
        if (readOnly) { return genericTypes.get(name) }
        synchronized(mutex) { genericTypes.get(name) }
    }

    public override func InternGenericType(name: String, sourceName: String): ChirTypeId {
        synchronized(mutex) {
            RequireWritable()
            let key = strings.Intern(name)
            if (let Some(id) <- genericTypes.get(key)) { return id }
            var row = ArenaDescriptor(TypeKind.TYPE_GENERIC, bits: UInt64(strings.Intern(sourceName)))
            row.nameId = key
            row.binderId = ReserveBinderLocked()
            return InternTypeLocked(row, [])
        }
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
                            if (let Some(pool) <- worker.pool) {
                                pending[i] = Some(pool)
                                worker.pool = None
                                // Provisional IDs are reused by the next slot.
                                worker.subtypes.clear()
                                worker.vtableAncestors.clear()
                            }
                        }
                    }
                })
            })
        } finally {
            for ((i, slot) in pending.enumerate()) {
                if (let Some(pool) <- slot) { patch(i, pool.CommitTo(this)) }
            }
        }
    }

    func VTableAncestorCache(): HashMap<ChirTypeId, ArrayList<ChirTypeId>> {
        optWorker.get().getOrThrow().vtableAncestors
    }

    public override func ResolveOptType(descriptor: TypeSlot, args: Array<ChirTypeId>): ChirTypeId {
        if (!readOnly) { return InternType(descriptor, args) }
        if (!args.any({ arg => ArenaIsProvisionalId(arg) })) {
            let id = LookupTypeImpl(descriptor, args)
            if (id != ARENA_INVALID_ID) { return id }
        }
        return optWorker.get().getOrThrow().Pool(this).InternLocalType(descriptor, args)
    }

    private func PendingBounds(id: ChirTypeId): Option<Array<ChirTypeId>> {
        let worker = optWorker.get() ?? return None
        let pool = worker.pool ?? return None
        return pool.ModalBounds(id)
    }

    public override func SetGenericBounds(id: ChirTypeId, bounds: Array<ChirTypeId>): Unit {
        if (readOnly) { optWorker.get().getOrThrow().Pool(this).SetGenericBounds(id, bounds) }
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
        if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC)) && row.modal == 0 &&
            row.nameId != ARENA_INVALID_ID && !genericTypes.contains(row.nameId)) {
            genericTypes[row.nameId] = id
        }
        typeNext.Add(head)
        typeHeads[hash] = id
        return id
    }

    private func SameTypeKey(a: TypeSlot, b: TypeSlot, args: Array<ChirTypeId>): Bool {
        if (!ArenaSameTypeDescriptor(a, b) || Int64(a.argLen) != args.size) { return false }
        for ((i, arg) in args.enumerate()) {
            if (arguments[a.argStart + UInt32(i)] != arg) { return false }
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
        let pending = ArrayList<DefId>([types[old].defId])
        while (!pending.isEmpty()) {
            let def = pending.remove(at: pending.size - 1)
            if (!seen.add(def)) { continue }
            let row = defs[def]
            for (parents in [row.parents, row.extendInterfaces]) {
                for (i in 0..parents.len) {
                    let parent = types[DeclarationIdAtImpl(parents, i)].defId
                    if (parent == types[updated].defId) { return false }
                    if (parent != ARENA_INVALID_ID) { pending.add(parent) }
                }
            }
        }
        return true
    }

    public override func InternConstant(row: ConstSlot): ConstId {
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

    public func LookupType(row: TypeSlot, args: Array<ChirTypeId>): ChirTypeId {
        if (!readOnly) { synchronized(mutex) { return LookupTypeImpl(row, args) } }
        return LookupTypeImpl(row, args)
    }

    private func LookupTypeImpl(row: TypeSlot, args: Array<ChirTypeId>): ChirTypeId {
        return FindType(typeHeads.get(TypeHash(row, args)) ?? ARENA_INVALID_ID, row, args)
    }

    public func FunctionGenericParams(id: FuncId, name: StrId): ArenaSpan {
        let row = funcs[id]
        if (name == row.name) { return row.genericParams }
        return aliasGenerics.get((UInt64(id) << 32) | UInt64(name)) ?? row.genericParams
    }

    public func AddFunction(row: FuncSlot): FuncId {
        synchronized(mutex) { RequireWritable(); funcs.Add(row) }
    }

    public func SetFunction(id: FuncId, row: FuncSlot): Unit {
        synchronized(mutex) {
            RequireWritable()
            let prev = funcs[id]
            if (prev.name != ARENA_INVALID_ID && prev.name != row.name) {
                aliasGenerics[(UInt64(id) << 32) | UInt64(prev.name)] = prev.genericParams
            }
            funcs[id] = row
        }
    }

    public func SetFunctionAliasGenerics(id: FuncId, aliasName: StrId, generics: Array<ChirTypeId>): Unit {
        synchronized(mutex) {
            RequireWritable()
            if (aliasName != funcs[id].name) {
                aliasGenerics[(UInt64(id) << 32) | UInt64(aliasName)] = declIds.Append(generics)
            }
        }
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

    public func SetObjectDef(id: DefId): Unit {
        synchronized(mutex) { RequireWritable(); objectDef = id }
    }

    public func SetAnyDef(id: DefId): Unit {
        synchronized(mutex) { RequireWritable(); anyDef = id }
    }

    private func CoreType(id: DefId): ChirTypeId {
        if (id == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { defs[id].typeId }
    }

    public func GetObjectTy(): ChirTypeId {
        if (readOnly) { return CoreType(objectDef) }
        synchronized(mutex) { CoreType(objectDef) }
    }

    public func GetAnyTy(): ChirTypeId {
        if (readOnly) { return CoreType(anyDef) }
        synchronized(mutex) { CoreType(anyDef) }
    }

    public func RegisterSourceFileName(fileId: UInt32, fileName: String): Unit {
        synchronized(mutex) { RequireWritable(); sourceFileNames[fileId] = fileName }
    }

    public func GetSourceFileName(fileId: UInt32): String {
        if (readOnly) { return sourceFileNames.get(fileId) ?? INVALID_NAME }
        synchronized(mutex) { sourceFileNames.get(fileId) ?? INVALID_NAME }
    }

    // Rebuild in declaration order after shell completion or replacement.
    // The phase boundary publishes the index before workers can query it.
    private func IndexExtensions(): Unit {
        if (!extensionsDirty) { return }
        extendsByDef.clear()
        extendsByBuiltinKind.clear()
        for (id in 0..defs.size) {
            let def = defs[id]
            if (def.extendedType == ARENA_INVALID_ID ||
                ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.GENERIC_INSTANTIATED)) { continue }
            let target = types[StripRefs(def.extendedType)]
            if (target.defId != ARENA_INVALID_ID) {
                if (!extendsByDef.contains(target.defId)) { extendsByDef[target.defId] = ArrayList<DefId>() }
                extendsByDef[target.defId].add(id)
            } else {
                if (!extendsByBuiltinKind.contains(target.kind)) { extendsByBuiltinKind[target.kind] = ArrayList<DefId>() }
                extendsByBuiltinKind[target.kind].add(id)
            }
        }
        extensionsDirty = false
    }

    public func ExtendsOf(defId: DefId): Array<DefId> {
        if (readOnly) { return extendsByDef.get(defId)?.toArray() ?? [] }
        synchronized(mutex) {
            IndexExtensions()
            return extendsByDef.get(defId)?.toArray() ?? []
        }
    }

    public func ExtendsOfBuiltin(kind: TypeKind): Array<DefId> {
        let key = UInt8(TypeKindIndex(kind))
        if (readOnly) { return extendsByBuiltinKind.get(key)?.toArray() ?? [] }
        synchronized(mutex) {
            IndexExtensions()
            return extendsByBuiltinKind.get(key)?.toArray() ?? []
        }
    }

    public func ReserveDefinition(row: DefSlot): DefId {
        synchronized(mutex) {
            RequireWritable()
            if (row.extendedType != ARENA_INVALID_ID) { extensionsDirty = true }
            return defs.Add(row)
        }
    }

    public func SetDefinition(id: DefId, row: DefSlot): Unit {
        synchronized(mutex) { RequireWritable(); SetDefinitionLocked(id, row) }
    }

    private func SetDefinitionLocked(id: DefId, row: DefSlot): Unit {
        if (row.extendedType != ARENA_INVALID_ID || defs[id].extendedType != ARENA_INVALID_ID) {
            extensionsDirty = true
        }
        defs[id] = row
        // The row is authoritative. Keep the builder only when it holds exactly this list.
        if ((let Some(builder) <- methodBuilders.get(id)) && !builder.Holds(row.methods)) {
            methodBuilders.remove(id)
        }
    }

    private func PublishMethods(id: DefId, builder: DefMethodBuilder): Unit {
        if (builder.Holds(builder.span)) { return }
        var row = defs[id]
        row.methods = builder.Publish(declIds)
        defs[id] = row
    }

    private func PublishAllMethods(): Unit {
        for ((id, builder) in methodBuilders) { PublishMethods(id, builder) }
        methodBuilders.clear()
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
            let previous = defs[def].methods
            ArenaIndex(method, funcs.size)
            let builder = methodBuilders.get(def) ?? DefMethodBuilder(previous, declIds)
            builder.ids.add(method)
            methodBuilders[def] = builder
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

    public func AddEnumConstructor(row: ArenaEnumConstructorSlot, info: AnnoInfo): UInt32 {
        synchronized(mutex) { RequireWritable(); AddAnnotatedConstructor(row, info) }
    }

    private func AddAnnotatedConstructor(slot: ArenaEnumConstructorSlot, info: AnnoInfo): UInt32 {
        var row = slot
        row.annoFactoryName = strings.Intern(info.GetAnnoFactoryFuncMangledName())
        let instances = info.GetCustomAnnoInstances()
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
