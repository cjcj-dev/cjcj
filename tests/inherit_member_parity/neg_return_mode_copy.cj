// Copy types do not erase the mode in override checks.
interface I { func f(): Int64 }
class C <: I { public func f(): Int64 @local! { 1 } }
main() { 0 }
