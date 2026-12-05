package cjcj::parse

import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::basic.GetDiagnoseCategory
import cjcj::option.EnvironmentType
import std.unittest.*
import std.unittest.testmacro.*

private func arktsFile(source: String, env!: EnvironmentType = EnvironmentType.OHOS,
    experimental!: Bool = true, capable!: Bool = true, scan!: Bool = false): (File, DiagnosticEngine) {
    let diag = DiagnosticEngine()
    let opts = GlobalOptions()
    opts.experimentalMode = experimental
    opts.enableArktsInterop = capable
    opts.target.env = env
    opts.scanDepPkg = scan
    let parser = Parser(source, diag, SourceManager()).EnableCustomAnno()
    parser.SetCompileOptions(opts)
    return (parser.ParseTopLevel(), diag)
}

private func countArkTSDiagnostic(diag: DiagnosticEngine, kind: DiagKindRefactor): Int64 {
    var count: Int64 = 0
    for (d in diag.GetCategoryDiagnostic(GetDiagnoseCategory(kind))) {
        if (d.rKind == kind) { count++ }
    }
    return count
}

private func checkOneError(source: String, kind: DiagKindRefactor): Unit {
    let (_, diag) = arktsFile(source)
    @Expect(countArkTSDiagnostic(diag, kind), 1)
    @Expect(diag.GetErrorCount(), 1u64)
}

private let arktsNames = ["ArkTS", "RestParam", "WriteOnly", "RawValue", "HasThis"]

@Test
class ArkTSAnnotationTest {
    @TestCase
    func nonOhosKeepsUserAnnotationNames(): Unit {
        for (name in arktsNames) {
            let (file, diag) = arktsFile("@${name} public func f(): Unit {}", env: EnvironmentType.GNU)
            @Expect(diag.GetErrorCount(), 0u64)
            let anno = file.decls[0].annotations[0]
            @Expect("${name}=${AnnotationKindToString(anno.kind)}", "${name}=Custom")
            @Expect(anno.identifier.Val(), name)
            @Expect(IsBuiltinAnnotation("std", name), false)
        }
    }

    @TestCase
    func ohosExperimentalRecognizesAllFiveKinds(): Unit {
        let kinds = [AstAnnotationKind.ARKTS, AstAnnotationKind.ARKTS_REST_PARAM, AstAnnotationKind.ARKTS_WRITE_ONLY,
            AstAnnotationKind.ARKTS_RAW_VALUE, AstAnnotationKind.ARKTS_HAS_THIS]
        // Parse individual annotations so placement rules are tested independently.
        for (i in 0..arktsNames.size) {
            let name = arktsNames[i]
            let suffix = if (name == "RawValue") { "[1]" } else if (name == "HasThis") { "[T]" } else { "" }
            let opts = GlobalOptions()
            opts.experimentalMode = true
            opts.target.env = EnvironmentType.OHOS
            let diag = DiagnosticEngine()
            let p = ParserImpl("@" + name + suffix, diag, SourceManager(), Position(0, 1, 1), false, false)
            p.SetCompileOptions(opts)
            p.EnableCustomAnno()
            let anno = p.ParseAnnotation()
            @Expect(anno.kind == kinds[i], true)
            @Expect(AnnotationKindToString(anno.kind), name)
            @Expect(diag.GetErrorCount(), 0u64)
            @Expect(IsBuiltinAnnotation("m", name, IsArkTSInteropAnnotationEnabled(opts)), true)
        }
    }

    @TestCase
    func capabilityAndExperimentalSwitchControlMacroNames(): Unit {
        let src = "macro package mpg\npublic macro RawValue(input: Tokens): Tokens { input }"
        for (enabled in [true, false]) {
            let (_, diag) = arktsFile(src, experimental: enabled)
            @Expect(countArkTSDiagnostic(diag, DiagKindRefactor.parse_macro_define_conflicted_with_builtin),
                if (enabled) { 1 } else { 0 })
        }
        let (host, diag) = arktsFile(src, env: EnvironmentType.GNU)
        @Expect(diag.GetErrorCount(), 0u64)
        @Expect(host.decls[0].identifier.Val(), "RawValue")
        let (file, disabled) = arktsFile("@ArkTS func f(): Unit {}", capable: false)
        @Expect(disabled.GetErrorCount(), 0u64)
        @Expect(file.decls[0].HasAnno(AstAnnotationKind.CUSTOM), true)
        @Expect(IsBuiltinAnnotation("m", "UnknownAnnotation", true), false)
    }

