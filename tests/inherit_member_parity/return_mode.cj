// An override may return a mode that is a sub-mode of the inherited one.
class R { let n: Int64 = 9 }
interface I {
    func f(): R @local?
    func g(): R @local!
    func h(): R @local?
}
class C <: I {
    public func f(): R { R() }
    public func g(): R @local! { throw Exception() }
    public func h(): R @local! { throw Exception() }
}
interface J1 { func f(): R @local? }
interface J2 { func f(): R }
class K <: J1 & J2 { public func f(): R { R() } }
class L <: J2 & J1 { public func f(): R { R() } }
main() {
    println("${C().f().n} ${K().f().n} ${L().f().n}")
    0
}
