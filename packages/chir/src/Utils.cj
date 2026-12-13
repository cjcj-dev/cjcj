package cjcj::chir

import cjcj::ast.IsExternalForeign

import std.collection.*
import cjcj::ast.ASTKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.MakeRange as BasicMakeRange
import cjcj::basic.Position as BasicPosition
import cjcj::basic.Range as BasicRange
import cjcj::utils.{CJC_ABORT, FileUtil}

// C++: CHIR/Utils/Utils.h:119.
public let GV_PKG_INIT_ONCE_FLAG: String = "$has_applied_pkg_init_func"

public func GetNameOfDefinedPackage(funcDecl: AstFuncDecl): String {
    if (let Some(outerDecl) <- funcDecl.outerDecl) {
        if (let Some(genericDecl) <- outerDecl.genericDecl) {
            return genericDecl.fullPackageName
        }
    }
    if (let Some(genericDecl) <- funcDecl.genericDecl) {
        return genericDecl.fullPackageName
    }
    return funcDecl.fullPackageName
}

public func ToPosInfo(loc: DebugLocation, isPrintFileName!: Bool = false): String {
    let beginPos = loc.GetBeginPos()
    let fileName = if (isPrintFileName) { FileUtil.GetFileName(loc.GetAbsPath()) + "," } else { "" }
    return " at [" + fileName + beginPos.line.toString() + "," + beginPos.column.toString() + "]"
}

public func ToPosition(loc: DebugLocation): BasicPosition {
    let begin = loc.GetBeginPos()
    return BasicPosition(UInt64(loc.GetFileID()), Int64(begin.line), Int64(begin.column))
}

public func ToRange(loc: DebugLocation): BasicRange {
    let begin = loc.GetBeginPos()
    let end = loc.GetEndPos()
    let beginPos = BasicPosition(UInt64(loc.GetFileID()), Int64(begin.line), Int64(begin.column))
    let endPos = BasicPosition(UInt64(loc.GetFileID()), Int64(end.line), Int64(end.column))
    return BasicMakeRange(beginPos, endPos)
}

public func ToRangeIfNotZero(loc: DebugLocation): (Bool, BasicRange) {
    let begin = loc.GetBeginPos()
    let end = loc.GetEndPos()
    let beginPos = BasicPosition(UInt64(loc.GetFileID()), Int64(begin.line), Int64(begin.column))
    let endPos = BasicPosition(UInt64(loc.GetFileID()), Int64(end.line), Int64(end.column))
    let range = BasicMakeRange(beginPos, endPos)
    if (!beginPos.IsZero() && !endPos.IsZero()) {
        return (true, range)
    }
    return (false, range)
}

public func IsCrossPackage(pos: BasicPosition, currentPackage: String, diag: BasicDiagnosticEngine): Bool {
    let source = diag.GetSourceManager().GetSource(pos.fileID)
    if (let Some(packageName) <- source.packageName) {
        if (currentPackage != packageName) {
            return true
        }
    }
    return false
}

// Managed class constructors forward the receiver returned by Object.init.
// Foreign entry points and value-type constructors retain their own ABI.
public func ConstructorReturnsReceiver(decl: AstFuncDecl): Bool {
    if (!decl.TestAttr(AstAttribute.CONSTRUCTOR) ||
        decl.TestAttr(AstAttribute.STATIC) || IsExternalForeign(decl)) {
        return false
    }
    let owner = decl.outerDecl ?? return false
    return owner.astKind == ASTKind.CLASS_DECL
}

public func GetMethodIdxInAutoEnvObject(methodName: String): UInt64 {
    var methodIdx = 0u64
    if (methodName == "$GenericVirtualFunc") {
        methodIdx = 0u64
    } else if (methodName == "$InstVirtualFunc") {
        methodIdx = 1u64
    } else {
        CJC_ABORT()
    }
    return methodIdx
}

public func JoinStrings(values: ArrayList<String>, delimiter: String): String {
    var out = ""
    var idx: Int64 = 0
    while (idx < values.size) {
        if (idx > 0) {
            out += delimiter
        }
        out += values[idx]
        idx++
    }
    return out
}
