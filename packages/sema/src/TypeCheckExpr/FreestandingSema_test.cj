package cjcj::sema.TypeCheckExpr

import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::ast.*
import cjcj::basic.{
    DiagCategory, DiagHandlerKind, DiagKindRefactor, Diagnostic, DiagnosticEngine, DiagnosticHandler, Position,
    SourceManager
}
import cjcj::modules.{CjoDiagnostics, CjoTypeManager, ImportManager}
import cjcj::option.{GlobalOptions as OptionGlobalOptions, OutputMode}
import cjcj::parse.Parser
import cjcj::sema.*
import cjcj::sema.Desugar.DesugarBeforeTypeCheck
import cjcj::utils.CORE_PACKAGE_NAME

private class FreestandingSemaDiagRecorder <: DiagnosticHandler {
    public let records = ArrayList<(DiagKindRefactor, String)>()

    public init(diag: DiagnosticEngine) {
        super(diag, DiagHandlerKind.LSP_HANDLER)
    }

    public override func HandleDiagnose(diagnostic: Diagnostic): Unit {
        records.add((diagnostic.rKind, diagnostic.errorMessage))
        diag.IncreaseErrorCount(diagnostic.diagCategory)
    }
}

private class SemaTestCjoDiagnostics <: CjoDiagnostics {
    private let diag: DiagnosticEngine
    private let sm: SourceManager

    public init(diag: DiagnosticEngine, sm: SourceManager) {
        this.diag = diag
        this.sm = sm
    }

    public func AsBasicDiagnosticEngine(): DiagnosticEngine { return diag }
    public func GetSourceManager(): SourceManager { return sm }
    public func GetErrorCount(): UInt64 { return diag.GetErrorCount() }
    public func Diagnose(category: DiagCategory, pos: Position, message: String): Unit {
        let _ = category
        let _ = pos
        let _ = message
    }
    public func DiagnoseWithoutLocation(category: DiagCategory, message: String): Unit {
        let _ = category
        let _ = message
    }
    public func DiagnoseRefactor(kind: DiagKindRefactor, pos: Position, arguments!: Array<String>): Unit {
        let _ = kind
        let _ = pos
        let _ = arguments
    }
}

private class SemaTestCjoTypeManager <: CjoTypeManager {
    private let impl: TypeManager

    public init(impl: TypeManager) {
        this.impl = impl
    }

    public func NewWriterTypes(): CjoTypeManager { return SemaTestCjoTypeManager(TypeManager()) }
    public func AddArkTSImports(_: ArrayList<Package>, _: OptionGlobalOptions, _: DiagnosticEngine,
        _: Option<SourceManager>, _: (String) -> Bool): Unit {}
    public func GetInvalidTy(): InvalidTy { return TypeManager.GetInvalidTy() }
    public func GetCStringTy(): CStringTy { return TypeManager.GetCStringTy() }
    public func GetPrimitiveTy(kind: TypeKind): PrimitiveTy { return TypeManager.GetPrimitiveTy(kind) }
    public func GetGenericsTy(gpd: GenericParamDecl): GenericsTy { return impl.GetGenericsTy(gpd) }
    public func GetEnumTy(ed: EnumDecl, typeArgs!: Array<Ty>): EnumTy { return impl.GetEnumTy(ed, typeArgs: typeArgs) }
    public func GetStructTy(sd: StructDecl, typeArgs: Array<Ty>): StructTy { return impl.GetStructTy(sd, typeArgs) }
    public func GetTupleTy(typeArgs: Array<Ty>, isClosureTy!: Bool): TupleTy {
        return impl.GetTupleTy(typeArgs, isClosureTy: isClosureTy)
    }
    public func GetFunctionTy(paramTys: Array<Ty>, retTy: Ty, cfg!: FuncTyConfig): FuncTy {
        return impl.GetFunctionTy(paramTys, retTy, cfg: cfg)
    }
    public func GetArrayTy(elemTy: Ty, dims: UInt64): ArrayTy { return impl.GetArrayTy(elemTy, dims) }
    public func GetVArrayTy(elemTy: Ty, size: Int64): VArrayTy { return impl.GetVArrayTy(elemTy, size) }
    public func GetPointerTy(elemTy: Ty): PointerTy { return impl.GetPointerTy(elemTy) }
    public func GetClassTy(cd: ClassDecl, typeArgs: Array<Ty>): ClassTy { return impl.GetClassTy(cd, typeArgs) }
    public func GetClassThisTy(cd: ClassDecl, typeArgs: Array<Ty>): ClassThisTy {
        return impl.GetClassThisTy(cd, typeArgs)
    }
    public func GetInterfaceTy(id: InterfaceDecl, typeArgs: Array<Ty>): InterfaceTy {
        return impl.GetInterfaceTy(id, typeArgs)
    }
    public func GetTypeAliasTy(tad: TypeAliasDecl, typeArgs: Array<Ty>): TypeAliasTy {
        return impl.GetTypeAliasTy(tad, typeArgs)
    }
    public func ObtainsAliasType(node: Option<Node>): Option<Ty> { return impl.ObtainsAliasType(node) }
    public func SubstituteTypeAliasInTy(ty: Ty): Ty { return impl.SubstituteTypeAliasInTy(ty) }
    public func PairIsOverrideOrImpl(child: Decl, parent: Decl): Bool { return impl.PairIsOverrideOrImpl(child, parent) }
    public func GetExtendDeclByMember(member: Decl, baseTy: Ty): Option<ExtendDecl> {
        return impl.GetExtendDeclByMember(member, baseTy)
    }
    public func Clear(): Unit { impl.Clear() }
    public func ClearMapCache(): Unit { impl.ClearMapCache() }
}

