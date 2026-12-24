package api
public class Crate {
    public init() {}
    public func only(this @local!): Int64 { 1 }
    public prop onlyProp: Int64 @local! { get() { 1 } }
    public func both(this @local!): Int64 { 1 }
    public func both(): Int64 { 0 }
    public prop size: Int64 { get() { 0 } }
}
public func take(b: Crate @local!): Int64 { 1 }
public func plain(b: Crate): Int64 { 0 }
