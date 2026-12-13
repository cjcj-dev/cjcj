package cjcj::frontend

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.{CompilerDiagnosticHandler, Position, SourceManager}
import cjcj::basic.Range as BasicRange
import cjcj::chir.LocalLoweringReport

// The Local Mode target rejection must reach the user through the handler the CLI registers
// (FrontendTool.cj ConfigureFrontendDiagnostics -> CompilerDiagnosticHandler) whether or not the
// emission point had a source position, and the error count must keep the compile failed.
// Each case checks the count and the printed text separately so a lost message cannot hide
// behind a correct count.
@Test
public class LocalLoweringDiagnosticsTest {
    private static let SOURCE: String = "package p\n\nfunc localProbe(): Unit {\n    ()\n}\n"

    private func Run(make: (UInt64) -> ArrayList<LocalLoweringReport>, fallback: String): (UInt64, UInt64, String) {
        var result: (UInt64, UInt64, String) = (0, 0, "")
        try (diag = DiagnosticEngine()) {
            let sm = SourceManager()
            let fileID = sm.AddSource("local_target.cj", SOURCE)
            diag.SetSourceManager(sm)
            let handler = CompilerDiagnosticHandler(diag.AsBasicDiagnosticEngine(), noColor: true)
            handler.SetOutToStringStream()
            diag.AsBasicDiagnosticEngine().RegisterHandler(handler)
            DiagnoseLocalLoweringReports(diag, make(fileID), fallback)
            let out = handler.GetOutString()
            let printed = diag.AsBasicDiagnosticEngine().GetErrorPrintCount()
            println("LOCAL_LOWERING_DIAG errors=${diag.GetErrorCount()} printed=${printed} out=<<${out}>>")
            result = (diag.GetErrorCount(), printed, out)
        }
        return result
    }

    private func Located(fileID: UInt64, name: String): LocalLoweringReport {
        return LocalLoweringReport(name, "CJ_MCC_StartLocalRegion",
            (true, BasicRange(Position(fileID, 3, 1), Position(fileID, 3, 2))))
    }

    private func Positionless(name: String): LocalLoweringReport {
        return LocalLoweringReport(name, "llvm.cj.malloc.local.array", (false, BasicRange()))
    }

    @TestCase
    public func LocatedReportPrintsWithLocation(): Unit {
        let report = Located(0, "localProbe")
        let (errors, printed, out) = Run({ id => ArrayList<LocalLoweringReport>([Located(id, "localProbe")]) }, "")
        @Expect(errors, 1)
        @Expect(printed, 1)
        @Expect(out.contains(report.Message()), true)
        @Expect(out.contains("local_target.cj:3:1"), true)
    }

    @TestCase
    public func PositionlessReportIsPrinted(): Unit {
        let report = Positionless("<module>")
        let (errors, printed, out) = Run({ _ => ArrayList<LocalLoweringReport>([Positionless("<module>")]) }, "")
        @Expect(errors, 1)
        @Expect(printed, 1)
        @Expect(out.contains(report.Message()), true)
        @Expect(out.contains("==>"), false)
    }

    @TestCase
    public func ValidFlagWithDefaultRangeIsPrinted(): Unit {
        let report = LocalLoweringReport("gen", "llvm.cj.maybe.local.write.ref", (true, BasicRange()))
        let (errors, printed, out) = Run({ _ => ArrayList<LocalLoweringReport>([
            LocalLoweringReport("gen", "llvm.cj.maybe.local.write.ref", (true, BasicRange()))]) }, "")
        @Expect(errors, 1)
        @Expect(printed, 1)
        @Expect(out.contains(report.Message()), true)
    }

    @TestCase
    public func MixedReportsAreAllPrinted(): Unit {
        let located = Located(0, "localProbe")
        let positionless = Positionless("$init")
        let (errors, printed, out) = Run({ id => ArrayList<LocalLoweringReport>([
            Positionless("$init"), Located(id, "localProbe")]) }, "")
        @Expect(errors, 2)
        @Expect(printed, 2)
        @Expect(out.contains(located.Message()), true)
        @Expect(out.contains(positionless.Message()), true)
    }

    @TestCase
    public func MissingReportStillPrintsTheRejection(): Unit {
        let fallback = "local mode lowering is only supported on Linux x86_64 GNU targets: codegen requested 'x'"
        let (errors, printed, out) = Run({ _ => ArrayList<LocalLoweringReport>() }, fallback)
        @Expect(errors, 1)
        @Expect(printed, 1)
        @Expect(out.contains(fallback), true)
    }

    // Several worker threads can each record a positionless rejection before the first exception unwinds;
    // the user must see every distinct one, and the count must match what is printed.
    @TestCase
    public func DistinctPositionlessReportsAreAllPrinted(): Unit {
        let first = Positionless("<module>")
        let second = LocalLoweringReport("$init", "llvm.cj.maybe.local.write.ref", (false, BasicRange()))
        let (errors, printed, out) = Run({ _ => ArrayList<LocalLoweringReport>([
            Positionless("<module>"),
            LocalLoweringReport("$init", "llvm.cj.maybe.local.write.ref", (false, BasicRange()))]) }, "")
        @Expect(errors, 2)
        @Expect(printed, 2)
        @Expect(out.contains(first.Message()), true)
        @Expect(out.contains(second.Message()), true)
        @Expect(out.contains("==>"), false)
    }

    // Repeating the same positionless rejection is still reported once (HasPrevDiag on begin and message).
    @TestCase
    public func RepeatedPositionlessReportIsPrintedOnce(): Unit {
        let report = Positionless("<module>")
        let (errors, printed, out) = Run({ _ => ArrayList<LocalLoweringReport>([
            Positionless("<module>"), Positionless("<module>")]) }, "")
        @Expect(errors, 1)
        @Expect(printed, 1)
        @Expect(out.contains(report.Message()), true)
    }
}
