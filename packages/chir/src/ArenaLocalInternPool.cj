package cjcj::chir

import std.collection.*

public struct ProvisionalIdMaps {
    public let strMap: Array<StrId>
    public let typeMap: Array<ChirTypeId>
    public let constMap: Array<ConstId>

    init(strings: Array<StrId>, types: Array<ChirTypeId>, constants!: Array<ConstId>) {
        strMap = strings
        typeMap = types
        constMap = constants
    }
}

// Each pool reads the same snapshot. Commit disjoint source ranges in order
// after joining all workers to preserve package numbering.
public class ArenaLocalInternPool <: ChirTypeInterner {
    public let types: ChirTypeArena
    public prop declarations: ChirTypeReader { get() { types } }
    private let strings = ArrayList<String>()
    private let stringIds = HashMap<String, StrId>()
    private let localTypes = ArrayList<Option<Type>>()
    private let typeIds = HashMap<Int64, ChirTypeId>()
    private let genericTypes = HashMap<StrId, ChirTypeId>()
    private let rows = ArrayList<TypeSlot>()
    private let arguments = ArenaBuffer<ChirTypeId>(ARENA_INVALID_ID)
    private let bounds = ArenaBuffer<ChirTypeId>(ARENA_INVALID_ID)
    private let typeHeads = HashMap<Int64, ChirTypeId>()
    private let typeNext = ArrayList<ChirTypeId>()
    private let constants = ArrayList<ConstSlot>()
    private let constantHeads = HashMap<Int64, ConstId>()
    private let constantNext = ArrayList<ConstId>()

    public init(types: ChirTypeArena) {
        super()
        this.types = types
    }

    public func GetObjectTy(): ChirTypeId { types.GetObjectTy() }
    public func GetAnyTy(): ChirTypeId { types.GetAnyTy() }
    public func GetSourceFileName(fileId: UInt32): String { types.GetSourceFileName(fileId) }
    public func ExtendsOf(defId: DefId): Array<DefId> { types.ExtendsOf(defId) }
    public func ExtendsOfBuiltin(kind: TypeKind): Array<DefId> { types.ExtendsOfBuiltin(kind) }
    // Only the shared prefix is dense. Local IDs use the provisional bit.
    public func TypeCount(): UInt32 { types.TypeCount() }
    public func ReadFunction(id: FuncId): FuncSlot { types.ReadFunction(id) }
    public func ReadGlobal(id: GlobalId): GlobalSlot { types.ReadGlobal(id) }
    public func ReadDefinition(id: DefId): DefSlot { types.ReadDefinition(id) }
    public func ReadEnumConstructor(id: UInt32): ArenaEnumConstructorSlot { types.ReadEnumConstructor(id) }
    public func DecodeEnumConstructorAnnoInfo(id: UInt32): AnnoInfo { types.DecodeEnumConstructorAnnoInfo(id) }
    public func PackageInitFuncId(): FuncId { types.PackageInitFuncId() }
    public func PackageLiteralInitFuncId(): FuncId { types.PackageLiteralInitFuncId() }
    public func DecodeFunctionLocation(packed: UInt64): DebugLocation { types.DecodeFunctionLocation(packed) }
    public func ReadMember(id: UInt32): ArenaMemberSlot { types.ReadMember(id) }
    public func ReadVTable(id: UInt32): ArenaVTableSlot { types.ReadVTable(id) }
    public func ReadVirtualMethod(id: UInt32): ArenaVirtualMethodSlot { types.ReadVirtualMethod(id) }
    public func DeclarationIdAt(span: ArenaSpan, index: UInt32): UInt32 { types.DeclarationIdAt(span, index) }

    public override func InternGenericType(name: String, sourceName: String): ChirTypeId {
        let key = InternString(name)
        if (let Some(id) <- types.LookupGeneric(key)) { return id }
        if (let Some(id) <- genericTypes.get(key)) { return id }
        var row = ArenaDescriptor(TypeKind.TYPE_GENERIC, bits: UInt64(InternString(sourceName)))
        row.nameId = key
        // A local binder points at its unqualified row until the serial join.
        row.binderId = Provisional(rows.size)
        let id = InternLocalType(row, [], None)
        genericTypes[key] = id
        return id
    }

    public override func ResolveOptType(descriptor: TypeSlot, args: Array<ChirTypeId>): ChirTypeId {
        if (!args.any({ arg => ArenaIsProvisionalId(arg) })) {
            let id = types.LookupType(descriptor, args)
            if (id != ARENA_INVALID_ID) { return id }
        }
        return InternLocalType(descriptor, args, None)
    }

    private func Provisional(index: Int64): UInt32 {
        ArenaRequire(index < Int64(ARENA_PROVISIONAL_BIT - 1), "arena local intern pool exhausted")
        return ARENA_PROVISIONAL_BIT | UInt32(index)
    }

