var trace: Int64 = 0

func mark(digit: Int64) { trace = trace * 10 + digit }
func fail(): Unit { throw Exception("original") }

func directThrow(n: Int64) {
    try {
        for (_ in 0..n) { throw Exception("explicit") }
    } catch (e: Exception) {
        if (e.message == "explicit") { mark(1) }
    }
}

func nestedCall(n: Int64) {
    try {
        for (_ in 0..n) {
            for (_ in 0..n) { fail() }
        }
    } catch (e: Exception) {
        if (e.message == "original") { mark(2) }
    }
}

func unmatched(n: Int64) {
    try {
        for (_ in 0..n) {
            try { fail() } catch (_: IllegalArgumentException) { mark(9) }
        }
    } catch (e: Exception) {
        if (e.message == "original") { mark(3) }
    }
}

func rethrowFinally(n: Int64) {
    try {
        for (_ in 0..n) {
            try { fail() } finally { mark(4) }
        }
    } catch (e: Exception) {
        if (e.message == "original") { mark(5) }
    }
}

func nestedReturn(n: Int64): Int64 {
    try {
        for (i in 0..n) {
            try {
                for (j in 0..n) { return i + j + 40 }
            } finally {
                for (_ in 0..n) { mark(6) }
            }
        }
    } finally { mark(7) }
    return 0
}

// A jump out of a finally clause replaces a pending return or jump, but a pending
// exception still propagates once the clause has run, as in the reference compiler.
func returnInExceptionalFinally(n: Int64): Int64 {
    try { fail() } finally {
        mark(1)
        for (i in 0..n) { return i + 42 }
    }
    return 0
}

func jumps(n: Int64, stop: Bool): Int64 {
    var count: Int64 = 0
    while (count < 2) {
        try {
            for (_ in 0..n) {
                try {
                    if (stop) { break }
                    continue
                } finally { mark(1) }
            }
        } finally { count++ }
    }
    return count
}

func returnOverridesReturn(n: Int64): Int64 {
    try { return n } finally {
        for (i in 0..n) { return i + 42 }
    }
    return 0
}

func jumpInExceptionalFinally(n: Int64, stop: Bool): Int64 {
    var count: Int64 = 0
    while (count < 2) {
        try {
            for (_ in 0..n) { fail() }
        } finally {
            count++
            mark(count)
            if (stop) { break }
            continue
        }
    }
    return count
}

func localJumpInFinally(n: Int64, stop: Bool) {
    try {
        try { fail() } finally {
            for (_ in 0..n) {
                mark(1)
                if (stop) { break }
                continue
            }
        }
    } catch (e: Exception) {
        if (e.message == "original") { mark(2) }
    }
}

func catchBetweenLoops(n: Int64) {
    for (_ in 0..n) {
        try {
            for (_ in 0..n) { fail() }
        } catch (_: Exception) { mark(8) }
    }
}

func catchInMatchArm(n: Int64): Int64 {
    var result: Int64 = 0
    match (n) {
        case 1 =>
            try {
                for (_ in 0..n) { fail() }
                return 1
            } catch (_: Exception) { result = 8 }
        case _ => return 2
    }
    return result
}

func rethrows(body: () -> Int64): Bool {
    try {
        body()
        return false
    } catch (e: Exception) { return e.message == "original" }
}

main(): Int64 {
    directThrow(1)
    nestedCall(1)
    unmatched(1)
    rethrowFinally(1)
    if (trace != 12345) { return 1 }
    trace = 0
    if (nestedReturn(2) != 40 || trace != 667) { return 2 }
    trace = 0
    if (!rethrows({ => returnInExceptionalFinally(1) }) || trace != 1) { return 3 }
    if (returnOverridesReturn(1) != 42) { return 10 }
    trace = 0
    if (jumps(2, true) != 2 || trace != 11) { return 4 }
    trace = 0
    if (jumps(2, false) != 2 || trace != 1111) { return 5 }
    trace = 0
    if (!rethrows({ => jumpInExceptionalFinally(1, true) }) || trace != 1) { return 6 }
    if (!rethrows({ => jumpInExceptionalFinally(1, false) }) || trace != 11) { return 6 }
    trace = 0
    catchBetweenLoops(2)
    if (trace != 88) { return 7 }
    if (catchInMatchArm(1) != 8) { return 8 }
    trace = 0
    localJumpInFinally(2, true)
    localJumpInFinally(2, false)
    if (trace != 12112) { return 9 }
    println("for-in exception and finally checks passed")
    return 0
}
