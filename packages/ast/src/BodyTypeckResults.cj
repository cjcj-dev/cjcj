package cjcj::ast

import std.collection.{ArrayList, HashMap}
import std.sync.{AtomicBool, AtomicInt64, Mutex}

private let parallelBodySemaActive = AtomicBool(false)
private let bodySemaPhase = Mutex()
private let activeBodyResults = ThreadLocal<BodyTypeckResults>()
private let nextBodyAllocation = AtomicInt64(1)
private let nextColdBodyField = AtomicInt64(63)

public class ForeignBodyWriteException <: Exception {
    public init() { super("parallel Sema write outside the active body") }
}

public class BodySemaCloneException <: Exception {
    public init() { super("AST cloning requires serial body checking") }
}

// The callback starts and joins every worker before returning or unwinding.
public func WithParallelBodySema(run: () -> Unit): Unit {
    synchronized(bodySemaPhase) {
        parallelBodySemaActive.store(true)
        try { run() } finally { parallelBodySemaActive.store(false) }
    }
}

func IsParallelBodySemaActive(): Bool {
    return parallelBodySemaActive.load()
}

func CurrentBodyResults(): Option<BodyTypeckResults> {
    if (!IsParallelBodySemaActive()) { return None }
    return activeBodyResults.get()
}

public func IsBodySemaWorker(): Bool { return CurrentBodyResults().isSome() }

func CurrentBodyAllocation(): Int64 {
    if (let Some(results) <- activeBodyResults.get()) { return results.allocation }
    return 0
}

private func RequireBodyCommitPhase(): Unit {
    if (IsParallelBodySemaActive()) {
        throw IllegalStateException("body commit requires joined workers")
    }
}

// A queue worker reuses these arrays across bodies. Clear the used range even
// when explicit walker IDs are reused.
public class BodyWalkerScratch {
    private var walkerEpoch: Array<UInt32> = []
    private var coldEditedMask: Array<UInt64> = []

    public init() {}

    func Prepare(count: Int64): Array<UInt32> {
        if (walkerEpoch.size < count) {
            walkerEpoch = Array<UInt32>(count, repeat: 0u32)
        } else {
            for (i in 0..count) { walkerEpoch[i] = 0u32 }
        }
        return walkerEpoch
    }

    func PrepareColdEdits(count: Int64): Array<UInt64> {
        if (coldEditedMask.size < count) {
            coldEditedMask = Array<UInt64>(count, repeat: 0)
        } else {
            for (i in 0..count) { coldEditedMask[i] = 0 }
        }
        return coldEditedMask
    }
}

let bodyDesugarExprBit = 1u64 << 0
let bodyTargetBit = 1u64 << 1
let bodySymbolBit = 1u64 << 2
let bodyResolvedFunctionBit = 1u64 << 3
let bodyCallKindBit = 1u64 << 4
let bodyInstantiationTypesBit = 1u64 << 5
let bodyMapExprBit = 1u64 << 6
let bodyResolvedModeBit = 1u64 << 7
let bodyClearInstantiationTypesBit = 1u64 << 8
private let bodyTyBit = 1u64 << 9
let bodyAttrsBit = 1u64 << 10
private let bodyColdBit = 1u64 << 63
private let bodyRowBits = (1u64 << 11) - 1u64

class BodyTypedEdits {
    let desugarExpr = HashMap<Int32, Option<Expr>>(0)
    // Reference, MemberAccess and QualifiedType have disjoint owner kinds.
    let target = HashMap<Int32, Option<Decl>>(0)
    let symbol = HashMap<Int32, Option<Symbol>>(0)
    let resolvedFunction = HashMap<Int32, Option<FuncDecl>>(0)
    let callKind = HashMap<Int32, CallKind>(0)
    let instantiationTypes = HashMap<Int32, Option<ArrayList<Ty>>>(0)
    let mapExpr = HashMap<Int32, Option<Expr>>(0)
    let resolvedMode = HashMap<Int32, ASTMode>(0)

