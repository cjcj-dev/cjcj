// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.Utils

import std.collection.*
import cjcj::ast.*
import cjcj::basic.StringConvertor
import cjcj::basic.{DiagnosticEngine, DiagKindRefactor}
import cjcj::ast.AnnotationKind as ArkTSAnnotation

private let ARKTS_JS_CONTEXT = ARKTS_INTEROP_PACKAGE + ".JSContext"
private let ARKTS_JS_VALUE = ARKTS_INTEROP_PACKAGE + ".JSValue"
private let ARKTS_OPTION = "Option"
private let ARKTS_MISMATCH = "ArkTS type mismatch: "
private let ARKTS_INVALID = "ArkTS value invalid: "
private let ARKTS_NEVER_EXCEPTION = ARKTS_RUNTIME_EXCEPTION
private let ARKTS_NEVER_MESSAGE = "ArkTS never function returned"

private class ArkTSEmitted {
    public var pre = ""
    public var expr = ""
}

private class EnumDispatch {
    public var dispatch = "("
    public var kindList = ""
    public var firstGuard = true
    public var shadowed = false
}

private class ArkTSValueEmitter {
    public let prefix: String
    public var code = ""
    public var classRefs: Option<HashMap<String, Decl>> = None
    public var broken = false
    private let nextLocal = HashMap<String, Int64>()
    public init(prefix: String) { this.prefix = prefix }

    public func Fresh(role: String): String {
        let i = nextLocal.get(role) ?? 0
        nextLocal[role] = i + 1
        return prefix + role + "_" + i.toString()
    }