private func RunHeadlessSema(source: String, opts: OptionGlobalOptions,
    pkgName!: String = "bare_rt"): (Package, FreestandingSemaDiagRecorder, UInt64) {
    let sm = SourceManager()
    let fileId = sm.AddSource("bare_rt.cj", source)
    let diag = DiagnosticEngine()
    diag.SetSourceManager(sm)
    let recorder = FreestandingSemaDiagRecorder(diag)
    diag.RegisterHandler(recorder)

    let parser = Parser(fileId, source, diag, sm)
    let file = parser.ParseTopLevel()
    file.fileName = "bare_rt.cj"
    file.filePath = "bare_rt.cj"
    file.fileHash = 4242u64
    let pkg = Package(pkgName)
    pkg.files.add(file)
    file.curPackage = Some(pkg)

    DesugarBeforeTypeCheck(pkg)

    let tm = TypeManager()
    let cjoDiag = SemaTestCjoDiagnostics(diag, sm)
    let cjoTm = SemaTestCjoTypeManager(tm)
    let im = ImportManager(cjoDiag, cjoTm, opts)
    let srcPkgs = ArrayList<Package>([pkg])
    let _ = im.BuildIndex("/nonexistent-freestanding-sdk-modules", opts, srcPkgs)

    let ci = CompilerInstance()
    ci.typeManager = tm
    ci.globalOptions = opts
    ci.diag = Some(diag)
    ci.importManager = Some(im)
    ci.cacheSemaUsage = Some({ _ => () })
    ci.packages.add(pkg)
    ci.sourcePackages.add(pkg)
    for (importedPkg in im.GetAllImportedPackages()) {
        if (!importedPkg.TestAttr(Attribute.IMPORTED)) {
            continue
        }
        ci.packages.add(importedPkg)
        if (let Some(pd) <- im.GetPackageDecl(importedPkg.fullPackageName)) {
            ci.packageDecls.add(pd)
            ci.importedPackageDecls.add(pd)
            ci.AddResolvedPackageDecl(importedPkg.fullPackageName, pd)
        } else {
            let pd = PackageDecl(importedPkg)
            ci.packageDecls.add(pd)
            ci.importedPackageDecls.add(pd)
            ci.AddResolvedPackageDecl(importedPkg.fullPackageName, pd)
        }
    }
    if (let Some(pd) <- im.GetPackageDecl(pkg.fullPackageName)) {
        ci.AddResolvedPackageDecl(pkg.fullPackageName, pd)
    }
    let sharedGlobals = HashMap<String, ArrayList<Decl>>()
    im.ForEachGlobalImportedDecl({ name, decls =>
        sharedGlobals[name] = ArrayList<Decl>(decls)
    })
    if (!sharedGlobals.isEmpty()) {
        ci.RegisterSharedImportedTypeAliases(sharedGlobals)
        ci.SeedSharedImportedDeclMap(file.fileHash, sharedGlobals)
    }
    im.ForEachFileImportedDecl(file, { name, decls =>
        ci.AddResolvedImportedDecls(file.fileHash, name, decls)
    })
    for (importedPkg in im.GetAllImportedPackages()) {
        if (importedPkg.fullPackageName == CORE_PACKAGE_NAME) {
            im.ForEachPackageMember(CORE_PACKAGE_NAME, { name, decls =>
                ci.AddResolvedCjoPackageMemberDecls(CORE_PACKAGE_NAME, name, decls)
            })
        }
        let members = im.GetPackageMembers(pkg.fullPackageName, importedPkg.fullPackageName)
        if (!members.isEmpty()) {
            ci.SeedResolvedPackageMemberMap(importedPkg.fullPackageName, members)
        }
    }

    let checker = TypeChecker(Some(ci))
    checker.TypeCheckForPackages(srcPkgs)
    return (pkg, recorder, diag.GetErrorCount())
}

