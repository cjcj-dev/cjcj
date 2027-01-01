package cjcj::driver

import cjcj::frontend.DiagnosticEngine
import cjcj::option.*
import cjcj::option.MaybeString as CrossMaybeString
import cjcj::option.TempFileInfo as CrossTempFileInfo
import std.collection.ArrayList
import std.fs.{File, removeIfExists}
import std.fs.Directory as FSDirectory
@When[os == "Linux"]
import std.process.execute
import std.unittest.*
import std.unittest.testmacro.*

private class AppleTarget {
    let os: OSType
    let arch: ArchType
    let env: EnvironmentType
    let archName: String
    let platform: String

    init(os: OSType, arch: ArchType, env: EnvironmentType, archName: String, platform: String) {
        this.os = os
        this.arch = arch
        this.env = env
        this.archName = archName
        this.platform = platform
    }
}

private func AppleTargets(): Array<AppleTarget> {
    return [
        AppleTarget(OSType.DARWIN, ArchType.AARCH64, EnvironmentType.NOT_AVAILABLE, "arm64", "macos"),
        AppleTarget(OSType.DARWIN, ArchType.X86_64, EnvironmentType.NOT_AVAILABLE, "x86_64", "macos"),
        AppleTarget(OSType.IOS, ArchType.AARCH64, EnvironmentType.NOT_AVAILABLE, "arm64", "ios"),
        AppleTarget(OSType.IOS, ArchType.AARCH64, EnvironmentType.SIMULATOR, "arm64", "ios-simulator"),
        AppleTarget(OSType.IOS, ArchType.X86_64, EnvironmentType.SIMULATOR, "x86_64", "ios-simulator")
    ]
}

private func ArgIndex(args: Array<String>, value: String): Int64 {
    for (i in 0..args.size) {
        if (args[i] == value) {
            return i
        }
    }
    return -1
}

private func WithAppleChain(
    root: String,
    target: AppleTarget,
    hostOS: OSType,
    configure: (DriverOptions) -> Unit,
    check: (MachO, ArrayList<ToolBatch>) -> Unit
): Unit {
    let options = DriverOptions()
    options.output = root
    options.moduleName = "macho_cross"
    options.host.os = hostOS
    options.target.os = target.os
    options.target.arch = target.arch
    options.target.env = target.env
    options.target.vendor = Vendor.APPLE
    options.sysroot = root
    options.customizedSysroot = true
    configure(options)
    let manager = TempFileManager.Instance()
    try {
        @Assert(manager.Init(options, false), true)
        let commands = ArrayList<ToolBatch>()
        try (diag = DiagnosticEngine()) {
            let driver = Driver(["cjc"], diag)
            driver.cangjieHome = root
            let chain: MachO = if (target.os == OSType.IOS) {
                IOS_CJNATIVE(driver, options, commands)
            } else {
                Darwin_CJNATIVE(driver, options, commands)
            }
            check(chain, commands)
        }
    } finally {
        manager.DeleteTempFiles()
    }
}

private func LinkOneObject(chain: MachO, stripPath: String): Unit {
    chain.ldPath = "/sdk/third_party/llvm/bin/ld64.lld"
    chain.arPath = "/sdk/third_party/llvm/bin/llvm-ar"
    chain.dsymutilPath = "/sdk/third_party/llvm/bin/dsymutil"
    chain.stripPath = stripPath
    let path = FileUtil.JoinPath(TempFileManager.Instance().GetTempFolder(), "pkg.o")
    let objects = ArrayList<CrossTempFileInfo>([
        CrossTempFileInfo(fileName: "pkg", filePath: path, rawPath: path, isFrontendOutput: true)
    ])
    @Assert(chain.ProcessGeneration(objects), true)
}

private func WithSdkRoot(check: (String) -> Unit): Unit {
    let root = FSDirectory.createTemp(".").toString()
    try {
        File.writeTo(FileUtil.JoinPath(root, "SDKSettings.json"), "{\"Version\": \"15.0\"}".toArray())
        check(root)
    } finally {
        let _ = removeIfExists(root, recursive: true)
    }
}

