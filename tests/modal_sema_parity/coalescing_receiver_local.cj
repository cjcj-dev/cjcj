// output: 42 7
class Cell {
    demode var field: Int64
    exclave init(this @local!, n: Int64) { field = n }
    exclave func write(this @local!, n: Int64): Unit { field = n }
    exclave func read(this @local!): Int64 { field }
}

main(): Int64 {
    let obj = Cell(1) @local!
    let fallback = Cell(2) @local!
    let opt: ?Cell @local! = Some(obj)
    (opt ?? fallback).write(42)
    let value = (opt ?? fallback).read()
    if (value != 42 || obj.field != 42 || fallback.field != 2) { return 1 }
    let cell = opt ?? fallback
    cell.field = 43
    if (obj.field != 43 || fallback.field != 2) { return 2 }

    let empty: ?Cell @local! = None
    (empty ?? fallback).write(7)
    let other = (empty ?? fallback).read()
    if (other != 7 || obj.field != 43 || fallback.field != 7) { return 3 }
    let defaultCell = empty ?? fallback
    defaultCell.field = 8
    if (obj.field != 43 || fallback.field != 8) { return 4 }

    println("${value} ${other}")
    0
}
