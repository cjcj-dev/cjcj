package cjcj::modules

import cjcj::ast.*
import cjcj::ast.Attribute as AstAttribute
import cjcj::basic.{DiagCategory, DiagKindRefactor, DiagnosticEngine, Position, SourceManager}
import cjcj::option.{ArchType, EnvironmentType, GlobalOptions, OSType, OptimizationLevel, Vendor}
import cjcj::utils.FileUtil
import std.collection.*
import std.fs.{Directory, remove}
import std.unittest.*
import std.unittest.testmacro.*

private class CrossHostMacroTestServices <: CjoDiagnostics & CjoTypeManager {
    private let sm = SourceManager()
    let diag = DiagnosticEngine()

    public init() {
        diag.SetSourceManager(sm)
        diag.SetIsEmitter(false)
    }

    public func GetErrorCount(): UInt64 { return diag.GetErrorCount() }
    public func AsBasicDiagnosticEngine(): DiagnosticEngine { return diag }
    public func GetSourceManager(): SourceManager { return sm }
    public func Diagnose(category: DiagCategory, pos: Position, message: String): Unit {
        let _ = (category, pos, message)
        diag.IncreaseErrorCount(category)
    }
    public func DiagnoseWithoutLocation(category: DiagCategory, message: String): Unit {
        let _ = message
        diag.IncreaseErrorCount(category)
    }
    public func DiagnoseRefactor(kind: DiagKindRefactor, pos: Position, arguments!: Array<String>): Unit {
        diag.DiagnoseRefactor(kind, pos, arguments: arguments).Emit()
    }
    public func NewWriterTypes(): CjoTypeManager { return this }
    public func AddArkTSImports(_: ArrayList<Package>, _: GlobalOptions, _: DiagnosticEngine,
        _: Option<SourceManager>, _: (String) -> Bool): Unit {}
    public func GetInvalidTy(): InvalidTy { return InvalidTy() }
    public func GetCStringTy(): CStringTy { return CStringTy() }
    public func GetPrimitiveTy(kind: TypeKind): PrimitiveTy { return PrimitiveTy(kind) }
    public func GetGenericsTy(gpd: GenericParamDecl): GenericsTy { return GenericsTy(gpd.identifier.Val(), gpd) }
    public func GetEnumTy(ed: EnumDecl, typeArgs!: Array<Ty>): EnumTy {
        return EnumTy(ed.identifier.Val(), ed, typeArgs)
    }
    public func GetStructTy(sd: StructDecl, typeArgs: Array<Ty>): StructTy {
        return StructTy(sd.identifier.Val(), sd, typeArgs)
    }
    public func GetTupleTy(typeArgs: Array<Ty>, isClosureTy!: Bool): TupleTy {
        return TupleTy(typeArgs, isClosureTy: isClosureTy)
    }
    public func GetFunctionTy(params: Array<Ty>, ret: Ty, cfg!: FuncTyConfig): FuncTy {
        return FuncTy(params, ret, cfg: cfg)
    }
    public func GetArrayTy(elemTy: Ty, dims: UInt64): ArrayTy { return ArrayTy(elemTy, dims) }
    public func GetVArrayTy(elemTy: Ty, size: Int64): VArrayTy { return VArrayTy(elemTy, size) }
    public func GetPointerTy(elemTy: Ty): PointerTy { return PointerTy(elemTy) }
    public func GetClassTy(cd: ClassDecl, typeArgs: Array<Ty>): ClassTy {
        return ClassTy(cd.identifier.Val(), cd, typeArgs)
    }
    public func GetClassThisTy(cd: ClassDecl, typeArgs: Array<Ty>): ClassThisTy {
        return ClassThisTy(cd.identifier.Val(), cd, typeArgs)
    }
    public func GetInterfaceTy(id: InterfaceDecl, typeArgs: Array<Ty>): InterfaceTy {
        return InterfaceTy(id.identifier.Val(), id, typeArgs)
    }
    public func GetTypeAliasTy(tad: TypeAliasDecl, typeArgs: Array<Ty>): TypeAliasTy {
        return TypeAliasTy(tad.identifier.Val(), tad, typeArgs)
    }
    public func ObtainsAliasType(_: Option<Node>): Option<Ty> { return None }
    public func SubstituteTypeAliasInTy(ty: Ty): Ty { return ty }
    public func PairIsOverrideOrImpl(_: Decl, _: Decl): Bool { return false }
    public func GetExtendDeclByMember(_: Decl, _: Ty): Option<ExtendDecl> { return None }
    public func Clear(): Unit {}
    public func ClearMapCache(): Unit {}

