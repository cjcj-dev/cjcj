// output: 5 5 5
struct Wrap<T> {
    let x: T
    init(x: T) { this.x = x }
}
func fOpt<T>(p: Option<T> @local?): Int64 { 5 }
func fWrap<T>(p: Wrap<T> @local?): Int64 { 5 }
func fTup<T>(p: (T, String) @local?): Int64 { 5 }
func passOpt(o: Option<Int64>): Int64 { fOpt(o) }
func passWrap(w: Wrap<String>): Int64 { fWrap(w) }
func passTup(t: (Int64, String)): Int64 { fTup(t) }
main() {
    println("${passOpt(Some(3))} ${passWrap(Wrap<String>("a"))} ${passTup((1, "a"))}")
}
