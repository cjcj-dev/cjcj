// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// Licensed under Apache-2.0 with Runtime Library Exception.

package cjcj::sema.NativeFFI.ArkTS

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::ast.AnnotationKind as Anno
import cjcj::basic.{DiagnosticEngine, SourceManager, DiagCategory, DiagKindRefactor, DiagnosticBuilder}
import cjcj::modules.{SemaCjoManager, SemaImportManager}
import cjcj::option.{EnvironmentType, GlobalOptions}
import cjcj::parse.Parser
import cjcj::sema.NativeFFI.ArkTS.Utils.*

private func ScalarDesc(name: String): ArkTSTypeDesc { ArkTSTypeDesc(kind: ArkTSTypeKind.SCALAR, scalar: name) }
private func WrappedDesc(kind: ArkTSTypeKind, inner: ArkTSTypeDesc): ArkTSTypeDesc { ArkTSTypeDesc(kind, [inner]) }
private func TupleDesc(children: Array<ArkTSTypeDesc>): ArkTSTypeDesc { ArkTSTypeDesc(ArkTSTypeKind.TUPLE, children) }
private func InitWrappedPoint(point: ClassDecl): Unit {
    point.identifier = SrcIdentifier("Point")
    point.fullPackageName = "pkg"
    point.EnableAttr(Attribute.ARKTS_CLASS_WRAPPER)
}
private func CountOccurrences(text: String, needle: String): Int64 {
    return (text.size - text.replace(needle, "").size) / needle.size
}
private func TestBindings(moduleName!: String = "demo_mod", exportName!: String = "demo_fn",
    className!: String = "DemoClass", memberName!: String = "demoMember",
    namespaces!: Array<String> = ["ns0", "ns1"]): ArkTSWrapperBindings {
    return ArkTSWrapperBindings(
        moduleName: moduleName,
        exportName: exportName,
        className: className,
        memberName: memberName,
        namespaces: namespaces
    )
}
private func TokenOpText(op: TokenKind): String {
    return match (op) {
        case TokenKind.ADD => "+"
        case TokenKind.SUB => "-"
        case TokenKind.EQUAL => "=="
        case TokenKind.NOTEQ => "!="
        case TokenKind.LT => "<"
        case TokenKind.LE => "<="
        case TokenKind.GT => ">"
        case TokenKind.GE => ">="
        case TokenKind.AND => "&&"
        case TokenKind.OR => "||"
        case TokenKind.NOT => "!"
        case TokenKind.ASSIGN => "="
        case _ => "?"
    }
}
private func RenderTypeArgs(args: ArrayList<Type>): String {
    if (args.isEmpty()) { return "" }
    let parts = ArrayList<String>()
    for (t in args) { parts.add(t.ToString()) }
    return "<" + String.join(parts.toArray(), delimiter: ", ") + ">"
}
private func RenderNode(node: Node): String {
    if (let Some(b) <- (node as Block)) {
        let parts = ArrayList<String>()
        for (stmt in b.body) { parts.add(RenderNode(stmt)) }
        return "{\n" + String.join(parts.toArray(), delimiter: "\n") + "\n}"
    }
    if (let Some(vd) <- (node as VarDecl)) {
        var out = (if (vd.isVar) { "var " } else { "let " }) + vd.identifier.Val()
        if (let Some(t) <- vd.typeNode) { out += ": " + t.ToString() }
        if (let Some(initExpr) <- vd.initializer) { out += " = " + RenderNode(initExpr) }
        return out
    }
    if (let Some(vwp) <- (node as VarWithPatternDecl)) {
        var out = "let " + (vwp.irrefutablePattern?.ToString() ?? "_")
        if (let Some(initExpr) <- vwp.initializer) { out += " = " + RenderNode(initExpr) }
        return out
    }
    if (let Some(ie) <- (node as IfExpr)) {
        var out = "if (" + RenderNode(ie.condExpr.getOrThrow()) + ") " + RenderNode(ie.thenBody.getOrThrow())
        if (let Some(el) <- ie.elseBody) { out += " else " + RenderNode(el) }
        return out
    }
    if (let Some(me) <- (node as MatchExpr)) {
        var out = "match (" + RenderNode(me.selector.getOrThrow()) + ") {"
        for (mc in me.matchCases) {
            let pats = ArrayList<String>()
            for (p in mc.patterns) { pats.add(p.ToString()) }
            out += "\ncase " + String.join(pats.toArray(), delimiter: " | ") + " => " + RenderNode(mc.exprOrDecls.getOrThrow())
        }
        return out + "\n}"
    }
    if (let Some(te) <- (node as TryExpr)) {
        var out = "try " + RenderNode(te.tryBlock.getOrThrow())
        for (i in 0..te.catchBlocks.size) {
            out += " catch (" + te.catchPatterns[i].ToString() + ") " + RenderNode(te.catchBlocks[i])
        }
        if (let Some(fin) <- te.finallyBlock) { out += " finally " + RenderNode(fin) }
        return out
    }
    if (let Some(th) <- (node as ThrowExpr)) { return "throw " + RenderNode(th.expr.getOrThrow()) }
    if (let Some(ret) <- (node as ReturnExpr)) {
        return if (let Some(e) <- ret.expr) { "return " + RenderNode(e) } else { "return" }
    }
    if (let Some(ce) <- (node as CallExpr)) {
        let args = ArrayList<String>()
        for (a in ce.args) {
            let prefix = if (!a.name.Empty()) { a.name.Val() + ": " } else { "" }
            args.add(prefix + RenderNode(a.expr.getOrThrow()))
        }
        return RenderNode(ce.baseFunc.getOrThrow()) + "(" + String.join(args.toArray(), delimiter: ", ") + ")"
    }
    if (let Some(ma) <- (node as MemberAccess)) {
        return RenderNode(ma.baseExpr.getOrThrow()) + "." + ma.field.Val() + RenderTypeArgs(ma.typeArguments)
    }
    if (let Some(re) <- (node as RefExpr)) {
        return re.ref.identifier.Val() + RenderTypeArgs(re.typeArguments)
    }
    if (let Some(be) <- (node as BinaryExpr)) {
        return "(" + RenderNode(be.leftExpr.getOrThrow()) + " " + TokenOpText(be.op) + " " + RenderNode(be.rightExpr.getOrThrow()) + ")"
    }
    if (let Some(ue) <- (node as UnaryExpr)) {
        return TokenOpText(ue.op) + RenderNode(ue.expr.getOrThrow())
    }
    if (let Some(ae) <- (node as AssignExpr)) {
        return RenderNode(ae.leftValue.getOrThrow()) + " = " + RenderNode(ae.rightExpr.getOrThrow())
    }
    if (let Some(se) <- (node as SubscriptExpr)) {
        return RenderNode(se.baseExpr.getOrThrow()) + "[" + RenderNode(se.indexExprs[0]) + "]"
    }
    if (let Some(tc) <- (node as TypeConvExpr)) {
        return tc.typeNode.getOrThrow().ToString() + "(" + RenderNode(tc.expr.getOrThrow()) + ")"
    }
    if (let Some(al) <- (node as ArrayLit)) {
        let parts = ArrayList<String>()
        for (c in al.children) { parts.add(RenderNode(c)) }
        return "[" + String.join(parts.toArray(), delimiter: ", ") + "]"
    }
    if (let Some(tl) <- (node as TupleLit)) {
        let parts = ArrayList<String>()
        for (c in tl.children) { parts.add(RenderNode(c)) }
        return "(" + String.join(parts.toArray(), delimiter: ", ") + ")"
    }
    if (let Some(le) <- (node as LambdaExpr)) {
        let fb = le.funcBody.getOrThrow()
        let pnames = ArrayList<String>()
        for (p in fb.paramLists[0].params) { pnames.add(p.identifier.Val()) }
        return "{ " + String.join(pnames.toArray(), delimiter: ", ") + " => " + RenderNode(fb.body.getOrThrow()) + " }"
    }
    if (let Some(lit) <- (node as LitConstExpr)) {
        return if (lit.kind == LitConstKind.STRING) { "\"" + lit.stringValue + "\"" } else { lit.stringValue }
    }
    return node.ToString()
}
private func ExpectSingleCallBlock(body: Block): Unit {
    let counts = [0, 0]
    Walker(body, visitPre: { node =>
        if (let Some(access) <- (node as MemberAccess)) {
            if (access.field.Val() == "callMethod") { counts[0]++ }
            if (access.field.Val() == "requireArkModule") { counts[1]++ }
        }
        VisitAction.WALK_CHILDREN
    }).Walk()
    @Expect(counts[0] == 1)
    @Expect(counts[1] == 1)
}
private func CountCatchBlocks(body: Block): Int64 {
    let count = [0]
    Walker(body, visitPre: { node =>
        if (let Some(te) <- (node as TryExpr)) { count[0] += te.catchBlocks.size }
        VisitAction.WALK_CHILDREN
    }).Walk()
    return count[0]
}
private func CollectDeclRefTargets(body: Block, target: Decl): Int64 {
    let count = [0]
    Walker(body, visitPre: { node =>
        if (let Some(re) <- (node as RefExpr) && re.ref.target == target) { count[0]++ }
        if (let Some(rt) <- (node as RefType) && rt.ref.target == target) { count[0]++ }
        VisitAction.WALK_CHILDREN
    }).Walk()
    return count[0]
}

private class WrapperImports <: SemaImportManager & SemaCjoManager {
    private let diag = DiagnosticEngine()
    let packageDecls = HashMap<String, PackageDecl>()
    let members = HashMap<String, HashMap<String, ArrayList<Decl>>>()
    public func GetPackageCjoVersion(_: String): (UInt8, UInt8) { return (2, 2) }
    public func GetPackageNameByImport(spec: ImportSpec): String { return spec.content.GetImportedPackageName() }
    public func GetPackageMembers(pkg: String): HashMap<String, ArrayList<Decl>> {
        return members.get(pkg) ?? HashMap<String, ArrayList<Decl>>()
    }
    public func AddGeneratedDeclToDeclMap(d: Decl): Unit {
        if (!members.contains(d.fullPackageName)) { members[d.fullPackageName] = HashMap<String, ArrayList<Decl>>() }
        members[d.fullPackageName][d.identifier.Val()] = ArrayList<Decl>([d])
    }

    public func GetPackageDecl(name: String): Option<PackageDecl> { return packageDecls.get(name) }
    public func GetDiagnosticEngine(): DiagnosticEngine { return diag }
    public func ExportDeclsWithContent(_: Bool, _: Package): Unit {}
    public func GetCjoManager(): SemaCjoManager { return this }
    public func GetAllImportedPackages(_: Bool): ArrayList<PackageDecl> { return ArrayList<PackageDecl>() }
    public func GetPackage(_: String): Option<Package> { return None }
    public func GetDepPkgCjoPaths(): HashMap<String, String> { return HashMap<String, String>() }
    public func GetImportedDecl<T>(pkg: String, name: String): Option<T> where T <: Decl {
        if (let Some(items) <- GetPackageMembers(pkg).get(name) && !items.isEmpty()) { return items[0] as T }
        return None
    }
    public func GetAstDecl<T>(_: String): Option<T> where T <: Decl { return None }
    public func GetCoreDecl<T>(_: String): Option<T> where T <: Decl { return None }
    public func GetSyncDecl(_: String): Option<Decl> { return None }
    public func GetImportedPackageDecl(_: Node, _: String): (Option<PackageDecl>, Bool) { return (None, false) }
    public func GetAllImportedDecls(_: File): ArrayList<Decl> { return ArrayList<Decl>() }
    public func GetUsedMacroDecls(_: File): HashMap<String, ArrayList<Decl>> { return HashMap<String, ArrayList<Decl>>() }
    public func GetImportedDeclsByName(_: File, name: String): ArrayList<Decl> {
        return GetPackageMembers(ARKTS_INTEROP_FULL_PACKAGE).get(name) ?? ArrayList<Decl>()
    }
    public func GetPackageMembersByName(_: Package, _: String): ArrayList<Decl> { return ArrayList<Decl>() }
    public func GetImportsOfDecl(_: String): HashMap<Decl, ArrayList<ImportSpec>> {
        return HashMap<Decl, ArrayList<ImportSpec>>()
    }
    public func IsExtendAccessible(_: File, _: ExtendDecl, _: Option<DiagnosticBuilder>): Bool { return false }
    public func IsExtendMemberAccessible(_: File, _: Decl, _: Ty, _: Option<DiagnosticBuilder>): Bool { return false }
}

@Test
class ArkTSTypeMappingTest {
    private let diag = DiagnosticEngine()
    private func Parse(code: String): File {
        let sm = SourceManager()
        diag.SetSourceManager(sm)
        let file = Parser(code, diag, sm).ParseTopLevel()
        diag.EmitCategoryDiagnostics(DiagCategory.PARSE)
        return file
    }