    @TestCase
    func foreignEnumIsUnconditional(): Unit {
        for (env in [EnvironmentType.OHOS, EnvironmentType.GNU]) {
            for (experimental in [true, false]) {
                for (access in ["", "public", "private", "internal", "protected"]) {
                    for (source in ["${access} foreign enum E { A(Int16) }", "foreign ${access} enum E { A }",
                        "foreign { ${access} enum E { A } }"]) {
                        let (file, diag) = arktsFile(source, env: env, experimental: experimental)
                        @Expect(diag.GetErrorCount(), 0u64)
                        @Assert(file.decls.size, 1)
                        let decl = file.decls[0]
                        @Expect(decl.astKind == ASTKind.ENUM_DECL, true)
                        @Expect(decl.TestAttr(Attribute.FOREIGN), true)
                        @Expect(decl.HasAnno(AstAnnotationKind.ARKTS), false)
                    }
                }
            }
        }
        for (source in ["public private foreign enum A { AA }", "foreign private public enum A { AA }"]) {
            checkOneError(source, DiagKindRefactor.parse_conflict_modifier)
        }
    }

    @TestCase
    func enumAndVariableKeepDeclarationMarker(): Unit {
        for (source in ["@ArkTS public foreign enum A { @RawValue[1] AA }",
            "@ArkTS foreign public enum A { AA }", "@ArkTS foreign { public enum A { AA } }",
            "@ArkTS enum A { AA }", "@ArkTS var n: Int64 = 0", "@ArkTS foreign var n: Int64 = 0"]) {
            let (file, diag) = arktsFile(source)
            @Expect(diag.GetErrorCount(), 0u64)
            @Expect(file.decls[0].TestAttr(Attribute.ARKTS), true)
        }
    }

