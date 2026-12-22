package cjcj::driver

import cjcj::frontend.DiagnosticEngine
import cjcj::option.*
import cjcj::option.OrderedInput as MachOOrderedInput
import cjcj::option.TempFileInfo as MachOPartialTempFileInfo
import std.collection.ArrayList
import std.fs.{File, removeIfExists}
import std.fs.Directory as FSDirectory
@When[os == "Linux"]
import std.process.execute
import std.unittest.*
import std.unittest.testmacro.*

private func MachOModule(dir: String, name: String, foreignInput!: Bool = false,
    isPartition!: Bool = false): MachOPartialTempFileInfo {
    let path = FileUtil.JoinPath(dir, name + ".o")
    return MachOPartialTempFileInfo(fileName: name, filePath: path, rawPath: path,
        isFrontendOutput: !foreignInput, isForeignInput: foreignInput, isPartitionOutput: isPartition)
}

private func MachOHasArg(args: Array<String>, value: String): Bool {
    for (arg in args) {
        if (arg == value) {
            return true
        }
    }
    return false
}

private func BuildMachOPartialLinkGraph(
    symbols: Array<String>,
    moduleNames: Array<String>,
    check: (ArrayList<ToolBatch>, String) -> Unit,
    os!: OSType = OSType.DARWIN,
    hostOS!: OSType = OSType.DARWIN,
    arch!: ArchType = ArchType.AARCH64,
    mode!: OutputMode = OutputMode.OBJ,
    incremental!: Bool = false,
    debug!: Bool = false,
    partialLd!: String = "/usr/bin/ld",
    perPkgSymbols!: Array<(String, Array<String>)> = [],
    foreignNames!: Array<String> = [],
    expectSuccess!: Bool = true,
    partitionMode!: Int64 = -1
): Unit {
    let root = FSDirectory.createTemp(".").toString()
    let options = DriverOptions()
    options.output = root
    options.outputMode = mode
    options.moduleName = "macho_partial"
    options.host.os = hostOS
    options.host.arch = arch
    if (hostOS == OSType.DARWIN) {
        options.host.vendor = Vendor.APPLE
        options.host.env = EnvironmentType.NOT_AVAILABLE
    }
    options.target.os = os
    options.target.arch = arch
    options.target.vendor = Vendor.APPLE
    options.target.env = if (os == OSType.IOS) { EnvironmentType.SIMULATOR } else { EnvironmentType.NOT_AVAILABLE }
    options.sysroot = root
    options.enIncrementalCompilation = incremental
    options.enableCompileDebug = debug
    options.aggressiveParallelCompile = MaybeUInt64(4u64)
    for (symbol in symbols) {
        options.symbolsNeedLocalized.add(symbol)
    }
    for ((pkg, pkgSyms) in perPkgSymbols) {
        let list = ArrayList<String>()
        for (sym in pkgSyms) { list.add(sym) }
        options.symbolsNeedLocalizedPerPkg[pkg] = list
    }
    File.writeTo(FileUtil.JoinPath(root, "SDKSettings.json"), "{\"Version\": \"15.0\"}".toArray())
    let manager = TempFileManager.Instance()
    try {
        @Assert(manager.Init(options, false), true)
        let tempDir = manager.GetTempFolder()
        let modules = ArrayList<MachOPartialTempFileInfo>()
        for (name in moduleNames) {
            let isPartition = if (partitionMode < 0) {
                name != StripPartitionPrefix(name)
            } else {
                partitionMode != 0
            }
            modules.add(MachOModule(tempDir, name, isPartition: isPartition))
        }
        for (name in foreignNames) {
            let foreignObj = MachOModule(tempDir, name, foreignInput: true)
            options.inputFileOrder.add(MachOOrderedInput(foreignObj.rawPath, UInt64(options.inputFileOrder.size)))
            modules.add(foreignObj)
        }
        let commands = ArrayList<ToolBatch>()
        try (diag = DiagnosticEngine()) {
            let driver = Driver(["cjc"], diag)
            driver.cangjieHome = root
            let chain: MachO = if (os == OSType.IOS) {
                IOS_CJNATIVE(driver, options, commands)
            } else {
                Darwin_CJNATIVE(driver, options, commands)
            }
            chain.ldPath = "/sdk/third_party/llvm/bin/ld64.lld"
            chain.partialLdPath = partialLd
            chain.arPath = "/usr/bin/ar"
            chain.dsymutilPath = "/usr/bin/dsymutil"
            chain.stripPath = "/usr/bin/strip"
            @Assert(chain.ProcessGeneration(modules), expectSuccess)
            check(commands, tempDir)
        }
    } finally {
        manager.DeleteTempFiles()
        let _ = removeIfExists(root, recursive: true)
    }
}

