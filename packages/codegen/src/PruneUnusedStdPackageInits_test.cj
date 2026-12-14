package cjcj::codegen

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private func AddVoidFn(mod: LLVMModuleHandle, ctx: LLVMContextHandle, name: String): LLVMValueRef {
    let voidTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }
    let fnTy = unsafe { LLVMFunctionType(voidTy, CPointer<LLVMTypeRef>(), 0u32, 0) }
    var fn = LLVMNullValue()
    try (cs = unsafe { LibC.mallocCString(name) }.asResource()) {
        fn = unsafe { LLVMAddFunction(mod.raw, cs.value, fnTy) }
    }
    return fn
}

private func BuildCalls(ctx: LLVMContextHandle, caller: LLVMValueRef, callees: ArrayList<LLVMValueRef>): Unit {
    let voidTy = unsafe { LLVMVoidTypeInContext(ctx.raw) }
    let fnTy = unsafe { LLVMFunctionType(voidTy, CPointer<LLVMTypeRef>(), 0u32, 0) }
    var bb = LLVMBasicBlockRef(CPointer<LLVMOpaqueBasicBlock>())
    try (cs = unsafe { LibC.mallocCString("entry") }.asResource()) {
        bb = unsafe { LLVMAppendBasicBlockInContext(ctx.raw, caller, cs.value) }
    }
    try (builder = LLVMBuilderHandle.Create(ctx)) {
        unsafe { LLVMPositionBuilderAtEnd(builder.raw, bb) }
        for (callee in callees) {
            unsafe {
                let _ = LLVMBuildCall2(builder.raw, fnTy, callee, CPointer<LLVMValueRef>(), 0u32, EMPTY_CSTRING)
            }
        }
        unsafe { let _ = LLVMBuildRetVoid(builder.raw) }
    }
}

private func HasNamedFn(mod: LLVMModuleHandle, name: String): Bool {
    var fn = LLVMNullValue()
    try (cs = unsafe { LibC.mallocCString(name) }.asResource()) {
        fn = unsafe { LLVMGetNamedFunction(mod.raw, cs.value) }
    }
    return !fn.isNull()
}

@Test
public class PruneUnusedStdPackageInitsTest {
    @TestCase
    public func prunesUnusedPureStdInitsWhilePreservingUsedCoreAndUserPackages(): Unit {
        try (ctx = LLVMContextHandle.Create()) {
            try (mod = LLVMModuleHandle.Create("prune_unused_std", ctx)) {
                let fi = AddVoidFn(mod, ctx, "_CGP7defaultfiHv")
                let fl = AddVoidFn(mod, ctx, "_CGP7defaultflHv")
                let rf = AddVoidFn(mod, ctx, "_CGP7defaultifHv")

                let coreInit = AddVoidFn(mod, ctx, "_CGPatiiHv")
                let regexInit = AddVoidFn(mod, ctx, "_CGPbciiHv")
                let regexLit = AddVoidFn(mod, ctx, "_CGPbcilHv")
                let regexReset = AddVoidFn(mod, ctx, "_CGPbcifHv")
                let convertInit = AddVoidFn(mod, ctx, "_CGPaiiiHv")
                let mathInit = AddVoidFn(mod, ctx, "_CGPbgiiHv")
                let userPkgInit = AddVoidFn(mod, ctx, "_CGP5myPkgiiHv")

                BuildCalls(ctx, fi, ArrayList<LLVMValueRef>([coreInit, regexInit, convertInit, mathInit, userPkgInit]))
                BuildCalls(ctx, fl, ArrayList<LLVMValueRef>([regexLit]))
                BuildCalls(ctx, rf, ArrayList<LLVMValueRef>([regexReset]))

                // Simulate a real call into std.math only.
                let userMain = AddVoidFn(mod, ctx, "_CN7default6<main>Hv")
                let mathSin = AddVoidFn(mod, ctx, "_CNbg3sinHd")
                BuildCalls(ctx, userMain, ArrayList<LLVMValueRef>([mathSin]))

                let pruned = PruneUnusedStdPackageInitsInModules(ArrayList<LLVMModuleHandle>([mod]), "default")
                @Expect(pruned, 4)
                @Expect(HasNamedFn(mod, "_CGPbciiHv"), false)
                @Expect(HasNamedFn(mod, "_CGPbcilHv"), false)
                @Expect(HasNamedFn(mod, "_CGPbcifHv"), false)
                @Expect(HasNamedFn(mod, "_CGPaiiiHv"), false)
                @Expect(HasNamedFn(mod, "_CGPatiiHv"), true)
                @Expect(HasNamedFn(mod, "_CGPbgiiHv"), true)
                @Expect(HasNamedFn(mod, "_CGP5myPkgiiHv"), true)
            }
        }
    }

