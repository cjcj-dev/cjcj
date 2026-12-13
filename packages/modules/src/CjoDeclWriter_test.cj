package cjcj::modules

import cjcj::ast.*
import cjcj::ast.Attribute as AstAttribute
import cjcj::basic.{DiagCategory, DiagKindRefactor, DiagnosticEngine, SourceManager}
import cjcj::option.{GlobalOptions, OptimizationLevel}
import std.collection.ArrayList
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
    @TestCase
    func PreSaveInlineConstructorWithSynthesizedParam(): Unit {
        let pkg = Package("java.lang")
        let file = File()
        file.filePath = "Array.cj"
        file.begin = Position(7, 1, 1)
        file.curPackage = pkg
        pkg.files.add(file)

        let mirror = ClassDecl()
        mirror.identifier = SrcIdentifier("JArray")
        mirror.body = ClassBody()
        mirror.begin = file.begin
        mirror.curFile = file
        mirror.fullPackageName = pkg.fullPackageName
        mirror.linkage = Linkage.EXTERNAL
        let mirrorTy = ClassTy("JArray", mirror, [])
        mirror.SetTy(mirrorTy)
        file.decls.add(mirror)

        // Java mirror stubs share a synthetic position. Only the constructor has a file.
        let ty = PrimitiveTy(TypeKind.TYPE_INT64)
        let param = CreateFuncParam("$ref", None, None, ty)
        let params = CreateFuncParamList(ArrayList<FuncParam>([param]), None)
        let body = CreateFuncBody(ArrayList<FuncParamList>([params]), None, None, mirrorTy)
        let signature = FuncTy([ty], mirrorTy)
        let ctor = CreateFuncDecl("init", body, signature)
        ctor.EnableAttr(AstAttribute.CONSTRUCTOR)
        ctor.outerDecl = mirror
        ctor.linkage = Linkage.EXTERNAL
        ctor.isInline = true
        ctor.curFile = file
        ctor.fullPackageName = pkg.fullPackageName
        mirror.GetMemberDecls().add(ctor)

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
            @Expect(begin.GetPkgId(), 1u32)
            @Expect(begin.GetFile(), 0u32)
        }
        @Expect(kinds.toArray(), [MF_DECL_KIND_FUNC_DECL, MF_DECL_KIND_FUNC_PARAM])
    }
}
