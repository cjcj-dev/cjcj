package waveinline

private var offset: Int64 = 7

private func bias(n: Int64): Int64 {
    n + offset
}

public func step(n: Int64): Int64 {
    bias(n)
}

public struct Handle<T> {
    private let value: T
    internal init(value: T) {
        this.value = value
    }
    public prop item: T {
        get() { value }
    }
    public func map<U>(f: (T) -> U): U {
        f(value)
    }
}

@Frozen
public func acquire<T>(value: T): Handle<T> {
    Handle<T>(value)
}

public struct CallbackPair<T> {
    public let total: Int64
    public init(value: T, callback: (T) -> Int64) {
        this.total = callback(value) + callback(value)
    }
}

public func captured(value: Int64): Int64 {
    let twice = { other: Int64 => value + other }
    twice(value)
}

public func escaping(value: Int64): () -> Int64 {
    { => value }
}

public interface Adjust {
    func apply(value: Int64): Int64
}

public class ConcreteAdjust <: Adjust {
    public func apply(value: Int64): Int64 {
        value * 3 + 2
    }
}

public class Countdown <: Iterator<Int64> {
    private let stride: Int64 = Int64(acquire(Int16(one())).item)
    private var left: Int64
    public init(left: Int64) {
        this.left = left
    }
    public override func next(): Option<Int64> {
        if (left == 0) { return None }
        left -= stride
        Some(left)
    }
}

private func one(): Int64 {
    1
}
