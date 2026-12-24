// Negative control: plain members keep the upstream rule, an override in a sub-interface listed with its super conflicts.
interface K { func foo(): Int64 { 1 } }
interface P { func foo(): Int64 { 2 } }
interface Zz <: K & P { func foo(): Int64 { 3 } }
struct S <: K & P & Zz {}

main(): Int64 { 0 }
