package demo

@JS[module: "./host.mjs", name: "scale"] foreign func scale(n: Int32): Int32
@JS[module: "./host.mjs", name: "current"] foreign var current: Int32

@JSExport public class Counter {
    public var number: Int32
    public init(n: Int32) { number = n }
    public func add(n: Int32): Int32 { number += n; number }
}
@JSExport public func same(c: Counter): Counter { c }
@JSExport public func roundTrip(n: Int32): Int32 { current = scale(n); current }

@JS[module: "./host.mjs", async: true] foreign func ask(n: Int32): Int32
@JSExport[async: true] public func query(n: Int32): Int32 { ask(n) }
@JSExport public func optionalCounter(value: Option<Counter>): Option<Counter> { value }
