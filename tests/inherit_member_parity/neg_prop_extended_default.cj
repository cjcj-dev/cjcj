// The default property is a member of A through the extend, which cannot be overridden.
interface I { prop p: Int64 { get() { 1 } } }
open class A {}
extend A <: I {}
class B <: A { public prop p: Int64 { get() { 2 } } }
main() { 0 }
