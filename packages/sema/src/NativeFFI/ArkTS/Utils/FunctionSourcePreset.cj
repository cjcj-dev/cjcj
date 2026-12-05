// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.Utils

import cjcj::basic.StringConvertor
import cjcj::ast.Node

public let ARKTS_GENERATED_PREFIX = "__cj_arkts_"
public let ARKTS_PLACEHOLDER_NAME = "__name__"
public let ARKTS_PLACEHOLDER_MODULE = "__module__"
public let ARKTS_PLACEHOLDER_NAMESPACE = "__namespace_"
public let ARKTS_PLACEHOLDER_ARGUMENT = "__argument_"
public let ARKTS_PLACEHOLDER_CLASS = "__class_name__"
public let ARKTS_PLACEHOLDER_MEMBER = "__member_name__"
public let ARKTS_WRAPPER_ENTRY = "__generated"
public let ARKTS_CONTEXT_CURRENT = "__cj_arkts_current"
public let ARKTS_INTEROP_PACKAGE = "ark_interop"
public let ARKTS_CONTEXT_ABI_PACKAGE = "cj_arkts_context_v1"
public let ARKTS_INTEROP_FULL_PACKAGE = "ohos.ark_interop"
public let ARKTS_CONTEXT_ABI_FULL_PACKAGE = ARKTS_CONTEXT_ABI_PACKAGE
public let ARKTS_PRESET_PACKAGE = "std.interop.arkts"
public let ARKTS_CONVERSION_EXCEPTION = "ExternConversionException"
public let ARKTS_RUNTIME_EXCEPTION = "ForeignRuntimeException"
public let ARKTS_CORE_PACKAGE = "std.core"
public let ARKTS_CONVERSION_ALIAS = "__cj_arkts_extern_conversion"
public let ARKTS_BUSINESS_EXCEPTION = "BusinessException"
public let ARKTS_LANGUAGE_PACKAGE = "arkts.lang"
public let ARKTS_BUSINESS_EXCEPTION_PACKAGE = "ohos.business_exception"
public let ARKTS_LIBRARY_EXTERNAL_ERROR = "34300002"
public let ARKTS_LIBRARY_ARKTS_THROW = "0"
public let ARKTS_PLACEHOLDER_LITERAL_PREFIX = "__cj_arkts_literal__"
public let ARKTS_SELF = "__cj_arkts_self"
public let ARKTS_CLASS_REF_FIELD = "__cj_arkts_ref"
public let ARKTS_CLASS_REF_ACCESSOR = "__cj_arkts_ref_value"
public let ARKTS_CLASS_CTOR_PARAM = "__cj_arkts_ref"
public let ARKTS_NO_REST: Int64 = -1
public let ARKTS_DERIVE_OPTIONAL: Int64 = -1

public enum ArkTSReceiverKind <: Equatable<ArkTSReceiverKind> {
    | MODULE | GLOBAL

    public func ordinal(): Int64 {
        match (this) {
            case MODULE => 0
            case GLOBAL => 1
        }
    }
    public operator func ==(other: ArkTSReceiverKind): Bool { ordinal() == other.ordinal() }
    public operator func !=(other: ArkTSReceiverKind): Bool { !(this == other) }
}

public enum ArkTSMemberReceiver <: Equatable<ArkTSMemberReceiver> {
    | INSTANCE | STATIC

    public func ordinal(): Int64 {
        match (this) {
            case INSTANCE => 0
            case STATIC => 1
        }
    }
    public operator func ==(other: ArkTSMemberReceiver): Bool { ordinal() == other.ordinal() }
    public operator func !=(other: ArkTSMemberReceiver): Bool { !(this == other) }
}

public enum ArkTSConstructorForm <: Equatable<ArkTSConstructorForm> {
    | DIRECT | SUPER_THUNK

    public func ordinal(): Int64 {
        match (this) {
            case DIRECT => 0
            case SUPER_THUNK => 1
        }
    }
    public operator func ==(other: ArkTSConstructorForm): Bool { ordinal() == other.ordinal() }
    public operator func !=(other: ArkTSConstructorForm): Bool { !(this == other) }
}

public enum ArkTSEnumValueKind <: Equatable<ArkTSEnumValueKind> {
    | NUMBER | STRING | BOOLEAN | PAYLOAD

    public func ordinal(): Int64 {
        match (this) {
            case NUMBER => 0
            case STRING => 1
            case BOOLEAN => 2
            case PAYLOAD => 3
        }
    }
    public operator func ==(other: ArkTSEnumValueKind): Bool { ordinal() == other.ordinal() }
    public operator func !=(other: ArkTSEnumValueKind): Bool { !(this == other) }
}

