package cjcj::chir.bchir

import cjcj::chir.*
import cjcj::utils.OverflowStrategy
import std.collection.*

func IntOpKind(opCode: OpCode): InterpreterValueKind {
    return match (opCode) {
        case OpCode.INT8 => InterpreterValueKind.IINT8
        case OpCode.INT16 => InterpreterValueKind.IINT16
        case OpCode.INT32 => InterpreterValueKind.IINT32
        case OpCode.INTNAT => InterpreterValueKind.IINTNAT
        case _ => InterpreterValueKind.IINT64
    }
}

func UIntOpKind(opCode: OpCode): InterpreterValueKind {
    return match (opCode) {
        case OpCode.UINT8 => InterpreterValueKind.IUINT8
        case OpCode.UINT16 => InterpreterValueKind.IUINT16
        case OpCode.UINT32 => InterpreterValueKind.IUINT32
        case OpCode.UINTNAT => InterpreterValueKind.IUINTNAT
        case _ => InterpreterValueKind.IUINT64
    }
}

func FloatOpKind(opCode: OpCode): InterpreterValueKind {
    return match (opCode) {
        case OpCode.FLOAT16 => InterpreterValueKind.IFLOAT16
        case OpCode.FLOAT32 => InterpreterValueKind.IFLOAT32
        case _ => InterpreterValueKind.IFLOAT64
    }
}

func IsSmallIntOp(opCode: OpCode): Bool {
    return opCode == OpCode.INT8 || opCode == OpCode.INT16 || opCode == OpCode.INT32
}

func IsSmallUIntOp(opCode: OpCode): Bool {
    return opCode == OpCode.UINT8 || opCode == OpCode.UINT16 || opCode == OpCode.UINT32
}

func IsUnaryOp(opCode: OpCode): Bool {
    return opCode == OpCode.UN_NEG || opCode == OpCode.UN_NEG_EXC || opCode == OpCode.UN_NOT || opCode == OpCode.UN_BITNOT ||
        opCode == OpCode.UN_INC || opCode == OpCode.UN_DEC
}

func IsBinaryOp(opCode: OpCode): Bool {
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

func BinaryTypeKind(op: OpCode, cell: Int64): Option<TypeKind> {
    if (op == OpCode.BIN_EQUAL || op == OpCode.BIN_NOTEQ) {
        if (cell == TypeKindIndex(TypeKind.TYPE_STRUCT)) { return TypeKind.TYPE_STRUCT }
        if (cell == TypeKindIndex(TypeKind.TYPE_TUPLE)) { return TypeKind.TYPE_TUPLE }
    }
    return TypeKindFromCell(cell)
}

func TypeKindFromCell(cell: Int64): Option<TypeKind> {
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

func OverflowStrategyFromCell(cell: Int64): Option<OverflowStrategy> {
    return match (cell) {
        case 0 => OverflowStrategy.NA
        case 1 => OverflowStrategy.CHECKED
        case 2 => OverflowStrategy.WRAPPING
        case 3 => OverflowStrategy.THROWING
        case 4 => OverflowStrategy.SATURATING
        case _ => None
    }
}

private func IsUnsignedIntegerValueKind(kind: InterpreterValueKind): Bool {
    let idx = InterpreterValueKindIndex(kind)
    return idx >= InterpreterValueKindIndex(InterpreterValueKind.IUINT8) &&
        idx <= InterpreterValueKindIndex(InterpreterValueKind.IUINTNAT)
}

extend BCHIRInterpreter {
    func EvaluateUnary(opCode: OpCode, opIndex: Int64, typeKind: TypeKind,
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

    func BinOp(opCode: OpCode, opIndex: Int64, typeKind: TypeKind,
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
