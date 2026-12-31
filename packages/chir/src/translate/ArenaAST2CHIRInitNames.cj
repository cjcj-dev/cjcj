package cjcj::chir.translate

import cjcj::chir.*
import std.collection.*
import cjcj::ast.ASTKindName
import cjcj::ast.EnumPattern as AstEnumPattern
import cjcj::ast.File as AstFile
import cjcj::ast.Package as AstPackage
import cjcj::ast.Pattern as AstPattern
import cjcj::ast.TuplePattern as AstTuplePattern
import cjcj::ast.VarDecl as AstVarDecl
import cjcj::ast.VarPattern as AstVarPattern
import cjcj::ast.VarWithPatternDecl as AstVarWithPatternDecl
import cjcj::ast.WildcardPattern as AstWildcardPattern

let ARENA_MANGLE_CANGJIE_PREFIX: String = "_C"
let ARENA_MANGLE_SUFFIX: String = "E"
private let ARENA_MANGLE_NESTED_PREFIX: String = "N"
private let ARENA_MANGLE_GLOBAL_PACKAGE_INIT_PREFIX: String = "GP"
let ARENA_MANGLE_GLOBAL_VARIABLE_INIT_PREFIX: String = "GV"
// Mirrors include/cangjie/Mangle/MangleUtils.h:22-36 for CHIR-local faithful init names.
private let ARENA_MANGLE_GLOBAL_FILE_INIT_PREFIX: String = "GF"
private let ARENA_MANGLE_FILE_ID_PREFIX: String = "U"
let ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX: String = "H"
let ARENA_MANGLE_VOID_TY_SUFFIX: String = "v"
private let ARENA_SPECIAL_NAME_FOR_INIT_FUNCTION: String = "ii"
private let ARENA_SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION: String = "il"
private let ARENA_SPECIAL_NAME_FOR_IMPORTS_INIT_FUNCTION: String = "fi"
private let ARENA_SPECIAL_NAME_FOR_LITERAL_IMPORTS_INIT_FUNCTION: String = "fl"
private let ARENA_GV_INIT_WILDCARD_PATTERN: String = "wildcard_pattern_"

func ArenaStartsWith(value: String, prefix: String): Bool {
    return value.size >= prefix.size && value[0..prefix.size] == prefix
}

private func ArenaEndsWith(value: String, suffix: String): Bool {
    return value.size >= suffix.size && value[value.size - suffix.size..] == suffix
}

private func ArenaIsDigit(ch: Byte): Bool {
    return ch >= b'0' && ch <= b'9'
}

private func ArenaIsAlpha(ch: Byte): Bool {
    return (ch >= b'a' && ch <= b'z') || (ch >= b'A' && ch <= b'Z')
}

// Mirrors BaseMangler::HashToBase62/IsHashable/FileNameWithoutExtension
// in src/Mangle/BaseMangler.cpp:1210-1241.
@OverflowWrapping
private func ArenaFnv1aHash(str: String): UInt64 {
    var hash: UInt64 = 14695981039346656037u64
    for (ch in str.toArray()) {
        hash = (hash ^ UInt64(ch)) * 1099511628211u64
    }
    return hash
}

private func ArenaToBase62(value: UInt64): String {
    let base62Chars = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
    var current = value
    var result = ""
    while (current > 0u64) {
        let idx = Int64(current % UInt64(base62Chars.size))
        result += base62Chars[idx..idx + 1]
        current /= UInt64(base62Chars.size)
    }
    let length: Int64 = 13
    while (result.size < length) {
        result += "0"
    }
    var reversed = ""
    var idx = result.size - 1
    while (idx >= 0) {
        reversed += result[idx..idx + 1]
        idx--
    }
    return if (reversed.size > length) { reversed[0..length] } else { reversed }
}

private func ArenaHashToBase62(input: String): String {
    return ArenaToBase62(ArenaFnv1aHash(input))
}

private func ArenaFileNameWithoutExtension(fileName: String): String {
    if (fileName.size > 3 && ArenaEndsWith(fileName, ".cj")) {
        return fileName[0..fileName.size - 3]
    }
    return fileName
}

