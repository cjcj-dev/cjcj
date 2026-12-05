package cjcj::chir

public enum IResult {
    | INotRun
    | IException(InterpreterValue)
    | ISuccess(InterpreterValue)
}
