// `R @local!` and `R` have no common sub-mode: neither implementation satisfies both supers.
class R {}
interface I1 { func f(): R @local! }
interface I2 { func f(): R }
class C <: I1 & I2 { public func f(): R { R() } }
class D <: I1 & I2 { public func f(): R @local! { throw Exception() } }
main() { 0 }
