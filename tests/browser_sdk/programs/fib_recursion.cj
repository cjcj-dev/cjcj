func fib(n: Int64): Int64 {
    if (n < 2) { return n }
    return fib(n - 1) + fib(n - 2)
}

func fact(n: Int64): Int64 {
    if (n <= 1) { 1 } else { n * fact(n - 1) }
}

main() {
    println("fib(20)=${fib(20)}")
    println("fact(15)=${fact(15)}")
    var sum: Int64 = 0
    for (i in 0..1000) { sum += i }
    println("sum=${sum}")
}
