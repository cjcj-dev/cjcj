// Negative control (local mode): Zz overrides only K's modal default, so P's still conflicts with it wherever Zz sorts.
interface K { func foo(this @local?): Int64 { 1 } }
interface P { func foo(this @local?): Int64 { 2 } }
interface Zz <: K { func foo(this @local?): Int64 { 3 } }
interface Bad <: K & P & Zz {}

main(): Int64 { 0 }
