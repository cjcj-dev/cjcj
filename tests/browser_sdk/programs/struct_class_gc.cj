interface Shape {
    func area(): Float64
}

struct Point {
    let x: Int64
    let y: Int64
    init(x: Int64, y: Int64) { this.x = x; this.y = y }
    func manhattan(): Int64 { x + y }
}

class Rect <: Shape {
    let w: Float64
    let h: Float64
    init(w: Float64, h: Float64) { this.w = w; this.h = h }
    public func area(): Float64 { w * h }
}

class Node {
    var next: Option<Node> = None
    let value: Int64
    init(value: Int64) { this.value = value }
}

main() {
    let p = Point(3, 4)
    println("manhattan=${p.manhattan()}")
    let s: Shape = Rect(2.5, 4.0)
    println("area=${s.area()}")
    // allocate lots of short-lived objects to force the collector to run
    var total: Int64 = 0
    for (i in 0..200000) {
        let n = Node(i)
        n.next = Node(i + 1)
        if (let Some(m) <- n.next) { total += m.value - n.value }
    }
    println("gc_total=${total}")
}