@Test
class MachOCrossHostLinkTest {
    // Apple codesign does not exist off macOS. ld64.lld only signs arm64 macOS and arm64 simulator images by
    // default, so the driver has to request the ad-hoc signature for the remaining targets.
    @TestCase
    func NonDarwinHostSignsInTheLinkerInsteadOfAppleCodesign(): Unit {
        WithSdkRoot { root =>
            for (hostOS in [OSType.LINUX, OSType.WINDOWS, OSType.DARWIN]) {
                for (target in AppleTargets()) {
                    for (mode in [OutputMode.EXECUTABLE, OutputMode.SHARED_LIB]) {
                        WithAppleChain(root, target, hostOS,
                            { o => o.outputMode = mode; o.enableCompileDebug = true },
                            { chain, commands =>
                                LinkOneObject(chain, "")
                                let args = commands[0][0].GetArgs()
                                @Expect(commands[0][0].name, "/sdk/third_party/llvm/bin/ld64.lld")
                                @Expect(args[ArgIndex(args, "-arch") + 1], target.archName)
                                @Expect(args[ArgIndex(args, "-platform_version") + 1], target.platform)
                                @Expect(args[ArgIndex(args, "-platform_version") + 3], "15.0")
                                @Expect(args[ArgIndex(args, "-syslibroot") + 1], root)
                                @Expect(commands[1][0].name, "/sdk/third_party/llvm/bin/dsymutil")
                                if (hostOS == OSType.DARWIN) {
                                    @Expect(commands.size, 3)
                                    let codesign = commands[commands.size - 1][0]
                                    @Expect(codesign.name, ToolName(ToolID.CODESIGN))
                                    let codesignArgs = codesign.GetArgs()
                                    @Assert(codesignArgs.size, 6)
                                    @Expect(codesignArgs[0], "-s")
                                    @Expect(codesignArgs[1], "-")
                                    @Expect(codesignArgs[2], "-f")
                                    @Expect(codesignArgs[3], "--entitlements")
                                    @Expect(codesignArgs[4], FileUtil.JoinPath(root, "lib/entitlement.plist"))
                                    @Expect(ArgIndex(args, "-adhoc_codesign"), -1)
                                } else {
                                    @Expect(commands.size, 2)
                                    @Expect(ArgIndex(args, "-adhoc_codesign") >= 0, true)
                                }
                            })
                    }
                }
            }
        }
    }

    // llvm-strip rejects the cctools `-u`/`-r` spelling; `--strip-all --keep-undefined` is its equivalent.
    @TestCase
    func StripArgumentsMatchTheSelectedTool(): Unit {
        WithSdkRoot { root =>
            for (target in AppleTargets()) {
                for ((strip, mode, expected) in [
                    ("/sdk/llvm-strip", OutputMode.EXECUTABLE, ["--strip-all", "--keep-undefined"]),
                    ("/usr/bin/llvm-strip-19", OutputMode.EXECUTABLE, ["--strip-all", "--keep-undefined"]),
                    ("/sdk/llvm-strip", OutputMode.SHARED_LIB, ["-x"]),
                    ("/usr/bin/strip", OutputMode.EXECUTABLE, ["-u", "-r"]),
                    ("/usr/bin/strip", OutputMode.SHARED_LIB, ["-x"])
                ]) {
                    WithAppleChain(root, target, OSType.LINUX,
                        { o => o.outputMode = mode; o.stripSymbolTable = true },
                        { chain, commands =>
                            LinkOneObject(chain, strip)
                            @Assert(commands.size, 2)
                            @Expect(commands[1][0].name, strip)
                            let args = commands[1][0].GetArgs()
                            @Assert(args.size, expected.size + 3)
                            for (i in 0..expected.size) {
                                @Expect(args[i], expected[i])
                            }
                            @Expect(args[expected.size + 1], "-o")
                        })
                }
            }
        }
    }

