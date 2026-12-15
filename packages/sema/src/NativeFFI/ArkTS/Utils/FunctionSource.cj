// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS.Utils

import std.collection.*
import cjcj::ast.*
import cjcj::basic.{DiagnosticEngine, DiagKindRefactor}
import cjcj::ast.AnnotationKind as ArkTSAnnotation

private let ARKTS_OPTION = "Option"
private let ARKTS_MISMATCH = "ArkTS type mismatch: "
private let ARKTS_INVALID = "ArkTS value invalid: "
private let ARKTS_NEVER_EXCEPTION = ARKTS_RUNTIME_EXCEPTION
private let ARKTS_NEVER_MESSAGE = "ArkTS never function returned"

private func arktsStrLit(text: String): LitConstExpr {
    let lit = CreateLitConstExpr(LitConstKind.STRING, text)
    lit.rawString = text
    lit.EnableAttr(Attribute.COMPILER_ADD)
    return lit
}

private func arktsIntLit(text: String): LitConstExpr {
    let lit = CreateLitConstExpr(LitConstKind.INTEGER, text)
    lit.rawString = text
    lit.EnableAttr(Attribute.COMPILER_ADD)
    return lit
}

private func arktsFloatLit(text: String): LitConstExpr {
    let lit = CreateLitConstExpr(LitConstKind.FLOAT, text)
    lit.rawString = text
    lit.EnableAttr(Attribute.COMPILER_ADD)
    return lit
}

private func arktsNumLit(text: String): LitConstExpr {
    let trimmed = if (text.startsWith("-") || text.startsWith("+")) { text[1..] } else { text }
    let isHex = trimmed.startsWith("0x") || trimmed.startsWith("0X")
    if (!isHex && (trimmed.contains(".") || trimmed.contains("e") || trimmed.contains("E"))) {
        return arktsFloatLit(text)
    }
    return arktsIntLit(text)
}

private func arktsIdent(name: String): SrcIdentifier {
    if (name.size >= 2 && name.startsWith("`") && name.endsWith("`")) {
        return SrcIdentifier(name[1..name.size - 1], name, INVALID_POSITION, INVALID_POSITION, true)
    }
    return SrcIdentifier(name)
}

private func arktsQualifiedType(pkgName: String, typeName: String): QualifiedType {
    let qt = QualifiedType()
    qt.baseType = CreateRefType(pkgName)
    qt.field = SrcIdentifier(typeName)
    qt.EnableAttr(Attribute.COMPILER_ADD)
    return qt
}

private func arktsJSValueType(): QualifiedType {
    return arktsQualifiedType(ARKTS_INTEROP_PACKAGE, "JSValue")
}

private func arktsJSContextType(): QualifiedType {
    return arktsQualifiedType(ARKTS_INTEROP_PACKAGE, "JSContext")
}

private func arktsCall(callee: Expr, args: Array<Expr>): CallExpr {
    let list = ArrayList<FuncArg>()
    for (arg in args) { list.add(CreateFuncArg(arg)) }
    return CreateCallExpr(callee, list)
}

private func arktsCallName(name: String, args: Array<Expr>): CallExpr {
    return arktsCall(CreateRefExpr(name), args)
}

private func arktsMethod(base: Expr, method: String, args: Array<Expr>): CallExpr {
    return arktsCall(CreateMemberAccess(base, method), args)
}

private func arktsTypeConv(primName: String, expr: Expr): TypeConvExpr {
    let conv = TypeConvExpr()
    conv.typeNode = PrimitiveType(primName)
    conv.expr = expr
    conv.EnableAttr(Attribute.COMPILER_ADD)
    return conv
}

private func arktsLet(name: String, initExpr: Expr, typeNode!: Option<Type> = None): VarDecl {
    let decl = CreateVarDecl(name, initExpr, typeNode)
    decl.isVar = false
    return decl
}

private func arktsSubscript(base: Expr, index: Expr): SubscriptExpr {
    let sub = SubscriptExpr()
    sub.baseExpr = base
    sub.indexExprs.add(index)
    sub.EnableAttr(Attribute.COMPILER_ADD)
    return sub
}

private func arktsArrayLit(elements: ArrayList<Expr>): ArrayLit {
    let arr = ArrayLit()
    for (e in elements) { arr.children.add(e) }
    arr.EnableAttr(Attribute.COMPILER_ADD)
    return arr
}

private func arktsTupleLit(elements: ArrayList<Expr>): TupleLit {
    let tup = TupleLit()
    for (e in elements) { tup.children.add(e) }
    tup.EnableAttr(Attribute.COMPILER_ADD)
    return tup
}

private func arktsIf(cond: Expr, thenNodes: ArrayList<Node>, elseExpr!: Option<Expr> = None): IfExpr {
    let ret = IfExpr()
    ret.condExpr = cond
    ret.thenBody = CreateBlock(thenNodes)
    if (let Some(e) <- elseExpr) {
        ret.hasElse = true
        ret.isElseIf = e is IfExpr
        ret.elseBody = e
    }
    ret.EnableAttr(Attribute.COMPILER_ADD)
    return ret
}

private func arktsThrow(expr: Expr): ThrowExpr {
    let ret = ThrowExpr()
    ret.expr = expr
    ret.EnableAttr(Attribute.COMPILER_ADD)
    return ret
}

private func arktsLambda(paramNames: Array<String>, bodyNodes: ArrayList<Node>): LambdaExpr {
    let params = ArrayList<FuncParam>()
    for (name in paramNames) { params.add(CreateFuncParam(name)) }
    let fb = CreateFuncBody(ArrayList<FuncParamList>([CreateFuncParamList(params)]), None,
        CreateBlock(bodyNodes), None)
    let lambda = CreateLambdaExpr(fb)
    lambda.EnableAttr(Attribute.COMPILER_ADD)
    return lambda
}

private func arktsGenericArrayCall(elemType: Type, args: Array<Expr>): CallExpr {
    let arrayRef = CreateRefExpr("Array")
    arrayRef.typeArguments.add(elemType)
    return arktsCall(arrayRef, args)
}

private func arktsDeclRef(decl: Decl): RefExpr {
    let re = RefExpr()
    re.ref.identifier = decl.identifier
    re.ref.target = decl
    re.ref.targets.add(decl)
    if (let Some(ty) <- decl.GetTy()) { re.SetTy(ty) }
    re.EnableAttr(Attribute.COMPILER_ADD)
    return re
}

private func arktsDeclMemberAccess(decl: Decl, memberName: String): MemberAccess {
    let ma = MemberAccess()
    ma.baseExpr = arktsDeclRef(decl)
    ma.field = arktsIdent(memberName)
    ma.EnableAttr(Attribute.COMPILER_ADD)
    return ma
}

private func arktsMatchCase(pattern: Pattern, bodyNodes: ArrayList<Node>, selector: Expr): MatchCase {
    let mc = MatchCase()
    pattern.ctxExpr = selector
    mc.patterns.add(pattern)
    mc.exprOrDecls = CreateBlock(bodyNodes)
    mc.EnableAttr(Attribute.COMPILER_ADD)
    return mc
}

private func arktsMatchExpr(selector: Expr, cases: ArrayList<MatchCase>): MatchExpr {
    let me = MatchExpr()
    me.matchMode = true
    me.selector = selector
    for (mc in cases) { me.matchCases.add(mc) }
    me.EnableAttr(Attribute.COMPILER_ADD)
    return me
}

private func arktsValueDescription(valueName: String): Expr {
    let isNull = arktsMethod(CreateRefExpr(valueName), "isNull", [])
    let isUndef = arktsMethod(CreateRefExpr(valueName), "isUndefined", [])
    let isBool = arktsMethod(CreateRefExpr(valueName), "isBoolean", [])
    let isStr = arktsMethod(CreateRefExpr(valueName), "isString", [])
    let strBranch = arktsIf(isStr,
        ArrayList<Node>([arktsMethod(arktsMethod(CreateRefExpr(valueName), "asString", []), "toString", [])]),
        elseExpr: CreateBlock(ArrayList<Node>([arktsStrLit("object")])))
    let boolBranch = arktsIf(isBool,
        ArrayList<Node>([arktsMethod(arktsMethod(CreateRefExpr(valueName), "toBoolean", []), "toString", [])]),
        elseExpr: strBranch)
    let undefBranch = arktsIf(isUndef,
        ArrayList<Node>([arktsStrLit("undefined")]),
        elseExpr: boolBranch)
    return arktsIf(isNull,
        ArrayList<Node>([arktsStrLit("null")]),
        elseExpr: undefBranch)
}

private class ArkTSEmittedExpr {
    public let pre = ArrayList<Node>()
    public var expr: Option<Expr> = None
    public init() {}
    public init(expr: Expr) { this.expr = expr }
}

private class EnumGuardResult {
    public let always: Bool
    public let tag: String
    public let expr: Option<Expr>
    public init(always!: Bool = false, tag!: String = "", expr!: Option<Expr> = None) {
        this.always = always
        this.tag = tag
        this.expr = expr
    }
}

private class EnumBranch {
    public let cond: Expr
    public let body: ArrayList<Node>
    public init(cond: Expr, body: ArrayList<Node>) {
        this.cond = cond
        this.body = body
    }
}

private class ArkTSASTEmitter {
    public let prefix: String
    public let bindings: ArkTSWrapperBindings
    public let stmts = ArrayList<Node>()
    public var broken = false
    public var ctxUsed = false
    private let nextLocal = HashMap<String, Int64>()

    public init(prefix: String, bindings: ArkTSWrapperBindings) {
        this.prefix = prefix
        this.bindings = bindings
    }

    public func Fresh(role: String): String {
        let i = nextLocal.get(role) ?? 0
        nextLocal[role] = i + 1
        return prefix + role + "_" + i.toString()
    }

    public func CtxRef(): RefExpr {
        ctxUsed = true
        return CreateRefExpr(prefix + "context")
    }

    public func ArgRef(index: Int64): RefExpr {
        if (index >= 0 && index < bindings.params.size) {
            let param = bindings.params[index]
            let re = RefExpr()
            re.ref.identifier = param.identifier
            re.ref.target = param
            if (let Some(t) <- (param.typeNode?.GetTy() ?? None)) { re.SetTy(t) }
            if (!bindings.argPos.IsZero()) { re.begin = bindings.argPos }
            re.EnableAttr(Attribute.COMPILER_ADD)
            return re
        }
        return CreateRefExpr("arg" + index.toString())
    }

