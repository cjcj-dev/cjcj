package cjc

import std.collection.*
import std.fs.Directory as FSDirectory
import std.fs.{File, removeIfExists}
import cjcj::utils.{FileUtil, TaskQueue, TaskResult}
import cjcj::frontend.{CompilerInstance, CompilerInvocation, DiagnosticEngine}
import cjcj::option.{OutputMode, TempFileInfo}
import std.unittest.*
import std.unittest.testmacro.*
import cjcj::codegen.{ClearPackageModules, LLVMContextHandle, LLVMModuleHandle, LLVMParseBitcodeFile, SavePackageModule}

// Every normal CJPM/registered invocation prepares and owns its own fixture.
// No runner-only environment variable or pre-existing directory is required.
private class BitcodeWriteTestDirectory <: Resource {
    let root: String
    private var closed = false

    init() {
        root = FSDirectory.createTemp(".").toString()
        try {
            FSDirectory.create(root + "/blocked")
        } catch (e: Exception) {
            let _ = removeIfExists(root, recursive: true)
            throw e
        }
    }

    public func isClosed(): Bool { return closed }

    public func close(): Unit {
        if (!closed) {
            let _ = removeIfExists(root, recursive: true)
            closed = true
        }
    }
}

@Test
public class BitcodeWriteFailureTest {
    @TestCase
    public func TransferredModulesReleaseTheirContexts(): Unit {
        try (leftContext = LLVMContextHandle.Create(), rightContext = LLVMContextHandle.Create(),
            left = LLVMModuleHandle.Create("owned-left", leftContext),
            right = LLVMModuleHandle.Create("owned-right", rightContext)) {
            left.EnableContextDisposalOnClose()
            right.EnableContextDisposalOnClose()
            let modules = ArrayList<LLVMModuleHandle>([left, right])
            ClearPackageModules(modules)
            @Expect(modules.isEmpty(), true)
            @Expect(left.isClosed(), true)
            @Expect(right.isClosed(), true)
            @Expect(leftContext.isClosed(), true)
            @Expect(rightContext.isClosed(), true)
        }
    }

    @TestCase
    public func SingleNativeFailureIsReturned(): Unit {
        try (directory = BitcodeWriteTestDirectory(), context = LLVMContextHandle.Create(),
            module = LLVMModuleHandle.Create("single-write-failure", context)) {
            let modules = ArrayList<LLVMModuleHandle>([module])
            let paths = ArrayList<String>([directory.root + "/blocked"])
            @Expect(SaveGeneratedBitcode(modules, paths), false)
            @Expect(module.isClosed(), false)
        }
    }

    @TestCase
    public func ParallelFailureIsReturnedAfterSuccessfulSibling(): Unit {
        try (directory = BitcodeWriteTestDirectory(), leftContext = LLVMContextHandle.Create(), rightContext = LLVMContextHandle.Create(),
            left = LLVMModuleHandle.Create("successful-sibling", leftContext),
            right = LLVMModuleHandle.Create("failed-sibling", rightContext)) {
            let path = directory.root + "/successful-sibling.bc"
            let modules = ArrayList<LLVMModuleHandle>([left, right])
            let paths = ArrayList<String>([path, directory.root + "/blocked"])
            @Expect(SaveGeneratedBitcode(modules, paths), false)
            let parsed = LLVMParseBitcodeFile(leftContext, path)
            @Assert(parsed.ok)
            parsed.module.close()
        }
    }

    @TestCase
    public func CorruptBitcodeOpensButFailsToParse(): Unit {
        try (directory = BitcodeWriteTestDirectory()) {
            let path = directory.root + "/corrupt.bc"
            File.writeTo(path, "This is not LLVM bitcode.".toArray())
            let (opened, message, source) = LLVMCodeGenBackend().ReadBitcodeModuleInfo(path)
            @Expect(opened)
            @Expect(message, "")
            @Expect(source.isNone())
        }
    }

    @TestCase
    public func SuccessfulNativeWritesRemainReadable(): Unit {
        try (directory = BitcodeWriteTestDirectory(), leftContext = LLVMContextHandle.Create(), rightContext = LLVMContextHandle.Create(),
            left = LLVMModuleHandle.Create("control-left", leftContext),
            right = LLVMModuleHandle.Create("control-right", rightContext)) {
            let leftPath = directory.root + "/control-left.bc"
            let rightPath = directory.root + "/control-right.bc"
            let modules = ArrayList<LLVMModuleHandle>([left, right])
            let paths = ArrayList<String>([leftPath, rightPath])
            @Expect(SaveGeneratedBitcode(modules, paths), true)
            let backend = LLVMCodeGenBackend()
            let (opened, _, source) = backend.ReadBitcodeModuleInfo(leftPath)
            @Assert(opened)
            @Expect(source.getOrThrow(), "control-left")
            let (missing, message, _) = backend.ReadBitcodeModuleInfo(directory.root + "/missing.bc")
            @Expect(!missing)
            @Expect(!message.isEmpty())
            let parsedLeft = LLVMParseBitcodeFile(leftContext, leftPath)
            let parsedRight = LLVMParseBitcodeFile(rightContext, rightPath)
            @Assert(parsedLeft.ok)
            @Assert(parsedRight.ok)
            parsedLeft.module.close()
            parsedRight.module.close()
        }
    }

