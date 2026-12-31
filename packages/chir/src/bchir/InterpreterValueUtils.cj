package cjcj::chir.bchir

import cjcj::utils.CJC_ABORT
import std.collection.*

public class IValUtils {
    // Mirrors C++ InterpreterValueUtils.h:153-170.
    public static func SizeOf(kind: InterpreterValueKind, is32BitPointer!: Bool = sizeOf<IntNative>() == 4): Int64 {
        return match (kind) {
            case InterpreterValueKind.IINT8 | InterpreterValueKind.IUINT8 => 8
            case InterpreterValueKind.IINT16 | InterpreterValueKind.IUINT16 => 16
            case InterpreterValueKind.IINT32 | InterpreterValueKind.IUINT32 => 32
            case InterpreterValueKind.IINT64 | InterpreterValueKind.IUINT64 => 64
            case InterpreterValueKind.IINTNAT | InterpreterValueKind.IUINTNAT => if (is32BitPointer) { 32 } else { 64 }
            case _ => CJC_ABORT(); 0
        }
    }

    public static func PrimitiveUIntNat(value: Int64, is32BitPointer!: Bool = sizeOf<IntNative>() == 4): InterpreterValue {
        return InterpreterValue.MakeUInt(InterpreterValueKind.IUINTNAT, value, is32BitPointer: is32BitPointer)
    }

    public static func PrimitiveIntNat(value: Int64, is32BitPointer!: Bool = sizeOf<IntNative>() == 4): InterpreterValue {
        return InterpreterValue.MakeInt(InterpreterValueKind.IINTNAT, value, is32BitPointer: is32BitPointer)
    }

    public static func Equals(left: InterpreterValue, right: InterpreterValue): Bool {
        // STRING retains the tuple ABI for field access. Its backing pointer
        // identifies storage, whereas equality compares the literal text.
        if (left.IsString() || right.IsString()) {
            return left.IsString() && right.IsString() && left.GetText() == right.GetText()
        }
        if (left.kind != right.kind) {
            if (left.IsIntLike() && right.IsIntLike()) {
                return left.GetInt() == right.GetInt()
            }
            return false
        }
        if (left.IsIntLike()) {
            return left.GetInt() == right.GetInt()
        }
        if (left.IsFloatLike()) {
            return left.GetFloat() == right.GetFloat()
        }
        if (left.kind == InterpreterValueKind.IBOOL) {
            return left.GetBool() == right.GetBool()
        }
        if (left.kind == InterpreterValueKind.IRUNE) {
            return left.GetInt() == right.GetInt()
        }
        if (left.kind == InterpreterValueKind.IUNIT || left.kind == InterpreterValueKind.INULLPTR) {
            return true
        }
        if (left.kind == InterpreterValueKind.IPOINTER) {
            if (left.GetPointerRootKind() != right.GetPointerRootKind() ||
                left.GetPointerIndex() != right.GetPointerIndex()) {
                return false
            }
            let leftPath = left.GetPointerPathRef()
            let rightPath = right.GetPointerPathRef()
            if (leftPath.size != rightPath.size) {
                return false
            }
            var pathIdx: Int64 = 0
            while (pathIdx < leftPath.size) {
                if (leftPath[pathIdx] != rightPath[pathIdx]) {
                    return false
                }
                pathIdx++
            }
            return true
        }
        if (left.kind == InterpreterValueKind.IFUNC) {
            return left.GetFunctionIndex() == right.GetFunctionIndex()
        }
        if (left.kind == InterpreterValueKind.ITUPLE || left.kind == InterpreterValueKind.IARRAY ||
            left.kind == InterpreterValueKind.IOBJECT) {
            let leftItems = left.GetElementsRef()
            let rightItems = right.GetElementsRef()
            if (leftItems.size != rightItems.size) {
                return false
            }
            var idx: Int64 = 0
            while (idx < leftItems.size) {
                if (!Equals(leftItems[idx], rightItems[idx])) {
                    return false
                }
                idx++
            }
            return left.GetClassId() == right.GetClassId()
        }
        return false
    }

    public static func IsTruthy(value: InterpreterValue): Bool {
        if (value.kind == InterpreterValueKind.IBOOL) {
            return value.GetBool()
        }
        if (value.IsIntLike()) {
            return value.GetInt() != 0
        }
        if (value.kind == InterpreterValueKind.INULLPTR || value.kind == InterpreterValueKind.IINVALID) {
            return false
        }
        return true
    }

    public static func StringToArray(text: String): InterpreterValue {
        let items = ArrayList<InterpreterValue>()
        items.add(InterpreterValue.MakeInt(InterpreterValueKind.IINT64, text.size))
        var idx: Int64 = 0
        while (idx < text.size) {
            items.add(InterpreterValue.MakeUInt(InterpreterValueKind.IUINT8, Int64(text[idx])))
            idx++
        }
        return InterpreterValue.MakeArray(items)
    }
}