    public func HasDiagnosticContaining(needle: String): Bool {
        let categories = [
            DiagCategory.IMPORT_PACKAGE,
            DiagCategory.MODULE,
            DiagCategory.SEMA,
            DiagCategory.OTHER
        ]
        for (cat in categories) {
            for (d in diag.GetCategoryDiagnostic(cat)) {
                if (d.GetErrorMessage().contains(needle)) {
                    return true
                }
            }
        }
        return false
    }
}

private class CrossSdkFixture {
    let root: String
    let home: String
    let targetModules: String
    let hostModules: String
    let userMacroDir: String

    init(targetOs!: OSType = OSType.WASI) {
        this.root = Directory.createTemp("/tmp").toString()
        this.home = FileUtil.JoinPath(root, "sdk")
        let probeOpts = CrossSdkFixture.MakeCrossOptions(home, targetOs: targetOs)
        this.targetModules = FileUtil.JoinPath(FileUtil.JoinPath(home, "modules"),
            probeOpts.GetCangjieLibTargetPathName())
        this.hostModules = FileUtil.JoinPath(FileUtil.JoinPath(home, "modules"),
            probeOpts.GetCangjieLibHostPathName())
        this.userMacroDir = FileUtil.JoinPath(root, "user_macros")
        FileUtil.CreateDirs(FileUtil.JoinPath(targetModules, "std") + "/")
        FileUtil.CreateDirs(FileUtil.JoinPath(hostModules, "std") + "/")
        FileUtil.CreateDirs(FileUtil.JoinPath(home, "third_party/flatbuffers/modules") + "/")
        FileUtil.CreateDirs(userMacroDir + "/")
        populateCjos()
    }

    static func MakeCrossOptions(home: String, targetOs!: OSType = OSType.WASI,
        importPath!: String = "", jobs!: UInt64 = 1u64, freestanding!: Bool = false): GlobalOptions {
        let opts = GlobalOptions()
        opts.cangjieHome = home
        opts.freestanding = freestanding
        opts.implicitPrelude = true
        opts.jobs.hasValue = true
        opts.jobs.value = jobs
        opts.target.arch = ArchType.WASM32
        opts.target.vendor = Vendor.UNKNOWN
        opts.target.os = targetOs
        opts.target.apiLevel = ""
        opts.target.env = EnvironmentType.NOT_AVAILABLE
        if (!importPath.isEmpty()) {
            opts.importPaths.add(importPath)
        }
        return opts
    }

    static func AddImport(file: File, pkgName: String, item!: String = "*",
        isPublic!: Bool = false): ImportSpec {
        let spec = CreateImportSpec(pkgName, item, "")
        spec.DisableAttr(AstAttribute.IMPLICIT_ADD)
        spec.DisableAttr(AstAttribute.COMPILER_ADD)
        if (isPublic) {
            spec.DisableAttr(AstAttribute.PRIVATE)
            spec.EnableAttr(AstAttribute.PUBLIC)
            spec.modifier = Modifier(TokenKind.PUBLIC, file.begin)
        }
        spec.content.identifier = Identifier(item, file.begin, Position(1, 1, 2))
        spec.begin = file.begin
        spec.end = Position(1, 1, 2)
        spec.curFile = Some(file)
        spec.content.curFile = Some(file)
        file.imports.add(spec)
        return spec
    }

