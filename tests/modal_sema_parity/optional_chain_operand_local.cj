// output: 4 5
class A { var x = 4 }
func read(b: ?A @local?): Int64 { b?.x ?? 5 }
main() { println("${read(A())} ${read(None)}") }
