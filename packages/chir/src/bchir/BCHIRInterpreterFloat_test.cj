package cjcj::chir.bchir

import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::chir.*
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}
import std.unittest.*
import std.unittest.testmacro.*

@Test
public class BCHIRInterpreterFloatTest {
    // Float16 has 11 significant bits: 2049 and 2048 + 1 round to 2048, and 1/3 is 0.333251953125.
    @TestCase
    public func float16ValuesUseHalfPrecision(): Unit {
        let throwing = OverflowStrategyIndex(OverflowStrategy.THROWING)
        let half = TypeKindIndex(TypeKind.TYPE_FLOAT16)
        let cast = RunFloatOp({ code => code.PushOp(OpCode.FLOAT64); code.Push8Bytes(FloatCell(2049.0)) },
            OpCode.TYPECAST, [TypeKindIndex(TypeKind.TYPE_FLOAT64), half, throwing])
        @Expect(FloatResult(cast), 2048.0)
        @Expect(HalfBinary(2048.0, 1.0, OpCode.BIN_ADD), 2048.0)
        @Expect(HalfBinary(1.0, 3.0, OpCode.BIN_DIV), 0.333251953125)
        // Ties to even, the largest finite value, overflow, subnormals and signs.
        for ((value, expected) in [(2051.0, 2052.0), (-2049.0, -2048.0), (65519.0, 65504.0), (65520.0, 1.0 / 0.0),
            (-70000.0, -1.0 / 0.0), (0.000000059604644775390625, 0.000000059604644775390625),
            (0.0000000298023223876953125, 0.0), (0.0, 0.0), (0.1, 0.0999755859375)]) {
            @Expect(InterpreterValue.MakeFloat(InterpreterValueKind.IFLOAT16, value).GetFloat() == expected, true)
        }
        let nan = InterpreterValue.MakeFloat(InterpreterValueKind.IFLOAT16, 0.0 / 0.0).GetFloat()
        @Expect(nan == nan, false)
    }

    private func HalfBinary(left: Float32, right: Float32, op: OpCode): Float64 {
        return FloatResult(RunFloatOp({ code =>
            for (value in [left, right]) {
                code.PushOp(OpCode.FLOAT16)
                code.PushCell(Int64(value.toBits()))
            }
        }, op, [TypeKindIndex(TypeKind.TYPE_FLOAT16), OverflowStrategyIndex(OverflowStrategy.THROWING)]))
    }

    private func FloatResult(result: IResult): Float64 {
        match (result) {
            case ISuccess(value) => return value.GetFloat()
            case _ => throw IllegalStateException("interpreter did not produce a value")
        }
    }

    private func FloatCell(value: Float64): Int64 { BCHIRCellFromUInt64(value.toBits()) }

    private func RunFloatOp(pushOperands: (BCHIRDefinition) -> Unit, op: OpCode, args: Array<Int64>): IResult {
        let bchir = BCHIR()
        let code = bchir.GetLinkedByteCode()
        pushOperands(code)
        code.PushOp(op)
        for (arg in args) { code.PushCell(arg) }
        code.PushOp(OpCode.EXIT)
        let diag = BasicDiagnosticEngine()
        diag.SetSourceManager(BasicSourceManager())
        diag.DisableDiagnose()
        return BCHIRInterpreter(bchir, diag, is32BitPointer: false).Run()
    }
}
