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

private class StreamDEDiagRecorder <: DiagnosticHandler {
    public let records = ArrayList<(DiagKindRefactor, String)>()

    public init(diag: DiagnosticEngine) {
        super(diag, DiagHandlerKind.LSP_HANDLER)
    }

    public override func HandleDiagnose(diagnostic: Diagnostic): Unit {
        records.add((diagnostic.rKind, diagnostic.errorMessage))
        diag.IncreaseErrorCount(diagnostic.diagCategory)
    }
}

private class StreamDECjoDiagnostics <: CjoDiagnostics {
    private let diag: DiagnosticEngine
    private let sm: SourceManager

    public init(diag: DiagnosticEngine, sm: SourceManager) {
        this.diag = diag
        this.sm = sm
    }

    public func AsBasicDiagnosticEngine(): DiagnosticEngine { return diag }
    public func GetSourceManager(): SourceManager { return sm }
    public func GetErrorCount(): UInt64 { return diag.GetErrorCount() }
    public func Diagnose(_: DiagCategory, _: Position, _: String): Unit {}
    public func DiagnoseWithoutLocation(_: DiagCategory, _: String): Unit {}
    public func DiagnoseRefactor(_: DiagKindRefactor, _: Position, arguments!: Array<String>): Unit {
        let _ = arguments
    }
}

private class StreamDECjoTypeManager <: CjoTypeManager {
    private let impl: TypeManager

    public init(impl: TypeManager) {
        this.impl = impl
    }

    public func NewWriterTypes(): CjoTypeManager { return StreamDECjoTypeManager(TypeManager()) }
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

private func RunStreamDESemaFiles(files: Array<(String, String)>,
    pkgName!: String = "stream_de"): (Package, StreamDEDiagRecorder, UInt64) {
    let opts = OptionGlobalOptions()
    opts.outputMode = OutputMode.STATIC_LIB
    opts.freestanding = true
    opts.implicitPrelude = false
    opts.disableReflection = true
    opts.chirCC = true

    let sm = SourceManager()
    let diag = DiagnosticEngine()
    diag.SetSourceManager(sm)
    let recorder = StreamDEDiagRecorder(diag)
    diag.RegisterHandler(recorder)

    let pkg = Package(pkgName)
    var hashSeed: UInt64 = 10001u64
    for ((fileName, source) in files) {
        let fileId = sm.AddSource(fileName, source)
        let parser = Parser(fileId, source, diag, sm)
        let file = parser.ParseTopLevel()
        file.fileName = fileName
        file.filePath = fileName
        file.fileHash = hashSeed
        hashSeed += 1u64
        pkg.files.add(file)
        file.curPackage = Some(pkg)
    }

    DesugarBeforeTypeCheck(pkg)

    let tm = TypeManager()
    let cjoDiag = StreamDECjoDiagnostics(diag, sm)
    let cjoTm = StreamDECjoTypeManager(tm)
    let im = ImportManager(cjoDiag, cjoTm, opts)
    let srcPkgs = ArrayList<Package>([pkg])
    let _ = im.BuildIndex("/nonexistent-stream-de-sdk-modules", opts, srcPkgs)

    let ci = CompilerInstance()
    ci.typeManager = tm
    ci.globalOptions = opts
    ci.diag = Some(diag)
    ci.importManager = Some(im)
    ci.cacheSemaUsage = Some({ _ => () })
    ci.packages.add(pkg)
    ci.sourcePackages.add(pkg)
    if (let Some(pd) <- im.GetPackageDecl(pkg.fullPackageName)) {
        ci.AddResolvedPackageDecl(pkg.fullPackageName, pd)
    }
    let sharedGlobals = HashMap<String, ArrayList<Decl>>()
    im.ForEachGlobalImportedDecl({ name, decls =>
        sharedGlobals[name] = ArrayList<Decl>(decls)
    })
    for (file in pkg.files) {
        if (!sharedGlobals.isEmpty()) {
            ci.SeedSharedImportedDeclMap(file.fileHash, sharedGlobals)
        }
        im.ForEachFileImportedDecl(file, { name, decls =>
            ci.AddResolvedImportedDecls(file.fileHash, name, decls)
        })
    }
    let _ = CORE_PACKAGE_NAME

    let checker = TypeChecker(Some(ci))
    checker.TypeCheckForPackages(srcPkgs)
    return (pkg, recorder, diag.GetErrorCount())
}

private func RunStreamDESema(source: String): (Package, StreamDEDiagRecorder, UInt64) {
    return RunStreamDESemaFiles([("test.cj", "package stream_de\n" + source)])
}

private func StreamDEHasDiag(recorder: StreamDEDiagRecorder, target: DiagKindRefactor): Bool {
    for ((kind, _) in recorder.records) {
        if (kind == target) {
            return true
        }
    }
    return false
}

private func FormatStreamDEDiags(recorder: StreamDEDiagRecorder): String {
    var out = ""
    for ((_, msg) in recorder.records) {
        if (!out.isEmpty()) { out += " | " }
        out += msg
    }
    return out
}

@Test
class Wave19StreamDETest {
    // CH06-05: private 0-arg ctor must not mask a public all-default-arg ctor for implicit super().
    @TestCase
    func ch06_05_privateZeroArgCtorDoesNotMaskDefaultArgCtor(): Unit {
        let (_, _, okPrivateFirst) = RunStreamDESema("""
open class Base1 {
    private init() {}
    public init(x!: Int64 = 0) { let _ = x }
}
class Sub1 <: Base1 {
    public init() {}
}
""")
        @Expect(okPrivateFirst, 0u64)

        let (_, _, okPublicFirst) = RunStreamDESema("""
open class Base2 {
    public init(x!: Int64 = 0) { let _ = x }
    private init() {}
}
class Sub2 <: Base2 {
    public init() {}
}
""")
        @Expect(okPublicFirst, 0u64)

        let (_, _, badOnlyPrivate) = RunStreamDESema("""
open class BaseOnlyPrivate {
    private init() {}
}
class SubBad <: BaseOnlyPrivate {
    public init() {}
}
""")
        @Expect(badOnlyPrivate > 0u64)
    }

