package cjcj::driver

import cjcj::frontend.DiagnosticEngine
import cjcj::option.*
import cjcj::option.TempFileInfo as PartialLinkTempFileInfo
import cjcj::utils.Semaphore
import std.collection.{ArrayList, HashMap}
import std.fs.{File, removeIfExists}
import std.fs.Directory as FSDirectory
@When[os == "Linux"]
import std.process.execute
import std.unittest.*
import std.unittest.testmacro.*

private func PartialLinkModule(dir: String, name: String, isPartition!: Bool = false): PartialLinkTempFileInfo {
    let path = FileUtil.JoinPath(dir, name + ".o")
    return PartialLinkTempFileInfo(fileName: name, filePath: path, rawPath: path, isFrontendOutput: true,
        isPartitionOutput: isPartition)
}

private func PartialLinkArgs(tool: Tool): Array<String> {
    return tool.GetArgs()
}

private func PartialLinkHasArg(args: Array<String>, value: String): Bool {
    for (arg in args) {
        if (arg == value) {
            return true
        }
    }
    return false
}

// Builds the Linux OutputMode.OBJ task graph for the given codegen objects (which still uses
// `ld -r` + `llvm-objcopy`) and returns (package roots, final output batch, temporary folder).
private func BuildPartialLinkGraph(symbols: Array<String>, moduleNames: Array<String>,
    check: (ToolBatch, ToolBatch, String) -> Unit, incremental!: Bool = false): Unit {
    BuildPartialLinkGraph(symbols, moduleNames, [], check, incremental: incremental)
}

private func BuildPartialLinkGraph(symbols: Array<String>, moduleNames: Array<String>, toolDirs: Array<String>,
    check: (ToolBatch, ToolBatch, String) -> Unit, incremental!: Bool = false,
    mode!: OutputMode = OutputMode.OBJ, partitionMode!: Int64 = -1, wasmTarget!: Bool = false): Unit {
    let root = FSDirectory.createTemp(".").toString()
    let options = DriverOptions()
    options.output = root
    options.outputMode = mode
    options.moduleName = "partial_link"
    if (wasmTarget) { options.target.arch = ArchType.WASM32 }
    options.enIncrementalCompilation = incremental
    options.aggressiveParallelCompile = MaybeUInt64(4u64)
    for (symbol in symbols) {
        options.symbolsNeedLocalized.add(symbol)
    }
    for (dir in toolDirs) {
        options.toolChainPaths.add(dir)
    }
    let manager = TempFileManager.Instance()
    try {
        @Assert(manager.Init(options, false), true)
        let tempDir = manager.GetTempFolder()
        let modules = ArrayList<PartialLinkTempFileInfo>()
        for (name in moduleNames) {
            let isPartition = if (partitionMode < 0) {
                name != StripPartitionPrefix(name)
            } else {
                partitionMode != 0
            }
            modules.add(PartialLinkModule(tempDir, name, isPartition: isPartition))
        }
        let commands = ArrayList<ToolBatch>()
        try (diag = DiagnosticEngine()) {
            let driver = Driver(["cjc"], diag)
            let chain = Gnu(driver, options, commands)
            chain.ldPath = "/usr/bin/ld"
            chain.objcopyPath = "llvm-objcopy"
            chain.arPath = "/usr/bin/ar"
            chain.llvmArPath = "llvm-ar"
            @Assert(chain.ProcessGeneration(modules), true)
            if (mode == OutputMode.OBJ && modules.size > 1) {
                @Assert(commands.size, 2)
                check(commands[0], commands[1], tempDir)
            } else {
                @Assert(commands.size, 1)
                check(ToolBatch(), commands[0], tempDir)
            }
        }
    } finally {
        manager.DeleteTempFiles()
        let _ = removeIfExists(root, recursive: true)
    }
}

