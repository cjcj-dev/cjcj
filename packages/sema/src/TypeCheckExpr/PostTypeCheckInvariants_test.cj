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
import cjcj::option.{GlobalOptions as OptionGlobalOptions, MaybeUInt64, OutputMode}
import cjcj::parse.Parser
import cjcj::sema.*
import cjcj::sema.Desugar.DesugarBeforeTypeCheck
import cjcj::utils.CORE_PACKAGE_NAME

private class InvariantTestDiagRecorder <: DiagnosticHandler {
    public let records = ArrayList<(DiagKindRefactor, String)>()
    public let lines = ArrayList<Int64>()

    public init(diag: DiagnosticEngine) {
        super(diag, DiagHandlerKind.LSP_HANDLER)
    }

    public override func HandleDiagnose(diagnostic: Diagnostic): Unit {
        records.add((diagnostic.rKind, diagnostic.errorMessage))
        lines.add(diagnostic.mainHint.range.begin.line)
        diag.IncreaseErrorCount(diagnostic.diagCategory)
    }
}

private class InvariantTestCjoDiagnostics <: CjoDiagnostics {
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

private class InvariantTestCjoTypeManager <: CjoTypeManager {
    private let impl: TypeManager

    public init(impl: TypeManager) {
        this.impl = impl
    }

    public func NewWriterTypes(): CjoTypeManager { return InvariantTestCjoTypeManager(TypeManager()) }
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

private func runFreestandingSemaWithHook(
    source: String,
    preTypeCheckMutator!: (Package) -> Unit = { _ => () },
    enableLocalMode!: Bool = false,
    pkgName!: String = "invariant_pkg",
    extraSource!: String = "",
    jobs!: MaybeUInt64 = MaybeUInt64()
): (Package, TypeManager, InvariantTestDiagRecorder, UInt64) {
    let opts = OptionGlobalOptions()
    opts.jobs = jobs
    opts.freestanding = true
    opts.implicitPrelude = false
    opts.disableReflection = true
    opts.outputMode = OutputMode.STATIC_LIB
    opts.enableLocalMode = enableLocalMode

    let sm = SourceManager()
    let diag = DiagnosticEngine()
    diag.SetSourceManager(sm)
    let recorder = InvariantTestDiagRecorder(diag)
    diag.RegisterHandler(recorder)

    let pkg = Package(pkgName)
    func addFile(name: String, text: String, hash: UInt64): Unit {
        let parser = Parser(sm.AddSource(name, text), text, diag, sm)
        parser.SetCompileOptions(opts)
        let file = parser.ParseTopLevel()
        file.fileName = name
        file.filePath = name
        file.fileHash = hash
        pkg.files.add(file)
        file.curPackage = Some(pkg)
    }
    addFile("invariant_fixture.cj", source, 957958u64)
    if (!extraSource.isEmpty()) { addFile("other.cj", extraSource, 957959u64) }
    AddCurFile(pkg)

    DesugarBeforeTypeCheck(pkg)
    preTypeCheckMutator(pkg)

    let tm = TypeManager()
    let cjoDiag = InvariantTestCjoDiagnostics(diag, sm)
    let cjoTm = InvariantTestCjoTypeManager(tm)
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
        if (!importedPkg.TestAttr(Attribute.IMPORTED)) { continue }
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
    }
    for (file in pkg.files) {
        if (!sharedGlobals.isEmpty()) { ci.SeedSharedImportedDeclMap(file.fileHash, sharedGlobals) }
        im.ForEachFileImportedDecl(file, { name, decls =>
            ci.AddResolvedImportedDecls(file.fileHash, name, decls)
        })
    }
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
    return (pkg, tm, recorder, diag.GetErrorCount())
}

private func hasInvariantDiagContaining(recorder: InvariantTestDiagRecorder, needle: String): Bool {
    for ((kind, msg) in recorder.records) {
        if (kind == DiagKindRefactor.sema_invalid_node_after_check && msg.contains(needle)) {
            return true
        }
    }
    return false
}

@Test
class PostTypeCheckInvariantsTest {
    @TestCase
    func nestedInstantiationConflictsKeepFileOrderAcrossWorkers(): Unit {
        // Revisit the same Box<T> site with a different outer substitution in each file.
        let first = #"
public struct Box<T> {
    public func pick(x: T): Unit {}
    public func pick(x: Int64): Unit {}
    public func put(x: T): Unit {}
    public func put(x: Bool): Unit {}
}
public struct Outer<T> {
    public func hold(x: Box<T>): Unit {}
}
public func one(x: Outer<Int64>): Unit {}
"#
        let second = "public func two(x: Outer<Bool>): Unit {}"
        for (jobs in [1u64, 8u64]) {
            let (_, _, recorder, errors) = runFreestandingSemaWithHook(first,
                extraSource: second, jobs: MaybeUInt64(jobs))
            @Assert(errors, 2u64)
            @Assert(recorder.records.size, 2)
            for ((kind, _) in recorder.records) {
                @Expect(kind == DiagKindRefactor.sema_generic_instantiation_causes_ambiguous_functions)
            }
            @Expect(recorder.lines[0] > recorder.lines[1])
        }
    }

