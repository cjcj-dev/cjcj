package cjcj::modules

import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::option.{GlobalOptions, OptimizationLevel}
import std.collection.{ArrayList, HashMap}
import std.unittest.*
import std.unittest.testmacro.*

func RoundTripLoader(name: String, services: CjoRoundTripServices): CjoSignatureMaterializer {
    return CjoSignatureMaterializer(name, Package(name), HashMap<UInt32, File>(),
        HashMap<UInt64, File>(), ArrayList<Package>(), HashMap<String, PackageDecl>(),
        HashMap<String, HashMap<String, Decl>>(), services, services)
}

@Test
class CjoRoundTripTest {
    private func MakePackage(): Package {
        let pkg = Package("wire.probe")
        let file = File()
        file.filePath = "probe.cj"
        file.begin = Position(7, 1, 1)
        file.curPackage = pkg
        pkg.files.add(file)
        return pkg
    }

    private func RoundTripExpr(expr: Expr): Expr {
        let pkg = MakePackage()
        let services = CjoRoundTripServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let writer = ASTWriter("", imports, false, OptimizationLevel.O2, saveFileWithAbsPath: false,
            diag: services, typeManager: services, serializingCommon: false, exportContent: true,
            exportForIncr: false, exportFuncBody: true)
        try {
            writer.PreSaveFullExportDecls(pkg)
            let idx = writer.SaveExpr(expr)
            let data = writer.AST2FB(pkg)
            let loader = RoundTripLoader(pkg.fullPackageName, services)
            @Assert(loader.LoadPackageDependencies(data), true)
            return loader.LoadFlatExpr(CjoFlatBuffer(data), idx).getOrThrow()
        } finally {
            writer.close()
        }
    }

    @TestCase
    func binarySideEffectBelongsToTheMarkedNode(): Unit {
        let inner = BinaryExpr()
        inner.op = TokenKind.EQUAL
        inner.leftExpr = CreateLitConstExpr(LitConstKind.INTEGER, "1")
        inner.rightExpr = CreateLitConstExpr(LitConstKind.INTEGER, "2")
        let outer = BinaryExpr()
        outer.op = TokenKind.AND
        outer.leftExpr = inner
        outer.rightExpr = CreateLitConstExpr(LitConstKind.BOOL, "true")
        outer.EnableAttr(AstAttribute.SIDE_EFFECT)
        let loaded = (RoundTripExpr(outer) as BinaryExpr).getOrThrow()
        @Expect(loaded.op == TokenKind.AND, true)
        @Expect(loaded.TestAttr(AstAttribute.SIDE_EFFECT), true)
        @Expect(loaded.leftExpr.getOrThrow().TestAttr(AstAttribute.SIDE_EFFECT), false)
    }

    @TestCase
    func onlyUnescapedNamesAreReceivers(): Unit {
        for (name in ["this", "super"]) {
            for (raw in [false, true]) {
                let id = SrcIdentifier(name, INVALID_POSITION, INVALID_POSITION, raw)
                let member = MemberAccess()
                member.field = id
                member.baseExpr = RefExpr(id)
                let loaded = (RoundTripExpr(member) as MemberAccess).getOrThrow()
                let base = (loaded.baseExpr.getOrThrow() as RefExpr).getOrThrow()
                @Expect(loaded.field.GetRawText(), id.GetRawText())
                @Expect(base.ref.identifier.GetRawText(), id.GetRawText())
                @Expect(base.isThis, !raw && name == "this")
                @Expect(base.isSuper, !raw && name == "super")
            }
        }
    }

    private func AddDecl(pkg: Package, name: String, attr: AstAttribute, anno: Annotation): StructDecl {
        let decl = StructDecl()
        decl.identifier = SrcIdentifier(name)
        decl.body = StructBody()
        decl.begin = pkg.files[0].begin
        decl.curFile = pkg.files[0]
        decl.fullPackageName = pkg.fullPackageName
        decl.linkage = Linkage.EXTERNAL
        decl.EnableAttr(AstAttribute.PUBLIC)
        decl.EnableAttr(AstAttribute.GLOBAL)
        decl.EnableAttr(attr)
        decl.annotations.add(anno)
        decl.SetTy(StructTy(name, decl, []))
        pkg.files[0].decls.add(decl)
        return decl
    }

    private func Arg(name: String, kind: LitConstKind, value: String): FuncArg {
        let arg = CreateFuncArg(CreateLitConstExpr(kind, value))
        arg.name = SrcIdentifier(name)
        return arg
    }

    private func RoundTripDecls(pkg: Package): HashMap<String, Decl> {
        let services = CjoRoundTripServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let data = SerializePackageToCjoFlatBuffer(pkg, "", imports, false, OptimizationLevel.O2,
            diag: services, typeManager: services)
        let loader = RoundTripLoader(pkg.fullPackageName, services)
        loader.Materialize(data)
        let decls = HashMap<String, Decl>()
        for ((_, decl) in loader.exportIdDeclMaps[pkg.fullPackageName]) {
            decls[decl.identifier.Val()] = decl
        }
        return decls
    }

