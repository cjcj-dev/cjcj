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

// Polling keeps synchronization deterministic while bounding every test wait.
func waitFor(flag: AtomicBool, maxPolls: Int64): Bool {
    let polls = AtomicInt64(0)
    while (!flag.load()) {
        let count = polls.load()
        if (count >= maxPolls) { return false }
        polls.store(count + 1)
        sleep(Duration.millisecond)
    }
    return true
}

func waitOnMonitor(monitor: Monitor, ready: AtomicBool): Bool {
    monitor.lock()
    ready.store(true)
    let signalled = monitor.wait(timeout: Duration.second)
    monitor.unlock()
    return signalled
}

func notifyMonitor(monitor: Monitor, ready: AtomicBool): Bool {
    if (!waitFor(ready, 1000)) { return false }
    monitor.lock()
    monitor.notify()
    monitor.unlock()
    return true
}

main(): Int64 {
    let collector = spawn { forceGC() }

    // Holding the mutex before spawning the waiter guarantees the slow path.
    let mutex = Mutex()
    let waiterReady = AtomicBool(false)
    let waiterDone = AtomicBool(false)
    mutex.lock()
    let waiter = spawn {
        waiterReady.store(true)
        mutex.lock()
        mutex.unlock()
        waiterDone.store(true)
    }
    if (!waitFor(waiterReady, 1000)) { mutex.unlock(); return 1 }
    sleep(Duration.millisecond)
    mutex.unlock()
    if (!waitFor(waiterDone, 1000)) { return 1 }
    waiter.get()

    // Future.get parks behind an atomic release, then Monitor.wait parks until
    // a notifier observes the waiter's lock-held readiness handshake.
    let futureReady = AtomicBool(false)
    let futureRelease = AtomicBool(false)
    let gated = spawn {
        futureReady.store(true)
        waitFor(futureRelease, 1000)
    }
    let releaser = spawn {
        if (waitFor(futureReady, 1000)) {
            sleep(Duration.millisecond)
            futureRelease.store(true)
        }
    }
    if (!waitFor(futureReady, 1000) || !gated.get()) { return 1 }
    releaser.get()

    let monitor = Monitor()
    let monitorReady = AtomicBool(false)
    let notifier = spawn { notifyMonitor(monitor, monitorReady) }
    if (!waitOnMonitor(monitor, monitorReady) || !notifier.get()) { return 1 }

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