@When[os == "Linux"]
@Test
class PartitionCommandTest {
    @TestCase
    func FailedPartitionDoesNotStartItsSuccessor(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let output = FileUtil.JoinPath(root, "successor")
        let options = DriverOptions()
        options.tempFolderPath = root
        let manager = TempFileManager.Instance()
        try {
            @Assert(manager.Init(options, false), true)
            let env = HashMap<String, String>()
            let opt = Tool("/bin/false", ToolType.BACKEND, env)
            let next = Tool("/usr/bin/touch", ToolType.BACKEND, env)
            next.AppendArg(output)
            opt.successors.add(next)
            let batch = ToolBatch()
            batch.add(opt)
            @Expect(Job().ExecuteBatch(batch, false), false)
            @Expect(FileUtil.FileExist(output), false)
            let succeeding = Tool("/bin/true", ToolType.BACKEND, env)
            succeeding.successors.add(next)
            batch[0] = succeeding
            @Expect(Job().ExecuteBatch(batch, false), true)
            @Expect(FileUtil.FileExist(output), true)
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }
}

@Test
class PartialLinkOutputTest {
    @TestCase
    func WasmPartialLinkSkipsObjcopyLocalization(): Unit {
        // llvm-objcopy rejects --localize-symbols for Wasm, so ld writes the package object directly.
        BuildPartialLinkGraph(["_CN3pkg5localE"], ["0-pkg", "1-pkg"], [], { roots, _, tempDir =>
            @Assert(roots.size, 1)
            @Expect(roots[0].name, "/usr/bin/ld")
            @Expect(PartialLinkArgs(roots[0])[1], FileUtil.JoinPath(tempDir, "pkg.o"))
            @Expect(roots[0].successors.isEmpty(), true)
        }, wasmTarget: true)
    }

    @TestCase
    func LocalizationCreatesThePackageObjectFromATemporary(): Unit {
        BuildPartialLinkGraph(["_CN3pkg5localE"], ["0-pkg", "1-pkg"], { roots, archive, tempDir =>
            @Assert(roots.size, 1)
            let ld = roots[0]
            let partial = PartialLinkArgs(ld)[1]
            @Expect(FileUtil.GetDirPath(partial) != tempDir, true)
            @Expect(FileUtil.IsDir(FileUtil.GetDirPath(partial)), true)
            let packageObject = FileUtil.JoinPath(tempDir, "pkg.o")
            @Expect(PartialLinkArgs(ld), ["-o", partial, "-r", FileUtil.JoinPath(tempDir, "0-pkg.o"),
                FileUtil.JoinPath(tempDir, "1-pkg.o")])
            @Assert(ld.successors.size, 1)
            let objcopy = ld.successors[0]
            @Expect(objcopy.name, "llvm-objcopy")
            let objcopyArgs = PartialLinkArgs(objcopy)
            @Assert(objcopyArgs.size, 3)
            @Expect(objcopyArgs[0], partial)
            @Expect(objcopyArgs[1], packageObject)
            @Expect(objcopyArgs[2].startsWith("--localize-symbols="), true)
            @Expect(objcopyArgs[2].endsWith("pkg.__symbols"), true)
            // The partial link is dropped right after objcopy; CacheCopy and OBJ copy consume the package object.
            @Assert(objcopy.successors.size, 1)
            let drop = objcopy.successors[0]
            @Expect(drop.name, "RemoveTemporary")
            @Expect(PartialLinkArgs(drop), [partial])
            @Assert(drop.successors.size, 1)
            @Expect(drop.successors[0].name, "CacheCopy")
            @Expect(PartialLinkArgs(drop.successors[0])[0], packageObject)
            @Assert(archive.size, 1)
            @Expect(archive[0].name, "CacheCopy")
            let objArgs = PartialLinkArgs(archive[0])
            @Expect(objArgs[0], packageObject)
            @Expect(PartialLinkHasArg(objArgs, partial), false)
        }, incremental: true)
    }

    @TestCase
    func StaticLibSkipsPartialLinkAndArchivesPartitionsDirectlyWithStrippedName(): Unit {
        BuildPartialLinkGraph(["_CN3pkg5localE"], ["0-pkg", "1-pkg"], [], { roots, archive, tempDir =>
            @Expect(roots.isEmpty(), true)
            @Assert(archive.size, 1)
            @Expect(archive[0].name, "llvm-ar")
            let arArgs = PartialLinkArgs(archive[0])
            @Expect(arArgs[0], "crD")
            @Expect(arArgs[1].endsWith("/libpkg.a"), true)
            @Expect(PartialLinkHasArg(arArgs, FileUtil.JoinPath(tempDir, "0-pkg.o")), true)
            @Expect(PartialLinkHasArg(arArgs, FileUtil.JoinPath(tempDir, "1-pkg.o")), true)
        }, mode: OutputMode.STATIC_LIB)
    }

