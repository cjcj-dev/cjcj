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
private func Placeholder(key: String): String { ARKTS_PLACEHOLDER_LITERAL_PREFIX + key }
private func InitWrappedPoint(point: ClassDecl): Unit {
    point.identifier = SrcIdentifier("Point")
    point.fullPackageName = "pkg"
    point.EnableAttr(Attribute.ARKTS_CLASS_WRAPPER)
}
private func CountOccurrences(text: String, needle: String): Int64 {
    return (text.size - text.replace(needle, "").size) / needle.size
}

private class WrapperImports <: SemaImportManager & SemaCjoManager {
    private let diag = DiagnosticEngine()
    let packageDecls = HashMap<String, PackageDecl>()
    let members = HashMap<String, HashMap<String, ArrayList<Decl>>>()
    public func GetPackageCjoVersion(_: String): (UInt8, UInt8) { return (2, 3) }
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

    private func ExpectSingleCall(file: File): Unit {
        let counts = [0, 0]
        Walker(file, visitPre: { node =>
            if (let Some(access) <- (node as MemberAccess)) {
                if (access.field.Val() == "callMethod") { counts[0]++ }
                if (access.field.Val() == "requireArkModule") { counts[1]++ }
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
        @Expect(counts[0] == 1)
        @Expect(counts[1] == 1)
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
        let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Int32"))]),
            WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("String")), 1, "__locals_")

        @Expect(code.contains("match (__argument_0)"))
        @Expect(code.contains("case Option.Some(__locals_some_0) =>"))
        @Expect(code.contains("__locals_context.number(Float64(__locals_some_0)).toJSValue()"))
        @Expect(code.contains("case Option.None => __locals_context.undefined().toJSValue()"))

        @Expect(code.contains("if (__locals_result.isNull() || __locals_result.isUndefined())"))
        @Expect(code.contains("Option.Some(__locals_result.asString().toString())"))
        @Expect(!code.contains("asUndefined"))
        @Expect(code.contains("catch (__locals_error_0: BusinessException)"))

        @Expect(code.contains(Placeholder("__module__")))
        @Expect(code.contains(Placeholder("__namespace_0__")))
        @Expect(code.contains(Placeholder("__name__")))
        @Expect(code.contains(": ark_interop.JSContext ="))
        let file = Parse(code)
        @Expect(diag.GetErrorCount() == 0)
        ExpectSingleCall(file)
    }

    @TestCase
    func OptionalArgumentsForwardUpToTheLastSome(): Unit {
        let optional = { name: String => WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc(name)) }
        let single = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([optional("Int32")]), ScalarDesc("Unit"), 0, "__locals_")
        @Expect(single.contains("let __locals_last_0 = if (__argument_0.isSome()) {\n        0\n    } else {\n        -1\n    }"))
        @Expect(single.contains("Array<ark_interop.JSValue>(__locals_last_0 + 1, { __locals_index_0 =>"))
        @Expect(single.contains("case 0 => __locals_arg_0"))
        let singleFile = Parse(single)
        @Expect(diag.GetErrorCount() == 0)
        ExpectSingleCall(singleFile)

