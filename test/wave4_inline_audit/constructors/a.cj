package constructors

private class Impl {}

public class A {
    private let x: Any = Impl()
    public init() {}
}