    public func SelfRef(): RefExpr {
        let re = CreateRefExpr("this")
        re.isThis = true
        if (let Some(owner) <- bindings.owner) {
            re.ref.target = owner
            if (let Some(ty) <- owner.GetTy()) { re.SetTy(ty) }
        }
        return re
    }

    public func ConversionExceptionName(): String {
        return if (bindings.variableGetter) { ARKTS_CONVERSION_ALIAS } else { ARKTS_CONVERSION_EXCEPTION }
    }

    public func ConversionThrow(reason: String, gotExpr!: Option<Expr> = None): ThrowExpr {
        var msg: Expr = arktsStrLit(reason)
        if (let Some(got) <- gotExpr) {
            msg = CreateBinaryExpr(CreateBinaryExpr(msg, arktsStrLit(", got "), TokenKind.ADD), got, TokenKind.ADD)
        }
        return arktsThrow(arktsCallName(ConversionExceptionName(), [msg]))
    }

    public func RuntimeThrow(msgExpr: Expr): ThrowExpr {
        return arktsThrow(arktsCallName(ARKTS_RUNTIME_EXCEPTION, [msgExpr]))
    }

    public func FailureContext(kind: String, name: String): String {
        return "ArkTS foreign " + kind + " '" + name + "'"
    }

    public func MemberFailureContext(kind: String, owner: String, member: String): String {
        return "ArkTS foreign " + kind + " '" + owner + "' member '" + member + "' in module '" + bindings.moduleName + "'"
    }

    public func FailureLocator(globalReceiver: Bool): String {
        return if (globalReceiver) { "the global object" } else { "module '" + bindings.moduleName + "'" }
    }

    public func NamespacePath(endExclusive: Int64): String {
        var path = ""
        for (i in 0..endExclusive) {
            if (i > 0) { path += "." }
            path += if (i < bindings.namespaces.size) { bindings.namespaces[i] } else { "" }
        }
        return path
    }

    public func CallTranslation(callExpr: Expr, contextText: String, errorName: String): TryExpr {
        let tryExpr = TryExpr()
        tryExpr.EnableAttr(Attribute.COMPILER_ADD)
        tryExpr.tryBlock = CreateBlock(ArrayList<Node>([callExpr]))
        let pat = ExceptTypePattern()
        pat.pattern = VarPattern(SrcIdentifier(errorName), false)
        pat.types.add(CreateRefType(ARKTS_BUSINESS_EXCEPTION))
        pat.EnableAttr(Attribute.COMPILER_ADD)
        tryExpr.catchPatterns.add(pat)

        let codeNotExt = CreateBinaryExpr(
            CreateMemberAccess(CreateRefExpr(errorName), "code"),
            arktsIntLit(ARKTS_LIBRARY_EXTERNAL_ERROR),
            TokenKind.NOTEQ)
        let codeNotThrow = CreateBinaryExpr(
            CreateMemberAccess(CreateRefExpr(errorName), "code"),
            arktsIntLit(ARKTS_LIBRARY_ARKTS_THROW),
            TokenKind.NOTEQ)
        let rethrowIf = arktsIf(
            CreateBinaryExpr(codeNotExt, codeNotThrow, TokenKind.AND),
            ArrayList<Node>([arktsThrow(CreateRefExpr(errorName))]))
        let errMsg = CreateBinaryExpr(
            arktsStrLit(contextText + " failed: "),
            arktsMethod(CreateRefExpr(errorName), "toString", []),
            TokenKind.ADD)
        tryExpr.catchBlocks.add(CreateBlock(ArrayList<Node>([rethrowIf, RuntimeThrow(errMsg)])))
        return tryExpr
    }

    public func EmitNamespaceGuard(receiverName: String, valueName: String, nextName: String, index: Int64,
        contextText: String, globalReceiver: Bool): Unit {
        let seg = if (index < bindings.namespaces.size) { bindings.namespaces[index] } else { "" }
        let msg = contextText + ": " + FailureLocator(globalReceiver) + " has no namespace '" +
            NamespacePath(index + 1) + "'"
        stmts.add(arktsLet(valueName, arktsMethod(CreateRefExpr(receiverName), "getProperty", [arktsStrLit(seg)])))
        stmts.add(arktsIf(
            arktsMethod(CreateRefExpr(valueName), "isUndefined", []),
            ArrayList<Node>([RuntimeThrow(arktsStrLit(msg))])))
        stmts.add(arktsLet(nextName, arktsMethod(CreateRefExpr(valueName), "asObject", [])))
    }

    public func EmitExportGuard(receiverName: String, targetName: String, exportName: String, contextText: String,
        globalReceiver: Bool, namespaceDepth: Int64, errorName!: String = "", undefinedIsMissing!: Bool = true): Unit {
        var msg = contextText + ": " + FailureLocator(globalReceiver) + " has no export '" + exportName + "'"
        if (namespaceDepth > 0) {
            msg += " in namespace '" + NamespacePath(namespaceDepth) + "'"
        }
        var readExpr: Expr = arktsMethod(CreateRefExpr(receiverName), "getProperty", [arktsStrLit(exportName)])
        if (!errorName.isEmpty()) {
            readExpr = CallTranslation(readExpr, contextText, errorName)
        }
        stmts.add(arktsLet(targetName, readExpr))
        if (undefinedIsMissing) {
            stmts.add(arktsIf(
                arktsMethod(CreateRefExpr(targetName), "isUndefined", []),
                ArrayList<Node>([RuntimeThrow(arktsStrLit(msg))])))
        }
    }

    public func EmitMemberGuard(receiverExpr: Expr, targetName: String, memberName: String, contextText: String): Unit {
        stmts.add(arktsLet(targetName, arktsMethod(receiverExpr, "getProperty", [arktsStrLit(memberName)])))
        stmts.add(arktsIf(
            arktsMethod(CreateRefExpr(targetName), "isUndefined", []),
            ArrayList<Node>([RuntimeThrow(arktsStrLit(contextText + " does not exist"))])))
    }

    public func EmitCallableGuard(targetName: String, contextText: String, reason: String): Unit {
        stmts.add(arktsIf(
            CreateUnaryExpr(arktsMethod(CreateRefExpr(targetName), "isFunction", []), TokenKind.NOT),
            ArrayList<Node>([RuntimeThrow(arktsStrLit(contextText + reason))])))
    }

    public func BuildTypeNode(desc: ArkTSTypeDesc): Type {
        if (desc.kind == ArkTSTypeKind.SCALAR) {
            if (desc.scalar == "String" || desc.scalar == "BigInt") {
                return CreateRefType(desc.scalar)
            }
            return PrimitiveType(desc.scalar)
        }
        if ((desc.kind == ArkTSTypeKind.REFERENCE || desc.kind == ArkTSTypeKind.ENUM) &&
            let Some(decl) <- desc.reference) {
            let rt = RefType()
            rt.ref.identifier = decl.identifier
            rt.ref.target = decl
            rt.ref.targets.add(decl)
            if (let Some(ty) <- decl.GetTy()) { rt.SetTy(ty) }
            rt.EnableAttr(Attribute.COMPILER_ADD)
            bindings.typeRefs[rt] = decl
            return rt
        }
        if (desc.kind == ArkTSTypeKind.OPTIONAL && desc.elements.size == 1) {
            return CreateRefType(ARKTS_OPTION, ArrayList<Type>([BuildTypeNode(desc.elements[0])]))
        }
        if (desc.kind == ArkTSTypeKind.ARRAY_COPY && desc.elements.size == 1) {
            return CreateRefType("Array", ArrayList<Type>([BuildTypeNode(desc.elements[0])]))
        }
        if (desc.kind == ArkTSTypeKind.TUPLE) {
            let tt = TupleType()
            for (child in desc.elements) { tt.fieldTypes.add(BuildTypeNode(child)) }
            tt.EnableAttr(Attribute.COMPILER_ADD)
            return tt
        }
        return PrimitiveType("Unit")
    }

    public func ToJS(desc: ArkTSTypeDesc, source: Expr): ArkTSEmittedExpr {
        if (desc.kind == ArkTSTypeKind.SCALAR) { return ToJSScalar(desc, source) }
        if (desc.kind == ArkTSTypeKind.OPTIONAL) { return ToJSOptional(desc, source) }
        if (desc.kind == ArkTSTypeKind.REFERENCE) {
            return ArkTSEmittedExpr(arktsMethod(arktsMethod(source, ARKTS_CLASS_REF_ACCESSOR, []), "toJSValue", []))
        }
        if (desc.kind == ArkTSTypeKind.ENUM) { return ToJSEnum(desc, source) }
        if (desc.kind == ArkTSTypeKind.ARRAY_COPY) { return ToJSArrayCopy(desc, source) }
        if (desc.kind == ArkTSTypeKind.TUPLE) { return ToJSTuple(desc, source) }
        return ArkTSEmittedExpr()
    }

    private func ToJSScalar(desc: ArkTSTypeDesc, source: Expr): ArkTSEmittedExpr {
        let emitted = ArkTSEmittedExpr()
        if (desc.scalar == "UInt64") {
            let big = Fresh("bigint")
            emitted.pre.add(arktsLet(big, arktsCallName("BigInt", [source])))
            emitted.expr = arktsMethod(arktsMethod(CtxRef(), "bigint", [CreateRefExpr(big)]), "toJSValue", [])
            return emitted
        }
        if (desc.scalar == "Unit") {
            emitted.expr = arktsMethod(arktsMethod(CtxRef(), "undefined", []), "toJSValue", [])
            return emitted
        }
        var method = "number"
        var value = source
        if (desc.scalar == "String") {
            method = "string"
        } else if (desc.scalar == "Bool") {
            method = "boolean"
        } else if (desc.scalar == "Int64" || desc.scalar == "BigInt") {
            method = "bigint"
        } else if (desc.scalar == "Rune") {
            value = arktsTypeConv("Float64", arktsTypeConv("UInt32", source))
        } else if (desc.scalar != "Float64") {
            value = arktsTypeConv("Float64", source)
        }
        emitted.expr = arktsMethod(arktsMethod(CtxRef(), method, [value]), "toJSValue", [])
        return emitted
    }