    // CH06-07: single-accessor override of interface-default mut prop allowed; abstract mut prop still requires both.
    @TestCase
    func ch06_07_interfaceDefaultMutPropPartialOverride(): Unit {
        let (_, okRec, okClassAndStruct) = RunStreamDESema("""
interface DefI {
    mut prop p: Int64 {
        get() { 10 }
        set(v) { let _ = v }
    }
}
interface SubI <: DefI {
    mut prop p: Int64 {
        get() { 20 }
    }
}
class ClassGet <: DefI {
    public init() {}
    public mut prop p: Int64 {
        get() { 1 }
    }
}
class ClassSet <: DefI {
    public init() {}
    public mut prop p: Int64 {
        set(v) { let _ = v }
    }
}
class ClassOverrideGet <: DefI {
    public init() {}
    public override mut prop p: Int64 {
        get() { 2 }
    }
}
class ClassFromSubI <: SubI {
    public init() {}
    public mut prop p: Int64 {
        get() { 3 }
    }
}
struct StructGet <: DefI {
    public mut prop p: Int64 {
        get() { 4 }
    }
}
struct StructSet <: DefI {
    public mut prop p: Int64 {
        set(v) { let _ = v }
    }
}
class ExtTarget {
    public init() {}
}
extend ExtTarget <: DefI {
    public mut prop p: Int64 {
        get() { 5 }
    }
}
func useAll(c: ClassGet, d: ClassSet, e: ClassFromSubI, s: StructGet): Int64 {
    c.p = 7
    d.p = 8
    e.p = 9
    var ms = s
    ms.p = 11
    return c.p + d.p + e.p + ms.p
}
""")
        @Expect(FormatStreamDEDiags(okRec), "")
        @Expect(okClassAndStruct, 0u64)

        let (_, absGetRec, absGetErr) = RunStreamDESema("""
interface AbsI {
    mut prop p: Int64
}
class BadGet <: AbsI {
    public mut prop p: Int64 {
        get() { 1 }
    }
}
""")
        @Expect(absGetErr > 0u64)
        @Expect(StreamDEHasDiag(absGetRec, DiagKindRefactor.sema_property_must_implement_both))

        let (_, absSetRec, absSetErr) = RunStreamDESema("""
interface AbsI {
    mut prop p: Int64
}
class BadSet <: AbsI {
    public mut prop p: Int64 {
        set(v) { let _ = v }
    }
}
""")
        @Expect(absSetErr > 0u64)
        @Expect(StreamDEHasDiag(absSetRec, DiagKindRefactor.sema_property_must_implement_both))

        let (_, unrelatedRec, unrelatedErr) = RunStreamDESema("""
class Unrelated {
    public mut prop p: Int64 {
        get() { 1 }
    }
}
""")
        @Expect(unrelatedErr > 0u64)
        @Expect(StreamDEHasDiag(unrelatedRec, DiagKindRefactor.sema_property_must_have_accessors))
    }

