// output: 5 5 5
struct Wrap<T> {
    var x: T
    init(x: T) { this.x = x }
    mut func bump(this @local?): Int64 { 5 }
}
struct S {
    var v: Int64
    init(v: Int64) { this.v = v }
    func pass(): Int64 { f(this) }
}
func f<T>(p: T @local?): Int64 { 5 }
func callMut(w0: Wrap<String>): Int64 {
    var w = w0
    w.bump()
}
func passVar(x: S): Int64 {
    var s = x
    f(s)
}
main() {
    let s = S(1)
    println("${callMut(Wrap<String>("a"))} ${passVar(s)} ${s.pass()}")
}