    private func ToJSOptional(desc: ArkTSTypeDesc, source: Expr): ArkTSEmittedExpr {
        let bound = Fresh("some")
        let inner = ToJS(desc.elements[0], CreateRefExpr(bound))
        let someCtor = CreateMemberAccess(CreateRefExpr(ARKTS_OPTION), "Some")
        someCtor.isPattern = true
        let somePat = EnumPattern()
        somePat.constructor = someCtor
        somePat.patterns.add(VarOrEnumPattern(SrcIdentifier(bound)))
        somePat.EnableAttr(Attribute.COMPILER_ADD)
        let someBody = ArrayList<Node>(inner.pre)
        if (let Some(e) <- inner.expr) { someBody.add(e) }

        let noneCtor = CreateMemberAccess(CreateRefExpr(ARKTS_OPTION), "None")
        noneCtor.isPattern = true
        let nonePat = EnumPattern()
        nonePat.constructor = noneCtor
        nonePat.EnableAttr(Attribute.COMPILER_ADD)
        let noneBody = ArrayList<Node>([arktsMethod(arktsMethod(CtxRef(), "undefined", []), "toJSValue", [])])

        let cases = ArrayList<MatchCase>([
            arktsMatchCase(somePat, someBody, source),
            arktsMatchCase(nonePat, noneBody, source)
        ])
        return ArkTSEmittedExpr(arktsMatchExpr(source, cases))
    }

    private func ToJSEnum(desc: ArkTSTypeDesc, source: Expr): ArkTSEmittedExpr {
        let enumDecl = desc.reference ?? return ArkTSEmittedExpr()
        if (desc.enumMembers.isEmpty()) { return ArkTSEmittedExpr() }
        let cases = ArrayList<MatchCase>()
        for (member in desc.enumMembers) {
            let ctorAccess = arktsDeclMemberAccess(enumDecl, member.name)
            ctorAccess.isPattern = true
            let pat = EnumPattern()
            pat.constructor = ctorAccess
            pat.EnableAttr(Attribute.COMPILER_ADD)
            if (member.kind == ArkTSEnumValueKind.PAYLOAD && !member.payload.isEmpty()) {
                let bound = Fresh("payload")
                pat.patterns.add(VarOrEnumPattern(SrcIdentifier(bound)))
                let inner = ToJS(member.payload[0], CreateRefExpr(bound))
                let body = ArrayList<Node>(inner.pre)
                if (let Some(e) <- inner.expr) { body.add(e) }
                cases.add(arktsMatchCase(pat, body, source))
                continue
            }
            let converted: Expr = if (member.kind == ArkTSEnumValueKind.STRING) {
                arktsMethod(arktsMethod(CtxRef(), "string", [arktsStrLit(member.value)]), "toJSValue", [])
            } else if (member.kind == ArkTSEnumValueKind.BOOLEAN) {
                arktsMethod(arktsMethod(CtxRef(), "boolean", [CreateBoolLit(member.value == "true")]), "toJSValue", [])
            } else {
                arktsMethod(arktsMethod(CtxRef(), "number", [arktsTypeConv("Float64", arktsNumLit(member.value))]), "toJSValue", [])
            }
            cases.add(arktsMatchCase(pat, ArrayList<Node>([converted]), source))
        }
        return ArkTSEmittedExpr(arktsMatchExpr(source, cases))
    }

    private func ToJSArrayCopy(desc: ArkTSTypeDesc, source: Expr): ArkTSEmittedExpr {
        let emitted = ArkTSEmittedExpr()
        let elements = Fresh("elems")
        let index = Fresh("index")
        let item = Fresh("elem")
        let inner = ToJS(desc.elements[0], CreateRefExpr(item))
        let lambdaNodes = ArrayList<Node>()
        let clonedSource = (ASTCloner.Clone(source) as Expr).getOrThrow()
        lambdaNodes.add(arktsLet(item, arktsSubscript(clonedSource, CreateRefExpr(index))))
        lambdaNodes.add(all: inner.pre)
        if (let Some(e) <- inner.expr) { lambdaNodes.add(e) }
        let arrayInit = arktsGenericArrayCall(
            arktsJSValueType(),
            [CreateMemberAccess(source, "size"), arktsLambda([index], lambdaNodes)])
        emitted.pre.add(arktsLet(elements, arrayInit))
        emitted.expr = arktsMethod(arktsMethod(CtxRef(), "array", [CreateRefExpr(elements)]), "toJSValue", [])
        return emitted
    }

    private func ToJSTuple(desc: ArkTSTypeDesc, source: Expr): ArkTSEmittedExpr {
        let emitted = ArkTSEmittedExpr()
        let converted = ArrayList<Expr>()
        for (i in 0..desc.elements.size) {
            let part = Fresh("part")
            let elemSource = arktsSubscript((ASTCloner.Clone(source) as Expr).getOrThrow(), arktsIntLit(i.toString()))
            let inner = ToJS(desc.elements[i], elemSource)
            emitted.pre.add(all: inner.pre)
            if (let Some(e) <- inner.expr) { emitted.pre.add(arktsLet(part, e)) }
            converted.add(CreateRefExpr(part))
        }
        emitted.expr = arktsMethod(arktsMethod(CtxRef(), "array", [arktsArrayLit(converted)]), "toJSValue", [])
        return emitted
    }

    private func NullGuard(value: String, typeName: String): IfExpr {
        return arktsIf(
            arktsMethod(CreateRefExpr(value), "isNull", []),
            ArrayList<Node>([ConversionThrow(ARKTS_MISMATCH + "null for " + typeName)]))
    }

    private func UndefinedGuard(value: String, typeName: String): IfExpr {
        return arktsIf(
            arktsMethod(CreateRefExpr(value), "isUndefined", []),
            ArrayList<Node>([ConversionThrow(ARKTS_MISMATCH + "undefined for " + typeName)]))
    }

    private func KindGuard(value: String, predicate: String, kind: String, typeName: String): IfExpr {
        return arktsIf(
            CreateUnaryExpr(arktsMethod(CreateRefExpr(value), predicate, []), TokenKind.NOT),
            ArrayList<Node>([ConversionThrow(ARKTS_MISMATCH + "not " + kind + " for " + typeName,
                gotExpr: arktsValueDescription(value))]))
    }

    public func FromJS(desc: ArkTSTypeDesc, value: String): ArkTSEmittedExpr {
        return FromJS(desc, value, false)
    }

    public func FromJS(desc: ArkTSTypeDesc, value: String, nullablePosition: Bool): ArkTSEmittedExpr {
        match (desc.kind) {
            case k where k == ArkTSTypeKind.SCALAR =>
                return ScalarFromJS(desc.scalar, value, nullablePosition)
            case k where k == ArkTSTypeKind.OPTIONAL =>
                return FromJSOptional(desc, value)
            case k where k == ArkTSTypeKind.REFERENCE =>
                return FromJSReference(desc, value, nullablePosition)
            case k where k == ArkTSTypeKind.ENUM =>
                return FromJSEnum(desc, value, nullablePosition)
            case k where k == ArkTSTypeKind.ARRAY_COPY =>
                return FromJSArrayCopy(desc, value, nullablePosition)
            case k where k == ArkTSTypeKind.TUPLE =>
                return FromJSTuple(desc, value, nullablePosition)
            case _ =>
                return ArkTSEmittedExpr()
        }
    }

    private func FromJSOptional(desc: ArkTSTypeDesc, value: String): ArkTSEmittedExpr {
        let inner = FromJS(desc.elements[0], value, true)
        let cond = CreateBinaryExpr(
            arktsMethod(CreateRefExpr(value), "isNull", []),
            arktsMethod(CreateRefExpr(value), "isUndefined", []),
            TokenKind.OR)
        let noneExpr = CreateMemberAccess(CreateRefExpr(ARKTS_OPTION), "None")
        let elseNodes = ArrayList<Node>(inner.pre)
        if (let Some(e) <- inner.expr) {
            elseNodes.add(arktsMethod(CreateRefExpr(ARKTS_OPTION), "Some", [e]))
        }
        return ArkTSEmittedExpr(arktsIf(cond, ArrayList<Node>([noneExpr]), elseExpr: CreateBlock(elseNodes)))
    }

    private func FromJSReference(desc: ArkTSTypeDesc, value: String, nullablePosition: Bool): ArkTSEmittedExpr {
        let emitted = ArkTSEmittedExpr()
        if (desc.reference.isNone()) {
            broken = true
            return emitted
        }
        var constructor = desc.reference.getOrThrow()
        if (IsArkTSPreparedInterface(constructor)) {
            if (desc.referenceImpl.isNone()) {
                broken = true
                return emitted
            }
            constructor = desc.referenceImpl.getOrThrow()
        }
        let name = ArkTSTypeDescName(desc)
        if (!nullablePosition) {
            emitted.pre.add(NullGuard(value, name))
            emitted.pre.add(UndefinedGuard(value, name))
        }
        emitted.pre.add(KindGuard(value, "isObject", "an object", name))
        emitted.expr = arktsCall(arktsDeclRef(constructor),
            [arktsMethod(CreateRefExpr(value), "asObject", []), CreateUnitExpr()])
        return emitted
    }

    private func NoteKindTag(kindTags: ArrayList<String>, tag: String): Unit {
        if (tag.isEmpty()) { return }
        if (!kindTags.contains(tag)) { kindTags.add(tag) }
    }

