// Two supers disagree on the type of x.
interface I1 { prop x: Int64 }
interface I2 { prop x: String }
abstract class C <: I1 & I2 {}
main() { 0 }