    @TestCase
    public func ExceptionDoesNotSkipSuccessfulNativeSibling(): Unit {
        try (directory = BitcodeWriteTestDirectory(),
            context = LLVMContextHandle.Create(), module = LLVMModuleHandle.Create("exception-sibling", context)) {
            let queue = TaskQueue(2)
            let failed = queue.AddTask<Bool>({ =>
                throw IllegalArgumentException("injected writer exception")
            })
            let successful = queue.AddTask<Bool>({ => SavePackageModule(module, directory.root + "/sibling.bc") })
            queue.RunAndWaitForAllTasksCompleted()
            @Expect(failed.isCompleted(), true)
            @Expect(successful.isCompleted(), true)
            var caught = false
            try {
                let _ = CollectBitcodeWriteResults(ArrayList<TaskResult<Bool>>([failed, successful]))
            } catch (e: IllegalArgumentException) {
                caught = e.message == "injected writer exception"
            }
            @Expect(caught, true)
            // get consumes a successful TaskResult exactly once. If the first
            // exception skipped this result, this second get would succeed.
            var consumed = false
            try {
                let _ = successful.get()
            } catch (_: Exception) {
                consumed = true
            }
            @Expect(consumed, true)
            let parsed = LLVMParseBitcodeFile(context, directory.root + "/sibling.bc")
            @Assert(parsed.ok)
            parsed.module.close()
        }
    }

    @TestCase
    public func NativeFalseDoesNotMaskWorkerException(): Unit {
        try (directory = BitcodeWriteTestDirectory(),
            context = LLVMContextHandle.Create(), module = LLVMModuleHandle.Create("false-and-exception", context)) {
            let queue = TaskQueue(2)
            let rejected = queue.AddTask<Bool>({ => SavePackageModule(module, directory.root + "/blocked") })
            let failed = queue.AddTask<Bool>({ => throw IllegalStateException("later writer exception") })
            queue.RunAndWaitForAllTasksCompleted()
            var caught = false
            try {
                let _ = CollectBitcodeWriteResults(ArrayList<TaskResult<Bool>>([rejected, failed]))
            } catch (e: IllegalStateException) {
                caught = e.message == "later writer exception"
            }
            @Expect(caught, true)
            @Expect(rejected.isCompleted(), true)
            @Expect(failed.isCompleted(), true)
        }
    }

    @TestCase
    public func StreamGeneratedBitcodeWritesDisposesBeforeCallbackOnCallerThread(): Unit {
        try (directory = BitcodeWriteTestDirectory(), verifyCtx = LLVMContextHandle.Create()) {
            let count = 4
            let contexts = ArrayList<LLVMContextHandle>(count)
            let modules = ArrayList<LLVMModuleHandle>(count)
            let paths = ArrayList<String>(count)
            let fileInfos = ArrayList<TempFileInfo>(count)
            let pathToIndex = HashMap<String, Int64>(count)
            for (i in 0..count) {
                let ctx = LLVMContextHandle.Create()
                let mod = LLVMModuleHandle.Create("stream-${i}", ctx)
                mod.EnableContextDisposalOnClose()
                let path = directory.root + "/stream-${i}.bc"
                contexts.add(ctx)
                modules.add(mod)
                paths.add(path)
                fileInfos.add(TempFileInfo(fileName: "stream-${i}", filePath: path, isFrontendOutput: true))
                pathToIndex[path] = i
            }
            let callerThreadId = Thread.currentThread.id
            let notified = HashSet<String>()
            // [0]=allOnCallerThread, [1]=allFilesExist, [2]=allClosedBeforeReady
            let checks = [true, true, true]
            try {
                let ok = StreamGeneratedBitcode(modules, paths, fileInfos, { info =>
                    if (Thread.currentThread.id != callerThreadId) { checks[0] = false }
                    if (!FileUtil.FileExist(info.filePath)) { checks[1] = false }
                    let idx = pathToIndex[info.filePath]
                    if (!modules[idx].isClosed() || !contexts[idx].isClosed()) {
                        checks[2] = false
                    }
                    notified.add(info.filePath)
                    true
                }, maxWorkers: 4, disposeAfterWrite: true)
                @Expect(ok, true)
                @Expect(notified.size, count)
                @Expect(checks[0], true)
                @Expect(checks[1], true)
                @Expect(checks[2], true)
                for (i in 0..count) {
                    @Expect(notified.contains(paths[i]), true)
                    @Expect(modules[i].isClosed(), true)
                    @Expect(contexts[i].isClosed(), true)
                    let parsed = LLVMParseBitcodeFile(verifyCtx, paths[i])
                    @Assert(parsed.ok)
                    parsed.module.close()
                }
            } finally {
                // Idempotent on already-closed modules; closes any stragglers on failure.
                ClearPackageModules(modules)
            }
            @Expect(modules.isEmpty(), true)
        }
    }