    private func EnumScalarPayloadGuard(scalar: String, value: String, kindTags: ArrayList<String>): EnumGuardResult {
        if (scalar == "String") {
            NoteKindTag(kindTags, "isString")
            return EnumGuardResult(tag: "isString", expr: arktsMethod(CreateRefExpr(value), "isString", []))
        }
        if (scalar == "Bool") {
            NoteKindTag(kindTags, "isBoolean")
            return EnumGuardResult(tag: "isBoolean", expr: arktsMethod(CreateRefExpr(value), "isBoolean", []))
        }
        if (scalar == "Int64" || scalar == "UInt64" || scalar == "BigInt") {
            NoteKindTag(kindTags, "isBigInt")
            return EnumGuardResult(tag: "isBigInt", expr: arktsMethod(CreateRefExpr(value), "isBigInt", []))
        }
        if (scalar == "Unit") {
            return EnumGuardResult(expr: CreateBinaryExpr(
                arktsMethod(CreateRefExpr(value), "isNull", []),
                arktsMethod(CreateRefExpr(value), "isUndefined", []),
                TokenKind.OR))
        }
        if (scalar == "Nothing") {
            return EnumGuardResult(expr: CreateBoolLit(false))
        }
        NoteKindTag(kindTags, "isNumber")
        return EnumGuardResult(tag: "isNumber", expr: arktsMethod(CreateRefExpr(value), "isNumber", []))
    }

    private func EnumNestedEnumGuard(payload: ArkTSTypeDesc, value: String, kindTags: ArrayList<String>): EnumGuardResult {
        var commonTag = ""
        for (member in payload.enumMembers) {
            var currentTag = ""
            if (member.kind == ArkTSEnumValueKind.NUMBER) {
                currentTag = "isNumber"
            } else if (member.kind == ArkTSEnumValueKind.STRING) {
                currentTag = "isString"
            } else if (member.kind == ArkTSEnumValueKind.BOOLEAN) {
                currentTag = "isBoolean"
            } else if (member.kind == ArkTSEnumValueKind.PAYLOAD && !member.payload.isEmpty()) {
                let res = EnumPayloadGuard(member.payload[0], value, kindTags)
                if (res.always || res.tag.isEmpty()) { return EnumGuardResult(always: true) }
                currentTag = res.tag
            } else {
                return EnumGuardResult(always: true)
            }
            if (commonTag.isEmpty()) {
                commonTag = currentTag
            } else if (commonTag != currentTag) {
                return EnumGuardResult(always: true)
            }
        }
        if (commonTag.isEmpty()) { return EnumGuardResult(always: true) }
        NoteKindTag(kindTags, commonTag)
        return EnumGuardResult(tag: commonTag, expr: arktsMethod(CreateRefExpr(value), commonTag, []))
    }

    private func EnumPayloadGuard(payload: ArkTSTypeDesc, value: String, kindTags: ArrayList<String>): EnumGuardResult {
        match (payload.kind) {
            case k where k == ArkTSTypeKind.SCALAR =>
                return EnumScalarPayloadGuard(payload.scalar, value, kindTags)
            case k where k == ArkTSTypeKind.REFERENCE =>
                NoteKindTag(kindTags, "isObject")
                return EnumGuardResult(tag: "isObject", expr: arktsMethod(CreateRefExpr(value), "isObject", []))
            case k where k == ArkTSTypeKind.ARRAY_COPY || k == ArkTSTypeKind.TUPLE =>
                NoteKindTag(kindTags, "isArray")
                return EnumGuardResult(tag: "isArray", expr: arktsMethod(CreateRefExpr(value), "isArray", []))
            case k where k == ArkTSTypeKind.OPTIONAL =>
                if (payload.elements.isEmpty()) { return EnumGuardResult(always: true) }
                let inner = EnumPayloadGuard(payload.elements[0], value, kindTags)
                if (inner.always || inner.expr.isNone()) { return EnumGuardResult(always: true) }
                let nullOrUndef = CreateBinaryExpr(
                    arktsMethod(CreateRefExpr(value), "isNull", []),
                    arktsMethod(CreateRefExpr(value), "isUndefined", []),
                    TokenKind.OR)
                return EnumGuardResult(expr: CreateBinaryExpr(nullOrUndef, inner.expr.getOrThrow(), TokenKind.OR))
            case k where k == ArkTSTypeKind.ENUM =>
                return EnumNestedEnumGuard(payload, value, kindTags)
            case _ =>
                return EnumGuardResult(always: true)
        }
    }

    private func EnumLiteralGuard(member: ArkTSEnumMember, value: String, kindTags: ArrayList<String>): Option<Expr> {
        match (member.kind) {
            case ArkTSEnumValueKind.NUMBER =>
                NoteKindTag(kindTags, "isNumber")
                return CreateBinaryExpr(
                    arktsMethod(CreateRefExpr(value), "isNumber", []),
                    CreateBinaryExpr(
                        arktsMethod(CreateRefExpr(value), "toNumber", []),
                        arktsTypeConv("Float64", arktsNumLit(member.value)),
                        TokenKind.EQUAL),
                    TokenKind.AND)
            case ArkTSEnumValueKind.STRING =>
                NoteKindTag(kindTags, "isString")
                return CreateBinaryExpr(
                    arktsMethod(CreateRefExpr(value), "isString", []),
                    CreateBinaryExpr(
                        arktsMethod(arktsMethod(CreateRefExpr(value), "asString", []), "toString", []),
                        arktsStrLit(member.value),
                        TokenKind.EQUAL),
                    TokenKind.AND)
            case ArkTSEnumValueKind.BOOLEAN =>
                NoteKindTag(kindTags, "isBoolean")
                return CreateBinaryExpr(
                    arktsMethod(CreateRefExpr(value), "isBoolean", []),
                    CreateBinaryExpr(
                        arktsMethod(CreateRefExpr(value), "toBoolean", []),
                        CreateBoolLit(member.value == "true"),
                        TokenKind.EQUAL),
                    TokenKind.AND)
            case _ =>
                return None
        }
    }

    private func FromJSEnum(desc: ArkTSTypeDesc, value: String, nullablePosition: Bool): ArkTSEmittedExpr {
        let emitted = ArkTSEmittedExpr()
        if (desc.reference.isNone() || desc.enumMembers.isEmpty()) {
            broken = true
            return emitted
        }
        let enumDecl = desc.reference.getOrThrow()
        let name = ArkTSTypeDescName(desc)
        if (!nullablePosition) {
            emitted.pre.add(NullGuard(value, name))
        }
        let kindTags = ArrayList<String>()
        let kindLabels = ArrayList<String>()
        let branches = ArrayList<EnumBranch>()
        var catchAllBody: Option<ArrayList<Node>> = None
        for (member in desc.enumMembers) {
            if (member.kind == ArkTSEnumValueKind.PAYLOAD) {
                if (member.payload.isEmpty()) { continue }
                let guard = EnumPayloadGuard(member.payload[0], value, kindTags)
                let inner = FromJS(member.payload[0], value)
                let body = ArrayList<Node>(inner.pre)
                if (let Some(e) <- inner.expr) {
                    body.add(arktsCall(arktsDeclMemberAccess(enumDecl, member.name), [e]))
                }
                if (guard.always || guard.expr.isNone()) {
                    catchAllBody = body
                    break
                }
                branches.add(EnumBranch(guard.expr.getOrThrow(), body))
                if (!kindLabels.contains("payload")) { kindLabels.add("payload") }
                continue
            }
            if (let Some(cond) <- EnumLiteralGuard(member, value, kindTags)) {
                branches.add(EnumBranch(cond, ArrayList<Node>([arktsDeclMemberAccess(enumDecl, member.name)])))
                let label = if (member.kind == ArkTSEnumValueKind.NUMBER) { "number" }
                    else if (member.kind == ArkTSEnumValueKind.STRING) { "string" }
                    else { "boolean" }
                if (!kindLabels.contains(label)) { kindLabels.add(label) }
            }
        }
        if (branches.isEmpty()) {
            if (let Some(body) <- catchAllBody) {
                emitted.expr = CreateBlock(body)
            }
            return emitted
        }
        var elseChain: Expr = if (let Some(body) <- catchAllBody) {
            CreateBlock(body)
        } else {
            let mismatchBlock = CreateBlock(ArrayList<Node>([
                ConversionThrow(ARKTS_MISMATCH + "not a " + ArkTSJoin(kindLabels, ", ") + " for " + name)
            ]))
            if (kindTags.isEmpty()) {
                mismatchBlock
            } else {
                var pred: Expr = arktsMethod(CreateRefExpr(value), kindTags[0], [])
                for (i in 1..kindTags.size) {
                    pred = CreateBinaryExpr(pred, arktsMethod(CreateRefExpr(value), kindTags[i], []), TokenKind.OR)
                }
                arktsIf(pred,
                    ArrayList<Node>([ConversionThrow(ARKTS_INVALID + "unknown value for " + name)]),
                    elseExpr: mismatchBlock)
            }
        }
        var idx = branches.size
        while (idx > 0) {
            idx--
            let b = branches[idx]
            elseChain = arktsIf(b.cond, b.body, elseExpr: elseChain)
        }
        emitted.expr = elseChain
        return emitted
    }

    private func FromJSArrayCopy(desc: ArkTSTypeDesc, value: String, nullablePosition: Bool): ArkTSEmittedExpr {
        let emitted = ArkTSEmittedExpr()
        let length = Fresh("length")
        let copy = Fresh("copy")
        let index = Fresh("index")
        let item = Fresh("item")
        let inner = FromJS(desc.elements[0], item)
        let name = ArkTSTypeDescName(desc)
        if (!nullablePosition) { emitted.pre.add(NullGuard(value, name)) }
        emitted.pre.add(KindGuard(value, "isArray", "an array", name))
        emitted.pre.add(arktsLet(length, CreateMemberAccess(arktsMethod(CreateRefExpr(value), "asArray", []), "size")))
        let lambdaNodes = ArrayList<Node>()
        lambdaNodes.add(arktsLet(item, arktsMethod(CreateRefExpr(value), "getElement", [CreateRefExpr(index)])))
        lambdaNodes.add(all: inner.pre)
        if (let Some(e) <- inner.expr) { lambdaNodes.add(e) }
        emitted.pre.add(arktsLet(copy, arktsGenericArrayCall(
            BuildTypeNode(desc.elements[0]),
            [CreateRefExpr(length), arktsLambda([index], lambdaNodes)])))
        emitted.expr = CreateRefExpr(copy)
        return emitted
    }

