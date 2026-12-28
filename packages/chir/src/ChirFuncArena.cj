package cjcj::chir

import std.collection.*
import std.sync.{AtomicBool, AtomicInt64, AtomicOptionReference}

let ARENA_ATTACHED: UInt16 = 1
let ARENA_CONNECTED: UInt16 = 2
let ARENA_DELETED: UInt16 = 4
let ARENA_WIDE: UInt16 = 8
let ARENA_EXPR_METADATA: UInt16 = 16
let ARENA_DETACHED_PARAMETER: UInt32 = UInt32.Max - 1
public let ARENA_LANDING_PAD: UInt16 = 1

public struct ExprSlot {
    public var packedLoc: UInt64 = 0
    public var op0: ValId = ARENA_INVALID_ID
    public var op1: ValId = ARENA_INVALID_ID
    public var extraOpStart: UInt32 = 0
    public var result: ValId = ARENA_INVALID_ID
    public var payloadIdx: UInt32 = ARENA_INVALID_ID
    public var extraOpLen: UInt16 = 0
    public var flags: UInt16 = 0
    public var firstSuccessor: UInt16 = 0
    public var kind: UInt8 = 0
    public var inlineCount: UInt8 = 0
}

public struct ExprLink {
    public var parent: BlockId = ARENA_INVALID_ID
    public var prev: ExprId = ARENA_INVALID_ID
    public var next: ExprId = ARENA_INVALID_ID
}

public struct BlockSlot {
    public var loc: UInt64 = 0
    public var firstExpr: ExprId = ARENA_INVALID_ID
    public var lastExpr: ExprId = ARENA_INVALID_ID
    public var exprCount: UInt32 = 0
    public var predStart: UInt32 = 0
    public var predLen: UInt32 = 0
    public var group: GroupId = ARENA_INVALID_ID
    public var value: ValId = ARENA_INVALID_ID
    public var flags: UInt16 = 0
}

public struct ValSlot {
    public var attrBits: UInt64 = 0
    public var typeId: ChirTypeId = ARENA_INVALID_ID
    public var defExpr: ExprId = ARENA_INVALID_ID
    public var singleUser: ExprId = ARENA_INVALID_ID
    public var extraUserStart: UInt32 = 0
    public var userLen: UInt32 = 0
    public var meta: UInt32 = ARENA_INVALID_ID
}

public struct GroupSlot {
    public var loc: UInt64 = 0
    public var entry: BlockId = ARENA_INVALID_ID
    public var blockStart: UInt32 = 0
    public var blockLen: UInt32 = 0
    public var ownerExpr: ExprId = ARENA_INVALID_ID
    public var paramStart: UInt32 = 0
    public var paramLen: UInt32 = 0
    public var returnValue: ValId = ARENA_INVALID_ID
    public var value: ValId = ARENA_INVALID_ID
    public var name: StrId = ARENA_INVALID_ID
    public var flags: UInt32 = 0
}

private struct ArenaLocationSlot {
    var file: UInt32 = 0
    var path: StrId = ARENA_INVALID_ID
    var firstLine: UInt32 = 0
    var firstColumn: UInt32 = 0
    var lastLine: UInt32 = 0
    var lastColumn: UInt32 = 0
    var scope: ArenaSpan = ArenaSpan()
}

// Editable spans store capacity in the word before the first element. An empty
// span has length zero. Its storage can be reused if the span later grows.
private func AppendArenaEntry(pool: ArenaBuffer<UInt32>, start: UInt32, len: UInt32,
    value: UInt32): UInt32 {
    var destination = start
    let capacity = if (start == 0) { 0u32 } else { pool[start - 1] }
    if (len == capacity) {
        let grown = max(2u64, UInt64(capacity) * 2)
        ArenaRequire(grown < UInt64(ARENA_INVALID_ID), "arena editable span exhausted")
        let header = pool.Reserve(UInt32(grown) + 1)
        pool[header] = UInt32(grown)
        destination = header + 1
        for (i in 0..Int64(len)) { pool[destination + UInt32(i)] = pool[start + UInt32(i)] }
    }
    pool[destination + len] = value
    return destination
}

private func SparseGet<T>(table: Option<HashMap<UInt32, T>>, key: UInt32): Option<T> {
    if (let Some(map) <- table) { return map.get(key) }
    return None
}

// Each body and the declaration table own their location pools. Paths share the type arena's string table.
class ArenaLocationTable {
    private let strings: ChirStringTable
    private var fullLocations = ArenaBuffer<ArenaLocationSlot>(ArenaLocationSlot())
    private var scopes = ArenaBuffer<Int64>(0)
    // Most functions use one file. Keep that pair inline, including worker-local
    // provisional IDs. Only inlining across files needs the overflow map.
    private var firstFile: UInt32 = 0
    private var firstPath: StrId = ARENA_INVALID_ID
    private var filePaths: Option<HashMap<UInt32, StrId>> = None

    init(strings: ChirStringTable) { this.strings = strings }

    func Clone(newStrings: ChirStringTable): ArenaLocationTable {
        let copy = ArenaLocationTable(newStrings)
        copy.fullLocations = fullLocations.Clone()
        copy.scopes = scopes.Clone()
        copy.firstFile = firstFile
        copy.firstPath = firstPath
        if (let Some(paths) <- filePaths) {
            let cloned = HashMap<UInt32, StrId>()
            for ((k, v) in paths) { cloned[k] = v }
            copy.filePaths = Some(cloned)
        }
        return copy
    }

    func RegisterFilePath(file: UInt32, path: String): Unit {
        ArenaRequire(RegisterPath(file, strings.Intern(path)), "arena file path already registered")
    }

    private func RegisterPath(file: UInt32, path: StrId): Bool {
        if (firstPath == ARENA_INVALID_ID) {
            firstFile = file
            firstPath = path
            return true
        }
        if (file == firstFile) { return firstPath == path }
        if (let Some(previous) <- SparseGet(filePaths, file)) { return previous == path }
        let table = filePaths ?? HashMap<UInt32, StrId>()
        table[file] = path
        filePaths = Some(table)
        return true
    }

    func CopyFrom(source: ArenaLocationTable, packed: UInt64): UInt64 {
        if (packed == 0 || refEq(this, source)) { return packed }
        if ((packed >> 62) == 1) {
            let file = UInt32((packed >> 48) & 0x3FFFu64)
            if (RegisterPath(file, source.CompactPath(file))) { return packed }
            // The same numeric file ID can refer to a different imported path.
            return Encode(source.Decode(packed), internedPath: source.CompactPath(file))
        }
        var row = source.fullLocations[source.FullLocationIndex(packed)]
        let span = row.scope
        let start = scopes.Reserve(span.len)
        for (i in 0..span.len) { scopes[start + i] = source.scopes[span.start + i] }
        row.scope = ArenaSpan(start: start, len: span.len)
        return (2u64 << 62) | UInt64(fullLocations.Add(row))
    }

    func Encode(loc: DebugLocation, internedPath!: Option<StrId> = None): UInt64 {
        if (loc == INVALID_LOCATION) { return 0 }
        let file = loc.GetFileID()
        let begin = loc.GetBeginPos()
        let end = loc.GetEndPos()
        let scope = loc.GetStoredScope()
        let pathId = internedPath ?? strings.Intern(loc.GetAbsPath())
        if ((let Some(entries) <- scope) && entries.size == 1 && entries[0] == 0 &&
            file < (1u32 << 14) && begin.line == end.line && begin.line < (1u32 << 24) &&
            begin.column < (1u32 << 12) && end.column < (1u32 << 12)) {
            if (RegisterPath(file, pathId)) {
                return (1u64 << 62) | (UInt64(file) << 48) | (UInt64(begin.line) << 24) |
                    (UInt64(begin.column) << 12) | UInt64(end.column)
            }
        }
        var row = ArenaLocationSlot()
        row.file = file
        row.path = pathId
        row.firstLine = begin.line
        row.firstColumn = begin.column
        row.lastLine = end.line
        row.lastColumn = end.column
        if (let Some(entries) <- scope) {
            row.scope = scopes.Append(Array<Int64>(entries.size, { i => entries[i] }))
        }
        return (2u64 << 62) | UInt64(fullLocations.Add(row))
    }

    func PatchPaths(mapping: Array<StrId>): Unit {
        firstPath = ArenaRemapId(firstPath, mapping)
        if (let Some(paths) <- filePaths) {
            for (file in paths.keys().toArray()) { paths[file] = ArenaRemapId(paths[file], mapping) }
        }
        for (i in 0..fullLocations.size) {
            var row = fullLocations[i]
            row.path = ArenaRemapId(row.path, mapping)
            fullLocations[i] = row
        }
    }

    private func CompactPath(file: UInt32): StrId {
        if (file == firstFile && firstPath != ARENA_INVALID_ID) { return firstPath }
        let path = SparseGet(filePaths, file)
        ArenaRequire(path.isSome(), "unregistered compact arena location file")
        return path.getOrThrow()
    }

    private func FullLocationIndex(packed: UInt64): UInt32 {
        ArenaRequire((packed & 0x3FFF_FFFF_0000_0000u64) == 0, "invalid full arena location")
        let index = UInt32(packed & 0xFFFF_FFFFu64)
        ArenaIndex(index, fullLocations.size)
        return index
    }

    func Validate(packed: UInt64): Unit {
        match (packed >> 62) {
            case 0 => ArenaRequire(packed == 0, "invalid absent arena location")
            case 1 => CompactPath(UInt32((packed >> 48) & 0x3FFFu64)); ()
            case 2 => FullLocationIndex(packed); ()
            case _ => throw IllegalArgumentException("invalid arena location tag")
        }
    }

    func Decode(packed: UInt64): DebugLocation { Decode(packed, { id => strings.Read(id) }) }

    func Decode(packed: UInt64, readString: (StrId) -> String): DebugLocation {
        return match (packed >> 62) {
            case 0 =>
                ArenaRequire(packed == 0, "invalid absent arena location")
                INVALID_LOCATION
            case 1 =>
                let file = UInt32((packed >> 48) & 0x3FFFu64)
                let line = UInt32((packed >> 24) & 0xFFFFFFu64)
                let begin = Position(line, UInt32((packed >> 12) & 0xFFFu64))
                let end = Position(line, UInt32(packed & 0xFFFu64))
                DebugLocation(readString(CompactPath(file)), file, begin, end)
            case 2 =>
                let row = fullLocations[FullLocationIndex(packed)]
                let scope = ArrayList<Int64>(Int64(row.scope.len))
                for (i in 0..Int64(row.scope.len)) { scope.add(scopes[row.scope.start + UInt32(i)]) }
                DebugLocation(readString(row.path), row.file, Position(row.firstLine, row.firstColumn),
                    Position(row.lastLine, row.lastColumn), scopeInfo: scope)
            case _ => throw IllegalArgumentException("invalid arena location tag")
        }
    }
}

