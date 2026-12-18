package cjcj::incremental_compilation

import std.unittest.*
import std.unittest.testmacro.*

@Test
class RevisionTableTest {
    @TestCase
    func unchangedIntermediateCutsOffDependants(): Unit {
        let engine = RevisionQueryEngine()
        engine.SetInput("source", 10u64)
        let mid = engine.Query("mid", { reads =>
            let value = reads.Get("source")
            value % 2u64
        })
        let _ = engine.Query("root", { reads => reads.Get("mid") + 100u64 })
        @Expect(mid, 0u64)
        @Expect(engine.Query("root", { reads => reads.Get("mid") + 100u64 }), 100u64)
        @Expect(engine.ComputeCount("mid"), 1)
        @Expect(engine.ComputeCount("root"), 1)

        engine.BeginRevision()
        engine.SetInput("source", 12u64)
        @Expect(engine.Query("root", { reads => reads.Get("mid") + 100u64 }), 100u64)
        @Expect(engine.ComputeCount("mid"), 2)
        // The intermediate value stayed at zero, so the dependant was cut off.
        @Expect(engine.ComputeCount("root"), 1)
    }

    @TestCase
    func changedInputPropagatesThroughDependencyChain(): Unit {
        let engine = RevisionQueryEngine()
        engine.SetInput("source", 1u64)
        let _ = engine.Query("mid", { reads => reads.Get("source") + 1u64 })
        @Expect(engine.Query("root", { reads => reads.Get("mid") * 2u64 }), 4u64)
        engine.BeginRevision()
        engine.SetInput("source", 4u64)
        @Expect(engine.Query("root", { reads => reads.Get("mid") * 2u64 }), 10u64)
        @Expect(engine.ComputeCount("mid"), 2)
        @Expect(engine.ComputeCount("root"), 2)
    }

    @TestCase
    func cycleDetectionReportsDeterministicPath(): Unit {
        let engine = RevisionQueryEngine()
        engine.Define("a", { reads => reads.Get("b") + 1u64 })
        engine.Define("b", { reads => reads.Get("a") + 1u64 })
        var caught = false
        try {
            let _ = engine.Query("a", { reads => reads.Get("b") + 1u64 })
        } catch (e: QueryCycleException) {
            caught = true
            @Expect(e.path.size, 3)
            @Expect(e.path[0], "a")
            @Expect(e.path[1], "b")
            @Expect(e.path[2], "a")
        }
        @Expect(caught, true)
    }

    @TestCase
    func readLogIsStableAndDeduplicated(): Unit {
        let engine = RevisionQueryEngine()
        engine.SetInput("x", 7u64)
        let _ = engine.Query("q", { reads => reads.Get("x") + reads.Get("x") })
        let deps = engine.Dependencies("q")
        @Expect(deps.size, 1)
        @Expect(deps[0], "x")
    }
}
