package cjcj::chir.opt

import cjcj::chir.*

func ArenaCallableEntry(body: ChirFuncArena, group: GroupId): BlockId {
    let row = body.ReadGroup(group)
    for (i in 0..row.paramLen) {
        let param = body.IdAt(ArenaSpan(start: row.paramStart, len: row.paramLen), i)
        if (ArenaNumberFor(body, param).kind == UInt8(TypeKindIndex(TypeKind.TYPE_NOTHING))) { return ARENA_INVALID_ID }
    }
    return row.entry
}

struct ArenaIncomingRange {
    let index: Int64
    var bounds: ArenaInterval
    let next: UInt32
    init(index: Int64, bounds: ArenaInterval, next: UInt32) {
        this.index = index; this.bounds = bounds; this.next = next
    }
}

struct ArenaSymbolicBound {
    let pair: UInt64
    var order: UInt8
    let next: UInt32
    init(pair: UInt64, order: UInt8, next: UInt32) {
        this.pair = pair
        this.order = order
        this.next = next
    }
}

struct ArenaSymbolicGap {
    let pair: UInt64
    var gap: UInt64
    let next: UInt32
    init(pair: UInt64, gap: UInt64, next: UInt32) {
        this.pair = pair
        this.gap = gap
        this.next = next
    }
}

struct ArenaIncomingAgg {
    let index: Int64
    var fact: ArenaAggFact
    let next: UInt32
    init(index: Int64, fact: ArenaAggFact, next: UInt32) {
        this.index = index; this.fact = fact; this.next = next
    }
}

// A reached block with an empty fact list has the initial state. An
// unreached block is bottom and contributes no outgoing edges.
class ArenaRangeInputs {
    let reached: Array<Bool>
    let heads: Array<UInt32>
    let facts = ArenaBuffer<ArenaIncomingRange>(ArenaIncomingRange(0, ArenaInterval(0, 0), ARENA_INVALID_ID))
    let aggHeads: Array<UInt32>
    let aggFacts = ArenaBuffer<ArenaIncomingAgg>(ArenaIncomingAgg(0, ArenaAggFact.Empty, ARENA_INVALID_ID))
    let symbolicHeads: Array<UInt32>
    let symbolicFacts = ArenaBuffer<ArenaSymbolicBound>(ArenaSymbolicBound(0, ARENA_ORDER_UNKNOWN, ARENA_INVALID_ID))
    let gapHeads: Array<UInt32>
    let gapFacts = ArenaBuffer<ArenaSymbolicGap>(ArenaSymbolicGap(0, 0, ARENA_INVALID_ID))

    init(blocks: Int64) {
        reached = Array<Bool>(blocks, repeat: false)
        heads = Array<UInt32>(blocks, repeat: ARENA_INVALID_ID)
        aggHeads = Array<UInt32>(blocks, repeat: ARENA_INVALID_ID)
        symbolicHeads = Array<UInt32>(blocks, repeat: ARENA_INVALID_ID)
        gapHeads = Array<UInt32>(blocks, repeat: ARENA_INVALID_ID)
    }
}

// Ranks are dense. A forward edge adds a bit ahead of the cursor, and
// a backedge moves the cursor back to the earliest block needing transfer.
class ArenaRpoWorklist {
    let order: ArenaBlockOrder
    private let pending: Array<Bool>
    private var cursor: Int64
    private var count = 0i64

    init(body: ChirBodyReader) { this(ArenaBlockOrder(body)) }

    init(order: ArenaBlockOrder) {
        this.order = order
        pending = Array<Bool>(order.OrderCount(), repeat: false)
        cursor = pending.size
    }

    func InGroupCFG(block: BlockId): Bool { order.Rank(block) != ARENA_INVALID_ID }

    func IsBackedge(from: BlockId, to: BlockId): Bool { order.Rank(to) <= order.Rank(from) }

    func Schedule(block: BlockId): Unit {
        let rank = Int64(order.Rank(block))
        if (!pending[rank]) {
            pending[rank] = true
            cursor = min(cursor, rank)
            count++
        }
    }

    func IsEmpty(): Bool { count == 0 }

    func Pop(): BlockId {
        while (!pending[cursor]) { cursor++ }
        let block = order.BlockAt(cursor)
        pending[cursor] = false
        cursor++
        count--
        return block
    }
}
