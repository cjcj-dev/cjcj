package cjcj::modules

import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::basic.{DiagCategory, DiagKindRefactor, DiagnosticEngine, SourceManager}
import cjcj::option.{GlobalOptions, OptimizationLevel}
import std.collection.ArrayList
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
    public func GetClassTy(_: ClassDecl, _: Array<Ty>): ClassTy { unexpected() }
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
