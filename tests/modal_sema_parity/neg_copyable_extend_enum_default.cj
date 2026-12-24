// expect: 'Copyable' can only be used as a struct supertype or a generic upper bound
enum M { | A }
extend M <: Copyable {}
main(): Int64 { 0 }
