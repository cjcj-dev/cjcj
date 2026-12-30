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

    @TestCase
    public func preservesGlobalAttributesOnPrespecializedTypeInfoRecord(): Unit {
        let b = CGFixture("prespec_attrs_pkg")
        let opts = GlobalOptions()
        opts.target.os = OSType.LINUX
        opts.target.arch = ArchType.X86_64
        opts.disableCodegenConcurrency = true
        opts.displayLineInfo = false
        opts.optimizationLevel = OptimizationLevel.O2
        let diag = DiagnosticEngine()
        let pkgCtx = TestCodeGenContext(FrozenPackage(b.pkg), opts, false, diag)
        try {
            let mod = CGModule(SubCHIRPackage(1, index: 0), pkgCtx)
            pkgCtx.AddCGModule(mod)
            let decls = pkgCtx.arenaDeclarations
            let voidFnTy = decls.GetFuncTy(ArrayList<ArenaTypeRef>(), decls.GetVoidTy())
            let pkgInit = decls.CreateFunction(voidFnTy, "_CGP17prespec_attrs_pkgiiHv", packageName: "prespec_attrs_pkg")
            pkgInit.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            decls.pkg.typeArena.SetPackageInitFuncIds(pkgInit.id, ARENA_INVALID_ID)

            let tiType = ArenaCGType.GetOrCreateTypeInfoType(mod.GetLLVMContext())
            let staticGIName = "std.core:Future<Int64>.ti"
            let staticGI = GetOrInsertCodeGenGlobal(mod, staticGIName, tiType)
            unsafe {
                LLVMSetInitializer(staticGI, LLVMConstNull(tiType))
                LLVMSetLinkage(staticGI, LLVMLinkageValue(LLVMLinkage.External))
                LLVMSetGlobalConstant(staticGI, 0)
            }
            let expectedAttrs = [
                GC_KLASS_ATTR,
                "Future",
                GC_FINALIZER_ATTR,
                "Mutex",
                "Monitor",
                "WaitQueue",
                HAS_EXT_PART,
                NOT_MODIFIABLE_CLASS_ATTR
            ]
            for (attr in expectedAttrs) {
                addAttribute(staticGI, attr)
            }
            mod.GetCGContext().RegisterStaticGIName(staticGIName)

            GenSubCHIRPackages(pkgCtx)

            let moduleHandle = mod.GetLLVMModule().getOrThrow()
            @Assert(VerifyModule(moduleHandle).ok)
            var record = LLVMNullValue()
            try (cName = unsafe { LibC.mallocCString(staticGIName + ".cjcj.prespec") }.asResource()) {
                record = unsafe { LLVMGetNamedGlobal(moduleHandle.raw, cName.value) }
            }
            @Assert(!record.isNull())
            for (attr in expectedAttrs) {
                try (key = unsafe { LibC.mallocCString(attr) }.asResource()) {
                    let hasAttr = unsafe {
                        LLVMSelfhostGlobalVariableHasAttribute(record, key.value, UInt32(attr.size)) != 0
                    }
                    @Expect(hasAttr, true)
                }
            }
        } finally {
            pkgCtx.Clear()
        }
    }

    @TestCase
    public func topologicalSortStaticGIsIgnoresMissingSourcesAndDuplicateEdges(): Unit {
        let b = CGFixture("topo_sort_static_gi_pkg")
        let opts = GlobalOptions()
        opts.target.os = OSType.LINUX
        opts.target.arch = ArchType.X86_64
        let pkgCtx = TestCodeGenContext(FrozenPackage(b.pkg), opts, false, DiagnosticEngine())
        try {
            let mod = CGModule(SubCHIRPackage(1, index: 0), pkgCtx)
            let tiType = ArenaCGType.GetOrCreateTypeInfoType(mod.GetLLVMContext())
            let externalSrc = GetOrInsertCodeGenGlobal(mod, "ext.ti", tiType)
            let first = GetOrInsertCodeGenGlobal(mod, "first.ti", tiType)
            let second = GetOrInsertCodeGenGlobal(mod, "second.ti", tiType)
            // Missing source must not increment indegree; duplicate edges must not double-increment.
            mod.GetCGContext().AddDependentPartialOrderOfTypes(externalSrc, first)
            mod.GetCGContext().AddDependentPartialOrderOfTypes(second, first)
            mod.GetCGContext().AddDependentPartialOrderOfTypes(second, first)
            let sorted = TopologicalSortStaticGIs(mod, ArrayList<LLVMValueRef>([first, second]))
            @Expect(sorted.size, 2)
            @Expect(sorted[0].toUIntNative(), second.toUIntNative())
            @Expect(sorted[1].toUIntNative(), first.toUIntNative())
        } finally {
            pkgCtx.Clear()
        }
    }
}