    private func FromJSTuple(desc: ArkTSTypeDesc, value: String, nullablePosition: Bool): ArkTSEmittedExpr {
        let emitted = ArkTSEmittedExpr()
        let name = ArkTSTypeDescName(desc)
        if (!nullablePosition) { emitted.pre.add(NullGuard(value, name)) }
        emitted.pre.add(KindGuard(value, "isArray", "an array", name))
        let length = Fresh("length")
        emitted.pre.add(arktsLet(length, CreateMemberAccess(arktsMethod(CreateRefExpr(value), "asArray", []), "size")))
        emitted.pre.add(arktsIf(
            CreateBinaryExpr(CreateRefExpr(length), arktsIntLit(desc.elements.size.toString()), TokenKind.NOTEQ),
            ArrayList<Node>([ConversionThrow(ARKTS_MISMATCH + "not a " + desc.elements.size.toString() +
                "-element array for " + name)])))
        let converted = ArrayList<Expr>()
        for (i in 0..desc.elements.size) {
            let item = Fresh("item")
            emitted.pre.add(arktsLet(item, arktsMethod(CreateRefExpr(value), "getElement", [arktsIntLit(i.toString())])))
            let part = Fresh("part")
            let inner = FromJS(desc.elements[i], item)
            emitted.pre.add(all: inner.pre)
            let typeAnnotation: Option<Type> = if (desc.elements[i].kind == ArkTSTypeKind.OPTIONAL) {
                BuildTypeNode(desc.elements[i])
            } else { None }
            if (let Some(e) <- inner.expr) {
                emitted.pre.add(arktsLet(part, e, typeNode: typeAnnotation))
            }
            converted.add(CreateRefExpr(part))
        }
        emitted.expr = arktsTupleLit(converted)
        return emitted
    }

    private func ScalarFromJS(typeName: String, value: String, nullablePosition: Bool): ArkTSEmittedExpr {
        if (let Some((lower, upper)) <- ArkTSNarrowBounds(typeName)) {
            return ScalarFromJSNarrow(typeName, value, nullablePosition, lower, upper)
        }
        if (typeName == "Rune") { return ScalarFromJSRune(typeName, value, nullablePosition) }
        if (typeName == "Int64" || typeName == "UInt64" || typeName == "BigInt") {
            return ScalarFromJSBigInt(typeName, value, nullablePosition)
        }
        if (typeName == "String" || typeName == "Bool" || typeName == "Float16" || typeName == "Float32" || typeName == "Float64") {
            return ScalarFromJSStringOrFloat(typeName, value, nullablePosition)
        }
        if (typeName == "Unit") { return ScalarFromJSUnit(value) }
        if (typeName == "Nothing") {
            return ArkTSEmittedExpr(arktsThrow(arktsCallName(ARKTS_NEVER_EXCEPTION, [arktsStrLit(ARKTS_NEVER_MESSAGE)])))
        }
        throw IllegalStateException("unhandled ArkTS scalar: " + typeName)
    }

    private func ScalarFromJSNarrow(typeName: String, value: String, nullablePosition: Bool,
        lower: String, upper: String): ArkTSEmittedExpr {
        let emitted = ArkTSEmittedExpr()
        let number = Fresh("num")
        if (!nullablePosition) { emitted.pre.add(NullGuard(value, typeName)) }
        emitted.pre.add(KindGuard(value, "isNumber", "a number", typeName))
        emitted.pre.add(arktsLet(number, arktsMethod(CreateRefExpr(value), "toNumber", [])))
        emitted.pre.add(arktsIf(
            CreateBinaryExpr(
                CreateBinaryExpr(CreateRefExpr(number), CreateRefExpr(number), TokenKind.SUB),
                arktsFloatLit("0.0"), TokenKind.NOTEQ),
            ArrayList<Node>([ConversionThrow(ARKTS_INVALID + "not a finite number for " + typeName)])))
        emitted.pre.add(arktsIf(
            CreateBinaryExpr(
                CreateBinaryExpr(CreateRefExpr(number), arktsFloatLit(lower), TokenKind.LT),
                CreateBinaryExpr(CreateRefExpr(number), arktsFloatLit(upper), TokenKind.GT),
                TokenKind.OR),
            ArrayList<Node>([ConversionThrow(ARKTS_INVALID + "out of " + typeName + " range",
                gotExpr: arktsMethod(CreateRefExpr(number), "toString", []))])))
        emitted.pre.add(arktsIf(
            CreateBinaryExpr(
                CreateRefExpr(number),
                arktsTypeConv("Float64", arktsTypeConv("Int64", CreateRefExpr(number))),
                TokenKind.NOTEQ),
            ArrayList<Node>([ConversionThrow(ARKTS_INVALID + "not an integer for " + typeName)])))
        emitted.expr = arktsTypeConv(typeName, CreateRefExpr(number))
        return emitted
    }

    private func ScalarFromJSRune(typeName: String, value: String, nullablePosition: Bool): ArkTSEmittedExpr {
        let emitted = ArkTSEmittedExpr()
        let number = Fresh("num")
        if (!nullablePosition) { emitted.pre.add(NullGuard(value, typeName)) }
        emitted.pre.add(KindGuard(value, "isNumber", "a number", typeName))
        emitted.pre.add(arktsLet(number, arktsMethod(CreateRefExpr(value), "toNumber", [])))
        emitted.pre.add(arktsIf(
            CreateBinaryExpr(
                CreateBinaryExpr(CreateRefExpr(number), CreateRefExpr(number), TokenKind.SUB),
                arktsFloatLit("0.0"), TokenKind.NOTEQ),
            ArrayList<Node>([ConversionThrow(ARKTS_INVALID + "not a finite number for Rune")])))
        emitted.pre.add(arktsIf(
            CreateBinaryExpr(
                CreateBinaryExpr(CreateRefExpr(number), arktsFloatLit("0.0"), TokenKind.LT),
                CreateBinaryExpr(CreateRefExpr(number), arktsFloatLit("1114111.0"), TokenKind.GT),
                TokenKind.OR),
            ArrayList<Node>([ConversionThrow(ARKTS_INVALID + "not a Unicode scalar value for Rune")])))
        emitted.pre.add(arktsIf(
            CreateBinaryExpr(
                CreateRefExpr(number),
                arktsTypeConv("Float64", arktsTypeConv("Int64", CreateRefExpr(number))),
                TokenKind.NOTEQ),
            ArrayList<Node>([ConversionThrow(ARKTS_INVALID + "not an integer for Rune")])))
        emitted.pre.add(arktsIf(
            CreateBinaryExpr(
                CreateBinaryExpr(CreateRefExpr(number), arktsFloatLit("55296.0"), TokenKind.GE),
                CreateBinaryExpr(CreateRefExpr(number), arktsFloatLit("57343.0"), TokenKind.LE),
                TokenKind.AND),
            ArrayList<Node>([ConversionThrow(ARKTS_INVALID + "surrogate code point for Rune")])))
        emitted.expr = arktsTypeConv("Rune", arktsTypeConv("UInt32", CreateRefExpr(number)))
        return emitted
    }

    private func ScalarFromJSBigInt(typeName: String, value: String, nullablePosition: Bool): ArkTSEmittedExpr {
        let emitted = ArkTSEmittedExpr()
        if (!nullablePosition) { emitted.pre.add(NullGuard(value, typeName)) }
        emitted.pre.add(KindGuard(value, "isBigInt", "a bigint", typeName))
        if (typeName == "BigInt") {
            emitted.expr = arktsMethod(arktsMethod(CreateRefExpr(value), "asBigInt", []), "toBigInt", [])
            return emitted
        }
        let big = Fresh("big")
        emitted.pre.add(arktsLet(big, arktsMethod(arktsMethod(CreateRefExpr(value), "asBigInt", []), "toBigInt", [])))
        if (typeName == "Int64") {
            emitted.pre.add(arktsIf(
                CreateBinaryExpr(CreateRefExpr(big),
                    arktsCallName("BigInt", [arktsTypeConv("Int64", arktsIntLit("-9223372036854775808"))]),
                    TokenKind.LT),
                ArrayList<Node>([ConversionThrow(ARKTS_INVALID + "below Int64 range",
                    gotExpr: arktsMethod(CreateRefExpr(big), "toString", []))])))
            emitted.pre.add(arktsIf(
                CreateBinaryExpr(CreateRefExpr(big),
                    arktsCallName("BigInt", [arktsTypeConv("Int64", arktsIntLit("9223372036854775807"))]),
                    TokenKind.GT),
                ArrayList<Node>([ConversionThrow(ARKTS_INVALID + "above Int64 range",
                    gotExpr: arktsMethod(CreateRefExpr(big), "toString", []))])))
            emitted.expr = arktsMethod(CreateRefExpr(big), "toInt64", [])
            return emitted
        }
        emitted.pre.add(arktsIf(
            CreateBinaryExpr(CreateRefExpr(big),
                arktsCallName("BigInt", [arktsTypeConv("Int64", arktsIntLit("0"))]),
                TokenKind.LT),
            ArrayList<Node>([ConversionThrow(ARKTS_INVALID + "negative BigInt for UInt64",
                gotExpr: arktsMethod(CreateRefExpr(big), "toString", []))])))
        emitted.pre.add(arktsIf(
            CreateBinaryExpr(CreateRefExpr(big),
                arktsCallName("BigInt", [arktsTypeConv("UInt64", arktsIntLit("18446744073709551615u64"))]),
                TokenKind.GT),
            ArrayList<Node>([ConversionThrow(ARKTS_INVALID + "above UInt64 range",
                gotExpr: arktsMethod(CreateRefExpr(big), "toString", []))])))
        emitted.expr = arktsMethod(CreateRefExpr(big), "toUInt64", [])
        return emitted
    }

