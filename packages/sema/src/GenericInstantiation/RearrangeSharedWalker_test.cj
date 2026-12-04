package cjcj::sema.GenericInstantiation

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*

// Records the callbacks of a rearrange-style walk: `2 * id` for a pre visit, `2 * id + 1` for a
// post visit. A node listed in `nestedRoots` starts a nested walk from its pre visit and skips
// its own children, the way an expression hands over to its desugared form.
private class VisitTrace {
    let events = ArrayList<Int64>()
    let nestedRoots = HashMap<Int64, Node>()

    func enter(node: Node, walkNested: (Node) -> Unit): VisitAction {
        events.add(node.objectId * 2)
        if (let Some(nested) <- nestedRoots.get(node.objectId)) {
            walkNested(nested)
            return VisitAction.SKIP_CHILDREN
        }
        return VisitAction.WALK_CHILDREN
    }

    func leave(node: Node): VisitAction {
        events.add(node.objectId * 2 + 1)
        return VisitAction.WALK_CHILDREN
    }

    func preVisits(node: Node): Int64 {
        var count = 0
        for (event in events) {
            if (event == node.objectId * 2) { count++ }
        }
        return count
    }
}

// Reference behaviour: a fresh local-visits walker per root, plus a set shared by all roots of
// the state so that a node an earlier walker reached is skipped without either callback's work.
private class TwoSetScheme {
    let trace: VisitTrace
    let visited = HashSet<Int64>()
    var skippedVisit = false

    init(trace: VisitTrace) {
        this.trace = trace
    }

    func walk(root: Node): Unit {
        if (root.astKind != ASTKind.MODIFIER && visited.contains(root.objectId)) { return }
        let walker = Walker(root, localVisits: true, visitPre: { node: Node =>
            if (node.astKind != ASTKind.MODIFIER && !visited.add(node.objectId)) {
                skippedVisit = true
                return VisitAction.SKIP_CHILDREN
            }
            trace.enter(node, { nested: Node => walk(nested) })
        }, visitPost: { node: Node =>
            if (skippedVisit) {
                skippedVisit = false
                return VisitAction.KEEP_DECISION
            }
            trace.leave(node)
        })
        let _ = walker.Walk()
    }
}

// The scheme RearrangeReferencesInNode uses for worker states: one local-visits walker for every
// root and nested walk, whose own visited set is the only record.
private class SharedWalkerScheme {
    let trace: VisitTrace
    var shared: Option<Walker> = None

    init(trace: VisitTrace) {
        this.trace = trace
    }

    func walk(root: Node): Unit {
        if (let Some(existing) <- shared) {
            let _ = existing.WalkNode(root)
            return
        }
        let created = Walker(root, localVisits: true, visitPre: { node: Node =>
            trace.enter(node, { nested: Node => walk(nested) })
        }, visitPost: { node: Node =>
            trace.leave(node)
        })
        shared = Some(created)
        let _ = created.WalkNode(root)
    }
}

// Roots that overlap: `sharedLit` hangs under three blocks, `blockC` is both a nested root
// (started from `lit1`) and a later top-level root, and `blockA` is listed twice.
private class OverlappingRoots {
    let lit1 = LitConstExpr(LitConstKind.INTEGER, "1")
    let lit2 = LitConstExpr(LitConstKind.INTEGER, "2")
    let lit3 = LitConstExpr(LitConstKind.INTEGER, "3")
    let lit4 = LitConstExpr(LitConstKind.INTEGER, "4")
    let sharedLit = LitConstExpr(LitConstKind.INTEGER, "5")
    let innerBlock = Block()
    let blockA = Block()
    let blockB = Block()
    let blockC = Block()
    let roots = ArrayList<Node>()
    let nodes = ArrayList<Node>()

    init() {
        innerBlock.body.add(lit3)
        innerBlock.body.add(sharedLit)
        blockA.body.add(lit1)
        blockA.body.add(sharedLit)
        blockA.body.add(innerBlock)
        blockB.body.add(sharedLit)
        blockB.body.add(lit2)
        blockC.body.add(lit4)
        blockC.body.add(sharedLit)
        blockC.body.add(lit2)
        roots.add(blockA)
        roots.add(blockB)
        roots.add(blockA)
        roots.add(blockC)
        nodes.add(lit1)
        nodes.add(lit2)
        nodes.add(lit3)
        nodes.add(lit4)
        nodes.add(sharedLit)
        nodes.add(innerBlock)
        nodes.add(blockA)
        nodes.add(blockB)
        nodes.add(blockC)
    }

    func traceFor(nested: Bool): VisitTrace {
        let trace = VisitTrace()
        if (nested) { trace.nestedRoots[lit1.objectId] = blockC }
        return trace
    }
}

private func sameEvents(left: ArrayList<Int64>, right: ArrayList<Int64>): Bool {
    if (left.size != right.size) { return false }
    for (i in 0..left.size) {
        if (left[i] != right[i]) { return false }
    }
    return true
}

@Test
class RearrangeSharedWalkerTest {
    @TestCase
    func sharedWalkerMakesTheSameCallbacksAsTheTwoSetScheme(): Unit {
        let fixture = OverlappingRoots()
        let reference = fixture.traceFor(false)
        let referenceScheme = TwoSetScheme(reference)
        for (root in fixture.roots) { referenceScheme.walk(root) }
        let actual = fixture.traceFor(false)
        let sharedScheme = SharedWalkerScheme(actual)
        for (root in fixture.roots) { sharedScheme.walk(root) }

        @Expect(actual.events.size, fixture.nodes.size * 2)
        @Expect(sameEvents(actual.events, reference.events))
    }

    @TestCase
    func nestedWalksKeepTheSameOrderAndSkipWhatTheyAlreadyReached(): Unit {
        let fixture = OverlappingRoots()
        let reference = fixture.traceFor(true)
        let referenceScheme = TwoSetScheme(reference)
        for (root in fixture.roots) { referenceScheme.walk(root) }
        let actual = fixture.traceFor(true)
        let sharedScheme = SharedWalkerScheme(actual)
        for (root in fixture.roots) { sharedScheme.walk(root) }

        @Expect(sameEvents(actual.events, reference.events))
        // blockC is entered from lit1's pre visit, before blockA's later children and before it
        // comes up as a root of its own.
        @Expect(actual.events[0], fixture.blockA.objectId * 2)
        @Expect(actual.events[1], fixture.lit1.objectId * 2)
        @Expect(actual.events[2], fixture.blockC.objectId * 2)
    }

    @TestCase
    func everyNodeIsVisitedOnceAcrossRootsAndNestedWalks(): Unit {
        let fixture = OverlappingRoots()
        let trace = fixture.traceFor(true)
        let sharedScheme = SharedWalkerScheme(trace)
        for (root in fixture.roots) { sharedScheme.walk(root) }

        for (node in fixture.nodes) {
            @Expect(trace.preVisits(node), 1)
        }
    }

    @TestCase
    func sharedWalkerPublishesNoVisitMarks(): Unit {
        let fixture = OverlappingRoots()
        let sharedScheme = SharedWalkerScheme(fixture.traceFor(true))
        for (root in fixture.roots) { sharedScheme.walk(root) }

        for (node in fixture.nodes) {
            @Expect(node.visitedByWalkerID, 0u32)
        }
    }
}
