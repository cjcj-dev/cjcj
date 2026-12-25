class Counter {
    var n: Int64 = 0
    func next(): Int64 { n++; n }
}

func makeAdder(k: Int64): (Int64) -> Int64 {
    return { x => x + k }
}

func apply(f: (Int64) -> Int64, n: Int64): Int64 { f(n) }

func compose(f: (Int64) -> Int64, g: (Int64) -> Int64): (Int64) -> Int64 {
    return { x => g(f(x)) }
}

main() {
    let c = Counter()
    let step = { => c.next() }
    step(); step()
    println("counter=${step()}")
    let add3 = makeAdder(3)
    let dbl = { x: Int64 => x * 2 }
    println("apply=${apply(add3, 10)}")
    println("compose=${compose(add3, dbl)(5)}")
    let sq = [1, 2, 3, 4].map { v => v * v }
    println("squares=${sq}")
}
