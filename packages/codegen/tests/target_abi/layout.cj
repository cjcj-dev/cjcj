package layout

public interface Scored {
    func score(): Int64
}

public class Item <: Scored {
    public let value: Int64
    public init(value: Int64) { this.value = value }
    public func score(): Int64 { value }
}

public enum Maybe { Present(Item) | Missing }

public struct Entry {
    public let item: Item
    public init(item: Item) { this.item = item }
}

public class Store {
    public var entry: Entry
    public init(entry: Entry) { this.entry = entry }
}

public func lookup(index: Int64, value: Item): Maybe {
    let items: VArray<Int64, $3> = [1, value.score(), 3]
    let store = Store(Entry(Item(items[index])))
    let erased: Any = store.entry.item
    if (let Some(scored) <- (erased as Scored) && scored.score() == 37) {
        return Present(store.entry.item)
    }
    return Missing
}

public unsafe func advance(p: CPointer<Int32>, index: Int64): Int32 {
    (p + index).read()
}

public func suffix(s: String): Bool { s.endsWith("abc") }

main(): Int64 {
    match (lookup(1, Item(37))) {
        case Present(item) => println(item.score())
        case Missing => return 1
    }
    return 0
}
