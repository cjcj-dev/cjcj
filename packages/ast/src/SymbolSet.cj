package cjcj::ast

import std.collection.*

// Set membership is reference identity (Ptr.== is refEq, SafePointer.cj), as in TreeSet<Ptr<Symbol>>,
// whose TreeMap.Node.searchEntry tests `key == midKey`. Ptr.< orders by objectId only, so distinct
// symbols with the same objectId form a contiguous order-equal run in a SymbolSet.
private func symbolSetSameRef(x: Ptr<Symbol>, y: Ptr<Symbol>): Bool {
    return x == y
}

// End (exclusive) of the order-equal run that starts at list[from].
private func symbolSetRunEnd(list: ArrayList<Ptr<Symbol>>, from: Int64): Int64 {
    let head = list[from]
    var k = from + 1
    while (k < list.size && !(head < list[k])) {
        k++
    }
    return k
}

// Whether list[from..to) holds the same reference as value.
private func symbolSetRunHas(list: ArrayList<Ptr<Symbol>>, from: Int64, to: Int64, value: Ptr<Symbol>): Bool {
    var k = from
    while (k < to) {
        if (symbolSetSameRef(list[k], value)) {
            return true
        }
        k++
    }
    return false
}

// Sorted symbol set backed by a flat array, without duplicate references. Elements are kept in
// the Ptr<Symbol>.compare order (cached objectId, SafePointer.cj), the order TreeSet<Ptr<Symbol>>
// iterated in; distinct symbols that share an objectId stay distinct members.
// Collector indexes symbols in creation order, so add() is almost always an O(1) append.
public class SymbolSet <: Iterable<Ptr<Symbol>> {
    private let items: ArrayList<Ptr<Symbol>>

    public init() {
        items = ArrayList<Ptr<Symbol>>()
    }

    public init(capacity: Int64) {
        items = ArrayList<Ptr<Symbol>>(capacity)
    }

    public prop size: Int64 {
        get() {
            items.size
        }
    }

    public func isEmpty(): Bool {
        return items.isEmpty()
    }

    public func clear(): Unit {
        items.clear()
    }

    public func iterator(): Iterator<Ptr<Symbol>> {
        return items.iterator()
    }

    public func toArray(): Array<Ptr<Symbol>> {
        return items.toArray()
    }

    public func get(index: Int64): Ptr<Symbol> {
        return items[index]
    }