    // `--strip-all` links into a temporary image. The dSYM belongs beside the file the user asked for,
    // its input keeps the final basename so LLDB auto-loads Contents/Resources/DWARF/<finalBasename>,
    // and on Darwin hosts codesign runs on the final binary after strip.
    @TestCase
    func DebugSymbolsFollowTheFinalOutput(): Unit {
        WithSdkRoot { root =>
            for (target in AppleTargets()) {
                for (hostOS in [OSType.LINUX, OSType.DARWIN]) {
                    for (mode in [OutputMode.EXECUTABLE, OutputMode.SHARED_LIB]) {
                        for (strip in [false, true]) {
                            WithAppleChain(root, target, hostOS,
                                { o => o.outputMode = mode; o.enableCompileDebug = true; o.stripSymbolTable = strip },
                                { chain, commands =>
                                    LinkOneObject(chain, "/sdk/llvm-strip")
                                    let linked = commands[0][0].GetArgs()
                                    let image = linked[ArgIndex(linked, "-o") + 1]
                                    @Expect(commands[1][0].name, "/sdk/third_party/llvm/bin/dsymutil")
                                    let dsymArgs = commands[1][0].GetArgs()
                                    @Assert(dsymArgs.size, 3)
                                    @Expect(dsymArgs[0], image)
                                    @Expect(dsymArgs[1], "-o")
                                    let finalOutput = if (strip) {
                                        @Assert(commands.size, if (hostOS == OSType.DARWIN) { 4 } else { 3 })
                                        @Expect(commands[2][0].name, "/sdk/llvm-strip")
                                        let stripped = commands[2][0].GetArgs()
                                        let output = stripped[ArgIndex(stripped, "-o") + 1]
                                        @Expect(output != image, true)
                                        output
                                    } else {
                                        @Assert(commands.size, if (hostOS == OSType.DARWIN) { 3 } else { 2 })
                                        image
                                    }
                                    @Expect(dsymArgs[2], finalOutput + ".dSYM")
                                    @Expect(FileUtil.GetFileName(dsymArgs[0]), FileUtil.GetFileName(finalOutput))
                                    if (hostOS == OSType.DARWIN) {
                                        let codesign = commands[commands.size - 1][0]
                                        @Expect(codesign.name, ToolName(ToolID.CODESIGN))
                                        let codesignArgs = codesign.GetArgs()
                                        @Expect(codesignArgs[codesignArgs.size - 1], finalOutput)
                                    }
                                })
                        }
                    }
                }
            }
        }
    }

    // Even with explicit `-o` and `--save-temps` pointing at the output directory, the unstripped
    // temporary image keeps the final basename without colliding with the final output path.
    @TestCase
    func StrippedTempImageMatchesExplicitOutputBasenameUnderSaveTemps(): Unit {
        WithSdkRoot { root =>
            for (target in AppleTargets()) {
                for ((mode, fileName) in [(OutputMode.EXECUTABLE, "custom_app"),
                    (OutputMode.SHARED_LIB, "custom_lib.dylib")]) {
                    let explicitOutput = FileUtil.JoinPath(root, fileName)
                    WithAppleChain(root, target, OSType.DARWIN,
                        { o =>
                            o.output = explicitOutput
                            o.outputMode = mode
                            o.enableCompileDebug = true
                            o.stripSymbolTable = true
                            o.saveTemps = true
                            o.tempFolderPath = root
                        },
                        { chain, commands =>
                            LinkOneObject(chain, "/usr/bin/strip")
                            @Assert(commands.size, 4)
                            let linked = commands[0][0].GetArgs()
                            let image = linked[ArgIndex(linked, "-o") + 1]
                            let dsymArgs = commands[1][0].GetArgs()
                            @Assert(dsymArgs.size, 3)
                            let stripped = commands[2][0].GetArgs()
                            let finalOutput = stripped[ArgIndex(stripped, "-o") + 1]
                            @Expect(finalOutput, explicitOutput)
                            @Expect(image != finalOutput, true)
                            @Expect(dsymArgs[0], image)
                            @Expect(dsymArgs[2], finalOutput + ".dSYM")
                            @Expect(FileUtil.GetFileName(dsymArgs[0]), fileName)
                            @Expect(FileUtil.GetFileName(finalOutput), fileName)
                            let codesign = commands[3][0]
                            @Expect(codesign.name, ToolName(ToolID.CODESIGN))
                            let codesignArgs = codesign.GetArgs()
                            @Expect(codesignArgs[codesignArgs.size - 1], finalOutput)
                        })
                }
            }
        }
    }

