// output: 5 5 5 5 5 5
class C {
    func m<T>(p: T @local?): Int64 { 5 }
    static func s<T>(p: T @local?): Int64 { 5 }
}
class G<T> {
    func m(p: T @local?): Int64 { 5 }
}
func f<T>(p: T @local?): Int64 { 5 }
main() {
    println("${f(Some(3))} ${f("abc")} ${f((1, "a"))} ${C().m(Some(3))} ${C.s("abc")} ${G<String>().m("abc")}")
}
