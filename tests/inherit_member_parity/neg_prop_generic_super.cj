// The instantiated types differ: Base<Int64>.v is Int64, Value<String>.v is String and stays unimplemented.
interface Value<T> { prop v: T }
open class Base<T> {
    let x: T
    public init(x: T) { this.x = x }
    public open prop v: T { get() { x } }
}
class D <: Base<Int64> & Value<String> { public init() { super(1) } }
main() { 0 }
