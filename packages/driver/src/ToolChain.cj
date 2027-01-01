package cjcj::driver

import std.collection.*
import std.sort.*
import cjcj::utils.InternalError
import cjcj::basic.{DEFAULT_POSITION, DiagnosticEngine, DiagKindRefactor}
import cjcj::basic.DiagFormat as BasicDiagFormat
import cjcj::option.DiagFormat as OptionDiagFormat

func StripPartitionPrefix(fileName: String): String {
    if (let Some(pos) <- fileName.indexOf("-")) {
        if (pos > 0 && pos + 1 < fileName.size) {
            var allDigits = true
            for (i in 0..pos) {
                let b = fileName[i]
                if (b < b'0' || b > b'9') {
                    allDigits = false
                    break
                }
            }
            if (allDigits) {
                return fileName[pos + 1..]
            }
        }
    }
    return fileName
}

private func GetElementFromOrderVector(
    orderVector: ArrayList<OrderedInput>, name: String
): Option<OrderedInput> {
    var index: Int64 = 0
    while (index < orderVector.size) {
        let item = orderVector[index]
        if (item.value == name) {
            orderVector.remove(at: index)
            return Some(item)
        }
        index++
    }
    return None
}

public open class ToolChain {
    protected let driver: Driver
    protected let driverOptions: DriverOptions
    protected let backendCmds: ArrayList<ToolBatch>
    private let cRuntimeLibraryPaths: ArrayList<String> = ArrayList<String>()
    private let libraryPaths: ArrayList<String> = ArrayList<String>()

    public init(driver: Driver, driverOptions: DriverOptions, backendCmds: ArrayList<ToolBatch>) {
        this.driver = driver
        this.driverOptions = driverOptions
        this.backendCmds = backendCmds
    }

    public open func InitializeLibraryPaths(): Unit {}
    public open func PrepareDependencyPath(): Bool { return false }
    public open func ProcessGeneration(input: ArrayList<TempFileInfo>): Bool {
        let _ = input
        return false
    }

    protected open func GetSharedLibraryExtension(): String { return ".so" }

    private func CompareLinkStrings(left: String, right: String): Ordering {
        if (left < right) {
            return Ordering.LT
        }
        if (left > right) {
            return Ordering.GT
        }
        return Ordering.EQ
    }

    private func CompareInputOrderTuples(left: (String, UInt64), right: (String, UInt64)): Ordering {
        if (left[1] < right[1]) {
            return Ordering.LT
        }
        if (left[1] > right[1]) {
            return Ordering.GT
        }
        return Ordering.EQ
    }

    protected func AddLinkOrderedSetValue(values: ArrayList<String>, value: String): Unit {
        for (existing in values) {
            if (existing == value) {
                return
            }
        }
        values.add(value)
    }

    protected func AppendSortedLinkOrderedSet(tool: Tool, values: ArrayList<String>): Unit {
        sort(values, by: { left: String, right: String => CompareLinkStrings(left, right) }, stable: true)
        for (value in values) {
            tool.AppendArg(value)
        }
    }

    protected func CheckAndAddPathTo(results: ArrayList<String>, path: String, base!: String = ""): Unit {
        let fullPath = if (base.isEmpty()) { path } else { FileUtil.JoinPath(base, path) }
        if (FileUtil.FileExist(fullPath)) {
            results.add(fullPath)
        }
    }

    protected func AddCRuntimeLibraryPath(path: String): Unit {
        CheckAndAddPathTo(cRuntimeLibraryPaths, path)
    }

    protected func GetCRuntimeLibraryPath(): ArrayList<String> {
        return cRuntimeLibraryPaths
    }

    protected func AddLibraryPath(path: String): Unit {
        if (!path.isEmpty()) {
            libraryPaths.add(path)
        }
    }

    protected func AddLibraryPaths(paths: ArrayList<String>): Unit {
        for (path in paths) {
            AddLibraryPath(path)
        }
    }

    protected func GetLibraryPaths(): ArrayList<String> {
        return libraryPaths
    }

