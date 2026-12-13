package cjcj::chir

private let MANGLE_CANGJIE_PREFIX: String = "_C"
private let MANGLE_WILDCARD_PREFIX: String = "_"
private let MANGLE_PREFIX_LEN: Int64 = 2

private let MANGLE_CLOSURE_GENERIC_PREFIX: String = "$Cg"

private func StartsWith(value: String, prefix: String): Bool {
    return value.size >= prefix.size && value[0..prefix.size] == prefix
}

public func ReplaceManglePrefixWith(mangledName: String, newPrefix: String): String {
    if (StartsWith(mangledName, MANGLE_CANGJIE_PREFIX)) {
        return newPrefix + mangledName[MANGLE_PREFIX_LEN..]
    }
    throw IllegalArgumentException("Mangle name has no _C prefix to be replaced: " + mangledName)
}

public func StripCangjiePrefix(identifier: String): String {
    if (identifier.size >= MANGLE_PREFIX_LEN) {
        return identifier[MANGLE_PREFIX_LEN..]
    }
    return identifier
}

public func ManglePrimitive(kind: TypeKind): String {
    return match (kind) {
        case TypeKind.TYPE_INT8 => "a"
        case TypeKind.TYPE_INT16 => "s"
        case TypeKind.TYPE_INT32 => "i"
        case TypeKind.TYPE_INT64 => "l"
        case TypeKind.TYPE_INT_NATIVE => "q"
        case TypeKind.TYPE_UINT8 => "h"
        case TypeKind.TYPE_UINT16 => "t"
        case TypeKind.TYPE_UINT32 => "j"
        case TypeKind.TYPE_UINT64 => "m"
        case TypeKind.TYPE_UINT_NATIVE => "r"
        case TypeKind.TYPE_FLOAT16 => "Dh"
        case TypeKind.TYPE_FLOAT32 => "f"
        case TypeKind.TYPE_FLOAT64 => "d"
        case TypeKind.TYPE_RUNE => "c"
        case TypeKind.TYPE_BOOLEAN => "b"
        case TypeKind.TYPE_UNIT => "u"
        case TypeKind.TYPE_NOTHING => "n"
        case TypeKind.TYPE_CSTRING => "k"
        case TypeKind.TYPE_VOID => "u"
        case _ => ""
    }
}

public func GenerateAnnotationFuncMangleName(name: String): String {
    return MANGLE_CANGJIE_PREFIX + "AF" + name[MANGLE_PREFIX_LEN + 1..]
}

public func GenerateGenericBaseClassMangleName(paramNum: Int64): String {
    return MANGLE_CLOSURE_GENERIC_PREFIX + "${paramNum}" + MANGLE_WILDCARD_PREFIX
}
