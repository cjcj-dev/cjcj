package lib

import base.Log

public class Pool<T> {
    private let log = Log()
    private var closed = 0
    public Pool(private var item: ?T) {}

    private func destroy(value: T, verbose: Bool, count!: Int64 = 1): Unit {
        if (verbose) { log.warn("destroy") }
        closed += count
    }

    public func close(): Int64 {
        while (let Some(value) <- item) {
            item = None
            destroy(value, true)
        }
        return closed
    }
}
