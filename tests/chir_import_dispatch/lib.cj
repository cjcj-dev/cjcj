package lib

internal func hidden(): Int64 { 42 }

public class Holder {
    public func call(f: () -> Int64): Int64 { f() }

    public mut prop value: Int64 {
        get() { call({=> hidden()}) }
        set(v) { println(v) }
    }
}

public enum Format {
    | Epub
    | Unknown(String)

    public static func parse(value: String): Format {
        match (value.trimAscii()) {
            case "epub" => Epub
            case other => Unknown(other)
        }
    }
}
