package demo
@JS[module: "./host.mjs"] public foreign class Box {
    public init(n: Int32)
    public mut prop n: Int32
    public func add(n: Int32): Int32
    public static func twice(x: Int32): Int32
}
@JS[module: "./host.mjs"] public foreign interface Reader {
    func read(): Int32
}
@JS[module: "./host.mjs"] foreign func getReader(): Reader
@JS[module: "./host.mjs", async: true] foreign func ask(n: Int32): Int32
@JSExport[async: true] public func query(n: Int32): Int32 { ask(n) }
@JS[module: "./host.mjs", async: true] foreign func fetchText(url: String): String
@JSExport[async: true] public func queryText(url: String): String { fetchText(url) }
@JSExport public func hostRoundTrip(n: Int32): Int32 {
    let box = Box(n)
    box.n = Box.twice(box.n)
    box.add(getReader().read())
}
@JSExport public struct Point {
    public let x: Int32
    public let y: Int32
    public init(x: Int32, y: Int32) { this.x = x; this.y = y }
}
@JSExport public func swap(p: Point): Point { Point(p.y, p.x) }
@JSExport public func echoText(v: String): String { v }
@JSExport public func echoBytes(v: Array<UInt8>): Array<UInt8> { v }
@JSExport public func optional(v: Option<Int32>): Option<Int32> { v }
@JSExport public func identityReader(reader: Reader): Reader { reader }
@JS[module: "./host.mjs"] foreign func reverseText(value: String): String
@JSExport public func fromHost(value: String): String { reverseText(value) }
@JSExport public struct Meter {
    public var value: Int32
    public init(n: Int32) { this.value = n }
    public mut func advance(n: Int32): Int32 { value += n; value }
}
@JSExport public func optionalPoint(v: Option<Point>): Option<Point> { v }
@JSExport public func optionalMeter(v: Option<Meter>): Option<Meter> { v }
@JSExport public func optionalReader(v: Option<Reader>): Option<Reader> { v }
@JSExport public func optionalText(v: Option<String>): Option<String> { v }
@JS[module: "./host.mjs"] foreign func hostPoint(v: Point): Point
@JSExport public func adjustPoint(v: Point): Point { hostPoint(v) }
