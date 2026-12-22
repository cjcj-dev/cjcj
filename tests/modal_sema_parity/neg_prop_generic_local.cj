// expect: no matching prop accessor for call 'v'
interface I {
    prop v: Int64 @local! { get() { 1 } }
}
func f<T>(x: T): Int64 where T <: I { x.v }
main(): Int64 { 0 }
