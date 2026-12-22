class R {}
open class B { public open func f(): R { R() } }
class C <: B { public override func f(): R @local? { R() } }
main() { 0 }
