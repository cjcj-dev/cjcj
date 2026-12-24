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