    func TypeName(desc: ArkTSTypeDesc): String {
        return ArkTSTypeDescName(desc, reference: { refDesc =>
            if (let Some(decl) <- refDesc.reference && let Some(refs) <- classRefs) {
                let slot = Fresh("type")
                refs[slot] = decl
                return slot
            }
            return ""
        })
    }
    public func ToJS(desc: ArkTSTypeDesc, source: String, ctx: String, indent: String): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        if (desc.kind == ArkTSTypeKind.SCALAR) {
            return ToJSScalar(desc, source, ctx, indent)
        }
        if (desc.kind == ArkTSTypeKind.OPTIONAL) {
            return ToJSOptional(desc, source, ctx, indent)
        }
        if (desc.kind == ArkTSTypeKind.REFERENCE) {
            emitted.expr = "(" + source + ")." + ARKTS_CLASS_REF_ACCESSOR + "().toJSValue()"
            return emitted
        }
        if (desc.kind == ArkTSTypeKind.ENUM) {
            return ToJSEnum(desc, source, ctx, indent)
        }
        if (desc.kind == ArkTSTypeKind.ARRAY_COPY) {
            return ToJSArrayCopy(desc, source, ctx, indent)
        }
        if (desc.kind == ArkTSTypeKind.TUPLE) {
            return ToJSTuple(desc, source, ctx, indent)
        }
        return emitted
    }

    func ToJSScalar(desc: ArkTSTypeDesc, source: String, ctx: String, indent: String): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        if (desc.scalar == "UInt64") {
            let big = Fresh("bigint")
            emitted.pre = indent + "let " + big + " = BigInt(" + source + ")\n"
            emitted.expr = ctx + ".bigint(" + big + ").toJSValue()"
            return emitted
        }
        emitted.expr = ArkTSScalarToJS(desc.scalar, ctx, source)
        return emitted
    }

    func ToJSOptional(desc: ArkTSTypeDesc, source: String, ctx: String, indent: String): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        let bound = Fresh("some")
        let inner = ToJS(desc.elements[0], bound, ctx, indent + "        ")
        emitted.expr = "match (" + source + ") {\n" + indent + "    case " + ARKTS_OPTION + ".Some(" + bound +
            ") =>\n" + inner.pre + indent + "        " + inner.expr + "\n" + indent + "    case " + ARKTS_OPTION +
            ".None => " + ctx + ".undefined().toJSValue()\n" + indent + "}"
        return emitted
    }

    func ToJSEnum(desc: ArkTSTypeDesc, source: String, ctx: String, indent: String): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        if (desc.reference.isNone() || classRefs.isNone() || desc.enumMembers.isEmpty()) {
            return emitted
        }
        let slot = Fresh("enum")
        classRefs.getOrThrow()[slot] = desc.reference.getOrThrow()
        var body = "match (" + source + ") {\n"
        for (member in desc.enumMembers) {
            if (member.kind == ArkTSEnumValueKind.PAYLOAD && !member.payload.isEmpty()) {
                let bound = Fresh("payload")
                let inner = ToJS(member.payload[0], bound, ctx, indent + "        ")
                body += indent + "    case " + slot + "." + member.name + "(" + bound + ") =>\n" + inner.pre +
                    indent + "        " + inner.expr + "\n"
                continue
            }
            var converted = ""
            if (member.kind == ArkTSEnumValueKind.STRING) {
                converted =
                    ctx + ".string(\"" + ArkTSUserStringSpelling(member.value) + "\").toJSValue()"
            } else if (member.kind == ArkTSEnumValueKind.BOOLEAN) {
                converted = ctx + ".boolean(" + member.value + ").toJSValue()"
            } else {
                converted = ctx + ".number(Float64(" + member.value + ")).toJSValue()"
            }
            body += indent + "    case " + slot + "." + member.name + " => " + converted + "\n"
        }
        body += indent + "}"
        emitted.expr = body
        return emitted
    }

    func ToJSArrayCopy(desc: ArkTSTypeDesc, source: String, ctx: String, indent: String): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        let elements = Fresh("elems")
        let index = Fresh("index")
        let item = Fresh("elem")
        let inner = ToJS(desc.elements[0], item, ctx, indent + "    ")
        emitted.pre = indent + "let " + elements + " = Array<" + ARKTS_JS_VALUE + ">(" + source + ".size, { " +
            index + " =>\n" + indent + "    let " + item + " = " + source + "[" + index + "]\n" + inner.pre +
            indent + "    " + inner.expr + "\n" + indent + "})\n"
        emitted.expr = ctx + ".array(" + elements + ").toJSValue()"
        return emitted
    }

    func ToJSTuple(desc: ArkTSTypeDesc, source: String, ctx: String, indent: String): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        let converted = ArrayList<String>()
        for (i in 0..desc.elements.size) {
            let part = Fresh("part")
            let inner = ToJS(desc.elements[i], source + "[" + i.toString() + "]", ctx, indent)
            emitted.pre += inner.pre
            emitted.pre += indent + "let " + part + " = " + inner.expr + "\n"
            converted.add(part)
        }
        emitted.expr = ctx + ".array([" + ArkTSJoin(converted, ", ") + "]).toJSValue()"
        return emitted
    }

    func NullGuard(value: String, typeName: String, indent: String): String {
        return indent + "if (" + value + ".isNull()) {\n" +
            ArkTSConversionThrow(ARKTS_MISMATCH + "null for " + typeName, indent + "    ") + indent +
            "}\n"
    }

    func UndefinedGuard(value: String, typeName: String, indent: String): String {
        return indent + "if (" + value + ".isUndefined()) {\n" +
            ArkTSConversionThrow(ARKTS_MISMATCH + "undefined for " + typeName, indent + "    ") +
            indent + "}\n"
    }

    func KindGuard(value: String, predicate: String, kind: String, typeName: String, indent: String): String {
        return indent + "if (!" + value + "." + predicate + "()) {\n" +
            ArkTSConversionThrow(ARKTS_MISMATCH + "not " + kind + " for " + typeName, indent + "    ",
                ArkTSValueDescription(value)) +
            indent + "}\n"
    }

    public func FromJS(desc: ArkTSTypeDesc, value: String, indent: String, nullablePosition: Bool): ArkTSEmitted {
        match (desc.kind) {
            case k where k == ArkTSTypeKind.SCALAR =>
                return ScalarFromJS(desc.scalar, value, indent, nullablePosition)
            case k where k == ArkTSTypeKind.OPTIONAL =>
                return FromJSOptional(desc, value, indent)
            case k where k == ArkTSTypeKind.REFERENCE =>
                return FromJSReference(desc, value, indent, nullablePosition)
            case k where k == ArkTSTypeKind.ENUM =>
                return FromJSEnum(desc, value, indent, nullablePosition)
            case k where k == ArkTSTypeKind.ARRAY_COPY =>
                return FromJSArrayCopy(desc, value, indent, nullablePosition)
            case k where k == ArkTSTypeKind.TUPLE =>
                return FromJSTuple(desc, value, indent, nullablePosition)
            case _ =>
                return ArkTSEmitted()
        }
    }

    func FromJSOptional(desc: ArkTSTypeDesc, value: String, indent: String): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        let inner = FromJS(desc.elements[0], value, indent + "    ", true)
        emitted.expr = "(if (" + value + ".isNull() || " + value + ".isUndefined()) {\n" + indent + "    " +
            ARKTS_OPTION + ".None\n" + indent + "} else {\n" + inner.pre + indent + "    " + ARKTS_OPTION +
            ".Some(" + inner.expr + ")\n" + indent + "})"
        return emitted
    }

    func FromJSReference(desc: ArkTSTypeDesc, value: String, indent: String, nullablePosition: Bool): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        if (desc.reference.isNone() || classRefs.isNone()) {
            broken = true
            return emitted
        }
        var constructor = desc.reference.getOrThrow()
        if (IsArkTSPreparedInterface(desc.reference.getOrThrow())) {
            if (desc.referenceImpl.isNone()) {
                broken = true
                return emitted
            }
            constructor = desc.referenceImpl.getOrThrow()
        }
        let slot = Fresh("class")
        classRefs.getOrThrow()[slot] = constructor
        if (!nullablePosition) {
            emitted.pre += NullGuard(value, ArkTSTypeDescName(desc), indent)
            emitted.pre += UndefinedGuard(value, ArkTSTypeDescName(desc), indent)
        }
        emitted.pre += KindGuard(value, "isObject", "an object", ArkTSTypeDescName(desc), indent)
        emitted.expr = slot + "(" + value + ".asObject(), ())"
        return emitted
    }

    func EnumThrowInline(reason: String): String {
        return "throw " + ARKTS_CONVERSION_EXCEPTION + "(\"" +
            StringConvertor.RecoverForArkTSSource(reason) + "\")"
    }

    func NoteEnumKindPredicate(kindPredicates: ArrayList<String>, predicate: String): Unit {
        if (predicate.isEmpty() || predicate == "true" || predicate == "false") {
            return
        }
        if (!kindPredicates.contains(predicate)) {
            kindPredicates.add(predicate)
        }
    }

    func EnumScalarPayloadGuard(scalar: String, value: String, kindPredicates: ArrayList<String>): String {
        if (scalar == "String") {
            NoteEnumKindPredicate(kindPredicates, value + ".isString()")
            return value + ".isString()"
        }
        if (scalar == "Bool") {
            NoteEnumKindPredicate(kindPredicates, value + ".isBoolean()")
            return value + ".isBoolean()"
        }
        if (scalar == "Int64" || scalar == "UInt64" || scalar == "BigInt") {
            NoteEnumKindPredicate(kindPredicates, value + ".isBigInt()")
            return value + ".isBigInt()"
        }
        if (scalar == "Unit") {
            return "(" + value + ".isNull() || " + value + ".isUndefined())"
        }
        if (scalar == "Nothing") {
            return "false"
        }
        NoteEnumKindPredicate(kindPredicates, value + ".isNumber()")
        return value + ".isNumber()"
    }

    func EnumNestedEnumGuard(payload: ArkTSTypeDesc, value: String, kindPredicates: ArrayList<String>): String {
        var commonGuard = ""
        for (member in payload.enumMembers) {
            var current = ""
            if (member.kind == ArkTSEnumValueKind.NUMBER) {
                current = value + ".isNumber()"
            } else if (member.kind == ArkTSEnumValueKind.STRING) {
                current = value + ".isString()"
            } else if (member.kind == ArkTSEnumValueKind.BOOLEAN) {
                current = value + ".isBoolean()"
            } else if (member.kind == ArkTSEnumValueKind.PAYLOAD && !member.payload.isEmpty()) {
                current = EnumPayloadGuard(member.payload[0], value, kindPredicates)
            }
            if (current.isEmpty() || current == "true") {
                return "true"
            }
            if (commonGuard.isEmpty()) {
                commonGuard = current
            } else if (commonGuard != current) {
                return "true"
            }
        }
        if (commonGuard.isEmpty()) {
            return "true"
        }
        NoteEnumKindPredicate(kindPredicates, commonGuard)
        return commonGuard
    }

    func EnumPayloadGuard(payload: ArkTSTypeDesc, value: String, kindPredicates: ArrayList<String>): String {
        match (payload.kind) {
            case k where k == ArkTSTypeKind.SCALAR =>
                return EnumScalarPayloadGuard(payload.scalar, value, kindPredicates)
            case k where k == ArkTSTypeKind.REFERENCE =>
                NoteEnumKindPredicate(kindPredicates, value + ".isObject()")
                return value + ".isObject()"
            case k where k == ArkTSTypeKind.ARRAY_COPY || k == ArkTSTypeKind.TUPLE =>
                NoteEnumKindPredicate(kindPredicates, value + ".isArray()")
                return value + ".isArray()"
            case k where k == ArkTSTypeKind.OPTIONAL =>
                if (payload.elements.isEmpty()) {
                    return "true"
                }
                let inner = EnumPayloadGuard(payload.elements[0], value, kindPredicates)
                if (inner == "true") {
                    return "true"
                }
                return "(" + value + ".isNull() || " + value + ".isUndefined() || (" + inner + "))"
            case k where k == ArkTSTypeKind.ENUM =>
                return EnumNestedEnumGuard(payload, value, kindPredicates)
            case _ =>
                return "true"
        }
    }

    func EnumLiteralGuard(member: ArkTSEnumMember, value: String, kindPredicates: ArrayList<String>): String {
        match (member.kind) {
            case ArkTSEnumValueKind.NUMBER =>
                NoteEnumKindPredicate(kindPredicates, value + ".isNumber()")
                return value + ".isNumber() && " + value + ".toNumber() == Float64(" + member.value + ")"
            case ArkTSEnumValueKind.STRING =>
                NoteEnumKindPredicate(kindPredicates, value + ".isString()")
                return value + ".isString() && " + value + ".asString().toString() == \"" +
                    ArkTSUserStringSpelling(member.value) + "\""
            case ArkTSEnumValueKind.BOOLEAN =>
                NoteEnumKindPredicate(kindPredicates, value + ".isBoolean()")
                return value + ".isBoolean() && " + value + ".toBoolean() == " + member.value
            case _ =>
                return ""
        }
    }

    func NoteEnumKindLabel(state: EnumDispatch, label: String): Unit {
        if (state.kindList.contains(label)) {
            return
        }
        if (!state.kindList.isEmpty()) {
            state.kindList += ", "
        }
        state.kindList += label
    }

    func AddEnumBranch(state: EnumDispatch, indent: String, condition: String, body: String): Unit {
        state.dispatch += (if (state.firstGuard) { "if (" } else { " else if (" }) + condition + ") {\n" + body + indent + "}"
        state.firstGuard = false
    }

    func AppendEnumPayloadBranch(member: ArkTSEnumMember, value: String, indent: String, slot: String,
        kindPredicates: ArrayList<String>, state: EnumDispatch): Bool {
        if (member.payload.isEmpty()) {
            return true
        }
        let conditionCode = EnumPayloadGuard(member.payload[0], value, kindPredicates)
        let inner = FromJS(member.payload[0], value, indent + "    ")
        let body = inner.pre + indent + "    " + slot + "." + member.name + "(" + inner.expr + ")\n"
        if (conditionCode == "true") {
            if (state.firstGuard) {
                state.dispatch = "{\n" + body + indent + "}"
            } else {
                state.dispatch += " else {\n" + body + indent + "})"
            }
            state.shadowed = true
            return false
        }
        AddEnumBranch(state, indent, conditionCode, body)
        NoteEnumKindLabel(state, "payload")
        return true
    }

    func FinishEnumDispatch(initial: String, kindPredicates: ArrayList<String>, kindList: String, name: String,
        indent: String, shadowed: Bool, firstGuard: Bool): String {
        var dispatch = initial
        if (shadowed || firstGuard) {
            return dispatch
        }
        var predicate = ""
        for (one in kindPredicates) {
            if (!predicate.isEmpty()) {
                predicate += " || "
            }
            predicate += one
        }
        if (!predicate.isEmpty()) {
            dispatch += " else if (" + predicate + ") {\n" + indent + "    " +
                EnumThrowInline(ARKTS_INVALID + "unknown value for " + name) + "\n" + indent + "}"
        }
        dispatch += " else {\n" + indent + "    " +
            EnumThrowInline(ARKTS_MISMATCH + "not a " + kindList + " for " + name) + "\n" + indent + "})"
        return dispatch
    }

    func FromJSEnum(desc: ArkTSTypeDesc, value: String, indent: String, nullablePosition: Bool): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        if (desc.reference.isNone() || classRefs.isNone() || desc.enumMembers.isEmpty()) {
            broken = true
            return emitted
        }
        let slot = Fresh("enum")
        classRefs.getOrThrow()[slot] = desc.reference.getOrThrow()
        let name = ArkTSTypeDescName(desc)
        if (!nullablePosition) {
            emitted.pre += NullGuard(value, name, indent)
        }
        let kindPredicates = ArrayList<String>()
        let state = EnumDispatch()
        for (member in desc.enumMembers) {
            if (member.kind == ArkTSEnumValueKind.PAYLOAD) {
                if (!AppendEnumPayloadBranch(member, value, indent, slot, kindPredicates, state)) {
                    break
                }
                continue
            }
            let conditionCode = EnumLiteralGuard(member, value, kindPredicates)
            if (conditionCode.isEmpty()) {
                continue
            }
            AddEnumBranch(state, indent, conditionCode, indent + "    " + slot + "." + member.name + "\n")
            let label = if (member.kind == ArkTSEnumValueKind.NUMBER) { "number" } else { if (member.kind == ArkTSEnumValueKind.STRING) { "string" } else { "boolean" } }
            NoteEnumKindLabel(state, label)
        }
        emitted.expr = FinishEnumDispatch(state.dispatch, kindPredicates, state.kindList, name, indent, state.shadowed, state.firstGuard)
        return emitted
    }

    func FromJSArrayCopy(desc: ArkTSTypeDesc, value: String, indent: String, nullablePosition: Bool): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        let length = Fresh("length")
        let copy = Fresh("copy")
        let index = Fresh("index")
        let item = Fresh("item")
        let inner = FromJS(desc.elements[0], item, indent + "    ")
        if (!nullablePosition) {
            emitted.pre += NullGuard(value, ArkTSTypeDescName(desc), indent)
        }
        emitted.pre += KindGuard(value, "isArray", "an array", ArkTSTypeDescName(desc), indent)
        emitted.pre += indent + "let " + length + " = " + value + ".asArray().size\n"
        let elementType = "<" + TypeName(desc.elements[0]) + ">"
        emitted.pre += indent + "let " + copy + " = Array" + elementType + "(" + length + ", { " + index +
            " =>\n" + indent + "    let " + item + " = " + value + ".getElement(" + index + ")\n" + inner.pre +
            indent + "    " + inner.expr + "\n" + indent + "})\n"
        emitted.expr = copy
        return emitted
    }

    func FromJSTuple(desc: ArkTSTypeDesc, value: String, indent: String, nullablePosition: Bool): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        if (!nullablePosition) {
            emitted.pre += NullGuard(value, ArkTSTypeDescName(desc), indent)
        }
        emitted.pre += KindGuard(value, "isArray", "an array", ArkTSTypeDescName(desc), indent)
        let length = Fresh("length")
        emitted.pre += indent + "let " + length + " = " + value + ".asArray().size\n"
        emitted.pre += indent + "if (" + length + " != " + desc.elements.size.toString() + ") {\n" +
            ArkTSConversionThrow(ARKTS_MISMATCH + "not a " + desc.elements.size.toString() +
                "-element array for " + ArkTSTypeDescName(desc), indent + "    ") +
            indent + "}\n"
        let converted = ArrayList<String>()
        for (i in 0..desc.elements.size) {
            let item = Fresh("item")
            emitted.pre += indent + "let " + item + " = " + value + ".getElement(" + i.toString() + ")\n"
            let part = Fresh("part")
            let inner = FromJS(desc.elements[i], item, indent)
            emitted.pre += inner.pre
            emitted.pre += indent + "let " + part +
                (if (desc.elements[i].kind == ArkTSTypeKind.OPTIONAL) { ": " + TypeName(desc.elements[i]) } else { "" }) +
                " = " + inner.expr + "\n"
            converted.add(part)
        }
        emitted.expr = "(" + ArkTSJoin(converted, ", ") + ")"
        return emitted
    }

    func ScalarFromJS(typeName: String, value: String, indent: String, nullablePosition: Bool): ArkTSEmitted {
        if (let Some((lower, upper)) <- ArkTSNarrowBounds(typeName)) {
            return ScalarFromJSNarrow(typeName, value, indent, nullablePosition, lower, upper)
        }
        if (typeName == "Rune") {
            return ScalarFromJSRune(typeName, value, indent, nullablePosition)
        }
        if (typeName == "Int64" || typeName == "UInt64" || typeName == "BigInt") {
            return ScalarFromJSBigInt(typeName, value, indent, nullablePosition)
        }
        if (typeName == "String" || typeName == "Bool" || typeName == "Float16" || typeName == "Float32" || typeName == "Float64") {
            return ScalarFromJSStringOrFloat(typeName, value, indent, nullablePosition)
        }
        if (typeName == "Unit") {
            return ScalarFromJSUnit(value, indent)
        }
        if (typeName == "Nothing") {
            return ScalarFromJSNothing()
        }
        throw IllegalStateException("unhandled ArkTS scalar: " + typeName)
    }

    func ScalarFromJSNarrow(typeName: String, value: String, indent: String, nullablePosition: Bool,
        lower: String, upper: String): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        let number = Fresh("num")
        if (!nullablePosition) {
            emitted.pre += NullGuard(value, typeName, indent)
        }
        emitted.pre += KindGuard(value, "isNumber", "a number", typeName, indent)
        emitted.pre += indent + "let " + number + " = " + value + ".toNumber()\n"
        emitted.pre += indent + "if (" + number + " - " + number + " != 0.0) {\n" +
            ArkTSConversionThrow(ARKTS_INVALID + "not a finite number for " + typeName, indent + "    ") +
            indent + "}\n"
        emitted.pre += indent + "if (" + number + " < " + lower + " || " + number + " > " + upper + ") {\n" +
            ArkTSConversionThrow(ARKTS_INVALID + "out of " + typeName + " range", indent + "    ",
                number + ".toString()") +
            indent + "}\n"
        emitted.pre += indent + "if (" + number + " != Float64(Int64(" + number + "))) {\n" +
            ArkTSConversionThrow(ARKTS_INVALID + "not an integer for " + typeName, indent + "    ") +
            indent + "}\n"
        emitted.expr = typeName + "(" + number + ")"
        return emitted
    }

    func ScalarFromJSRune(typeName: String, value: String, indent: String, nullablePosition: Bool): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        let number = Fresh("num")
        if (!nullablePosition) {
            emitted.pre += NullGuard(value, typeName, indent)
        }
        emitted.pre += KindGuard(value, "isNumber", "a number", typeName, indent)
        emitted.pre += indent + "let " + number + " = " + value + ".toNumber()\n"
        emitted.pre += indent + "if (" + number + " - " + number + " != 0.0) {\n" +
            ArkTSConversionThrow(ARKTS_INVALID + "not a finite number for Rune", indent + "    ") +
            indent + "}\n"
        emitted.pre += indent + "if (" + number + " < 0.0 || " + number + " > 1114111.0) {\n" +
            ArkTSConversionThrow(ARKTS_INVALID + "not a Unicode scalar value for Rune", indent + "    ") +
            indent + "}\n"
        emitted.pre += indent + "if (" + number + " != Float64(Int64(" + number + "))) {\n" +
            ArkTSConversionThrow(ARKTS_INVALID + "not an integer for Rune", indent + "    ") +
            indent + "}\n"
        emitted.pre += indent + "if (" + number + " >= 55296.0 && " + number + " <= 57343.0) {\n" +
            ArkTSConversionThrow(ARKTS_INVALID + "surrogate code point for Rune", indent + "    ") +
            indent + "}\n"
        emitted.expr = "Rune(UInt32(" + number + "))"
        return emitted
    }

    func ScalarFromJSBigInt(typeName: String, value: String, indent: String, nullablePosition: Bool): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        if (!nullablePosition) {
            emitted.pre += NullGuard(value, typeName, indent)
        }
        emitted.pre += KindGuard(value, "isBigInt", "a bigint", typeName, indent)
        if (typeName == "BigInt") {
            emitted.expr = value + ".asBigInt().toBigInt()"
            return emitted
        }
        let big = Fresh("big")
        emitted.pre += indent + "let " + big + " = " + value + ".asBigInt().toBigInt()\n"
        if (typeName == "Int64") {
            emitted.pre += indent + "if (" + big + " < BigInt(Int64(-9223372036854775808))) {\n" +
                ArkTSConversionThrow(ARKTS_INVALID + "below Int64 range", indent + "    ",
                    big + ".toString()") +
                indent + "}\n"
            emitted.pre += indent + "if (" + big + " > BigInt(Int64(9223372036854775807))) {\n" +
                ArkTSConversionThrow(ARKTS_INVALID + "above Int64 range", indent + "    ",
                    big + ".toString()") +
                indent + "}\n"
            emitted.expr = big + ".toInt64()"
            return emitted
        }
        emitted.pre += indent + "if (" + big + " < BigInt(Int64(0))) {\n" +
            ArkTSConversionThrow(ARKTS_INVALID + "negative BigInt for UInt64", indent + "    ",
                big + ".toString()") +
            indent + "}\n"
        emitted.pre += indent + "if (" + big + " > BigInt(UInt64(18446744073709551615u64))) {\n" +
            ArkTSConversionThrow(ARKTS_INVALID + "above UInt64 range", indent + "    ",
                big + ".toString()") + indent +
            "}\n"
        emitted.expr = big + ".toUInt64()"
        return emitted
    }

    func ScalarFromJSStringOrFloat(typeName: String, value: String, indent: String, nullablePosition: Bool): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        if (!nullablePosition) {
            emitted.pre += NullGuard(value, typeName, indent)
        }
        if (typeName == "String") {
            emitted.pre += KindGuard(value, "isString", "a string", typeName, indent)
            emitted.expr = value + ".asString().toString()"
        } else if (typeName == "Bool") {
            emitted.pre += KindGuard(value, "isBoolean", "a boolean", typeName, indent)
            emitted.expr = value + ".toBoolean()"
        } else if (let Some((lower, upper)) <- ArkTSFloatBounds(typeName)) {
            emitted.pre += KindGuard(value, "isNumber", "a number", typeName, indent)
            let number = Fresh("num")
            emitted.pre += indent + "let " + number + " = " + value + ".toNumber()\n"
            emitted.pre += indent + "if ((" + number + " - " + number + ") == 0.0 && (" + number + " < " + lower +
                " || " + number + " > " + upper + ")) {\n" +
                ArkTSConversionThrow(ARKTS_INVALID + "out of " + typeName + " range", indent + "    ") +
                indent + "}\n"
            emitted.expr = typeName + "(" + number + ")"
        } else {
            emitted.pre += KindGuard(value, "isNumber", "a number", typeName, indent)
            emitted.expr = value + ".toNumber()"
        }
        return emitted
    }

    func ScalarFromJSUnit(value: String, indent: String): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        emitted.expr = "(if (" + value + ".isNull() || " + value + ".isUndefined()) {\n" + indent +
            "    ()\n" + indent + "} else {\n" +
            ArkTSConversionThrow(ARKTS_MISMATCH + "not null or undefined for Unit", indent + "    ") +
            indent + "})"
        return emitted
    }

    func ScalarFromJSNothing(): ArkTSEmitted {
        let emitted = ArkTSEmitted()
        emitted.expr = "throw " + ARKTS_NEVER_EXCEPTION + "(\"" + ARKTS_NEVER_MESSAGE + "\")"
        return emitted
    }

    public func FromJS(desc: ArkTSTypeDesc, value: String, indent: String): ArkTSEmitted {
        return FromJS(desc, value, indent, false)
    }
}

