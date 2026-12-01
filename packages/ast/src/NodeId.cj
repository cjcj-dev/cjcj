package cjcj::ast

import std.sync.{AtomicInt64, Mutex}

public struct NodeId {
    public static let INVALID = NodeId(0xFFFF_FFFFu32)
    public let raw: UInt32

    public init(raw: UInt32) {
        this.raw = raw
    }
}

public struct DeclId {
    public static let INVALID = DeclId(0xFFFF_FFFFu32)
    public let raw: UInt32

    public init(raw: UInt32) {
        this.raw = raw
    }
}

// A package and its body forks use one ID space. Owner zero indicates that
// no context has registered the node. Neither owner IDs nor local IDs recycle.
class ASTNodeIdOwner {
    private static let nextOwner = AtomicInt64(1)
    private let nextLocal = AtomicInt64(0)
    let id: UInt32 = Allocate(nextOwner)

    private static func Allocate(counter: AtomicInt64): UInt32 {
        let next = counter.fetchAdd(1)
        if (next >= Int64(NodeId.INVALID.raw)) {
            throw IllegalStateException("AST node ID space exhausted")
        }
        return UInt32(next)
    }

    func Register(): UInt64 {
        return Identity(Int64(Allocate(nextLocal)))
    }

    func Identity(index: Int64): UInt64 {
        return (UInt64(id) << 32) | UInt64(index)
    }

    func Owns(identity: UInt64): Bool {
        return UInt32(identity >> 32) == id
    }

    static func LocalIndex(identity: UInt64): Int64 {
        return Int64(identity & 0xFFFF_FFFFu64)
    }
}

// A striped lock protects the primitive identity on every read and write,
// including registration of a shared node by two independent package owners.
class ASTNodeIdentityLocks {
    private static let stripes = Array<Mutex>(256, { _ => Mutex() })

    static func ForNode(objectId: Int64): Mutex {
        return stripes[objectId & 255]
    }
}
