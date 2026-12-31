package cjcj::sema.NativeFFI.WasmJS

import cjcj::ast.{AddCurFile, Attribute, CallExpr, ClassDecl, ClassTy, Decl, FuncDecl, FuncParam, FuncTy, InterfaceDecl, Package, PrimitiveTy, PrimitiveType, PropDecl, StructDecl, StructTy, TryExpr, Ty, Type, TypeKind, VarDecl, VisitAction, Walker}
import cjcj::basic.{DiagKindRefactor, DiagnosticEngine, GetDiagnoseCategory, SourceManager}
import cjcj::option.{GlobalOptions, OSType, OutputMode}
import cjcj::parse.Parser
import std.collection.{ArrayList, HashSet}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class WasmJsSurfaceTest {
    @TestCase
    func generatedAdaptersUseNativeCjHost(): Unit {
        for (mode in ["exe", "dylib"]) {
            let record = WasmJsExportRecord.Parse(wasmJsHeader + "\nmodule\t" + mode + "\n")
            let js = WasmJsAdapterGenerator.Generate(record, "native")
            @Expect(js.contains("ns('cj')"))
            @Expect(!js.contains("wasi_snapshot_preview1"))
            @Expect(!js.contains("poll_oneoff"))
            for (name in ["write", "print", "read", "clock_wall_ns", "clock_mono_ns", "random_fill",
                "sleep_ms", "exit", "panic", "args_count", "args_len", "args_read", "env_count", "env_len", "env_read"]) {
                @Expect(js.contains(name + "("))
            }
        }
    }

    private func resolve(source: String, types: Array<Ty>, enabled!: Bool = true): (WasmJsSurface, UInt64) {
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        diag.SetSourceManager(sm)
        let file = Parser(source,diag,sm).EnableCustomAnno().SetWasmJsInteropEnabled(enabled).ParseTopLevel()
        @Assert(diag.GetErrorCount(), 0u64)
        @Assert(file.decls.size,types.size)
        let pkg = Package("demo")
        pkg.files.add(file)
        AddCurFile(pkg)
        if (enabled) { PrepareWasmJsGlobals(pkg) }
        for (i in 0..types.size) {
            file.decls[i].SetTy(types[i])
            file.decls[i].mangledName = "resolved_" + i.toString()
        }
        let opts = GlobalOptions()
        opts.target.os = if (enabled) { OSType.JS } else { OSType.LINUX }
        opts.outputMode = OutputMode.SHARED_LIB
        opts.wasmThreads = true
        let surface = WasmJsSurface()
        surface.Resolve(ArrayList<Package>([pkg]), opts, diag)
        return (surface,diag.GetErrorCount())
    }

    @TestCase
    func signaturesProvidersGlobalsAndFeatures(): Unit {
        let i = PrimitiveTy(TypeKind.TYPE_INT32)
        let b = PrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let fi = FuncTy([i],i)
        let (surface, errors) = resolve(#"
@JS[module: "./math.mjs", name: "twice"] foreign func host(n: Int32): Int32
@JSExport[name: "tag", async: true] public func boolean(n: Bool): Bool { n }
@JSExport[name: "tag"] public func integer(n: Int32): Int32 { n }
@JSExport public var count: Int32 = 0
"#,[fi,FuncTy([b],b),fi,i])
        @Assert(errors,0u64)
        let model = surface.BindMangledNames()
        let record = WasmJsExportRecord.Parse(model.manifest)
        @Expect(record.Serialize(),model.manifest)
        @Expect(record.features.contains("jspi") && record.features.contains("threads"))
        @Expect(record.providers.size,1)
        @Expect(record.groups.contains("tag"))
        @Expect(record.operations.size,5)
        @Expect(model.bindings[0].targetName,"resolved_0")
    }

    @TestCase
    func importedExportReferencesItsProducerOnce(): Unit {
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        diag.SetSourceManager(sm)
        let file = Parser(#"@JSExport[name: "Distance"] public class Meter {}"#, diag, sm)
            .SetWasmJsInteropEnabled(true).ParseTopLevel()
        let meter = (file.decls[0] as ClassDecl).getOrThrow()
        meter.EnableAttr(Attribute.IMPORTED)
        meter.fullPackageName = "lib"
        let ty = ClassTy("Meter", meter, [])
        let (surface, errors) = resolve("@JSExport public func echo(m: Meter): Meter { m }", [FuncTy([ty], ty)])
        @Assert(errors, 0u64)
        let model = surface.BindMangledNames()
        let record = WasmJsExportRecord.Parse(model.manifest)
        @Expect(record.types.size, 1)
        @Expect(record.types["Distance"], ["type-ref", "lib", "Meter", "Distance"])
        @Expect(model.bindings[0].parameters, ["Distance"])
        @Expect(model.bindings[0].result, "Distance")
    }

    @TestCase
    func importedValuesUseProducerConversionsInBothDirections(): Unit {
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        diag.SetSourceManager(sm)
        let lib = Package("lib")
        let file = Parser(#"
@JS[global] public foreign class Date { public func getFullYear(): Int32 }
@JSExport public struct Pair { public var x: Int32 = 42 }
"#, diag, sm).SetWasmJsInteropEnabled(true).ParseTopLevel()
        lib.files.add(file)
        AddCurFile(lib)
        WasmJsSurface().Prepare(lib, diag, sm)
        let boxName = structBox("Pair")
        let box = file.decls.toArray().filter { d => d.identifier.Val() == boxName }[0]
        for (d in [file.decls[0], file.decls[1]]) {
            d.EnableAttr(Attribute.IMPORTED)
            d.fullPackageName = "lib"
            let name = d.identifier.Val()
            let ty: Ty = if (let Some(cls) <- (d as ClassDecl)) { ClassTy(name, cls, []) }
                else { StructTy(name, (d as StructDecl).getOrThrow(), []) }
            d.SetTy(ty)
            let raw: Ty = if (d is ClassDecl) { PrimitiveTy(TypeKind.TYPE_UINT32) }
                else { ClassTy(boxName, (box as ClassDecl).getOrThrow(), []) }
            for (m in d.GetMemberDecls()) {
                if (m.identifier.Val() == "$wasm_from_boundary") { m.SetTy(FuncTy([raw], ty)) }
                if (m.identifier.Val() == "$wasm_to_boundary") { m.SetTy(FuncTy([ty], raw)) }
            }
            let app = Package("app")
            let source = Parser("@JSExport public func echo(x: ${name}): ${name} { x }", diag, sm)
                .SetWasmJsInteropEnabled(true).ParseTopLevel()
            app.files.add(source)
            AddCurFile(app)
            source.decls[0].SetTy(FuncTy([ty], ty))
            let surface = WasmJsSurface()
            surface.Resolve(ArrayList<Package>([app]), GlobalOptions(), diag)
            @Assert(diag.GetErrorCount(), 0u64)
            @Assert(source.decls.size, 2)
            let adapter = source.decls[1]
            let signature = (adapter.GetTy().getOrThrow() as FuncTy).getOrThrow()
            @Expect(refEq(signature.paramTys[0], raw))
            @Expect(refEq(signature.retTy, raw))
            let calls = ArrayList<String>()
            Walker(adapter, visitPre: { n =>
                if (let Some(call) <- (n as CallExpr) && let Some(f) <- call.resolvedFunction) {
                    calls.add(f.identifier.Val())
                }
                VisitAction.WALK_CHILDREN
            }).Walk()
            @Expect(calls.toArray(), ["$wasm_to_boundary", "echo", "$wasm_from_boundary"])
        }
    }

    @TestCase
    func hostGlobalsUseAccessorImports(): Unit {
        let i = PrimitiveTy(TypeKind.TYPE_INT32)
        let (surface, errors) = resolve(#"
@JS[module: "./settings.mjs", name: "limit"] foreign var limit: Int32
@JS[module: "./settings.mjs", name: "version"] foreign let version: Int32
"#, [i, i])
        @Assert(errors, 0u64)
        let api = WasmJsExportRecord.Parse(surface.BindMangledNames().manifest)
        let modes = api.operations.toArray().map { op => op.row[op.row.size - 1] }
        @Expect(modes.size, 3)
        for (mode in ["as=get", "as=set", "as=read"]) { @Expect(modes.contains(mode)) }
    }

    @TestCase
    func exportedInterfaceOnlyProjectsVisibleMembers(): Unit {
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        diag.SetSourceManager(sm)
        let file = Parser(#"
@JSExport[name: "Receiver"] public interface Reporter {
    @JSExport[name: "log"] func report(n: Int32): Int32
    @JSExport[ignore] func hidden(n: Int32): Int32
}
"#,diag,sm).SetWasmJsInteropEnabled(true).ParseTopLevel()
        @Assert(diag.GetErrorCount(),0u64)
        let i = PrimitiveTy(TypeKind.TYPE_INT32)
        for (d in file.decls[0].GetMemberDecls()) { d.SetTy(FuncTy([i],i)) }
        let pkg = Package("demo")
        pkg.files.add(file)
        let opts = GlobalOptions()
        opts.target.os = OSType.JS
        let surface = WasmJsSurface()
        surface.Resolve(ArrayList<Package>([pkg]),opts,diag)
        @Assert(diag.GetErrorCount(),0u64)
        let api = WasmJsExportRecord.Parse(surface.BindMangledNames().manifest)
        @Expect(api.operations.size,1)
        @Expect(api.operations[0].owner,"Receiver")
        @Expect(api.operations[0].name,"log")
        @Expect(api.types.contains("Receiver"))
    }

    @TestCase
    func invalidAndOverlappingSignatures(): Unit {
        let i = PrimitiveTy(TypeKind.TYPE_INT32)
        let d = PrimitiveTy(TypeKind.TYPE_FLOAT64)
        let f = FuncTy([i],i)
        let source = #"@JSExport[name: "f"] public func first(x: Int32): Int32 { x }"#
        @Expect(resolve(source + "\n" + #"@JSExport[name: "f"] public func second(x: Float64): Float64 { x }"#,
            [f,FuncTy([d],d)])[1],1u64)
        @Expect(resolve(source,[FuncTy([f],i)])[1],1u64)
        let (native, errors) = resolve(source,[f], enabled: false)
        @Expect(errors,0u64)
        @Expect(native.BindMangledNames().bindings.isEmpty())
    }

    @TestCase
    func directAstConstructionForWasmJsStructForeignAndManagedBridges(): Unit {
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        diag.SetSourceManager(sm)
        let source = #"
@JSExport public struct Point {
    public var x: Int32
    public init(x: Int32) { this.x = x }
}
@JS[module: "./host.mjs"] foreign class HostBox {
    public init(v: Int32)
    public func read(): Int32
}
@JS[module: "./host.mjs"] foreign interface HostView {
    func label(): Int32
}
@JS[module: "./host.mjs"] foreign func echo(text: String, opt: Option<Int32>): String
@JSExport public func greet(name: String, point: Point): Option<String> { Some(name) }
"#
        let file = Parser(source, diag, sm).EnableCustomAnno().SetWasmJsInteropEnabled(true).ParseTopLevel()
        @Assert(diag.GetErrorCount(), 0u64)
        let pkg = Package("demo")
        pkg.files.add(file)
        AddCurFile(pkg)

        let surface = WasmJsSurface()
        surface.Prepare(pkg, diag, sm)
        @Assert(diag.GetErrorCount(), 0u64)

        var foundBoxClass = false
        var foundProxyClass = false
        var foundInterfaceHandle = false
        var foundRetain = false
        var foundRelease = false
        var foundKeepUnsafe = false
        var foundReadString = false
        var foundWriteString = false
        var foundFreeString = false
        var foundOptionIntWrite = false
        var foundImportRelease = false
        var foundEchoTryFinally = false

        for (d in file.decls) {
            let name = d.identifier.Val()
            if (let Some(cls) <- (d as ClassDecl) && name == "__cj_wasm_value_Point") {
                foundBoxClass = true
                @Expect(cls.GetMemberDecls().size, 2)
                @Expect(cls.GetMemberDecls()[0] is VarDecl)
                @Expect(cls.GetMemberDecls()[1].TestAttr(Attribute.CONSTRUCTOR))
            }
            if (let Some(cls) <- (d as ClassDecl) && name == "__cj_wasm_proxy_HostView") {
                foundProxyClass = true
                @Expect(!cls.inheritedTypes.isEmpty())
                var hasTokenField = false
                var hasHandleProp = false
                var hasDispose = false
                var hasFinalizer = false
                for (m in cls.GetMemberDecls()) {
                    if (m is VarDecl && m.identifier.Val() == "__cj_wasm_js_token") { hasTokenField = true }
                    if (m is PropDecl && m.identifier.Val() == "__cj_wasm_js_handle") { hasHandleProp = true }
                    if (m is FuncDecl && m.identifier.Val() == "dispose") { hasDispose = true }
                    if (let Some(f) <- (m as FuncDecl) && f.IsFinalizer()) { hasFinalizer = true }
                }
                @Expect(hasTokenField)
                @Expect(hasHandleProp)
                @Expect(hasDispose)
                @Expect(hasFinalizer)
            }
            if (let Some(view) <- (d as InterfaceDecl) && name == "HostView") {
                for (m in view.GetMemberDecls()) {
                    if (let Some(handle) <- (m as PropDecl) && m.identifier.Val() == "__cj_wasm_js_handle") {
                        foundInterfaceHandle = true
                        // Type checking declares the getter, and calls need it to be the only one.
                        @Expect(handle.getters.isEmpty())
                    }
                }
            }
            if (let Some(f) <- (d as FuncDecl)) {
                if (name == "__cj_wasm_host_retain") {
                    foundRetain = f.TestAttr(Attribute.FOREIGN) && f.TestAttr(Attribute.C)
                } else if (name == "__cj_wasm_host_release") {
                    foundRelease = f.TestAttr(Attribute.FOREIGN) && f.TestAttr(Attribute.C)
                } else if (name == "__cj_wasm_keep") {
                    let unsafeCall = [false]
                    Walker(f, visitPre: { n =>
                        if (let Some(ce) <- (n as CallExpr) && ce.TestAttr(Attribute.UNSAFE)) { unsafeCall[0] = true }
                        VisitAction.WALK_CHILDREN
                    }).Walk()
                    foundKeepUnsafe = unsafeCall[0]
                } else if (name == "$wasm_read_String_0") {
                    foundReadString = f.funcBody.getOrThrow().body.isSome()
                } else if (name == "$wasm_write_String_0") {
                    foundWriteString = f.funcBody.getOrThrow().body.isSome()
                } else if (name == "$wasm_free_String_0") {
                    foundFreeString = f.funcBody.getOrThrow().body.isSome()
                } else if (name == "$wasm_write_Option_Int32__0") {
                    foundOptionIntWrite = f.funcBody.getOrThrow().body.isSome()
                } else if (name.endsWith("_release") && name.startsWith("$wasm_import_")) {
                    foundImportRelease = f.TestAttr(Attribute.FOREIGN) && f.TestAttr(Attribute.C)
                } else if (name == "echo") {
                    let tryCount = [0]
                    Walker(f, visitPre: { n =>
                        if (let Some(te) <- (n as TryExpr) && te.finallyBlock.isSome()) { tryCount[0]++ }
                        VisitAction.WALK_CHILDREN
                    }).Walk()
                    // 2 descriptor args (String, Option<Int32>) + 1 descriptor result (String) = 3 try-finally blocks
                    foundEchoTryFinally = tryCount[0] == 3
                }
            }
        }
        @Expect(foundBoxClass)
        @Expect(foundProxyClass)
        @Expect(foundInterfaceHandle)
        @Expect(foundRetain)
        @Expect(foundRelease)
        @Expect(foundKeepUnsafe)
        @Expect(foundReadString)
        @Expect(foundWriteString)
        @Expect(foundFreeString)
        @Expect(foundOptionIntWrite)
        @Expect(foundImportRelease)
        @Expect(foundEchoTryFinally)
    }

    // Bridges the source as the compiler does, then types the primitive declarations that type checking would.
    // Returns the import rows, or the reported messages.
    private func imports(source: String): (Array<String>, Array<String>) {
        let diag = DiagnosticEngine()
        let sm = SourceManager()
        diag.SetSourceManager(sm)
        let opts = GlobalOptions()
        opts.target.os = OSType.JS
        opts.outputMode = OutputMode.SHARED_LIB
        opts.enableLocalMode = true
        let parser = Parser(source, diag, sm).EnableCustomAnno()
        parser.SetCompileOptions(opts)
        let file = parser.SetWasmJsInteropEnabled(true).ParseTopLevel()
        if (diag.GetErrorCount() > 0) {
            // The parser already rejects some conflicting options.
            let category = GetDiagnoseCategory(DiagKindRefactor.parse_wasm_js_annotation_syntax)
            return ([], diag.GetCategoryDiagnostic(category).toArray().map { d => d.errorMessage })
        }
        let pkg = Package("demo")
        pkg.files.add(file)
        AddCurFile(pkg)
        let surface = WasmJsSurface()
        surface.Prepare(pkg, diag, sm)
        func primitive(node: ?Type): ?Ty {
            return node.flatMap { t => t as PrimitiveType }.map { t => PrimitiveTy(t.kind) }
        }
        for (d in file.decls) {
            d.mangledName = d.identifier.Val()
            if (let Some(f) <- (d as FuncDecl) && let Some(result) <- primitive(f.funcBody.getOrThrow().retType)) {
                let types = f.funcBody.getOrThrow().paramLists[0].params.toArray().map { p => primitive(p.typeNode) }
                if (types.all { t => t.isSome() }) { f.SetTy(FuncTy(types.map { t => t.getOrThrow() }, result)) }
            } else if (let Some(v) <- (d as VarDecl) && let Some(t) <- primitive(v.typeNode)) { v.SetTy(t) }
        }
        surface.Resolve(ArrayList<Package>([pkg]), opts, diag)
        let category = GetDiagnoseCategory(DiagKindRefactor.sema_diag_report_error_message)
        let errors = diag.GetCategoryDiagnostic(category).toArray().map { d => d.errorMessage }
        if (!errors.isEmpty()) { return ([], errors) }
        @Assert(diag.GetErrorCount(), 0u64)
        let record = WasmJsExportRecord.Parse(surface.BindMangledNames().manifest)
        // Owner IDs and symbols are generated, so compare each owner's path and the host-visible fields.
        let owners = record.rows.toArray().filter { r => r[0] == "global" || r[0] == "provider" }
        let rows = record.rows.toArray().filter { r => r[0] == "import" }.map<String> { r: Array<String> =>
            let owner = owners.filter { o => o[1] == r[1] }[0]
            let fields = ArrayList<String>([owner[0], owner[3], r[2], r[5]])
            fields.add(all: r[7..])
            String.join(fields.toArray(), delimiter: "|")
        }
        return (rows, errors)
    }

    private func expectRows(source: String, expected: Array<String>): Unit {
        let (rows, errors) = imports(source)
        for (error in errors) { println(error) }
        @Assert(errors.size, 0)
        for (row in expected where !rows.contains(row)) { println("Missing ${row} in ${rows}") }
        @Expect(expected.all { row => rows.contains(row) })
        @Expect(rows.size, expected.size)
    }

    private func expectProblem(source: String, message: String): Unit {
        let (_, errors) = imports(source)
        if (errors.size != 1 || !errors[0].contains(message)) { println("Expected '${message}' for ${source}: ${errors}") }
        @Assert(errors.size, 1)
        @Expect(errors[0].contains(message))
    }

    @TestCase
    func globalImportsRecordTheirOwnerPath(): Unit {
        expectRows("@JS[global] foreign func parse(n: Int32): Int32", ["global|globalThis|parse|Int32|n|Int32"])
        expectRows("@JS[global: true] foreign func parse(n: Int32): Int32", ["global|globalThis|parse|Int32|n|Int32"])
        expectRows(#"@JS[global: "performance"] foreign func now(): Float64"#, ["global|performance|now|Float64"])
        expectRows(#"@JS[global: "app.store", name: "get"] foreign func load(): Int32"#, ["global|app.store|get|Int32"])
        expectRows(#"@JS[global: "app"] foreign var count: Int32"#,
            ["global|app|count|Int32|as=read", "global|app|count|Unit|value|Int32|as=write"])
        expectRows(#"@JS[global: "app"] foreign let limit: Int32"#, ["global|app|limit|Int32|as=read"])
        // Module imports keep their provider owner and accessor protocol.
        expectRows(#"@JS[module: "./m.mjs"] foreign func f(): Int32"#, ["provider|./m.mjs|f|Int32"])
    }

    @TestCase
    func accessorFunctionsReadAndWriteProperties(): Unit {
        expectRows(#"@JS[global: "app", getter, name: "title"] foreign func getTitle(): Int32"#,
            ["global|app|title|Int32|as=read"])
        expectRows(#"@JS[global: "app", setter, name: "title"] foreign func setTitle(n: Int32): Unit"#,
            ["global|app|title|Unit|n|Int32|as=write"])
        expectRows(#"@JS[global: "app", property, name: "size"] foreign func size(): Int32"#,
            ["global|app|size|Int32|as=read"])
        expectRows(#"@JS[global: "app", property, name: "size"] foreign func resize(n: Int32): Unit"#,
            ["global|app|size|Unit|n|Int32|as=write"])
        expectRows(#"@JS[module: "./m.mjs", getter, name: "version"] foreign func version(): Int32"#,
            ["provider|./m.mjs|version|Int32|as=read"])
    }

    @TestCase
    func foreignReceiverDoesNotShadowSourceParameters(): Unit {
        for (kind in ["class", "interface"]) {
            expectRows("@JS[global] foreign ${kind} D { func f(receiver: Int32): Int32 }", [
                "global|globalThis|f|Int32|$receiver|JSObject|receiver|Int32|as=method"])
        }
    }

    @TestCase
    func optionSpellingsUseTheSameTransportInBothDirections(): Unit {
        for (spelling in ["?Int64", "(?Int64)", "Maybe", "Optional<Int64>", "Option<Int64>"]) {
            let diag = DiagnosticEngine()
            let sm = SourceManager()
            diag.SetSourceManager(sm)
            let source = "type Maybe = Option<Int64>\ntype Optional<T> = ?T\n" +
                "@JSExport public func echo(echo: ${spelling}): ${spelling} { echo }\n" +
                "@JS[global] foreign func host(result: ${spelling}): ${spelling}\n" +
                "@JS[global] foreign class D { func f(receiver: ${spelling}): ${spelling} }"
            let file = Parser(source, diag, sm).SetWasmJsInteropEnabled(true).ParseTopLevel()
            @Assert(diag.GetErrorCount(), 0u64)
            let pkg = Package("demo")
            pkg.files.add(file)
            AddCurFile(pkg)
            JsForeignBridges().prepare(pkg)
            let values = JsValueBridges()
            values.prepare(pkg, HashSet<Int64>())
            @Assert(values.adapters.size, 3)
            for ((original, adapter) in values.adapters) {
                let body = adapter.funcBody.getOrThrow()
                let params = body.paramLists[0].params
                @Expect(params[params.size - 1].typeNode.getOrThrow().ToString(), "CPointer<UInt8>")
                @Expect(body.retType.getOrThrow().ToString(), "CPointer<UInt8>")
                @Expect(params[0].identifier.Val() != original.identifier.Val())
                if (original.identifier.Val() == "host") {
                    Walker(original, visitPre: { n =>
                        if (let Some(v) <- (n as VarDecl) && !(v is FuncParam)) {
                            @Expect(v.identifier.Val() != "result")
                        }
                        VisitAction.WALK_CHILDREN
                    }).Walk()
                }
            }
        }
    }

    @TestCase
    func foreignMembersMapToPropertyAccess(): Unit {
        for (kind in ["class", "interface"]) {
            expectRows("@JS[global: \"app\"] foreign ${kind} Thing {\n" +
                "@JS[getter, name: \"size\"] func getSize(): Int32\n" +
                "@JS[setter, name: \"size\"] func setSize(n: Int32): Unit\n" +
                "@JS[property] func label(): Int32\n" +
                "@JS[property, name: \"depth\"] prop level: Int32\n" +
                "func plain(n: Int32): Int32\n}", [
                "global|app|size|Int32|receiver|JSObject|as=get-property",
                "global|app|size|Unit|receiver|JSObject|n|Int32|as=set-property",
                "global|app|label|Int32|receiver|JSObject|as=get-property",
                "global|app|depth|Int32|receiver|JSObject|as=get-property",
                "global|app|plain|Int32|receiver|JSObject|n|Int32|as=method"])
        }
    }

    @TestCase
    func invalidGlobalOwnersAreReported(): Unit {
        expectProblem(#"@JS[global, module: "./m.mjs"] foreign func f(): Int32"#, "cannot be combined")
        expectProblem(#"@JS[global: "app", module: "./m.mjs"] foreign func f(): Int32"#, "cannot be combined")
        expectProblem("@JS foreign func f(): Int32", "requires module or global")
        for (path in ["a..b", ".a", "a.", "a b", "a[0]", "a-b", "1a", "a;b()"]) {
            expectProblem("@JS[global: \"${path}\"] foreign func f(): Int32", "invalid global path")
        }
        for (name in ["a.b", "a-b", "x y", "f()"]) {
            expectProblem("@JS[global, name: \"${name}\"] foreign func f(): Int32", "invalid JS property identifier")
            expectProblem("@JS[global] foreign class T {\n@JS[getter, name: \"${name}\"] func f(): Int32\n}",
                "invalid JS property identifier")
        }
    }

    @TestCase
    func unsafeGlobalPathsAreReported(): Unit {
        for (path in ["Object.constructor", "host.__proto__", "Array.prototype", "constructor", "class", "a.return", "eval", "a.eval"]) {
            expectProblem("@JS[global: \"${path}\"] foreign func f(): Int32", "invalid global path")
            expectProblem("@JS[global: \"${path}\", setter, name: \"x\"] foreign func f(n: Int32): Unit", "invalid global path")
            expectProblem("@JS[global: \"${path}\"] foreign class T {\nfunc f(): Int32\n}", "invalid global path")
        }
    }

    @TestCase
    func unsafePropertyNamesAreReported(): Unit {
        for (name in ["__proto__", "constructor", "prototype", "eval"]) {
            expectProblem("@JS[global, name: \"${name}\"] foreign func f(): Int32", "unsafe JS property")
            expectProblem("@JS[global, setter, name: \"${name}\"] foreign func f(n: Int32): Unit", "unsafe JS property")
            expectProblem("@JS[global: \"app\", name: \"${name}\"] foreign var v: Int32", "unsafe JS property")
            expectProblem("@JS[global, name: \"${name}\"] foreign class T {\nfunc f(): Int32\n}", "unsafe JS property")
            expectProblem("@JS[global] foreign class T {\n@JS[getter, name: \"${name}\"] func f(): Int32\n}", "unsafe JS property")
            expectProblem("@JS[global] foreign class T {\nfunc ${name}(): Int32\n}", "unsafe JS property")
        }
        for (name in ["__proto__", "constructor", "prototype"]) {
            expectProblem("@JS[module: \"./m.mjs\", getter, name: \"${name}\"] foreign func f(): Int32", "unsafe JS property")
            expectProblem("@JS[module: \"./m.mjs\", name: \"${name}\"] foreign let v: Int32", "unsafe JS property")
            expectProblem("@JS[module: \"./m.mjs\"] foreign class T {\nprop ${name}: Int32\n}", "unsafe JS property")
            expectProblem("@JS[module: \"./m.mjs\"] foreign class T {\n@JS[setter, name: \"${name}\"] func f(n: Int32): Unit\n}",
                "unsafe JS property")
        }
        // Reserved words are ordinary property names, and a module may export its own eval.
        expectRows(#"@JS[global: "app", name: "delete"] foreign func f(): Int32"#, ["global|app|delete|Int32"])
        expectRows(#"@JS[module: "./m.mjs", getter, name: "eval"] foreign func f(): Int32"#, ["provider|./m.mjs|eval|Int32|as=read"])
    }

    @TestCase
    func asyncRequiresFunction(): Unit {
        for (kind in ["class", "interface"]) {
            expectProblem("@JS[global, async: true] foreign ${kind} T {\n@JS[getter] func getX(): Int32\n}", "async requires a function")
            expectProblem("@JS[module: \"./m.mjs\", async: true] foreign ${kind} T {\nfunc f(): Int32\n}", "async requires a function")
        }
        expectProblem("@JS[global, async: true] foreign let v: Int32", "async requires a function")
        expectRows("@JS[global, async: true] foreign func f(): Int32", ["global|globalThis|f|Async<Int32>"])
    }

    @TestCase
    func invalidAccessorSignaturesAreReported(): Unit {
        let cases = [
            ("getter", "func f(n: Int32): Int32", "must not take parameters"),
            ("getter", "func f(): Unit", "must return a value"),
            ("setter", "func f(): Unit", "exactly one parameter"),
            ("setter", "func f(a: Int32, b: Int32): Unit", "exactly one parameter"),
            ("setter", "func f(n: Int32): Int32", "must return Unit"),
            ("property", "func f(a: Int32, b: Int32): Unit", "no parameters to read or one to write"),
            ("property", "func f(): Unit", "must return a value"),
            ("property", "func f(n: Int32): Int32", "must return Unit"),
            ("getter, setter", "func f(): Int32", "mutually exclusive"),
            ("property, getter", "func f(): Int32", "mutually exclusive")]
        for ((options, signature, message) in cases) {
            expectProblem("@JS[global, ${options}] foreign ${signature}", message)
            expectProblem("@JS[global] foreign class T {\n@JS[${options}] ${signature}\n}", message)
        }
        expectProblem("@JS[global, getter, async: true] foreign func f(): Int32", "cannot be async")
        expectProblem("@JS[global, getter] foreign var v: Int32", "mutability")
        expectProblem("@JS[global, getter, setter] foreign let v: Int32", "mutability")
        expectProblem("@JS[global] foreign class T {\n@JS[getter] static func f(): Int32\n}", "instance member")
        expectProblem("@JS[global, property] foreign class T {\nfunc f(): Int32\n}", "not to type T")
        expectProblem(#"@JS[module: "./m.mjs", setter] foreign func f(n: Int32): Unit"#, "read-only")
    }

    @TestCase
    func genericAndLocalMembersStayInsideTheGuest(): Unit {
        expectProblem("@JS[global, getter] foreign func f<T>(): Int32", "generic")
        expectProblem("@JS[global] foreign class T {\n@JS[getter] func f<U>(): Int32\n}", "generic or local signature")
        expectProblem("@JS[global] foreign class T {\n@JS[setter] func f(n: Int32@local!): Unit\n}",
            "generic or local signature")
        for (keyword in ["var", "let"]) {
            expectProblem("@JS[global] foreign ${keyword} v: Int32@local!", "unsupported local boundary type in v")
            expectProblem("@JS[module: \"./m.mjs\"] foreign ${keyword} v: Int32@local!", "unsupported local boundary type in v")
        }
    }

    @TestCase
    func staticPropertiesAreReported(): Unit {
        for (member in ["static prop p: Int32", "static mut prop p: Int32", "@JS[property] static prop p: Int32"]) {
            expectProblem("@JS[global] foreign class T {\n${member}\n}", "unsupported local or static property p")
            expectProblem("@JS[module: \"./m.mjs\"] foreign class T {\n${member}\n}", "unsupported local or static property p")
        }
    }
}