    func RemoveAt(offset: Int32, mask: UInt64): Unit {
        if ((mask & bodyDesugarExprBit) != 0) { desugarExpr.remove(offset) }
        if ((mask & bodyTargetBit) != 0) { target.remove(offset) }
        if ((mask & bodySymbolBit) != 0) { symbol.remove(offset) }
        if ((mask & bodyResolvedFunctionBit) != 0) { resolvedFunction.remove(offset) }
        if ((mask & bodyCallKindBit) != 0) { callKind.remove(offset) }
        if ((mask & bodyInstantiationTypesBit) != 0) { instantiationTypes.remove(offset) }
        if ((mask & bodyMapExprBit) != 0) { mapExpr.remove(offset) }
        if ((mask & bodyResolvedModeBit) != 0) { resolvedMode.remove(offset) }
    }
}

struct BodyReceiverEdit<R, T> {
    let offset: Int64
    let receiver: R
    let value: T

    init(offset: Int64, receiver: R, value: T) {
        this.offset = offset
        this.receiver = receiver
        this.value = value
    }
}

public class BodyTypeckResults {
    private let baseId: Int64
    private let count: Int64
    private let owner: UInt32
    private let slot: Int32
    private let ownerSlotByNodeId: Array<Int32>
    let allocation = nextBodyAllocation.fetchAdd(1)
    private let changedNodes: Array<Option<Node>>
    let tys: Array<Option<Ty>>
    let attrs: Array<ASTAttributeBits>
    let editedMask: Array<UInt64>
    private let walkerEpoch: Array<UInt32>
    var hasAnyColdEdit = false
    private var legacyTyped: Option<BodyTypedEdits> = None
    prop typed: BodyTypedEdits {
        get() {
            if (let Some(value) <- legacyTyped) { return value }
            let value = BodyTypedEdits()
            legacyTyped = Some(value)
            return value
        }
    }
    let edits = HashMap<UInt64, BodyEdit>(0)
    let symbolTargets = HashMap<SymbolId, BodyReceiverEdit<Symbol, Option<Decl>>>(0)
    let handlerResults = HashMap<Int64, BodyReceiverEdit<Handler, Option<Ty>>>(0)
    private var rowCount = 0
    private var sealed = false

    public init(root: Node, baseId: Int64, count: Int64, slot: Int32, ownerSlotByNodeId: Array<Int32>,
        walkerScratch!: BodyWalkerScratch = BodyWalkerScratch(), persistent!: Bool = false) {
        if (baseId < 0 || count < 0 || count > Int64(Int32.Max) || baseId > ownerSlotByNodeId.size - count) {
            throw IllegalArgumentException("invalid body node ID bounds")
        }
        this.baseId = baseId
        this.count = count
        owner = UInt32(root.astIdentity >> 32)
        this.slot = slot
        this.ownerSlotByNodeId = ownerSlotByNodeId
        let stagedCount = if (persistent) { 0 } else { count }
        changedNodes = Array<Option<Node>>(stagedCount, repeat: None)
        tys = Array<Option<Ty>>(stagedCount, repeat: None)
        attrs = Array<ASTAttributeBits>(stagedCount, repeat: ASTAttributeBits())
        editedMask = if (persistent) { walkerScratch.PrepareColdEdits(count) } else { Array<UInt64>(count, repeat: 0) }
        walkerEpoch = walkerScratch.Prepare(count)
    }

    public func Run<T>(check: () -> T): T {
        if (!IsParallelBodySemaActive() || sealed) {
            throw IllegalStateException("body checking requires active scratch")
        }
        let previous = activeBodyResults.get()
        activeBodyResults.set(Some(this))
        try { return check() } finally { activeBodyResults.set(previous) }
    }

    func Offset(node: Node): Int64 {
        let identity = node.astIdentity
        if (identity == 0 || UInt32(identity >> 32) != owner) { return -1 }
        let id = ASTNodeIdOwner.LocalIndex(identity)
        let offset = id - baseId
        if (offset < 0 || offset >= count || ownerSlotByNodeId[id] != slot) { return -1 }
        return offset
    }

