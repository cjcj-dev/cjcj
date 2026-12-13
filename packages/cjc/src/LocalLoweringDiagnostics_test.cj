package cjc

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.{CompilerDiagnosticHandler, DiagnosticEngine as BasicDiagnosticEngine, SourceManager}
import cjcj::chir.{ArenaNoHeapAllocChecker, ArenaNoWriteBarrierRecChecker, CHIRBuilder, CHIRContext, CHIRMode,
    FixturePackage, LocalLoweringReport, LocalLoweringTargetChecker, LocalLoweringUnsupportedException, ModalInfo, Type}
import cjcj::codegen.{CGModule, CGPkgContext, CHIRData, IRBuilder2, SubCHIRPackage}
import cjcj::frontend.{DiagnoseLocalLoweringReports, DiagnosticEngine, GenWithLocalLoweringDiagnostics}
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{ArchType, EnvironmentType, GlobalOptions, OSType, TripleInfo}

@Test
public class LocalLoweringDiagnosticsTest {
    private static let SOURCE: String = "package p\n\nfunc localProbe(): Unit {\n    ()\n}\n"

    private func PrintReports(reports: ArrayList<LocalLoweringReport>): (UInt64, UInt64, String) {
        var result: (UInt64, UInt64, String) = (0, 0, "")
        try (diag = DiagnosticEngine()) {
            let sm = SourceManager()
            let _ = sm.AddSource("local_target.cj", SOURCE)
            diag.SetSourceManager(sm)
            let handler = CompilerDiagnosticHandler(diag.AsBasicDiagnosticEngine(), noColor: true)
            handler.SetOutToStringStream()
            diag.AsBasicDiagnosticEngine().RegisterHandler(handler)
            DiagnoseLocalLoweringReports(diag, reports, "")
            let out = handler.GetOutString()
            let printed = diag.AsBasicDiagnosticEngine().GetErrorPrintCount()
            println("LOCAL_LOWERING_DIAG errors=${diag.GetErrorCount()} printed=${printed} out=<<${out}>>")
            result = (diag.GetErrorCount(), printed, out)
        }
        return result
    }

    // Runs the production rejection boundary of GenPackageModules (GenWithLocalLoweringDiagnostics) around
    // `gen`, with the same CLI handler as PrintReports, and returns whether CodeGen output survived, the gate's reports,
    // the error count, the printed count and the printed text.
    private func RunBridge(gen: (LocalLoweringTargetChecker) -> Bool): (Bool, ArrayList<LocalLoweringReport>, UInt64,
        UInt64, String) {
        var result: (Bool, ArrayList<LocalLoweringReport>, UInt64, UInt64, String) = (false,
            ArrayList<LocalLoweringReport>(), 0, 0, "")
        try (diag = DiagnosticEngine()) {
            let sm = SourceManager()
            let _ = sm.AddSource("local_target.cj", SOURCE)
            diag.SetSourceManager(sm)
            let handler = CompilerDiagnosticHandler(diag.AsBasicDiagnosticEngine(), noColor: true)
            handler.SetOutToStringStream()
            diag.AsBasicDiagnosticEngine().RegisterHandler(handler)
            let checker = LocalLoweringTargetChecker(WasmWasiOptions().SupportsLocalModeLowering())
            let generated = GenWithLocalLoweringDiagnostics(diag, checker, { => gen(checker) })
            let out = handler.GetOutString()
            let printed = diag.AsBasicDiagnosticEngine().GetErrorPrintCount()
            println("LOCAL_LOWERING_BRIDGE generated=${generated.isSome()} errors=${diag.GetErrorCount()} printed=${printed} out=<<${out}>>")
            result = (generated.isSome(), checker.GetReports(), diag.GetErrorCount(), printed, out)
        }
        return result
    }

    private func WasmWasiOptions(): GlobalOptions {
        let options = GlobalOptions()
        options.host = TripleInfo()
        let target = TripleInfo()
        target.arch = ArchType.WASM32
        target.os = OSType.WASI
        target.env = EnvironmentType.NOT_AVAILABLE
        options.target = target
        return options
    }

