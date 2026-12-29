import shapes.*
import std.reflect.*
import std.runtime.*

main() {
    let p = Result(4, 9)
    let service = Service()
    let method = TypeInfo.of<Service>().getInstanceFunction("sum", [TypeInfo.of<Int64>(), TypeInfo.of<Int64>()])
    let total = (method.apply(service, [p.x, p.y]) as Int64).getOrThrow()
    let change = TypeInfo.of<Service>().getInstanceFunction("change", [TypeInfo.of<Result>()])
    let result = service.change(p)
    let label = TypeInfo.of<Service>().getInstanceFunction("label", [TypeInfo.of<Int64>()])
    let text = service.label(42)
    let derived: Service = Derived()
    let fn = derived.change
    let a = throughInterface(derived, p)
    let b = fn(p)
    gc(heavy: true)
    if (total != 13 || label.returnType != TypeInfo.of<String>() || change.returnType != TypeInfo.of<Result>() ||
        result.x != 9 || result.y != 4 || text != "item-42" ||
        a.x != 5 || a.y != 8 || b.x != 5 || b.y != 8) { throw IllegalStateException("ABI") }
    println("ok")
}
