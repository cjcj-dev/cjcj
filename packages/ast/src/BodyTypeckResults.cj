package cjcj::ast

import std.collection.{ArrayList, HashMap}
import std.sort.sort
import std.sync.{AtomicBool, AtomicInt64, Mutex}

private let parallelBodySemaActive = AtomicBool(false)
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

// The coordinator publishes the frozen package before installing worker results.
public func WithParallelBodySema(run: () -> Unit): Unit {
    synchronized(bodySemaPhase) {
        parallelBodySemaActive.store(true)
        try { run() } finally { parallelBodySemaActive.store(false) }
    }
}

func CurrentBodyResults(): Option<BodyTypeckResults> {
    if (!parallelBodySemaActive.load()) { return None }
    return activeBodyResults.get()
}

func CurrentBodyAllocation(): Int64 {
    if (let Some(results) <- CurrentBodyResults()) { return results.allocation }
    return 0
}

public class BodyTypeckResults {
    private let baseId: Int64
    private let owner: UInt32
    private let slot: Int32
    private let ownerSlotByNodeId: Array<Int32>
    let allocation = nextBodyAllocation.fetchAdd(1)
    private let changedNodes: Array<Option<Node>>
    let tys: Array<Option<Ty>>
    let attrPresent: Array<Bool>
    let attrs: Array<ASTAttributeBits>
    private let walkerEpoch: Array<UInt32>
    let edits = HashMap<UInt64, BodyEdit>(0)

    public init(root: Node, baseId: Int64, count: Int64, slot: Int32, ownerSlotByNodeId: Array<Int32>) {
        if (baseId < 0 || count < 0 || baseId > ownerSlotByNodeId.size - count) {
            throw IllegalArgumentException("invalid body node ID bounds")
        }
        this.baseId = baseId
        owner = UInt32(root.astIdentity >> 32)
        this.slot = slot
        this.ownerSlotByNodeId = ownerSlotByNodeId
        changedNodes = Array<Option<Node>>(count, repeat: None)
        tys = Array<Option<Ty>>(count, repeat: None)
        attrPresent = Array<Bool>(count, repeat: false)
        attrs = Array<ASTAttributeBits>(count, repeat: ASTAttributeBits())
        walkerEpoch = Array<UInt32>(count, repeat: 0u32)
    }

    public func Run<T>(check: () -> T): T {
        if (!parallelBodySemaActive.load()) { throw IllegalStateException("body checking requires the worker phase") }
        let previous = activeBodyResults.get()
        activeBodyResults.set(Some(this))
        try { return check() } finally { activeBodyResults.set(previous) }
    }

    func Offset(node: Node): Int64 {
        let identity = node.astIdentity
        if (identity == 0 || UInt32(identity >> 32) != owner) { return -1 }
        let id = ASTNodeIdOwner.LocalIndex(identity)
        let offset = id - baseId
        if (offset < 0 || offset >= changedNodes.size || ownerSlotByNodeId[id] != slot) { return -1 }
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

    func SetTyAt(node: Node, offset: Int64, ty: Option<Ty>): Unit {
        changedNodes[offset] = Some(node)
        tys[offset] = ty
    }

    func SetAttrsAt(node: Node, offset: Int64, bits: ASTAttributeBits): Unit {
        changedNodes[offset] = Some(node)
        attrPresent[offset] = true
        attrs[offset] = bits
    }

    func MarkVisited(offset: Int64, epoch: UInt32): Bool {
        if (walkerEpoch[offset] == epoch) { return false }
        walkerEpoch[offset] = epoch
        return true
    }

    public func ApplyToAST(): Unit {
        if (CurrentBodyResults().isSome()) { throw IllegalStateException("body commit requires the coordinator") }
        for (i in 0..changedNodes.size) {
            if (let Some(node) <- changedNodes[i]) {
                node.ApplyBodyFacts(tys[i], attrPresent[i], attrs[i])
            }
        }
        let keys = ArrayList<UInt64>(edits.size)
        for ((key, _) in edits) { keys.add(key) }
        sort(keys)
        for (key in keys) { edits[key].Apply() }
    }

    // Reset a speculative subtree to the facts at the package barrier.
    // Abandoning a whole body only drops the results reference.
    public func ClearRange(beginId: Int64, endId: Int64): Unit {
        let begin = beginId - baseId
        let end = endId - baseId
        if (begin < 0 || end < begin || end > changedNodes.size) {
            throw IllegalArgumentException("invalid body reset range")
        }
        for (i in begin..end) {
            changedNodes[i] = None
            tys[i] = None
            attrPresent[i] = false
            walkerEpoch[i] = 0u32
        }
        let removed = ArrayList<UInt64>(0)
        for ((key, _) in edits) {
            let offset = Int64(key >> 32)
            if (offset >= begin && offset < end) { removed.add(key) }
        }
        for (key in removed) { edits.remove(key) }
    }
}

abstract class BodyEdit {
    public func Apply(): Unit
}

private class TypedBodyEdit<R, T> <: BodyEdit {
    private let receiver: R
    private let store: (R, T) -> Unit
    var value: T