@Test
class MachOPartialLinkTest {
    @TestCase
    func SymbolLocalizationAddsLeadingUnderscoreAndRespectsLiteralPrefix(): Unit {
        let symbols = ArrayList<String>([
            "_CN3pkg5localE",
            "plain_helper",
            "\u{01}_OBJC_CLASS_$_Box",
            "\u{01}raw_symbol",
            "",
            "\u{01}"
        ])
        let rendered = RenderMachOSymbolLocalizationFile(symbols)
        @Expect(rendered, "__CN3pkg5localE\n_plain_helper\n_OBJC_CLASS_$_Box\nraw_symbol\n")
    }

    @TestCase
    func StaticLibSkipsAppleLdAndArchivesPartitionsDirectlyOnNativeAndCross(): Unit {
        for (hostOS in [OSType.DARWIN, OSType.LINUX]) {
            BuildMachOPartialLinkGraph(
                ["_CN3pkg5localE"],
                ["0-pkg", "1-pkg"],
                { commands, tempDir =>
                    @Assert(commands.size, 1)
                    let archive = commands[0]
                    @Assert(archive.size, 1)
                    @Expect(archive[0].name, "/usr/bin/ar")
                    let arArgs = archive[0].GetArgs()
                    @Expect(arArgs[0], "cr")
                    @Expect(arArgs[1].endsWith("/libpkg.a"), true)
                    @Expect(MachOHasArg(arArgs, FileUtil.JoinPath(tempDir, "0-pkg.o")), true)
                    @Expect(MachOHasArg(arArgs, FileUtil.JoinPath(tempDir, "1-pkg.o")), true)
                },
                hostOS: hostOS,
                mode: OutputMode.STATIC_LIB,
                partialLd: ""
            )
        }
    }

    @TestCase
    func ExecutableAndSharedLibPassPartitionsDirectlyToLd64LldWithoutAppleLd(): Unit {
        for (hostOS in [OSType.DARWIN, OSType.LINUX]) {
            for (os in [OSType.DARWIN, OSType.IOS]) {
                for (mode in [OutputMode.EXECUTABLE, OutputMode.SHARED_LIB]) {
                    BuildMachOPartialLinkGraph(
                        ["_CN3pkg5localE"],
                        ["0-pkg", "1-pkg"],
                        { commands, tempDir =>
                            // [0] ld64.lld final link, [1] dsymutil, [2] codesign (Darwin host only) — ZERO `ld -r`.
                            @Assert(commands.size, if (hostOS == OSType.DARWIN) { 3 } else { 2 })
                            let part0 = FileUtil.JoinPath(tempDir, "0-pkg.o")
                            let part1 = FileUtil.JoinPath(tempDir, "1-pkg.o")
                            let foreignObject = FileUtil.JoinPath(tempDir, "user_foreign.o")
                            let finalLink = commands[0][0]
                            @Expect(finalLink.name, "/sdk/third_party/llvm/bin/ld64.lld")
                            let linkArgs = finalLink.GetArgs()
                            @Expect(MachOHasArg(linkArgs, part0), true)
                            @Expect(MachOHasArg(linkArgs, part1), true)
                            @Expect(MachOHasArg(linkArgs, foreignObject), true)
                            if (mode == OutputMode.SHARED_LIB) {
                                @Expect(linkArgs[1].endsWith("/libpkg.dylib"), true)
                            }
                            let dsym = commands[1][0]
                            @Expect(dsym.name, "/usr/bin/dsymutil")
                            @Expect(dsym.GetArgs()[0] != part0 && dsym.GetArgs()[0] != part1, true)
                            @Expect(dsym.GetArgs()[2].endsWith(".dSYM"), true)
                            if (hostOS == OSType.DARWIN) {
                                @Expect(commands[2][0].name, ToolName(ToolID.CODESIGN))
                            }
                        },
                        hostOS: hostOS,
                        os: os,
                        mode: mode,
                        debug: true,
                        partialLd: "",
                        foreignNames: ["user_foreign"]
                    )
                }
            }
        }
    }

