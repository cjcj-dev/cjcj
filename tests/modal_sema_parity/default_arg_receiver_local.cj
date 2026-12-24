// output: 9 3 14 8 6 2 7
class A {
    var x = 4
    func t(this @local?, n!: Int64 = 9): Int64 { n }
    func own(this @local?, n!: Int64 = x + 10): Int64 { n }
    func implicit(this @local?): Int64 { t(n: 1) + t() - 2 }
}
struct S {
    let label = "s"
    func t(this @local?, n!: Int64 = 6): Int64 { n }
}
class G<T> {
    func t(this @local?, n!: Int64 = 2): Int64 { n }
}
extend A {
    func e(this @local?, n!: Int64 = 7): Int64 { n }
}
main() {
    let a = A()
    println("${a.t()} ${a.t(n: 3)} ${a.own()} ${a.implicit()} ${S().t()} ${G<String>().t()} ${a.e()}")
}
