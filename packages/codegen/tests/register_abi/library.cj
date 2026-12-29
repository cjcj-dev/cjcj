package shapes

public struct Result {
    public let x: Int64
    public let y: Int64
    public init(x: Int64, y: Int64) { this.x = x; this.y = y }
}

public interface Transform {
    func change(p: Result): Result
}

public open class Service <: Transform {
    public open func change(p: Result): Result { Result(p.y, p.x) }
    public func sum(x: Int64, y: Int64): Int64 { x + y }
    public func label(i: Int64): String { "item-${i}" }
}

public class Derived <: Service {
    public override func change(p: Result): Result { Result(p.x + 1, p.y - 1) }
}

public func throughInterface(t: Transform, p: Result): Result { t.change(p) }
