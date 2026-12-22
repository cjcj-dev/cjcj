// Property defaults settle like function defaults.
interface Q1 { prop p: Int64 @local? { get() { 1 } } }
interface Q2 { prop p: Int64 @local? { get() { 2 } } }
interface Good <: Q1 & Q2 { prop p: Int64 @local? { get() { 3 } } }
class A <: Q1 & Q2 & Good {}
class B <: Q1 & Q2 { public prop p: Int64 @local? { get() { 4 } } }
func read(q: Q1 @local?): Int64 { q.p }
main() {
    println("${read(A())} ${read(B())}")
    0
}