public enum ArkTSOptionProblem <: Equatable<ArkTSOptionProblem> {
    | NONE | NON_LITERAL | UNKNOWN_NAME | DUPLICATE | ILL_FORMED_NAMESPACE | ILL_FORMED_VALUE

    public func ordinal(): Int64 {
        match (this) {
            case NONE => 0
            case NON_LITERAL => 1
            case UNKNOWN_NAME => 2
            case DUPLICATE => 3
            case ILL_FORMED_NAMESPACE => 4
            case ILL_FORMED_VALUE => 5
        }
    }
    public operator func ==(other: ArkTSOptionProblem): Bool { ordinal() == other.ordinal() }
    public operator func !=(other: ArkTSOptionProblem): Bool { !(this == other) }
}

public class ArkTSOptionStatus {
    public var problem = ArkTSOptionProblem.NONE
    public var option = ""
    public var at: Option<Node> = None
}


public func ArkTSScalarToJS(typeName: String, context: String, argument: String): String {
    if (typeName == "Unit") {
        return context + ".undefined().toJSValue()"
    }
    var method = "number"
    var value = argument
    if (typeName == "String") {
        method = "string"
    } else if (typeName == "Bool") {
        method = "boolean"
    } else if (typeName == "Int64" || typeName == "BigInt") {
        method = "bigint"
    } else if (typeName == "Rune") {
        value = "Float64(UInt32(" + argument + "))"
    } else if (typeName != "Float64") {
        value = "Float64(" + argument + ")"
    }
    return context + "." + method + "(" + value + ").toJSValue()"
}

public func ArkTSValueDescription(value: String): String {
    return "(if (" + value + ".isNull()) { \"null\" } else if (" + value + ".isUndefined()) { \"undefined\" } " +
        "else if (" + value + ".isBoolean()) { " + value + ".toBoolean().toString() } else if (" + value +
        ".isString()) { " + value + ".asString().toString() } else { \"object\" })"
}

public func ArkTSConversionThrow(reason: String, indent: String, gotExpr: String): String {
    var argument = "\"" + StringConvertor.RecoverForArkTSSource(reason) + "\""
    if (!gotExpr.isEmpty()) {
        argument += " + \", got \" + " + gotExpr
    }
    return indent + "throw " + ARKTS_CONVERSION_EXCEPTION + "(" + argument + ")\n"
}

public func ArkTSLiteral(text: String): String {
    return "\"" + text + "\""
}

public func ArkTSUserStringSpelling(value: String): String {
    var escaped = StringConvertor.RecoverForArkTSSource(value)
    if (escaped.startsWith(ARKTS_PLACEHOLDER_LITERAL_PREFIX)) {
        escaped = "\\u{5f}" + escaped[1..]
    }
    return escaped
}

public func ArkTSPlaceholderLiteralImpl(text: String): String {
    return ArkTSLiteral(ARKTS_PLACEHOLDER_LITERAL_PREFIX + text)
}

public func ArkTSFailureContext(kind: String, name: String): String {
    return ArkTSLiteral("ArkTS foreign " + kind + " '") + " + " + name + " + " + ArkTSLiteral("'")
}

public func ArkTSMemberFailureContext(kind: String, owner: String, member: String): String {
    return ArkTSLiteral("ArkTS foreign " + kind + " '") + " + " + owner + " + " + ArkTSLiteral("' member '") + " + " +
        member + " + " + ArkTSLiteral("' in module '") + " + " + ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_MODULE) +
        " + " + ArkTSLiteral("'")
}

public func ArkTSFailureLocator(globalReceiver: Bool): String {
    if (globalReceiver) {
        return ArkTSLiteral("the global object")
    }
    return ArkTSLiteral("module '") + " + " + ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_MODULE) + " + " +
        ArkTSLiteral("'")
}

public func ArkTSRuntimeThrow(messageExpr: String, indent: String): String {
    return indent + "throw " + ARKTS_RUNTIME_EXCEPTION + "(" + messageExpr + ")\n"
}

public func ArkTSNamespaceSegment(index: Int64): String {
    return ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_NAMESPACE + index.toString() + "__")
}

public func ArkTSNamespacePath(begin: Int64, end: Int64): String {
    var path = ""
    for (i in begin..end) {
        if (i != begin) {
            path += " + " + ArkTSLiteral(".")
        }
        path += " + " + ArkTSNamespaceSegment(i)
    }
    return path
}

