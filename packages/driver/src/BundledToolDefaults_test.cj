package cjcj::driver

import cjcj::frontend.DiagnosticEngine
import cjcj::option.*
import cjcj::option.TempFileInfo as BundledTempFileInfo
import std.collection.ArrayList
import std.fs.{File, removeIfExists}
import std.fs.Directory as FSDirectory
@When[os == "Linux"]
import std.process.execute
import std.unittest.*
import std.unittest.testmacro.*

private func HasLinkArg(args: Array<String>, expected: String): Bool {
    for (arg in args) {
        if (arg == expected) {
            return true
        }
    }
    return false
}

private func FindLinkArgIndex(args: Array<String>, expected: String): Int64 {
    for (i in 0..args.size) {
        if (args[i] == expected) {
            return i
        }
    }
    return -1
}

private func CountLinkArg(args: Array<String>, expected: String): Int64 {
    var count: Int64 = 0
    for (arg in args) {
        if (arg == expected) {
            count++
        }
    }
    return count
}

@When[os == "Linux"]
private func InstallFakeExecutable(dir: String, name: String): String {
    let path = FileUtil.JoinPath(dir, name)
    @Assert(execute("/bin/cp", ["/usr/bin/true", path]), 0)
    return path
}

@When[os == "Linux"]
@Test
class BundledToolDefaultsTest {
    @TestCase
    func LinuxDefaultsToBundledLldAndLlvmArWithOverridesAndFallback(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let llvmBin = FileUtil.JoinPath(root, "third_party/llvm/bin")
        let userBin = FileUtil.JoinPath(root, "user-bin")
        let overrideBin = FileUtil.JoinPath(root, "override-bin")
        let libOnlyDir = FileUtil.JoinPath(root, "lib-only")
        FSDirectory.create(llvmBin, recursive: true)
        FSDirectory.create(userBin, recursive: true)
        FSDirectory.create(overrideBin, recursive: true)
        FSDirectory.create(libOnlyDir, recursive: true)
        let manager = TempFileManager.Instance()
        try {
            let _ = InstallFakeExecutable(llvmBin, "llvm-objcopy")
            let bundledLld = InstallFakeExecutable(llvmBin, "ld.lld")
            let bundledAr = InstallFakeExecutable(llvmBin, "llvm-ar")
            let hostLd = InstallFakeExecutable(userBin, "ld")
            let hostAr = InstallFakeExecutable(userBin, "ar")
            let overrideLd = InstallFakeExecutable(overrideBin, "ld")
            let overrideAr = InstallFakeExecutable(overrideBin, "ar")

            // 1. Default non-LTO Linux selects bundled ld.lld and bundled llvm-ar.
            let defOpts = DriverOptions()
            defOpts.output = root
            defOpts.outputMode = OutputMode.EXECUTABLE
            defOpts.environment.paths.add(userBin)
            @Assert(manager.Init(defOpts, false), true)
            let defCmds = ArrayList<ToolBatch>()
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Linux_CJNATIVE(driver, defOpts, defCmds)
                @Assert(chain.PrepareDependencyPath(), true)
                @Expect(chain.ldPath, bundledLld)
                @Expect(chain.arPath, bundledAr)
                @Expect(chain.llvmArPath, bundledAr)
            }
            manager.DeleteTempFiles()

            // 2. -B pointing at a library-only directory still selects bundled ld.lld and llvm-ar.
            let libOpts = DriverOptions()
            libOpts.output = root
            libOpts.outputMode = OutputMode.STATIC_LIB
            libOpts.environment.paths.add(userBin)
            libOpts.toolChainPaths.add(libOnlyDir)
            @Assert(manager.Init(libOpts, false), true)
            let libCmds = ArrayList<ToolBatch>()
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Linux_CJNATIVE(driver, libOpts, libCmds)
                @Assert(chain.PrepareDependencyPath(), true)
                @Expect(chain.ldPath, bundledLld)
                @Expect(chain.arPath, bundledAr)
                let objs = ArrayList<BundledTempFileInfo>([
                    BundledTempFileInfo(fileName: "pkg", filePath: FileUtil.JoinPath(manager.GetTempFolder(), "pkg.o"),
                        rawPath: FileUtil.JoinPath(manager.GetTempFolder(), "pkg.o"), isFrontendOutput: true)
                ])
                @Assert(chain.ProcessGeneration(objs), true)
                @Assert(libCmds.size, 1)
                @Expect(libCmds[0][0].name, bundledAr)
                @Expect(libCmds[0][0].GetArgs()[0], "crD")
            }
            manager.DeleteTempFiles()