    protected func GetDynamicLinkerPath(tripleInfo: TripleInfo): String {
        if (tripleInfo.os == OSType.LINUX) {
            if (tripleInfo.env == EnvironmentType.OHOS && tripleInfo.arch == ArchType.AARCH64) {
                return "/lib/ld-musl-aarch64.so.1"
            }
            if (tripleInfo.env == EnvironmentType.OHOS && tripleInfo.arch == ArchType.ARM32) {
                return "/lib/ld-musl-arm.so.1"
            }
            if (tripleInfo.env == EnvironmentType.OHOS && tripleInfo.arch == ArchType.X86_64) {
                return "/lib/ld-musl-x86_64.so.1"
            }
            if (tripleInfo.env == EnvironmentType.ANDROID) {
                return if (tripleInfo.arch == ArchType.ARM32) { "/system/bin/linker" } else { "/system/bin/linker64" }
            }
            if (tripleInfo.arch == ArchType.X86_64) {
                return "/lib64/ld-linux-x86-64.so.2"
            }
            if (tripleInfo.arch == ArchType.AARCH64) {
                return "/lib/ld-linux-aarch64.so.1"
            }
            if (tripleInfo.arch == ArchType.ARM32) {
                return "/lib/ld-linux.so.3"
            }
        }
        return ""
    }

    protected func GenerateLinkOptionsOfBuiltinLibs(tool: Tool): Unit {
        if (driverOptions.freestanding) {
            return
        }
        if (driverOptions.IsStaticStdLink()) {
            GenerateLinkOptionsOfBuiltinLibsForStaticLink(tool)
        } else {
            GenerateLinkOptionsOfBuiltinLibsForDyLink(tool)
        }
    }

    protected open func GenerateLinkOptionsOfBuiltinLibsForStaticLink(tool: Tool): Unit {
        let dynamicLibraries = ArrayList<String>()
        let staticLibraries = ArrayList<String>()
        let ltoBuiltInDependencies = ArrayList<String>()
        let dyDependencies = HashSet<String>()
        GatherAlwaysDynamicStdDependencies(driverOptions.directBuiltinDependencies, dyDependencies)
        GatherAlwaysDynamicStdDependencies(driverOptions.indirectBuiltinDependencies, dyDependencies)
        for (pkg in driverOptions.directBuiltinDependencies) {
            AppendStaticBuiltinLibrary(pkg, dynamicLibraries, staticLibraries, ltoBuiltInDependencies, dyDependencies)
        }
        for (pkg in driverOptions.indirectBuiltinDependencies) {
            AppendStaticBuiltinLibrary(pkg, dynamicLibraries, staticLibraries, ltoBuiltInDependencies, dyDependencies)
        }
        if (driverOptions.IsLTOEnabled()) {
            AppendSortedLinkOrderedSet(tool, ltoBuiltInDependencies)
        }
        tool.AppendArg("--start-group")
        AppendSortedLinkOrderedSet(tool, staticLibraries)
        tool.AppendArg("--end-group")
        AppendSortedLinkOrderedSet(tool, dynamicLibraries)
    }

    protected open func GenerateLinkOptionsOfBuiltinLibsForDyLink(tool: Tool): Unit {
        for (pkg in driverOptions.directBuiltinDependencies) {
            if (let Some(dynamicArg) <- BuiltinDynamicLinkArg(pkg)) {
                tool.AppendArg(dynamicArg)
            }
        }
        if (driverOptions.target.os == OSType.LINUX && !driverOptions.target.IsMinGW()) {
            tool.AppendArg("--as-needed")
        }
        for (pkg in driverOptions.indirectBuiltinDependencies) {
            if (let Some(dynamicArg) <- BuiltinDynamicLinkArg(pkg)) {
                tool.AppendArg(dynamicArg)
            }
        }
        if (driverOptions.target.os == OSType.LINUX && !driverOptions.target.IsMinGW()) {
            tool.AppendArg("--no-as-needed")
        }
    }

