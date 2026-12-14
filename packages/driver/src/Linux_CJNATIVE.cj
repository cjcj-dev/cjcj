package cjcj::driver

import std.collection.*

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

    private func GetCjldScript(tool: Tool): String {
        var cjldScript = "cjld.lds"
        if (driverOptions.outputMode == OutputMode.SHARED_LIB) {
            tool.AppendArg("-shared")
            cjldScript = "cjld.shared.lds"
        }
        if (driverOptions.outputMode == OutputMode.EXECUTABLE ||
            driverOptions.outputMode == OutputMode.SHARED_LIB) {
            let dynamicLinker = GetDynamicLinkerPath(driverOptions.target)
            if (!dynamicLinker.isEmpty()) {
                tool.AppendArg("-dynamic-linker")
                tool.AppendArg(dynamicLinker)
            }
        }
        return cjldScript
    }

    protected open override func GenerateLinkingTool(
        objFiles: ArrayList<TempFileInfo>,
        gccLibPath: String,
        gccCrtFilePair: (String, String)
    ): Unit {
        let tool = Tool(ldPath, ToolType.BACKEND, driverOptions.environment.allVariables)
        tool.AppendArg("-o")
        tool.AppendArg(GetOutputFileInfo(objFiles).filePath)
        if (driverOptions.IsLTOEnabled()) {
            tool.SetLdLibraryPath(FileUtil.JoinPath(FileUtil.GetDirPath(ldPath), "../lib"))
            GenerateLinkOptionsForLTO(tool)
        } else if (driverOptions.EnableHwAsan()) {
            tool.SetLdLibraryPath(FileUtil.JoinPath(FileUtil.GetDirPath(ldPath), "../lib"))
            tool.AppendArg("-z")
            tool.AppendArg("notext")
        } else {
            tool.AppendArg("-z")
            tool.AppendArg("noexecstack")
        }
        tool.AppendArgIf(driverOptions.stripSymbolTable, "-s")
        // This tool only links final executables and shared libraries (static archives, objects and
        // `ld -r` package objects take other paths and keep their debug data for later `-g` links).
        // Their DWARF follows this invocation: without `-g` the linker discards the non-allocated
        // `.debug*` input sections, including those of the DWARF-carrying standard library, while
        // symbols, relocations, `.eh_frame` and Cangjie metadata stay. `-s` already implies it.
        tool.AppendArgIf(!driverOptions.stripSymbolTable && !driverOptions.enableCompileDebug, "--strip-debug")
        // Discard compiler-internal local symbols (e.g. cold raise/throw helpers) in non-debug,
        // non-sanitizer links; global symbols, `.eh_frame`, and `.cjmetadata` (stack traces + reflection) remain intact.
        tool.AppendArgIf(!driverOptions.stripSymbolTable && !driverOptions.enableCompileDebug &&
            !driverOptions.EnableSanitizer(), "-x")
        tool.AppendArg("-m")
        tool.AppendArg(GetEmulation())
        tool.AppendArg("--hash-style=both")
        tool.AppendArgIf(driverOptions.enableGcSections, "--gc-sections")

        let cjldScript = GetCjldScript(tool)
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
        HandleLLVMLinkOptions(objFiles, gccLibPath, tool, cjldScript)
        if (!macroRuntimeRpath) { GenerateRuntimePath(tool) }
        tool.AppendArg(GetGccLibFile(gccCrtFilePair[1], gccLibPath))
        if (let Some(crtn) <- FileUtil.FindFileByName("crtn.o", GetCRuntimeLibraryPath().toArray())) {
            tool.AppendArg(crtn)
        } else {
            tool.AppendArg("crtn.o")
        }
        backendCmds.add(MakeSingleToolBatch(tool))
    }

    protected override func AddSystemLibraryPaths(): Unit {
        if (driverOptions.IsCrossCompiling() && driverOptions.customizedSysroot) {
            AddLibraryPaths(ComputeLibPaths())
        }
        super.AddSystemLibraryPaths()
    }

    protected open override func GenerateLinkOptions(tool: Tool): Unit {
        if (driverOptions.linkStatic) {
            if (driverOptions.EnableSanitizer()) {
                let cangjieLibPath = FileUtil.JoinPath(FileUtil.JoinPath(FileUtil.JoinPath(driver.cangjieHome, "lib"),
                    driverOptions.GetCangjieLibTargetPathName()), driverOptions.SanitizerTypeToShortString())
                tool.AppendArg(FileUtil.JoinPath(cangjieLibPath, "libcangjie-runtime.a"))
                tool.AppendArg(FileUtil.JoinPath(cangjieLibPath, "libcangjie-thread.a"))
                tool.AppendArg(FileUtil.JoinPath(cangjieLibPath, "libboundscheck-static.a"))
            } else {
                tool.AppendArg("-l:libcangjie-runtime.a")
                tool.AppendArg("-l:libcangjie-thread.a")
                tool.AppendArg("-l:libboundscheck-static.a")
            }
            tool.AppendArg("-lstdc++")
            tool.AppendArg("-lpthread")
            tool.AppendArg("-ldl")
            tool.AppendArg("-lm")
            tool.AppendArg("-lc")
        } else {
            tool.AppendArg("-l:libcangjie-runtime.so")
            tool.AppendArg("-lboundscheck")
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

        var passesCollector = "--lto-newpm-passes="
        let passItems = ArrayList<String>()
        let handler = { option: String => passItems.add(option[1..]) }
        SetOptions(handler, driverOptions, OPTSetNewPassManagerOptions)
        var passIndex: Int64 = 0
        while (passIndex < passItems.size) {
            passesCollector += passItems[passIndex]
            if (passIndex != passItems.size - 1) {
                passesCollector += ","
            }
            passIndex++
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
