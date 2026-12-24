// expect: captured this @local!
class A {
    var x = 4
    func get(this @local?): Int64 { x }
    func v(this @local!): Int64 { let g = { => x }; g() }
}
main() {}
