// At -O2 SLP can pack both field loads and both restoring stores. The saved
// cells must remain separate, relocatable roots while collect moves them.
import std.runtime.*

class Cell {
    Cell(let n: Int64) {}
}

var junk = Array<Cell>()
@Frozen
func collect(): Unit {
    for (_ in 0..3) {
        junk = Array<Cell>(150000, {j => Cell(j)})
        gc(heavy: true)
    }
}

class Pair {
    var a = Cell(41)
    var b = Cell(42)
    @Frozen
    func save(depth: Int64): Unit {
        if (depth > 0) { save(depth - 1) }
        let x = a
        let y = b
        a = Cell(1)
        b = Cell(2)
        collect()
        a = x
        b = y
    }
}

let p = Pair()
main(): Int64 {
    for (_ in 0..12) {
        p.a = Cell(41)
        p.b = Cell(42)
        p.save(1)
        if (p.a.n != 41 || p.b.n != 42) {
            println("wrong: ${p.a.n} ${p.b.n}")
            return 1
        }
    }
    println("ok")
    return 0
}