    @TestCase
    func wasmJsAttributesAndOptionsSurviveMaterialization(): Unit {
        let pkg = MakePackage()
        let imported = Annotation("JS", AstAnnotationKind.JS, INVALID_POSITION)
        imported.args.add(Arg("", LitConstKind.STRING, "abs"))
        imported.args.add(Arg("global", LitConstKind.STRING, "Math"))
        let _ = AddDecl(pkg, "Imported", AstAttribute.JS_IMPORT, imported)
        let exported = Annotation("JSExport", AstAnnotationKind.JS_EXPORT, INVALID_POSITION)
        exported.args.add(Arg("name", LitConstKind.STRING, "Renamed"))
        exported.args.add(Arg("async", LitConstKind.BOOL, "true"))
        AddDecl(pkg, "Exported", AstAttribute.JS_EXPORT, exported).EnableAttr(AstAttribute.JS_ASYNC)
        let ignored = Annotation("JSExport", AstAnnotationKind.JS_EXPORT, INVALID_POSITION)
        ignored.args.add(Arg("ignore", LitConstKind.BOOL, "true"))
        AddDecl(pkg, "Hidden", AstAttribute.JS_EXPORT_IGNORE, ignored).identifier.SetRaw(true)

        let decls = RoundTripDecls(pkg)
        @Expect(decls["Imported"].TestAttr(AstAttribute.JS_IMPORT), true)
        @Expect(decls["Exported"].TestAttr(AstAttribute.JS_EXPORT), true)
        @Expect(decls["Exported"].TestAttr(AstAttribute.JS_ASYNC), true)
        @Expect(decls["Hidden"].TestAttr(AstAttribute.JS_EXPORT_IGNORE), true)
        @Expect(decls["Hidden"].TestAttr(AstAttribute.JS_EXPORT), false)
        @Expect(decls["Hidden"].identifier.IsRaw(), true)
        @Assert(decls["Imported"].annotations.size, 1)
        let js = decls["Imported"].annotations[0]
        @Expect(js.kind == AstAnnotationKind.JS, true)
        @Expect(js.wasmJsInfo.getOrThrow().name.getOrThrow(), "abs")
        match (js.wasmJsInfo.getOrThrow().globalObject.getOrThrow()) {
            case WasmJsGlobal.OBJECT(name) => @Expect(name, "Math")
            case _ => @Expect(false, true)
        }
        let exportAnno = decls["Exported"].annotations[0]
        @Expect(exportAnno.kind == AstAnnotationKind.JS_EXPORT, true)
        @Expect(exportAnno.wasmJsInfo.getOrThrow().name.getOrThrow(), "Renamed")
        @Expect(exportAnno.wasmJsInfo.getOrThrow().isAsync, true)
        @Expect(decls["Hidden"].annotations[0].wasmJsInfo.getOrThrow().ignore, true)
    }

    @TestCase
    func wasmJsProvidersAndPropertyFlagsSurviveMaterialization(): Unit {
        let pkg = MakePackage()
        let global = Annotation("JS", AstAnnotationKind.JS, INVALID_POSITION)
        global.args.add(Arg("global", LitConstKind.BOOL, "true"))
        global.args.add(Arg("property", LitConstKind.BOOL, "true"))
        global.args.add(Arg("setter", LitConstKind.BOOL, "true"))
        let _ = AddDecl(pkg, "Global", AstAttribute.JS_IMPORT, global)
        let provider = Annotation("JS", AstAnnotationKind.JS, INVALID_POSITION)
        provider.args.add(Arg("module", LitConstKind.STRING, "provider.mjs"))
        provider.args.add(Arg("getter", LitConstKind.BOOL, "true"))
        provider.args.add(Arg("async", LitConstKind.BOOL, "false"))
        let _ = AddDecl(pkg, "Provider", AstAttribute.JS_IMPORT, provider)

        let decls = RoundTripDecls(pkg)
        @Assert(decls["Global"].annotations.size, 1)
        let root = decls["Global"].annotations[0].wasmJsInfo.getOrThrow()
        @Expect(root.property && root.setter && !root.getter, true)
        @Expect(root.moduleName.isNone(), true)
        match (root.globalObject.getOrThrow()) {
            case WasmJsGlobal.ROOT => ()
            case _ => @Expect(false, true)
        }
        let moduleInfo = decls["Provider"].annotations[0].wasmJsInfo.getOrThrow()
        @Expect(moduleInfo.moduleName.getOrThrow(), "provider.mjs")
        @Expect(moduleInfo.globalObject.isNone(), true)
        @Expect(moduleInfo.getter && !moduleInfo.setter && !moduleInfo.isAsync, true)
    }
}
