// Build separately so -O2 exercises dynamic TypeInfo lookups in these bodies.
package tlab

import std.runtime.*

public class Cell<T> {
    public Cell(public let value: T) {}
}

enum Tagged<T> { | Empty | Payload(Int64, T) }

func repeat<T>(x: T, n: Int64): Array<T> {
    Array<T>(n, repeat: x)
}

public func check<T>(x: T, n: Int64, valid: (T) -> Bool) {
    let cell = Cell<T>(x)
    let xs = repeat(x, n)
    let tag: ?Tagged<Cell<T>> = Some(Payload(n, cell))
    gc(heavy: true)
    match (tag) {
        case Some(Payload(k, c)) =>
            if (k != n || !valid(c.value)) { throw Exception("tagged payload") }
        case _ => throw Exception("missing payload")
    }
    if (xs.size != n) { throw Exception("length") }
    for (v in xs) {
        if (!valid(v)) { throw Exception("array payload") }
    }
}

// Each allocation escapes to a ring, with the next batch overwriting it.
public func objects<T>(x: T, count: Int64, valid: (T) -> Bool): Cell<T> {
    let ring = Array<Cell<T>>(256, repeat: Cell<T>(x))
    for (i in 0..count) { ring[i % 256] = Cell<T>(x) }
    for (i in 0..ring.size) {
        if (!valid(ring[i].value)) { throw Exception("object ring payload") }
        if (i > 0 && refEq(ring[i], ring[i - 1])) { throw Exception("object identity") }
    }
    ring[0]
}

public func arrays<T>(x: T, count: Int64, valid: (T) -> Bool): Array<T> {
    let ring = Array<Array<T>>(256, repeat: repeat(x, 1))
    for (i in 0..count) { ring[i % 256] = repeat(x, 1 + i % 4) }
    for (i in 0..ring.size) {
        if (ring[i].size != 1 + i % 4) { throw Exception("array ring length") }
        for (v in ring[i]) {
            if (!valid(v)) { throw Exception("array ring payload") }
        }
    }
    ring[0]
}
