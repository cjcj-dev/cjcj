package cjcj::chir.bchir

import cjcj::chir.*
import std.collection.*

public class ControlState {
    public let opCode: OpCode
    public let argStackPtr: Int64
    public let byteCodePtr: Int64
    public let envBP: Int64

    public init(opCode: OpCode, argStackPtr: Int64, byteCodePtr: Int64, envBP: Int64) {
        this.opCode = opCode
        this.argStackPtr = argStackPtr
        this.byteCodePtr = byteCodePtr
        this.envBP = envBP
    }
}

public class InterpreterStack {
    private let argStack: ArrayList<InterpreterValue> = ArrayList<InterpreterValue>()
    private let controlStack: ArrayList<ControlState> = ArrayList<ControlState>()

    public init() {}

    public func ArgsPush(value: InterpreterValue): Unit {
        argStack.add(value.Clone())
    }

    public func ArgsPopIVal(): InterpreterValue {
        if (argStack.isEmpty()) {
            return InterpreterValue.MakeInvalid()
        }
        let lastIndex = argStack.size - 1
        let value = argStack[lastIndex]
        argStack.remove(at: lastIndex)
        return value
    }

    public func ArgsPopBack(): Unit {
        if (!argStack.isEmpty()) {
            argStack.remove(at: argStack.size - 1)
        }
    }

    public func ArgsPop(count: Int64): ArrayList<InterpreterValue> {
        let out = ArrayList<InterpreterValue>()
        var remaining = count
        while (remaining > 0 && !argStack.isEmpty()) {
            out.add(ArgsPopIVal())
            remaining--
        }
        ReverseValues(out)
        return out
    }

    public func ArgsRemove(count: Int64): Unit {
        var remaining = count
        while (remaining > 0 && !argStack.isEmpty()) {
            ArgsPopBack()
            remaining--
        }
    }

    public func ArgsRemoveAfter(count: Int64): Unit {
        while (argStack.size > count) {
            ArgsPopBack()
        }
    }

    public func ArgsGet(index: Int64): InterpreterValue {
        if (index < 0 || index >= argStack.size) {
            return InterpreterValue.MakeInvalid()
        }
        return argStack[index]
    }

    public func ArgsGet(offsetFromEnd: Int64, index: Int64): InterpreterValue {
        let realIndex = (argStack.size - offsetFromEnd) + index
        return ArgsGet(realIndex)
    }

    public func ArgsSize(): Int64 {
        return argStack.size
    }

    public func ArgsClear(): Unit {
        argStack.clear()
    }

    public func CtrlPush(state: ControlState): Unit {
        controlStack.add(state)
    }

    func CtrlSize(): Int64 { controlStack.size }

    public func CtrlPop(): Option<ControlState> {
        if (controlStack.isEmpty()) {
            return None
        }
        let lastIndex = controlStack.size - 1
        let state = controlStack[lastIndex]
        controlStack.remove(at: lastIndex)
        return state
    }

}

private func ReverseValues(values: ArrayList<InterpreterValue>): Unit {
    var left: Int64 = 0
    var right: Int64 = values.size - 1
    while (left < right) {
        let tmp = values[left]
        values[left] = values[right]
        values[right] = tmp
        left++
        right--
    }
}
