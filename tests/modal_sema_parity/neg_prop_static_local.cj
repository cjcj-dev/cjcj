// expect: 'v' is non-static member, cannot be accessed by static function 'm'
class C {
    prop v: Int64 @local! { get() { 1 } }
    static func m(): Int64 { v }
}
main(): Int64 { C.m() }
