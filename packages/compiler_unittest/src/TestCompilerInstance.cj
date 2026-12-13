package cjcj::compiler_unittest

import std.collection.*
import std.env.*
import cjcj::ast.*
import cjcj::chir.{ChirArenaPackage, ChirFuncArena, GLOBAL_VALUE_PREFIX}
import cjcj::driver.{GetApplicationPath, HostTripleInfo, StringifyEnvironment, ToolID, ToolName}
import cjcj::frontend.*
import cjcj::option.{EnvironmentType, MockMode, OutputMode}
import cjcj::utils.{FileUtil, GenerateRandomHexString}

public class TestCompileResult {
    public let ok: Bool
    public let diag: DiagnosticEngine
    public let instance: CompilerInstance
    public let packages: ArrayList<Package>
    public let sourcePath: String

    public init(ok: Bool, diag: DiagnosticEngine, instance: CompilerInstance, packages: ArrayList<Package>,
        sourcePath: String) {
        this.ok = ok
        this.diag = diag
        this.instance = instance
        this.packages = packages
        this.sourcePath = sourcePath
    }

    public func FirstPackage(): Option<Package> {
        if (packages.isEmpty()) {
            return None
        }
        return Some(packages[0])
    }
}

public func ConfigureTestCompilerPaths(opts: GlobalOptions): Unit {
    let compiler = ToolName(ToolID.CJC)
    let home = getVariable("CANGJIE_HOME") ?? ""
    if (!home.isEmpty()) {
        opts.executablePath = FileUtil.JoinPath(FileUtil.JoinPath(home, "bin"), compiler)
    } else {
        opts.executablePath = GetApplicationPath(compiler, StringifyEnvironment()) ??
            throw IllegalStateException("Set CANGJIE_HOME or add cjc to PATH to run compiler tests")
    }
    opts.cangjieHome = FileUtil.GetDirPath(FileUtil.GetDirPath(opts.executablePath))
}

private func NewTestSourcePath(): String {
    let dir = FileUtil.JoinPath(getTempDirectory().toString(), "cangjie-selfhost-unittest")
    return FileUtil.JoinPath(dir, "test_" + GenerateRandomHexString() + ".cj")
}

private func ConfigureInvocation(invocation: CompilerInvocation, sourcePath: String, mockOn: Bool): Unit {
    let opts = invocation.globalOptions
    opts.srcFiles.add(sourcePath)
    ConfigureTestCompilerPaths(opts)
    opts.host = HostTripleInfo()
    opts.target = HostTripleInfo()
    opts.outputMode = OutputMode.STATIC_LIB
    opts.output = sourcePath + ".a"
    opts.disableCodeGen = true
    opts.SetCompilationCachedPath()
    opts.UpdateCachedDirName("default")
    if (mockOn) {
        opts.mock = MockMode.ON
    }
}

public func CompileSource(code: String, stage!: CompileStage = CompileStage.GENERIC_INSTANTIATION,
    mockOn!: Bool = false, localMode!: Bool = false, arkTS!: Bool = false, importDir!: String = ""): TestCompileResult {
    let sourcePath = NewTestSourcePath()
    if (!FileUtil.WriteToFile(sourcePath, code)) {
        throw IllegalStateException("Cannot write compiler test source to " + sourcePath)
    }
    let diag = DiagnosticEngine()
    let invocation = CompilerInvocation()
    ConfigureInvocation(invocation, sourcePath, mockOn)
    if (!importDir.isEmpty()) { invocation.globalOptions.importPaths.add(importDir) }
    invocation.globalOptions.enableLocalMode = localMode
    let hostModules = FileUtil.JoinPath(invocation.globalOptions.cangjieHome + "/modules",
        invocation.globalOptions.GetCangjieLibTargetPathName())
    if (arkTS) {
        invocation.globalOptions.target.env = EnvironmentType.OHOS
        invocation.globalOptions.experimentalMode = true
    }
    let instance = CompilerInstance(invocation, diag)
    if (arkTS) { instance.cangjieModules = hostModules }
    instance.buildTrie = false
    let ok = instance.Compile(stage: stage)
    return TestCompileResult(ok, diag, instance, instance.GetSourcePackages(), sourcePath)
}

public func RequireArenaBody(pkg: ChirArenaPackage, name: String, mangled!: Bool = false): ChirFuncArena {
    let types = pkg.typeArena
    let symbol = types.strings.Lookup(if (mangled) { GLOBAL_VALUE_PREFIX + name } else { name }).getOrThrow()
    for (id in 0..pkg.FunctionCount()) {
        let fn = types.ReadFunction(id)
        let key = if (mangled) { fn.name } else { fn.sourceName }
        if (key == symbol && let Some(body) <- pkg.GetBody(id)) { return body }
    }
    throw IllegalStateException("missing CHIR body for " + name)
}

public func RequireFirstPackage(result: TestCompileResult): Package {
    if (let Some(pkg) <- result.FirstPackage()) {
        return pkg
    }
    throw IllegalStateException("compiler test produced no source package")
}

public func FindTopLevelFunc(pkg: Package, name: String): Option<FuncDecl> {
    for (file in pkg.files) {
        for (decl in file.decls) {
            if (let Some(funcDecl) <- (decl as FuncDecl)) {
                if (funcDecl.identifier.Val() == name) {
                    return Some(funcDecl)
                }
            }
        }
    }
    return None
}

public func RequireTopLevelFunc(pkg: Package, name: String): FuncDecl {
    if (let Some(funcDecl) <- FindTopLevelFunc(pkg, name)) {
        return funcDecl
    }
    throw IllegalStateException("missing top-level function: " + name)
}
