package cjcj::sema

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::basic.{
    DiagHandlerKind, DiagKindRefactor, Diagnostic, DiagnosticBuilder, DiagnosticEngine, DiagnosticHandler,
    SourceManager
}
import cjcj::modules.{SemaCjoManager, SemaImportManager}

internal class BuiltinDiagRecorder <: DiagnosticHandler {
    public let kinds = ArrayList<DiagKindRefactor>()

    public init(diag: DiagnosticEngine) {
        super(diag, DiagHandlerKind.LSP_HANDLER)
    }

    public override func HandleDiagnose(diagnostic: Diagnostic): Unit {
        kinds.add(diagnostic.rKind)
        diag.IncreaseErrorCount(diagnostic.diagCategory)
    }
}

private class BuiltinStubCjoManager <: SemaCjoManager {
    public func GetPackageNameByImport(importSpec: ImportSpec): String {
        let _ = importSpec
        return ""
    }
    public func GetPackageMembers(fullPackageName: String): HashMap<String, ArrayList<Decl>> {
        let _ = fullPackageName
        return HashMap<String, ArrayList<Decl>>()
    }
    public func AddGeneratedDeclToDeclMap(decl: Decl): Unit {
        let _ = decl
    }
}

internal class BuiltinStubImportManager <: SemaImportManager {
    private let diag: DiagnosticEngine
    private let coreDecls = HashMap<String, Decl>()
    private let cjo = BuiltinStubCjoManager()

    public init(diag: DiagnosticEngine) {
        this.diag = diag
    }

    public func RegisterCoreDecl(name: String, decl: Decl): Unit {
        coreDecls[name] = decl
    }

    public func GetDiagnosticEngine(): DiagnosticEngine { return diag }
    public func ExportDeclsWithContent(saveFileWithAbsPath: Bool, pkg: Package): Unit {
        let _ = saveFileWithAbsPath
        let _ = pkg
    }
    public func GetCjoManager(): SemaCjoManager { return cjo }
    public func GetAllImportedPackages(includeMacroPkg: Bool): ArrayList<PackageDecl> {
        let _ = includeMacroPkg
        return ArrayList<PackageDecl>()
    }
    public func GetPackageDecl(fullPackageName: String): Option<PackageDecl> {
        let _ = fullPackageName
        return None
    }
    public func GetPackage(fullPackageName: String): Option<Package> {
        let _ = fullPackageName
        return None
    }
    public func GetDepPkgCjoPaths(): HashMap<String, String> { return HashMap<String, String>() }
    public func GetImportedDecl<T>(fullPackageName: String, name: String): Option<T> where T <: Decl {
        let _ = fullPackageName
        let _ = name
        return None
    }
    public func GetAstDecl<T>(name: String): Option<T> where T <: Decl {
        let _ = name
        return None
    }
    public func GetCoreDecl<T>(name: String): Option<T> where T <: Decl {
        if (let Some(decl) <- coreDecls.get(name)) {
            return decl as T
        }
        return None
    }
    public func GetSyncDecl(name: String): Option<Decl> {
        let _ = name
        return None
    }
    public func GetImportedPackageDecl(node: Node, packageName: String): (Option<PackageDecl>, Bool) {
        let _ = node
        let _ = packageName
        return (None, false)
    }
    public func GetAllImportedDecls(file: File): ArrayList<Decl> {
        let _ = file
        return ArrayList<Decl>()
    }
    public func GetUsedMacroDecls(file: File): HashMap<String, ArrayList<Decl>> {
        let _ = file
        return HashMap<String, ArrayList<Decl>>()
    }
    public func GetImportedDeclsByName(file: File, name: String): ArrayList<Decl> {
        let _ = file
        let _ = name
        return ArrayList<Decl>()
    }
    public func GetPackageMembersByName(pkg: Package, name: String): ArrayList<Decl> {
        let _ = pkg
        let _ = name
        return ArrayList<Decl>()
    }
    public func GetImportsOfDecl(fullPackageName: String): HashMap<Decl, ArrayList<ImportSpec>> {
        let _ = fullPackageName
        return HashMap<Decl, ArrayList<ImportSpec>>()
    }
    public func IsExtendAccessible(file: File, ed: ExtendDecl, builder: Option<DiagnosticBuilder>): Bool {
        let _ = file
        let _ = ed
        let _ = builder
        return true
    }
    public func IsExtendMemberAccessible(file: File, member: Decl, baseTy: Ty,
        builder: Option<DiagnosticBuilder>): Bool {
        let _ = file
        let _ = member
        let _ = baseTy
        let _ = builder
        return true
    }
}