    private func GatherAlwaysDynamicStdDependencies(pkgs: HashSet<String>, dyDependencies: HashSet<String>): Unit {
        for (pkg in pkgs) {
            if (let Some(staticLib) <- LibCangjieFormat(pkg, ".a")) {
                if (staticLib == "libcangjie-std-ast.a") {
                    dyDependencies.add(staticLib)
                    if (driverOptions.target.os != OSType.WINDOWS) {
                        dyDependencies.add("libcangjie-std-core.a")
                        dyDependencies.add("libcangjie-std-collection.a")
                        dyDependencies.add("libcangjie-std-sort.a")
                        dyDependencies.add("libcangjie-std-math.a")
                    }
                }
            }
        }
    }

    private func AppendStaticBuiltinLibrary(
        pkg: String,
        dynamicLibraries: ArrayList<String>,
        staticLibraries: ArrayList<String>,
        ltoBuiltInDependencies: ArrayList<String>,
        dyDependencies: HashSet<String>
    ): Unit {
        if (let Some(staticLib) <- LibCangjieFormat(pkg, ".a")) {
            if (dyDependencies.contains(staticLib) && !driverOptions.linkStatic) {
                if (let Some(dynamicArg) <- BuiltinDynamicLinkArg(pkg)) {
                    AddLinkOrderedSetValue(dynamicLibraries, dynamicArg)
                }
                return
            }
            if (driverOptions.IsLTOEnabled()) {
                if (let Some(ffiLib) <- LTOCStdFFILib(staticLib)) {
                    AddLinkOrderedSetValue(staticLibraries, "-l:" + ffiLib)
                }
                AddLinkOrderedSetValue(ltoBuiltInDependencies,
                    FileUtil.ConvertFilenameToLtoLibCangjieFormat(pkg))
            } else if (driverOptions.EnableSanitizer()) {
                let cangjieLibPath = FileUtil.JoinPath(FileUtil.JoinPath(FileUtil.JoinPath(driver.cangjieHome, "lib"),
                    driverOptions.GetCangjieLibTargetPathName()), driverOptions.SanitizerTypeToShortString())
                AddLinkOrderedSetValue(staticLibraries, FileUtil.JoinPath(cangjieLibPath, staticLib))
            } else {
                AddLinkOrderedSetValue(staticLibraries, "-l:" + staticLib)
            }
            CheckOtherDependenciesOfStaticLib(staticLib, dynamicLibraries, staticLibraries)
        }
    }

    // A user-supplied object or archive can carry C++ FFI references. Keep
    // the hosted static link contract for those inputs and for legacy SDKs.
    protected func NeedsStaticCxxSupport(): Bool {
        return driverOptions.linkStatic && (!driverOptions.IsCangjieRuntimeABI() ||
            !driverOptions.inputObjs.isEmpty() || !driverOptions.inputLibraryOrder.isEmpty() ||
            !driverOptions.inputLinkOptionOrder.isEmpty() || !driverOptions.inputLinkOptionsOrder.isEmpty())
    }

