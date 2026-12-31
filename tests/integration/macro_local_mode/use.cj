// Compile both packages with --experimental --enable-local-mode.
import modaldef.*

interface ComparableView {
    func same(this @local?, other: View @local?): Bool
}

class View <: ComparableView {
    @RoundTrip
    public func same(this @local?, other: View @local?): Bool { true }
}

main() {
    if (!View().same(View())) { throw Exception("local method") }
}
