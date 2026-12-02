package cjcj::ast

import std.sync.AtomicInt64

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
// the coordinator has not assigned the node. IDs are never recycled.
class ASTNodeIdOwner {
    private static let nextOwner = AtomicInt64(1)
    private var nextLocal: UInt32 = 0
    let id: UInt32 = AllocateOwner()
    var seeded = false

    private static func AllocateOwner(): UInt32 {
        let next = nextOwner.fetchAdd(1)
        if (next >= Int64(NodeId.INVALID.raw)) {
            throw IllegalStateException("AST node ID space exhausted")
        }
        return UInt32(next)
    }

    func Allocate(): UInt64 {
        if (nextLocal == NodeId.INVALID.raw) {
            throw IllegalStateException("AST node ID space exhausted")
        }
        let identity = (UInt64(id) << 32) | UInt64(nextLocal)
        nextLocal++
        return identity
    }

    func Count(): Int64 { return Int64(nextLocal) }

    static func LocalIndex(identity: UInt64): Int64 {
        return Int64(identity & 0xFFFF_FFFFu64)
    }
}
