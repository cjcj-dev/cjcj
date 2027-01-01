package cjcj::mangle

// Declarations shared by the mangler and the demangler. This file must not import
// the AST: cjtrace-recover compiles it, unchanged, together with the demangler.

public let MANGLE_CANGJIE_PREFIX: String = "_C"
public let MANGLE_NESTED_PREFIX: String = "N"
public let MANGLE_SUFFIX: String = "E"
public let MANGLE_GLOBAL_VARIABLE_INIT_PREFIX: String = "GV"
public let MANGLE_GLOBAL_PACKAGE_INIT_PREFIX: String = "GP"
public let MANGLE_GLOBAL_FILE_INIT_PREFIX: String = "GF"
public let MANGLE_FUNC_PARA_INIT_PREFIX: String = "PI"
public let SPECIAL_NAME_FOR_INIT_FUNCTION: String = "ii"
// v2 reset notifications carry an explicit result and copied UTF-8 error data.
// Old ir callbacks have a different C signature and must be regenerated.
public let SPECIAL_NAME_FOR_INIT_RESET_FUNCTION: String = "ir2"
public let SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION: String = "il"
public let SPECIAL_NAME_FOR_IMPORTS_INIT_FUNCTION: String = "fi"
public let SPECIAL_NAME_FOR_LITERAL_IMPORTS_INIT_FUNCTION: String = "fl"
public let SPECIAL_NAME_FOR_INIT_FLAG_RESET_FUNCTION: String = "if"
public let SPECIAL_NAME_FOR_GET: String = "get"
public let SPECIAL_NAME_FOR_SET: String = "set"
public let MANGLE_CFUNC_PREFIX: String = "FC"
public let MANGLE_GENERAL_FUNC_PREFIX: String = "F0"
public let MANGLE_FILE_ID_PREFIX: String = "U"
public let MANGLE_TYPE_STRUCT_PREFIX: String = "R"
public let MANGLE_TYPE_CLASS_PREFIX: String = "C"
public let MANGLE_TYPE_ENUM_PREFIX: String = "N"
public let MANGLE_TYPE_ARRAY_PREFIX: String = "A"
public let MANGLE_FUNC_PARAM_TYPE_PREFIX: String = "H"
public let MANGLE_VOID_TY_SUFFIX: String = "v"
public let MANGLE_COUNT_PREFIX: String = "K"
public let MANGLE_LAMBDA_PREFIX: String = "L"
public let MANGLE_EXTEND_PREFIX: String = "X"
public let USER_MAIN_MANGLED_NAME: String = "user.main"
public let MANGLE_GENERIC_PREFIX: String = "I"
public let MANGLE_ANONYMOUS_VARIABLE_PREFIX: String = "0"
public let MANGLE_COMPRESSED_PREFIX: String = "Y"
public let MANGLE_POINTER_PREFIX: String = "P"
public let MANGLE_VARRAY_PREFIX: String = "V"
public let MANGLE_TUPLE_PREFIX: String = "T"
public let MANGLE_GENERIC_TYPE_PREFIX: String = "G"
public let MANGLE_AT_PREFIX: String = "@"
public let MANGLE_DOLLAR_PREFIX: String = "$"
public let MANGLE_WILDCARD_PREFIX: String = "_"
public let MANGLE_DOT_PREFIX: String = "."
public let MANGLE_LT_PREFIX: String = "<"
public let MANGLE_GT_PREFIX: String = ">"
public let MANGLE_LT_COLON_PREFIX: String = "<:"
public let MANGLE_PREFIX_LEN: Int64 = 2
public let MANGLE_CHAR_LEN: Int64 = 1
public let MANGLE_SPECIAL_NAME_LEN: Int64 = 2
public let MANGLE_PROP_LEN: Int64 = 3
public let FILE_HASH_LEN: Int64 = 13

public let MAIN_INVOKE: String = "$mainInvoke"
public let TEST_ENTRY_NAME: String = "$test.entry"
public let STATIC_INIT_FUNC: String = "static.init"
public let CORE_PACKAGE_NAME: String = "std.core"

public func StartsWith(value: String, prefix: String): Bool {
    return value.size >= prefix.size && value[0..prefix.size] == prefix
}

public func EndsWith(value: String, suffix: String): Bool {
    let valueBytes = value.toArray()
    let suffixBytes = suffix.toArray()
    return valueBytes.size >= suffixBytes.size && valueBytes[valueBytes.size - suffixBytes.size..] == suffixBytes
}

public func IsDigit(ch: Byte): Bool {
    return ch >= b'0' && ch <= b'9'
}

public func IsAlpha(ch: Byte): Bool {
    return (ch >= b'a' && ch <= b'z') || (ch >= b'A' && ch <= b'Z')
}

public func IsAlnum(ch: Byte): Bool {
    return IsDigit(ch) || IsAlpha(ch)
}

public func IsPrimitivePrefix(ch: Byte): Bool {
    return ch == b'n' || ch == b'u' || ch == b'c' || ch == b'b' || ch == b'f' || ch == b'd' ||
        ch == b'a' || ch == b's' || ch == b'i' || ch == b'l' || ch == b'q' || ch == b'h' ||
        ch == b't' || ch == b'j' || ch == b'm' || ch == b'r' || ch == b'D' || ch == b'v'
}

// Out-parameter for the compressed name. `append` accumulates into a StringBuilder so building a
// name costs O(output) instead of one full String copy per fragment; `value` materializes lazily
// and stays a plain cached read when nothing was appended (DeCompression only reads it).
public class StringRef {
    private var text: String
    private var buffer: Option<StringBuilder> = None
    private var dirty: Bool = false

    public init(value: String) {
        this.text = value
    }

    public mut prop value: String {
        get() {
            if (dirty) {
                if (let Some(sb) <- buffer) {
                    text = sb.toString()
                }
                dirty = false
            }
            text
        }
        set(v) {
            text = v
            buffer = None
            dirty = false
        }
    }

    public func append(piece: String): Unit {
        let sb = match (buffer) {
            case Some(existing) => existing
            case None =>
                let created = StringBuilder()
                created.append(text)
                buffer = Some(created)
                created
        }
        sb.append(piece)
        dirty = true
    }
}

public class IntRef {
    public var value: Int64
    public init(value: Int64) {
        this.value = value
    }
}