    func IsFresh(node: Node): Bool {
        return node.astIdentity == 0 && node.bodyAllocation == allocation
    }

    public func Owns(node: Node): Bool {
        return IsFresh(node) || Offset(node) >= 0
    }

    func WriteOffset(node: Node): Int64 {
        if (IsFresh(node)) { return -1 }
        let offset = Offset(node)
        if (offset < 0) { throw ForeignBodyWriteException() }
        return offset
    }

    func MarkEdited(node: Node, offset: Int64, bit: UInt64): Unit {
        let mask = editedMask[offset]
        if ((mask & bodyRowBits) == 0) {
            changedNodes[offset] = Some(node)
            rowCount++
        }
        editedMask[offset] = mask | bit
    }

    func SetTyAt(node: Node, offset: Int64, ty: Option<Ty>): Unit {
        MarkEdited(node, offset, bodyTyBit)
        tys[offset] = ty
    }

    func SetAttrsAt(node: Node, offset: Int64, bits: ASTAttributeBits): Unit {
        MarkEdited(node, offset, bodyAttrsBit)
        attrs[offset] = bits
    }

    func MarkVisited(offset: Int64, epoch: UInt32): Bool {
        if (walkerEpoch[offset] == epoch) { return false }
        walkerEpoch[offset] = epoch
        return true
    }

    // The delta borrows no dense scratch or package ownership data.
    public func Seal(): BodyTypeckDelta {
        if (sealed || IsBodySemaWorker()) { throw IllegalStateException("body scratch must finish before sealing") }
        sealed = true
        let rows = ArrayList<BodyNodeEdit>(rowCount)
        for (offset in 0..changedNodes.size) {
            let mask = editedMask[offset]
            if ((mask & bodyRowBits) != 0) {
                rows.add(BodyNodeEdit(Int32(offset), changedNodes[offset].getOrThrow(), mask, tys[offset], attrs[offset]))
            }
        }
        return BodyTypeckDelta(rows, legacyTyped, edits, symbolTargets, handlerResults)
    }

    public func SealColdEdits(): Option<BodyTypeckDelta> {
        if (edits.isEmpty() && symbolTargets.isEmpty() && handlerResults.isEmpty()) { return None }
        return Some(Seal())
    }

    public func ApplyToAST(): Unit {
        RequireBodyCommitPhase()
        Seal().ApplyToAST()
    }

    // Reset a speculative subtree to the facts at the package barrier.
    public func ClearRange(beginId: Int64, endId: Int64): Unit {
        let begin = beginId - baseId
        let end = endId - baseId
        if (sealed || begin < 0 || end < begin || end > count) {
            throw IllegalArgumentException("invalid body reset range")
        }
        for (i in begin..end) {
            let mask = editedMask[i]
            if ((mask & bodyRowBits) != 0) {
                if (let Some(values) <- legacyTyped) { values.RemoveAt(Int32(i), mask) }
                rowCount--
                changedNodes[i] = None
                tys[i] = None
            }
            editedMask[i] = 0
            walkerEpoch[i] = 0u32
        }
        RemoveBodyEdits(edits, begin, end, { key, _ => Int64(key >> 32) })
        RemoveBodyEdits(symbolTargets, begin, end, { _, edit => edit.offset })
        RemoveBodyEdits(handlerResults, begin, end, { _, edit => edit.offset })
    }
}

private func RemoveBodyEdits<K, V>(edits: HashMap<K, V>, begin: Int64, end: Int64,
    offsetOf: (K, V) -> Int64): Unit where K <: Hashable & Equatable<K> {
    let removed = ArrayList<K>(0)
    for ((key, value) in edits) {
        let offset = offsetOf(key, value)
        if (offset >= begin && offset < end) { removed.add(key) }
    }
    for (key in removed) { edits.remove(key) }
}

struct BodyNodeEdit {
    let offset: Int32
    let node: Node
    let mask: UInt64
    let ty: Option<Ty>
    let attrs: ASTAttributeBits

