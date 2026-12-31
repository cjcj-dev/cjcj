package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{Attribute, ChirArenaPackage, ConstSlot, INVALID_LOCATION}
import cjcj::option.{ArchType, GlobalOptions, OSType, OutputMode, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private class Wave2CodeGenFixture {
    let c = CGFixture("wave2_cg")
    prop pkg: ChirArenaPackage { get() { c.pkg } }

    func Module(arch: ArchType, os: OSType): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = arch
        options.target.os = os
        options.outputMode = OutputMode.SHARED_LIB
        let context = TestCodeGenContext(FrozenPackage(pkg), options, false, DiagnosticEngine())
        let module = CGModule(SubCHIRPackage(1), context, llvmContext: LLVMContextHandle.Create())
        context.AddCGModule(module)
        return module
    }

    func CStruct(name: String, fields: Array<ArenaTypeRef>): ArenaTypeRef {
        let def = c.CreateStructDef(pkg.name, name)
        var row = def.row
        row.isCStruct = true
        pkg.typeArena.SetDefinition(def.id, row)
        pkg.definitions.add(def.id)
        let ty = c.GetStructTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(ty)
        for (i in 0..fields.size) {
            def.AddField("f" + i.toString(), fields[i])
        }
        return ty
    }
}

private func EmitAndVerify(module: CGModule): String {
    module.FinalizeDebugInfo()
    let handle = module.GetLLVMModule().getOrThrow()
    let verified = VerifyModule(handle)
    if (!verified.ok) { throw IllegalStateException(verified.message) }
    return handle.PrintToString()
}

@Test
class Wave2CodeGenTest {
    @TestCase
    func nonSysVTargetsClassifyAndCoerceVariadicCStructArgs(): Unit {
        let targets: Array<(ArchType, OSType, String)> = [
            (ArchType.X86_64, OSType.WINDOWS, "i64"),
            (ArchType.AARCH64, OSType.LINUX, "i64"),
            (ArchType.AARCH64, OSType.DARWIN, "i64"),
            (ArchType.WASM32, OSType.WASI, "byval(")
        ]
        for ((arch, os, expectedToken) in targets) {
            let f = Wave2CodeGenFixture()
            let c = f.c
            let pairTy = f.CStruct("Pair", [c.GetInt32Ty(), c.GetInt32Ty()])
            let varSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([c.GetInt32Ty()]), c.GetInt32Ty(),
                hasVarLenParam: true, isCFunc: true)
            let extFn = c.CreateFunction(varSig, "c_vararg_pair", srcCodeIdentifier: "c_vararg_pair",
                packageName: f.pkg.name)
            extFn.EnableAttr(Attribute.FOREIGN)

            let callerSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([c.GetInt32Ty(), pairTy]), c.GetInt32Ty())
            let caller = c.CreateFunction(callerSig, "call_vararg_pair", packageName: f.pkg.name)
            let tag = caller.Param(c.GetInt32Ty(), INVALID_LOCATION)
            let pair = caller.Param(pairTy, INVALID_LOCATION)
            let entry = CGGroup(caller).Block()
            let retSlot = entry.Allocate(c.GetRefTy(c.GetInt32Ty()), c.GetInt32Ty())
            retSlot.ReturnSlot()
            let res = entry.Apply(c.GetInt32Ty(), extFn, args: [tag, pair])
            entry.Store(res, retSlot)
            entry.Exit()