    private func ScalarFromJSStringOrFloat(typeName: String, value: String, nullablePosition: Bool): ArkTSEmittedExpr {
        let emitted = ArkTSEmittedExpr()
        if (!nullablePosition) { emitted.pre.add(NullGuard(value, typeName)) }
        if (typeName == "String") {
            emitted.pre.add(KindGuard(value, "isString", "a string", typeName))
            emitted.expr = arktsMethod(arktsMethod(CreateRefExpr(value), "asString", []), "toString", [])
        } else if (typeName == "Bool") {
            emitted.pre.add(KindGuard(value, "isBoolean", "a boolean", typeName))
            emitted.expr = arktsMethod(CreateRefExpr(value), "toBoolean", [])
        } else if (let Some((lower, upper)) <- ArkTSFloatBounds(typeName)) {
            emitted.pre.add(KindGuard(value, "isNumber", "a number", typeName))
            let number = Fresh("num")
            emitted.pre.add(arktsLet(number, arktsMethod(CreateRefExpr(value), "toNumber", [])))
            let isFinite = CreateBinaryExpr(
                CreateBinaryExpr(CreateRefExpr(number), CreateRefExpr(number), TokenKind.SUB),
                arktsFloatLit("0.0"), TokenKind.EQUAL)
            let outOfRange = CreateBinaryExpr(
                CreateBinaryExpr(CreateRefExpr(number), arktsFloatLit(lower), TokenKind.LT),
                CreateBinaryExpr(CreateRefExpr(number), arktsFloatLit(upper), TokenKind.GT),
                TokenKind.OR)
            emitted.pre.add(arktsIf(
                CreateBinaryExpr(isFinite, outOfRange, TokenKind.AND),
                ArrayList<Node>([ConversionThrow(ARKTS_INVALID + "out of " + typeName + " range")])))
            emitted.expr = arktsTypeConv(typeName, CreateRefExpr(number))
        } else {
            emitted.pre.add(KindGuard(value, "isNumber", "a number", typeName))
            emitted.expr = arktsMethod(CreateRefExpr(value), "toNumber", [])
        }
        return emitted
    }

    private func ScalarFromJSUnit(value: String): ArkTSEmittedExpr {
        let cond = CreateBinaryExpr(
            arktsMethod(CreateRefExpr(value), "isNull", []),
            arktsMethod(CreateRefExpr(value), "isUndefined", []),
            TokenKind.OR)
        return ArkTSEmittedExpr(arktsIf(cond,
            ArrayList<Node>([CreateUnitExpr()]),
            elseExpr: CreateBlock(ArrayList<Node>([ConversionThrow(ARKTS_MISMATCH + "not null or undefined for Unit")]))))
    }

    public func EmitArguments(types: ArrayList<ArkTSTypeDesc>, count: Int64): ArrayList<String> {
        let args = ArrayList<String>()
        for (i in 0..count) {
            let emitted = ToJS(types[i], ArgRef(i))
            let local = Fresh("arg")
            stmts.add(all: emitted.pre)
            if (let Some(e) <- emitted.expr) { stmts.add(arktsLet(local, e)) }
            args.add(local)
        }
        return args
    }

    public func EmitRestCallArray(element: ArkTSTypeDesc, restIndex: Int64, fixed: ArrayList<String>): Expr {
        let items = Fresh("rest")
        let index = Fresh("index")
        let item = Fresh("elem")
        let inner = ToJS(element, CreateRefExpr(item))
        let restLambdaNodes = ArrayList<Node>()
        restLambdaNodes.add(arktsLet(item, arktsSubscript(ArgRef(restIndex), CreateRefExpr(index))))
        restLambdaNodes.add(all: inner.pre)
        if (let Some(e) <- inner.expr) { restLambdaNodes.add(e) }
        stmts.add(arktsLet(items, arktsGenericArrayCall(
            arktsJSValueType(),
            [CreateMemberAccess(ArgRef(restIndex), "size"), arktsLambda([index], restLambdaNodes)])))
        if (fixed.isEmpty()) { return CreateRefExpr(items) }
        let callIndex = Fresh("index")
        let callArgs = Fresh("args")
        let selector = CreateRefExpr(callIndex)
        let cases = ArrayList<MatchCase>()
        for (i in 0..fixed.size) {
            let pat = ConstPattern()
            pat.literal = arktsIntLit(i.toString())
            pat.EnableAttr(Attribute.COMPILER_ADD)
            cases.add(arktsMatchCase(pat, ArrayList<Node>([CreateRefExpr(fixed[i])]), selector))
        }
        let wild = WildcardPattern()
        wild.EnableAttr(Attribute.COMPILER_ADD)
        let restLookup = arktsSubscript(CreateRefExpr(items),
            CreateBinaryExpr(CreateRefExpr(callIndex), arktsIntLit(fixed.size.toString()), TokenKind.SUB))
        cases.add(arktsMatchCase(wild, ArrayList<Node>([restLookup]), selector))
        let totalLen = CreateBinaryExpr(arktsIntLit(fixed.size.toString()),
            CreateMemberAccess(ArgRef(restIndex), "size"), TokenKind.ADD)
        stmts.add(arktsLet(callArgs, arktsGenericArrayCall(
            arktsJSValueType(),
            [totalLen, arktsLambda([callIndex], ArrayList<Node>([arktsMatchExpr(selector, cases)]))])))
        return CreateRefExpr(callArgs)
    }

    public func EmitOptionalCallArray(types: ArrayList<ArkTSTypeDesc>, optionalStart: Int64, args: ArrayList<String>): Expr {
        let last = Fresh("last")
        let callIndex = Fresh("index")
        let callArgs = Fresh("args")
        var lastExpr: Expr = CreateBlock(ArrayList<Node>([arktsIntLit((optionalStart - 1).toString())]))
        for (position in optionalStart..types.size) {
            lastExpr = arktsIf(
                arktsMethod(ArgRef(position), "isSome", []),
                ArrayList<Node>([arktsIntLit(position.toString())]),
                elseExpr: lastExpr)
        }
        stmts.add(arktsLet(last, lastExpr))
        let selector = CreateRefExpr(callIndex)
        let cases = ArrayList<MatchCase>()
        for (i in 0..args.size) {
            let pat = ConstPattern()
            pat.literal = arktsIntLit(i.toString())
            pat.EnableAttr(Attribute.COMPILER_ADD)
            cases.add(arktsMatchCase(pat, ArrayList<Node>([CreateRefExpr(args[i])]), selector))
        }
        let wild = WildcardPattern()
        wild.EnableAttr(Attribute.COMPILER_ADD)
        cases.add(arktsMatchCase(wild,
            ArrayList<Node>([arktsMethod(arktsMethod(CtxRef(), "undefined", []), "toJSValue", [])]), selector))
        let totalLen = CreateBinaryExpr(CreateRefExpr(last), arktsIntLit("1"), TokenKind.ADD)
        stmts.add(arktsLet(callArgs, arktsGenericArrayCall(
            arktsJSValueType(),
            [totalLen, arktsLambda([callIndex], ArrayList<Node>([arktsMatchExpr(selector, cases)]))])))
        return CreateRefExpr(callArgs)
    }

    public func BuildCallArgsExpr(types: ArrayList<ArkTSTypeDesc>, args: ArrayList<String>, restIndex: Int64,
        start: Int64): Expr {
        var optionalStart = start
        if (optionalStart == ARKTS_DERIVE_OPTIONAL) {
            optionalStart = types.size
            while (optionalStart > 0 && types[optionalStart - 1].kind == ArkTSTypeKind.OPTIONAL) {
                optionalStart--
            }
        }
        if (restIndex != ARKTS_NO_REST) {
            return EmitRestCallArray(types[restIndex].elements[0], restIndex, args)
        }
        if (optionalStart < types.size) {
            return EmitOptionalCallArray(types, optionalStart, args)
        }
        if (args.isEmpty()) { return arktsGenericArrayCall(arktsJSValueType(), []) }
        let elems = ArrayList<Expr>()
        for (a in args) { elems.add(CreateRefExpr(a)) }
        return arktsArrayLit(elems)
    }

    public func EmitClassValuePreamble(namespaceDepth: Int64, receiver: ArkTSReceiverKind, classValue: String): Unit {
        var recv = prefix + "module"
        let globalReceiver = receiver == ArkTSReceiverKind.GLOBAL
        let contextText = FailureContext("class", bindings.className)
        let recvInit: Expr = if (globalReceiver) {
            CreateMemberAccess(CtxRef(), "global")
        } else {
            arktsMethod(arktsMethod(CtxRef(), "requireArkModule", [arktsStrLit(bindings.moduleName)]), "asObject", [])
        }
        stmts.add(arktsLet(recv, recvInit))
        for (i in 0..namespaceDepth) {
            let value = prefix + "nsvalue_" + i.toString()
            let next = prefix + "namespace_" + i.toString()
            EmitNamespaceGuard(recv, value, next, i, contextText, globalReceiver)
            recv = next
        }
        EmitExportGuard(recv, classValue, bindings.className, contextText, globalReceiver, namespaceDepth)
    }

    public func BuildPrologue(): ArrayList<Node> {
        let ctxName = prefix + "context"
        let nodes = ArrayList<Node>()
        let currentCall = arktsMethod(CreateRefExpr(ARKTS_CONTEXT_ABI_PACKAGE), ARKTS_CONTEXT_CURRENT, [])
        nodes.add(arktsLet(ctxName, currentCall, typeNode: arktsJSContextType()))
        if (!ctxUsed) {
            let discard = VarWithPatternDecl()
            discard.isVar = false
            discard.irrefutablePattern = WildcardPattern()
            discard.initializer = CreateMemberAccess(CreateRefExpr(ctxName), "env")
            discard.EnableAttr(Attribute.COMPILER_ADD)
            discard.toBeCompiled = true
            nodes.add(discard)
        }
        return nodes
    }

    public func FinishBody(): Block {
        let nodes = BuildPrologue()
        nodes.add(all: stmts)
        return CreateBlock(nodes)
    }

    public func FinishSuperBody(): Block {
        let inner = BuildPrologue()
        inner.add(all: stmts)
        let thunk = arktsLambda([], inner)
        let superCall = CreateCallExpr(CreateRefExpr("super"), ArrayList<FuncArg>([
            CreateFuncArg(thunk),
            CreateFuncArg(CreateUnitExpr())
        ]))
        return CreateBlock(ArrayList<Node>([superCall]))
    }

