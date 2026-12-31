package cjcj::chir.bchir

import cjcj::basic.{DiagnosticEngine, SourceManager}
import cjcj::chir.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*

private func RunChecked(program: BCHIR): IResult {
    let diag = DiagnosticEngine()
    diag.SetSourceManager(SourceManager())
    diag.DisableDiagnose()
    return BCHIRInterpreter(program, diag).Run()
}

private func Failed(result: IResult): Bool {
    match (result) { case IException(_) => true case _ => false }
}

private func FunctionPackage(code: BCHIRDefinition): ArrayList<BCHIR> {
    let pkg = BCHIR()
    pkg.AddFunction("f", code)
    return ArrayList<BCHIR>([pkg])
}

@Test
class BCHIRValidationTest {
    @TestCase
    func popsRejectInvalidCountsWithoutConsumingValues(): Unit {
        let stack = InterpreterStack()
        @Expect(ArenaThrows<BCHIRException>({ => let _ = stack.ArgsPopIVal() }))
        stack.ArgsPush(InterpreterValue.MakeBool(true))
        @Expect(ArenaThrows<BCHIRException>({ => let _ = stack.ArgsPop(-1) }))
        @Expect(ArenaThrows<BCHIRException>({ => let _ = stack.ArgsPop(2) }))
        @Expect(stack.ArgsSize(), 1)
        @Expect(stack.ArgsPop(0).isEmpty())
    }

    @TestCase
    func aggregateAndScalarUnderflow(): Unit {
        for (op in [OpCode.TUPLE, OpCode.ARRAY, OpCode.VARRAY, OpCode.ALLOCATE_RAW_ARRAY_LITERAL]) {
            for (count in [-1i64, 2i64]) {
                let program = BCHIR()
                let code = program.GetLinkedByteCode()
                code.PushOp(OpCode.UNIT)
                code.PushOp(op)
                code.PushCell(count)
                code.PushOp(OpCode.EXIT)
                @Expect(Failed(RunChecked(program)))
            }
        }
        let program = BCHIR()
        let code = program.GetLinkedByteCode()
        code.PushOp(OpCode.BIN_EQUAL)
        code.PushCell(TypeKindIndex(TypeKind.TYPE_BOOLEAN))
        code.PushCell(0)
        code.PushOp(OpCode.EXIT)
        @Expect(Failed(RunChecked(program)))
    }

    @TestCase
    func missingAndInvalidConditionsDoNotSelectFalse(): Unit {
        for (invalid in [false, true]) {
            let program = BCHIR()
            let code = program.GetLinkedByteCode()
            if (invalid) {
                code.PushOp(OpCode.FRAME); code.PushCell(1)
                code.PushOp(OpCode.LVAR); code.PushCell(0)
            }
            let pc = code.Size()
            code.PushOp(OpCode.BRANCH); code.PushCell(pc + 3); code.PushCell(pc + 4)
            code.PushOp(OpCode.ABORT)
            code.PushOp(OpCode.UNIT)
            code.PushOp(OpCode.EXIT)
            @Expect(Failed(RunChecked(program)))
        }
    }

    @TestCase
    func staleTrueCannotEscapeByJumpOrFallthrough(): Unit {
        for (target in [-1i64, 1i64, 7i64, 8i64, Int64.Max]) {
            let program = BCHIR()
            let code = program.GetLinkedByteCode()
            code.PushOp(OpCode.BOOL); code.PushCell(1)
            code.PushOp(OpCode.JUMP); code.PushCell(target)
            code.PushOp(OpCode.BOOL); code.PushCell(1)
            code.PushOp(OpCode.EXIT)
            @Expect(Failed(RunChecked(program)))
        }
        let program = BCHIR()
        program.GetLinkedByteCode().PushOp(OpCode.UNIT)
        @Expect(Failed(RunChecked(program)))
    }

