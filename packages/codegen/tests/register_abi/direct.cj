import std.runtime.*

private struct Point {
    let x: Int64
    let y: Int64
    init(x: Int64, y: Int64) { this.x = x; this.y = y }
    func shift(d: Int64): Point { Point(x + d, y - d) }
    static func origin(): Point { Point(0, 0) }
}

private struct Duo<T> {
    let x: T
    let y: T
    init(x: T, y: T) { this.x = x; this.y = y }
}

private func relay<T>(v: T): T { v }

private interface Mapper {
    func map(p: Point): Point
}

public class Visible {
    public func preview(i: Int64): Option<Int64> { Some(i) }
}

private class Worker <: Mapper {
    public func map(p: Point): Point { p.shift(3) }
    func escaped(p: Point): Point { p.shift(1) }
    func offset(p: Point): Point { p.shift(7) }
    func checked(i: Int64): Option<Int64> {
        if (i < 0) { throw IllegalArgumentException("negative") }
        Some(i)
    }
    func swapped(p: Duo<Int64>): Duo<Int64> { Duo(p.y, p.x) }
    func text(i: Int64): String { "iteration-${i}" }
    func values(i: Int64): Array<Int64> { [i, i + 1] }
    func optional(i: Int64): Option<String> {
        if (i % 2 == 0) { Some(text(i)) } else { None }
    }
    func objects(): Duo<Worker> { Duo(this, Worker()) }
    func object(): Option<Worker> { Some(Worker()) }
}

main() {
    if (Visible().preview(13).getOrThrow() != 13) { throw IllegalStateException("preview") }
    let worker = Worker()
    let point = relay<Point>(worker.offset(Point.origin()))
    let mapper: Mapper = worker
    let indirect = worker.escaped
    if (mapper.map(point).x != 10 || worker.map(point).y != -10 ||
        indirect(point).x != 8 || worker.escaped(point).y != -8) {
        throw IllegalStateException("indirect")
    }
    let duo = worker.swapped(Duo(point.x, point.y))
    if (duo.x != -7 || duo.y != 7) { throw IllegalStateException("pair") }
    try {
        if (worker.checked(42).getOrThrow() != 42) { throw IllegalStateException("invoke") }
        worker.checked(-1)
        throw IllegalStateException("missing exception")
    } catch (_: IllegalArgumentException) {}
    for (i in 0..32) {
        let s = worker.text(i)
        let a = worker.values(i)
        let opt = worker.optional(i)
        let obj = worker.object()
        let pair = worker.objects()
        gc(heavy: true)
        if (s != "iteration-${i}" || a[0] != i || a[1] != i + 1 ||
            (opt ?? "") != (if (i % 2 == 0) { s } else { "" }) ||
            pair.x.text(i) != s || pair.y.text(i) != s ||
            obj.getOrThrow().text(i) != s) { throw IllegalStateException("root") }
    }
    println("ok")
}
