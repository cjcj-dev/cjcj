interface Addable<T> {
    operator func +(rhs: T): T
}
extend Int64 <: Addable<Int64> {}
func sum<T>(x: T, y: T): T where T <: Addable<T> {
    var result = x
    result += y
    result
}
main() { println(sum(20, 22)) }
