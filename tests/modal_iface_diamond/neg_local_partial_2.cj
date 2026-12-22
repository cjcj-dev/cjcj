// Negative control (local mode): Mm overrides only K's modal default, so P's still conflicts with it wherever Mm sorts.
interface K { func foo(this @local?): Int64 { 1 } }
interface P { func foo(this @local?): Int64 { 2 } }
interface Mm <: K { func foo(this @local?): Int64 { 3 } }
interface Bad <: K & P & Mm {}

main(): Int64 { 0 }