    @TestCase
    func validInterfacePropertiesGenericsAndTryFinallyPassCleanly(): Unit {
        let source = #"
public interface HostView {
    prop handle: Int32
    func scale(factor: Int32): Int32
}

public func id<T>(value: T): T {
    value
}

public func useView(view: HostView): Int32 {
    try {
        id<Int32>(view.handle)
    } finally {
    }
}
"#
        let (pkg, tm, recorder, errors) = runFreestandingSemaWithHook(source)
        @Expect(errors, 0u64)
        @Expect(recorder.records.isEmpty())
        @Expect(CollectPostTypeCheckInvariants(pkg, tm).isEmpty())
    }

    @TestCase
    func catchesIssue957DuplicateSynthesizedGetterOnInterfaceDuringSema(): Unit {
        let source = #"
public interface HostView {
    prop handle: Int32
}

public func useView(view: HostView): Int32 {
    view.handle
}
"#
        // Reproduce #957: a pre-TypeCheck bridge synthesizes a getter on an abstract interface
        // property before DefaultMembers.AddSetterGetterInProp adds a second getter.
        let (_, _, recorder, errors) = runFreestandingSemaWithHook(source, preTypeCheckMutator: { pkg =>
            for (decl in pkg.files[0].decls) {
                if (let Some(iface) <- (decl as InterfaceDecl)) {
                    for (member in iface.GetMemberDecls()) {
                        if (let Some(pd) <- (member as PropDecl)) {
                            pd.outerDecl = Some(iface)
                            pd.EnableAttr(Attribute.ABSTRACT)
                            InsertPropGetterSignature(pd, Attribute.COMPILER_ADD)
                        }
                    }
                }
            }
        })
        @Expect(errors > 0u64)
        @Expect(hasInvariantDiagContaining(recorder,
            "duplicate synthesized getter on property 'handle' in interface 'HostView'"))
        @Expect(hasInvariantDiagContaining(recorder,
            "resolved getter for interface property 'HostView.handle'"))
    }

    @TestCase
    func catchesSlotlessOrDetachedInterfacePropertyGetterResolution(): Unit {
        let source = #"
public interface HostView {
    prop handle: Int32
}

public func useView(view: HostView): Int32 {
    view.handle
}
"#
        let (pkg, tm, _, baselineErrors) = runFreestandingSemaWithHook(source)
        @Assert(baselineErrors, 0u64)

        var hostIface: Option<InterfaceDecl> = None
        for (decl in pkg.files[0].decls) {
            if (let Some(iface) <- (decl as InterfaceDecl)) {
                hostIface = Some(iface)
            }
        }
        let iface = hostIface.getOrThrow()

        // Create a detached PropDecl + getter that was never registered in iface.GetMemberDecls().
        let detachedProp = PropDecl()
        detachedProp.identifier = SrcIdentifier("ghost")
        detachedProp.outerDecl = Some(iface)
        InsertPropGetterSignature(detachedProp, Attribute.COMPILER_ADD)
        let detachedGetter = detachedProp.getters[0]
        detachedGetter.SetTy(tm.GetFunctionTy([], TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT32)))

