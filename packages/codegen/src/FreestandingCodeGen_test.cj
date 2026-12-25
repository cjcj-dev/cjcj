package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{ARENA_INVALID_ID, Attribute, ChirArenaPackage, ExprKind, FuncKind, INVALID_LOCATION}
import cjcj::chir.opt.ChirPassManager
import cjcj::option.{ArchType, GlobalOptions, OSType, OptimizationLevel, OutputMode, TripleInfo}
import cjcj::utils.OverflowStrategy
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private func BuildFreestandingPackageFixture(pkgName: String, freestanding: Bool): ChirArenaPackage {
    let b = CGFixture(pkgName)
    let pkg = b.pkg
    let u32 = b.GetUInt32Ty()
    let i64 = b.GetInt64Ty()

    // @C struct Header { tag: UInt32, words: UInt32 }
    let headerDef = b.CreateStructDef(pkgName, "AllocHeader")
    var row = headerDef.row
    row.isCStruct = true
    pkg.typeArena.SetDefinition(headerDef.id, row)
    pkg.definitions.add(headerDef.id)
    let headerTy = b.GetStructTy(headerDef, ArrayList<ArenaTypeRef>())
    headerDef.SetType(headerTy)
    headerDef.AddField("tag", u32)
    headerDef.AddField("words", u32)

    // Package global variable
    let gv = b.CreateGlobalVar(b.GetRefTy(u32), "bump_cursor", srcCodeIdentifier: "bump_cursor",
        rawMangledName: "bump_cursor", packageName: pkgName)
    let _ = gv

    // Package init function (pruned in freestanding mode, retained in hosted mode).
    let voidSig = b.GetFuncTy(ArrayList<ArenaTypeRef>(), b.GetVoidTy())
    let initFn = b.CreateFunction(voidSig, "_CGP_" + pkgName + "_init",
        srcCodeIdentifier: "pkg_init", packageName: pkgName)
    initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
    let initBody = CGGroup(initFn)
    initBody.Block()
    initBody.Entry().Exit()
    pkg.typeArena.SetPackageInitFuncIds(initFn.id, ARENA_INVALID_ID)

    // foreign func ext_bump_notify(v: UInt32): UInt32
    let extSig = b.GetFuncTy(ArrayList<ArenaTypeRef>([u32]), u32, isCFunc: true)
    let extFn = b.CreateFunction(extSig, "ext_bump_notify", srcCodeIdentifier: "ext_bump_notify",
        packageName: pkgName)
    extFn.EnableAttr(Attribute.FOREIGN)

    // @C public func CJ_MCC_NewArray8(ti: UInt32, n: Int64): UInt32
    // Exercises throwing overflow ADD (which in hosted mode pulls rt$CreateOverflowException_msg + string literal!),
    // foreign CFunc call, and indirect CFunc callback call.
    let cSig = b.GetFuncTy(ArrayList<ArenaTypeRef>([u32, i64, extSig]), u32, isCFunc: freestanding)
    let allocFn = b.CreateFunction(cSig, "CJ_MCC_NewArray8", srcCodeIdentifier: "CJ_MCC_NewArray8",
        rawMangledName: "CJ_MCC_NewArray8", packageName: pkgName)
    allocFn.EnableAttr(Attribute.PUBLIC)
    let pTi = allocFn.Param(u32, INVALID_LOCATION)
    let pN = allocFn.Param(i64, INVALID_LOCATION)
    let pCb = allocFn.Param(extSig, INVALID_LOCATION)
    let _ = pN

    let body = CGGroup(allocFn)
    let entry = body.Block()
    let okBlock = body.Block()
    let errBlock = body.Block()
    errBlock.LandingPad()

    let retSlot = entry.Allocate(b.GetRefTy(u32), u32)
    retSlot.ReturnSlot()
    let one = entry.Constant(u32, 1u64)
    let sum = entry.TryBinary(u32, ExprKind.ADD, pTi, one, okBlock, errBlock)
    sum.SetOverflowStrategy(OverflowStrategy.THROWING)

    let notified = okBlock.Apply(u32, extFn, args: [sum])
    let finalVal = okBlock.Apply(u32, pCb, args: [notified])
    okBlock.Store(finalVal, retSlot)
    okBlock.Exit()
    errBlock.Exit()

    if (freestanding) {
        ChirPassManager.PruneFreestandingPackageInits(pkg)
    }
    return FrozenPackage(pkg)
}

private func EmitFullPackageIR(pkg: ChirArenaPackage, arch: ArchType, os: OSType,
    freestanding: Bool, optLevel!: OptimizationLevel = OptimizationLevel.O0,
    hostedMainModule!: Bool = false): String {
    let opts = GlobalOptions()
    opts.target = TripleInfo()
    opts.target.arch = arch
    opts.target.os = os
    opts.outputMode = OutputMode.STATIC_LIB
    opts.optimizationLevel = optLevel
    opts.disableCodegenConcurrency = true
    opts.freestanding = freestanding
    if (freestanding) {
        opts.implicitPrelude = false
        opts.disableReflection = true
    }

    let diag = DiagnosticEngine()
    let cgPkgCtx = TestCodeGenContext(pkg, opts, false, diag)
    try {
        let splitter = CHIRSplitter(cgPkgCtx)
        let subPackages = splitter.SplitCHIRPackage()
        for (sub in subPackages) {
            if (!freestanding && !hostedMainModule) {
                sub.mainModule = false
            }
            let llvmCtx = LLVMContextHandle.Create()
            cgPkgCtx.AddCGModule(CGModule(sub, cgPkgCtx, llvmContext: llvmCtx))
        }
        GenSubCHIRPackages(cgPkgCtx)
        var combined = ""
        for (cgMod in cgPkgCtx.GetCGModules()) {
            let handle = cgMod.GetLLVMModule().getOrThrow()
            let verified = VerifyModule(handle)
            if (!verified.ok) {
                throw IllegalStateException("LLVM VerifyModule failed: " + verified.message)
            }
            combined += handle.PrintToString()
        }
        return combined
    } finally {
        for (handle in cgPkgCtx.ReleaseLLVMModules()) {
            handle.close()
        }
        cgPkgCtx.Clear()
    }
}