private func HasDiagKind(recorder: FreestandingSemaDiagRecorder, target: DiagKindRefactor): Bool {
    for ((kind, _) in recorder.records) {
        if (kind == target) {
            return true
        }
    }
    return false
}

@Test
class FreestandingSemaTest {
    @TestCase
    func NoPreludeWithoutFreestandingFailsOnMissingCoreObjectWhileFreestandingPasses(): Unit {
        let source = """
package bare_rt

@C
public func CJ_MCC_NewArray8(ti: UInt32, n: Int64): UInt32 {
    return ti + UInt32(n)
}
"""
        let hostedNoPrelude = OptionGlobalOptions()
        hostedNoPrelude.outputMode = OutputMode.STATIC_LIB
        hostedNoPrelude.implicitPrelude = false
        hostedNoPrelude.chirCC = true
        hostedNoPrelude.freestanding = false
        let (_, hostedRec, hostedErrors) = RunHeadlessSema(source, hostedNoPrelude)
        @Expect(hostedErrors > 0u64)
        @Expect(HasDiagKind(hostedRec, DiagKindRefactor.sema_core_object_not_found_when_no_prelude))

        let fsOpts = OptionGlobalOptions()
        fsOpts.outputMode = OutputMode.STATIC_LIB
        fsOpts.freestanding = true
        fsOpts.implicitPrelude = false
        fsOpts.disableReflection = true
        fsOpts.chirCC = true
        let (_, fsRec, fsErrors) = RunHeadlessSema(source, fsOpts)
        @Expect(fsErrors, 0u64)
        @Expect(!HasDiagKind(fsRec, DiagKindRefactor.sema_core_object_not_found_when_no_prelude))
    }

