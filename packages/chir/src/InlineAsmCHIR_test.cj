package cjcj::chir

import cjcj::basic.DiagnosticEngine
import std.unittest.*
import std.unittest.testmacro.*

@Test
class InlineAsmCHIRTest {
    @TestCase
    func inlineAsmPayloadVerifiesPrintsAndClones(): Unit {
        let types = ChirTypeArena()
        let int64Ty = types.GetInt64Ty()
        let pkg = ChirArenaPackage(types, name: "asm_chir_test")
        var fn = FuncSlot()
        fn.name = types.InternString("@asm_add")
        fn.sourceName = types.InternString("asm_add")
        fn.signature = types.GetFuncTy([int64Ty, int64Ty], int64Ty)
        let fnId = types.AddFunction(fn)

        let body = ChirFuncArena(types, functionId: fnId)
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        body.SetRootGroup(group)
        body.SetGroupEntry(group, entry)

        let p0 = body.CreateValue(ARENA_PARAMETER, int64Ty)
        let p1 = body.CreateValue(ARENA_PARAMETER, int64Ty)
        body.SetGroupParameters(group, [p0, p1])
        let tplId = types.InternString("add \${0}, \${2}")
        let conId = types.InternString("=r,0,r,~{dirflag},~{fpsr},~{flags},~{memory}")
        let flags = INLINE_ASM_FLAG_SIDE_EFFECT | INLINE_ASM_FLAG_ALIGN_STACK | INLINE_ASM_FLAG_INTEL_DIALECT | (1u64 << 32)
        let res = body.CreateValue(ARENA_LOCAL, int64Ty)
        let asmExpr = body.AppendExpr(entry, ExprKind.INLINE_ASM, [p0, p1], result: res,
            payload: [UInt64(tplId), UInt64(conId), flags])
        body.AppendExpr(entry, ExprKind.EXIT, [])

        // Verify original body
        ChirArenaVerifier.Verify(body)
        @Expect(ArenaExprKind(body.ReadExpr(asmExpr).kind) == ExprKind.INLINE_ASM, true)
        @Expect(body.OperandCount(asmExpr), 2u32)

        // Print includes InlineAsm, template, and constraints
        pkg.AddFunctionBody(fnId, body)
        let printed = ChirArenaPrinter.PrintPackage(pkg.ToWirePackage())
        @Expect(printed.contains("InlineAsm"), true)
        @Expect(printed.contains("add \${0}, \${2}"), true)
        @Expect(printed.contains("=r,0,r"), true)

        // Clone preserves payload and verifies cleanly
        let cloned = body.Clone(types)
        ChirArenaVerifier.Verify(cloned)
        let clonedExpr = cloned.ReadBlock(cloned.ReadGroup(cloned.RootGroup()).entry).firstExpr
        @Expect(ArenaExprKind(cloned.ReadExpr(clonedExpr).kind) == ExprKind.INLINE_ASM, true)
        @Expect(cloned.WordAt(cloned.Payload(clonedExpr), 0), UInt64(tplId))
        @Expect(cloned.WordAt(cloned.Payload(clonedExpr), 1), UInt64(conId))
        @Expect(cloned.WordAt(cloned.Payload(clonedExpr), 2), flags)
    }

    @TestCase
    func inlineAsmAllowedInsideNoHeapAllocAndNoWriteBarrierRec(): Unit {
        let types = ChirTypeArena()
        let unitTy = types.GetUnitTy()
        let pkg = ChirArenaPackage(types, name: "asm_baremetal")
        var fn = FuncSlot()
        fn.name = types.InternString("@bare_pause")
        fn.sourceName = types.InternString("bare_pause")
        fn.signature = types.GetFuncTy([], unitTy)
        fn.attrHigh = ArenaAttr(Attribute.NO_HEAP_ALLOC) | ArenaAttr(Attribute.NO_WRITE_BARRIER_REC) |
            ArenaAttr(Attribute.NO_STACK_GROW)
        let fnId = types.AddFunction(fn)

        let body = ChirFuncArena(types, functionId: fnId)
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        body.SetRootGroup(group)
        body.SetGroupEntry(group, entry)
        let tplId = types.InternString("pause")
        let conId = types.InternString("")
        let flags = INLINE_ASM_FLAG_SIDE_EFFECT | INLINE_ASM_FLAG_INTEL_DIALECT | INLINE_ASM_FLAG_NOMEM
        let res = body.CreateValue(ARENA_LOCAL, unitTy)
        body.AppendExpr(entry, ExprKind.INLINE_ASM, [], result: res,
            payload: [UInt64(tplId), UInt64(conId), flags])
        body.AppendExpr(entry, ExprKind.EXIT, [])
        ChirArenaVerifier.Verify(body)
        pkg.AddFunctionBody(fnId, body)

        let diag = DiagnosticEngine()
        let heapChecker = ArenaNoHeapAllocChecker(diag)
        heapChecker.RunOnPackage(pkg)
        let wbChecker = ArenaNoWriteBarrierRecChecker(diag)
        wbChecker.RunOnPackage(pkg)
        @Expect(diag.GetErrorCount(), 0u64)
    }

    @TestCase
    func packageStoresModuleInlineAsms(): Unit {
        let pkg = ChirArenaPackage(ChirTypeArena(), name: "asm_global_test")
        pkg.moduleInlineAsms.add(".intel_syntax noprefix\n.globl foo\nfoo:\nret\n.att_syntax")
        @Expect(pkg.moduleInlineAsms.size, 1)
        @Expect(pkg.moduleInlineAsms[0].contains(".globl foo"), true)
    }
}
