package interfaces
@JS[global] public foreign interface Gauge {
    func level(): Int32
    func label(prefix: String): String
    func compare(other: Gauge): Int32
    prop limit: Int32
}
@JS[global] foreign func drain(gauge: Gauge): Int32
@JS[module: "./host.mjs"] public foreign interface Reader {
    func read(): Int32
    func readBoth(other: Reader): Int32
}
@JS[module: "./host.mjs"] foreign func readTwice(reader: Reader): Int32
@JS[module: "./host.mjs"] foreign func getReader(): Reader

func total(gauge: Gauge): Int32 { gauge.level() + gauge.limit }
@JSExport public func inspect(gauge: Gauge): Int32 { total(gauge) }
@JSExport public func describe(gauge: Gauge, prefix: String): String { gauge.label(prefix) }
@JSExport public func forward(gauge: Gauge): Int32 { drain(gauge) }
@JSExport public func compare(left: Gauge, right: Gauge): Int32 { left.compare(right) }
@JSExport public func readAll(reader: Reader): Int32 { readTwice(reader) + reader.read() }
@JSExport public func readPair(reader: Reader): Int32 { reader.readBoth(getReader()) }