private func MakeDiagSetup(): (DiagnosticEngine, BuiltinDiagRecorder, UInt64) {
    let sm = SourceManager()
    let fileID = sm.AddSource("builtin_test.cj", "let x = RawArray<Int64>(1, repeat: 2)\n")
    let diag = DiagnosticEngine()
    diag.SetSourceManager(sm)
    let recorder = BuiltinDiagRecorder(diag)
    diag.RegisterHandler(recorder)
    return (diag, recorder, fileID)
}

private func MakeStubImportManager(tm: TypeManager, diag: DiagnosticEngine): (BuiltinStubImportManager, InterfaceDecl, FuncDecl, FuncDecl) {
    let im = BuiltinStubImportManager(diag)

    let collectionDecl = InterfaceDecl()
    collectionDecl.identifier = SrcIdentifier("Collection")
    let tParam = GenericParamDecl()
    tParam.identifier = SrcIdentifier("T")
    let tTy = tm.GetGenericsTy(tParam)
    tParam.SetTy(tTy)
    let generic = Generic()
    generic.typeParameters.add(tParam)
    collectionDecl.generic = generic
    let colTy = tm.GetInterfaceTy(collectionDecl, [tTy])
    collectionDecl.SetTy(colTy)
    im.RegisterCoreDecl("Collection", collectionDecl)

    let initByFunc = FuncDecl()
    initByFunc.identifier = SrcIdentifier("arrayInitByFunction")
    initByFunc.SetTy(tm.GetFunctionTy([], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)))
    im.RegisterCoreDecl("arrayInitByFunction", initByFunc)

    let initByCol = FuncDecl()
    initByCol.identifier = SrcIdentifier("arrayInitByCollection")
    initByCol.SetTy(tm.GetFunctionTy([], TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)))
    im.RegisterCoreDecl("arrayInitByCollection", initByCol)

    return (im, collectionDecl, initByFunc, initByCol)
}

private func MakeArg(fileID: UInt64, col: Int64, ty: Ty, name!: String = ""): FuncArg {
    let expr = LitConstExpr(LitConstKind.INTEGER, "1")
    expr.begin = Position(fileID, 1, col)
    expr.end = Position(fileID, 1, col + 1)
    expr.SetTy(ty)
    let arg = FuncArg()
    arg.expr = expr
    arg.begin = Position(fileID, 1, col)
    arg.end = Position(fileID, 1, col + 1)
    arg.SetTy(ty)
    if (!name.isEmpty()) {
        arg.name = SrcIdentifier(name, name, Position(fileID, 1, col), Position(fileID, 1, col + name.size), false)
    }
    return arg
}

private func MakeArrayExpr(fileID: UInt64, arrayTy: Ty, args: Array<FuncArg>): ArrayExpr {
    let ae = ArrayExpr()
    ae.begin = Position(fileID, 1, 9)
    ae.end = Position(fileID, 1, 24)
    let typeNode = Type()
    typeNode.begin = Position(fileID, 1, 9)
    typeNode.end = Position(fileID, 1, 17)
    typeNode.SetTy(arrayTy)
    ae.typeNode = typeNode
    ae.SetTy(arrayTy)
    for (arg in args) {
        ae.args.add(arg)
    }
    return ae
}