    init(offset: Int32, node: Node, mask: UInt64, ty: Option<Ty>, attrs: ASTAttributeBits) {
        this.offset = offset
        this.node = node
        this.mask = mask
        this.ty = ty
        this.attrs = attrs
    }

    func Has(bit: UInt64): Bool { return (mask & bit) != 0 }
}

public class BodyTypeckDelta {
    private let rows: ArrayList<BodyNodeEdit>
    private let typed: Option<BodyTypedEdits>
    private let edits: HashMap<UInt64, BodyEdit>
    private let symbolTargets: HashMap<SymbolId, BodyReceiverEdit<Symbol, Option<Decl>>>
    private let handlerResults: HashMap<Int64, BodyReceiverEdit<Handler, Option<Ty>>>
    private var applied = false

    init(rows: ArrayList<BodyNodeEdit>, typed: Option<BodyTypedEdits>, edits: HashMap<UInt64, BodyEdit>,
        symbolTargets: HashMap<SymbolId, BodyReceiverEdit<Symbol, Option<Decl>>>,
        handlerResults: HashMap<Int64, BodyReceiverEdit<Handler, Option<Ty>>>) {
        this.rows = rows
        this.typed = typed
        this.edits = edits
        this.symbolTargets = symbolTargets
        this.handlerResults = handlerResults
    }

    public func ApplyToAST(): Unit {
        RequireBodyCommitPhase()
        if (applied) { throw IllegalStateException("body delta already applied") }
        applied = true
        for (row in rows) {
            let typed = this.typed
            row.node.ApplyBodyFacts(row.ty, row.Has(bodyAttrsBit), row.attrs)
            if (let Some(fields) <- typed) { row.node.ApplyBodyFields(row, fields) }
            if (row.Has(bodyDesugarExprBit | bodyMapExprBit)) {
                (row.node as Expr).getOrThrow().ApplyExprBodyFields(row, typed.getOrThrow())
            }
            if (row.Has(bodyResolvedFunctionBit | bodyCallKindBit)) {
                (row.node as CallExpr).getOrThrow().ApplyCallBodyFields(row, typed.getOrThrow())
            }
            if (row.Has(bodyInstantiationTypesBit)) {
                (row.node as NameReferenceExpr).getOrThrow().ApplyInstantiationTypes(row, typed.getOrThrow())
            }
            if (row.Has(bodyTargetBit)) {
                let target = typed.getOrThrow().target[row.offset]
                match (row.node) {
                    case member: MemberAccess => member.target = target
                    case qualified: QualifiedType => qualified.target = target
                    case _ => Reference.AttachedTo(row.node).getOrThrow().target = target
                }
            }
        }
        for ((_, edit) in edits) { edit.Apply() }
        for ((_, edit) in symbolTargets) { edit.receiver.target = edit.value }
        for ((_, edit) in handlerResults) { edit.receiver.commandResultTy = edit.value }
    }
}

// Typed maps store facts directly. A descriptor selects the map without storing
// an erased edit object or setter closure for each write.
type SemaFieldAccess<T> = ((PackageSemaTable, Node) -> Option<T>, (PackageSemaTable, Node, T) -> Unit)

class BodyTypedField<T> {
    private let bit: UInt64
    private let map: (BodyTypedEdits) -> HashMap<Int32, T>
    private let same: Option<(T, T) -> Bool>

    private let sema: Option<SemaFieldAccess<T>>

    init(bit: UInt64, map: (BodyTypedEdits) -> HashMap<Int32, T>, same!: Option<(T, T) -> Bool> = None,
        sema!: Option<SemaFieldAccess<T>> = None) {
        this.sema = sema
        this.bit = bit
        this.map = map
        this.same = same
    }

    func Read(node: Node, stored: T): T {
        if ((let Some((read, _)) <- sema) && (let Some(table) <- node.semaStorage)) {
            return if (table.CanRead(node)) { read(table, node) ?? stored } else { stored }
        }
        if (node.astIdentity == 0) { return stored }
        let results = CurrentBodyResults() ?? return stored
        return Find(results, node) ?? stored
    }

