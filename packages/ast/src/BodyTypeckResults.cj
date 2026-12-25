package cjcj::ast

import std.collection.{ArrayList, HashMap}
import std.sync.{AtomicBool, AtomicInt64, Mutex}

private let parallelBodySemaActive = AtomicBool(false)
private let parallelBodyColdEdits = AtomicBool(false)
private let bodySemaPhase = Mutex()
private let activeBodyResults = ThreadLocal<BodyTypeckResults>()
private let nextBodyAllocation = AtomicInt64(1)
private let nextBodyField = AtomicInt64(0)

public class ForeignBodyWriteException <: Exception {
    public init() { super("parallel Sema write outside the active body") }
}

public class BodySemaCloneException <: Exception {
    public init() { super("AST cloning requires serial body checking") }
}

// The callback starts and joins every worker before returning or unwinding.
public func WithParallelBodySema(run: () -> Unit): Unit {
    synchronized(bodySemaPhase) {
        parallelBodyColdEdits.store(false)
        parallelBodySemaActive.store(true)
        try { run() } finally {
            parallelBodySemaActive.store(false)
            parallelBodyColdEdits.store(false)
        }
    }
}

@Frozen
func MayHaveActiveBodyColdEdit(node: Node): Bool {
    if (!parallelBodyColdEdits.load() || node.astIdentity == 0) { return false }
    if (let Some(table) <- node.semaStorage) { return table.MayHaveColdEdit(node) }
    return true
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
    private var coldEditedMask: Array<UInt32> = []

    public init() {}

    func Prepare(count: Int64): Array<UInt32> {
        if (walkerEpoch.size < count) {
            walkerEpoch = Array<UInt32>(count, repeat: 0u32)
        } else {
            for (i in 0..count) { walkerEpoch[i] = 0u32 }
        }
        return walkerEpoch
    }

    func PrepareColdEdits(count: Int64): Array<UInt32> {
        if (coldEditedMask.size < count) {
            coldEditedMask = Array<UInt32>(count, repeat: 0)
        } else {
            for (i in 0..count) { coldEditedMask[i] = 0 }
        }
        return coldEditedMask
    }
}

type SymbolEdits = HashMap<SymbolId, (Symbol, Option<Decl>)>
type HandlerEdits = HashMap<Int64, (Handler, Option<Ty>)>

public class BodyTypeckResults {
    private let baseId: Int64
    private let count: Int64
    private let owner: UInt32
    private let slot: Int32
    private let ownerSlotByNodeId: Array<Int32>
    let allocation = nextBodyAllocation.fetchAdd(1)
    let editedMask: Array<UInt32>
    private let walkerEpoch: Array<UInt32>
    let edits = HashMap<UInt64, BodyEdit>(0)
    var symbolTargets: Option<SymbolEdits> = None
    var handlerResults: Option<HandlerEdits> = None
    private var sealed = false

    public init(root: Node, baseId: Int64, count: Int64, slot: Int32, ownerSlotByNodeId: Array<Int32>,
        walkerScratch!: BodyWalkerScratch = BodyWalkerScratch()) {
        if (baseId < 0 || count < 0 || count > Int64(Int32.Max) || baseId > ownerSlotByNodeId.size - count) {
            throw IllegalArgumentException("invalid body node ID bounds")
        }
        this.baseId = baseId
        this.count = count
        owner = UInt32(root.astIdentity >> 32)
        this.slot = slot
        this.ownerSlotByNodeId = ownerSlotByNodeId
        editedMask = walkerScratch.PrepareColdEdits(count)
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

    func MarkVisited(offset: Int64, epoch: UInt32): Bool {
        if (walkerEpoch[offset] == epoch) { return false }
        walkerEpoch[offset] = epoch
        return true
    }

    // The delta borrows no dense scratch or package ownership data.
    public func Seal(): BodyTypeckDelta {
        if (sealed || IsBodySemaWorker()) { throw IllegalStateException("body scratch must finish before sealing") }
        sealed = true
        return BodyTypeckDelta(edits, symbolTargets, handlerResults)
    }

    public func SealColdEdits(): Option<BodyTypeckDelta> {
        if (edits.isEmpty() && symbolTargets.isNone() && handlerResults.isNone()) { return None }
        return Some(Seal())
    }

    public func ApplyToAST(): Unit {
        RequireBodyCommitPhase()
        Seal().ApplyToAST()
    }
}

public class BodyTypeckDelta {
    private let edits: HashMap<UInt64, BodyEdit>
    private let symbolTargets: Option<SymbolEdits>
    private let handlerResults: Option<HandlerEdits>
    private var applied = false