    // ld64.lld loads the pass plugin into its own process, so the file type follows the host.
    @TestCase
    func LtoPassPluginFollowsTheHost(): Unit {
        WithSdkRoot { root =>
            for ((hostOS, extension) in [(OSType.LINUX, ".so"), (OSType.WINDOWS, ".dll"), (OSType.DARWIN, ".dylib")]) {
                for (target in AppleTargets()) {
                    WithAppleChain(root, target, hostOS,
                        { o =>
                            o.outputMode = OutputMode.EXECUTABLE
                            o.ltoMod = LTOMode.FULL_LTO
                            o.environment.cangjieHome = CrossMaybeString("/sdk")
                        },
                        { chain, commands =>
                            LinkOneObject(chain, "")
                            @Expect(ArgIndex(commands[0][0].GetArgs(), "--load-pass-plugin=" + FileUtil.JoinPath("/sdk",
                                "third_party/llvm/lib/libcjcj-llvm-passes-plugin" + extension)) >= 0, true)
                        })
                }
            }
        }
    }

    @TestCase
    func StripAllExecutableOmitsInstallNameAndSetsLdLibraryPath(): Unit {
        WithSdkRoot { root =>
            for (target in AppleTargets()) {
                for (mode in [OutputMode.EXECUTABLE, OutputMode.SHARED_LIB]) {
                    WithAppleChain(root, target, OSType.LINUX,
                        { o =>
                            o.outputMode = mode
                            o.stripSymbolTable = true
                        },
                        { chain, commands =>
                            LinkOneObject(chain, "/sdk/llvm-strip")
                            let linkTool = commands[0][0]
                            let args = linkTool.GetArgs()
                            let hasInstallName = ArgIndex(args, "-install_name") >= 0
                            @Expect(hasInstallName, mode == OutputMode.SHARED_LIB)
                            @Expect(linkTool.GetLdLibraryPath(),
                                FileUtil.JoinPath(FileUtil.GetDirPath("/sdk/third_party/llvm/bin/ld64.lld"), "../lib"))
                        })
                }
            }
        }
    }
}

@When[os == "Linux"]
private func FakeTools(dir: String, names: Array<String>): Unit {
    if (!FileUtil.FileExist(dir)) {
        FSDirectory.create(dir, recursive: true)
    }
    for (name in names) {
        @Assert(execute("/bin/cp", ["/usr/bin/true", FileUtil.JoinPath(dir, name)]), 0)
    }
}

// Resolves the Mach-O tools of a `-g --strip-all` executable link. `bundled`, `path`, `prefix` (-B) and `sysroot`
// name the fake tools in each search location. Returns [ar, dsymutil, strip] relative to the scratch root, or nothing
// when PrepareDependencyPath fails.
@When[os == "Linux"]
private func ResolveTools(
    bundled!: Array<String> = [],
    path!: Array<String> = [],
    prefix!: Array<String> = [],
    sysroot!: Array<String> = [],
    hostOS!: OSType = OSType.LINUX
): ArrayList<String> {
    let root = FSDirectory.createTemp(".").toString()
    let resolved = ArrayList<String>()
    try {
        FakeTools(FileUtil.JoinPath(root, "third_party/llvm/bin"), bundled)
        FakeTools(FileUtil.JoinPath(root, "third_party/llvm/bin"), ["ld64.lld"])
        FakeTools(FileUtil.JoinPath(root, "path"), path)
        FakeTools(FileUtil.JoinPath(root, "prefix"), prefix)
        FakeTools(FileUtil.JoinPath(root, "usr/bin"), sysroot)
        WithAppleChain(root, AppleTargets()[0], hostOS,
            { o =>
                o.outputMode = OutputMode.EXECUTABLE
                o.enableCompileDebug = true
                o.stripSymbolTable = true
                o.toolChainPaths.add(FileUtil.JoinPath(root, "prefix"))
                o.environment.paths.add(FileUtil.JoinPath(root, "path"))
            },
            { chain, _ =>
                if (chain.PrepareDependencyPath()) {
                    for (tool in [chain.arPath, chain.dsymutilPath, chain.stripPath]) {
                        resolved.add(tool[(root.size + 1)..])
                    }
                }
            })
    } finally {
        let _ = removeIfExists(root, recursive: true)
    }
    return resolved
}

