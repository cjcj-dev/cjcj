package forms
public class Select {
    public func take<T, I>(arg: I): Int64 where T <: Hashable, I <: Iterable<T> { 1 }
    public func take<T, I>(arg: I @local?): Int64 where T <: Hashable, I <: Iterable<T> { 2 }
    public func take<T, I>(arg: I @local!): Int64 where T <: Hashable, I <: Iterable<T> {
        let view: I @local? = arg
        take<T, I>(view)
    }
}
