package cjcj::driver

import std.collection.*
import std.sort.*

public class MinGW_CJNATIVE <: Gnu {
    private var mingwSysroot: String = ""
    private var mingwLibPath: String

    public init(driver: Driver, driverOptions: DriverOptions, backendCmds: ArrayList<ToolBatch>) {
        super(driver, driverOptions, backendCmds)
        mingwLibPath = FileUtil.JoinPath(driver.cangjieHome, "third_party/mingw/lib")
    }

    protected override func GetSharedLibraryExtension(): String { return ".dll" }

    public override func InitializeLibraryPaths(): Unit {
        for (path in driverOptions.toolChainPaths) {
            AddCRuntimeLibraryPath(path)
        }
        InitializeMinGWSysroot()
        AddCRuntimeLibraryPaths()
        AddSystemLibraryPaths()
    }

    private func InitializeMinGWSysroot(): Unit {
        if (driverOptions.customizedSysroot) {
            mingwSysroot = driverOptions.sysroot
            return
        }
        let gccPath = FileUtil.FindProgramByName("x86_64-w64-mingw32-gcc.exe",
            driverOptions.environment.paths.toArray())
        if (!gccPath.isEmpty()) {
            mingwSysroot = FileUtil.GetDirPath(FileUtil.GetDirPath(gccPath))
        }
    }

    protected override func AddCRuntimeLibraryPaths(): Unit {
        let libPath = FileUtil.JoinPath(mingwSysroot, "lib")
        AddCRuntimeLibraryPath(libPath)
        for (directory in FileUtil.GetDirectories(libPath)) {
            if (IsPossibleMatchingTripleName(driverOptions.target, directory.name)) {
                AddCRuntimeLibraryPath(directory.path)
            }
        }
    }

    protected override func AddSystemLibraryPaths(): Unit {
        // The startup objects always come from the bundled directory, so its CRT import
        // libraries must be searched first: a UCRT MinGW on PATH lacks their symbols.
        AddLibraryPath(mingwLibPath)
        AddLibraryPaths(ComputeLibPaths())
        super.AddSystemLibraryPaths()
    }

    protected override func ComputeLibPaths(): ArrayList<String> {
        let paths = ArrayList<String>()
        paths.add(FileUtil.JoinPath(mingwSysroot, "lib"))
        paths.add(FileUtil.JoinPath(mingwSysroot, "x86_64-w64-mingw32/lib"))
        return paths
    }

    public override func PrepareDependencyPath(): Bool {
        arPath = FindCangjieLLVMToolPath(ToolName(ToolID.LLVM_AR))
        ldPath = FindCangjieLLVMToolPath(ToolName(ToolID.LLD))
        return !arPath.isEmpty() && !ldPath.isEmpty()
    }

    protected override func GetGccCrtFilePair(): (String, String) {
        return gccExecCrtFilePair
    }

    protected override func GenerateGCCLibPath(gccCrtFilePair: (String, String)): String {
        let _ = gccCrtFilePair
        return mingwLibPath
    }

    protected override func GenerateArchiveTool(objFiles: ArrayList<TempFileInfo>): Bool {
        let tool = Tool(arPath, ToolType.BACKEND, driverOptions.environment.allVariables)
        if (driverOptions.IsCrossCompiling() && FileUtil.GetFileName(arPath).contains("llvm-ar")) {
            tool.SetLdLibraryPath(FileUtil.JoinPath(FileUtil.GetDirPath(arPath), "../lib"))
        }
        tool.AppendArg("crD")
        let outputFile = CreateNewFileInfoWrapper(objFiles, TempFileKind.O_STATICLIB).filePath
        if (!PrepareArchiveOutput(outputFile)) {
            return false
        }
        tool.AppendArg(outputFile)
        for (objFile in objFiles) {
            tool.AppendArg(objFile.filePath)
        }
        // User `.o`/`.a` inputs belong in the archive with or without `.cj` sources.
        for (inputObj in driverOptions.inputObjs) {
            tool.AppendArg(inputObj)
        }
        backendCmds.add(MakeSingleToolBatch(tool))
        return true
    }

    private func ConfigureMinGWLinkMode(tool: Tool): Unit {
        if (driverOptions.outputMode == OutputMode.SHARED_LIB) {
            tool.AppendArg("-shared")
        }
    }

