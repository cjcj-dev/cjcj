package cjcj::modules

import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::basic.{DiagCategory, DiagKindRefactor, DiagnosticEngine, SourceManager}
import cjcj::option.{GlobalOptions, OptimizationLevel}
import std.collection.{ArrayList, HashMap}
import std.fs.{Directory, remove}
import std.fs.File as DiskFile
import std.unittest.*
import std.unittest.testmacro.*

// Keep this writer fixture independent of frontend and CJPM's workspace-wide mock mode.
private class WriterTestServices <: CjoDiagnostics & CjoTypeManager {
    public func GetErrorCount(): UInt64 { return 0 }
    public func ObtainsAliasType(_: Option<Node>): Option<Ty> { return None }
    public func GetFunctionTy(params: Array<Ty>, ret: Ty, cfg!: FuncTyConfig): FuncTy {
        return FuncTy(params, ret, cfg: cfg)
    }

    private func unexpected(): Nothing { throw IllegalStateException("unexpected CJO service call") }
    public func AsBasicDiagnosticEngine(): DiagnosticEngine { unexpected() }
    public func GetSourceManager(): SourceManager { unexpected() }
    public func Diagnose(_: DiagCategory, _: Position, _: String): Unit { unexpected() }
    public func DiagnoseWithoutLocation(_: DiagCategory, _: String): Unit { unexpected() }
    public func DiagnoseRefactor(_: DiagKindRefactor, _: Position, arguments!: Array<String>): Unit {
        let _ = arguments
        unexpected()
    }
    public func NewWriterTypes(): CjoTypeManager { unexpected() }
    public func AddArkTSImports(_: ArrayList<Package>, _: GlobalOptions, _: DiagnosticEngine,
        _: Option<SourceManager>, _: (String) -> Bool): Unit { unexpected() }
    public func GetInvalidTy(): InvalidTy { unexpected() }
    public func GetCStringTy(): CStringTy { unexpected() }
    public func GetPrimitiveTy(_: TypeKind): PrimitiveTy { unexpected() }
    public func GetGenericsTy(_: GenericParamDecl): GenericsTy { unexpected() }
    public func GetEnumTy(_: EnumDecl, typeArgs!: Array<Ty>): EnumTy {
        let _ = typeArgs
        unexpected()
    }
    public func GetStructTy(_: StructDecl, _: Array<Ty>): StructTy { unexpected() }
    public func GetTupleTy(_: Array<Ty>, isClosureTy!: Bool): TupleTy {
        let _ = isClosureTy
        unexpected()
    }
    public func GetArrayTy(_: Ty, _: UInt64): ArrayTy { unexpected() }
    public func GetVArrayTy(_: Ty, _: Int64): VArrayTy { unexpected() }
    public func GetPointerTy(_: Ty): PointerTy { unexpected() }
    public func GetClassTy(decl: ClassDecl, typeArgs: Array<Ty>): ClassTy {
        return ClassTy(decl.identifier.Val(), decl, typeArgs)
    }
    public func GetClassThisTy(_: ClassDecl, _: Array<Ty>): ClassThisTy { unexpected() }
    public func GetInterfaceTy(_: InterfaceDecl, _: Array<Ty>): InterfaceTy { unexpected() }
    public func GetTypeAliasTy(_: TypeAliasDecl, _: Array<Ty>): TypeAliasTy { unexpected() }
    public func SubstituteTypeAliasInTy(_: Ty): Ty { unexpected() }
    public func PairIsOverrideOrImpl(_: Decl, _: Decl): Bool { unexpected() }
    public func GetExtendDeclByMember(_: Decl, _: Ty): Option<ExtendDecl> { unexpected() }
    public func Clear(): Unit { unexpected() }
    public func ClearMapCache(): Unit { unexpected() }
}

@Test
class CjoDeclWriterTest {
    @TestCase
    func attributeWordsOnlyTrimTrailingZeroes(): Unit {
        let services = WriterTestServices()
        let imports = ImportManager(services, services, GlobalOptions())
        try (writer = ASTWriter("", imports, false, OptimizationLevel.O2, saveFileWithAbsPath: false,
            diag: services, typeManager: services, serializingCommon: false, exportContent: true,
            exportForIncr: false, exportFuncBody: true)) {
            let attrs = AttributePack()
            @Expect(writer.SaveAttributes(attrs).isEmpty())
            attrs.SetAttr(AstAttribute.GLOBAL, true)
            @Expect(writer.SaveAttributes(attrs).toArray(), [16u64])
            attrs.SetAttr(AstAttribute.JS_ASYNC, true)
            @Expect(writer.SaveAttributes(attrs).toArray(), [16u64, 1u64 << 44u64])
            attrs.SetAttr(AstAttribute.GLOBAL, false)
            @Expect(writer.SaveAttributes(attrs).toArray(), [0u64, 1u64 << 44u64])
        }
    }

    private func MakePackage(): Package {
        let pkg = Package("java.lang")
        let file = File()
        file.filePath = "Array.cj"
        file.begin = Position(7, 1, 1)
        file.curPackage = pkg
        pkg.files.add(file)
        return pkg
    }

