package sample

@Annotation
public class Marker { public const init() {} }

func first(n: Int64) { println(n) }
func second(b: Bool) { println(b) }
func third(msg: String, b: Bool) {
    println(msg)
    println(b)
}

@Marker
func work(): Unit { println("original") }

main() { work() }
