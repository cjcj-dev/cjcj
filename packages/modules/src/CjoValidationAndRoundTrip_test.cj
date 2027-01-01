package cjcj::modules

import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::basic.{CANGJIE_VERSION, DiagnosticEngine}
import cjcj::flatbuffers.{FlatBufferBuilder, FlatBufferOffset}
import cjcj::option.{GlobalOptions, OptimizationLevel}
import std.collection.{ArrayList, HashMap}
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CjoValidationAndRoundTripTest {
    private func makePkg(name: String, filePath!: String = "probe.cj"): (Package, File) {
        let pkg = Package(name)
        let file = File()
        file.filePath = filePath
        file.begin = Position(7, 1, 1)
        file.curPackage = pkg
        pkg.files.add(file)
        return (pkg, file)
    }

    private func makeAnnoClass(pkg: Package, file: File, name: String, targetBits: UInt16,
        runtimeVisible!: Bool = false): ClassDecl {
        let cd = ClassDecl()
        cd.identifier = SrcIdentifier(name)
        cd.body = ClassBody()
        cd.begin = file.begin
        cd.curFile = file
        cd.fullPackageName = pkg.fullPackageName
        cd.linkage = Linkage.EXTERNAL
        cd.EnableAttr(AstAttribute.PUBLIC)
        cd.EnableAttr(AstAttribute.GLOBAL)
        cd.EnableAttr(AstAttribute.IS_ANNOTATION)
        cd.SetTy(ClassTy(name, cd, []))
        let anno = Annotation()
        anno.kind = AstAnnotationKind.ANNOTATION
        anno.identifier = Identifier("Annotation")
        anno.target = targetBits
        anno.runtimeVisible = runtimeVisible
        if (targetBits != 0xffffu16) {
            let arg = FuncArg()
            arg.name = SrcIdentifier("target")
            arg.expr = Some(CreateLitConstExpr(LitConstKind.INTEGER, "${targetBits}", PrimitiveTy(TypeKind.TYPE_INT64)))
            anno.args.add(arg)
        }
        cd.annotations.add(anno)
        file.decls.add(cd)
        return cd
    }

    @TestCase
    func positionCoordinatesMustFitSignedWireFields(): Unit {
        let services = CjoRoundTripServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let writer = ASTWriter("", imports, false, OptimizationLevel.O2, saveFileWithAbsPath: false,
            diag: services, typeManager: services, serializingCommon: false, exportContent: true,
            exportForIncr: false, exportFuncBody: true)
        let low = Int64(Int32.Min)
        let high = Int64(Int32.Max)
        @Expect(writer.PositionBytes(Position(0, low, high)).size, 20)
        for (n in [low - 1, high + 1]) {
            @ExpectThrows[IllegalArgumentException](writer.PositionBytes(Position(0, n, 1)))
            @ExpectThrows[IllegalArgumentException](writer.PositionBytes(Position(0, 1, n)))
        }
    }

    @TestCase
    func typeIdsNeverWrapToTheInitialTypeSentinel(): Unit {
        @Expect(nextCjoTypeId(0), 1u32)
        @Expect(nextCjoTypeId(Int64(UInt32.Max) - 1), UInt32.Max)
        @ExpectThrows[IllegalStateException](nextCjoTypeId(Int64(UInt32.Max)))
    }

    @TestCase
    func annotationTargetExtendRoundTripsWithoutOverflowOrDuplicate(): Unit {
        let (pkg, file) = makePkg("anno.ext")
        let extendBit = 1u16 << 9
        let combinedBits = (1u16 << 7) | (1u16 << 9)
        let _ = makeAnnoClass(pkg, file, "ExtOnlyAnno", extendBit, runtimeVisible: true)
        let _ = makeAnnoClass(pkg, file, "GlobalAndExtAnno", combinedBits, runtimeVisible: false)

        let services = CjoRoundTripServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let data = SerializePackageToCjoFlatBuffer(pkg, "", imports, false, OptimizationLevel.O0,
            diag: services, typeManager: services)

        let loadedPkg = Package("anno.ext")
        let exportMaps = HashMap<String, HashMap<String, Decl>>()
        let loader = CjoSignatureMaterializer("anno.ext", loadedPkg, HashMap<UInt32, File>(),
            HashMap<UInt64, File>(), ArrayList<Package>(), HashMap<String, PackageDecl>(),
            exportMaps, services, services)
        loader.Materialize(data)

        let byName = HashMap<String, Decl>()
        for ((_, d) in exportMaps["anno.ext"]) { byName[d.identifier.Val()] = d }
        let extOnly = byName["ExtOnlyAnno"]
        let globalAndExt = byName["GlobalAndExtAnno"]

        var extAnnoCount = 0
        for (a in extOnly.annotations where a.kind == AstAnnotationKind.ANNOTATION) {
            extAnnoCount++
            @Expect(a.target, extendBit)
            @Expect(a.runtimeVisible, true)
        }
        @Expect(extAnnoCount, 1)

        var combAnnoCount = 0
        for (a in globalAndExt.annotations where a.kind == AstAnnotationKind.ANNOTATION) {
            combAnnoCount++
            @Expect(a.target, combinedBits)
            @Expect(a.runtimeVisible, false)
        }
        @Expect(combAnnoCount, 1)
    }

    @TestCase
    func cacheLoaderRestoresAnnoTargets2AndWildcard(): Unit {
        let (pkg, file) = makePkg("anno.cache")
        let combinedBits = (1u16 << 7) | (1u16 << 9)
        let wildBits = 0xffffu16
        let c1 = makeAnnoClass(pkg, file, "CombinedAnno", combinedBits, runtimeVisible: true)
        c1.rawMangleName = "anno.cache.CombinedAnno"
        let c2 = makeAnnoClass(pkg, file, "WildAnno", wildBits, runtimeVisible: false)
        c2.rawMangleName = "anno.cache.WildAnno"

        let services = CjoRoundTripServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let data = SerializePackageToCjoFlatBuffer(pkg, "", imports, false, OptimizationLevel.O0,
            diag: services, typeManager: services)

        // Simulate incremental reload where parsed AST decls start with target = 0.
        let (reloadPkg, reloadFile) = makePkg("anno.cache")
        let r1 = makeAnnoClass(reloadPkg, reloadFile, "CombinedAnno", 0u16, runtimeVisible: false)
        r1.rawMangleName = c1.rawMangleName
        r1.toBeCompiled = false
        let r2 = makeAnnoClass(reloadPkg, reloadFile, "WildAnno", 0u16, runtimeVisible: false)
        r2.rawMangleName = c2.rawMangleName
        r2.toBeCompiled = false
        let mangledMap = HashMap<String, Decl>()
        mangledMap[r1.rawMangleName] = r1
        mangledMap[r2.rawMangleName] = r2

        let filesByIndex = HashMap<UInt32, File>([(1u32, reloadFile)])
        let idToFile = HashMap<UInt64, File>([(reloadFile.begin.fileID, reloadFile)])
        let loader = CjoSignatureMaterializer("anno.cache", reloadPkg, filesByIndex, idToFile,
            ArrayList<Package>(), HashMap<String, PackageDecl>(), HashMap<String, HashMap<String, Decl>>(),
            services, services, deserializingCommon: false)
        loader.SetOwnedData(data)
        let _ = loader.LoadCachedTypeForPackage(reloadPkg, mangledMap)
        @Expect(r1.annotations[0].target, combinedBits)
        @Expect(r1.annotations[0].runtimeVisible, true)
        @Expect(r2.annotations[0].target, wildBits)
    }

    @TestCase
    func readCjoWithPrintErrFalseReturnsNoneOnMissingFile(): Unit {
        let services = CjoRoundTripServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let res = imports.ReadCjo("missing.pkg", "/nonexistent/missing_module.cjo", printErr: false)
        @Expect(res.isNone(), true)
        @Expect(services.GetErrorCount(), 0u64)
    }

    @TestCase
    func dependencyPackageNamesCacheKeysByIncludeMacroPkg(): Unit {
        let services = CjoRoundTripServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let normalPkg = Package("dep.normal")
        let macroPkg = Package("dep.mac")
        macroPkg.isMacroPackage = true
        imports.AddImportedPackage(normalPkg)
        imports.AddImportedPackage(macroPkg)
        imports.GetPackageInfo("dep.mac").getOrThrow().onlyUsedByMacro = true

        let appPkg = Package("app")
        let appFile = File()
        appFile.curPackage = appPkg
        let impNormal = ImportSpec()
        impNormal.content.kind = ImportKind.IMPORT_ALL
        impNormal.content.prefixPaths.add(all: ["dep", "normal"])
        let impMac = ImportSpec()
        impMac.content.kind = ImportKind.IMPORT_ALL
        impMac.content.prefixPaths.add(all: ["dep", "mac"])
        appFile.imports.add(impNormal)
        appFile.imports.add(impMac)
        appPkg.files.add(appFile)
        imports.importedPackageNameMap[impNormal] = ("dep.normal", false)
        imports.importedPackageNameMap[impMac] = ("dep.mac", true)

        let graph = DependencyGraph()
        graph.AddDependenciesForPackage(imports, appPkg)

        let withoutMacro = graph.GetAllDependencyPackageNames(imports, "app", false)
        let withMacro = graph.GetAllDependencyPackageNames(imports, "app", true)
        @Expect(withoutMacro.contains("dep.normal"), true)
        @Expect(withoutMacro.contains("dep.mac"), false)
        @Expect(withMacro.contains("dep.normal"), true)
        @Expect(withMacro.contains("dep.mac"), true)
    }

    @TestCase
    func resumeExprAndTryHandlersRoundTripInCjo(): Unit {
        let (pkg, file) = makePkg("eh.cjo")
        let i64Ty = PrimitiveTy(TypeKind.TYPE_INT64)
        let tryExpr = TryExpr()
        tryExpr.SetTy(i64Ty)
        let tryBlock = Block()
        tryBlock.SetTy(i64Ty)
        tryBlock.body.add(CreateLitConstExpr(LitConstKind.INTEGER, "1", i64Ty))
        tryExpr.tryBlock = Some(tryBlock)

        let handler = Handler()
        let cmdPat = CommandTypePattern()
        cmdPat.SetTy(i64Ty)
        let innerVar = VarPattern()
        innerVar.SetTy(i64Ty)
        let vd = VarDecl()
        vd.identifier = SrcIdentifier("e")
        vd.SetTy(i64Ty)
        vd.curFile = file
        vd.fullPackageName = pkg.fullPackageName
        innerVar.varDecl = Some(vd)
        cmdPat.pattern = Some(innerVar)
        handler.commandPattern = Some(cmdPat)
        handler.commandResultTy = Some(i64Ty)

        let resumeExpr = ResumeExpr()
        resumeExpr.SetTy(i64Ty)
        resumeExpr.withExpr = Some(CreateLitConstExpr(LitConstKind.INTEGER, "42", i64Ty))
        let hBlock = Block()
        hBlock.SetTy(i64Ty)
        hBlock.body.add(resumeExpr)
        handler.block = Some(hBlock)
        tryExpr.handlers.add(handler)

        let services = CjoRoundTripServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let writer = ASTWriter("", imports, false, OptimizationLevel.O2, saveFileWithAbsPath: false,
            diag: services, typeManager: services, serializingCommon: false, exportContent: true,
            exportForIncr: false, exportFuncBody: true)
        let data: Array<UInt8>
        let exprIdx: UInt32
        try {
            writer.PreSaveFullExportDecls(pkg)
            exprIdx = writer.SaveExpr(tryExpr)
            data = writer.AST2FB(pkg)
        } finally {
            writer.close()
        }
        @Expect(services.GetErrorCount(), 0u64)

        let loader = RoundTripLoader(pkg.fullPackageName, services)
        @Assert(loader.LoadPackageDependencies(data), true)
        let loaded = (loader.LoadFlatExpr(CjoFlatBuffer(data), exprIdx).getOrThrow() as TryExpr) ??
            throw NoneValueException("Expected TryExpr for loaded")
        @Assert(loaded.handlers.size, 1)
        @Assert(loaded.handlers[0].commandPattern.isSome(), true)
        let loadedBlock = loaded.handlers[0].block.getOrThrow()
        @Assert(loadedBlock.body.size, 1)
        let loadedResume = (loadedBlock.body[0] as ResumeExpr) ??
            throw NoneValueException("Expected ResumeExpr for loadedResume")
        let withLit = (loadedResume.withExpr.getOrThrow() as LitConstExpr) ??
            throw NoneValueException("Expected LitConstExpr for withLit")
        @Expect(withLit.stringValue, "42")
    }

    @TestCase
    func primitiveReturnTypeKindAndLocalReturnModeRoundTripInCjo(): Unit {
        let (pkg, file) = makePkg("mode.prim")
        let i64Ty = PrimitiveTy(TypeKind.TYPE_INT64)
        let holder = ClassDecl()
        holder.identifier = SrcIdentifier("Holder")
        holder.body = ClassBody()
        holder.begin = file.begin
        holder.curFile = file
        holder.fullPackageName = pkg.fullPackageName
        holder.linkage = Linkage.EXTERNAL
        holder.EnableAttr(AstAttribute.PUBLIC)
        holder.EnableAttr(AstAttribute.GLOBAL)
        let holderTy = ClassTy("Holder", holder, [])
        holder.SetTy(holderTy)
        file.decls.add(holder)

        // 1) Primitive return type: public func answer(): Int64
        let answerRetNode = PrimitiveType(TypeKind.TYPE_INT64)
        answerRetNode.SetTy(i64Ty)
        let answerBody = CreateFuncBody(ArrayList<FuncParamList>([FuncParamList()]), Some(answerRetNode), None, i64Ty)
        let answerFn = CreateFuncDecl("answer", answerBody, FuncTy([], i64Ty))
        answerFn.begin = file.begin
        answerFn.curFile = file
        answerFn.fullPackageName = pkg.fullPackageName
        answerFn.linkage = Linkage.EXTERNAL
        answerFn.EnableAttr(AstAttribute.PUBLIC)
        answerFn.EnableAttr(AstAttribute.GLOBAL)
        file.decls.add(answerFn)

        // 2) @local? return & param mode: public func id(x: Holder @local?): Holder @local?
        let param = FuncParam()
        param.identifier = SrcIdentifier("x")
        param.begin = file.begin
        param.curFile = file
        param.fullPackageName = pkg.fullPackageName
        param.SetTy(holderTy)
        param.resolvedMode = ASTMode.HALF
        let paramTypeNode = RefType()
        paramTypeNode.ref.identifier = SrcIdentifier("Holder")
        paramTypeNode.ref.target = Some(holder)
        paramTypeNode.SetTy(holderTy)
        paramTypeNode.resolvedMode = ASTMode.HALF
        param.typeNode = Some(paramTypeNode)
        let pl = FuncParamList()
        pl.params.add(param)
        let idRetNode = RefType()
        idRetNode.ref.identifier = SrcIdentifier("Holder")
        idRetNode.ref.target = Some(holder)
        idRetNode.SetTy(holderTy)
        idRetNode.resolvedMode = ASTMode.HALF
        let cfg = FuncTyConfig()
        cfg.paramModes = [ASTMode.HALF]
        cfg.retMode = ASTMode.HALF
        let idFuncTy = FuncTy([holderTy], holderTy, cfg: cfg)
        let idBody = CreateFuncBody(ArrayList<FuncParamList>([pl]), Some(idRetNode), None, holderTy)
        idBody.SetTy(idFuncTy)
        let idFn = CreateFuncDecl("id", idBody, idFuncTy)
        idFn.begin = file.begin
        idFn.curFile = file
        idFn.fullPackageName = pkg.fullPackageName
        idFn.linkage = Linkage.EXTERNAL
        idFn.EnableAttr(AstAttribute.PUBLIC)
        idFn.EnableAttr(AstAttribute.GLOBAL)
        file.decls.add(idFn)

        let services = CjoRoundTripServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let data = SerializePackageToCjoFlatBuffer(pkg, "", imports, false, OptimizationLevel.O0,
            diag: services, typeManager: services)

        let loadedPkg = Package("mode.prim")
        let exportMaps = HashMap<String, HashMap<String, Decl>>()
        let loader = CjoSignatureMaterializer("mode.prim", loadedPkg, HashMap<UInt32, File>(),
            HashMap<UInt64, File>(), ArrayList<Package>(), HashMap<String, PackageDecl>(),
            exportMaps, services, services)
        loader.Materialize(data)

        let byName = HashMap<String, Decl>()
        for ((_, d) in exportMaps["mode.prim"]) { byName[d.identifier.Val()] = d }

        let loadedAnswer = (byName["answer"] as FuncDecl) ??
            throw NoneValueException("Expected FuncDecl for loadedAnswer")
        let loadedPrim = (loadedAnswer.funcBody.getOrThrow().retType.getOrThrow() as PrimitiveType) ??
            throw NoneValueException("Expected PrimitiveType for loadedPrim")
        @Expect(loadedPrim.kind == TypeKind.TYPE_INT64, true)

        let loadedId = (byName["id"] as FuncDecl) ??
            throw NoneValueException("Expected FuncDecl for loadedId")
        let loadedIdBody = loadedId.funcBody.getOrThrow()
        @Expect(loadedIdBody.retType.getOrThrow().resolvedMode == ASTMode.HALF, true)
        let rebuiltCfg = FuncTyConfig()
        rebuiltCfg.ReadModes(loadedIdBody)
        @Expect(rebuiltCfg.retMode == ASTMode.HALF, true)
        @Assert(rebuiltCfg.paramModes.size, 1)
        @Expect(rebuiltCfg.paramModes[0] == ASTMode.HALF, true)
    }

    @TestCase
    func rejectsOutOfRangeExprPosAndCyclicNonGenericTypeInCjo(): Unit {
        let builder = FlatBufferBuilder()
        let pkgName = builder.CreateString("bad.cjo")
        // SemaTy[1] = CPointer(SemaTy[1]) -> self-referential non-generic type cycle.
        let selfArgs = builder.CreateVectorU32(ArrayList<UInt32>([1u32]))
        builder.StartTable(4)
        builder.AddU16(0, MF_TYPE_KIND_C_POINTER, defaultValue: 0u16)
        builder.AddOffset(1, selfArgs)
        let cyclicTy = builder.EndTable()
        let allTypes = builder.CreateVectorOffsets(ArrayList<FlatBufferOffset>([cyclicTy]))
        builder.StartTable(10)
        builder.AddOffset(2, pkgName)
        builder.AddOffset(7, allTypes)
        builder.Finish(builder.EndTable(), "CJOF")
        let bytes = builder.GetBufferArray()

        let services = CjoRoundTripServices()
        let loadedPkg = Package("bad.cjo")
        let loader = CjoSignatureMaterializer("bad.cjo", loadedPkg, HashMap<UInt32, File>(),
            HashMap<UInt64, File>(), ArrayList<Package>(), HashMap<String, PackageDecl>(),
            HashMap<String, HashMap<String, Decl>>(), services, services)
        loader.SetFlatPackage(CjoFlatBuffer(bytes))

        var caughtCycle = false
        try {
            let _ = loader.LoadType(1u32)
        } catch (_: IllegalStateException) {
            caughtCycle = true
        }
        @Expect(caughtCycle, true)

        var caughtExpr = false
        try {
            let _ = loader.GetFormatExprByIndex(1u32)
        } catch (_: IllegalStateException) {
            caughtExpr = true
        }
        @Expect(caughtExpr, true)

        // Position with pkgId=0, file=99 > allFileIds.size (0) must throw IllegalStateException.
        let posBytes = Array<UInt8>(20, repeat: 0u8)
        posBytes[0] = 99u8
        var caughtPos = false
        try {
            let _ = loader.LoadPos(PackageFormat_Position(posBytes, 0))
        } catch (_: IllegalStateException) {
            caughtPos = true
        }
        @Expect(caughtPos, true)
    }

    @TestCase
    func headerLoaderRequiresCjoIdentifier(): Unit {
        func build(identifier: String): Array<UInt8> {
            let builder = FlatBufferBuilder()
            let version = builder.CreateString(CANGJIE_VERSION)
            let name = builder.CreateString("ident")
            let depInfo = builder.CreateString("dep-info")
            builder.StartTable(17)
            builder.AddOffset(0, version)
            builder.AddStruct(1, ArrayList<UInt8>([CJO_MAJOR_VERSION, CJO_MINOR_VERSION, CJO_PATCH_VERSION]), 1)
            builder.AddOffset(2, name)
            builder.AddOffset(3, depInfo)
            builder.Finish(builder.EndTable(), identifier)
            return builder.GetBufferArray()
        }
        let diag = DiagnosticEngine()
        @Expect(ASTLoader(build("CJOF"), "ident", diag).LoadPackageDepInfo(), "dep-info")
        @Expect(ASTLoader(build("CJOF"), "ident", diag).LoadExportHashes().isNone())
        @Expect(diag.GetErrorCount(), 0u64)
        // The same 2.3 header with another identifier is structurally valid, but not a cjo file.
        @Expect(ASTLoader(build("XXXX"), "ident", diag).LoadPackageDepInfo(), "")
        @Expect(diag.GetErrorCount(), 1u64)
        @Expect(HasCjoIdentifier([0u8, 0u8, 0u8, 0u8, 67u8, 74u8]), false)
    }
}