    @TestCase
    func SaveInlineGenericWithSynthesizedParamAndAnnotation(): Unit {
        let pkg = MakePackage()
        let ty = PrimitiveTy(TypeKind.TYPE_INT64)
        let body = CreateFuncBody(ArrayList<FuncParamList>([FuncParamList()]), None, None, ty)
        let fn = CreateFuncDecl("size", body, FuncTy([], ty))
        fn.EnableAttr(AstAttribute.GLOBAL)
        fn.EnableAttr(AstAttribute.GENERIC)
        fn.isInline = true
        fn.curFile = pkg.files[0]
        fn.fullPackageName = pkg.fullPackageName
        let param = GenericParamDecl()
        param.identifier = SrcIdentifier("T")
        param.outerDecl = fn
        param.SetTy(GenericsTy("T", param))
        let generic = Generic()
        generic.typeParameters.add(param)
        body.generic = generic
        let annotation = Annotation()
        annotation.kind = AstAnnotationKind.JAVA
        annotation.args.add(CreateFuncArg(CreateLitConstExpr(LitConstKind.INTEGER, "1", ty)))
        fn.annotations.add(annotation)

        // Exercise registration independently of the pre-save walk that fills in curFile.
        let services = WriterTestServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let writer = ASTWriter("", imports, false, OptimizationLevel.O2, saveFileWithAbsPath: false,
            diag: services, typeManager: services, serializingCommon: false, exportContent: true,
            exportForIncr: false, exportFuncBody: true)
        try {
            writer.PreSaveFullExportDecls(pkg)
            let _ = writer.GetDeclIndex(fn)
            let data = writer.AST2FB(pkg)
            let reader = CjoFlatBuffer(data)
            let decls = reader.VectorField(reader.RootTable(), Int64(MF_PACKAGE_VT_ALLDECLS))
            @Assert(reader.VectorLength(decls), 2)
            let child = reader.VectorOffsetElement(decls, 1)
            @Expect(PackageFormat_Decl(data, child).GetKind(), MF_DECL_KIND_GENERIC_PARAM_DECL)
            let begin = PackageFormat_Position(data, reader.TableField(child, Int64(MF_DECL_VT_BEGIN)))
            @Expect(begin.GetPkgId(), 1u32)
            @Expect(begin.GetFile(), 0u32)
            let exprs = reader.VectorField(reader.RootTable(), Int64(MF_PACKAGE_VT_ALLEXPRS))
            @Assert(reader.VectorLength(exprs), 1)
            let expr = reader.VectorOffsetElement(exprs, 0)
            let arg = PackageFormat_Position(data, reader.TableField(expr, Int64(MF_EXPR_VT_BEGIN)))
            @Expect(arg.GetPkgId(), 1u32)
            @Expect(arg.GetFile(), 0u32)
        } finally {
            writer.close()
        }
    }

    @TestCase
    func PreSaveInlineConstructorWithSynthesizedParam(): Unit {
        CheckInlineConstructor(Position(), 1u32, 0u32)
    }

    @TestCase
    func PreSaveInlineConstructorWithRegisteredFileAndSynthesizedParam(): Unit {
        CheckInlineConstructor(Position(7, 1, 1), 0u32, 1u32)
    }

    @TestCase
    func SyntheticParamsAB(): Unit { CheckOwners(false, false) }

    @TestCase
    func SyntheticParamsBA(): Unit { CheckOwners(true, false) }

    @TestCase
    func RegisteredParams(): Unit {
        CheckOwners(false, true)
        CheckOwners(true, true)
    }

    private func CheckOwners(reverse: Bool, registered: Bool): Unit {
        let pkg = Package("java.lang")
        let names = if (reverse) { ["B", "A"] } else { ["A", "B"] }
        for (name in names) {
            let file = File()
            file.filePath = name + ".cj"
            file.begin = if (name == "A") { Position(7, 1, 1) } else { Position(8, 1, 1) }
            file.curPackage = pkg
            pkg.files.add(file)
            AddConstructor(pkg, file, file.begin, name, registered)
        }
        let services = WriterTestServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let data = SerializePackageToCjoFlatBuffer(pkg, "", imports, false, OptimizationLevel.O2,
            diag: services, typeManager: services)
        let reader = CjoFlatBuffer(data)
        let decls = reader.VectorField(reader.RootTable(), Int64(MF_PACKAGE_VT_ALLDECLS))
        let seen = ArrayList<String>()
        for (i in 0..reader.VectorLength(decls)) {
            let decl = reader.VectorOffsetElement(decls, i)
            if (PackageFormat_Decl(data, decl).GetKind() != MF_DECL_KIND_FUNC_PARAM) { continue }
            let name = reader.StringField(decl, Int64(MF_DECL_VT_IDENTIFIER))
            seen.add(name)
            let begin = PackageFormat_Position(data, reader.TableField(decl, Int64(MF_DECL_VT_BEGIN)))
            let owner = if (name == "$ref" + names[0]) { 0u32 } else { 1u32 }
            if (registered) {
                @Expect(begin.GetPkgId(), 0u32)
                @Expect(begin.GetFile(), owner + 1u32)
            } else {
                @Expect(begin.GetPkgId(), 1u32)
                @Expect(begin.GetFile(), owner)
            }
        }
        @Expect(seen.toArray(), ["$ref" + names[0], "$ref" + names[1]])
    }

