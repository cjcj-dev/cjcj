// Local mode, --local-mode-api std: an interface over its own equality interface and Comparable<T> overrides every
// `==` that both supers default. AEq sorts before Comparable<T>, LEq after it, and the supers are listed in both orders.
interface AEq<T> <: Equatable<T> {
    func eq(this @local?, o: T @local?): Bool
    operator func ==(this @local?, o: T @local?): Bool { this.eq(o) }
    operator func ==(this @local!, o: T @local!): Bool { this.eq(o) }
    operator func !=(this @local!, o: T @local!): Bool { !this.eq(o) }
    operator func ==(o: T): Bool { this.eq(o) }
    operator func !=(o: T): Bool { !this.eq(o) }
}
interface LEq<T> <: Equatable<T> {
    func eq(this @local?, o: T @local?): Bool
    operator func ==(this @local?, o: T @local?): Bool { this.eq(o) }
    operator func ==(this @local!, o: T @local!): Bool { this.eq(o) }
    operator func !=(this @local!, o: T @local!): Bool { !this.eq(o) }
    operator func ==(o: T): Bool { this.eq(o) }
    operator func !=(o: T): Bool { !this.eq(o) }
}
interface ACmp<T> <: AEq<T> & Comparable<T> {
    func cmp(this @local?, o: T @local?): Ordering
    func eq(this @local?, o: T @local?): Bool { this.cmp(o) == EQ }
    func compare(o: T): Ordering { this.cmp(o) }
    func compare(this @local?, o: T @local?): Ordering { this.cmp(o) }
    func compare(this @local!, o: T @local!): Ordering { this.cmp(o) }
    operator func ==(o: T): Bool { this.cmp(o) == EQ }
    operator func !=(o: T): Bool { !(this == o) }
    operator func ==(this @local?, o: T @local?): Bool { this.eq(o) }
    operator func ==(this @local!, o: T @local!): Bool { this.eq(o) }
    operator func !=(this @local?, o: T @local?): Bool { !this.eq(o) }
    operator func !=(this @local!, o: T @local!): Bool { !this.eq(o) }
    operator func <(this @local?, o: T @local?): Bool { this.cmp(o) == LT }
    operator func <(this @local!, o: T @local!): Bool { this.cmp(o) == LT }
}
interface LCmp<T> <: Comparable<T> & LEq<T> {
    func cmp(this @local?, o: T @local?): Ordering
    func eq(this @local?, o: T @local?): Bool { this.cmp(o) == EQ }
    func compare(o: T): Ordering { this.cmp(o) }
    func compare(this @local?, o: T @local?): Ordering { this.cmp(o) }
    func compare(this @local!, o: T @local!): Ordering { this.cmp(o) }
    operator func ==(o: T): Bool { this.cmp(o) == EQ }
    operator func !=(o: T): Bool { !(this == o) }
    operator func ==(this @local?, o: T @local?): Bool { this.eq(o) }
    operator func ==(this @local!, o: T @local!): Bool { this.eq(o) }
    operator func !=(this @local?, o: T @local?): Bool { !this.eq(o) }
    operator func !=(this @local!, o: T @local!): Bool { !this.eq(o) }
    operator func <(this @local?, o: T @local?): Bool { this.cmp(o) == LT }
    operator func <(this @local!, o: T @local!): Bool { this.cmp(o) == LT }
}
class C <: ACmp<C> {
    let v: Int64
    public init(v: Int64) { this.v = v }
    public exclave init(this @local!, v: Int64) { this.v = v }
    public func cmp(this @local?, o: C @local?): Ordering { v.compare(o.v) }
}
// Lists a settled super again; the plain operators keep the plain rule and need an implementation.
struct S <: LEq<S> & LCmp<S> {
    let v: Int64
    init(v: Int64) { this.v = v }
    exclave init(this @local!, v: Int64) { this.v = v }
    public func cmp(this @local?, o: S @local?): Ordering { v.compare(o.v) }
    public operator func ==(o: S): Bool { v == o.v }
    public operator func !=(o: S): Bool { v != o.v }
}

func plain<T>(a: T, b: T): String where T <: Comparable<T> { "${a == b}${a != b}${a < b}${a.compare(b) == LT}" }
func unk<T>(a: T @local?, b: T @local?): String where T <: Comparable<T> { "${a == b}${a != b}${a < b}${a.compare(b) == LT}" }
func unkC(a: C @local?, b: C @local?): String { "${a == b}${a != b}${a < b}${a.compare(b) == LT}" }
func locC(x: Int64, y: Int64): String {
    let a: C @local! = C(x) @local!
    let b: C @local! = C(y) @local!
    "${a == b}${a != b}${a < b}${a.compare(b) == LT}"
}
func locS(x: Int64, y: Int64): String {
    let a: S @local! = S(x) @local!
    let b: S @local! = S(y) @local!
    "${a == b}${a != b}${a < b}${a.compare(b) == LT}"
}
func unkS(a: S @local?, b: S @local?): String { "${a == b}${a != b}${a < b}${a.compare(b) == LT}" }

main(): Int64 {
    let lt = [plain(C(1), C(2)), unk(C(1), C(2)), unkC(C(1), C(2)), locC(1, 2),
        plain(S(1), S(2)), unkS(S(1), S(2)), locS(1, 2)]
    let eq = [plain(C(3), C(3)), unk(C(3), C(3)), unkC(C(3), C(3)), locC(3, 3),
        plain(S(3), S(3)), unkS(S(3), S(3)), locS(3, 3)]
    var good = 0
    for (x in lt) { if (x == "falsetruetruetrue") { good++ } }
    for (x in eq) { if (x == "truefalsefalsefalse") { good++ } }
    println(good)
    if (good == 14) { 0 } else { 4 }
}
