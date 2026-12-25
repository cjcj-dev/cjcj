package cjcj::driver

import cjcj::frontend.{CodeGenBackend, CompilerInstance, DiagnosticEngine, WithCodeGenBackend}
import cjcj::incremental_compilation.CachedMangleMap
import cjcj::option.{ArchType, EnvironmentType, LTOMode, OSType, OrderedInput as LtoVisOrderedInput, OutputMode,
    TempFileInfo as LtoVisTempFileInfo, TempFileManager}
import cjcj::utils.Semaphore
import std.collection.{ArrayList, HashMap}
import std.fs.Directory as FSDirectory
import std.fs.{File, removeIfExists}
import std.unittest.*
import std.unittest.testmacro.*

private class LtoVisMockBackend <: CodeGenBackend {
    private let modules: HashMap<String, (Option<String>, Array<String>)>

    init(modules: HashMap<String, (Option<String>, Array<String>)>) {
        this.modules = modules
    }

    public func EmitPackageBitcode(_: CompilerInstance, _: Bool, _: CachedMangleMap, _: Bool): Bool {
        return true
    }

    public func InitInProcessLLVMBackend(_: Array<String>): (Bool, String) {
        return (false, "unused")
    }

    public func ReadBitcodeModuleInfo(bcPath: String): (Bool, String, Option<String>) {
        if (let Some((src, _)) <- modules.get(bcPath)) {
            return (true, "", src)
        }
        return (false, "no such file", None)
    }

    public override func ReadBitcodeExportableSymbols(bcPath: String): (Bool, String, Option<String>, Array<String>) {
        if (let Some((src, syms)) <- modules.get(bcPath)) {
            return (true, "", src, syms)
        }
        return (false, "no such file", None, [])
    }
}

@Test
class LTOPkgVisibilityTest {
    @TestCase
    func GateMatchesLinuxAndroidOhosSharedLibLtoModesOnly(): Unit {
        for (ltoMode in [LTOMode.FULL_LTO, LTOMode.THIN_LTO]) {
            for (env in [EnvironmentType.GNU, EnvironmentType.ANDROID, EnvironmentType.OHOS]) {
                let visibleOpts = DriverOptions()
                visibleOpts.ltoMod = ltoMode
                visibleOpts.outputMode = OutputMode.SHARED_LIB
                visibleOpts.target.os = OSType.LINUX
                visibleOpts.target.arch = ArchType.X86_64
                visibleOpts.target.env = env
                @Expect(ShouldApplyElfLtoPackageVisibility(visibleOpts), false)

                visibleOpts.AddLtoVisiblePkg("lib1")
                @Expect(ShouldApplyElfLtoPackageVisibility(visibleOpts), true)

                let hideAllOpts = DriverOptions()
                hideAllOpts.ltoMod = ltoMode
                hideAllOpts.outputMode = OutputMode.SHARED_LIB
                hideAllOpts.target.os = OSType.LINUX
                hideAllOpts.target.env = env
                hideAllOpts.ltoHideAllPkgs = true
                @Expect(ShouldApplyElfLtoPackageVisibility(hideAllOpts), true)

                let compileAsExeOpts = DriverOptions()
                compileAsExeOpts.ltoMod = ltoMode
                compileAsExeOpts.outputMode = OutputMode.SHARED_LIB
                compileAsExeOpts.target.os = OSType.LINUX
                compileAsExeOpts.target.env = env
                compileAsExeOpts.enableCompileAsExe = true
                @Expect(ShouldApplyElfLtoPackageVisibility(compileAsExeOpts), true)
            }
        }

        let nonLto = DriverOptions()
        nonLto.outputMode = OutputMode.SHARED_LIB
        nonLto.target.os = OSType.LINUX
        nonLto.AddLtoVisiblePkg("lib1")
        @Expect(ShouldApplyElfLtoPackageVisibility(nonLto), false)

        let exeLto = DriverOptions()
        exeLto.ltoMod = LTOMode.FULL_LTO
        exeLto.outputMode = OutputMode.EXECUTABLE
        exeLto.target.os = OSType.LINUX
        exeLto.AddLtoVisiblePkg("lib1")
        @Expect(ShouldApplyElfLtoPackageVisibility(exeLto), false)

        let darwinDylib = DriverOptions()
        darwinDylib.ltoMod = LTOMode.FULL_LTO
        darwinDylib.outputMode = OutputMode.SHARED_LIB
        darwinDylib.target.os = OSType.DARWIN
        darwinDylib.AddLtoVisiblePkg("lib1")
        @Expect(ShouldApplyElfLtoPackageVisibility(darwinDylib), false)
    }