    @TestCase
    func initializerMustReachCompletion(): Unit {
        let pkg = BCHIR()
        let initCode = BCHIRDefinition()
        initCode.PushOp(OpCode.BOOL); initCode.PushCell(1)
        initCode.PushOp(OpCode.EXIT)
        pkg.AddFunction("init", initCode)
        pkg.initFuncsForConsts.add("init")
        let linker = BCHIRLinker()
        linker.RunForConstEval(ArrayList<BCHIR>([pkg]))
        let program = linker.GetLinkedBCHIR()
        let code = program.GetLinkedByteCode()
        code.SetOp(code.Size() - 1, OpCode.BOOL)
        code.PushCell(1); code.PushOp(OpCode.EXIT)
        @Expect(Failed(RunChecked(program)))
    }

    @TestCase
    func restartDiscardsAbandonedCallAndLocals(): Unit {
        let program = BCHIR()
        let code = program.GetLinkedByteCode()
        code.PushOp(OpCode.FUNC); code.PushCell(5)
        code.PushOp(OpCode.APPLY); code.PushCell(1)
        code.PushOp(OpCode.ABORT)
        code.PushOp(OpCode.FRAME); code.PushCell(1)
        code.PushOp(OpCode.BOOL); code.PushCell(1)
        code.PushOp(OpCode.LVAR_SET); code.PushCell(0)
        code.PushOp(OpCode.ABORT)
        code.PushOp(OpCode.UNIT); code.PushOp(OpCode.RETURN)
        code.PushOp(OpCode.LVAR); code.PushCell(0); code.PushOp(OpCode.EXIT)
        let interpreter = BCHIRInterpreter(program, DiagnosticEngine())
        @Expect(Failed(interpreter.Run()))
        let result = interpreter.Run(baseIndex: 12)
        @Expect(match (result) { case ISuccess(v) => v.kind == InterpreterValueKind.IUNIT case _ => false })
        @Expect(Failed(interpreter.Run(baseIndex: 14)))
    }

    @TestCase
    func restartPreservesOnlySeededGlobals(): Unit {
        let program = BCHIR()
        program.SetNumGlobalVars(1)
        let code = program.GetLinkedByteCode()
        code.PushOp(OpCode.BOOL); code.PushCell(0)
        code.PushOp(OpCode.GVAR_SET); code.PushCell(0)
        code.PushOp(OpCode.ABORT)
        code.PushOp(OpCode.GVAR); code.PushCell(0)
        code.PushOp(OpCode.DEREF); code.PushOp(OpCode.EXIT)
        let interpreter = BCHIRInterpreter(program, DiagnosticEngine())
        interpreter.SetGlobalVars(HashMap<Int64, InterpreterValue>([(0, InterpreterValue.MakeBool(true))]))
        @Expect(Failed(interpreter.Run()))
        let result = interpreter.Run(baseIndex: 5)
        @Expect(match (result) { case ISuccess(v) => v.GetBool() case _ => false })
    }

    @TestCase
    func frameBoundsAndRestoreAreRelativeToBase(): Unit {
        let env = InterpreterEnv(0)
        env.AllocateLocalVarsForFrame(1)
        @Assert(env.SetLocal(0, InterpreterValue.MakeBool(true)))
        env.StartStackFrame()
        env.AllocateLocalVarsForFrame(1)
        @Expect(env.GetLocal(-1).IsInvalid())
        @Expect(!env.SetLocal(-1, InterpreterValue.MakeUnit()))
        env.RestoreStackFrameTo(2)
        @Expect(env.GetBP(), 1)
        env.RestoreStackFrameTo(0)
        @Expect(env.GetLocal(0).GetBool())
        @Expect(!env.SetLocal(1, InterpreterValue.MakeUnit()))
    }