    @TestCase
    func ClassifyCoversTheFullScalarTable(): Unit {
        let primitives = [(TypeKind.TYPE_INT8, "Int8"),
            (TypeKind.TYPE_INT16, "Int16"), (TypeKind.TYPE_INT32, "Int32"), (TypeKind.TYPE_UINT8, "UInt8"),
            (TypeKind.TYPE_UINT16, "UInt16"), (TypeKind.TYPE_UINT32, "UInt32"), (TypeKind.TYPE_FLOAT16, "Float16"),
            (TypeKind.TYPE_FLOAT32, "Float32"), (TypeKind.TYPE_FLOAT64, "Float64"), (TypeKind.TYPE_RUNE, "Rune"),
            (TypeKind.TYPE_INT64, "Int64"), (TypeKind.TYPE_UINT64, "UInt64"), (TypeKind.TYPE_BOOLEAN, "Bool"),
            (TypeKind.TYPE_UNIT, "Unit"), (TypeKind.TYPE_NOTHING, "Nothing")]
        for ((kind, name) in primitives) {
            let desc = ArkTSClassifyType(PrimitiveTy(kind))
            @Expect(desc.kind == ArkTSTypeKind.SCALAR)
            @Expect(desc.scalar == name)
            @Expect(desc.elements.isEmpty())
        }

        let stringDecl = StructDecl()
        stringDecl.identifier = SrcIdentifier("String")
        stringDecl.fullPackageName = "std.core"
        let stringTy = StructTy("String", stringDecl, [])
        let stringDesc = ArkTSClassifyType(stringTy)
        @Expect(stringDesc.kind == ArkTSTypeKind.SCALAR)
        @Expect(stringDesc.scalar == "String")
        let bigIntDecl = StructDecl()
        bigIntDecl.identifier = SrcIdentifier("BigInt")
        bigIntDecl.fullPackageName = "std.math.numeric"
        let bigIntTy = StructTy("BigInt", bigIntDecl, [])
        let big = ArkTSClassifyType(bigIntTy)
        @Expect(big.kind == ArkTSTypeKind.SCALAR)
        @Expect(big.scalar == "BigInt")
        @Expect(ArkTSClassifyType(None).kind == ArkTSTypeKind.UNSUPPORTED)
        @Expect(ArkTSClassifyType(PrimitiveTy(TypeKind.TYPE_INT_NATIVE)).kind == ArkTSTypeKind.UNSUPPORTED)
    }

    @TestCase
    func ClassifyCompositesAndTheirNesting(): Unit {
        let int32 = PrimitiveTy(TypeKind.TYPE_INT32)
        let stringDecl = StructDecl()
        stringDecl.identifier = SrcIdentifier("String")
        stringDecl.fullPackageName = "std.core"
        let stringTy = StructTy("String", stringDecl, [])
        let optionDecl = EnumDecl()
        optionDecl.identifier = SrcIdentifier("Option")
        optionDecl.fullPackageName = "std.core"
        let arrayDecl = StructDecl()
        arrayDecl.identifier = SrcIdentifier("Array")
        arrayDecl.fullPackageName = "std.core"
        let optionInt32 = EnumTy("Option", optionDecl, [int32])
        let optional = ArkTSClassifyType(optionInt32)
        @Expect(optional.kind == ArkTSTypeKind.OPTIONAL)
        @Expect(optional.elements.size == 1)
        @Expect(optional.elements[0].kind == ArkTSTypeKind.SCALAR)
        @Expect(optional.elements[0].scalar == "Int32")

        let arrayInt32 = StructTy("Array", arrayDecl, [int32])
        let copy = ArkTSClassifyType(arrayInt32)
        @Expect(copy.kind == ArkTSTypeKind.ARRAY_COPY)
        @Expect(copy.elements.size == 1)
        @Expect(copy.elements[0].scalar == "Int32")

        let arrayOfOption = StructTy("Array", arrayDecl, [optionInt32])
        let nestedCopy = ArkTSClassifyType(arrayOfOption)
        @Expect(nestedCopy.kind == ArkTSTypeKind.ARRAY_COPY)
        @Expect(nestedCopy.elements[0].kind == ArkTSTypeKind.OPTIONAL)

        let optionOfArray = EnumTy("Option", optionDecl, [arrayInt32])
        let nestedOption = ArkTSClassifyType(optionOfArray)
        @Expect(nestedOption.kind == ArkTSTypeKind.OPTIONAL)
        @Expect(nestedOption.elements[0].kind == ArkTSTypeKind.ARRAY_COPY)

        let arrayOfArray = StructTy("Array", arrayDecl, [arrayInt32])
        let doublyNested = ArkTSClassifyType(arrayOfArray)
        @Expect(doublyNested.kind == ArkTSTypeKind.ARRAY_COPY)
        @Expect(doublyNested.elements[0].kind == ArkTSTypeKind.ARRAY_COPY)

        let pair = TupleTy([int32, stringTy])
        let tuple = ArkTSClassifyType(pair)
        @Expect(tuple.kind == ArkTSTypeKind.TUPLE)
        @Expect(tuple.elements.size == 2)
        @Expect(tuple.elements[0].scalar == "Int32")
        @Expect(tuple.elements[tuple.elements.size - 1].scalar == "String")
    }

    @TestCase
    func ClassifyRejectsUnsupportedPositions(): Unit {
        let int32 = PrimitiveTy(TypeKind.TYPE_INT32)
        let intNative = PrimitiveTy(TypeKind.TYPE_INT_NATIVE)
        let coreOption = EnumDecl()
        coreOption.identifier = SrcIdentifier("Option")
        coreOption.fullPackageName = "std.core"
        let userOption = EnumDecl()
        userOption.identifier = SrcIdentifier("Option")
        userOption.fullPackageName = "application"
        let coreArray = StructDecl()
        coreArray.identifier = SrcIdentifier("Array")
        coreArray.fullPackageName = "std.core"
        let userArray = StructDecl()
        userArray.identifier = SrcIdentifier("Array")
        userArray.fullPackageName = "application"
        let mapDecl = StructDecl()
        mapDecl.identifier = SrcIdentifier("Map")
        mapDecl.fullPackageName = "std.collection"
        let setDecl = StructDecl()
        setDecl.identifier = SrcIdentifier("Set")
        setDecl.fullPackageName = "std.collection"
        let userBigInt = StructDecl()
        userBigInt.identifier = SrcIdentifier("BigInt")
        userBigInt.fullPackageName = "application"

        let innerOption = EnumTy("Option", coreOption, [int32])
        let nestedOption = EnumTy("Option", coreOption, [innerOption])
        @Expect(ArkTSClassifyType(nestedOption).kind == ArkTSTypeKind.UNSUPPORTED)

        let allowedNested = ArkTSClassifyType(nestedOption, imports: None, allowNestedOptional: true)
        @Expect(allowedNested.kind == ArkTSTypeKind.OPTIONAL)
        @Expect(allowedNested.elements.size == 1)
        @Expect(allowedNested.elements[0].kind == ArkTSTypeKind.OPTIONAL)
        @Expect(!ArkTSTypeDescGeneratable(allowedNested))
        @Expect(ArkTSTypeDescGeneratable(allowedNested, allowNestedOptional: true))
        @Expect(ArkTSTypeDescName(allowedNested) == "Option<Option<Int32>>")

        let tripleOption = EnumTy("Option", coreOption, [nestedOption])
        let layered = ArkTSClassifyType(tripleOption, imports: None, allowNestedOptional: true)
        @Expect(layered.kind == ArkTSTypeKind.OPTIONAL)
        @Expect(layered.elements[0].kind == ArkTSTypeKind.OPTIONAL)
        @Expect(layered.elements[0].elements[0].kind == ArkTSTypeKind.OPTIONAL)
        @Expect(ArkTSTypeDescGeneratable(layered, allowNestedOptional: true))

        let optionIntNative = EnumTy("Option", coreOption, [intNative])
        @Expect(ArkTSClassifyType(optionIntNative).kind == ArkTSTypeKind.UNSUPPORTED)

        let arrayNestedOption = StructTy("Array", coreArray, [nestedOption])
        @Expect(ArkTSClassifyType(arrayNestedOption).kind == ArkTSTypeKind.UNSUPPORTED)

        let appOption = EnumTy("Option", userOption, [int32])
        @Expect(ArkTSClassifyType(appOption).kind == ArkTSTypeKind.UNSUPPORTED)

        let appArray = StructTy("Array", userArray, [int32])
        @Expect(ArkTSClassifyType(appArray).kind == ArkTSTypeKind.UNSUPPORTED)

        let map = StructTy("Map", mapDecl, [])
        @Expect(ArkTSClassifyType(map).kind == ArkTSTypeKind.UNSUPPORTED)

        let set = StructTy("Set", setDecl, [int32])
        @Expect(ArkTSClassifyType(set).kind == ArkTSTypeKind.UNSUPPORTED)

        let foreignBigInt = StructTy("BigInt", userBigInt, [])
        @Expect(ArkTSClassifyType(foreignBigInt).kind == ArkTSTypeKind.UNSUPPORTED)

        let single = TupleTy([int32])
        @Expect(ArkTSClassifyType(single).kind == ArkTSTypeKind.UNSUPPORTED)

        let withBadElement = TupleTy([int32, set])
        @Expect(ArkTSClassifyType(withBadElement).kind == ArkTSTypeKind.UNSUPPORTED)
    }

    @TestCase
    func DeferredExternalTypeRecognitionIsPinnedToThePresetPackage(): Unit {
        let presetType = InterfaceDecl()
        presetType.identifier = SrcIdentifier("ArkTSType")
        presetType.fullPackageName = "std.interop.arkts"

        let userType = InterfaceDecl()
        userType.identifier = SrcIdentifier("ArkTSType")
        userType.fullPackageName = "application"
        let facadeType = InterfaceDecl()
        facadeType.identifier = SrcIdentifier("ArkTSType")
        facadeType.fullPackageName = "arkts.lang"

        let presetTypePlain = InterfaceTy("ArkTSType", presetType, [])
        @Expect(ArkTSDeferredExternalTypeName(presetTypePlain) == "ArkTSType")
        let userTypePlain = InterfaceTy("ArkTSType", userType, [])
        let facadeTypePlain = InterfaceTy("ArkTSType", facadeType, [])
        @Expect(ArkTSDeferredExternalTypeName(userTypePlain) == "")
        @Expect(ArkTSDeferredExternalTypeName(facadeTypePlain) == "")

        let coreArray = StructDecl()
        coreArray.identifier = SrcIdentifier("Array")
        coreArray.fullPackageName = "std.core"
        let arrayOfPreset = StructTy("Array", coreArray, [presetTypePlain])
        let arrayOfUser = StructTy("Array", coreArray, [userTypePlain])
        @Expect(ArkTSDeferredExternalTypeName(arrayOfPreset) == "ArkTSType")
        @Expect(ArkTSDeferredExternalTypeName(arrayOfUser) == "")
        @Expect(ArkTSDeferredExternalTypeName(None) == "")

        @Expect(ArkTSClassifyType(presetTypePlain).kind == ArkTSTypeKind.UNSUPPORTED)
    }

    @TestCase
    func EmittedOptionBranchesHandleNullAndUndefined(): Unit {
        let bindings = TestBindings(moduleName: "opt_mod", exportName: "opt_fn", namespaces: ["ns0"])
        let body = ArkTSForeignWrapperBody(
            ArrayList<ArkTSTypeDesc>([WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Int32"))]),
            WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("String")), 1, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, bindings).getOrThrow()
        let code = RenderNode(body)

        @Expect(code.contains("match (arg0)"))
        @Expect(code.contains("case Option.Some(__locals_some_0) =>"))
        @Expect(code.contains("__locals_context.number(Float64(__locals_some_0)).toJSValue()"))
        @Expect(code.contains("case Option.None =>"))
        @Expect(code.contains("__locals_context.undefined().toJSValue()"))
        @Expect(code.contains("(__locals_result.isNull() || __locals_result.isUndefined())"))
        @Expect(code.contains("Option.Some(__locals_result.asString().toString())"))
        @Expect(!code.contains("asUndefined"))
        @Expect(code.contains("catch (__locals_error_0: BusinessException)"))
        @Expect(code.contains("\"opt_mod\""))
        @Expect(code.contains("\"ns0\""))
        @Expect(code.contains("\"opt_fn\""))
        @Expect(code.contains(": ark_interop.JSContext ="))
        ExpectSingleCallBlock(body)
    }

    @TestCase
    func OptionalArgumentsForwardUpToTheLastSome(): Unit {
        let optional = { name: String => WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc(name)) }
        let singleBody = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([optional("Int32")]), ScalarDesc("Unit"),
            0, "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
        let single = RenderNode(singleBody)
        @Expect(single.contains("let __locals_last_0 = if (arg0.isSome())"))
        @Expect(single.contains("-1"))
        @Expect(single.contains("Array<ark_interop.JSValue>((__locals_last_0 + 1), { __locals_index_0 =>"))
        @Expect(single.contains("case 0 =>"))
        @Expect(single.contains("__locals_arg_0"))
        ExpectSingleCallBlock(singleBody)

        let pairBody = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([optional("Int32"), optional("String")]),
            ScalarDesc("Unit"), 0, "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE,
            ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
        let pair = RenderNode(pairBody)
        @Expect(pair.contains("if (arg1.isSome())"))
        @Expect(pair.contains("else if (arg0.isSome())"))
        @Expect(pair.contains("case 0 =>"))
        @Expect(pair.contains("case 1 =>"))
        ExpectSingleCallBlock(pairBody)

        let reqOptBody = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([ScalarDesc("Int32"), optional("String")]),
            ScalarDesc("Unit"), 0, "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE,
            ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
        let requiredThenOptional = RenderNode(reqOptBody)
        @Expect(requiredThenOptional.contains("if (arg1.isSome())"))
        @Expect(!requiredThenOptional.contains("arg0.isSome()"))
        ExpectSingleCallBlock(reqOptBody)
    }

