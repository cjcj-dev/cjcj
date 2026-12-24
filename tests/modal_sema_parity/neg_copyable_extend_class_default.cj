// expect: 'Copyable' can only be used as a struct supertype or a generic upper bound
class M {}
extend M <: Copyable {}
main(): Int64 { 0 }