    @TestCase
    func ObjOutputPartialLinkEmitsAppleLdWithArchUnexportedSymbolsAndCacheCopy(): Unit {
        for ((arch, expectedArch) in [(ArchType.AARCH64, "arm64"), (ArchType.ARM64, "arm64"),
            (ArchType.X86_64, "x86_64")]) {
            BuildMachOPartialLinkGraph(
                ["_CN3pkg5localE", "\u{01}_OBJC_METACLASS_$_Foo"],
                ["0-pkg", "1-pkg"],
                { commands, tempDir =>
                    // [0] Apple ld -r, [1] CacheCopy to output .o (no dsymutil on .o).
                    @Assert(commands.size, 2)
                    let roots = commands[0]
                    @Assert(roots.size, 1)
                    let ld = roots[0]
                    @Expect(ld.name, "/usr/bin/ld")
                    let packageObject = FileUtil.JoinPath(tempDir, "pkg.o")
                    let args = ld.GetArgs()
                    @Assert(args.size, 9)
                    @Expect(args[0], "-r")
                    @Expect(args[1], "-arch")
                    @Expect(args[2], expectedArch)
                    @Expect(args[3], "-o")
                    @Expect(args[4], packageObject)
                    @Expect(args[5], FileUtil.JoinPath(tempDir, "0-pkg.o"))
                    @Expect(args[6], FileUtil.JoinPath(tempDir, "1-pkg.o"))
                    @Expect(args[7], "-unexported_symbols_list")
                    @Expect(args[8].endsWith("pkg.__symbols"), true)
                    @Expect(MachOHasArg(args, "-keep_private_externs"), false)
                    let symbolText = String.fromUtf8(File.readFrom(args[8]))
                    @Expect(symbolText, "__CN3pkg5localE\n_OBJC_METACLASS_$_Foo\n")
                    @Assert(ld.successors.size, 1)
                    @Expect(ld.successors[0].name, "CacheCopy")
                    @Expect(ld.successors[0].GetArgs()[0], packageObject)
                    @Assert(commands[1].size, 1)
                    @Expect(commands[1][0].name, "CacheCopy")
                    @Expect(commands[1][0].GetArgs()[0], packageObject)
                },
                arch: arch,
                mode: OutputMode.OBJ,
                incremental: true,
                debug: true
            )
        }
    }

    @TestCase
    func ObjOutputWithoutSymbolsOmitsUnexportedListAndNonIncrementalSkipsCacheCopy(): Unit {
        BuildMachOPartialLinkGraph(
            [],
            ["0-pkg", "1-pkg"],
            { commands, tempDir =>
                @Assert(commands.size, 2)
                let ld = commands[0][0]
                let packageObject = FileUtil.JoinPath(tempDir, "pkg.o")
                @Expect(ld.name, "/usr/bin/ld")
                @Expect(ld.GetArgs(), ["-r", "-arch", "arm64", "-o", packageObject,
                    FileUtil.JoinPath(tempDir, "0-pkg.o"), FileUtil.JoinPath(tempDir, "1-pkg.o")])
                @Expect(ld.successors.isEmpty(), true)
                @Expect(FileUtil.FileExist(FileUtil.JoinPath(tempDir, "pkg.__symbols")), false)
                @Expect(commands[1][0].name, "CacheCopy")
                @Expect(commands[1][0].GetArgs()[0], packageObject)
            },
            mode: OutputMode.OBJ
        )
    }

    @TestCase
    func ObjOutputSingleModuleEdgeCasesAndPerPackageSymbols(): Unit {
        // Case 1: `pkg` already at `pkg.o` with no per-package symbols skips `ld -r`; `other` merges.
        BuildMachOPartialLinkGraph(
            [],
            ["pkg", "0-other", "1-other"],
            { commands, tempDir =>
                @Assert(commands.size, 2)
                let roots = commands[0]
                @Assert(roots.size, 1)
                @Expect(roots[0].name, "/usr/bin/ld")
                @Expect(roots[0].GetArgs()[4], FileUtil.JoinPath(tempDir, "other.o"))
                @Expect(commands[1][0].GetArgs()[0], FileUtil.JoinPath(tempDir, "pkg.o"))
            },
            mode: OutputMode.OBJ,
            perPkgSymbols: [("pkg", []), ("other", ["_CN5other5localE"])]
        )
        // Case 2: `pkg` already at `pkg.o` WITH symbols writes to a unique temporary before replacing `pkg.o`.
        BuildMachOPartialLinkGraph(
            ["_CN3pkg5localE"],
            ["pkg", "0-other", "1-other"],
            { commands, tempDir =>
                @Assert(commands.size, 2)
                let roots = commands[0]
                @Assert(roots.size, 2)
                let pkgLd = roots[0]
                let pkgOutput = FileUtil.JoinPath(tempDir, "pkg.o")
                let tempOutput = pkgLd.GetArgs()[4]
                @Expect(tempOutput != pkgOutput, true)
                @Expect(pkgLd.GetArgs()[5], pkgOutput)
                @Assert(pkgLd.successors.size, 1)
                let copyBack = pkgLd.successors[0]
                @Expect(copyBack.name, "CacheCopy")
                @Expect(copyBack.GetArgs(), [tempOutput, pkgOutput])
                @Assert(copyBack.successors.size, 1)
                @Expect(copyBack.successors[0].name, "RemoveTemporary")
                @Expect(copyBack.successors[0].GetArgs(), [tempOutput])
            },
            mode: OutputMode.OBJ
        )
    }