    @TestCase
    public func preservesStdInitWhenReferencedInSplitModuleOrViaTypeInfoOrFFI(): Unit {
        try (ctx = LLVMContextHandle.Create()) {
            try (mod0 = LLVMModuleHandle.Create("split_0", ctx)) {
                try (mod1 = LLVMModuleHandle.Create("split_1", ctx)) {
                    let fi = AddVoidFn(mod0, ctx, "_CGP7defaultfiHv")
                    let regexInit = AddVoidFn(mod0, ctx, "_CGPbciiHv")
                    let fsInit = AddVoidFn(mod0, ctx, "_CGPaniiHv")
                    let netInit = AddVoidFn(mod0, ctx, "_CGPafiiHv")
                    let envInit = AddVoidFn(mod0, ctx, "_CGPayiiHv")
                    let ioInit = AddVoidFn(mod0, ctx, "_CGPahiiHv")
                    let binInit = AddVoidFn(mod0, ctx, "_CGPariiHv")
                    let posixInit = AddVoidFn(mod0, ctx, "_CGPbdiiHv")
                    let convertInit = AddVoidFn(mod0, ctx, "_CGPaiiiHv")
                    BuildCalls(ctx, fi, ArrayList<LLVMValueRef>([
                        regexInit, fsInit, netInit, envInit, ioInit, binInit, posixInit, convertInit
                    ]))

                    // mod1 references std.regex via TypeInfo global and std.{fs,net,env,io,binary,posix} via C FFI.
                    let i8Ty = unsafe { LLVMInt8TypeInContext(ctx.raw) }
                    try (tiName = unsafe { LibC.mallocCString("std.regex:Regex.ti") }.asResource()) {
                        let gv = unsafe { LLVMAddGlobal(mod1.raw, i8Ty, tiName.value) }
                        unsafe { LLVMSetInitializer(gv, LLVMConstInt(i8Ty, 0u64, 0)) }
                    }
                    let worker = AddVoidFn(mod1, ctx, "_CN7default6workerHv")
                    let fsFfi = AddVoidFn(mod1, ctx, "CJ_FS_PathSize")
                    let netFfi = AddVoidFn(mod1, ctx, "CJ_MRT_SockCreate")
                    let envFfi = AddVoidFn(mod1, ctx, "CJ_ENV_GetVariable")
                    let ioFfi = AddVoidFn(mod1, ctx, "CJ_BUFFER_Read")
                    let binFfi = AddVoidFn(mod1, ctx, "CJ_Bswap64")
                    let osFfi = AddVoidFn(mod1, ctx, "CJ_OS_Uname")
                    BuildCalls(ctx, worker, ArrayList<LLVMValueRef>([fsFfi, netFfi, envFfi, ioFfi, binFfi, osFfi]))

                    let pruned = PruneUnusedStdPackageInitsInModules(
                        ArrayList<LLVMModuleHandle>([mod0, mod1]), "default")
                    @Expect(pruned, 1)
                    @Expect(HasNamedFn(mod0, "_CGPbciiHv"), true)
                    @Expect(HasNamedFn(mod0, "_CGPaniiHv"), true)
                    @Expect(HasNamedFn(mod0, "_CGPafiiHv"), true)
                    @Expect(HasNamedFn(mod0, "_CGPayiiHv"), true)
                    @Expect(HasNamedFn(mod0, "_CGPahiiHv"), true)
                    @Expect(HasNamedFn(mod0, "_CGPariiHv"), true)
                    @Expect(HasNamedFn(mod0, "_CGPbdiiHv"), true)
                    @Expect(HasNamedFn(mod0, "_CGPaiiiHv"), false)
                }
            }
        }
    }