    protected override func GenerateLinkingTool(
        objFiles: ArrayList<TempFileInfo>,
        gccLibPath: String,
        gccCrtFilePair: (String, String)
    ): Unit {
        let tool = Tool(ldPath, ToolType.BACKEND, driverOptions.environment.allVariables)
        tool.SetLdLibraryPath(FileUtil.JoinPath(FileUtil.GetDirPath(ldPath), "../lib"))
        tool.AppendArg("-o")
        tool.AppendArg(GetOutputFileInfo(objFiles).filePath)
        tool.AppendArgIf(driverOptions.stripSymbolTable, "-s")
        // The lld MinGW driver links DWARF by default (-debug:dwarf). Without -g a final EXE/DLL drops the
        // `.debug_*` input sections, including the standard library's, through --strip-debug
        // (-debug:symtab), which keeps the COFF symbol table. `-s` (-debug:none) already implies it.
        tool.AppendArgIf(!driverOptions.stripSymbolTable && !driverOptions.enableCompileDebug, "--strip-debug")
        tool.AppendArgIf(driverOptions.enableGcSections, "--gc-sections")
        tool.AppendArg("--nxcompat")
        tool.AppendArg("--dynamicbase")
        tool.AppendArg("--high-entropy-va")
        tool.AppendArg("-m")
        tool.AppendArg(GetEmulation())
        ConfigureMinGWLinkMode(tool)
        tool.AppendArg("-Bdynamic")
        if (driverOptions.outputMode == OutputMode.SHARED_LIB) {
            if (!driverOptions.freestanding) {
                tool.AppendArg("-e")
                // Paired with the selected runtime's cjstartdllentry.o. It forwards
                // the full CRT entry before confirming this image's native attach.
                tool.AppendArg("__CJ_DllMainCRTStartupV1")
            }
            tool.AppendArg("--export-all-symbols")
            AppendMinGWExcludedInternalSymbols(tool)
        }
        if (driverOptions.outputMode == OutputMode.EXECUTABLE ||
            driverOptions.outputMode == OutputMode.SHARED_LIB) {
            let crtObjName = if (driverOptions.outputMode == OutputMode.EXECUTABLE) { "crt2.o" } else { "dllcrt2.o" }
            tool.AppendArg(FileUtil.JoinPath(mingwLibPath, crtObjName))
        }
        tool.AppendArg(GetGccLibFile(gccCrtFilePair[0], gccLibPath))
        if (driverOptions.fastMathMode) {
            let crtfastmathFilepath = GetGccLibFile("crtfastmath.o", gccLibPath)
            if (FileUtil.FileExist(crtfastmathFilepath)) {
                tool.AppendArg(crtfastmathFilepath)
            }
        }
        if (driverOptions.outputMode == OutputMode.EXECUTABLE) {
            tool.AppendArg(FileUtil.JoinPath(mingwLibPath, "CRT_glob.o"))
        }
        HandleLLVMLinkOptions(objFiles, gccLibPath, tool)
        tool.AppendArg(GetGccLibFile(gccCrtFilePair[1], gccLibPath))
        backendCmds.add(MakeSingleToolBatch(tool))
    }

    protected override func HandleLibrarySearchPaths(tool: Tool, cangjieLibPath: String): Unit {
        super.HandleLibrarySearchPaths(tool, cangjieLibPath)
        tool.AppendArg("-L" + mingwLibPath)
    }

    protected override func GenerateLinkOptions(tool: Tool): Unit {
        if (driverOptions.freestanding) {
            tool.AppendArg("-lclang_rt-builtins")
        } else if (driverOptions.linkStatic) {
            tool.AppendArg("-l:libcangjie-runtime.a")
            tool.AppendArg("-l:libcangjie-thread.a")
            if (NeedsStaticCxxSupport()) { tool.AppendArg("-l:libc++.a") }
            tool.AppendArg("-lclang_rt-builtins")
            tool.AppendArg("-lunwind")
            tool.AppendArg("-lws2_32")
            tool.AppendArg("-ldbghelp")
            tool.AppendArg("-lshlwapi")
        } else {
            tool.AppendArg("-l:libcangjie-runtime.dll")
            tool.AppendArg("-lclang_rt-builtins")
        }
        tool.AppendArg("-lm")
        tool.AppendArg("-lmsvcrt")
        tool.AppendArg("-lmingw32")
        tool.AppendArg("-lmoldname")
        tool.AppendArg("-lmingwex")
        tool.AppendArg("-lmingw32")
        tool.AppendArg("-lmsvcrt")
        tool.AppendArg("-lpthread")
        tool.AppendArg("-ladvapi32")
        tool.AppendArg("-lshell32")
        tool.AppendArg("-luser32")
        tool.AppendArg("-lkernel32")
        tool.AppendArg("-lmingw32")
        tool.AppendArg("-lmoldname")
        tool.AppendArg("-lmingwex")
        tool.AppendArg("-lmsvcrt")
    }

    private func AppendMinGWExcludedInternalSymbols(tool: Tool): Unit {
        let seen = HashSet<String>()
        let excluded = ArrayList<String>()
        let addSymbol = { sym: String =>
            if (!sym.isEmpty() && !sym.startsWith(".") && seen.add(sym)) {
                excluded.add(sym)
            }
        }
        for (sym in driverOptions.symbolsNeedLocalized) { addSymbol(sym) }
        for ((_, syms) in driverOptions.symbolsNeedLocalizedPerPkg) {
            for (sym in syms) { addSymbol(sym) }
        }
        if (excluded.isEmpty()) { return }
        sort(excluded)
        let chunkSize = 64
        var idx = 0
        while (idx < excluded.size) {
            let base = idx
            let end = if (base + chunkSize < excluded.size) { base + chunkSize } else { excluded.size }
            let slice = Array<String>(end - base, { i => excluded[base + i] })
            tool.AppendArg("--exclude-symbols=" + String.join(slice, delimiter: ","))
            idx = end
        }
    }

    // C++: Driver/Toolchains/CJNATIVE/MinGW_CJNATIVE.cpp:214-222.
    protected func FindCangjieMinGWToolPath(toolName: String): String {
        let paths = ArrayList<String>()
        paths.add(FileUtil.JoinPath(driver.cangjieHome, "third_party/mingw/bin/"))
        let toolPath = FindToolPath(toolName, paths)
        if (toolPath.isEmpty()) {
            eprintln("error: not found `" + toolName + "` in search paths. Your Cangjie installation might be broken.")
        }
        return toolPath
    }
}