    protected func CheckOtherDependenciesOfStaticLib(
        libName: String,
        dynamicLibraries: ArrayList<String>,
        staticLibraries: ArrayList<String>
    ): Unit {
        if (libName == "libcangjie-std-net.a") {
            if (driverOptions.target.IsMinGW()) {
                AddLinkOrderedSetValue(staticLibraries, "-l:libws2_32.a")
            }
        } else if (libName == "libcangjie-dynamicLoader-openssl.a") {
            if (!driverOptions.target.IsMinGW()) {
                AddLinkOrderedSetValue(dynamicLibraries, "-ldl")
            } else {
                AddLinkOrderedSetValue(dynamicLibraries, "-lcrypt32")
            }
        } else if (libName == "libcangjie-std-ffi.python.a") {
            AddLinkOrderedSetValue(dynamicLibraries, "-ldl")
        } else if (libName == "libcangjie-std-ast.a") {
            if (driverOptions.target.os == OSType.DARWIN || driverOptions.target.os == OSType.IOS) {
                AddLinkOrderedSetValue(staticLibraries, "-lcangjie-std-astFFI")
                if (driverOptions.target.os == OSType.IOS || !NeedsStaticCxxSupport()) {
                    AddLinkOrderedSetValue(dynamicLibraries, "-lc++")
                }
            } else {
                AddLinkOrderedSetValue(staticLibraries, "-l:libcangjie-std-astFFI.a")
                if (!NeedsStaticCxxSupport()) {
                    if (driverOptions.target.IsMinGW()) {
                        AddLinkOrderedSetValue(staticLibraries, "-l:libc++.a")
                    } else if (driverOptions.target.os == OSType.LINUX &&
                        driverOptions.target.env == EnvironmentType.GNU) {
                        AddLinkOrderedSetValue(dynamicLibraries, "-lstdc++")
                    }
                }
            }
            if (driverOptions.target.arch != ArchType.AARCH64 && driverOptions.target.os == OSType.LINUX &&
                driverOptions.target.env != EnvironmentType.OHOS &&
                driverOptions.target.env != EnvironmentType.ANDROID) {
                AddLinkOrderedSetValue(staticLibraries, "-lclang_rt-builtins")
            }
            if (driverOptions.target.os == OSType.LINUX &&
                driverOptions.target.env == EnvironmentType.ANDROID) {
                AddLinkOrderedSetValue(staticLibraries, "-lc++")
                AddLinkOrderedSetValue(staticLibraries, "-lunwind")
            } else if (!driverOptions.target.IsMacOS() && !driverOptions.target.IsMinGW()) {
                AddLinkOrderedSetValue(dynamicLibraries, "-lgcc_s")
            }
        }
    }

    private func LibCangjieBaseFormat(pkg: String): Option<String> {
        if (let Some(name) <- StandardLibName(pkg)) {
            if (let Some(pos) <- pkg.indexOf(".")) {
                return "cangjie-" + pkg[0..pos] + "-" + name
            }
            return "cangjie-" + name
        }
        let base = FileUtil.ConvertFilenameToLibCangjieBaseFormat(pkg)
        if (!base.isEmpty()) {
            return base
        }
        return None
    }

    protected func LibCangjieFormat(pkg: String, extension: String): Option<String> {
        if (let Some(base) <- LibCangjieBaseFormat(pkg)) {
            return "lib" + base + extension
        }
        return None
    }

    private func BuiltinDynamicLinkArg(pkg: String): Option<String> {
        if (driverOptions.target.os == OSType.DARWIN || driverOptions.target.os == OSType.IOS) {
            if (let Some(base) <- LibCangjieBaseFormat(pkg)) {
                return "-l:" + base
            }
            return None
        }
        if (let Some(libName) <- LibCangjieFormat(pkg, GetSharedLibraryExtension())) {
            return "-l:" + libName
        }
        return None
    }

    protected func LTOCStdFFILib(staticLib: String): Option<String> {
        return match (staticLib) {
            case "libcangjie-std-core.a" => "libcangjie-std-coreFFI.a"
            case "libcangjie-std-ast.a" => "libcangjie-std-astFFI.a"
            case "libcangjie-std-convert.a" => "libcangjie-std-convertFFI.a"
            case "libcangjie-std-fs.a" => "libcangjie-std-fsFFI.a"
            case "libcangjie-std-console.a" => "libcangjie-std-envFFI.a"
            case "libcangjie-std-math.a" => "libcangjie-std-mathFFI.a"
            case "libcangjie-std-time.a" => "libcangjie-std-timeFFI.a"
            case "libcangjie-std-posix.a" => "libcangjie-std-posixFFI.a"
            case "libcangjie-std-process.a" => "libcangjie-std-processFFI.a"
            case "libcangjie-std-env.a" => "libcangjie-std-envFFI.a"
            case "libcangjie-std-random.a" => "libcangjie-std-randomFFI.a"
            case "libcangjie-std-net.a" => "libcangjie-std-netFFI.a"
            case "libcangjie-std-objectpool.a" => "libcangjie-std-objectpoolFFI.a"
            case "libcangjie-std-unittest.a" => "libcangjie-std-unittestFFI.a"
            case "libcangjie-std-regex.a" => "libcangjie-std-regexFFI.a"
            case "libcangjie-std-collection.concurrent.a" => "libcangjie-std-collection.concurrentFFI.a"
            case "libcangjie-dynamicLoader-openssl.a" => "libcangjie-dynamicLoader-opensslFFI.a"
            case "libcangjie-std-runtime.a" => "libcangjie-std-runtimeFFI.a"
            case _ => None
        }
    }

