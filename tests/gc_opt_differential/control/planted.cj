// Behaves differently only where the runner passes --cfg plant=KIND.
var status = 0

@When[plant == "stdout"]
func planted(): Unit { println("planted") }
@When[plant == "stderr"]
func planted(): Unit { eprintln("planted") }
@When[plant == "exit"]
func planted(): Unit { status = 7 }
@When[plant == "throw"]
func planted(): Unit { throw Exception("planted") }
@When[plant == "hang"]
func planted(): Unit { while (true) {} }
@When[plant == "build"]
func planted(): Unit { missing() }
@When[plant == "none"]
func planted(): Unit {}

main(): Int64 {
    println("before")
    planted()
    println("after")
    status
}