            let module = f.Module(arch, os)
            try {
                let _ = EmitFunctionIR(module, caller)
                let ir = EmitAndVerify(module)
                @Expect(ir.contains("call i32 (i32, ...) @c_vararg_pair("), true)
                @Expect(ir.contains(expectedToken), true)
            } finally { module.GetCGContext().GetCGPkgContext().Clear() }
        }
    }

    @TestCase
    func directVariadicPointerStructsDoNotReceiveBogusByVal(): Unit {
        for ((arch, os, twoPtrsByVal) in [
            (ArchType.X86_64, OSType.LINUX, false),
            (ArchType.WASM32, OSType.WASI, true)
        ]) {
            let f = Wave2CodeGenFixture()
            let c = f.c
            let i8Ptr = c.GetCPointerTy(c.GetInt8Ty())
            let wrapPtrTy = f.CStruct("WrapPtr", [i8Ptr])
            let twoPtrsTy = f.CStruct("TwoPtrs", [i8Ptr, i8Ptr])
            let bigTy = f.CStruct("BigStruct", [c.GetInt64Ty(), c.GetInt64Ty(), c.GetInt64Ty()])
            let varSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([c.GetInt32Ty()]), c.GetInt32Ty(),
                hasVarLenParam: true, isCFunc: true)
            let extFn = c.CreateFunction(varSig, "c_vararg_ptrs", srcCodeIdentifier: "c_vararg_ptrs",
                packageName: f.pkg.name)
            extFn.EnableAttr(Attribute.FOREIGN)

            let callerSig = c.GetFuncTy(
                ArrayList<ArenaTypeRef>([c.GetInt32Ty(), wrapPtrTy, twoPtrsTy, bigTy]), c.GetInt32Ty())
            let caller = c.CreateFunction(callerSig, "call_vararg_ptrs", packageName: f.pkg.name)
            let tag = caller.Param(c.GetInt32Ty(), INVALID_LOCATION)
            let wrap = caller.Param(wrapPtrTy, INVALID_LOCATION)
            let two = caller.Param(twoPtrsTy, INVALID_LOCATION)
            let big = caller.Param(bigTy, INVALID_LOCATION)
            let entry = CGGroup(caller).Block()
            let retSlot = entry.Allocate(c.GetRefTy(c.GetInt32Ty()), c.GetInt32Ty())
            retSlot.ReturnSlot()
            let res = entry.Apply(c.GetInt32Ty(), extFn, args: [tag, wrap, two, big])
            entry.Store(res, retSlot)
            entry.Exit()

            let module = f.Module(arch, os)
            try {
                let _ = EmitFunctionIR(module, caller)
                let ir = EmitAndVerify(module)
                @Expect(ir.contains("call i32 (i32, ...) @c_vararg_ptrs("), true)
                // WrapPtr is DIRECT(ptr) on both SysV and Wasm: must never get byval.
                @Expect(ir.contains("byval(%\"record.wave2_cg:_WrapPtr\")"), false)
                // TwoPtrs is EXPAND(ptr, ptr) on SysV (no byval), INDIRECT on Wasm (byval).
                @Expect(ir.contains("byval(%\"record.wave2_cg:_TwoPtrs\")"), twoPtrsByVal)
                // BigStruct (24B) is INDIRECT on both SysV and Wasm: must get byval.
                @Expect(ir.contains("byval(%\"record.wave2_cg:_BigStruct\")"), true)
            } finally { module.GetCGContext().GetCGPkgContext().Clear() }
        }
    }

    @TestCase
    func indirectVariadicCFuncWrapperForwardsVariadicArgs(): Unit {
        let f = Wave2CodeGenFixture()
        let c = f.c
        let varSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([c.GetInt32Ty()]), c.GetInt32Ty(),
            hasVarLenParam: true, isCFunc: true)
        let callerSig = c.GetFuncTy(
            ArrayList<ArenaTypeRef>([varSig, c.GetInt32Ty(), c.GetInt32Ty(), c.GetInt32Ty()]),
            c.GetInt32Ty())
        let caller = c.CreateFunction(callerSig, "call_indirect_vararg", packageName: f.pkg.name)
        let fp = caller.Param(varSig, INVALID_LOCATION)
        let a0 = caller.Param(c.GetInt32Ty(), INVALID_LOCATION)
        let a1 = caller.Param(c.GetInt32Ty(), INVALID_LOCATION)
        let a2 = caller.Param(c.GetInt32Ty(), INVALID_LOCATION)
        let entry = CGGroup(caller).Block()
        let retSlot = entry.Allocate(c.GetRefTy(c.GetInt32Ty()), c.GetInt32Ty())
        retSlot.ReturnSlot()
        let res = entry.Apply(c.GetInt32Ty(), fp, args: [a0, a1, a2])
        entry.Store(res, retSlot)
        entry.Exit()

        let module = f.Module(ArchType.X86_64, OSType.LINUX)
        try {
            let _ = EmitFunctionIR(module, caller)
            let ir = EmitAndVerify(module)
            @Expect(ir.contains("wrapper.vararg."), true)
            @Expect(ir.contains("call i32 (i32, ...) %0(i32 %1, i32 %2, i32 %3)"), true)
        } finally { module.GetCGContext().GetCGPkgContext().Clear() }
    }

    @TestCase
    func readonlyGlobalDoesNotEmitOptForFuzzingAttribute(): Unit {
        let f = Wave2CodeGenFixture()
        let c = f.c
        let gv = c.CreateGlobalVar(c.GetRefTy(c.GetInt64Ty()), "g_const", packageName: f.pkg.name)
        gv.EnableAttr(Attribute.READONLY)
        var cs = ConstSlot()
        cs.kind = 2u8
        cs.typeId = c.GetInt64Ty().id
        cs.bits = 12345u64
        var gvRow = gv.row
        gvRow.initializerKind = 1u8
        gvRow.initializer = f.pkg.typeArena.InternConstant(cs)
        f.pkg.typeArena.SetGlobal(gv.id, gvRow)

        let module = f.Module(ArchType.X86_64, OSType.LINUX)
        try {
            EmitGlobalVariableIR(module, ArrayList<ArenaGlobal>([gv]), 1)
            let ir = EmitAndVerify(module)
            @Expect(ir.contains("constant i64 12345"), true)
            @Expect(ir.contains("optforfuzzing"), false)
        } finally { module.GetCGContext().GetCGPkgContext().Clear() }
    }

    @TestCase
    func sysvNarrowScalarsAarch64WindowsAndZeroLenVArrayHfa(): Unit {
        let f = Wave2CodeGenFixture()
        let c = f.c
        let i8Ty = c.GetInt8Ty()
        let u8Ty = c.GetUInt8Ty()
        let i16Ty = c.GetInt16Ty()
        let u16Ty = c.GetUInt16Ty()
        let boolTy = c.GetBoolTy()
        let f32Ty = c.GetFloat32Ty()
        let zeroVArr = c.GetVArrayTy(c.GetInt32Ty(), 0)
        let hfaPair = f.CStruct("HfaPair", [f32Ty, f32Ty])
        let nonHfaZeroArr = f.CStruct("NonHfaZeroArr", [f32Ty, zeroVArr])
        let bigStruct = f.CStruct("BigWinArm64", [c.GetInt64Ty(), c.GetInt64Ty(), c.GetInt64Ty()])

        let narrowSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([i8Ty, u8Ty, i16Ty, u16Ty, boolTy]), i8Ty, isCFunc: true)
        let narrowFn = c.CreateFunction(narrowSig, "c_narrow", srcCodeIdentifier: "c_narrow", packageName: f.pkg.name)
        narrowFn.EnableAttr(Attribute.FOREIGN)
        let hfaSig = c.GetFuncTy(ArrayList<ArenaTypeRef>([hfaPair, nonHfaZeroArr, bigStruct]), hfaPair, isCFunc: true)
        let hfaFn = c.CreateFunction(hfaSig, "c_hfa", srcCodeIdentifier: "c_hfa", packageName: f.pkg.name)
        hfaFn.EnableAttr(Attribute.FOREIGN)

        // 1) x86-64 SysV (Linux & Darwin) must mark Int8/Int16 signext and UInt8/UInt16/Bool zeroext.
        for (os in [OSType.LINUX, OSType.DARWIN]) {
            let mod = f.Module(ArchType.X86_64, os)
            try {
                let raw = mod.GetOrInsertCGFunction(narrowFn).GetRawFunction()
                @Expect(HasAttributeAtIndex(raw, 0u32, "signext"), true)
                @Expect(HasAttributeAtIndex(raw, 1u32, "signext"), true)
                @Expect(HasAttributeAtIndex(raw, 2u32, "zeroext"), true)
                @Expect(HasAttributeAtIndex(raw, 3u32, "signext"), true)
                @Expect(HasAttributeAtIndex(raw, 4u32, "zeroext"), true)
                @Expect(HasAttributeAtIndex(raw, 5u32, "zeroext"), true)
            } finally { mod.GetCGContext().GetCGPkgContext().Clear() }
        }

        // 2) AArch64 + WINDOWS uses AAPCS64 (not SysV): HFA is [2 x float], zero-len VArray disqualifies HFA,
        //    and 24B struct is indirect without byval.
        let winArm64 = f.Module(ArchType.AARCH64, OSType.WINDOWS)
        try {
            @Expect(winArm64.GetArenaLLVMDeclarations().layouts.cABI.aarch64, true)
            @Expect(winArm64.GetArenaLLVMDeclarations().layouts.cABI.sysV, false)
            let raw = winArm64.GetOrInsertCGFunction(hfaFn).GetRawFunction()
            let text = LLVMConsumeMessage(unsafe { LLVMPrintValueToString(raw) })
            @Expect(text.contains("[2 x float]"), true)
            @Expect(text.contains("byval("), false)
            // Param 0 is HfaPair ([2 x float]), param 1 is NonHfaZeroArr (i64, NOT [1 x float]).
            @Expect(LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(LLVMTypeOf(LLVMGetParam(raw, 0u32))) }), "[2 x float]")
            @Expect(LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(LLVMTypeOf(LLVMGetParam(raw, 1u32))) }), "i64")
        } finally { winArm64.GetCGContext().GetCGPkgContext().Clear() }
    }
}
