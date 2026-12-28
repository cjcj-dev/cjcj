var gFlag: Bool = true

interface Maker<T> {
    func makeGenArr(v: T): Array<() -> T> {
        let g: () -> T = { => v }
        return [g]
    }
}

class M1<T> <: Maker<T> {}

class M2<T> <: Maker<T> {
    public func makeGenArr(v: T): Array<() -> T> {
        let g: () -> T = { => v }
        return [g]
    }
}

func pickMaker(): Maker<Int64> {
    if (gFlag) {
        return M1<Int64>()
    }
    return M2<Int64>()
}

@OverflowWrapping
func runArr(arr: Array<() -> Int64>, idx: Int64): Int64 {
    let f: () -> Int64 = arr[idx]
    return f()
}

main() {
    let m: Maker<Int64> = pickMaker()
    let arr: Array<() -> Int64> = m.makeGenArr(42)
    println(runArr(arr, 0))
}