    static func AddPackageImport(file: File, prefixPaths: Array<String>, leaf: String): ImportSpec {
        let spec = ImportSpec()
        spec.content.kind = ImportKind.IMPORT_SINGLE
        for (part in prefixPaths) {
            spec.content.prefixPaths.add(part)
        }
        spec.content.identifier = Identifier(leaf, file.begin, Position(1, 1, 2))
        spec.EnableAttr(AstAttribute.PRIVATE)
        spec.begin = file.begin
        spec.end = Position(1, 1, 2)
        spec.curFile = Some(file)
        spec.content.curFile = Some(file)
        file.imports.add(spec)
        return spec
    }

    static func MakeSourcePackage(name: String, isMacro!: Bool = false,
        filePath!: String = "main.cj"): (Package, File) {
        let pkg = Package(name)
        pkg.isMacroPackage = isMacro
        let file = File()
        file.filePath = filePath
        file.fileName = filePath
        file.fileHash = UInt64(name.size) * 131u64 + UInt64(filePath.size) + 1u64
        file.begin = Position(1, 1, 1)
        file.curPackage = Some(pkg)
        pkg.files.add(file)
        return (pkg, file)
    }

    private func writeCjo(dir: String, pkgName: String, isMacro!: Bool = false,
        imports!: Array<(String, Bool)> = [], depStdPkgs!: Array<String> = []): Unit {
        let (pkg, file) = CrossSdkFixture.MakeSourcePackage(pkgName, isMacro: isMacro,
            filePath: pkgName + ".cj")
        for ((impPkg, isPublic) in imports) {
            let _ = CrossSdkFixture.AddImport(file, impPkg, isPublic: isPublic)
        }
        for (depStd in depStdPkgs) {
            pkg.AddDependentStdPkg(depStd)
        }
        let services = CrossHostMacroTestServices()
        let writerImports = ImportManager(services, services, GlobalOptions())
        let data = SerializePackageToCjoFlatBuffer(pkg, "", writerImports, false, OptimizationLevel.O0,
            diag: services, typeManager: services, serializingCommon: true)
        let outDir = if (pkgName.startsWith("std.")) { FileUtil.JoinPath(dir, "std") } else { dir }
        FileUtil.CreateDirs(outDir + "/")
        let cjoPath = FileUtil.JoinPath(outDir, FileUtil.ToCjoFileName(pkgName) + ".cjo")
        let ok = FileUtil.WriteBufferToASTFile(cjoPath, data)
        if (!ok) {
            throw IllegalStateException("failed to write test cjo: " + cjoPath)
        }
    }

    private func populateCjos(): Unit {
        // Target Wasm32 stdlib: omits host macro packages, deriving helpers, std.ast, and std.process.
        writeCjo(targetModules, "std.core")
        writeCjo(targetModules, "std.collection", imports: [("std.core", false)], depStdPkgs: ["std.core"])
        writeCjo(targetModules, "std.unittest", imports: [("std.core", false)], depStdPkgs: ["std.core"])

        // Host native stdlib: includes both common std packages and host-only macro/ast packages.
        writeCjo(hostModules, "std.core")
        writeCjo(hostModules, "std.collection", imports: [("std.core", false)], depStdPkgs: ["std.core"])
        writeCjo(hostModules, "std.ast", imports: [("std.collection", false)],
            depStdPkgs: ["std.core", "std.collection"])
        writeCjo(hostModules, "std.process", imports: [("std.core", false)], depStdPkgs: ["std.core"])
        writeCjo(hostModules, "std.deriving.impl",
            imports: [("std.ast", false), ("std.collection", false)],
            depStdPkgs: ["std.core", "std.ast", "std.collection"])
        writeCjo(hostModules, "std.deriving", isMacro: true,
            imports: [("std.deriving.impl", false), ("std.ast", false)])
        writeCjo(hostModules, "std.unittest.testmacro", isMacro: true,
            imports: [("std.ast", false), ("std.collection", false)])
        writeCjo(hostModules, "std.unittest.mock.mockmacro", isMacro: true,
            imports: [("std.ast", false), ("std.collection", false)])

        // User host-compiled macro packages passed through --import-path.
        writeCjo(userMacroDir, "user.mac", isMacro: true,
            imports: [("std.ast", false), ("std.process", false)])
        writeCjo(userMacroDir, "user.reexport_mac", isMacro: true,
            imports: [("std.ast", true)])
        writeCjo(userMacroDir, "user.helper", isMacro: false,
            imports: [("std.ast", false)], depStdPkgs: ["std.core", "std.ast"])
        writeCjo(userMacroDir, "user.helper_mac", isMacro: true,
            imports: [("user.helper", false)])
    }

