// Negative control (local mode, --local-mode-api std): Eq and Comparable<T> both default `==(this @local?)` and Bad
// overrides only the plain and the @local! operator (and the plain `!=`, which both supers also default).
interface Eq<T> <: Equatable<T> {
    operator func ==(this @local?, o: T @local?): Bool { true }
    operator func ==(this @local!, o: T @local!): Bool { true }
}
interface Bad<T> <: Eq<T> & Comparable<T> {
    operator func ==(o: T): Bool { true }
    operator func !=(o: T): Bool { false }
    operator func ==(this @local!, o: T @local!): Bool { true }
}

main(): Int64 { 0 }