    @TestCase
    func BareMetalPrimitivesCPointerCFuncVArraySizeOfAlignOfTypeCheckWithoutStdCoreCjo(): Unit {
        let source = """
package bare_rt

@C
public struct AllocHeader {
    public var tag: UInt32 = 0
    public var words: UInt32 = 0
}

func headerStride<T>(): UIntNative where T <: CType {
    return sizeOf<T>() + alignOf<T>()
}

@C
public func CJ_MCC_NewArray8(ti: UInt32, n: Int64): UInt32 {
    var slots: VArray<UInt32, $4> = [ti, 1, 2, 3]
    let b: Byte = 7
    let word: UInt = UInt(b)
    let signedWord: Int = n + Int(word)
    let z = unsafe { zeroValue<AllocHeader>() }
    let ptr = CPointer<AllocHeader>()
    if (ptr.isNotNull() && !ptr.isNull()) {
        unsafe {
            let p2 = (ptr + 1) - 1
            p2.write(z)
            p2.write(0, z)
            let h0 = p2.read()
            let h1 = p2.read(0)
            return h0.tag + h1.words + UInt32(p2.toUIntNative())
        }
    }
    let cs = CString(CPointer<UInt8>())
    if (!cs.isNull() && cs.isNotNull()) {
        let rawChars = cs.getChars()
        if (rawChars.isNotNull()) {
            return slots[0]
        }
    }
    let cb: CFunc<(UInt32) -> UInt32> = { x: UInt32 => x + 1 }
    let fromCb = unsafe { cb(slots[0]) }
    return fromCb + UInt32(slots.size) + UInt32(headerStride<AllocHeader>()) + UInt32(signedWord & 7)
}
"""
        let opts = OptionGlobalOptions()
        opts.outputMode = OutputMode.STATIC_LIB
        opts.freestanding = true
        opts.implicitPrelude = false
        opts.disableReflection = true
        opts.chirCC = true
        let (_, recorder, errCount) = RunHeadlessSema(source, opts)
        @Expect(errCount, 0u64)
        @Expect(recorder.records.isEmpty())
    }

    @TestCase
    func FreestandingStillEnforcesCTypeConstraintOnNonCStructs(): Unit {
        let invalidSource = """
package bare_rt

struct NonCStruct {
    var x: Int64 = 0
}

@C
public func probe(): UIntNative {
    return sizeOf<NonCStruct>()
}
"""
        let opts = OptionGlobalOptions()
        opts.outputMode = OutputMode.STATIC_LIB
        opts.freestanding = true
        opts.implicitPrelude = false
        opts.disableReflection = true
        opts.chirCC = true
        let (_, _, errCount) = RunHeadlessSema(invalidSource, opts)
        @Expect(errCount > 0u64)
    }

    @TestCase
    func ExecutableAllowsCFuncStartEntryInFreestandingMode(): Unit {
        let source = """
package bare_rt

@C
public func _start(): Unit {}
"""
        let hosted = OptionGlobalOptions()
        hosted.outputMode = OutputMode.EXECUTABLE
        hosted.freestanding = false
        hosted.implicitPrelude = false
        hosted.chirCC = false
        let (_, hostedRec, hostedErr) = RunHeadlessSema(source, hosted)
        @Expect(hostedErr > 0u64)
        @Expect(HasDiagKind(hostedRec, DiagKindRefactor.sema_missing_entry))

        let fs = OptionGlobalOptions()
        fs.outputMode = OutputMode.EXECUTABLE
        fs.freestanding = true
        fs.implicitPrelude = false
        fs.disableReflection = true
        fs.chirCC = true
        let (_, fsRec, fsErr) = RunHeadlessSema(source, fs)
        @Expect(fsErr, 0u64)
        @Expect(!HasDiagKind(fsRec, DiagKindRefactor.sema_missing_entry))
    }

    @TestCase
    func FreestandingDoesNotMarkHostedImplicitCoreDeclsAsUsed(): Unit {
        let runCheck = { freestanding: Bool =>
            let ci = CompilerInstance()
            ci.diag = Some(DiagnosticEngine())
            ci.globalOptions.freestanding = freestanding
            let pkg = Package("bare.check")
            let file = File()
            file.fileName = "main.cj"
            file.curPackage = Some(pkg)
            pkg.files.add(file)
            let ctx = ASTContext(pkg)
            ci.sourcePackages.add(pkg)
            ci.pkgCtxMap[pkg] = ctx

            let oomCls = ClassDecl()
            oomCls.identifier = SrcIdentifier("OutOfMemoryError")
            oomCls.fullPackageName = "std.core"
            oomCls.EnableAttr(Attribute.IMPORTED)
            oomCls.body = Some(ClassBody())

            let resetFn = FuncDecl()
            resetFn.identifier = SrcIdentifier("reportResetFailureV1")
            resetFn.fullPackageName = "std.core"
            resetFn.EnableAttr(Attribute.IMPORTED)
            resetFn.EnableAttr(Attribute.IMPLICIT_USED)

            let coreMap = HashMap<String, ArrayList<Decl>>()
            coreMap["OutOfMemoryError"] = ArrayList<Decl>([oomCls])
            let implicitMap = HashMap<String, Decl>()
            implicitMap["reportResetFailureV1"] = resetFn
            ci.resolvedPackageMemberDeclsMap["std.core"] = coreMap
            ci.resolvedImplicitPackageMemberDeclsMap["std.core"] = implicitMap

            let checker = TypeChecker(Some(ci))
            checker.PerformDesugarAfterInstantiation(ctx, pkg)
            return (oomCls.isUsedImports, resetFn.isUsedImports)
        }

        let (hostedOom, hostedReset) = runCheck(false)
        @Expect(hostedOom)
        @Expect(hostedReset)

        let (fsOom, fsReset) = runCheck(true)
        @Expect(!fsOom)
        @Expect(!fsReset)
    }
}

