// output: 4 4 4 4 8 6
class A {
    var x = 4
    func get(this @local?): Int64 { x }
    func explicit(this @local?): Int64 { let g = { => this.x }; g() }
    func field(this @local?): Int64 { let g = { => x }; g() }
    func call(this @local?): Int64 { let g = { => get() }; g() }
    func nested(this @local?): Int64 { let g = { => let h = { => this.x }; h() }; g() }
    func plain(): () -> Int64 { { => x + get() } }
}
struct S {
    let label = "s"
    let x = 6
    func v(this @local?): Int64 { let g = { => x }; g() }
}
main() {
    let a = A()
    println("${a.explicit()} ${a.field()} ${a.call()} ${a.nested()} ${a.plain()()} ${S().v()}")
}
