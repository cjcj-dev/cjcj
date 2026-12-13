package cjcj::chir.opt

import cjcj::chir.*

// DFS frames contain only arena ordinals. A frame resumes at its next successor
// after the descendant has been assigned a postorder position.
public struct ArenaBlockWorkItem {
    public let block: BlockId
    public var operand: UInt32
    public init(block: BlockId, operand: UInt32) {
        this.block = block
        this.operand = operand
    }
}

func ArenaWords(count: UInt32): Int64 { (Int64(count) + 63) / 64 }

func ArenaBit(bits: Array<UInt64>, index: UInt32, offset!: Int64 = 0): Bool {
    (bits[offset + Int64(index >> 6)] & (1u64 << (index & 63))) != 0
}

func ArenaSetBit(bits: Array<UInt64>, index: UInt32, value: Bool, offset!: Int64 = 0): Unit {
    let word = offset + Int64(index >> 6)
    let mask = 1u64 << (index & 63)
    bits[word] = if (value) { bits[word] | mask } else { bits[word] & (mask ^ UInt64.Max) }
}

protected func ArenaTarget(body: ChirBodyReader, term: ExprId, operand: UInt32): BlockId {
    body.ReadValue(body.Operand(term, operand)).meta
}

func ArenaAnalysisEntry(body: ChirBodyReader): BlockId {
    if (body.RootGroup() == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
    let fn = body.FunctionId()
    if (fn != ARENA_INVALID_ID && AttributeInfoBits(body.Types().ReadFunction(fn).attrBits).Test(Attribute.SKIP_ANALYSIS)) {
        return ARENA_INVALID_ID
    }
    return body.ReadGroup(body.RootGroup()).entry
}

func ArenaUnreachable(body: ChirBodyReader, block: BlockId): Bool {
    block == ARENA_INVALID_ID || AttributeInfoBits(body.ReadValue(body.ReadBlock(block).value).attrBits).Test(Attribute.UNREACHABLE)
}

class ArenaBlockOrder {
    private let body: ChirBodyReader
    private let order: Array<BlockId>
    private let ranks: Array<UInt32>
    private var size: Int64 = 0

    init(body: ChirBodyReader) {
        this.body = body
        let capacity = Int64(body.BlockCount())
        order = Array<BlockId>(capacity, repeat: ARENA_INVALID_ID)
        ranks = Array<UInt32>(capacity, repeat: ARENA_INVALID_ID)
        let stack = Array<ArenaBlockWorkItem>(capacity, repeat: ArenaBlockWorkItem(0, 0))
        for (g in 0u32..body.GroupCount()) {
            let entry = body.ReadGroup(g).entry
            if (entry != ARENA_INVALID_ID) { OrderGroup(entry, stack) }
        }
        for (i in 0..size) { ranks[Int64(order[i])] = UInt32(i) }
    }

    private func Frame(block: BlockId): ArenaBlockWorkItem {
        ranks[Int64(block)] = 0 // Discovered. Final ranks are assigned after DFS.
        let term = body.ReadBlock(block).lastExpr
        return ArenaBlockWorkItem(block, if (term == ARENA_INVALID_ID) { 0u32 } else { body.FirstSuccessor(term) })
    }

    private func OrderGroup(entry: BlockId, stack: Array<ArenaBlockWorkItem>): Unit {
        var depth: Int64 = 1
        let start = size
        stack[0] = Frame(entry)
        while (depth > 0) {
            var frame = stack[depth - 1]
            let term = body.ReadBlock(frame.block).lastExpr
            if (term == ARENA_INVALID_ID || frame.operand == body.OperandCount(term)) {
                order[size] = frame.block
                size++
                depth--
            } else {
                let target = ArenaTarget(body, term, frame.operand)
                frame.operand++
                stack[depth - 1] = frame
                if (ranks[Int64(target)] == ARENA_INVALID_ID) {
                    stack[depth] = Frame(target)
                    depth++
                }
            }
        }
        for (i in 0..((size - start) / 2)) {
            let last = size - i - 1
            let tmp = order[start + i]
            order[start + i] = order[last]
            order[last] = tmp
        }
    }

    public func Rank(block: BlockId): UInt32 { ranks[Int64(block)] }
    public func OrderCount(): Int64 { size }
    public func BlockAt(rank: Int64): BlockId { order[rank] }
}

public class ArenaDataflowFramework {
    private let order: ArenaBlockOrder
    private let queue: Array<BlockId>
    private let queued: Array<UInt8>
    private var head: Int64 = 0
    private var tail: Int64 = 0
    private var count: Int64 = 0

    public init(body: ChirBodyReader) {
        order = ArenaBlockOrder(body)
        queue = Array<BlockId>(order.OrderCount(), repeat: 0)
        queued = Array<UInt8>(order.OrderCount(), repeat: 0)
    }

    public func Rank(block: BlockId): UInt32 { order.Rank(block) }
    public func OrderCount(): Int64 { order.OrderCount() }
    public func BlockAt(rank: Int64): BlockId { order.BlockAt(rank) }

    public func Schedule(block: BlockId): Unit {
        let rank = Rank(block)
        if (rank == ARENA_INVALID_ID || queued[Int64(rank)] != 0) { return }
        queued[Int64(rank)] = 1
        queue[tail] = block
        tail = (tail + 1) % queue.size
        count++
    }

    // Start in RPO. Transfers skip bottom blocks and reschedule a successor
    // only when its incoming facts or executable-edge status change.
    public func Solve(transfer: (BlockId) -> Unit): Unit {
        for (rank in 0..OrderCount()) { Schedule(BlockAt(rank)) }
        while (count > 0) {
            let block = queue[head]
            head = (head + 1) % queue.size
            count--
            queued[Int64(Rank(block))] = 0
            transfer(block)
        }
    }
}
