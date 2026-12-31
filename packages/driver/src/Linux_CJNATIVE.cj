package cjcj::driver

import std.collection.*
import cjcj::frontend.TryGetCodeGenBackend

internal func IsLldLinkerPath(ldPath: String): Bool {
    let linkerName = FileUtil.GetFileName(ldPath)
    return linkerName == "lld" || linkerName == "lld.exe" || linkerName.startsWith("lld-") ||
        linkerName == "ld.lld" || linkerName == "ld.lld.exe" || linkerName.startsWith("ld.lld-")
}

internal func ShouldEnableElfSafeICF(driverOptions: DriverOptions, ldPath: String): Bool {
    let level = GetEffectiveOptimizationLevel(driverOptions)
    let optimized = level == OptimizationLevel.O2 || level == OptimizationLevel.O3 ||
        level == OptimizationLevel.Os || level == OptimizationLevel.Oz
    let finalImage = driverOptions.outputMode == OutputMode.EXECUTABLE ||
        driverOptions.outputMode == OutputMode.SHARED_LIB
    if (!optimized || !finalImage || !IsLldLinkerPath(ldPath)) {
        return false
    }
    return driverOptions.target.os == OSType.LINUX &&
        (driverOptions.target.env == EnvironmentType.GNU ||
            driverOptions.target.env == EnvironmentType.NOT_AVAILABLE)
}

public open class Linux_CJNATIVE <: Gnu {
    public init(driver: Driver, driverOptions: DriverOptions, backendCmds: ArrayList<ToolBatch>) {
        super(driver, driverOptions, backendCmds)
    }

    protected override func GetGccCrtFilePair(): (String, String) {
        if (driverOptions.outputMode == OutputMode.EXECUTABLE || driverOptions.outputMode == OutputMode.SHARED_LIB) {
            return gccSharedCrtFilePair
        }
        return ("", "")
    }

    private func ConfigureElfLinkMode(tool: Tool): Unit {
        if (driverOptions.outputMode == OutputMode.SHARED_LIB) {
            tool.AppendArg("-shared")
        }
        if (driverOptions.outputMode == OutputMode.EXECUTABLE ||
            driverOptions.outputMode == OutputMode.SHARED_LIB) {
            let dynamicLinker = GetDynamicLinkerPath(driverOptions.target)
            if (!dynamicLinker.isEmpty()) {
                tool.AppendArg("-dynamic-linker")
                tool.AppendArg(dynamicLinker)
            }
        }
    }

    protected func AppendElfStripFlags(tool: Tool): Unit {
        // Post-link tools need the local symbols referenced by relocation records.
        tool.AppendArgIf(driverOptions.emitRelocs, "--emit-relocs")
        let keepSymbols = driverOptions.emitRelocs || driverOptions.enableBasicBlockAddressMap ||
            driverOptions.enableCompileDebug ||
            driverOptions.EnableSanitizer() ||
            driverOptions.IsSancovOptionEnabled() ||
            driverOptions.enableCoverage ||
            driverOptions.enablePgoInstrGen ||
            driverOptions.enableHotReload
        // Final executables default to `-s` when neither debug nor symbol-consuming
        // instrumentation is enabled; runtime stack traces and reflection use `.cjmetadata`,
        // not `.symtab`. Shared libraries keep `-x` so dynamic/global symbols remain intact.
        let stripAll = driverOptions.stripSymbolTable ||
            (driverOptions.outputMode == OutputMode.EXECUTABLE && !keepSymbols)
        tool.AppendArgIf(stripAll, "-s")
        tool.AppendArgIf(!stripAll && !driverOptions.enableCompileDebug, "--strip-debug")
        tool.AppendArgIf(!stripAll && !keepSymbols, "-x")
    }

    private func AppendElfPerformanceFlags(tool: Tool): Unit {
        if (!ShouldEnableElfSafeICF(driverOptions, ldPath)) {
            return
        }
        // Safe ICF folds identical code sections whose address is not semantically
        // observable (guided by .llvm_addrsig emitted by LLVM codegen). Never use
        // --icf=all, which would break function-pointer identity semantics.
        tool.AppendArg("--icf=safe")

        // Ubuntu 22.04 ships glibc 2.35, whose loader does not understand
        // DT_RELR. RELR is therefore explicit opt-in rather than a default.
        let relr = driverOptions.environment.allVariables.get("CJCJ_ENABLE_RELR") ?? ""
        if (relr == "1" || relr == "true") {
            tool.AppendArg("--pack-dyn-relocs=relr")
        }
    }

