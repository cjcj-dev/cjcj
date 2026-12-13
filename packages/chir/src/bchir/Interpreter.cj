package cjcj::chir.bchir

public enum IResult {
    | INotRun
    | IException(InterpreterValue)
    | ISuccess(InterpreterValue)
}
