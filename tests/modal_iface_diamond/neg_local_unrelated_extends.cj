// Negative control (local mode): unrelated extends contribute K's and P's modal defaults, so each extend conflicts with the
// other as for plain members. The third extend, whose interface overrides both, does not make the first two valid.
interface K { func foo(this @local?): Int64 { 1 } }
interface P { func foo(this @local?): Int64 { 2 } }
interface Zz <: K & P { func foo(this @local?): Int64 { 3 } }
struct S {}
extend S <: K {}
extend S <: P {}
extend S <: Zz {}

main(): Int64 { 0 }