    func cleanup(): Unit {
        remove(root, recursive: true)
    }
}

@Test
public class CrossHostMacroImportTest {
    @TestCase
    public func crossTargetResolvesStdMacroPackagesFromHostWithoutPollutingTargetDeps(): Unit {
        let fixture = CrossSdkFixture()
        try {
            for (jobs in [1u64, 4u64]) {
                let services = CrossHostMacroTestServices()
                let opts = CrossSdkFixture.MakeCrossOptions(fixture.home, jobs: jobs)
                let imports = ImportManager(services, services, opts)
                let (app, file) = CrossSdkFixture.MakeSourcePackage("app")
                let _ = CrossSdkFixture.AddImport(file, "std.deriving")
                // Package import without `.*` must still bind to host std.unittest.testmacro
                // rather than falling through to target std.unittest as a declaration import.
                let _ = CrossSdkFixture.AddPackageImport(file, ["std", "unittest"], "testmacro")
                let _ = CrossSdkFixture.AddImport(file, "std.unittest.mock.mockmacro")
                let _ = CrossSdkFixture.AddImport(file, "std.collection")

                let ok = imports.BuildIndex(fixture.targetModules, opts, ArrayList<Package>([app]))
                @Assert(ok, true)
                @Expect(services.GetErrorCount(), 0u64)

                // hostModules must never be exposed through target searchPath.
                for (entry in imports.GetSearchPath()) {
                    @Expect(entry != fixture.hostModules, true)
                }

                @Expect(imports.GetPackage("std.deriving").isSome(), true)
                @Expect(imports.GetPackage("std.deriving.impl").isSome(), true)
                @Expect(imports.GetPackage("std.unittest.testmacro").isSome(), true)
                @Expect(imports.GetPackage("std.unittest.mock.mockmacro").isSome(), true)
                @Expect(imports.GetPackage("std.ast").isSome(), true)

                let cjoPaths = imports.GetDepPkgCjoPaths()
                @Expect(cjoPaths["std.deriving"].startsWith(fixture.hostModules), true)
                @Expect(cjoPaths["std.deriving.impl"].startsWith(fixture.hostModules), true)
                @Expect(cjoPaths["std.unittest.testmacro"].startsWith(fixture.hostModules), true)
                @Expect(cjoPaths["std.unittest.mock.mockmacro"].startsWith(fixture.hostModules), true)
                @Expect(cjoPaths["std.ast"].startsWith(fixture.hostModules), true)
                // Target stdlib packages must always resolve from targetModules, never hostModules.
                @Expect(cjoPaths["std.core"].startsWith(fixture.targetModules), true)
                @Expect(cjoPaths["std.collection"].startsWith(fixture.targetModules), true)

                @Expect(imports.IsOnlyUsedByMacro("std.deriving"), true)
                @Expect(imports.IsOnlyUsedByMacro("std.deriving.impl"), true)
                @Expect(imports.IsOnlyUsedByMacro("std.unittest.testmacro"), true)
                @Expect(imports.IsOnlyUsedByMacro("std.unittest.mock.mockmacro"), true)
                @Expect(imports.IsOnlyUsedByMacro("std.ast"), true)
                @Expect(imports.IsOnlyUsedByMacro("std.collection"), false)

                let importedStdMacros = imports.GetImportedStdMacroPackages()
                @Expect(importedStdMacros.contains("std.deriving"), true)
                @Expect(importedStdMacros.contains("std.unittest.testmacro"), true)
                @Expect(importedStdMacros.contains("std.unittest.mock.mockmacro"), true)

                // Zero host-module pollution in target stdlib link dependencies.
                let directStd = imports.GetUsedSTDLibFiles(DepType.DIRECT)
                let indirectStd = imports.GetUsedSTDLibFiles(DepType.INDIRECT)
                let allUsedStd = HashSet<String>()
                allUsedStd.add(all: directStd)
                allUsedStd.add(all: indirectStd)
                @Expect(allUsedStd.contains(cjoPaths["std.core"]), true)
                @Expect(directStd.contains(cjoPaths["std.collection"]), true)
                for (path in allUsedStd) {
                    @Expect(path.startsWith(fixture.hostModules), false)
                }
                let depStdPkgs = app.GetAllDependentStdPkgs()
                @Expect(depStdPkgs.contains("std.core"), true)
                @Expect(depStdPkgs.contains("std.collection"), true)
                @Expect(depStdPkgs.contains("std.deriving"), false)
                @Expect(depStdPkgs.contains("std.deriving.impl"), false)
                @Expect(depStdPkgs.contains("std.unittest.testmacro"), false)
                @Expect(depStdPkgs.contains("std.unittest.mock.mockmacro"), false)
                @Expect(depStdPkgs.contains("std.ast"), false)
            }
        } finally {
            fixture.cleanup()
        }
    }