    protected func AppendObjectsFromCompiled(tool: Tool, objFiles: ArrayList<TempFileInfo>,
        inputOrderTuples: ArrayList<(String, UInt64)>): Unit {
        let itemTuples = ArrayList<OrderedInput>()
        for (item in driverOptions.inputFileOrder) { itemTuples.add(item) }
        for (objFile in objFiles) {
            if (objFile.isFrontendOutput) {
                tool.AppendArg(objFile.filePath)
            } else {
                if (let Some(found) <- GetElementFromOrderVector(itemTuples, objFile.rawPath)) {
                    inputOrderTuples.add((objFile.filePath, found.index))
                } else {
                    InternalError("Input file not in inputFileOrder.")
                }
            }
        }
    }

    protected func AppendObjectsFromInput(inputOrderTuples: ArrayList<(String, UInt64)>): Unit {
        let itemTuples = ArrayList<OrderedInput>()
        for (item in driverOptions.inputFileOrder) { itemTuples.add(item) }
        for (obj in driverOptions.inputObjs) {
            if (let Some(found) <- GetElementFromOrderVector(itemTuples, obj)) {
                inputOrderTuples.add((found.value, found.index))
            } else {
                InternalError("Input object file not in inputFileOrder.")
            }
        }
    }

    protected func AppendLibrariesFromInput(inputOrderTuples: ArrayList<(String, UInt64)>): Unit {
        for (item in driverOptions.inputLibraryOrder) {
            inputOrderTuples.add(("-l" + item.value, item.index))
        }
    }

    protected func AppendLinkOptionFromInput(inputOrderTuples: ArrayList<(String, UInt64)>): Unit {
        for (item in driverOptions.inputLinkOptionOrder) {
            if (!item.value.isEmpty()) {
                inputOrderTuples.add((item.value, item.index))
            }
        }
    }

    protected func AppendLinkOptionsFromInput(inputOrderTuples: ArrayList<(String, UInt64)>): Unit {
        for (item in driverOptions.inputLinkOptionsOrder) {
            for (part in SplitString(item.value, " ")) {
                if (!part.isEmpty()) {
                    inputOrderTuples.add((part, item.index))
                }
            }
        }
    }

    // Upstream ToolChain.h:154: traverse the supplied dependency set.
    protected func ForEachBuiltinDependencies(dependencies: HashSet<String>, action: (String) -> Unit): Unit {
        for (dependency in dependencies) {
            action(dependency)
        }
    }

    protected func SortInputlibraryFileAndAppend(tool: Tool, objFiles: ArrayList<TempFileInfo>): Unit {
        let inputOrderTuples = ArrayList<(String, UInt64)>()
        AppendObjectsFromCompiled(tool, objFiles, inputOrderTuples)
        AppendObjectsFromInput(inputOrderTuples)
        AppendLibrariesFromInput(inputOrderTuples)
        AppendLinkOptionFromInput(inputOrderTuples)
        AppendLinkOptionsFromInput(inputOrderTuples)
        sort(inputOrderTuples, by: { left: (String, UInt64), right: (String, UInt64) =>
            CompareInputOrderTuples(left, right)
        }, stable: true)
        for (tuple in inputOrderTuples) {
            tool.AppendArg(tuple[0])
        }
    }