@Test
class TypeCheckBuiltinExprTest {
    @TestCase
    func chkArrayArgsEmitsNamedArgumentErrors(): Unit {
        let int64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let tm = TypeManager()
        let arrTy = tm.GetArrayTy(int64Ty, 1u64)

        // Site 1: first arg cannot be named
        let (diag1, rec1, fid1) = MakeDiagSetup()
        let ae1 = MakeArrayExpr(fid1, arrTy, [MakeArg(fid1, 10, int64Ty, name: "size")])
        @Expect(ChkArrayArgs(ae1, diag: Some(diag1)), false)
        @Assert(rec1.kinds.size, 1)
        @Expect(rec1.kinds[0] == DiagKindRefactor.sema_array_first_arg_cannot_be_named)

        // Site 2: second arg cannot be named when initFunc is present (lambda form)
        let (diag2, rec2, fid2) = MakeDiagSetup()
        let ae2 = MakeArrayExpr(fid2, arrTy, [
            MakeArg(fid2, 10, int64Ty),
            MakeArg(fid2, 14, int64Ty, name: "init")
        ])
        ae2.initFunc = Some(FuncDecl())
        @Expect(ChkArrayArgs(ae2, diag: Some(diag2)), false)
        @Assert(rec2.kinds.size, 1)
        @Expect(rec2.kinds[0] == DiagKindRefactor.sema_array_second_arg_cannot_be_named)

        // Site 3: second arg must be named 'repeat' when initFunc is None (element repeat form)
        let (diag3, rec3, fid3) = MakeDiagSetup()
        let ae3 = MakeArrayExpr(fid3, arrTy, [
            MakeArg(fid3, 10, int64Ty),
            MakeArg(fid3, 14, int64Ty, name: "item")
        ])
        @Expect(ChkArrayArgs(ae3, diag: Some(diag3)), false)
        @Assert(rec3.kinds.size, 1)
        @Expect(rec3.kinds[0] == DiagKindRefactor.sema_array_second_wrong_named_arg)

        // Positive control: valid repeat arg emits 0 diagnostics
        let (diagOk, recOk, fidOk) = MakeDiagSetup()
        let aeOk = MakeArrayExpr(fidOk, arrTy, [
            MakeArg(fidOk, 10, int64Ty),
            MakeArg(fidOk, 14, int64Ty, name: "repeat")
        ])
        @Expect(ChkArrayArgs(aeOk, diag: Some(diagOk)), true)
        @Expect(recOk.kinds.isEmpty())
    }

    @TestCase
    func chkSizedArrayElementEmitsErrorAndRollsBackSpeculativeConstraints(): Unit {
        let tm = TypeManager()
        let int64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let arrTy = tm.GetArrayTy(int64Ty, 1u64)

        // Site 4: neither element nor (Int64)->T matches
        let (diag, rec, fid) = MakeDiagSetup()
        let ae = MakeArrayExpr(fid, arrTy, [
            MakeArg(fid, 10, int64Ty),
            MakeArg(fid, 14, boolTy)
        ])
        let ok = ChkSizedArrayElement(tm, int64Ty, ae, { expectedTy: Ty, arg: FuncArg =>
            tm.IsSubtype(arg.GetTy().getOrThrow(), expectedTy)
        }, diag)
        @Expect(ok, false)
        @Assert(rec.kinds.size, 1)
        @Expect(rec.kinds[0] == DiagKindRefactor.sema_array_expression_type_error)

        // Constraint rollback + zero-diag positive case for lambda form (Int64)->Int64
        let (diag2, rec2, fid2) = MakeDiagSetup()
        let fnTy = tm.GetFunctionTy([int64Ty], int64Ty)
        let ae2 = MakeArrayExpr(fid2, arrTy, [
            MakeArg(fid2, 10, int64Ty),
            MakeArg(fid2, 14, fnTy)
        ])
        let tv = tm.AllocTyVar()
        let bounds = tm.constraints.GetOrCreate(tv)
        let beforeLbs = bounds.lbs.values.size
        let ok2 = ChkSizedArrayElement(tm, int64Ty, ae2, { expectedTy: Ty, arg: FuncArg =>
            if (!expectedTy.IsFunc()) {
                // Simulate speculative constraint inserted while probing element form before failure.
                tm.constraints.GetOrCreate(tv).lbs.Add(boolTy)
                return false
            }
            return tm.IsSubtype(arg.GetTy().getOrThrow(), expectedTy)
        }, diag2)
        @Expect(ok2, true)
        @Expect(rec2.kinds.isEmpty())
        @Expect(bounds.lbs.values.size, beforeLbs)
    }

    @TestCase
    func chkSizedArrayElementChecksUnnamedLambdaAsInitializerFunction(): Unit {
        let tm = TypeManager()
        let int64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let cstringTy = TypeManager.GetCStringTy()
        let arrTy = tm.GetArrayTy(cstringTy, 1u64)
        let (diag, rec, fid) = MakeDiagSetup()
        let lambda = LambdaExpr()
        let lambdaArg = FuncArg()
        lambdaArg.expr = Some(lambda)
        let ae = MakeArrayExpr(fid, arrTy, [MakeArg(fid, 10, int64Ty), lambdaArg])
        let checked = ArrayList<Ty>()
        @Expect(ChkSizedArrayElement(tm, cstringTy, ae, { expectedTy: Ty, _: FuncArg =>
            checked.add(expectedTy)
            true
        }, diag), true)
        @Expect(checked.size, 1)
        @Assert(checked[0].IsFunc())
        @Expect(rec.kinds.isEmpty())
    }