public class ChirFuncArena <: ChirBodyReader {
    private let typeArena: ChirTypeArena
    private let functionId: FuncId
    private var root: GroupId = ARENA_INVALID_ID
    private var provisional = false
    public mut prop hasProvisionalIds: Bool {
        get() { provisional }
        set(value) {
            Mutable()
            ArenaRequire(value || !provisional, "only patching can clear pending arena IDs")
            provisional = value
        }
    }
    // Payloads and their spans can be replaced, shared or orphaned by edits.
    // Record physical offsets while their opcode still identifies the ID domain.
    private var wordFixups: Option<ArrayList<(UInt32, Bool)>> = None
    // Offsets in an untyped StoreIds span acquire their domain from the
    // consuming opcode. Typed stores can also be patched before consumption.
    private var spanFixups: Option<HashMap<UInt32, Option<Bool>>> = None
    private var receiverUpdates: Option<HashMap<UInt32, ArrayList<ChirTypeId>>> = None
    private var literalRetypes: Option<ArrayList<UInt32>> = None
    private var frozen = false
    private var verified = false
    private let globalUsesDirtyFlag = AtomicOptionReference<AtomicBool>()
    private let secondaryUseIndexes = AtomicInt64(0)
    private var mutationEpoch: UInt64 = 0
    private var removedOperands: Option<ArenaBuffer<ExprId>> = None
    private var exprs = ArenaBuffer<ExprSlot>(ExprSlot())
    private var links = ArenaBuffer<ExprLink>(ExprLink())
    private var blocks = ArenaBuffer<BlockSlot>(BlockSlot())
    private var vals = ArenaBuffer<ValSlot>(ValSlot())
    // Bits 0..2 hold the tag. Above them store a name ID plus one, with
    // bit 30 for provisional strings or bit 31 for a source ordinal.
    private var tags = ArenaBuffer<UInt32>(7)
    private var bodyNames: Option<ArenaBodyNames> = None
    private var groups = ArenaBuffer<GroupSlot>(GroupSlot())
    private var opPool = ArenaBuffer<ValId>(ARENA_INVALID_ID)
    private var userPool = ArenaBuffer<ExprId>(ARENA_INVALID_ID)
    private var extraData = ArenaBuffer<UInt64>(0)
    private var idPool = ArenaBuffer<UInt32>(ARENA_INVALID_ID)

    private var valueHigh: Option<HashMap<ValId, UInt64>> = None
    private var exprAttrs: Option<HashMap<ExprId, (UInt64, UInt64)>> = None
    private var valueNames: Option<HashMap<ValId, UInt64>> = None
    private var valueLocs: Option<HashMap<ValId, UInt64>> = None
    private var defaults: Option<HashMap<ValId, ValId>> = None
    private var catches: Option<HashMap<BlockId, UInt64>> = None
    private var ownedGroups: Option<HashMap<ExprId, UInt64>> = None
    private var annotations = ArenaBuffer<ArenaAnnotationSlot>(ArenaAnnotationSlot(0, 0))
    private var annotationSpans: Option<HashMap<UInt32, UInt64>> = None
    private var exprAnnotationSpans: Option<HashMap<UInt32, UInt64>> = None
    // Conservative through deletion. Import and cloning use Insert and SetExprAttributes.
    private var mayHaveNestedExclave = false
    private let locations: ArenaLocationTable

    public init(types: ChirTypeArena, functionId!: FuncId = ARENA_INVALID_ID) {
        typeArena = types
        locations = ArenaLocationTable(types.strings)
        this.functionId = functionId
        if (functionId != ARENA_INVALID_ID) { types.ReadFunction(functionId) }
    }

    private init(types: ChirTypeArena, functionId: FuncId, locations: ArenaLocationTable) {
        typeArena = types
        this.locations = locations
        this.functionId = functionId
        if (functionId != ARENA_INVALID_ID) { types.ReadFunction(functionId) }
    }

    public func Types(): ChirTypeReader { typeArena }
    public func FunctionId(): FuncId { functionId }
    public func MutationEpoch(): UInt64 { mutationEpoch }
    public func RootGroup(): GroupId { root }
    func MayHaveNestedExclave(): Bool { mayHaveNestedExclave }
    public func ExprCount(): UInt32 { exprs.size }
    public func ValueCount(): UInt32 { vals.size }
    public func BlockCount(): UInt32 { blocks.size }
    public func GroupCount(): UInt32 { groups.size }
    public func ReadExpr(id: ExprId): ExprSlot { exprs[id] }
    public func ReadLink(id: ExprId): ExprLink { links[id] }
    public func ReadBlock(id: BlockId): BlockSlot { blocks[id] }
    public func ReadGroup(id: GroupId): GroupSlot { groups[id] }
    public func IsDeleted(id: ExprId): Bool { (exprs[id].flags & ARENA_DELETED) != 0 }
    public func IsTerminator(id: ExprId): Bool { ArenaOpcodeIsTerminator(exprs[id].kind) }

    public func ValueIdAt(index: UInt32): ValId { ((tags[index] & 7) << 29) | index }

    private func CheckedValueIndex(id: ValId): UInt32 {
        let i = ArenaValueIndex(id)
        if (id == ARENA_INVALID_ID || i >= vals.size || (tags[i] & 7) != UInt32(ArenaValueTag(id))) {
            throw IllegalArgumentException("invalid arena value ID")
        }
        return i
    }

    public func ReadValue(id: ValId): ValSlot { vals[CheckedValueIndex(id)] }

    public func OperandCount(id: ExprId): UInt32 { OperandCount(exprs[id]) }

    private func OperandCount(row: ExprSlot): UInt32 {
        if ((row.flags & ARENA_WIDE) != 0) { return UInt32(extraData[row.payloadIdx]) }
        return UInt32(row.inlineCount) + UInt32(row.extraOpLen)
    }

    public func FirstSuccessor(id: ExprId): UInt32 {
        let row = exprs[id]
        if ((row.flags & ARENA_WIDE) != 0) { return UInt32(extraData[row.payloadIdx + 1]) }
        return UInt32(row.firstSuccessor)
    }

    public func Operand(id: ExprId, index: UInt32): ValId {
        let row = exprs[id]
        ArenaIndex(index, OperandCount(row))
        return match (index) {
            case 0 => row.op0
            case 1 => row.op1
            case _ => opPool[ArenaSpanIndex(row.extraOpStart, index - 2)]
        }
    }

    public func Payload(id: ExprId): ArenaSpan {
        let row = exprs[id]
        if (row.payloadIdx == ARENA_INVALID_ID) { return ArenaSpan() }
        let header = row.payloadIdx + (if ((row.flags & ARENA_WIDE) != 0) { 2u32 } else { 0u32 })
        return ArenaSpan(start: header + 1, len: UInt32(extraData[header]))
    }

    public func WordAt(span: ArenaSpan, index: UInt32): UInt64 {
        extraData[ArenaSpanIndex(span, index, extraData.size)]
    }

    public func IdAt(span: ArenaSpan, index: UInt32): UInt32 {
        idPool[ArenaSpanIndex(span, index, idPool.size)]
    }

    public func OwnedGroups(id: ExprId): ArenaSpan {
        ArenaIndex(id, exprs.size)
        return ArenaSpan.Unpack(SparseGet(ownedGroups, id) ?? 0u64)
    }

    public func CatchTypes(id: BlockId): ArenaSpan {
        ArenaIndex(id, blocks.size)
        return ArenaSpan.Unpack(SparseGet(catches, id) ?? 0u64)
    }

    public func Predecessor(id: BlockId, index: UInt32): BlockId {
        let row = blocks[id]
        return IdAt(ArenaSpan(start: row.predStart, len: row.predLen), index)
    }

    public func User(id: ValId, index: UInt32): ExprId {
        let row = ReadValue(id)
        ArenaIndex(index, row.userLen)
        if (index == 0) { return row.singleUser }
        return userPool[row.extraUserStart + (index - 1)]
    }

    public func ValueAttributes(id: ValId): (UInt64, UInt64) {
        (ReadValue(id).attrBits, SparseGet(valueHigh, id) ?? 0u64)
    }

    public func ExprAttributes(id: ExprId): (UInt64, UInt64) {
        ArenaIndex(id, exprs.size)
        return SparseGet(exprAttrs, id) ?? (0u64, 0u64)
    }

    public func ExprAnnotations(id: ExprId): ArenaSpan {
        ArenaIndex(id, exprs.size)
        return ArenaSpan.Unpack(SparseGet(exprAnnotationSpans, id) ?? 0u64)
    }

    public func ValueAnnotations(id: ValId): ArenaSpan {
        CheckedValueIndex(id)
        return ArenaSpan.Unpack(SparseGet(annotationSpans, id) ?? 0u64)
    }

    public func ReadAnnotation(span: ArenaSpan, index: UInt32): ArenaAnnotationSlot {
        annotations[ArenaSpanIndex(span, index, annotations.size)]
    }

    private func StoreAnnotations(entries: Array<ArenaAnnotationSlot>): ArenaSpan {
        for (row in entries) {
            if (row.kind == CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE && row.bits <= UInt64(UInt32.Max) &&
                ArenaIsProvisionalId(UInt32(row.bits))) { provisional = true }
        }
        return annotations.Append(entries)
    }

    public func SetExprAnnotations(id: ExprId, entries: Array<ArenaAnnotationSlot>): Unit {
        Mutable()
        Active(id)
        if (entries.isEmpty() && exprAnnotationSpans.isNone()) { return }
        let table = exprAnnotationSpans ?? HashMap<UInt32, UInt64>()
        if (entries.isEmpty()) { table.remove(id) }
        else { table[id] = StoreAnnotations(entries).Pack() }
        exprAnnotationSpans = Some(table)
    }

    public func SetValueAnnotations(id: ValId, entries: Array<ArenaAnnotationSlot>): Unit {
        Mutable()
        CheckedValueIndex(id)
        if (entries.isEmpty() && annotationSpans.isNone()) { return }
        let table = annotationSpans ?? HashMap<UInt32, UInt64>()
        if (entries.isEmpty()) { table.remove(id) }
        else { table[id] = StoreAnnotations(entries).Pack() }
        annotationSpans = Some(table)
    }

    func SetNumberedName(id: ValId, names: ArenaBodyNames, ordinal: UInt32): Unit {
        Mutable()
        let i = CheckedValueIndex(id)
        bodyNames = Some(names)
        tags[i] = 0x8000_0000u32 | (ordinal << 3) | UInt32(ArenaValueTag(id))
    }

    public func ValueNames(id: ValId): (StrId, StrId) {
        let word = tags[CheckedValueIndex(id)]
        if ((word & 0x8000_0000u32) != 0) {
            let ordinal = Int64((word & 0x7FFF_FFFFu32) >> 3)
            let table = bodyNames.getOrThrow()
            let name = if (ArenaValueTag(id) == ARENA_BLOCK) { table.blocks[ordinal] } else { table.locals[ordinal] }
            return (name, ARENA_INVALID_ID)
        }
        if (word >= 8) {
            let name = ((word & 0x3FFF_FFFFu32) >> 3) - 1
            let provisionalBit = (word & 0x4000_0000u32) << 1
            return (name | provisionalBit, ARENA_INVALID_ID)
        }
        let names = SparseGet(valueNames, id) ?? UInt64.Max
        return (UInt32(names & 0xFFFF_FFFFu64), UInt32(names >> 32))
    }