@Test
class InitializationAndExpressionRegressionTest {
    private func checkSource(source: String, pkgName!: String = "bare_rt"):
        (Package, FreestandingSemaDiagRecorder, UInt64) {
        let opts = OptionGlobalOptions()
        opts.outputMode = OutputMode.STATIC_LIB
        opts.freestanding = true
        opts.implicitPrelude = false
        opts.disableReflection = true
        return RunHeadlessSema("package " + pkgName + "\n" + source, opts, pkgName: pkgName)
    }

    private let externCore = """
public interface Any {}
public interface CType {}
public struct String {}
public struct Extern<T> {}
public interface ForeignRuntime<T> {}
public struct Runtime <: ForeignRuntime<Runtime> {}
"""

    @TestCase
    func externUsesOperandTypesWithoutChangingSubtyping(): Unit {
        let (pkg, _, errors) = checkSource(externCore + """
func accept(value: Extern<Runtime>): Extern<Runtime> { value }
func use(instance: Any, name: String, value: Any): Extern<Runtime> {
    let handle: Extern<Runtime> = instance
    let member: Extern<Runtime> = handle[name]
    handle[name] = value
    handle.field = value
    handle.field += 1
    let result = handle.field(1, name)
    accept(value)
}
""", pkgName: CORE_PACKAGE_NAME)
        @Assert(errors, 0u64)
        let fn = (pkg.files[0].decls[7] as FuncDecl) ?? throw IllegalStateException("Expected use function")
        let body = fn.funcBody.flatMap({ fb => fb.body }) ?? throw IllegalStateException("Expected use body")
        let vd = (body.body[0] as VarDecl) ?? throw IllegalStateException("Expected handle declaration")
        @Expect(IsCoreExternType(vd.GetTy().getOrThrow()))
        @Expect(vd.initializer.getOrThrow().GetTy().getOrThrow().IsAny())
        @Expect(body.body[2].GetTy().getOrThrow().IsUnit())
        @Expect(IsCoreExternType(body.body[5].GetTy().getOrThrow()))
    }

    @TestCase
    func externRejectsReverseConversionAndUnsupportedOperands(): Unit {
        for (body in [
            "let number: Int64 = h", "let item = h[1, 2]", "h[1, 2] = 1",
            "h.f<Int64>(1)", "h(key: 1)", "h.field &&= true"
        ]) {
            let (_, _, errors) = checkSource(externCore +
                "func test(h: Extern<Runtime>): Unit { " + body + " }", pkgName: CORE_PACKAGE_NAME)
            @Expect(errors > 0u64)
        }
    }

    @TestCase
    func externRejectsImplicitCallsInConstFunctions(): Unit {
        for (body in [
            "const func convert(): Extern<Runtime> { 1 }",
            "const func pair(): (Extern<Runtime>, Int64) { (1, 2) }"
        ]) {
            let (_, diag, _) = checkSource(externCore + body, pkgName: CORE_PACKAGE_NAME)
            @Expect(HasDiagKind(diag, DiagKindRefactor.sema_extern_conversion_in_const))
        }
        let (_, diag, _) = checkSource(externCore +
            "const func read(h: Extern<Runtime>): Extern<Runtime> { h.field }", pkgName: CORE_PACKAGE_NAME)
        @Expect(HasDiagKind(diag, DiagKindRefactor.sema_extern_operation_in_const))
    }