        let pair = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([optional("Int32"), optional("String")]), ScalarDesc("Unit"), 0, "__locals_")
        @Expect(pair.contains("let __locals_last_0 = if (__argument_1.isSome()) {\n        1\n    } else if " + "(__argument_0.isSome()) {\n        0\n    } else {\n        -1\n    }"))
        @Expect(pair.contains("Array<ark_interop.JSValue>(__locals_last_0 + 1, { __locals_index_0 =>"))
        @Expect(pair.contains("case 0 => __locals_arg_0"))
        @Expect(pair.contains("case 1 => __locals_arg_1"))
        let pairFile = Parse(pair)
        @Expect(diag.GetErrorCount() == 0)
        ExpectSingleCall(pairFile)

        let requiredThenOptional =
            ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([ScalarDesc("Int32"), optional("String")]), ScalarDesc("Unit"), 0, "__locals_")
        @Expect(requiredThenOptional.contains("let __locals_last_0 = if (__argument_1.isSome()) {\n        1\n    } else " + "{\n        0\n    }"))
        @Expect(requiredThenOptional.contains("case 0 => __locals_arg_0"))
        @Expect(requiredThenOptional.contains("case 1 => __locals_arg_1"))
        let requiredFile = Parse(requiredThenOptional)
        @Expect(diag.GetErrorCount() == 0)
        ExpectSingleCall(requiredFile)
    }

    @TestCase
    func PositionalOptionStaysAnExplicitArgument(): Unit {
        let types = ArrayList<ArkTSTypeDesc>([WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Int32"))])
        let code = ArkTSForeignWrapperSource(types, ScalarDesc("Unit"), 0, "__locals_", ArkTSReceiverKind.MODULE,
            types.size)
        @Expect(!code.contains("isSome"))
        @Expect(code.contains("case Option.None => __locals_context.undefined().toJSValue()"))
        @Expect(code.contains("callMethod("))
        let file = Parse(code)
        @Expect(diag.GetErrorCount() == 0)
        ExpectSingleCall(file)
    }

    @TestCase
    func EmittedArrayCopyBranchesUseTheInteropArrayApi(): Unit {
        let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("Int8"))]),
            WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("String")), 0, "__locals_")

        @Expect(code.contains("let __locals_elems_0 = Array<ark_interop.JSValue>(__argument_0.size, { __locals_index_0 =>"))
        @Expect(code.contains("let __locals_elem_0 = __argument_0[__locals_index_0]"))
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
        let file = Parse(code)
        @Expect(diag.GetErrorCount() == 0)
        ExpectSingleCall(file)
    }

    @TestCase
    func EmittedTupleConversionRecursesPerElement(): Unit {
        let code = ArkTSForeignWrapperSource(
            ArrayList<ArkTSTypeDesc>([TupleDesc([ScalarDesc("Int8"), ScalarDesc("String")])]),
            TupleDesc([ScalarDesc("UInt16"), WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Bool"))]), 0,
            "__locals_")

        @Expect(code.contains("__argument_0[0]"))
        @Expect(code.contains("__argument_0[1]"))
        @Expect(code.contains("let __locals_part_0 = __locals_context.number(Float64(__argument_0[0])).toJSValue()"))
        @Expect(code.contains("let __locals_part_1 = __locals_context.string(__argument_0[1]).toJSValue()"))
        @Expect(code.contains("__locals_context.array([__locals_part_0, __locals_part_1]).toJSValue()"))

        @Expect(code.contains("ArkTS type mismatch: null for (UInt16, Option<Bool>)"))
        @Expect(code.contains("if (!__locals_result.isArray())"))
        @Expect(code.contains("ArkTS type mismatch: not an array for (UInt16, Option<Bool>)"))
        @Expect(code.contains("let __locals_length_0 = __locals_result.asArray().size"))
        @Expect(code.contains("if (__locals_length_0 != 2)"))
        @Expect(code.contains("ArkTS type mismatch: not a 2-element array for (UInt16, Option<Bool>)"))
        @Expect(code.contains("let __locals_item_0 = __locals_result.getElement(0)"))
        @Expect(code.contains("let __locals_item_1 = __locals_result.getElement(1)"))
        @Expect(code.contains("not a number for UInt16"))
        @Expect(code.contains("out of UInt16 range"))
        @Expect(code.contains("__locals_item_1.isNull() || __locals_item_1.isUndefined()"))
        @Expect(code.contains("if (!__locals_item_1.isBoolean())"))
        @Expect(code.contains("Option.Some(__locals_item_1.toBoolean())"))
        @Expect(code.contains("let __locals_part_3: Option<Bool> = (if (__locals_item_1.isNull() || " + "__locals_item_1.isUndefined())"))
        @Expect(code.contains("return (__locals_part_2, __locals_part_3)"))
        let file = Parse(code)
        @Expect(diag.GetErrorCount() == 0)
        ExpectSingleCall(file)
    }

    @TestCase
    func EmittedNarrowIntegerChecksCoverRangeAndIntegrality(): Unit {
        let narrow = [("Int8", "-128.0", "127.0"),
            ("Int16", "-32768.0", "32767.0"), ("Int32", "-2147483648.0", "2147483647.0"), ("UInt8", "0.0", "255.0"),
            ("UInt16", "0.0", "65535.0"), ("UInt32", "0.0", "4294967295.0")]
        for ((typeName, lower, upper) in narrow) {
            let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc(typeName), 0, "__locals_")

            @Expect(code.contains("if (!__locals_result.isNumber())"))
            @Expect(code.contains("ArkTS type mismatch: not a number for " + typeName))
            @Expect(code.contains("ArkTS type mismatch: null for " + typeName))
            @Expect(code.contains("not a finite number for " + typeName))
            @Expect(code.contains("< " + lower + " ||"))
            @Expect(code.contains("> " + upper + ")"))
            @Expect(code.contains("not an integer for " + typeName))
            @Expect(code.contains("Float64(Int64("))
            let file = Parse(code)
            @Expect(diag.GetErrorCount() == 0)
            ExpectSingleCall(file)
        }
    }

    @TestCase
    func EmittedFloat16ChecksRangeForFiniteValuesOnly(): Unit {
        let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Float16"), 0, "__locals_")
        @Expect(code.contains("if (!__locals_result.isNumber())"))
        @Expect(code.contains("ArkTS type mismatch: not a number for Float16"))
        @Expect(code.contains("let __locals_num_0 = __locals_result.toNumber()"))
        @Expect(!code.contains("not a finite number for Float16"))
        @Expect(code.contains("if ((__locals_num_0 - __locals_num_0) == 0.0 && " + "(__locals_num_0 < -65504.0 || __locals_num_0 > 65504.0))"))
        @Expect(code.contains("out of Float16 range"))
        @Expect(code.contains("return Float16(__locals_num_0)"))
        @Expect(!code.contains("not an integer for Float16"))
        Parse(code)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func EmittedFloat32ChecksRangeForFiniteValuesWhileFloat64StaysUnchecked(): Unit {
        let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Float32"), 0, "__locals_")

        @Expect(!code.contains("not a finite number for Float32"))
        @Expect(code.contains("if ((__locals_num_0 - __locals_num_0) == 0.0 && " + "(__locals_num_0 < -3.4028234663852886e38 || " + "__locals_num_0 > 3.4028234663852886e38))"))
        @Expect(code.contains("out of Float32 range"))
        @Expect(code.contains("return Float32(__locals_num_0)"))
        @Expect(!code.contains("not an integer for Float32"))
        Parse(code)
        @Expect(diag.GetErrorCount() == 0)

        let wide = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Float64"), 0, "__locals_")
        @Expect(wide.contains("return __locals_result.toNumber()"))
        @Expect(!wide.contains("not a finite number for Float64"))
        @Expect(!wide.contains("out of Float64 range"))
        @Expect(!wide.contains("ArkTS value invalid: "))
        @Expect(!wide.contains("__locals_num_"))
        Parse(wide)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func EmittedRuneCheckExcludesSurrogateCodePoints(): Unit {
        let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Rune"), 0, "__locals_")

        @Expect(code.contains("ArkTS type mismatch: not a number for Rune"))
        @Expect(code.contains("not a Unicode scalar value for Rune"))
        @Expect(code.contains("< 0.0 ||"))
        @Expect(code.contains("> 1114111.0)"))
        @Expect(code.contains(">= 55296.0 &&"))
        @Expect(code.contains("<= 57343.0)"))
        @Expect(code.contains("surrogate code point for Rune"))
        @Expect(code.contains("return Rune(UInt32(__locals_num_0))"))
        Parse(code)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func EmittedBigIntBoundsGuardSignedAndUnsigned(): Unit {
        let signedCode = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Int64"), 0, "__locals_")
        @Expect(signedCode.contains("if (!__locals_result.isBigInt())"))
        @Expect(signedCode.contains("ArkTS type mismatch: not a bigint for Int64"))
        @Expect(signedCode.contains("let __locals_big_0 = __locals_result.asBigInt().toBigInt()"))
        @Expect(signedCode.contains("BigInt(Int64(-9223372036854775808))"))
        @Expect(signedCode.contains("below Int64 range"))
        @Expect(signedCode.contains("BigInt(Int64(9223372036854775807))"))
        @Expect(signedCode.contains("above Int64 range"))
        @Expect(signedCode.contains("return __locals_big_0.toInt64()"))
        let unsignedCode = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("UInt64"), 0, "__locals_")
        @Expect(unsignedCode.contains("ArkTS type mismatch: not a bigint for UInt64"))
        @Expect(unsignedCode.contains("BigInt(Int64(0))"))
        @Expect(unsignedCode.contains("negative BigInt for UInt64"))
        @Expect(unsignedCode.contains("BigInt(UInt64(18446744073709551615u64))"))

        @Expect(!unsignedCode.contains("BigInt(UInt64(18446744073709551615))"))
        @Expect(unsignedCode.contains("above UInt64 range"))
        @Expect(unsignedCode.contains("return __locals_big_0.toUInt64()"))
        let bigIntCode = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("BigInt"), 0, "__locals_")
        @Expect(bigIntCode.contains("ArkTS type mismatch: not a bigint for BigInt"))
        @Expect(bigIntCode.contains("return __locals_result.asBigInt().toBigInt()"))
        @Expect(!bigIntCode.contains("range"))
        Parse(signedCode)
        @Expect(diag.GetErrorCount() == 0)
        Parse(unsignedCode)
        @Expect(diag.GetErrorCount() == 0)
        Parse(bigIntCode)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func EmittedFailuresDistinguishMismatchFromInvalidValue(): Unit {
        let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Int32"), 0, "__locals_")
        @Expect(code.contains("ArkTS type mismatch: null for Int32"))
        @Expect(code.contains("ArkTS value invalid: "))

        @Expect(code.indexOf("ArkTS type mismatch: ").getOrDefault({ => Int64.Max }) < code.indexOf("ArkTS value invalid: ").getOrDefault({ => Int64.Max }))

        @Expect(code.contains("throw ExternConversionException(\"ArkTS type mismatch: null for Int32\")"))
        @Expect(code.contains("throw ExternConversionException(\"ArkTS value invalid: "))
        @Expect(!code.contains("throw Exception("))
    }

    @TestCase
    func EmittedWrongKindGuardsThrowConversionExceptions(): Unit {
        let kinds = [("Int32", "isNumber",
            "not a number for Int32"),
            ("Float16", "isNumber", "not a number for Float16"), ("Float64", "isNumber", "not a number for Float64"),
            ("Rune", "isNumber", "not a number for Rune"), ("String", "isString", "not a string for String"),
            ("Bool", "isBoolean", "not a boolean for Bool"), ("Int64", "isBigInt", "not a bigint for Int64"),
            ("UInt64", "isBigInt", "not a bigint for UInt64"), ("BigInt", "isBigInt", "not a bigint for BigInt")]
        for ((typeName, predicate, message) in kinds) {
            let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc(typeName), 0, "__locals_")
            @Expect(code.contains("if (!__locals_result." + predicate + "())"))
            @Expect(code.contains("throw ExternConversionException(\"ArkTS type mismatch: " + message +
                            "\" + \", got \" + "))

            @Expect(code.indexOf(message).getOrDefault({ => Int64.Max }) < code.indexOf("ArkTS value invalid: ").getOrDefault({ => Int64.Max }))
            Parse(code)
            @Expect(diag.GetErrorCount() == 0)
        }

        let optionCode = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Int32")), 0, "__locals_")
        @Expect(optionCode.contains("if (!__locals_result.isNumber())"))
        @Expect(optionCode.contains("Option.Some(Int32(__locals_num_0))"))
        Parse(optionCode)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func EmittedUndefinedChecksUsePredicatesNeverProbes(): Unit {
        let optionCode = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Bool")),
            0, "__locals_")
        @Expect(optionCode.contains("__locals_result.isNull() || __locals_result.isUndefined()"))
        @Expect(optionCode.contains("Option.Some(__locals_result.toBoolean())"))
        let unitCode = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Unit"), 0, "__locals_")
        @Expect(unitCode.contains("__locals_result.isNull() || __locals_result.isUndefined()"))
        @Expect(unitCode.contains("not null or undefined for Unit"))
        for (code in [optionCode, unitCode]) {
            @Expect(!code.contains("asUndefined"))
            @Expect(code.contains("catch (__locals_error_0: BusinessException)"))
            let file = Parse(code)
            @Expect(diag.GetErrorCount() == 0)
            ExpectSingleCall(file)
        }
    }

    @TestCase
    func SeamPlaceholderNamesNeverReturn(): Unit {
        let seams = ["__cj_arkts_js_array", "__cj_arkts_js_length", "__cj_arkts_js_element",
            "__cj_arkts_ref_to_js", "__cj_arkts_ref_from_js"]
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
            let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([shape]), shape, 1, "__locals_")
            @Expect(!code.isEmpty())
            for (seam in seams) {
                @Expect(!code.contains(seam))
            }

            @Expect(!code.contains(".append("))
        }

        let scalarCode = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([ScalarDesc("UInt64")]), ScalarDesc("Unit"), 2, "__locals_")
        @Expect(!scalarCode.isEmpty())
        for (seam in seams) {
            @Expect(!scalarCode.contains(seam))
        }
    }

    @TestCase
    func EverySignatureResolvesThroughRequireArkModule(): Unit {
        let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([ScalarDesc("String")]), ScalarDesc("Float64"), 0, "__locals_")
        @Expect(code.contains("let __locals_module = __locals_context.requireArkModule(\"" + Placeholder("__module__") +
                        "\")"))
        @Expect(code.contains("let __locals_result = try {"))
        @Expect(code.contains("__locals_module.callMethod("))
        @Expect(code.contains(Placeholder("__module__")))
        let file = Parse(code)
        @Expect(diag.GetErrorCount() == 0)
        ExpectSingleCall(file)
        let namespaced = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Unit"), 1, "__locals_")
        @Expect(namespaced.contains("let __locals_module = __locals_context.requireArkModule(\"" + Placeholder("__module__") +
                        "\")"))
        @Expect(namespaced.contains("let __locals_nsvalue_0 = __locals_module.getProperty(\"" +
                        Placeholder("__namespace_0__") + "\")"))
        let namespacedFile = Parse(namespaced)
        @Expect(diag.GetErrorCount() == 0)
        ExpectSingleCall(namespacedFile)
    }

    @TestCase
    func EmittedNothingResultThrowsContractViolation(): Unit {
        let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Nothing"), 0, "__locals_")
        @Expect(code.contains("ArkTS never function returned"))
        @Expect(!code.contains("\n    return"))
        Parse(code)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func ScalarDescriptionsKeepTheAr02Contract(): Unit {
        let types = ["Int8", "Int16", "Int32", "UInt8", "UInt16", "UInt32", "Float16", "Float32",
            "Float64", "Rune", "Int64", "UInt64", "BigInt", "Bool", "String", "Unit"]
        for (typeName in types) {
            let file = Parse(ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([ScalarDesc(typeName)]), ScalarDesc(typeName), 2, "__locals_"))
            @Expect(diag.GetErrorCount() == 0)
            ExpectSingleCall(file)
        }
        Parse(ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Nothing"), 0, "__locals_"))
        @Expect(diag.GetErrorCount() == 0)

        for (typeName in ["Int64", "UInt64", "BigInt"]) {
            let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([ScalarDesc(typeName)]), ScalarDesc(typeName), 0, "__locals_")
            @Expect(code.contains(".bigint("))
            @Expect(code.contains(".asBigInt().toBigInt()"))
            @Expect(!code.contains(".number("))
            @Expect(!code.contains(".toNumber()"))
            @Expect(!code.contains(".parse("))
        }
        let unsignedCode = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([ScalarDesc("UInt64")]), ScalarDesc("UInt64"), 0, "__locals_")
        @Expect(unsignedCode.contains("BigInt(__argument_0)"))
        @Expect(unsignedCode.contains(".toUInt64()"))
        let signedCode = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Int64"), 0, "__locals_")
        @Expect(signedCode.contains(".toInt64()"))
        let bound = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("String"), 0, "__locals_")
        @Expect(bound.contains(Placeholder("__name__")))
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
            @Expect(ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([bad]), ScalarDesc("Int32"), 0, "__locals_").isEmpty())
            @Expect(ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), bad, 0, "__locals_").isEmpty())
        }

        @Expect(ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([ScalarDesc("Nothing")]), ScalarDesc("Int32"), 0, "__locals_").isEmpty())
        @Expect(ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc("Nothing"))]),
                ScalarDesc("Int32"), 0, "__locals_")
                .isEmpty())

        let mapDecl = StructDecl()
        mapDecl.identifier = SrcIdentifier("Map")
        mapDecl.fullPackageName = "std.collection"
        let map = StructTy("Map", mapDecl, [])
        let classified = ArkTSClassifyType(map)
        @Expect(classified.kind == ArkTSTypeKind.UNSUPPORTED)
        @Expect(ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([classified]), classified, 0, "__locals_").isEmpty())

        @Expect(ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([ScalarDesc("Junk")]), ScalarDesc("Int32"), 0, "__locals_").isEmpty())
        @Expect(ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Junk"), 0, "__locals_").isEmpty())
    }

    @TestCase
    func GeneratedWrappersRemainParseableAcrossKinds(): Unit {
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
            let file = Parse(ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([shape]), shape, 1, "__locals_"))
            @Expect(diag.GetErrorCount() == 0)
            ExpectSingleCall(file)
        }
    }

    @TestCase
    func RestParamKeepsArrayCopy(): Unit {
        let restCopy = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("String"))]),
            ScalarDesc("Unit"), 0, "__locals_", 0)
        @Expect(!restCopy.isEmpty())
        @Expect(restCopy.contains("let __locals_rest_0 = Array<ark_interop.JSValue>(__argument_0.size, {"))
        @Expect(restCopy.contains("callMethod("))
        let restCopyFile = Parse(restCopy)
        @Expect(diag.GetErrorCount() == 0)
        ExpectSingleCall(restCopyFile)
    }

    @TestCase
    func WrapperSourceUsesQualifiedInteropNames(): Unit {
        let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("Int32"))]),
            WrappedDesc(ArkTSTypeKind.ARRAY_COPY, ScalarDesc("Int32")), 0, "__locals_")
        @Expect(!code.isEmpty())
        @Expect(code.contains(": ark_interop.JSContext = cj_arkts_context_v1.__cj_arkts_current()"))
        @Expect(code.contains("Array<ark_interop.JSValue>("))
        @Expect(code.contains("Array<Int32>("))
        @Expect(!code.contains(": JSContext"))
        @Expect(!code.contains("Array<JSValue>"))

        let file = Parse(code)
        @Expect(diag.GetErrorCount() == 0)
        ExpectSingleCall(file)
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
    func ContainerElementsConvertObjectReferences(): Unit {
        let point = ClassDecl()
        InitWrappedPoint(point)
        let reference = ArkTSTypeDesc(kind: ArkTSTypeKind.REFERENCE)
        reference.reference = point
        let maybeReference = ArkTSTypeDesc(ArkTSTypeKind.OPTIONAL, [reference])
        let array = ArkTSTypeDesc(ArkTSTypeKind.ARRAY_COPY, [reference])
        let tuple = ArkTSTypeDesc(ArkTSTypeKind.TUPLE, [maybeReference, ScalarDesc("Float64")])

        let classRefs = HashMap<String, Decl>()
        let toCode = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([tuple]), array, 0, "__locals_", ARKTS_NO_REST,
            ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, classRefs)
        @Expect(!toCode.isEmpty())
        @Expect(toCode.contains("__cj_arkts_ref_value().toJSValue()"))
        @Expect(toCode.contains("let __locals_copy_0 = Array<__locals_type_0>(__locals_length_0"))
        @Expect(!toCode.contains("Array<Point>("))
        @Expect(toCode.contains("if (!__locals_item_"))
        @Expect(toCode.contains("isObject()"))
        @Expect(toCode.contains(".asObject(), ())"))
        @Expect(classRefs.size == 2)
        for (entry in classRefs) {
            @Expect(entry[1] == (point))
        }
        Parse(toCode)
        @Expect(diag.GetErrorCount() == 0)

        classRefs.clear()
        let fromCode = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([array]), tuple, 0, "__locals_", ARKTS_NO_REST,
            ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, classRefs)
        @Expect(!fromCode.isEmpty())
        @Expect(fromCode.contains("Option<__locals_type_"))
        @Expect(fromCode.contains("not a 2-element array"))
        @Expect(fromCode.contains("isUndefined()"))
        @Expect(fromCode.contains("Option<__locals_type_0>"))
        @Expect(fromCode.contains("__locals_class_0("))
        @Expect(classRefs.size == 2)
        for (entry in classRefs) {
            @Expect(entry[1] == (point))
        }
        Parse(fromCode)
        @Expect(diag.GetErrorCount() == 0)

        let nestedArray = ArkTSTypeDesc(ArkTSTypeKind.ARRAY_COPY, [array])
        let optionalArray = ArkTSTypeDesc(ArkTSTypeKind.OPTIONAL, [array])
        classRefs.clear()
        let nestedCode = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([optionalArray]), nestedArray, 0, "__locals_", ARKTS_NO_REST,
            ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, classRefs)
        @Expect(!nestedCode.isEmpty())
        @Expect(nestedCode.contains("Array<ark_interop.JSValue>("))
        @Expect(nestedCode.contains("Array<Array<__locals_type_"))
        @Expect(!nestedCode.contains("Array<Point>("))
        @Expect(nestedCode.contains(".asObject(), ())"))
        @Expect(classRefs.size == 3)
        for (entry in classRefs) {
            @Expect(entry[1] == (point))
        }
        Parse(nestedCode)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func ReferencePositionsRequireTheClassRefsMap(): Unit {
        let point = ClassDecl()
        InitWrappedPoint(point)
        let reference = ArkTSTypeDesc(kind: ArkTSTypeKind.REFERENCE)
        reference.reference = point
        let array = ArkTSTypeDesc(ArkTSTypeKind.ARRAY_COPY, [reference])
        let optional = ArkTSTypeDesc(ArkTSTypeKind.OPTIONAL, [reference])
        let tuple = ArkTSTypeDesc(ArkTSTypeKind.TUPLE, [reference, ScalarDesc("Int32")])
        for (position in [reference, array, optional, tuple]) {
            @Expect(ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([position]), ScalarDesc("Unit"), 0, "__locals_").isEmpty())
            @Expect(ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), position, 0, "__locals_").isEmpty())
        }

        @Expect(!ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([ScalarDesc("Int32")]), ScalarDesc("Unit"), 0, "__locals_").isEmpty())

        let classRefs = HashMap<String, Decl>()
        let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), reference, 0, "__locals_",
            ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, classRefs)
        @Expect(!code.isEmpty())
        @Expect(classRefs.size == 1)
        @Expect(classRefs.iterator().next().getOrThrow()[1] == (point))
    }

    @TestCase
    func RestPositionAcceptsReferenceElements(): Unit {
        let point = ClassDecl()
        InitWrappedPoint(point)
        let reference = ArkTSTypeDesc(kind: ArkTSTypeKind.REFERENCE)
        reference.reference = point
        let array = ArkTSTypeDesc(ArkTSTypeKind.ARRAY_COPY, [reference])
        let classRefs = HashMap<String, Decl>()
        let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([array]), ScalarDesc("Unit"), 0, "__locals_", 0,
            ArkTSReceiverKind.MODULE, ARKTS_DERIVE_OPTIONAL, classRefs)
        @Expect(!code.isEmpty())
        @Expect(code.contains("__cj_arkts_ref_value().toJSValue()"))
        @Expect(code.contains("Array<ark_interop.JSValue>("))
        Parse(code)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func ClassMemberSourceConvertsObjectReferences(): Unit {
        let point = ClassDecl()
        point.identifier = SrcIdentifier("Point")
        point.fullPackageName = "pkg"
        point.EnableAttr(Attribute.ARKTS_CLASS_WRAPPER)
        let reference = ArkTSTypeDesc(kind: ArkTSTypeKind.REFERENCE)
        reference.reference = point
        let classRefs = HashMap<String, Decl>()
        let code = ArkTSClassMethodSource(ArrayList<ArkTSTypeDesc>([reference]), reference, 0, "__locals_", ARKTS_NO_REST,
            ArkTSMemberReceiver.INSTANCE, ArkTSReceiverKind.MODULE, 1, classRefs)
        @Expect(!code.isEmpty())
        @Expect(code.contains("__cj_arkts_ref_value"))
        @Expect(code.contains("toJSValue"))
        @Expect(code.contains("isObject"))
        @Expect(code.contains("asObject()"))
        @Expect(classRefs.size == 1)
        @Expect(classRefs.iterator().next().getOrThrow()[1] == (point))
        Parse(code)
        @Expect(diag.GetErrorCount() == 0)

        let array = ArkTSTypeDesc(ArkTSTypeKind.ARRAY_COPY, [reference])
        let optional = ArkTSTypeDesc(ArkTSTypeKind.OPTIONAL, [reference])
        classRefs.clear()
        let containerCode = ArkTSClassMethodSource(ArrayList<ArkTSTypeDesc>([optional]), array, 0, "__locals_", ARKTS_NO_REST,
            ArkTSMemberReceiver.INSTANCE, ArkTSReceiverKind.MODULE, 1, classRefs)
        @Expect(!containerCode.isEmpty())
        @Expect(containerCode.contains("Array<__locals_type_"))
        @Expect(!containerCode.contains("Array<Point>("))
        @Expect(containerCode.contains("getElement"))
        @Expect(containerCode.contains("isObject"))
        @Expect(classRefs.size == 2)
        for (entry in classRefs) {
            @Expect(entry[1] == (point))
        }
        Parse(containerCode)
        @Expect(diag.GetErrorCount() == 0)
        classRefs.clear()
        let propertyCode = ArkTSClassPropertySource(array, false, ArkTSMemberReceiver.INSTANCE, 0, "__locals_",
            ArkTSReceiverKind.MODULE, classRefs)
        @Expect(!propertyCode.isEmpty())
        @Expect(propertyCode.contains("Array<__locals_type_"))
        @Expect(classRefs.size == 2)
        Parse(propertyCode)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func ClassConstructorSourceUsesTheResolvedClass(): Unit {
        let point = ClassDecl()
        point.identifier = SrcIdentifier("Point")
        point.fullPackageName = "pkg"
        point.EnableAttr(Attribute.ARKTS_CLASS_WRAPPER)
        let classRefs = HashMap<String, Decl>()
        let code = ArkTSClassConstructorSource(ArrayList<ArkTSTypeDesc>([ScalarDesc("Float64")]), 0, "__locals_", ARKTS_NO_REST,
            ArkTSReceiverKind.MODULE, 1, classRefs)
        @Expect(!code.isEmpty())
        @Expect(code.contains("asClass()"))
        @Expect(code.contains(".new("))
        @Expect(code.contains("__cj_arkts_ref = "))
        @Expect(code.contains("asObject()"))
        Parse(code)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func SuperThunkConstructorKeepsSuperFirst(): Unit {
        let point = ClassDecl()
        point.identifier = SrcIdentifier("Point")
        point.fullPackageName = "pkg"
        point.EnableAttr(Attribute.ARKTS_CLASS_WRAPPER)
        let classRefs = HashMap<String, Decl>()
        let code = ArkTSClassConstructorSource(ArrayList<ArkTSTypeDesc>([ScalarDesc("Float64")]), 0, "__locals_", ARKTS_NO_REST,
            ArkTSReceiverKind.MODULE, 1, classRefs, ArkTSConstructorForm.SUPER_THUNK)
        @Expect(!code.isEmpty())
        @Expect(code.contains("super({ =>"))
        @Expect(code.contains("}, ())"))
        @Expect(code.contains("asClass()"))
        @Expect(code.contains(".new("))

        @Expect(code.contains("__locals_object.asObject()"))
        @Expect(!code.contains(ARKTS_SELF))
        Parse(code)
        @Expect(diag.GetErrorCount() == 0)

        let optional = { name: String => WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc(name)) }
        classRefs.clear()
        let types = ArrayList<ArkTSTypeDesc>([ScalarDesc("Int32"), optional("String")])
        let optionalCode = ArkTSClassConstructorSource(types, 0, "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE,
            1, classRefs, ArkTSConstructorForm.SUPER_THUNK)
        @Expect(!optionalCode.isEmpty())
        @Expect(optionalCode.contains("super({ =>"))
        @Expect(optionalCode.contains("Array<ark_interop.JSValue>(__locals_last_0 + 1,"))
        @Expect(optionalCode.contains(".new(__locals_args_0)"))
        Parse(optionalCode)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func ClassOptionalMembersForwardUpToTheLastSome(): Unit {
        let optional = { name: String => WrappedDesc(ArkTSTypeKind.OPTIONAL, ScalarDesc(name)) }
        let classRefs = HashMap<String, Decl>()
        let types = ArrayList<ArkTSTypeDesc>([ScalarDesc("Int32"), optional("Int32"), optional("String")])
        let method = ArkTSClassMethodSource(types, ScalarDesc("Unit"), 0, "__locals_", ARKTS_NO_REST,
            ArkTSMemberReceiver.INSTANCE, ArkTSReceiverKind.MODULE, 1, classRefs)
        @Expect(!method.isEmpty())
        @Expect(method.contains("let __locals_last_0 = if (__argument_2.isSome()) {\n        2\n    } else if " + "(__argument_1.isSome()) {\n        1\n    } else {\n        0\n    }"))
        @Expect(method.contains("Array<ark_interop.JSValue>(__locals_last_0 + 1, { __locals_index_0 =>"))
        @Expect(method.contains("case 0 => __locals_arg_0"))
        @Expect(method.contains("case 1 => __locals_arg_1"))
        @Expect(method.contains("case 2 => __locals_arg_2"))
        @Expect(method.contains("case _ => __locals_context.undefined().toJSValue()"))
        @Expect(method.contains("callMethod(\"" + Placeholder("__member_name__") + "\", __locals_args_0)"))
        Parse(method)
        @Expect(diag.GetErrorCount() == 0)

        classRefs.clear()
        let ctor = ArkTSClassConstructorSource(types, 0, "__locals_", ARKTS_NO_REST, ArkTSReceiverKind.MODULE, 1,
            classRefs)
        @Expect(!ctor.isEmpty())
        @Expect(ctor.contains("let __locals_last_0 = if (__argument_2.isSome()) {"))
        @Expect(ctor.contains("let __locals_args_0 = Array<ark_interop.JSValue>(__locals_last_0 + 1,"))
        @Expect(ctor.contains(".new(__locals_args_0)"))
        Parse(ctor)
        @Expect(diag.GetErrorCount() == 0)

        classRefs.clear()
        let plain = ArkTSClassMethodSource(types, ScalarDesc("Unit"), 0, "__locals_", ARKTS_NO_REST,
            ArkTSMemberReceiver.INSTANCE, ArkTSReceiverKind.MODULE, types.size, classRefs)
        @Expect(!plain.isEmpty())
        @Expect(!plain.contains("isSome"))
        @Expect(plain.contains("callMethod(\"" + Placeholder("__member_name__") +
                        "\", [__locals_arg_0, __locals_arg_1, __locals_arg_2])"))
        Parse(plain)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func ClassStaticMemberCallsWithThisArg(): Unit {
        let classRefs = HashMap<String, Decl>()
        let code = ArkTSClassMethodSource(ArrayList<ArkTSTypeDesc>([ScalarDesc("Float64")]), ScalarDesc("Unit"), 0, "__locals_", ARKTS_NO_REST,
            ArkTSMemberReceiver.STATIC, ArkTSReceiverKind.MODULE, 1, classRefs)
        @Expect(!code.isEmpty())
        @Expect(code.contains("asFunction().call("))
        @Expect(code.contains("thisArg:"))
        @Expect(code.contains("getProperty(\"" + Placeholder("__class_name__") + "\")"))

        @Expect(!code.contains("__cj_arkts_ref_value"))
        Parse(code)
        @Expect(diag.GetErrorCount() == 0)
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
        let classRefs = HashMap<String, Decl>()
        let code = ArkTSClassMethodSource(ArrayList<ArkTSTypeDesc>([reference]), reference, 0, "__locals_", ARKTS_NO_REST,
            ArkTSMemberReceiver.INSTANCE, ArkTSReceiverKind.MODULE, 1, classRefs)
        @Expect(!code.isEmpty())
        @Expect(code.contains("__cj_arkts_ref_value"))
        @Expect(code.contains("toJSValue"))
        @Expect(code.contains("isObject"))
        @Expect(classRefs.size == 1)
        @Expect(classRefs.iterator().next().getOrThrow()[1] == (impl))
        Parse(code)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func InterfaceCallAndIndexSourcesUseTheStoredObject(): Unit {
        let callRefs = HashMap<String, Decl>()
        let call = ArkTSInterfaceCallSource(ArrayList<ArkTSTypeDesc>([ScalarDesc("Float64"), ScalarDesc("Float64")]), ScalarDesc("Float64"), "__locals_", callRefs)
        @Expect(!call.isEmpty())
        @Expect(call.contains("__cj_arkts_ref_value"))
        @Expect(call.contains("asFunction"))
        @Expect(call.contains("thisArg"))

        let getter = ArkTSInterfaceIndexSource(ScalarDesc("String"), ScalarDesc("String"), false, "__locals_", callRefs)
        @Expect(!getter.isEmpty())
        @Expect(getter.contains("getProperty"))
        @Expect(getter.contains("Option.None"))
        @Expect(getter.contains("Option.Some"))

        let setter =
            ArkTSInterfaceIndexSource(ScalarDesc("String"), ScalarDesc("String"), true, "__locals_", callRefs)
        @Expect(!setter.isEmpty())
        @Expect(setter.contains("setProperty"))

        let numeric =
            ArkTSInterfaceIndexSource(ScalarDesc("Float64"), ScalarDesc("Float64"), false, "__locals_", callRefs)
        @Expect(!numeric.isEmpty())
        @Expect(numeric.contains("Int64("))
        @Expect(numeric.contains("toString()"))

        @Expect(ArkTSInterfaceIndexSource(ScalarDesc("Int32"), ScalarDesc("String"), false, "__locals_", callRefs).isEmpty())
    }

    @TestCase
    func FunctionWrapperGuardsNamespaceExportAndCallability(): Unit {
        let code =
            ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([ScalarDesc("String")]), ScalarDesc("Float64"), 1, "__locals_")
        @Expect(!code.isEmpty())

        @Expect(code.contains("let __locals_nsvalue_0 = __locals_module.getProperty(\"" + Placeholder("__namespace_0__") +
                        "\")"))
        @Expect(code.contains("if (__locals_nsvalue_0.isUndefined()) {"))
        @Expect(code.contains("let __locals_namespace_0 = __locals_nsvalue_0.asObject()"))
        @Expect(code.contains("throw ForeignRuntimeException("))

        @Expect(code.contains("\"ArkTS foreign function '\" + \"" + Placeholder("__name__") + "\" + \"'\""))
        @Expect(code.contains("\"module '\" + \"" + Placeholder("__module__") + "\" + \"'\""))
        @Expect(code.contains("\" has no namespace '\""))

        @Expect(code.contains("__locals_namespace_0.getProperty(\"" + Placeholder("__name__") + "\")"))
        @Expect(code.contains("if (__locals_target_0.isUndefined()) {"))
        @Expect(code.contains("\" has no export '\""))

        @Expect(code.contains("\" in namespace '\""))

        @Expect(code.contains("if (!__locals_target_0.isFunction()) {"))
        @Expect(code.contains("\": the export is not a function\""))

        @Expect(code.contains("let __locals_module = __locals_context.requireArkModule(\"" + Placeholder("__module__") +
                        "\").asObject()"))
        @Expect(CountOccurrences(code, "requireArkModule") == 1)
        @Expect(CountOccurrences(code, "try {") == 2)

        @Expect(code.contains("__locals_namespace_0.callMethod(\"" + Placeholder("__name__") + "\", [__locals_arg_0])"))
        @Expect(code.contains("let __locals_result = try {"))
        @Expect(code.contains("} catch (__locals_error_0: BusinessException) {"))
        @Expect(code.contains("if (__locals_error_0.code != 34300002 && __locals_error_0.code != 0) {"))
        @Expect(code.contains("throw __locals_error_0"))
        @Expect(code.contains("\" failed: \" + __locals_error_0.toString()"))
        @Expect(CountOccurrences(code, "catch (") == 2)
        let file = Parse(code)
        @Expect(diag.GetErrorCount() == 0)
        ExpectSingleCall(file)
    }

    @TestCase
    func NothingResultThrowsForeignRuntimeException(): Unit {
        let code = ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Nothing"), 1, "__locals_")
        @Expect(!code.isEmpty())
        @Expect(code.contains("    throw ForeignRuntimeException(\"ArkTS never function returned\")"))

        @Expect(code.contains("} catch (__locals_error_0: BusinessException) {"))
        @Expect(code.contains("    }\n    throw ForeignRuntimeException(\"ArkTS never function returned\")"))

        @Expect(!code.contains("ExternConversionException"))
        Parse(code)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func ClassWrapperGuardsTheClassValueAndConstructor(): Unit {
        let classRefs = HashMap<String, Decl>()
        let code = ArkTSClassConstructorSource(ArrayList<ArkTSTypeDesc>([ScalarDesc("Float64")]), 1, "__locals_", ARKTS_NO_REST,
            ArkTSReceiverKind.MODULE, 1, classRefs)
        @Expect(!code.isEmpty())

        @Expect(code.contains("let __locals_nsvalue_0 = __locals_module.getProperty(\"" + Placeholder("__namespace_0__") +
                        "\")"))
        @Expect(code.contains("if (__locals_nsvalue_0.isUndefined()) {"))
        @Expect(code.contains("\"ArkTS foreign class '\" + \"" + Placeholder("__class_name__") + "\" + \"'\""))
        @Expect(code.contains("\" has no namespace '\""))
        @Expect(code.contains("let __locals_classvalue = __locals_namespace_0.getProperty(\"" +
                        Placeholder("__class_name__") + "\")"))
        @Expect(code.contains("if (__locals_classvalue.isUndefined()) {"))
        @Expect(code.contains("\" has no export '\""))

        @Expect(code.contains("if (!__locals_classvalue.isFunction()) {"))
        @Expect(code.contains("\": the export is not a constructor\""))

        let callable = code.indexOf("if (!__locals_classvalue.isFunction()) {").getOrDefault({ => Int64.Max })
        let asClass = code.indexOf("let __locals_class = __locals_classvalue.asClass()").getOrDefault({ => Int64.Max })
        @Expect(callable != -1)
        @Expect(asClass != -1)
        @Expect(callable < asClass)

        @Expect(code.contains("let __locals_object = try {"))
        @Expect(code.contains("__locals_class.new(__locals_arg_0)"))
        @Expect(code.contains("} catch (__locals_error_0: BusinessException) {"))
        @Expect(code.contains("if (__locals_error_0.code != 34300002 && __locals_error_0.code != 0) {"))
        @Expect(code.contains("throw __locals_error_0"))
        @Expect(code.contains("\" failed: \" + __locals_error_0.toString()"))
        @Expect(CountOccurrences(code, "catch (") == 1)
        @Expect(code.contains("__cj_arkts_self.__cj_arkts_ref = __locals_object.asObject()"))
        Parse(code)
        @Expect(diag.GetErrorCount() == 0)

        classRefs.clear()
        let thunk = ArkTSClassConstructorSource(ArrayList<ArkTSTypeDesc>([ScalarDesc("Float64")]), 1, "__locals_", ARKTS_NO_REST,
            ArkTSReceiverKind.MODULE, 1, classRefs, ArkTSConstructorForm.SUPER_THUNK)
        @Expect(!thunk.isEmpty())
        @Expect(thunk.contains("if (!__locals_classvalue.isFunction()) {"))
        @Expect(thunk.contains("\": the export is not a constructor\""))
        @Expect(thunk.contains("let __locals_object = try {"))
        @Expect(thunk.contains("} catch (__locals_error_0: BusinessException) {"))
        @Expect(thunk.contains("if (__locals_error_0.code != 34300002 && __locals_error_0.code != 0) {"))
        @Expect(CountOccurrences(thunk, "catch (") == 1)
        @Expect(!thunk.contains(ARKTS_SELF))
        Parse(thunk)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func ClassMembersGuardExistenceAndCallability(): Unit {
        let classRefs = HashMap<String, Decl>()
        let instance = ArkTSClassMethodSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Unit"), 0, "__locals_", ARKTS_NO_REST,
            ArkTSMemberReceiver.INSTANCE, ArkTSReceiverKind.MODULE, 0, classRefs)
        @Expect(!instance.isEmpty())
        @Expect(instance.contains("let __locals_target_0 = __cj_arkts_self.__cj_arkts_ref_value().getProperty(\"" +
                                Placeholder("__member_name__") + "\")"))
        @Expect(instance.contains("if (__locals_target_0.isUndefined()) {"))
        @Expect(instance.contains("\"ArkTS foreign class '\" + \"" + Placeholder("__class_name__") +
                                "\" + \"' member '\" + \"" + Placeholder("__member_name__") + "\" + " +
                                "\"' in module '\" + \"" + Placeholder("__module__") + "\" + \"'\""))
        @Expect(instance.contains("\" does not exist\""))
        @Expect(instance.contains("if (!__locals_target_0.isFunction()) {"))
        @Expect(instance.contains("\" is not a function\""))
        @Expect(instance.contains("let __locals_result = try {"))
        @Expect(instance.contains("__cj_arkts_self.__cj_arkts_ref_value().callMethod(\"" + Placeholder("__member_name__") +
                                "\", Array<ark_interop.JSValue>())"))
        @Expect(instance.contains("} catch (__locals_error_0: BusinessException) {"))
        @Expect(instance.contains("if (__locals_error_0.code != 34300002 && __locals_error_0.code != 0) {"))
        @Expect(CountOccurrences(instance, "catch (") == 1)
        Parse(instance)
        @Expect(diag.GetErrorCount() == 0)

        classRefs.clear()
        let staticMember = ArkTSClassMethodSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Unit"), 1, "__locals_", ARKTS_NO_REST,
            ArkTSMemberReceiver.STATIC, ArkTSReceiverKind.MODULE, 0, classRefs)
        @Expect(!staticMember.isEmpty())

        @Expect(staticMember.contains("let __locals_classvalue = __locals_namespace_0.getProperty(\"" +
                        Placeholder("__class_name__") + "\")"))
        @Expect(staticMember.contains("if (__locals_classvalue.isUndefined()) {"))
        @Expect(staticMember.contains("\" has no export '\""))
        @Expect(staticMember.contains("let __locals_target_0 = __locals_classvalue.getProperty(\"" +
                        Placeholder("__member_name__") + "\")"))
        @Expect(staticMember.contains("if (__locals_target_0.isUndefined()) {"))
        @Expect(staticMember.contains("\" does not exist\""))
        @Expect(staticMember.contains("if (!__locals_target_0.isFunction()) {"))
        @Expect(staticMember.contains("\" is not a function\""))
        @Expect(staticMember.contains("__locals_target_0.asFunction().call(Array<ark_interop.JSValue>(), thisArg: " + "__locals_classvalue)"))
        @Expect(CountOccurrences(staticMember, "catch (") == 1)
        Parse(staticMember)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func ClassPropertyAccessIsTranslatedWithoutExistenceRejection(): Unit {
        let classRefs = HashMap<String, Decl>()
        let getter = ArkTSClassPropertySource(ScalarDesc("Int32"), false, ArkTSMemberReceiver.INSTANCE, 0, "__locals_",
            ArkTSReceiverKind.MODULE, classRefs)
        @Expect(!getter.isEmpty())
        @Expect(getter.contains("let __locals_result = try {"))
        @Expect(getter.contains("__cj_arkts_self.__cj_arkts_ref_value().getProperty(\"" + Placeholder("__member_name__") +
                        "\")"))
        @Expect(getter.contains("} catch (__locals_error_0: BusinessException) {"))
        @Expect(getter.contains("if (__locals_error_0.code != 34300002 && __locals_error_0.code != 0) {"))
        @Expect(getter.contains("throw __locals_error_0"))
        @Expect(getter.contains("\" failed: \" + __locals_error_0.toString()"))
        @Expect(CountOccurrences(getter, "catch (") == 1)
        @Expect(!getter.contains("if (__locals_result.isUndefined()) {\n"))
        Parse(getter)
        @Expect(diag.GetErrorCount() == 0)

        classRefs.clear()
        let setter = ArkTSClassPropertySource(ScalarDesc("Int32"), true, ArkTSMemberReceiver.INSTANCE, 0, "__locals_",
            ArkTSReceiverKind.MODULE, classRefs)
        @Expect(!setter.isEmpty())
        @Expect(setter.contains("__cj_arkts_self.__cj_arkts_ref_value().setProperty(\"" + Placeholder("__member_name__") +
                              "\", __locals_context.number(Float64(__argument_0)).toJSValue())"))
        @Expect(setter.contains("} catch (__locals_error_0: BusinessException) {"))
        @Expect(setter.contains("if (__locals_error_0.code != 34300002 && __locals_error_0.code != 0) {"))
        @Expect(setter.contains("throw __locals_error_0"))
        @Expect(CountOccurrences(setter, "catch (") == 1)
        @Expect(!setter.contains("if (__locals_result.isUndefined()) {\n"))
        Parse(setter)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func InterfaceWrapperGuardsTheCallSignatureAndTranslatesAccess(): Unit {
        let classRefs = HashMap<String, Decl>()
        let call = ArkTSInterfaceCallSource(ArrayList<ArkTSTypeDesc>([ScalarDesc("Float64"), ScalarDesc("Float64")]), ScalarDesc("Float64"), "__locals_", classRefs)
        @Expect(!call.isEmpty())
        @Expect(call.contains("let __locals_self_0 = __cj_arkts_self.__cj_arkts_ref_value()"))
        @Expect(call.contains("let __locals_selfvalue_0 = __locals_self_0.toJSValue()"))
        @Expect(call.contains("if (!__locals_selfvalue_0.isFunction()) {"))
        @Expect(call.contains("\"ArkTS foreign interface '\" + \"" + Placeholder("__class_name__") +
                            "\" + \"' member '\" + \"" + Placeholder("__member_name__") + "\" + " +
                            "\"' in module '\" + \"" + Placeholder("__module__") + "\" + \"'\""))
        @Expect(call.contains("\" is not callable\""))
        @Expect(call.contains("let __locals_function_0 = __locals_selfvalue_0.asFunction()"))
        @Expect(call.contains("__locals_function_0.call([__locals_arg_0, __locals_arg_1], thisArg: __locals_selfvalue_0)"))
        @Expect(call.contains("let __locals_result_0 = try {"))
        @Expect(call.contains("} catch (__locals_error_0: BusinessException) {"))
        @Expect(call.contains("if (__locals_error_0.code != 34300002 && __locals_error_0.code != 0) {"))
        @Expect(call.contains("throw __locals_error_0"))
        @Expect(call.contains("\" failed: \" + __locals_error_0.toString()"))
        @Expect(CountOccurrences(call, "catch (") == 1)
        Parse(call)
        @Expect(diag.GetErrorCount() == 0)

        classRefs.clear()
        let indexGetter =
            ArkTSInterfaceIndexSource(ScalarDesc("String"), ScalarDesc("String"), false, "__locals_", classRefs)
        @Expect(!indexGetter.isEmpty())
        @Expect(indexGetter.contains("let __locals_self_0 = __cj_arkts_self.__cj_arkts_ref_value()"))
        @Expect(indexGetter.contains("let __locals_result_0 = try {"))
        @Expect(indexGetter.contains("__locals_self_0.getProperty(__argument_0)"))
        @Expect(indexGetter.contains("} catch (__locals_error_0: BusinessException) {"))
        @Expect(indexGetter.contains("if (__locals_error_0.code != 34300002 && __locals_error_0.code != 0) {"))
        @Expect(indexGetter.contains("\" failed: \" + __locals_error_0.toString()"))
        @Expect(indexGetter.contains("Option.None"))
        @Expect(indexGetter.contains("Option.Some"))
        @Expect(CountOccurrences(indexGetter, "catch (") == 1)
        Parse(indexGetter)
        @Expect(diag.GetErrorCount() == 0)

        classRefs.clear()
        let indexSetter =
            ArkTSInterfaceIndexSource(ScalarDesc("String"), ScalarDesc("String"), true, "__locals_", classRefs)
        @Expect(!indexSetter.isEmpty())
        @Expect(indexSetter.contains("let __locals_self_0 = __cj_arkts_self.__cj_arkts_ref_value()"))
        @Expect(indexSetter.contains("__locals_self_0.setProperty(__argument_0, " + "__locals_context.string(__argument_1).toJSValue())"))
        @Expect(indexSetter.contains("} catch (__locals_error_0: BusinessException) {"))
        @Expect(indexSetter.contains("if (__locals_error_0.code != 34300002 && __locals_error_0.code != 0) {"))
        @Expect(indexSetter.contains("throw __locals_error_0"))
        @Expect(CountOccurrences(indexSetter, "catch (") == 1)
        Parse(indexSetter)
        @Expect(diag.GetErrorCount() == 0)
    }

    @TestCase
    func OnlyRuntimeFailureCodesAreTranslatedAtEachCallSite(): Unit {
        let classRefs = HashMap<String, Decl>()
        let sites = ArrayList<(String, String)>()
        sites.add(("function", ArkTSForeignWrapperSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Unit"), 0, "__locals_")))
        sites.add(("class member", ArkTSClassMethodSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Unit"), 0, "__locals_", ARKTS_NO_REST,
                                          ArkTSMemberReceiver.INSTANCE, ArkTSReceiverKind.MODULE, 0, classRefs)))
        sites.add(("constructor", ArkTSClassConstructorSource(ArrayList<ArkTSTypeDesc>([]), 0, "__locals_", ARKTS_NO_REST,
                                           ArkTSReceiverKind.MODULE, 0, classRefs)))
        sites.add(("property get", ArkTSClassPropertySource(ScalarDesc("Int32"), false,
                                             ArkTSMemberReceiver.INSTANCE, 0, "__locals_", ArkTSReceiverKind.MODULE,
                                             classRefs)))
        sites.add(("property set", ArkTSClassPropertySource(ScalarDesc("Int32"), true,
                                             ArkTSMemberReceiver.INSTANCE, 0, "__locals_", ArkTSReceiverKind.MODULE,
                                             classRefs)))
        sites.add(("interface call", ArkTSInterfaceCallSource(ArrayList<ArkTSTypeDesc>([]), ScalarDesc("Unit"), "__locals_", classRefs)))
        sites.add(("interface index get", ArkTSInterfaceIndexSource(ScalarDesc("String"), ScalarDesc("String"),
                                                     false, "__locals_", classRefs)))
        sites.add(("interface index set", ArkTSInterfaceIndexSource(ScalarDesc("String"), ScalarDesc("String"),
                                                     true, "__locals_", classRefs)))
        for (site in sites) {
            @Expect(!site[1].isEmpty())

            let translated = if (site[0] == "function") { 2 } else { 1 }
            @Expect(CountOccurrences(site[1], "catch (") == translated)
            @Expect(CountOccurrences(site[1], "34300002") == translated)
            @Expect(site[1].contains("if (__locals_error_0.code != 34300002 && __locals_error_0.code != 0) {"))
            @Expect(site[1].contains("throw __locals_error_0"))
            for (otherCode in ["34300003", "34300004", "34300005", "34300006", "34300007", "34300008"]) {
                @Expect(!site[1].contains(otherCode))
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
        @Expect(factory.CreateForeignBody(entry, "func wrap() { return 3 }").isSome())
        @Expect(factory.CreateForeignBody(entry, "let count = 3").isNone())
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