    private func StoreNames(id: ValId, name: StrId, sourceName: StrId): Unit {
        let i = ArenaValueIndex(id)
        tags[i] = UInt32(ArenaValueTag(id))
        let index = name & 0x7FFF_FFFFu32
        if (sourceName == ARENA_INVALID_ID && (name == ARENA_INVALID_ID || index < 0x07FF_FFFFu32)) {
            if (name != ARENA_INVALID_ID) {
                tags[i] |= ((index + 1) << 3) | ((name & ARENA_PROVISIONAL_BIT) >> 1)
                if (ArenaIsProvisionalId(name)) { provisional = true }
            }
            valueNames?.remove(id)
            return
        }
        let table = valueNames ?? HashMap<ValId, UInt64>()
        if (ArenaIsProvisionalId(sourceName) || ArenaIsProvisionalId(name)) { provisional = true }
        table[id] = (UInt64(sourceName) << 32) | UInt64(name)
        valueNames = Some(table)
    }

    @When[test]
    func SparseMetadataCounts(): (Int64, Int64) { (valueNames?.size ?? 0, valueLocs?.size ?? 0) }

    public func ValueLocation(id: ValId): UInt64 {
        let value = ReadValue(id)
        let tag = ArenaValueTag(id)
        if (tag == ARENA_BLOCK) { return blocks[value.meta].loc }
        if (tag == ARENA_GROUP) { return groups[value.meta].loc }
        if (tag == ARENA_LOCAL && value.defExpr != ARENA_INVALID_ID) {
            return exprs[value.defExpr].packedLoc
        }
        return SparseGet(valueLocs, id) ?? 0u64
    }

    public func GetDebugExpr(id: ValId): ExprId {
        var index = ReadValue(id).userLen
        let debugKind = UInt8(ExprKindIndex(ExprKind.DEBUGEXPR))
        while (index > 0) {
            index--
            let expr = User(id, index)
            if (exprs[expr].kind == debugKind) { return expr }
        }
        return ARENA_INVALID_ID
    }

    func LambdaGroup(id: ExprId): GroupId {
        ArenaRequire(ArenaExprKind(Active(id).kind) == ExprKind.LAMBDA, "expected an arena lambda")
        let children = OwnedGroups(id)
        return if (children.len == 0) { ARENA_INVALID_ID } else { IdAt(children, 0) }
    }

    public func LambdaParameters(id: ExprId): ArenaSpan {
        let body = LambdaGroup(id)
        if (body == ARENA_INVALID_ID) { return ArenaSpan() }
        let group = groups[body]
        return ArenaSpan(start: group.paramStart, len: group.paramLen)
    }