    @TestCase
    func arrayHeaderIsNotAnElement(): Unit {
        for (op in [OpCode.GETREF, OpCode.STOREINREF, OpCode.INTRINSIC1]) {
            let program = BCHIR()
            let code = program.GetLinkedByteCode()
            if (op == OpCode.STOREINREF) { code.PushOp(OpCode.UNIT) }
            code.PushOp(OpCode.INT32); code.PushCell(1)
            code.PushOp(OpCode.ALLOCATE_RAW_ARRAY)
            if (op == OpCode.INTRINSIC1) {
                code.PushOp(OpCode.INT32); code.PushCell(-1)
                code.PushOp(op); code.PushCell(10); code.PushCell(0xffffffff)
            } else {
                code.PushOp(op); code.PushCell(1); code.PushCell(-1)
                if (op == OpCode.GETREF) { code.PushOp(OpCode.DEREF) }
            }
            code.PushOp(OpCode.EXIT)
            @Expect(Failed(RunChecked(program)))
        }
    }

    @TestCase
    func rejectsNegativeAllocationCounts(): Unit {
        for (op in [OpCode.FRAME, OpCode.ALLOCATE_STRUCT, OpCode.ALLOCATE_CLASS]) {
            let program = BCHIR()
            let code = program.GetLinkedByteCode()
            code.PushOp(op)
            if (op == OpCode.ALLOCATE_CLASS) { code.PushCell(1) }
            code.PushCell(-1)
            code.PushOp(OpCode.UNIT); code.PushOp(OpCode.EXIT)
            @Expect(Failed(RunChecked(program)))
        }
    }

    @TestCase
    func unmappedPoolIndicesCannotAliasPriorPackages(): Unit {
        let prior = BCHIR()
        prior.AddString("other")
        prior.AddType("other")
        prior.AddFileName("other")
        for (op in [OpCode.STRING, OpCode.INTRINSIC1, OpCode.UNIT]) {
            let code = BCHIRDefinition()
            code.PushOp(op)
            if (op == OpCode.STRING) { code.PushCell(0) }
            if (op == OpCode.INTRINSIC1) { code.PushCell(10); code.PushCell(0) }
            if (op == OpCode.UNIT) { code.AddCodePositionAnnotation(0, BCHIRCodePosition(0, 1, 1)) }
            let packages = FunctionPackage(code)
            packages.add(prior, at: 0)
            @Expect(ArenaThrows<BCHIRException>({ => let _ = BCHIRLinker().Run(packages) }))
        }
        let program = BCHIR()
        let code = program.GetLinkedByteCode()
        code.PushOp(OpCode.STRING); code.PushCell(0); code.PushOp(OpCode.EXIT)
        @Expect(Failed(RunChecked(program)))
    }

    @TestCase
    func stringEqualityUsesContentsAcrossAllocations(): Unit {
        for (op in [OpCode.BIN_EQUAL, OpCode.BIN_NOTEQ]) {
            for ((lhs, rhs, kind) in [("", "", TypeKind.TYPE_BOOLEAN), ("a", "a", TypeKind.TYPE_TUPLE),
                ("仓颉", "仓颉", TypeKind.TYPE_STRUCT), ("a", "b", TypeKind.TYPE_STRUCT)]) {
                let program = BCHIR()
                let code = program.GetLinkedByteCode()
                code.PushOp(OpCode.STRING); code.PushCell(program.AddString(lhs))
                code.PushOp(OpCode.STRING); code.PushCell(program.AddString(rhs))
                code.PushOp(op); code.PushCell(TypeKindIndex(kind)); code.PushCell(0)
                code.PushOp(OpCode.EXIT)
                let result = RunChecked(program)
                let expected = (lhs == rhs) == (op == OpCode.BIN_EQUAL)
                @Expect(match (result) { case ISuccess(v) => v.GetBool() == expected case _ => false })
            }
        }
    }
}