    public override func InternString(value: String): StrId {
        if (let Some(id) <- types.strings.Lookup(value)) { return id }
        if (let Some(id) <- stringIds.get(value)) { return id }
        let id = Provisional(strings.size)
        strings.add(value)
        stringIds[value] = id
        return id
    }

    public func ReadString(id: StrId): String {
        if (ArenaIsProvisionalId(id)) { return strings[ArenaProvisionalIndex(id)] }
        return types.ReadString(id)
    }

    public func ImportType(ty: Type): ChirTypeId {
        if (let Some(id) <- types.BoundType(ty)) { return id }
        if (let Some(id) <- typeIds.get(ty.objectId)) { return id }
        var row = ArenaTypeDescriptor(ty)
        if (let Some(generic) <- (ty as GenericType)) {
            // Reserve the nominal binder before following recursive upper bounds.
            let id = Provisional(rows.size)
            row.binderId = id
            row.nameId = InternString(generic.GetIdentifier())
            row.auxBits = UInt64(InternString(generic.GetSrcCodeIdentifier()))
            Remember(Some(ty), row, ARENA_INVALID_ID)
            let upper = generic.GetUpperBounds()
            let span = bounds.Append(Array<ChirTypeId>(upper.size, { i => ImportType(upper[i]) }))
            row.auxStart = span.start
            row.auxLen = span.len
            rows[ArenaProvisionalIndex(id)] = row
            return id
        }
        if (let Some(custom) <- (ty as CustomType)) { row.defId = LookupDefinition(custom.GetCustomTypeDef()) }
        let children = ty.GetTypeArgsRef()
        let args = Array<ChirTypeId>(children.size, { i => ImportType(children[i]) })
        if (!args.any({ id => ArenaIsProvisionalId(id) })) {
            let id = types.LookupType(row, args)
            if (id != ARENA_INVALID_ID) {
                typeIds[ty.objectId] = id
                return id
            }
        }
        let id = InternLocalType(row, args, Some(ty))
        typeIds[ty.objectId] = id
        return id
    }

    // Optimizer descriptors already carry their binder and string identities.
    // Only AST import needs to bind a cold Type object on commit.
    func InternLocalType(descriptor: TypeSlot, args: Array<ChirTypeId>, source: Option<Type>): ChirTypeId {
        var row = descriptor
        let hash = ArenaTypeHash(row, args)
        let head = typeHeads.get(hash) ?? ARENA_INVALID_ID
        var current = head
        while (current != ARENA_INVALID_ID) {
            let existing = ReadType(current)
            if (ArenaSameTypeDescriptor(existing, row) && SameArguments(existing, args)) {
                return current
            }
            current = typeNext[ArenaProvisionalIndex(current)]
        }
        let span = arguments.Append(args)
        row.argStart = span.start
        row.argLen = span.len
        row.auxStart = 0
        row.auxLen = 0
        let id = Remember(source, row, head)
        typeHeads[hash] = id
        return id
    }

    private func Remember(ty: Option<Type>, row: TypeSlot, next: ChirTypeId): ChirTypeId {
        let id = Provisional(rows.size)
        if (let Some(source) <- ty) { typeIds[source.objectId] = id }
        localTypes.add(ty)
        rows.add(row)
        typeNext.add(next)
        return id
    }

    private func SameArguments(row: TypeSlot, args: Array<ChirTypeId>): Bool {
        if (Int64(row.argLen) != args.size) { return false }
        for (i in 0..row.argLen) {
            if (arguments[row.argStart + i] != args[Int64(i)]) { return false }
        }
        return true
    }

    public prop localTypeCount: Int64 { get() { rows.size } }

    public func ReadType(id: ChirTypeId): TypeSlot {
        var row = if (ArenaIsProvisionalId(id)) { rows[ArenaProvisionalIndex(id)] } else { types.ReadType(id) }
        if (let Some(upper) <- ModalBounds(id)) { row.auxLen = UInt32(upper.size) }
        return row
    }

    public func TypeArgument(id: ChirTypeId, index: UInt32): ChirTypeId {
        if (!ArenaIsProvisionalId(id)) { return types.TypeArgument(id, index) }
        let row = ReadType(id)
        return arguments[ArenaSpanIndex(ArenaSpan(start: row.argStart, len: row.argLen), index, arguments.size)]
    }

    public func TypeAuxiliary(id: ChirTypeId, index: UInt32): ChirTypeId {
        if (let Some(upper) <- ModalBounds(id)) { return upper[Int64(index)] }
        if (!ArenaIsProvisionalId(id)) { return types.TypeAuxiliary(id, index) }
        let row = ReadType(id)
        return bounds[ArenaSpanIndex(ArenaSpan(start: row.auxStart, len: row.auxLen), index, bounds.size)]
    }