    public func LambdaReturnValue(id: ExprId): ValId {
        let body = LambdaGroup(id)
        return if (body == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { groups[body].returnValue }
    }

    public func GetCapturedVariables(lambdaExpr: ExprId): Array<ValId> {
        let body = LambdaGroup(lambdaExpr)
        if (body == ARENA_INVALID_ID) { return [] }
        let parameters = HashSet<ValId>()
        let group = groups[body]
        let params = ArenaSpan(start: group.paramStart, len: group.paramLen)
        for (i in 0..Int64(params.len)) { parameters.add(IdAt(params, UInt32(i))) }

        let captured = ArrayList<ValId>()
        CollectCaptures(body, body, exprs[lambdaExpr].result, parameters, HashSet<ValId>(), captured)
        return captured.toArray()
    }

    private func CollectCaptures(group: GroupId, body: GroupId, result: ValId, parameters: HashSet<ValId>,
        seen: HashSet<ValId>, captured: ArrayList<ValId>): Unit {
        let row = groups[group]
        let blockIds = ArenaSpan(start: row.blockStart, len: row.blockLen)
        for (i in 0..Int64(blockIds.len)) {
            var expr = blocks[IdAt(blockIds, UInt32(i))].firstExpr
            while (expr != ARENA_INVALID_ID) {
                for (index in 0..Int64(FirstSuccessor(expr))) {
                    let operand = Operand(expr, UInt32(index))
                    if (operand != result && IsExternalCapture(operand, body, parameters) && !seen.contains(operand)) {
                        seen.add(operand)
                        captured.add(operand)
                    }
                }
                if (ArenaExprKind(exprs[expr].kind) != ExprKind.LAMBDA) {
                    let children = OwnedGroups(expr)
                    for (index in 0..Int64(children.len)) {
                        CollectCaptures(IdAt(children, UInt32(index)), body, result, parameters, seen, captured)
                    }
                }
                expr = links[expr].next
            }
        }
    }

    private func IsExternalCapture(operand: ValId, body: GroupId, parameters: HashSet<ValId>): Bool {
        let tag = ArenaValueTag(operand)
        if (tag == ARENA_PARAMETER) { return !parameters.contains(operand) }
        if (tag != ARENA_LOCAL) { return false }
        let def = ReadValue(operand).defExpr
        return def == ARENA_INVALID_ID || blocks[links[def].parent].group != body
    }

    public func ParameterDefaultValue(id: ValId): ValId {
        ArenaRequire(ArenaValueTag(id) == ARENA_PARAMETER, "expected an arena parameter")
        CheckedValueIndex(id)
        return SparseGet(defaults, id) ?? ARENA_INVALID_ID
    }

    public func ParameterDefault(id: ValId): FuncId {
        let value = ParameterDefaultValue(id)
        if (ArenaValueTag(value) == ARENA_FUNCTION) { return ReadValue(value).meta }
        return ARENA_INVALID_ID
    }

    // A secondary directory can publish the same body (e.g. constant propagation).
    // It watches the type arena's shared epoch while the primary owner keeps its flag.
    func AttachUseIndex(flag: AtomicBool): Bool {
        if (globalUsesDirtyFlag.compareAndSwap(None, Some(flag))) { return true }
        secondaryUseIndexes.fetchAdd(1)
        return false
    }

    func DetachUseIndex(flag: AtomicBool): Bool {
        if (globalUsesDirtyFlag.compareAndSwap(Some(flag), None)) { return true }
        secondaryUseIndexes.fetchSub(1)
        return false
    }

    private func Mutable(): Unit {
        if (frozen) { throw IllegalStateException("arena is frozen") }
        if ((let Some(flag) <- globalUsesDirtyFlag.load()) && !flag.load()) { flag.store(true) }
        if (secondaryUseIndexes.load() != 0) { typeArena.MarkSharedUsesDirty() }
        mutationEpoch++
        verified = false
    }

    public func CreateValue(tag: UInt8, typeId: ChirTypeId, meta!: UInt32 = ARENA_INVALID_ID): ValId {
        Mutable()
        ArenaRequire(tag <= ARENA_GROUP && vals.size < ARENA_VALUE_LIMIT, "invalid arena value tag or capacity")
        if (ArenaIsProvisionalId(typeId)) { provisional = true }
        else if (typeId != ARENA_INVALID_ID) { ArenaIndex(typeId, typeArena.TypeCount()) }
        var row = ValSlot()
        row.typeId = typeId
        row.meta = meta
        if (tag == ARENA_LITERAL && ArenaIsProvisionalId(meta)) { provisional = true }
        let index = vals.Add(row)
        tags.Add(UInt32(tag))
        return ValueIdAt(index)
    }

    public func CreateGroup(): GroupId {
        Mutable()
        var row = GroupSlot()
        let id = groups.size
        row.value = CreateValue(ARENA_GROUP, ARENA_INVALID_ID, meta: id)
        groups.Add(row)
        return id
    }

    private func LiveGroup(id: GroupId): GroupSlot {
        let row = groups[id]
        ArenaRequire((row.flags & ARENA_GROUP_FLAG_DELETED) == 0, "arena group is deleted")
        return row
    }

    public func CreateBlock(group: GroupId): BlockId {
        Mutable()
        var owner = LiveGroup(group)
        var row = BlockSlot()
        let id = blocks.size
        row.group = group
        row.value = CreateValue(ARENA_BLOCK, ARENA_INVALID_ID, meta: id)
        owner.blockStart = AppendArenaEntry(idPool, owner.blockStart, owner.blockLen, id)
        owner.blockLen++
        blocks.Add(row)
        groups[group] = owner
        return id
    }

    // Move a detached region as a unit. Its internal edges, expression IDs and
    // block IDs stay valid, including IDs recorded for source diagnostics.
    func AbsorbBlockGroup(source: GroupId, target: GroupId): ArenaSpan {
        Mutable()
        let region = LiveGroup(source)
        var parent = LiveGroup(target)
        ArenaRequire(source != root && source != target && region.ownerExpr == ARENA_INVALID_ID &&
            ReadValue(region.value).userLen == 0, "expected an unreferenced detached block group")
        var ancestor = target
        while (ancestor != ARENA_INVALID_ID) {
            ArenaRequire(ancestor != source, "cannot move a block group into its descendant")
            let owner = groups[ancestor].ownerExpr
            ancestor = if (owner == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { blocks[links[owner].parent].group }
        }
        for (i in 0..region.blockLen) {
            let id = idPool[region.blockStart + i]
            var block = blocks[id]
            block.group = target
            blocks[id] = block
            parent.blockStart = AppendArenaEntry(idPool, parent.blockStart, parent.blockLen, id)
            parent.blockLen++
        }
        groups[target] = parent
        var emptied = region
        emptied.blockLen = 0
        emptied.blockStart = 0
        emptied.entry = ARENA_INVALID_ID
        groups[source] = emptied
        RemoveGroup(source)
        return ArenaSpan(start: region.blockStart, len: region.blockLen)
    }

    // Incoming edges and expressions must be moved or removed before detaching the block.
    public func RemoveBlock(block: BlockId): Unit {
        Mutable()
        let row = blocks[block]
        ArenaRequire(row.group != ARENA_INVALID_ID && row.exprCount == 0 && row.predLen == 0 &&
            ReadValue(row.value).userLen == 0, "cannot remove a detached, nonempty or referenced block")
        var owner = groups[row.group]
        let span = ArenaSpan(start: owner.blockStart, len: owner.blockLen)
        var index: UInt32 = 0
        while (index < span.len && IdAt(span, index) != block) { index++ }
        ArenaRequire(index < span.len, "block missing from its group")
        owner.blockLen--
        while (index < owner.blockLen) {
            idPool[span.start + index] = IdAt(span, index + 1)
            index++
        }
        if (owner.entry == block) { owner.entry = ARENA_INVALID_ID }
        groups[row.group] = owner
        var detached = BlockSlot()
        detached.value = row.value
        blocks[block] = detached
        catches?.remove(block)
    }

    public func SetRootGroup(group: GroupId): Unit {
        Mutable()
        ArenaRequire(LiveGroup(group).ownerExpr == ARENA_INVALID_ID, "root group has an expression owner")
        root = group
    }

    // Remove the group's blocks and clear its expression owner before deleting it.
    public func RemoveGroup(group: GroupId): Unit {
        Mutable()
        let row = LiveGroup(group)
        ArenaRequire(group != root && row.ownerExpr == ARENA_INVALID_ID && row.blockLen == 0 &&
            row.entry == ARENA_INVALID_ID && ReadValue(row.value).userLen == 0,
            "cannot remove the root or an attached, nonempty or referenced group")
        let params = ArenaSpan(start: row.paramStart, len: row.paramLen)
        for (i in 0..params.len) {
            let param = IdAt(params, i)
            let index = CheckedValueIndex(param)
            var value = vals[index]
            value.meta = ARENA_DETACHED_PARAMETER
            vals[index] = value
            defaults?.remove(param)
        }
        var deleted = GroupSlot()
        deleted.value = row.value
        deleted.flags = ARENA_GROUP_FLAG_DELETED
        groups[group] = deleted
    }

    public func SetGroupEntry(group: GroupId, block: BlockId): Unit {
        Mutable()
        var row = LiveGroup(group)
        ArenaRequire(block == ARENA_INVALID_ID || blocks[block].group == group, "entry belongs to another group")
        row.entry = block
        groups[group] = row
    }

    public func SetGroupParameters(group: GroupId, parameters: Array<ValId>,
        returnValue!: ValId = ARENA_INVALID_ID): Unit {
        Mutable()
        var row = LiveGroup(group)
        for (value in parameters) {
            CheckedValueIndex(value)
            ArenaRequire(ArenaValueTag(value) == ARENA_PARAMETER, "expected an arena parameter")
        }
        if (returnValue != ARENA_INVALID_ID) {
            let i = CheckedValueIndex(returnValue)
            ArenaRequire(ArenaValueTag(returnValue) == ARENA_LOCAL, "expected a local return slot")
            var value = vals[i]
            value.meta = 1
            vals[i] = value
        }
        if (row.returnValue != ARENA_INVALID_ID && row.returnValue != returnValue) {
            let i = CheckedValueIndex(row.returnValue)
            var value = vals[i]
            value.meta = 0
            vals[i] = value
        }
        // Keep the capacity header used by AppendArenaEntry when a translator
        // adds another parameter after installing an initial parameter list.
        if (!parameters.isEmpty()) { idPool.Add(UInt32(parameters.size)) }
        let span = idPool.Append(parameters)
        row.paramStart = span.start
        row.paramLen = span.len
        row.returnValue = returnValue
        groups[group] = row
    }

    func AppendGroupParameter(group: GroupId, param: ValId): Unit {
        Mutable()
        var row = LiveGroup(group)
        ArenaRequire(ArenaValueTag(param) == ARENA_PARAMETER && ReadValue(param).meta == row.paramLen,
            "invalid arena parameter ordinal")
        row.paramStart = AppendArenaEntry(idPool, row.paramStart, row.paramLen, param)
        row.paramLen++
        groups[group] = row
    }

    public func SetOwnedGroups(expr: ExprId, children: Array<GroupId>): Unit {
        Mutable()
        Active(expr)
        let unique = HashSet<GroupId>()
        for (id in children) {
            let row = LiveGroup(id)
            ArenaRequire(id != root && !unique.contains(id) &&
                (row.ownerExpr == ARENA_INVALID_ID || row.ownerExpr == expr), "invalid child group")
            var ancestor = blocks[links[expr].parent].group
            while (ancestor != ARENA_INVALID_ID) {
                ArenaRequire(ancestor != id, "cyclic group ownership")
                let owner = groups[ancestor].ownerExpr
                ancestor = if (owner == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { blocks[links[owner].parent].group }
            }
            unique.add(id)
        }
        let old = OwnedGroups(expr)
        let updated = idPool.Append(children)
        for (i in 0..Int64(old.len)) {
            let id = IdAt(old, UInt32(i))
            var row = groups[id]
            row.ownerExpr = ARENA_INVALID_ID
            groups[id] = row
        }
        for (id in children) {
            var row = groups[id]
            row.ownerExpr = expr
            groups[id] = row
        }
        if (old.len != 0 || updated.len != 0) {
            let table = ownedGroups ?? HashMap<ExprId, UInt64>()
            table[expr] = updated.Pack()
            ownedGroups = Some(table)
        }
    }

    public func DetachOwnedGroups(expr: ExprId): Array<GroupId> {
        let old = OwnedGroups(expr)
        let children = Array<GroupId>(Int64(old.len), { i => IdAt(old, UInt32(i)) })
        SetOwnedGroups(expr, [])
        return children
    }

    public func SetValueMetadata(id: ValId, typeId: ChirTypeId, attrs: UInt64, high: UInt64,
        name!: StrId = ARENA_INVALID_ID, sourceName!: StrId = ARENA_INVALID_ID, loc!: UInt64 = 0): Unit {
        Mutable()
        let i = CheckedValueIndex(id)
        var row = RetypeValue(id, vals[i], typeId)
        row.attrBits = attrs
        vals[i] = row
        if (high != 0 || valueHigh.isSome()) {
            let table = valueHigh ?? HashMap<ValId, UInt64>()
            if (high != 0) { table[id] = high } else { table.remove(id) }
            valueHigh = Some(table)
        }
        StoreNames(id, name, sourceName)
        match (ArenaValueTag(id)) {
            case 5 =>
                var block = blocks[row.meta]
                block.loc = loc
                blocks[row.meta] = block
            case 6 =>
                var group = groups[row.meta]
                group.loc = loc
                group.name = name
                groups[row.meta] = group
            case _ =>
                if (loc != 0) {
                    let table = valueLocs ?? HashMap<ValId, UInt64>()
                    table[id] = loc
                    valueLocs = Some(table)
                } else { valueLocs?.remove(id) }
        }
    }

    public func UpdateValueType(id: ValId, typeId: ChirTypeId): Unit {
        Mutable()
        let index = CheckedValueIndex(id)
        vals[index] = RetypeValue(id, vals[index], typeId)
    }

    private func RetypeValue(id: ValId, old: ValSlot, typeId: ChirTypeId): ValSlot {
        var row = old
        if (ArenaValueTag(id) == ARENA_GROUP) { LiveGroup(row.meta) }
        if (ArenaIsProvisionalId(typeId)) { provisional = true }
        else if (typeId != ARENA_INVALID_ID) { ArenaIndex(typeId, typeArena.TypeCount()) }
        if (ArenaValueTag(id) == ARENA_LITERAL && row.typeId != typeId) {
            if (ArenaIsProvisionalId(typeId) || ArenaIsProvisionalId(row.meta) || typeArena.IsReadOnly()) {
                let deferred = literalRetypes ?? ArrayList<UInt32>()
                let index = ArenaValueIndex(id)
                if (!deferred.contains(index)) { deferred.add(index) }
                literalRetypes = Some(deferred)
                provisional = true
            } else {
                var literal = typeArena.ReadConstant(row.meta)
                literal.typeId = typeId
                row.meta = typeArena.InternConstant(literal)
            }
        }
        row.typeId = typeId
        return row
    }

    public func SetBlockAttributes(block: BlockId, low: UInt64, high: UInt64): Unit {
        let id = ReadBlock(block).value
        let (name, source) = ValueNames(id)
        SetValueMetadata(id, ReadValue(id).typeId, low, high,
            name: name, sourceName: source, loc: ValueLocation(id))
    }

    public func SetExprAttributes(id: ExprId, low: UInt64, high: UInt64): Unit {
        Mutable()
        var row = Active(id)
        if ((low & ArenaAttr(Attribute.EXCLAVE)) != 0 && row.kind == UInt8(ExprKindIndex(ExprKind.LAMBDA))) {
            mayHaveNestedExclave = true
        }
        if (low != 0 || high != 0) {
            let table = exprAttrs ?? HashMap<ExprId, (UInt64, UInt64)>()
            table[id] = (low, high)
            exprAttrs = Some(table)
            row.flags |= ARENA_EXPR_METADATA
        } else {
            exprAttrs?.remove(id)
            row.flags &= UInt16.Max ^ ARENA_EXPR_METADATA
        }
        exprs[id] = row
    }

    public func SetParameterDefaultValue(id: ValId, helper: ValId): Unit {
        Mutable()
        ParameterDefaultValue(id)
        VerifyArenaParameterDefault(this, helper)
        if (helper == ARENA_INVALID_ID && defaults.isNone()) { return }
        let table = defaults ?? HashMap<ValId, ValId>()
        table[id] = helper
        defaults = Some(table)
    }

    public func SetCatchTypes(block: BlockId, types: Array<ChirTypeId>, landingPad!: Bool = true): Unit {
        Mutable()
        var row = blocks[block]
        ArenaRequire(row.group != ARENA_INVALID_ID, "block is detached")
        ArenaRequire(landingPad || types.isEmpty(), "ordinary blocks cannot have catch types")
        for (ty in types) {
            if (ArenaIsProvisionalId(ty)) { provisional = true } else { typeArena.ReadType(ty) }
        }
        if (landingPad) { row.flags |= ARENA_LANDING_PAD } else { row.flags &= UInt16.Max ^ ARENA_LANDING_PAD }
        if (!types.isEmpty() || catches.isSome()) {
            let table = catches ?? HashMap<BlockId, UInt64>()
            table[block] = StoreTypedIds(types, Some(false)).Pack()
            catches = Some(table)
        }
        blocks[block] = row
    }

    public func StoreIds(ids: Array<UInt32>): ArenaSpan { StoreTypedIds(ids, None) }

    public func StoreTypeIds(ids: Array<ChirTypeId>): ArenaSpan { StoreTypedIds(ids, Some(false)) }
    public func StoreStringIds(ids: Array<StrId>): ArenaSpan { StoreTypedIds(ids, Some(true)) }

    private func StoreTypedIds(ids: Array<UInt32>, stringIds: Option<Bool>): ArenaSpan {
        Mutable()
        let span = idPool.Append(ids)
        for (i in 0..ids.size) {
            if (ArenaIsProvisionalId(ids[i])) {
                let fixups = spanFixups ?? HashMap<UInt32, Option<Bool>>()
                fixups[span.start + UInt32(i)] = stringIds
                spanFixups = Some(fixups)
                provisional = true
            }
        }
        return span
    }

    public func RegisterFilePath(file: UInt32, path: String): Unit {
        Mutable()
        locations.RegisterFilePath(file, path)
    }

    public func EncodeLocation(loc: DebugLocation): UInt64 {
        Mutable()
        return locations.Encode(loc)
    }

    func EncodeLocationWithPath(loc: DebugLocation, path: StrId): UInt64 {
        Mutable()
        if (ArenaIsProvisionalId(path)) { provisional = true }
        return locations.Encode(loc, internedPath: Some(path))
    }

    func CopyLocation(source: ChirFuncArena, packed: UInt64): UInt64 {
        Mutable()
        return locations.CopyFrom(source.locations, packed)
    }

    public func DecodeLocation(packed: UInt64): DebugLocation { locations.Decode(packed) }

    func DecodeWorkerLocation(packed: UInt64, pool: ArenaLocalInternPool): DebugLocation {
        return locations.Decode(packed, { id => pool.ReadString(id) })
    }

    private func Active(id: ExprId): ExprSlot {
        let row = exprs[id]
        ArenaRequire((row.flags & (ARENA_ATTACHED | ARENA_DELETED)) == ARENA_ATTACHED, "expression is not attached")
        return row
    }

    private func AppendUser(value: ValId, expr: ExprId): Unit {
        let index = ArenaValueIndex(value)
        var row = vals[index]
        if (row.userLen == 0) {
            row.singleUser = expr
        } else {
            row.extraUserStart = AppendArenaEntry(userPool, row.extraUserStart, row.userLen - 1, expr)
        }
        row.userLen++
        vals[index] = row
    }

    // Compact in visit order and remove just the first matching occurrence for
    // operand edits. Disconnecting an entire expression removes all its entries.
    private func RemoveUsers(value: ValId, expr: ExprId, all: Bool): Unit {
        let index = ArenaValueIndex(value)
        var row = vals[index]
        var written: UInt32 = 0
        var removed = false
        for (i in 0..Int64(row.userLen)) {
            let j = UInt32(i)
            let user = if (j == 0) { row.singleUser } else { userPool[row.extraUserStart + (j - 1)] }
            if (user == expr && (all || !removed)) {
                removed = true
            } else {
                if (written != j) {
                    if (written == 0) { row.singleUser = user }
                    else { userPool[row.extraUserStart + (written - 1)] = user }
                }
                written++
            }
        }
        ArenaRequire(removed, "missing reverse use")
        if (written == 0) { row.singleUser = ARENA_INVALID_ID }
        row.userLen = written
        vals[index] = row
    }

    private func AddPredecessor(block: BlockId, source: BlockId): Unit {
        var row = blocks[block]
        row.predStart = AppendArenaEntry(idPool, row.predStart, row.predLen, source)
        row.predLen++
        blocks[block] = row
    }

    private func RemovePredecessor(block: BlockId, source: BlockId): Unit {
        var row = blocks[block]
        var i: UInt32 = 0
        while (i < row.predLen && idPool[row.predStart + i] != source) { i++ }
        ArenaRequire(i < row.predLen, "missing predecessor")
        row.predLen--
        while (i < row.predLen) {
            idPool[row.predStart + i] = idPool[row.predStart + i + 1]
            i++
        }
        blocks[block] = row
    }

    private func HasSuccessor(expr: ExprId, value: ValId): Bool {
        for (i in Int64(FirstSuccessor(expr))..Int64(OperandCount(expr))) {
            if (Operand(expr, UInt32(i)) == value) { return true }
        }
        return false
    }

    private func UpdateEdges(id: ExprId, block: BlockId, adding: Bool): Unit {
        let first = FirstSuccessor(id)
        let count = OperandCount(id)
        if (first == count) { return }
        if (count - first <= 2) {
            let target = ReadValue(Operand(id, first)).meta
            if (adding) { AddPredecessor(target, block) } else { RemovePredecessor(target, block) }
            if (count - first == 2) {
                let other = ReadValue(Operand(id, first + 1)).meta
                if (other != target) {
                    if (adding) { AddPredecessor(other, block) } else { RemovePredecessor(other, block) }
                }
            }
            return
        }
        let seen = HashSet<BlockId>()
        for (i in Int64(first)..Int64(count)) {
            let target = ReadValue(Operand(id, UInt32(i))).meta
            if (!seen.contains(target)) {
                if (adding) { AddPredecessor(target, block) } else { RemovePredecessor(target, block) }
                seen.add(target)
            }
        }
    }

    private func CheckPosition(block: BlockId, before: ExprId, term: Bool, moving: ExprId): Unit {
        let row = blocks[block]
        ArenaRequire(row.group != ARENA_INVALID_ID, "block is detached")
        if (before != ARENA_INVALID_ID) {
            Active(before)
            ArenaRequire(links[before].parent == block && !term, "invalid insertion before an expression")
        } else {
            let tail = if (row.lastExpr == moving && moving != ARENA_INVALID_ID) { links[moving].prev }
                else { row.lastExpr }
            ArenaRequire(tail == ARENA_INVALID_ID || !IsTerminator(tail), "expression after a terminator")
        }
    }

    private func Attach(id: ExprId, block: BlockId, before: ExprId): Unit {
        var target = blocks[block]
        let prev = if (before == ARENA_INVALID_ID) { target.lastExpr } else { links[before].prev }
        var link = ExprLink()
        link.parent = block
        link.prev = prev
        link.next = before
        links[id] = link
        if (prev == ARENA_INVALID_ID) {
            target.firstExpr = id
        } else {
            var previous = links[prev]
            previous.next = id
            links[prev] = previous
        }
        if (before == ARENA_INVALID_ID) {
            target.lastExpr = id
        } else {
            var next = links[before]
            next.prev = id
            links[before] = next
        }
        target.exprCount++
        blocks[block] = target
    }

    private func Detach(id: ExprId): Unit {
        let link = links[id]
        var row = blocks[link.parent]
        if (link.prev == ARENA_INVALID_ID) {
            row.firstExpr = link.next
        } else {
            var previous = links[link.prev]
            previous.next = link.next
            links[link.prev] = previous
        }
        if (link.next == ARENA_INVALID_ID) {
            row.lastExpr = link.prev
        } else {
            var next = links[link.next]
            next.prev = link.prev
            links[link.next] = next
        }
        row.exprCount--
        blocks[link.parent] = row
        links[id] = ExprLink()
    }

    public func AppendExpr(block: BlockId, kind: ExprKind, operands: Array<ValId>,
        result!: ValId = ARENA_INVALID_ID, payload!: Array<UInt64> = [], loc!: UInt64 = 0): ExprId {
        return Insert(block, ARENA_INVALID_ID, kind, operands, result, payload, loc)
    }

    public func InsertBefore(before: ExprId, kind: ExprKind, operands: Array<ValId>,
        result!: ValId = ARENA_INVALID_ID, payload!: Array<UInt64> = [], loc!: UInt64 = 0): ExprId {
        Active(before)
        return Insert(links[before].parent, before, kind, operands, result, payload, loc)
    }

    private func Insert(block: BlockId, before: ExprId, kind: ExprKind, operands: Array<ValId>,
        result: ValId, payload: Array<UInt64>, loc: UInt64): ExprId {
        Mutable()
        ArenaRequire(operands.size < Int64(ARENA_INVALID_ID) && payload.size < Int64(ARENA_INVALID_ID),
            "arena expression is too large")
        let ordinal = UInt8(ExprKindIndex(kind))
        ArenaRequire(ordinal != 0, "invalid arena opcode")
        CheckPosition(block, before, ArenaOpcodeIsTerminator(ordinal), ARENA_INVALID_ID)
        let group = blocks[block].group
        let count = UInt32(operands.size)
        var first = count
        for (i in 0..operands.size) {
            let operand = operands[i]
            let value = ReadValue(operand)
            if (ArenaValueTag(operand) == ARENA_GROUP) { LiveGroup(value.meta) }
            if (ArenaValueTag(operand) == ARENA_BLOCK) {
                first = min(first, UInt32(i))
                ArenaRequire(blocks[value.meta].group == group && blocks[value.meta].value == operand,
                    "successor belongs to another group or is invalid")
            } else {
                ArenaRequire(first == count, "successor operands must form a suffix")
            }
        }
        ArenaRequire(ArenaOpcodeAllowsSuccessors(ordinal, count - first), "invalid successor count")
        if (result != ARENA_INVALID_ID) {
            ArenaRequire(ArenaValueTag(result) == ARENA_LOCAL && ReadValue(result).defExpr == ARENA_INVALID_ID,
                "expression result already has a definition or is not local")
        }
        var row = ExprSlot()
        if (loc != 0) { locations.Validate(loc) }
        row.kind = ordinal
        row.packedLoc = loc
        row.result = result
        row.flags = ARENA_ATTACHED | ARENA_CONNECTED
        row = EncodeOperands(row, operands, first, payload)
        let id = exprs.Add(row)
        TrackPayload(kind, Payload(id))
        if (kind == ExprKind.EXCLAVE) { mayHaveNestedExclave = true }
        links.Add(ExprLink())
        Attach(id, block, before)
        if (result != ARENA_INVALID_ID) {
            let index = ArenaValueIndex(result)
            var value = vals[index]
            value.defExpr = id
            vals[index] = value
        }
        for (operand in operands) { AppendUser(operand, id) }
        UpdateEdges(id, block, true)
        return id
    }

    private func EncodeOperands(old: ExprSlot, operands: Array<ValId>, first: UInt32,
        payload: Array<UInt64>): ExprSlot {
        var row = old
        let count = UInt32(operands.size)
        row.inlineCount = UInt8(min(count, 2u32))
        if (count >= 1) { row.op0 = operands[0] }
        if (count >= 2) { row.op1 = operands[1] }
        let overflow = count - UInt32(row.inlineCount)
        row.extraOpStart = opPool.Reserve(overflow)
        for (i in 0..Int64(overflow)) { opPool[row.extraOpStart + UInt32(i)] = operands[i + 2] }
        row.flags &= UInt16.Max ^ ARENA_WIDE
        let wide = count >= UInt32(UInt16.Max)
        row.extraOpLen = if (wide) { UInt16.Max } else { UInt16(overflow) }
        row.firstSuccessor = UInt16(min(first, UInt32(UInt16.Max)))
        if (wide) { row.flags |= ARENA_WIDE }
        row.payloadIdx = StorePayload(payload, wide, count, first)
        return row
    }

    // Preserve the expression/result IDs, exception edges, annotations and location.
    public func RewriteApply(id: ExprId, callee: ValId, args: Array<ValId>): Unit {
        Mutable()
        let row = Active(id)
        let kind = ArenaExprKind(row.kind)
        ArenaRequire(kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY, "expected direct call")
        let first = FirstSuccessor(id)
        let n = OperandCount(id)
        let next = [callee].concat(args)
        for (v in next) {
            ReadValue(v)
            ArenaRequire(ArenaValueTag(v) != ARENA_BLOCK && ArenaValueTag(v) != ARENA_GROUP, "invalid call operand")
        }
        let edges = Array<ValId>(Int64(n - first), { i => Operand(id, first + UInt32(i)) })
        let words = Payload(id)
        let payload = Array<UInt64>(Int64(words.len), { i => WordAt(words, UInt32(i)) })
        for (i in 0..first) { RemoveUsers(Operand(id, i), id, false) }
        exprs[id] = EncodeOperands(row, next.concat(edges), UInt32(next.size), payload)
        for (v in next) { AppendUser(v, id) }
        TrackPayload(kind, Payload(id))
    }

    private func StoreOperand(id: ExprId, index: UInt32, value: ValId): Unit {
        var row = exprs[id]
        match (index) {
            case 0 =>
                row.op0 = value
                exprs[id] = row
            case 1 =>
                row.op1 = value
                exprs[id] = row
            case _ => opPool[ArenaSpanIndex(row.extraOpStart, index - 2)] = value
        }
        if (index == 1 && row.kind == UInt8(ExprKindIndex(ExprKind.INVOKE))) {
            let payload = Payload(id)
            if (payload.len >= 2) {
                let oldType = ArenaCallPayload(this, payload).receiver
                let replacement = ReadValue(value).typeId
                let offset = payload.start + ARENA_CALL_RECEIVER
                if (ArenaIsProvisionalId(oldType) || ArenaIsProvisionalId(replacement) ||
                    SparseGet(receiverUpdates, offset).isSome()) {
                    let updates = receiverUpdates ?? HashMap<UInt32, ArrayList<ChirTypeId>>()
                    let queue = updates.get(offset) ?? ArrayList<ChirTypeId>()
                    queue.add(replacement)
                    updates[offset] = queue
                    receiverUpdates = Some(updates)
                    provisional = true
                } else if (typeArena.ShouldUpdateInvokeType(oldType, replacement)) {
                    extraData[offset] = UInt64(replacement)
                }
            }
        }
    }

    public func SetExprPayload(id: ExprId, payload: Array<UInt64>): Unit {
        Mutable()
        var row = Active(id)
        ArenaRequire(payload.size < Int64(ARENA_INVALID_ID), "arena payload is too large")
        let wide = (row.flags & ARENA_WIDE) != 0
        let count = OperandCount(id)
        let first = FirstSuccessor(id)
        row.payloadIdx = StorePayload(payload, wide, count, first)
        exprs[id] = row
        TrackPayload(ArenaExprKind(row.kind), Payload(id))
    }

    private func TrackWord(words: ArenaSpan, i: UInt32, stringId: Bool): Unit {
        if (i >= words.len) { return }
        let offset = words.start + i
        let word = extraData[offset]
        if (word > UInt64(UInt32.Max) || !ArenaIsProvisionalId(UInt32(word))) { return }
        let fixups = wordFixups ?? ArrayList<(UInt32, Bool)>()
        fixups.add((offset, stringId))
        wordFixups = Some(fixups)
        provisional = true
    }

    private func TrackSpan(words: ArenaSpan, i: UInt32, stringIds: Bool): Unit {
        if (i >= words.len || spanFixups.isNone()) { return }
        let fixups = spanFixups.getOrThrow()
        let span = ArenaSpan.Unpack(extraData[words.start + i])
        if (UInt64(span.start) + UInt64(span.len) > UInt64(idPool.size)) { return }
        // A raw span can be shared by two payloads. If their ID domains
        // differ, give the new payload its own copy before either is patched.
        for (j in 0..span.len) {
            if (let Some(Some(previous)) <- fixups.get(span.start + j) && previous != stringIds) {
                let copy = StoreTypedIds(Array<UInt32>(Int64(span.len), { k => IdAt(span, UInt32(k)) }), Some(stringIds))
                extraData[words.start + i] = copy.Pack()
                return
            }
        }
        for (j in 0..span.len) {
            let idx = span.start + j
            if (ArenaIsProvisionalId(idPool[idx])) { fixups[idx] = Some(stringIds) }
        }
    }

    private func TrackPayload(kind: ExprKind, words: ArenaSpan): Unit {
        if (words.len == 0) { return }
        match (ArenaOpcodePayload(kind)) {
            case ArenaPayloadFormat.Type => TrackWord(words, 0, false)
            case ArenaPayloadFormat.NamePath => TrackSpan(words, 0, true)
            case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch =>
                TrackSpan(words, 0, false)
                TrackWord(words, ARENA_CALL_RECEIVER, false)
            case ArenaPayloadFormat.Intrinsic | ArenaPayloadFormat.Instantiation => TrackSpan(words, 0, false)
            case ArenaPayloadFormat.Debug => TrackWord(words, 0, true)
            case ArenaPayloadFormat.InlineAsm =>
                TrackWord(words, 0, true)
                TrackWord(words, 1, true)
            case ArenaPayloadFormat.Spawn => TrackWord(words, 1, true)
            case ArenaPayloadFormat.Lambda =>
                TrackWord(words, 0, false)
                TrackWord(words, 1, true)
                TrackWord(words, 2, true)
                TrackSpan(words, 4, false)
            case ArenaPayloadFormat.Empty | ArenaPayloadFormat.IndexPath | ArenaPayloadFormat.Overflow |
                ArenaPayloadFormat.Branch | ArenaPayloadFormat.Switch => ()
        }
    }

    func HasPendingLiteralRetypes(): Bool { literalRetypes.isSome() }

    public func PatchProvisionalIds(maps: ProvisionalIdMaps): Unit {
        if (!provisional) { return }
        let strMap = maps.strMap
        let typeMap = maps.typeMap
        let constMap = maps.constMap
        Mutable()
        if (let Some(fixups) <- spanFixups) {
            for ((_, domain) in fixups) {
                ArenaRequire(domain.isSome(), "provisional ID span has no payload domain")
            }
        }
        for (i in 0..vals.size) {
            var row = vals[i]
            row.typeId = ArenaRemapId(row.typeId, typeMap)
            if ((tags[i] & 7) == UInt32(ARENA_LITERAL)) { row.meta = ArenaRemapId(row.meta, constMap) }
            if ((tags[i] & 0x4000_0000u32) != 0) {
                let id = ValueIdAt(i)
                StoreNames(id, ArenaRemapId(ValueNames(id)[0], strMap), ARENA_INVALID_ID)
            }
            vals[i] = row
        }
        if (let Some(indices) <- literalRetypes) {
            for (i in indices) {
                var row = vals[i]
                var literal = typeArena.ReadConstant(row.meta)
                literal.typeId = row.typeId
                row.meta = typeArena.InternConstant(literal)
                vals[i] = row
            }
            literalRetypes = None
        }
        if (let Some(names) <- valueNames) {
            for (id in names.keys().toArray()) {
                let (name, source) = ValueNames(id)
                StoreNames(id, ArenaRemapId(name, strMap), ArenaRemapId(source, strMap))
            }
        }
        for (i in 0..groups.size) {
            var row = groups[i]
            row.name = ArenaRemapId(row.name, strMap)
            groups[i] = row
        }
        locations.PatchPaths(strMap)
        for (i in 0..annotations.size) {
            let row = annotations[i]
            if (row.kind == CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE) {
                annotations[i] = ArenaAnnotationSlot(row.kind, UInt64(ArenaRemapId(UInt32(row.bits), typeMap)),
                    present: row.present)
            }
        }
        if (let Some(fixups) <- wordFixups) {
            for ((idx, isString) in fixups) {
                extraData[idx] = UInt64(ArenaRemapId(UInt32(extraData[idx]), if (isString) { strMap } else { typeMap }))
            }
        }
        if (let Some(fixups) <- spanFixups) {
            for ((idx, domain) in fixups) {
                let isString = domain.getOrThrow()
                idPool[idx] = ArenaRemapId(idPool[idx], if (isString) { strMap } else { typeMap })
            }
        }
        if (let Some(updates) <- receiverUpdates) {
            for ((offset, queue) in updates) {
                var receiver = UInt32(extraData[offset])
                for (candidate in queue) {
                    let replacement = ArenaRemapId(candidate, typeMap)
                    if (typeArena.ShouldUpdateInvokeType(receiver, replacement)) { receiver = replacement }
                }
                extraData[offset] = UInt64(receiver)
            }
            receiverUpdates = None
        }
        wordFixups = None
        spanFixups = None
        provisional = false
    }

    private func StorePayload(payload: Array<UInt64>, wide: Bool, count: UInt32, first: UInt32): UInt32 {
        if (!wide && payload.isEmpty()) { return ARENA_INVALID_ID }
        let index = extraData.size
        if (wide) {
            extraData.Add(UInt64(count))
            extraData.Add(UInt64(first))
        }
        extraData.Add(UInt64(payload.size))
        extraData.Append(payload)
        return index
    }

    public func SetExprLocation(id: ExprId, loc: UInt64): Unit {
        Mutable()
        var row = Active(id)
        locations.Validate(loc)
        row.packedLoc = loc
        exprs[id] = row
    }

    func SetApplyThisType(expr: ExprId, typeId: ChirTypeId): Unit {
        Mutable()
        let kind = ArenaExprKind(Active(expr).kind)
        ArenaRequire(kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY, "expected an arena apply")
        let payload = Payload(expr)
        extraData[payload.start + ARENA_CALL_RECEIVER] = UInt64(typeId)
        TrackWord(payload, ARENA_CALL_RECEIVER, false)
    }

    func RedirectExit(expr: ExprId, target: BlockId): Unit {
        Mutable()
        var row = Active(expr)
        let parent = links[expr].parent
        let dest = blocks[target]
        ArenaRequire(row.kind == UInt8(ExprKindIndex(ExprKind.EXIT)) && OperandCount(expr) <= 1 &&
            row.result == ARENA_INVALID_ID && dest.group == blocks[parent].group, "invalid loop exit")
        if (row.inlineCount != 0) { RemoveUsers(row.op0, expr, true) }
        row.kind = UInt8(ExprKindIndex(ExprKind.GOTO))
        row.op0 = dest.value
        row.inlineCount = 1
        row.firstSuccessor = 0
        exprs[expr] = row
        AppendUser(dest.value, expr)
        AddPredecessor(target, parent)
    }

    private func CheckReplacement(expr: ExprId, old: ValId, value: ValId): Unit {
        let replacement = ReadValue(value)
        if (ArenaValueTag(value) == ARENA_GROUP) { LiveGroup(replacement.meta) }
        let successor = ArenaValueTag(old) == ARENA_BLOCK
        ArenaRequire(successor == (ArenaValueTag(value) == ARENA_BLOCK), "operand and successor domains differ")
        if (successor) {
            let target = blocks[replacement.meta]
            ArenaRequire(target.value == value && target.group == blocks[links[expr].parent].group,
                "successor belongs to another group or is invalid")
        }
    }

    public func ReplaceOperand(expr: ExprId, index: UInt32, value: ValId): Unit {
        Mutable()
        Active(expr)
        let old = Operand(expr, index)
        if (old == value) { return }
        CheckReplacement(expr, old, value)
        let successor = ArenaValueTag(old) == ARENA_BLOCK
        let addEdge = successor && !HasSuccessor(expr, value)
        RemoveUsers(old, expr, false)
        StoreOperand(expr, index, value)
        AppendUser(value, expr)
        if (successor) {
            let parent = links[expr].parent
            if (!HasSuccessor(expr, old)) { RemovePredecessor(ReadValue(old).meta, parent) }
            if (addEdge) { AddPredecessor(ReadValue(value).meta, parent) }
        }
    }

    // Successor indices are relative to the start of the successor suffix.
    public func ReplaceSuccessor(expr: ExprId, index: UInt32, block: BlockId): Unit {
        let first = FirstSuccessor(expr)
        ArenaIndex(index, OperandCount(expr) - first)
        ReplaceOperand(expr, first + index, blocks[block].value)
    }

    public func ReplaceUses(from: ValId, to: ValId): Unit {
        Mutable()
        let index = CheckedValueIndex(from)
        CheckedValueIndex(to)
        if (from == to) { return }
        var source = vals[index]
        if (ArenaValueTag(from) == ARENA_LOCAL) {
            // Local rewrites never touch successor slots. The source span stays
            // stable while destination occurrences are appended.
            if (source.userLen == 0) { return }
            ArenaRequire(ArenaValueTag(to) != ARENA_BLOCK, "operand and successor domains differ")
            if (ArenaValueTag(to) == ARENA_GROUP) { LiveGroup(vals[ArenaValueIndex(to)].meta) }
            var last = ARENA_INVALID_ID
            for (i in 0..Int64(source.userLen)) {
                let expr = User(from, UInt32(i))
                if (expr != last) {
                    for (j in 0..Int64(FirstSuccessor(expr))) {
                        if (Operand(expr, UInt32(j)) == from) { StoreOperand(expr, UInt32(j), to) }
                    }
                    last = expr
                }
                AppendUser(to, expr)
            }
            source.singleUser = ARENA_INVALID_ID
            source.userLen = 0
            vals[index] = source
            return
        }
        let users = Array<ExprId>(Int64(source.userLen), { i => User(from, UInt32(i)) })
        let seen = HashSet<ExprId>()
        let unique = ArrayList<ExprId>()
        for (expr in users) {
            if (!seen.contains(expr)) {
                CheckReplacement(expr, from, to)
                seen.add(expr)
                unique.add(expr)
            }
        }
        let successor = ArenaValueTag(from) == ARENA_BLOCK
        for (expr in unique) {
            let addEdge = successor && !HasSuccessor(expr, to)
            for (i in 0..Int64(OperandCount(expr))) {
                if (Operand(expr, UInt32(i)) == from) { StoreOperand(expr, UInt32(i), to) }
            }
            if (successor) {
                let parent = links[expr].parent
                RemovePredecessor(ReadValue(from).meta, parent)
                if (addEdge) { AddPredecessor(ReadValue(to).meta, parent) }
            }
        }
        // Reproduce the source list order, including interleaved occurrences.
        for (expr in users) { AppendUser(to, expr) }
        source.singleUser = ARENA_INVALID_ID
        source.userLen = 0
        vals[index] = source
    }

    public func MoveExpr(expr: ExprId, block: BlockId, before!: ExprId = ARENA_INVALID_ID): Unit {
        Mutable()
        Active(expr)
        let link = links[expr]
        if (block == link.parent && (before == expr || before == link.next)) { return }
        CheckPosition(block, before, IsTerminator(expr), expr)
        if (block != link.parent) {
            let group = blocks[block].group
            for (i in Int64(FirstSuccessor(expr))..Int64(OperandCount(expr))) {
                let target = ReadValue(Operand(expr, UInt32(i))).meta
                ArenaRequire(blocks[target].group == group, "moving expression would cross a CFG group")
            }
            var ancestor = group
            while (ancestor != ARENA_INVALID_ID) {
                let owner = groups[ancestor].ownerExpr
                ArenaRequire(owner != expr, "moving expression would create cyclic group ownership")
                ancestor = if (owner == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { blocks[links[owner].parent].group }
            }
            UpdateEdges(expr, link.parent, false)
        }
        Detach(expr)
        Attach(expr, block, before)
        if (block != link.parent) { UpdateEdges(expr, block, true) }
    }

    public func RemoveExpr(expr: ExprId): Unit {
        Mutable()
        var row = Active(expr)
        ArenaRequire(OwnedGroups(expr).len == 0, "detach or transfer child groups before removing their owner")
        if (row.result != ARENA_INVALID_ID) {
            let value = ReadValue(row.result)
            for (i in 0..Int64(value.userLen)) {
                ArenaRequire(User(row.result, UInt32(i)) == expr, "expression result still has users")
            }
        }
        UpdateEdges(expr, links[expr].parent, false)
        let count = OperandCount(expr)
        if (count <= 2) {
            // Inline operands need no scratch storage.
            if (count > 0) { RemoveUsers(row.op0, expr, true) }
            if (count == 2 && row.op1 != row.op0) { RemoveUsers(row.op1, expr, true) }
        } else if (count <= 8) {
            for (i in 0..count) {
                let operand = Operand(expr, i)
                var j = 0u32
                while (j < i && Operand(expr, j) != operand) { j++ }
                if (j == i) { RemoveUsers(operand, expr, true) }
            }
        } else {
            // Stamp each value once even for wide calls or repeated switch
            // destinations. Each removed expression ID is used once.
            let seen = removedOperands ?? ArenaBuffer<ExprId>(ARENA_INVALID_ID)
            seen.Reserve(vals.size - seen.size)
            removedOperands = Some(seen)
            for (i in 0..Int64(count)) {
                let operand = Operand(expr, UInt32(i))
                let index = ArenaValueIndex(operand)
                if (seen[index] != expr) {
                    seen[index] = expr
                    RemoveUsers(operand, expr, true)
                }
            }
        }
        Detach(expr)
        if (row.result != ARENA_INVALID_ID) {
            let index = ArenaValueIndex(row.result)
            var value = vals[index]
            value.defExpr = ARENA_INVALID_ID
            vals[index] = value
        }
        row = ExprSlot()
        row.flags = ARENA_DELETED
        exprs[expr] = row
        exprAttrs?.remove(expr)
        exprAnnotationSpans?.remove(expr)
    }

    // All external body IDs expire on success. Package passes use CompactBodies
    // so the wire directory is remapped at the same barrier.
    public func Compact(): Bool {
        if (frozen) { throw IllegalStateException("arena is frozen") }
        return CompactRows(true).isSome()
    }

    private func NeedsCompaction(): Bool {
        var liveExprs = 0i64
        var liveOps = 0i64
        var liveWords = 0i64
        var liveIds = 0i64
        for (id in 0..exprs.size) {
            if (IsDeleted(id)) { continue }
            liveExprs++
            let row = exprs[id]
            liveOps += Int64(OperandCount(id)) - Int64(row.inlineCount)
            liveIds += Int64(OwnedGroups(id).len)
            if (row.payloadIdx == ARENA_INVALID_ID) { continue }
            let payload = Payload(id)
            liveWords += Int64(payload.len) + Int64(payload.start - row.payloadIdx)
            if (let Some(index) <- PayloadSpanIndex(row.kind)) {
                liveIds += Int64(ArenaSpan.Unpack(WordAt(payload, index)).len)
            }
        }
        if (4 * liveExprs < 3 * Int64(exprs.size) || Int64(opPool.size) > 3 * liveOps ||
            Int64(extraData.size) > 3 * liveWords) { return true }
        var liveBlocks = 0i64
        for (id in 0..blocks.size) {
            let row = blocks[id]
            if (row.group == ARENA_INVALID_ID) { continue }
            liveBlocks++
            liveIds += Int64(CatchTypes(id).len)
            if (row.predLen > 0) { liveIds += Int64(row.predLen) + 1 }
        }
        if (4 * liveBlocks < 3 * Int64(blocks.size)) { return true }
        var liveGroups = 0i64
        var parameters = 0i64
        for (id in 0..groups.size) {
            let row = groups[id]
            if ((row.flags & ARENA_GROUP_FLAG_DELETED) != 0) { continue }
            liveGroups++
            parameters += Int64(row.paramLen)
            if (row.blockLen > 0) { liveIds += Int64(row.blockLen) + 1 }
            if (row.paramLen > 0) { liveIds += Int64(row.paramLen) + 1 }
        }
        for (i in 0..annotations.size) {
            if (annotations[i].kind == ARENA_ANNOTATION_FACTORY_INFO) {
                liveIds += Int64(ArenaSpan.Unpack(annotations[i].bits).len)
            }
        }
        if (4 * liveGroups < 3 * Int64(groups.size) || Int64(idPool.size) > 3 * liveIds) { return true }
        var liveUsers = 0i64
        var unused = 0i64
        var parameterSlots = 0i64
        for (i in 0..vals.size) {
            let row = vals[i]
            if (row.userLen > 1) { liveUsers += Int64(row.userLen) }
            let tag = ArenaValueTag(ValueIdAt(i))
            if (tag == ARENA_PARAMETER) { parameterSlots++ }
            else if (row.userLen == 0 && row.defExpr == ARENA_INVALID_ID && tag < ARENA_BLOCK &&
                !(tag == ARENA_LOCAL && row.meta == 1)) { unused++ }
        }
        unused += max(0i64, parameterSlots - parameters)
        return Int64(userPool.size) > 3 * liveUsers || 4 * unused > Int64(vals.size)
    }

    private func PayloadSpanIndex(ordinal: UInt8): Option<UInt32> {
        match (ArenaOpcodePayload(ArenaExprKind(ordinal))) {
            case ArenaPayloadFormat.NamePath | ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch |
                ArenaPayloadFormat.Intrinsic | ArenaPayloadFormat.Instantiation => Some(0u32)
            case ArenaPayloadFormat.Lambda => Some(4u32)
            case _ => None
        }
    }

    // Editable spans require their capacity header even after packing.
    private func PackIds(dst: ChirFuncArena, span: ArenaSpan, transform: (UInt32) -> UInt32,
        editable!: Bool = false): ArenaSpan {
        if (span.len == 0) { return ArenaSpan() }
        if (editable) { dst.idPool.Add(span.len) }
        let start = dst.idPool.Reserve(span.len)
        for (i in 0..span.len) { dst.idPool[start + i] = transform(IdAt(span, i)) }
        return ArenaSpan(start: start, len: span.len)
    }

    private func PackAnnotations(dst: ChirFuncArena, span: ArenaSpan): Array<ArenaAnnotationSlot> {
        Array<ArenaAnnotationSlot>(Int64(span.len), { i =>
            let a = ReadAnnotation(span, UInt32(i))
            if (a.kind == ARENA_ANNOTATION_FACTORY_INFO) {
                let ids = PackIds(dst, ArenaSpan.Unpack(a.bits), { id => id })
                ArenaAnnotationSlot(a.kind, ids.Pack(), present: a.present)
            } else { a }
        })
    }

    private func PackGroups(dst: ChirFuncArena, plan: ArenaCompaction): Unit {
        dst.groups.Reserve(plan.groupCount)
        for (id in 0..groups.size) {
            var row = groups[id]
            if ((row.flags & ARENA_GROUP_FLAG_DELETED) != 0) { continue }
            row.value = plan.Value(row.value)
            row.entry = plan.Block(row.entry)
            row.returnValue = plan.Value(row.returnValue)
            row.ownerExpr = plan.Expr(row.ownerExpr)
            row.blockStart = PackIds(dst, ArenaSpan(start: row.blockStart, len: row.blockLen),
                plan.Block, editable: true).start
            row.paramStart = PackIds(dst, ArenaSpan(start: row.paramStart, len: row.paramLen),
                plan.Value, editable: true).start
            dst.groups[plan.Group(id)] = row
        }
        dst.blocks.Reserve(plan.blockCount)
        for (id in 0..blocks.size) {
            var row = blocks[id]
            if (row.group == ARENA_INVALID_ID) { continue }
            row.group = plan.Group(row.group)
            row.value = plan.Value(row.value)
            row.firstExpr = plan.Expr(row.firstExpr)
            row.lastExpr = plan.Expr(row.lastExpr)
            row.predStart = PackIds(dst, ArenaSpan(start: row.predStart, len: row.predLen),
                plan.Block, editable: true).start
            dst.blocks[plan.Block(id)] = row
            let span = CatchTypes(id)
            if (span.len != 0) {
                let table = dst.catches ?? HashMap<BlockId, UInt64>()
                table[plan.Block(id)] = PackIds(dst, span, { ty => ty }).Pack()
                dst.catches = Some(table)
            }
        }
    }

    private func PackValues(dst: ChirFuncArena, plan: ArenaCompaction): Unit {
        dst.vals.Reserve(plan.valueCount)
        dst.tags.Reserve(plan.valueCount)
        dst.bodyNames = bodyNames
        for (i in 0..vals.size) {
            let mapped = plan.values[Int64(i)]
            if (mapped == ARENA_INVALID_ID) { continue }
            let id = ValueIdAt(i)
            let j = ArenaValueIndex(mapped)
            var row = vals[i]
            if (ArenaValueTag(id) == ARENA_BLOCK) { row.meta = plan.Block(row.meta) }
            if (ArenaValueTag(id) == ARENA_GROUP) { row.meta = plan.Group(row.meta) }
            row.defExpr = plan.Expr(row.defExpr)
            row.singleUser = plan.Expr(row.singleUser)
            let previous = row.extraUserStart
            row.extraUserStart = 0
            if (row.userLen > 1) {
                let start = dst.userPool.Reserve(row.userLen)
                dst.userPool[start] = row.userLen - 1
                row.extraUserStart = start + 1
                for (k in 0..(row.userLen - 1)) {
                    dst.userPool[start + 1 + k] = plan.Expr(userPool[previous + k])
                }
            }
            dst.tags[j] = tags[i]
            dst.vals[j] = row
            if (let Some(names) <- SparseGet(valueNames, id)) {
                dst.StoreNames(mapped, UInt32(names & 0xFFFF_FFFFu64), UInt32(names >> 32))
            }
            if (let Some(high) <- SparseGet(valueHigh, id)) {
                let table = dst.valueHigh ?? HashMap<ValId, UInt64>()
                table[mapped] = high
                dst.valueHigh = Some(table)
            }
            if (let Some(loc) <- SparseGet(valueLocs, id)) {
                let table = dst.valueLocs ?? HashMap<ValId, UInt64>()
                table[mapped] = loc
                dst.valueLocs = Some(table)
            }
            if (let Some(helper) <- SparseGet(defaults, id)) {
                let table = dst.defaults ?? HashMap<ValId, ValId>()
                table[mapped] = plan.Value(helper)
                dst.defaults = Some(table)
            }
            let span = ValueAnnotations(id)
            if (span.len != 0) { dst.SetValueAnnotations(mapped, PackAnnotations(dst, span)) }
        }
    }

    private func PackPayload(dst: ChirFuncArena, plan: ArenaCompaction, id: ExprId): UInt32 {
        let row = exprs[id]
        if (row.payloadIdx == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
        let payload = Payload(id)
        let header = payload.start - row.payloadIdx
        let start = dst.extraData.Reserve(header + payload.len)
        for (i in 0..(header + payload.len)) { dst.extraData[start + i] = extraData[row.payloadIdx + i] }
        let base = start + header
        if (let Some(index) <- PayloadSpanIndex(row.kind)) {
            let span = ArenaSpan.Unpack(WordAt(payload, index))
            dst.extraData[base + index] = PackIds(dst, span, { v => v }).Pack()
        }
        if (ArenaExprKind(row.kind) == ExprKind.LAMBDA) {
            let lambda = ArenaLambdaPayload(this, payload)
            dst.extraData[base + 5] = UInt64(plan.Value(lambda.defaultHost))
            dst.extraData[base + 6] = UInt64(plan.Expr(lambda.genericDecl))
        }
        return start
    }

    private func PackExpressions(dst: ChirFuncArena, plan: ArenaCompaction): Unit {
        dst.exprs.Reserve(plan.exprCount)
        dst.links.Reserve(plan.exprCount)
        for (id in 0..exprs.size) {
            if (IsDeleted(id)) { continue }
            let mapped = plan.Expr(id)
            var row = exprs[id]
            var link = links[id]
            link.parent = plan.Block(link.parent)
            link.prev = plan.Expr(link.prev)
            link.next = plan.Expr(link.next)
            dst.links[mapped] = link
            row.result = plan.Value(row.result)
            row.op0 = plan.Value(row.op0)
            row.op1 = plan.Value(row.op1)
            let count = OperandCount(id) - UInt32(row.inlineCount)
            let start = dst.opPool.Reserve(count)
            for (i in 0..count) { dst.opPool[start + i] = plan.Value(opPool[row.extraOpStart + i]) }
            row.extraOpStart = start
            row.payloadIdx = PackPayload(dst, plan, id)
            dst.exprs[mapped] = row
            if (let Some((low, high)) <- SparseGet(exprAttrs, id)) { dst.SetExprAttributes(mapped, low, high) }
            let span = ExprAnnotations(id)
            if (span.len != 0) { dst.SetExprAnnotations(mapped, PackAnnotations(dst, span)) }
            let children = OwnedGroups(id)
            if (children.len != 0) {
                let table = dst.ownedGroups ?? HashMap<ExprId, UInt64>()
                table[mapped] = PackIds(dst, children, plan.Group).Pack()
                dst.ownedGroups = Some(table)
            }
        }
    }

    func CompactRows(verify: Bool): Option<ArenaCompaction> {
        ArenaRequire(!provisional, "uncommitted provisional IDs in arena body")
        if (root == ARENA_INVALID_ID || secondaryUseIndexes.load() != 0 || !NeedsCompaction()) { return None }
        let plan = ArenaCompaction(this)
        let dst = ChirFuncArena(typeArena, functionId, locations)
        dst.root = plan.Group(root)
        PackGroups(dst, plan)
        PackValues(dst, plan)
        PackExpressions(dst, plan)
        if (verify) { ChirArenaVerifier.Verify(dst) }
        // Commit only after all remaps and validation succeeded. Location offsets
        // also occur in wire localLocations and remain in their original pool.
        let wasFrozen = frozen
        frozen = false
        Mutable()
        root = dst.root
        exprs = dst.exprs
        links = dst.links
        blocks = dst.blocks
        groups = dst.groups
        vals = dst.vals
        tags = dst.tags
        opPool = dst.opPool
        userPool = dst.userPool
        extraData = dst.extraData
        idPool = dst.idPool
        removedOperands = None
        valueHigh = dst.valueHigh
        exprAttrs = dst.exprAttrs
        valueNames = dst.valueNames
        valueLocs = dst.valueLocs
        defaults = dst.defaults
        catches = dst.catches
        ownedGroups = dst.ownedGroups
        annotations = dst.annotations
        annotationSpans = dst.annotationSpans
        exprAnnotationSpans = dst.exprAnnotationSpans
        verified = verify
        frozen = wasFrozen
        return plan
    }

    public func Freeze(): ChirBodyReader {
        Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
    }

    public func Freeze(verify!: Bool): ChirBodyReader {
        ArenaRequire(!provisional, "uncommitted provisional IDs in arena body")
        if (verify && !verified) {
            ChirArenaVerifier.Verify(this)
            verified = true
        }
        removedOperands = None
        frozen = true
        return this
    }

    public func Unfreeze(): Unit {
        frozen = false
        verified = false
    }

    private static func CloneMap<K, V>(src: Option<HashMap<K, V>>): Option<HashMap<K, V>> where K <: Hashable & Equatable<K> {
        let map = src ?? return None
        let copy = HashMap<K, V>()
        for ((k, v) in map) { copy[k] = v }
        return Some(copy)
    }

    public func Clone(newTypes: ChirTypeArena): ChirFuncArena {
        ArenaRequire(!provisional, "cannot clone arena body with uncommitted provisional IDs")
        let copy = ChirFuncArena(newTypes, functionId, locations.Clone(newTypes.strings))
        copy.root = root
        copy.frozen = false
        copy.verified = false
        copy.exprs = exprs.Clone()
        copy.links = links.Clone()
        copy.blocks = blocks.Clone()
        copy.vals = vals.Clone()
        copy.tags = tags.Clone()
        copy.bodyNames = if (bodyNames.isSome()) { Some(ArenaBodyNames(newTypes)) } else { None }
        copy.groups = groups.Clone()
        copy.opPool = opPool.Clone()
        copy.userPool = userPool.Clone()
        copy.extraData = extraData.Clone()
        copy.idPool = idPool.Clone()
        copy.valueHigh = CloneMap(valueHigh)
        copy.exprAttrs = CloneMap(exprAttrs)
        copy.valueNames = CloneMap(valueNames)
        copy.valueLocs = CloneMap(valueLocs)
        copy.defaults = CloneMap(defaults)
        copy.catches = CloneMap(catches)
        copy.ownedGroups = CloneMap(ownedGroups)
        copy.annotations = annotations.Clone()
        copy.annotationSpans = CloneMap(annotationSpans)
        copy.exprAnnotationSpans = CloneMap(exprAnnotationSpans)
        copy.mayHaveNestedExclave = mayHaveNestedExclave
        return copy
    }
}

public func ArenaOpcodeIsTerminator(kind: UInt8): Bool {
    (kind >= UInt8(ExprKindIndex(ExprKind.GOTO)) && kind <= UInt8(ExprKindIndex(ExprKind.TRY_RAW_ARRAY_ALLOCATE))) ||
        kind == UInt8(ExprKindIndex(ExprKind.EXCLAVE))
}

func ArenaOpcodeAllowsSuccessors(kind: UInt8, count: UInt32): Bool {
    return match (kind) {
        case 1 => count == 1
        case 3 => count >= 1
        case 8 => count <= 1
        case _ =>
            if (kind == 2 || (kind >= 5 && kind <= 22)) { count == 2 }
            else { count == 0 }
    }
}

private let arenaExprKinds: Array<ExprKind> = [
    ExprKind.INVALID, ExprKind.GOTO, ExprKind.BRANCH, ExprKind.MULTIBRANCH, ExprKind.EXIT,
    ExprKind.TRY_APPLY, ExprKind.TRY_INVOKE, ExprKind.TRY_INVOKESTATIC, ExprKind.RAISE_EXCEPTION, ExprKind.TRY_NEG,
    ExprKind.TRY_ADD, ExprKind.TRY_SUB, ExprKind.TRY_MUL, ExprKind.TRY_DIV, ExprKind.TRY_MOD,
    ExprKind.TRY_EXP, ExprKind.TRY_LSHIFT, ExprKind.TRY_RSHIFT, ExprKind.TRY_SPAWN, ExprKind.TRY_NUMERIC_CAST,
    ExprKind.TRY_INTRINSIC, ExprKind.TRY_ALLOCATE, ExprKind.TRY_RAW_ARRAY_ALLOCATE, ExprKind.NEG, ExprKind.NOT,
    ExprKind.BITNOT, ExprKind.ADD, ExprKind.SUB, ExprKind.MUL, ExprKind.DIV,
    ExprKind.MOD, ExprKind.EXP, ExprKind.LSHIFT, ExprKind.RSHIFT, ExprKind.BITAND,
    ExprKind.BITOR, ExprKind.BITXOR, ExprKind.LT, ExprKind.GT, ExprKind.LE,
    ExprKind.GE, ExprKind.EQUAL, ExprKind.NOTEQUAL, ExprKind.AND, ExprKind.OR,
    ExprKind.ALLOCATE, ExprKind.LOAD, ExprKind.STORE, ExprKind.GET_ELEMENT_REF, ExprKind.GET_ELEMENT_BY_NAME,
    ExprKind.STORE_ELEMENT_REF, ExprKind.STORE_ELEMENT_BY_NAME, ExprKind.FORIN_RANGE, ExprKind.FORIN_ITER, ExprKind.FORIN_CLOSED_RANGE,
    ExprKind.LAMBDA, ExprKind.CONSTANT, ExprKind.DEBUGEXPR, ExprKind.TUPLE, ExprKind.FIELD,
    ExprKind.FIELD_BY_NAME, ExprKind.APPLY, ExprKind.INVOKE, ExprKind.INVOKESTATIC, ExprKind.INSTANCEOF,
    ExprKind.CLASS_STATIC_CAST, ExprKind.NUMERIC_CAST, ExprKind.GET_EXCEPTION, ExprKind.RAW_ARRAY_ALLOCATE, ExprKind.RAW_ARRAY_LITERAL_INIT,
    ExprKind.RAW_ARRAY_INIT_BY_VALUE, ExprKind.VARRAY, ExprKind.VARRAY_BUILDER, ExprKind.INTRINSIC, ExprKind.SPAWN,
    ExprKind.GET_INSTANTIATE_VALUE, ExprKind.BOX, ExprKind.UNBOX_TO_VALUE, ExprKind.CAST_TO_GENERIC, ExprKind.CAST_TO_CONCRETE,
    ExprKind.UNBOX_TO_REF, ExprKind.GET_RTTI, ExprKind.GET_RTTI_STATIC, ExprKind.START_REGION, ExprKind.END_REGION,
    ExprKind.EXCLAVE, ExprKind.INLINE_ASM
]

public func ArenaExprKind(ordinal: UInt8): ExprKind {
    arenaExprKinds[ArenaIndex(UInt32(ordinal), UInt32(arenaExprKinds.size))]
}