    init(receiver: R, store: (R, T) -> Unit, value: T) {
        this.receiver = receiver
        this.store = store
        this.value = value
    }

    public override func Apply(): Unit { store(receiver, value) }
}

// A field descriptor shares its backing-field setter across all edited nodes.
// Only the first write to a field in this body allocates a sparse entry.
class BodyField<R, T> {
    private let index = UInt64(nextBodyField.fetchAdd(1))
    private let store: (R, T) -> Unit

    init(store: (R, T) -> Unit) { this.store = store }

    private func Key(offset: Int64): UInt64 { return (UInt64(offset) << 32) | index }

    func Read(node: Node, stored: T): T {
        if (let Some(results) <- CurrentBodyResults()) {
            let offset = results.Offset(node)
            if ((offset >= 0) && (let Some(edit) <- results.edits.get(Key(offset)))) {
                return (edit as TypedBodyEdit<R, T>).getOrThrow().value
            }
        }
        return stored
    }

    func Write(receiver: R, node: Node, value: T): Bool {
        let results = CurrentBodyResults() ?? return false
        let offset = results.WriteOffset(node)
        if (offset < 0) { return false }
        let key = Key(offset)
        if (let Some(edit) <- results.edits.get(key)) {
            let typed = (edit as TypedBodyEdit<R, T>).getOrThrow()
            typed.value = value
        } else {
            results.edits[key] = TypedBodyEdit<R, T>(receiver, store, value)
        }
        return true
    }

    // Mutable payloads must be copied even if they have a populated parsed
    // value. Return None when the ordinary accessor may use backing storage.
    func Edit(receiver: R, node: Node, stored: T, copy: (T) -> T, ensure: (T) -> T): Option<T> {
        let results = CurrentBodyResults() ?? return None
        let offset = results.WriteOffset(node)
        if (offset < 0) { return None }
        let key = Key(offset)
        if (let Some(edit) <- results.edits.get(key)) {
            let typed = (edit as TypedBodyEdit<R, T>).getOrThrow()
            typed.value = ensure(typed.value)
            return Some(typed.value)
        }
        let value = copy(stored)
        results.edits[key] = TypedBodyEdit<R, T>(receiver, store, value)
        return Some(value)
    }
}

func CopyBodyList<T>(list: Option<ArrayList<T>>): Option<ArrayList<T>> {
    return Some(if (let Some(value) <- list) { ArrayList<T>(value.toArray()) } else { ArrayList<T>(0) })
}

func EnsureBodyList<T>(list: Option<ArrayList<T>>): Option<ArrayList<T>> {
    return if (list.isSome()) { list } else { Some(ArrayList<T>(0)) }
}

// Construction of synthetic syntax is allowed only in the task that owns it.
public func RequirePrivateBodySyntax(node: Node): Unit {
    if ((let Some(results) <- CurrentBodyResults()) && !results.IsFresh(node)) {
        throw ForeignBodyWriteException()
    }
}
