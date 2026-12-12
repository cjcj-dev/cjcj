package private_properties

public class Box<T> {
    private var seed: Int64

    public init(_: T, seed: Int64) { this.seed = seed }

    private mut prop big: Int64 {
        get() {
            var n = seed
            n += 1
            n += 2
            n += 3
            n += 4
            n += 5
            n += 6
            n += 7
            n += 8
            n += 9
            n += 10
            n += 11
            n += 12
            n += 13
            n += 14
            n += 15
            n += 16
            n
        }
        set(value) { seed = value }
    }

    private prop tiny: Int64 { get() { seed + 1 } }

    public func readBig(): Int64 { big }
    public func writeBig(value: Int64): Unit { big = value }
    public func readTiny(): Int64 { tiny }
}
