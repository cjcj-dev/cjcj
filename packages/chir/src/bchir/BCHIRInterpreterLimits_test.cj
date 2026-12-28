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
}
