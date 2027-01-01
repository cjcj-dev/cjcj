package cjcj::chir.bchir

import cjcj::chir.*
import cjcj::basic.DEFAULT_POSITION as BasicDefaultPosition
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.Position as BasicPosition
import std.collection.*

extend BCHIRInterpreter {
    // ControlState stores the normal continuation. The preceding cell is
    // the exceptional continuation for calls that have one. Only explicit
    // source exceptions unwind here. Interpreter failures abort evaluation.
    func UnwindToHandler(): Option<Int64> {
        while (let Some(frame) <- interpStack.CtrlPop()) {
            env.RestoreStackFrameTo(frame.envBP)
            interpStack.ArgsRemoveAfter(frame.argStackPtr)
            if (OpHasExceptionHandler(frame.opCode)) {
                return bchir.GetLinkedByteCode().Get(frame.byteCodePtr - 1)
            }
        }
        return None
    }

    // Mirrors C++ BCHIRInterpreter.cpp:738-741.
    private func RaiseError(_: Int64, _: String): Unit {
        interpreterError = true
    }

    // Mirrors C++ BCHIRInterpreter.cpp:743-747.
    func RaiseArithmeticExceptionMsg(sourcePc: Int64, str: String): Unit {
        ReportConstEvalException(sourcePc, "ArithmeticException: " + str)
        interpreterError = true
    }

    // Mirrors C++ BCHIRInterpreter.cpp:749-752.
    func RaiseArithmeticException(sourcePc: Int64): Unit {
        ReportConstEvalException(sourcePc, "ArithmeticException")
    }

    func TryDispatchBuiltinException(opCode: OpCode, sourcePc: Int64, classNames: Array<String>): Bool {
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
    func RaiseIndexOutOfBoundsException(sourcePc: Int64): Unit {
        ReportConstEvalException(sourcePc, "IndexOutOfBoundsException")
    }

    // Mirrors C++ BCHIRInterpreter.h:294-311.
    func FailWith(opIndex: Int64, excErrorMsg: String, kind: BasicDiagKindRefactor, arg: String): Unit {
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
    func ReportConstEvalException(opIndex: Int64, exceptionName: String, limit!: Bool = false): Unit {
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

    func DispatchOrRaiseOverflow(opCode: OpCode, opIndex: Int64): Unit {
        if (!TryDispatchBuiltinException(opCode, opIndex,
            ["_CNat17OverflowExceptionE", "CNat17OverflowExceptionE", "@_CNat17OverflowExceptionE"])) {
            RaiseOverflowException(opIndex)
        }
    }

    func CurrentFrameName(code: BCHIRDefinition, pc: Int64): String {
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
}