    @TestCase
    public func crossTargetUserMacroPrivateHostTransitiveImportsResolveAndStayIsolated(): Unit {
        let fixture = CrossSdkFixture()
        try {
            let services = CrossHostMacroTestServices()
            let opts = CrossSdkFixture.MakeCrossOptions(fixture.home, importPath: fixture.userMacroDir, jobs: 4u64)
            let imports = ImportManager(services, services, opts)
            let (app, file) = CrossSdkFixture.MakeSourcePackage("app")
            let _ = CrossSdkFixture.AddImport(file, "user.mac")
            let _ = CrossSdkFixture.AddImport(file, "user.helper_mac")

            let ok = imports.BuildIndex(fixture.targetModules, opts, ArrayList<Package>([app]))
            @Assert(ok, true)
            @Expect(services.GetErrorCount(), 0u64)
            @Expect(imports.GetPackage("user.mac").isSome(), true)
            @Expect(imports.GetPackage("user.helper_mac").isSome(), true)
            @Expect(imports.GetPackage("user.helper").isSome(), true)
            @Expect(imports.GetPackage("std.ast").isSome(), true)
            @Expect(imports.GetPackage("std.process").isSome(), true)
            @Expect(imports.IsOnlyUsedByMacro("user.helper"), true)
            @Expect(imports.IsOnlyUsedByMacro("std.ast"), true)
            @Expect(imports.IsOnlyUsedByMacro("std.process"), true)

            let cjoPaths = imports.GetDepPkgCjoPaths()
            @Expect(cjoPaths["std.ast"].startsWith(fixture.hostModules), true)
            @Expect(cjoPaths["std.process"].startsWith(fixture.hostModules), true)
            @Expect(cjoPaths["std.core"].startsWith(fixture.targetModules), true)

            for (path in imports.GetUsedSTDLibFiles(DepType.DIRECT)) {
                @Expect(path.startsWith(fixture.hostModules), false)
            }
            for (path in imports.GetUsedSTDLibFiles(DepType.INDIRECT)) {
                @Expect(path.startsWith(fixture.hostModules), false)
            }
            let depStdPkgs = app.GetAllDependentStdPkgs()
            @Expect(depStdPkgs.contains("std.core"), true)
            @Expect(depStdPkgs.contains("std.ast"), false)
            @Expect(depStdPkgs.contains("std.process"), false)
        } finally {
            fixture.cleanup()
        }
    }

