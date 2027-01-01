package cjcj::option

import cjcj::basic.DEFAULT_POSITION as BasicDefaultPosition
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor

let ARGUMENT_IGNORED_SUFFIX: String = " The argument is ignored."

func emitOptionDiag(kind: BasicDiagKindRefactor): Unit {
    let diag = BasicDiagnosticEngine()
    diag.DiagnoseRefactor(kind, BasicDefaultPosition).Emit()
}

func emitOptionDiag(kind: BasicDiagKindRefactor, arg: String, diag!: ?BasicDiagnosticEngine = None): Unit {
    (diag ?? BasicDiagnosticEngine()).DiagnoseRefactor(kind, BasicDefaultPosition, arguments: [arg]).Emit()
}

func emitOptionDiag(kind: BasicDiagKindRefactor, first: String, second: String): Unit {
    let diag = BasicDiagnosticEngine()
    diag.DiagnoseRefactor(kind, BasicDefaultPosition, arguments: [first, second]).Emit()
}

func emitOptionDiag(
    kind: BasicDiagKindRefactor,
    first: String,
    second: String,
    third: String,
    fourth: String
): Unit {
    let diag = BasicDiagnosticEngine()
    diag.DiagnoseRefactor(kind, BasicDefaultPosition, arguments: [first, second, third, fourth]).Emit()
}