    @TestCase
    public func abortsPruningWhenStdReflectIsUsed(): Unit {
        try (ctx = LLVMContextHandle.Create()) {
            try (mod = LLVMModuleHandle.Create("reflect_guard", ctx)) {
                let fi = AddVoidFn(mod, ctx, "_CGP7defaultfiHv")
                let regexInit = AddVoidFn(mod, ctx, "_CGPbciiHv")
                let reflectInit = AddVoidFn(mod, ctx, "_CGPamiiHv")
                BuildCalls(ctx, fi, ArrayList<LLVMValueRef>([regexInit, reflectInit]))

                let mainFn = AddVoidFn(mod, ctx, "_CN7default6<main>Hv")
                let pkgInfoGet = AddVoidFn(mod, ctx, "_CNam11PackageInfo3getHRNat6StringE")
                BuildCalls(ctx, mainFn, ArrayList<LLVMValueRef>([pkgInfoGet]))

                let pruned = PruneUnusedStdPackageInitsInModules(ArrayList<LLVMModuleHandle>([mod]), "default")
                @Expect(pruned, 0)
                @Expect(HasNamedFn(mod, "_CGPbciiHv"), true)
                @Expect(HasNamedFn(mod, "_CGPamiiHv"), true)
            }
        }
    }

    @TestCase
    public func neverPrunesStdRuntimeOrStdDerivingInits(): Unit {
        try (ctx = LLVMContextHandle.Create()) {
            try (mod = LLVMModuleHandle.Create("keep_side_effect_std_inits", ctx)) {
                let fi = AddVoidFn(mod, ctx, "_CGP7defaultfiHv")
                let rtInit = AddVoidFn(mod, ctx, "_CGPaoiiHv")
                let drvInit = AddVoidFn(mod, ctx, "_CGPadiiHv")
                let drvImplInit = AddVoidFn(mod, ctx, "_CGPbjiiHv")
                let drvBuiltinsInit = AddVoidFn(mod, ctx, "_CGPbkiiHv")
                let drvApiInit = AddVoidFn(mod, ctx, "_CGPbliiHv")
                let drvResolveInit = AddVoidFn(mod, ctx, "_CGPbmiiHv")
                let unusedConvertInit = AddVoidFn(mod, ctx, "_CGPaiiiHv")
                BuildCalls(ctx, fi, ArrayList<LLVMValueRef>([
                    rtInit, drvInit, drvImplInit, drvBuiltinsInit, drvApiInit, drvResolveInit, unusedConvertInit
                ]))

                let pruned = PruneUnusedStdPackageInitsInModules(ArrayList<LLVMModuleHandle>([mod]), "default")
                @Expect(pruned, 1)
                @Expect(HasNamedFn(mod, "_CGPaoiiHv"), true)
                @Expect(HasNamedFn(mod, "_CGPadiiHv"), true)
                @Expect(HasNamedFn(mod, "_CGPbjiiHv"), true)
                @Expect(HasNamedFn(mod, "_CGPbkiiHv"), true)
                @Expect(HasNamedFn(mod, "_CGPbliiHv"), true)
                @Expect(HasNamedFn(mod, "_CGPbmiiHv"), true)
                @Expect(HasNamedFn(mod, "_CGPaiiiHv"), false)
            }
        }
    }

    @TestCase
    public func prunesUnusedPureStdInitsInOrgQualifiedPackage(): Unit {
        try (ctx = LLVMContextHandle.Create()) {
            try (mod = LLVMModuleHandle.Create("org_pkg_mod", ctx)) {
                let fi = AddVoidFn(mod, ctx, "_CGP12cjcj:codegenfiHv")
                let coreInit = AddVoidFn(mod, ctx, "_CGPatiiHv")
                let regexInit = AddVoidFn(mod, ctx, "_CGPbciiHv")
                BuildCalls(ctx, fi, ArrayList<LLVMValueRef>([coreInit, regexInit]))

                let pruned = PruneUnusedStdPackageInitsInModules(ArrayList<LLVMModuleHandle>([mod]), "cjcj::codegen")
                @Expect(pruned, 1)
                @Expect(HasNamedFn(mod, "_CGPatiiHv"), true)
                @Expect(HasNamedFn(mod, "_CGPbciiHv"), false)
            }
        }
    }
}
