// Negative control (local mode): Aa overrides only K's modal default, so P's still conflicts with it wherever Aa sorts.
interface K { func foo(this @local?): Int64 { 1 } }
interface P { func foo(this @local?): Int64 { 2 } }
interface Aa <: K { func foo(this @local?): Int64 { 3 } }
interface Bad <: K & P & Aa {}

main(): Int64 { 0 }
