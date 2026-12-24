package demo
@JS[global] foreign func parseInt(text: String): Int32
@JS[global: "Math"] foreign func hypot(a: Float64, b: Float64): Float64
@JS[global: "hostApi.counter"] foreign func next(): Int32
@JS[global: "hostApi.counter"] foreign var total: Int32
@JS[global: "hostApi.counter", property, name: "label"] foreign func readLabel(): String
@JS[global: "hostApi.counter", getter, name: "total"] foreign func getTotal(): Int32
@JS[global: "hostApi.counter", setter, name: "total"] foreign func setTotal(n: Int32): Unit
@JS[global] public foreign class HostBox {
    public init(n: Int32)
    public mut prop n: Int32
    @JS[getter, name: "size"] public func getSize(): Int32
    @JS[setter, name: "size"] public func setSize(n: Int32): Unit
    public static func sum(a: Int32, b: Int32): Int32
}
@JS[global: "hostApi", getter, name: "box"] foreign func currentBox(): HostBox
@JSExport public func parse(text: String): Int32 { parseInt(text) }
@JSExport public func distance(a: Float64, b: Float64): Float64 { hypot(a, b) }
@JSExport public func advance(): Int32 { next() }
@JSExport public func label(): String { readLabel() }
@JSExport public func bump(n: Int32): Int32 {
    total = total + n
    setTotal(getTotal() * 2)
    total
}
@JSExport public func boxes(n: Int32): Int32 {
    let box = HostBox(n)
    box.setSize(box.getSize() + 1)
    box.n = HostBox.sum(box.n, 3)
    box.n + currentBox().getSize()
}
