import builder.Builder
import std.runtime.*

public class Cell {
    Cell(let id: Int64) {}
}

public class Record {
    Record(var code: Int64, let child: Cell) {}
}

var published = Record(0, Cell(0))
var garbage = Array<Cell>()

public func buildPair(x: Int64, y: Int64): Int64 {
    let b = Builder<Int64>(x, y)
    b.last = x ^ y
    return b.first | b.last
}

public func report(code: Int64, child: Cell, failed: Bool): Int64 {
    let item = Record(code, child)
    gc(heavy: true)
    if (failed) {
        published = item
        return -1
    }
    return item.code
}

public func alias(code: Int64, child: Cell, failed: Bool): Bool {
    let item = Record(code, child)
    if (failed) {
        published = item
        published.code = 999
    }
    return refEq(published, item) == failed && item.code == (if (failed) { 999 } else { code })
}

main(): Int64 {
    if (buildPair(2, 5) != 7) { return 1 }
    for (i in 1..=72) {
        garbage = Array<Cell>(40000, { n => Cell(n) })
        let failed = i % 3 == 0
        let result = report(i, Cell(i + 200), failed)
        if (failed) {
            if (result != -1) { return 2 }
            gc(heavy: true)
            if (published.code != i || published.child.id != i + 200) { return 3 }
        } else if (result != i) { return 4 }
        if (!alias(i, Cell(i), failed)) { return 5 }
    }
    println("ok")
    return 0
}
