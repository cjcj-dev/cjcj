package cjcj::driver

import std.unittest.*
import std.unittest.testmacro.*
import std.fs.{File, exists, remove}
import cjcj::basic.{TimeTrace, TimeTraceEvent}

private func ev(name: String, dur: Int64, tid!: Int64 = 1, detail!: String = ""): TimeTraceEvent {
    return TimeTraceEvent(name, "sema", 100, dur, tid, detail)
}

@Test
class TimeTraceJsonTest {
    @TestCase
    func EmptyTraceIsValidShape(): Unit {
        @Expect(TimeTrace.EventsToJson([]), "{\"traceEvents\":[],\"displayTimeUnit\":\"ms\"}")
    }

    @TestCase
    func CompleteEventShape(): Unit {
        let json = TimeTrace.EventsToJson([TimeTraceEvent("Semantic", "sema", 5, 42, 7, "pkg.a")])
        @Expect(json.contains("{\"name\":\"Semantic\",\"cat\":\"sema\",\"ph\":\"X\",\"ts\":5,\"dur\":42,\"pid\":1,\"tid\":7,\"args\":{\"package\":\"pkg.a\"}}"))
        @Expect(json.contains("\"ph\":\"M\""))
        @Expect(json.startsWith("{\"traceEvents\":["))
        @Expect(json.endsWith("],\"displayTimeUnit\":\"ms\"}"))
    }

    @TestCase
    func FiltersSpansUnderTenMicroseconds(): Unit {
        let json = TimeTrace.EventsToJson([ev("nine", 9), ev("ten", 10), ev("eleven", 11)])
        @Expect(!json.contains("\"nine\""))
        @Expect(json.contains("\"ten\""))
        @Expect(json.contains("\"eleven\""))
    }

    @TestCase
    func FilteredOnlyTraceHasNoThreadMetadata(): Unit {
        @Expect(TimeTrace.EventsToJson([ev("tiny", 1)]), "{\"traceEvents\":[],\"displayTimeUnit\":\"ms\"}")
    }

    @TestCase
    func OneThreadNameEntryPerThread(): Unit {
        let json = TimeTrace.EventsToJson([ev("a", 20, tid: 1), ev("b", 20, tid: 2), ev("c", 20, tid: 1)])
        @Expect(json.contains("\"tid\":1,\"args\":{\"name\":\"cjc thread 1\"}"))
        @Expect(json.contains("\"tid\":2,\"args\":{\"name\":\"cjc thread 2\"}"))
        @Expect(json.split("thread_name").size, 3)
    }

    @TestCase
    func EscapesJsonStrings(): Unit {
        @Expect(TimeTrace.EscapeJson("a\"b\\c\nd\te"), "a\\\"b\\\\c\\nd\\te")
        @Expect(TimeTrace.EscapeJson("\u{1}"), "\\u0001")
        let json = TimeTrace.EventsToJson([TimeTraceEvent("q\"x", "sema", 0, 50, 1, "")])
        @Expect(json.contains("\"name\":\"q\\\"x\""))
    }

    @TestCase
    func CanonicalPhaseMapping(): Unit {
        @Expect(TimeTrace.CanonicalPhase("Main Stage", "Semantic"), "sema")
        @Expect(TimeTrace.CanonicalPhase("CHIR", "AST to CHIR Translation"), "ast2chir")
        @Expect(TimeTrace.CanonicalPhase("AST to CHIR Translation", "A2C Finish"), "ast2chir")
        @Expect(TimeTrace.CanonicalPhase("CHIR", "CHIR Opt"), "chir-opt")
        @Expect(TimeTrace.CanonicalPhase("Main Stage", "CodeGen"), "codegen")
        @Expect(TimeTrace.CanonicalPhase("EmitIR", "GenSubCHIRPackages"), "codegen")
        @Expect(TimeTrace.CanonicalPhase("Main Stage", "Parse"), "lex/parse")
        @Expect(TimeTrace.CanonicalPhase("PrepareTypeCheck", "WarmupCache"), "sema")
        @Expect(TimeTrace.CanonicalPhase("Link", "ld"), "link")
    }
}

@Test
class TimeTraceRecorderTest {
    @AfterEach
    func reset(): Unit { TimeTrace.Reset() }

    @TestCase
    func DisabledRecordsNothing(): Unit {
        TimeTrace.Reset()
        @Expect(!TimeTrace.IsEnabled())
        TimeTrace.Begin("sema", "x")
        TimeTrace.End("sema", "x")
        TimeTrace.Record(ev("big", 1000))
        let r = TimeTrace.Scope<Int64>("sema", "scope", { => 3 })
        @Expect(r, 3)
        @Expect(TimeTrace.Events().size, 0)
        @Expect(!TimeTrace.Flush())
    }

    @TestCase
    func EnabledRecordAppliesThreshold(): Unit {
        TimeTrace.Reset()
        TimeTrace.Enable("unused-trace.json")
        @Expect(TimeTrace.IsEnabled())
        TimeTrace.Record(ev("short", 9))
        TimeTrace.Record(ev("long", 10))
        let events = TimeTrace.Events()
        @Expect(events.size, 1)
        @Expect(events[0].name, "long")
    }

    @TestCase
    func ScopeMeasuresAndTagsPackage(): Unit {
        TimeTrace.Reset()
        TimeTrace.Enable("unused-trace.json")
        TimeTrace.SetPackageName("demo.pkg")
        TimeTrace.Scope<Unit>("codegen", "slow", { => sleep(Duration.millisecond * 2) })
        let events = TimeTrace.Events()
        @Expect(events.size, 1)
        @Expect(events[0].category, "codegen")
        @Expect(events[0].detail, "demo.pkg")
        @Expect(events[0].durationUs >= 1000)
        @Expect(events[0].tid, Thread.currentThread.id)
    }

    @TestCase
    func BeginEndPairsPerThread(): Unit {
        TimeTrace.Reset()
        TimeTrace.Enable("unused-trace.json")
        TimeTrace.Begin("sema", "Semantic")
        let other = spawn {
            TimeTrace.Begin("codegen", "CodeGen")
            sleep(Duration.millisecond * 2)
            TimeTrace.End("codegen", "CodeGen")
            Thread.currentThread.id
        }
        let otherTid = other.get()
        sleep(Duration.millisecond * 2)
        TimeTrace.End("sema", "Semantic")
        TimeTrace.End("sema", "never-begun")
        let events = TimeTrace.Events()
        @Expect(events.size, 2)
        let tids = events.map { e => e.tid }
        @Expect(tids.contains(otherTid))
        @Expect(tids.contains(Thread.currentThread.id))
    }

    @TestCase
    func FlushWritesChromeTraceFile(): Unit {
        TimeTrace.Reset()
        let path = "time_trace_unit_test.json"
        if (exists(path)) { remove(path) }
        TimeTrace.Enable(path)
        TimeTrace.Record(ev("written", 25))
        @Expect(TimeTrace.Flush())
        let text = String.fromUtf8(File.readFrom(path))
        @Expect(text.contains("\"name\":\"written\""))
        @Expect(text.startsWith("{\"traceEvents\":["))
        remove(path)
    }

    @TestCase
    func EmptyPathUsesDefault(): Unit {
        TimeTrace.Reset()
        TimeTrace.Enable("")
        @Expect(TimeTrace.DEFAULT_PATH, "cjc-time-trace.json")
        TimeTrace.Reset()
    }
}
