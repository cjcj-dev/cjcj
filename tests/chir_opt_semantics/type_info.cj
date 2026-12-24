import std.reflect.*
public class K { public var x: Int64 = 7 }
public func first<T>(exactly: Bool): Bool { exactly && TypeInfo.of<T>().toString() == "Int64" }
public func any<T>(exactly: Bool, v: Any): Bool { exactly && TypeInfo.of(v) == TypeInfo.of<T>() }
public func object<T>(k: K, e: Bool): Bool { e && k.x == 7 && TypeInfo.of<T>().toString() == "Int64" }
public func second<A, B>(e: Bool): String { if (e) { TypeInfo.of<B>().toString() } else { TypeInfo.of<A>().toString() } }
main() { println(first<Int64>(true)); println(any<Int64>(true, 3)); println(object<Int64>(K(), true)); println(second<Bool, String>(true)) }
