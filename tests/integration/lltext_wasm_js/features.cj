import std.collection.*
import std.math.*

enum Shape {
    | Circle(Float64)
    | Rect(Float64, Float64)
    | Empty
}

interface Describe { func describe(): String }
open class Base <: Describe {
    protected let id: Int64
    init(id: Int64) { this.id = id }
    public open func describe(): String { "base ${id}" }
}
class Derived <: Base {
    init(id: Int64) { super(id) }
    public override func describe(): String { "derived ${id} " + super.describe() }
}
struct Pair<T> where T <: ToString {
    Pair(let a: T, let b: T) {}
    func show(): String { "(${a}, ${b})" }
}
class AppError <: Exception {
    AppError(let code: Int64) { super("app ${code}") }
}
func area(s: Shape): Float64 {
    match (s) {
        case Circle(r) => 3.0 * r * r
        case Rect(w, h) => w * h
        case Empty => 0.0
    }
}
func risky(n: Int64): Int64 {
    try {
        if (n == 1) { throw AppError(n) }
        if (n == 2) { let xs = [1, 2]; return xs[n + 3] }
        if (n == 3) { return 7 / (n - 3) }
        return Int64.Max + n
    } catch (e: AppError) {
        println(e.message); return e.code
    } catch (e: IndexOutOfBoundsException) {
        println("index"); return -2
    } catch (e: ArithmeticException) {
        println("arith"); return -3
    } finally {
        println("finally ${n}")
    }
}
func fold<T>(xs: Array<T>, f: (T, T) -> T): T {
    var acc = xs[0]
    for (i in 1..xs.size) { acc = f(acc, xs[i]) }
    acc
}
main(): Int64 {
    for (s in [Circle(1.5), Rect(2.0, 3.25), Empty]) { println(area(s)) }
    let ds: Array<Describe> = [Base(1), Derived(2)]
    for (d in ds) { println(d.describe()) }
    println(Pair<Int64>(3, 4).show() + Pair<String>("x", "y").show())
    for (n in 1..=4) { println(risky(n)) }
    let k = 10
    let add = { x: Int64 => x + k }
    add(5); println(add(7))
    println(fold<Int64>([1, 2, 3, 4], { a, b => a * b }))
    println("${sqrt(2.0)} ${UInt8(200) - 100} ${Int32(-7) >> 1} ${Float32(0.1)} ${r'é'}")
    let sb = StringBuilder(); for (w in "a b c".split(" ")) { sb.append(w); sb.append("-") }
    println(sb.toString())
    let f = spawn { => 21 * 2 }; println(f.get())
    return 0
}