    @TestCase
    func ObjOutputPartialLinkFailsClosedWhenSystemLdUnavailable(): Unit {
        for (hostOS in [OSType.LINUX, OSType.DARWIN]) {
            BuildMachOPartialLinkGraph(
                ["_CN3pkg5localE"],
                ["0-pkg", "1-pkg"],
                { commands, _ =>
                    @Expect(commands.isEmpty(), true)
                },
                hostOS: hostOS,
                mode: OutputMode.OBJ,
                partialLd: "",
                expectSuccess: false
            )
        }
    }

    @TestCase
    func DigitPrefixedSourceNameIsPreservedForSingleModuleAndStrippedOnceForMultiPartitionObj(): Unit {
        // Single-module `0-app.cj` (isPartitionOutput=false) keeps `0-app` for STATIC_LIB and OBJ.
        BuildMachOPartialLinkGraph(
            [],
            ["0-app"],
            { commands, tempDir =>
                @Assert(commands.size, 1)
                let arArgs = commands[0][0].GetArgs()
                @Expect(arArgs[1].endsWith("/lib0-app.a"), true)
                @Expect(MachOHasArg(arArgs, FileUtil.JoinPath(tempDir, "0-app.o")), true)
            },
            mode: OutputMode.STATIC_LIB,
            partialLd: "",
            partitionMode: 0
        )
        // Multi-partition OutputMode.OBJ for `0-app.cj` (`0-0-app`, `1-0-app` with isPartitionOutput=true)
        // strips ONLY the partition prefix -> `0-app.o` (NOT `app.o`).
        BuildMachOPartialLinkGraph(
            [],
            ["0-0-app", "1-0-app"],
            { commands, tempDir =>
                @Assert(commands.size, 2)
                let merged = FileUtil.JoinPath(tempDir, "0-app.o")
                @Expect(commands[0][0].GetArgs(), ["-r", "-arch", "arm64", "-o", merged,
                    FileUtil.JoinPath(tempDir, "0-0-app.o"), FileUtil.JoinPath(tempDir, "1-0-app.o")])
                let copyArgs = commands[1][0].GetArgs()
                @Expect(copyArgs[0], merged)
                @Expect(copyArgs[1].endsWith("/0-app.o"), true)
                @Expect(copyArgs[1].endsWith("/app.o"), false)
            },
            mode: OutputMode.OBJ,
            partitionMode: 1
        )
    }
}

@When[os == "Linux"]
@Test
class MachOPartialLdDiscoveryTest {
    @TestCase
    func PrepareDependencyPathDiscoversSystemLdOnlyOnDarwinHost(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let userBin = FileUtil.JoinPath(root, "user-bin")
        let llvmBin = FileUtil.JoinPath(root, "third_party/llvm/bin")
        FSDirectory.create(userBin, recursive: true)
        FSDirectory.create(llvmBin, recursive: true)
        let manager = TempFileManager.Instance()
        try {
            for (tool in ["ar", "ld", "dsymutil", "strip"]) {
                @Assert(execute("/bin/cp", ["/usr/bin/true", FileUtil.JoinPath(userBin, tool)]), 0)
            }
            @Assert(execute("/bin/cp", ["/usr/bin/true", FileUtil.JoinPath(llvmBin, "ld64.lld")]), 0)
            for (hostOS in [OSType.DARWIN, OSType.LINUX]) {
                let options = DriverOptions()
                options.output = root
                options.host.os = hostOS
                options.target.os = OSType.DARWIN
                options.target.vendor = Vendor.APPLE
                options.target.arch = ArchType.AARCH64
                options.environment.paths.add(userBin)
                @Assert(manager.Init(options, false), true)
                let commands = ArrayList<ToolBatch>()
                try (diag = DiagnosticEngine()) {
                    let driver = Driver(["cjc"], diag)
                    driver.cangjieHome = root
                    let chain = Darwin_CJNATIVE(driver, options, commands)
                    @Assert(chain.PrepareDependencyPath(), true)
                    if (hostOS == OSType.DARWIN) {
                        @Expect(chain.partialLdPath, FileUtil.JoinPath(userBin, "ld"))
                    } else {
                        @Expect(chain.partialLdPath.isEmpty(), true)
                    }
                }
                manager.DeleteTempFiles()
            }
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
