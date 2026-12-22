// Negative control: a local String still cannot be passed where only a plain String is accepted.
class B {
    public func add(v: Int64): This { this }
    public func add(v: String): This { this }
}

func f(s: String @local!): Unit { B().add(s) }

main(): Int64 { 0 }