public func ArkTSForeignLocalPrefix(params: ArrayList<FuncParam>): String {
    var prefix = ARKTS_GENERATED_PREFIX
    var index: Int64 = 0
    while (true) {
        let candidate = prefix
        if (!params.toArray().any({ param => param.identifier.Val().startsWith(candidate) })) { break }
        prefix = ARKTS_GENERATED_PREFIX + index.toString() + "_"
        index++
    }
    return prefix
}

public func ArkTSRebindPlaceholderLiteral(value: String, literals: HashMap<String, String>): Option<String> {
    if (!value.startsWith(ARKTS_PLACEHOLDER_LITERAL_PREFIX)) { return None }
    return literals.get(value[ARKTS_PLACEHOLDER_LITERAL_PREFIX.size..])
}

private func ArkTSOptionalCallArray(emitter: ArkTSValueEmitter, types: ArrayList<ArkTSTypeDesc>,
    optionalStart: Int64, args: ArrayList<String>, ctx: String): String {
    let last = emitter.Fresh("last")
    let callIndex = emitter.Fresh("index")
    let callArgs = emitter.Fresh("args")
    emitter.code += "    let " + last + " = "
    var firstCondition = true
    for (i in types.size..optionalStart : -1) {
        let position = i - 1
        emitter.code += if (firstCondition) { "if (" } else { "else if (" }
        emitter.code += ARKTS_PLACEHOLDER_ARGUMENT + position.toString() + ".isSome()) {\n        " +
            position.toString() + "\n    } "
        firstCondition = false
    }
    emitter.code += "else {\n        " + (optionalStart - 1).toString() + "\n    }\n"
    emitter.code += "    let " + callArgs + " = Array<" + ARKTS_JS_VALUE + ">(" + last + " + 1, { " + callIndex + " =>\n"
    emitter.code += "        match (" + callIndex + ") {\n"
    for (i in 0..args.size) {
        emitter.code += "            case " + i.toString() + " => " + args[i] + "\n"
    }
    emitter.code += "            case _ => " + ctx + ".undefined().toJSValue()\n"
    emitter.code += "        }\n    })\n"
    return callArgs
}