    protected open override func GenerateLinkingTool(
        objFiles: ArrayList<TempFileInfo>,
        gccLibPath: String,
        gccCrtFilePair: (String, String)
    ): Unit {
        let tool = Tool(ldPath, ToolType.BACKEND, driverOptions.environment.allVariables)
        tool.AppendArg("-o")
        tool.AppendArg(GetOutputFileInfo(objFiles).filePath)
        if (FileUtil.GetFileName(ldPath).contains("lld")) {
            tool.SetLdLibraryPath(FileUtil.JoinPath(FileUtil.GetDirPath(ldPath), "../lib"))
        }
        if (driverOptions.IsLTOEnabled()) {
            GenerateLinkOptionsForLTO(tool)
        } else if (driverOptions.EnableHwAsan()) {
            tool.AppendArg("-z")
            tool.AppendArg("notext")
        } else {
            tool.AppendArg("-z")
            tool.AppendArg("noexecstack")
        }
        AppendElfStripFlags(tool)
        tool.AppendArg("-m")
        tool.AppendArg(GetEmulation())
        tool.AppendArg("--hash-style=both")
        if (driverOptions.enableGcSections) {
            tool.AppendArg("--gc-sections")
            tool.AppendArg("-z")
            tool.AppendArg("start-stop-gc")
        }
        AppendElfPerformanceFlags(tool)

        ConfigureElfLinkMode(tool)
        if (driverOptions.outputMode == OutputMode.EXECUTABLE) {
            tool.AppendArg("-pie")
            if (let Some(crt1) <- FileUtil.FindFileByName("Scrt1.o", GetCRuntimeLibraryPath().toArray())) {
                tool.AppendArg(crt1)
            } else {
                tool.AppendArg("Scrt1.o")
            }
        }
        if (let Some(crti) <- FileUtil.FindFileByName("crti.o", GetCRuntimeLibraryPath().toArray())) {
            tool.AppendArg(crti)
        } else {
            tool.AppendArg("crti.o")
        }
        tool.AppendArg(GetGccLibFile(gccCrtFilePair[0], gccLibPath))
        if (driverOptions.fastMathMode) {
            let crtfastmathFilepath = GetGccLibFile("crtfastmath.o", gccLibPath)
            if (FileUtil.FileExist(crtfastmathFilepath)) {
                tool.AppendArg(crtfastmathFilepath)
            }
        }
        // Macro admission requires the selected SDK to be the first runtime
        // search path. Preserve user paths after it for private dependencies.
        // Ordinary shared/executable outputs retain their existing ordering.
        let macroRuntimeRpath = UsesMacroRuntimeRpath()
        if (macroRuntimeRpath) { GenerateRuntimePath(tool) }
        HandleLLVMLinkOptions(objFiles, gccLibPath, tool)
        if (!macroRuntimeRpath) { GenerateRuntimePath(tool) }
        tool.AppendArg(GetGccLibFile(gccCrtFilePair[1], gccLibPath))
        if (let Some(crtn) <- FileUtil.FindFileByName("crtn.o", GetCRuntimeLibraryPath().toArray())) {
            tool.AppendArg(crtn)
        } else {
            tool.AppendArg("crtn.o")
        }
        let inputs = HashSet<String>()
        if (HasClosedWPDInputs(tool, objFiles, inputs)) {
            // Prelink opt has not written the frontend modules yet. Validate
            // the complete set, including std, immediately before invoking lld.
            tool.AppendArgIfAtExecution("--lto-whole-program-visibility", { =>
                let backend = TryGetCodeGenBackend() ?? return false
                for (path in inputs) {
                    if (!backend.HasClosedInterfaceTables(path)) { return false }
                }
                return true
            })
        }
        FinalizeElfLinkBatch(tool, objFiles)
    }

    protected func FinalizeElfLinkBatch(tool: Tool, objFiles: ArrayList<TempFileInfo>): Unit {
        if (ShouldApplyElfLtoPackageVisibility(driverOptions)) {
            let candidates = CollectElfLinkBitcodeCandidates(tool, objFiles, driverOptions)
            let versionScript = TempFileManager.Instance().CreateTempFileWithExactName("lto_visible_pkgs.vers")
            let scriptPath = versionScript.filePath
            let opts = driverOptions
            tool.AppendArg("--version-script=" + scriptPath)
            let prepTool = Tool("LtoVisibilityVersionScript", driverOptions.environment.allVariables,
                { => WriteElfLtoVisibilityVersionScript(scriptPath, candidates, opts) })
            backendCmds.add(MakeSingleToolBatch(prepTool))
        }
        backendCmds.add(MakeSingleToolBatch(tool))
    }