    private func AddConstructor(pkg: Package, file: File, ctorBegin: Position, name: String, registered: Bool): Unit {

        let mirror = ClassDecl()
        mirror.identifier = SrcIdentifier("JArray" + name)
        mirror.body = ClassBody()
        mirror.begin = file.begin
        mirror.curFile = file
        mirror.fullPackageName = pkg.fullPackageName
        mirror.linkage = Linkage.EXTERNAL
        let mirrorTy = ClassTy("JArray" + name, mirror, [])
        mirror.SetTy(mirrorTy)
        file.decls.add(mirror)

        // Only the constructor starts with a curFile.
        let ty = PrimitiveTy(TypeKind.TYPE_INT64)
        let param = CreateFuncParam("$ref" + name, None, None, ty)
        if (registered) { param.begin = file.begin }
        let params = CreateFuncParamList(ArrayList<FuncParam>([param]), None)
        let body = CreateFuncBody(ArrayList<FuncParamList>([params]), None, None, mirrorTy)
        let signature = FuncTy([ty], mirrorTy)
        let ctor = CreateFuncDecl("init", body, signature)
        ctor.begin = ctorBegin
        ctor.EnableAttr(AstAttribute.CONSTRUCTOR)
        ctor.outerDecl = mirror
        ctor.linkage = Linkage.EXTERNAL
        ctor.isInline = true
        ctor.curFile = file
        ctor.fullPackageName = pkg.fullPackageName
        mirror.GetMemberDecls().add(ctor)
    }

    private func CheckInlineConstructor(ctorBegin: Position, ctorPkg: UInt32, ctorFile: UInt32): Unit {
        let pkg = MakePackage()
        AddConstructor(pkg, pkg.files[0], ctorBegin, "", false)

        let services = WriterTestServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let data = SerializePackageToCjoFlatBuffer(pkg, "", imports, false, OptimizationLevel.O2,
            diag: services, typeManager: services)
        let reader = CjoFlatBuffer(data)
        let decls = reader.VectorField(reader.RootTable(), Int64(MF_PACKAGE_VT_ALLDECLS))
        let kinds = ArrayList<UInt16>()
        for (i in 0..reader.VectorLength(decls)) {
            let decl = reader.VectorOffsetElement(decls, i)
            let kind = PackageFormat_Decl(data, decl).GetKind()
            if (kind != MF_DECL_KIND_FUNC_DECL && kind != MF_DECL_KIND_FUNC_PARAM) { continue }
            kinds.add(kind)
            let begin = PackageFormat_Position(data, reader.TableField(decl, Int64(MF_DECL_VT_BEGIN)))
            if (kind == MF_DECL_KIND_FUNC_DECL) {
                @Expect(begin.GetPkgId(), ctorPkg)
                @Expect(begin.GetFile(), ctorFile)
            } else {
                @Expect(begin.GetPkgId(), 1u32)
                @Expect(begin.GetFile(), 0u32)
            }
        }
        @Expect(kinds.toArray(), [MF_DECL_KIND_FUNC_DECL, MF_DECL_KIND_FUNC_PARAM])
    }
}

@Test
class CjoPathCacheTest {
    @TestCase
    func LookupsIncludingMissesLastUntilTheNextResolution(): Unit {
        let services = WriterTestServices()
        let options = GlobalOptions()
        let imports = ImportManager(services, services, options)
        let root = Directory.createTemp("/tmp")
        try {
            let file = root.join("cached.cjo")
            options.importPaths.add(root.toString())
            imports.UpdateSearchPath("")

            @Expect(imports.FindCjoPath("cached"), "")
            DiskFile.create(file).close()
            @Expect(imports.FindCjoPath("cached"), "")
            @Expect(imports.ResolveImportedPackages(ArrayList<Package>()))
            let found = imports.FindCjoPath("cached")
            @Expect(found.endsWith("cached.cjo"))

            remove(file)
            @Expect(imports.FindCjoPath("cached"), found)
            imports.UpdateSearchPath("")
            @Expect(imports.FindCjoPath("cached"), "")
        } finally {
            remove(root, recursive: true)
        }
    }

    @TestCase
    func MutatingSearchPathAndClearForReBuildIndexInvalidateCache(): Unit {
        let services = WriterTestServices()
        let options = GlobalOptions()
        let imports = ImportManager(services, services, options)
        let root = Directory.createTemp("/tmp")
        try {
            let file = root.join("cached.cjo")
            DiskFile.create(file).close()

            @Expect(imports.FindCjoPath("cached"), "")
            imports.GetSearchPath().add(root.toString())
            let found = imports.FindCjoPath("cached")
            @Expect(found.endsWith("cached.cjo"))

            remove(file)
            @Expect(imports.FindCjoPath("cached"), found)
            imports.ClearForReBuildIndex()
            @Expect(imports.FindCjoPath("cached"), "")
        } finally {
            remove(root, recursive: true)
        }
    }
}