@When[os == "Linux"]
private func ExpectTools(actual: ArrayList<String>, ar: String, dsymutil: String, strip: String): Unit {
    @Assert(actual.size, 3)
    @Expect(actual[0], ar)
    @Expect(actual[1], dsymutil)
    @Expect(actual[2], strip)
}

@When[os == "Linux"]
@Test
class MachOCrossHostToolLookupTest {
    @TestCase
    func BundledLlvmToolsWinOverHostBinutils(): Unit {
        ExpectTools(ResolveTools(bundled: ["llvm-ar", "dsymutil", "llvm-strip"], path: ["ar", "dsymutil", "strip"]),
            "third_party/llvm/bin/llvm-ar", "third_party/llvm/bin/dsymutil", "third_party/llvm/bin/llvm-strip")
    }

    @TestCase
    func PathLlvmToolsAreUsedWhenTheSdkHasNone(): Unit {
        ExpectTools(ResolveTools(path: ["ar", "strip", "llvm-ar", "llvm-dsymutil", "llvm-strip", "llvm-strip-20"]),
            "path/llvm-ar", "path/llvm-dsymutil", "path/llvm-strip")
        ExpectTools(ResolveTools(path: ["ar", "strip", "llvm-ar-18", "llvm-ar-19", "dsymutil-18", "dsymutil-19",
            "llvm-strip-9", "llvm-strip-19", "llvm-strip-18"]),
            "path/llvm-ar-19", "path/dsymutil-19", "path/llvm-strip-19")
    }

    @TestCase
    func ToolchainPrefixOverridesEverything(): Unit {
        ExpectTools(ResolveTools(bundled: ["llvm-ar", "dsymutil", "llvm-strip"], prefix: ["ar", "dsymutil", "strip"]),
            "prefix/ar", "prefix/dsymutil", "prefix/strip")
        ExpectTools(ResolveTools(prefix: ["ar", "dsymutil", "strip", "llvm-strip"]),
            "prefix/ar", "prefix/dsymutil", "prefix/llvm-strip")
    }

    // A PATH `strip` off macOS is GNU binutils, which cannot read Mach-O, and tools inside the target sysroot are
    // Mach-O executables. Neither may satisfy a cross link.
    @TestCase
    func UnusableHostToolsFailClosed(): Unit {
        @Expect(ResolveTools(bundled: ["llvm-ar"], path: ["dsymutil", "strip"]).isEmpty(), true)
        @Expect(ResolveTools(bundled: ["llvm-ar", "llvm-strip"], path: ["strip"], sysroot: ["dsymutil"]).isEmpty(),
            true)
    }

    @TestCase
    func DarwinHostKeepsAppleTools(): Unit {
        ExpectTools(ResolveTools(bundled: ["llvm-ar", "dsymutil", "llvm-strip"], path: ["dsymutil", "strip"],
            hostOS: OSType.DARWIN), "third_party/llvm/bin/llvm-ar", "path/dsymutil", "path/strip")
        @Expect(ResolveTools(bundled: ["llvm-ar", "dsymutil", "llvm-strip"], hostOS: OSType.DARWIN).isEmpty(), true)
    }
}
