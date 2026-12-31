package cjcj::chir.bchir

import std.collection.*

public class InterpreterEnv {
    private let globalValues: ArrayList<InterpreterValue> = ArrayList<InterpreterValue>()
    private let localValues: ArrayList<InterpreterValue> = ArrayList<InterpreterValue>()
    private var basePointer: Int64 = 0

    public init(numberOfGlobals: Int64) {
        if (numberOfGlobals < 0 || numberOfGlobals > BCHIRInterpreter.MAX_STEPS) {
            throw BCHIRException("invalid global count")
        }
        EnsureGlobalSize(numberOfGlobals)
    }

    func GlobalSize(): Int64 { globalValues.size }

    public func SetLocal(index: Int64, value: InterpreterValue): Bool {
        if (index < 0 || index >= localValues.size - basePointer) { return false }
        localValues[basePointer + index] = value.Clone()
        return true
    }

    public func AllocateLocalVarsForFrame(number: Int64): Unit {
        if (number < 0 || number > BCHIRInterpreter.MAX_STEPS - localValues.size) {
            throw BCHIRException("invalid frame size")
        }
        var idx: Int64 = 0
        while (idx < number) {
            localValues.add(InterpreterValue.MakeInvalid())
            idx++
        }
    }

    public func SetGlobal(index: Int64, value: InterpreterValue): Bool {
        if (index < 0 || index >= BCHIRInterpreter.MAX_STEPS) {
            return false
        }
        EnsureGlobalSize(index + 1)
        globalValues[index] = value.Clone()
        return true
    }

    public func GetLocal(index: Int64): InterpreterValue {
        if (index < 0 || index >= localValues.size - basePointer) {
            return InterpreterValue.MakeInvalid()
        }
        return localValues[basePointer + index]
    }

    public func GetGlobal(index: Int64): InterpreterValue {
        if (index < 0 || index >= globalValues.size) {
            return InterpreterValue.MakeInvalid()
        }
        return globalValues[index]
    }

    public func IsGlobalIndexValid(index: Int64): Bool {
        return index >= 0 && index < globalValues.size
    }

    public func StartStackFrame(): Unit {
        basePointer = localValues.size
    }

    public func RestoreStackFrameTo(newBasePointer: Int64): Unit {
        if (newBasePointer < 0 || newBasePointer > basePointer) {
            return
        }
        while (localValues.size > basePointer) {
            localValues.remove(at: localValues.size - 1)
        }
        basePointer = newBasePointer
    }

    public func GetBP(): Int64 {
        return basePointer
    }

    private func EnsureGlobalSize(size: Int64): Unit {
        while (globalValues.size < size) {
            globalValues.add(InterpreterValue.MakeInvalid())
        }
    }
}