    @TestCase
    public func crossTargetDirectGuestImportOfHostOnlyStdPackageFailsClosed(): Unit {
        let fixture = CrossSdkFixture()
        try {
            for (hostOnlyPkg in ["std.ast", "std.process"]) {
                let services = CrossHostMacroTestServices()
                let opts = CrossSdkFixture.MakeCrossOptions(fixture.home)
                let imports = ImportManager(services, services, opts)
                let (app, file) = CrossSdkFixture.MakeSourcePackage("app")
                let _ = CrossSdkFixture.AddImport(file, hostOnlyPkg)

                let ok = imports.BuildIndex(fixture.targetModules, opts, ArrayList<Package>([app]))
                @Expect(ok, false)
                @Expect(services.GetErrorCount() > 0u64, true)
                @Expect(services.HasDiagnosticContaining(hostOnlyPkg), true)
                @Expect(imports.GetPackage(hostOnlyPkg).isNone(), true)
            }
        } finally {
            fixture.cleanup()
        }
    }

    @TestCase
    public func crossTargetMixedMacroAndDirectGuestImportFailsClosedWithoutException(): Unit {
        let fixture = CrossSdkFixture()
        try {
            // Case 1: macro privately imports std.ast, then guest directly writes `import std.ast.*`.
            let services1 = CrossHostMacroTestServices()
            let opts1 = CrossSdkFixture.MakeCrossOptions(fixture.home, importPath: fixture.userMacroDir)
            let imports1 = ImportManager(services1, services1, opts1)
            let (app1, file1) = CrossSdkFixture.MakeSourcePackage("app1")
            let _ = CrossSdkFixture.AddImport(file1, "user.mac")
            let _ = CrossSdkFixture.AddImport(file1, "std.ast")
            let ok1 = imports1.BuildIndex(fixture.targetModules, opts1, ArrayList<Package>([app1]))
            @Expect(ok1, false)
            @Expect(services1.GetErrorCount() > 0u64, true)
            @Expect(services1.HasDiagnosticContaining("std.ast"), true)
            for (path in imports1.GetUsedSTDLibFiles(DepType.DIRECT)) {
                @Expect(path.startsWith(fixture.hostModules), false)
            }

            // Case 2: macro privately imports std.ast, then guest directly writes `import std.ast.Tokens`.
            let services2 = CrossHostMacroTestServices()
            let opts2 = CrossSdkFixture.MakeCrossOptions(fixture.home, importPath: fixture.userMacroDir)
            let imports2 = ImportManager(services2, services2, opts2)
            let (app2, file2) = CrossSdkFixture.MakeSourcePackage("app2")
            let _ = CrossSdkFixture.AddImport(file2, "user.mac")
            let _ = CrossSdkFixture.AddImport(file2, "std.ast", item: "Tokens")
            let ok2 = imports2.BuildIndex(fixture.targetModules, opts2, ArrayList<Package>([app2]))
            @Expect(ok2, false)
            @Expect(services2.GetErrorCount() > 0u64, true)
            @Expect(services2.HasDiagnosticContaining("std.ast"), true)

            // Case 3: macro privately imports user.helper (which imports std.ast), then guest
            // also imports user.helper directly — promoting user.helper must fail closed on std.ast.
            let services3 = CrossHostMacroTestServices()
            let opts3 = CrossSdkFixture.MakeCrossOptions(fixture.home, importPath: fixture.userMacroDir)
            let imports3 = ImportManager(services3, services3, opts3)
            let (app3, file3) = CrossSdkFixture.MakeSourcePackage("app3")
            let _ = CrossSdkFixture.AddImport(file3, "user.helper_mac")
            let _ = CrossSdkFixture.AddImport(file3, "user.helper")
            let ok3 = imports3.BuildIndex(fixture.targetModules, opts3, ArrayList<Package>([app3]))
            @Expect(ok3, false)
            @Expect(services3.GetErrorCount() > 0u64, true)
            @Expect(services3.HasDiagnosticContaining("std.ast"), true)
            for (path in imports3.GetUsedSTDLibFiles(DepType.INDIRECT)) {
                @Expect(path.startsWith(fixture.hostModules), false)
            }
        } finally {
            fixture.cleanup()
        }
    }

