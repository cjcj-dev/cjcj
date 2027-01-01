package cjcj::chir.bchir

import cjcj::chir.*
import std.collection.*

extend BCHIRInterpreter {
    // Mirrors C++ BCHIRInterpreter.cpp:1653-1664.
    func AllocateValue(value: InterpreterValue): InterpreterValue {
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

    func DereferencePointer(pointer: InterpreterValue): Option<InterpreterValue> {
        if (pointer.kind != InterpreterValueKind.IPOINTER) {
            return None
        }
        if (let Some(root) <- PointerRootValue(pointer)) {
            return ReadValuePath(root, pointer.GetPointerPathRef())
        }
        return None
    }

    func StoreThroughPointer(pointer: InterpreterValue, value: InterpreterValue): Bool {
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

    func PointerWithCodePath(pointer: InterpreterValue, firstPathCell: Int64, pathSize: Int64): InterpreterValue {
        let path = pointer.GetPointerPath()
        let code = bchir.GetLinkedByteCode()
        var pathIdx: Int64 = 0
        while (pathIdx < pathSize) {
            path.add(code.Get(firstPathCell + pathIdx))
            pathIdx++
        }
        return InterpreterValue.MakePointerWithPath(pointer.GetPointerRootKind(), pointer.GetPointerIndex(), path)
    }

    func FieldValue(value: InterpreterValue, field: Int64): Option<InterpreterValue> {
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

    func TuplePathValue(value: InterpreterValue, firstPathCell: Int64, pathSize: Int64): Option<InterpreterValue> {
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

    func UnboxValue(pointer: InterpreterValue): Option<InterpreterValue> {
        if (let Some(boxed) <- DereferencePointer(pointer)) {
            if (boxed.kind == InterpreterValueKind.IOBJECT && boxed.GetElementsRef().size > 0) {
                return boxed.GetElementsRef()[0].Clone()
            }
        }
        return None
    }

    func RawArrayLiteralInit(size: Int64): Bool {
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

    func RawArrayInitByValue(): Bool {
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

    func InterpretVArrayGet(varrayGetPc: Int64): Option<InterpreterValue> {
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

    func InterpretArrayGetUnchecked(): Option<InterpreterValue> {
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
}
