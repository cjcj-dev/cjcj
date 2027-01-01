package cjcj::mangle

import std.collection.*
import cjcj::ast.*
import cjcj::utils.Stoll

public func MangleName(str: String): String {
    return "${str.size}${str}"
}

public func ReplaceSubstring(str: String, from: String, to: String): String {
    var out = str
    var found = out.indexOf(from)
    while (let Some(pos) <- found) {
        out = out[0..pos] + to + out[pos + from.size..]
        found = out.indexOf(from)
    }
    return out
}

public func PrimitiveTypeMangle(kind: TypeKind): Option<String> {
    return match (kind) {
        case TypeKind.TYPE_NOTHING => "n"
        case TypeKind.TYPE_UNIT => "u"
        case TypeKind.TYPE_RUNE => "c"
        case TypeKind.TYPE_BOOLEAN => "b"
        case TypeKind.TYPE_FLOAT16 => "Dh"
        case TypeKind.TYPE_FLOAT32 => "f"
        case TypeKind.TYPE_FLOAT64 => "d"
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
        case _ => None
    }
}

public func OperatorTypeMangle(name: String): Option<String> {
    return match (name) {
        case "[]" => "ix"
        case "!" => "nt"
        case "-" => "ng"
        case "**" => "pw"
        case "*" => "ml"
        case "/" => "dv"
        case "%" => "rm"
        case "+" => "pl"
        case "<<" => "ls"
        case ">>" => "rs"
        case "<" => "lt"
        case ">" => "gt"
        case "<=" => "le"
        case ">=" => "ge"
        case "==" => "eq"
        case "!=" => "ne"
        case "&" => "an"
        case "^" => "eo"
        case "|" => "or"
        case "()" => "cl"
        case _ => None
    }
}

public func IsOperatorMangleCode(code: String): Bool {
    return code == "ix" || code == "nt" || code == "ng" || code == "pw" || code == "ml" || code == "dv" ||
        code == "rm" || code == "pl" || code == "ls" || code == "rs" || code == "lt" || code == "gt" ||
        code == "le" || code == "ge" || code == "eq" || code == "ne" || code == "an" || code == "eo" ||
        code == "or" || code == "cl"
}

// IsOperatorMangleCode for a code given as its two bytes.
public func IsOperatorMangleCodeBytes(first: Byte, second: Byte): Bool {
    if (first == b'l') {
        return second == b's' || second == b't' || second == b'e'
    }
    if (first == b'n') {
        return second == b't' || second == b'g' || second == b'e'
    }
    if (first == b'p') {
        return second == b'w' || second == b'l'
    }
    if (first == b'r') {
        return second == b'm' || second == b's'
    }
    if (first == b'g') {
        return second == b't' || second == b'e'
    }
    if (first == b'e') {
        return second == b'q' || second == b'o'
    }
    if (first == b'i') {
        return second == b'x'
    }
    if (first == b'm') {
        return second == b'l'
    }
    if (first == b'd') {
        return second == b'v'
    }
    if (first == b'a') {
        return second == b'n'
    }
    if (first == b'o') {
        return second == b'r'
    }
    if (first == b'c') {
        return second == b'l'
    }
    return false
}

public func IsAutoBoxedBaseDecl(decl: Decl): Bool {
    return decl.TestAttr(Attribute.NO_MANGLE) && decl.astKind == ASTKind.CLASS_DECL
}

public func MangleEnumElement(enumDeclMangledName: String, decl: Decl): String {
    var elementClassName = enumDeclMangledName + MANGLE_DOLLAR_PREFIX + decl.identifier.Val()
    if ((let Some(ty) <- decl.GetTy()) && (let Some(funcTy) <- (ty as FuncTy))) {
        elementClassName += MANGLE_DOLLAR_PREFIX + "${funcTy.paramTys.size}"
    }
    return elementClassName
}

public func GetMangledNameOfCompilerAddedClass(className: String): String {
    return MANGLE_NESTED_PREFIX + MangleName(className) + MANGLE_SUFFIX
}

public func ComputeMangledNameWithCustomIdentifier(decl: Decl, customIdentifier: String): String {
    let originalIdentifier = decl.identifier
    let originalMangledName = decl.mangledName
    decl.identifier = SrcIdentifier(customIdentifier)
    decl.mangledName = ""
    let mangledName = BaseMangler().Mangle(decl)
    decl.identifier = originalIdentifier
    decl.mangledName = originalMangledName
    return mangledName
}

public func GetOptPkgName(pkgName: String): String {
    if (let Some(shortName) <- StdPackageMangle(pkgName)) {
        return shortName
    }
    return MangleName(pkgName)
}

public func DecimalToManglingNumber(decimal: String): String {
    let base62Chars = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    for (ch in decimal.toArray()) {
        if (!IsDigit(ch)) {
            return ""
        }
    }
    if (let Some(parsed) <- Stoll(decimal)) {
        var num = parsed - 1
        if (num < 0) {
            return MANGLE_WILDCARD_PREFIX
        }
        var base62 = if (num > 0) { "" } else { "0" }
        while (num > 0) {
            let idx = num % base62Chars.size
            base62 += base62Chars[idx..idx + 1]
            num /= base62Chars.size
        }
        return base62 + MANGLE_WILDCARD_PREFIX
    }
    return ""
}

public func MangleFilePrivate(decl: Decl): String {
    if (let Some(file) <- decl.curFile) {
        let filenameLen = file.fileName.size
        let cjExtLen: Int64 = 3
        let maxLen: Int64 = 16
        if (filenameLen <= maxLen + cjExtLen) {
            let nameWithoutExt = if (filenameLen >= cjExtLen) {
                file.fileName[0..filenameLen - cjExtLen]
            } else {
                file.fileName
            }
            return MangleName(MANGLE_DOLLAR_PREFIX + nameWithoutExt)
        }
        return MangleName(ToHex(file.fileHash))
    }
    throw IllegalArgumentException("Private declaration has no current file.")
}

public func ToHex(value: UInt64): String {
    let hexChars = "0123456789ABCDEF"
    var current = value
    var out = ""
    if (current == 0u64) {
        out = "00"
    } else {
        while (current > 0u64) {
            let idx = Int64(current % 16u64)
            out = hexChars[idx..idx + 1] + out
            current /= 16u64
        }
        if (out.size < 2) {
            out = "0" + out
        }
    }
    return MANGLE_DOLLAR_PREFIX + out
}