    public override func InternConstant(row: ConstSlot): ConstId {
        let existing = types.LookupConstant(row)
        if (existing != ARENA_INVALID_ID) { return existing }
        let hash = ArenaConstantHash(row)
        let head = constantHeads.get(hash) ?? ARENA_INVALID_ID
        var current = head
        while (current != ARENA_INVALID_ID) {
            if (ArenaSameConstant(ReadConstant(current), row)) { return current }
            current = constantNext[ArenaProvisionalIndex(current)]
        }
        let id = Provisional(constants.size)
        constants.add(row)
        constantNext.add(head)
        constantHeads[hash] = id
        return id
    }

    public func ImportConstant(literal: LiteralValue): ConstId {
        let ty = if (let Some(t) <- literal.GetType()) { ImportType(t) } else { ARENA_INVALID_ID }
        return InternLiteral(literal, ty)
    }

    public func ImportConstant(literal: LiteralValue, ty: Type): ConstId {
        InternLiteral(literal, ImportType(ty))
    }

    private func InternLiteral(literal: LiteralValue, ty: ChirTypeId): ConstId {
        var row = ConstSlot()
        row.typeId = ty
        row.kind = UInt8(LiteralKindIndex(literal.literalKind))
        row.bits = ArenaLiteralBits(literal, { value => InternString(value) })
        return InternConstant(row)
    }

    public func ReadConstant(id: ConstId): ConstSlot {
        if (ArenaIsProvisionalId(id)) { return constants[ArenaProvisionalIndex(id)] }
        return types.ReadConstant(id)
    }

    public func LookupFunction(fn: Function): FuncId { types.BoundFunction(fn).getOrThrow() }
    public func LookupGlobal(global: GlobalVar): GlobalId { types.BoundGlobal(global).getOrThrow() }
    public func LookupDefinition(def: CustomTypeDef): DefId { types.BoundDefinition(def).getOrThrow() }

    // Modal variants can acquire bounds even when the descriptor already
    // exists in the shared snapshot. Keep those writes local until the join.
    private var modalBounds: Option<HashMap<ChirTypeId, Array<ChirTypeId>>> = None

    public override func SetGenericBounds(id: ChirTypeId, upper: Array<ChirTypeId>): Unit {
        let pending = modalBounds ?? HashMap<ChirTypeId, Array<ChirTypeId>>()
        pending[id] = upper
        modalBounds = Some(pending)
    }

    func ModalBounds(id: ChirTypeId): Option<Array<ChirTypeId>> {
        let pending = modalBounds ?? return None
        return pending.get(id)
    }

    public func CommitTo(target: ChirTypeArena): ProvisionalIdMaps {
        ArenaRequire(refEq(types, target) && !target.IsReadOnly(), "invalid local intern pool commit")
        let strMap = Array<StrId>(strings.size, { i => target.strings.Intern(strings[i]) })
        let typeMap = Array<ChirTypeId>(rows.size, repeat: ARENA_INVALID_ID)
        let newBinders = ArrayList<Int64>()
        for (i in 0..rows.size) {
            var row = rows[i]
            if (ArenaIsProvisionalId(row.binderId)) {
                if (localTypes[i].isNone() && row.binderId == Provisional(i)) {
                    typeMap[i] = target.InternGenericType(ReadString(row.nameId), ReadString(UInt32(row.auxBits)))
                    continue
                }
                if (row.binderId != Provisional(i)) {
                    row.binderId = target.ReadType(ArenaRemapId(row.binderId, typeMap)).binderId
                }
                row.nameId = ArenaRemapId(row.nameId, strMap)
                row.auxBits = UInt64(ArenaRemapId(UInt32(row.auxBits), strMap))
            }
            let start = row.argStart
            let args = Array<ChirTypeId>(Int64(row.argLen), { j =>
                ArenaRemapId(arguments[start + UInt32(j)], typeMap)
            })
            if (let Some(source) <- localTypes[i]) {
                let (id, newBinder) = target.CommitBodyType(source, row, args)
                typeMap[i] = id
                if (newBinder) { newBinders.add(i) }
            } else {
                typeMap[i] = target.InternType(row, args)
            }
        }
        for (i in newBinders) {
            let row = rows[i]
            target.SetTypeAuxiliary(typeMap[i], Array<ChirTypeId>(Int64(row.auxLen), { j =>
                ArenaRemapId(bounds[row.auxStart + UInt32(j)], typeMap)
            }))
        }
        if (let Some(pending) <- modalBounds) {
            for ((key, upper) in pending) {
                let id = ArenaRemapId(key, typeMap)
                if (target.ReadType(id).auxLen == 0) {
                    target.SetTypeAuxiliary(id, upper.map({ ty => ArenaRemapId(ty, typeMap) }))
                }
            }
        }
        let constMap = Array<ConstId>(constants.size, { i =>
            var row = constants[i]
            row.typeId = ArenaRemapId(row.typeId, typeMap)
            if (row.kind == UInt8(LiteralKindIndex(LiteralKind.STRING))) {
                row.bits = UInt64(ArenaRemapId(UInt32(row.bits), strMap))
            }
            target.InternConstant(row)
        })
        return ProvisionalIdMaps(strMap, typeMap, constants: constMap)
    }
}