public func ArkTSNamespaceGuard(receiver: String, value: String, next: String, index: Int64, context: String,
    globalReceiver: Bool, indent: String): String {
    let segment = ArkTSNamespaceSegment
    let path = ArkTSNamespacePath(0, index + 1)
    let message = context + " + " + ArkTSLiteral(": ") + " + " + ArkTSFailureLocator(globalReceiver) +
        " + " + ArkTSLiteral(" has no namespace '") + path + " + " + ArkTSLiteral("'")
    return indent + "let " + value + " = " + receiver + ".getProperty(" + segment(index) + ")\n" + indent + "if (" +
        value + ".isUndefined()) {\n" + ArkTSRuntimeThrow(message, indent + "    ") + indent + "}\n" + indent +
        "let " + next + " = " + value + ".asObject()\n"
}

public func ArkTSExportGuard(receiver: String, target: String, name: String, context: String,
    globalReceiver: Bool, indent: String, namespaceDepth: Int64, error: String, undefinedIsMissing: Bool): String {
    var message = context + " + " + ArkTSLiteral(": ") + " + " + ArkTSFailureLocator(globalReceiver) +
        " + " + ArkTSLiteral(" has no export '") + " + " + name + " + " + ArkTSLiteral("'")
    if (namespaceDepth > 0) {
        message += " + " + ArkTSLiteral(" in namespace '") + ArkTSNamespacePath(0, namespaceDepth) + " + " +
            ArkTSLiteral("'")
    }
    var read = receiver + ".getProperty(" + name + ")"
    if (!error.isEmpty()) {
        read = ArkTSCallTranslation(read, context, error, indent)
    }
    var conditionCode = indent + "let " + target + " = " + read + "\n"
    if (undefinedIsMissing) {
        conditionCode += indent + "if (" + target + ".isUndefined()) {\n" + ArkTSRuntimeThrow(message, indent + "    ") +
            indent + "}\n"
    }
    return conditionCode
}

public func ArkTSMemberGuard(receiver: String, target: String, member: String, context: String, indent: String): String {
    let message = context + " + " + ArkTSLiteral(" does not exist")
    return indent + "let " + target + " = " + receiver + ".getProperty(" + member + ")\n" + indent + "if (" + target +
        ".isUndefined()) {\n" + ArkTSRuntimeThrow(message, indent + "    ") + indent + "}\n"
}

public func ArkTSCallableGuard(target: String, context: String, reason: String, indent: String): String {
    return indent + "if (!" + target + ".isFunction()) {\n" +
        ArkTSRuntimeThrow(context + " + " + ArkTSLiteral(reason), indent + "    ") + indent + "}\n"
}

public func ArkTSCallTranslation(callExpr: String, context: String, error: String, indent: String): String {
    let message = context + " + " + ArkTSLiteral(" failed: ") + " + " + error + ".toString()"
    return "try {\n" + indent + "    " + callExpr + "\n" + indent + "} catch (" + error + ": " +
        ARKTS_BUSINESS_EXCEPTION + ") {\n" + indent + "    if (" + error + ".code != " + ARKTS_LIBRARY_EXTERNAL_ERROR +
        " && " + error + ".code != " + ARKTS_LIBRARY_ARKTS_THROW + ") {\n" + indent + "        throw " + error + "\n" +
        indent + "    }\n" + ArkTSRuntimeThrow(message, indent + "    ") + indent + "}"
}

public func ArkTSNarrowBounds(typeName: String): Option<(String, String)> {
    match (typeName) {
        case "Int8" => ("-128.0", "127.0")
        case "Int16" => ("-32768.0", "32767.0")
        case "Int32" => ("-2147483648.0", "2147483647.0")
        case "UInt8" => ("0.0", "255.0")
        case "UInt16" => ("0.0", "65535.0")
        case "UInt32" => ("0.0", "4294967295.0")
        case _ => None
    }
}

public func ArkTSFloatBounds(typeName: String): Option<(String, String)> {
    match (typeName) {
        case "Float16" => ("-65504.0", "65504.0")
        case "Float32" => ("-3.4028234663852886e38", "3.4028234663852886e38")
        case _ => None
    }
}

public func ArkTSConversionThrow(reason: String, indent: String): String {
    return ArkTSConversionThrow(reason, indent, "")
}

public func ArkTSExportGuard(receiver: String, target: String, name: String, context: String,
    globalReceiver: Bool, indent: String, namespaceDepth: Int64, error!: String = ""): String {
    return ArkTSExportGuard(receiver, target, name, context, globalReceiver, indent, namespaceDepth, error, true)
}