    @TestCase
    func foreignBlockOptionsAreIndependentOrderedLayers(): Unit {
        let (file, diag) = arktsFile(#"
@ArkTS[module: "actual", namespace: "outer.inner", foreignName: "block", globalVar: false]
foreign {
    @ArkTS[module: "override", foreignName: "member"]
    public func renamed(): Unit
    public func inherited(): Unit
}"#)
        @Expect(diag.GetErrorCount(), 0u64)
        @Assert(file.decls.size, 2)
        let first = file.decls[0]
        let second = file.decls[1]
        for (decl in file.decls) {
            @Expect(decl.TestAttr(Attribute.FOREIGN), true)
            @Expect(decl.TestAttr(Attribute.PUBLIC), true)
            @Expect(decl.TestAttr(Attribute.ARKTS), true)
            let args = decl.annotations[0].args
            @Assert(args.size, 4)
            @Expect(args[2].name.Val(), "foreignName")
            @Expect((args[2].expr.getOrThrow() as LitConstExpr).getOrThrow().stringValue, "block")
        }
        @Assert(first.annotations.size, 2)
        @Assert(second.annotations.size, 1)
        @Expect((first.annotations[1].args[1].expr.getOrThrow() as LitConstExpr).getOrThrow().stringValue, "member")
        @Expect(refEq(first.annotations[0], second.annotations[0]), false)
        @Expect(refEq(first.annotations[0].args[0], second.annotations[0].args[0]), false)
        first.annotations[0].args.clear()
        @Expect(second.annotations[0].args.size, 4)
    }

    @TestCase
    func invalidBlockDefaultsDiagnosedOnceBeforeCloning(): Unit {
        for ((options, kind) in [
            (#"module: "first", module: "first""#, DiagKindRefactor.sema_arkts_option_duplicated),
            (#"bogus: "x""#, DiagKindRefactor.sema_arkts_option_invalid),
            ("module: reference", DiagKindRefactor.sema_arkts_option_invalid),
            (#"namespace: "  ""#, DiagKindRefactor.sema_arkts_option_empty),
            (#"globalVar: "true""#, DiagKindRefactor.sema_arkts_global_var_value_invalid),
            (#"namespace: ".a""#, DiagKindRefactor.sema_arkts_namespace_invalid),
            (#"namespace: "a.""#, DiagKindRefactor.sema_arkts_namespace_invalid),
            (#"namespace: "a..b""#, DiagKindRefactor.sema_arkts_namespace_invalid)]) {
            let (file, diag) = arktsFile("@ArkTS[${options}] foreign { func a(): Unit\nfunc b(): Unit }")
            @Expect(countArkTSDiagnostic(diag, kind), 1)
            @Expect(diag.GetErrorCount(), 1u64)
            for (decl in file.decls) {
                @Expect(decl.annotations[0].args.size, if (kind == DiagKindRefactor.sema_arkts_option_duplicated) { 1 } else { 0 })
            }
        }
        for ((anno, kind) in [("WriteOnly", DiagKindRefactor.sema_arkts_write_only_placement_invalid),
            ("RestParam", DiagKindRefactor.parse_arkts_rest_param_on_block),
            ("RawValue[1]", DiagKindRefactor.parse_arkts_raw_value_on_block),
            ("HasThis[T]", DiagKindRefactor.parse_arkts_has_this_on_block)]) {
            let (file, diag) = arktsFile("@${anno} foreign { func a(): Unit\nfunc b(): Unit }")
            @Expect(countArkTSDiagnostic(diag, kind), 1)
            for (decl in file.decls) { @Expect(decl.annotations.size, 0) }
        }
    }

    @TestCase
    func inheritedAnnotationsRetainCommonConflictChecks(): Unit {
        for (source in ["@ArkTS foreign { @ArkTS @ArkTS func f(): Unit }",
            "@C foreign { @C func f(): Unit }",
            "@ArkTS foreign func f(@RestParam @RestParam v: Array<Int32>): Unit"]) {
            checkOneError(source, DiagKindRefactor.parse_duplicated_annotation)
        }
        for (source in ["@ArkTS @C foreign func f(): Unit", "@C @ArkTS foreign func f(): Unit",
            "@ArkTS foreign { @C func f(): Unit }", "@C foreign { @ArkTS func f(): Unit }"]) {
            checkOneError(source, DiagKindRefactor.parse_conflict_annotation)
        }
    }

    @TestCase
    func validatesRawValueAndHasThisArguments(): Unit {
        for (arg in ["1", "1.5", "true", #""string""#]) {
            let (_, diag) = arktsFile("@ArkTS enum E { @RawValue[${arg}] A }")
            @Expect(diag.GetErrorCount(), 0u64)
        }
        for (arg in ["other", "n: 1", "f()"]) {
            checkOneError("@ArkTS enum E { @RawValue[${arg}] A }", DiagKindRefactor.parse_raw_value_not_literal)
        }
        for (name in ["TypeName", "pkg.sub.TypeName"]) {
            let (_, diag) = arktsFile("@HasThis[${name}] @ArkTS foreign func f(): Unit")
            @Expect(diag.GetErrorCount(), 0u64)
        }
        for (arg in ["1", "f()", "name: T"]) {
            checkOneError("@HasThis[${arg}] @ArkTS foreign func f(): Unit", DiagKindRefactor.parse_has_this_invalid_argument)
        }
        for (arg in ["", "1, 2"]) {
            checkOneError("@RawValue[${arg}] enum E { A }", DiagKindRefactor.parse_annotation_one_argument)
            checkOneError("@HasThis[${arg}] func f(): Unit {}", DiagKindRefactor.parse_annotation_one_argument)
        }
    }

    @TestCase
    func parameterAndDeclarationMetadataAffectHashes(): Unit {
        let (file, diag) = arktsFile("@ArkTS foreign func sum(@RestParam nums: Array<Float64>): Float64")
        @Expect(diag.GetErrorCount(), 0u64)
        let decl = (file.decls[0] as FuncDecl).getOrThrow()
        let param = decl.funcBody.getOrThrow().paramLists[0].params[0]
        @Expect(param.HasAnno(AstAnnotationKind.ARKTS_REST_PARAM), true)
        let withRest = ASTHasher.BodyHash(decl)
        let sig = ASTHasher.SigHash(decl)
        let useHash = ASTHasher.SrcUseHash(decl)
        param.annotations.clear()
        let withArkTS = ASTHasher.BodyHash(decl)
        @Expect(withRest != withArkTS, true)
        let without = ASTHasher.BodyHash(decl, hashAnnos: false)
        decl.annotations.clear()
        @Expect(ASTHasher.BodyHash(decl), without)
        @Expect(withArkTS != without, true)
        @Expect(ASTHasher.SigHash(decl), sig)
        @Expect(ASTHasher.SrcUseHash(decl), useHash)
        for (name in ["ArkTS", "RestParam", "WriteOnly", "RawValue[1]", "HasThis[T]"]) {
            let (aliasFile, _) = arktsFile("@${name} type Alias = Int64")
            let alias = aliasFile.decls[0]
            let annotated = ASTHasher.SigHash(alias)
            alias.annotations.clear()
            @Expect(ASTHasher.SigHash(alias) != annotated, true)
        }
    }

    @TestCase
    func RestParamOnANonFinalParameterIsRejected(): Unit {
        checkOneError(#"@ArkTS[module: "actual"]
foreign func sum(@RestParam first: Array<Float64>, second: Float64): Float64"#, DiagKindRefactor.parse_unexpected_anno_on)
    }

    @TestCase
    func RestParamOnANamedParameterIsRejected(): Unit {
        checkOneError(#"@ArkTS[module: "actual"]
foreign func sum(other: Float64, @RestParam rest!: Array<Float64>): Float64"#, DiagKindRefactor.parse_rest_param_function_has_named_params)
    }

    @TestCase
    func RestParamOnAnOrdinaryFunctionIsRejected(): Unit {
        checkOneError(#"func sum(@RestParam nums: Array<Float64>): Float64 {
    0.0
}"#, DiagKindRefactor.parse_unexpected_anno_on)
    }

    @TestCase
    func RestParamOnTheDeclarationItselfIsRejected(): Unit {
        checkOneError(#"@RestParam
@ArkTS[module: "actual"]
foreign func sum(nums: Array<Float64>): Float64"#, DiagKindRefactor.parse_unexpected_anno_on)
    }

    @TestCase
    func RestParamOnAnOrdinaryCForeignFunctionIsRejected(): Unit {
        checkOneError(#"foreign func sum(base: Float64, @RestParam nums: Array<Float64>): Float64"#, DiagKindRefactor.parse_unexpected_anno_on)
    }

    @TestCase
    func RestParamOnACForeignBlockMemberIsRejected(): Unit {
        checkOneError(#"@C
foreign {
    func sum(base: Float64, @RestParam nums: Array<Float64>): Float64
}"#, DiagKindRefactor.parse_unexpected_anno_on)
    }

    @TestCase
    func RestParamOnANonForeignFunctionIsRejected(): Unit {
        checkOneError(#"@ArkTS
public func sum(@RestParam nums: Array<Float64>): Float64 {
    0.0
}"#, DiagKindRefactor.parse_arkts_rest_param_non_foreign_not_supported)
    }

    @TestCase
    func RestParamWithArgumentsIsRejected(): Unit {
        checkOneError(#"@ArkTS[module: "actual"]
foreign func sum(base: Float64, @RestParam[1] nums: Array<Float64>): Float64"#, DiagKindRefactor.parse_annotation_no_arguments)
    }

    @TestCase
    func RestParamFollowedByNamedParametersIsRejected(): Unit {
        checkOneError(#"@ArkTS
foreign {
    func f(@RestParam rest: Array<Int32>, tail!: Option<Int32> = None): Unit
}"#, DiagKindRefactor.parse_rest_param_function_has_named_params)
    }

    @TestCase
    func NonArkTSRestWithNamedParametersKeepsTheTargetDiagnostic(): Unit {
        checkOneError(#"func sum(base: Float64, @RestParam nums: Array<Float64>, tail!: Int32): Float64 {
    0.0
}"#, DiagKindRefactor.parse_unexpected_anno_on)
    }

    @TestCase
    func RestParamOnAnOrdinaryCForeignClassMemberIsRejected(): Unit {
        checkOneError(#"@C
foreign class CQueue {
    public func push(base: Float64, @RestParam nums: Array<Float64>): Float64
}"#, DiagKindRefactor.parse_unexpected_anno_on)
    }

    @TestCase
    func RestParamOnANonForeignArkTSClassMemberIsRejected(): Unit {
        checkOneError(#"@ArkTS
class FutureClass {
    func method(@RestParam nums: Array<Float64>): Float64 {
        0.0
    }
}"#, DiagKindRefactor.parse_arkts_rest_param_non_foreign_not_supported)
    }

    @TestCase
    func BodylessInitOfForeignClassWithoutArkTSStillDiagnosed(): Unit {
        checkOneError(#"foreign class PlainQueue {
    public init(capacity: Float64)
}"#, DiagKindRefactor.parse_missing_body)
    }

    @TestCase
    func RestParamOnANonFinalInitParameterIsRejected(): Unit {
        checkOneError(#"@ArkTS
foreign class Bag {
    public init(@RestParam items: Array<Int32>, extra: Int32)
}"#, DiagKindRefactor.parse_unexpected_anno_on)
    }

    @TestCase
    func RestParamOnAnInitWithNamedParametersReportsTheDedicatedDiagnostic(): Unit {
        checkOneError(#"@ArkTS
foreign class Bag {
    public init(@RestParam items: Array<Int32>, extra!: Option<Int32> = None)
}"#, DiagKindRefactor.parse_rest_param_function_has_named_params)
    }

    @TestCase
    func RestParamOnAPropSetterOfAnOrdinaryClassIsRejected(): Unit {
        checkOneError(#"class Box {
    public mut prop items: Array<Int32> {
        get() {}
        set(@RestParam values) {}
    }
}"#, DiagKindRefactor.parse_unexpected_anno_on)
    }

    @TestCase
    func RestParamOnAnInitOfAnOrdinaryForeignClassIsRejected(): Unit {
        let (_, diag) = arktsFile(#"foreign class PlainBag {
    public init(@RestParam items: Array<Int32>)
}"#)
        @Expect(countArkTSDiagnostic(diag, DiagKindRefactor.parse_unexpected_anno_on), 1)
        @Expect(countArkTSDiagnostic(diag, DiagKindRefactor.parse_missing_body), 1)
        @Expect(diag.GetErrorCount(), 2u64)
    }

    @TestCase
    func RestParamOnAPrimaryConstructorOfANonForeignArkTSClassIsRejected(): Unit {
        checkOneError(#"@ArkTS
class Pouch {
    Pouch(@RestParam items: Array<Int32>) {
    }
}"#, DiagKindRefactor.parse_arkts_rest_param_non_foreign_not_supported)
    }

    @TestCase
    func ArkTSForeignInitRestWithNamedParameterStillReportsDedicatedDiagnostic(): Unit {
        checkOneError(#"@ArkTS
foreign class C {
    init(@RestParam xs: Array<Int32>, y!: Int32 = 0)
}"#, DiagKindRefactor.parse_rest_param_function_has_named_params)
    }

    @TestCase
    func RestParamAnnotationIsRecognizedOnTheFinalParameter(): Unit {
        let (file, diag) = arktsFile(#"@ArkTS[module: "actual"]
foreign func sum(base: Float64, @RestParam nums: Array<Float64>): Float64"#)
        @Expect(diag.GetErrorCount(), 0u64)
        let owner = file.decls[0]
        @Expect(owner.TestAttr(Attribute.FOREIGN), true)
        @Expect(owner.HasAnno(AstAnnotationKind.ARKTS), true)
        let function = (owner as FuncDecl).getOrThrow()
        let params = function.funcBody.getOrThrow().paramLists[0].params
        @Expect(params[params.size - 1].HasAnno(AstAnnotationKind.ARKTS_REST_PARAM), true)
    }

    @TestCase
    func RestParamOnAnArkTSForeignBlockMemberIsAccepted(): Unit {
        let (file, diag) = arktsFile(#"@ArkTS[module: "actual"]
foreign {
    func sum(base: Float64, @RestParam nums: Array<Float64>): Float64
}"#)
        @Expect(diag.GetErrorCount(), 0u64)
        let owner = file.decls[0]
        @Expect(owner.TestAttr(Attribute.FOREIGN), true)
        @Expect(owner.HasAnno(AstAnnotationKind.ARKTS), true)
        let function = (owner as FuncDecl).getOrThrow()
        let params = function.funcBody.getOrThrow().paramLists[0].params
        @Expect(params[params.size - 1].HasAnno(AstAnnotationKind.ARKTS_REST_PARAM), true)
    }

    @TestCase
    func RestParamOnAnArkTSForeignClassMemberIsAccepted(): Unit {
        let (file, diag) = arktsFile(#"@ArkTS
foreign class Queue {
    public func push(@RestParam items: Array<Int32>): Unit
}"#)
        @Expect(diag.GetErrorCount(), 0u64)
        let owner = file.decls[0]
        @Expect(owner.TestAttr(Attribute.FOREIGN), true)
        @Expect(owner.HasAnno(AstAnnotationKind.ARKTS), true)
        let function = (owner.GetMemberDeclPtrs()[0] as FuncDecl).getOrThrow()
        let params = function.funcBody.getOrThrow().paramLists[0].params
        @Expect(params[params.size - 1].HasAnno(AstAnnotationKind.ARKTS_REST_PARAM), true)
    }

    @TestCase
    func RestParamOnAnArkTSForeignInterfaceMemberIsAccepted(): Unit {
        let (file, diag) = arktsFile(#"@ArkTS
foreign interface Listener {
    func onAll(@RestParam events: Array<Int32>): Unit
}"#)
        @Expect(diag.GetErrorCount(), 0u64)
        let owner = file.decls[0]
        @Expect(owner.TestAttr(Attribute.FOREIGN), true)
        @Expect(owner.HasAnno(AstAnnotationKind.ARKTS), true)
        let function = (owner.GetMemberDeclPtrs()[0] as FuncDecl).getOrThrow()
        let params = function.funcBody.getOrThrow().paramLists[0].params
        @Expect(params[params.size - 1].HasAnno(AstAnnotationKind.ARKTS_REST_PARAM), true)
    }

    @TestCase
    func RestParamOnAnArkTSForeignClassInitIsAccepted(): Unit {
        let (file, diag) = arktsFile(#"@ArkTS
foreign class Bag {
    public init(@RestParam items: Array<Int32>)
}"#)
        @Expect(diag.GetErrorCount(), 0u64)
        let owner = file.decls[0]
        @Expect(owner.TestAttr(Attribute.FOREIGN), true)
        @Expect(owner.HasAnno(AstAnnotationKind.ARKTS), true)
        let function = (owner.GetMemberDeclPtrs()[0] as FuncDecl).getOrThrow()
        let params = function.funcBody.getOrThrow().paramLists[0].params
        @Expect(params[params.size - 1].HasAnno(AstAnnotationKind.ARKTS_REST_PARAM), true)
    }

    @TestCase
    func DependencyScanPreservesExplicitInteropImport(): Unit {
        let source = #"package entry

import ohos.ark_interop.*

@ArkTS
public func run(): Unit {}"#
        for (scan in [true, false]) {
            let (file, diag) = arktsFile(source, scan: scan)
            @Expect(diag.GetErrorCount(), 0u64)
            @Assert(file.imports.size, 1)
            @Expect(file.imports[0].content.GetImportedPackageName(), "ohos.ark_interop")
            @Expect(file.imports[0].TestAttr(Attribute.COMPILER_ADD), false)
            @Expect(file.imports[0].TestAttr(Attribute.IMPLICIT_ADD), false)
        }
    }

    @TestCase
    func DependencyScanDoesNotTreatStringOrCommentAsAnnotation(): Unit {
        let source = #"package entry
// @ArkTS
let text = "@ArkTS""#
        for (scan in [true, false]) {
            let (file, diag) = arktsFile(source, scan: scan)
            @Expect(diag.GetErrorCount(), 0u64)
            @Assert(file.imports.size, 0)
        }
    }

    @TestCase
    func DependencyScanDoesNotInjectImportForAnnotation(): Unit {
        let source = #"package entry

@ArkTS
public func run(): Unit {}"#
        for (scan in [true, false]) {
            let (file, diag) = arktsFile(source, scan: scan)
            @Expect(diag.GetErrorCount(), 0u64)
            @Assert(file.imports.size, 0)
        }
    }

    @TestCase
    func ExplicitImportWithoutAnnotationRemainsDependency(): Unit {
        let source = #"package entry

import ohos.ark_interop.*

public func helper(): Unit {}"#
        for (scan in [true, false]) {
            let (file, diag) = arktsFile(source, scan: scan)
            @Expect(diag.GetErrorCount(), 0u64)
            @Assert(file.imports.size, 1)
            @Expect(file.imports[0].content.GetImportedPackageName(), "ohos.ark_interop")
            @Expect(file.imports[0].TestAttr(Attribute.COMPILER_ADD), false)
            @Expect(file.imports[0].TestAttr(Attribute.IMPLICIT_ADD), false)
        }
    }

    @TestCase
    func ForeignParsingDoesNotInjectSupportImports(): Unit {
        let source = #"import ohos.ark_interop.*

@ArkTS[module: "actual"]
foreign func echo(value: UInt64): UInt64"#
        for (scan in [true, false]) {
            let (file, diag) = arktsFile(source, scan: scan)
            @Expect(diag.GetErrorCount(), 0u64)
            @Assert(file.imports.size, 1)
            @Expect(file.imports[0].content.GetImportedPackageName(), "ohos.ark_interop")
            @Expect(file.imports[0].TestAttr(Attribute.COMPILER_ADD), false)
            @Expect(file.imports[0].TestAttr(Attribute.IMPLICIT_ADD), false)
        }
    }

    @TestCase
    func ForeignWithoutExplicitSDKDoesNotInjectAnyDependency(): Unit {
        let source = #"@ArkTS[module: "actual"]
foreign func echo(value: UInt64): UInt64"#
        for (scan in [true, false]) {
            let (file, diag) = arktsFile(source, scan: scan)
            @Expect(diag.GetErrorCount(), 0u64)
            @Assert(file.imports.size, 0)
        }
    }

    @TestCase
    func ForeignDependencyScanMatchesExplicitLangImport(): Unit {
        let source = #"package entry

import arkts.lang.*

@ArkTS[module: "actual"]
foreign func echo(value: UInt64): UInt64"#
        for (scan in [true, false]) {
            let (file, diag) = arktsFile(source, scan: scan)
            @Expect(diag.GetErrorCount(), 0u64)
            @Assert(file.imports.size, 1)
            @Expect(file.imports[0].content.GetImportedPackageName(), "arkts.lang")
            @Expect(file.imports[0].TestAttr(Attribute.COMPILER_ADD), false)
            @Expect(file.imports[0].TestAttr(Attribute.IMPLICIT_ADD), false)
        }
    }

    @TestCase
    func ExplicitSDKWithStringOrCommentDoesNotInjectSupport(): Unit {
        let source = #"import ohos.ark_interop.*

// @ArkTS foreign func ignored(): Unit
let text = "@ArkTS foreign func ignored(): Unit""#
        for (scan in [true, false]) {
            let (file, diag) = arktsFile(source, scan: scan)
            @Expect(diag.GetErrorCount(), 0u64)
            @Assert(file.imports.size, 1)
            @Expect(file.imports[0].content.GetImportedPackageName(), "ohos.ark_interop")
            @Expect(file.imports[0].TestAttr(Attribute.COMPILER_ADD), false)
            @Expect(file.imports[0].TestAttr(Attribute.IMPLICIT_ADD), false)
        }
    }

    @TestCase
    func DependencyScanIgnoresOtherAnnotationTargetsAndNestedFunctions(): Unit {
        let source = #"import ohos.ark_interop.*

@ArkTS
class FutureClass {
    func method(): Unit {}
}

func ordinary(): Unit {
    @ArkTS
    func nested(): Unit {}
}"#
        for (scan in [true, false]) {
            let (file, diag) = arktsFile(source, scan: scan)
            @Expect(diag.GetErrorCount(), 0u64)
            @Assert(file.imports.size, 1)
            @Expect(file.imports[0].content.GetImportedPackageName(), "ohos.ark_interop")
            @Expect(file.imports[0].TestAttr(Attribute.COMPILER_ADD), false)
            @Expect(file.imports[0].TestAttr(Attribute.IMPLICIT_ADD), false)
        }
    }

    @TestCase
    func AlreadyImportedNumericSupportIsNotDuplicated(): Unit {
        let source = #"import ohos.ark_interop.*
import std.math.numeric.BigInt

@ArkTS[module: "actual"]
foreign func echo(value: BigInt): BigInt"#
        for (scan in [true, false]) {
            let (file, diag) = arktsFile(source, scan: scan)
            @Expect(diag.GetErrorCount(), 0u64)
            @Assert(file.imports.size, 2)
            @Expect(file.imports[0].content.GetImportedPackageName(), "ohos.ark_interop")
            @Expect(file.imports[0].TestAttr(Attribute.COMPILER_ADD), false)
            @Expect(file.imports[0].TestAttr(Attribute.IMPLICIT_ADD), false)
            @Expect(file.imports[1].content.GetImportedPackageName(), "std.math.numeric.BigInt")
            @Expect(file.imports[1].TestAttr(Attribute.COMPILER_ADD), false)
            @Expect(file.imports[1].TestAttr(Attribute.IMPLICIT_ADD), false)
        }
    }

    @TestCase
    func ArkTSAnnotatedPublicForeignClassParsesWithBodylessMembers(): Unit {
        let (file, diag) = arktsFile(#"@ArkTS[foreignName: "Array"]
public foreign class Handle<T> {
    public init(arrayLength: Float64)
    public init(@RestParam items: Array<T>)
    public static func isArray(arg: ArkTSType): Bool
    public prop prototype: ArkTSType
    public prop length: Float64
    public func pop(): Option<T>
}"#)
        @Expect(diag.GetErrorCount(), 0u64)
        let decl = (file.decls[0] as ClassDecl).getOrThrow()
        @Expect(decl.TestAttr(Attribute.FOREIGN), true)
        @Expect(decl.TestAttr(Attribute.ARKTS), true)
        let members = decl.GetMemberDeclPtrs()
        @Assert(members.size, 6)
        @Expect(members[0].TestAttr(Attribute.CONSTRUCTOR), true)
        @Expect(members[4].TestAttr(Attribute.ABSTRACT), true)
        for (member in members) {
            @Expect(refEq(member.outerDecl.getOrThrow(), decl), true)
            if (let Some(fd) <- (member as FuncDecl)) {
                @Expect(fd.funcBody.getOrThrow().body.isNone(), true)
            } else {
                let propDecl = (member as PropDecl).getOrThrow()
                @Expect(propDecl.getters.size, 0)
                @Expect(propDecl.setters.size, 0)
            }
        }
    }

    @TestCase
    func sharedForeignClassAndInterfacePaths(): Unit {
        for (label in ["class", "interface"]) {
            for (prefix in ["", "@ArkTS "]) {
                let (file, diag) = arktsFile("${prefix}public foreign ${label} C { func f(): Unit }")
                @Expect(diag.GetErrorCount(), 0u64)
                let decl = file.decls[0]
                @Expect(decl.TestAttr(Attribute.FOREIGN), true)
                @Expect(decl.TestAttr(Attribute.ARKTS), !prefix.isEmpty())
            }
        }
        for ((name, attr) in [("JavaMirror", Attribute.JAVA_FOREIGN), ("ObjCMirror", Attribute.OBJ_C_FOREIGN)]) {
            let (file, diag) = arktsFile("@${name} class C { func f(a: Int32): Int32 }")
            @Expect(diag.GetErrorCount(), 0u64)
            let decl = file.decls[0]
            let fd = (decl.GetMemberDeclPtrs()[0] as FuncDecl).getOrThrow()
            @Expect(refEq(fd.outerDecl.getOrThrow(), decl), true)
            @Expect(decl.TestAttr(attr), true)
            @Expect(fd.funcBody.getOrThrow().body.isNone(), true)
        }
    }

    @TestCase
    func accessWaiverPreservesOtherModifierConflicts(): Unit {
        for (source in ["@ArkTS private foreign sealed class C {}", "@ArkTS public foreign private class C {}",
            "@ArkTS private foreign func f(): Unit", "@ArkTS foreign unsafe func f(): Unit"]) {
            checkOneError(source, DiagKindRefactor.parse_conflict_modifier)
        }
        let (file, diag) = arktsFile("@ArkTS foreign { public class C {} }")
        @Expect(diag.GetErrorCount(), 0u64)
        @Expect(file.decls[0].TestAttr(Attribute.FOREIGN), true)
        @Expect(file.decls[0].HasAnno(AstAnnotationKind.ARKTS), true)
    }

    @TestCase
    func foreignNameRefusesUnusableNamesAndConstructors(): Unit {
        let (file, diag) = arktsFile("@ForeignName[hashCode] public func echo(): Unit {}")
        @Expect(countArkTSDiagnostic(diag, DiagKindRefactor.parse_annotation_one_argument), 1)
        @Expect(file.decls[0].annotations[0].TestAttr(Attribute.IS_BROKEN), true)
        checkOneError(#"@ArkTS foreign class C { @ForeignName["other"] init() }"#,
            DiagKindRefactor.parse_foreign_name_on_arkts_constructor)
    }
    @TestCase
    func foreignEnumVisibilityWithoutOptions(): Unit {
        for ((access, attr) in [("public", Attribute.PUBLIC), ("private", Attribute.PRIVATE),
            ("internal", Attribute.INTERNAL), ("protected", Attribute.PROTECTED)]) {
            for (source in ["${access} foreign enum E { A }", "foreign ${access} enum E { A }",
                "foreign { ${access} enum E { A } }"]) {
                let diag = DiagnosticEngine()
                let file = Parser(source, diag, SourceManager()).ParseTopLevel()
                @Expect(diag.GetErrorCount(), 0u64)
                @Assert(file.decls.size, 1)
                @Expect(file.decls[0].TestAttr(attr), true)
                @Expect(file.decls[0].TestAttr(Attribute.FOREIGN), true)
            }
        }
    }

    @TestCase
    func repeatedDeclarationOptionsReachSemaInSourceOrder(): Unit {
        for (key in ["module", "namespace", "foreignName"]) {
            for (second in ["first", "second"]) {
                let (file, diag) = arktsFile("@ArkTS[${key}: \"first\", ${key}: \"${second}\"] foreign func f(): Unit")
                @Expect(diag.GetErrorCount(), 0u64)
                let args = file.decls[0].annotations[0].args
                @Assert(args.size, 2)
                @Expect(args[0].name.Val(), key)
                @Expect(args[1].name.Val(), key)
                @Expect((args[1].expr.getOrThrow() as LitConstExpr).getOrThrow().stringValue, second)
            }
        }
    }

    @TestCase
    func writeOnlyKeepsPropertyAnnotationAndChecksArguments(): Unit {
        let (file, diag) = arktsFile("@ArkTS foreign class C { @WriteOnly mut prop item: Int32 }")
        @Expect(diag.GetErrorCount(), 0u64)
        let member = file.decls[0].GetMemberDeclPtrs()[0]
        @Expect(member.HasAnno(AstAnnotationKind.ARKTS_WRITE_ONLY), true)
        checkOneError("@ArkTS foreign class C { @WriteOnly[1] mut prop item: Int32 }",
            DiagKindRefactor.parse_annotation_no_arguments)
    }

    @TestCase
    func langFacadeUsesOrdinaryPublicImports(): Unit {
        let packages = ["ohos.ark_interop", "cj_arkts_context_v1", "std.math.numeric.BigInt"]
        let (file, diag) = arktsFile(#"package arkts.lang
public import ohos.ark_interop.*
public import cj_arkts_context_v1.*
public import std.math.numeric.BigInt"#)
        @Expect(diag.GetErrorCount(), 0u64)
        @Assert(file.imports.size, packages.size)
        for (i in 0..packages.size) {
            let spec = file.imports[i]
            @Expect(spec.content.GetImportedPackageName(), packages[i])
            @Expect(spec.TestAttr(Attribute.PUBLIC), true)
            @Expect(spec.TestAnyAttr(Attribute.COMPILER_ADD, Attribute.IMPLICIT_ADD), false)
        }
    }

    @TestCase
    func optionalNamedParameterWithDefaultParsesOnForeign(): Unit {
        let (file, diag) = arktsFile(#"@ArkTS[module: "actual"]
foreign func greet(other: Int32, prefix!: Option<String> = None): String"#)
        @Expect(diag.GetErrorCount(), 0u64)
        let params = (file.decls[0] as FuncDecl).getOrThrow().funcBody.getOrThrow().paramLists[0].params
        @Assert(params.size, 2)
        @Expect(params[0].isNamedParam, false)
        @Expect(params[1].isNamedParam, true)
        @Expect(params[1].assignment.isSome(), true)
    }

    @TestCase
    func ordinaryCForeignAndArkTSEntryKeepTheirIdentity(): Unit {
        let (file, diag) = arktsFile("@C foreign func ordinary(): Unit\n@ArkTS public func run(): Unit {}")
        @Expect(diag.GetErrorCount(), 0u64)
        @Assert(file.decls.size, 2)
        @Expect(file.imports.size, 0)
        @Expect(file.decls[0].TestAttr(Attribute.FOREIGN), true)
        @Expect(file.decls[0].HasAnno(AstAnnotationKind.C), true)
        @Expect(file.decls[0].TestAttr(Attribute.ARKTS), false)
        @Expect(file.decls[1].TestAttr(Attribute.ARKTS), true)
        @Expect(file.decls[1].TestAttr(Attribute.FOREIGN), false)
        @Expect(file.decls[1].HasAnno(AstAnnotationKind.ARKTS), true)
    }

    @TestCase
    func optionCopyAndCacheIdentityIncludeInteropCapability(): Unit {
        let opts = GlobalOptions()
        @Expect(opts.enableArktsInterop, true)
        let original = opts.ToSerialized()
        opts.enableArktsInterop = false
        let copy = GlobalOptions(opts)
        @Expect(copy.enableArktsInterop, false)
        @Expect(original == copy.ToSerialized(), false)
        @Expect(opts.ToSerialized() == copy.ToSerialized(), true)
    }
    @TestCase
    func invalidModifierKeepsArkTSForeignSourceIdentity(): Unit {
        let (file, diag) = arktsFile("@ArkTS foreign common func f(): Unit")
        @Expect(countArkTSDiagnostic(diag, DiagKindRefactor.parse_unexpected_cjmp_decl), 1)
        @Expect(file.decls[0].TestAttr(Attribute.FOREIGN), true)
        @Expect(file.decls[0].HasAnno(AstAnnotationKind.ARKTS), true)
    }

}
