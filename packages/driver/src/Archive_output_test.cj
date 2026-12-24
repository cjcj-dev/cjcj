package cjcj::driver

import cjcj::frontend.DiagnosticEngine
import cjcj::utils.Semaphore
import cjcj::option.*
import cjcj::option.TempFileInfo as ArchiveTempFileInfo
import std.collection.ArrayList
import std.fs.{File, removeIfExists}
import std.fs.Directory as FSDirectory
@When[os == "Linux"]
import std.process.execute
import std.unittest.*
import std.unittest.testmacro.*

@When[os == "Linux"]
private func CreateArchiveFifo(path: String, kind: String): Unit {
    if (kind == "fifo") {
        @Assert(execute("mkfifo", [path]), 0)
    }
}

@When[os != "Linux"]
private func CreateArchiveFifo(path: String, kind: String): Unit {
    let _ = path
    let _ = kind
}

private func CheckArchiveOutput(platform: String, kind: String): Unit {
    let root = FSDirectory.createTemp(".").toString()
    let options = DriverOptions()
    options.output = root
    options.outputMode = OutputMode.STATIC_LIB
    options.moduleName = "archive_output"
    let manager = TempFileManager.Instance()
    try {
        @Assert(manager.Init(options, false), true)
        let output = manager.CreateNewFileInfo(ArchiveTempFileInfo(fileName: options.moduleName),
            TempFileKind.O_STATICLIB).filePath
        if (kind == "file") {
            File.writeTo(output, "old archive".toArray())
        } else if (kind == "empty" || kind == "populated") {
            FSDirectory.create(output)
            if (kind == "populated") {
                File.writeTo(FileUtil.JoinPath(output, "keep.txt"), "keep user data".toArray())
            }
        }
        CreateArchiveFifo(output, kind)
        let commands = ArrayList<ToolBatch>()
        try (diag = DiagnosticEngine()) {
            let driver = Driver(["cjc"], diag)
            let chain: ToolChain = match (platform) {
                case "gnu" => Gnu(driver, options, commands)
                case "mingw" => MinGW_CJNATIVE(driver, options, commands)
                case "darwin" => Darwin_CJNATIVE(driver, options, commands)
                case _ => MachO(driver, options, commands)
            }
            let result = chain.ProcessGeneration(ArrayList<ArchiveTempFileInfo>())
            let accepted = kind == "absent" || kind == "file"
            @Expect(result, accepted)
            if (accepted) {
                @Expect(commands.size, 1)
                @Expect(FileUtil.FileExist(output), false)
            } else {
                @Expect(commands.isEmpty(), true)
                @Expect(FileUtil.FileExist(output), true)
                if (kind == "empty" || kind == "populated") {
                    @Expect(FileUtil.IsDir(output), true)
                }
                if (kind == "populated") {
                    @Expect(String.fromUtf8(File.readFrom(FileUtil.JoinPath(output, "keep.txt"))), "keep user data")
                }
            }
        }
    } finally {
        manager.DeleteTempFiles()
        let _ = removeIfExists(root, recursive: true)
    }
}

// Returns the arguments of the archive command for `withSource` compiled objects plus the user inputs.
private func ArchiveCommandArgs(platform: String, withSource: Bool, check: (Array<String>) -> Unit): Unit {
    let root = FSDirectory.createTemp(".").toString()
    let options = DriverOptions()
    options.output = root
    options.outputMode = OutputMode.STATIC_LIB
    options.moduleName = "archive_inputs"
    options.inputObjs.add("/user/extra.o")
    options.inputObjs.add("/user/libdep.a")
    let manager = TempFileManager.Instance()
    try {
        @Assert(manager.Init(options, false), true)
        let objects = ArrayList<ArchiveTempFileInfo>()
        if (withSource) {
            let path = FileUtil.JoinPath(manager.GetTempFolder(), "pkg.o")
            objects.add(ArchiveTempFileInfo(fileName: "pkg", filePath: path, rawPath: path, isFrontendOutput: true))
        }
        let commands = ArrayList<ToolBatch>()
        try (diag = DiagnosticEngine()) {
            let driver = Driver(["cjc"], diag)
            let chain: ToolChain = match (platform) {
                case "gnu" => Gnu(driver, options, commands)
                case "mingw" => MinGW_CJNATIVE(driver, options, commands)
                case "darwin" => Darwin_CJNATIVE(driver, options, commands)
                case _ => MachO(driver, options, commands)
            }
            @Assert(chain.ProcessGeneration(objects), true)
            @Assert(commands.isEmpty(), false)
            check(commands[commands.size - 1][0].GetArgs())
        }
    } finally {
        manager.DeleteTempFiles()
        let _ = removeIfExists(root, recursive: true)
    }
}

@Test
class ArchiveOutputTest {
    @TestCase
    func UserObjectsAreArchivedWithAndWithoutSources(): Unit {
        for (platform in ["gnu", "mingw", "darwin", "macho"]) {
            for (withSource in [true, false]) {
                ArchiveCommandArgs(platform, withSource) { args =>
                    @Assert(args.size, if (withSource) { 5 } else { 4 })
                    if (withSource) {
                        @Expect(args[2].endsWith("pkg.o"), true)
                    }
                    @Expect(args[args.size - 2], "/user/extra.o")
                    @Expect(args[args.size - 1], "/user/libdep.a")
                }
            }
        }
    }

    @TestCase
    func DarwinLtoKeepsDeferredFileRemoval(): Unit {
        let root = FSDirectory.createTemp(".").toString()
        let options = DriverOptions()
        options.output = root
        options.outputMode = OutputMode.STATIC_LIB
        options.moduleName = "archive_lto"
        options.ltoMod = LTOMode.FULL_LTO
        options.emitStaticLibInLTO = Some(true)
        let manager = TempFileManager.Instance()
        try {
            @Assert(manager.Init(options, false), true)
            let output = manager.CreateNewFileInfo(ArchiveTempFileInfo(fileName: options.moduleName),
                TempFileKind.O_STATICLIB).filePath
            File.writeTo(output, "old LTO archive".toArray())
            let commands = ArrayList<ToolBatch>()
            try (diag = DiagnosticEngine()) {
                let driver = Driver(["cjc"], diag)
                let chain = Darwin_CJNATIVE(driver, options, commands)
                @Assert(chain.ProcessGeneration(ArrayList<ArchiveTempFileInfo>()), true)
                @Assert(commands.size, 3)
                @Expect(String.fromUtf8(File.readFrom(output)), "old LTO archive")
                @Expect(commands[1][0].GetName(), "RemoveFile")
                let slots = Semaphore.Get().GetCount()
                let removal = commands[1][0].Execute(false)
                try {
                    @Expect(removal.GetState(), ToolFutureState.SUCCESS)
                    @Expect(removal.exitCode, 0)
                    @Expect(FileUtil.FileExist(output), false)
                } finally {
                    Semaphore.Get().Release()
                }
                @Expect(Semaphore.Get().GetCount(), slots)
            }
        } finally {
            manager.DeleteTempFiles()
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func PreserveDirectoriesAndReplaceFiles(): Unit {
        for (platform in ["gnu", "mingw", "macho", "darwin"]) {
            for (kind in ["absent", "file", "empty", "populated"]) {
                CheckArchiveOutput(platform, kind)
            }
        }
    }

}

@When[os == "Linux"]
@Test
class ArchiveOutputTestLinux {
    @TestCase
    func RejectUnsupportedFileType(): Unit {
        for (platform in ["gnu", "mingw", "macho", "darwin"]) {
            CheckArchiveOutput(platform, "fifo")
        }
    }
}
