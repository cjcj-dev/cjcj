package builder
public class Builder<T> {
    public var first: T
    public var last: Int64
    public init(first: T, last: Int64) { this.first = first; this.last = last }
}
