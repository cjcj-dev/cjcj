// Interfaces cannot be extended, so the declared supers of an interface are all of them.
interface A { func f(this @local?): Int64 { 1 } }
interface G {}
extend G <: A {}
main() { 0 }
