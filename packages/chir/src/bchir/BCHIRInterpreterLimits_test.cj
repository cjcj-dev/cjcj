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

    @TestCase
    func intToRuneAndFloatBoundaryCastsAndOverflowDispatch(): Unit {
        // 1) Int64 -> Rune valid (65 -> 'A') and surrogate (0xD800 -> OverflowException dispatched to handler).
        let runeProgram = BCHIR()
        let ovInfo = BCHIRClassInfo()
        ovInfo.mangledName = "_CNat17OverflowExceptionE"
        runeProgram.AddClass(9, ovInfo)
        let rc = runeProgram.GetLinkedByteCode()
        rc.PushOp(OpCode.FRAME); rc.PushCell(0)
        rc.PushOp(OpCode.INT64); rc.Push8Bytes(65)
        rc.PushOp(OpCode.TYPECAST)
        rc.PushCell(TypeKindIndex(TypeKind.TYPE_INT64))
        rc.PushCell(TypeKindIndex(TypeKind.TYPE_RUNE))
        rc.PushCell(3) // THROWING
        rc.PushOp(OpCode.EXIT)
        let d1 = DiagnosticEngine(); d1.SetSourceManager(SourceManager()); d1.DisableDiagnose()
        let r1 = BCHIRInterpreter(runeProgram, d1).Run()
        @Expect(match (r1) { case ISuccess(v) => v.kind == InterpreterValueKind.IRUNE && v.GetInt() == 65 case _ => false })

        // Surrogate 0xD800 with TYPECAST_EXC dispatches to handler returning 77.
        let badRune = BCHIR()
        badRune.AddClass(9, ovInfo)
        let bc = badRune.GetLinkedByteCode()
        bc.PushOp(OpCode.FRAME); bc.PushCell(0)              // 0..1
        bc.PushOp(OpCode.INT64); bc.Push8Bytes(0xD800)       // 2..4
        bc.PushOp(OpCode.TYPECAST_EXC)                       // 5
        bc.PushCell(TypeKindIndex(TypeKind.TYPE_INT64))      // 6
        bc.PushCell(TypeKindIndex(TypeKind.TYPE_RUNE))       // 7
        bc.PushCell(3)                                       // 8 THROWING
        bc.PushCell(11)                                      // 9 handler pc
        bc.PushOp(OpCode.ABORT)                              // 10
        bc.PushOp(OpCode.INT64); bc.Push8Bytes(77)           // 11..13
        bc.PushOp(OpCode.EXIT)                               // 14
        let d2 = DiagnosticEngine(); d2.SetSourceManager(SourceManager()); d2.DisableDiagnose()
        let r2 = BCHIRInterpreter(badRune, d2).Run()
        @Expect(d2.GetStoredDiags().isEmpty(), true)
        @Expect(match (r2) { case ISuccess(v) => v.GetInt() == 77 case _ => false })

        // 2) Float64 conversion boundaries: THROWING dispatches OverflowException,
        //    SATURATING returns 0 / Int64.Max / UInt64.Max.
        for ((bits, targetKind, strat, expectHandler, expectedVal) in [
            ((-129.0).toBits(), TypeKind.TYPE_INT8, 3, true, 88),
            ((-1.0).toBits(), TypeKind.TYPE_UINT8, 3, true, 88),
            (256.0.toBits(), TypeKind.TYPE_UINT8, 3, true, 88),
            (Float64.NaN.toBits(), TypeKind.TYPE_INT64, 3, true, 88),
            (127.5.toBits(), TypeKind.TYPE_INT8, 3, false, 127),
            ((-128.5).toBits(), TypeKind.TYPE_INT8, 3, false, -128),
            ((-0.5).toBits(), TypeKind.TYPE_UINT8, 3, false, 0),
            (128.0.toBits(), TypeKind.TYPE_INT8, 3, true, 88),
            (128.0.toBits(), TypeKind.TYPE_INT8, 2, false, -128),
            ((-129.75).toBits(), TypeKind.TYPE_INT8, 2, false, 127),
            ((-1.75).toBits(), TypeKind.TYPE_UINT8, 2, false, 255),
            (9223372036854775808.0.toBits(), TypeKind.TYPE_INT64, 2, false, Int64.Min),
            ((-18446744073709555712.0).toBits(), TypeKind.TYPE_INT64, 2, false, -4096),
            (Float64.NaN.toBits(), TypeKind.TYPE_INT64, 2, false, 0),
            (Float64.Inf.toBits(), TypeKind.TYPE_INT64, 2, false, 0),
            (9223372036854775808.0.toBits(), TypeKind.TYPE_INT64, 3, true, 88),
            (18446744073709551616.0.toBits(), TypeKind.TYPE_UINT64, 3, true, 88),
            (Float64.NaN.toBits(), TypeKind.TYPE_INT64, 4, false, 0),
            (9223372036854775808.0.toBits(), TypeKind.TYPE_INT64, 4, false, Int64.Max),
            (18446744073709551616.0.toBits(), TypeKind.TYPE_UINT64, 4, false, -1)
        ]) {
            let fp = BCHIR()
            fp.AddClass(9, ovInfo)
            let fc = fp.GetLinkedByteCode()
            fc.PushOp(OpCode.FRAME); fc.PushCell(0)          // 0..1
            fc.PushOp(OpCode.FLOAT64); fc.Push8Bytes(BCHIRCellFromUInt64(bits)) // 2..4
            fc.PushOp(OpCode.TYPECAST_EXC)                   // 5
            fc.PushCell(TypeKindIndex(TypeKind.TYPE_FLOAT64))// 6
            fc.PushCell(TypeKindIndex(targetKind))           // 7
            fc.PushCell(strat)                               // 8
            fc.PushCell(11)                                  // 9 handler pc
            fc.PushOp(OpCode.EXIT)                           // 10 normal return
            fc.PushOp(OpCode.INT64); fc.Push8Bytes(88)       // 11..13 handler return
            fc.PushOp(OpCode.EXIT)                           // 14
            let df = DiagnosticEngine(); df.SetSourceManager(SourceManager()); df.DisableDiagnose()
            let rf = BCHIRInterpreter(fp, df).Run()
            @Expect(df.GetStoredDiags().isEmpty(), true)
            let ok = match (rf) {
                case ISuccess(v) => v.GetInt() == expectedVal
                case _ => false
            }
            @Expect(ok, true)
            let _ = expectHandler
        }

        // 3) BIN_ADD_EXC overflow (3 args) and BIN_LSHIFT_EXC overshift (4 args) dispatch to encoded handler.
        for ((op, lhs, rhs, extraTypeArg) in [
            (OpCode.BIN_ADD_EXC, Int64.Max, 1i64, false),
            (OpCode.BIN_LSHIFT_EXC, 1i64, 64i64, true)
        ]) {
            let bp = BCHIR()
            bp.AddClass(9, ovInfo)
            let bcode = bp.GetLinkedByteCode()
            bcode.PushOp(OpCode.FRAME); bcode.PushCell(0)    // 0..1
            bcode.PushOp(OpCode.INT64); bcode.Push8Bytes(lhs)// 2..4
            bcode.PushOp(OpCode.INT64); bcode.Push8Bytes(rhs)// 5..7
            bcode.PushOp(op)                                 // 8
            bcode.PushCell(TypeKindIndex(TypeKind.TYPE_INT64))// 9
            bcode.PushCell(3)                                // 10 THROWING
            if (extraTypeArg) {
                bcode.PushCell(TypeKindIndex(TypeKind.TYPE_INT64)) // 11 rhs type
                bcode.PushCell(14)                           // 12 handler pc
            } else {
                bcode.PushCell(13)                           // 11 handler pc
            }
            bcode.PushOp(OpCode.ABORT)                       // 12 or 13
            bcode.PushOp(OpCode.INT64); bcode.Push8Bytes(99) // 13..15 or 14..16
            bcode.PushOp(OpCode.EXIT)                        // 16 or 17
            let db = DiagnosticEngine(); db.SetSourceManager(SourceManager()); db.DisableDiagnose()
            let rb = BCHIRInterpreter(bp, db).Run()
            @Expect(db.GetStoredDiags().isEmpty(), true)
            @Expect(match (rb) { case ISuccess(v) => v.GetInt() == 99 case _ => false })
        }
    }

    @TestCase
    func returnDoesNotResetStepsAllocBudgetNegArrayAndLargeFloatWrapping(): Unit {
        // 1) OpHasExceptionHandler(GET_EXCEPTION) is false (0-arg op).
        @Expect(OpHasExceptionHandler(OpCode.GET_EXCEPTION), false)

        // 2) Infinite loop calling a helper function hits MAX_STEPS (RETURN must not reset steps).
        let loopProg = BCHIR()
        let lcode = loopProg.GetLinkedByteCode()
        // Entry at 0: loop calling helper at pc 10
        lcode.PushOp(OpCode.FRAME); lcode.PushCell(0)    // 0..1
        lcode.PushOp(OpCode.FUNC); lcode.PushCell(10)    // 2..3
        lcode.PushOp(OpCode.APPLY); lcode.PushCell(1)    // 4..5 (callee only -> 1 arg slot? args=1)
        lcode.PushOp(OpCode.DROP)                        // 6
        lcode.PushOp(OpCode.JUMP); lcode.PushCell(2)     // 7..8
        lcode.PushOp(OpCode.EXIT)                        // 9
        // Helper at 10: returns unit
        lcode.PushOp(OpCode.UNIT)                        // 10
        lcode.PushOp(OpCode.RETURN)                      // 11
        let dLoop = DiagnosticEngine(); dLoop.SetSourceManager(SourceManager()); dLoop.DisableDiagnose()
        let rLoop = BCHIRInterpreter(loopProg, dLoop).Run()
        @Expect(match (rLoop) { case IException(_) => true case _ => false }, true)
        @Expect(dLoop.GetStoredDiags().size > 0, true)

        // 3) ALLOCATE_RAW_ARRAY rejects oversized allocation (> MAX_STEPS) without OOM/hang.
        let bigArr = BCHIR()
        let acode = bigArr.GetLinkedByteCode()
        acode.PushOp(OpCode.FRAME); acode.PushCell(0)
        acode.PushOp(OpCode.INT64); acode.Push8Bytes(2_000_000_000)
        acode.PushOp(OpCode.ALLOCATE_RAW_ARRAY)
        acode.PushOp(OpCode.EXIT)
        let dArr = DiagnosticEngine(); dArr.SetSourceManager(SourceManager()); dArr.DisableDiagnose()
        let rArr = BCHIRInterpreter(bigArr, dArr).Run()
        @Expect(match (rArr) { case IException(_) => true case _ => false }, true)
        @Expect(dArr.GetStoredDiags().size > 0, true)

        // 4) ALLOCATE_RAW_ARRAY_EXC with size < 0 dispatches NegativeArraySizeException to handler.
        let negArr = BCHIR()
        let negInfo = BCHIRClassInfo()
        negInfo.mangledName = "_CNat26NegativeArraySizeExceptionE"
        negArr.AddClass(11, negInfo)
        let ncode = negArr.GetLinkedByteCode()
        ncode.PushOp(OpCode.FRAME); ncode.PushCell(0)    // 0..1
        ncode.PushOp(OpCode.INT64); ncode.Push8Bytes(-5) // 2..4
        ncode.PushOp(OpCode.ALLOCATE_RAW_ARRAY_EXC); ncode.PushCell(8) // 5..6
        ncode.PushOp(OpCode.ABORT)                       // 7
        ncode.PushOp(OpCode.INT64); ncode.Push8Bytes(77) // 8..10
        ncode.PushOp(OpCode.EXIT)                        // 11
        let dNeg = DiagnosticEngine(); dNeg.SetSourceManager(SourceManager()); dNeg.DisableDiagnose()
        let rNeg = BCHIRInterpreter(negArr, dNeg).Run()
        @Expect(dNeg.GetStoredDiags().isEmpty(), true)
        @Expect(match (rNeg) { case ISuccess(v) => v.GetInt() == 77 case _ => false }, true)

        // 5) Wrapping float-to-int wraps finite values >= 2^64 modulo 2^w instead of returning 0.
        // 2^64 + 4096 = 18446744073709555712.0 -> mod 2^64 = 4096 -> Int64 = 4096.
        let fp = BCHIR()
        let fcode = fp.GetLinkedByteCode()
        fcode.PushOp(OpCode.FRAME); fcode.PushCell(0)
        fcode.PushOp(OpCode.FLOAT64); fcode.Push8Bytes(BCHIRCellFromUInt64(18446744073709555712.0.toBits()))
        fcode.PushOp(OpCode.TYPECAST)
        fcode.PushCell(TypeKindIndex(TypeKind.TYPE_FLOAT64))
        fcode.PushCell(TypeKindIndex(TypeKind.TYPE_INT64))
        fcode.PushCell(2) // WRAPPING
        fcode.PushOp(OpCode.EXIT)
        let df = DiagnosticEngine(); df.SetSourceManager(SourceManager()); df.DisableDiagnose()
        let rf = BCHIRInterpreter(fp, df).Run()
        @Expect(df.GetStoredDiags().isEmpty(), true)
        @Expect(match (rf) { case ISuccess(v) => v.GetInt() == 4096 case _ => false }, true)
    }
}
