// A property inherited through a generic superclass or extended by a generic type is compared with the instantiated type.
interface Value<T> { prop v: T }
open class Base<T> {
    let x: T
    public init(x: T) { this.x = x }
    public open prop v: T { get() { x } }
}
class Fixed <: Base<Int64> & Value<Int64> { public init() { super(1) } }
class Pass<U> <: Base<U> & Value<U> { public init(u: U) { super(u) } }

class Box<T> {
    let x: T
    public init(x: T) { this.x = x }
    public prop v: T { get() { x } }
}
extend<K> Box<K> <: Value<K> {}

class Cell<T> {
    let x: T
    public init(x: T) { this.x = x }
    public prop v: T { get() { x } }
}
extend Cell<Int64> <: Value<Int64> {}

func read<T>(value: Value<T>): T { value.v }

main() {
    println("${read<Int64>(Fixed())} ${read<Int64>(Pass<Int64>(2))} ${read<String>(Box<String>("3"))} ${read<Int64>(Cell<Int64>(4))}")
    0
}
