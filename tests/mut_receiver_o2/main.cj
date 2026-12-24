// A mut function gets a pointer to the receiver itself. The receiver can also
// be reached through a global variable or a class field, so a read after a write
// through the other path must see the new value.
// The functions are recursive so that they are not inlined into main: inlining
// replaces the receiver parameter with the variable and hides the problem.
var global = S()
let box = Box()

struct S {
    var a: Int64 = 0
    var b: Int64 = 0

    mut func pokeGlobal(depth: Int64): Int64 {
        if (depth > 0) {
            return pokeGlobal(depth - 1) + b
        }
        global.a = 1
        a = 7
        global.a
    }

    mut func readThis(depth: Int64): Int64 {
        if (depth > 0) {
            return readThis(depth - 1) + b
        }
        a = 1
        global.a = 9
        a
    }

    mut func pokeField(other: Box, depth: Int64): Int64 {
        if (depth > 0) {
            return pokeField(other, depth - 1) + b
        }
        other.s.a = 1
        a = 7
        other.s.a
    }

    mut func readThisField(other: Box, depth: Int64): Int64 {
        if (depth > 0) {
            return readThisField(other, depth - 1) + b
        }
        a = 1
        other.s.a = 9
        a
    }
}

class Box {
    var s = S()
}

main() {
    println("global write: ${global.pokeGlobal(2)}")
    println("global read: ${global.readThis(2)}")
    println("global value: ${global.a}")
    println("field write: ${box.s.pokeField(box, 2)}")
    println("field read: ${box.s.readThisField(box, 2)}")
    println("field value: ${box.s.a}")
}