@Test
class BCHIRBoundsTest {
    @TestCase
    func invalidBranchHandlerAndFunctionTargets(): Unit {
        for (op in [OpCode.BRANCH, OpCode.ALLOCATE_EXC, OpCode.FUNC]) {
            let program = BCHIR()
            let code = program.GetLinkedByteCode()
            code.PushOp(OpCode.BOOL); code.PushCell(1)
            code.PushOp(op)
            if (op == OpCode.BRANCH) { code.PushCell(5) }
            code.PushCell(Int64.Max)
            code.PushOp(OpCode.UNIT); code.PushOp(OpCode.EXIT)
            @Expect(Failed(RunChecked(program)))
            if (op != OpCode.FUNC) {
                @Expect(ArenaThrows<BCHIRException>({ => let _ = BCHIRLinker().Run(FunctionPackage(code)) }))
            }
        }
    }

    @TestCase
    func stringLengthFitsTheByteCountField(): Unit {
        @Expect(BCHIRInterpreter.FitsStringLength(4294967295))
        @Expect(!BCHIRInterpreter.FitsStringLength(4294967296))
    }

    @TestCase
    func negativeTrimIsRejectedBeforeMutation(): Unit {
        let stack = InterpreterStack()
        stack.ArgsPush(InterpreterValue.MakeUnit())
        @Expect(ArenaThrows<BCHIRException>({ => let _ = stack.ArgsRemoveAfter(-1) }))
        @Expect(stack.ArgsSize(), 1)
    }

    @TestCase
    func truncatedInstructionsAndOversizedCounts(): Unit {
        for (op in [OpCode.INT64, OpCode.JUMP, OpCode.BRANCH, OpCode.TYPECAST_EXC, OpCode.SWITCH,
            OpCode.GETREF, OpCode.STOREINREF, OpCode.FIELD_TPL, OpCode.SYSCALL, OpCode.CAPPLY]) {
            let program = BCHIR()
            let code = program.GetLinkedByteCode()
            code.PushOp(op)
            for (_ in 1..GetOpCodeArgSize(op)) { code.PushCell(0) }
            @Expect(Failed(RunChecked(program)))
            @Expect(ArenaThrows<BCHIRException>({ => let _ = BCHIRLinker().Run(FunctionPackage(code)) }))
        }
        for (op in [OpCode.SWITCH, OpCode.GETREF, OpCode.STOREINREF, OpCode.FIELD_TPL, OpCode.SYSCALL, OpCode.CAPPLY]) {
            for (count in [1i64, 4611686018427387904i64, Int64.Max, -2i64]) {
                let program = BCHIR()
                let code = program.GetLinkedByteCode()
                code.PushOp(OpCode.INT32); code.PushCell(1)
                code.PushOp(op)
                if (op == OpCode.SWITCH || op == OpCode.SYSCALL) { code.PushCell(TypeKindIndex(TypeKind.TYPE_INT32)) }
                code.PushCell(count)
                if (op == OpCode.SWITCH || op == OpCode.SYSCALL || op == OpCode.CAPPLY) { code.PushCell(0) }
                @Expect(Failed(RunChecked(program)))
                @Expect(ArenaThrows<BCHIRException>({ => let _ = BCHIRLinker().Run(FunctionPackage(code)) }))
            }
        }
    }

    @TestCase
    func switchValidatesDefaultAndUnselectedTargets(): Unit {
        for (target in [9i64, 10i64, Int64.Max]) {
            let program = BCHIR()
            let code = program.GetLinkedByteCode()
            code.PushOp(OpCode.INT32); code.PushCell(3)
            code.PushOp(OpCode.SWITCH); code.PushCell(TypeKindIndex(TypeKind.TYPE_INT32)); code.PushCell(1)
            code.Push8Bytes(3)
            code.PushCell(target); code.PushCell(9)
            code.PushOp(OpCode.BOOL); code.PushCell(1); code.PushOp(OpCode.EXIT)
            if (target == 9) {
                @Expect(match (RunChecked(program)) { case ISuccess(v) => v.GetBool() case _ => false })
                let linked = BCHIRLinker().Run(FunctionPackage(code)).GetLinkedByteCode()
                @Expect(linked.Get(14), 16)
                @Expect(linked.Get(15), 16)
            } else {
                @Expect(Failed(RunChecked(program)))
                @Expect(ArenaThrows<BCHIRException>({ => let _ = BCHIRLinker().Run(FunctionPackage(code)) }))
            }
        }
    }