    public func WarnUnusedLinkerInputs(): Unit {
        if (driverOptions.inputObjs.isEmpty()) { return }
        let diag = DiagnosticEngine()
        diag.RegisterHandler(match (driverOptions.diagFormat) {
            case OptionDiagFormat.JSON => BasicDiagFormat.JSON
            case OptionDiagFormat.NO_COLOR => BasicDiagFormat.NO_COLOR
            case OptionDiagFormat.DEFAULT => BasicDiagFormat.DEFAULT
        })
        for (obj in driverOptions.inputObjs) {
            diag.DiagnoseRefactor(DiagKindRefactor.driver_warning_linker_input_unused, DEFAULT_POSITION, obj).Emit()
        }
        if (driverOptions.diagFormat == OptionDiagFormat.JSON) { diag.ReportErrorAndWarningCount() }
    }

    protected func GenerateObjTool(objFiles: ArrayList<TempFileInfo>): Unit {
        WarnUnusedLinkerInputs()
        if (objFiles.isEmpty()) {
            return
        }
        let output = GetOutputFileInfo(objFiles)
        let tool = Tool("CacheCopy", ToolType.INTERNAL_IMPLEMENTED, driverOptions.environment.allVariables)
        tool.AppendArg(objFiles[0].filePath)
        tool.AppendArg(output.filePath)
        backendCmds.add(MakeSingleToolBatch(tool))
    }

    protected func GetOutputFileInfo(objFiles: ArrayList<TempFileInfo>): TempFileInfo {
        // Faithful port of C++ ToolChain::GetOutputFileInfo (src/Driver/Toolchains/ToolChain.cpp:271-280):
        // a macro-definition package links to a 'lib-macro_<pkg>' dynamic library (O_MACRO), which the
        // macro evaluator dlopens by that exact name; it must not be named like an ordinary 'lib<pkg>'
        // shared library. --compile-macro sets outputMode = SHARED_LIB, so this case must win over it.
        let kind = if (driverOptions.compileMacroPackage) {
            TempFileKind.O_MACRO
        } else {
            match (driverOptions.outputMode) {
                case OutputMode.EXECUTABLE => TempFileKind.O_EXE
                case OutputMode.STATIC_LIB => TempFileKind.O_STATICLIB
                case OutputMode.SHARED_LIB => TempFileKind.O_DYLIB
                case OutputMode.CHIR => TempFileKind.O_CHIR
                case OutputMode.CJO => TempFileKind.O_CJO
                case OutputMode.OBJ => TempFileKind.O_OBJ
            }
        }
        return CreateNewFileInfoWrapper(objFiles, kind)
    }

    protected func CreateNewFileInfoWrapper(objFiles: ArrayList<TempFileInfo>, kind: TempFileKind): TempFileInfo {
        let base = if (objFiles.isEmpty()) {
            TempFileInfo(fileName: driverOptions.moduleName)
        } else {
            let name = if (objFiles[0].isFrontendOutput && !objFiles[0].isForeignInput && objFiles[0].isPartitionOutput) {
                StripPartitionPrefix(objFiles[0].fileName)
            } else {
                objFiles[0].fileName
            }
            TempFileInfo(fileName: name)
        }
        return TempFileManager.Instance().CreateNewFileInfo(base, kind)
    }

    protected func GetArchFolderName(arch: ArchType): String {
        return match (arch) {
            case ArchType.X86_64 => "lib64"
            case ArchType.AARCH64 => "lib64"
            case ArchType.ARM64 => "lib64"
            case ArchType.ARM32 => "lib"
            case ArchType.WASM32 => "lib"
            case ArchType.UNKNOWN => ""
        }
    }

    protected open func ComputeLibPaths(): ArrayList<String> {
        return ArrayList<String>()
    }

    protected open func ComputeBinPaths(): ArrayList<String> {
        let paths = ArrayList<String>()
        paths.add(FileUtil.JoinPath(driverOptions.sysroot, "bin"))
        paths.add(FileUtil.JoinPath(driverOptions.sysroot, "usr/bin"))
        return paths
    }

    protected func UsesMacroRuntimeRpath(): Bool {
        return driverOptions.compileMacroPackage &&
            driverOptions.target.os == OSType.LINUX && driverOptions.target.env == EnvironmentType.GNU
    }

