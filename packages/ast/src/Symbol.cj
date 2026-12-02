package cjcj::ast

import std.collection.*
import std.sync.Mutex
import std.sync.AtomicInt64
import std.sync.AtomicUInt32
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
    public var target: Option<Decl> = None
    private static let childrenMutex = Mutex()
    private var storedChildren: Option<ArrayList<Symbol>> = None
    public prop children: ArrayList<Symbol> {
        get() {
            synchronized(childrenMutex) {
                if (let Some(list) <- storedChildren) { return list }
                let list = ArrayList<Symbol>(0)
                storedChildren = list
                return list
            }
        }
    }
    private let lockedPtrSortKey: AtomicInt64 = AtomicInt64(-1)

    // All Ptr wrappers for this reference share the first atomically published key.
    internal func GetPtrSortKey(): Int64 {
        let existing = lockedPtrSortKey.load()
        if (existing >= 0) {
            return existing
        }
        let candidate = objectId
        if (lockedPtrSortKey.compareAndSwap(-1, candidate)) {
            return candidate
        }
        return lockedPtrSortKey.load()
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