@Test
class CjoFuncBodyAlwaysFlagTest {
    private func MakeFunc(name: String, file: File, pkgName: String, ty: Ty): FuncDecl {
        let block = Block()
        block.SetTy(ty)
        block.begin = file.begin
        let body = CreateFuncBody(ArrayList<FuncParamList>([FuncParamList()]), None, Some(block), ty)
        body.SetTy(FuncTy([], ty))
        let fn = CreateFuncDecl(name, body, FuncTy([], ty))
        fn.begin = file.begin
        fn.curFile = file
        fn.fullPackageName = pkgName
        fn.linkage = Linkage.EXTERNAL
        fn.EnableAttr(AstAttribute.PUBLIC)
        fn.EnableAttr(AstAttribute.GLOBAL)
        return fn
    }

    private func InlineHashes(value: String, reverse: Bool): CjoExportHashes {
        let pkg = Package("hashprobe")
        let file = File()
        file.filePath = "probe.cj"
        file.begin = Position(7, 1, 1)
        file.curPackage = pkg
        pkg.files.add(file)
        let ty = PrimitiveTy(TypeKind.TYPE_INT64)
        let names = if (reverse) { ["second", "first"] } else { ["first", "second"] }
        for (name in names) {
            let fn = MakeFunc(name, file, pkg.fullPackageName, ty)
            fn.isInline = true
            let literal = if (name == "first") { value } else { "9" }
            fn.funcBody.getOrThrow().body.getOrThrow().body.add(CreateLitConstExpr(LitConstKind.INTEGER, literal, ty))
            file.decls.add(fn)
        }
        let services = WriterTestServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let bytes = SerializePackageToCjoFlatBuffer(pkg, "deps", imports, false, OptimizationLevel.O2,
            diag: services, typeManager: services)
        let loader = ASTLoader(bytes, pkg.fullPackageName, DiagnosticEngine())
        @Expect(loader.LoadPackageDepInfo(), "deps")
        return loader.LoadExportHashes().getOrThrow()
    }

    @TestCase
    func cacheRestorationRechecksExportedBodiesAndLocalConstants(): Unit {
        let pkg = Package("cached")
        let file = File()
        file.filePath = "source.cj"
        file.begin = Position(7, 1, 1)
        file.curPackage = pkg
        pkg.files.add(file)
        let ty = PrimitiveTy(TypeKind.TYPE_INT64)
        let decls = HashMap<String, Decl>()
        for (name in ["exported", "localConst", "ordinary"]) {
            let fn = MakeFunc(name, file, pkg.fullPackageName, ty)
            fn.rawMangleName = name
            fn.isConst = name == "exported"
            if (name == "localConst") {
                let local = VarDecl()
                local.isConst = true
                local.SetTy(ty)
                fn.funcBody.getOrThrow().body.getOrThrow().body.add(local)
            }
            file.decls.add(fn)
            decls[name] = fn
        }
        let services = CjoRoundTripServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let data = SerializePackageToCjoFlatBuffer(pkg, "", imports, false, OptimizationLevel.O0,
            diag: services, typeManager: services)
        for (decl in decls.values()) { decl.toBeCompiled = false }
        let loader = CjoSignatureMaterializer(pkg.fullPackageName, pkg, HashMap<UInt32, File>([(1u32, file)]),
            HashMap<UInt64, File>([(file.begin.fileID, file)]), ArrayList<Package>(), HashMap<String, PackageDecl>(),
            HashMap<String, HashMap<String, Decl>>(), services, services, deserializingCommon: false)
        loader.SetOwnedData(data)
        let _ = loader.LoadCachedTypeForPackage(pkg, decls)
        @Expect(decls["exported"].toBeCompiled)
        @Expect(decls["localConst"].toBeCompiled)
        @Expect(!decls["ordinary"].toBeCompiled)
    }

    @TestCase
    func InlineBodiesAreHashedWithoutPrecomputedDeclHashes(): Unit {
        let first = InlineHashes("1", false)
        let reordered = InlineHashes("1", true)
        @Expect(first.signatureHash, reordered.signatureHash)
        @Expect(first.exportBodyHash, reordered.exportBodyHash)
        let changed = InlineHashes("2", false)
        @Expect(first.signatureHash, changed.signatureHash)
        @Expect(first.exportBodyHash != changed.exportBodyHash)
    }

    private func ReadAlwaysAndBodyIdx(data: Array<UInt8>): HashMap<String, (Bool, UInt32)> {
        let reader = CjoFlatBuffer(data)
        let decls = reader.VectorField(reader.RootTable(), Int64(MF_PACKAGE_VT_ALLDECLS))
        let out = HashMap<String, (Bool, UInt32)>()
        for (i in 0..reader.VectorLength(decls)) {
            let declTable = reader.VectorOffsetElement(decls, i)
            if (PackageFormat_Decl(data, declTable).GetKind() != MF_DECL_KIND_FUNC_DECL) { continue }
            let name = reader.StringField(declTable, Int64(MF_DECL_VT_IDENTIFIER))
            let infoTable = reader.OffsetField(declTable, Int64(MF_DECL_VT_INFO))
            let bodyTable = reader.OffsetField(infoTable, Int64(MF_FUNC_INFO_VT_FUNCBODY))
            let bodyIdx = reader.U32Field(bodyTable, Int64(MF_FUNC_BODY_VT_BODY), 0u32)
            let always = reader.U8Field(bodyTable, Int64(MF_FUNC_BODY_VT_ALWAYS), 0u8) != 0u8
            out[name] = (always, bodyIdx)
        }
        return out
    }