    protected func GenerateRuntimePath(tool: Tool): Unit {
        if (driverOptions.freestanding) {
            return
        }
        let macroRuntimeRpath = UsesMacroRuntimeRpath()
        if (!driverOptions.useRuntimeRpath && !driverOptions.sanitizerEnableRpath && !macroRuntimeRpath) {
            return
        }
        if (driverOptions.IsCrossCompiling()) {
            return
        }
        if (macroRuntimeRpath) {
            // dlopen's caller is not the dependency loader of the opened DSO.
            // Put the search path on the actual macro producer, so its direct
            // and transitive dependencies inherit it before host LD_LIBRARY_PATH.
            // Use the public logical entry, just like the macro runtime consumer.
            // This is deliberately an SDK-bound artifact. OpenMacroLibrary
            // checks this first RPATH against the selected runtime before
            // loading existing/cached/explicit macros. A changed SDK requires
            // normal recompilation/relinking; copying the old SO is not that.
            let macroRuntimePath = FileUtil.JoinPath(
                FileUtil.GetCompilerRuntimeBasePath(driverOptions.executablePath),
                driverOptions.GetCangjieLibHostPathName())
            tool.AppendArg("--disable-new-dtags")
            tool.AppendArg("-rpath")
            tool.AppendArg(macroRuntimePath)
            return
        }
        let runtimePath = FileUtil.JoinPath(FileUtil.JoinPath(driver.cangjieHome, "runtime/lib"),
            driverOptions.GetCangjieLibTargetPathName())
        if (driverOptions.useRuntimeRpath) {
            tool.AppendArg("-rpath")
            tool.AppendArg(runtimePath)
        } else if (driverOptions.sanitizerEnableRpath) {
            let sanitizerRuntimePath = FileUtil.JoinPath(runtimePath, driverOptions.SanitizerTypeToShortString())
            tool.AppendArg("--disable-new-dtags")
            tool.AppendArg("-rpath")
            tool.AppendArg(sanitizerRuntimePath)
        }
    }

    protected func FindToolPath(toolName: String, paths: ArrayList<String>): String {
        return FileUtil.FindProgramByName(toolName, paths.toArray())
    }

    protected func FindOptionalCangjieLLVMToolPath(toolName: String): String {
        let paths = ArrayList<String>()
        paths.add(FileUtil.JoinPath(driver.cangjieHome, "third_party/llvm/bin"))
        return FindToolPath(toolName, paths)
    }

    protected func FindToolInToolchainDirs(toolName: String): String {
        if (driverOptions.toolChainPaths.isEmpty()) {
            return ""
        }
        return FindToolPath(toolName, driverOptions.toolChainPaths)
    }

    protected func FindCangjieLLVMToolPath(toolName: String): String {
        let toolPath = FindOptionalCangjieLLVMToolPath(toolName)
        if (toolPath.isEmpty()) {
            eprintln("error: not found `" + toolName + "` in search paths. Your Cangjie installation might be broken.")
        }
        return toolPath
    }

    protected func FindOptionalUserToolPath(toolName: String): String {
        let paths = ArrayList<String>()
        for (path in driverOptions.toolChainPaths) {
            paths.add(path)
        }
        if (driverOptions.customizedSysroot) {
            for (path in ComputeBinPaths()) {
                paths.add(path)
            }
        }
        for (path in driverOptions.environment.paths) {
            paths.add(path)
        }
        return FindToolPath(toolName, paths)
    }

    protected func ReportMissingUserTool(toolName: String): Unit {
        eprintln("error: not found `" + toolName + "` in search paths. You may add search path by `-B` option.")
    }

    protected func FindUserToolPath(toolName: String): String {
        let toolPath = FindOptionalUserToolPath(toolName)
        if (toolPath.isEmpty()) {
            ReportMissingUserTool(toolName)
        }
        return toolPath
    }

    protected open func GetClangRTProfileLibraryName(): String {
        return "libclang_rt-profile.a"
    }
}
