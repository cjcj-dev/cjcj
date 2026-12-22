package cjcj::driver

import std.collection.*

public const DARWIN_DEFAULT_DEPLOYMENT_VERSION: String = "12.0.0"
public const DARWIN_DEFAULT_SDK_VERSION: String = "12"
public const IOS_DEFAULT_DEPLOYMENT_VERSION: String = "17.5.0"
public const IOS_DEFAULT_SDK_VERSION: String = "17.5"

public open class Darwin_CJNATIVE <: MachO {
    public init(driver: Driver, driverOptions: DriverOptions, backendCmds: ArrayList<ToolBatch>) {
        super(driver, driverOptions, backendCmds)
    }

    protected open override func DefaultDarwinSDKVersion(): String {
        return DARWIN_DEFAULT_SDK_VERSION
    }

    protected open func AppendPlatformVersionArgs(tool: Tool, sdkVersion: String): Unit {
        tool.AppendArg("-platform_version")
        tool.AppendArg("macos")
        tool.AppendArg(DARWIN_DEFAULT_DEPLOYMENT_VERSION)
        tool.AppendArg(sdkVersion)
    }

    protected open override func AddSystemLibraryPaths(): Unit {
        if (driverOptions.IsCrossCompiling() && driverOptions.customizedSysroot) {
            AddLibraryPaths(ComputeLibPaths())
        }
        super.AddSystemLibraryPaths()
    }

