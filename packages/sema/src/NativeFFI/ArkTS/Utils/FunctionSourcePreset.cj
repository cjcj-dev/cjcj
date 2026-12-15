// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.Utils

import std.collection.{ArrayList, HashMap}
import cjcj::ast.*
import cjcj::basic.Position

public let ARKTS_GENERATED_PREFIX = "__cj_arkts_"
public let ARKTS_CONTEXT_CURRENT = "__cj_arkts_current"
public let ARKTS_INTEROP_PACKAGE = "ark_interop"
public let ARKTS_CONTEXT_ABI_PACKAGE = "cj_arkts_context_v1"
public let ARKTS_INTEROP_FULL_PACKAGE = "ohos.ark_interop"
public let ARKTS_CONTEXT_ABI_FULL_PACKAGE = ARKTS_CONTEXT_ABI_PACKAGE
public let ARKTS_CONVERSION_EXCEPTION = "ExternConversionException"
public let ARKTS_RUNTIME_EXCEPTION = "ForeignRuntimeException"
public let ARKTS_CORE_PACKAGE = "std.core"
public let ARKTS_CONVERSION_ALIAS = "__cj_arkts_extern_conversion"
public let ARKTS_BUSINESS_EXCEPTION = "BusinessException"
public let ARKTS_LANGUAGE_PACKAGE = "arkts.lang"
public let ARKTS_BUSINESS_EXCEPTION_PACKAGE = "ohos.business_exception"
public let ARKTS_LIBRARY_EXTERNAL_ERROR = "34300002"
public let ARKTS_LIBRARY_ARKTS_THROW = "0"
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

public class ArkTSWrapperBindings {
    public var moduleName: String
    public var exportName: String
    public var className: String
    public var memberName: String
    public var namespaces: Array<String>
    public var params: ArrayList<FuncParam>
    public var owner: Option<Decl>
    public var variableGetter: Bool
    public var argPos: Position
    public let typeRefs = HashMap<Node, Decl>()

    public init(moduleName!: String = "", exportName!: String = "", className!: String = "",
        memberName!: String = "", namespaces!: Array<String> = [],
        params!: ArrayList<FuncParam> = ArrayList<FuncParam>(),
        owner!: Option<Decl> = None, variableGetter!: Bool = false,
        argPos!: Position = INVALID_POSITION) {
        this.moduleName = moduleName
        this.exportName = exportName
        this.className = className
        this.memberName = memberName
        this.namespaces = namespaces
        this.params = params
        this.owner = owner
        this.variableGetter = variableGetter
        this.argPos = argPos
    }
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
