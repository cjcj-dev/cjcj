const func sum(n: Int64): Int64 {
    if (n == 0) { return 0 }
    return n + sum(n - 1)
}

const TOTAL: Int64 = sum(128)
main() { println(TOTAL) }
