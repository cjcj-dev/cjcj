package cjcj::macro_pkg

extend MacroCall {
    public func FindMacroDefMethod(): Bool {
        if (IsBuiltInMacro(GetFullName())) {
            return true
        }
        if (methodName.isEmpty()) {
            return false
        }
        if (libPath.isEmpty()) {
            for (handle in GetOpenedLibHandles()) {
                let method = GetMethodPointer(handle, methodName)
                if (!method.isNull()) {
                    invokeFuncName = methodName
                    invokeFunc = method
                    return true
                }
            }
            return false
        }
        let handle = OpenMacroLibrary(libPath)
        if (!handle.opened) {
            status = MacroEvalStatus.FAIL
            if (let Some(instance) <- ci) {
                instance.GetDiag().DiagnoseRefactor(DiagKindRefactor.can_not_open_macro_library, arguments: [libPath]).Emit()
            }
            return false
        }
        libraryVersion = handle.libraryVersion
        SetOpenedLibHandles(handle)
        if (let Some(message) <- EnsureMacroHostDispatchRegistered()) {
            status = MacroEvalStatus.FAIL
            if (let Some(instance) <- ci) {
                instance.GetDiag().Diagnose(DEFAULT_POSITION, message)
            }
            return false
        }
        let method = GetMethodPointer(handle, methodName)
        if (!method.isNull()) {
            invokeFuncName = methodName
            invokeFunc = method
            return true
        }
        return false
    }
}