    @TestCase
    func chkSizedArrayWithoutElemTyEmitsAllThreeErrorPaths(): Unit {
        let tm = TypeManager()
        let int64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let invalidArrTy = tm.GetArrayTy(TypeManager.GetInvalidTy(), 1u64)
        let targetArrTy = tm.GetArrayTy(int64Ty, 1u64)

        // Site 5: unnamed second arg is not a function
        let (diag1, rec1, fid1) = MakeDiagSetup()
        let ae1 = MakeArrayExpr(fid1, invalidArrTy, [
            MakeArg(fid1, 10, int64Ty),
            MakeArg(fid1, 14, boolTy)
        ])
        let ok1 = ChkSizedArrayWithoutElemTy(tm, TypeManager.GetInvalidTy(), ae1,
            { _: Ty, _: FuncArg => false }, { a: FuncArg => a.GetTy().getOrThrow() }, diag1)
        @Expect(ok1, false)
        @Assert(rec1.kinds.size, 1)
        @Expect(rec1.kinds[0] == DiagKindRefactor.sema_array_expression_type_error)

        // Site 6: lambda parameter type is not Int64
        let (diag2, rec2, fid2) = MakeDiagSetup()
        let badLambdaTy = tm.GetFunctionTy([boolTy], int64Ty)
        let ae2 = MakeArrayExpr(fid2, invalidArrTy, [
            MakeArg(fid2, 10, int64Ty),
            MakeArg(fid2, 14, badLambdaTy)
        ])
        let ok2 = ChkSizedArrayWithoutElemTy(tm, TypeManager.GetInvalidTy(), ae2,
            { _: Ty, _: FuncArg => false }, { a: FuncArg => a.GetTy().getOrThrow() }, diag2)
        @Expect(ok2, false)
        @Assert(rec2.kinds.size, 1)
        @Expect(rec2.kinds[0] == DiagKindRefactor.sema_array_expression_param_type_error)

        // Site 7: concrete Array target with mismatched element arg
        let (diag3, rec3, fid3) = MakeDiagSetup()
        let ae3 = MakeArrayExpr(fid3, invalidArrTy, [
            MakeArg(fid3, 10, int64Ty),
            MakeArg(fid3, 14, boolTy, name: "repeat")
        ])
        let ok3 = ChkSizedArrayWithoutElemTy(tm, targetArrTy, ae3,
            { expectedTy: Ty, arg: FuncArg => tm.IsSubtype(arg.GetTy().getOrThrow(), expectedTy) },
            { a: FuncArg => a.GetTy().getOrThrow() }, diag3)
        @Expect(ok3, false)
        @Assert(rec3.kinds.size, 1)
        @Expect(rec3.kinds[0] == DiagKindRefactor.sema_array_element_type_error)
    }

