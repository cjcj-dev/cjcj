// Bad and Xad leave the conflict of A1 and A2 open; Good settles it for every type that lists it, in either name order.
interface A1 { func f(this @local?): Int64 { 1 } }
interface A2 { func f(this @local?): Int64 { 2 } }
interface Good <: A1 & A2 { func f(this @local?): Int64 { 3 } }
interface Bad <: A1 & A2 {}
class Comb <: Good & Bad {}
interface CombI <: Bad & Good {}
main() { 0 }