    @TestCase
    func externLookalikeHasNoDynamicOperations(): Unit {
        for (body in ["let x: Extern<Int64> = 1", "let x = h[1]", "let x = h.field"]) {
            let (_, _, errors) = checkSource("struct Extern<T> {}\nfunc test(h: Extern<Int64>): Unit { " + body + " }")
            @Expect(errors > 0u64)
        }
    }

    @TestCase
    func externConstructorDoesNotConvertTrailingUnitToExtern(): Unit {
        let (pkg, _, errors) = checkSource("""
public interface Any {}
public interface CType {}
public struct String {}
public interface ForeignRuntime<T> where T <: ForeignRuntime<T> {
    static func toExtern<V>(x: V): Extern<T>
}
func nop(a: Any): Unit { let _ = a }
public struct Extern<T> where T <: ForeignRuntime<T> {
    public Extern(x: Any) {
        nop(x)
    }
    public init(x: Any, tag: Int64) {
        this(x)
        let _ = tag
        nop(x)
    }
}
""", pkgName: CORE_PACKAGE_NAME)
        @Assert(errors, 0u64)
        let externDecl = (pkg.files[0].decls[5] as StructDecl) ?? throw IllegalStateException("Expected Extern struct")
        var checkedCtors: Int64 = 0
        for (decl in externDecl.body.getOrThrow().decls) {
            if (let Some(ctor) <- (decl as FuncDecl) &&
                ctor.TestAnyAttr(Attribute.CONSTRUCTOR, Attribute.PRIMARY_CONSTRUCTOR)) {
                let block = ctor.funcBody.getOrThrow().body.getOrThrow()
                let lastExpr = block.GetLastExprOrDecl().flatMap({ node => node as Expr }) ??
                    throw IllegalStateException("Expected an expression at the end of the constructor")
                @Expect(lastExpr.desugarExpr.isNone())
                @Expect(lastExpr.GetTy().getOrThrow().IsUnit())
                checkedCtors++
            }
        }
        @Expect(checkedCtors, 2)
    }

    private let asmCore = """
public interface CType {}
public struct String {}
"""

    @TestCase
    func asmCallsResolveUserFunctionsAndClosures(): Unit {
        let (_, _, errors) = checkSource(asmCore + """
func asm(s: String): Int64 { 7 }
func asm(a: String, b: String): Int64 { 8 }
func globalAsm(s: String): Int64 { 11 }
func outside(): Int64 { asm("hello") }
func inside(): Int64 { unsafe { asm("hello") } }
func raw(): Int64 { `asm`("hello") }
func multiple(): Int64 { asm("hello", "world") }
func variable(x: String): Int64 { asm(x) }
func moduleCall(): Int64 { globalAsm("hello") }
func local(): Int64 {
    let asm = { s: String => 9 }
    asm("hi")
}
func nested(): Int64 {
    func globalAsm(s: String): Int64 { 12 }
    globalAsm("hi")
}
""", pkgName: CORE_PACKAGE_NAME)
        @Expect(errors, 0u64)
    }

    @TestCase
    func asmUsesLexicalScopeAndExplicitOperands(): Unit {
        let (_, _, errors) = checkSource(asmCore + """
struct S {
    func asm(s: String): Int64 { 6 }
    func call(): Int64 { asm("hello") }
}
func local(): Int64 {
    func asm(s: String): Int64 { 7 }
    asm("hello")
}
func unbound(): Unit { unsafe { asm("nop") } }
func parameter(asm: (String) -> Int64): Int64 { asm("hi") }
func copy(y: Int64): Int64 {
    var x: Int64 = 0
    func asm(s: String): Int64 { 7 }
    unsafe { asm("mov {0}, {1}", out(reg) x, in(reg) y) }
    x
}
""", pkgName: CORE_PACKAGE_NAME)
        @Expect(errors, 0u64)
    }

