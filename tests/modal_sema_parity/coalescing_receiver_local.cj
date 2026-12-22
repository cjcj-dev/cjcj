// output: 42 7
class Cell {
    demode var field: Int64
    exclave init(this @local!, n: Int64) { field = n }
    exclave func read(this @local!): Int64 { field }
}

main(): Int64 {
    let obj = Cell(1) @local!
    let fallback = Cell(2) @local!
    let opt: ?Cell @local! = Some(obj)
    (opt ?? fallback).field = 42
    let value = (opt ?? fallback).read()
    if (obj.field != 42 || fallback.field != 2) { return 1 }

    let empty: ?Cell @local! = None
    (empty ?? fallback).field = 7
    let other = (empty ?? fallback).read()
    println("${value} ${other}")
    if (value == 42 && other == 7 && obj.field == 42 && fallback.field == 7) { 0 } else { 2 }
}
