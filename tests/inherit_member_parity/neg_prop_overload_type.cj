// Overloads by mode must share the data type.
interface I { prop x: Int64 @local? { get() { 7 } } }
class C <: I { public prop x: String { get() { "" } } }
main() { 0 }