    @TestCase
    func wrongArgumentAndMissingRawNameNeverFallBackToAssembly(): Unit {
        let (_, _, errors) = checkSource(asmCore + """
func asm(x: Int64): Int64 { x }
func test() { unsafe { asm("nop") } }
""", pkgName: CORE_PACKAGE_NAME)
        @Expect(errors > 0u64)
        let (_, recorder, _) = checkSource("func test() { unsafe { `asm`(\"nop\") } }")
        @Expect(HasDiagKind(recorder, DiagKindRefactor.sema_undeclared_identifier))
    }

    // Supply the core declarations needed by classes and the built-in pointer type.
    private let dispatchSource = """
open class Object {}
public interface CType {}
interface I { func f(): Int64 }
open class Base <: Object { public open func f(): Int64 { 0 } }
extend Base <: I {}
func invoke(x: I): Int64 { x.f() }
let first = invoke(Sub())
let later: Int64 = 1
"""

    @TestCase
    func globalInitializerFollowsOverrideOfExtendedBase(): Unit {
        let (_, recorder, errors) = checkSource(dispatchSource + """
class Sub <: Base { public override func f(): Int64 { later } }
""", pkgName: CORE_PACKAGE_NAME)
        @Expect(errors, 1u64)
        @Expect(HasDiagKind(recorder, DiagKindRefactor.sema_global_var_used_before_initialization))
    }

    @TestCase
    func globalInitializerIgnoresUnrelatedMethodsAndOverloads(): Unit {
        let (_, _, errors) = checkSource(dispatchSource + """
class Sub <: Base { public func f(n: Int64): Int64 { later + n } }
class Other <: Object { public func f(): Int64 { later } }
""", pkgName: CORE_PACKAGE_NAME)
        @Expect(errors, 0u64)
    }

    private func tupleAliases(depth: Int64): String {
        var source = "type T0 = Int64\n"
        for (i in 1..=depth) {
            source += "type T${i} = (T${i - 1}, T${i - 1})\n"
        }
        return source
    }

    @TestCase
    func sharedTupleAliasesRetainBothReferencesToEachLevel(): Unit {
        let (pkg, _, errors) = checkSource(tupleAliases(30))
        @Assert(errors, 0u64)
        let alias = (pkg.files[0].decls[30] as TypeAliasDecl) ?? throw IllegalStateException("Expected tuple alias")
        var ty = alias.typeNode.getOrThrow().GetTy().getOrThrow()
        for (_ in 0..30) {
            @Assert(ty.IsTuple())
            @Assert(refEq(ty.TypeArgAt(0), ty.TypeArgAt(1)))
            ty = ty.TypeArgAt(0)
        }
        @Expect(ty.kind == TypeKind.TYPE_INT64)
    }

    @TestCase
    func oversizedAliasInSignatureIsDiagnosedBeforeMangling(): Unit {
        let (_, recorder, _) = checkSource(tupleAliases(30) + "func take(x: T30): Unit {}")
        @Expect(recorder.records.any({ record => record[1].contains("type alias expansion exceeds") }))
        let (_, _, errors) = checkSource(tupleAliases(4) + "func id(x: T4): T4 { x }")
        @Expect(errors, 0u64)
    }

    @TestCase
    func genuineAliasCycleStillDiagnosed(): Unit {
        let (_, recorder, _) = checkSource("type A = (B, B)\ntype B = A\n")
        @Expect(HasDiagKind(recorder, DiagKindRefactor.sema_typealias_cycle))
    }

    @TestCase
    func exponentialAcyclicGenericAliasChainCappedWithDiagnostic(): Unit {
        var source = "type A0<T> = (T, T)\n"
        for (i in 1..=10) {
            source += "type A${i}<T> = A${i - 1}<A${i - 1}<T>>\n"
        }
        source += "func take(x: A10<Int64>): Unit {}\n"
        let (_, recorder, _) = checkSource(source)
        @Expect(recorder.records.any({ record => record[1].contains("type alias expansion exceeds") }), true)
    }