    func Find(results: BodyTypeckResults, node: Node): Option<T> {
        let offset = results.Offset(node)
        if (offset < 0 || (results.editedMask[offset] & bit) == 0) { return None }
        return map(results.typed).get(Int32(offset))
    }

    func Write(node: Node, stored: T, value: T): Bool {
        if ((let Some((_, write)) <- sema) && (let Some(table) <- node.semaStorage)) {
            write(table, node, value)
            return true
        }
        let results = CurrentBodyResults() ?? return false
        let offset = results.WriteOffset(node)
        if (offset < 0) { return false }
        SetChangedAt(results, node, offset, stored, value)
        return true
    }

    func SetChangedAt(results: BodyTypeckResults, node: Node, offset: Int64, stored: T, value: T): Unit {
        if ((results.editedMask[offset] & bit) == 0 && (let Some(equal) <- same) && equal(stored, value)) { return }
        SetAt(results, node, offset, value)
    }

    func SetAt(results: BodyTypeckResults, node: Node, offset: Int64, value: T): Unit {
        results.MarkEdited(node, offset, bit)
        map(results.typed)[Int32(offset)] = value
    }
}

let bodyTargetField = BodyTypedField<Option<Decl>>(bodyTargetBit, { edits => edits.target },
    same: SameBodyReference<Decl>,
    sema: ({ table, node => table.FindTarget(node) }, { table, node, value => table.SetTarget(node, value) }))

func SameBodyReference<T>(first: Option<T>, second: Option<T>): Bool where T <: Object {
    if (let Some(left) <- first) {
        if (let Some(right) <- second) { return refEq(left, right) }
        return false
    }
    return second.isNone()
}

func SemaFlagAccess(flag: SemaFlag): SemaFieldAccess<Bool> {
    return ({ table, node => table.FindFlag(node, flag) }, { table, node, enabled => table.SetFlag(node, flag, enabled) })
}

abstract class BodyEdit {
    public func Apply(): Unit
}

private class TypedBodyEdit<R, T> <: BodyEdit {
    private let receiver: R
    private let store: (R, T, Bool) -> Unit
    var value: T
    var cleared = false

    init(receiver: R, store: (R, T, Bool) -> Unit, value: T) {
        this.receiver = receiver
        this.store = store
        this.value = value
    }

    public override func Apply(): Unit {
        store(receiver, value, cleared)
    }
}

// Hot descriptors have dedicated mask bits. All remaining descriptors share
// bit 63 and retain unique sparse keys.
class BodyField<R, T> {
    private let index: UInt64
    private let bit: UInt64
    private let store: (R, T, Bool) -> Unit

    private let sema: Option<SemaFieldAccess<T>>

    init(store: (R, T) -> Unit, index!: Int64 = -1, sema!: Option<SemaFieldAccess<T>> = None) {
        this({ receiver, value, _ => store(receiver, value) }, index: index, sema: sema)
    }

    init(store: (R, T, Bool) -> Unit, index!: Int64 = -1, sema!: Option<SemaFieldAccess<T>> = None) {
        this.sema = sema
        this.index = UInt64(if (index >= 0) { index } else { nextColdBodyField.fetchAdd(1) })
        bit = if (this.index < 63) { 1u64 << this.index } else { bodyColdBit }
        this.store = store
    }

    private func Key(offset: Int64): UInt64 { return (UInt64(offset) << 32) | index }

    func Read(node: Node, stored: T): T {
        if ((let Some((read, _)) <- sema) && (let Some(table) <- node.semaStorage)) {
            return if (table.CanRead(node)) { read(table, node) ?? stored } else { stored }
        }
        if (node.astIdentity == 0) { return stored }
        if ((let Some(table) <- node.semaStorage) && !table.MayHaveColdEdit(node)) { return stored }
        let results = CurrentBodyResults() ?? return stored
        return Find(results, node) ?? stored
    }

    func Find(results: BodyTypeckResults, node: Node): Option<T> {
        if (bit == bodyColdBit && !results.hasAnyColdEdit) { return None }
        let offset = results.Offset(node)
        if (offset < 0 || (results.editedMask[offset] & bit) == 0) { return None }
        if (let Some(edit) <- results.edits.get(Key(offset))) {
            return Some((edit as TypedBodyEdit<R, T>).getOrThrow().value)
        }
        return None
    }

