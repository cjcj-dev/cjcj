import std.collection.ArrayList

class Node {
    let value: Int64
    init(value: Int64) {
        this.value = value
    }
}

struct Pair {
    public let first: Node
    public let second: Node
    public init(first: Node, second: Node) {
        this.first = first
        this.second = second
    }
}

class Holder {
    var pair: Pair
    init(pair: Pair) {
        this.pair = pair
    }
    func sum(rounds: Int64): Int64 {
        if (rounds == 0) {
            return pair.first.value + pair.second.value
        }
        sum(rounds - 1)
    }
}

var control = "mutable"

public func literalExpressions(select: Bool): String {
    if (select) {
        return "letter\u{0}🙂"
    }
    return "letter"
}

public func ordinaryGlobal(): String {
    control
}

func aggregateBarriers(first: Node, second: Node): Int64 {
    let holder = Holder(Pair(first, second))
    let pair = holder.pair
    holder.pair = Pair(pair.second, pair.first)
    holder.sum(2)
}

public func callbackLists(size: Int64, seed: Int64): Int64 {
    let first = ArrayList<Int64>(size, { i => i + seed })
    let second = ArrayList<Int64>(size, { i => i * 2 + seed })
    first[1] + second[2]
}

main(): Int64 {
    let first = literalExpressions(true)
    let second = literalExpressions(false)
    if (first.size != 11 || second.size != 6 || ordinaryGlobal() != "mutable") { return 1 }
    control = second
    if (ordinaryGlobal() != second) { return 2 }
    if (aggregateBarriers(Node(2), Node(3)) != 5) { return 3 }
    if (callbackLists(4, 2) != 9) { return 4 }
    println("aggregate and literal checks passed")
    return 0
}
