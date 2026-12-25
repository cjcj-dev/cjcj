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
