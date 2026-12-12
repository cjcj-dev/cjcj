package cjcj::basic

import std.sync.Mutex

public let DEFAULT_DIAG_NUM: Int64 = 8

public enum WarnGroup {
    | UNUSED
    | UNUSED_MAIN
    | DRIVER_ARG
    | DEPRECATED
    | UNSUPPORT_COMPILE_SOURCE
    | PACKAGE_IMPORT
    | PARSER
    | SEMANTICS
    | INTERPRETER
    | APILEVEL_CHECK
    | UNEXPECTED_CFG
    | UNGROUPED
    | NONE
}

public enum DiagFormat {
    | JSON
    | NO_COLOR
    | DEFAULT
}

public enum DiagSeverity {
    | DS_ERROR
    | DS_WARNING
    | DS_NOTE
    | DS_HINT
}

public enum DiagCategory {
    | LEX
    | PARSE
    | PARSE_QUERY
    | CONDITIONAL_COMPILATION
    | IMPORT_PACKAGE
    | MODULE
    | MACRO_EXPAND
    | SEMA
    | CHIR
    | OTHER
}

public class ErrorData {
    public let message: String
    public let mainHint: String
    public let otherHints: Array<String>

    public init(message!: String = "", mainHint!: String = "", otherHints!: Array<String> = Array<String>()) {
        this.message = message
        this.mainHint = mainHint
        this.otherHints = otherHints
    }

    internal init(message: String) {
        this(message: message)
    }

    internal init(template: (String, String)) {
        this(message: template[0], mainHint: template[1])
    }

    internal init(template: (String, String, String)) {
        this(message: template[0], mainHint: template[1], otherHints: [template[2]])
    }

    internal init(template: (String, String, String, String)) {
        this(message: template[0], mainHint: template[1], otherHints: [template[2], template[3]])
    }
}

// Diagnostic body workers can access different tables concurrently. Publish
// each array under its own lock once its initializer has finished.
public class DiagnosticTable<T> {
    private let mutex = Mutex()
    private let build: () -> Array<T>
    private var entries: Option<Array<T>> = None

    internal init(build: () -> Array<T>) {
        this.build = build
    }

    public func Get(): Array<T> {
        synchronized(mutex) {
            if (let Some(value) <- entries) {
                return value
            }
            let value = build()
            entries = Some(value)
            return value
        }
    }

    public operator func [](index: Int64): T {
        return Get()[index]
    }
}

public let warnGroupDescrs: Array<String> = [
    "unused",
    "unused-main",
    "driver-arg",
    "deprecated",
    "unsupport-compile-source",
    "package-import",
    "parser",
    "semantics",
    "interpreter",
    "apilevel-check",
    "unexpected-cfg",
]
public let WARN_GROUP_DESCRS_SIZE: Int64 = 11

public func WarnGroupIndex(kind: WarnGroup): Int64 {
    return match (kind) {
        case WarnGroup.UNUSED => 0
        case WarnGroup.UNUSED_MAIN => 1
        case WarnGroup.DRIVER_ARG => 2
        case WarnGroup.DEPRECATED => 3
        case WarnGroup.UNSUPPORT_COMPILE_SOURCE => 4
        case WarnGroup.PACKAGE_IMPORT => 5
        case WarnGroup.PARSER => 6
        case WarnGroup.SEMANTICS => 7
        case WarnGroup.INTERPRETER => 8
        case WarnGroup.APILEVEL_CHECK => 9
        case WarnGroup.UNEXPECTED_CFG => 10
        case WarnGroup.UNGROUPED => 11
        case WarnGroup.NONE => 12
    }
}

public func DiagSeverityIndex(severity: DiagSeverity): Int64 {
    return match (severity) {
        case DiagSeverity.DS_ERROR => 0
        case DiagSeverity.DS_WARNING => 1
        case DiagSeverity.DS_NOTE => 2
        case DiagSeverity.DS_HINT => 3
    }
}

extend WarnGroup <: Equatable<WarnGroup> {
    public operator func ==(right: WarnGroup): Bool {
        return WarnGroupIndex(this) == WarnGroupIndex(right)
    }

    public operator func !=(right: WarnGroup): Bool {
        return !(this == right)
    }
}

extend DiagFormat <: Equatable<DiagFormat> {
    public operator func ==(right: DiagFormat): Bool {
        return match (this) {
            case DiagFormat.JSON => match (right) { case DiagFormat.JSON => true case _ => false }
            case DiagFormat.NO_COLOR => match (right) { case DiagFormat.NO_COLOR => true case _ => false }
            case DiagFormat.DEFAULT => match (right) { case DiagFormat.DEFAULT => true case _ => false }
        }
    }

    public operator func !=(right: DiagFormat): Bool {
        return !(this == right)
    }
}

extend DiagSeverity <: Equatable<DiagSeverity> {
    public operator func ==(right: DiagSeverity): Bool {
        return DiagSeverityIndex(this) == DiagSeverityIndex(right)
    }

    public operator func !=(right: DiagSeverity): Bool {
        return !(this == right)
    }
}

extend DiagCategory <: Equatable<DiagCategory> {
    public operator func ==(right: DiagCategory): Bool {
        return DiagCategoryIndex(this) == DiagCategoryIndex(right)
    }

    public operator func !=(right: DiagCategory): Bool {
        return !(this == right)
    }
}
