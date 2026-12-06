// if-let / while-let over enum selectors at -O2 (SWITCH_OPT table lowering).
// Regression for packages/chir/src/Translator.cj TranslateLetPatternAsTable,
// reference TranslateIfExpr.cpp:207-288.
enum Lst { Cons(Int64, Lst) | Nil }
enum Shape { Circle(Int64) | Square(Int64) | Empty }
enum Color { Red | Green | Blue }
enum AB { A | B }
enum Opt { Has(Int64) | Absent }
class Box { let v: Int64; init(v: Int64) { this.v = v } }

var seed: Int64 = 0
var failures: Int64 = 0
var checks: Int64 = 0

func expect(name: String, got: Int64, want: Int64): Unit {
    checks++
    if (got != want) {
        failures++
        println("FAIL ${name}: got ${got} want ${want}")
    }
}
func b(x: Bool): Int64 { if (x) { 1 } else { 0 } }

// Case 2: payload enum, no enum sub-pattern -> table on constructor id.
func isNil(l: Lst): Bool { if (let Nil <- l) { true } else { false } }
// Case 3: payload enum, const first sub-pattern -> second-level table on payload.
func headIsOne(l: Lst): Bool { if (let Cons(1, _) <- l) { true } else { false } }
// Case 3 with wildcard first sub-pattern and a binding.
func len(l: Lst): Int64 { var n = 0; var cur = l; while (let Cons(_, t) <- cur) { n++; cur = t }; n }
// Case 3 while-let with const first sub-pattern.
func leadingOnes(l: Lst): Int64 { var n = 0; var cur = l; while (let Cons(1, t) <- cur) { n++; cur = t }; n }
// Var first sub-pattern: match lowering (sanity).
func sum(l: Lst): Int64 { var s = 0; var cur = l; while (let Cons(h, t) <- cur) { s += h; cur = t }; s }
// While-let on Nil (Case 2) as loop guard.
func countUntilNil(l: Lst): Int64 {
    var n = 0; var cur = l
    while (true) {
        if (let Nil <- cur) { break }
        n++
        if (let Cons(_, t) <- cur) { cur = t }
    }
    n
}
// Or-patterns over the payload enum.
func nilOrAny(l: Lst): Bool { if (let Nil | Cons(_, _) <- l) { true } else { false } }
func nilOrOne(l: Lst): Bool { if (let Nil | Cons(1, _) <- l) { true } else { false } }
// Three-constructor payload enum.
func isSquare2(s: Shape): Bool { if (let Square(2) <- s) { true } else { false } }
func isEmpty(s: Shape): Bool { if (let Empty <- s) { true } else { false } }
func circleOrEmpty(s: Shape): Bool { if (let Circle(_) | Empty <- s) { true } else { false } }
// Nullary enums (Case 2 with countOfPatterns = constructors.size).
func isRed(c: Color): Bool { if (let Red <- c) { true } else { false } }
func isRedOrBlue(c: Color): Bool { if (let Red | Blue <- c) { true } else { false } }
func isAOrB(e: AB): Bool { if (let A | B <- e) { true } else { false } }
// Option-like enums (Bool selector).
func optNone(x: ?Int64): Bool { if (let None <- x) { true } else { false } }
func optSome1(x: ?Int64): Bool { if (let Some(1) <- x) { true } else { false } }
func optBoxNone(x: ?Box): Bool { if (let None <- x) { true } else { false } }
func ownNothing(x: Opt): Bool { if (let Absent <- x) { true } else { false } }
func ownHas1(x: Opt): Bool { if (let Has(1) <- x) { true } else { false } }
// Integer and Rune selectors (Case 1).
func oneOrTwo(n: Int64): Bool { if (let 1 | 2 <- n) { true } else { false } }
func isA(r: Rune): Bool { if (let r'a' <- r) { true } else { false } }