    protected func GenerateLinkOptionsForLTO(tool: Tool): Unit {
        let setOptionHandler = { option: String => tool.AppendArg(option) }
        SetOptions(setOptionHandler, driverOptions, LLDSetLTOOptimizationLevelOptions)
        if (driverOptions.IsFullLTOEnabled()) {
            tool.AppendArg("-mllvm")
            tool.AppendArg("-cangjie-full-lto")
        }
        if (GetEffectiveOptimizationLevel(driverOptions) == OptimizationLevel.O2) {
            tool.AppendArg("-mllvm")
            tool.AppendArg("--cj-safepoint-outline=false")
        }
        tool.AppendArg("-mllvm")
        tool.AppendArg("--cj-lto-opt")
        // Load the Cangjie pass plugin and run the Cangjie post-link pipeline
        // as the LTO optimization pipeline, matching Linux. The plugin is loaded
        // into ld64.lld, so its file type follows the host rather than the target.
        let llvmHome = if (driverOptions.environment.cangjieHome.hasValue) {
            driverOptions.environment.cangjieHome.value
        } else {
            driver.cangjieHome
        }
        let pluginExtension = if (driverOptions.host.os == OSType.WINDOWS) { ".dll" }
            else if (IsDarwinHost()) { ".dylib" } else { ".so" }
        tool.AppendArg("--load-pass-plugin=" +
            FileUtil.JoinPath(llvmHome, "third_party/llvm/lib/libcjcj-llvm-passes-plugin" + pluginExtension))
        var passesCollector = "--lto-newpm-passes=cangjie-lto-postlink"
        let passItems = ArrayList<String>()
        SetOptions({ option: String => passItems.add(option[1..]) }, driverOptions, OPTSetNewPassManagerOptions)
        for (item in passItems) {
            if (item != "cangjie-lto-postlink") {
                passesCollector += "," + item
            }
        }
        tool.AppendArg(passesCollector)

        if (driverOptions.IsLTOPkgVisibilityEnabled() || driverOptions.IsCompileAsExeEnabled()) {
            let visiblePackages = driverOptions.GetLtoVisiblePkgs()
            if (!visiblePackages.isEmpty()) {
                let packages = ArrayList<String>()
                for (pkg in visiblePackages) {
                    packages.add(pkg)
                }
                tool.AppendArg("--visible-pkgs=" + JoinStrings(packages, ","))
            } else {
                tool.AppendArg("--visible-pkgs=")
            }
        }

        let optionSet = HashSet<String>()
        let setCompositeOption = { option: String =>
            if (!optionSet.contains(option)) {
                optionSet.add(option)
                tool.AppendArg("-mllvm")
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

    protected open override func GenerateArchiveTool(objFiles: ArrayList<TempFileInfo>): Bool {
        if (!driverOptions.ShouldEmitStaticLibInLTO()) {
            return super.GenerateArchiveTool(objFiles)
        }
        let ltoObject = GenerateStaticLibObjects(objFiles)
        let archiveTool = Tool(arPath, ToolType.BACKEND, driverOptions.environment.allVariables)
        if (IsBundledLlvmAr()) {
            archiveTool.SetLdLibraryPath(FileUtil.JoinPath(FileUtil.GetDirPath(arPath), "../lib"))
            archiveTool.AppendArg("crD")
        } else {
            archiveTool.AppendArg("cr")
        }
        let archiveOutput = CreateNewFileInfoWrapper(objFiles, TempFileKind.O_STATICLIB)
        let removeArchive = Tool("RemoveFile", ToolType.INTERNAL_IMPLEMENTED,
            driverOptions.environment.allVariables)
        removeArchive.AppendArg(archiveOutput.filePath)
        backendCmds.add(MakeSingleToolBatch(removeArchive))
        archiveTool.AppendArg(archiveOutput.filePath)
        archiveTool.AppendArgsFromDirAtExecution(ltoObject.rawPath, "lto.o")
        backendCmds.add(MakeSingleToolBatch(archiveTool))
        return true
    }

    protected open func GenerateStaticLibObjects(objFiles: ArrayList<TempFileInfo>): TempFileInfo {
        let darwinSDKVersion = GetDarwinSDKVersion(driverOptions.sysroot)
        if (driverOptions.enableVerbose) {
            println("selected Darwin SDK path: " + driverOptions.sysroot + " (SDK Version: " +
                (darwinSDKVersion ?? "N/A") + ")")
        }
        let tool = Tool(ldPath, ToolType.BACKEND, driverOptions.environment.allVariables)
        tool.SetLdLibraryPath(FileUtil.JoinPath(FileUtil.GetDirPath(ldPath), "../lib"))
        var outputFileInfo = CreateNewFileInfoWrapper(objFiles, TempFileKind.T_OBJ)
        let ltoObjectDir = outputFileInfo.filePath + ".lto"
        let ltoObjectPath = FileUtil.JoinPath(ltoObjectDir, "0." + GetTargetArchString() + ".lto.o")
        GenerateLinkOptionsForLTO(tool)
        tool.AppendArg("-object_path_lto", ltoObjectDir)
        tool.AppendArg("-staticlib")
        tool.AppendArg("-arch", GetTargetArchString())
        AppendPlatformVersionArgs(tool, darwinSDKVersion ?? DefaultDarwinSDKVersion())
        tool.AppendArg("-syslibroot")
        tool.AppendArg(if (driverOptions.sysroot.isEmpty()) { "/" } else { driverOptions.sysroot })
        AppendLTOBcInputs(objFiles, tool)
        backendCmds.add(MakeSingleToolBatch(tool))
        outputFileInfo.filePath = ltoObjectPath
        outputFileInfo.rawPath = ltoObjectDir
        return outputFileInfo
    }

    protected open override func GenerateLinkingTool(
        objFiles: ArrayList<TempFileInfo>,
        darwinSDKVersion: String
    ): TempFileInfo {
        let outputFileInfo = if (driverOptions.stripSymbolTable) {
            let kind = if (driverOptions.outputMode == OutputMode.SHARED_LIB) {
                TempFileKind.T_DYLIB_MAC
            } else {
                TempFileKind.T_EXE_MAC
            }
            CreateNewFileInfoWrapper(objFiles, kind)
        } else {
            GetOutputFileInfo(objFiles)
        }
        let tool = Tool(ldPath, ToolType.BACKEND, driverOptions.environment.allVariables)
        tool.AppendArg("-o")
        tool.AppendArg(outputFileInfo.filePath)
        if (driverOptions.IsLTOEnabled()) {
            tool.SetLdLibraryPath(FileUtil.JoinPath(FileUtil.GetDirPath(ldPath), "../lib"))
            GenerateLinkOptionsForLTO(tool)
            if (!driverOptions.IsFullLTOEnabled()) {
                tool.AppendArg("-cache_path_lto")
                tool.AppendArg(driverOptions.compilationCachedPath)
            }
        }
        tool.AppendArgIf(driverOptions.outputMode == OutputMode.SHARED_LIB, "-dylib")
        tool.AppendArg("-arch")
        tool.AppendArg(GetTargetArchString())
        AppendPlatformVersionArgs(tool, darwinSDKVersion)
        AppendCodeSignatureArgs(tool)
        tool.AppendArg("-syslibroot")
        tool.AppendArg(if (driverOptions.sysroot.isEmpty()) { "/" } else { driverOptions.sysroot })
        if (driverOptions.stripSymbolTable) {
            tool.AppendArg("-install_name")
            tool.AppendArg(GetOutputFileInfo(objFiles).filePath)
        }
        if (driverOptions.outputMode == OutputMode.EXECUTABLE) {
            tool.AppendArg("-pie")
        }
        // ld64 never copies DWARF into the output; it emits a STABS debug map pointing at the input objects,
        // including the DWARF-carrying standard library archives, which dsymutil turns into the .dSYM for -g.
        // Without -g the final binary omits that debug map (-S); the symbol table is unchanged.
        tool.AppendArgIf(!driverOptions.stripSymbolTable && !driverOptions.enableCompileDebug, "-S")
        tool.AppendArgIf(driverOptions.enableGcSections, "-dead_strip")
        HandleLLVMLinkOptions(objFiles, tool)
        GenerateRuntimePath(tool)
        backendCmds.add(MakeSingleToolBatch(tool))
        return outputFileInfo
    }

    protected open override func GenerateLinkOptions(tool: Tool): Unit {
        let cangjieLibPath = FileUtil.JoinPath(FileUtil.JoinPath(driver.cangjieHome, "lib"),
            driverOptions.GetCangjieLibTargetPathName())
        if (driverOptions.linkStatic) {
            tool.AppendArg(FileUtil.JoinPath(cangjieLibPath, "libcangjie-runtime.a"))
            tool.AppendArg(FileUtil.JoinPath(cangjieLibPath, "libcangjie-thread.a"))
            tool.AppendArg("-lc++")
        } else {
            tool.AppendArg("-lcangjie-runtime")
        }
        tool.AppendArg("-lSystem")
        tool.AppendArg(FileUtil.JoinPath(cangjieLibPath, "libclang_rt.osx.a"))
    }
}
