interface Q1 { prop p: Int64 @local? { get() { 1 } } }
interface Q2 { prop p: Int64 @local? { get() { 2 } } }
class N <: Q1 & Q2 {}
main() { 0 }
