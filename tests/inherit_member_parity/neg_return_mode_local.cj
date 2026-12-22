class R {}
interface I { func f(): R }
class C <: I { public func f(): R @local! { throw Exception() } }
main() { 0 }
