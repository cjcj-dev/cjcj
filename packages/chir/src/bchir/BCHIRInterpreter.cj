package cjcj::chir.bchir

import cjcj::chir.*
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import std.collection.*

public class BCHIRInterpreter {
    public static let INTERNAL_PLAYGROUND_SIZE: Int64 = 20
    public static let EXTERNAL_PLAYGROUND_SIZE: Int64 = 20
    static let MAX_CALL_DEPTH: Int64 = 1024
    static let MAX_STEPS: Int64 = 1_000_000
    var steps = 0i64
    let bchir: BCHIR
    let diag: BasicDiagnosticEngine
    let is32BitPointer: Bool
    var interpStack = InterpreterStack()
    var arena = InterpreterArena()
    var env = InterpreterEnv(0)
    let initialGlobals = HashMap<Int64, InterpreterValue>()

    // Mirrors C++ BCHIRInterpreter.h:139-141.
    var interpreterError: Bool = false

    var currentException: Option<InterpreterValue> = None
    var pendingExceptionTarget: Option<Int64> = None
    var requiresRuntimeFinalizerRegistration: Bool = false

    public init(bchir: BCHIR, diag: BasicDiagnosticEngine, is32BitPointer!: Bool = sizeOf<IntNative>() == 4) {
        this.bchir = bchir
        this.diag = diag
        this.is32BitPointer = is32BitPointer
    }
}