private func ArkTSWrapperSignatureSupported(types: ArrayList<ArkTSTypeDesc>, resultType: ArkTSTypeDesc,
    restIndex: Int64, classRefs: Option<HashMap<String, Decl>>): Bool {
    let rest = restIndex != ARKTS_NO_REST
    if (rest && (restIndex + 1 != types.size || types[restIndex].kind != ArkTSTypeKind.ARRAY_COPY)) {
        return false
    }
    for (typeName in types) {
        if (!ArkTSTypeDescGeneratable(typeName) || ArkTSTypeDescContainsNothing(typeName)) {
            return false
        }
    }
    if (!ArkTSTypeDescGeneratable(resultType)) {
        return false
    }
    if (classRefs.isSome()) {
        return true
    }
    var needsClassBinding = ArkTSTypeDescContainsReference(resultType)
    for (typeName in types) {
        needsClassBinding = needsClassBinding || ArkTSTypeDescContainsReference(typeName)
    }
    return !needsClassBinding
}

private func ArkTSWrapperCallArray(emitter: ArkTSValueEmitter, types: ArrayList<ArkTSTypeDesc>,
    args: ArrayList<String>, restIndex: Int64, start: Int64, ctx: String, prefix: String): String {
    var optionalStart = start
    if (optionalStart == ARKTS_DERIVE_OPTIONAL) {
        optionalStart = types.size
        while (optionalStart > 0 && types[optionalStart - 1].kind == ArkTSTypeKind.OPTIONAL) {
            optionalStart--
        }
    }
    if (restIndex != ARKTS_NO_REST) {
        return ArkTSRestCallArray(emitter, types[restIndex].elements[0], restIndex, args, prefix)
    }
    if (optionalStart < types.size) {
        return ArkTSOptionalCallArray(emitter, types, optionalStart, args, ctx)
    }
    return if (args.isEmpty()) { "Array<" + ARKTS_JS_VALUE + ">()" } else { "[" + ArkTSJoin(args, ", ") + "]" }
}

public func ArkTSForeignWrapperSource(types: ArrayList<ArkTSTypeDesc>, resultType: ArkTSTypeDesc,
    namespaceDepth: Int64, prefix: String, restIndex: Int64, receiver: ArkTSReceiverKind, optionalStart: Int64,
    classRefs: Option<HashMap<String, Decl>>): String {
    if (!ArkTSWrapperSignatureSupported(types, resultType, restIndex, classRefs)) {
        return ""
    }
    let ctx = prefix + "context"
    var recv = prefix + "module"
    let globalReceiver = receiver == ArkTSReceiverKind.GLOBAL
    let context = ArkTSFailureContext("function", ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_NAME))
    let emitter = ArkTSValueEmitter(prefix)
    emitter.code = "func " + ARKTS_WRAPPER_ENTRY + "() {\n    let " + ctx + ": " +
        ARKTS_JS_CONTEXT + " = " + ARKTS_CONTEXT_ABI_PACKAGE + "." + ARKTS_CONTEXT_CURRENT + "()\n"
    if (globalReceiver) {
        emitter.code += "    let " + recv + " = " + ctx + ".global\n"
    } else {
        emitter.code += "    let " + recv + " = " + ctx + ".requireArkModule(" +
            ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_MODULE) + ").asObject()\n"
    }
    emitter.classRefs = classRefs
    for (i in 0..namespaceDepth) {
        let value = emitter.Fresh("nsvalue")
        let next = prefix + "namespace_" + i.toString()
        emitter.code += ArkTSNamespaceGuard(recv, value, next, i, context, globalReceiver, "    ")
        recv = next
    }
    let fixed = if (restIndex == ARKTS_NO_REST) { types.size } else { restIndex }
    let args = ArkTSArgumentSource(emitter, types, fixed)
    let result = prefix + "result"
    let callArgsExpr = ArkTSWrapperCallArray(emitter, types, args, restIndex, optionalStart, ctx, prefix)
    let target = emitter.Fresh("target")
    let error = emitter.Fresh("error")
    emitter.code += ArkTSExportGuard(recv, target, ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_NAME), context, globalReceiver,
        "    ", namespaceDepth, error: error)
    emitter.code += ArkTSCallableGuard(target, context, ": the export is not a function", "    ")
    let callExpr = recv + ".callMethod(" + ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_NAME) + ", " + callArgsExpr + ")"
    emitter.code += "    let " + result + " = " + ArkTSCallTranslation(callExpr, context, error, "    ") + "\n"
    if (resultType.kind == ArkTSTypeKind.SCALAR && resultType.scalar == "Nothing") {
        return emitter.code + "    throw " + ARKTS_NEVER_EXCEPTION + "(\"" + ARKTS_NEVER_MESSAGE + "\")\n}\n"
    }
    let emitted = emitter.FromJS(resultType, result, "    ")
    if (emitter.broken) {
        return ""
    }
    return emitter.code + emitted.pre + "    return " + emitted.expr + "\n}\n"
}

public func ArkTSForeignWrapperSource(types: ArrayList<ArkTSTypeDesc>, resultType: ArkTSTypeDesc,
    namespaceDepth: Int64, prefix: String, receiver: ArkTSReceiverKind, optionalStart: Int64,
    classRefs: Option<HashMap<String, Decl>>): String {
    return ArkTSForeignWrapperSource(
        types, resultType, namespaceDepth, prefix, ARKTS_NO_REST, receiver, optionalStart, classRefs)
}

