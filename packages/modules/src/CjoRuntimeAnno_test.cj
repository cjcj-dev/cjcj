package cjcj::modules

import cjcj::ast.*
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::basic.{DiagCategory, DiagKindRefactor, DiagnosticEngine, SourceManager}
import cjcj::flatbuffers.VerifierTemplate
import cjcj::option.{GlobalOptions, OptimizationLevel}
import std.collection.{ArrayList, HashMap}
import std.unittest.*
import std.unittest.testmacro.*

private class RuntimeAnnoTestServices <: CjoDiagnostics & CjoTypeManager {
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
class CjoRuntimeAnnoTest {
    private func AddRuntimeAnno(fn: FuncDecl, kind: AstAnnotationKind, name: String): Unit {
        let anno = Annotation()
        anno.kind = kind
        anno.identifier = Identifier(name)
        fn.annotations.add(anno)
    }

    private func MakeExportedFunc(name: String, file: File, pkgName: String, ty: Ty): FuncDecl {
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

    private func ReadRuntimeAnnoBits(pkg: Package): HashMap<String, UInt8> {
        let services = RuntimeAnnoTestServices()
        let imports = ImportManager(services, services, GlobalOptions())
        let data = SerializePackageToCjoFlatBuffer(pkg, "", imports, false, OptimizationLevel.O2,
            diag: services, typeManager: services)

        let reader = CjoFlatBuffer(data)
        let verifier = VerifierTemplate(data)
        let decls = reader.VectorField(reader.RootTable(), Int64(MF_PACKAGE_VT_ALLDECLS))
        let bitsByName = HashMap<String, UInt8>()
        for (i in 0..reader.VectorLength(decls)) {
            let declTable = reader.VectorOffsetElement(decls, i)
            if (PackageFormat_Decl(data, declTable).GetKind() != MF_DECL_KIND_FUNC_DECL) { continue }
            let name = reader.StringField(declTable, Int64(MF_DECL_VT_IDENTIFIER))
            let infoTable = reader.OffsetField(declTable, Int64(MF_DECL_VT_INFO))
            @Expect(PackageFormat_FuncInfo(data, infoTable).Verify(verifier), true)
            bitsByName[name] = reader.U8Field(infoTable, 20, 0u8)
        }
        return bitsByName
    }

    // Adds `struct <name>Owner { var field: fieldTy = initializer }` whose generated constructor is called <name>.
    private func AddDefaultInitStruct(name: String, file: File, pkgName: String, fieldTy: Ty, initializer: Expr): Unit {
        let owner = StructDecl()
        owner.identifier = SrcIdentifier("${name}Owner")
        let ownerBody = StructBody()
        owner.body = ownerBody
        owner.begin = file.begin
        owner.curFile = file
        owner.fullPackageName = pkgName
        owner.linkage = Linkage.EXTERNAL
        owner.EnableAttr(AstAttribute.PUBLIC)
        owner.EnableAttr(AstAttribute.GLOBAL)
        let ownerTy = StructTy("${name}Owner", owner, [])
        owner.SetTy(ownerTy)

        let field = CreateVarDecl("${name}Field", Some(initializer), None)
        field.SetTy(fieldTy)
        field.begin = file.begin
        field.curFile = file
        field.fullPackageName = pkgName
        field.outerDecl = owner
        field.EnableAttr(AstAttribute.PUBLIC)
        ownerBody.decls.add(field)

        let ctor = MakeExportedFunc(name, file, pkgName, ownerTy)
        ctor.DisableAttr(AstAttribute.GLOBAL)
        ctor.EnableAttr(AstAttribute.CONSTRUCTOR)
        ctor.EnableAttr(AstAttribute.COMPILER_ADD)
        ctor.outerDecl = owner
        ownerBody.decls.add(ctor)
        file.decls.add(owner)
    }

    private func CallValue(name: String, args: Array<FuncArg>, ty: Ty, kind: CallKind): CallExpr {
        let callee = CreateVarDecl(name)
        callee.SetTy(FuncTy([], ty))
        let call = CreateCallExpr(CreateRefExpr(callee), ArrayList<FuncArg>(args), None, Some(ty), kind)
        call.SetTy(ty)
        return call
    }

    @TestCase
    func funcInfoSerializesAndVerifiesRuntimeAnnotationBitmask(): Unit {
        let pkg = Package("rt.probe")
        let file = File()
        file.filePath = "rt.cj"
        file.begin = Position(1, 1, 1)
        file.curPackage = pkg
        pkg.files.add(file)
        let intTy = PrimitiveTy(TypeKind.TYPE_INT64)

        let plain = MakeExportedFunc("plainFn", file, pkg.fullPackageName, intTy)
        file.decls.add(plain)

        let noHeap = MakeExportedFunc("noHeapFn", file, pkg.fullPackageName, intTy)
        AddRuntimeAnno(noHeap, AstAnnotationKind.NO_HEAP_ALLOC, "NoHeapAlloc")
        file.decls.add(noHeap)

        let noWB = MakeExportedFunc("noWBFn", file, pkg.fullPackageName, intTy)
        AddRuntimeAnno(noWB, AstAnnotationKind.NO_WRITE_BARRIER, "NoWriteBarrier")
        file.decls.add(noWB)

        let noWBRec = MakeExportedFunc("noWBRecFn", file, pkg.fullPackageName, intTy)
        AddRuntimeAnno(noWBRec, AstAnnotationKind.NO_WRITE_BARRIER_REC, "NoWriteBarrierRec")
        file.decls.add(noWBRec)

        let allAnnos = MakeExportedFunc("allRuntimeAnnosFn", file, pkg.fullPackageName, intTy)
        AddRuntimeAnno(allAnnos, AstAnnotationKind.NO_HEAP_ALLOC, "NoHeapAlloc")
        AddRuntimeAnno(allAnnos, AstAnnotationKind.NO_WRITE_BARRIER, "NoWriteBarrier")
        AddRuntimeAnno(allAnnos, AstAnnotationKind.NO_WRITE_BARRIER_REC, "NoWriteBarrierRec")
        AddRuntimeAnno(allAnnos, AstAnnotationKind.NO_STACK_GROW, "NoStackGrow")
        AddRuntimeAnno(allAnnos, AstAnnotationKind.SYSTEM_STACK, "SystemStack")
        file.decls.add(allAnnos)

        let bitsByName = ReadRuntimeAnnoBits(pkg)

        @Expect(bitsByName.get("plainFn"), Some(0x00u8))
        @Expect(bitsByName.get("noHeapFn"), Some(0x01u8))
        @Expect(bitsByName.get("noWBFn"), Some(0x02u8))
        @Expect(bitsByName.get("noWBRecFn"), Some(0x04u8))
        @Expect(bitsByName.get("allRuntimeAnnosFn"), Some(0x1Fu8))
    }

    @TestCase
    func defaultInitThroughFunctionValueIsNotExportedAsAllocationFree(): Unit {
        let pkg = Package("rt.init")
        let file = File()
        file.filePath = "init.cj"
        file.begin = Position(1, 1, 1)
        file.curPackage = pkg
        pkg.files.add(file)
        let intTy = PrimitiveTy(TypeKind.TYPE_INT64)
        let pointerTy = PointerTy(intTy)
        let arrayTy = VArrayTy(intTy, 4)
        let one = { =>
            let literal = CreateLitConstExpr(LitConstKind.INTEGER, "1")
            literal.SetTy(intTy)
            CreateFuncArg(literal)
        }

        // Sema lowers the builtin constructors to a PointerExpr or an ArrayExpr.
        let nullPointer = CallValue("CPointer", [], pointerTy, CallKind.CALL_INVALID)
        let pointerExpr = PointerExpr()
        pointerExpr.SetTy(pointerTy)
        nullPointer.desugarExpr = pointerExpr
        AddDefaultInitStruct("builtinPointer", file, pkg.fullPackageName, pointerTy, nullPointer)
        let filled = CallValue("VArray", [one()], arrayTy, CallKind.CALL_INVALID)
        let arrayExpr = ArrayExpr()
        arrayExpr.SetTy(arrayTy)
        filled.desugarExpr = arrayExpr
        AddDefaultInitStruct("builtinArray", file, pkg.fullPackageName, arrayTy, filled)

        // A call through a function value has no resolved function either, but its body is unknown.
        AddDefaultInitStruct("closurePointer", file, pkg.fullPackageName, pointerTy,
            CallValue("makePointer", [], pointerTy, CallKind.CALL_FUNCTION_PTR))
        AddDefaultInitStruct("closureArray", file, pkg.fullPackageName, arrayTy,
            CallValue("makeArray", [one()], arrayTy, CallKind.CALL_FUNCTION_PTR))

        let bitsByName = ReadRuntimeAnnoBits(pkg)
        @Expect(bitsByName.get("builtinPointer"), Some(0x05u8))
        @Expect(bitsByName.get("builtinArray"), Some(0x05u8))
        @Expect(bitsByName.get("closurePointer"), Some(0x00u8))
        @Expect(bitsByName.get("closureArray"), Some(0x00u8))
    }
}
