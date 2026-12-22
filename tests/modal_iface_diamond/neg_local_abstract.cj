// Negative control (local mode): the abstract foo of Zz, merged last, does not settle the defaults of K and P.
interface K { func foo(this @local?): Int64 { 1 } }
interface P { func foo(this @local?): Int64 { 2 } }
interface Zz { func foo(this @local?): Int64 }
struct S <: K & P & Zz {}

main(): Int64 { 0 }
