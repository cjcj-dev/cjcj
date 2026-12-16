package cjcj::chir.opt

import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*

// Lattice laws for the encapsulated three-height ArenaTypeFact join-semilattice.
// Every constructible value comes from Bottom, Top or Of(id); Of(ARENA_INVALID_ID)
// is Top, so the laws below are checked over the full constructible domain.
@Test
class ArenaTypeFactLatticeTest {
    private let a = ArenaTypeFact.Of(7)
    private let b = ArenaTypeFact.Of(9)
    private let bottom = ArenaTypeFact.Bottom
    private let top = ArenaTypeFact.Top
    private let invalid = ArenaTypeFact.Of(ARENA_INVALID_ID)

    private func All(): Array<ArenaTypeFact> { [bottom, a, b, top, invalid] }

    @TestCase
    func bottomIsJoinIdentity(): Unit {
        for (x in All()) {
            @Expect(bottom.Join(x), x)
            @Expect(x.Join(bottom), x)
        }
    }

    @TestCase
    func topIsAbsorbing(): Unit {
        for (x in All()) {
            @Expect(top.Join(x), top)
            @Expect(x.Join(top), top)
        }
    }

    @TestCase
    func joinIsIdempotentForEveryConstructibleValue(): Unit {
        for (x in All()) { @Expect(x.Join(x), x) }
        @Expect(a.Join(b), top)
        @Expect(b.Join(a), top)
    }

    @TestCase
    func joinIsCommutativeAndAssociative(): Unit {
        let all = All()
        for (x in all) {
            for (y in all) {
                @Expect(x.Join(y), y.Join(x))
                for (z in all) { @Expect(x.Join(y).Join(z), x.Join(y.Join(z))) }
            }
        }
    }

    @TestCase
    func invalidIdIsTopAndNeverExact(): Unit {
        @Expect(invalid, top)
        @Expect(invalid.IsTop(), true)
        @Expect(invalid.IsExact(), false)
        @Expect(invalid.IsBottom(), false)
        @Expect(invalid.ExactType(), ARENA_INVALID_ID)
    }

    @TestCase
    func onlyExactExposesAType(): Unit {
        // Bottom and Top must never leak into subtype checks or casts as ids.
        @Expect(bottom.ExactType(), ARENA_INVALID_ID)
        @Expect(top.ExactType(), ARENA_INVALID_ID)
        @Expect(bottom.IsExact(), false)
        @Expect(top.IsExact(), false)
        @Expect(a.ExactType(), 7u32)
        @Expect(a.IsExact(), true)
        @Expect(a.IsBottom(), false)
        @Expect(a.IsTop(), false)
    }

    @TestCase
    func predicatesPartitionTheLattice(): Unit {
        for (x in All()) {
            let count = (if (x.IsBottom()) { 1 } else { 0 }) + (if (x.IsExact()) { 1 } else { 0 }) +
                (if (x.IsTop()) { 1 } else { 0 })
            @Expect(count, 1)
        }
        @Expect(bottom.IsBottom(), true)
        @Expect(top.IsTop(), true)
    }

    @TestCase
    func equalityDistinguishesElements(): Unit {
        @Expect(a == ArenaTypeFact.Of(7), true)
        @Expect(a != b, true)
        @Expect(bottom != top, true)
        @Expect(a != top, true)
        @Expect(a != bottom, true)
    }
}
