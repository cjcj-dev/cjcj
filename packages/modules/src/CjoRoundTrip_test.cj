package cjcj::modules

import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::option.{GlobalOptions, OptimizationLevel}
import cjcj::utils.FileUtil
import cjcj::flatbuffers.FlatBufferBuilder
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
    func exclaveRejectsMissingBlockReference(): Unit {
        for (index in [0u32, 2u32]) {
            let builder = FlatBufferBuilder()
            let pos = ArrayList<UInt8>(Array<UInt8>(16, repeat: 0u8))
            let operands = builder.CreateVectorU32(ArrayList<UInt32>([index]))
            let expr = CreateExpr(builder, 39u16, pos, pos, 0u32, operands, 0u32, 0u8, 0u8, 0u32)
            builder.Finish(builder.CreateVectorOffsets(ArrayList<UInt32>([expr])), "CJOF")
            let reader = CjoFlatBuffer(builder.GetBufferArray())
            let loader = RoundTripLoader("wire.probe", CjoRoundTripServices())
            loader.flatAllExprs = reader.RootTable()
            let error = @ExpectThrows[IllegalStateException](loader.LoadFlatExprRaw(reader, 1u32))
            @Expect(error.getOrThrow().message, "invalid CJO exclave body")
        }
    }

    @TestCase
    func genericReuseRequiresExactArityBeforeMappingAnyBinder(): Unit {
        let builder = FlatBufferBuilder()
        let params = builder.CreateVectorU32(ArrayList<UInt32>([7u32, 9u32]))
        builder.StartTable(1)
        builder.AddOffset(0, params)
        let wireGeneric = builder.EndTable()
        builder.StartTable(5)
        builder.AddOffset(4, wireGeneric)
        builder.Finish(builder.EndTable(), "CJOF")
        let reader = CjoFlatBuffer(builder.GetBufferArray())
        var slot = CjoDeclIndexSlot()
        slot.tableOffset = UInt32(reader.RootTable())
        for (arity in [1, 2, 3]) {
            let loader = RoundTripLoader("wire.probe", CjoRoundTripServices())
            let owner = StructDecl()
            let existing = Generic()
            for (_ in 0..arity) { existing.typeParameters.add(GenericParamDecl()) }
            owner.generic = Some(existing)
            var rejected = false
            try {
                loader.SetFlatGeneric(reader, CjoFlatDecl(slot), owner)
            } catch (_: IllegalStateException) {
                rejected = true
            }
            @Expect(rejected, arity != 2)
            if (arity == 2) {
                @Expect(refEq(loader.flatGenericParamDecls[7u32], existing.typeParameters[0]))
                @Expect(refEq(loader.flatGenericParamDecls[9u32], existing.typeParameters[1]))
            } else {
                @Expect(loader.flatGenericParamDecls.isEmpty())
            }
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
        let loaded = (RoundTripExpr(outer) as BinaryExpr) ??
            throw NoneValueException("Expected BinaryExpr for loaded")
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
                let loaded = (RoundTripExpr(member) as MemberAccess) ??
                    throw NoneValueException("Expected MemberAccess for loaded")
                let base = (loaded.baseExpr.getOrThrow() as RefExpr) ??
                    throw NoneValueException("Expected RefExpr for base")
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
    func PluginSpanNormalizesEscapedControlCharacters(): Unit {
        let pkg = MakePackage()
        let anno = Annotation("JSExport", AstAnnotationKind.JS_EXPORT, INVALID_POSITION)
        let decl = AddDecl(pkg, "Example", AstAttribute.JS_EXPORT, anno)
        decl.pluginMeta = Some(HashMap<String, String>([
            ("cjcj.span", #"{"file":"/src/a\u0009b.cj"}"#),
            ("cjcj.annotations", #"[{"file":"/src/a\u000ab\u001f.cj"}]"#)
        ]))
        let restored = RoundTripDecls(pkg)["Example"].pluginMeta.getOrThrow()
        let prefix = FileUtil.JoinPath(pkg.fullPackageName, "").replace("\\", "\\\\")
        @Expect(restored["cjcj.span"], "{\"file\":\"" + prefix + "a\\tb.cj\"}")
        @Expect(restored["cjcj.annotations"], "[{\"file\":\"" + prefix + "a\\nb\\u001f.cj\"}]")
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

    @TestCase
    func nestedTryHandleBindsOuterResumeAndPreservesInnerHandler(): Unit {
        let makeResume = { =>
            let r = ResumeExpr()
            r.withExpr = Some(CreateLitConstExpr(LitConstKind.INTEGER, "1"))
            r
        }
        let makeBlockWith = { e: Expr =>
            let b = Block()
            b.body.add(e)
            b
        }

        // Inner try-handle nested inside outer handler block:
        // try { resume 1 } catch (_) { resume 1 } handle (_) { resume 1 } finally { resume 1 }
        let nestedTry = TryExpr()
        nestedTry.tryBlock = Some(makeBlockWith(makeResume()))
        let catchPat = WildcardPattern()
        nestedTry.catchPatterns.add(catchPat)
        nestedTry.catchBlocks.add(makeBlockWith(makeResume()))
        nestedTry.finallyBlock = Some(makeBlockWith(makeResume()))
        let innerHandler = Handler()
        innerHandler.commandPattern = Some(WildcardPattern())
        let innerResume = makeResume()
        innerResume.enclosing = Some(innerHandler)
        innerHandler.block = Some(makeBlockWith(innerResume))
        nestedTry.handlers.add(innerHandler)

        // Nested lambda inside outer handler must NOT bind its ResumeExpr to outerHandler.
        let lamBody = CreateFuncBody(ArrayList<FuncParamList>([FuncParamList()]), None,
            Some(makeBlockWith(makeResume())), PrimitiveTy(TypeKind.TYPE_UNIT))
        let lam = LambdaExpr()
        lam.funcBody = Some(lamBody)

        let outerTry = TryExpr()
        outerTry.tryBlock = Some(Block())
        let outerHandler = Handler()
        outerHandler.commandPattern = Some(WildcardPattern())
        let outerHandlerBlock = Block()
        outerHandlerBlock.body.add(nestedTry)
        outerHandlerBlock.body.add(lam)
        outerHandler.block = Some(outerHandlerBlock)
        outerTry.handlers.add(outerHandler)

        let loadedOuter = (RoundTripExpr(outerTry) as TryExpr) ??
            throw NoneValueException("Expected TryExpr for loadedOuter")
        @Assert(loadedOuter.handlers.size, 1)
        let loadedOuterHandler = loadedOuter.handlers[0]
        let loadedOuterBlock = loadedOuterHandler.block.getOrThrow()
        @Assert(loadedOuterBlock.body.size, 2)

        let loadedNested = (loadedOuterBlock.body[0] as TryExpr) ??
            throw NoneValueException("Expected TryExpr for loadedNested")
        let tryResume = (loadedNested.tryBlock.getOrThrow().body[0] as ResumeExpr) ??
            throw NoneValueException("Expected ResumeExpr for tryResume")
        let catchResume = (loadedNested.catchBlocks[0].body[0] as ResumeExpr) ??
            throw NoneValueException("Expected ResumeExpr for catchResume")
        let finallyResume = (loadedNested.finallyBlock.getOrThrow().body[0] as ResumeExpr) ??
            throw NoneValueException("Expected ResumeExpr for finallyResume")
        @Assert(loadedNested.handlers.size, 1)
        let loadedInnerHandler = loadedNested.handlers[0]
        let innerLoadedResume = (loadedInnerHandler.block.getOrThrow().body[0] as ResumeExpr) ??
            throw NoneValueException("Expected ResumeExpr for innerLoadedResume")

        // Resumes in nested try/catch/finally must bind to the outer handler.
        @Expect(tryResume.enclosing.map({ h => refEq(h, loadedOuterHandler) }) ?? false, true)
        @Expect(catchResume.enclosing.map({ h => refEq(h, loadedOuterHandler) }) ?? false, true)
        @Expect(finallyResume.enclosing.map({ h => refEq(h, loadedOuterHandler) }) ?? false, true)
        // Resume in inner handler stays bound to the inner handler.
        @Expect(innerLoadedResume.enclosing.map({ h => refEq(h, loadedInnerHandler) }) ?? false, true)

        // Resume inside nested lambda FuncBody must NOT bind to outerHandler.
        let loadedLam = (loadedOuterBlock.body[1] as LambdaExpr) ??
            throw NoneValueException("Expected LambdaExpr for loadedLam")
        let lamResume = (loadedLam.funcBody.getOrThrow().body.getOrThrow().body[0] as ResumeExpr) ??
            throw NoneValueException("Expected ResumeExpr for lamResume")
        @Expect(lamResume.enclosing.isNone(), true)
    }
}