main(): Int64 {
    let one = 1 + seed
    let l3 = Cons(one, Cons(one, Cons(5 + seed, Nil)))
    let l0 = if (seed == 0) { Nil } else { l3 }
    let l2 = Cons(7 + seed, Cons(one, Nil))
    expect("isNil(Nil)", b(isNil(l0)), 1)
    expect("isNil(l3)", b(isNil(l3)), 0)
    expect("headIsOne(l3)", b(headIsOne(l3)), 1)
    expect("headIsOne(l2)", b(headIsOne(l2)), 0)
    expect("headIsOne(Nil)", b(headIsOne(l0)), 0)
    expect("len(l3)", len(l3), 3)
    expect("len(Nil)", len(l0), 0)
    expect("leadingOnes(l3)", leadingOnes(l3), 2)
    expect("leadingOnes(l2)", leadingOnes(l2), 0)
    expect("sum(l3)", sum(l3), 7)
    expect("countUntilNil(l3)", countUntilNil(l3), 3)
    expect("nilOrAny(l3)", b(nilOrAny(l3)), 1)
    expect("nilOrAny(Nil)", b(nilOrAny(l0)), 1)
    expect("nilOrOne(l2)", b(nilOrOne(l2)), 0)
    expect("nilOrOne(l3)", b(nilOrOne(l3)), 1)
    expect("nilOrOne(Nil)", b(nilOrOne(l0)), 1)
    let sq2 = Square(2 + seed)
    let sq3 = Square(3 + seed)
    let ci = Circle(2 + seed)
    let em = if (seed == 0) { Empty } else { ci }
    expect("isSquare2(sq2)", b(isSquare2(sq2)), 1)
    expect("isSquare2(sq3)", b(isSquare2(sq3)), 0)
    expect("isSquare2(ci)", b(isSquare2(ci)), 0)
    expect("isEmpty(em)", b(isEmpty(em)), 1)
    expect("isEmpty(sq2)", b(isEmpty(sq2)), 0)
    expect("circleOrEmpty(ci)", b(circleOrEmpty(ci)), 1)
    expect("circleOrEmpty(em)", b(circleOrEmpty(em)), 1)
    expect("circleOrEmpty(sq2)", b(circleOrEmpty(sq2)), 0)
    let red = if (seed == 0) { Red } else { Green }
    let green = if (seed == 0) { Green } else { Red }
    let blue = if (seed == 0) { Blue } else { Red }
    expect("isRed(red)", b(isRed(red)), 1)
    expect("isRed(green)", b(isRed(green)), 0)
    expect("isRedOrBlue(blue)", b(isRedOrBlue(blue)), 1)
    expect("isRedOrBlue(green)", b(isRedOrBlue(green)), 0)
    let ea = if (seed == 0) { A } else { B }
    let eb = if (seed == 0) { B } else { A }
    expect("isAOrB(A)", b(isAOrB(ea)), 1)
    expect("isAOrB(B)", b(isAOrB(eb)), 1)
    let none: ?Int64 = if (seed == 0) { None } else { Some(seed) }
    let s1: ?Int64 = Some(one)
    let s2: ?Int64 = Some(2 + seed)
    expect("optNone(None)", b(optNone(none)), 1)
    expect("optNone(Some1)", b(optNone(s1)), 0)
    expect("optSome1(Some1)", b(optSome1(s1)), 1)
    expect("optSome1(Some2)", b(optSome1(s2)), 0)
    expect("optSome1(None)", b(optSome1(none)), 0)
    let boxNone: ?Box = if (seed == 0) { None } else { Some(Box(seed)) }
    expect("optBoxNone(None)", b(optBoxNone(boxNone)), 1)
    expect("optBoxNone(Some)", b(optBoxNone(Some(Box(one)))), 0)
    let nothing = if (seed == 0) { Absent } else { Has(seed) }
    expect("ownNothing(Absent)", b(ownNothing(nothing)), 1)
    expect("ownNothing(Has1)", b(ownNothing(Has(one))), 0)
    expect("ownHas1(Has1)", b(ownHas1(Has(one))), 1)
    expect("ownHas1(Has2)", b(ownHas1(Has(2 + seed))), 0)
    expect("oneOrTwo(2)", b(oneOrTwo(2 + seed)), 1)
    expect("oneOrTwo(3)", b(oneOrTwo(3 + seed)), 0)
    let ra = if (seed == 0) { r'a' } else { r'b' }
    let rb = if (seed == 0) { r'b' } else { r'a' }
    expect("isA(a)", b(isA(ra)), 1)
    expect("isA(b)", b(isA(rb)), 0)
    println("checks=${checks} failures=${failures}")
    return if (failures == 0) { 0 } else { 1 }
}
