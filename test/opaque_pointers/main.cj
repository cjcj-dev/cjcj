foreign {
    func pairValue(pair: Pair): Int64
}

@C
struct Pair {
    let left: Int64
    let right: Int64
    init(left: Int64, right: Int64) {
        this.left = left
        this.right = right
    }
}

class Table {
    let rows: Array<Pair>
    init(rows: Array<Pair>) { this.rows = rows }

    func reader(index: Int64): () -> Int64 {
        return { =>
            let row = rows[index]
            unsafe { pairValue(row) }
        }
    }
}

main(): Int64 {
    let table = Table([Pair(1, 4), Pair(4, 2)])
    let first = table.reader(0)
    let second = table.reader(1)
    if (first() != 14 || second() != 42) { return 1 }
    println("opaque pointer smoke passed")
    return 0
}