private func ArkTSBodyPrologue(prefix: String, code: String): String {
    let ctx = prefix + "context"
    let header = "    let " + ctx + ": " + ARKTS_JS_CONTEXT + " = " + ARKTS_CONTEXT_ABI_PACKAGE + "." +
        ARKTS_CONTEXT_CURRENT + "()\n"
    let discard = if (!code.contains(ctx)) { "    let _ = " + ctx + ".env\n" } else { "" }
    return header + discard
}

private func ArkTSFinishBody(prefix: String, code: String): String {
    return "func " + ARKTS_WRAPPER_ENTRY + "() {\n" + ArkTSBodyPrologue(prefix, code) + code + "}\n"
}

private func ArkTSFinishSuperBody(prefix: String, code: String): String {
    return "func " + ARKTS_WRAPPER_ENTRY + "() {\n    super({ =>\n" + ArkTSBodyPrologue(prefix, code) +
        code + "    }, ())\n}\n"
}

private func ArkTSClassValuePreamble(prefix: String, namespaceDepth: Int64, receiver: ArkTSReceiverKind,
    classValue: String): String {
    let ctx = prefix + "context"
    var recv = prefix + "module"
    let globalReceiver = receiver == ArkTSReceiverKind.GLOBAL
    let context = ArkTSFailureContext("class", ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_CLASS))
    var code = "    let " + recv + " = "
    if (globalReceiver) {
        code += ctx + ".global\n"
    } else {
        code += ctx + ".requireArkModule(" + ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_MODULE) + ").asObject()\n"
    }
    for (i in 0..namespaceDepth) {
        let value = prefix + "nsvalue_" + i.toString()
        let next = prefix + "namespace_" + i.toString()
        code += ArkTSNamespaceGuard(recv, value, next, i, context, globalReceiver, "    ")
        recv = next
    }
    code += ArkTSExportGuard(recv, classValue, ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_CLASS), context,
        globalReceiver, "    ", namespaceDepth)
    return code
}

private func ArkTSArgumentSource(emitter: ArkTSValueEmitter, types: ArrayList<ArkTSTypeDesc>, count: Int64): ArrayList<String> {
    let args = ArrayList<String>()
    for (i in 0..count) {
        let emitted = emitter.ToJS(types[i], ARKTS_PLACEHOLDER_ARGUMENT + i.toString(),
            emitter.prefix + "context", "    ")
        let local = emitter.Fresh("arg")
        emitter.code += emitted.pre
        emitter.code += "    let " + local + " = " + emitted.expr + "\n"
        args.add(local)
    }
    return args
}

private func ArkTSRestCallArray(emitter: ArkTSValueEmitter, element: ArkTSTypeDesc, restIndex: Int64,
    fixed: ArrayList<String>, prefix: String): String {
    let items = emitter.Fresh("rest")
    let index = emitter.Fresh("index")
    let item = emitter.Fresh("elem")
    let inner = emitter.ToJS(element, item, prefix + "context", "        ")
    let restLength = ARKTS_PLACEHOLDER_ARGUMENT + restIndex.toString() + ".size"
    emitter.code += "    let " + items + " = Array<" + ARKTS_JS_VALUE + ">(" + restLength + ", { " + index +
        " =>\n        let " + item + " = " + ARKTS_PLACEHOLDER_ARGUMENT + restIndex.toString() + "[" + index +
        "]\n" + inner.pre + "        " + inner.expr + "\n    })\n"
    if (fixed.isEmpty()) {
        return items
    }
    let callIndex = emitter.Fresh("index")
    let callArgs = emitter.Fresh("args")
    emitter.code += "    let " + callArgs + " = Array<" + ARKTS_JS_VALUE + ">(" + fixed.size.toString() + " + " +
        restLength + ", { " + callIndex + " =>\n        match (" + callIndex + ") {\n"
    for (i in 0..fixed.size) {
        emitter.code += "            case " + i.toString() + " => " + fixed[i] + "\n"
    }
    emitter.code += "            case _ => " + items + "[" + callIndex + " - " + fixed.size.toString() +
        "]\n        }\n    })\n"
    return callArgs
}

public func ArkTSQuotedLiteral(text: String): String {
    return ArkTSLiteral(text)
}

public func ArkTSPlaceholderLiteral(text: String): String {
    return ArkTSPlaceholderLiteralImpl(text)
}

public func ArkTSGlobalVariableGetterSource(valueType: ArkTSTypeDesc, namespaceDepth: Int64, prefix: String,
    receiver: ArkTSReceiverKind, classRefs: Option<HashMap<String, Decl>>): String {
    if (!ArkTSTypeDescGeneratable(valueType)) {
        return ""
    }
    if (classRefs.isNone() && ArkTSTypeDescContainsReference(valueType)) {
        return ""
    }
    let ctx = prefix + "context"
    var recv = prefix + "module"
    let globalReceiver = receiver == ArkTSReceiverKind.GLOBAL
    let context = ArkTSFailureContext("variable", ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_NAME))
    let emitter = ArkTSValueEmitter(prefix)
    emitter.code = "func " + ARKTS_WRAPPER_ENTRY + "() {\n    let " + ctx + ": " + ARKTS_JS_CONTEXT +
        " = " + ARKTS_CONTEXT_ABI_PACKAGE + "." + ARKTS_CONTEXT_CURRENT + "()\n"
    if (globalReceiver) {
        emitter.code += "    let " + recv + " = " + ctx + ".global\n"
    } else {
        emitter.code += "    let " + recv + " = " + ctx + ".requireArkModule(" +
            ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_MODULE) + ").asObject()\n"
    }
    emitter.classRefs = classRefs
    for (i in 0..namespaceDepth) {
        var value = emitter.Fresh("nsvalue")
        let next = prefix + "namespace_" + i.toString()
        emitter.code += ArkTSNamespaceGuard(recv, value, next, i, context, globalReceiver, "    ")
        recv = next
    }
    let value = emitter.Fresh("value")
    let error = emitter.Fresh("error")
    emitter.code += ArkTSExportGuard(recv, value, ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_NAME), context, globalReceiver,
        "    ", namespaceDepth, error, valueType.kind != ArkTSTypeKind.OPTIONAL)
    if (valueType.kind == ArkTSTypeKind.SCALAR && valueType.scalar == "Nothing") {
        return emitter.code + "    throw " + ARKTS_RUNTIME_EXCEPTION + "(\"" + ARKTS_NEVER_MESSAGE + "\")\n}\n"
    }
    let emitted = emitter.FromJS(valueType, value, "    ")
    if (emitter.broken) {
        return ""
    }
    return emitter.code + emitted.pre + "    return " + emitted.expr + "\n}\n"
}

public func ArkTSNamespaceResolution(receiver: String, value: String, next: String, index: Int64, kind: String,
    name: String, globalReceiver: Bool, indent: String): String {
    return ArkTSNamespaceGuard(receiver, value, next, index, ArkTSFailureContext(kind, name), globalReceiver, indent)
}

private func ArkTSClassMethodSignatureValid(types: ArrayList<ArkTSTypeDesc>, resultType: ArkTSTypeDesc,
    restIndex: Int64): Bool {
    if (restIndex != ARKTS_NO_REST &&
        (restIndex + 1 != types.size || types[restIndex].kind != ArkTSTypeKind.ARRAY_COPY)) {
        return false
    }
    for (typeName in types) {
        if (!ArkTSTypeDescGeneratable(typeName) || ArkTSTypeDescContainsNothing(typeName)) {
            return false
        }
    }
    return ArkTSTypeDescGeneratable(resultType)
}

private func EmitArkTSMethodCall(emitter: ArkTSValueEmitter, receiverObject: String,
    context: String, staticMember: Bool, result: String, argArray: String): Unit {
    let target = emitter.Fresh("target")
    let error = emitter.Fresh("error")
    emitter.code += ArkTSMemberGuard(
        receiverObject, target, ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_MEMBER), context, "    ")
    emitter.code += ArkTSCallableGuard(target, context, " is not a function", "    ")
    let callExpr = if (staticMember) { target + ".asFunction().call(" + argArray + ", thisArg: " + receiverObject + ")" } else { receiverObject + ".callMethod(" + ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_MEMBER) + ", " + argArray +
            ")" }
    emitter.code += "    let " + result + " = " + ArkTSCallTranslation(callExpr, context, error, "    ") + "\n"
}

