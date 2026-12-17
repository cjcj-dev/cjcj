package cjcj::codegen

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine
import cjcj::chir.{CHIRMode, IsLocalLoweringSymbol, LOCAL_LOWERING_TARGET_MESSAGE, LocalLoweringReport,
    LocalLoweringTargetChecker, LocalLoweringUnsupportedException, ModalInfo}
import cjcj::option.{ArchType, EnvironmentType, GlobalOptions, OSType, TripleInfo}

// Drive the real IRBuilder2 emitters so the gate observes the symbol selected by CodeGen.
@Test
public class LocalLoweringTargetTest {
    private func Target(arch: ArchType, os: OSType, env: EnvironmentType): TripleInfo {
        let triple = TripleInfo()
        triple.arch = arch
        triple.os = os
        triple.env = env
        return triple
    }

    private func Emit(target: TripleInfo, local: Bool, region: Bool,
        aggregate!: Option<ModalWriteKind> = None): (Bool, ArrayList<LocalLoweringReport>) {
        let context = CGFixture("local_lowering_target_test")
        let pkg = context.pkg
        let options = GlobalOptions()
        options.host = TripleInfo()
        options.target = target
        let diag = DiagnosticEngine()
        let checker = LocalLoweringTargetChecker(options.SupportsLocalModeLowering())
        let pkgContext = TestCodeGenContext(FrozenPackage(pkg), options, false,
            diag,
            localLoweringChecker: checker)
        let module = CGModule(SubCHIRPackage(1), pkgContext)
        var rejected = false
        var other = ""
        try {
            let ctx = module.GetLLVMContext()
            let refTy = ArenaCGType.GetRefType(ctx)
            let fn = module.GetOrInsertFunction("emit_local_probe",
                ArenaCGType.GetCodeGenFunctionType(ctx, unsafe { LLVMVoidTypeInContext(ctx.raw) },
                    ArrayList<LLVMTypeRef>([refTy])))
            try (ir = IRBuilder2(module)) {
                ir.SetInsertPoint(ir.CreateBasicBlockAtEnd(fn, "entry"))
                try {
                    if (let Some(writeKind) <- aggregate) {
                        let layout = ir.CreateAnonymousStructType(ArrayList<LLVMTypeRef>([refTy]))
                        let owner = unsafe { LLVMGetParam(fn, 0u32) }
                        let slot = ir.GetPayloadFromObject(owner)
                        let source = ir.CreateEntryAlloca(layout)
                        let call = ir.CallGCWriteAgg(layout,
                            ArrayList<LLVMValueRef>([owner, slot, source, ir.GetInt64(Int64(module.GetTypeSize(layout)))]),
                            writeKind: writeKind)
                        let expected = match (writeKind) {
                            case ModalWriteKind.ORDINARY => "llvm.cj.gcwrite.struct"
                            case _ => "llvm.cj.maybe.local.write.struct"
                        }
                        @Expect(ir.DirectCalleeName(call), expected + ".p0.i64")
                    } else if (region) {
                        ir.CallIntrinsicFunction(unsafe { LLVMVoidTypeInContext(ir.GetLLVMContext().raw) },
                            "CJ_MCC_StartLocalRegion", ArrayList<CGValue>(), ArrayList<String>())
                    } else {
                        let modal = if (local) { ModalInfo(CHIRMode.MUST) } else { ModalInfo() }
                        let arrayTy = context.GetRawArrayTy(context.GetUInt8Ty(), modal: modal)
                        @Expect(arrayTy.IsLocalRegion(), local)
                        ir.AllocateArray(arrayTy, ir.GetInt64(4))
                    }
                } catch (_: LocalLoweringUnsupportedException) {
                    rejected = true
                } catch (e: Exception) {
                    other = e.message
                }
            }
        } finally {
            module.Clear()
            pkgContext.Clear()
        }
        let reports = checker.GetReports()
        @Expect(other, "")
        println("LOCAL_LOWERING_TARGET target=${target.ArchToString()}-${target.OSToString()} local=${local} region=${region} rejected=${rejected} reports=${reports.size} other=${other}")
        return (rejected, reports)
    }

    @TestCase
    public func LocalArrayRejectedOnWasm(): Unit {
        let (rejected, reports) = Emit(Target(ArchType.WASM32, OSType.WASI, EnvironmentType.NOT_AVAILABLE), true, false)
        @Expect(rejected, true)
        @Assert(reports.size, 1)
        @Expect(reports[0].symbol, "llvm.cj.malloc.local.array")
        @Expect(reports[0].Message().startsWith(LOCAL_LOWERING_TARGET_MESSAGE), true)
    }