    // CH03-01: invisible private enum constructor in another file must not hijack bare VarOrEnumPattern.
    @TestCase
    func ch03_01_invisiblePrivateEnumConstructorNotMatchedAcrossFiles(): Unit {
        let fileA = """
package stream_de
private enum Secret {
    | Hidden
    | Other
}
public enum Visible {
    | Shown
}
private func matchInsideFileA(s: Secret): Int64 {
    match (s) {
        case Hidden => 1
        case Other => 2
    }
}
"""
        let fileBOk = """
package stream_de
public func bindHidden(x: Int64): Int64 {
    match (x) {
        case Hidden => Hidden + 1
    }
}
public func ifLetHidden(x: Int64): Int64 {
    if (let Hidden <- x) {
        return Hidden + 2
    }
    return 0
}
"""
        let (_, okRec, okErrors) = RunStreamDESemaFiles([("a.cj", fileA), ("b.cj", fileBOk)])
        @Expect(FormatStreamDEDiags(okRec), "")
        @Expect(okErrors, 0u64)

        let fileBVisibleMismatch = """
package stream_de
public func matchVisibleOnInt(x: Int64): Int64 {
    match (x) {
        case Shown => 1
        case _ => 0
    }
}
"""
        let (_, _, visibleErr) = RunStreamDESemaFiles([("a.cj", fileA), ("b.cj", fileBVisibleMismatch)])
        @Expect(visibleErr > 0u64)
    }

    // CH03-02: class-bounded generic with interface bound allows field write through immutable binding.
    @TestCase
    func ch03_02_genericClassAndInterfaceBoundAllowsFieldWrite(): Unit {
        let (_, okRec, okClassAndIface) = RunStreamDESema("""
open class Base {
    public var x: Int64 = 0
    public init() {}
}
open class SubBase <: Base {
    public init() {}
}
interface Tag {}
func writeDirect<T>(a: T): Unit where T <: Base & Tag {
    a.x = 42
}
func writeSubclassBound<T>(a: T): Unit where T <: Tag & SubBase {
    a.x = 99
}
""")
        @Expect(FormatStreamDEDiags(okRec), "")
        @Expect(okClassAndIface, 0u64)

        let (_, _, badIfaceOnly) = RunStreamDESema("""
interface HasMutProp {
    mut prop p: Int64
}
func writeIfaceOnly<T>(a: T): Unit where T <: HasMutProp {
    a.p = 1
}
""")
        @Expect(badIfaceOnly > 0u64)

        let (_, _, badStruct) = RunStreamDESema("""
struct Pair {
    public var x: Int64 = 0
}
func writeStruct(a: Pair): Unit {
    a.x = 1
}
""")
        @Expect(badStruct > 0u64)
    }

    // CH03-03: immutable-receiver walk stops at class-bounded generic T.
    @TestCase
    func ch03_03_classBoundedGenericStopsImmutableReceiverWalk(): Unit {
        let (_, okRec, okClassBound) = RunStreamDESema("""
struct Counter {
    public var n: Int64 = 0
    public mut func inc(): Unit { n += 1 }
}
open class Holder {
    public var c: Counter = Counter()
    public init() {}
}
interface Bumpable {
    mut func bump(): Unit
}
struct Wrap<T> where T <: Holder {
    public let h: T
    public init(h: T) { this.h = h }
}
func callDirect<T>(h: T): Unit where T <: Holder {
    h.c.inc()
}
func callThroughLetStruct<T>(w: Wrap<T>): Unit where T <: Holder {
    w.h.c.inc()
}
func callClassAndIface<T>(x: T): Unit where T <: Holder & Bumpable {
    x.bump()
}
""")
        @Expect(FormatStreamDEDiags(okRec), "")
        @Expect(okClassBound, 0u64)

        let (_, _, badLetStruct) = RunStreamDESema("""
struct Counter {
    public var n: Int64 = 0
    public mut func inc(): Unit { n += 1 }
}
func bad(c: Counter): Unit {
    c.inc()
}
""")
        @Expect(badLetStruct > 0u64)

        let (_, _, badIfaceOnly) = RunStreamDESema("""
interface Bumpable {
    mut func bump(): Unit
}
func badI<T>(x: T): Unit where T <: Bumpable {
    x.bump()
}
""")
        @Expect(badIfaceOnly > 0u64)
    }

    // CH05-03: trailing lambda g { } sets isBaseFunc just like g() { }, while let h = g is still rejected.
    @TestCase
    func ch05_03_trailingLambdaSetsIsBaseFunc(): Unit {
        let (_, _, okTrailing) = RunStreamDESema("""
func useTrailing(): Int64 {
    var x: Int64 = 1
    func g(cb: () -> Int64): Int64 {
        x = x + cb()
        return x
    }
    let a = g { => 1 }
    let b = g() { => 2 }
    return a + b
}
""")
        @Expect(okTrailing, 0u64)

        let (_, _, badEscape) = RunStreamDESema("""
func useEscape(): Unit {
    var x: Int64 = 1
    func g(cb: () -> Int64): Int64 {
        x = x + cb()
        return x
    }
    let h = g
    let _ = h
}
""")
        @Expect(badEscape > 0u64)
    }
}