    @TestCase
    public func crossTargetMacroPublicReExportOfHostOnlyPackageFailsClosed(): Unit {
        let fixture = CrossSdkFixture()
        try {
            let services = CrossHostMacroTestServices()
            let opts = CrossSdkFixture.MakeCrossOptions(fixture.home, importPath: fixture.userMacroDir)
            let imports = ImportManager(services, services, opts)
            let (app, file) = CrossSdkFixture.MakeSourcePackage("app")
            let _ = CrossSdkFixture.AddImport(file, "user.reexport_mac")

            let ok = imports.BuildIndex(fixture.targetModules, opts, ArrayList<Package>([app]))
            @Expect(ok, false)
            @Expect(services.GetErrorCount() > 0u64, true)
            @Expect(services.HasDiagnosticContaining("std.ast"), true)
            for (path in imports.GetUsedSTDLibFiles(DepType.DIRECT)) {
                @Expect(path.startsWith(fixture.hostModules), false)
            }
            for (path in imports.GetUsedSTDLibFiles(DepType.INDIRECT)) {
                @Expect(path.startsWith(fixture.hostModules), false)
            }
        } finally {
            fixture.cleanup()
        }
    }

    @TestCase
    public func crossTargetCompilingMacroPackageItselfDoesNotUseHostFallback(): Unit {
        let fixture = CrossSdkFixture()
        try {
            for (pkgName in ["std.ast", "std.deriving"]) {
                let services = CrossHostMacroTestServices()
                let opts = CrossSdkFixture.MakeCrossOptions(fixture.home)
                let imports = ImportManager(services, services, opts)
                let (macroPkg, file) = CrossSdkFixture.MakeSourcePackage("my.mac", isMacro: true)
                let _ = CrossSdkFixture.AddImport(file, pkgName)

                let ok = imports.BuildIndex(fixture.targetModules, opts, ArrayList<Package>([macroPkg]))
                @Expect(ok, false)
                @Expect(services.GetErrorCount() > 0u64, true)
                @Expect(imports.GetPackage(pkgName).isNone(), true)
            }
        } finally {
            fixture.cleanup()
        }
    }

    @TestCase
    public func crossTargetScanDependencyAllowsStdMacroHostFallbackAndRejectsDirectAst(): Unit {
        let fixture = CrossSdkFixture()
        try {
            // Non-macro package importing std.deriving scans cleanly.
            let servicesOk = CrossHostMacroTestServices()
            let optsOk = CrossSdkFixture.MakeCrossOptions(fixture.home)
            let importsOk = ImportManager(servicesOk, servicesOk, optsOk)
            importsOk.UpdateSearchPath(fixture.targetModules)
            let (appOk, fileOk) = CrossSdkFixture.MakeSourcePackage("app")
            let _ = CrossSdkFixture.AddImport(fileOk, "std.deriving")
            let _ = importsOk.GeneratePkgDepInfo(appOk, exportCJO: false)
            @Expect(servicesOk.GetErrorCount(), 0u64)

            // Non-macro package directly importing std.ast fails closed.
            let servicesDirect = CrossHostMacroTestServices()
            let optsDirect = CrossSdkFixture.MakeCrossOptions(fixture.home)
            let importsDirect = ImportManager(servicesDirect, servicesDirect, optsDirect)
            importsDirect.UpdateSearchPath(fixture.targetModules)
            let (appDirect, fileDirect) = CrossSdkFixture.MakeSourcePackage("app")
            let _ = CrossSdkFixture.AddImport(fileDirect, "std.ast")
            let _ = importsDirect.GeneratePkgDepInfo(appDirect, exportCJO: false)
            @Expect(servicesDirect.GetErrorCount() > 0u64, true)

            // Non-macro package importing both std.deriving and std.ast still rejects std.ast.
            let servicesMixed = CrossHostMacroTestServices()
            let optsMixed = CrossSdkFixture.MakeCrossOptions(fixture.home)
            let importsMixed = ImportManager(servicesMixed, servicesMixed, optsMixed)
            importsMixed.UpdateSearchPath(fixture.targetModules)
            let (appMixed, fileMixed) = CrossSdkFixture.MakeSourcePackage("app")
            let _ = CrossSdkFixture.AddImport(fileMixed, "std.deriving")
            let _ = CrossSdkFixture.AddImport(fileMixed, "std.ast")
            let _ = importsMixed.GeneratePkgDepInfo(appMixed, exportCJO: false)
            @Expect(servicesMixed.GetErrorCount() > 0u64, true)

            // Macro package itself scanning with cross target does not use host fallback.
            let servicesMacro = CrossHostMacroTestServices()
            let optsMacro = CrossSdkFixture.MakeCrossOptions(fixture.home)
            let importsMacro = ImportManager(servicesMacro, servicesMacro, optsMacro)
            importsMacro.UpdateSearchPath(fixture.targetModules)
            let (macPkg, macFile) = CrossSdkFixture.MakeSourcePackage("my.mac", isMacro: true)
            let _ = CrossSdkFixture.AddImport(macFile, "std.deriving")
            let _ = importsMacro.GeneratePkgDepInfo(macPkg, exportCJO: false)
            @Expect(servicesMacro.GetErrorCount() > 0u64, true)
        } finally {
            fixture.cleanup()
        }
    }

