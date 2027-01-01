package mixedreceiver

public class Bag {
    public init() {}
    public exclave init(this @local!) {}

    public prop size: Int64 { get() { 11 } }
    public prop size: Int64 @local? { get() { 21 } }

    public func stamp(): Int64 { 12 }
    public func stamp(this @local?): Int64 { 22 }
}

public func full(x: Int64 @local!, y: Int64): Int64 { x + y }