    init(edits: HashMap<UInt64, BodyEdit>,
        symbolTargets: Option<SymbolEdits>,
        handlerResults: Option<HandlerEdits>) {
        this.edits = edits
        this.symbolTargets = symbolTargets
        this.handlerResults = handlerResults
    }

    public func ApplyToAST(): Unit {
        RequireBodyCommitPhase()
        if (applied) { throw IllegalStateException("body delta already applied") }
        applied = true
        for ((_, edit) in edits) { edit.Apply() }
        if (let Some(targets) <- symbolTargets) {
            for ((_, (symbol, target)) in targets) { symbol.target = target }
        }
        if (let Some(results) <- handlerResults) {
            for ((_, (handler, ty)) in results) { handler.commandResultTy = ty }
        }
    }
}

func SameBodyReference<T>(first: Option<T>, second: Option<T>): Bool where T <: Object {
    if (let Some(left) <- first) {
        if (let Some(right) <- second) { return refEq(left, right) }
        return false
    }
    return second.isNone()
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

// Static descriptors only cover syntax edits that can survive a worker check.
// The mask is a fast negative lookup. Additional fields can share its last
// bit because the sparse key always contains the full descriptor index.
class BodyField<R, T> {
    private let index: UInt64
    private let bit: UInt32
    private let store: (R, T, Bool) -> Unit

    init(store: (R, T) -> Unit) {
        this({ receiver, value, _ => store(receiver, value) })
    }

    init(store: (R, T, Bool) -> Unit) {
        index = UInt64(nextBodyField.fetchAdd(1))
        bit = 1u32 << min(index, 31u64)
        this.store = store
    }

    private func Key(offset: Int64): UInt64 { return (UInt64(offset) << 32) | index }

    @Frozen
    func Read(node: Node, stored: T): T {
        if (!MayHaveActiveBodyColdEdit(node)) { return stored }
        return ReadSlow(node, stored)
    }

    private func ReadSlow(node: Node, stored: T): T {
        let results = activeBodyResults.get() ?? return stored
        return Find(results, node) ?? stored
    }

    func Find(results: BodyTypeckResults, node: Node): Option<T> {
        let offset = results.Offset(node)
        if (offset < 0) { return None }
        let edit = Existing(results, offset) ?? return None
        return Some(edit.value)
    }

    private func Existing(results: BodyTypeckResults, offset: Int64): Option<TypedBodyEdit<R, T>> {
        if ((results.editedMask[offset] & bit) == 0) { return None }
        let edit = results.edits.get(Key(offset)) ?? return None
        return (edit as TypedBodyEdit<R, T>).getOrThrow()
    }

    private func Put(results: BodyTypeckResults, node: Node, offset: Int64, receiver: R, value: T): TypedBodyEdit<R, T> {
        let key = Key(offset)
        let edit = TypedBodyEdit<R, T>(receiver, store, value)
        results.edits[key] = edit
        results.editedMask[offset] |= bit
        if (!parallelBodyColdEdits.load()) { parallelBodyColdEdits.store(true) }
        if (let Some(table) <- node.semaStorage) { table.MarkColdEdit(node) }
        return edit
    }

    func Write(receiver: R, node: Node, value: T, matchesStored!: Bool = false): Bool {
        let results = CurrentBodyResults() ?? return false
        let offset = results.WriteOffset(node)
        if (offset < 0) { return false }
        if (let Some(typed) <- Existing(results, offset)) {
            typed.value = value
        } else if (!matchesStored) {
            Put(results, node, offset, receiver, value)
        }
        return true
    }

    // Evaluate the snapshot only on the first edit, so a lazy backing slot is
    // read under its publication lock and an existing private view needs no lock.
    func Edit(results: BodyTypeckResults, receiver: R, node: Node, snapshot: () -> T, ensure: (T) -> T): Option<T> {
        let offset = results.WriteOffset(node)
        if (offset < 0) { return None }
        if (let Some(typed) <- Existing(results, offset)) {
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
        let edit = if (let Some(typed) <- Existing(results, offset)) {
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