    private func ResolveUserStaticLibraryForWPD(libName: String, searchDirs: ArrayList<String>): Option<String> {
        let candidates = ArrayList<String>()
        if (libName.startsWith(":")) {
            candidates.add(libName[1..])
        } else {
            candidates.add("lib" + libName + ".so")
            candidates.add("lib" + libName + ".a")
        }
        for (dir in searchDirs) {
            if (dir.isEmpty()) { continue }
            for (fileName in candidates) {
                let path = FileUtil.JoinPath(dir, fileName)
                if (FileUtil.FileExist(path) && !FileUtil.IsDir(path)) {
                    return Some(path)
                }
            }
        }
        return None
    }

    private func IsKnownNativeSupportArchive(arg: String): Bool {
        let name = if (arg.startsWith("-l:")) { arg[3..] } else { FileUtil.GetFileName(arg) }
        return name == "libcangjie-runtime.a" || name == "libcangjie-thread.a" ||
            (name.startsWith("libcangjie-std-") && name.endsWith("FFI.a")) ||
            (name.startsWith("libcangjie-stdx-") && name.endsWith("FFI.a"))
    }

    private func HasClosedWPDInputs(tool: Tool, objects: ArrayList<TempFileInfo>, inputs: HashSet<String>): Bool {
        let opts = driverOptions
        if (!opts.ShouldEmitWPDTypeTests() || opts.outputMode != OutputMode.EXECUTABLE ||
            !opts.IsStaticStdLink() || !DisablesLTOReflection(opts) || opts.EnableSanitizer()) {
            return false
        }
        // Native objects and opaque linker/backend overrides can introduce
        // implementations or change the effective reflection policy.
        if (!opts.inputObjs.isEmpty() || !opts.inputLinkOptionOrder.isEmpty() ||
            !opts.inputLinkOptionsOrder.isEmpty() || !opts.optArg.isEmpty() || !opts.llcArg.isEmpty() ||
            !opts.optPassOptions.isEmpty() || objects.isEmpty() ||
            (opts.directBuiltinDependencies.isEmpty() && opts.indirectBuiltinDependencies.isEmpty())) {
            return false
        }
        for (obj in objects) {
            if (!obj.filePath.endsWith(".bc")) { return false }
            inputs.add(obj.filePath)
            if ((!obj.isFrontendOutput || obj.isForeignInput) && !IsPureBitcodeOrArchive(obj.filePath)) {
                return false
            }
        }
        // Every user `-l<lib>` must resolve inside explicit search paths to a
        // verified LLVM bitcode file or pure-bitcode archive (fail closed on
        // unresolved libraries, shared libraries, or native `.a` archives).
        for (entry in opts.inputLibraryOrder) {
            let resolved = ResolveUserStaticLibraryForWPD(entry.value, opts.librarySearchPaths)
            if (let Some(path) <- resolved) {
                if (path.endsWith(".so") || !IsPureBitcodeOrArchive(path)) { return false }
                inputs.add(path)
            } else {
                return false
            }
        }
        // Check the selected inputs, not just -static-std: std.ast can move
        // several packages to DSOs. The native runtime supplies no std types.
        let args = HashSet<String>(tool.GetArgs())
        for (arg in args) {
            // ld.lld loads the pass plugin into its own process.
            if (arg.endsWith(".so") && arg != "-l:libcangjie-runtime.so" && !arg.startsWith("--load-pass-plugin=")) {
                return false
            }
            if (arg.endsWith(".bc") || (arg.endsWith(".a") && !IsKnownNativeSupportArchive(arg))) {
                inputs.add(arg)
            }
        }
        for (deps in [opts.directBuiltinDependencies, opts.indirectBuiltinDependencies]) {
            for (pkg in deps) {
                if (!pkg.endsWith(".cjo") || !args.contains(FileUtil.ConvertFilenameToLtoLibCangjieFormat(pkg))) {
                    return false
                }
            }
        }
        return args.contains("--cj-disable-lto-reflection")
    }

    protected override func AddSystemLibraryPaths(): Unit {
        if (driverOptions.IsCrossCompiling() && driverOptions.customizedSysroot) {
            AddLibraryPaths(ComputeLibPaths())
        }
        super.AddSystemLibraryPaths()
    }

    protected open override func AppendCRuntimeLibrarySearchPaths(tool: Tool): Unit {
        // Bundled ld.lld has no built-in SEARCH_DIR and no cjld.lds script.
        // Emit discovered C runtime library directories after user -L, SDK libs,
        // $LIBRARY_PATH, and gccLibPath so system dirs always have lowest precedence.
        // Android_CJNATIVE and Ohos_CJNATIVE manage their own sysroot/toolchain -L paths.
        if (driverOptions.target.os != OSType.LINUX ||
            driverOptions.target.env == EnvironmentType.ANDROID ||
            driverOptions.target.env == EnvironmentType.OHOS) {
            return
        }
        let seen = HashSet<String>()
        for (path in GetCRuntimeLibraryPath()) {
            if (path.isEmpty() || seen.contains(path) || !FileUtil.IsDir(path)) {
                continue
            }
            seen.add(path)
            tool.AppendArg("-L" + path)
        }
    }

