// Local mode: K and P are unrelated modal defaults; Aa, Mm and Zz inherit both and override foo. Supers merge in name
// order, so the overriding interface is met before (Aa), between (Mm) and after (Zz) the pair it settles. Every type
// listing one of them next to K and P has exactly that override, also when called through K or P.
interface K { func foo(this @local?): Int64 { 1 } }
interface P { func foo(this @local?): Int64 { 2 } }
interface Aa <: K & P { func foo(this @local?): Int64 { 10 } }
interface Mm <: P & K { func foo(this @local?): Int64 { 20 } }
interface Zz <: K & P { func foo(this @local?): Int64 { 30 } }

class S1 <: K & P & Aa {}
class S2 <: K & P & Mm {}
class S3 <: K & P & Zz {}
class C1 <: Aa & K {}
class C2 <: P & Mm {}
class C3 <: Zz & P & K {}
interface D1 <: K & P & Aa {}
interface D2 <: Mm & K & P {}
interface D3 <: K & P & Zz {}
class E1 <: D1 & P {}
class E2 <: K & D2 {}
class E3 {}
extend E3 <: K & D3 & P {}
// D3 is unrelated to Mm: the struct settles the two overrides itself.
class F <: D3 & Mm { public func foo(this @local?): Int64 { 40 } }

// The overriding interface comes from the superclass, or joins a superclass that has only K's default.
open class B1 <: K & Zz {}
class G1 <: B1 & P {}
open class B2 <: K {}
class G2 <: B2 & K & P & Zz {}
// Value types and properties.
struct V <: K & P & Zz {}
interface Kp { prop q: Int64 @local? { get() { 1 } } }
interface Pp { prop q: Int64 @local? { get() { 2 } } }
interface Zp <: Kp & Pp { prop q: Int64 @local? { get() { 3 } } }
struct W <: Kp & Pp & Zp {}

func value(v: V @local?, w: W @local?): String { "${v.foo()} ${w.q}" }
func direct(a: S1 @local?, b: S2 @local?, c: S3 @local?): String { "${a.foo()} ${b.foo()} ${c.foo()}" }
func viaK<T>(x: T @local?): Int64 where T <: K { x.foo() }
func viaP<T>(x: T @local?): Int64 where T <: P { x.foo() }
func both<T>(x: T @local?): String where T <: K & P { "${viaK<T>(x)}/${viaP<T>(x)}" }

main(): Int64 {
    let r = "${direct(S1(), S2(), S3())} ${both(S1())} ${both(S2())} ${both(S3())} ${both(C1())} ${both(C2())} ${both(C3())} " +
        "${both(E1())} ${both(E2())} ${both(E3())} ${both(F())} " +
        "${both(G1())} ${both(G2())} ${value(V(), W())}"
    println(r)
    if (r == "10 20 30 10/10 20/20 30/30 10/10 20/20 30/30 10/10 20/20 30/30 40/40 30/30 30/30 30 3") { 0 } else { 4 }
}