    @TestCase
    func wave15InitChecksCatchLambdaMemberAssignAndDelegatingCtorPreInit(): Unit {
        // FIND-INIT-2: lambda assigning `this.x = 1` before `this.x = 2` inside concrete class init().
        let (_, rLambda, _) = checkSource("""
class C {
    let x: Int64
    init() {
        let f = { => this.x = 1 }
        this.x = 2
    }
}
""")
        @Expect(rLambda.records.size > 0, true)

        // FIND-INIT-3: delegating constructor `this(this.x)` must reject pre-init read,
        // while `this(1); let v = this.x` must succeed.
        let (_, rBadDelegate, _) = checkSource("""
class D {
    let x: Int64
    init(v: Int64) { this.x = v }
    init() { this(this.x) }
}
""")
        @Expect(rBadDelegate.records.size > 0, true)

        let (_, _, okDelegateErrors) = checkSource("""
class D2 {
    let x: Int64
    init(v: Int64) { this.x = v }
    init() {
        this(1)
        let _ = this.x
    }
}
""")
        @Expect(okDelegateErrors, 0u64)

        // FIND-VIS-5: public member inside exported extend leaking private type must be diagnosed.
        let (_, rLeak, _) = checkSource("""
private class Secret {}
public class Pub {}
extend Pub {
    public func leak(): Secret { Secret() }
}
""")
        @Expect(rLeak.records.size > 0, true)
    }

    @TestCase
    func parenthesizedUpdateReceiverIsNotAssignable(): Unit {
        let structure = "struct S { var x: Int64 = 0 }\n"
        for (body in ["func f() { let d = S(); (d).x++ }", "func f() { var d = S(); (d).x-- }",
            "func f(d: S) { (d).x++ }", "struct D { var x: Int64 = 0\n mut func f() { (this).x-- } }"]) {
            let (_, recorder, _) = checkSource(structure + body)
            @Expect(recorder.records.any({ record => record[0] == DiagKindRefactor.sema_diag_report_error_message &&
                record[1].contains("non-assignable expression") }))
        }
        let (_, _, errors) = checkSource(structure + "func f() { var d = S(); d.x++; d.x-- }")
        @Expect(errors, 0u64)
        let (_, immutable, _) = checkSource(structure + "func f() { let d = S(); d.x++ }")
        @Expect(HasDiagKind(immutable, DiagKindRefactor.sema_cannot_assign_to_immutable))
    }

    @TestCase
    func rangeWithZeroOrRuntimeStepRecordsExceptionalExitForInitCheck(): Unit {
        let checkHosted = { body: String =>
            let opts = OptionGlobalOptions()
            opts.outputMode = OutputMode.STATIC_LIB
            opts.freestanding = false
            opts.implicitPrelude = false
            opts.disableReflection = true
            RunHeadlessSema("package " + CORE_PACKAGE_NAME + "\n" + body, opts, pkgName: CORE_PACKAGE_NAME)
        }
        let rangeStub = """
public interface Any {}
public interface CType {}
public open class Object {}
public struct Range<T> {
    public init(start: T, end: T, step: Int64, hasStart: Bool, hasEnd: Bool, isClosed: Bool) {}
}
func mayFail(): Unit {}
"""
        let (_, runtimeRec, _) = checkHosted(rangeStub + """
func check(st: Int64): Int64 {
    var x: Int64
    try {
        let _ = 0..10 : st
        x = 1
    } catch (_) {
        return x
    }
    return x
}
""")
        @Expect(HasDiagKind(runtimeRec, DiagKindRefactor.sema_used_before_initialization))

        let (_, zeroRec, _) = checkHosted(rangeStub + """
func check(): Int64 {
    var x: Int64
    try {
        let _ = 0..10 : 0
        x = 1
    } catch (_) {
        return x
    }
    return x
}
""")
        @Expect(HasDiagKind(zeroRec, DiagKindRefactor.sema_used_before_initialization))

        let (_, okRec, okErrors) = checkHosted(rangeStub + """
func check(): Int64 {
    var x: Int64
    try {
        let _ = 0..10
        let _ = 0..10 : 2
        let _ = 10..0 : -1
        x = 1
        mayFail()
    } catch (_) {
        return x
    }
    return x
}
""")
        @Expect(okErrors, 0u64)
        @Expect(!HasDiagKind(okRec, DiagKindRefactor.sema_used_before_initialization))
    }
}