    protected open override func GenerateLinkOptions(tool: Tool): Unit {
        if (driverOptions.freestanding) {
            tool.AppendArg("-lc")
            if (driverOptions.target.arch != ArchType.AARCH64) {
                tool.AppendArg("-lclang_rt-builtins")
            } else if (driverOptions.target.os == OSType.LINUX && driverOptions.target.env == EnvironmentType.GNU) {
                tool.AppendArg("-lgcc")
            }
            return
        }
        if (driverOptions.linkStatic) {
            if (driverOptions.EnableSanitizer()) {
                let cangjieLibPath = FileUtil.JoinPath(FileUtil.JoinPath(FileUtil.JoinPath(driver.cangjieHome, "lib"),
                    driverOptions.GetCangjieLibTargetPathName()), driverOptions.SanitizerTypeToShortString())
                tool.AppendArg(FileUtil.JoinPath(cangjieLibPath, "libcangjie-runtime.a"))
                tool.AppendArg(FileUtil.JoinPath(cangjieLibPath, "libcangjie-thread.a"))
            } else {
                tool.AppendArg("-l:libcangjie-runtime.a")
                tool.AppendArg("-l:libcangjie-thread.a")
            }
            if (NeedsStaticCxxSupport()) { tool.AppendArg("-lstdc++") }
            tool.AppendArg("-lpthread")
            tool.AppendArg("-ldl")
            tool.AppendArg("-lm")
            tool.AppendArg("-lc")
        } else {
            tool.AppendArg("-l:libcangjie-runtime.so")
            tool.AppendArg("-lm")
            tool.AppendArg("-lc")
        }
        if (driverOptions.target.arch != ArchType.AARCH64) {
            tool.AppendArg("-lclang_rt-builtins")
        } else if (driverOptions.target.os == OSType.LINUX && driverOptions.target.env == EnvironmentType.GNU) {
            tool.AppendArg("-lgcc")
        }
    }

    protected func GenerateLinkOptionsForLTO(tool: Tool): Unit {
        let setOptionHandler = { option: String => tool.AppendArg(option) }
        let setOptionsPass = ArrayList<ToolOptionType>()
        setOptionsPass.add(LLDSetLTOOptimizationLevelOptions)
        setOptionsPass.add(LLDSetLTOOptions)
        SetOptions(setOptionHandler, driverOptions, setOptionsPass)
        tool.AppendArgIf(driverOptions.enableBasicBlockAddressMap, "--lto-basic-block-address-map")

        var passesCollector = "--lto-newpm-passes="
        let passItems = ArrayList<String>()
        let handler = { option: String => passItems.add(option[1..]) }
        SetOptions(handler, driverOptions, OPTSetNewPassManagerOptions)
        // The Cangjie post-link pipeline (safepoints, statepoints, barriers)
        // lives in the pass plugin; ld.lld loads it and runs it as the LTO
        // optimization pipeline.
        let llvmHome = if (driverOptions.environment.cangjieHome.hasValue) {
            driverOptions.environment.cangjieHome.value
        } else {
            driver.cangjieHome
        }
        tool.AppendArg("--load-pass-plugin=" +
            FileUtil.JoinPath(llvmHome, "third_party/llvm/lib/" + GetPassPluginFileName(driverOptions.host.os)))
        // Always run the Cangjie post-link pipeline first; user/coverage
        // passes (--opt-pass, --coverage) are appended after it.
        let postlinkPipeline = GetLTOPostlinkPipeline(driverOptions)
        passesCollector += postlinkPipeline
        for (item in passItems) {
            if (item != postlinkPipeline) {
                passesCollector += "," + item
            }
        }
        tool.AppendArg(passesCollector)

        let optionSet = HashSet<String>()
        let setCompositeOption = { option: String =>
            if (!optionSet.contains(option)) {
                optionSet.add(option)
                tool.AppendArg("--mllvm")
                tool.AppendArg(option)
            }
        }
        let setCompositeOptionsPass = ArrayList<ToolOptionType>()
        setCompositeOptionsPass.add(OPTSetOptions)
        setCompositeOptionsPass.add(OPTSetCodeObfuscationOptions)
        setCompositeOptionsPass.add(OPTSetTransparentOptions)
        setCompositeOptionsPass.add(LLDSetPgoOptions)
        setCompositeOptionsPass.add(LLCSetOptions)
        setCompositeOptionsPass.add(LLCSetTransparentOptions)
        SetOptions(setCompositeOption, driverOptions, setCompositeOptionsPass)
    }
}
