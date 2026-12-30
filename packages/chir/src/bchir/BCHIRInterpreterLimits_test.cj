package cjcj::chir.bchir

import cjcj::basic.{DiagnosticEngine, SourceManager}
import cjcj::chir.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class BCHIRInterpreterLimitsTest {
    private func CheckLimit(code: BCHIR, reason: String): Unit {
        let diag = DiagnosticEngine()
        diag.SetSourceManager(SourceManager())
        diag.DisableDiagnose()
        let result = BCHIRInterpreter(code, diag).Run()
        @Expect(match (result) { case IException(_) => true case _ => false })
        let reports = diag.GetStoredDiags()
        @Assert(reports.size, 1)
        @Expect(reports[0].GetErrorMessage().contains(reason))
    }

    @TestCase
    func explicitExceptionUnwindsToCallingHandler(): Unit {
        let program = BCHIR()
        let code = program.GetLinkedByteCode()
        code.PushOp(OpCode.FRAME)
        code.PushCell(0)
        code.PushOp(OpCode.FUNC)
        code.PushCell(10)
        code.PushOp(OpCode.APPLY_EXC)
        code.PushCell(1)
        code.PushCell(8)
        code.PushOp(OpCode.ABORT)
        code.PushOp(OpCode.GET_EXCEPTION)
        code.PushOp(OpCode.EXIT)
        code.PushOp(OpCode.FRAME)
        code.PushCell(0)
        code.PushOp(OpCode.INT32)
        code.PushCell(42)
        code.PushOp(OpCode.RAISE)
        let result = BCHIRInterpreter(program, DiagnosticEngine()).Run()
        @Expect(match (result) { case ISuccess(value) => value.GetInt() == 42 case _ => false })
    }

    @TestCase
    func recursiveCallExhaustsDepth(): Unit {
        let program = BCHIR()
        let code = program.GetLinkedByteCode()
        code.PushOp(OpCode.FRAME)
        code.PushCell(0)
        code.PushOp(OpCode.FUNC)
        code.PushCell(0)
        code.PushOp(OpCode.APPLY)
        code.PushCell(1)
        CheckLimit(program, "recursion depth")
    }

    @TestCase
    func optimizedTailRecursionExhaustsSteps(): Unit {
        let program = BCHIR()
        let code = program.GetLinkedByteCode()
        code.PushOp(OpCode.JUMP)
        code.PushCell(0)
        CheckLimit(program, "instructions")
    }

    @TestCase
    func divAndModByZeroDispatchToEncodedExceptionHandler(): Unit {
        for (op in [OpCode.BIN_DIV_EXC, OpCode.BIN_MOD_EXC]) {
            let program = BCHIR()
            let arithInfo = BCHIRClassInfo()
            arithInfo.mangledName = "_CNat19ArithmeticExceptionE"
            program.AddClass(7, arithInfo)
            let code = program.GetLinkedByteCode()
            // 0: FRAME 0
            code.PushOp(OpCode.FRAME)
            code.PushCell(0)
            // 2: INT64 8 (3 cells: op + lo + hi)
            code.PushOp(OpCode.INT64)
            code.Push8Bytes(8)
            // 5: INT64 0 (3 cells)
            code.PushOp(OpCode.INT64)
            code.Push8Bytes(0)
            // 8: BIN_DIV_EXC / BIN_MOD_EXC typeKind=INT64 strategy=THROWING handler=13 (4 cells)
            code.PushOp(op)
            code.PushCell(TypeKindIndex(TypeKind.TYPE_INT64))
            code.PushCell(3)
            code.PushCell(13)
            // 12: ABORT (normal path must not execute)
            code.PushOp(OpCode.ABORT)
            // 13: handler -> GET_EXCEPTION, INSTANCEOF 7, BRANCH 19 23
            code.PushOp(OpCode.GET_EXCEPTION)
            code.PushOp(OpCode.INSTANCEOF)
            code.PushCell(7)
            code.PushOp(OpCode.BRANCH)
            code.PushCell(19)
            code.PushCell(23)
            // 19: INT64 42, EXIT
            code.PushOp(OpCode.INT64)
            code.Push8Bytes(42)
            code.PushOp(OpCode.EXIT)
            // 23: ABORT
            code.PushOp(OpCode.ABORT)

            let diag = DiagnosticEngine()
            diag.SetSourceManager(SourceManager())
            diag.DisableDiagnose()
            let result = BCHIRInterpreter(program, diag).Run()
            @Expect(diag.GetStoredDiags().isEmpty(), true)
            @Expect(match (result) { case ISuccess(v) => v.GetInt() == 42 case _ => false })
        }
    }
}