public func ArkTSClassMethodSource(types: ArrayList<ArkTSTypeDesc>, resultType: ArkTSTypeDesc,
    namespaceDepth: Int64, prefix: String, restIndex: Int64, memberReceiver: ArkTSMemberReceiver,
    receiver: ArkTSReceiverKind, optionalStart: Int64, classRefs: HashMap<String, Decl>, ownerKind: String): String {
    if (!ArkTSClassMethodSignatureValid(types, resultType, restIndex)) {
        return ""
    }
    let emitter = ArkTSValueEmitter(prefix)
    emitter.classRefs = classRefs
    var receiverObject = ""
    if (memberReceiver == ArkTSMemberReceiver.INSTANCE) {
        receiverObject = ARKTS_SELF + "." + ARKTS_CLASS_REF_ACCESSOR + "()"
    } else {
        let classValue = prefix + "classvalue"
        emitter.code += ArkTSClassValuePreamble(prefix, namespaceDepth, receiver, classValue)
        receiverObject = classValue
    }
    let args = ArkTSArgumentSource(emitter, types, if (restIndex == ARKTS_NO_REST) { types.size } else { restIndex })
    let result = prefix + "result"
    let staticMember = memberReceiver == ArkTSMemberReceiver.STATIC
    let optionals = restIndex == ARKTS_NO_REST && optionalStart < args.size
    let context = ArkTSMemberFailureContext(ownerKind, ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_CLASS),
        ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_MEMBER))
    if (restIndex != ARKTS_NO_REST) {
        EmitArkTSMethodCall(emitter, receiverObject, context, staticMember, result,
            ArkTSRestCallArray(emitter, types[restIndex].elements[0], restIndex, args, prefix))
    } else if (optionals) {
        EmitArkTSMethodCall(emitter, receiverObject, context, staticMember, result,
            ArkTSOptionalCallArray(emitter, types, optionalStart, args, prefix + "context"))
    } else {
        EmitArkTSMethodCall(emitter, receiverObject, context, staticMember, result,
            if (args.isEmpty()) { "Array<" + ARKTS_JS_VALUE + ">()" } else { "[" + ArkTSJoin(args, ", ") + "]" })
    }
    if (resultType.kind == ArkTSTypeKind.SCALAR && resultType.scalar == "Nothing") {
        return ArkTSFinishBody(prefix,
            emitter.code + "    throw " + ARKTS_NEVER_EXCEPTION + "(\"" + ARKTS_NEVER_MESSAGE + "\")\n")
    }
    let emitted = emitter.FromJS(resultType, result, "    ")
    if (emitter.broken) {
        return ""
    }
    return ArkTSFinishBody(prefix, emitter.code + emitted.pre + "    return " + emitted.expr + "\n")
}

public func ArkTSClassConstructorSource(types: ArrayList<ArkTSTypeDesc>, namespaceDepth: Int64, prefix: String,
    restIndex: Int64, receiver: ArkTSReceiverKind, optionalStart: Int64, classRefs: HashMap<String, Decl>,
    form: ArkTSConstructorForm): String {
    if (restIndex != ARKTS_NO_REST &&
        (restIndex + 1 != types.size || types[restIndex].kind != ArkTSTypeKind.ARRAY_COPY)) {
        return ""
    }
    for (typeName in types) {
        if (!ArkTSTypeDescGeneratable(typeName) || ArkTSTypeDescContainsNothing(typeName)) {
            return ""
        }
    }
    let emitter = ArkTSValueEmitter(prefix)
    emitter.classRefs = classRefs
    let classValue = prefix + "classvalue"
        let context = ArkTSFailureContext("class", ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_CLASS))
    emitter.code += ArkTSClassValuePreamble(prefix, namespaceDepth, receiver, classValue)
    emitter.code += ArkTSCallableGuard(classValue, context, ": the export is not a constructor", "    ")
    let clazz = prefix + "class"
    emitter.code += "    let " + clazz + " = " + classValue + ".asClass()\n"
    let args = ArkTSArgumentSource(emitter, types, if (restIndex == ARKTS_NO_REST) { types.size } else { restIndex })
    let object = prefix + "object"
    let optionals = restIndex == ARKTS_NO_REST && optionalStart < args.size
    var callArgsExpr = ""
    if (restIndex != ARKTS_NO_REST) {
        callArgsExpr =
            ArkTSRestCallArray(emitter, types[restIndex].elements[0], restIndex, args, prefix)
    } else if (optionals) {
        callArgsExpr = ArkTSOptionalCallArray(emitter, types, optionalStart, args, prefix + "context")
    } else if (args.isEmpty()) {
        callArgsExpr = ""
    } else {
        callArgsExpr = if (args.size == 1) { args[0] } else { "[" + ArkTSJoin(args, ", ") + "]" }
    }
    let error = emitter.Fresh("error")
    let newExpr = clazz + ".new(" + callArgsExpr + ")"
    emitter.code += "    let " + object + " = " + ArkTSCallTranslation(newExpr, context, error, "    ") + "\n"
    if (form == ArkTSConstructorForm.SUPER_THUNK) {
        return ArkTSFinishSuperBody(prefix, emitter.code + "    " + object + ".asObject()\n")
    }
    return ArkTSFinishBody(prefix,
        emitter.code + "    " + ARKTS_SELF + "." + ARKTS_CLASS_REF_FIELD + " = " + object + ".asObject()\n")
}

public func ArkTSClassPropertySource(valueType: ArkTSTypeDesc, setter: Bool,
    memberReceiver: ArkTSMemberReceiver, namespaceDepth: Int64, prefix: String, receiver: ArkTSReceiverKind,
    classRefs: HashMap<String, Decl>): String {
    if (!ArkTSTypeDescGeneratable(valueType) || ArkTSTypeDescContainsNothing(valueType)) {
        return ""
    }
    let emitter = ArkTSValueEmitter(prefix)
    emitter.classRefs = classRefs
        var object = ""
    if (memberReceiver == ArkTSMemberReceiver.STATIC) {
        let classValue = prefix + "classvalue"
        emitter.code += ArkTSClassValuePreamble(prefix, namespaceDepth, receiver, classValue)
        object = classValue
    } else {
        object = ARKTS_SELF + "." + ARKTS_CLASS_REF_ACCESSOR + "()"
    }
    let context = ArkTSMemberFailureContext("class", ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_CLASS),
        ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_MEMBER))
    if (setter) {
        let value = emitter.ToJS(valueType, ARKTS_PLACEHOLDER_ARGUMENT + "0", prefix + "context", "    ")
        emitter.code += value.pre
        var error = emitter.Fresh("error")
        let setExpr = object + ".setProperty(" + ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_MEMBER) + ", " + value.expr + ")"
        return ArkTSFinishBody(prefix, emitter.code + "    " + ArkTSCallTranslation(setExpr, context, error, "    ") + "\n")
    }
    let result = prefix + "result"
    let error = emitter.Fresh("error")
    let getExpr = object + ".getProperty(" + ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_MEMBER) + ")"
    emitter.code += "    let " + result + " = " + ArkTSCallTranslation(getExpr, context, error, "    ") + "\n"
    let emitted = emitter.FromJS(valueType, result, "    ")
    if (emitter.broken) {
        return ""
    }
    return ArkTSFinishBody(prefix, emitter.code + emitted.pre + "    return " + emitted.expr + "\n")
}

public func ArkTSInterfaceCallSource(types: ArrayList<ArkTSTypeDesc>, resultType: ArkTSTypeDesc, prefix: String,
    classRefs: HashMap<String, Decl>): String {
    for (typeName in types) {
        if (!ArkTSTypeDescGeneratable(typeName) || ArkTSTypeDescContainsNothing(typeName)) {
            return ""
        }
    }
    if (!ArkTSTypeDescGeneratable(resultType)) {
        return ""
    }
    let emitter = ArkTSValueEmitter(prefix)
    emitter.classRefs = classRefs
    let context = ArkTSMemberFailureContext("interface", ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_CLASS),
        ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_MEMBER))
    let self = emitter.Fresh("self")
    let selfValue = emitter.Fresh("selfvalue")
    let function = emitter.Fresh("function")
    emitter.code = "    let " + self + " = " + ARKTS_SELF + "." + ARKTS_CLASS_REF_ACCESSOR + "()\n"
    emitter.code += "    let " + selfValue + " = " + self + ".toJSValue()\n"
    emitter.code += ArkTSCallableGuard(selfValue, context, " is not callable", "    ")
    emitter.code += "    let " + function + " = " + selfValue + ".asFunction()\n"
    let args = ArkTSArgumentSource(emitter, types, types.size)
    let result = emitter.Fresh("result")
    let error = emitter.Fresh("error")
    let callExpr = function + ".call(" +
        (if (args.isEmpty()) { "Array<" + ARKTS_JS_VALUE + ">()" } else { "[" + ArkTSJoin(args, ", ") + "]" }) +
        ", thisArg: " + selfValue + ")"
    emitter.code += "    let " + result + " = " + ArkTSCallTranslation(callExpr, context, error, "    ") + "\n"
    if (resultType.kind == ArkTSTypeKind.SCALAR && resultType.scalar == "Nothing") {
        return ArkTSFinishBody(prefix,
            emitter.code + "    throw " + ARKTS_NEVER_EXCEPTION + "(\"" + ARKTS_NEVER_MESSAGE + "\")\n")
    }
    let emitted = emitter.FromJS(resultType, result, "    ")
    if (emitter.broken) {
        return ""
    }
    return ArkTSFinishBody(prefix, emitter.code + emitted.pre + "    return " + emitted.expr + "\n")
}

