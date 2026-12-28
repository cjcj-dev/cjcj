interface I { func f(): Int64 }
open class B<T> { public open func f(): Int64 { 111 } }
extend<T> B<T> <: I where T <: ToString {}
class S <: B<Int64> { public override func f(): Int64 { 222 } }
main(): Int64 {
    let i: I = S()
    println("iface=${i.f()}")
    return 0
}