private func ArenaIsHashableFileName(fileName: String): Bool {
    let nameWithoutExt = ArenaFileNameWithoutExtension(fileName)
    if (nameWithoutExt.size > 12) {
        return true
    }
    for (ch in nameWithoutExt.toArray()) {
        if (!(ArenaIsAlpha(ch) || ArenaIsDigit(ch) || ch == b'.' || ch == b'_' || ch == b'-')) {
            return true
        }
    }
    return false
}

extend ArenaAST2CHIR {
    func DirectImportedPackages(): ArrayList<AstPackage> {
        return directImportedPackages
    }

    func PackageInitFuncName(pkgName: String, suffix: String): String {
        let specialName = if (suffix == "_literal") {
            ARENA_SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION
        } else if (suffix == "_importsInit") {
            ARENA_SPECIAL_NAME_FOR_IMPORTS_INIT_FUNCTION
        } else if (suffix == "_literal_importsInit") {
            ARENA_SPECIAL_NAME_FOR_LITERAL_IMPORTS_INIT_FUNCTION
        } else {
            ARENA_SPECIAL_NAME_FOR_INIT_FUNCTION
        }
        return ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_GLOBAL_PACKAGE_INIT_PREFIX +
            FaithfulOptPackageName(pkgName) + specialName + ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX +
            ARENA_MANGLE_VOID_TY_SUFFIX
    }

    private func FaithfulOptPackageName(pkgName: String): String {
        if (let Some(shortName) <- FaithfulStdPackageMangle(pkgName)) {
            return shortName
        }
        return "${pkgName.size}${pkgName}"
    }

    // CHIR cannot import the mangle package here because mangle already depends on CHIR.
    private func FaithfulStdPackageMangle(pkgName: String): Option<String> {
        return match (pkgName) {
            case "std.ad" => "aa"
            case "std.sync" => "ab"
            case "std.collection" => "ac"
            case "std.deriving" => "ad"
            case "std.database" => "ae"
            case "std.net" => "af"
            case "std.chirad" => "ag"
            case "std.io" => "ah"
            case "std.convert" => "ai"
            case "std.ffi" => "aj"
            case "std.argopt" => "ak"
            case "std.objectpool" => "al"
            case "std.reflect" => "am"
            case "std.fs" => "an"
            case "std.runtime" => "ao"
            case "std.overflow" => "ap"
            case "std.unittest" => "aq"
            case "std.binary" => "ar"
            case "std.unicode" => "as"
            case "std.core" => "at"
            case "std.console" => "au"
            case "std.random" => "av"
            case "std.sort" => "aw"
            case "std.ast" => "ax"
            case "std.env" => "ay"
            case "std.process" => "ba"
            case "std.time" => "bb"
            case "std.regex" => "bc"
            case "std.posix" => "bd"
            case "std.crypto" => "be"
            case "std.ref" => "bf"
            case "std.math" => "bg"
            case "std.collection.concurrent" => "bh"
            case "std.collection.concurrent.native" => "bi"
            case "std.deriving.impl" => "bj"
            case "std.deriving.builtins" => "bk"
            case "std.deriving.api" => "bl"
            case "std.deriving.resolve" => "bm"
            case "std.database.sql" => "bn"
            case "std.net.native" => "bo"
            case "std.convert.native" => "bq"
            case "std.objectpool.native" => "bs"
            case "std.fs.native" => "bt"
            case "std.runtime.native" => "bu"
            case "std.unittest.mock" => "bv"
            case "std.unittest.testmacro" => "bw"
            case "std.unittest.prop_test" => "bx"
            case "std.unittest.common" => "by"
            case "std.unittest.native" => "ca"
            case "std.unittest.diff" => "cb"
            case "std.unittest.mock.mockmacro" => "cc"
            case "std.unittest.mock.internal" => "cd"
            case "std.core.native" => "ce"
            case "std.random.native" => "cf"
            case "std.ast.native" => "cg"
            case "std.env.native" => "ch"
            case "std.process.native" => "ci"
            case "std.time.native" => "cj"
            case "std.regex.native" => "ck"
            case "std.posix.native" => "cl"
            case "std.crypto.digest" => "cm"
            case "std.crypto.cipher" => "cn"
            case "std.math.numeric" => "co"
            case "std.math.native" => "cp"
            case "std.math.numeric.native" => "cq"
            case "std.concurrent" => "cr"
            case "std.interop.arkts" => "cs"
            case _ => None
        }
    }

    func GetFileInitFuncName(file: AstFile, suffix: String): String {
        let specialName = if (suffix.isEmpty()) {
            ARENA_SPECIAL_NAME_FOR_INIT_FUNCTION
        } else {
            ARENA_SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION
        }
        let fileId = if (ArenaIsHashableFileName(file.fileName)) {
            ArenaHashToBase62(file.fileName)
        } else {
            ArenaFileNameWithoutExtension(file.fileName) + "$"
        }
        return ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_GLOBAL_FILE_INIT_PREFIX +
            FaithfulOptPackageName(FileOwnerPackageName(file)) + ARENA_MANGLE_FILE_ID_PREFIX + fileId +
            specialName + ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX + ARENA_MANGLE_VOID_TY_SUFFIX
    }

    func FileOwnerPackageName(file: AstFile): String {
        if (let Some(pkg) <- file.curPackage) {
            return pkg.fullPackageName
        }
        return arena.name
    }

    func GlobalVarInitFuncName(varDecl: AstVarDecl): String {
        return GlobalVarInitFuncNameFromMangledName(varDecl.mangledName)
    }

    func GlobalVarWithPatternInitFuncName(decl: AstVarWithPatternDecl): String {
        return GlobalVarInitFuncNameFromMangledName(decl.mangledName)
    }

    private func GlobalVarInitFuncNameFromMangledName(mangledName: String): String {
        let prefix = ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_NESTED_PREFIX
        if (!ArenaStartsWith(mangledName, prefix) || !ArenaEndsWith(mangledName, ARENA_MANGLE_SUFFIX) ||
            mangledName.size <= prefix.size + ARENA_MANGLE_SUFFIX.size) {
            throw IllegalArgumentException("faithful AST2CHIR global var init requires nested mangled name: " +
                mangledName)
        }
        return ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_GLOBAL_VARIABLE_INIT_PREFIX +
            mangledName[prefix.size..mangledName.size - ARENA_MANGLE_SUFFIX.size] +
            ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX + ARENA_MANGLE_VOID_TY_SUFFIX
    }

    func GlobalVarWithPatternInitSrcName(decl: AstVarWithPatternDecl): String {
        let pattern = RequirePattern(decl.irrefutablePattern, "global var-with-pattern pattern")
        if (pattern is AstTuplePattern) {
            return GVInitFuncNameForName("tuple_pattern", declarations.EffectivePackageName(decl)) + FlattenPatternName(pattern)
        }
        if (pattern is AstEnumPattern) {
            return GVInitFuncNameForName("enum_pattern", declarations.EffectivePackageName(decl)) + FlattenPatternName(pattern)
        }
        if (pattern is AstWildcardPattern) {
            return GVInitFuncNameForName(ARENA_GV_INIT_WILDCARD_PATTERN + pattern.begin.line.toString() + "_" +
                pattern.begin.column.toString(), declarations.EffectivePackageName(decl))
        }
        throw IllegalArgumentException(
            "faithful AST2CHIR unsupported global var-with-pattern: ${ASTKindName(pattern.astKind)}")
    }

    private func GVInitFuncNameForName(gvName: String, pkgName: String): String {
        return ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_GLOBAL_VARIABLE_INIT_PREFIX +
            FaithfulOptPackageName(pkgName) + declarations.FaithfulMangleName(gvName) + ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX +
            ARENA_MANGLE_VOID_TY_SUFFIX
    }

    private func FlattenPatternName(pattern: AstPattern): String {
        if (let Some(varPattern) <- (pattern as AstVarPattern)) {
            let varDecl = varPattern.varDecl ??
                throw IllegalStateException("faithful AST2CHIR var pattern has no VarDecl")
            return ":" + varDecl.identifier.Val()
        }
        if (let Some(tuplePattern) <- (pattern as AstTuplePattern)) {
            var out = ""
            for (subPattern in tuplePattern.patterns) {
                out += FlattenPatternName(subPattern)
            }
            return out
        }
        if (let Some(enumPattern) <- (pattern as AstEnumPattern)) {
            var out = ""
            for (subPattern in enumPattern.patterns) {
                out += FlattenPatternName(subPattern)
            }
            return out
        }
        if (pattern is AstWildcardPattern) {
            return ":_"
        }
        return ""
    }
}
