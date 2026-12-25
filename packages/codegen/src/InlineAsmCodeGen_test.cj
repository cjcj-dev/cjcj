package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{
    ARENA_LOCAL, ARENA_PARAMETER, ChirArenaPackage, ChirFuncArena, ChirTypeArena, ExprKind,
    FuncSlot, INLINE_ASM_FLAG_ALIGN_STACK, INLINE_ASM_FLAG_INTEL_DIALECT, INLINE_ASM_FLAG_NOMEM,
    INLINE_ASM_FLAG_NORETURN, INLINE_ASM_FLAG_PURE, INLINE_ASM_FLAG_SIDE_EFFECT
}
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, TripleInfo}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class InlineAsmCodeGenTest {
    private func EmitAndVerifyModuleIR(pkg: ChirArenaPackage): String {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.optimizationLevel = OptimizationLevel.O0
        let diag = DiagnosticEngine()
        let frozen = FrozenPackage(pkg)
        let context = TestCodeGenContext(frozen, options, false, diag)
        let sub = SubCHIRPackage(1)
        sub.mainModule = true
        let functions = context.arenaDeclarations.GetGlobalFunctions().filter({ fn => fn.row.defined })
        for (fn in functions) { sub.AddFunction(fn) }
        let cgMod = CGModule(sub, context)
        try {
            for (fn in functions) {
                let _ = EmitFunctionIR(cgMod, fn)
            }
            EmitModuleInlineAsms(cgMod)
            let llvm = cgMod.GetLLVMModule().getOrThrow()
            let verified = VerifyModule(llvm)
            if (!verified.ok) {
                throw IllegalStateException("LLVM module verify failed: " + verified.message)
            }
            return llvm.PrintToString()
        } finally {
            cgMod.Clear()
        }
    }

    @TestCase
    func emitsZeroSingleMultiOutputAttPureNoreturnAndModuleAsmIR(): Unit {
        let types = ChirTypeArena()
        let i64Ty = types.GetInt64Ty()
        let u32Ty = types.GetUInt32Ty()
        let unitTy = types.GetUnitTy()
        let nothingTy = types.GetNothingTy()
        let pairTy = types.GetTupleTy([u32Ty, u32Ty])
        let pkg = ChirArenaPackage(types, name: "asm_cg_test")

        // 1. Zero-output Intel dialect (`pause`)
        let pauseSig = types.GetFuncTy([], unitTy)
        var pauseSlot = FuncSlot()
        pauseSlot.name = types.InternString("@asm_pause")
        pauseSlot.sourceName = types.InternString("asm_pause")
        pauseSlot.signature = pauseSig
        pauseSlot.defined = true
        let pauseId = types.AddFunction(pauseSlot)
        let pauseBody = ChirFuncArena(types, functionId: pauseId)
        let pauseGrp = pauseBody.CreateGroup()
        let pauseEntry = pauseBody.CreateBlock(pauseGrp)
        pauseBody.SetRootGroup(pauseGrp)
        pauseBody.SetGroupEntry(pauseGrp, pauseEntry)
        let pauseRes = pauseBody.CreateValue(ARENA_LOCAL, unitTy)
        pauseBody.AppendExpr(pauseEntry, ExprKind.INLINE_ASM, [], result: pauseRes, payload: [
            UInt64(types.InternString("pause")),
            UInt64(types.InternString("")),
            INLINE_ASM_FLAG_SIDE_EFFECT | INLINE_ASM_FLAG_INTEL_DIALECT | INLINE_ASM_FLAG_NOMEM
        ])
        pauseBody.AppendExpr(pauseEntry, ExprKind.EXIT, [])
        pkg.AddFunctionBody(pauseId, pauseBody)

        // 2. Single-output pure + att_syntax + clobber
        let addSig = types.GetFuncTy([i64Ty, i64Ty], i64Ty)
        var addSlot = FuncSlot()
        addSlot.name = types.InternString("@asm_add")
        addSlot.sourceName = types.InternString("asm_add")
        addSlot.signature = addSig
        addSlot.defined = true
        let addId = types.AddFunction(addSlot)
        let addBody = ChirFuncArena(types, functionId: addId)
        let addGrp = addBody.CreateGroup()
        let addEntry = addBody.CreateBlock(addGrp)
        addBody.SetRootGroup(addGrp)
        addBody.SetGroupEntry(addGrp, addEntry)
        let a0 = addBody.CreateValue(ARENA_PARAMETER, i64Ty)
        let a1 = addBody.CreateValue(ARENA_PARAMETER, i64Ty)
        let addRetSlot = addBody.CreateValue(ARENA_LOCAL, types.GetRefTy(i64Ty))
        addBody.AppendExpr(addEntry, ExprKind.ALLOCATE, [], result: addRetSlot, payload: [UInt64(i64Ty)])
        addBody.SetGroupParameters(addGrp, [a0, a1], returnValue: addRetSlot)
        let addRes = addBody.CreateValue(ARENA_LOCAL, i64Ty)
        addBody.AppendExpr(addEntry, ExprKind.INLINE_ASM, [a0, a1], result: addRes, payload: [
            UInt64(types.InternString("addq \${2}, \${0}")),
            UInt64(types.InternString("=r,0,r,~{rcx}")),
            INLINE_ASM_FLAG_PURE | INLINE_ASM_FLAG_NOMEM | (1u64 << 32)
        ])
        addBody.AppendExpr(addEntry, ExprKind.STORE, [addRes, addRetSlot])
        addBody.AppendExpr(addEntry, ExprKind.EXIT, [])
        pkg.AddFunctionBody(addId, addBody)

        // 3. Multi-output rdtsc returning { i32, i32 } unpacked via FIELD -> extractvalue
        let rdtscSig = types.GetFuncTy([], u32Ty)
        var rdtscSlot = FuncSlot()
        rdtscSlot.name = types.InternString("@asm_rdtsc")
        rdtscSlot.sourceName = types.InternString("asm_rdtsc")
        rdtscSlot.signature = rdtscSig
        rdtscSlot.defined = true
        let rdtscId = types.AddFunction(rdtscSlot)
        let rdtscBody = ChirFuncArena(types, functionId: rdtscId)
        let rdtscGrp = rdtscBody.CreateGroup()
        let rdtscEntry = rdtscBody.CreateBlock(rdtscGrp)
        rdtscBody.SetRootGroup(rdtscGrp)
        rdtscBody.SetGroupEntry(rdtscGrp, rdtscEntry)
        let rdtscRetSlot = rdtscBody.CreateValue(ARENA_LOCAL, types.GetRefTy(u32Ty))
        rdtscBody.AppendExpr(rdtscEntry, ExprKind.ALLOCATE, [], result: rdtscRetSlot, payload: [UInt64(u32Ty)])
        rdtscBody.SetGroupParameters(rdtscGrp, [], returnValue: rdtscRetSlot)
        let pairVal = rdtscBody.CreateValue(ARENA_LOCAL, pairTy)
        rdtscBody.AppendExpr(rdtscEntry, ExprKind.INLINE_ASM, [], result: pairVal, payload: [
            UInt64(types.InternString("rdtsc")),
            UInt64(types.InternString("={eax},={edx}")),
            INLINE_ASM_FLAG_SIDE_EFFECT | INLINE_ASM_FLAG_INTEL_DIALECT | INLINE_ASM_FLAG_NOMEM | (2u64 << 32)
        ])
        let loVal = rdtscBody.CreateValue(ARENA_LOCAL, u32Ty)
        rdtscBody.AppendExpr(rdtscEntry, ExprKind.FIELD, [pairVal], result: loVal, payload: [0u64])
        rdtscBody.AppendExpr(rdtscEntry, ExprKind.STORE, [loVal, rdtscRetSlot])
        rdtscBody.AppendExpr(rdtscEntry, ExprKind.EXIT, [])
        pkg.AddFunctionBody(rdtscId, rdtscBody)

        // 4. noreturn emits unreachable
        let nrSig = types.GetFuncTy([], nothingTy)
        var nrSlot = FuncSlot()
        nrSlot.name = types.InternString("@asm_ud2")
        nrSlot.sourceName = types.InternString("asm_ud2")
        nrSlot.signature = nrSig
        nrSlot.defined = true
        let nrId = types.AddFunction(nrSlot)
        let nrBody = ChirFuncArena(types, functionId: nrId)
        let nrGrp = nrBody.CreateGroup()
        let nrEntry = nrBody.CreateBlock(nrGrp)
        nrBody.SetRootGroup(nrGrp)
        nrBody.SetGroupEntry(nrGrp, nrEntry)
        let nrRes = nrBody.CreateValue(ARENA_LOCAL, nothingTy)
        nrBody.AppendExpr(nrEntry, ExprKind.INLINE_ASM, [], result: nrRes, payload: [
            UInt64(types.InternString("ud2")),
            UInt64(types.InternString("")),
            INLINE_ASM_FLAG_SIDE_EFFECT | INLINE_ASM_FLAG_ALIGN_STACK | INLINE_ASM_FLAG_INTEL_DIALECT |
                INLINE_ASM_FLAG_NORETURN
        ])
        nrBody.AppendExpr(nrEntry, ExprKind.EXIT, [])
        pkg.AddFunctionBody(nrId, nrBody)

        // 5. Module-level global_asm!
        pkg.moduleInlineAsms.add(".intel_syntax noprefix\n.globl my_asm_fn\nmy_asm_fn:\nret\n.att_syntax")

        let ir = EmitAndVerifyModuleIR(pkg)
        @Expect(ir.contains("call void asm sideeffect inteldialect \"pause\", \"\"()"), true)
        @Expect(ir.contains("call i64 asm \"addq \${2}, \${0}\", \"=r,0,r,~{rcx}\"(i64"), true)
        @Expect(ir.contains("call { i32, i32 } asm sideeffect inteldialect \"rdtsc\", \"={eax},={edx}\"()"), true)
        @Expect(ir.contains("extractvalue { i32, i32 }"), true)
        @Expect(ir.contains("call void asm sideeffect alignstack inteldialect \"ud2\", \"\"()"), true)
        @Expect(ir.contains("unreachable"), true)
        @Expect(ir.contains("module asm\n    \".intel_syntax noprefix\"\n    \".globl my_asm_fn\""), true)
    }
}