    @TestCase
    func HiddenSymbolSelectionFollowsUpstreamPackageVisibilitySemantics(): Unit {
        // Note swapped filenames (lib2.bc holds 0-lib3, lib3.bc holds 0-lib2), mirroring HLT test_001_5.
        let mods = [
            BitcodeModuleExports("/tmp/lib1.opt.bc", "lib1", ["_CN4lib12hwHv", "_CGP4lib1iiHv"]),
            BitcodeModuleExports("/tmp/lib2.bc", "lib3", ["_CN4lib34f3ooHv", "_CN4lib34f3xxHv"]),
            BitcodeModuleExports("/tmp/lib3.bc", "lib2", ["_CN4lib23fooHv", "_CN4lib23fxxHv"])
        ]

        // Matching subset: keep lib1 & lib2, hide lib3 only.
        @Expect(ComputeHiddenLtoBitcodeSymbols(mods, ["lib1", "lib2"], false),
            ["_CN4lib34f3ooHv", "_CN4lib34f3xxHv"])

        // All matched: hide nothing.
        @Expect(ComputeHiddenLtoBitcodeSymbols(mods, ["lib1", "lib2", "lib3"], false), Array<String>())

        // Non-empty visible list matching NO input module (HLT test_002_3): fallback keeps all visible.
        @Expect(ComputeHiddenLtoBitcodeSymbols(mods, ["unmatched_pkg"], false), Array<String>())
        @Expect(RenderElfLocalVersionScript([]), "{\n};\n")

        // Empty --lto-keep-pkg-visibility="" (hideAllPkgs = true, HLT test_001_4): hide all modules.
        let allHidden = ComputeHiddenLtoBitcodeSymbols(mods, [], true)
        @Expect(allHidden, [
            "_CGP4lib1iiHv",
            "_CN4lib12hwHv",
            "_CN4lib23fooHv",
            "_CN4lib23fxxHv",
            "_CN4lib34f3ooHv",
            "_CN4lib34f3xxHv"
        ])
        let rendered = RenderElfLocalVersionScript(["_CN4lib23fooHv", "lib2_lib2.packageInfo"])
        @Expect(rendered.contains("local:\n    extern \"C\" {\n      \"_CN4lib23fooHv\";\n      \"lib2_lib2.packageInfo\";\n    };"), true)
    }

    @TestCase
    func ElfToolchainsWireVersionScriptPrepBatchAndExecuteWriter(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let manager = TempFileManager.Instance()
        try {
            let bc1 = FileUtil.JoinPath(root, "lib1.opt.bc")
            let bc2 = FileUtil.JoinPath(root, "lib2.bc")
            let elfObj = FileUtil.JoinPath(root, "helper.o")
            File.writeTo(bc1, [0x42u8, 0x43u8, 0xC0u8, 0xDEu8, 0x01u8])
            File.writeTo(bc2, [0xDEu8, 0xC0u8, 0x17u8, 0x0Bu8, 0x02u8])
            File.writeTo(elfObj, [0x7Fu8, 0x45u8, 0x4Cu8, 0x46u8, 0x02u8])

            @Expect(HasBitcodeMagic(bc1), true)
            @Expect(HasBitcodeMagic(bc2), true)
            @Expect(HasBitcodeMagic(elfObj), false)

            let mockMap = HashMap<String, (Option<String>, Array<String>)>()
            mockMap[bc1] = (Some("0-lib1"), ["_CN4lib12hwHv"])
            mockMap[bc2] = (Some("0-lib2"), ["_CN4lib23fooHv", "_CN4lib23fxxHv"])

            WithCodeGenBackend<Unit>(Some(LtoVisMockBackend(mockMap)), { =>
                for (env in [EnvironmentType.GNU, EnvironmentType.ANDROID, EnvironmentType.OHOS]) {
                    let options = DriverOptions()
                    options.output = FileUtil.JoinPath(root, "lib.so")
                    options.moduleName = "lib1"
                    options.outputMode = OutputMode.SHARED_LIB
                    options.ltoMod = LTOMode.FULL_LTO
                    options.host.os = OSType.LINUX
                    options.target.os = OSType.LINUX
                    options.target.arch = ArchType.X86_64
                    options.target.env = env
                    options.AddLtoVisiblePkg("lib1")
                    options.AddLtoVisiblePkg("lib3")
                    options.inputObjs.add(elfObj)
                    options.inputFileOrder.add(LtoVisOrderedInput(elfObj, 0u64))

                    @Assert(manager.Init(options, false), true)
                    try {
                        let modules = ArrayList<LtoVisTempFileInfo>([
                            LtoVisTempFileInfo(fileName: "lib1", filePath: bc1, rawPath: bc1, isFrontendOutput: true),
                            LtoVisTempFileInfo(fileName: "lib2", filePath: bc2, rawPath: bc2, isForeignInput: true)
                        ])
                        options.inputFileOrder.add(LtoVisOrderedInput(bc2, 1u64))
                        let commands = ArrayList<ToolBatch>()
                        try (diag = DiagnosticEngine()) {
                            let driver = Driver(["cjc"], diag)
                            driver.cangjieHome = root
                            let chain: Linux_CJNATIVE = if (env == EnvironmentType.ANDROID) {
                                Android_CJNATIVE(driver, options, commands)
                            } else if (env == EnvironmentType.OHOS) {
                                Ohos_CJNATIVE(driver, options, commands)
                            } else {
                                Linux_CJNATIVE(driver, options, commands)
                            }
                            chain.ldPath = "ld.lld"
                            @Assert(chain.ProcessGeneration(modules), true)
                        }
                        @Assert(commands.size, 2)
                        @Expect(commands[0][0].GetName(), "LtoVisibilityVersionScript")
                        @Expect(commands[1][0].GetName(), "ld.lld")

                        var versionScriptArg = ""
                        for (arg in commands[1][0].GetArgs()) {
                            if (arg.startsWith("--version-script=")) {
                                versionScriptArg = arg["--version-script=".size..]
                            }
                        }
                        @Expect(versionScriptArg.isEmpty(), false)
                        let prepFuture = commands[0][0].Execute(false)
                        try {
                            @Assert(prepFuture.Wait() == ToolFutureState.SUCCESS, true)
                        } finally {
                            Semaphore.Get().Release()
                        }
                        let written = String.fromUtf8(File.readFrom(versionScriptArg))
                        @Expect(written.contains("\"_CN4lib23fooHv\";"), true)
                        @Expect(written.contains("\"_CN4lib23fxxHv\";"), true)
                        @Expect(written.contains("_CN4lib12hwHv"), false)
                    } finally {
                        manager.DeleteTempFiles()
                    }
                }
            })
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