private func EmitArkTSNumberIndexKey(emitter: ArkTSValueEmitter, key: String): String {
    let number = emitter.Fresh("keynum")
    let canonical = emitter.Fresh("key")
    emitter.code += "    let " + number + " = " + key + "\n"
    emitter.code += "    if (" + number + " - " + number + " != 0.0) {\n" +
        ArkTSConversionThrow(ARKTS_INVALID + "not a finite number for an index key", "        ") +
        "    }\n"
    emitter.code += "    if (" + number + " < -9.223372036854776e18 || " + number + " >= 9.223372036854776e18) {\n" +
        ArkTSConversionThrow(ARKTS_INVALID + "index key out of Int64 range", "        ") + "    }\n"
    emitter.code += "    if (" + number + " != Float64(Int64(" + number + "))) {\n" +
        ArkTSConversionThrow(ARKTS_INVALID + "not an integer index key", "        ") + "    }\n"
    emitter.code += "    let " + canonical + " = Int64(" + number + ").toString()\n"
    return canonical
}

private func ArkTSInterfaceIndexSetterBody(emitter: ArkTSValueEmitter, valueType: ArkTSTypeDesc, prefix: String,
    code: String, self: String, key: String, context: String): String {
    let value = emitter.ToJS(valueType, ARKTS_PLACEHOLDER_ARGUMENT + "1", prefix + "context", "    ")
    let error = emitter.Fresh("error")
    let setExpr = self + ".setProperty(" + key + ", " + value.expr + ")"
    return ArkTSFinishBody(prefix,
        code + value.pre + "    " + ArkTSCallTranslation(setExpr, context, error, "    ") + "\n")
}

private func ArkTSInterfaceIndexGetterBody(emitter: ArkTSValueEmitter, valueType: ArkTSTypeDesc, prefix: String,
    code: String, self: String, key: String, context: String): String {
    let result = emitter.Fresh("result")
    let error = emitter.Fresh("error")
    let getExpr = self + ".getProperty(" + key + ")"
    let read = "    let " + result + " = " + ArkTSCallTranslation(getExpr, context, error, "    ") + "\n"
    let inner = emitter.FromJS(valueType, result, "    ")
    if (emitter.broken) {
        return ""
    }
    let option = "(if (" + result + ".isNull() || " + result + ".isUndefined()) {\n" + "    " +
        ARKTS_OPTION + ".None\n" + "} else {\n" + inner.pre + "    " + ARKTS_OPTION + ".Some(" + inner.expr + ")\n" +
        "})"
    return ArkTSFinishBody(prefix, code + read + "    return " + option + "\n")
}

public func ArkTSInterfaceIndexSource(keyType: ArkTSTypeDesc, valueType: ArkTSTypeDesc, setter: Bool,
    prefix: String, classRefs: HashMap<String, Decl>, ownerKind: String): String {
    if (!ArkTSTypeDescGeneratable(keyType) || ArkTSTypeDescContainsNothing(keyType) ||
        !ArkTSTypeDescGeneratable(valueType) || ArkTSTypeDescContainsNothing(valueType)) {
        return ""
    }
    let stringKey = keyType.kind == ArkTSTypeKind.SCALAR && keyType.scalar == "String"
    let numberKey = keyType.kind == ArkTSTypeKind.SCALAR && keyType.scalar == "Float64"
    if (!stringKey && !numberKey) {
        return ""
    }
    let emitter = ArkTSValueEmitter(prefix)
    emitter.classRefs = classRefs
    var key = ARKTS_PLACEHOLDER_ARGUMENT + "0"
        if (numberKey) {
        key = EmitArkTSNumberIndexKey(emitter, key)
    }
    let context = ArkTSMemberFailureContext(ownerKind, ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_CLASS),
        ArkTSPlaceholderLiteralImpl(ARKTS_PLACEHOLDER_MEMBER))
    let self = emitter.Fresh("self")
    emitter.code = "    let " + self + " = " + ARKTS_SELF + "." + ARKTS_CLASS_REF_ACCESSOR + "()\n" + emitter.code
    if (setter) {
        return ArkTSInterfaceIndexSetterBody(emitter, valueType, prefix, emitter.code, self, key, context)
    }
    return ArkTSInterfaceIndexGetterBody(emitter, valueType, prefix, emitter.code, self, key, context)
}

public func ArkTSForeignWrapperSource(types: ArrayList<ArkTSTypeDesc>, resultType: ArkTSTypeDesc,
    namespaceDepth: Int64, prefix: String): String {
    return ArkTSForeignWrapperSource(types, resultType, namespaceDepth, prefix, ARKTS_NO_REST,
        ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, None)
}

public func ArkTSForeignWrapperSource(types: ArrayList<ArkTSTypeDesc>, resultType: ArkTSTypeDesc,
    namespaceDepth: Int64, prefix: String, restIndex: Int64): String {
    return ArkTSForeignWrapperSource(types, resultType, namespaceDepth, prefix, restIndex,
        ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, None)
}

public func ArkTSForeignWrapperSource(types: ArrayList<ArkTSTypeDesc>, resultType: ArkTSTypeDesc,
    namespaceDepth: Int64, prefix: String, receiver: ArkTSReceiverKind, optionalStart: Int64): String {
    return ArkTSForeignWrapperSource(types, resultType, namespaceDepth, prefix, receiver, optionalStart, None)
}

public func ArkTSForeignWrapperSource(types: ArrayList<ArkTSTypeDesc>, resultType: ArkTSTypeDesc,
    namespaceDepth: Int64, prefix: String, receiver: ArkTSReceiverKind): String {
    return ArkTSForeignWrapperSource(types, resultType, namespaceDepth, prefix, receiver, ARKTS_DERIVE_OPTIONAL, None)
}

public func ArkTSClassMethodSource(types: ArrayList<ArkTSTypeDesc>, resultType: ArkTSTypeDesc, namespaceDepth: Int64,
    prefix: String, restIndex: Int64, memberReceiver: ArkTSMemberReceiver, receiver: ArkTSReceiverKind,
    optionalStart: Int64, classRefs: HashMap<String, Decl>): String {
    return ArkTSClassMethodSource(types, resultType, namespaceDepth, prefix, restIndex, memberReceiver, receiver,
        optionalStart, classRefs, "class")
}

public func ArkTSClassConstructorSource(types: ArrayList<ArkTSTypeDesc>, namespaceDepth: Int64, prefix: String,
    restIndex: Int64, receiver: ArkTSReceiverKind, optionalStart: Int64, classRefs: HashMap<String, Decl>): String {
    return ArkTSClassConstructorSource(types, namespaceDepth, prefix, restIndex, receiver, optionalStart,
        classRefs, ArkTSConstructorForm.DIRECT)
}

public func ArkTSInterfaceIndexSource(keyType: ArkTSTypeDesc, valueType: ArkTSTypeDesc, setter: Bool,
    prefix: String, classRefs: HashMap<String, Decl>): String {
    return ArkTSInterfaceIndexSource(keyType, valueType, setter, prefix, classRefs, "interface")
}

public func ArkTSDefaultModule(packageName: String): String { packageName }
public func ArkTSNamespaceValid(ns: String): Bool {
    !ns.startsWith(".") && !ns.endsWith(".") && !ns.contains("..")
}
public func ArkTSNamespaceSegments(ns: String): Array<String> {
    if (ns.isEmpty()) { [] } else { ns.split(".") }
}
public func ArkTSReceiverFor(explicitModule: Bool, moduleName: String): ArkTSReceiverKind {
    if (!explicitModule && (moduleName == ARKTS_LANGUAGE_PACKAGE || moduleName.startsWith("arkts.lang."))) {
        ArkTSReceiverKind.GLOBAL
    } else { ArkTSReceiverKind.MODULE }
}
public func ArkTSModulePathLike(name: String): Bool {
    if (name.size >= 3 && name[1] == b':' && name[2] == b'/') {
        let c = name[0]
        if ((c >= 65 && c <= 90) || (c >= 97 && c <= 122)) { return true }
    }
    return name.contains("\\") || name.startsWith("/") || name == "." || name == ".." ||
        name.startsWith("./") || name.startsWith("../")
}

public func CheckArkTSOptionLayer(annotation: Annotation): ArkTSOptionStatus {
    let status = ArkTSOptionStatus()
    let seen = HashSet<String>()
    for (arg in annotation.args) {
        let name = arg.name.Val()
        let global = name == "globalVar"
        let expr = arg.expr
        var validLiteral = false
        if (let Some(e) <- expr && let Some(lit) <- (e as LitConstExpr)) {
            validLiteral = lit.kind == (if (global) { LitConstKind.BOOL } else { LitConstKind.STRING })
        }
        if (!validLiteral) {
            status.problem = if (global) { ArkTSOptionProblem.ILL_FORMED_VALUE } else { ArkTSOptionProblem.NON_LITERAL }
        } else if (!global && name != "module" && name != "namespace" && name != "foreignName") {
            status.problem = ArkTSOptionProblem.UNKNOWN_NAME
        } else if (!seen.add(name)) {
            status.problem = ArkTSOptionProblem.DUPLICATE
        } else { continue }
        status.option = name
        if (let Some(e) <- expr) { status.at = e }
        break
    }
    return status
}

