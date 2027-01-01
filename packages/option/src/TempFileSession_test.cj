package cjcj::option

import std.collection.ArrayList
import std.fs.{Directory, File, exists, removeIfExists}
import std.sync.SyncCounter
import std.unittest.*
import std.unittest.testmacro.*

private func OpenSession(options: GlobalOptions): TempFileManager {
    return TempFileManager.Open(options, false) ?? throw Exception("Cannot open temporary file session")
}

private func WriteTemp(session: TempFileManager, name: String): String {
    let path = session.CreateNewFileInfo(TempFileInfo(fileName: name, filePath: name + ".cj"), TempFileKind.T_BC).filePath
    File.writeTo(path, name.toArray())
    return path
}

@Test
class TempFileSessionTest {
    private var root: String = ""

    @BeforeEach
    func setUp(): Unit {
        root = Directory.createTemp(".").toString()
    }

    @AfterEach
    func tearDown(): Unit {
        let _ = removeIfExists(root, recursive: true)
    }

    private func Options(name: String, saveTemps!: Bool = false): GlobalOptions {
        let directory = root + "/" + name
        if (!exists(directory)) { Directory.create(directory) }
        let options = GlobalOptions()
        options.output = directory + "/result"
        options.saveTemps = saveTemps
        options.tempFolderPath = directory
        options.environment.allVariables.add("TMPDIR", directory)
        options.environment.allVariables.add("TMP", directory)
        return options
    }

    @TestCase
    func interleavedSessionsKeepTheirOwnFilesAndOptions(): Unit {
        let a = OpenSession(Options("a"))
        let directory = a.GetTempFolder()
        let first = WriteTemp(a, "unit")
        let b = OpenSession(Options("b", saveTemps: true))
        let kept = WriteTemp(b, "unit")
        @Expect(a.GetTempFolder(), directory)
        @Expect(first != kept)

        // A still deletes its temporaries although B saves them, and keeps its directory.
        let second = WriteTemp(a, "late")
        @Expect(second.startsWith(directory))
        b.DeleteTempFiles()
        @Expect(!a.IsDeleted())
        @Expect(exists(first) && exists(second) && exists(kept))

        a.DeleteTempFiles()
        @Expect(!exists(directory))
        @Expect(exists(kept))
    }

    @TestCase
    func concurrentSessionsDoNotSeeEachOther(): Unit {
        let count = 4
        let created = SyncCounter(count)
        let futures = ArrayList<Future<Bool>>()
        let options = Array<GlobalOptions>(count, {i => Options("worker${i}")})
        for (i in 0..count) {
            futures.add(spawn {
                let session = OpenSession(options[i])
                let path = try { WriteTemp(session, "unit") } finally { created.dec() }
                created.waitUntilZero()
                // Half the sessions finish while the others still need their files.
                if (i % 2 == 0) {
                    session.DeleteTempFiles()
                    !exists(path)
                } else {
                    sleep(50 * Duration.millisecond)
                    let own = exists(path) && !TempFileManager.Instance().IsDeleted() &&
                        TempFileManager.Instance().GetTempFolder() == session.GetTempFolder()
                    session.DeleteTempFiles()
                    own && !exists(path)
                }
            })
        }
        for (future in futures) { @Expect(future.get()) }
    }

    @TestCase
    func scopeRestoresTheOuterSession(): Unit {
        let before = TempFileManager.Instance()
        var innerFolder = ""
        try (outer = OpenSession(Options("outer"))) {
            @Expect(refEq(TempFileManager.Instance(), outer))
            try (inner = OpenSession(Options("inner"))) {
                @Expect(refEq(TempFileManager.Instance(), inner))
                innerFolder = inner.GetTempFolder()
                @Expect(spawn { outer.Bind<String>({ => TempFileManager.Instance().GetTempFolder() }) }.get(),
                    outer.GetTempFolder())
            }
            @Expect(!exists(innerFolder))
            @Expect(refEq(TempFileManager.Instance(), outer))
            @Expect(exists(outer.GetTempFolder()))
        }
        @Expect(refEq(TempFileManager.Instance(), before))

        // Closing out of order never makes a closed session current.
        let a = OpenSession(Options("a"))
        let b = OpenSession(Options("b"))
        a.close()
        @Expect(refEq(TempFileManager.Instance(), b))
        b.close()
        @Expect(refEq(TempFileManager.Instance(), before))
    }

    @TestCase
    func failedOpenLeavesNoSession(): Unit {
        let before = TempFileManager.Instance()
        let options = Options("bad")
        File.writeTo(root + "/file", "x".toArray())
        options.environment.allVariables["TMPDIR"] = root + "/file"
        options.environment.allVariables["TMP"] = root + "/file"
        @Expect(TempFileManager.Open(options, false).isNone())
        @Expect(refEq(TempFileManager.Instance(), before))
    }

    @TestCase
    func signalCleanupReachesEveryLiveSession(): Unit {
        let a = OpenSession(Options("a"))
        let b = OpenSession(Options("b"))
        let saved = OpenSession(Options("saved", saveTemps: true))
        try {
            WriteTemp(a, "unit")
            WriteTemp(b, "unit")
            let kept = WriteTemp(saved, "unit")
            // The handler runs on a thread that never opened a session.
            spawn { TempFileManager.RemoveTempFilesSignalSafe() }.get()
            @Expect(!exists(a.GetTempFolder()))
            @Expect(!exists(b.GetTempFolder()))
            @Expect(exists(kept))
            @Expect(a.IsDeleted() && b.IsDeleted() && saved.IsDeleted())
        } finally {
            saved.close()
            b.close()
            a.close()
        }
    }
}
