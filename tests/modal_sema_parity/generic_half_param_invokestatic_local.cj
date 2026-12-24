// output: 10
interface I {
    static func sf<T>(p: T @local?): Int64 { 5 }
}
class Impl <: I {}
func callStatic<U>(o: Option<Int64>, s: String): Int64 where U <: I { U.sf(o) + U.sf(s) }
main() {
    println(callStatic<Impl>(Some(3), "abc"))
}