    @TestCase
    func DirectDefaultHelperImportRequiresLegacyProducer(): Unit {
        let pkg = Package("helpers")
        let file = File()
        file.filePath = "helpers.cj"
        file.begin = Position(7, 1, 1)
        file.curPackage = pkg
        pkg.files.add(file)
        let ty = PrimitiveTy(TypeKind.TYPE_INT64)
        let owner = MakeFunc("owner", file, pkg.fullPackageName, ty)
        owner.isInline = true
        file.decls.add(owner)
        let helper = MakeFunc("helper", file, pkg.fullPackageName, ty)
        helper.ownerFunc = owner
        helper.EnableAttr(AstAttribute.HAS_INITIAL)
        helper.isInline = true
        let param = CreateFuncParam("x", None, None, ty)
        param.begin = file.begin
        param.curFile = file
        param.fullPackageName = pkg.fullPackageName
        param.desugarDecl = helper
        owner.funcBody.getOrThrow().paramLists[0].params.add(param)

        let services = CjoRoundTripServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let data = SerializePackageToCjoFlatBuffer(pkg, "", imports, false, OptimizationLevel.O2,
            diag: services, typeManager: services)
        let (always, bodyIdx) = ReadAlwaysAndBodyIdx(data)["helper"]
        @Assert(!always && bodyIdx != 0u32)
        let reader = CjoFlatBuffer(data)
        let decls = reader.VectorField(reader.RootTable(), Int64(MF_PACKAGE_VT_ALLDECLS))
        var wire = 0u32
        for (i in 0..reader.VectorLength(decls)) {
            let table = reader.VectorOffsetElement(decls, i)
            if (reader.StringField(table, Int64(MF_DECL_VT_IDENTIFIER)) == "helper") { wire = UInt32(i + 1) }
        }
        @Assert(wire != 0u32)

        // Change only the producer string, leaving the ABI and body flags identical.
        let pos = reader.OffsetField(reader.RootTable(), Int64(MF_PACKAGE_VT_VERSION))
        @Assert(reader.StringAt(pos).size >= 5)
        for ((producer, expected) in [("0.0.6", true), ("0.0.7", false), ("", false)]) {
            for (i in 0..4) { data[pos + i] = 0u8 }
            data[pos] = UInt8(producer.size)
            for (i in 0..producer.size) { data[pos + 4 + i] = producer[i] }
            data[pos + 4 + producer.size] = 0u8
            @Assert(reader.StringAt(pos), producer)
            let loader = CjoSignatureMaterializer("helpers", Package("helpers"), HashMap<UInt32, File>(),
                HashMap<UInt64, File>(), ArrayList<Package>(), HashMap<String, PackageDecl>(),
                HashMap<String, HashMap<String, Decl>>(), services, services, canInline: false)
            @Assert(loader.LoadPackageDependencies(data))
            let decl = loader.MaterializeDeclByWireIndex(wire).getOrThrow()
            let body = (decl as FuncDecl).getOrThrow().funcBody.getOrThrow()
            @Assert(body.hasSerializedBody && decl.TestAttr(AstAttribute.HAS_INITIAL))
            @Expect(body.body.isSome(), expected)
            @Expect(decl.TestAttr(AstAttribute.SRC_IMPORTED), expected)
        }
    }

