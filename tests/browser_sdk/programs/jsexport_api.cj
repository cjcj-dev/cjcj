package demo

@JSExport public func add(a: Int32, b: Int32): Int32 { a + b }

@JSExport public func greet(name: String): String { "Hello, ${name}!" }

@JSExport public func fibonacci(n: Int32): Int64 {
    var a: Int64 = 0
    var b: Int64 = 1
    for (_ in 0..n) { let t = a + b; a = b; b = t }
    return a
}

@JSExport public func scaleF64(x: Float64): Float64 { x * 1.5 }

@JSExport public class Counter {
    public var number: Int32
    public init(n: Int32) { number = n }
    public func add(n: Int32): Int32 { number += n; number }
}