public func ArkTSDeclOptions(decl: Decl, options: HashMap<String, String>): ArkTSOptionStatus {
    let status = ArkTSOptionStatus()
    var nsAt: Option<Node> = None
    if (let Some(annotations) <- decl.GetAnnotationsOrNone()) {
        for (annotation in annotations) {
            if (annotation.kind != ArkTSAnnotation.ARKTS) { continue }
            let layer = CheckArkTSOptionLayer(annotation)
            if (layer.problem != ArkTSOptionProblem.NONE) { return layer }
            for (arg in annotation.args) {
                let lit = (arg.expr.getOrThrow() as LitConstExpr).getOrThrow()
                let name = arg.name.Val()
                options[name] = lit.stringValue
                if (name == "namespace") { nsAt = lit }
            }
        }
    }
    if (!ArkTSNamespaceValid(options.get("namespace") ?? "")) {
        status.problem = ArkTSOptionProblem.ILL_FORMED_NAMESPACE
        status.option = "namespace"
        status.at = nsAt
    }
    return status
}

public func IsGlobalVar(decl: Decl): Bool {
    let options = HashMap<String, String>()
    return ArkTSDeclOptions(decl, options).problem == ArkTSOptionProblem.NONE && options.get("globalVar") == "true"
}

public func DiagnoseArkTSOptionProblem(diag: DiagnosticEngine, decl: Decl, options: HashMap<String, String>,
    status: ArkTSOptionStatus): Unit {
    var fallback: Node = decl
    for (anno in decl.annotations) { if (anno.kind == ArkTSAnnotation.ARKTS) { fallback = anno; break } }
    let at = status.at ?? fallback
    match (status.problem) {
        case ArkTSOptionProblem.DUPLICATE =>
            DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_option_duplicated, at, status.option).Emit()
        case ArkTSOptionProblem.ILL_FORMED_VALUE =>
            DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_global_var_value_invalid, at).Emit()
        case ArkTSOptionProblem.ILL_FORMED_NAMESPACE =>
            DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_namespace_invalid, at, options.get("namespace") ?? "").Emit()
        case _ => DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_option_invalid, at).Emit()
    }
}

public func ArkTSTypeIsSourceOption(t: Type): Bool {
    if (t is OptionType || (t.GetTy()?.IsCoreOptionType() ?? false)) { return true }
    if (let Some(r) <- (t as RefType)) { return r.ref.identifier.Val() == "Option" && r.typeArguments.size == 1 }
    if (let Some(q) <- (t as QualifiedType)) { return q.field.Val() == "Option" && q.typeArguments.size == 1 }
    return false
}

public func DiagnoseArkTSDefaultedNamedParamNotOption(diag: DiagnosticEngine, p: FuncParam, decl: Decl): Bool {
    if (ArkTSDefaultedNamedParamIsNotOption(p) && let Some(t) <- p.typeNode) {
        DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_foreign_named_param_not_option, p,
            p.identifier.Val(), decl.identifier.Val(), t.ToString()).Emit()
        return true
    }
    return false
}

public func ArkTSDeclOptionsDiagnose(pkg: Package, diag: DiagnosticEngine): Unit {
    Walker(pkg, visitPre: { n =>
        if (let Some(d) <- (n as Decl) && !d.TestAnyAttr(Attribute.IS_BROKEN, Attribute.ARKTS_FUNCTION_WRAPPER) &&
            !d.TestAnyAttr(Attribute.ARKTS_CLASS_WRAPPER, Attribute.ARKTS_INTERFACE_WRAPPER)) {
            for (anno in d.annotations) {
                if (anno.kind != ArkTSAnnotation.ARKTS) { continue }
                let status = CheckArkTSOptionLayer(anno)
                if (status.problem != ArkTSOptionProblem.NONE) {
                    DiagnoseArkTSOptionProblem(diag, d, HashMap<String, String>(), status)
                    break
                }
                var invalid = false
                for (arg in anno.args) {
                    if (arg.name.Val() == "globalVar") { continue }
                    if (let Some(e) <- arg.expr && let Some(lit) <- (e as LitConstExpr)) {
                        if (arg.name.Val() == "namespace" && !ArkTSNamespaceValid(lit.stringValue)) {
                            DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_namespace_invalid, lit, lit.stringValue).Emit()
                            invalid = true
                        } else if (lit.stringValue.trimAscii().isEmpty()) {
                            DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_option_empty, anno, arg.name.Val()).Emit()
                            invalid = true
                        }
                    }
                    if (invalid) { break }
                }
                if (invalid) { break }
            }
            if (let Some(f) <- (d as FuncDecl) && let Some(fb) <- f.funcBody && fb.body.isNone() &&
                let Some(owner) <- f.outerDecl && (IsArkTSClassWrapper(owner) || IsArkTSPreparedInterface(owner) ||
                (owner.HasAnno(ArkTSAnnotation.ARKTS) && owner.TestAttr(Attribute.FOREIGN)))) {
                var hasRest = false
                for (list in fb.paramLists) {
                    for (p in list.params) { if (p.HasAnno(ArkTSAnnotation.ARKTS_REST_PARAM)) { hasRest = true } }
                }
                for (list in fb.paramLists) {
                    for (i in 0..list.params.size) {
                        let p = list.params[i]
                        if (p.isNamedParam && p.assignment.isNone()) {
                            if (f.identifier.Val() == "[]" && list.params.size == 2 && i == 1) { continue }
                            if (!hasRest && !p.TestAnyAttr(Attribute.HAS_BROKEN, Attribute.IS_BROKEN)) {
                                DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_foreign_named_param_without_default,
                                    p, p.identifier.Val(), f.identifier.Val()).Emit()
                            }
                            f.EnableAttr(Attribute.IS_BROKEN)
                        } else if (DiagnoseArkTSDefaultedNamedParamNotOption(diag, p, f)) { f.EnableAttr(Attribute.IS_BROKEN) }
                    }
                }
            }
        }
        VisitAction.WALK_CHILDREN
    }).Walk()
}

public func ResolveArkTSModule(decl: ClassLikeDecl, options: HashMap<String, String>, pkg: Package,
    diag: DiagnosticEngine): Option<String> {
    var moduleAt: Node = decl
    for (annotation in decl.annotations) {
        if (annotation.kind != ArkTSAnnotation.ARKTS) { continue }
        for (arg in annotation.args) {
            if (let Some(e) <- arg.expr && let Some(lit) <- (e as LitConstExpr)) {
                if (arg.name.Val() == "module") { moduleAt = e }
                if (lit.kind == LitConstKind.STRING && ArkTSOptionValueEmpty(lit.stringValue)) {
                    DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_option_empty, annotation, arg.name.Val()).Emit()
                    return None
                }
            }
        }
    }
    let moduleName = options.get("module") ?? pkg.fullPackageName
    if (options.contains("module") && ArkTSModulePathLike(moduleName)) {
        DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_module_path_invalid, moduleAt, moduleName,
            if (decl is ClassDecl) { "foreign class" } else { "foreign interface" }, decl.identifier.Val()).Emit()
        return None
    }
    if (moduleName.isEmpty()) {
        let kind = if (decl is ClassDecl) { DiagKindRefactor.sema_arkts_foreign_class_invalid }
            else { DiagKindRefactor.sema_arkts_foreign_interface_invalid }
        DiagnoseRefactor(diag, kind, decl, decl.identifier.Val(), "empty module name").Emit()
        return None
    }
    return moduleName
}

public func ArkTSOptionValueEmpty(value: String): Bool { value.trimAscii().isEmpty() }
public func ArkTSParamIsBroken(p: FuncParam): Bool { p.TestAnyAttr(Attribute.IS_BROKEN, Attribute.HAS_BROKEN) }

public func ArkTSDefaultedNamedParamIsNotOption(p: FuncParam): Bool {
    if (p.isNamedParam && p.assignment.isSome() && !ArkTSParamIsBroken(p) && let Some(t) <- p.typeNode) {
        return !ArkTSTypeIsSourceOption(t)
    }
    return false
}

public func ArkTSBodyHasRestParam(fb: FuncBody): Bool {
    for (list in fb.paramLists) {
        for (p in list.params) { if (p.HasAnno(ArkTSAnnotation.ARKTS_REST_PARAM)) { return true } }
    }
    return false
}

public func ArkTSRestPosition(params: ArrayList<FuncParam>, scanned: Int64): Int64 {
    var rest = ARKTS_NO_REST
    for (i in 0..scanned) {
        if (!params[i].isNamedParam && params[i].HasAnno(ArkTSAnnotation.ARKTS_REST_PARAM)) { rest = i }
    }
    return rest
}

public func ArkTSForeignClassLikeMember(member: Decl): Bool {
    if (let Some(d) <- member.outerDecl && d.IsClassLikeDecl() && d.HasAnno(ArkTSAnnotation.ARKTS)) {
        return IsExternalForeign(d) || IsArkTSClassWrapper(d)
    }
    return false
}
