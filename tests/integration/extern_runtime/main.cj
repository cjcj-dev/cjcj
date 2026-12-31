// Compile with -O2 --lto=full --dy-std --experimental --enable-local-mode.
var trace = ""
var stored: Any = ()

class Runtime <: ForeignRuntime<Runtime> {
    public static func toExtern<V>(value: V): Extern<Runtime> {
        trace += "convert "
        Extern<Runtime>(value)
    }

    public static func fromExtern<V>(handle: Extern<Runtime>): V {
        (Extern<Runtime>.getPayload(handle) as V).getOrThrow()
    }

    public static func indexedAccess(handle: Extern<Runtime>, index: Any): Extern<Runtime> {
        trace += "read "
        Extern<Runtime>(stored)
    }

    // A better overload for a normal call must not shadow the ForeignRuntime implementation.
    public static func indexedAccess(handle: Extern<Runtime>, index: String): Extern<Runtime> {
        throw Exception("wrong overload")
    }

    public static func indexedUpdate(handle: Extern<Runtime>, index: Any, value: Any): Unit {
        trace += "write "
        stored = value
    }

    public static func memberAccess(handle: Extern<Runtime>, field: String): Extern<Runtime> {
        trace += field + " "
        handle
    }

    public static func memberUpdate(handle: Extern<Runtime>, field: String, value: Any): Unit {
        trace += field + "= "
        stored = value
    }

    public static func functionCall(handle: Extern<Runtime>, args: Array<Any>): Extern<Runtime> {
        trace += "call${args.size} "
        Extern<Runtime>(args[0])
    }
}

func read<T>(handle: Extern<T>, name: String): Extern<T> where T <: ForeignRuntime<T> {
    handle[name]
}

func receiver(handle: Extern<Runtime>): Extern<Runtime> {
    trace += "base "
    handle
}

func index(): String {
    trace += "index "
    "k"
}

func assignedValue(): Int64 {
    trace += "value "
    42
}

class Table {
    public operator func [](key: Extern<Runtime>): Int64 { 2 }
    public operator func [](key: Extern<Runtime>, value!: Int64): Unit {
        if (value != 3) { throw Exception("wrong update") }
    }
}

func check(instance: Any, name: String, value: Any): Unit {
    let handle: Extern<Runtime> = instance
    handle[name] = value
    let member: Extern<Runtime> = handle[name]
    if (Runtime.fromExtern<Int64>(member) != 42) { throw Exception("index payload") }
    handle.x = 3
    if (Runtime.fromExtern<Int64>(read(handle, name)) != 3) { throw Exception("member payload") }
    let result = handle.f(5, "text")
    if (Runtime.fromExtern<Int64>(result) != 5) { throw Exception("call payload") }
    receiver(handle)[index()] = assignedValue()
    receiver(handle).x = assignedValue()
    receiver(handle)[index()] += 1
    let table = Table()
    table[index()] += 1
}

main() {
    check("instance", "key", 42)
    let expected = "convert write read x= read f call2 value base index write value base x= " +
        "base index read + call1 write index convert convert "
    if (trace != expected) {
        throw Exception(trace)
    }
}