    // The real IRBuilder2 emission point on wasm32-wasi with no CHIR function or expression attached: the
    // gate's report is genuinely positionless ('<module>'), the case the bridge used to drop. The gate's
    // exception leaves through the caller.
    private func EmitArray(options: GlobalOptions, checker: LocalLoweringTargetChecker, local: Bool): Unit {
        let context = CHIRContext()
        let builder = CHIRBuilder(context)
        let pkg = builder.CreatePackage("local_lowering_diagnostics_test")
        let basicDiag = BasicDiagnosticEngine()
        let pkgContext = CGPkgContext(CHIRData(context, pkg), options, false,
            FixturePackage(pkg, freeze: true, metadata: false),
            ArenaNoHeapAllocChecker(basicDiag), ArenaNoWriteBarrierRecChecker(basicDiag), CachedMangleMap(),
            localLoweringChecker: checker)
        let module = CGModule(SubCHIRPackage(1), pkgContext)
        try {
            let fnTy = context.GetFuncTy(ArrayList<Type>(), context.GetUnitTy())
            let signature = module.BuildCallSignature(fnTy)
            let fn = module.GetOrInsertFunction("emit_local_diag_probe", signature.LLVMType())
            try (ir = IRBuilder2(module)) {
                ir.SetInsertPoint(ir.CreateBasicBlockAtEnd(fn, "entry"))
                let modal = if (local) { ModalInfo(CHIRMode.MUST) } else { ModalInfo() }
                let arrayTy = context.GetRawArrayTy(context.GetUInt8Ty(), modal: modal)
                ir.AllocateArray(arrayTy, ir.GetInt64(4))
            }
        } finally {
            module.Clear()
            pkgContext.Clear()
        }
    }

    private func EmitLocalArray(local: Bool): (Bool, ArrayList<LocalLoweringReport>, String) {
        let options = WasmWasiOptions()
        let checker = LocalLoweringTargetChecker(options.SupportsLocalModeLowering())
        var rejected = false
        var other = ""
        try {
            EmitArray(options, checker, local)
        } catch (_: LocalLoweringUnsupportedException) {
            rejected = true
        } catch (e: Exception) {
            other = e.message
        }
        return (rejected, checker.GetReports(), other)
    }

    @TestCase
    public func EmitterPositionlessReportIsPrinted(): Unit {
        let (rejected, reports, other) = EmitLocalArray(true)
        @Expect(rejected, true)
        @Expect(other, "")
        @Assert(reports.size, 1)
        @Expect(reports[0].position[0], false)
        let (errors, printed, out) = PrintReports(reports)
        @Expect(errors, 1)
        @Expect(printed, 1)
        @Expect(out.contains(reports[0].Message()), true)
    }

    @TestCase
    public func EmitterOrdinaryArrayReportsNothing(): Unit {
        let (rejected, reports, other) = EmitLocalArray(false)
        @Expect(rejected, false)
        @Expect(other, "")
        @Expect(reports.size, 0)
    }

    // The production catch: the real wasm32-wasi emitter throws out of the CodeGen closure into
    // GenWithLocalLoweringDiagnostics, which must print the positionless '<module>' rejection.
    @TestCase
    public func BridgePrintsEmitterPositionlessRejection(): Unit {
        let (generated, reports, errors, printed, out) = RunBridge({ checker =>
            EmitArray(WasmWasiOptions(), checker, true)
            true
        })
        @Expect(generated, false)
        @Assert(reports.size, 1)
        @Expect(reports[0].position[0], false)
        @Expect(reports[0].functionName, "<module>")
        @Expect(errors, 1)
        @Expect(printed, 1)
        @Expect(out.contains(reports[0].Message()), true)
        @Expect(out.contains("==>"), false)
    }

    // A rejection recorded by another worker (the gate's own Check with no function or expression) plus the
    // real emitter's: both distinct positionless rejections reach the user through the production catch.
    @TestCase
    public func BridgePrintsEveryDistinctPositionlessRejection(): Unit {
        let (generated, reports, errors, printed, out) = RunBridge({ checker =>
            try {
                checker.Check("llvm.cj.maybe.local.write.ref", None, None)
            } catch (_: LocalLoweringUnsupportedException) {}
            EmitArray(WasmWasiOptions(), checker, true)
            true
        })
        @Expect(generated, false)
        @Assert(reports.size, 2)
        @Expect(reports[0].Message() != reports[1].Message(), true)
        @Expect(errors, 2)
        @Expect(printed, 2)
        @Expect(out.contains(reports[0].Message()), true)
        @Expect(out.contains(reports[1].Message()), true)
    }

    @TestCase
    public func BridgeKeepsOrdinaryCodegenOutput(): Unit {
        let (generated, reports, errors, printed, out) = RunBridge({ checker =>
            EmitArray(WasmWasiOptions(), checker, false)
            true
        })
        @Expect(generated, true)
        @Expect(reports.size, 0)
        @Expect(errors, 0)
        @Expect(printed, 0)
        @Expect(out, "")
    }
}
