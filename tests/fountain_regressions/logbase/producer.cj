package producer
import std.sync.*
public class Stream {
    private static let SERIAL = AtomicUInt64(0)
    private static func newSocket(path!: String = '/tmp/${SERIAL.fetchAdd(1)}') { for (i in 0..5) { println(path) }; path }
    public Stream(private let str: String) {}
    public init() { this(newSocket(path: "test")) }
}