    @TestCase
    func constEvalRejectsMalformedGlobal(): Unit {
        let pkg = BCHIR()
        let code = BCHIRDefinition()
        code.PushOp(OpCode.STRING); code.PushCell(0)
        pkg.AddGlobalVar("bad", code)
        let linker = BCHIRLinker()
        @Expect(linker.RunForConstEval(ArrayList<BCHIR>([pkg])).isEmpty())
        @Expect(Failed(RunChecked(linker.GetLinkedBCHIR())))
    }

    @TestCase
    func extremeIndicesAreRejectedBeforeAddition(): Unit {
        let env = InterpreterEnv(0)
        env.AllocateLocalVarsForFrame(1)
        env.StartStackFrame()
        @Expect(!env.SetLocal(Int64.Max, InterpreterValue.MakeUnit()))
        @Expect(env.GetLocal(Int64.Max).IsInvalid())
        @Expect(!env.SetGlobal(Int64.Max, InterpreterValue.MakeUnit()))
        let program = BCHIR()
        let code = program.GetLinkedByteCode()
        @Expect(ArenaThrows<BCHIRException>({ => let _ = code.Get8Bytes(Int64.Max) }))
        code.PushOp(OpCode.INT32); code.PushCell(1)
        code.PushOp(OpCode.ALLOCATE_RAW_ARRAY)
        code.PushOp(OpCode.INT64); code.Push8Bytes(Int64.Max)
        code.PushOp(OpCode.UNIT)
        code.PushOp(OpCode.RAW_ARRAY_INIT_BY_VALUE)
        code.PushOp(OpCode.EXIT)
        @Expect(Failed(RunChecked(program)))
    }

    @TestCase
    func allocationGrowthIsChargedBeforeLooping(): Unit {
        for (op in [OpCode.FRAME, OpCode.ALLOCATE_STRUCT, OpCode.ALLOCATE_CLASS, OpCode.GVAR_SET, OpCode.LVAR_SET]) {
            let program = BCHIR()
            let code = program.GetLinkedByteCode()
            code.PushOp(OpCode.UNIT)
            code.PushOp(op)
            if (op == OpCode.ALLOCATE_CLASS) { code.PushCell(1) }
            code.PushCell(999999)
            code.PushOp(OpCode.UNIT); code.PushOp(OpCode.EXIT)
            @Expect(Failed(RunChecked(program)))
        }
    }

    @TestCase
    func serializedSuperclassCycleIsRejected(): Unit {
        let pkg = BCHIR()
        let first = BCHIRSClassInfo()
        first.superClasses.add("B")
        pkg.AddSClass("A", first)
        let second = BCHIRSClassInfo()
        second.superClasses.add("A")
        pkg.AddSClass("B", second)
        @Expect(ArenaThrows<BCHIRException>({ => let _ = BCHIRLinker().Run(ArrayList<BCHIR>([pkg])) }))
    }

    @TestCase
    func linkedSuperclassCycleTerminates(): Unit {
        let program = BCHIR()
        let info = BCHIRClassInfo()
        info.superClasses.add(1)
        program.AddClass(1, info)
        let code = program.GetLinkedByteCode()
        code.PushOp(OpCode.ALLOCATE_CLASS); code.PushCell(1); code.PushCell(0)
        code.PushOp(OpCode.INSTANCEOF); code.PushCell(2)
        code.PushOp(OpCode.EXIT)
        @Expect(match (RunChecked(program)) { case ISuccess(v) => !v.GetBool() case _ => false })
    }
}
