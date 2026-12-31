package constructors

private class Impl {}

public class B {
    private let x: Any = Impl()
    public init() {}
}
