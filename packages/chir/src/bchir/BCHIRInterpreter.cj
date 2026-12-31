package cjcj::chir.bchir

import cjcj::chir.*
import cjcj::basic.DEFAULT_POSITION as BasicDefaultPosition
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.Position as BasicPosition
import cjcj::utils.{CJC_ABORT, CJC_ASSERT, OverflowStrategy}
import std.collection.*
import std.math.trunc

public class BCHIRInterpreter {
    public static let INTERNAL_PLAYGROUND_SIZE: Int64 = 20
    public static let EXTERNAL_PLAYGROUND_SIZE: Int64 = 20

    private static let MAX_CALL_DEPTH: Int64 = 1024
    static let MAX_STEPS: Int64 = 1_000_000

    private var steps = 0i64
    private let bchir: BCHIR
    private let diag: BasicDiagnosticEngine
    private let is32BitPointer: Bool
    private var interpStack = InterpreterStack()
    private var arena = InterpreterArena()
    private var env = InterpreterEnv(0)
    private let initialGlobals = HashMap<Int64, InterpreterValue>()
    // Mirrors C++ BCHIRInterpreter.h:139-141.
    private var interpreterError: Bool = false
    private var currentException: Option<InterpreterValue> = None
    private var pendingExceptionTarget: Option<Int64> = None
    private var requiresRuntimeFinalizerRegistration: Bool = false

    public func RequiresRuntimeFinalizerRegistration(): Bool {
        return requiresRuntimeFinalizerRegistration
    }

