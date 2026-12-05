package cjcj::sema.NativeFFI.WasmJS

import cjcj::ast.{AddCurFile, FuncTy, Package, PrimitiveTy, Ty, TypeKind}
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
}
