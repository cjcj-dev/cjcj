interface Shape {
    func area(): Int64
}

struct Rect <: Shape {
    let w: Int64
    let h: Int64
    init(w: Int64, h: Int64) {
        this.w = w
        this.h = h
    }
    public func area(): Int64 { w * h }
}

class Disc <: Shape {
    let r: Int64
    init(r: Int64) { this.r = r }
    public func area(): Int64 { r * 3 }
}

class Scale {
    let k: Int64 = 2
    func of<T>(x: T): Int64 where T <: Shape { x.area() * k }
    static func pick<T>(first: Bool, a: T, b: T): T { if (first) { a } else { b } }
}

func total<T>(x: T, n: Int64): Int64 where T <: Shape {
    if (n == 0) { 0 } else { x.area() + total<T>(x, n - 1) }
}

func id<T>(x: T): T { x }

func apply<T, U>(x: T, f: (T) -> U): U { f(x) }

main(): Int64 {
    println(total<Rect>(Rect(3, 4), 5))
    println(total<Disc>(Disc(7), 2))
    println(id<Float64>(2.5))
    println(id<Int8>(-5))
    println(id<String>("abc"))
    println(Scale().of<Rect>(Rect(2, 5)))
    println(Scale.pick<Int64>(false, 1, 123456789012))
    println(apply<Int64, Float64>(7, {x => Float64(x) * 1.5}))
    println(0.0078125)
    println(0.1234565)
    let shape: Shape = Rect(2, 2)
    println(total<Shape>(shape, 3))
    0
}