        let rewired = [false]
        Walker(pkg, visitPre: { node: Node =>
            if (let Some(call) <- (node as CallExpr)) {
                if ((let Some(resolved) <- call.resolvedFunction) && resolved.isGetter) {
                    call.resolvedFunction = Some(detachedGetter)
                    rewired[0] = true
                }
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
        @Assert(rewired[0])

        let diag = DiagnosticEngine()
        let recorder = InvariantTestDiagRecorder(diag)
        diag.RegisterHandler(recorder)
        let ok = CheckPostTypeCheckInvariants(pkg, diag, tm)
        @Expect(!ok)
        @Expect(diag.GetErrorCount() > 0u64)
        @Expect(hasInvariantDiagContaining(recorder, "is not owned by interface 'HostView'"))
    }

    @TestCase
    func catchesDuplicateSynthesizedClassMethodWhileAllowingDistinctOverload(): Unit {
        let source = #"
public struct Carrier {
    public var v: Int32 = 1
}

public func touch(c: Carrier): Int32 {
    c.v
}
"#
        let (pkg, tm, _, baselineErrors) = runFreestandingSemaWithHook(source)
        @Assert(baselineErrors, 0u64)

        let cls = ClassDecl()
        cls.identifier = SrcIdentifier("BridgeProxy")
        let clsBody = ClassBody()
        cls.body = Some(clsBody)
        let i32Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT32)
        let i64Ty = TypeManager.GetPrimitiveTy(TypeKind.TYPE_INT64)

        let makeSynthMethod = { paramTy: Ty =>
            let fn = FuncDecl()
            fn.identifier = SrcIdentifier("__cj_thunk")
            fn.outerDecl = Some(cls)
            fn.EnableAttr(Attribute.COMPILER_ADD)
            fn.SetTy(tm.GetFunctionTy([paramTy], paramTy))
            let fb = FuncBody()
            fb.paramLists.add(FuncParamList())
            fn.funcBody = Some(fb)
            fn
        }

        let m1 = makeSynthMethod(i32Ty)
        let mDistinct = makeSynthMethod(i64Ty)
        clsBody.decls.add(m1)
        clsBody.decls.add(mDistinct)
        pkg.files[0].decls.add(cls)

        let diagClean = DiagnosticEngine()
        let cleanRecorder = InvariantTestDiagRecorder(diagClean)
        diagClean.RegisterHandler(cleanRecorder)
        @Expect(CheckPostTypeCheckInvariants(pkg, diagClean, tm))
        @Expect(diagClean.GetErrorCount(), 0u64)

        // Now inject an exact duplicate synthesized method with the same signature.
        clsBody.decls.add(makeSynthMethod(i32Ty))
        let diagDup = DiagnosticEngine()
        let dupRecorder = InvariantTestDiagRecorder(diagDup)
        diagDup.RegisterHandler(dupRecorder)
        @Expect(!CheckPostTypeCheckInvariants(pkg, diagDup, tm))
        @Expect(diagDup.GetErrorCount(), 1u64)
        @Expect(hasInvariantDiagContaining(dupRecorder,
            "duplicate synthesized method '__cj_thunk' in class 'BridgeProxy' without distinct overload"))
    }

    @TestCase
    func catchesIssue958UntypedZeroPosSyntheticExprInBodyAndDesugarTree(): Unit {
        let source = #"
public let globalSeed: Int32 = 11

public func compute(x: Int32): Int32 {
    x
}
"#
        let (pkg, tm, _, baselineErrors) = runFreestandingSemaWithHook(source)
        @Assert(baselineErrors, 0u64)

        // Case 1: inject a (0,0,0) untyped synthetic RefExpr inside compute's checked body.
        var computeBodyOpt: Option<Block> = None
        var seedVarOpt: Option<VarDecl> = None
        for (decl in pkg.files[0].decls) {
            if ((let Some(fd) <- (decl as FuncDecl)) && fd.identifier.Val() == "compute") {
                computeBodyOpt = fd.funcBody.flatMap({ fb => fb.body })
            } else if ((let Some(vd) <- (decl as VarDecl)) && vd.identifier.Val() == "globalSeed") {
                seedVarOpt = Some(vd)
            }
        }
        let computeBody = computeBodyOpt.getOrThrow()
        let untypedSynthetic = RefExpr()
        computeBody.body.add(untypedSynthetic, at: 0)

        let diag1 = DiagnosticEngine()
        let rec1 = InvariantTestDiagRecorder(diag1)
        diag1.RegisterHandler(rec1)
        @Expect(!CheckPostTypeCheckInvariants(pkg, diag1, tm))
        @Expect(diag1.GetErrorCount(), 1u64)
        @Expect(hasInvariantDiagContaining(rec1, "untyped synthetic 'ref_expr'"))
        @Expect(hasInvariantDiagContaining(rec1, "in function 'compute'"))

        computeBody.body.remove(at: 0)

        // Case 2: attach a (0,0,0) synthetic desugarExpr with unresolved IdealTy onto globalSeed's initializer.
        let seedInit = seedVarOpt.getOrThrow().initializer.getOrThrow()
        let badDesugarCall = CallExpr()
        badDesugarCall.SetTy(TypeManager.GetPrimitiveTy(TypeKind.TYPE_IDEAL_INT))
        seedInit.desugarExpr = Some(badDesugarCall)

        let diag2 = DiagnosticEngine()
        let rec2 = InvariantTestDiagRecorder(diag2)
        diag2.RegisterHandler(rec2)
        @Expect(!CheckPostTypeCheckInvariants(pkg, diag2, tm))
        @Expect(diag2.GetErrorCount(), 1u64)
        @Expect(hasInvariantDiagContaining(rec2, "untyped synthetic 'call_expr'"))
        @Expect(hasInvariantDiagContaining(rec2, "in variable 'globalSeed'"))
    }

    @TestCase
    func allowsPrimaryCtorWithLocalModeExclaveOverloadsAndModalProperties(): Unit {
        let source = #"
package std.core

public interface Any {}
public interface CType {}

public open class Object <: Any {
    public const init() {}
    public exclave const init(this @local!) {}
    public exclave const init(this @local?) {}
}

public class IterData {
    public var pos: Int64 = 0
}

public class LocalIter {
    LocalIter(let data: IterData) {}

    exclave init(this @local!, data: IterData @local!) {
        this.data = data
    }

    exclave init(this @local?, data: IterData @local?) {
        this.data = data
    }

    public prop current: IterData {
        get() {
            data
        }
    }

    public prop current: IterData @local! {
        get() {
            exclave { data }
        }
    }

    public prop current: IterData @local? {
        get() {
            exclave { data }
        }
    }
}
"#
        let (pkg, tm, recorder, errors) = runFreestandingSemaWithHook(
            source, enableLocalMode: true, pkgName: "std.core")
        @Expect(errors, 0u64)
        @Expect(recorder.records.isEmpty())
        @Expect(CollectPostTypeCheckInvariants(pkg, tm).isEmpty())
    }

    @TestCase
    func catchesDuplicateSynthesizedLocalModeOverloadsWithIdenticalQualifiers(): Unit {
        let source = #"
package std.core

public interface Any {}
public interface CType {}

public open class Object <: Any {
    public const init() {}
    public exclave const init(this @local!) {}
    public exclave const init(this @local?) {}
}

public class IterData {
    public var pos: Int64 = 0
}

public class LocalBox {
    public var data: IterData
    public init(data: IterData) {
        this.data = data
    }
    public prop item: IterData @local! {
        get() {
            exclave { data }
        }
    }
}
"#
        let (pkg, tm, _, baselineErrors) = runFreestandingSemaWithHook(
            source, enableLocalMode: true, pkgName: "std.core")
        @Assert(baselineErrors, 0u64)

        var dataTyOpt: Option<Ty> = None
        var boxClsOpt: Option<ClassDecl> = None
        for (decl in pkg.files[0].decls) {
            if (let Some(cls) <- (decl as ClassDecl)) {
                if (cls.identifier.Val() == "IterData") {
                    dataTyOpt = cls.GetTy()
                } else if (cls.identifier.Val() == "LocalBox") {
                    boxClsOpt = Some(cls)
                }
            }
        }
        let dataTy = dataTyOpt.getOrThrow()
        let boxCls = boxClsOpt.getOrThrow()
        let boxBody = boxCls.body.getOrThrow()
        let unitTy = TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)

        let makeModalSynthMethod = { receiverMode: ASTMode, paramMode: ASTMode =>
            let fn = FuncDecl()
            fn.identifier = SrcIdentifier("probe")
            fn.outerDecl = Some(boxCls)
            fn.EnableAttr(Attribute.COMPILER_ADD)
            var cfg = FuncTyConfig()
            cfg.paramModes = [paramMode]
            fn.SetTy(tm.GetFunctionTy([dataTy], unitTy, cfg: cfg))
            let fb = FuncBody()
            let pl = FuncParamList()
            if (receiverMode != ASTMode.NOT) {
                pl.receiverModal = Some(ASTModalInfo(receiverMode, Position(), Position(), Position()))
            }
            fb.paramLists.add(pl)
            fn.funcBody = Some(fb)
            fn
        }

        // Distinct local-mode receiver and parameter qualifiers must be accepted.
        boxBody.decls.add(makeModalSynthMethod(ASTMode.NOT, ASTMode.NOT))
        boxBody.decls.add(makeModalSynthMethod(ASTMode.FULL, ASTMode.FULL))
        boxBody.decls.add(makeModalSynthMethod(ASTMode.HALF, ASTMode.HALF))
        boxBody.decls.add(makeModalSynthMethod(ASTMode.NOT, ASTMode.FULL))

        let diagClean = DiagnosticEngine()
        let cleanRecorder = InvariantTestDiagRecorder(diagClean)
        diagClean.RegisterHandler(cleanRecorder)
        @Expect(CheckPostTypeCheckInvariants(pkg, diagClean, tm))
        @Expect(diagClean.GetErrorCount(), 0u64)

        // Injecting a duplicate synthesized method with identical local-mode qualifiers must be caught.
        boxBody.decls.add(makeModalSynthMethod(ASTMode.FULL, ASTMode.FULL))
        let diagDup = DiagnosticEngine()
        let dupRecorder = InvariantTestDiagRecorder(diagDup)
        diagDup.RegisterHandler(dupRecorder)
        @Expect(!CheckPostTypeCheckInvariants(pkg, diagDup, tm))
        @Expect(diagDup.GetErrorCount(), 1u64)
        @Expect(hasInvariantDiagContaining(dupRecorder,
            "duplicate synthesized method 'probe' in class 'LocalBox' without distinct overload"))

        // Injecting a duplicate property with identical local-mode qualifier must also be caught.
        let dupProp = PropDecl()
        dupProp.identifier = SrcIdentifier("item")
        dupProp.outerDecl = Some(boxCls)
        dupProp.resolvedMode = ASTMode.FULL
        dupProp.EnableAttr(Attribute.COMPILER_ADD)
        boxBody.decls.add(dupProp)
        let diagDupProp = DiagnosticEngine()
        let dupPropRecorder = InvariantTestDiagRecorder(diagDupProp)
        diagDupProp.RegisterHandler(dupPropRecorder)
        @Expect(!CheckPostTypeCheckInvariants(pkg, diagDupProp, tm))
        @Expect(hasInvariantDiagContaining(dupPropRecorder,
            "duplicate property 'item' in class 'LocalBox'"))
    }