    public func FinishReturn(resultType: ArkTSTypeDesc, resultName: String,
        prependPrologue!: Bool = true): Option<Block> {
        if (resultType.kind == ArkTSTypeKind.SCALAR && resultType.scalar == "Nothing") {
            stmts.add(arktsThrow(arktsCallName(ARKTS_NEVER_EXCEPTION, [arktsStrLit(ARKTS_NEVER_MESSAGE)])))
            return if (prependPrologue) { FinishBody() } else { CreateBlock(stmts) }
        }
        let emitted = FromJS(resultType, resultName)
        if (broken || emitted.expr.isNone()) { return None }
        stmts.add(all: emitted.pre)
        stmts.add(CreateReturnExpr(emitted.expr.getOrThrow()))
        return if (prependPrologue) { FinishBody() } else { CreateBlock(stmts) }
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

private func ArkTSWrapperSignatureSupported(types: ArrayList<ArkTSTypeDesc>, resultType: ArkTSTypeDesc,
    restIndex: Int64): Bool {
    let rest = restIndex != ARKTS_NO_REST
    if (rest && (restIndex + 1 != types.size || types[restIndex].kind != ArkTSTypeKind.ARRAY_COPY)) {
        return false
    }
    for (typeName in types) {
        if (!ArkTSTypeDescGeneratable(typeName) || ArkTSTypeDescContainsNothing(typeName)) {
            return false
        }
    }
    return ArkTSTypeDescGeneratable(resultType)
}

public func ArkTSForeignWrapperBody(types: ArrayList<ArkTSTypeDesc>, resultType: ArkTSTypeDesc,
    namespaceDepth: Int64, prefix: String, restIndex: Int64, receiver: ArkTSReceiverKind, optionalStart: Int64,
    bindings: ArkTSWrapperBindings): Option<Block> {
    if (!ArkTSWrapperSignatureSupported(types, resultType, restIndex)) { return None }
    let emitter = ArkTSASTEmitter(prefix, bindings)
    let ctxName = prefix + "context"
    var recv = prefix + "module"
    let globalReceiver = receiver == ArkTSReceiverKind.GLOBAL
    let contextText = emitter.FailureContext("function", bindings.exportName)

    emitter.stmts.add(arktsLet(ctxName,
        arktsMethod(CreateRefExpr(ARKTS_CONTEXT_ABI_PACKAGE), ARKTS_CONTEXT_CURRENT, []),
        typeNode: arktsJSContextType()))
    let recvInit: Expr = if (globalReceiver) {
        CreateMemberAccess(emitter.CtxRef(), "global")
    } else {
        arktsMethod(arktsMethod(emitter.CtxRef(), "requireArkModule", [arktsStrLit(bindings.moduleName)]), "asObject", [])
    }
    emitter.stmts.add(arktsLet(recv, recvInit))
    for (i in 0..namespaceDepth) {
        let value = emitter.Fresh("nsvalue")
        let next = prefix + "namespace_" + i.toString()
        emitter.EmitNamespaceGuard(recv, value, next, i, contextText, globalReceiver)
        recv = next
    }
    let fixed = if (restIndex == ARKTS_NO_REST) { types.size } else { restIndex }
    let args = emitter.EmitArguments(types, fixed)
    let result = prefix + "result"
    let callArgsExpr = emitter.BuildCallArgsExpr(types, args, restIndex, optionalStart)
    let target = emitter.Fresh("target")
    let error = emitter.Fresh("error")
    emitter.EmitExportGuard(recv, target, bindings.exportName, contextText, globalReceiver, namespaceDepth, errorName: error)
    emitter.EmitCallableGuard(target, contextText, ": the export is not a function")
    let callExpr = arktsMethod(CreateRefExpr(recv), "callMethod", [arktsStrLit(bindings.exportName), callArgsExpr])
    emitter.stmts.add(arktsLet(result, emitter.CallTranslation(callExpr, contextText, error)))
    return emitter.FinishReturn(resultType, result, prependPrologue: false)
}

public func ArkTSGlobalVariableGetterBody(valueType: ArkTSTypeDesc, namespaceDepth: Int64, prefix: String,
    receiver: ArkTSReceiverKind, bindings: ArkTSWrapperBindings): Option<Block> {
    if (!ArkTSTypeDescGeneratable(valueType)) { return None }
    let emitter = ArkTSASTEmitter(prefix, bindings)
    let ctxName = prefix + "context"
    var recv = prefix + "module"
    let globalReceiver = receiver == ArkTSReceiverKind.GLOBAL
    let contextText = emitter.FailureContext("variable", bindings.exportName)

    emitter.stmts.add(arktsLet(ctxName,
        arktsMethod(CreateRefExpr(ARKTS_CONTEXT_ABI_PACKAGE), ARKTS_CONTEXT_CURRENT, []),
        typeNode: arktsJSContextType()))
    let recvInit: Expr = if (globalReceiver) {
        CreateMemberAccess(emitter.CtxRef(), "global")
    } else {
        arktsMethod(arktsMethod(emitter.CtxRef(), "requireArkModule", [arktsStrLit(bindings.moduleName)]), "asObject", [])
    }
    emitter.stmts.add(arktsLet(recv, recvInit))
    for (i in 0..namespaceDepth) {
        let value = emitter.Fresh("nsvalue")
        let next = prefix + "namespace_" + i.toString()
        emitter.EmitNamespaceGuard(recv, value, next, i, contextText, globalReceiver)
        recv = next
    }
    let value = emitter.Fresh("value")
    let error = emitter.Fresh("error")
    emitter.EmitExportGuard(recv, value, bindings.exportName, contextText, globalReceiver, namespaceDepth,
        errorName: error, undefinedIsMissing: valueType.kind != ArkTSTypeKind.OPTIONAL)
    return emitter.FinishReturn(valueType, value, prependPrologue: false)
}

public func ArkTSClassMethodBody(types: ArrayList<ArkTSTypeDesc>, resultType: ArkTSTypeDesc,
    namespaceDepth: Int64, prefix: String, restIndex: Int64, memberReceiver: ArkTSMemberReceiver,
    receiver: ArkTSReceiverKind, optionalStart: Int64, ownerKind: String,
    bindings: ArkTSWrapperBindings): Option<Block> {
    if (!ArkTSWrapperSignatureSupported(types, resultType, restIndex)) { return None }
    let emitter = ArkTSASTEmitter(prefix, bindings)
    let staticMember = memberReceiver == ArkTSMemberReceiver.STATIC
    let receiverExpr: () -> Expr = if (staticMember) {
        let classValue = prefix + "classvalue"
        emitter.EmitClassValuePreamble(namespaceDepth, receiver, classValue)
        { => CreateRefExpr(classValue) }
    } else {
        { => arktsMethod(emitter.SelfRef(), ARKTS_CLASS_REF_ACCESSOR, []) }
    }
    let fixed = if (restIndex == ARKTS_NO_REST) { types.size } else { restIndex }
    let args = emitter.EmitArguments(types, fixed)
    let result = prefix + "result"
    let argArray: Expr = if (restIndex != ARKTS_NO_REST) {
        emitter.EmitRestCallArray(types[restIndex].elements[0], restIndex, args)
    } else if (optionalStart < args.size) {
        emitter.EmitOptionalCallArray(types, optionalStart, args)
    } else if (args.isEmpty()) {
        arktsGenericArrayCall(arktsJSValueType(), [])
    } else {
        let elems = ArrayList<Expr>()
        for (a in args) { elems.add(CreateRefExpr(a)) }
        arktsArrayLit(elems)
    }
    let contextText = emitter.MemberFailureContext(ownerKind, bindings.className, bindings.memberName)
    let target = emitter.Fresh("target")
    let error = emitter.Fresh("error")
    emitter.EmitMemberGuard(receiverExpr(), target, bindings.memberName, contextText)
    emitter.EmitCallableGuard(target, contextText, " is not a function")
    let callExpr: Expr = if (staticMember) {
        CreateCallExpr(
            CreateMemberAccess(arktsMethod(CreateRefExpr(target), "asFunction", []), "call"),
            ArrayList<FuncArg>([CreateFuncArg(argArray), CreateFuncArg(receiverExpr(), "thisArg")]))
    } else {
        arktsMethod(receiverExpr(), "callMethod", [arktsStrLit(bindings.memberName), argArray])
    }
    emitter.stmts.add(arktsLet(result, emitter.CallTranslation(callExpr, contextText, error)))
    return emitter.FinishReturn(resultType, result)
}

public func ArkTSClassConstructorBody(types: ArrayList<ArkTSTypeDesc>, namespaceDepth: Int64, prefix: String,
    restIndex: Int64, receiver: ArkTSReceiverKind, optionalStart: Int64, form: ArkTSConstructorForm,
    bindings: ArkTSWrapperBindings): Option<Block> {
    if (restIndex != ARKTS_NO_REST &&
        (restIndex + 1 != types.size || types[restIndex].kind != ArkTSTypeKind.ARRAY_COPY)) {
        return None
    }
    for (typeName in types) {
        if (!ArkTSTypeDescGeneratable(typeName) || ArkTSTypeDescContainsNothing(typeName)) {
            return None
        }
    }
    let emitter = ArkTSASTEmitter(prefix, bindings)
    let classValue = prefix + "classvalue"
    let contextText = emitter.FailureContext("class", bindings.className)
    emitter.EmitClassValuePreamble(namespaceDepth, receiver, classValue)
    emitter.EmitCallableGuard(classValue, contextText, ": the export is not a constructor")
    let clazz = prefix + "class"
    emitter.stmts.add(arktsLet(clazz, arktsMethod(CreateRefExpr(classValue), "asClass", [])))
    let fixed = if (restIndex == ARKTS_NO_REST) { types.size } else { restIndex }
    let args = emitter.EmitArguments(types, fixed)
    let object = prefix + "object"
    let optionals = restIndex == ARKTS_NO_REST && optionalStart < args.size
    let newArgs = ArrayList<Expr>()
    if (restIndex != ARKTS_NO_REST) {
        newArgs.add(emitter.EmitRestCallArray(types[restIndex].elements[0], restIndex, args))
    } else if (optionals) {
        newArgs.add(emitter.EmitOptionalCallArray(types, optionalStart, args))
    } else if (args.size == 1) {
        newArgs.add(CreateRefExpr(args[0]))
    } else if (args.size > 1) {
        let elems = ArrayList<Expr>()
        for (a in args) { elems.add(CreateRefExpr(a)) }
        newArgs.add(arktsArrayLit(elems))
    }
    let error = emitter.Fresh("error")
    let newExpr = arktsMethod(CreateRefExpr(clazz), "new", newArgs.toArray())
    emitter.stmts.add(arktsLet(object, emitter.CallTranslation(newExpr, contextText, error)))
    if (form == ArkTSConstructorForm.SUPER_THUNK) {
        emitter.stmts.add(arktsMethod(CreateRefExpr(object), "asObject", []))
        return emitter.FinishSuperBody()
    }
    emitter.stmts.add(CreateAssignExpr(
        CreateMemberAccess(emitter.SelfRef(), ARKTS_CLASS_REF_FIELD),
        arktsMethod(CreateRefExpr(object), "asObject", [])))
    return emitter.FinishBody()
}

public func ArkTSClassPropertyBody(valueType: ArkTSTypeDesc, setter: Bool,
    memberReceiver: ArkTSMemberReceiver, namespaceDepth: Int64, prefix: String, receiver: ArkTSReceiverKind,
    bindings: ArkTSWrapperBindings): Option<Block> {
    if (!ArkTSTypeDescGeneratable(valueType) || ArkTSTypeDescContainsNothing(valueType)) { return None }
    let emitter = ArkTSASTEmitter(prefix, bindings)
    let objectExpr: Expr = if (memberReceiver == ArkTSMemberReceiver.STATIC) {
        let classValue = prefix + "classvalue"
        emitter.EmitClassValuePreamble(namespaceDepth, receiver, classValue)
        CreateRefExpr(classValue)
    } else {
        arktsMethod(emitter.SelfRef(), ARKTS_CLASS_REF_ACCESSOR, [])
    }
    let contextText = emitter.MemberFailureContext("class", bindings.className, bindings.memberName)
    if (setter) {
        let value = emitter.ToJS(valueType, emitter.ArgRef(0))
        emitter.stmts.add(all: value.pre)
        let error = emitter.Fresh("error")
        let setExpr = arktsMethod(objectExpr, "setProperty", [arktsStrLit(bindings.memberName), value.expr.getOrThrow()])
        emitter.stmts.add(emitter.CallTranslation(setExpr, contextText, error))
        return emitter.FinishBody()
    }
    let result = prefix + "result"
    let error = emitter.Fresh("error")
    let getExpr = arktsMethod(objectExpr, "getProperty", [arktsStrLit(bindings.memberName)])
    emitter.stmts.add(arktsLet(result, emitter.CallTranslation(getExpr, contextText, error)))
    return emitter.FinishReturn(valueType, result)
}

public func ArkTSInterfaceCallBody(types: ArrayList<ArkTSTypeDesc>, resultType: ArkTSTypeDesc, prefix: String,
    bindings: ArkTSWrapperBindings): Option<Block> {
    for (typeName in types) {
        if (!ArkTSTypeDescGeneratable(typeName) || ArkTSTypeDescContainsNothing(typeName)) { return None }
    }
    if (!ArkTSTypeDescGeneratable(resultType)) { return None }
    let emitter = ArkTSASTEmitter(prefix, bindings)
    let contextText = emitter.MemberFailureContext("interface", bindings.className, bindings.memberName)
    let self = emitter.Fresh("self")
    let selfValue = emitter.Fresh("selfvalue")
    let function = emitter.Fresh("function")
    emitter.stmts.add(arktsLet(self, arktsMethod(emitter.SelfRef(), ARKTS_CLASS_REF_ACCESSOR, [])))
    emitter.stmts.add(arktsLet(selfValue, arktsMethod(CreateRefExpr(self), "toJSValue", [])))
    emitter.EmitCallableGuard(selfValue, contextText, " is not callable")
    emitter.stmts.add(arktsLet(function, arktsMethod(CreateRefExpr(selfValue), "asFunction", [])))
    let args = emitter.EmitArguments(types, types.size)
    let result = emitter.Fresh("result")
    let error = emitter.Fresh("error")
    let argArray: Expr = if (args.isEmpty()) {
        arktsGenericArrayCall(arktsJSValueType(), [])
    } else {
        let elems = ArrayList<Expr>()
        for (a in args) { elems.add(CreateRefExpr(a)) }
        arktsArrayLit(elems)
    }
    let callExpr = CreateCallExpr(
        CreateMemberAccess(CreateRefExpr(function), "call"),
        ArrayList<FuncArg>([CreateFuncArg(argArray), CreateFuncArg(CreateRefExpr(selfValue), "thisArg")]))
    emitter.stmts.add(arktsLet(result, emitter.CallTranslation(callExpr, contextText, error)))
    return emitter.FinishReturn(resultType, result)
}

public func ArkTSInterfaceIndexBody(keyType: ArkTSTypeDesc, valueType: ArkTSTypeDesc, setter: Bool,
    prefix: String, ownerKind: String, bindings: ArkTSWrapperBindings): Option<Block> {
    if (!ArkTSTypeDescGeneratable(keyType) || ArkTSTypeDescContainsNothing(keyType) ||
        !ArkTSTypeDescGeneratable(valueType) || ArkTSTypeDescContainsNothing(valueType)) {
        return None
    }
    let stringKey = keyType.kind == ArkTSTypeKind.SCALAR && keyType.scalar == "String"
    let numberKey = keyType.kind == ArkTSTypeKind.SCALAR && keyType.scalar == "Float64"
    if (!stringKey && !numberKey) { return None }
    let emitter = ArkTSASTEmitter(prefix, bindings)
    let self = emitter.Fresh("self")
    emitter.stmts.add(arktsLet(self, arktsMethod(emitter.SelfRef(), ARKTS_CLASS_REF_ACCESSOR, [])))
    var keyExpr: Expr = emitter.ArgRef(0)
    if (numberKey) {
        let number = emitter.Fresh("keynum")
        let canonical = emitter.Fresh("key")
        emitter.stmts.add(arktsLet(number, keyExpr))
        emitter.stmts.add(arktsIf(
            CreateBinaryExpr(
                CreateBinaryExpr(CreateRefExpr(number), CreateRefExpr(number), TokenKind.SUB),
                arktsFloatLit("0.0"), TokenKind.NOTEQ),
            ArrayList<Node>([emitter.ConversionThrow(ARKTS_INVALID + "not a finite number for an index key")])))
        emitter.stmts.add(arktsIf(
            CreateBinaryExpr(
                CreateBinaryExpr(CreateRefExpr(number), arktsFloatLit("-9.223372036854776e18"), TokenKind.LT),
                CreateBinaryExpr(CreateRefExpr(number), arktsFloatLit("9.223372036854776e18"), TokenKind.GE),
                TokenKind.OR),
            ArrayList<Node>([emitter.ConversionThrow(ARKTS_INVALID + "index key out of Int64 range")])))
        emitter.stmts.add(arktsIf(
            CreateBinaryExpr(
                CreateRefExpr(number),
                arktsTypeConv("Float64", arktsTypeConv("Int64", CreateRefExpr(number))),
                TokenKind.NOTEQ),
            ArrayList<Node>([emitter.ConversionThrow(ARKTS_INVALID + "not an integer index key")])))
        emitter.stmts.add(arktsLet(canonical, arktsMethod(arktsTypeConv("Int64", CreateRefExpr(number)), "toString", [])))
        keyExpr = CreateRefExpr(canonical)
    }
    let contextText = emitter.MemberFailureContext(ownerKind, bindings.className, bindings.memberName)
    if (setter) {
        let value = emitter.ToJS(valueType, emitter.ArgRef(1))
        emitter.stmts.add(all: value.pre)
        let error = emitter.Fresh("error")
        let setExpr = arktsMethod(CreateRefExpr(self), "setProperty", [keyExpr, value.expr.getOrThrow()])
        emitter.stmts.add(emitter.CallTranslation(setExpr, contextText, error))
        return emitter.FinishBody()
    }
    let result = emitter.Fresh("result")
    let error = emitter.Fresh("error")
    let getExpr = arktsMethod(CreateRefExpr(self), "getProperty", [keyExpr])
    emitter.stmts.add(arktsLet(result, emitter.CallTranslation(getExpr, contextText, error)))
    let inner = emitter.FromJS(valueType, result)
    if (emitter.broken || inner.expr.isNone()) { return None }
    let nullOrUndef = CreateBinaryExpr(
        arktsMethod(CreateRefExpr(result), "isNull", []),
        arktsMethod(CreateRefExpr(result), "isUndefined", []),
        TokenKind.OR)
    let elseNodes = ArrayList<Node>(inner.pre)
    elseNodes.add(arktsMethod(CreateRefExpr(ARKTS_OPTION), "Some", [inner.expr.getOrThrow()]))
    let optionExpr = arktsIf(
        nullOrUndef,
        ArrayList<Node>([CreateMemberAccess(CreateRefExpr(ARKTS_OPTION), "None")]),
        elseExpr: CreateBlock(elseNodes))
    emitter.stmts.add(CreateReturnExpr(optionExpr))
    return emitter.FinishBody()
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
            let body = if (let Some(f) <- (d as FuncDecl)) { f.funcBody }
                else { (d as PrimaryCtorDecl)?.funcBody ?? None }
            if (let Some(fb) <- body && fb.body.isNone() && ArkTSForeignClassLikeMember(d)) {
                let hasRest = ArkTSBodyHasRestParam(fb)
                for ((j, list) in fb.paramLists.iterator().enumerate()) {
                    for (i in 0..list.params.size) {
                        let p = list.params[i]
                        if (p.isNamedParam && p.assignment.isNone()) {
                            if (j == 0 && i == 1 && list.params.size == 2 && d is FuncDecl &&
                                d.TestAttr(Attribute.OPERATOR) && d.identifier.Val() == "[]") { continue }
                            if (!hasRest && !ArkTSParamIsBroken(p)) {
                                DiagnoseRefactor(diag, DiagKindRefactor.sema_arkts_foreign_named_param_without_default,
                                    p, p.identifier.Val(), d.identifier.Val()).Emit()
                            }
                            d.EnableAttr(Attribute.IS_BROKEN)
                        } else if (DiagnoseArkTSDefaultedNamedParamNotOption(diag, p, d)) { d.EnableAttr(Attribute.IS_BROKEN) }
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