    @TestCase
    public func StreamGeneratedBitcodeFailureStillDisposesAllModules(): Unit {
        try (directory = BitcodeWriteTestDirectory()) {
            let contexts = ArrayList<LLVMContextHandle>(3)
            let modules = ArrayList<LLVMModuleHandle>(3)
            let paths = ArrayList<String>([
                directory.root + "/ok-0.bc",
                directory.root + "/blocked",
                directory.root + "/ok-2.bc"
            ])
            let fileInfos = ArrayList<TempFileInfo>(3)
            for (i in 0..3) {
                let ctx = LLVMContextHandle.Create()
                let mod = LLVMModuleHandle.Create("stream-fail-${i}", ctx)
                mod.EnableContextDisposalOnClose()
                contexts.add(ctx)
                modules.add(mod)
                fileInfos.add(TempFileInfo(fileName: "stream-fail-${i}", filePath: paths[i], isFrontendOutput: true))
            }
            let notified = ArrayList<String>()
            try {
                let ok = StreamGeneratedBitcode(modules, paths, fileInfos, { info =>
                    notified.add(info.filePath)
                    true
                }, maxWorkers: 3, disposeAfterWrite: true)
                @Expect(ok, false)
                for (p in notified) {
                    @Expect(p != directory.root + "/blocked", true)
                }
                for (i in 0..3) {
                    @Expect(modules[i].isClosed(), true)
                    @Expect(contexts[i].isClosed(), true)
                }
            } finally {
                ClearPackageModules(modules)
            }
        }
    }

    @TestCase
    public func IncrementalInProcessStreamedPartitionsRecordAllPartitionNames(): Unit {
        try (diag = DiagnosticEngine()) {
            let invocation = CompilerInvocation()
            let opts = invocation.globalOptions
            opts.enIncrementalCompilation = true
            opts.outputMode = OutputMode.STATIC_LIB
            let instance = CompilerInstance(invocation, diag)
            // In-process incremental streaming emits N partitions directly into
            // options.frontendOutputFiles and returns an empty llvmModules list.
            let preCount = opts.frontendOutputFiles.size
            opts.frontendOutputFiles.add(TempFileInfo(fileName: "0-pkg", filePath: "/tmp/0-pkg.o",
                isFrontendOutput: true, isPartitionOutput: true))
            opts.frontendOutputFiles.add(TempFileInfo(fileName: "1-pkg", filePath: "/tmp/1-pkg.o",
                isFrontendOutput: true, isPartitionOutput: true))
            let streamedCount = ResolveEmittedModuleCount(0, preCount, opts.frontendOutputFiles.size)
            @Expect(streamedCount, 2)
            RecordIncrementalBitcodeFiles(instance, opts, "pkg", false, streamedCount)
            @Expect(instance.cachedInfo.bitcodeFilesName.toArray(), ["0-pkg", "1-pkg"])

            // Multi-package build: second package streams 1 partition; delta must be 1, not 3.
            let preSecond = opts.frontendOutputFiles.size
            opts.frontendOutputFiles.add(TempFileInfo(fileName: "pkg2", filePath: "/tmp/pkg2.o",
                isFrontendOutput: true, isPartitionOutput: false))
            let secondCount = ResolveEmittedModuleCount(0, preSecond, opts.frontendOutputFiles.size)
            @Expect(secondCount, 1)
            RecordIncrementalBitcodeFiles(instance, opts, "pkg2", true, secondCount)
            @Expect(instance.cachedInfo.bitcodeFilesName.toArray(), ["0-pkg", "1-pkg", "pkg2"])

            // OutputMode.OBJ merges partitions into one cached object even when 2 partitions streamed.
            opts.outputMode = OutputMode.OBJ
            RecordIncrementalBitcodeFiles(instance, opts, "pkg", false, streamedCount)
            @Expect(instance.cachedInfo.bitcodeFilesName.toArray(), ["pkg"])

            // Non-streamed path (out-of-process): llvmModules.size takes precedence.
            opts.outputMode = OutputMode.EXECUTABLE
            let nonStreamedCount = ResolveEmittedModuleCount(3, preSecond, opts.frontendOutputFiles.size)
            @Expect(nonStreamedCount, 3)
            RecordIncrementalBitcodeFiles(instance, opts, "app", false, nonStreamedCount)
            @Expect(instance.cachedInfo.bitcodeFilesName.toArray(), ["0-app", "1-app", "2-app"])
        }
    }

}
