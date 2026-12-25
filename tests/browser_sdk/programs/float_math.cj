import std.math.*

// 64x64 -> high 64 bits using 32-bit limbs (the pattern wide-arithmetic collapses to one instruction)
func mulHigh(a: UInt64, b: UInt64): UInt64 {
    let m: UInt64 = 0xFFFF_FFFF
    let aLo = a & m
    let aHi = a >> 32
    let bLo = b & m
    let bHi = b >> 32
    let t = aHi * bLo + ((aLo * bLo) >> 32)
    let w1 = (t & m) + aLo * bHi
    return aHi * bHi + (t >> 32) + (w1 >> 32)
}

main() {
    let r = sqrt(2.0)
    println("sqrt2=${r}")
    println("pow=${pow(2.0, 10.0)}")
    let f: Float32 = 1.5
    println("f32=${f * 2.0}")
    println("floor=${floor(3.7)} ceil=${ceil(3.2)}")
    var acc = 0.0
    for (i in 1..=100) { acc += 1.0 / Float64(i) }
    println("harmonic=${acc}")
    println("mulhi=${mulHigh(0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF)}")
    println("i64mul=${Int64(3037000499) * Int64(3037000499)}")
}