    private func Put(results: BodyTypeckResults, node: Node, offset: Int64, receiver: R, value: T): TypedBodyEdit<R, T> {
        let key = Key(offset)
        let edit = TypedBodyEdit<R, T>(receiver, store, value)
        results.edits[key] = edit
        results.editedMask[offset] |= bit
        if (let Some(table) <- node.semaStorage) { table.MarkColdEdit(node) }
        if (bit == bodyColdBit) { results.hasAnyColdEdit = true }
        return edit
    }

    func Write(receiver: R, node: Node, value: T): Bool {
        if ((let Some((_, write)) <- sema) && (let Some(table) <- node.semaStorage)) {
            write(table, node, value)
            return true
        }
        let results = CurrentBodyResults() ?? return false
        return Write(results, receiver, node, value)
    }

    func Write(results: BodyTypeckResults, receiver: R, node: Node, value: T): Bool {
        let offset = results.WriteOffset(node)
        if (offset < 0) { return false }
        if (let Some(edit) <- results.edits.get(Key(offset))) {
            let typed = (edit as TypedBodyEdit<R, T>).getOrThrow()
            typed.value = value
        } else {
            Put(results, node, offset, receiver, value)
        }
        return true
    }

    // Evaluate the snapshot only on the first edit, so a lazy backing slot is
    // read under its publication lock and an existing private view needs no lock.
    func Edit(results: BodyTypeckResults, receiver: R, node: Node, snapshot: () -> T, ensure: (T) -> T): Option<T> {
        let offset = results.WriteOffset(node)
        if (offset < 0) { return None }
        if (let Some(edit) <- results.edits.get(Key(offset))) {
            let typed = (edit as TypedBodyEdit<R, T>).getOrThrow()
            typed.value = ensure(typed.value)
            return Some(typed.value)
        }
        let value = snapshot()
        Put(results, node, offset, receiver, value)
        return Some(value)
    }

    func Clear(results: BodyTypeckResults, receiver: R, node: Node, empty: T, clear: (T) -> Unit): Bool {
        let offset = results.WriteOffset(node)
        if (offset < 0) { return false }
        let edit = if (let Some(existing) <- results.edits.get(Key(offset))) {
            let typed = (existing as TypedBodyEdit<R, T>).getOrThrow()
            clear(typed.value)
            typed.value = empty
            typed
        } else {
            Put(results, node, offset, receiver, empty)
        }
        edit.cleared = true
        return true
    }
}

func CopyBodyList<T>(list: Option<ArrayList<T>>): Option<ArrayList<T>> {
    return Some(if (let Some(value) <- list) { ArrayList<T>(value.toArray()) } else { ArrayList<T>(0) })
}

func EnsureBodyList<T>(list: Option<ArrayList<T>>): Option<ArrayList<T>> {
    return if (list.isSome()) { list } else { Some(ArrayList<T>(0)) }
}

func ClearBodyList<T>(list: Option<ArrayList<T>>): Unit {
    if (let Some(value) <- list) { value.clear() }
}

func WriteBackBodyList<T>(backing: ArrayList<T>, value: ArrayList<T>): Unit {
    backing.clear()
    backing.add(all: value)
}

func ApplyBodyList<T>(backing: Option<ArrayList<T>>, value: Option<ArrayList<T>>,
    cleared: Bool): Option<ArrayList<T>> {
    if (cleared) {
        ClearBodyList(backing)
    } else if ((let Some(list) <- backing) && (let Some(updated) <- value)) {
        WriteBackBodyList(list, updated)
        return backing
    }
    return value
}

// Construction of synthetic syntax is allowed only in the task that owns it.
public func RequirePrivateBodySyntax(node: Node): Unit {
    if ((let Some(results) <- CurrentBodyResults()) && !results.IsFresh(node)) {
        throw ForeignBodyWriteException()
    }
}