    @TestCase
    func builtinCallArgumentsStayTypedAfterLambdaBodyReCheck(): Unit {
        // Buf mirrors the constructor overloads of core Array.
        let source = #"
public struct Buf<T> {
    public let size: Int64
    public init(size: Int64, repeat!: T) { this.size = size }
    public init(size: Int64, initElement: (Int64) -> T) { this.size = size }
}

func one(f: (Int64) -> Bool): Bool { f(0) }
func pick(f: (Int64) -> CString): Int64 { 1 }
func pick(f: Int64): Int64 { 2 }
func use(value: Bool): Int64 { 1 }
func use(value: Int64): Int64 { value }

public func cstringElement(): Int64 { Buf<CString>(1, { _ => CString(CPointer<UInt8>()) }).size }
public func boolElement(): Int64 { Buf<Bool>(1, { _ => CString(CPointer<UInt8>()).isNull() }).size }
public func repeatedElement(): Int64 { Buf<CString>(1, repeat: CString(CPointer<UInt8>())).size }
public func typedParam(): Int64 { Buf<CString>(1, { _: Int64 => CString(CPointer<UInt8>()) }).size }
public func localArg(): Int64 { Buf<CString>(1, { _ => let p = CPointer<UInt8>(); CString(p) }).size }
public func nestedLambda(): Int64 { Buf<CString>(1, { _ => let g = { => CString(CPointer<UInt8>()) }; g() }).size }
public func varrayArg(): Int64 { Buf<Int64>(1, { _ => let v = VArray<Int64, $2>(repeat: 3); v[0] }).size }
public func singleCandidate(): Int64 { use(one({ _ => CString(CPointer<UInt8>()).isNull() })) }
public func overloadedCallee(): Int64 { use(pick({ _ => CString(CPointer<UInt8>()) })) }
"#
        let (pkg, _, recorder, errors) = runFreestandingSemaWithHook(source)
        @Expect(errors, 0u64)
        @Expect(recorder.records.isEmpty())
        @Expect(ASTTypeValidator().Validate(pkg), true)
    }
}
