// output: 3
enum T { L | N(T, Int64) }
func sum(t: T @local?): Int64 {
    match (t) {
        case L => 0
        case N(l, v) => sum(l) + v
    }
}
main() {
    let t: T @local! = N(N(L, 1), 2)
    println(sum(t))
}
