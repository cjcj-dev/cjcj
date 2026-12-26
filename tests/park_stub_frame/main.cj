// Exercise every park-capable runtime stub while other threads force GCs.
import std.runtime.*
import std.sync.*

struct Result {
    let a: Int64
    let b: Int64
    let c: Int64
    let text: String
    init(a: Int64, b: Int64, c: Int64, text: String) {
        this.a = a
        this.b = b
        this.c = c
        this.text = text
    }
}

// Recursion keeps this frame out of its caller at -O2.
func parked(seed: Int64, depth: Int64): Result {
    if (depth > 0) { return parked(seed, depth - 1) }
    let text = "seed ${seed}"
    sleep(Duration.millisecond * 200)
    return Result(seed, seed + 1, seed + 2, text)
}

func forceGC(): Unit {
    for (_ in 0..40) {
        gc(heavy: true)
        sleep(Duration.millisecond * 5)
    }
}

func waitOnMonitor(monitor: Monitor): Bool {
    monitor.lock()
    let signalled = monitor.wait(timeout: Duration.second)
    monitor.unlock()
    return signalled
}

func notifyMonitor(monitor: Monitor): Unit {
    sleep(Duration.millisecond * 80)
    monitor.lock()
    monitor.notify()
    monitor.unlock()
}

main(): Int64 {
    let collector = spawn { forceGC() }

    // Holding the mutex before spawning the waiter guarantees the slow path.
    let mutex = Mutex()
    mutex.lock()
    let waiter = spawn {
        mutex.lock()
        mutex.unlock()
    }
    sleep(Duration.millisecond * 80)
    mutex.unlock()
    waiter.get()

    // Monitor.wait parks until a separate future acquires and notifies it.
    let monitor = Monitor()
    let notifier = spawn { notifyMonitor(monitor) }
    if (!waitOnMonitor(monitor)) { return 1 }
    notifier.get()

    let workers = Array<Future<Result>>(8, {i => spawn { parked(i, 2) }})
    for (_ in 0..10) {
        sleep(Duration.millisecond * 10)
    }
    for (i in 0..8) {
        let r = workers[i].get()
        if (r.a != i || r.b != i + 1 || r.c != i + 2 || r.text != "seed ${i}") { return 1 }
    }
    collector.get()
    println("park_stub_frame ok")
    return 0
}