    @TestCase
    func DigitPrefixedSourceNameIsPreservedForSingleModuleAndStrippedOnceForMultiPartitionObj(): Unit {
        // Single-module `0-app.cj` (isPartitionOutput=false) must NOT have `0-` stripped.
        BuildPartialLinkGraph([], ["0-app"], [], { roots, archive, tempDir =>
            @Expect(roots.isEmpty(), true)
            @Assert(archive.size, 1)
            let arArgs = PartialLinkArgs(archive[0])
            @Expect(arArgs[1].endsWith("/lib0-app.a"), true)
            @Expect(PartialLinkHasArg(arArgs, FileUtil.JoinPath(tempDir, "0-app.o")), true)
        }, mode: OutputMode.STATIC_LIB, partitionMode: 0)
        BuildPartialLinkGraph([], ["0-app"], [], { roots, objCopy, tempDir =>
            @Expect(roots.isEmpty(), true)
            @Assert(objCopy.size, 1)
            @Expect(objCopy[0].name, "CacheCopy")
            let copyArgs = PartialLinkArgs(objCopy[0])
            @Expect(copyArgs[0], FileUtil.JoinPath(tempDir, "0-app.o"))
            @Expect(copyArgs[1].endsWith("/0-app.o"), true)
        }, mode: OutputMode.OBJ, partitionMode: 0)
        // Multi-partition OutputMode.OBJ for `0-app.cj` (`0-0-app`, `1-0-app` with isPartitionOutput=true)
        // must strip ONLY the partition prefix -> `0-app.o` (NOT `app.o`).
        BuildPartialLinkGraph([], ["0-0-app", "1-0-app"], [], { roots, objCopy, tempDir =>
            @Assert(roots.size, 1)
            let merged = FileUtil.JoinPath(tempDir, "0-app.o")
            @Expect(PartialLinkArgs(roots[0]), ["-o", merged, "-r",
                FileUtil.JoinPath(tempDir, "0-0-app.o"), FileUtil.JoinPath(tempDir, "1-0-app.o")])
            @Assert(objCopy.size, 1)
            @Expect(objCopy[0].name, "CacheCopy")
            let copyArgs = PartialLinkArgs(objCopy[0])
            @Expect(copyArgs[0], merged)
            @Expect(copyArgs[1].endsWith("/0-app.o"), true)
            @Expect(copyArgs[1].endsWith("/app.o"), false)
        }, mode: OutputMode.OBJ, partitionMode: 1)
    }