    @TestCase
    func PositionalOptionStaysAnExplicitArgument(): Unit {
        let types = ArrayList<ArkTSTypeDesc>([WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Int32"))])
        let body = ArkTSForeignWrapperBody(types, ScalarDesc("Unit"), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, types.size, TestBindings()).getOrThrow()
        let code = RenderNode(body)
        @Expect(!code.contains("isSome"))
        @Expect(code.contains("case Option.None =>"))
        @Expect(code.contains("callMethod("))
        ExpectSingleCallBlock(body)
    }

    @TestCase
    func EmittedArrayCopyBranchesUseTheInteropArrayApi(): Unit {
        let body = ArkTSForeignWrapperBody(
            ArrayList<ArkTSTypeDesc>([WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("Int8"))]),
            WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("String")), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
        let code = RenderNode(body)

        @Expect(code.contains("let __locals_elems_0 = Array<ark_interop.JSValue>(arg0.size, { __locals_index_0 =>"))
        @Expect(code.contains("let __locals_elem_0 = arg0[__locals_index_0]"))
        @Expect(code.contains("__locals_context.number(Float64(__locals_elem_0)).toJSValue()"))
        @Expect(code.contains("let __locals_arg_0 = __locals_context.array(__locals_elems_0).toJSValue()"))
        @Expect(code.contains("ArkTS type mismatch: null for Array<String>"))
        @Expect(code.contains("if (!__locals_result.isArray())"))
        @Expect(code.contains("ArkTS type mismatch: not an array for Array<String>"))
        @Expect(code.contains("let __locals_length_0 = __locals_result.asArray().size"))
        @Expect(code.contains("let __locals_copy_0 = Array<String>(__locals_length_0, { __locals_index_1 =>"))
        @Expect(code.contains("let __locals_item_0 = __locals_result.getElement(__locals_index_1)"))
        @Expect(code.contains("if (!__locals_item_0.isString())"))
        @Expect(code.contains("ArkTS type mismatch: not a string for String"))
        @Expect(code.contains("__locals_item_0.asString().toString()"))
        @Expect(!code.contains(".append("))
        ExpectSingleCallBlock(body)
    }

    @TestCase
    func EmittedTupleConversionRecursesPerElement(): Unit {
        let body = ArkTSForeignWrapperBody(
            ArrayList<ArkTSTypeDesc>([TupleDesc([ScalarDesc("Int8"), ScalarDesc("String")])]),
            TupleDesc([ScalarDesc("UInt16"), WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Bool"))]), 0,
            "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
        let code = RenderNode(body)

        @Expect(code.contains("arg0[0]"))
        @Expect(code.contains("arg0[1]"))
        @Expect(code.contains("let __locals_part_0 = __locals_context.number(Float64(arg0[0])).toJSValue()"))
        @Expect(code.contains("let __locals_part_1 = __locals_context.string(arg0[1]).toJSValue()"))
        @Expect(code.contains("__locals_context.array([__locals_part_0, __locals_part_1]).toJSValue()"))
        @Expect(code.contains("ArkTS type mismatch: null for (UInt16, Option<Bool>)"))
        @Expect(code.contains("if (!__locals_result.isArray())"))
        @Expect(code.contains("ArkTS type mismatch: not an array for (UInt16, Option<Bool>)"))
        @Expect(code.contains("let __locals_length_0 = __locals_result.asArray().size"))
        @Expect(code.contains("if ((__locals_length_0 != 2))"))
        @Expect(code.contains("ArkTS type mismatch: not a 2-element array for (UInt16, Option<Bool>)"))
        @Expect(code.contains("let __locals_item_0 = __locals_result.getElement(0)"))
        @Expect(code.contains("let __locals_item_1 = __locals_result.getElement(1)"))
        @Expect(code.contains("not a number for UInt16"))
        @Expect(code.contains("out of UInt16 range"))
        @Expect(code.contains("(__locals_item_1.isNull() || __locals_item_1.isUndefined())"))
        @Expect(code.contains("if (!__locals_item_1.isBoolean())"))
        @Expect(code.contains("Option.Some(__locals_item_1.toBoolean())"))
        @Expect(code.contains("let __locals_part_3: Option<Bool> = if ((__locals_item_1.isNull() || __locals_item_1.isUndefined()))"))
        @Expect(code.contains("return (__locals_part_2, __locals_part_3)"))
        ExpectSingleCallBlock(body)
    }

    @TestCase
    func EmittedNarrowIntegerChecksCoverRangeAndIntegrality(): Unit {
        let narrow = [("Int8", "-128.0", "127.0"),
            ("Int16", "-32768.0", "32767.0"), ("Int32", "-2147483648.0", "2147483647.0"), ("UInt8", "0.0", "255.0"),
            ("UInt16", "0.0", "65535.0"), ("UInt32", "0.0", "4294967295.0")]
        for ((typeName, lower, upper) in narrow) {
            let body = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc(typeName), 0, "__locals_",
                ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
            let code = RenderNode(body)

            @Expect(code.contains("if (!__locals_result.isNumber())"))
            @Expect(code.contains("ArkTS type mismatch: not a number for " + typeName))
            @Expect(code.contains("ArkTS type mismatch: null for " + typeName))
            @Expect(code.contains("not a finite number for " + typeName))
            @Expect(code.contains("< " + lower + ") ||"))
            @Expect(code.contains("> " + upper + ")"))
            @Expect(code.contains("not an integer for " + typeName))
            @Expect(code.contains("Float64(Int64("))
            ExpectSingleCallBlock(body)
        }
    }

    @TestCase
    func EmittedFloat16ChecksRangeForFiniteValuesOnly(): Unit {
        let body = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Float16"), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
        let code = RenderNode(body)
        @Expect(code.contains("if (!__locals_result.isNumber())"))
        @Expect(code.contains("ArkTS type mismatch: not a number for Float16"))
        @Expect(code.contains("let __locals_num_0 = __locals_result.toNumber()"))
        @Expect(!code.contains("not a finite number for Float16"))
        @Expect(code.contains("(((__locals_num_0 - __locals_num_0) == 0.0) && ((__locals_num_0 < -65504.0) || (__locals_num_0 > 65504.0)))"))
        @Expect(code.contains("out of Float16 range"))
        @Expect(code.contains("return Float16(__locals_num_0)"))
        @Expect(!code.contains("not an integer for Float16"))
    }

    @TestCase
    func EmittedFloat32ChecksRangeForFiniteValuesWhileFloat64StaysUnchecked(): Unit {
        let body = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Float32"), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
        let code = RenderNode(body)
        @Expect(!code.contains("not a finite number for Float32"))
        @Expect(code.contains("-3.4028234663852886e38"))
        @Expect(code.contains("3.4028234663852886e38"))
        @Expect(code.contains("out of Float32 range"))
        @Expect(code.contains("return Float32(__locals_num_0)"))
        @Expect(!code.contains("not an integer for Float32"))

        let wide = RenderNode(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Float64"), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow())
        @Expect(wide.contains("return __locals_result.toNumber()"))
        @Expect(!wide.contains("not a finite number for Float64"))
        @Expect(!wide.contains("out of Float64 range"))
        @Expect(!wide.contains("ArkTS value invalid: "))
        @Expect(!wide.contains("__locals_num_"))
    }

    @TestCase
    func EmittedRuneCheckExcludesSurrogateCodePoints(): Unit {
        let code = RenderNode(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Rune"), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow())
        @Expect(code.contains("ArkTS type mismatch: not a number for Rune"))
        @Expect(code.contains("not a Unicode scalar value for Rune"))
        @Expect(code.contains("< 0.0) ||"))
        @Expect(code.contains("> 1114111.0)"))
        @Expect(code.contains(">= 55296.0) &&"))
        @Expect(code.contains("<= 57343.0)"))
        @Expect(code.contains("surrogate code point for Rune"))
        @Expect(code.contains("return Rune(UInt32(__locals_num_0))"))
    }

    @TestCase
    func EmittedBigIntBoundsGuardSignedAndUnsigned(): Unit {
        let signedCode = RenderNode(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Int64"), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow())
        @Expect(signedCode.contains("if (!__locals_result.isBigInt())"))
        @Expect(signedCode.contains("ArkTS type mismatch: not a bigint for Int64"))
        @Expect(signedCode.contains("let __locals_big_0 = __locals_result.asBigInt().toBigInt()"))
        @Expect(signedCode.contains("BigInt(Int64(-9223372036854775808))"))
        @Expect(signedCode.contains("below Int64 range"))
        @Expect(signedCode.contains("BigInt(Int64(9223372036854775807))"))
        @Expect(signedCode.contains("above Int64 range"))
        @Expect(signedCode.contains("return __locals_big_0.toInt64()"))

        let unsignedCode = RenderNode(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("UInt64"), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow())
        @Expect(unsignedCode.contains("ArkTS type mismatch: not a bigint for UInt64"))
        @Expect(unsignedCode.contains("BigInt(Int64(0))"))
        @Expect(unsignedCode.contains("negative BigInt for UInt64"))
        @Expect(unsignedCode.contains("BigInt(UInt64(18446744073709551615u64))"))
        @Expect(!unsignedCode.contains("BigInt(UInt64(18446744073709551615))"))
        @Expect(unsignedCode.contains("above UInt64 range"))
        @Expect(unsignedCode.contains("return __locals_big_0.toUInt64()"))

        let bigIntCode = RenderNode(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("BigInt"), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow())
        @Expect(bigIntCode.contains("ArkTS type mismatch: not a bigint for BigInt"))
        @Expect(bigIntCode.contains("return __locals_result.asBigInt().toBigInt()"))
        @Expect(!bigIntCode.contains("range"))
    }

    @TestCase
    func EmittedFailuresDistinguishMismatchFromInvalidValue(): Unit {
        let code = RenderNode(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Int32"), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow())
        @Expect(code.contains("ArkTS type mismatch: null for Int32"))
        @Expect(code.contains("ArkTS value invalid: "))
        @Expect(code.indexOf("ArkTS type mismatch: ").getOrDefault({ => Int64.Max }) < code.indexOf("ArkTS value invalid: ").getOrDefault({ => Int64.Max }))
        @Expect(code.contains("throw ExternConversionException(\"ArkTS type mismatch: null for Int32\")"))
        @Expect(code.contains("throw ExternConversionException(\"ArkTS value invalid: "))
        @Expect(!code.contains("throw Exception("))
    }

    @TestCase
    func EmittedWrongKindGuardsThrowConversionExceptions(): Unit {
        let kinds = [("Int32", "isNumber", "not a number for Int32"),
            ("Float16", "isNumber", "not a number for Float16"), ("Float64", "isNumber", "not a number for Float64"),
            ("Rune", "isNumber", "not a number for Rune"), ("String", "isString", "not a string for String"),
            ("Bool", "isBoolean", "not a boolean for Bool"), ("Int64", "isBigInt", "not a bigint for Int64"),
            ("UInt64", "isBigInt", "not a bigint for UInt64"), ("BigInt", "isBigInt", "not a bigint for BigInt")]
        for ((typeName, predicate, message) in kinds) {
            let code = RenderNode(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc(typeName), 0, "__locals_",
                ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow())
            @Expect(code.contains("if (!__locals_result." + predicate + "())"))
            @Expect(code.contains("ExternConversionException(((\"ArkTS type mismatch: " + message + "\" + \", got \") +"))
            @Expect(code.indexOf(message).getOrDefault({ => Int64.Max }) < code.indexOf("ArkTS value invalid: ").getOrDefault({ => Int64.Max }))
        }
        let optionCode = RenderNode(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]),
            WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Int32")), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow())
        @Expect(optionCode.contains("if (!__locals_result.isNumber())"))
        @Expect(optionCode.contains("Option.Some(Int32(__locals_num_0))"))
    }

    @TestCase
    func EmittedUndefinedChecksUsePredicatesNeverProbes(): Unit {
        let optionBody = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]),
            WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Bool")), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
        let optionCode = RenderNode(optionBody)
        @Expect(optionCode.contains("(__locals_result.isNull() || __locals_result.isUndefined())"))
        @Expect(optionCode.contains("Option.Some(__locals_result.toBoolean())"))
        let unitBody = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Unit"), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
        let unitCode = RenderNode(unitBody)
        @Expect(unitCode.contains("(__locals_result.isNull() || __locals_result.isUndefined())"))
        @Expect(unitCode.contains("not null or undefined for Unit"))
        for (body in [optionBody, unitBody]) {
            let code = RenderNode(body)
            @Expect(!code.contains("asUndefined"))
            @Expect(code.contains("catch (__locals_error_0: BusinessException)"))
            ExpectSingleCallBlock(body)
        }
    }

    @TestCase
    func SeamPlaceholderNamesNeverReturn(): Unit {
        let seams = ["__cj_arkts_js_array", "__cj_arkts_js_length", "__cj_arkts_js_element",
            "__cj_arkts_ref_to_js", "__cj_arkts_ref_from_js", "__cj_arkts_literal__", "__entry_name__"]
        let shapes = ArrayList<ArkTSTypeDesc>([ScalarDesc("Bool"),
            WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("String")),
            WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("Rune")),
            WrappedDesc(ArkTSTypeKind.ARRAY_COPY, WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Int64"))),
            TupleDesc([ScalarDesc("Int8"), ScalarDesc("UInt8")]),
            TupleDesc([ScalarDesc("Int16"), WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Bool")),
                WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("String"))]),
            WrappedDesc(ArkTSTypeKind.OPTIONAL,
                TupleDesc([ScalarDesc("Float32"), WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("Bool"))])),
            WrappedDesc(ArkTSTypeKind.OPTIONAL,
                WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("Int8")))])
        for (shape in shapes) {
            let body = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([shape]), shape, 1, "__locals_",
                ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
            let code = RenderNode(body)
            for (seam in seams) { @Expect(!code.contains(seam)) }
            @Expect(!code.contains(".append("))
        }
        let scalarBody = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([ScalarDesc("UInt64")]), ScalarDesc("Unit"),
            2, "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
        let scalarCode = RenderNode(scalarBody)
        for (seam in seams) { @Expect(!scalarCode.contains(seam)) }
    }

    @TestCase
    func EverySignatureResolvesThroughRequireArkModule(): Unit {
        let body = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([ScalarDesc("String")]), ScalarDesc("Float64"), 0,
            "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL,
            TestBindings(moduleName: "my_mod")).getOrThrow()
        let code = RenderNode(body)
        @Expect(code.contains("let __locals_module = __locals_context.requireArkModule(\"my_mod\").asObject()"))
        @Expect(code.contains("let __locals_result = try {"))
        @Expect(code.contains("__locals_module.callMethod("))
        ExpectSingleCallBlock(body)

        let nsBody = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Unit"), 1, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL,
            TestBindings(moduleName: "my_mod", namespaces: ["sub"])).getOrThrow()
        let namespaced = RenderNode(nsBody)
        @Expect(namespaced.contains("let __locals_module = __locals_context.requireArkModule(\"my_mod\").asObject()"))
        @Expect(namespaced.contains("let __locals_nsvalue_0 = __locals_module.getProperty(\"sub\")"))
        ExpectSingleCallBlock(nsBody)
    }

    @TestCase
    func EmittedNothingResultThrowsContractViolation(): Unit {
        let body = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Nothing"), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
        let code = RenderNode(body)
        @Expect(code.contains("ArkTS never function returned"))
        let hasReturn = [false]
        Walker(body, visitPre: { n => if (n is ReturnExpr) { hasReturn[0] = true }; VisitAction.WALK_CHILDREN }).Walk()
        @Expect(!hasReturn[0])
    }

    @TestCase
    func ScalarDescriptionsKeepTheAr02Contract(): Unit {
        let types = ["Int8", "Int16", "Int32", "UInt8", "UInt16", "UInt32", "Float16", "Float32",
            "Float64", "Rune", "Int64", "UInt64", "BigInt", "Bool", "String", "Unit"]
        for (typeName in types) {
            let body = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([ScalarDesc(typeName)]), ScalarDesc(typeName),
                2, "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL,
                TestBindings()).getOrThrow()
            ExpectSingleCallBlock(body)
        }
        @Expect(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Nothing"), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).isSome())

        for (typeName in ["Int64", "UInt64", "BigInt"]) {
            let code = RenderNode(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([ScalarDesc(typeName)]),
                ScalarDesc(typeName), 0, "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE,
                ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow())
            @Expect(code.contains(".bigint("))
            @Expect(code.contains(".asBigInt().toBigInt()"))
            @Expect(!code.contains(".number("))
            @Expect(!code.contains(".toNumber()"))
            @Expect(!code.contains(".parse("))
        }
        let unsignedCode = RenderNode(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([ScalarDesc("UInt64")]),
            ScalarDesc("UInt64"), 0, "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE,
            ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow())
        @Expect(unsignedCode.contains("BigInt(arg0)"))
        @Expect(unsignedCode.contains(".toUInt64()"))
        let signedCode = RenderNode(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Int64"), 0,
            "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow())
        @Expect(signedCode.contains(".toInt64()"))
        let bound = RenderNode(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("String"), 0,
            "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL,
            TestBindings(exportName: "greet")).getOrThrow())
        @Expect(bound.contains("\"greet\""))
        @Expect(bound.contains(": ark_interop.JSContext ="))
    }

    @TestCase
    func InvalidDescriptionKindIsRejected(): Unit {
        let desc = ArkTSTypeDesc()
        desc.kind = ArkTSTypeKind(-1)
        @Expect(ArkTSTypeDescName(desc).isEmpty())
        @Expect(!ArkTSTypeDescGeneratable(desc))
    }

    @TestCase
    func UnsupportedDescriptionsRefuseGeneration(): Unit {
        let unsupported = ArrayList<ArkTSTypeDesc>([ArkTSTypeDesc(), ArkTSTypeDesc(kind: ArkTSTypeKind.SCALAR, scalar: "IntNative"),
            ArkTSTypeDesc(kind: ArkTSTypeKind.SCALAR, scalar: ""),
            WrappedDesc(ArkTSTypeKind.OPTIONAL, WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Int32"))),
            TupleDesc([ScalarDesc("Int8")])])
        for (bad in unsupported) {
            @Expect(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([bad]), ScalarDesc("Int32"), 0, "__locals_",
                ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).isNone())
            @Expect(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), bad, 0, "__locals_",
                ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).isNone())
        }

        @Expect(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([ScalarDesc("Nothing")]), ScalarDesc("Int32"), 0,
            "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).isNone())
        @Expect(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Nothing"))]),
            ScalarDesc("Int32"), 0, "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE,
            ARKTS_DERIVE_OPTIONAL, TestBindings()).isNone())

        let mapDecl = StructDecl()
        mapDecl.identifier = SrcIdentifier("Map")
        mapDecl.fullPackageName = "std.collection"
        let map = StructTy("Map", mapDecl, [])
        let classified = ArkTSClassifyType(map)
        @Expect(classified.kind == ArkTSTypeKind.UNSUPPORTED)
        @Expect(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([classified]), classified, 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).isNone())
        @Expect(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([ScalarDesc("Junk")]), ScalarDesc("Int32"), 0,
            "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).isNone())
        @Expect(ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Junk"), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).isNone())
    }

    @TestCase
    func GeneratedWrappersConstructValidASTAcrossKinds(): Unit {
        let shapes = ArrayList<ArkTSTypeDesc>([ScalarDesc("Bool"),
            WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("String")),
            WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("Rune")),
            WrappedDesc(ArkTSTypeKind.ARRAY_COPY, WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Int64"))),
            TupleDesc([ScalarDesc("Int8"), ScalarDesc("UInt8")]),
            TupleDesc([ScalarDesc("Int16"), WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Bool")),
                WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("String"))]),
            WrappedDesc(ArkTSTypeKind.OPTIONAL,
                TupleDesc([ScalarDesc("Float32"), WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("Bool"))])),
            WrappedDesc(ArkTSTypeKind.OPTIONAL,
                WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("Int8")))])
        for (shape in shapes) {
            let body = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([shape]), shape, 1, "__locals_",
                ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
            ExpectSingleCallBlock(body)
        }
    }

    @TestCase
    func RestParamKeepsArrayCopy(): Unit {
        let body = ArkTSForeignWrapperBody(
            ArrayList<ArkTSTypeDesc>([WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("String"))]),
            ScalarDesc("Unit"), 0, "__locals_", 0, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL,
            TestBindings()).getOrThrow()
        let restCopy = RenderNode(body)
        @Expect(restCopy.contains("let __locals_rest_0 = Array<ark_interop.JSValue>(arg0.size, {"))
        @Expect(restCopy.contains("callMethod("))
        ExpectSingleCallBlock(body)
    }

    @TestCase
    func WrapperSourceUsesQualifiedInteropNames(): Unit {
        let body = ArkTSForeignWrapperBody(
            ArrayList<ArkTSTypeDesc>([WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("Int32"))]),
            WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("Int32")), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
        let code = RenderNode(body)
        @Expect(code.contains(": ark_interop.JSContext = cj_arkts_context_v1.__cj_arkts_current()"))
        @Expect(code.contains("Array<ark_interop.JSValue>("))
        @Expect(code.contains("Array<Int32>("))
        @Expect(!code.contains(": JSContext"))
        @Expect(!code.contains("Array<JSValue>"))
        ExpectSingleCallBlock(body)
    }

    @TestCase
    func ClassifyForeignClassAsObjectReference(): Unit {
        let point = ClassDecl()
        point.identifier = SrcIdentifier("Point")
        point.fullPackageName = "pkg"
        let pointTy = ClassTy("Point", point, [])
        point.EnableAttr(Attribute.ARKTS_CLASS_WRAPPER)
        let desc = ArkTSClassifyType(pointTy)
        @Expect(desc.kind == ArkTSTypeKind.REFERENCE)
        @Expect(desc.reference == (point))
        @Expect(ArkTSTypeDescGeneratable(desc))
        point.DisableAttr(Attribute.ARKTS_CLASS_WRAPPER)
        @Expect(ArkTSClassifyType(pointTy).kind == ArkTSTypeKind.UNSUPPORTED)
    }

    @TestCase
    func ReferenceElementsAreSupportedInContainers(): Unit {
        let point = ClassDecl()
        InitWrappedPoint(point)
        let pointTy = ClassTy("Point", point, [])
        let optionDecl = EnumDecl()
        optionDecl.identifier = SrcIdentifier("Option")
        optionDecl.fullPackageName = "std.core"
        let optionalPoint = EnumTy("Option", optionDecl, [pointTy])
        let optional = ArkTSClassifyType(optionalPoint)
        @Expect(optional.kind == ArkTSTypeKind.OPTIONAL)
        @Expect(optional.elements.size == 1)
        @Expect(optional.elements[0].kind == ArkTSTypeKind.REFERENCE)
        @Expect(ArkTSTypeDescGeneratable(optional))

        let arrayDecl = StructDecl()
        arrayDecl.identifier = SrcIdentifier("Array")
        arrayDecl.fullPackageName = "std.core"
        let pointArray = StructTy("Array", arrayDecl, [pointTy])
        let array = ArkTSClassifyType(pointArray)
        @Expect(array.kind == ArkTSTypeKind.ARRAY_COPY)
        @Expect(array.elements.size == 1)
        @Expect(array.elements[0].kind == ArkTSTypeKind.REFERENCE)
        @Expect(ArkTSTypeDescGeneratable(array))

        let nestedOptional = EnumTy("Option", optionDecl, [optionalPoint])
        @Expect(ArkTSClassifyType(nestedOptional).kind == ArkTSTypeKind.UNSUPPORTED)
        let arrayOfNestedOptional = StructTy("Array", arrayDecl, [nestedOptional])
        @Expect(ArkTSClassifyType(arrayOfNestedOptional).kind == ArkTSTypeKind.UNSUPPORTED)

        let nestedPointArray = StructTy("Array", arrayDecl, [pointArray])
        let nested = ArkTSClassifyType(nestedPointArray)
        @Expect(nested.kind == ArkTSTypeKind.ARRAY_COPY)
        @Expect(nested.elements.size == 1)
        @Expect(nested.elements[0].kind == ArkTSTypeKind.ARRAY_COPY)
        @Expect(ArkTSTypeDescGeneratable(nested))
        let optionalPointArray = StructTy("Array", arrayDecl, [optionalPoint])
        let maybeArray = ArkTSClassifyType(optionalPointArray)
        @Expect(maybeArray.kind == ArkTSTypeKind.ARRAY_COPY)
        @Expect(maybeArray.elements.size == 1)
        @Expect(maybeArray.elements[0].kind == ArkTSTypeKind.OPTIONAL)
        @Expect(maybeArray.elements[0].elements.size == 1)
        @Expect(maybeArray.elements[0].elements[0].kind == ArkTSTypeKind.REFERENCE)
        @Expect(ArkTSTypeDescGeneratable(maybeArray))

        let optionalArrayTy = EnumTy("Option", optionDecl, [pointArray])
        let optionalArray = ArkTSClassifyType(optionalArrayTy)
        @Expect(optionalArray.kind == ArkTSTypeKind.OPTIONAL)
        @Expect(optionalArray.elements.size == 1)
        @Expect(optionalArray.elements[0].kind == ArkTSTypeKind.ARRAY_COPY)
        @Expect(optionalArray.elements[0].elements.size == 1)
        @Expect(optionalArray.elements[0].elements[0].kind == ArkTSTypeKind.REFERENCE)
        @Expect(ArkTSTypeDescGeneratable(optionalArray))

        let float64 = PrimitiveTy(TypeKind.TYPE_FLOAT64)
        let pair = TupleTy([pointTy, float64])
        let tuple = ArkTSClassifyType(pair)
        @Expect(tuple.kind == ArkTSTypeKind.TUPLE)
        @Expect(tuple.elements.size == 2)
        @Expect(tuple.elements[0].kind == ArkTSTypeKind.REFERENCE)
        @Expect(tuple.elements[tuple.elements.size - 1].kind == ArkTSTypeKind.SCALAR)
        @Expect(ArkTSTypeDescGeneratable(tuple))
    }

    @TestCase
    func ContainerElementsConvertObjectReferencesDirectly(): Unit {
        let point = ClassDecl()
        InitWrappedPoint(point)
        let reference = ArkTSTypeDesc(kind: ArkTSTypeKind.REFERENCE)
        reference.reference = point
        let maybeReference = ArkTSTypeDesc(ArkTSTypeKind.OPTIONAL, [reference])
        let array = ArkTSTypeDesc(ArkTSTypeKind.ARRAY_COPY, [reference])
        let tuple = ArkTSTypeDesc(ArkTSTypeKind.TUPLE, [maybeReference, ScalarDesc("Float64")])

        let b1 = TestBindings()
        let toBody = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([tuple]), array, 0, "__locals_", ARKTS_NO_REST,
            ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, b1).getOrThrow()
        let toCode = RenderNode(toBody)
        @Expect(toCode.contains("__cj_arkts_ref_value().toJSValue()"))
        @Expect(toCode.contains("let __locals_copy_0 = Array<Point>(__locals_length_0"))
        @Expect(toCode.contains("if (!__locals_item_"))
        @Expect(toCode.contains("isObject()"))
        @Expect(toCode.contains("Point(__locals_item_0.asObject(), ())"))
        @Expect(b1.typeRefs.size == 1)
        @Expect(CollectDeclRefTargets(toBody, point) == 2)

        let b2 = TestBindings()
        let fromBody = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([array]), tuple, 0, "__locals_", ARKTS_NO_REST,
            ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, b2).getOrThrow()
        let fromCode = RenderNode(fromBody)
        @Expect(fromCode.contains("Option<Point>"))
        @Expect(fromCode.contains("not a 2-element array"))
        @Expect(fromCode.contains("isUndefined()"))
        @Expect(fromCode.contains("Point(__locals_item_0.asObject(), ())"))
        @Expect(b2.typeRefs.size == 1)
        @Expect(CollectDeclRefTargets(fromBody, point) == 2)

        let nestedArray = ArkTSTypeDesc(ArkTSTypeKind.ARRAY_COPY, [array])
        let optionalArray = ArkTSTypeDesc(ArkTSTypeKind.OPTIONAL, [array])
        let b3 = TestBindings()
        let nestedBody = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([optionalArray]), nestedArray, 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, b3).getOrThrow()
        let nestedCode = RenderNode(nestedBody)
        @Expect(nestedCode.contains("Array<ark_interop.JSValue>("))
        @Expect(nestedCode.contains("Array<Array<Point>>"))
        @Expect(nestedCode.contains(".asObject(), ())"))
        @Expect(b3.typeRefs.size == 2)
        @Expect(CollectDeclRefTargets(nestedBody, point) == 3)
    }

    @TestCase
    func RestPositionAcceptsReferenceElements(): Unit {
        let point = ClassDecl()
        InitWrappedPoint(point)
        let reference = ArkTSTypeDesc(kind: ArkTSTypeKind.REFERENCE)
        reference.reference = point
        let array = ArkTSTypeDesc(ArkTSTypeKind.ARRAY_COPY, [reference])
        let body = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([array]), ScalarDesc("Unit"), 0, "__locals_", 0,
            ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
        let code = RenderNode(body)
        @Expect(code.contains("__cj_arkts_ref_value().toJSValue()"))
        @Expect(code.contains("Array<ark_interop.JSValue>("))
    }

    @TestCase
    func ClassMemberSourceConvertsObjectReferences(): Unit {
        let point = ClassDecl()
        InitWrappedPoint(point)
        let reference = ArkTSTypeDesc(kind: ArkTSTypeKind.REFERENCE)
        reference.reference = point
        let b1 = TestBindings()
        let body = ArkTSClassMethodBody(ArrayList<ArkTSTypeDesc>([reference]), reference, 0, "__locals_", ARKTS_NO_REST,
            ArkTSMemberReceiver.INSTANCE, ArkTSReceiverKind.MODULE, 1, "class", b1).getOrThrow()
        let code = RenderNode(body)
        @Expect(code.contains("__cj_arkts_ref_value"))
        @Expect(code.contains("toJSValue"))
        @Expect(code.contains("isObject"))
        @Expect(code.contains("asObject()"))
        @Expect(CollectDeclRefTargets(body, point) == 1)

        let array = ArkTSTypeDesc(ArkTSTypeKind.ARRAY_COPY, [reference])
        let optional = ArkTSTypeDesc(ArkTSTypeKind.OPTIONAL, [reference])
        let b2 = TestBindings()
        let containerBody = ArkTSClassMethodBody(ArrayList<ArkTSTypeDesc>([optional]), array, 0, "__locals_",
            ARKTS_NO_REST, ArkTSMemberReceiver.INSTANCE, ArkTSReceiverKind.MODULE, 1, "class", b2).getOrThrow()
        let containerCode = RenderNode(containerBody)
        @Expect(containerCode.contains("Array<Point>"))
        @Expect(containerCode.contains("getElement"))
        @Expect(containerCode.contains("isObject"))
        @Expect(b2.typeRefs.size == 1)
        @Expect(CollectDeclRefTargets(containerBody, point) == 2)

        let b3 = TestBindings()
        let propBody = ArkTSClassPropertyBody(array, false, ArkTSMemberReceiver.INSTANCE, 0, "__locals_",
            ArkTSReceiverKind.MODULE, b3).getOrThrow()
        @Expect(RenderNode(propBody).contains("Array<Point>"))
        @Expect(b3.typeRefs.size == 1)
        @Expect(CollectDeclRefTargets(propBody, point) == 2)
    }

    @TestCase
    func ClassConstructorSourceUsesTheResolvedClass(): Unit {
        let body = ArkTSClassConstructorBody(ArrayList<ArkTSTypeDesc>([ScalarDesc("Float64")]), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, 1, ArkTSConstructorForm.DIRECT, TestBindings()).getOrThrow()
        let code = RenderNode(body)
        @Expect(code.contains("asClass()"))
        @Expect(code.contains(".new("))
        @Expect(code.contains("this.__cj_arkts_ref = "))
        @Expect(code.contains("asObject()"))
    }

    @TestCase
    func SuperThunkConstructorKeepsSuperFirst(): Unit {
        let body = ArkTSClassConstructorBody(ArrayList<ArkTSTypeDesc>([ScalarDesc("Float64")]), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, 1, ArkTSConstructorForm.SUPER_THUNK, TestBindings()).getOrThrow()
        let code = RenderNode(body)
        @Expect(code.contains("super({  =>"))
        @Expect(code.contains("}, ())"))
        @Expect(code.contains("asClass()"))
        @Expect(code.contains(".new("))
        @Expect(code.contains("__locals_object.asObject()"))
        @Expect(!code.contains("this.__cj_arkts_ref"))

        let optional = { name: String => WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc(name)) }
        let types = ArrayList<ArkTSTypeDesc>([ScalarDesc("Int32"), optional("String")])
        let optBody = ArkTSClassConstructorBody(types, 0, "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE,
            1, ArkTSConstructorForm.SUPER_THUNK, TestBindings()).getOrThrow()
        let optionalCode = RenderNode(optBody)
        @Expect(optionalCode.contains("super({  =>"))
        @Expect(optionalCode.contains("Array<ark_interop.JSValue>((__locals_last_0 + 1),"))
        @Expect(optionalCode.contains(".new(__locals_args_0)"))
    }

    @TestCase
    func ClassOptionalMembersForwardUpToTheLastSome(): Unit {
        let optional = { name: String => WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc(name)) }
        let types = ArrayList<ArkTSTypeDesc>([ScalarDesc("Int32"), optional("Int32"), optional("String")])
        let methodBody = ArkTSClassMethodBody(types, ScalarDesc("Unit"), 0, "__locals_", ARKTS_NO_REST,
            ArkTSMemberReceiver.INSTANCE, ArkTSReceiverKind.MODULE, 1, "class",
            TestBindings(memberName: "send")).getOrThrow()
        let method = RenderNode(methodBody)
        @Expect(method.contains("let __locals_last_0 = if (arg2.isSome())"))
        @Expect(method.contains("else if (arg1.isSome())"))
        @Expect(method.contains("Array<ark_interop.JSValue>((__locals_last_0 + 1), { __locals_index_0 =>"))
        @Expect(method.contains("case 0 =>"))
        @Expect(method.contains("case 1 =>"))
        @Expect(method.contains("case 2 =>"))
        @Expect(method.contains("case _ =>"))
        @Expect(method.contains("callMethod(\"send\", __locals_args_0)"))

        let ctorBody = ArkTSClassConstructorBody(types, 0, "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE,
            1, ArkTSConstructorForm.DIRECT, TestBindings()).getOrThrow()
        let ctor = RenderNode(ctorBody)
        @Expect(ctor.contains("let __locals_last_0 = if (arg2.isSome())"))
        @Expect(ctor.contains("let __locals_args_0 = Array<ark_interop.JSValue>((__locals_last_0 + 1),"))
        @Expect(ctor.contains(".new(__locals_args_0)"))

        let plainBody = ArkTSClassMethodBody(types, ScalarDesc("Unit"), 0, "__locals_", ARKTS_NO_REST,
            ArkTSMemberReceiver.INSTANCE, ArkTSReceiverKind.MODULE, types.size, "class",
            TestBindings(memberName: "send")).getOrThrow()
        let plain = RenderNode(plainBody)
        @Expect(!plain.contains("isSome"))
        @Expect(plain.contains("callMethod(\"send\", [__locals_arg_0, __locals_arg_1, __locals_arg_2])"))
    }

    @TestCase
    func ClassStaticMemberCallsWithThisArg(): Unit {
        let body = ArkTSClassMethodBody(ArrayList<ArkTSTypeDesc>([ScalarDesc("Float64")]), ScalarDesc("Unit"), 0,
            "__locals_", ARKTS_NO_REST, ArkTSMemberReceiver.STATIC, ArkTSReceiverKind.MODULE, 1, "class",
            TestBindings(className: "Counter")).getOrThrow()
        let code = RenderNode(body)
        @Expect(code.contains("asFunction().call("))
        @Expect(code.contains("thisArg:"))
        @Expect(code.contains("getProperty(\"Counter\")"))
        @Expect(!code.contains("__cj_arkts_ref_value"))
    }

    @TestCase
    func ClassifyForeignInterfaceAsObjectReference(): Unit {
        let person = InterfaceDecl()
        person.identifier = SrcIdentifier("IPerson")
        person.fullPackageName = "pkg"
        person.EnableAttr(Attribute.ARKTS_INTERFACE_WRAPPER)
        let personTy = InterfaceTy("IPerson", person, [])
        let reference = ArkTSClassifyType(personTy)
        @Expect(reference.kind == ArkTSTypeKind.REFERENCE)
        @Expect(reference.reference == (person))
        @Expect(reference.referenceImpl.isNone())

        @Expect(!ArkTSTypeDescGeneratable(reference))
        @Expect(ArkTSTypeDescName(reference) == "IPerson")

        let optionDecl = EnumDecl()
        optionDecl.identifier = SrcIdentifier("Option")
        optionDecl.fullPackageName = "std.core"
        let optional = EnumTy("Option", optionDecl, [personTy])
        let optionalDesc = ArkTSClassifyType(optional)
        @Expect(optionalDesc.kind == ArkTSTypeKind.OPTIONAL)
        @Expect(optionalDesc.elements.size == 1)
        @Expect(optionalDesc.elements[0].kind == ArkTSTypeKind.REFERENCE)

        let arrayDecl = StructDecl()
        arrayDecl.identifier = SrcIdentifier("Array")
        arrayDecl.fullPackageName = "std.core"
        let array = StructTy("Array", arrayDecl, [personTy])
        @Expect(ArkTSClassifyType(array).kind == ArkTSTypeKind.UNSUPPORTED)
        let wrapper = ClassDecl()
        wrapper.identifier = SrcIdentifier("IPersonClass")
        wrapper.fullPackageName = "pkg"
        wrapper.EnableAttr(Attribute.ARKTS_CLASS_WRAPPER)
        let wrapperTy = ClassTy("IPersonClass", wrapper, [])
        let classArray = StructTy("Array", arrayDecl, [wrapperTy])
        @Expect(ArkTSClassifyType(classArray).kind == ArkTSTypeKind.ARRAY_COPY)
    }

    @TestCase
    func InterfaceReferenceConversionUsesTheImplementationClass(): Unit {
        let person = InterfaceDecl()
        person.identifier = SrcIdentifier("IPerson")
        person.fullPackageName = "pkg"
        person.EnableAttr(Attribute.ARKTS_INTERFACE_WRAPPER)
        let impl = ClassDecl()
        impl.identifier = SrcIdentifier(ArkTSInterfaceImplName(person))
        impl.fullPackageName = "pkg"
        impl.EnableAttr(Attribute.ARKTS_INTERFACE_WRAPPER)
        @Expect(impl.identifier.Val() == "IPerson$arkts_impl")
        let reference = ArkTSTypeDesc(kind: ArkTSTypeKind.REFERENCE)
        reference.reference = person
        reference.referenceImpl = impl
        @Expect(ArkTSTypeDescGeneratable(reference))
        let body = ArkTSClassMethodBody(ArrayList<ArkTSTypeDesc>([reference]), reference, 0, "__locals_",
            ARKTS_NO_REST, ArkTSMemberReceiver.INSTANCE, ArkTSReceiverKind.MODULE, 1, "class",
            TestBindings()).getOrThrow()
        let code = RenderNode(body)
        @Expect(code.contains("__cj_arkts_ref_value"))
        @Expect(code.contains("toJSValue"))
        @Expect(code.contains("isObject"))
        @Expect(CollectDeclRefTargets(body, impl) == 1)
    }

    @TestCase
    func InterfaceCallAndIndexSourcesUseTheStoredObject(): Unit {
        let call = RenderNode(ArkTSInterfaceCallBody(
            ArrayList<ArkTSTypeDesc>([ScalarDesc("Float64"), ScalarDesc("Float64")]), ScalarDesc("Float64"),
            "__locals_", TestBindings()).getOrThrow())
        @Expect(call.contains("__cj_arkts_ref_value"))
        @Expect(call.contains("asFunction"))
        @Expect(call.contains("thisArg"))

        let getter = RenderNode(ArkTSInterfaceIndexBody(ScalarDesc("String"), ScalarDesc("String"), false,
            "__locals_", "interface", TestBindings()).getOrThrow())
        @Expect(getter.contains("getProperty"))
        @Expect(getter.contains("Option.None"))
        @Expect(getter.contains("Option.Some"))

        let setter = RenderNode(ArkTSInterfaceIndexBody(ScalarDesc("String"), ScalarDesc("String"), true,
            "__locals_", "interface", TestBindings()).getOrThrow())
        @Expect(setter.contains("setProperty"))

        let numeric = RenderNode(ArkTSInterfaceIndexBody(ScalarDesc("Float64"), ScalarDesc("Float64"), false,
            "__locals_", "interface", TestBindings()).getOrThrow())
        @Expect(numeric.contains("Int64("))
        @Expect(numeric.contains("toString()"))

        @Expect(ArkTSInterfaceIndexBody(ScalarDesc("Int32"), ScalarDesc("String"), false, "__locals_",
            "interface", TestBindings()).isNone())
    }

    @TestCase
    func FunctionWrapperGuardsNamespaceExportAndCallability(): Unit {
        let body = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([ScalarDesc("String")]), ScalarDesc("Float64"),
            1, "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL,
            TestBindings(moduleName: "m", exportName: "fn", namespaces: ["ns0"])).getOrThrow()
        let code = RenderNode(body)

        @Expect(code.contains("let __locals_nsvalue_0 = __locals_module.getProperty(\"ns0\")"))
        @Expect(code.contains("if (__locals_nsvalue_0.isUndefined()) {"))
        @Expect(code.contains("let __locals_namespace_0 = __locals_nsvalue_0.asObject()"))
        @Expect(code.contains("throw ForeignRuntimeException("))
        @Expect(code.contains("ArkTS foreign function 'fn': module 'm' has no namespace 'ns0'"))
        @Expect(code.contains("__locals_namespace_0.getProperty(\"fn\")"))
        @Expect(code.contains("if (__locals_target_0.isUndefined()) {"))
        @Expect(code.contains("has no export 'fn' in namespace 'ns0'"))
        @Expect(code.contains("if (!__locals_target_0.isFunction()) {"))
        @Expect(code.contains("the export is not a function"))
        @Expect(code.contains("let __locals_module = __locals_context.requireArkModule(\"m\").asObject()"))
        @Expect(CountOccurrences(code, "requireArkModule") == 1)
        @Expect(CountCatchBlocks(body) == 2)
        @Expect(code.contains("__locals_namespace_0.callMethod(\"fn\", [__locals_arg_0])"))
        @Expect(code.contains("let __locals_result = try {"))
        @Expect(code.contains("catch (__locals_error_0: BusinessException)"))
        @Expect(code.contains("((__locals_error_0.code != 34300002) && (__locals_error_0.code != 0))"))
        @Expect(code.contains("throw __locals_error_0"))
        @Expect(code.contains("failed: \" + __locals_error_0.toString()"))
        ExpectSingleCallBlock(body)
    }

    @TestCase
    func NothingResultThrowsForeignRuntimeException(): Unit {
        let body = ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Nothing"), 1, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()
        let code = RenderNode(body)
        @Expect(code.contains("throw ForeignRuntimeException(\"ArkTS never function returned\")"))
        @Expect(code.contains("catch (__locals_error_0: BusinessException)"))
        @Expect(!code.contains("ExternConversionException"))
    }

    @TestCase
    func ClassWrapperGuardsTheClassValueAndConstructor(): Unit {
        let body = ArkTSClassConstructorBody(ArrayList<ArkTSTypeDesc>([ScalarDesc("Float64")]), 1, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, 1, ArkTSConstructorForm.DIRECT,
            TestBindings(moduleName: "m", className: "Widget", namespaces: ["ui"])).getOrThrow()
        let code = RenderNode(body)

        @Expect(code.contains("let __locals_nsvalue_0 = __locals_module.getProperty(\"ui\")"))
        @Expect(code.contains("if (__locals_nsvalue_0.isUndefined()) {"))
        @Expect(code.contains("ArkTS foreign class 'Widget': module 'm' has no namespace 'ui'"))
        @Expect(code.contains("let __locals_classvalue = __locals_namespace_0.getProperty(\"Widget\")"))
        @Expect(code.contains("if (__locals_classvalue.isUndefined()) {"))
        @Expect(code.contains("has no export 'Widget' in namespace 'ui'"))
        @Expect(code.contains("if (!__locals_classvalue.isFunction()) {"))
        @Expect(code.contains("the export is not a constructor"))
        let callable = code.indexOf("if (!__locals_classvalue.isFunction()) {").getOrDefault({ => Int64.Max })
        let asClass = code.indexOf("let __locals_class = __locals_classvalue.asClass()").getOrDefault({ => Int64.Max })
        @Expect(callable < asClass)
        @Expect(code.contains("let __locals_object = try {"))
        @Expect(code.contains("__locals_class.new(__locals_arg_0)"))
        @Expect(CountCatchBlocks(body) == 1)
        @Expect(code.contains("this.__cj_arkts_ref = __locals_object.asObject()"))

        let thunkBody = ArkTSClassConstructorBody(ArrayList<ArkTSTypeDesc>([ScalarDesc("Float64")]), 1, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, 1, ArkTSConstructorForm.SUPER_THUNK,
            TestBindings(moduleName: "m", className: "Widget", namespaces: ["ui"])).getOrThrow()
        let thunk = RenderNode(thunkBody)
        @Expect(thunk.contains("if (!__locals_classvalue.isFunction()) {"))
        @Expect(thunk.contains("the export is not a constructor"))
        @Expect(CountCatchBlocks(thunkBody) == 1)
        @Expect(!thunk.contains("this.__cj_arkts_ref"))
    }

    @TestCase
    func ClassMembersGuardExistenceAndCallability(): Unit {
        let instBody = ArkTSClassMethodBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Unit"), 0, "__locals_",
            ARKTS_NO_REST, ArkTSMemberReceiver.INSTANCE, ArkTSReceiverKind.MODULE, 0, "class",
            TestBindings(moduleName: "m", className: "Point", memberName: "reset")).getOrThrow()
        let instance = RenderNode(instBody)
        @Expect(instance.contains("let __locals_target_0 = this.__cj_arkts_ref_value().getProperty(\"reset\")"))
        @Expect(instance.contains("if (__locals_target_0.isUndefined()) {"))
        @Expect(instance.contains("ArkTS foreign class 'Point' member 'reset' in module 'm' does not exist"))
        @Expect(instance.contains("if (!__locals_target_0.isFunction()) {"))
        @Expect(instance.contains("ArkTS foreign class 'Point' member 'reset' in module 'm' is not a function"))
        @Expect(instance.contains("this.__cj_arkts_ref_value().callMethod(\"reset\", Array<ark_interop.JSValue>())"))
        @Expect(CountCatchBlocks(instBody) == 1)

        let staticBody = ArkTSClassMethodBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Unit"), 1, "__locals_",
            ARKTS_NO_REST, ArkTSMemberReceiver.STATIC, ArkTSReceiverKind.MODULE, 0, "class",
            TestBindings(moduleName: "m", className: "Point", memberName: "origin", namespaces: ["geom"])).getOrThrow()
        let staticMember = RenderNode(staticBody)
        @Expect(staticMember.contains("let __locals_classvalue = __locals_namespace_0.getProperty(\"Point\")"))
        @Expect(staticMember.contains("if (__locals_classvalue.isUndefined()) {"))
        @Expect(staticMember.contains("has no export 'Point'"))
        @Expect(staticMember.contains("let __locals_target_0 = __locals_classvalue.getProperty(\"origin\")"))
        @Expect(staticMember.contains("does not exist"))
        @Expect(staticMember.contains("is not a function"))
        @Expect(staticMember.contains("__locals_target_0.asFunction().call(Array<ark_interop.JSValue>(), thisArg: __locals_classvalue)"))
        @Expect(CountCatchBlocks(staticBody) == 1)
    }

    @TestCase
    func ClassPropertyAccessIsTranslatedWithoutExistenceRejection(): Unit {
        let getterBody = ArkTSClassPropertyBody(ScalarDesc("Int32"), false, ArkTSMemberReceiver.INSTANCE, 0,
            "__locals_", ArkTSReceiverKind.MODULE,
            TestBindings(moduleName: "m", className: "Point", memberName: "x")).getOrThrow()
        let getter = RenderNode(getterBody)
        @Expect(getter.contains("let __locals_result = try {"))
        @Expect(getter.contains("this.__cj_arkts_ref_value().getProperty(\"x\")"))
        @Expect(CountCatchBlocks(getterBody) == 1)
        @Expect(!getter.contains("does not exist"))

        let setterBody = ArkTSClassPropertyBody(ScalarDesc("Int32"), true, ArkTSMemberReceiver.INSTANCE, 0,
            "__locals_", ArkTSReceiverKind.MODULE,
            TestBindings(moduleName: "m", className: "Point", memberName: "x")).getOrThrow()
        let setter = RenderNode(setterBody)
        @Expect(setter.contains("this.__cj_arkts_ref_value().setProperty(\"x\", __locals_context.number(Float64(arg0)).toJSValue())"))
        @Expect(CountCatchBlocks(setterBody) == 1)
        @Expect(!setter.contains("does not exist"))
    }

    @TestCase
    func InterfaceWrapperGuardsTheCallSignatureAndTranslatesAccess(): Unit {
        let callBody = ArkTSInterfaceCallBody(
            ArrayList<ArkTSTypeDesc>([ScalarDesc("Float64"), ScalarDesc("Float64")]), ScalarDesc("Float64"),
            "__locals_", TestBindings(moduleName: "m", className: "Fn", memberName: "()")).getOrThrow()
        let call = RenderNode(callBody)
        @Expect(call.contains("let __locals_self_0 = this.__cj_arkts_ref_value()"))
        @Expect(call.contains("let __locals_selfvalue_0 = __locals_self_0.toJSValue()"))
        @Expect(call.contains("if (!__locals_selfvalue_0.isFunction()) {"))
        @Expect(call.contains("ArkTS foreign interface 'Fn' member '()' in module 'm' is not callable"))
        @Expect(call.contains("let __locals_function_0 = __locals_selfvalue_0.asFunction()"))
        @Expect(call.contains("__locals_function_0.call([__locals_arg_0, __locals_arg_1], thisArg: __locals_selfvalue_0)"))
        @Expect(CountCatchBlocks(callBody) == 1)

        let indexGetterBody = ArkTSInterfaceIndexBody(ScalarDesc("String"), ScalarDesc("String"), false,
            "__locals_", "interface", TestBindings()).getOrThrow()
        let indexGetter = RenderNode(indexGetterBody)
        @Expect(indexGetter.contains("let __locals_self_0 = this.__cj_arkts_ref_value()"))
        @Expect(indexGetter.contains("__locals_self_0.getProperty(arg0)"))
        @Expect(indexGetter.contains("Option.None"))
        @Expect(indexGetter.contains("Option.Some"))
        @Expect(CountCatchBlocks(indexGetterBody) == 1)

        let indexSetterBody = ArkTSInterfaceIndexBody(ScalarDesc("String"), ScalarDesc("String"), true,
            "__locals_", "interface", TestBindings()).getOrThrow()
        let indexSetter = RenderNode(indexSetterBody)
        @Expect(indexSetter.contains("let __locals_self_0 = this.__cj_arkts_ref_value()"))
        @Expect(indexSetter.contains("__locals_self_0.setProperty(arg0, __locals_context.string(arg1).toJSValue())"))
        @Expect(CountCatchBlocks(indexSetterBody) == 1)
    }

    @TestCase
    func OnlyRuntimeFailureCodesAreTranslatedAtEachCallSite(): Unit {
        let sites = ArrayList<(String, Block)>()
        sites.add(("function", ArkTSForeignWrapperBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Unit"), 0,
            "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, TestBindings()).getOrThrow()))
        sites.add(("class member", ArkTSClassMethodBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Unit"), 0,
            "__locals_", ARKTS_NO_REST, ArkTSMemberReceiver.INSTANCE, ArkTSReceiverKind.MODULE, 0, "class",
            TestBindings()).getOrThrow()))
        sites.add(("constructor", ArkTSClassConstructorBody(ArrayList<ArkTSTypeDesc>([]), 0, "__locals_",
            ARKTS_NO_REST, ArkTSReceiverKind.MODULE, 0, ArkTSConstructorForm.DIRECT, TestBindings()).getOrThrow()))
        sites.add(("property get", ArkTSClassPropertyBody(ScalarDesc("Int32"), false, ArkTSMemberReceiver.INSTANCE, 0,
            "__locals_", ArkTSReceiverKind.MODULE, TestBindings()).getOrThrow()))
        sites.add(("property set", ArkTSClassPropertyBody(ScalarDesc("Int32"), true, ArkTSMemberReceiver.INSTANCE, 0,
            "__locals_", ArkTSReceiverKind.MODULE, TestBindings()).getOrThrow()))
        sites.add(("interface call", ArkTSInterfaceCallBody(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Unit"),
            "__locals_", TestBindings()).getOrThrow()))
        sites.add(("interface index get", ArkTSInterfaceIndexBody(ScalarDesc("String"), ScalarDesc("String"), false,
            "__locals_", "interface", TestBindings()).getOrThrow()))
        sites.add(("interface index set", ArkTSInterfaceIndexBody(ScalarDesc("String"), ScalarDesc("String"), true,
            "__locals_", "interface", TestBindings()).getOrThrow()))
        for ((name, body) in sites) {
            let code = RenderNode(body)
            let translated = if (name == "function") { 2 } else { 1 }
            @Expect(CountCatchBlocks(body) == translated)
            @Expect(CountOccurrences(code, "34300002") == translated)
            @Expect(code.contains("((__locals_error_0.code != 34300002) && (__locals_error_0.code != 0))"))
            @Expect(code.contains("throw __locals_error_0"))
            for (otherCode in ["34300003", "34300004", "34300005", "34300006", "34300007", "34300008"]) {
                @Expect(!code.contains(otherCode))
            }
        }
    }
    @TestCase
    func EntrySelectionAndFactoryRetainSourceIdentity(): Unit {
        let file = Parse("public func start(): Unit {}")
        let entry = (file.decls[0] as FuncDecl).getOrThrow()
        entry.curFile = file
        @Expect(!IsArkTSEntry(entry))
        entry.EnableAttr(Attribute.ARKTS)
        @Expect(IsArkTSEntry(entry))
        for (attr in [Attribute.IMPORTED, Attribute.FOREIGN, Attribute.ARKTS_LOWERED, Attribute.ARKTS_FUNCTION_WRAPPER]) {
            entry.EnableAttr(attr)
            @Expect(!IsArkTSEntry(entry))
            entry.DisableAttr(attr)
        }
        let factory = ASTFactory(diag, diag.GetSourceManager())
        let generated = factory.CreateEntry(entry, "9", ARKTS_GENERATED_PREFIX)
        @Assert(generated.size == 2)
        let bound = [0, 0]
        for (decl in generated) {
            @Expect(decl.TestAttr(Attribute.COMPILER_ADD))
            Walker(decl, visitPre: { n =>
                if (let Some(ref) <- (n as RefExpr) && ref.ref.target == entry) {
                    @Expect(ref.ref.identifier.Val() == "start")
                    bound[0]++
                }
                if (let Some(lit) <- (n as LitConstExpr) && lit.stringValue == "start") { bound[1]++ }
                VisitAction.WALK_CHILDREN
            }).Walk()
        }
        @Expect(bound[0] == 1)
        @Expect(bound[1] == 1)
        let wrapperDecl = (generated[0] as FuncDecl).getOrThrow()
        @Expect(wrapperDecl.identifier.Val(), "__cj_arkts_entry_9")
        let regDecl = (generated[1] as VarDecl).getOrThrow()
        @Expect(regDecl.identifier.Val(), "__cj_arkts_registration_9")
    }

    @TestCase
    func RawValueAndWriteOnlyChecksRespectGateAndUsage(): Unit {
        let experimental = ExperimentalEnabled()
        let target = TargetSupported()
        let anno = Annotation()
        let _ = diag.DisableDiagnose()
        let owner = ClassDecl()
        let property = PropDecl()
        property.identifier = SrcIdentifier("secret")
        property.outerDecl = owner
        property.EnableAttr(Attribute.ARKTS_WRITE_ONLY_PROP)
        owner.EnableAttr(Attribute.ARKTS_CLASS_WRAPPER)
        let ref = RefExpr()
        ref.ref.target = property
        try {
            SetExperimentalEnabled(false)
            SetTargetSupported(true)
            CheckAnnoRawValue(property, anno, diag)
            @Expect(ArkTSWriteOnlyTargetProp(ref).isNone())
            SetExperimentalEnabled(true)
            @Expect(ArkTSWriteOnlyTargetProp(ref).getOrThrow().objectId == property.objectId)
            CheckArkTSWriteOnlyUsage(ref, diag)
            ref.EnableAttr(Attribute.LEFT_VALUE)
            @Expect(ArkTSWriteOnlyTargetProp(ref).isNone())
            CheckArkTSWriteOnlyCompoundTarget(ref, diag)
            CheckAnnoRawValue(property, anno, diag)
            let diagnostics = diag.GetStoredDiags()
            @Assert(diagnostics.size, 3)
            @Expect(diagnostics[0].rKind == DiagKindRefactor.sema_arkts_write_only_read)
            @Expect(diagnostics[1].rKind == DiagKindRefactor.sema_arkts_write_only_read)
            @Expect(diagnostics[2].rKind == DiagKindRefactor.sema_arkts_raw_value_misplaced)
            diag.EnableDiagnose()
            let fd = FuncDecl()
            ApplyArkTSHasThisType(fd, diag)
            @Expect(!IsArkTSWrapperDesugarReturn(ReturnExpr()))
            RejectArkTSDeclExtend(ExtendDecl(), diag)
        } finally {
            SetExperimentalEnabled(experimental)
            SetTargetSupported(target)
        }
    }

    @TestCase
    func PreparedEnumAdvancesNumericCounterAfterFraction(): Unit {
        let experimental = ExperimentalEnabled()
        let target = TargetSupported()
        try {
            SetExperimentalEnabled(true)
            SetTargetSupported(true)
            ResetState()
            let pkg = Package()
            let file = File()
            pkg.files.add(file)
            let ed = EnumDecl()
            file.decls.add(ed)
            ed.identifier = SrcIdentifier("Code")
            ed.EnableAttr(Attribute.FOREIGN)
            let annotation = Annotation()
            annotation.kind = Anno.ARKTS
            ed.annotations.add(annotation)
            for ((name, raw) in [("First", ""), ("Half", "1.25"), ("Next", ""), ("Hex", "+0x10"), ("AfterHex", "")]) {
                let ctor = VarDecl()
                ctor.identifier = SrcIdentifier(name)
                ed.constructors.add(ctor)
                if (!raw.isEmpty()) {
                    let value = Annotation()
                    value.kind = Anno.ARKTS_RAW_VALUE
                    let arg = FuncArg()
                    arg.expr = LitConstExpr(if (raw == "+0x10") { LitConstKind.INTEGER } else { LitConstKind.FLOAT }, raw)
                    value.args.add(arg)
                    ctor.annotations.add(value)
                }
            }
            PrepareVariablesAndEnums(pkg, diag)
            @Expect(ed.TestAttr(Attribute.ARKTS_LOWERED))
            @Expect(!ed.TestAttr(Attribute.FOREIGN))
            let desc = ArkTSClassifyType(EnumTy("Code", ed, []))
            AttachEnumMembers(desc, { _ => ArkTSTypeDesc() }, { _ => ArkTSTypeDesc() }, None)
            @Assert(desc.enumMembers.size == 5)
            @Expect(desc.enumMembers[0].value == "0")
            @Expect(desc.enumMembers[1].value == "1.25")
            @Expect(desc.enumMembers[2].value == "2.25")
            @Expect(desc.enumMembers[3].value == "16")
            @Expect(desc.enumMembers[4].value == "17")
            ResetState()
            @Expect(CapabilityEnabled())
        } finally {
            ResetState()
            SetExperimentalEnabled(experimental)
            SetTargetSupported(target)
        }
    }
    private func PopulateSupport(imports: WrapperImports): Unit {
        for (p in [ARKTS_INTEROP_FULL_PACKAGE, ARKTS_CONTEXT_ABI_FULL_PACKAGE]) {
            imports.packageDecls[p] = PackageDecl(Package(p))
        }
        for ((packageName, name) in [(ARKTS_LANGUAGE_PACKAGE, ARKTS_RUNTIME_EXCEPTION),
            (ARKTS_LANGUAGE_PACKAGE, ARKTS_BUSINESS_EXCEPTION), (ARKTS_CORE_PACKAGE, ARKTS_CONVERSION_EXCEPTION),
            (ARKTS_INTEROP_FULL_PACKAGE, "JSObject"), (ARKTS_CONTEXT_ABI_FULL_PACKAGE, ARKTS_CONTEXT_CURRENT)]) {
            let d = ClassDecl()
            d.fullPackageName = packageName
            d.identifier = SrcIdentifier(name)
            d.SetTy(ClassTy(name, d, []))
            imports.AddGeneratedDeclToDeclMap(d)
        }
    }

    private func WithPreparedForeignType(source: String, run: (ArkTSLoweringContext, ClassLikeDecl, WrapperImports) -> Unit): Unit {
        let experimental = ExperimentalEnabled()
        let target = TargetSupported()
        try {
            SetExperimentalEnabled(true)
            SetTargetSupported(true)
            let sm = SourceManager()
            diag.SetSourceManager(sm)
            let opts = GlobalOptions()
            opts.experimentalMode = true
            opts.enableArktsInterop = true
            opts.target.env = EnvironmentType.OHOS
            let parser = Parser(source, diag, sm).EnableCustomAnno()
            parser.SetCompileOptions(opts)
            let file = parser.ParseTopLevel()
            let pkg = Package("sample")
            file.curPackage = pkg
            pkg.files.add(file)
            let owner = (file.decls[0] as ClassLikeDecl).getOrThrow()
            owner.curFile = file
            owner.fullPackageName = pkg.fullPackageName
            let imports = WrapperImports()
            PopulateSupport(imports)
            AddArkTSInteropImports(ArrayList<Package>([pkg]), true, diag, sm, { _ => true })
            PrepareClasses(pkg, diag, sm, imports)
            PrepareInterfaces(pkg, diag, sm, imports)
            @Assert(diag.GetErrorCount(), 0u64)
            @Assert(IsArkTSClassWrapper(owner) || IsArkTSPreparedInterface(owner))
            let lower = CreateArkTSLoweringContext(ASTContext(pkg), diag, sm, imports, { t =>
                if (let Some(written) <- (t as PrimitiveType)) { written.SetTy(PrimitiveTy(written.kind)) }
            }, { _ => }, references: HashMap<Node, Decl>())
            let _ = diag.DisableDiagnose()
            run(lower, owner, imports)
        } finally {
            diag.EnableDiagnose()
            SetExperimentalEnabled(experimental)
            SetTargetSupported(target)
        }
    }

    private func LowerPreparedForeignType(lower: ArkTSLoweringContext): Unit {
        LowerArkTSClasses(lower, { _ => throw Exception("unexpected default argument") },
            { _ => throw Exception("unexpected None") }, { _, _ => throw Exception("unexpected function type") })
    }

    @TestCase
    func ForeignInterfaceOptionalParamBreaksInterfaceAndImpl(): Unit {
        WithPreparedForeignType(#"@ArkTS
public foreign interface Listener {
    func read(x!: Int32 = 1): Int32
}"#, { lower, owner, imports =>
            let impl = ArkTSInterfaceImpl(owner, imports).getOrThrow()
            @Expect(impl.identifier.Val(), "Listener$arkts_impl")
            LowerPreparedForeignType(lower)
            let reported = diag.GetStoredDiags()
            @Expect(reported.size, 1)
            @Expect(reported[0].rKind, DiagKindRefactor.sema_arkts_foreign_interface_invalid)
            @Expect(reported[0].errorMessage.contains("optional parameters on foreign interface members"))
            @Expect(owner.TestAttr(Attribute.IS_BROKEN))
            @Expect(impl.TestAttr(Attribute.IS_BROKEN))
        })
    }

    @TestCase
    func ForeignPropertiesReportMissingSupportSeparatelyFromRuntime(): Unit {
        WithPreparedForeignType(#"@ArkTS
public foreign class Point {
    public prop visible: Bool
    public prop selected: Bool
}"#, { lower, owner, imports =>
            for (member in owner.GetMemberDecls()) {
                if (let Some(property) <- (member as PropDecl)) {
                    let getter = property.getters[0]
                    @Assert(getter.TestAttr(Attribute.COMPILER_ADD))
                    getter.curFile = owner.curFile
                    getter.begin = property.begin
                    getter.end = property.end
                }
            }
            imports.packageDecls.remove(ARKTS_INTEROP_FULL_PACKAGE)
            imports.members[ARKTS_CORE_PACKAGE].remove(ARKTS_CONVERSION_EXCEPTION)
            LowerPreparedForeignType(lower)
            let reported = diag.GetStoredDiags()
            @Expect(reported.size, 3)
            let properties = ArrayList<String>()
            var runtimeCount = 0
            for (d in reported) {
                if (d.rKind == DiagKindRefactor.sema_arkts_foreign_support_unavailable) {
                    properties.add(d.errorMessage)
                } else if (d.rKind == DiagKindRefactor.sema_arkts_foreign_runtime_unavailable) {
                    runtimeCount++
                    @Expect(d.GetBegin() == owner.GetBegin())
                    @Expect(d.errorMessage.contains("class 'Point'"))
                }
            }
            @Expect(properties.size, 2)
            @Expect(properties.any({ msg => msg.contains("'visible'") }))
            @Expect(properties.any({ msg => msg.contains("'selected'") }))
            @Expect(runtimeCount, 1)
        })
    }

    @TestCase
    func BrokenForeignPropertyIsNotDiagnosedAgain(): Unit {
        WithPreparedForeignType(#"@ArkTS
public foreign class Point {
    public prop broken: Missing
    public prop unchecked: Missing
}"#, { lower, owner, _ =>
            owner.GetMemberDecls()[0].EnableAttr(Attribute.IS_BROKEN)
            LowerPreparedForeignType(lower)
            let reported = diag.GetStoredDiags()
            @Expect(reported.size, 1)
            @Expect(reported[0].rKind, DiagKindRefactor.sema_arkts_foreign_ret_type_unsupported)
            @Expect(reported[0].errorMessage.contains("'unchecked'"))
        })
    }

    @TestCase
    func LoweredFunctionPinsImportsAndBindsPlaceholders(): Unit {
        let experimental = ExperimentalEnabled()
        let target = TargetSupported()
        try {
            SetExperimentalEnabled(true)
            SetTargetSupported(true)
            let pkg = Package("sample")
            let file = Parse("func twice(value: Int32): Int32 { return value }")
            file.curPackage = pkg
            pkg.files.add(file)
            let fd = (file.decls[0] as FuncDecl).getOrThrow()
            fd.curFile = file
            fd.EnableAttr(Attribute.ARKTS_FUNCTION_WRAPPER)
            let fb = fd.funcBody.getOrThrow()
            fb.body = None
            let imports = WrapperImports()
            let refs = HashMap<Node, Decl>()
            let ctx = ASTContext(pkg)
            ctx.curPackage = pkg
            let collected = ArrayList<Node>()
            let lower = CreateArkTSLoweringContext(ctx, diag, diag.GetSourceManager(), imports, { written =>
                if (let Some(t) <- (written as PrimitiveType)) { t.SetTy(PrimitiveTy(t.kind)) }
            }, { node => collected.add(node) }, references: refs)
            let a = Annotation()
            a.kind = Anno.ARKTS
            fd.annotations.add(a)
            AddArkTSInteropImports(ArrayList<Package>([pkg]), true, diag, diag.GetSourceManager(), { _ => true })
            PopulateSupport(imports)
            let savedScope = ctx.currentScopeName
            LowerArkTSForeignFunctions(lower)
            @Assert(fb.body.isSome())
            @Expect(!refs.isEmpty())
            @Expect(!collected.isEmpty())
            @Expect(ctx.currentScopeName == savedScope)
            let bound = HashSet<String>()
            Walker(fb.body.getOrThrow(), visitPre: { n =>
                if (let Some(e) <- (n as LitConstExpr)) { bound.add(e.stringValue) }
                if (let Some(e) <- (n as RefExpr) && e.ref.target == fb.paramLists[0].params[0]) {
                    bound.add("arg:" + e.ref.identifier.Val())
                }
                VisitAction.WALK_CHILDREN
            }).Walk()
            @Expect(bound.contains("sample"))
            @Expect(bound.contains("twice"))
            @Expect(bound.contains("arg:value"))
            let retained = refs.size
            LowerArkTSFunctions(lower)
            @Expect(refs.size == retained)
        } finally {
            SetExperimentalEnabled(experimental)
            SetTargetSupported(target)
        }
    }
    @TestCase
    func LowerClassAndGlobalGetterThroughPreparedDeclarations(): Unit {
        let experimental = ExperimentalEnabled()
        let target = TargetSupported()
        try {
            SetExperimentalEnabled(true)
            SetTargetSupported(true)
            let pkg = Package("sample")
            let file = Parse("class Point { public func read(): Int32 { return 3 } }\nfunc count(): Int32 { return 1 }")
            file.curPackage = pkg
            pkg.files.add(file)
            let cd = (file.decls[0] as ClassDecl).getOrThrow()
            let fd = (file.decls[1] as FuncDecl).getOrThrow()
            let method = (cd.GetMemberDecls()[0] as FuncDecl).getOrThrow()
            method.funcBody.getOrThrow().body = None
            method.EnableAttr(Attribute.COMPILER_ADD)
            method.curFile = file
            method.outerDecl = cd
            for (d in file.decls) {
                d.curFile = file
                d.fullPackageName = pkg.fullPackageName
                let a = Annotation()
                a.kind = Anno.ARKTS
                d.annotations.add(a)
                d.EnableAttr(Attribute.FOREIGN)
            }
            let opt = FuncArg()
            opt.name = SrcIdentifier("globalVar")
            opt.expr = LitConstExpr(LitConstKind.BOOL, "true")
            fd.annotations[0].args.add(opt)
            fd.funcBody.getOrThrow().body = None
            let imports = WrapperImports()
            PopulateSupport(imports)
            let sm = diag.GetSourceManager()
            let pkgs = ArrayList<Package>([pkg])
            AddArkTSInteropImports(pkgs, true, diag, sm, { _ => true })
            let count = file.imports.size
            @Expect(count == 9)
            AddArkTSInteropImports(pkgs, true, diag, sm, { _ => true })
            @Expect(file.imports.size == count)
            PrepareClasses(pkg, diag, sm, imports)
            @Assert(IsArkTSClassWrapper(cd))
            @Expect(cd.GetMemberDecls().size == 5)
            let ctx = ASTContext(pkg)
            let refs = HashMap<Node, Decl>()
            let lower = CreateArkTSLoweringContext(ctx, diag, sm, imports, { t =>
                if (let Some(written) <- (t as PrimitiveType)) { written.SetTy(PrimitiveTy(written.kind)) }
            }, { _ => }, references: refs)
            LowerArkTSClasses(lower, { _ => throw Exception("unexpected default argument") },
                { _ => throw Exception("unexpected None") }, { _, _ => throw Exception("unexpected function type") })
            @Assert(method.funcBody.getOrThrow().body.isSome())
            LowerArkTSVariables(lower)
            CheckArkTSExportedVariables(lower)
            let body = fd.funcBody.getOrThrow().body
            @Assert(body.isSome())
            let names = HashSet<String>()
            Walker(body.getOrThrow(), visitPre: { n =>
                if (let Some(e) <- (n as RefExpr) && e.ref.target.isSome()) { names.add(e.ref.identifier.Val()) }
                VisitAction.WALK_CHILDREN
            }).Walk()
            @Expect(names.contains(ARKTS_CONVERSION_ALIAS))
            @Expect(!fd.TestAttr(Attribute.IS_BROKEN))
        } finally {
            SetExperimentalEnabled(experimental)
            SetTargetSupported(target)
        }
    }
    @TestCase
    func UnsupportedReturnPrecedesParameterAndModuleDiagnostics(): Unit {
        let experimental = ExperimentalEnabled()
        let target = TargetSupported()
        try {
            SetExperimentalEnabled(true)
            SetTargetSupported(true)
            let pkg = Package("sample")
            let file = Parse("func read(arg: Missing): Absent { throw Exception() }")
            pkg.files.add(file)
            let fd = (file.decls[0] as FuncDecl).getOrThrow()
            fd.curFile = file
            fd.EnableAttr(Attribute.ARKTS_FUNCTION_WRAPPER)
            let fb = fd.funcBody.getOrThrow()
            fb.body = None
            let a = Annotation()
            a.kind = Anno.ARKTS
            let moduleOption = FuncArg()
            moduleOption.name = SrcIdentifier("module")
            moduleOption.expr = LitConstExpr(LitConstKind.STRING, "./bad")
            a.args.add(moduleOption)
            fd.annotations.add(a)
            let lower = CreateArkTSLoweringContext(ASTContext(pkg), diag, diag.GetSourceManager(), WrapperImports(),
                { _ => }, { _ => })
            let _ = diag.DisableDiagnose()
            LowerArkTSFunctions(lower)
            let reported = diag.GetStoredDiags()
            @Assert(reported.size == 1)
            @Expect(reported[0].rKind == DiagKindRefactor.sema_arkts_foreign_ret_type_unsupported)
            @Expect(fd.TestAttr(Attribute.IS_BROKEN))
            @Expect(fb.body.isNone())
        } finally {
            diag.EnableDiagnose()
            SetExperimentalEnabled(experimental)
            SetTargetSupported(target)
        }
    }
}
