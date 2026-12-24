package lib
import std.collection.*
import std.sort.*

public class RF<T> {
    private var data: ArrayList<T> = ArrayList<T>()
    private var n: Int64 = 0
    @Frozen
    public init() {}
    public func sortBy(c: (T, T) -> Ordering, stable!: Bool = false): Unit { sort(data, by: c, stable: stable) }
    @Frozen
    public func iterator(): Iterator<T> { data.iterator() }
    public func add(k!: Int64 = 40): Int64 { n += k; n }
    @Frozen
    public func addFrozen(k!: Int64 = 2): Int64 { n += k; n }
}