    @TestCase
    func MinGWSharedLibSkipsPartialLinkAndExcludesInternalSymbols(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let options = DriverOptions()
        options.output = root
        options.outputMode = OutputMode.SHARED_LIB
        options.moduleName = "mingw_apc"
        options.target.arch = ArchType.X86_64
        options.target.os = OSType.WINDOWS
        options.target.env = EnvironmentType.GNU
        options.aggressiveParallelCompile = MaybeUInt64(4u64)
        options.symbolsNeedLocalized.add("_CN3pkg5localE")
        options.symbolsNeedLocalized.add(".cj.part.ignored.0")
        let manager = TempFileManager.Instance()
        try {
            @Assert(manager.Init(options, false), true)
            let tempDir = manager.GetTempFolder()
            let modules = ArrayList<PartialLinkTempFileInfo>([
                PartialLinkModule(tempDir, "0-pkg", isPartition: true),
                PartialLinkModule(tempDir, "1-pkg", isPartition: true)
            ])
            let commands = ArrayList<ToolBatch>()
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = MinGW_CJNATIVE(driver, options, commands)
                chain.ldPath = "/sdk/third_party/llvm/bin/ld.lld"
                chain.arPath = "/sdk/third_party/llvm/bin/llvm-ar"
                @Assert(chain.ProcessGeneration(modules), true)
                @Assert(commands.size, 1)
                let linkArgs = PartialLinkArgs(commands[0][0])
                @Expect(PartialLinkHasArg(linkArgs, FileUtil.JoinPath(tempDir, "0-pkg.o")), true)
                @Expect(PartialLinkHasArg(linkArgs, FileUtil.JoinPath(tempDir, "1-pkg.o")), true)
                @Expect(PartialLinkHasArg(linkArgs, "--exclude-symbols=_CN3pkg5localE"), true)
                @Expect(linkArgs[1].endsWith("/libpkg.dll"), true)
            }
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func RelatedPackageNamesHaveDisjointIntermediates(): Unit {
        BuildPartialLinkGraph(["_CN1p5localE"], ["0-p", "1-p", "0-p.partial", "1-p.partial"],
            { roots, archive, tempDir =>
                @Assert(roots.size, 2)
                let first = PartialLinkArgs(roots[0])[1]
                let second = PartialLinkArgs(roots[1])[1]
                @Expect(FileUtil.GetDirPath(first) != tempDir, true)
                @Expect(FileUtil.GetDirPath(second) != tempDir, true)
                @Expect(first != second, true)
                for (i in 0..2) {
                    let output = FileUtil.JoinPath(tempDir, if (i == 0) { "p.o" } else { "p.partial.o" })
                    @Expect(PartialLinkArgs(roots[i].successors[0])[1], output)
                    @Expect(first != output && second != output, true)
                }
                @Expect(PartialLinkArgs(archive[0])[0], FileUtil.JoinPath(tempDir, "p.o"))
            })
    }

    @TestCase
    func WithoutLocalizationLdWritesThePackageObject(): Unit {
        BuildPartialLinkGraph([], ["0-pkg", "1-pkg"], { roots, archive, tempDir =>
            @Assert(roots.size, 1)
            let packageObject = FileUtil.JoinPath(tempDir, "pkg.o")
            @Expect(PartialLinkArgs(roots[0]), ["-o", packageObject, "-r", FileUtil.JoinPath(tempDir, "0-pkg.o"),
                FileUtil.JoinPath(tempDir, "1-pkg.o")])
            @Assert(roots[0].successors.size, 1)
            @Expect(roots[0].successors[0].name, "CacheCopy")
            let objArgs = PartialLinkArgs(archive[0])
            @Expect(objArgs[0], packageObject)
        }, incremental: true)
    }

    @TestCase
    func NonIncrementalPartialLinkSkipsCacheCopy(): Unit {
        BuildPartialLinkGraph([], ["0-pkg", "1-pkg"], { roots, archive, tempDir =>
            @Assert(roots.size, 1)
            @Expect(roots[0].name, "/usr/bin/ld")
            @Expect(roots[0].successors.isEmpty())
            @Assert(archive.size, 1)
            @Expect(archive[0].successors.isEmpty())
            @Expect(PartialLinkArgs(archive[0])[0], FileUtil.JoinPath(tempDir, "pkg.o"))
        })
    }

    @TestCase
    func AnExistingPackageObjectIsStillLocalizedInPlace(): Unit {
        // `pkg` has no partitions: its only module already is the package object, so no ld runs and
        // objcopy keeps rewriting that file. `other` is split and goes through the temporary.
        BuildPartialLinkGraph(["_CN3pkg5localE"], ["pkg", "0-other", "1-other"], { roots, archive, tempDir =>
            @Assert(roots.size, 2)
            let packageObject = FileUtil.JoinPath(tempDir, "pkg.o")
            let inPlace = roots[0]
            @Expect(inPlace.name, "llvm-objcopy")
            let args = PartialLinkArgs(inPlace)
            @Assert(args.size, 2)
            @Expect(args[0], packageObject)
            @Expect(args[1].startsWith("--localize-symbols="), true)
            let ld = roots[1]
            @Expect(FileUtil.GetDirPath(PartialLinkArgs(ld)[1]) != tempDir, true)
            @Expect(PartialLinkArgs(ld.successors[0])[1], FileUtil.JoinPath(tempDir, "other.o"))
            @Expect(ld.successors[0].successors[0].name, "RemoveTemporary")
            @Expect(PartialLinkArgs(archive[0])[0], packageObject)
        })
    }

    @TestCase
    func RemoveTemporaryDeletesWithoutFailingTheJob(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let options = DriverOptions()
        options.output = root
        options.outputMode = OutputMode.STATIC_LIB
        options.moduleName = "partial_link_drop"
        // Tools refuse to run once temporaries were deleted; start from a fresh manager state.
        let manager = TempFileManager.Instance()
        try {
            @Assert(manager.Init(options, false), true)
            let present = FileUtil.JoinPath(root, "pkg.partial.o")
            File.writeTo(present, "partial".toArray())
            for (path in [present, FileUtil.JoinPath(root, "missing.partial.o")]) {
                let tool = Tool("RemoveTemporary", ToolType.INTERNAL_IMPLEMENTED, HashMap<String, String>())
                tool.AppendArg(path)
                let slots = Semaphore.Get().GetCount()
                let future = tool.Execute(false)
                try {
                    @Expect(future.GetState(), ToolFutureState.SUCCESS)
                    @Expect(future.exitCode, 0)
                } finally {
                    Semaphore.Get().Release()
                }
                @Expect(Semaphore.Get().GetCount(), slots)
                @Expect(FileUtil.FileExist(path), false)
            }
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func BundledArchiverEligibility(): Unit {
        let options = DriverOptions()
        let objects = ArrayList<PartialLinkTempFileInfo>()
        objects.add(PartialLinkModule(".", "pkg"))
        let commands = ArrayList<ToolBatch>()
        try (diag = DiagnosticEngine()) {
            let driver = Driver(["cjc"], diag)
            let chain = Gnu(driver, options, commands)
            chain.llvmArPath = "llvm-ar"
            @Expect(chain.UsesBundledArchiver(objects), true)
            chain.llvmArPath = ""
            @Expect(chain.UsesBundledArchiver(objects), false)
            chain.llvmArPath = "llvm-ar"
            options.inputObjs.add("user.o")
            @Expect(chain.UsesBundledArchiver(objects), false)
            options.inputObjs.clear()
            @Expect(chain.UsesBundledArchiver(objects), true)
            options.target.arch = ArchType.UNKNOWN
            @Expect(chain.UsesBundledArchiver(objects), false)
            options.target.arch = options.host.arch
            options.ltoMod = LTOMode.FULL_LTO
            @Expect(chain.UsesBundledArchiver(objects), false)
            options.ltoMod = LTOMode.NO_LTO
            var foreignObject = objects[0]
            foreignObject.isForeignInput = true
            objects[0] = foreignObject
            @Expect(chain.UsesBundledArchiver(objects), false)
            @Expect(chain.UsesBundledArchiver(ArrayList<PartialLinkTempFileInfo>()), false)
        }
    }

    @TestCase
    func UniqueTemporariesRespectCleanupAndSaveTemps(): Unit {
        for (save in [false, true]) {
            let root = FSDirectory.createTemp(".").toString()
            let options = DriverOptions()
            options.output = root
            options.saveTemps = save
            options.tempFolderPath = root
            let manager = TempFileManager.Instance()
            try {
                @Assert(manager.Init(options, false), true)
                let first = manager.CreateUniqueTempFileInfo(TempFileKind.T_OBJ).filePath
                let second = manager.CreateUniqueTempFileInfo(TempFileKind.T_OBJ).filePath
                @Expect(first != second, true)
                File.writeTo(first, "first".toArray())
                File.writeTo(second, "second".toArray())
                manager.DeleteTempFiles()
                @Expect(FileUtil.FileExist(first), save)
                @Expect(FileUtil.IsDir(FileUtil.GetDirPath(first)), save)
                @Expect(FileUtil.FileExist(second), save)
                @Expect(FileUtil.IsDir(FileUtil.GetDirPath(second)), save)
            } finally {
                manager.DeleteTempFiles()
                let _ = removeIfExists(root, recursive: true)
            }
        }
    }

    @TestCase
    func AToolDirectoryKeepsTheSelectedAr(): Unit {
        BuildPartialLinkGraph(["_CN3pkg5localE"], ["0-pkg", "1-pkg"], ["/opt/user-tools"], { _, archive, _ =>
            @Assert(archive.size, 1)
            @Expect(archive[0].name, "/usr/bin/ar")
        }, mode: OutputMode.STATIC_LIB)
    }
}

@When[os == "Linux"]
@Test
class BundledArchiverDiscoveryTest {
    @TestCase
    func MissingBundledArchiverKeepsTheDiscoveredAr(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let options = DriverOptions()
        options.output = root
        options.outputMode = OutputMode.STATIC_LIB
        options.moduleName = "fallback"
        options.environment.paths.add("/usr/bin")
        let manager = TempFileManager.Instance()
        try {
            @Assert(manager.Init(options, false), true)
            let llvmBin = FileUtil.JoinPath(root, "third_party/llvm/bin")
            FSDirectory.create(llvmBin, recursive: true)
            // Only path discovery runs here; the copied executable stands in for the required objcopy.
            @Assert(execute("/bin/cp", ["/usr/bin/true", FileUtil.JoinPath(llvmBin, "llvm-objcopy")]), 0)
            let commands = ArrayList<ToolBatch>()
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                driver.cangjieHome = root
                let chain = Gnu(driver, options, commands)
                @Assert(chain.PrepareDependencyPath(), true)
                @Expect(chain.llvmArPath.isEmpty(), true)
                let objects = ArrayList<PartialLinkTempFileInfo>()
                objects.add(PartialLinkModule(manager.GetTempFolder(), "pkg"))
                @Assert(chain.ProcessGeneration(objects), true)
                @Expect(commands[0][0].name, "/usr/bin/ar")
            }
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }

}
