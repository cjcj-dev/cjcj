package cjcj::chir

@When[test]
foreign {
    func CJ_MCC_getTypeByQualifiedName(name: CString): CPointer<UInt8>
}

@When[test]
struct ArenaReferenceControl {
    let expr: ExprSlot = ExprSlot()
    let managed: Array<UInt8> = [0u8]
}

// Keep the operation in a closure so exception assertions check runtime behavior
// even when the compiler can infer the concrete exception type at the call site.
@When[test]
func ArenaThrows<E>(operation: () -> Unit): Bool where E <: Exception {
    try {
        operation()
    } catch (e: Exception) {
        if (e is E) { return true }
        throw e
    }
    return false
}