            // 3. -B containing ld and ar overrides bundled tools for non-LTO builds.
            let ovOpts = DriverOptions()
            ovOpts.output = root
            ovOpts.outputMode = OutputMode.EXECUTABLE
            ovOpts.environment.paths.add(userBin)
            ovOpts.toolChainPaths.add(overrideBin)
            @Assert(manager.Init(ovOpts, false), true)
            let ovCmds = ArrayList<ToolBatch>()
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Linux_CJNATIVE(driver, ovOpts, ovCmds)
                @Assert(chain.PrepareDependencyPath(), true)
                @Expect(chain.ldPath, overrideLd)
                @Expect(chain.arPath, overrideAr)
            }
            manager.DeleteTempFiles()

            // 4. LTO still requires bundled ld.lld even when -B contains host ld.
            let ltoOpts = DriverOptions()
            ltoOpts.output = root
            ltoOpts.ltoMod = LTOMode.THIN_LTO
            ltoOpts.environment.paths.add(userBin)
            ltoOpts.toolChainPaths.add(overrideBin)
            @Assert(manager.Init(ltoOpts, false), true)
            let ltoCmds = ArrayList<ToolBatch>()
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Linux_CJNATIVE(driver, ltoOpts, ltoCmds)
                @Assert(chain.PrepareDependencyPath(), true)
                @Expect(chain.ldPath, bundledLld)
            }
            manager.DeleteTempFiles()

            // 5. Removing bundled ld.lld and llvm-ar falls back cleanly to host ld and ar.
            let _ = removeIfExists(bundledLld)
            let _ = removeIfExists(bundledAr)
            let fbOpts = DriverOptions()
            fbOpts.output = root
            fbOpts.environment.paths.add(userBin)
            @Assert(manager.Init(fbOpts, false), true)
            let fbCmds = ArrayList<ToolBatch>()
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Linux_CJNATIVE(driver, fbOpts, fbCmds)
                @Assert(chain.PrepareDependencyPath(), true)
                @Expect(chain.ldPath, hostLd)
                @Expect(chain.arPath, hostAr)
                @Expect(chain.llvmArPath.isEmpty(), true)
            }
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func AndroidDefaultsToBundledLlvmArWithFallbackAndOverride(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let llvmBin = FileUtil.JoinPath(root, "third_party/llvm/bin")
        let userBin = FileUtil.JoinPath(root, "user-bin")
        let overrideBin = FileUtil.JoinPath(root, "override-bin")
        FSDirectory.create(llvmBin, recursive: true)
        FSDirectory.create(userBin, recursive: true)
        FSDirectory.create(overrideBin, recursive: true)
        let manager = TempFileManager.Instance()
        try {
            let _ = InstallFakeExecutable(llvmBin, "llvm-objcopy")
            let bundledLld = InstallFakeExecutable(llvmBin, "ld.lld")
            let bundledAr = InstallFakeExecutable(llvmBin, "llvm-ar")
            let userAr = InstallFakeExecutable(userBin, "llvm-ar")
            let overrideAr = InstallFakeExecutable(overrideBin, "llvm-ar")

            let makeOpts = { =>
                let opts = DriverOptions()
                opts.output = root
                opts.target.os = OSType.LINUX
                opts.target.arch = ArchType.AARCH64
                opts.target.env = EnvironmentType.ANDROID
                opts.target.apiLevel = "31"
                opts.environment.paths.add(userBin)
                return opts
            }

            // Default selects bundled llvm-ar.
            let opts1 = makeOpts()
            @Assert(manager.Init(opts1, false), true)
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Android_CJNATIVE(driver, opts1, ArrayList<ToolBatch>())
                @Assert(chain.PrepareDependencyPath(), true)
                @Expect(chain.arPath, bundledAr)
                @Expect(chain.ldPath, bundledLld)
            }
            manager.DeleteTempFiles()

            // -B override wins when llvm-ar is present in -B.
            let opts2 = makeOpts()
            opts2.toolChainPaths.add(overrideBin)
            @Assert(manager.Init(opts2, false), true)
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Android_CJNATIVE(driver, opts2, ArrayList<ToolBatch>())
                @Assert(chain.PrepareDependencyPath(), true)
                @Expect(chain.arPath, overrideAr)
            }
            manager.DeleteTempFiles()

            // Fallback to user PATH llvm-ar when bundled llvm-ar is absent.
            let _ = removeIfExists(bundledAr)
            let opts3 = makeOpts()
            @Assert(manager.Init(opts3, false), true)
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Android_CJNATIVE(driver, opts3, ArrayList<ToolBatch>())
                @Assert(chain.PrepareDependencyPath(), true)
                @Expect(chain.arPath, userAr)
            }
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func MachODefaultsToBundledLlvmArCrDAndResolvesDsymutilStripLazily(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let llvmBin = FileUtil.JoinPath(root, "third_party/llvm/bin")
        let emptyUserBin = FileUtil.JoinPath(root, "empty-user-bin")
        let debugUserBin = FileUtil.JoinPath(root, "debug-user-bin")
        let overrideBin = FileUtil.JoinPath(root, "override-bin")
        FSDirectory.create(llvmBin, recursive: true)
        FSDirectory.create(emptyUserBin, recursive: true)
        FSDirectory.create(debugUserBin, recursive: true)
        FSDirectory.create(overrideBin, recursive: true)
        let manager = TempFileManager.Instance()
        try {
            let bundledLd64 = InstallFakeExecutable(llvmBin, "ld64.lld")
            let bundledAr = InstallFakeExecutable(llvmBin, "llvm-ar")
            let userDsym = InstallFakeExecutable(debugUserBin, "dsymutil")
            let userStrip = InstallFakeExecutable(debugUserBin, "llvm-strip")
            let overrideAr = InstallFakeExecutable(overrideBin, "ar")

            let makeOpts = { mode: OutputMode, debug: Bool, strip: Bool =>
                let opts = DriverOptions()
                opts.output = root
                opts.outputMode = mode
                opts.moduleName = "macho_lazy"
                opts.host.os = OSType.LINUX
                opts.target.os = OSType.DARWIN
                opts.target.vendor = Vendor.APPLE
                opts.target.arch = ArchType.AARCH64
                opts.enableCompileDebug = debug
                opts.stripSymbolTable = strip
                opts.environment.paths.add(emptyUserBin)
                return opts
            }

            // 1. Non-debug, non-strip cross-link succeeds with ZERO host ar/dsymutil/strip!
            let nonDbg = makeOpts(OutputMode.EXECUTABLE, false, false)
            @Assert(manager.Init(nonDbg, false), true)
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Darwin_CJNATIVE(driver, nonDbg, ArrayList<ToolBatch>())
                @Assert(chain.PrepareDependencyPath(), true)
                @Expect(chain.ldPath, bundledLd64)
                @Expect(chain.arPath, bundledAr)
                @Expect(chain.dsymutilPath.isEmpty(), true)
                @Expect(chain.stripPath.isEmpty(), true)
            }
            manager.DeleteTempFiles()

            // 2. Static archive with bundled llvm-ar uses "crD".
            let staticOpts = makeOpts(OutputMode.STATIC_LIB, true, true)
            @Assert(manager.Init(staticOpts, false), true)
            let arCmds = ArrayList<ToolBatch>()
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Darwin_CJNATIVE(driver, staticOpts, arCmds)
                // Static archives do not invoke dsymutil/strip, so missing host tools must not fail them.
                @Assert(chain.PrepareDependencyPath(), true)
                @Expect(chain.arPath, bundledAr)
                let objs = ArrayList<BundledTempFileInfo>([
                    BundledTempFileInfo(fileName: "pkg", filePath: FileUtil.JoinPath(manager.GetTempFolder(), "pkg.o"),
                        rawPath: FileUtil.JoinPath(manager.GetTempFolder(), "pkg.o"), isFrontendOutput: true)
                ])
                @Assert(chain.ProcessGeneration(objs), true)
                @Assert(arCmds.size, 1)
                @Expect(arCmds[0][0].name, bundledAr)
                @Expect(arCmds[0][0].GetArgs()[0], "crD")
            }
            manager.DeleteTempFiles()

            // 3. -B override with host ar uses "cr" (Apple BSD ar compatibility).
            let ovStaticOpts = makeOpts(OutputMode.STATIC_LIB, false, false)
            ovStaticOpts.toolChainPaths.add(overrideBin)
            @Assert(manager.Init(ovStaticOpts, false), true)
            let ovArCmds = ArrayList<ToolBatch>()
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Darwin_CJNATIVE(driver, ovStaticOpts, ovArCmds)
                @Assert(chain.PrepareDependencyPath(), true)
                @Expect(chain.arPath, overrideAr)
                let objs = ArrayList<BundledTempFileInfo>([
                    BundledTempFileInfo(fileName: "pkg", filePath: FileUtil.JoinPath(manager.GetTempFolder(), "pkg.o"),
                        rawPath: FileUtil.JoinPath(manager.GetTempFolder(), "pkg.o"), isFrontendOutput: true)
                ])
                @Assert(chain.ProcessGeneration(objs), true)
                @Assert(ovArCmds.size, 1)
                @Expect(ovArCmds[0][0].name, overrideAr)
                @Expect(ovArCmds[0][0].GetArgs()[0], "cr")
            }
            manager.DeleteTempFiles()

            // 4. -g executable/dylib fails closed when dsymutil is missing, succeeds when present.
            for (mode in [OutputMode.EXECUTABLE, OutputMode.SHARED_LIB]) {
                let dbgMissing = makeOpts(mode, true, false)
                @Assert(manager.Init(dbgMissing, false), true)
                try (diag = DiagnosticEngine()) {
                    let driver = Driver(["cjc"], diag)
                    driver.cangjieHome = root
                    let chain = Darwin_CJNATIVE(driver, dbgMissing, ArrayList<ToolBatch>())
                    @Expect(chain.PrepareDependencyPath(), false)
                }
                manager.DeleteTempFiles()

                let dbgPresent = makeOpts(mode, true, false)
                dbgPresent.environment.paths.add(debugUserBin)
                @Assert(manager.Init(dbgPresent, false), true)
                try (diag = DiagnosticEngine()) {
                    let driver = Driver(["cjc"], diag)
                    driver.cangjieHome = root
                    let chain = Darwin_CJNATIVE(driver, dbgPresent, ArrayList<ToolBatch>())
                    @Assert(chain.PrepareDependencyPath(), true)
                    @Expect(chain.dsymutilPath, userDsym)
                }
                manager.DeleteTempFiles()
            }

            // 5. --strip-all executable fails closed when strip is missing, succeeds when present.
            let stripMissing = makeOpts(OutputMode.EXECUTABLE, false, true)
            @Assert(manager.Init(stripMissing, false), true)
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Darwin_CJNATIVE(driver, stripMissing, ArrayList<ToolBatch>())
                @Expect(chain.PrepareDependencyPath(), false)
            }
            manager.DeleteTempFiles()

            let stripPresent = makeOpts(OutputMode.EXECUTABLE, false, true)
            stripPresent.environment.paths.add(debugUserBin)
            @Assert(manager.Init(stripPresent, false), true)
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Darwin_CJNATIVE(driver, stripPresent, ArrayList<ToolBatch>())
                @Assert(chain.PrepareDependencyPath(), true)
                @Expect(chain.stripPath, userStrip)
            }
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func MachOWiresDeadStripWhenGcSectionsExplicitlyEnabled(): Unit {
        for (os in [OSType.DARWIN, OSType.IOS]) {
            for (mode in [OutputMode.EXECUTABLE, OutputMode.SHARED_LIB]) {
                for (gcEnabled in [false, true]) {
                    let root = FSDirectory.createTemp(".").toString()
                    let options = DriverOptions()
                    options.output = root
                    options.outputMode = mode
                    options.moduleName = "macho_dead_strip"
                    options.host.os = OSType.LINUX
                    options.target.os = os
                    options.target.vendor = Vendor.APPLE
                    options.target.arch = ArchType.AARCH64
                    if (os == OSType.IOS) {
                        options.target.env = EnvironmentType.SIMULATOR
                    }
                    options.sysroot = root
                    options.enableGcSections = gcEnabled
                    File.writeTo(FileUtil.JoinPath(root, "SDKSettings.json"), "{\"Version\": \"15.0\"}".toArray())
                    let manager = TempFileManager.Instance()
                    try {
                        @Assert(manager.Init(options, false), true)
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
                            @Assert(chain.ProcessGeneration(ArrayList<BundledTempFileInfo>()), true)
                            @Assert(commands.size, 1)
                            @Expect(HasLinkArg(commands[0][0].GetArgs(), "-dead_strip"), gcEnabled)
                        }
                    } finally {
                        manager.DeleteTempFiles()
                        let _ = removeIfExists(root, recursive: true)
                    }
                }
            }
        }
    }

    @TestCase
    func LinuxBundledLldEmitsCRuntimeLibrarySearchPathsAfterGccLibPath(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let llvmBin = FileUtil.JoinPath(root, "third_party/llvm/bin")
        let userLib = FileUtil.JoinPath(root, "user-lib")
        let sysroot = FileUtil.JoinPath(root, "sysroot")
        let sysLib = FileUtil.JoinPath(sysroot, "lib")
        let sysUsrLib = FileUtil.JoinPath(sysroot, "usr/lib")
        let sysTripleLib = FileUtil.JoinPath(sysUsrLib, "aarch64-linux-gnu")
        let sysGccLib = FileUtil.JoinPath(sysUsrLib, "gcc/aarch64-linux-gnu/14")
        let armSysroot = FileUtil.JoinPath(root, "arm-sysroot")
        let armLib = FileUtil.JoinPath(armSysroot, "lib")
        let armUsrLib = FileUtil.JoinPath(armSysroot, "usr/lib")
        FSDirectory.create(llvmBin, recursive: true)
        FSDirectory.create(userLib, recursive: true)
        FSDirectory.create(sysLib, recursive: true)
        FSDirectory.create(sysTripleLib, recursive: true)
        FSDirectory.create(sysGccLib, recursive: true)
        FSDirectory.create(armLib, recursive: true)
        FSDirectory.create(armUsrLib, recursive: true)
        File.writeTo(FileUtil.JoinPath(sysGccLib, "crtbeginS.o"), Array<UInt8>())
        File.writeTo(FileUtil.JoinPath(sysGccLib, "crtendS.o"), Array<UInt8>())
        let manager = TempFileManager.Instance()
        try {
            let _ = InstallFakeExecutable(llvmBin, "llvm-objcopy")
            let _ = InstallFakeExecutable(llvmBin, "llvm-ar")
            let bundledLld = InstallFakeExecutable(llvmBin, "ld.lld")

            // 1. Cross-compile Linux aarch64 with --sysroot: bundled ld.lld must receive
            //    sysroot C runtime library dirs AFTER user -L, Cangjie SDK -L, and -L<gccLibPath>.
            let crossOpts = DriverOptions()
            crossOpts.output = root
            crossOpts.outputMode = OutputMode.EXECUTABLE
            crossOpts.moduleName = "cross_sysroot_c_rt"
            crossOpts.host.arch = ArchType.X86_64
            crossOpts.host.os = OSType.LINUX
            crossOpts.host.env = EnvironmentType.GNU
            crossOpts.target.arch = ArchType.AARCH64
            crossOpts.target.os = OSType.LINUX
            crossOpts.target.env = EnvironmentType.GNU
            crossOpts.sysroot = sysroot
            crossOpts.customizedSysroot = true
            crossOpts.librarySearchPaths.add(userLib)
            @Assert(manager.Init(crossOpts, false), true)
            let crossCmds = ArrayList<ToolBatch>()
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Linux_CJNATIVE(driver, crossOpts, crossCmds)
                chain.InitializeLibraryPaths()
                @Assert(chain.PrepareDependencyPath(), true)
                @Expect(chain.ldPath, bundledLld)
                let objPath = FileUtil.JoinPath(manager.GetTempFolder(), "cross_sysroot_c_rt.o")
                let objs = ArrayList<BundledTempFileInfo>([
                    BundledTempFileInfo(fileName: "cross_sysroot_c_rt", filePath: objPath,
                        rawPath: objPath, isFrontendOutput: true)
                ])
                @Assert(chain.ProcessGeneration(objs), true)
                @Assert(crossCmds.size, 1)
                let args = crossCmds[0][0].GetArgs()
                let userIdx = FindLinkArgIndex(args, "-L" + userLib)
                let sdkIdx = FindLinkArgIndex(args, "-L" + FileUtil.JoinPath(root, "lib/linux_aarch64_cjnative"))
                let gccIdx = FindLinkArgIndex(args, "-L" + sysGccLib)
                let tripleIdx = FindLinkArgIndex(args, "-L" + sysTripleLib)
                let usrLibIdx = FindLinkArgIndex(args, "-L" + sysUsrLib)
                let libIdx = FindLinkArgIndex(args, "-L" + sysLib)
                @Assert(userIdx >= 0, true)
                @Assert(sdkIdx > userIdx, true)
                @Assert(gccIdx > sdkIdx, true)
                @Assert(tripleIdx > gccIdx, true)
                @Assert(usrLibIdx > gccIdx, true)
                @Assert(libIdx > gccIdx, true)
                @Expect(CountLinkArg(args, "-L" + sysTripleLib), 1)
                @Expect(CountLinkArg(args, "-L" + sysUsrLib), 1)
            }
            manager.DeleteTempFiles()

            // 2. Native Linux host (default sysroot="/"): every discovered existing C runtime
            //    directory is emitted as -L after user -L and SDK -L.
            let nativeOpts = DriverOptions()
            nativeOpts.output = root
            nativeOpts.outputMode = OutputMode.EXECUTABLE
            nativeOpts.moduleName = "native_linux_c_rt"
            nativeOpts.host = HostTripleInfo()
            nativeOpts.target = HostTripleInfo()
            nativeOpts.librarySearchPaths.add(userLib)
            @Assert(manager.Init(nativeOpts, false), true)
            let nativeCmds = ArrayList<ToolBatch>()
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Linux_CJNATIVE(driver, nativeOpts, nativeCmds)
                chain.InitializeLibraryPaths()
                @Assert(chain.PrepareDependencyPath(), true)
                @Expect(chain.ldPath, bundledLld)
                let objPath = FileUtil.JoinPath(manager.GetTempFolder(), "native_linux_c_rt.o")
                let objs = ArrayList<BundledTempFileInfo>([
                    BundledTempFileInfo(fileName: "native_linux_c_rt", filePath: objPath,
                        rawPath: objPath, isFrontendOutput: true)
                ])
                @Assert(chain.ProcessGeneration(objs), true)
                @Assert(nativeCmds.size, 1)
                let args = nativeCmds[0][0].GetArgs()
                let cRuntimeDirs = chain.GetCRuntimeLibraryPath()
                @Assert(!cRuntimeDirs.isEmpty(), true)
                let userIdx = FindLinkArgIndex(args, "-L" + userLib)
                let runtimeIdx = FindLinkArgIndex(args,
                    "-L" + FileUtil.JoinPath(FileUtil.JoinPath(root, "runtime/lib"), nativeOpts.GetCangjieLibTargetPathName()))
                @Assert(userIdx >= 0, true)
                @Assert(runtimeIdx > userIdx, true)
                for (dir in cRuntimeDirs) {
                    if (FileUtil.IsDir(dir)) {
                        let idx = FindLinkArgIndex(args, "-L" + dir)
                        @Assert(idx > runtimeIdx, true)
                        @Expect(CountLinkArg(args, "-L" + dir), 1)
                    }
                }
            }
            manager.DeleteTempFiles()

            // 3. ARM32 deduplication: archFolderName == "lib" adds <sysroot>/lib and
            //    <sysroot>/usr/lib twice in AddCRuntimeLibraryPaths; emitted -L must be deduplicated.
            let armOpts = DriverOptions()
            armOpts.output = root
            armOpts.outputMode = OutputMode.EXECUTABLE
            armOpts.moduleName = "arm32_dedup_c_rt"
            armOpts.target.arch = ArchType.ARM32
            armOpts.target.os = OSType.LINUX
            armOpts.target.env = EnvironmentType.GNU
            armOpts.sysroot = armSysroot
            armOpts.customizedSysroot = true
            @Assert(manager.Init(armOpts, false), true)
            let armCmds = ArrayList<ToolBatch>()
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Linux_CJNATIVE(driver, armOpts, armCmds)
                chain.InitializeLibraryPaths()
                @Assert(chain.PrepareDependencyPath(), true)
                let objPath = FileUtil.JoinPath(manager.GetTempFolder(), "arm32_dedup_c_rt.o")
                let objs = ArrayList<BundledTempFileInfo>([
                    BundledTempFileInfo(fileName: "arm32_dedup_c_rt", filePath: objPath,
                        rawPath: objPath, isFrontendOutput: true)
                ])
                @Assert(chain.ProcessGeneration(objs), true)
                @Assert(armCmds.size, 1)
                let args = armCmds[0][0].GetArgs()
                @Expect(CountLinkArg(args, "-L" + armLib), 1)
                @Expect(CountLinkArg(args, "-L" + armUsrLib), 1)
            }
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func RuntimeSearchIncludesAppleAndMinGWTripleDirectories(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        try (diag = DiagnosticEngine()) {
            let driver = Driver(["cjc"], diag)
            driver.cangjieHome = root
            for ((target, lib, other) in [("aarch64-apple-darwin", "usr/lib", "x86_64-apple-darwin"),
                ("x86_64-w64-mingw32", "lib", "x86_64-linux-gnu")]) {
                let opts = DriverOptions()
                @Assert(ParseTargetTriple(opts, target))
                opts.sysroot = root
                opts.customizedSysroot = true
                let dir = FileUtil.JoinPath(root, lib)
                let expected = FileUtil.JoinPath(dir, target)
                let unrelated = FileUtil.JoinPath(dir, other)
                FSDirectory.create(expected, recursive: true)
                FSDirectory.create(unrelated, recursive: true)
                let commands = ArrayList<ToolBatch>()
                let chain: ToolChain = if (opts.target.IsMinGW()) {
                    MinGW_CJNATIVE(driver, opts, commands)
                } else {
                    MachO(driver, opts, commands)
                }
                chain.InitializeLibraryPaths()
                @Expect(chain.GetCRuntimeLibraryPath().contains(expected))
                @Expect(!chain.GetCRuntimeLibraryPath().contains(unrelated))
            }
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func MinGWEmitUserLibraryPathsBeforeBundledMingwLibPath(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let mingwLib = FileUtil.JoinPath(root, "third_party/mingw/lib")
        let userLib = FileUtil.JoinPath(root, "user_mingw_lib")
        let cangjieLib = FileUtil.JoinPath(root, "lib/windows_x86_64_cjnative")
        FSDirectory.create(mingwLib, recursive: true)
        FSDirectory.create(userLib, recursive: true)
        FSDirectory.create(cangjieLib, recursive: true)
        try (diag = DiagnosticEngine()) {
            let opts = DriverOptions()
            opts.target.arch = ArchType.X86_64
            opts.target.os = OSType.WINDOWS
            opts.target.env = EnvironmentType.GNU
            opts.librarySearchPaths.add(userLib)
            let driver = Driver(["cjc"], diag)
            driver.cangjieHome = root
            let chain = MinGW_CJNATIVE(driver, opts, ArrayList<ToolBatch>())
            let tool = Tool("ld.lld", ToolType.BACKEND, opts.environment.allVariables)
            chain.HandleLibrarySearchPaths(tool, cangjieLib)
            let args = tool.GetArgs()
            let userIdx = FindLinkArgIndex(args, "-L" + userLib)
            let mingwIdx = FindLinkArgIndex(args, "-L" + mingwLib)
            @Assert(userIdx >= 0, true)
            @Assert(mingwIdx > userIdx, true)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func MinGWSearchesBundledLibrariesBeforeMinGWFoundOnPath(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let mingwLib = FileUtil.JoinPath(root, "third_party/mingw/lib")
        let userLib = FileUtil.JoinPath(root, "user_mingw_lib")
        let cangjieLib = FileUtil.JoinPath(root, "lib/windows_x86_64_cjnative")
        let hostBin = FileUtil.JoinPath(root, "mingw64/bin")
        let hostLib = FileUtil.JoinPath(root, "mingw64/lib")
        let hostTargetLib = FileUtil.JoinPath(root, "mingw64/x86_64-w64-mingw32/lib")
        for (dir in [mingwLib, userLib, cangjieLib, hostBin, hostLib, hostTargetLib]) {
            FSDirectory.create(dir, recursive: true)
        }
        let _ = InstallFakeExecutable(hostBin, "x86_64-w64-mingw32-gcc.exe")
        try (diag = DiagnosticEngine()) {
            let opts = DriverOptions()
            opts.target.arch = ArchType.X86_64
            opts.target.os = OSType.WINDOWS
            opts.target.env = EnvironmentType.GNU
            opts.librarySearchPaths.add(userLib)
            opts.environment.paths.add(hostBin)
            let driver = Driver(["cjc"], diag)
            driver.cangjieHome = root
            let chain = MinGW_CJNATIVE(driver, opts, ArrayList<ToolBatch>())
            chain.InitializeLibraryPaths()
            let tool = Tool("ld.lld", ToolType.BACKEND, opts.environment.allVariables)
            chain.HandleLibrarySearchPaths(tool, cangjieLib)
            let args = tool.GetArgs()
            let userIdx = FindLinkArgIndex(args, "-L" + userLib)
            let mingwIdx = FindLinkArgIndex(args, "-L" + mingwLib)
            let hostIdx = FindLinkArgIndex(args, "-L" + hostLib)
            let hostTargetIdx = FindLinkArgIndex(args, "-L" + hostTargetLib)
            @Assert(userIdx >= 0, true)
            @Assert(mingwIdx > userIdx, true)
            @Assert(hostIdx > mingwIdx, true)
            @Assert(hostTargetIdx > mingwIdx, true)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func GetDarwinSDKVersionParsesTopLevelJsonVersionAndIgnoresNestedKeys(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        try {
            let sdkA = FileUtil.JoinPath(root, "sdk_a")
            let sdkB = FileUtil.JoinPath(root, "sdk_b")
            FSDirectory.create(sdkA, recursive: true)
            FSDirectory.create(sdkB, recursive: true)
            let jsonA = "{\n\t\"DisplayName\": \"macOS 日本語\",\n\t\"Architectures\": [[\"arm64\", \"x86_64\"]],\n\t\"SupportedTargets\": {\n\t\t\"macosx\": { \"Version\": \"99.9\" }\n\t},\n\t\"Version\": \"15.2\",\n\t\"CanonicalName\": \"macosx15.2\"\n}\n"
            let jsonB = "{\n\t\"SupportedTargets\": {\n\t\t\"macosx\": { \"Version\": \"99.9\" }\n\t}\n}\n"
            @Assert(FileUtil.WriteToFile(FileUtil.JoinPath(sdkA, "SDKSettings.json"), jsonA), true)
            @Assert(FileUtil.WriteToFile(FileUtil.JoinPath(sdkB, "SDKSettings.json"), jsonB), true)
            @Expect(GetDarwinSDKVersion(sdkA), Some("15.2"))
            @Expect(GetDarwinSDKVersion(sdkB), None)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