    @TestCase
    func WriterPersistsAlwaysOnlyForRequiredFunctionBodies(): Unit {
        let pkg = Package("std.core")
        let file = File()
        file.filePath = "sample.cj"
        file.begin = Position(7, 1, 1)
        file.curPackage = pkg
        pkg.files.add(file)
        let intTy = PrimitiveTy(TypeKind.TYPE_INT64)

        // 1. const func -> always = true
        let constFn = MakeFunc("constFn", file, pkg.fullPackageName, intTy)
        constFn.isConst = true
        file.decls.add(constFn)

        // 2. const func default-param desugar -> always = true
        let constDesugar = MakeFunc("constDesugar", file, pkg.fullPackageName, intTy)
        constDesugar.ownerFunc = Some(constFn)
        constDesugar.EnableAttr(AstAttribute.HAS_INITIAL)
        constDesugar.isInline = true
        let constParam = CreateFuncParam("x", None, None, intTy)
        constParam.begin = file.begin
        constParam.curFile = file
        constParam.fullPackageName = pkg.fullPackageName
        constParam.desugarDecl = Some(constDesugar)
        constFn.funcBody.getOrThrow().paramLists[0].params.add(constParam)

        // 3. pure auto-inline func -> always = false, bodyIdx != 0
        let inlineOnly = MakeFunc("inlineOnly", file, pkg.fullPackageName, intTy)
        inlineOnly.isInline = true
        file.decls.add(inlineOnly)

        // 4. pure auto-inline default-param desugar -> always = false, bodyIdx != 0
        let inlineDesugar = MakeFunc("inlineDesugar", file, pkg.fullPackageName, intTy)
        inlineDesugar.ownerFunc = Some(inlineOnly)
        inlineDesugar.EnableAttr(AstAttribute.HAS_INITIAL)
        inlineDesugar.isInline = true
        let inlineParam = CreateFuncParam("y", None, None, intTy)
        inlineParam.begin = file.begin
        inlineParam.curFile = file
        inlineParam.fullPackageName = pkg.fullPackageName
        inlineParam.desugarDecl = Some(inlineDesugar)
        inlineOnly.funcBody.getOrThrow().paramLists[0].params.add(inlineParam)

        // 5. ordinary @Frozen func (non-const, non-CPointer, non-mock) -> always = false, bodyIdx != 0
        let frozenOnly = MakeFunc("frozenOnly", file, pkg.fullPackageName, intTy)
        frozenOnly.isFrozen = true
        file.decls.add(frozenOnly)

        // 6. @Frozen with CONTAINS_MOCK_CREATION_CALL -> always = true
        let frozenMock = MakeFunc("frozenMock", file, pkg.fullPackageName, intTy)
        frozenMock.isFrozen = true
        frozenMock.EnableAttr(AstAttribute.CONTAINS_MOCK_CREATION_CALL)
        file.decls.add(frozenMock)

        // 7. interface DEFAULT method -> always = true
        let iface = InterfaceDecl()
        iface.identifier = SrcIdentifier("Iface")
        iface.body = InterfaceBody()
        iface.begin = file.begin
        iface.curFile = file
        iface.fullPackageName = pkg.fullPackageName
        iface.linkage = Linkage.EXTERNAL
        iface.EnableAttr(AstAttribute.PUBLIC)
        iface.SetTy(InterfaceTy("Iface", iface, []))
        let defaultMethod = MakeFunc("defaultMethod", file, pkg.fullPackageName, intTy)
        defaultMethod.DisableAttr(AstAttribute.GLOBAL)
        defaultMethod.EnableAttr(AstAttribute.DEFAULT)
        defaultMethod.outerDecl = iface
        iface.GetMemberDecls().add(defaultMethod)
        file.decls.add(iface)

        // 8. std.core extend CPointer @Frozen member -> always = true
        let ext = ExtendDecl()
        ext.identifier = SrcIdentifier("")
        ext.begin = file.begin
        ext.curFile = file
        ext.fullPackageName = pkg.fullPackageName
        ext.linkage = Linkage.EXTERNAL
        ext.EnableAttr(AstAttribute.PUBLIC)
        let ptrTy = PointerTy(intTy)
        let extType = RefType()
        extType.SetTy(ptrTy)
        ext.extendedType = Some(extType)
        ext.SetTy(ptrTy)
        let ptrRead = MakeFunc("ptrRead", file, pkg.fullPackageName, intTy)
        ptrRead.DisableAttr(AstAttribute.GLOBAL)
        ptrRead.isFrozen = true
        ptrRead.outerDecl = ext
        ext.members.add(ptrRead)
        file.decls.add(ext)

        let services = WriterTestServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let data = SerializePackageToCjoFlatBuffer(pkg, "", imports, false, OptimizationLevel.O2,
            diag: services, typeManager: services)
        let flags = ReadAlwaysAndBodyIdx(data)

        for (name in ["constFn", "constDesugar", "frozenMock", "defaultMethod", "ptrRead"]) {
            let (always, bodyIdx) = flags.get(name).getOrThrow()
            @Expect(bodyIdx != 0u32, true)
            @Expect(always, true)
        }
        for (name in ["inlineOnly", "inlineDesugar", "frozenOnly"]) {
            let (always, bodyIdx) = flags.get(name).getOrThrow()
            @Expect(bodyIdx != 0u32, true)
            @Expect(always, false)
        }
    }
}

class CjoRoundTripServices <: CjoDiagnostics & CjoTypeManager {
    private let sm = SourceManager()
    private let invalid = InvalidTy()

    public func GetErrorCount(): UInt64 { return 0 }
    public func ObtainsAliasType(_: Option<Node>): Option<Ty> { return None }
    public func GetFunctionTy(params: Array<Ty>, ret: Ty, cfg!: FuncTyConfig): FuncTy {
        return FuncTy(params, ret, cfg: cfg)
    }
    public func GetSourceManager(): SourceManager { return sm }
    public func GetInvalidTy(): InvalidTy { return invalid }
    public func GetPrimitiveTy(kind: TypeKind): PrimitiveTy { return PrimitiveTy(kind) }
    public func GetStructTy(decl: StructDecl, typeArgs: Array<Ty>): StructTy {
        return StructTy(decl.identifier.Val(), decl, typeArgs)
    }