    @TestCase
    func chkSizedArrayExprAndSingleArgAndArityEmitAllRemainingErrors(): Unit {
        let tm = TypeManager()
        let int64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)
        let boolTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_BOOLEAN)
        let arrIntTy = tm.GetArrayTy(int64Ty, 1u64)
        let arrInvalidTy = tm.GetArrayTy(TypeManager.GetInvalidTy(), 1u64)

        // Site 8: size arg is not Int64
        let (diag8, rec8, fid8) = MakeDiagSetup()
        let (im8, _, _, _) = MakeStubImportManager(tm, diag8)
        let ae8 = MakeArrayExpr(fid8, arrIntTy, [
            MakeArg(fid8, 10, boolTy),
            MakeArg(fid8, 14, int64Ty, name: "repeat")
        ])
        @Expect(ChkSizedArrayExpr(tm, TypeManager.GetInvalidTy(), ae8, im8,
            { expectedTy: Ty, arg: FuncArg => tm.IsSubtype(arg.GetTy().getOrThrow(), expectedTy) },
            { a: FuncArg => a.GetTy().getOrThrow() }, { _: FuncDecl => true }, diag8), false)
        @Assert(rec8.kinds.size, 1)
        @Expect(rec8.kinds[0] == DiagKindRefactor.sema_array_size_type_error)

        // Site 9: single arg without elem ty, invalid arg type
        let (diag9, rec9, fid9) = MakeDiagSetup()
        let (im9, _, _, _) = MakeStubImportManager(tm, diag9)
        let ae9 = MakeArrayExpr(fid9, arrInvalidTy, [
            MakeArg(fid9, 10, TypeManager.GetInvalidTy())
        ])
        @Expect(ChkSingeArgArrayWithoutElemTy(tm, TypeManager.GetInvalidTy(), ae9, im9,
            { _: FuncArg => TypeManager.GetInvalidTy() }, { _: FuncDecl => true }, diag9), false)
        @Assert(rec9.kinds.size, 1)
        @Expect(rec9.kinds[0] == DiagKindRefactor.sema_array_single_element_type_error)

        // Site 10: single arg without elem ty, arg does not inherit Collection
        let (diag10, rec10, fid10) = MakeDiagSetup()
        let (im10, _, _, _) = MakeStubImportManager(tm, diag10)
        let ae10 = MakeArrayExpr(fid10, arrInvalidTy, [
            MakeArg(fid10, 10, boolTy)
        ])
        @Expect(ChkSingeArgArrayWithoutElemTy(tm, TypeManager.GetInvalidTy(), ae10, im10,
            { a: FuncArg => a.GetTy().getOrThrow() }, { _: FuncDecl => true }, diag10), false)
        @Assert(rec10.kinds.size, 1)
        @Expect(rec10.kinds[0] == DiagKindRefactor.sema_array_single_element_type_error)

        // Site 11: single arg with elem ty, arg fails Collection<T> check
        let (diag11, rec11, fid11) = MakeDiagSetup()
        let (im11, _, _, _) = MakeStubImportManager(tm, diag11)
        let ae11 = MakeArrayExpr(fid11, arrIntTy, [
            MakeArg(fid11, 10, boolTy)
        ])
        @Expect(ChkSingeArgArrayExpr(tm, TypeManager.GetInvalidTy(), ae11, im11,
            { _: Ty, _: FuncArg => false }, { a: FuncArg => a.GetTy().getOrThrow() },
            { _: FuncDecl => true }, diag11), false)
        @Assert(rec11.kinds.size, 1)
        @Expect(rec11.kinds[0] == DiagKindRefactor.sema_array_single_element_type_error)

        // Site 12: ChkArrayExpr with > 2 arguments
        let (diag12, rec12, fid12) = MakeDiagSetup()
        let (im12, _, _, _) = MakeStubImportManager(tm, diag12)
        let ae12 = MakeArrayExpr(fid12, arrIntTy, [
            MakeArg(fid12, 10, int64Ty),
            MakeArg(fid12, 13, int64Ty),
            MakeArg(fid12, 16, int64Ty)
        ])
        @Expect(ChkArrayExpr(tm, arrIntTy, ae12, im12,
            { _: Ty, _: FuncArg => true }, { t: Type => t.GetTy().getOrThrow() },
            { a: FuncArg => a.GetTy().getOrThrow() }, { _: FuncDecl => true }, diag12), false)
        @Assert(rec12.kinds.size, 1)
        @Expect(rec12.kinds[0] == DiagKindRefactor.sema_array_too_much_argument)

        // Site 13: SynArrayExpr with 0 args and unknown element type
        let (diag13, rec13, fid13) = MakeDiagSetup()
        let (im13, _, _, _) = MakeStubImportManager(tm, diag13)
        let ae13 = MakeArrayExpr(fid13, arrInvalidTy, [])
        let syn13 = SynArrayExpr(tm, ae13, im13,
            { _: Ty, _: FuncArg => true }, { t: Type => t.GetTy().getOrThrow() },
            { a: FuncArg => a.GetTy().getOrThrow() }, { _: FuncDecl => true }, diag13)
        @Expect(syn13.IsInvalid(), true)
        @Assert(rec13.kinds.size, 1)
        @Expect(rec13.kinds[0] == DiagKindRefactor.sema_empty_arrayLit_type_undefined)

        // Site 14: SynArrayExpr with > 2 arguments
        let (diag14, rec14, fid14) = MakeDiagSetup()
        let (im14, _, _, _) = MakeStubImportManager(tm, diag14)
        let ae14 = MakeArrayExpr(fid14, arrIntTy, [
            MakeArg(fid14, 10, int64Ty),
            MakeArg(fid14, 13, int64Ty),
            MakeArg(fid14, 16, int64Ty)
        ])
        let syn14 = SynArrayExpr(tm, ae14, im14,
            { _: Ty, _: FuncArg => true }, { t: Type => t.GetTy().getOrThrow() },
            { a: FuncArg => a.GetTy().getOrThrow() }, { _: FuncDecl => true }, diag14)
        @Expect(syn14.IsInvalid(), true)
        @Assert(rec14.kinds.size, 1)
        @Expect(rec14.kinds[0] == DiagKindRefactor.sema_array_too_much_argument)
    }
}
