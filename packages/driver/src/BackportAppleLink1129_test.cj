package cjcj::driver

import cjcj::frontend.DiagnosticEngine
import cjcj::option.{ArchType, EnvironmentType, OSType, OutputMode, Vendor}
import cjcj::option.TempFileInfo as AppleTempFileInfo
import std.collection.*
import std.fs.{File, removeIfExists}
import std.fs.Directory as FSDirectory
import std.unittest.*
import std.unittest.testmacro.*

private func AppleLinkArgs(os: OSType, mode: OutputMode, staticStd: Option<Bool>, staticRuntime!: Bool = false,
    debug!: Bool = false, ast!: Bool = true): Array<String> {
    let root = FSDirectory.createTemp(".").toString()
    let options = DriverOptions()
    options.output = root
    options.outputMode = mode
    options.moduleName = "apple_link"
    options.host.os = OSType.LINUX
    options.target.vendor = Vendor.APPLE
    options.target.arch = ArchType.X86_64
    options.target.os = os
    if (os == OSType.IOS) {
        options.target.env = EnvironmentType.SIMULATOR
    }
    options.sysroot = root
    options.linkStaticStd = staticStd
    options.linkStatic = staticRuntime
    options.enableCompileDebug = debug
    options.indirectBuiltinDependencies.add("std.core.cjo")
    if (ast) {
        options.directBuiltinDependencies.add("std.ast.cjo")
    }
    File.writeTo(FileUtil.JoinPath(root, "SDKSettings.json"), "{\"Version\": \"15.0\"}".toArray())
    let manager = TempFileManager.Instance()
    try {
        @Assert(manager.Init(options, false))
        let commands = ArrayList<ToolBatch>()
        try (diag = DiagnosticEngine()) {
            let driver = Driver(["cjc"], diag)
            driver.cangjieHome = root
            let chain: ToolChain = if (os == OSType.IOS) {
                IOS_CJNATIVE(driver, options, commands)
            } else {
                Darwin_CJNATIVE(driver, options, commands)
            }
            @Assert(chain.ProcessGeneration(ArrayList<AppleTempFileInfo>()))
            @Assert(!commands.isEmpty())
        }
        return commands[0][0].GetArgs()
    } finally {
        manager.DeleteTempFiles()
        let _ = removeIfExists(root, recursive: true)
    }
}

private func AppleHasArg(args: Array<String>, value: String): Bool {
    for (arg in args) {
        if (arg == value) {
            return true
        }
    }
    return false
}

private func AppleCountSuffix(args: Array<String>, suffix: String): Int64 {
    var count = 0
    for (arg in args) {
        if (arg.endsWith(suffix)) {
            count++
        }
    }
    return count
}

@Test
class BackportAppleLink1129 {
    @TestCase
    func IosStaticAstUsesMachOLibraries(): Unit {
        for (args in [AppleLinkArgs(OSType.IOS, OutputMode.EXECUTABLE, None),
            AppleLinkArgs(OSType.IOS, OutputMode.SHARED_LIB, Some(true))]) {
            @Expect(AppleCountSuffix(args, "/libcangjie-std-ast.a"), 1)
            @Expect(AppleCountSuffix(args, "/libcangjie-std-core.a"), 1)
            @Expect(AppleHasArg(args, "-lcangjie-std-astFFI"))
            @Expect(AppleCountSuffix(args, "-lc++"), 1)
            @Expect(!AppleHasArg(args, "-l:libcangjie-std-astFFI.a"))
            @Expect(AppleHasArg(args, "ios-simulator"))
            @Expect(AppleHasArg(args, "-S"))
        }
    }

    @TestCase
    func IosDynamicAndArchiveLinksDoNotAddAstFfi(): Unit {
        for (args in [AppleLinkArgs(OSType.IOS, OutputMode.SHARED_LIB, None),
            AppleLinkArgs(OSType.IOS, OutputMode.EXECUTABLE, Some(false))]) {
            @Expect(AppleHasArg(args, "-lcangjie-std-ast"))
            @Expect(AppleCountSuffix(args, "std-astFFI.a"), 0)
            @Expect(!AppleHasArg(args, "-lcangjie-std-astFFI"))
            @Expect(!AppleHasArg(args, "-lc++"))
        }
        let archive = AppleLinkArgs(OSType.IOS, OutputMode.STATIC_LIB, Some(true))
        @Expect(archive[0], "cr")
        @Expect(!AppleHasArg(archive, "-lc++"))
        let core = AppleLinkArgs(OSType.IOS, OutputMode.EXECUTABLE, None, ast: false)
        @Expect(AppleCountSuffix(core, "/libcangjie-std-core.a"), 1)
        @Expect(!AppleHasArg(core, "-lc++"))
    }

    @TestCase
    func DarwinMacOS15KeepsCrossAndSymbolOptions(): Unit {
        let ordinary = AppleLinkArgs(OSType.DARWIN, OutputMode.EXECUTABLE, None)
        @Expect(AppleHasArg(ordinary, "macos"))
        @Expect(AppleHasArg(ordinary, "15.0"))
        @Expect(AppleHasArg(ordinary, "-syslibroot"))
        @Expect(AppleHasArg(ordinary, "-lcangjie-std-ast"))
        @Expect(!AppleHasArg(ordinary, "-lc++"))
        @Expect(AppleHasArg(ordinary, "-S"))
        let allStatic = AppleLinkArgs(OSType.DARWIN, OutputMode.EXECUTABLE, None, staticRuntime: true, debug: true)
        @Expect(AppleCountSuffix(allStatic, "/libcangjie-std-ast.a"), 1)
        @Expect(AppleHasArg(allStatic, "-lcangjie-std-astFFI"))
        @Expect(AppleCountSuffix(allStatic, "-lc++"), 1)
        @Expect(!AppleHasArg(allStatic, "-S"))
    }
}