    // First position whose element is not ordered before value.
    private func lowerBound(value: Ptr<Symbol>): Int64 {
        var lo: Int64 = 0
        var hi: Int64 = items.size
        while (lo < hi) {
            let mid = lo + (hi - lo) / 2
            if (items[mid] < value) {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    // Position of the element that is the same reference as value, or -1. Only the run of
    // order-equal elements starting at lowerBound is scanned (length 0 or 1 unless several
    // symbols share an objectId, e.g. node-less symbols, which all have objectId 0).
    private func indexOf(value: Ptr<Symbol>): Int64 {
        var k = lowerBound(value)
        while (k < items.size && !(value < items[k])) {
            if (symbolSetSameRef(items[k], value)) {
                return k
            }
            k++
        }
        return -1
    }

    // A new element goes in front of its order-equal run, where TreeMap.Node.searchEntry
    // inserts a key that is not == to any key on its probe path.
    public func add(value: Ptr<Symbol>): Bool {
        let n = items.size
        if (n == 0 || items[n - 1] < value) {
            items.add(value)
            return true
        }
        let pos = lowerBound(value)
        var k = pos
        while (k < n && !(value < items[k])) {
            if (symbolSetSameRef(items[k], value)) {
                return false
            }
            k++
        }
        items.add(value, at: pos)
        return true
    }

    public func contains(value: Ptr<Symbol>): Bool {
        return indexOf(value) >= 0
    }

    public func remove(value: Ptr<Symbol>): Bool {
        let pos = indexOf(value)
        if (pos < 0) {
            return false
        }
        items.remove(at: pos)
        return true
    }

    public func Copy(): SymbolSet {
        let out = SymbolSet(items.size)
        out.items.add(all: items)
        return out
    }

    // Builds a set from values in arbitrary order. Strictly increasing runs are merged pairwise
    // with Union, so the cost is O(n log runs) instead of O(n^2) array inserts; a value that is
    // the same reference as an earlier one is dropped, distinct references with equal ids are kept.
    public static func FromList(values: ArrayList<Ptr<Symbol>>): SymbolSet {
        var runs = ArrayList<SymbolSet>()
        var current = SymbolSet()
        for (value in values) {
            let n = current.items.size
            if (n == 0 || current.items[n - 1] < value) {
                current.items.add(value)
            } else {
                runs.add(current)
                current = SymbolSet()
                current.items.add(value)
            }
        }
        if (!current.isEmpty()) {
            runs.add(current)
        }
        if (runs.isEmpty()) {
            return SymbolSet()
        }
        while (runs.size > 1) {
            let next = ArrayList<SymbolSet>((runs.size + 1) / 2)
            var k: Int64 = 0
            while (k + 1 < runs.size) {
                next.add(Union(runs[k], runs[k + 1]))
                k += 2
            }
            if (k < runs.size) {
                next.add(runs[k])
            }
            runs = next
        }
        return runs[0]
    }

    // Two-pointer merge; the result is a fresh set (never aliases an input). For an order-equal
    // run the left run is kept, followed by each right element that is not the same reference as
    // a left one.
    public static func Union(left: SymbolSet, right: SymbolSet): SymbolSet {
        let a = left.items
        let b = right.items
        let out = SymbolSet(a.size + b.size)
        let res = out.items
        var i: Int64 = 0
        var j: Int64 = 0
        while (i < a.size && j < b.size) {
            let x = a[i]
            let y = b[j]
            if (x < y) {
                res.add(x)
                i++
            } else if (y < x) {
                res.add(y)
                j++
            } else {
                let iEnd = symbolSetRunEnd(a, i)
                let jEnd = symbolSetRunEnd(b, j)
                var k = i
                while (k < iEnd) {
                    res.add(a[k])
                    k++
                }
                k = j
                while (k < jEnd) {
                    if (!symbolSetRunHas(a, i, iEnd, b[k])) {
                        res.add(b[k])
                    }
                    k++
                }
                i = iEnd
                j = jEnd
            }
        }
        while (i < a.size) {
            res.add(a[i])
            i++
        }
        while (j < b.size) {
            res.add(b[j])
            j++
        }
        return out
    }

    // Elements of right that are the same reference as an element of left (the old loop
    // iterated right and kept items left.contains). Small-vs-large binary-searches the large side
    // (O(n log m)); comparable sizes use a linear merge (O(n + m)).
    public static func Intersection(left: SymbolSet, right: SymbolSet): SymbolSet {
        let out = SymbolSet()
        if (left.isEmpty() || right.isEmpty()) {
            return out
        }
        if (right.size * 16 < left.size) {
            for (value in right.items) {
                if (left.indexOf(value) >= 0) {
                    out.items.add(value)
                }
            }
            return out
        }
        if (left.size * 16 < right.size) {
            for (value in left.items) {
                let k = right.indexOf(value)
                if (k >= 0) {
                    out.items.add(right.items[k])
                }
            }
            return out
        }
        let a = left.items
        let b = right.items
        var i: Int64 = 0
        var j: Int64 = 0
        while (i < a.size && j < b.size) {
            let x = a[i]
            let y = b[j]
            if (x < y) {
                i++
            } else if (y < x) {
                j++
            } else {
                let iEnd = symbolSetRunEnd(a, i)
                let jEnd = symbolSetRunEnd(b, j)
                var k = j
                while (k < jEnd) {
                    if (symbolSetRunHas(a, i, iEnd, b[k])) {
                        out.items.add(b[k])
                    }
                    k++
                }
                i = iEnd
                j = jEnd
            }
        }
        return out
    }

    // Elements of left that are not the same reference as an element of right.
    public static func Difference(left: SymbolSet, right: SymbolSet): SymbolSet {
        let a = left.items
        let b = right.items
        let out = SymbolSet(a.size)
        if (b.isEmpty()) {
            out.items.add(all: a)
            return out
        }
        if (a.size * 16 < b.size) {
            for (value in a) {
                if (right.indexOf(value) < 0) {
                    out.items.add(value)
                }
            }
            return out
        }
        var i: Int64 = 0
        var j: Int64 = 0
        while (i < a.size) {
            let x = a[i]
            while (j < b.size && b[j] < x) {
                j++
            }
            if (j < b.size && !(x < b[j])) {
                let iEnd = symbolSetRunEnd(a, i)
                let jEnd = symbolSetRunEnd(b, j)
                var k = i
                while (k < iEnd) {
                    if (!symbolSetRunHas(b, j, jEnd, a[k])) {
                        out.items.add(a[k])
                    }
                    k++
                }
                i = iEnd
                j = jEnd
                continue
            }
            out.items.add(x)
            i++
        }
        return out
    }
}
