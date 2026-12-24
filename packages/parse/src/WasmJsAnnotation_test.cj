package cjcj::parse

import cjcj::ast.{WasmJsAnnotationInfo, WasmJsGlobal}
import cjcj::basic.GetDiagnoseCategory
import cjcj::option.{ArchType, OSType}
import cjcj::ast.AnnotationKind as AstAnnotationKind
import std.unittest.*
import std.unittest.testmacro.*

private func wasmJsFile(source: String, enabled!: Bool = true, wasi!: Bool = false): (File, DiagnosticEngine) {
    let diag = DiagnosticEngine()
    let parser = Parser(source, diag, SourceManager()).EnableCustomAnno()
    let options = GlobalOptions()
    if (wasi) {
        options.target.arch = ArchType.WASM32
        options.target.os = OSType.WASI
    }
    parser.SetCompileOptions(options)
    parser.SetWasmJsInteropEnabled(enabled)
    return (parser.ParseTopLevel(), diag)
}

private func checkWasmJsError(source: String, kind: DiagKindRefactor): Unit {
    let (_, diag) = wasmJsFile(source)
    let diagnostics = diag.GetCategoryDiagnostic(GetDiagnoseCategory(kind))
    @Expect(diag.GetErrorCount(), 1u64)
    @Assert(diagnostics.size, 1)
    @Expect(diagnostics[0].rKind == kind, true)
    @Expect(diagnostics[0].mainHint.range.begin.line, 1)
}

private func importWasmJs(options: String): WasmJsAnnotationInfo {
    let (file, diag) = wasmJsFile("@JS${options} foreign func call(): Int32")
    @Assert(diag.GetErrorCount(), 0u64)
    @Assert(file.decls.size, 1)
    let decl = file.decls[0]
    @Expect(decl.TestAttr(Attribute.JS_IMPORT), true)
    @Expect(decl.TestAttr(Attribute.FOREIGN), true)
    @Expect(decl.TestAttr(Attribute.UNSAFE), false)
    @Assert(decl.annotations.size, 1)
    @Expect(decl.annotations[0].kind == AstAnnotationKind.JS, true)
    let info = decl.annotations[0].wasmJsInfo.getOrThrow()
    @Expect(decl.TestAttr(Attribute.JS_ASYNC), info.isAsync)
    return info
}

private func exportWasmJs(options: String): WasmJsAnnotationInfo {
    let (file, diag) = wasmJsFile("@JSExport${options} public func call(): Int32 { 1 }")
    @Assert(diag.GetErrorCount(), 0u64)
    @Assert(file.decls.size, 1)
    let decl = file.decls[0]
    @Expect(decl.TestAttr(Attribute.JS_EXPORT), true)
    @Assert(decl.annotations.size, 1)
    @Expect(decl.annotations[0].kind == AstAnnotationKind.JS_EXPORT, true)
    let info = decl.annotations[0].wasmJsInfo.getOrThrow()
    @Expect(decl.TestAttr(Attribute.JS_ASYNC), info.isAsync)
    return info
}

@Test
class WasmJsAnnotationTest {
    @TestCase
    func annotationNamesRoundTrip(): Unit {
        // This test also builds against the original AST and parser API for the base control.
        @Expect(AnnotationKindToString(NameToAnnotationKind("JS")), "JS")
        @Expect(AnnotationKindToString(NameToAnnotationKind("JSExport")), "JSExport")
        @Expect(IsBuiltinAnnotation("std", "JS"), false)
        @Expect(IsBuiltinAnnotation("std", "JSExport"), false)
    }