    @TestCase
    public func crossTargetUpdateFileNodeImportInfoResolvesHostStdMacro(): Unit {
        let fixture = CrossSdkFixture()
        try {
            let services = CrossHostMacroTestServices()
            let opts = CrossSdkFixture.MakeCrossOptions(fixture.home)
            let imports = ImportManager(services, services, opts)
            let (app, oldFile) = CrossSdkFixture.MakeSourcePackage("app", filePath: "app.cj")
            let _ = CrossSdkFixture.AddImport(oldFile, "std.deriving")
            @Assert(imports.BuildIndex(fixture.targetModules, opts, ArrayList<Package>([app])), true)

            let newFile = File()
            newFile.filePath = "app.cj.macrocall"
            newFile.fileName = "app.cj.macrocall"
            newFile.fileHash = oldFile.fileHash ^ 0x9e3779b97f4a7c15u64
            newFile.begin = Position(2, 1, 1)
            let newSpec = CrossSdkFixture.AddImport(newFile, "std.deriving")
            imports.UpdateFileNodeImportInfo(app, oldFile, newFile)
            @Expect(imports.GetPackageNameByImport(newSpec), "std.deriving")
            @Expect(services.GetErrorCount(), 0u64)
        } finally {
            fixture.cleanup()
        }
    }

    @TestCase
    public func crossTargetWorksAcrossAllWasmTargetsAndFreestandingStaysDisabled(): Unit {
        for (targetOs in [OSType.WASI, OSType.WASIP2, OSType.WASIP3, OSType.JS]) {
            let fixture = CrossSdkFixture(targetOs: targetOs)
            try {
                let services = CrossHostMacroTestServices()
                let opts = CrossSdkFixture.MakeCrossOptions(fixture.home, targetOs: targetOs)
                let imports = ImportManager(services, services, opts)
                let (app, file) = CrossSdkFixture.MakeSourcePackage("app")
                let _ = CrossSdkFixture.AddImport(file, "std.deriving")
                @Assert(imports.BuildIndex(fixture.targetModules, opts, ArrayList<Package>([app])), true)
                @Expect(services.GetErrorCount(), 0u64)
                @Expect(imports.GetDepPkgCjoPaths()["std.deriving"].startsWith(fixture.hostModules), true)
            } finally {
                fixture.cleanup()
            }
        }

        let freestandingFixture = CrossSdkFixture()
        try {
            let services = CrossHostMacroTestServices()
            let opts = CrossSdkFixture.MakeCrossOptions(freestandingFixture.home, freestanding: true)
            opts.implicitPrelude = false
            let imports = ImportManager(services, services, opts)
            let (app, file) = CrossSdkFixture.MakeSourcePackage("app")
            let _ = CrossSdkFixture.AddImport(file, "std.deriving")
            let ok = imports.BuildIndex(freestandingFixture.targetModules, opts, ArrayList<Package>([app]))
            @Expect(ok, false)
            @Expect(services.GetErrorCount() > 0u64, true)
        } finally {
            freestandingFixture.cleanup()
        }
    }
}