@Test
public class FreestandingCodeGenTest {
    @TestCase
    public func FreestandingSuppressesStringMaterializePackageInitGcRuntimeAndExceptionHelpersOnX86AndWasm(): Unit {
        // Positive control 1: hosted mainModule requires std.core.reportResetFailureV1, whereas freestanding mainModule succeeds without std.core.
        let hostedMainPkg = BuildFreestandingPackageFixture("rt_hosted_main", false)
        var sawMissingResetHelper = false
        try {
            let _ = EmitFullPackageIR(hostedMainPkg, ArchType.X86_64, OSType.LINUX, false, hostedMainModule: true)
        } catch (e: IllegalStateException) {
            sawMissingResetHelper = e.message.contains("reportResetFailureV1")
        }
        @Expect(sawMissingResetHelper)

        // Positive control 2: hosted partition IR emits cjstring.materialize, CJ_MCC_PackageInit*, and gc "cangjie".
        let hostedPkg = BuildFreestandingPackageFixture("rt_hosted_ctrl", false)
        let hostedIR = EmitFullPackageIR(hostedPkg, ArchType.X86_64, OSType.LINUX, false)
        @Expect(hostedIR.contains(".cjstring.materialize."))
        @Expect(hostedIR.contains("CJ_MCC_PackageInit"))
        @Expect(hostedIR.contains("gc \"cangjie\""))

        for ((arch, os) in [(ArchType.X86_64, OSType.LINUX), (ArchType.WASM32, OSType.WASI)]) {
            for (opt in [OptimizationLevel.O0, OptimizationLevel.O2]) {
                let fsPkg = BuildFreestandingPackageFixture("rt_bare", true)
                let ir = EmitFullPackageIR(fsPkg, arch, os, true, optLevel: opt)
                @Expect(ir.contains("define ") && ir.contains("@CJ_MCC_NewArray8("))
                @Expect(ir.contains("llvm.trap"))
                @Expect(!ir.contains(".cjstring.materialize."))
                @Expect(!ir.contains("CJ_MCC_PackageInit"))
                @Expect(!ir.contains("gc \"cangjie\""))
                @Expect(!ir.contains("\"cjstub\""))
                @Expect(!ir.contains("\"c2cj\""))
                @Expect(!ir.contains("\"cj2c\""))
                @Expect(!ir.contains("CJ_MCC_N2CStub"))
                @Expect(!ir.contains("CJ_MCC_C2NStub"))
                @Expect(!ir.contains("cangjie_sdk_version"))
                @Expect(!ir.contains("reportResetFailureV1"))
                @Expect(!ir.contains("rt$CreateOverflowException_msg"))
                @Expect(!ir.contains("OutOfMemoryError"))
                @Expect(!ir.contains("AllocHeader.ti"))
                @Expect(!ir.contains("AllocHeader.tt"))
                @Expect(!ir.contains(".cj.wasm.static_roots"))
                @Expect(!ir.contains("cjw_static_root_table_register"))
            }
        }
    }

    @TestCase
    public func IncrementalCGUContentHashDistinguishesFreestandingFlag(): Unit {
        let pkg = BuildFreestandingPackageFixture("rt_hash_pkg", true)
        let baseOpts = GlobalOptions()
        baseOpts.target = TripleInfo()
        baseOpts.target.arch = ArchType.X86_64
        baseOpts.target.os = OSType.LINUX
        baseOpts.outputMode = OutputMode.STATIC_LIB
        baseOpts.freestanding = true
        baseOpts.implicitPrelude = false
        baseOpts.disableReflection = true

        let diag = DiagnosticEngine()
        let cgPkgCtx = TestCodeGenContext(pkg, baseOpts, false, diag)
        try {
            let splitter = CHIRSplitter(cgPkgCtx)
            let subPackages = splitter.SplitCHIRPackage()
            for (sub in subPackages) {
                cgPkgCtx.AddCGModule(CGModule(sub, cgPkgCtx, llvmContext: LLVMContextHandle.Create()))
            }
            GenSubCHIRPackages(cgPkgCtx)
            let handle = cgPkgCtx.GetCGModules()[0].GetLLVMModule().getOrThrow()

            let hostedOpts = GlobalOptions(baseOpts)
            hostedOpts.freestanding = false
            let hashHosted = ComputeCGUContentHash(handle, hostedOpts, None, "rt_hash_pkg", 0, 1).getOrThrow()
            let hashFreestanding = ComputeCGUContentHash(handle, baseOpts, None, "rt_hash_pkg", 0, 1).getOrThrow()
            @Expect(hashHosted != hashFreestanding)
        } finally {
            for (handle in cgPkgCtx.ReleaseLLVMModules()) {
                handle.close()
            }
            cgPkgCtx.Clear()
        }
    }
}
