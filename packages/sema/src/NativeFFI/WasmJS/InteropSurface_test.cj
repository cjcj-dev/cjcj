package cjcj::sema.NativeFFI.WasmJS

import cjcj::ast.{AddCurFile, Attribute, CallExpr, ClassDecl, Decl, FuncDecl, FuncTy, Package, PrimitiveTy, PropDecl, TryExpr, Ty, TypeKind, VarDecl, VisitAction, Walker}
import cjcj::basic.{DiagnosticEngine, SourceManager}
import cjcj::option.{GlobalOptions, OSType, OutputMode}
import cjcj::parse.Parser
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class WasmJsSurfaceTest {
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
                } else if (name == "__cj_wasm_read_String_0") {
                    foundReadString = f.funcBody.getOrThrow().body.isSome()
                } else if (name == "__cj_wasm_write_String_0") {
                    foundWriteString = f.funcBody.getOrThrow().body.isSome()
                } else if (name == "__cj_wasm_free_String_0") {
                    foundFreeString = f.funcBody.getOrThrow().body.isSome()
                } else if (name == "__cj_wasm_write_Option_Int32__0") {
                    foundOptionIntWrite = f.funcBody.getOrThrow().body.isSome()
                } else if (name.endsWith("_release") && name.startsWith("__cj_wasm_import_")) {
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
}