    private func unexpected(): Nothing { throw IllegalStateException("unexpected CJO service call") }
    public func AsBasicDiagnosticEngine(): DiagnosticEngine { unexpected() }
    public func Diagnose(_: DiagCategory, _: Position, _: String): Unit { unexpected() }
    public func DiagnoseWithoutLocation(_: DiagCategory, _: String): Unit { unexpected() }
    public func DiagnoseRefactor(_: DiagKindRefactor, _: Position, arguments!: Array<String>): Unit {
        let _ = arguments
        unexpected()
    }
    public func NewWriterTypes(): CjoTypeManager { unexpected() }
    public func AddArkTSImports(_: ArrayList<Package>, _: GlobalOptions, _: DiagnosticEngine,
        _: Option<SourceManager>, _: (String) -> Bool): Unit { unexpected() }
    public func GetCStringTy(): CStringTy { unexpected() }
    public func GetGenericsTy(_: GenericParamDecl): GenericsTy { unexpected() }
    public func GetEnumTy(_: EnumDecl, typeArgs!: Array<Ty>): EnumTy {
        let _ = typeArgs
        unexpected()
    }
    public func GetTupleTy(_: Array<Ty>, isClosureTy!: Bool): TupleTy {
        let _ = isClosureTy
        unexpected()
    }
    public func GetArrayTy(_: Ty, _: UInt64): ArrayTy { unexpected() }
    public func GetVArrayTy(_: Ty, _: Int64): VArrayTy { unexpected() }
    public func GetPointerTy(_: Ty): PointerTy { unexpected() }
    public func GetClassTy(decl: ClassDecl, typeArgs: Array<Ty>): ClassTy {
        return ClassTy(decl.identifier.Val(), decl, typeArgs)
    }
    public func GetClassThisTy(_: ClassDecl, _: Array<Ty>): ClassThisTy { unexpected() }
    public func GetInterfaceTy(_: InterfaceDecl, _: Array<Ty>): InterfaceTy { unexpected() }
    public func GetTypeAliasTy(_: TypeAliasDecl, _: Array<Ty>): TypeAliasTy { unexpected() }
    public func SubstituteTypeAliasInTy(_: Ty): Ty { unexpected() }
    public func PairIsOverrideOrImpl(_: Decl, _: Decl): Bool { unexpected() }
    public func GetExtendDeclByMember(_: Decl, _: Ty): Option<ExtendDecl> { unexpected() }
    public func Clear(): Unit { unexpected() }
    public func ClearMapCache(): Unit { unexpected() }
}

@Test
class CjoCLayoutAnnotationRoundTripTest {
    private func AddCStruct(pkg: Package, file: File, name: String, args: Array<FuncArg>): StructDecl {
        let decl = StructDecl()
        decl.identifier = SrcIdentifier(name)
        decl.body = StructBody()
        decl.begin = file.begin
        decl.curFile = file
        decl.fullPackageName = pkg.fullPackageName
        decl.linkage = Linkage.EXTERNAL
        decl.EnableAttr(AstAttribute.PUBLIC)
        decl.EnableAttr(AstAttribute.GLOBAL)
        decl.EnableAttr(AstAttribute.C)
        decl.SetTy(StructTy(name, decl, []))

        let anno = Annotation()
        anno.identifier = SrcIdentifier("C")
        anno.kind = AstAnnotationKind.C
        for (arg in args) {
            anno.args.add(arg)
        }
        decl.annotations.add(anno)
        file.decls.add(decl)
        return decl
    }

    private func MakeIntLayoutArg(name: String, value: String): FuncArg {
        let arg = FuncArg()
        arg.name = SrcIdentifier(name)
        arg.expr = CreateLitConstExpr(LitConstKind.INTEGER, value)
        return arg
    }

    private func MakeBareLayoutArg(flag: String): FuncArg {
        let arg = FuncArg()
        let refExpr = RefExpr()
        refExpr.ref.identifier = SrcIdentifier(flag)
        arg.expr = refExpr
        return arg
    }

    private func DescribeArgs(decl: Decl): Array<String> {
        let out = ArrayList<String>()
        for (anno in decl.annotations) {
            if (anno.kind != AstAnnotationKind.C) { continue }
            for (arg in anno.args) {
                let expr = arg.expr.getOrThrow()
                let value = if (let Some(lit) <- (expr as LitConstExpr)) {
                    "lit:${lit.stringValue}"
                } else if (let Some(re) <- (expr as RefExpr)) {
                    "ref:${re.ref.identifier.Val()}"
                } else {
                    "other"
                }
                out.add("${arg.name.Val()}=${value}")
            }
        }
        return out.toArray()
    }