    @TestCase
    public func LocalArrayRejectedOnAarch64Linux(): Unit {
        let (rejected, reports) = Emit(Target(ArchType.AARCH64, OSType.LINUX, EnvironmentType.GNU), true, false)
        @Expect(rejected, true)
        @Expect(reports.size, 1)
    }

    @TestCase
    public func OrdinaryArrayPassesOnWasm(): Unit {
        let (rejected, reports) = Emit(Target(ArchType.WASM32, OSType.WASI, EnvironmentType.NOT_AVAILABLE), false, false)
        @Expect(rejected, false)
        @Expect(reports.size, 0)
    }

    @TestCase
    public func RegionBoundaryRejectedOnWasm(): Unit {
        let (rejected, reports) = Emit(Target(ArchType.WASM32, OSType.WASI, EnvironmentType.NOT_AVAILABLE), false, true)
        @Expect(rejected, true)
        @Assert(reports.size, 1)
        @Expect(reports[0].symbol, "CJ_MCC_StartLocalRegion")
    }

    @TestCase
    public func LinuxX64GnuKeepsLocalLowering(): Unit {
        let linux = Target(ArchType.X86_64, OSType.LINUX, EnvironmentType.GNU)
        let (arrayRejected, arrayReports) = Emit(linux, true, false)
        @Expect(arrayRejected, false)
        @Expect(arrayReports.size, 0)
        let (regionRejected, regionReports) = Emit(linux, false, true)
        @Expect(regionRejected, false)
        @Expect(regionReports.size, 0)
    }

    @TestCase
    public func LinuxX64GnuEmitsLocalAggregateBarriers(): Unit {
        let linux = Target(ArchType.X86_64, OSType.LINUX, EnvironmentType.GNU)
        for (kind in [ModalWriteKind.MAYBE_LOCAL, ModalWriteKind.DEMODE]) {
            let (rejected, reports) = Emit(linux, false, false, aggregate: Some(kind))
            @Expect(rejected, false)
            @Expect(reports.size, 0)
        }
    }

    @TestCase
    public func LocalAggregateWritesDiagnoseUnsupportedTargets(): Unit {
        let wasm = Target(ArchType.WASM32, OSType.WASI, EnvironmentType.NOT_AVAILABLE)
        let arm = Target(ArchType.AARCH64, OSType.LINUX, EnvironmentType.GNU)
        for (target in [wasm, arm]) {
            for (kind in [ModalWriteKind.MAYBE_LOCAL, ModalWriteKind.DEMODE]) {
                let (rejected, reports) = Emit(target, false, false, aggregate: Some(kind))
                @Expect(rejected, true)
                @Assert(reports.size, 1)
                @Expect(reports[0].symbol, "llvm.cj.maybe.local.write.struct")
                @Expect(reports[0].Message(),
                    LOCAL_LOWERING_TARGET_MESSAGE + ": '<module>' needs 'llvm.cj.maybe.local.write.struct'")
            }
        }
    }

    @TestCase
    public func OrdinaryAggregateWritePassesOnWasm(): Unit {
        let wasm = Target(ArchType.WASM32, OSType.WASI, EnvironmentType.NOT_AVAILABLE)
        let (rejected, reports) = Emit(wasm, false, false, aggregate: Some(ModalWriteKind.ORDINARY))
        @Expect(rejected, false)
        @Expect(reports.size, 0)
    }

    @TestCase
    public func SymbolSetIsExactlyLocalLowering(): Unit {
        @Expect(IsLocalLoweringSymbol("llvm.cj.maybe.local.write.ref"), true)
        @Expect(IsLocalLoweringSymbol("llvm.cj.maybe.local.write.struct"), true)
        @Expect(IsLocalLoweringSymbol("llvm.cj.demode.write.ref"), true)
        @Expect(IsLocalLoweringSymbol("CJ_MCC_EndLocalRegion"), true)
        @Expect(IsLocalLoweringSymbol("llvm.cj.malloc.object"), false)
        @Expect(IsLocalLoweringSymbol("llvm.cj.gcwrite.ref"), false)
        @Expect(IsLocalLoweringSymbol("llvm.cj.gcwrite.struct"), false)
        @Expect(IsLocalLoweringSymbol("llvm.cj.alloca.generic"), false)
    }
}