    @TestCase
    func importOptions(): Unit {
        let defaults = importWasmJs("")
        @Expect(defaults.name.isNone(), true)
        @Expect(defaults.moduleName.isNone(), true)
        @Expect(defaults.globalObject.isNone(), true)
        @Expect(defaults.isAsync, false)

        @Expect(importWasmJs(#"["foo"]"#).name.getOrThrow(), "foo")
        @Expect(importWasmJs(#"[name: "foo"]"#).name.getOrThrow(), "foo")
        let moduleOnly = importWasmJs(#"[module: "./foo.mjs"]"#)
        @Expect(moduleOnly.moduleName.getOrThrow(), "./foo.mjs")
        @Expect(moduleOnly.name.isNone(), true)
        let renamed = importWasmJs(#"[module: "./foo.mjs", name: "bar"]"#)
        @Expect(renamed.moduleName.getOrThrow(), "./foo.mjs")
        @Expect(renamed.name.getOrThrow(), "bar")
        @Expect(importWasmJs(#"[module: "node:fs"]"#).moduleName.getOrThrow(), "node:fs")

        match (importWasmJs(#"[global: "Math"]"#).globalObject.getOrThrow()) {
            case WasmJsGlobal.OBJECT(name) => @Expect(name, "Math")
            case _ => @Expect(false, true)
        }
        match (importWasmJs("[global: true]").globalObject.getOrThrow()) {
            case WasmJsGlobal.ROOT => ()
            case _ => @Expect(false, true)
        }
        @Expect(importWasmJs("[global: false]").globalObject.isNone(), true)
        @Expect(importWasmJs("[async: true]").isAsync, true)
        @Expect(importWasmJs("[async: false]").isAsync, false)
    }

    @TestCase
    func propertyOptions(): Unit {
        let flags = importWasmJs("[property: true, getter, setter: true]")
        @Expect(flags.property, true)
        @Expect(flags.getter, true)
        @Expect(flags.setter, true)
        let setter = importWasmJs("[getter: false, setter]")
        @Expect(setter.property, false)
        @Expect(setter.getter, false)
        @Expect(setter.setter, true)
    }

    @TestCase
    func foreignDeclarations(): Unit {
        let (file, diag) = wasmJsFile(#"
public @JS[module: "./geometry.mjs"]
foreign class Rectangle {
    init(width: Float64, height: Float64)
    prop width: Float64
    func area(): Float64
}
@JS[module: "./logging.mjs"]
public foreign interface Logger {
    func log(message: String): Unit
}
@JS[module: "./logging.mjs", async: true]
public foreign func getLogger(): Logger
@JS[module: "./settings.mjs"] public foreign let currentLocale: String
@JS[module: "./settings.mjs"] foreign var limit: Int32
"#)
        @Expect(diag.GetErrorCount(), 0u64)
        @Assert(file.decls.size, 5)
        let kinds = [ASTKind.CLASS_DECL, ASTKind.INTERFACE_DECL, ASTKind.FUNC_DECL, ASTKind.VAR_DECL, ASTKind.VAR_DECL]
        for (i in 0..kinds.size) {
            let decl = file.decls[i]
            @Expect(decl.astKind == kinds[i], true)
            @Expect(decl.TestAttr(Attribute.FOREIGN), true)
            @Expect(decl.TestAttr(Attribute.JS_IMPORT), true)
            @Expect(decl.TestAttr(Attribute.JS_ASYNC), i == 2)
            @Expect(decl.TestAttr(Attribute.PUBLIC), i < 4)
        }
        let members = file.decls[0].GetMemberDecls()
        @Assert(members.size, 3)
        @Expect(members[0].TestAttr(Attribute.CONSTRUCTOR), true)
        @Expect(members[1].astKind == ASTKind.PROP_DECL, true)
        @Expect(members[2].identifier.Val(), "area")
    }

    @TestCase
    func exportOptions(): Unit {
        @Expect(exportWasmJs("").name.isNone(), true)
        @Expect(exportWasmJs(#"["customName"]"#).name.getOrThrow(), "customName")
        @Expect(exportWasmJs(#"[name: "customName"]"#).name.getOrThrow(), "customName")
        @Expect(exportWasmJs("[async: true]").isAsync, true)
        let combined = exportWasmJs(#"[name: "$été", async: true, ignore: false]"#)
        @Expect(combined.name.getOrThrow(), #"$été"#)
        @Expect(combined.isAsync, true)
        @Expect(combined.ignore, false)
        @Expect(exportWasmJs(#"[name: "゛"]"#).name.getOrThrow(), "゛")
    }

    @TestCase
    func exportsAggregatesGlobalsAndMembers(): Unit {
        let (file, diag) = wasmJsFile(#"
@JSExport public class Meter {
    @JSExport public init() {}
    @JSExport[ignore] public func rawSample(): Int32 { 70 }
    @JSExport[Invisible] public func debug(): Unit {}
    @JSExport[name: "read", async: true] public func readValue(): Int32 { 7 }
    @JSExport[ignore: true] public var internalValue: Int32 = 0
    @JSExport public prop value: Int32 { get() { return 7 } }
}
@JSExport public interface Reporter {
    @JSExport["log"] func report(code: Int32): Unit
}
@JSExport public struct Point {
    @JSExport[name: "horizontal"] public var x: Float64
    public var y: Float64
}
@JSExport public var requestCount: Int32 = 0
@JSExport public let version: String = "1.0"
@JSExport public const maxItems: Int32 = 32
func identity<T>(x: T): T { x }
@JSExport public func identityI32(x: Int32): Int32 { identity(x) }
"#)
        @Expect(diag.GetErrorCount(), 0u64)
        @Assert(file.decls.size, 8)
        for (decl in file.decls) {
            @Expect(decl.TestAttr(Attribute.JS_EXPORT), decl.identifier.Val() != "identity")
        }
        let members = file.decls[0].GetMemberDecls()
        @Assert(members.size, 6)
        @Expect(members[0].TestAttr(Attribute.CONSTRUCTOR), true)
        @Expect(members[0].TestAttr(Attribute.JS_EXPORT), true)
        for (i in [1, 2, 4]) {
            @Expect(members[i].TestAttr(Attribute.JS_EXPORT_IGNORE), true)
            @Expect(members[i].TestAttr(Attribute.JS_EXPORT), false)
            @Expect(members[i].annotations[0].wasmJsInfo.getOrThrow().ignore, true)
        }
        @Expect(members[3].annotations[0].wasmJsInfo.getOrThrow().name.getOrThrow(), "read")
        @Expect(members[3].TestAttr(Attribute.JS_ASYNC), true)
        @Expect(members[5].astKind == ASTKind.PROP_DECL, true)
        @Expect(members[5].TestAttr(Attribute.JS_EXPORT), true)
        @Expect(file.decls[1].GetMemberDecls()[0].TestAttr(Attribute.JS_EXPORT), true)
        @Expect(file.decls[2].GetMemberDecls()[0].TestAttr(Attribute.JS_EXPORT), true)
        @Expect(file.decls[2].GetMemberDecls()[1].TestAttr(Attribute.JS_EXPORT), false)
    }

    @TestCase
    func malformedArgumentsRecoverBeforeNextDeclaration(): Unit {
        for (options in ["[]", "[,]", "[async:]", "[async: true,]", "[async: true", "(true)", "[async: true name: \"x\"]"]) {
            let source = "@JS${options}\nforeign func first(): Unit\nfunc next(): Unit {}"
            checkWasmJsError(source, DiagKindRefactor.parse_wasm_js_annotation_syntax)
            let (file, _) = wasmJsFile(source)
            @Assert(file.decls.size, 2)
            @Expect(file.decls[1].identifier.Val(), "next")
        }
    }

    @TestCase
    func optionDiagnostics(): Unit {
        for ((source, kind) in [
            ("@JS[bogus: true]", DiagKindRefactor.parse_wasm_js_unknown_option),
            ("@JS[ignore: true]", DiagKindRefactor.parse_wasm_js_unknown_option),
            (#"@JS["a", name: "b"]"#, DiagKindRefactor.parse_wasm_js_duplicate_option),
            (#"@JS[module: "a", module: "b"]"#, DiagKindRefactor.parse_wasm_js_duplicate_option),
            ("@JS[getter, getter: true]", DiagKindRefactor.parse_wasm_js_duplicate_option),
            ("@JS[1]", DiagKindRefactor.parse_wasm_js_option_type),
            ("@JS[name: other]", DiagKindRefactor.parse_wasm_js_option_type),
            (#"@JS[name: "${value}"]"#, DiagKindRefactor.parse_wasm_js_option_type),
            (#"@JS[module: "a" + "b"]"#, DiagKindRefactor.parse_wasm_js_option_type),
            (#"@JS[async: "true"]"#, DiagKindRefactor.parse_wasm_js_option_type),
            (#"@JS[module: ""]"#, DiagKindRefactor.parse_wasm_js_empty_option),
            (#"@JS[" "]"#, DiagKindRefactor.parse_wasm_js_empty_option),
            (#"@JS[module: "a", global: true]"#, DiagKindRefactor.parse_wasm_js_option_conflict)
        ]) {
            checkWasmJsError(source + " foreign func f(): Unit", kind)
        }
        for ((source, kind) in [
            (#"@JSExport[module: "x"]"#, DiagKindRefactor.parse_wasm_js_unknown_option),
            ("@JSExport[Invisible, ignore: true]", DiagKindRefactor.parse_wasm_js_duplicate_option),
            (#"@JSExport[name: "x", ignore]"#, DiagKindRefactor.parse_wasm_js_option_conflict),
            (#"@JSExport["x", ignore: true]"#, DiagKindRefactor.parse_wasm_js_option_conflict),
            (#"@JSExport[name: "default"]"#, DiagKindRefactor.parse_wasm_js_reserved_export_name),
            (#"@JSExport[name: "dash-name"]"#, DiagKindRefactor.parse_wasm_js_invalid_export_name),
            (#"@JSExport[name: "class"]"#, DiagKindRefactor.parse_wasm_js_invalid_export_name)
        ]) {
            checkWasmJsError(source + " public func f(): Unit {}", kind)
        }
    }

    @TestCase
    func declarationDiagnostics(): Unit {
        for (source in ["@JS func f(): Unit {}", "@JS foreign enum E { A }", "@JS foreign { func f(): Unit }",
            "@JSExport type Alias = Int32", "@JSExport foreign func f(): Unit", "@JSExport main() {}",
            "func f(@JSExport p: Int32): Unit {}", "enum E { @JSExport A }",
            "@JSExport[ignore] public func f(): Unit {}", "class C { @JSExport public func f(): Unit {} }",
            "func f(): Unit { @JSExport func inner(): Unit {} }"]) {
            checkWasmJsError(source, DiagKindRefactor.parse_wasm_js_annotation_placement)
        }
        for (source in ["@JS foreign var x: Int32 = 1", "@JS foreign let x",
            "@JS foreign func f(x!: Int32 = 1): Unit", "@JS foreign func f(x: Int32, ...): Unit",
            "@JS foreign class C { init() {} }", "@JS foreign class C { func f(): Unit {} }"]) {
            checkWasmJsError(source, DiagKindRefactor.parse_wasm_js_foreign_definition)
        }
    }

    @TestCase
    func nativeAndWasiKeepUserMacroNames(): Unit {
        for (wasi in [false, true]) {
            for (name in ["JS", "JSExport"]) {
                let (file, diag) = wasmJsFile("@${name}[unrelated: 42] public func f(): Unit {}",
                    enabled: false, wasi: wasi)
                @Expect(diag.GetErrorCount(), 0u64)
                @Assert(file.decls.size, 1)
                @Expect(file.decls[0].annotations[0].kind == AstAnnotationKind.CUSTOM, true)
                @Expect(file.decls[0].annotations[0].wasmJsInfo.isNone(), true)
                @Expect(file.decls[0].TestAnyAttr(Attribute.JS_IMPORT, Attribute.JS_EXPORT), false)
                let macroSource = "macro package mpg\npublic macro ${name}(input: Tokens): Tokens { input }"
                let (macros, macroDiag) = wasmJsFile(macroSource, enabled: false, wasi: wasi)
                @Expect(macroDiag.GetErrorCount(), 0u64)
                @Expect(macros.decls[0].identifier.Val(), name)
                let (_, wasmDiag) = wasmJsFile(macroSource)
                @Expect(wasmDiag.GetErrorCount(), 1u64)
            }
        }
    }

    @TestCase
    func explicitBuiltinParseReportsWrongTarget(): Unit {
        let diag = DiagnosticEngine()
        let parser = Parser("@JS", diag, SourceManager())
        let annotation = parser.ParseAnnotation()
        let kind = DiagKindRefactor.parse_wasm_js_requires_target
        let diagnostics = diag.GetCategoryDiagnostic(GetDiagnoseCategory(kind))
        @Expect(annotation.isBroken, true)
        @Assert(diagnostics.size, 1)
        @Expect(diagnostics[0].rKind == kind, true)
    }

    @TestCase
    func interopOptionsAffectIncrementalHashes(): Unit {
        let (a, _) = wasmJsFile("@JSExport[async: true] public func f(): Unit {}")
        let (b, _) = wasmJsFile("@JSExport[async: false] public func f(): Unit {}")
        let (c, _) = wasmJsFile("public func f(): Unit {}")
        @Expect(ASTHasher.BodyHash(a.decls[0]) != ASTHasher.BodyHash(b.decls[0]), true)
        @Expect(ASTHasher.SrcUseHash(a.decls[0]) != ASTHasher.SrcUseHash(b.decls[0]), true)
        @Expect(ASTHasher.BodyHash(b.decls[0]) != ASTHasher.BodyHash(c.decls[0]), true)
    }

    @TestCase
    func bareHostAccessFlags(): Unit {
        let (file, diag) = wasmJsFile("@JS[global, getter] foreign func read(): Int32")
        @Assert(diag.GetErrorCount(), 0u64)
        let args = file.decls[0].annotations[0].args
        for ((i, key) in ["global", "getter"].enumerate()) {
            @Expect(args[i].name.Val(), key)
            @Expect(args[i].expr.getOrThrow().astKind == ASTKind.LIT_CONST_EXPR, true)
        }
        match (importWasmJs("[global]").globalObject.getOrThrow()) {
            case WasmJsGlobal.ROOT => ()
            case _ => @Expect(false, true)
        }
        @Expect(importWasmJs("[global, property]").property, true)
        @Expect(importWasmJs(#"[global: "Math", getter]"#).getter, true)
        checkWasmJsError("@JS[module] foreign func f(): Unit", DiagKindRefactor.parse_wasm_js_option_type)
        checkWasmJsError("@JS[global, global: true] foreign func f(): Unit",
            DiagKindRefactor.parse_wasm_js_duplicate_option)
    }

    @TestCase
    func memberAccessPlacement(): Unit {
        for (owner in ["class", "interface"]) {
            let (file, diag) = wasmJsFile("@JS[global] foreign ${owner} Thing {\n" +
                "    @JS[getter, name: \"size\"] func getSize(): Int32\n" +
                "    @JS[setter, name: \"size\"] func setSize(n: Int32): Unit\n" +
                "    @JS[property] func label(): Int32\n}")
            @Expect(diag.GetErrorCount(), 0u64)
            @Assert(file.decls.size, 1)
            let members = file.decls[0].GetMemberDecls()
            @Assert(members.size, 3)
            for (member in members) {
                @Assert(member.annotations.size, 1)
                // Only the owner is an import; its members reach the host through generated accessors.
                @Expect(member.TestAttr(Attribute.JS_IMPORT), false)
            }
            @Expect(members[0].annotations[0].wasmJsInfo.getOrThrow().getter, true)
            @Expect(members[1].annotations[0].wasmJsInfo.getOrThrow().setter, true)
            @Expect(members[2].annotations[0].wasmJsInfo.getOrThrow().property, true)
        }
    }

    @TestCase
    func memberAccessRejectsOtherOptionsAndOwners(): Unit {
        for (options in ["[name: \"n\"]", "[getter, module: \"./m.mjs\"]", "[getter, global]", "[getter, async: true]",
            "[getter, global: false]", "[getter, async: false]", "[property, global: false, async: false]"]) {
            let (_, diag) = wasmJsFile("@JS[global] foreign class Thing {\n    @JS${options} func f(): Int32\n}")
            @Expect(diag.GetErrorCount() > 0, true)
        }
        for (owner in ["class Thing", "interface Thing", "struct Thing"]) {
            let (_, diag) = wasmJsFile("${owner} {\n    @JS[getter] func f(): Int32 { 1 }\n}")
            @Expect(diag.GetErrorCount() > 0, true)
        }
    }
}