    @TestCase
    func RoundTripsCLayoutArgsWhileKeepingPlainCOmissionBackwardCompatible(): Unit {
        let pkg = Package("ffi.layout")
        let file = File()
        file.filePath = "layout.cj"
        file.begin = Position(11, 1, 1)
        file.curPackage = pkg
        pkg.files.add(file)

        let _ = AddCStruct(pkg, file, "PlainC", [])
        let _ = AddCStruct(pkg, file, "PackedBare", [MakeBareLayoutArg("packed")])
        let _ = AddCStruct(pkg, file, "PackedTwo", [MakeIntLayoutArg("packed", "2")])
        let _ = AddCStruct(pkg, file, "Aligned64", [MakeIntLayoutArg("align", "64")])
        let _ = AddCStruct(pkg, file, "Aligned64Packed", [
            MakeIntLayoutArg("align", "64"),
            MakeBareLayoutArg("packed")
        ])
        let _ = AddCStruct(pkg, file, "Aligned64Packed2", [
            MakeIntLayoutArg("align", "64"),
            MakeIntLayoutArg("packed", "2")
        ])

        let services = CjoRoundTripServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let data = SerializePackageToCjoFlatBuffer(pkg, "", imports, false, OptimizationLevel.O2,
            diag: services, typeManager: services)

        // Verify wire-level backward compatibility: PlainC emits 0 Anno entries, while layout-bearing @C emits MF_ANNO_KIND_C.
        let reader = CjoFlatBuffer(data)
        @Expect(reader.VerifyPackageBuffer(), true)
        let decls = reader.VectorField(reader.RootTable(), Int64(MF_PACKAGE_VT_ALLDECLS))
        let wireAnnoCounts = HashMap<String, Int64>()
        for (i in 0..reader.VectorLength(decls)) {
            let declTable = reader.VectorOffsetElement(decls, i)
            if (PackageFormat_Decl(data, declTable).GetKind() != MF_DECL_KIND_STRUCT_DECL) { continue }
            let name = reader.StringField(declTable, Int64(MF_DECL_VT_IDENTIFIER))
            let annos = reader.VectorField(declTable, Int64(MF_DECL_VT_ANNOTATIONS))
            let count = if (annos < 0) { 0 } else { reader.VectorLength(annos) }
            wireAnnoCounts[name] = count
            if (count > 0) {
                let annoTable = reader.VectorOffsetElement(annos, 0)
                @Expect(reader.U16Field(annoTable, Int64(MF_ANNO_VT_KIND), 0u16), MF_ANNO_KIND_C)
            }
        }
        @Expect(wireAnnoCounts["PlainC"], 0)
        @Expect(wireAnnoCounts["PackedBare"], 1)
        @Expect(wireAnnoCounts["PackedTwo"], 1)
        @Expect(wireAnnoCounts["Aligned64"], 1)
        @Expect(wireAnnoCounts["Aligned64Packed"], 1)
        @Expect(wireAnnoCounts["Aligned64Packed2"], 1)

        // Full CJO deserialization round-trip via CjoSignatureMaterializer.
        let loadedPkg = Package("ffi.layout")
        let exportMaps = HashMap<String, HashMap<String, Decl>>()
        let loader = CjoSignatureMaterializer("ffi.layout", loadedPkg, HashMap<UInt32, File>(),
            HashMap<UInt64, File>(), ArrayList<Package>(), HashMap<String, PackageDecl>(),
            exportMaps, services, services)
        loader.Materialize(data)

        let exports = HashMap<String, Decl>()
        for ((_, decl) in exportMaps["ffi.layout"]) {
            exports[decl.identifier.Val()] = decl
        }
        @Expect(exports.size, 6)
        @Expect(exports["PlainC"].TestAttr(AstAttribute.C), true)
        @Expect(DescribeArgs(exports["PlainC"]), Array<String>())

        @Expect(exports["PackedBare"].TestAttr(AstAttribute.C), true)
        @Expect(DescribeArgs(exports["PackedBare"]), ["=ref:packed"])

        @Expect(exports["PackedTwo"].TestAttr(AstAttribute.C), true)
        @Expect(DescribeArgs(exports["PackedTwo"]), ["packed=lit:2"])

        @Expect(exports["Aligned64"].TestAttr(AstAttribute.C), true)
        @Expect(DescribeArgs(exports["Aligned64"]), ["align=lit:64"])

        @Expect(exports["Aligned64Packed"].TestAttr(AstAttribute.C), true)
        @Expect(DescribeArgs(exports["Aligned64Packed"]), ["align=lit:64", "=ref:packed"])

        @Expect(exports["Aligned64Packed2"].TestAttr(AstAttribute.C), true)
        @Expect(DescribeArgs(exports["Aligned64Packed2"]), ["align=lit:64", "packed=lit:2"])
    }

    @TestCase
    func NormalizesBacktickEscapedCLayoutArgNamesAndHexLiterals(): Unit {
        let pkg = Package("ffi.layout.raw")
        let file = File()
        file.filePath = "layout_raw.cj"
        file.begin = Position(12, 1, 1)
        file.curPackage = pkg
        pkg.files.add(file)

        let rawAlign = MakeIntLayoutArg("align", "0x40")
        rawAlign.name.SetRaw(true)
        let rawPacked = MakeBareLayoutArg("packed")
        if (let Some(re) <- (rawPacked.expr.getOrThrow() as RefExpr)) {
            re.ref.identifier.SetRaw(true)
        }
        let _ = AddCStruct(pkg, file, "RawAlignedHexPacked", [rawAlign, rawPacked])

        let services = CjoRoundTripServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let data = SerializePackageToCjoFlatBuffer(pkg, "", imports, false, OptimizationLevel.O0,
            diag: services, typeManager: services)

        let loadedPkg = Package("ffi.layout.raw")
        let exportMaps = HashMap<String, HashMap<String, Decl>>()
        let loader = CjoSignatureMaterializer("ffi.layout.raw", loadedPkg, HashMap<UInt32, File>(),
            HashMap<UInt64, File>(), ArrayList<Package>(), HashMap<String, PackageDecl>(),
            exportMaps, services, services)
        loader.Materialize(data)

        let exports = HashMap<String, Decl>()
        for ((_, decl) in exportMaps["ffi.layout.raw"]) {
            exports[decl.identifier.Val()] = decl
        }
        @Expect(exports.size, 1)
        @Expect(exports["RawAlignedHexPacked"].TestAttr(AstAttribute.C), true)
        @Expect(DescribeArgs(exports["RawAlignedHexPacked"]), ["align=lit:0x40", "=ref:packed"])
    }
}
