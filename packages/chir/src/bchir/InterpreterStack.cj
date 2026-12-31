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

    func Available(): Int64 {
        if (controlStack.isEmpty()) { return argStack.size }
        return argStack.size - controlStack[controlStack.size - 1].argStackPtr
    }

    private func RequireArgs(count: Int64): Unit {
        if (count < 0 || count > Available()) { throw BCHIRException("invalid operand count ${count}") }
    }

    public func ArgsPopIVal(): InterpreterValue {
        RequireArgs(1)
        return argStack.remove(at: argStack.size - 1)
    }

    public func ArgsPopBack(): Unit {
        let _ = ArgsPopIVal()
    }

    public func ArgsPop(count: Int64): ArrayList<InterpreterValue> {
        RequireArgs(count)
        let out = ArrayList<InterpreterValue>()
        for (i in argStack.size - count..argStack.size) { out.add(argStack[i]) }
        ArgsRemove(count)
        return out
    }

    public func ArgsRemove(count: Int64): Unit {
        RequireArgs(count)
        ArgsRemoveAfter(argStack.size - count)
    }

    public func ArgsRemoveAfter(count: Int64): Unit {
        if (count < 0 || count < argStack.size - Available()) { throw BCHIRException("invalid stack depth") }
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
        if (offsetFromEnd < 0 || offsetFromEnd > Available() || index < 0 || index >= offsetFromEnd) {
            return InterpreterValue.MakeInvalid()
        }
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
        if (state.argStackPtr < 0 || state.argStackPtr > argStack.size) {
            throw BCHIRException("invalid saved stack depth")
        }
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