extend BCHIRInterpreter {
    public func RequiresRuntimeFinalizerRegistration(): Bool {
        return requiresRuntimeFinalizerRegistration
    }

    public func Run(baseIndex!: Int64 = 0, expectsReturn!: Bool = true): IResult {
        // Each invocation starts with only the explicitly supplied globals.
        // A failed call can leave frames, heap pointers and partial stores.
        interpStack = InterpreterStack()
        arena = InterpreterArena()
        interpreterError = false
        requiresRuntimeFinalizerRegistration = false
        currentException = None
        pendingExceptionTarget = None
        try {
            env = InterpreterEnv(bchir.GetNumGlobalVars())
            for ((index, value) in initialGlobals) {
                if (!env.SetGlobal(index, value)) { return IException(InterpreterValue.MakeInvalid()) }
            }
            steps = env.GlobalSize()
            return Execute(baseIndex, expectsReturn)
        } catch (_: BCHIRException) {
            return IException(InterpreterValue.MakeInvalid())
        }
    }

    private func Charge(pc: Int64, count: Int64): Unit {
        if (count < 0) { throw BCHIRException("negative allocation size") }
        if (count > MAX_STEPS - steps) {
            ReportConstEvalException(pc, "constant evaluation exceeded the limit of ${MAX_STEPS} instructions",
                limit: true)
            throw BCHIRException("instruction limit exceeded")
        }
        steps += count
    }

    private func Execute(baseIndex: Int64, expectsReturn: Bool): IResult {
        var pc = baseIndex
        let code = bchir.GetLinkedByteCode()
        let starts = code.InstructionStarts(true)
        if (pc < 0 || pc >= starts.size || !starts[pc]) {
            return IException(InterpreterValue.MakeInvalid())
        }
        // Direct entry into a zero-argument function bypasses APPLY. Supply
        // the callee consumed by the generated FRAME / DROP prologue.
        if (OpCodeFromIndex(code.Get(pc)) == OpCode.FRAME && pc + 2 < code.Size() &&
            OpCodeFromIndex(code.Get(pc + 2)) == OpCode.DROP) {
            interpStack.ArgsPush(InterpreterValue.MakeFunction(pc))
        }
        let completion: Option<Int64> = if (baseIndex == 0) { code.constEvalCompletion } else { None }
        var completed = completion.isNone()
        while (pc >= 0 && pc < code.Size()) {
            Charge(pc, 1)
            // ConstEval replaces the original EXIT with BOOL true / EXIT.
            if (completion == Some(pc) && interpStack.CtrlSize() == 0) { completed = true }
            let opCode = OpCodeFromIndex(code.Get(pc))
            if (opCode == OpCode.JUMP) {
                pc = code.Get(pc + 1)
            } else if (IsSmallIntOp(opCode)) {
                interpStack.ArgsPush(InterpreterValue.MakeInt(IntOpKind(opCode), code.Get(pc + 1)))
                pc += 1 + GetOpCodeArgSize(opCode)
            } else if (opCode == OpCode.INT64) {
                interpStack.ArgsPush(InterpreterValue.MakeInt(IntOpKind(opCode), code.Get8Bytes(pc + 1)))
                pc += 1 + GetOpCodeArgSize(opCode)
            } else if (opCode == OpCode.INTNAT) {
                interpStack.ArgsPush(IValUtils.PrimitiveIntNat(code.Get8Bytes(pc + 1), is32BitPointer: is32BitPointer))
                pc += 1 + GetOpCodeArgSize(opCode)
            } else if (IsSmallUIntOp(opCode)) {
                interpStack.ArgsPush(InterpreterValue.MakeUInt(UIntOpKind(opCode), code.Get(pc + 1)))
                pc += 1 + GetOpCodeArgSize(opCode)
            } else if (opCode == OpCode.UINT64) {
                interpStack.ArgsPush(InterpreterValue.MakeUInt(UIntOpKind(opCode), code.Get8Bytes(pc + 1)))
                pc += 1 + GetOpCodeArgSize(opCode)
            } else if (opCode == OpCode.UINTNAT) {
                interpStack.ArgsPush(IValUtils.PrimitiveUIntNat(code.Get8Bytes(pc + 1), is32BitPointer: is32BitPointer))
                pc += 1 + GetOpCodeArgSize(opCode)
            } else if (opCode == OpCode.FLOAT16 || opCode == OpCode.FLOAT32) {
                let value = Float64(Float32.fromBits(UInt32(code.Get(pc + 1))))
                interpStack.ArgsPush(InterpreterValue.MakeFloat(FloatOpKind(opCode), value))
                pc += 1 + GetOpCodeArgSize(opCode)
            } else if (opCode == OpCode.FLOAT64) {
                let raw = code.Get8Bytes(pc + 1)
                let bits = if (raw >= 0) { UInt64(raw) } else { UInt64.Max - UInt64(-(raw + 1)) }
                interpStack.ArgsPush(InterpreterValue.MakeFloat(InterpreterValueKind.IFLOAT64,
                    Float64.fromBits(bits)))
                pc += 1 + GetOpCodeArgSize(opCode)
            } else if (opCode == OpCode.BOOL) {
                interpStack.ArgsPush(InterpreterValue.MakeBool(code.Get(pc + 1) != 0))
                pc += 2
            } else if (opCode == OpCode.RUNE) {
                interpStack.ArgsPush(InterpreterValue.MakeRune(Rune(code.Get(pc + 1))))
                pc += 2
            } else if (opCode == OpCode.UNIT) {
                interpStack.ArgsPush(InterpreterValue.MakeUnit())
                pc += 1
            } else if (opCode == OpCode.NULLPTR) {
                interpStack.ArgsPush(InterpreterValue.MakeNull())
                pc += 1
            } else if (opCode == OpCode.STRING) {
                let text = bchir.GetString(code.Get(pc + 1))
                if (!FitsStringLength(text.size)) { return IException(InterpreterValue.MakeInvalid()) }
                Charge(pc, text.size)
                InterpretString(text)
                pc += 2
            } else if (opCode == OpCode.FUNC) {
                interpStack.ArgsPush(InterpreterValue.MakeFunction(code.Get(pc + 1)))
                pc += 2
            } else if (opCode == OpCode.TUPLE) {
                interpStack.ArgsPush(InterpreterValue.MakeTuple(interpStack.ArgsPop(code.Get(pc + 1))))
                pc += 2
            } else if (opCode == OpCode.ARRAY || opCode == OpCode.VARRAY) {
                interpStack.ArgsPush(InterpreterValue.MakeArray(interpStack.ArgsPop(code.Get(pc + 1))))
                pc += 2
            } else if (opCode == OpCode.VARRAY_GET) {
                if (let Some(value) <- InterpretVArrayGet(pc)) {
                    interpStack.ArgsPush(value)
                    pc += 1 + GetOpCodeArgSize(opCode)
                } else {
                    return IException(InterpreterValue.MakeInvalid())
                }
            } else if (opCode == OpCode.ALLOCATE_RAW_ARRAY || opCode == OpCode.ALLOCATE_RAW_ARRAY_EXC) {
                let sizeValue = interpStack.ArgsPopIVal()
                if (!sizeValue.IsIntLike()) {
                    return IException(InterpreterValue.MakeInvalid())
                }
                let size = sizeValue.GetInt()
                if (size < 0) {
                    if (TryDispatchBuiltinException(opCode, pc, ["NegativeArraySizeException"])) {
                        if (let Some(target) <- pendingExceptionTarget) {
                            pendingExceptionTarget = None
                            pc = target
                            continue
                        }
                    }
                    return IException(InterpreterValue.MakeInvalid())
                }
                Charge(pc, size)
                let items = ArrayList<InterpreterValue>()
                items.add(InterpreterValue.MakeInt(InterpreterValueKind.IINT64, size))
                var itemIdx: Int64 = 0
                while (itemIdx < size) {
                    items.add(InterpreterValue.MakeNull())
                    itemIdx++
                }
                // Mirrors C++ BCHIRInterpreter.cpp:1742-1744.
                interpStack.ArgsPush(AllocateValue(InterpreterValue.MakeArray(items)))
                pc += 1 + GetOpCodeArgSize(opCode)
            } else if (opCode == OpCode.ALLOCATE_RAW_ARRAY_LITERAL ||
                opCode == OpCode.ALLOCATE_RAW_ARRAY_LITERAL_EXC) {
                // Mirrors C++ BCHIRInterpreter.cpp:1717-1744.
                interpStack.ArgsPush(AllocateValue(InterpreterValue.MakeArray(interpStack.ArgsPop(code.Get(pc + 1)))))
                pc += 1 + GetOpCodeArgSize(opCode)
            } else if (opCode == OpCode.RAW_ARRAY_LITERAL_INIT) {
                if (!RawArrayLiteralInit(code.Get(pc + 1))) {
                    return IException(InterpreterValue.MakeInvalid())
                }
                pc += 2
            } else if (opCode == OpCode.RAW_ARRAY_INIT_BY_VALUE) {
                if (!RawArrayInitByValue()) {
                    return IException(InterpreterValue.MakeInvalid())
                }
                pc += 1
            } else if (opCode == OpCode.ALLOCATE_STRUCT || opCode == OpCode.ALLOCATE_STRUCT_EXC) {
                let fieldCount = code.Get(pc + 1)
                Charge(pc, fieldCount)
                let fields = ArrayList<InterpreterValue>()
                var fieldIdx: Int64 = 0
                while (fieldIdx < fieldCount) {
                    fields.add(InterpreterValue.MakeNull())
                    fieldIdx++
                }
                // Mirrors C++ BCHIRInterpreter.cpp:77-83.
                interpStack.ArgsPush(AllocateValue(InterpreterValue.MakeTuple(fields)))
                pc += 1 + GetOpCodeArgSize(opCode)
            } else if (opCode == OpCode.ALLOCATE_CLASS || opCode == OpCode.ALLOCATE_CLASS_EXC) {
                let classId = code.Get(pc + 1)
                let fieldCount = code.Get(pc + 2)
                Charge(pc, fieldCount)
                let fields = ArrayList<InterpreterValue>()
                var fieldIdx: Int64 = 0
                while (fieldIdx < fieldCount) {
                    fields.add(InterpreterValue.MakeNull())
                    fieldIdx++
                }
                // Mirrors C++ BCHIRInterpreter.cpp:91-100.
                interpStack.ArgsPush(AllocateValue(InterpreterValue.MakeObject(classId, fields)))
                pc += 1 + GetOpCodeArgSize(opCode)
            } else if (opCode == OpCode.ALLOCATE || opCode == OpCode.ALLOCATE_EXC) {
                // Mirrors C++ BCHIRInterpreter.cpp:62-67.
                interpStack.ArgsPush(AllocateValue(InterpreterValue.MakeNull()))
                pc += 1 + GetOpCodeArgSize(opCode)
            } else if (opCode == OpCode.FRAME) {
                Charge(pc, code.Get(pc + 1))
                env.AllocateLocalVarsForFrame(code.Get(pc + 1))
                pc += 2
            } else if (opCode == OpCode.LVAR) {
                let local = env.GetLocal(code.Get(pc + 1))
                if (local.IsInvalid()) { return IException(InterpreterValue.MakeInvalid()) }
                interpStack.ArgsPush(local)
                pc += 2
            } else if (opCode == OpCode.GVAR) {
                interpStack.ArgsPush(InterpreterValue.MakeGlobalPointer(code.Get(pc + 1)))
                pc += 2
            } else if (opCode == OpCode.LVAR_SET) {
                let ok = env.SetLocal(code.Get(pc + 1), interpStack.ArgsPopIVal())
                if (!ok) {
                    return IException(InterpreterValue.MakeInvalid())
                }
                pc += 2
            } else if (opCode == OpCode.GVAR_SET) {
                let index = code.Get(pc + 1)
                if (index < 0 || index == Int64.Max) { return IException(InterpreterValue.MakeInvalid()) }
                if (index >= env.GlobalSize()) { Charge(pc, index - env.GlobalSize() + 1) }
                let ok = env.SetGlobal(index, interpStack.ArgsPopIVal())
                if (!ok) {
                    return IException(InterpreterValue.MakeInvalid())
                }
                pc += 2
            } else if (opCode == OpCode.DROP) {
                interpStack.ArgsPopBack()
                pc += 1
            } else if (opCode == OpCode.STORE) {
                let pointer = interpStack.ArgsPopIVal()
                let value = interpStack.ArgsPopIVal()
                if (!StoreThroughPointer(pointer, value)) {
                    return IException(InterpreterValue.MakeInvalid())
                }
                pc += 1
            } else if (opCode == OpCode.BRANCH) {
                let condition = interpStack.ArgsPopIVal()
                if (condition.IsInvalid()) { return IException(InterpreterValue.MakeInvalid()) }
                pc = if (IValUtils.IsTruthy(condition)) { code.Get(pc + 1) } else { code.Get(pc + 2) }
            } else if (opCode == OpCode.APPLY || opCode == OpCode.APPLY_EXC) {
                let argCount = code.Get(pc + 1)
                if (argCount <= 0 || interpStack.Available() < argCount) {
                    return IException(InterpreterValue.MakeInvalid())
                }
                let functionValue = interpStack.ArgsGet(argCount, 0)
                if (functionValue.kind != InterpreterValueKind.IFUNC) {
                    return IException(InterpreterValue.MakeInvalid())
                }
                let target = functionValue.GetFunctionIndex()
                if (target < 0 || target >= starts.size || !starts[target]) {
                    return IException(InterpreterValue.MakeInvalid())
                }
                let targetFrame = CurrentFrameName(code, target)
                if (targetFrame == "linker_dummy_abort_function") {
                    return IException(InterpreterValue.MakeInvalid())
                }
                if (!EnterCall(opCode, pc, argCount)) { return IException(InterpreterValue.MakeInvalid()) }
                pc = functionValue.GetFunctionIndex()
            } else if (opCode == OpCode.INVOKE || opCode == OpCode.INVOKE_EXC) {
                let argCount = code.Get(pc + 1)
                // INVOKE counts the receiver and arguments. Its separate
                // callee placeholder also belongs to the called frame.
                if (argCount <= 0 || interpStack.Available() <= argCount) {
                    return IException(InterpreterValue.MakeInvalid())
                }
                let receiver = interpStack.ArgsGet(argCount, 0)
                if (let Some(receiverObject) <- DereferencePointer(receiver)) {
                    if (receiverObject.kind != InterpreterValueKind.IOBJECT) {
                        return IException(InterpreterValue.MakeInvalid())
                    }
                    if (let Some(functionIndex) <- FindMethod(receiverObject.GetClassId(), code.Get(pc + 2))) {
                        if (functionIndex < 0 || functionIndex >= starts.size || !starts[functionIndex]) {
                            return IException(InterpreterValue.MakeInvalid())
                        }
                        if (!EnterCall(opCode, pc, argCount + 1)) { return IException(InterpreterValue.MakeInvalid()) }
                        pc = functionIndex
                    } else {
                        return IException(InterpreterValue.MakeInvalid())
                    }
                } else {
                    return IException(InterpreterValue.MakeInvalid())
                }
            } else if (opCode == OpCode.ASG) {
                let pointer = interpStack.ArgsPopIVal()
                let value = interpStack.ArgsPopIVal()
                if (!StoreThroughPointer(pointer, value)) {
                    return IException(InterpreterValue.MakeInvalid())
                }
                interpStack.ArgsPush(InterpreterValue.MakeUnit())
                pc += 1
            } else if (opCode == OpCode.DEREF) {
                if (let Some(value) <- DereferencePointer(interpStack.ArgsPopIVal())) {
                    interpStack.ArgsPush(value)
                    pc += 1
                } else {
                    return IException(InterpreterValue.MakeInvalid())
                }
            } else if (opCode == OpCode.GETREF) {
                let target = interpStack.ArgsPopIVal()
                if (target.kind != InterpreterValueKind.IPOINTER) {
                    return IException(InterpreterValue.MakeInvalid())
                }
                interpStack.ArgsPush(PointerWithCodePath(target, pc + 2, code.Get(pc + 1)))
                pc += 2 + code.Get(pc + 1)
            } else if (opCode == OpCode.STOREINREF) {
                let target = interpStack.ArgsPopIVal()
                let value = interpStack.ArgsPopIVal()
                if (target.kind != InterpreterValueKind.IPOINTER) {
                    return IException(InterpreterValue.MakeInvalid())
                }
                let storePointer = PointerWithCodePath(target, pc + 2, code.Get(pc + 1))
                if (!StoreThroughPointer(storePointer, value)) {
                    return IException(InterpreterValue.MakeInvalid())
                }
                interpStack.ArgsPush(InterpreterValue.MakeUnit())
                pc += 2 + code.Get(pc + 1)
            } else if (opCode == OpCode.FIELD) {
                if (let Some(fieldValue) <- FieldValue(interpStack.ArgsPopIVal(), code.Get(pc + 1))) {
                    interpStack.ArgsPush(fieldValue)
                    pc += 2
                } else {
                    return IException(InterpreterValue.MakeInvalid())
                }
            } else if (opCode == OpCode.FIELD_TPL) {
                if (let Some(fieldValue) <- TuplePathValue(interpStack.ArgsPopIVal(), pc + 2, code.Get(pc + 1))) {
                    interpStack.ArgsPush(fieldValue)
                    pc += 2 + code.Get(pc + 1)
                } else {
                    return IException(InterpreterValue.MakeInvalid())
                }
            } else if (opCode == OpCode.BOX) {
                let fields = ArrayList<InterpreterValue>()
                fields.add(interpStack.ArgsPopIVal())
                // Mirrors C++ BCHIRInterpreter.cpp:516-523.
                interpStack.ArgsPush(AllocateValue(InterpreterValue.MakeObject(code.Get(pc + 1), fields)))
                pc += 2
            } else if (opCode == OpCode.UNBOX) {
                if (let Some(value) <- UnboxValue(interpStack.ArgsPopIVal())) {
                    interpStack.ArgsPush(value)
                    pc += 1
                } else {
                    return IException(InterpreterValue.MakeInvalid())
                }
            } else if (opCode == OpCode.UNBOX_REF) {
                let boxed = interpStack.ArgsPopIVal()
                if (boxed.kind != InterpreterValueKind.IPOINTER) {
                    return IException(InterpreterValue.MakeInvalid())
                }
                let path = boxed.GetPointerPath()
                path.add(0)
                interpStack.ArgsPush(InterpreterValue.MakePointerWithPath(boxed.GetPointerRootKind(),
                    boxed.GetPointerIndex(), path))
                pc += 1
            } else if (opCode == OpCode.INSTANCEOF) {
                if (let Some(value) <- DereferencePointer(interpStack.ArgsPopIVal())) {
                    if (value.kind == InterpreterValueKind.IOBJECT) {
                        interpStack.ArgsPush(InterpreterValue.MakeBool(IsSubclass(value.GetClassId(), code.Get(pc + 1))))
                        pc += 2
                    } else {
                        return IException(InterpreterValue.MakeInvalid())
                    }
                } else {
                    return IException(InterpreterValue.MakeInvalid())
                }
            } else if (opCode == OpCode.TYPECAST || opCode == OpCode.TYPECAST_EXC) {
                if (let Some(sourceKind) <- TypeKindFromCell(code.Get(pc + 1))) {
                    if (let Some(targetKind) <- TypeKindFromCell(code.Get(pc + 2))) {
                        if (let Some(strategy) <- OverflowStrategyFromCell(code.Get(pc + 3))) {
                            if (let Some(casted) <- InterpretTypeCast(opCode, interpStack.ArgsPopIVal(), sourceKind,
                                targetKind, strategy, pc)) {
                                interpStack.ArgsPush(casted)
                                pc += 1 + GetOpCodeArgSize(opCode)
                            } else if (let Some(target) <- pendingExceptionTarget) {
                                pendingExceptionTarget = None
                                pc = target
                                continue
                            } else {
                                return IException(InterpreterValue.MakeInvalid())
                            }
                        } else {
                            return IException(InterpreterValue.MakeInvalid())
                        }
                    } else {
                        return IException(InterpreterValue.MakeInvalid())
                    }
                } else {
                    return IException(InterpreterValue.MakeInvalid())
                }
            } else if (opCode == OpCode.SWITCH) {
                if (let Some(target) <- InterpretSwitch(pc)) {
                    pc = target
                } else {
                    return IException(InterpreterValue.MakeInvalid())
                }
            } else if (opCode == OpCode.RAISE) {
                let raised = interpStack.ArgsPopIVal()
                currentException = raised
                if (let Some(handler) <- UnwindToHandler()) {
                    pc = handler
                } else {
                    if ((let Some(obj) <- DereferencePointer(raised)) && obj.kind == InterpreterValueKind.IOBJECT) {
                        if (let Some(info) <- bchir.GetClass(obj.GetClassId())) {
                            ReportConstEvalException(pc, info.mangledName)
                        } else {
                            ReportConstEvalException(pc, "Exception")
                        }
                    }
                    return IException(raised)
                }
            } else if (opCode == OpCode.RAISE_EXC) {
                currentException = interpStack.ArgsPopIVal()
                pc = code.Get(pc + 1)
            } else if (opCode == OpCode.GET_EXCEPTION) {
                if (let Some(exceptionValue) <- currentException) {
                    interpStack.ArgsPush(exceptionValue)
                    currentException = None
                    pc += 1
                } else {
                    return IException(InterpreterValue.MakeInvalid())
                }
            } else if (opCode == OpCode.INTRINSIC0 || opCode == OpCode.INTRINSIC0_EXC) {
                let intrinsicKind = code.Get(pc + 1)
                if (BCHIRIntrinsic.IsRegisterFinalizer(intrinsicKind)) {
                    let receiver = interpStack.ArgsPopIVal()
                    RecordObjectInitReturn(receiver)
                    // ConstEval's heap does not move objects, but the intrinsic
                    // has the same receiver-result shape and retains its event.
                    interpStack.ArgsPush(receiver)
                    pc += 1 + GetOpCodeArgSize(opCode)
                } else if (BCHIRIntrinsic.IsReferenceEquality(intrinsicKind)) {
                    let right = interpStack.ArgsPopIVal()
                    let left = interpStack.ArgsPopIVal()
                    interpStack.ArgsPush(InterpreterValue.MakeBool(BCHIRIntrinsic.ReferenceEquals(left, right)))
                    pc += 1 + GetOpCodeArgSize(opCode)
                } else {
                    return IException(InterpreterValue.MakeInvalid())
                }
            } else if (opCode == OpCode.INTRINSIC1 || opCode == OpCode.INTRINSIC1_EXC) {
                let intrinsicKind = code.Get(pc + 1)
                if (BCHIRIntrinsic.IsArrayGetUnchecked(intrinsicKind)) {
                    if (let Some(value) <- InterpretArrayGetUnchecked()) {
                        interpStack.ArgsPush(value)
                        pc += 1 + GetOpCodeArgSize(opCode)
                    } else {
                        return IException(InterpreterValue.MakeInvalid())
                    }
                } else if (BCHIRIntrinsic.IsCanUseSIMD(intrinsicKind)) {
                    interpStack.ArgsRemove(1)
                    interpStack.ArgsPush(InterpreterValue.MakeBool(true))
                    pc += 1 + GetOpCodeArgSize(opCode)
                } else {
                    return IException(InterpreterValue.MakeInvalid())
                }
            } else if (IsUnaryOp(opCode)) {
                let typeKind = TypeKindFromCell(code.Get(pc + 1)) ??
                    return IException(InterpreterValue.MakeInvalid())
                let strategy = OverflowStrategyFromCell(code.Get(pc + 2)) ??
                    return IException(InterpreterValue.MakeInvalid())
                if (!EvaluateUnary(opCode, pc, typeKind, strategy)) {
                    if (let Some(target) <- pendingExceptionTarget) {
                        pendingExceptionTarget = None
                        pc = target
                        continue
                    }
                    return IException(InterpreterValue.MakeInvalid())
                }
                pc += 1 + GetOpCodeArgSize(opCode)
            } else if (IsBinaryOp(opCode)) {
                let typeKind = BinaryTypeKind(opCode, code.Get(pc + 1)) ??
                    return IException(InterpreterValue.MakeInvalid())
                let strategy = OverflowStrategyFromCell(code.Get(pc + 2)) ??
                    return IException(InterpreterValue.MakeInvalid())
                if (!BinOp(opCode, pc, typeKind, strategy)) {
                    if (let Some(target) <- pendingExceptionTarget) {
                        pendingExceptionTarget = None
                        pc = target
                        continue
                    }
                    return IException(InterpreterValue.MakeInvalid())
                }
                pc += 1 + GetOpCodeArgSize(opCode)
            } else if (opCode == OpCode.RETURN) {
                let returnValue = if (interpStack.Available() == 0) {
                    InterpreterValue.MakeUnit()
                } else {
                    interpStack.ArgsPopIVal()
                }
                if (let Some(state) <- interpStack.CtrlPop()) {
                    env.RestoreStackFrameTo(state.envBP)
                    interpStack.ArgsRemoveAfter(state.argStackPtr)
                    interpStack.ArgsPush(returnValue)
                    pc = state.byteCodePtr
                } else {
                    if (!completed) { return IException(InterpreterValue.MakeInvalid()) }
                    if (!expectsReturn) {
                        return INotRun
                    }
                    return ValueToResult(returnValue)
                }
            } else if (opCode == OpCode.EXIT) {
                if (!completed || interpStack.CtrlSize() != 0) { return IException(InterpreterValue.MakeInvalid()) }
                if (!expectsReturn || interpStack.ArgsSize() == 0) {
                    return INotRun
                }
                return ValueToResult(interpStack.ArgsPopIVal())
            } else if (opCode == OpCode.SYSCALL || opCode == OpCode.CAPPLY || opCode == OpCode.ABORT) {
                return IException(InterpreterValue.MakeInvalid())
            } else if (opCode == OpCode.NOT_SUPPORTED) {
                return IException(InterpreterValue.MakeInvalid())
            } else if (opCode == OpCode.INVALID) {
                return IException(InterpreterValue.MakeInvalid())
            } else {
                return IException(InterpreterValue.MakeInvalid())
            }
        }
        return IException(InterpreterValue.MakeInvalid())
    }

    public func GetBCHIR(): BCHIR { return bchir }

    private func EnterCall(opCode: OpCode, pc: Int64, argCount: Int64): Bool {
        if (interpStack.CtrlSize() >= MAX_CALL_DEPTH) {
            ReportConstEvalException(pc, "constant evaluation exceeded the recursion depth limit of ${MAX_CALL_DEPTH}",
                limit: true)
            return false
        }
        interpStack.CtrlPush(ControlState(opCode, interpStack.ArgsSize() - argCount,
            pc + 1 + GetOpCodeArgSize(opCode), env.GetBP()))
        env.StartStackFrame()
        true
    }

    static func FitsStringLength(size: Int64): Bool {
        return size >= 0 && size <= Int64(UInt32.Max)
    }

    // C++: CHIR/Interpreter/BCHIRInterpreter.cpp:617-650.
    private func InterpretString(text: String): Unit {
        let array = IValUtils.StringToArray(text)
        let pointer = AllocateValue(array)
        let fields = ArrayList<InterpreterValue>()
        fields.add(pointer)
        fields.add(InterpreterValue.MakeUInt(InterpreterValueKind.IUINT32, 0))
        fields.add(InterpreterValue.MakeUInt(InterpreterValueKind.IUINT32, text.size))
        interpStack.ArgsPush(InterpreterValue(InterpreterValueKind.ITUPLE, elements: fields,
            textContent: text, isStringTuple: true))
    }

    private func RecordObjectInitReturn(receiver: InterpreterValue): Unit {
        if (let Some(object) <- DereferencePointer(receiver)) {
            if (object.kind == InterpreterValueKind.IOBJECT) {
                if (let Some(classInfo) <- bchir.GetClass(object.GetClassId())) {
                    requiresRuntimeFinalizerRegistration = requiresRuntimeFinalizerRegistration ||
                        classInfo.requiresRuntimeFinalizerRegistration
                    return
                }
            }
        }
        requiresRuntimeFinalizerRegistration = true
    }

    public func PeekValueOfGlobal(index: Int64): InterpreterValue {
        if (env.IsGlobalIndexValid(index)) { return env.GetGlobal(index) }
        return initialGlobals.get(index) ?? InterpreterValue.MakeInvalid()
    }

    public func DereferenceValue(value: InterpreterValue): Option<InterpreterValue> {
        return DereferencePointer(value)
    }

    public func SetGlobalVars(values: HashMap<Int64, InterpreterValue>): Unit {
        for ((index, value) in values) {
            initialGlobals[index] = value.Clone()
            if (env.IsGlobalIndexValid(index)) { env.SetGlobal(index, value) }
        }
    }

    private func IsSubclass(lhs: Int64, rhs: Int64): Bool {
        let seen = HashSet<Int64>()
        let pending = ArrayList<Int64>([lhs])
        while (!pending.isEmpty()) {
            let id = pending.remove(at: pending.size - 1)
            if (id == rhs) { return true }
            if (!seen.add(id)) { continue }
            if (let Some(info) <- bchir.GetClass(id)) {
                pending.add(all: info.superClasses)
            }
        }
        return false
    }

    private func FindMethod(classId: Int64, methodId: Int64): Option<Int64> {
        if (let Some(classInfo) <- bchir.GetClass(classId)) {
            return classInfo.vtable.get(methodId)
        }
        return None
    }

    private func InterpretSwitch(switchPc: Int64): Option<Int64> {
        let selector = interpStack.ArgsPopIVal()
        if (let Some(selectorKind) <- TypeKindFromCell(bchir.GetLinkedByteCode().Get(switchPc + 1))) {
            let selectorBits = BCHIRSwitchCaseValue(BCHIRUInt64FromCell(selector.GetInt()), selectorKind,
                is32BitPointer: is32BitPointer)
            return match (selectorKind) {
                case TypeKind.TYPE_UINT8 => if (selector.kind == InterpreterValueKind.IUINT8) {
                    InterpretSwitchWithType(switchPc, selectorBits)
                } else {
                    None
                }
                case TypeKind.TYPE_UINT16 => if (selector.kind == InterpreterValueKind.IUINT16) {
                    InterpretSwitchWithType(switchPc, selectorBits)
                } else {
                    None
                }
                case TypeKind.TYPE_UINT32 => if (selector.kind == InterpreterValueKind.IUINT32) {
                    InterpretSwitchWithType(switchPc, selectorBits)
                } else {
                    None
                }
                case TypeKind.TYPE_UINT64 => if (selector.kind == InterpreterValueKind.IUINT64) {
                    InterpretSwitchWithType(switchPc, selectorBits)
                } else {
                    None
                }
                case TypeKind.TYPE_UINT_NATIVE => if (selector.kind == InterpreterValueKind.IUINTNAT) {
                    InterpretSwitchWithType(switchPc, selectorBits)
                } else {
                    None
                }
                case TypeKind.TYPE_INT8 => if (selector.kind == InterpreterValueKind.IINT8) {
                    InterpretSwitchWithType(switchPc, selectorBits)
                } else {
                    None
                }
                case TypeKind.TYPE_INT16 => if (selector.kind == InterpreterValueKind.IINT16) {
                    InterpretSwitchWithType(switchPc, selectorBits)
                } else {
                    None
                }
                case TypeKind.TYPE_INT32 => if (selector.kind == InterpreterValueKind.IINT32) {
                    InterpretSwitchWithType(switchPc, selectorBits)
                } else {
                    None
                }
                case TypeKind.TYPE_INT64 => if (selector.kind == InterpreterValueKind.IINT64) {
                    InterpretSwitchWithType(switchPc, selectorBits)
                } else {
                    None
                }
                case TypeKind.TYPE_INT_NATIVE => if (selector.kind == InterpreterValueKind.IINTNAT) {
                    InterpretSwitchWithType(switchPc, selectorBits)
                } else {
                    None
                }
                case TypeKind.TYPE_RUNE => if (selector.kind == InterpreterValueKind.IRUNE) {
                    InterpretSwitchWithType(switchPc, selectorBits)
                } else {
                    None
                }
                case TypeKind.TYPE_BOOLEAN => if (selector.kind == InterpreterValueKind.IBOOL) {
                    InterpretSwitchWithType(switchPc, if (selector.GetBool()) { 1u64 } else { 0u64 })
                } else {
                    None
                }
                case _ => None
            }
        }
        return None
    }

    private func InterpretSwitchWithType(switchPc: Int64, realValue: UInt64): Option<Int64> {
        let code = bchir.GetLinkedByteCode()
        let caseCount = code.Get(switchPc + 2)
        if (caseCount < 0) {
            return None
        }
        let caseStart = switchPc + 3
        let defaultTargetIndex = caseStart + caseCount * 2
        let targetStart = defaultTargetIndex + 1
        var left: Int64 = 0
        var right = caseCount
        while (left < right) {
            let mid = left + (right - left) / 2
            let caseValue = BCHIRUInt64FromCell(code.Get8Bytes(caseStart + mid * 2))
            if (caseValue < realValue) {
                left = mid + 1
            } else {
                right = mid
            }
        }
        if (left < caseCount && BCHIRUInt64FromCell(code.Get8Bytes(caseStart + left * 2)) == realValue) {
            return code.Get(targetStart + left)
        }
        return code.Get(defaultTargetIndex)
    }

    private func ValueToResult(value: InterpreterValue): IResult {
        return ISuccess(value)
    }
}
