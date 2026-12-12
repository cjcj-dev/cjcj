package cjcj::ast

import std.collection.*
import std.sync.{AtomicOptionReference, AtomicUInt32, Mutex}
import cjcj::utils.Identifiable

public struct HashID <: Hashable & Equatable<HashID> {
    public var hash64: UInt64 = 0
    public var fieldID: UInt32 = 0u32

    public init() {}

    public init(hash64: UInt64, fieldID: UInt32) {
        this.hash64 = hash64
        this.fieldID = fieldID
    }

    public operator func ==(right: HashID): Bool {
        return hash64 == right.hash64 && fieldID == right.fieldID
    }

    public operator func !=(right: HashID): Bool {
        return !(this == right)
    }

    public operator func <(right: HashID): Bool {
        return hash64 < right.hash64 || (hash64 == right.hash64 && fieldID < right.fieldID)
    }

    public func hashCode(): Int64 {
        return Int64(hash64 ^ UInt64(fieldID))
    }
}

public class Symbol <: Identifiable {
    public var name: String = ""
    public let symbolId: SymbolId
    private var selfId = false
    private var otherId: Option<Symbol> = None
    public mut prop id: Option<Symbol> {
        get() { if (selfId) { Some(this) } else { otherId } }
        set(value) {
            selfId = if (let Some(link) <- value) { refEq(this, link) } else { false }
            otherId = if (selfId) { None } else { value }
        }
    }
    public var node: Option<Node> = None
    public var scopeName: String = ""
    public var hashID: HashID = HashID()
    public var scopeLevel: UInt32 = 0u32
    public var astKind: ASTKind = ASTKind.NODE
    private let bodyAllocation = if (IsParallelBodySemaActive()) { CurrentBodyAllocation() } else { 0 }
    private var storedTarget: Option<Decl> = None
    func SetStoredTarget(value: Option<Decl>): Unit { storedTarget = value }
    public mut prop target: Option<Decl> {
        get() {
            if ((let Some(owner) <- node) && owner.semaStorage.isSome()) {
                if ((let Some(table) <- owner.ReadSemaTable()) &&
                    (let Some(value) <- table.FindSymbolBinding(owner, this))) { return value }
                return storedTarget
            }
            if ((let Some(results) <- CurrentBodyResults()) &&
                (let Some(edits) <- results.symbolTargets) &&
                (let Some((_, value)) <- edits.get(symbolId))) { return value }
            return storedTarget
        }
        set(value) {
            if ((let Some(results) <- CurrentBodyResults()) && bodyAllocation != results.allocation) {
                let owner = node ?? throw ForeignBodyWriteException()
                if (let Some(table) <- owner.semaStorage) {
                    table.SetSymbolBinding(owner, this, value)
                    return
                }
                if (results.WriteOffset(owner) < 0) { throw ForeignBodyWriteException() }
                if (results.symbolTargets.isNone()) { results.symbolTargets = SymbolEdits(0) }
                results.symbolTargets.getOrThrow()[symbolId] = (this, value)
                return
            }
            if (!IsParallelBodySemaActive() && (let Some(owner) <- node) &&
                (let Some(table) <- owner.semaStorage)) {
                table.SetSymbolBinding(owner, this, value)
            } else { storedTarget = value }
        }
    }
    private static let childrenMutex = Mutex()
    private let storedChildren = AtomicOptionReference<ArrayList<Symbol>>(None)
    public prop children: ArrayList<Symbol> {
        get() {
            if (let Some(list) <- storedChildren.load()) { return list }
            synchronized(childrenMutex) {
                if (let Some(list) <- storedChildren.load()) { return list }
                let list = ArrayList<Symbol>(0)
                storedChildren.store(Some(list))
                return list
            }
        }
    }
    private static let ptrSortKeyLocks = Array<Mutex>(64, { _ => Mutex() })
    private static let ptrSortKeyPublished = Array<SymbolSortKeyPublication>(64, { _ => SymbolSortKeyPublication() })
    private var cachedPtrSortKey: Int64 = -1

    // All Ptr wrappers for this reference share its first published field ID.
    internal func GetPtrSortKey(): Int64 {
        let stripe = Int64(symbolId.raw & 63u32)
        let slot = Int64(symbolId.raw >> 6)
        let published = ptrSortKeyPublished[stripe]
        if (published.Contains(slot)) {
            return cachedPtrSortKey
        }
        if (CurrentBodyResults().isSome()) { return objectId }
        synchronized(ptrSortKeyLocks[stripe]) {
            if (cachedPtrSortKey < 0) {
                cachedPtrSortKey = objectId
                published.Publish(slot)
            }
            return cachedPtrSortKey
        }
    }

    public prop objectId: Int64 {
        get() { Int64(hashID.fieldID) }
    }

    private init(hash: HashID) {
        hashID = hash
        symbolId = SymbolId.Allocate()
    }

    public init() { this(HashID()) }

    private static func InitialHash(node: Option<Node>): HashID {
        if (let Some(value) <- node) {
            if (let Some(file) <- value.curFile) { return SymbolApi.NextHashID(file.fileHash) }
            return SymbolApi.NextHashID(0)
        }
        return HashID()
    }

    public init(name: String, node!: Option<Node> = None) {
        this(InitialHash(node))
        this.name = name
        this.node = node
        if (let Some(value) <- node) {
            scopeName = value.scopeName
            scopeLevel = value.scopeLevel
            astKind = value.astKind
        }
    }

    public init(fileHash: UInt64, name: String, node: Node, scopeLevel: UInt32, scopeName: String) {
        this(SymbolApi.NextHashID(fileHash))
        this.name = name
        selfId = true
        this.node = node
        this.scopeLevel = scopeLevel
        this.scopeName = scopeName
        astKind = node.astKind
    }

    public func UnbindTarget(): Unit {
        target = None
    }
}

public class SymbolApi {
    private static let ids = AtomicUInt32(UInt32.Max)

    public init() {}

    @OverflowWrapping
    public static func NextHashID(fileHash: UInt64): HashID {
        let fieldID = ids.fetchAdd(1u32) + 1u32
        return HashID(fileHash, fieldID)
    }

    public static func ResetID(): Unit {
        ids.store(UInt32.Max)
    }

    public static func GetName(symbol: Option<Symbol>): String {
        if (let Some(value) <- symbol) {
            return value.name
        }
        return ""
    }
}