    public init(bchir: BCHIR, diag: BasicDiagnosticEngine, is32BitPointer!: Bool = sizeOf<IntNative>() == 4) {
        this.bchir = bchir
        this.diag = diag
        this.is32BitPointer = is32BitPointer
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

    // ControlState stores the normal continuation. The preceding cell is
    // the exceptional continuation for calls that have one. Only explicit
    // source exceptions unwind here. Interpreter failures abort evaluation.
    private func UnwindToHandler(): Option<Int64> {
        while (let Some(frame) <- interpStack.CtrlPop()) {
            env.RestoreStackFrameTo(frame.envBP)
            interpStack.ArgsRemoveAfter(frame.argStackPtr)
            if (OpHasExceptionHandler(frame.opCode)) {
                return bchir.GetLinkedByteCode().Get(frame.byteCodePtr - 1)
            }
        }
        return None
    }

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

    // Mirrors C++ BCHIRInterpreter.cpp:1653-1664.
    private func AllocateValue(value: InterpreterValue): InterpreterValue {
        let pointer = arena.Allocate(value)
        if (value.kind != InterpreterValueKind.IOBJECT) {
            return pointer
        }
        let finalizerIndex = bchir.GetClassFinalizer(value.GetClassId())
        if (finalizerIndex != 0) {
            arena.finalizingObjects.add(pointer)
        }
        return pointer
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

    // Mirrors C++ BCHIRInterpreter.cpp:738-741.
    private func RaiseError(_: Int64, _: String): Unit {
        interpreterError = true
    }

    // Mirrors C++ BCHIRInterpreter.cpp:743-747.
    private func RaiseArithmeticExceptionMsg(sourcePc: Int64, str: String): Unit {
        ReportConstEvalException(sourcePc, "ArithmeticException: " + str)
        interpreterError = true
    }

    // Mirrors C++ BCHIRInterpreter.cpp:749-752.
    private func RaiseArithmeticException(sourcePc: Int64): Unit {
        ReportConstEvalException(sourcePc, "ArithmeticException")
    }

    private func TryDispatchBuiltinException(opCode: OpCode, sourcePc: Int64, classNames: Array<String>): Bool {
        let handler: Option<Int64> = if (OpHasExceptionHandler(opCode)) {
            let encoded = bchir.GetLinkedByteCode().Get(sourcePc + GetOpCodeArgSize(opCode))
            if (encoded > 0) { Some(encoded) } else { UnwindToHandler() }
        } else {
            UnwindToHandler()
        }
        if (let Some(target) <- handler) {
            var classId: Int64 = 0
            for (name in classNames) {
                if (let Some(found) <- bchir.FindClassIdByMangledName(name)) {
                    classId = found
                    break
                }
            }
            let exc = AllocateValue(InterpreterValue.MakeObject(classId, ArrayList<InterpreterValue>()))
            currentException = Some(exc)
            pendingExceptionTarget = Some(target)
            return true
        }
        return false
    }

    // Mirrors C++ BCHIRInterpreter.cpp:754-757.
    private func RaiseOverflowException(sourcePc: Int64): Unit {
        ReportConstEvalException(sourcePc, "OverflowException")
    }

    // Mirrors C++ BCHIRInterpreter.cpp:759-762.
    private func RaiseIndexOutOfBoundsException(sourcePc: Int64): Unit {
        ReportConstEvalException(sourcePc, "IndexOutOfBoundsException")
    }

    // Mirrors C++ BCHIRInterpreter.h:294-311.
    private func FailWith(opIndex: Int64, excErrorMsg: String, kind: BasicDiagKindRefactor, arg: String): Unit {
        let sourceManager = diag.GetSourceManager()
        let position = bchir.GetLinkedByteCode().GetCodePositionAnnotation(opIndex) ??
            BCHIRCodePosition(0, 0, 0)
        let fileName = bchir.GetFileName(position.fileID)
        let fileID = sourceManager.TryGetFileID(fileName) ?? sourceManager.AddSource(fileName, "")
        let diagnosticPosition = BasicPosition(fileID, position.line, position.column)
        if (diagnosticPosition.IsZero()) {
            diag.DiagnoseRefactor(kind, arguments: [arg]).Emit()
        } else {
            diag.DiagnoseRefactor(kind, diagnosticPosition, arguments: [arg]).Emit()
        }
        RaiseError(opIndex, excErrorMsg)
    }

    // Mirrors C++ BCHIRInterpreter.cpp:774-788.
    private func ReportConstEvalException(opIndex: Int64, exceptionName: String, limit!: Bool = false): Unit {
        interpreterError = true
        var errorPosition = BasicDefaultPosition
        let applyPosition = bchir.GetLinkedByteCode().GetCodePositionAnnotation(opIndex) ??
            BCHIRCodePosition(0, 0, 0)
        let fileName = bchir.GetFileName(applyPosition.fileID)
        let sourceManager = diag.GetSourceManager()
        if (let Some(fileID) <- sourceManager.TryGetFileID(fileName)) {
            if (!sourceManager.GetSource(fileID).buffer.isEmpty()) {
                errorPosition = BasicPosition(fileID, applyPosition.line, applyPosition.column)
            }
        }
        let error = diag.DiagnoseRefactor(BasicDiagKindRefactor.const_eval_exception, errorPosition)
        // Optimized tail calls can become jumps without a source position.
        // The diagnostic printer omits notes on locationless errors.
        if (limit && (errorPosition == BasicDefaultPosition || errorPosition.IsZero())) {
            error.diagnostic.errorMessage += ": " + exceptionName
        }
        error.AddNote(exceptionName)
        error.Emit()
    }

    private func DispatchOrRaiseOverflow(opCode: OpCode, opIndex: Int64): Unit {
        if (!TryDispatchBuiltinException(opCode, opIndex,
            ["_CNat17OverflowExceptionE", "CNat17OverflowExceptionE", "@_CNat17OverflowExceptionE"])) {
            RaiseOverflowException(opIndex)
        }
    }

    // Mirrors C++ BCHIRInterpreter.cpp:817-828.
    private func CastOrRaiseExceptionForInt(opCode: OpCode, value: InterpreterValue, sourceKind: TypeKind,
        targetKind: TypeKind, strategy: OverflowStrategy, opIndex: Int64): Option<InterpreterValue> {
        let raw = ValueAsInt(value) ?? return None
        if (targetKind == TypeKind.TYPE_RUNE) {
            let codePoint: UInt64 = if (IsUnsignedIntegerTypeKind(sourceKind)) {
                BCHIRUInt64FromCell(raw)
            } else if (raw < 0) {
                UInt64.Max
            } else {
                UInt64(raw)
            }
            let invalid = codePoint > 0x10FFFFu64 || (codePoint >= 0xD800u64 && codePoint <= 0xDFFFu64)
            if (invalid) {
                DispatchOrRaiseOverflow(opCode, opIndex)
                return None
            }
            return InterpreterValue.MakeRune(Rune(UInt32(codePoint)))
        }
        let sizedKind = SizedIntegerKind(targetKind, is32BitPointer)
        let result = if (IsUnsignedIntegerTypeKind(sourceKind)) {
            let unsignedRaw = if (raw >= 0) { UInt64(raw) } else { UInt64.Max - UInt64(-(raw + 1)) }
            OverflowChecker.IsTypecastOverflowForInt(unsignedRaw, sizedKind, strategy)
        } else {
            OverflowChecker.IsTypecastOverflowForInt(raw, sizedKind, strategy)
        }
        if (result.isOverflow && strategy == OverflowStrategy.THROWING) {
            DispatchOrRaiseOverflow(opCode, opIndex)
            return None
        }
        return IntegerValueForTypeKind(targetKind, result.value, is32BitPointer)
    }

    // Mirrors C++ BCHIRInterpreter.cpp:841-855.
    private func CastOrRaiseExceptionForFloat(opCode: OpCode, value: InterpreterValue, targetKind: TypeKind,
        strategy: OverflowStrategy, opIndex: Int64): Option<InterpreterValue> {
        // Integer bounds apply after truncation toward zero, as in the native and Wasm backends.
        let raw = trunc(value.GetFloat())
        let sizedKind = SizedIntegerKind(targetKind, is32BitPointer)
        if (IsTypecastOverflowForFloat(raw, sizedKind)) {
            if (strategy == OverflowStrategy.SATURATING) {
                let saturated: Int64 = if (raw.isNaN()) {
                    0
                } else if (raw < 0.0) {
                    FloatCastMinInt(sizedKind)
                } else {
                    FloatCastMaxInt(sizedKind)
                }
                return IntegerValueForTypeKind(targetKind, saturated, is32BitPointer)
            }
            if (strategy == OverflowStrategy.WRAPPING) {
                let wrapped = FloatCastWrappingInt(raw, sizedKind)
                return IntegerValueForTypeKind(targetKind, wrapped, is32BitPointer)
            }
            DispatchOrRaiseOverflow(opCode, opIndex)
            return None
        }
        let converted = if (IsUnsignedIntegerTypeKind(targetKind)) {
            let unsignedValue = UInt64(raw)
            if (unsignedValue <= UInt64(Int64.Max)) {
                Int64(unsignedValue)
            } else {
                -1 - Int64(UInt64.Max - unsignedValue)
            }
        } else {
            Int64(raw)
        }
        return IntegerValueForTypeKind(targetKind, converted, is32BitPointer)
    }

    // Mirrors C++ BCHIRInterpreter.cpp:857-903.
    private func InterpretTypeCastForInt(opCode: OpCode, value: InterpreterValue, sourceKind: TypeKind,
        targetKind: TypeKind, strategy: OverflowStrategy, opIndex: Int64): Option<InterpreterValue> {
        if (IsIntegerTypeKind(targetKind) || targetKind == TypeKind.TYPE_RUNE) {
            return CastOrRaiseExceptionForInt(opCode, value, sourceKind, targetKind, strategy, opIndex)
        }
        if (IsFloatTypeKind(targetKind)) {
            return CastValueToTypeKind(value, sourceKind, targetKind, strategy, is32BitPointer)
        }
        FailWith(opIndex, "interpreter cannot perform integer typecast",
            BasicDiagKindRefactor.interp_cannot_interp_node, "InterpretTypeCastForInt")
        return None
    }

    // Mirrors C++ BCHIRInterpreter.cpp:905-950.
    private func InterpretTypeCastForFloat(opCode: OpCode, value: InterpreterValue, sourceKind: TypeKind,
        targetKind: TypeKind, strategy: OverflowStrategy, opIndex: Int64): Option<InterpreterValue> {
        if (IsIntegerTypeKind(targetKind)) {
            return CastOrRaiseExceptionForFloat(opCode, value, targetKind, strategy, opIndex)
        }
        if (IsFloatTypeKind(targetKind)) {
            return CastValueToTypeKind(value, sourceKind, targetKind, strategy, is32BitPointer)
        }
        FailWith(opIndex, "interpreter cannot perform float typecast",
            BasicDiagKindRefactor.interp_cannot_interp_node, "InterpretTypeCastForFloat")
        return None
    }

    // Mirrors C++ BCHIRInterpreter.cpp:952-1019.
    private func InterpretTypeCast(opCode: OpCode, value: InterpreterValue, sourceKind: TypeKind,
        targetKind: TypeKind, strategy: OverflowStrategy, opIndex: Int64): Option<InterpreterValue> {
        if (sourceKind == TypeKind.TYPE_RUNE) {
            CJC_ASSERT(targetKind == TypeKind.TYPE_UINT32 || targetKind == TypeKind.TYPE_UINT64)
            return CastValueToTypeKind(value, sourceKind, targetKind, strategy, is32BitPointer)
        }
        if (IsIntegerTypeKind(sourceKind) || sourceKind == TypeKind.TYPE_BOOLEAN) {
            return InterpretTypeCastForInt(opCode, value, sourceKind, targetKind, strategy, opIndex)
        }
        if (IsFloatTypeKind(sourceKind)) {
            return InterpretTypeCastForFloat(opCode, value, sourceKind, targetKind, strategy, opIndex)
        }
        CJC_ABORT()
        return None
    }

    private func CurrentFrameName(code: BCHIRDefinition, pc: Int64): String {
        var scan = pc
        while (scan >= 0) {
            if (OpCodeFromIndex(code.Get(scan)) == OpCode.FRAME) {
                let name = code.GetMangledNameAnnotation(scan)
                return if (name.isEmpty()) { "<frame>" } else { name }
            }
            scan--
        }
        return "<top>"
    }

    private func DereferencePointer(pointer: InterpreterValue): Option<InterpreterValue> {
        if (pointer.kind != InterpreterValueKind.IPOINTER) {
            return None
        }
        if (let Some(root) <- PointerRootValue(pointer)) {
            return ReadValuePath(root, pointer.GetPointerPathRef())
        }
        return None
    }

    private func StoreThroughPointer(pointer: InterpreterValue, value: InterpreterValue): Bool {
        if (pointer.kind != InterpreterValueKind.IPOINTER) {
            return false
        }
        if (pointer.GetPointerPathRef().isEmpty()) {
            return StorePointerRootValue(pointer, value)
        }
        if (let Some(root) <- PointerRootValue(pointer)) {
            return WriteValuePath(root, pointer.GetPointerPathRef(), value)
        }
        return false
    }

    private func PointerRootValue(pointer: InterpreterValue): Option<InterpreterValue> {
        return match (pointer.GetPointerRootKind()) {
            case InterpreterPointerRootKind.PARENA => arena.Get(pointer.GetPointerIndex())
            case InterpreterPointerRootKind.PGLOBAL =>
                if (env.IsGlobalIndexValid(pointer.GetPointerIndex())) {
                    env.GetGlobal(pointer.GetPointerIndex())
                } else {
                    None
                }
            case InterpreterPointerRootKind.PINVALID => None
        }
    }

    private func StorePointerRootValue(pointer: InterpreterValue, value: InterpreterValue): Bool {
        return match (pointer.GetPointerRootKind()) {
            case InterpreterPointerRootKind.PARENA => arena.Set(pointer.GetPointerIndex(), value)
            case InterpreterPointerRootKind.PGLOBAL =>
                env.IsGlobalIndexValid(pointer.GetPointerIndex()) && env.SetGlobal(pointer.GetPointerIndex(), value)
            case InterpreterPointerRootKind.PINVALID => false
        }
    }

    private func ReadValuePath(root: InterpreterValue, path: ArrayList<Int64>): Option<InterpreterValue> {
        var current = root
        var pathIdx: Int64 = 0
        while (pathIdx < path.size) {
            let index = PathElementIndex(current, path[pathIdx])
            let elements = current.GetElementsRef()
            if (index < 0 || index >= elements.size) {
                return None
            }
            current = elements[index]
            pathIdx++
        }
        return current.Clone()
    }

    private func WriteValuePath(root: InterpreterValue, path: ArrayList<Int64>, value: InterpreterValue): Bool {
        if (path.isEmpty()) {
            return false
        }
        var current = root
        var pathIdx: Int64 = 0
        while (pathIdx + 1 < path.size) {
            let index = PathElementIndex(current, path[pathIdx])
            let elements = current.GetElementsRef()
            if (index < 0 || index >= elements.size) {
                return false
            }
            current = elements[index]
            pathIdx++
        }
        let finalIndex = PathElementIndex(current, path[path.size - 1])
        let finalElements = current.GetElementsRef()
        if (finalIndex < 0 || finalIndex >= finalElements.size) {
            return false
        }
        finalElements[finalIndex] = value.Clone()
        return true
    }

    private func PathElementIndex(container: InterpreterValue, rawIndex: Int64): Int64 {
        if (container.kind == InterpreterValueKind.IARRAY) {
            if (rawIndex < 0 || rawIndex >= container.GetElementsRef().size - 1) { return -1 }
            return rawIndex + 1
        }
        return rawIndex
    }

    private func PointerWithCodePath(pointer: InterpreterValue, firstPathCell: Int64, pathSize: Int64): InterpreterValue {
        let path = pointer.GetPointerPath()
        let code = bchir.GetLinkedByteCode()
        var pathIdx: Int64 = 0
        while (pathIdx < pathSize) {
            path.add(code.Get(firstPathCell + pathIdx))
            pathIdx++
        }
        return InterpreterValue.MakePointerWithPath(pointer.GetPointerRootKind(), pointer.GetPointerIndex(), path)
    }

    private func FieldValue(value: InterpreterValue, field: Int64): Option<InterpreterValue> {
        if (value.kind == InterpreterValueKind.ITUPLE) {
            let elements = value.GetElementsRef()
            if (field >= 0 && field < elements.size) {
                return elements[field].Clone()
            }
            return None
        }
        if (value.kind == InterpreterValueKind.IOBJECT) {
            let elements = value.GetElementsRef()
            if (field <= 0) { return None }
            let realField = field - 1
            if (realField >= 0 && realField < elements.size) {
                return elements[realField].Clone()
            }
            return None
        }
        return None
    }

    private func TuplePathValue(value: InterpreterValue, firstPathCell: Int64, pathSize: Int64): Option<InterpreterValue> {
        if (pathSize <= 0) {
            return None
        }
        var current = value
        let code = bchir.GetLinkedByteCode()
        var pathIdx: Int64 = 0
        while (pathIdx < pathSize) {
            if (current.kind != InterpreterValueKind.ITUPLE) {
                return None
            }
            let index = code.Get(firstPathCell + pathIdx)
            let elements = current.GetElementsRef()
            if (index < 0 || index >= elements.size) {
                return None
            }
            current = elements[index]
            pathIdx++
        }
        return current.Clone()
    }

    private func UnboxValue(pointer: InterpreterValue): Option<InterpreterValue> {
        if (let Some(boxed) <- DereferencePointer(pointer)) {
            if (boxed.kind == InterpreterValueKind.IOBJECT && boxed.GetElementsRef().size > 0) {
                return boxed.GetElementsRef()[0].Clone()
            }
        }
        return None
    }

    private func RawArrayLiteralInit(size: Int64): Bool {
        if (size < 0 || size >= interpStack.Available()) { return false }
        let values = interpStack.ArgsPop(size)
        let pointer = interpStack.ArgsPopIVal()
        if (let Some(arrayValue) <- DereferencePointer(pointer)) {
            if (arrayValue.kind != InterpreterValueKind.IARRAY) {
                return false
            }
        } else {
            return false
        }
        var idx: Int64 = 0
        while (idx < size) {
            let path = pointer.GetPointerPath()
            path.add(idx)
            if (!StoreThroughPointer(InterpreterValue.MakePointerWithPath(pointer.GetPointerRootKind(),
                pointer.GetPointerIndex(), path), values[idx])) {
                return false
            }
            idx++
        }
        interpStack.ArgsPush(InterpreterValue.MakeUnit())
        return true
    }

    private func RawArrayInitByValue(): Bool {
        let initValue = interpStack.ArgsPopIVal()
        let sizeValue = interpStack.ArgsPopIVal()
        let pointer = interpStack.ArgsPopIVal()
        if (!sizeValue.IsIntLike()) {
            return false
        }
        let size = sizeValue.GetInt()
        if (size < 0) {
            return false
        }
        if (let Some(arrayValue) <- DereferencePointer(pointer)) {
            if (arrayValue.kind != InterpreterValueKind.IARRAY || arrayValue.GetElementsRef().size <= size) {
                return false
            }
        } else {
            return false
        }
        var idx: Int64 = 0
        while (idx < size) {
            let path = pointer.GetPointerPath()
            path.add(idx)
            if (!StoreThroughPointer(InterpreterValue.MakePointerWithPath(pointer.GetPointerRootKind(),
                pointer.GetPointerIndex(), path), initValue)) {
                return false
            }
            idx++
        }
        interpStack.ArgsPush(InterpreterValue.MakeUnit())
        return true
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

    private func InterpretVArrayGet(varrayGetPc: Int64): Option<InterpreterValue> {
        let code = bchir.GetLinkedByteCode()
        let pathSize = code.Get(varrayGetPc + 1)
        if (pathSize <= 0 || pathSize >= interpStack.Available()) {
            return None
        }
        let path = interpStack.ArgsPop(pathSize)
        let arrayValue = interpStack.ArgsPopIVal()
        if (arrayValue.kind != InterpreterValueKind.IARRAY) {
            return None
        }
        var current = arrayValue
        var pathIdx: Int64 = 0
        while (pathIdx < pathSize) {
            if (current.kind != InterpreterValueKind.IARRAY || !path[pathIdx].IsIntLike()) {
                return None
            }
            let index = path[pathIdx].GetInt()
            let elements = current.GetElementsRef()
            if (index < 0 || index >= elements.size) {
                RaiseIndexOutOfBoundsException(varrayGetPc)
                return None
            }
            current = elements[index]
            pathIdx++
        }
        return current.Clone()
    }

    private func InterpretArrayGetUnchecked(): Option<InterpreterValue> {
        let indexValue = interpStack.ArgsPopIVal()
        let arrayPointer = interpStack.ArgsPopIVal()
        if (!indexValue.IsIntLike()) {
            return None
        }
        if (let Some(arrayValue) <- DereferencePointer(arrayPointer)) {
            if (arrayValue.kind != InterpreterValueKind.IARRAY) {
                return None
            }
            let index = PathElementIndex(arrayValue, indexValue.GetInt())
            let elements = arrayValue.GetElementsRef()
            if (index < 0 || index >= elements.size) {
                return None
            }
            return elements[index].Clone()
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

    private func EvaluateUnary(opCode: OpCode, opIndex: Int64, typeKind: TypeKind,
        strategy: OverflowStrategy): Bool {
        let operand = interpStack.ArgsPopIVal()
        if (operand.IsIntLike()) {
            let value = operand.GetInt()
            let effStrategy = if (opCode == OpCode.UN_NEG_EXC) {
                OverflowStrategy.THROWING
            } else {
                strategy
            }
            let sizedKind = SizedIntegerKind(typeKind, is32BitPointer)
            let isUnsigned = IsUnsignedIntegerTypeKind(sizedKind)
            match (opCode) {
                case OpCode.UN_NEG | OpCode.UN_NEG_EXC =>
                    if (isUnsigned) {
                        let checked = OverflowChecker.IsUIntOverflow(sizedKind, ExprKind.NEG,
                            0u64, BCHIRUInt64FromCell(value), effStrategy)
                        return PushIfNotOverflow(opCode, checked.isOverflow, BCHIRCellFromUInt64(checked.value),
                            effStrategy, operand.kind, true, opIndex)
                    }
                    let checked = OverflowChecker.IsIntOverflow(sizedKind, ExprKind.NEG,
                        0, value, effStrategy)
                    return PushIfNotOverflow(opCode, checked.isOverflow, checked.value, effStrategy,
                        operand.kind, false, opIndex)
                case OpCode.UN_BITNOT =>
                    interpStack.ArgsPush(InterpreterValue.MakeInt(operand.kind, !value,
                        is32BitPointer: is32BitPointer))
                    return true
                case OpCode.UN_INC =>
                    if (isUnsigned) {
                        let checked = OverflowChecker.IsUIntOverflow(sizedKind, ExprKind.ADD,
                            BCHIRUInt64FromCell(value), 1u64, effStrategy)
                        return PushIfNotOverflow(opCode, checked.isOverflow, BCHIRCellFromUInt64(checked.value),
                            effStrategy, operand.kind, true, opIndex)
                    }
                    let checked = OverflowChecker.IsIntOverflow(sizedKind, ExprKind.ADD,
                        value, 1, effStrategy)
                    return PushIfNotOverflow(opCode, checked.isOverflow, checked.value, effStrategy,
                        operand.kind, false, opIndex)
                case OpCode.UN_DEC =>
                    if (isUnsigned) {
                        let checked = OverflowChecker.IsUIntOverflow(sizedKind, ExprKind.SUB,
                            BCHIRUInt64FromCell(value), 1u64, effStrategy)
                        return PushIfNotOverflow(opCode, checked.isOverflow, BCHIRCellFromUInt64(checked.value),
                            effStrategy, operand.kind, true, opIndex)
                    }
                    let checked = OverflowChecker.IsIntOverflow(sizedKind, ExprKind.SUB,
                        value, 1, effStrategy)
                    return PushIfNotOverflow(opCode, checked.isOverflow, checked.value, effStrategy,
                        operand.kind, false, opIndex)
                case _ => ()
            }
        }
        if (operand.IsFloatLike() && (opCode == OpCode.UN_NEG || opCode == OpCode.UN_NEG_EXC)) {
            interpStack.ArgsPush(InterpreterValue.MakeFloat(operand.kind, -operand.GetFloat()))
            return true
        }
        if (operand.kind == InterpreterValueKind.IBOOL && opCode == OpCode.UN_NOT) {
            interpStack.ArgsPush(InterpreterValue.MakeBool(!operand.GetBool()))
            return true
        }
        return false
    }

    private func BinOp(opCode: OpCode, opIndex: Int64, typeKind: TypeKind,
        strategy: OverflowStrategy): Bool {
        let right = interpStack.ArgsPopIVal()
        let left = interpStack.ArgsPopIVal()
        if (left.IsIntLike() && right.IsIntLike()) {
            return BinRegOpInt(opCode, left, right, opIndex, typeKind, strategy)
        }
        if (left.IsFloatLike() && right.IsFloatLike()) {
            return EvaluateFloatBinary(opCode, left, right)
        }
        if (left.kind == InterpreterValueKind.IBOOL && right.kind == InterpreterValueKind.IBOOL) {
            return EvaluateBoolBinary(opCode, left.GetBool(), right.GetBool())
        }
        if (left.kind == InterpreterValueKind.IRUNE && right.kind == InterpreterValueKind.IRUNE) {
            return EvaluateRuneBinary(opCode, left.GetInt(), right.GetInt())
        }
        if (opCode == OpCode.BIN_EQUAL || opCode == OpCode.BIN_NOTEQ) {
            let equal = IValUtils.Equals(left, right)
            interpStack.ArgsPush(InterpreterValue.MakeBool(if (opCode == OpCode.BIN_EQUAL) { equal } else { !equal }))
            return true
        }
        return false
    }

    private func BinRegOpInt(
        opCode: OpCode, left: InterpreterValue, right: InterpreterValue, opIndex: Int64,
        typeKind: TypeKind, strategy: OverflowStrategy
    ): Bool {
        let lhs = left.GetInt()
        let rhs = right.GetInt()
        if (opCode == OpCode.BIN_LSHIFT || opCode == OpCode.BIN_LSHIFT_EXC ||
            opCode == OpCode.BIN_RSHIFT || opCode == OpCode.BIN_RSHIFT_EXC) {
            return BinShiftOpIntCase(opCode, left, right, opIndex)
        }
        if ((opCode == OpCode.BIN_DIV || opCode == OpCode.BIN_DIV_EXC ||
            opCode == OpCode.BIN_MOD || opCode == OpCode.BIN_MOD_EXC) && rhs == 0) {
            if (!TryDispatchBuiltinException(opCode, opIndex,
                ["_CNat19ArithmeticExceptionE", "CNat19ArithmeticExceptionE", "@_CNat19ArithmeticExceptionE"])) {
                RaiseArithmeticException(opIndex)
            }
            return false
        }
        if (opCode == OpCode.BIN_ADD || opCode == OpCode.BIN_ADD_EXC ||
            opCode == OpCode.BIN_SUB || opCode == OpCode.BIN_SUB_EXC ||
            opCode == OpCode.BIN_MUL || opCode == OpCode.BIN_MUL_EXC ||
            opCode == OpCode.BIN_DIV || opCode == OpCode.BIN_DIV_EXC ||
            opCode == OpCode.BIN_MOD || opCode == OpCode.BIN_MOD_EXC) {
            let exprKind = if (opCode == OpCode.BIN_ADD || opCode == OpCode.BIN_ADD_EXC) {
                ExprKind.ADD
            } else if (opCode == OpCode.BIN_SUB || opCode == OpCode.BIN_SUB_EXC) {
                ExprKind.SUB
            } else if (opCode == OpCode.BIN_MUL || opCode == OpCode.BIN_MUL_EXC) {
                ExprKind.MUL
            } else if (opCode == OpCode.BIN_DIV || opCode == OpCode.BIN_DIV_EXC) {
                ExprKind.DIV
            } else {
                ExprKind.MOD
            }
            let sizedKind = SizedIntegerKind(typeKind, is32BitPointer)
            if (IsUnsignedIntegerTypeKind(sizedKind)) {
                let checked = OverflowChecker.IsUIntOverflow(sizedKind, exprKind,
                    BCHIRUInt64FromCell(lhs), BCHIRUInt64FromCell(rhs), strategy)
                return PushIfNotOverflow(opCode, checked.isOverflow, BCHIRCellFromUInt64(checked.value), strategy,
                    left.kind, true, opIndex)
            }
            let checked = OverflowChecker.IsIntOverflow(sizedKind, exprKind, lhs, rhs, strategy)
            return PushIfNotOverflow(opCode, checked.isOverflow, checked.value, strategy, left.kind, false, opIndex)
        }
        if (opCode == OpCode.BIN_EXP || opCode == OpCode.BIN_EXP_EXC) {
            let checked = OverflowChecker.IsExpOverflow(lhs, BCHIRUInt64FromCell(rhs), strategy)
            return PushIfNotOverflow(opCode, checked.isOverflow, checked.value, strategy, left.kind, false, opIndex)
        }
        let unsigned = IsUnsignedIntegerTypeKind(typeKind)
        let result = match (opCode) {
            case OpCode.BIN_BITAND => InterpreterValue.MakeInt(left.kind, lhs & rhs, is32BitPointer: is32BitPointer)
            case OpCode.BIN_BITOR => InterpreterValue.MakeInt(left.kind, lhs | rhs, is32BitPointer: is32BitPointer)
            case OpCode.BIN_BITXOR => InterpreterValue.MakeInt(left.kind, lhs ^ rhs, is32BitPointer: is32BitPointer)
            case OpCode.BIN_LT => InterpreterValue.MakeBool(
                if (unsigned) { BCHIRUInt64FromCell(lhs) < BCHIRUInt64FromCell(rhs) } else { lhs < rhs })
            case OpCode.BIN_GT => InterpreterValue.MakeBool(
                if (unsigned) { BCHIRUInt64FromCell(lhs) > BCHIRUInt64FromCell(rhs) } else { lhs > rhs })
            case OpCode.BIN_LE => InterpreterValue.MakeBool(
                if (unsigned) { BCHIRUInt64FromCell(lhs) <= BCHIRUInt64FromCell(rhs) } else { lhs <= rhs })
            case OpCode.BIN_GE => InterpreterValue.MakeBool(
                if (unsigned) { BCHIRUInt64FromCell(lhs) >= BCHIRUInt64FromCell(rhs) } else { lhs >= rhs })
            case OpCode.BIN_EQUAL => InterpreterValue.MakeBool(lhs == rhs)
            case OpCode.BIN_NOTEQ => InterpreterValue.MakeBool(lhs != rhs)
            case _ => InterpreterValue.MakeInvalid()
        }
        if (result.IsInvalid()) {
            return false
        }
        interpStack.ArgsPush(result)
        return true
    }

    // C++: BCHIRInterpreter.cpp:1094-1117 BCHIRInterpreter::PushIfNotOverflow.
    private func PushIfNotOverflow(opCode: OpCode, overflow: Bool, result: Int64, strategy: OverflowStrategy,
        kind: InterpreterValueKind, isUnsigned: Bool, opIndex: Int64): Bool {
        if (overflow && strategy == OverflowStrategy.THROWING) {
            DispatchOrRaiseOverflow(opCode, opIndex)
            return false
        }
        let value = if (isUnsigned) {
            InterpreterValue.MakeUInt(kind, result, is32BitPointer: is32BitPointer)
        } else {
            InterpreterValue.MakeInt(kind, result, is32BitPointer: is32BitPointer)
        }
        if (strategy == OverflowStrategy.CHECKED) {
            let fields = ArrayList<InterpreterValue>()
            fields.add(InterpreterValue.MakeBool(overflow))
            if (!overflow) {
                fields.add(value)
            }
            interpStack.ArgsPush(InterpreterValue.MakeTuple(fields))
        } else {
            interpStack.ArgsPush(value)
        }
        return true
    }

    // Mirrors C++ BCHIRInterpreter.cpp:1244-1273.
    private func BinShiftOpIntCase(
        opCode: OpCode, left: InterpreterValue, right: InterpreterValue, opIndex: Int64
    ): Bool {
        let shiftValue = right.GetInt()
        if (shiftValue < 0 && !IsUnsignedIntegerValueKind(right.kind)) {
            if (!TryDispatchBuiltinException(opCode, opIndex,
                ["_CNat19ArithmeticExceptionE", "CNat19ArithmeticExceptionE", "@_CNat19ArithmeticExceptionE"])) {
                RaiseArithmeticExceptionMsg(opIndex, "Overshift: Value of right operand is less than 0!")
            }
            return false
        }
        if (shiftValue < 0 || shiftValue >= IValUtils.SizeOf(left.kind, is32BitPointer: is32BitPointer)) {
            if (!TryDispatchBuiltinException(opCode, opIndex,
                ["_CNat19ArithmeticExceptionE", "CNat19ArithmeticExceptionE", "@_CNat19ArithmeticExceptionE"])) {
                RaiseArithmeticExceptionMsg(opIndex,
                    "Overshift: Value of right operand is greater than or equal to the width of left operand!")
            }
            return false
        }
        let result = if (opCode == OpCode.BIN_LSHIFT || opCode == OpCode.BIN_LSHIFT_EXC) {
            left.GetInt() << shiftValue
        } else if (IsUnsignedIntegerValueKind(left.kind)) {
            BCHIRCellFromUInt64(BCHIRUInt64FromCell(left.GetInt()) >> shiftValue)
        } else {
            left.GetInt() >> shiftValue
        }
        interpStack.ArgsPush(InterpreterValue.MakeInt(left.kind, result, is32BitPointer: is32BitPointer))
        return true
    }

    private func EvaluateFloatBinary(opCode: OpCode, left: InterpreterValue, right: InterpreterValue): Bool {
        let lhs = left.GetFloat()
        let rhs = right.GetFloat()
        let result = match (opCode) {
            case OpCode.BIN_ADD => InterpreterValue.MakeFloat(left.kind, lhs + rhs)
            case OpCode.BIN_SUB => InterpreterValue.MakeFloat(left.kind, lhs - rhs)
            case OpCode.BIN_MUL => InterpreterValue.MakeFloat(left.kind, lhs * rhs)
            case OpCode.BIN_DIV => InterpreterValue.MakeFloat(left.kind, lhs / rhs)
            case OpCode.BIN_LT => InterpreterValue.MakeBool(lhs < rhs)
            case OpCode.BIN_GT => InterpreterValue.MakeBool(lhs > rhs)
            case OpCode.BIN_LE => InterpreterValue.MakeBool(lhs <= rhs)
            case OpCode.BIN_GE => InterpreterValue.MakeBool(lhs >= rhs)
            case OpCode.BIN_EQUAL => InterpreterValue.MakeBool(lhs == rhs)
            case OpCode.BIN_NOTEQ => InterpreterValue.MakeBool(lhs != rhs)
            case _ => InterpreterValue.MakeInvalid()
        }
        if (result.IsInvalid()) {
            return false
        }
        interpStack.ArgsPush(result)
        return true
    }

    private func EvaluateBoolBinary(opCode: OpCode, left: Bool, right: Bool): Bool {
        let result = match (opCode) {
            case OpCode.BIN_EQUAL => InterpreterValue.MakeBool(left == right)
            case OpCode.BIN_NOTEQ => InterpreterValue.MakeBool(left != right)
            case OpCode.BIN_BITAND => InterpreterValue.MakeBool(left && right)
            case OpCode.BIN_BITOR => InterpreterValue.MakeBool(left || right)
            case _ => InterpreterValue.MakeInvalid()
        }
        if (result.IsInvalid()) {
            return false
        }
        interpStack.ArgsPush(result)
        return true
    }

    private func EvaluateRuneBinary(opCode: OpCode, left: Int64, right: Int64): Bool {
        let result = match (opCode) {
            case OpCode.BIN_LT => InterpreterValue.MakeBool(left < right)
            case OpCode.BIN_GT => InterpreterValue.MakeBool(left > right)
            case OpCode.BIN_LE => InterpreterValue.MakeBool(left <= right)
            case OpCode.BIN_GE => InterpreterValue.MakeBool(left >= right)
            case OpCode.BIN_EQUAL => InterpreterValue.MakeBool(left == right)
            case OpCode.BIN_NOTEQ => InterpreterValue.MakeBool(left != right)
            case _ => InterpreterValue.MakeInvalid()
        }
        if (result.IsInvalid()) {
            return false
        }
        interpStack.ArgsPush(result)
        return true
    }
}

private func IntOpKind(opCode: OpCode): InterpreterValueKind {
    return match (opCode) {
        case OpCode.INT8 => InterpreterValueKind.IINT8
        case OpCode.INT16 => InterpreterValueKind.IINT16
        case OpCode.INT32 => InterpreterValueKind.IINT32
        case OpCode.INTNAT => InterpreterValueKind.IINTNAT
        case _ => InterpreterValueKind.IINT64
    }
}

private func UIntOpKind(opCode: OpCode): InterpreterValueKind {
    return match (opCode) {
        case OpCode.UINT8 => InterpreterValueKind.IUINT8
        case OpCode.UINT16 => InterpreterValueKind.IUINT16
        case OpCode.UINT32 => InterpreterValueKind.IUINT32
        case OpCode.UINTNAT => InterpreterValueKind.IUINTNAT
        case _ => InterpreterValueKind.IUINT64
    }
}

private func FloatOpKind(opCode: OpCode): InterpreterValueKind {
    return match (opCode) {
        case OpCode.FLOAT16 => InterpreterValueKind.IFLOAT16
        case OpCode.FLOAT32 => InterpreterValueKind.IFLOAT32
        case _ => InterpreterValueKind.IFLOAT64
    }
}

private func IsSmallIntOp(opCode: OpCode): Bool {
    return opCode == OpCode.INT8 || opCode == OpCode.INT16 || opCode == OpCode.INT32
}

private func IsSmallUIntOp(opCode: OpCode): Bool {
    return opCode == OpCode.UINT8 || opCode == OpCode.UINT16 || opCode == OpCode.UINT32
}

private func IsUnaryOp(opCode: OpCode): Bool {
    return opCode == OpCode.UN_NEG || opCode == OpCode.UN_NEG_EXC || opCode == OpCode.UN_NOT || opCode == OpCode.UN_BITNOT ||
        opCode == OpCode.UN_INC || opCode == OpCode.UN_DEC
}

private func IsBinaryOp(opCode: OpCode): Bool {
    return opCode == OpCode.BIN_ADD || opCode == OpCode.BIN_SUB || opCode == OpCode.BIN_MUL ||
        opCode == OpCode.BIN_DIV || opCode == OpCode.BIN_MOD || opCode == OpCode.BIN_EXP ||
        opCode == OpCode.BIN_ADD_EXC || opCode == OpCode.BIN_SUB_EXC || opCode == OpCode.BIN_MUL_EXC ||
        opCode == OpCode.BIN_DIV_EXC || opCode == OpCode.BIN_MOD_EXC || opCode == OpCode.BIN_EXP_EXC ||
        opCode == OpCode.BIN_LT || opCode == OpCode.BIN_GT || opCode == OpCode.BIN_LE ||
        opCode == OpCode.BIN_GE || opCode == OpCode.BIN_NOTEQ || opCode == OpCode.BIN_EQUAL ||
        opCode == OpCode.BIN_BITAND || opCode == OpCode.BIN_BITOR || opCode == OpCode.BIN_BITXOR ||
        opCode == OpCode.BIN_LSHIFT || opCode == OpCode.BIN_RSHIFT ||
        opCode == OpCode.BIN_LSHIFT_EXC || opCode == OpCode.BIN_RSHIFT_EXC
}

private func BinaryTypeKind(op: OpCode, cell: Int64): Option<TypeKind> {
    if (op == OpCode.BIN_EQUAL || op == OpCode.BIN_NOTEQ) {
        if (cell == TypeKindIndex(TypeKind.TYPE_STRUCT)) { return TypeKind.TYPE_STRUCT }
        if (cell == TypeKindIndex(TypeKind.TYPE_TUPLE)) { return TypeKind.TYPE_TUPLE }
    }
    return TypeKindFromCell(cell)
}

private func TypeKindFromCell(cell: Int64): Option<TypeKind> {
    return match (cell) {
        case 1 => TypeKind.TYPE_INT8
        case 2 => TypeKind.TYPE_INT16
        case 3 => TypeKind.TYPE_INT32
        case 4 => TypeKind.TYPE_INT64
        case 5 => TypeKind.TYPE_INT_NATIVE
        case 6 => TypeKind.TYPE_UINT8
        case 7 => TypeKind.TYPE_UINT16
        case 8 => TypeKind.TYPE_UINT32
        case 9 => TypeKind.TYPE_UINT64
        case 10 => TypeKind.TYPE_UINT_NATIVE
        case 11 => TypeKind.TYPE_FLOAT16
        case 12 => TypeKind.TYPE_FLOAT32
        case 13 => TypeKind.TYPE_FLOAT64
        case 14 => TypeKind.TYPE_RUNE
        case 15 => TypeKind.TYPE_BOOLEAN
        case 16 => TypeKind.TYPE_UNIT
        case _ => None
    }
}

private func OverflowStrategyFromCell(cell: Int64): Option<OverflowStrategy> {
    return match (cell) {
        case 0 => OverflowStrategy.NA
        case 1 => OverflowStrategy.CHECKED
        case 2 => OverflowStrategy.WRAPPING
        case 3 => OverflowStrategy.THROWING
        case 4 => OverflowStrategy.SATURATING
        case _ => None
    }
}

// Mirrors C++ BCHIRInterpreter.cpp:830-839.
private func IsTypecastOverflowForFloat(value: Float64, targetKind: TypeKind): Bool {
    if (value.isNaN() || value.isInf()) {
        return true
    }
    return match (targetKind) {
        case TypeKind.TYPE_INT8 => value < Float64(Int8.Min) || value > Float64(Int8.Max)
        case TypeKind.TYPE_INT16 => value < Float64(Int16.Min) || value > Float64(Int16.Max)
        case TypeKind.TYPE_INT32 => value < Float64(Int32.Min) || value > Float64(Int32.Max)
        // Float64(Int64.Max) rounds up to 2^63 (9223372036854775808.0), which exceeds Int64.Max.
        case TypeKind.TYPE_INT64 => value < -9223372036854775808.0 || value >= 9223372036854775808.0
        case TypeKind.TYPE_UINT8 => value < 0.0 || value > Float64(UInt8.Max)
        case TypeKind.TYPE_UINT16 => value < 0.0 || value > Float64(UInt16.Max)
        case TypeKind.TYPE_UINT32 => value < 0.0 || value > Float64(UInt32.Max)
        // Float64(UInt64.Max) rounds up to 2^64 (18446744073709551616.0), which exceeds UInt64.Max.
        case TypeKind.TYPE_UINT64 => value < 0.0 || value >= 18446744073709551616.0
        case _ => false
    }
}

private func FloatCastMinInt(targetKind: TypeKind): Int64 {
    return match (targetKind) {
        case TypeKind.TYPE_INT8 => Int64(Int8.Min)
        case TypeKind.TYPE_INT16 => Int64(Int16.Min)
        case TypeKind.TYPE_INT32 => Int64(Int32.Min)
        case TypeKind.TYPE_INT64 => Int64.Min
        case _ => 0
    }
}

private func FloatCastMaxInt(targetKind: TypeKind): Int64 {
    return match (targetKind) {
        case TypeKind.TYPE_INT8 => Int64(Int8.Max)
        case TypeKind.TYPE_INT16 => Int64(Int16.Max)
        case TypeKind.TYPE_INT32 => Int64(Int32.Max)
        case TypeKind.TYPE_INT64 => Int64.Max
        case TypeKind.TYPE_UINT8 => Int64(UInt8.Max)
        case TypeKind.TYPE_UINT16 => Int64(UInt16.Max)
        case TypeKind.TYPE_UINT32 => Int64(UInt32.Max)
        case TypeKind.TYPE_UINT64 => -1
        case _ => 0
    }
}

@OverflowWrapping
private func Float64Mod2Pow64(raw: Float64): Int64 {
    let bits = raw.toBits()
    let negative = (bits >> 63) != 0u64
    let exp = Int64((bits >> 52) & 0x7ffu64) - 1023
    let shift = exp - 52
    if (shift < 0) {
        return Int64(raw)
    }
    if (shift >= 64) {
        return 0
    }
    let mantissa = (1u64 << 52) | (bits & 0x000f_ffff_ffff_ffffu64)
    let mag = mantissa << UInt64(shift)
    let mod64 = if (negative) { 0u64 - mag } else { mag }
    return BCHIRCellFromUInt64(mod64)
}

private func FloatCastWrappingInt(raw: Float64, targetKind: TypeKind): Int64 {
    if (raw.isNaN() || raw.isInf()) {
        return 0
    }
    let truncated: Int64 = if (raw >= -9223372036854775808.0 && raw < 9223372036854775808.0) {
        Int64(raw)
    } else if (raw >= 0.0 && raw < 18446744073709551616.0) {
        BCHIRCellFromUInt64(UInt64(raw))
    } else {
        Float64Mod2Pow64(raw)
    }
    return OverflowChecker.IsTypecastOverflowForInt(truncated, targetKind, OverflowStrategy.WRAPPING).value
}

private func CastValueToTypeKind(value: InterpreterValue, sourceKind: TypeKind,
    targetKind: TypeKind, strategy: OverflowStrategy, is32BitPointer: Bool): Option<InterpreterValue> {
    if (sourceKind == TypeKind.TYPE_RUNE) {
        if (value.kind != InterpreterValueKind.IRUNE) {
            return None
        }
        if (targetKind == TypeKind.TYPE_UINT32) {
            return InterpreterValue.MakeUInt(InterpreterValueKind.IUINT32, TruncateUnsigned(value.GetInt(), 32))
        }
        if (targetKind == TypeKind.TYPE_UINT64) {
            return InterpreterValue.MakeUInt(InterpreterValueKind.IUINT64, value.GetInt())
        }
        return None
    }
    if (IsIntegerTypeKind(sourceKind) || sourceKind == TypeKind.TYPE_BOOLEAN) {
        if (let Some(raw) <- ValueAsInt(value)) {
            return CastIntegerToTypeKind(raw, sourceKind, targetKind, strategy, is32BitPointer)
        }
        return None
    }
    if (IsFloatTypeKind(sourceKind)) {
        if (value.IsFloatLike()) {
            return CastFloatToTypeKind(value.GetFloat(), targetKind, is32BitPointer)
        }
        return None
    }
    return None
}

private func ValueAsInt(value: InterpreterValue): Option<Int64> {
    if (value.IsIntLike() || value.kind == InterpreterValueKind.IRUNE) {
        return value.GetInt()
    }
    if (value.kind == InterpreterValueKind.IBOOL) {
        return if (value.GetBool()) { 1 } else { 0 }
    }
    return None
}

private func CastIntegerToTypeKind(raw: Int64, sourceKind: TypeKind, targetKind: TypeKind,
    strategy: OverflowStrategy, is32BitPointer: Bool): Option<InterpreterValue> {
    if (targetKind == TypeKind.TYPE_RUNE) {
        if (let Some(converted) <- CastIntegerToUnsigned(raw, sourceKind, TypeKind.TYPE_UINT32, strategy)) {
            return InterpreterValue.MakeRune(Rune(converted))
        }
        return None
    }
    if (IsIntegerTypeKind(targetKind)) {
        let sizedKind = SizedIntegerKind(targetKind, is32BitPointer)
        if (IsSignedIntegerTypeKind(targetKind)) {
            if (let Some(converted) <- CastIntegerToSigned(raw, sourceKind, sizedKind, strategy)) {
                return IntegerValueForTypeKind(targetKind, converted, is32BitPointer)
            }
            return None
        }
        if (let Some(converted) <- CastIntegerToUnsigned(raw, sourceKind, sizedKind, strategy)) {
            return IntegerValueForTypeKind(targetKind, converted, is32BitPointer)
        }
        return None
    }
    if (IsFloatTypeKind(targetKind)) {
        if (IsUnsignedIntegerTypeKind(sourceKind)) {
            let unsignedRaw = BCHIRUInt64FromCell(
                if (sourceKind == TypeKind.TYPE_UINT_NATIVE && is32BitPointer) { TruncateUnsigned(raw, 32) } else { raw })
            let converted = if (targetKind == TypeKind.TYPE_FLOAT32) { Float64(Float32(unsignedRaw)) }
                else { Float64(unsignedRaw) }
            return FloatValueForTypeKind(targetKind, converted)
        }
        // Round to the destination precision before widening for interpreter storage.
        let converted = if (targetKind == TypeKind.TYPE_FLOAT32) { Float64(Float32(raw)) } else { Float64(raw) }
        return FloatValueForTypeKind(targetKind, converted)
    }
    return None
}

private func CastIntegerToSigned(raw: Int64, sourceKind: TypeKind, targetKind: TypeKind,
    strategy: OverflowStrategy): Option<Int64> {
    let result = if (IsUnsignedIntegerTypeKind(sourceKind)) {
        if (raw < 0) {
            return None
        }
        OverflowChecker.IsTypecastOverflowForInt(UInt64(raw), targetKind, strategy)
    } else {
        OverflowChecker.IsTypecastOverflowForInt(raw, targetKind, strategy)
    }
    if (result.isOverflow && strategy == OverflowStrategy.THROWING) {
        return None
    }
    return result.value
}

private func CastIntegerToUnsigned(raw: Int64, sourceKind: TypeKind, targetKind: TypeKind,
    strategy: OverflowStrategy): Option<Int64> {
    let result = if (IsUnsignedIntegerTypeKind(sourceKind)) {
        if (raw < 0) {
            return None
        }
        OverflowChecker.IsTypecastOverflowForInt(UInt64(raw), targetKind, strategy)
    } else {
        OverflowChecker.IsTypecastOverflowForInt(raw, targetKind, strategy)
    }
    if (result.isOverflow && strategy == OverflowStrategy.THROWING) {
        return None
    }
    return result.value
}

private func CastFloatToTypeKind(raw: Float64, targetKind: TypeKind, is32BitPointer: Bool): Option<InterpreterValue> {
    if (IsIntegerTypeKind(targetKind)) {
        return IntegerValueForTypeKind(targetKind, Int64(raw), is32BitPointer)
    }
    if (IsFloatTypeKind(targetKind)) {
        return FloatValueForTypeKind(targetKind, raw)
    }
    return None
}

private func IntegerValueForTypeKind(targetKind: TypeKind, raw: Int64, is32BitPointer: Bool): Option<InterpreterValue> {
    return match (targetKind) {
        case TypeKind.TYPE_INT8 => InterpreterValue.MakeInt(InterpreterValueKind.IINT8, TruncateSigned(raw, 8))
        case TypeKind.TYPE_INT16 => InterpreterValue.MakeInt(InterpreterValueKind.IINT16, TruncateSigned(raw, 16))
        case TypeKind.TYPE_INT32 => InterpreterValue.MakeInt(InterpreterValueKind.IINT32, TruncateSigned(raw, 32))
        case TypeKind.TYPE_INT64 => InterpreterValue.MakeInt(InterpreterValueKind.IINT64, raw)
        case TypeKind.TYPE_INT_NATIVE => IValUtils.PrimitiveIntNat(raw, is32BitPointer: is32BitPointer)
        case TypeKind.TYPE_UINT8 => InterpreterValue.MakeUInt(InterpreterValueKind.IUINT8, TruncateUnsigned(raw, 8))
        case TypeKind.TYPE_UINT16 => InterpreterValue.MakeUInt(InterpreterValueKind.IUINT16, TruncateUnsigned(raw, 16))
        case TypeKind.TYPE_UINT32 => InterpreterValue.MakeUInt(InterpreterValueKind.IUINT32, TruncateUnsigned(raw, 32))
        case TypeKind.TYPE_UINT64 => InterpreterValue.MakeUInt(InterpreterValueKind.IUINT64, raw)
        case TypeKind.TYPE_UINT_NATIVE => IValUtils.PrimitiveUIntNat(raw, is32BitPointer: is32BitPointer)
        case _ => None
    }
}

private func FloatValueForTypeKind(targetKind: TypeKind, raw: Float64): Option<InterpreterValue> {
    return match (targetKind) {
        case TypeKind.TYPE_FLOAT16 => InterpreterValue.MakeFloat(InterpreterValueKind.IFLOAT16, raw)
        case TypeKind.TYPE_FLOAT32 => InterpreterValue.MakeFloat(InterpreterValueKind.IFLOAT32, raw)
        case TypeKind.TYPE_FLOAT64 => InterpreterValue.MakeFloat(InterpreterValueKind.IFLOAT64, raw)
        case _ => None
    }
}

private func SizedIntegerKind(kind: TypeKind, is32BitPointer: Bool): TypeKind {
    return match (kind) {
        case TypeKind.TYPE_INT_NATIVE => if (is32BitPointer) { TypeKind.TYPE_INT32 } else { TypeKind.TYPE_INT64 }
        case TypeKind.TYPE_UINT_NATIVE => if (is32BitPointer) { TypeKind.TYPE_UINT32 } else { TypeKind.TYPE_UINT64 }
        case _ => kind
    }
}

private func IsIntegerTypeKind(kind: TypeKind): Bool {
    let idx = TypeKindIndex(kind)
    return idx >= TypeKindIndex(TypeKind.TYPE_INT8) && idx <= TypeKindIndex(TypeKind.TYPE_UINT_NATIVE)
}

private func IsSignedIntegerTypeKind(kind: TypeKind): Bool {
    let idx = TypeKindIndex(kind)
    return idx >= TypeKindIndex(TypeKind.TYPE_INT8) && idx <= TypeKindIndex(TypeKind.TYPE_INT_NATIVE)
}

private func IsUnsignedIntegerTypeKind(kind: TypeKind): Bool {
    let idx = TypeKindIndex(kind)
    return idx >= TypeKindIndex(TypeKind.TYPE_UINT8) && idx <= TypeKindIndex(TypeKind.TYPE_UINT_NATIVE)
}

private func IsUnsignedIntegerValueKind(kind: InterpreterValueKind): Bool {
    let idx = InterpreterValueKindIndex(kind)
    return idx >= InterpreterValueKindIndex(InterpreterValueKind.IUINT8) &&
        idx <= InterpreterValueKindIndex(InterpreterValueKind.IUINTNAT)
}

private func IsFloatTypeKind(kind: TypeKind): Bool {
    let idx = TypeKindIndex(kind)
    return idx >= TypeKindIndex(TypeKind.TYPE_FLOAT16) && idx <= TypeKindIndex(TypeKind.TYPE_FLOAT64)
}

private func TruncateUnsigned(raw: Int64, width: Int64): Int64 {
    if (width >= 64) {
        return raw
    }
    return raw & ((1 << width) - 1)
}

private func TruncateSigned(raw: Int64, width: Int64): Int64 {
    if (width >= 64) {
        return raw
    }
    let masked = TruncateUnsigned(raw, width)
    let signBit = 1 << (width - 1)
    if ((masked & signBit) != 0) {
        return masked - (1 << width)
    }
    return masked
}
