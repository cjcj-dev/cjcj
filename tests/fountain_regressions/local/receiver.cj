class Receiver {
    demode let localCtor: Bool
    public exclave init(this @local!, x: String @local?) { localCtor = true }
    public init(x: String @local?) { localCtor = false }
    public func usedLocalCtor(this @local?): Bool { localCtor }
}

func check(x: String @local?): Bool {
    let explicit = Receiver(x) @local!
    let typed: Receiver = Receiver(x)
    return !Receiver(x).usedLocalCtor() && explicit.usedLocalCtor() && !typed.usedLocalCtor()
}

main(): Int64 { if (check("x")) { 0 } else { 1 } }
