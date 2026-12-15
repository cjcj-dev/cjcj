package cjcj::codegen

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::basic.DiagnosticEngine
import cjcj::chir.{ARENA_INVALID_ID, FuncKind}
import cjcj::option.{ArchType, GlobalOptions, OSType, OptimizationLevel}

private func BuildPrespecModuleIR(targetOS: OSType, targetArch: ArchType, optLevel: OptimizationLevel): String {
    let b = CGFixture("prespec_target_pkg")
    let opts = GlobalOptions()
    opts.target.os = targetOS
    opts.target.arch = targetArch
    opts.disableCodegenConcurrency = true
    opts.displayLineInfo = false
    opts.optimizationLevel = optLevel
    let diag = DiagnosticEngine()
    let pkgCtx = TestCodeGenContext(FrozenPackage(b.pkg), opts, false, diag)
    try {
        let mod = CGModule(SubCHIRPackage(1, index: 0), pkgCtx)
        pkgCtx.AddCGModule(mod)
        let decls = pkgCtx.arenaDeclarations
        let voidFnTy = decls.GetFuncTy(ArrayList<ArenaTypeRef>(), decls.GetVoidTy())
        let pkgInit = decls.CreateFunction(voidFnTy, "_CGP18prespec_target_pkgiiHv", packageName: "prespec_target_pkg")
        pkgInit.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        decls.pkg.typeArena.SetPackageInitFuncIds(pkgInit.id, ARENA_INVALID_ID)

        let tiType = ArenaCGType.GetOrCreateTypeInfoType(mod.GetLLVMContext())
        let staticGIName = "std.core:Box<Int64>.ti"
        let staticGI = GetOrInsertCodeGenGlobal(mod, staticGIName, tiType)
        unsafe {
            LLVMSetInitializer(staticGI, LLVMConstNull(tiType))
            LLVMSetLinkage(staticGI, LLVMLinkageValue(LLVMLinkage.External))
            LLVMSetGlobalConstant(staticGI, 0)
        }
        mod.GetCGContext().RegisterStaticGIName(staticGIName)

        GenSubCHIRPackages(pkgCtx)

        let moduleHandle = mod.GetLLVMModule().getOrThrow()
        @Assert(VerifyModule(moduleHandle).ok)
        return moduleHandle.PrintToString()
    } finally {
        pkgCtx.Clear()
    }
}

@Test
public class PrespecializedTypeInfoTargetTest {
    @TestCase
    public func emitsPrespecializedTypeInfoAcrossNativeTargetsWithPlatformComdat(): Unit {
        let nativeTargets = [
            (OSType.LINUX, ArchType.X86_64, true),
            (OSType.LINUX, ArchType.AARCH64, true),
            (OSType.WINDOWS, ArchType.X86_64, true),
            (OSType.DARWIN, ArchType.AARCH64, false),
            (OSType.DARWIN, ArchType.X86_64, false),
            (OSType.IOS, ArchType.AARCH64, false)
        ]
        for ((os, arch, expectsComdat) in nativeTargets) {
            let ir = BuildPrespecModuleIR(os, arch, OptimizationLevel.O2)
            @Expect(ir.contains("@\"std.core:Box<Int64>.ti.cjcj.prespec\" = linkonce_odr global"), true)
            @Expect(ir.contains("\"CFileKlass\""), true)
            @Expect(ir.contains("$\"std.core:Box<Int64>.ti.cjcj.prespec\" = comdat any"), expectsComdat)
        }
    }

    @TestCase
    public func skipsPrespecializedTypeInfoOnWasmAndO0(): Unit {
        let wasmIR = BuildPrespecModuleIR(OSType.WASI, ArchType.WASM32, OptimizationLevel.O2)
        @Expect(wasmIR.contains(".cjcj.prespec"), false)

        let o0IR = BuildPrespecModuleIR(OSType.LINUX, ArchType.AARCH64, OptimizationLevel.O0)
        @Expect(o0IR.contains(".cjcj.prespec"), false)
    }
}
