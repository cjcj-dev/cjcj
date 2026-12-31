package cjcj::driver

import cjcj::frontend.DiagnosticEngine
import cjcj::option.*
import cjcj::option.TempFileInfo as OptTestTempFileInfo
import std.collection.ArrayList
import std.env.getVariable
import std.fs.{Directory as FSDirectory, File, removeIfExists}
@When[os == "Linux"]
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

private func hasExactFlag(args: Array<String>, flag: String): Bool {
    for (arg in args) {
        if (arg == flag) { return true }
    }
    return false
}

private func buildLinuxLinkArgsForOptTest(
    arch: ArchType,
    mode: OutputMode,
    optLevel: OptimizationLevel,
    ldPath: String,
    freestanding!: Bool = false
): Array<String> {
    let root = FSDirectory.createTemp(".").toString()
    let options = DriverOptions()
    options.output = root
    options.outputMode = mode
    options.moduleName = "icf_opt"
    options.target.arch = arch
    options.target.os = OSType.LINUX
    options.target.env = EnvironmentType.GNU
    options.optimizationLevel = optLevel
    options.freestanding = freestanding
    let manager = TempFileManager.Instance()
    try {
        @Assert(manager.Init(options, false), true)
        let commands = ArrayList<ToolBatch>()
        let input = FileUtil.JoinPath(manager.GetTempFolder(), "icf_opt.o")
        let modules = ArrayList<OptTestTempFileInfo>([
            OptTestTempFileInfo(fileName: "icf_opt", filePath: input, rawPath: input, isFrontendOutput: true)
        ])
        try (diag = DiagnosticEngine()) {
            let driver = Driver(["cjc"], diag)
            driver.cangjieHome = "/sdk-home"
            let chain = Linux_CJNATIVE(driver, options, commands)
            chain.ldPath = ldPath
            chain.arPath = "llvm-ar"
            @Assert(chain.ProcessGeneration(modules), true)
            @Assert(commands.size, 1)
        }
        return commands[0][0].GetArgs()
    } finally {
        manager.DeleteTempFiles()
        let _ = removeIfExists(root, recursive: true)
    }
}

private func buildWasmJsLinkArgsForOptTest(
    mode: OutputMode,
    freestanding!: Bool = false,
    manifest!: ?String = None,
    debug!: Bool = false
): Array<String> {
    let root = FSDirectory.createTemp(".").toString()
    let options = DriverOptions()
    options.output = root
    options.outputMode = mode
    options.moduleName = "wasm_prune"
    options.target.arch = ArchType.WASM32
    options.target.os = OSType.JS
    options.freestanding = freestanding
    options.enableCompileDebug = debug
    if (let Some(m) <- manifest) {
        options.wasmJsInterop = Some(WasmJsInterop(m, ["wasm_prune"], []))
    }
    let manager = TempFileManager.Instance()
    try {
        @Assert(manager.Init(options, false), true)
        let commands = ArrayList<ToolBatch>()
        try (diag = DiagnosticEngine()) {
            let driver = Driver(["cjc"], diag)
            driver.cangjieHome = root
            let chain = Wasm_CJNATIVE(driver, options, commands)
            chain.ldPath = "wasm-ld"
            @Assert(chain.ProcessGeneration(ArrayList<OptTestTempFileInfo>()), true)
            @Assert(commands.size, 1)
        }
        return commands[0][0].GetArgs()
    } finally {
        manager.DeleteTempFiles()
        let _ = removeIfExists(root, recursive: true)
    }
}

@Test
class WasmAndIcfOptTest {
    @TestCase
    func wasmJsPrunesAllocatorExportsForPureExeAndRetainsForDylibAndInterop(): Unit {
        // Pure wasm32-js executable with no JS interop omits --export=malloc/--export=free
        // and passes --gc-sections so wasm-ld strips unused dlmalloc sections.
        let pureExe = buildWasmJsLinkArgsForOptTest(OutputMode.EXECUTABLE)
        @Expect(hasExactFlag(pureExe, "--gc-sections"), true)
        @Expect(hasExactFlag(pureExe, "--export=malloc"), false)
        @Expect(hasExactFlag(pureExe, "--export=free"), false)

        // wasm32-js executable with @JSExport interop retains --export=malloc/--export=free.
        let interopManifest = wasmJsHeader + "\nexport-func\tdemo\tgreet\tgreet\tcjw_greet\tString\t1\tname\tString"
        let interopExe = buildWasmJsLinkArgsForOptTest(OutputMode.EXECUTABLE, manifest: Some(interopManifest))
        @Expect(hasExactFlag(interopExe, "--gc-sections"), true)
        @Expect(hasExactFlag(interopExe, "--export=malloc"), true)
        @Expect(hasExactFlag(interopExe, "--export=free"), true)

        // wasm32-js shared library exposes allocateByteView() and retains --export=malloc/--export=free.
        let dylib = buildWasmJsLinkArgsForOptTest(OutputMode.SHARED_LIB)
        @Expect(hasExactFlag(dylib, "--gc-sections"), true)
        @Expect(hasExactFlag(dylib, "--export=malloc"), true)
        @Expect(hasExactFlag(dylib, "--export=free"), true)

        // Freestanding wasm32-js dylib never exports libc malloc/free.
        let fsDylib = buildWasmJsLinkArgsForOptTest(OutputMode.SHARED_LIB, freestanding: true)
        @Expect(hasExactFlag(fsDylib, "--gc-sections"), true)
        @Expect(hasExactFlag(fsDylib, "--export=malloc"), false)
        @Expect(hasExactFlag(fsDylib, "--export=free"), false)

        // Debug wasm32-js omits default --gc-sections.
        let dbgExe = buildWasmJsLinkArgsForOptTest(OutputMode.EXECUTABLE, debug: true)
        @Expect(hasExactFlag(dbgExe, "--gc-sections"), false)
    }

    @TestCase
    func lldEnablesSafeIcfAcrossOptimizedLevelsAndNonLldLinkersNeverDo(): Unit {
        // Every lld spelling at -O2/-O3/-Os/-Oz on x86_64 and aarch64 gets --icf=safe (never --icf=all).
        for (arch in [ArchType.X86_64, ArchType.AARCH64]) {
            for (level in [OptimizationLevel.O2, OptimizationLevel.O3, OptimizationLevel.Os, OptimizationLevel.Oz]) {
                for (mode in [OutputMode.EXECUTABLE, OutputMode.SHARED_LIB]) {
                    for (linker in ["/sdk/third_party/llvm/bin/ld.lld", "/usr/bin/lld", "/usr/bin/ld.lld-23",
                        "C:/llvm/bin/ld.lld.exe"]) {
                        let args = buildLinuxLinkArgsForOptTest(arch, mode, level, linker)
                        @Expect(hasExactFlag(args, "--icf=safe"), true)
                        @Expect(hasExactFlag(args, "--icf=all"), false)
                    }
                }
            }
        }

        // Non-lld linkers (GNU ld, ld.bfd, ld.gold, cross GNU ld, Apple ld64) NEVER get --icf=safe or --icf=all.
        for (linker in ["/usr/bin/ld", "/usr/bin/ld.bfd", "/usr/bin/ld.gold",
            "/usr/bin/x86_64-linux-gnu-ld", "/usr/bin/aarch64-linux-gnu-ld", "/usr/bin/ld64"]) {
            let args = buildLinuxLinkArgsForOptTest(ArchType.X86_64, OutputMode.EXECUTABLE,
                OptimizationLevel.O2, linker)
            @Expect(hasExactFlag(args, "--icf=safe"), false)
            @Expect(hasExactFlag(args, "--icf=all"), false)
        }

        // Unoptimized builds (-O0, -O1) do not enable ICF.
        for (level in [OptimizationLevel.O0, OptimizationLevel.O1]) {
            let args = buildLinuxLinkArgsForOptTest(ArchType.X86_64, OutputMode.EXECUTABLE,
                level, "/sdk/third_party/llvm/bin/ld.lld")
            @Expect(hasExactFlag(args, "--icf=safe"), false)
            @Expect(hasExactFlag(args, "--icf=all"), false)
        }
    }

    @TestCase
    func llcEmitsAddrsigOnlyForOptimizedHostedElfTargets(): Unit {
        let collect = { os: OSType, level: OptimizationLevel, freestanding: Bool =>
            let opts = DriverOptions()
            opts.target.os = os
            opts.target.arch = if (os == OSType.WASI) { ArchType.WASM32 } else { ArchType.X86_64 }
            opts.optimizationLevel = level
            opts.freestanding = freestanding
            let args = ArrayList<String>()
            LLCSetOptions({ a => args.add(a) }, opts)
            args.toArray()
        }

        for (level in [OptimizationLevel.O2, OptimizationLevel.O3, OptimizationLevel.Os, OptimizationLevel.Oz]) {
            @Expect(hasExactFlag(collect(OSType.LINUX, level, false), "--addrsig"), true)
            @Expect(hasExactFlag(collect(OSType.LINUX, level, true), "--addrsig"), false)
            @Expect(hasExactFlag(collect(OSType.DARWIN, level, false), "--addrsig"), false)
            @Expect(hasExactFlag(collect(OSType.WINDOWS, level, false), "--addrsig"), false)
            @Expect(hasExactFlag(collect(OSType.WASI, level, false), "--addrsig"), false)
        }
        for (level in [OptimizationLevel.O0, OptimizationLevel.O1]) {
            @Expect(hasExactFlag(collect(OSType.LINUX, level, false), "--addrsig"), false)
        }
    }
}

@When[os == "Linux"]
@Test
class WasmAndIcfOptLinuxExecTest {
    @TestCase
    func safeIcfWithAddrsigFoldsIdenticalNonAddressTakenFunctionsAndPreservesDistinctPointers(): Unit {
        let cangjieHome = getVariable("CANGJIE_HOME") ?? return
        let bin = FileUtil.JoinPath(cangjieHome, "third_party/llvm/bin")
        let llc = FileUtil.JoinPath(bin, "llc")
        let lld = FileUtil.JoinPath(bin, "ld.lld")
        let objdump = FileUtil.JoinPath(bin, "llvm-objdump")
        let nm = FileUtil.JoinPath(bin, "llvm-nm")
        if (!FileUtil.FileExist(llc) || !FileUtil.FileExist(lld) ||
            !FileUtil.FileExist(objdump) || !FileUtil.FileExist(nm)) {
            return
        }

        let ir = """
            target triple = "x86_64-unknown-linux-gnu"
            define dso_local i64 @fold_a(i64 %x) unnamed_addr {
              %y = add i64 %x, 123456789
              %z = mul i64 %y, 31
              %w = xor i64 %z, 987654321
              ret i64 %w
            }
            define dso_local i64 @fold_b(i64 %x) unnamed_addr {
              %y = add i64 %x, 123456789
              %z = mul i64 %y, 31
              %w = xor i64 %z, 987654321
              ret i64 %w
            }
            define dso_local i64 @addr_a(i64 %x) {
              %y = add i64 %x, 123456789
              %z = mul i64 %y, 31
              %w = xor i64 %z, 987654321
              ret i64 %w
            }
            define dso_local i64 @addr_b(i64 %x) {
              %y = add i64 %x, 123456789
              %z = mul i64 %y, 31
              %w = xor i64 %z, 987654321
              ret i64 %w
            }
            define i32 @entry_check(i32 %argc) {
              %x = sext i32 %argc to i64
              %r1 = call i64 @fold_a(i64 %x)
              %r2 = call i64 @fold_b(i64 %x)
              %pa = ptrtoint ptr @addr_a to i64
              %pb = ptrtoint ptr @addr_b to i64
              %eq = icmp eq i64 %pa, %pb
              %same = zext i1 %eq to i32
              %sum = add i64 %r1, %r2
              %low = trunc i64 %sum to i32
              %res = add i32 %same, %low
              ret i32 %res
            }
            """

        let root = FSDirectory.createTemp(".").toString()
        try {
            let llPath = FileUtil.JoinPath(root, "icf_probe.ll")
            let objPath = FileUtil.JoinPath(root, "icf_probe.o")
            let outSafe = FileUtil.JoinPath(root, "icf_safe.out")
            let outNone = FileUtil.JoinPath(root, "icf_none.out")
            File.writeTo(llPath, ir.toArray())

            let opts = DriverOptions()
            opts.target.os = OSType.LINUX
            opts.target.arch = ArchType.X86_64
            opts.target.env = EnvironmentType.GNU
            opts.optimizationLevel = OptimizationLevel.O2
            opts.enableFuncSections = true
            let llcArgs = ArrayList<String>()
            LLCSetOptions({ a => llcArgs.add(a) }, opts)
            @Assert(hasExactFlag(llcArgs.toArray(), "--addrsig"), true)
            llcArgs.add(all: ["-O2", "-filetype=obj", llPath, "-o", objPath])
            let (rcLlc, _, errLlc) = executeWithOutput(llc, llcArgs.toArray())
            if (rcLlc != 0) { println(String.fromUtf8(errLlc)) }
            @Assert(rcLlc, 0)

            // Confirm .llvm_addrsig section is present in the emitted ELF object.
            let (rcDump, outDump, _) = executeWithOutput(objdump, ["-h", objPath])
            @Assert(rcDump, 0)
            @Expect(String.fromUtf8(outDump).contains(".llvm_addrsig"), true)

            // Link with --icf=safe vs --icf=none and inspect symbol addresses.
            let (rcSafe, _, errSafe) = executeWithOutput(lld,
                ["-pie", "--gc-sections", "--icf=safe", "-e", "entry_check", objPath, "-o", outSafe])
            if (rcSafe != 0) { println(String.fromUtf8(errSafe)) }
            @Assert(rcSafe, 0)
            let (rcNone, _, errNone) = executeWithOutput(lld,
                ["-pie", "--gc-sections", "--icf=none", "-e", "entry_check", objPath, "-o", outNone])
            if (rcNone != 0) { println(String.fromUtf8(errNone)) }
            @Assert(rcNone, 0)

            let lookupSymAddr = { exePath: String, sym: String =>
                let (rc, out, _) = executeWithOutput(nm, ["-n", exePath])
                @Assert(rc, 0)
                for (line in String.fromUtf8(out).split("\n")) {
                    let parts = line.trimAscii().split(" ")
                    if (parts.size >= 3 && parts[parts.size - 1] == sym) {
                        return parts[0]
                    }
                }
                return ""
            }

            // Positive control: identical unnamed_addr functions MUST fold under --icf=safe.
            let foldASafe = lookupSymAddr(outSafe, "fold_a")
            let foldBSafe = lookupSymAddr(outSafe, "fold_b")
            @Assert(!foldASafe.isEmpty(), true)
            @Expect(foldASafe, foldBSafe)

            // Safety invariant: identical address-taken functions MUST stay distinct under --icf=safe!
            let addrASafe = lookupSymAddr(outSafe, "addr_a")
            let addrBSafe = lookupSymAddr(outSafe, "addr_b")
            @Assert(!addrASafe.isEmpty(), true)
            @Assert(!addrBSafe.isEmpty(), true)
            @Expect(addrASafe != addrBSafe, true)

            // Baseline control: without ICF, fold_a and fold_b remain separate.
            let foldANone = lookupSymAddr(outNone, "fold_a")
            let foldBNone = lookupSymAddr(outNone, "fold_b")
            @Expect(foldANone != foldBNone, true)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }

    @TestCase
    func wasmLdGcSectionsStripsDeadAllocatorWhenNotExported(): Unit {
        let cangjieHome = getVariable("CANGJIE_HOME") ?? return
        let bin = FileUtil.JoinPath(cangjieHome, "third_party/llvm/bin")
        let llc = FileUtil.JoinPath(bin, "llc")
        let wasmLd = FileUtil.JoinPath(bin, "wasm-ld")
        let sysrootLib = FileUtil.JoinPath(cangjieHome, "third_party/wasi-sysroot/lib")
        let libcP1 = FileUtil.JoinPath(sysrootLib, "wasm32-wasip1/libc.a")
        let libcLegacy = FileUtil.JoinPath(sysrootLib, "wasm32-wasi/libc.a")
        let libc = if (FileUtil.FileExist(libcP1)) { libcP1 } else { libcLegacy }
        if (!FileUtil.FileExist(llc) || !FileUtil.FileExist(wasmLd) || !FileUtil.FileExist(libc)) {
            return
        }

        let pureIr = """
            target triple = "wasm32-unknown-unknown"
            define i32 @add(i32 %a, i32 %b) {
              %c = add i32 %a, %b
              ret i32 %c
            }
            define i32 @_start() {
              %r = call i32 @add(i32 20, i32 22)
              ret i32 %r
            }
            """

        let root = FSDirectory.createTemp(".").toString()
        try {
            let llPath = FileUtil.JoinPath(root, "pure.ll")
            let objPath = FileUtil.JoinPath(root, "pure.o")
            let prunedWasm = FileUtil.JoinPath(root, "pruned.wasm")
            let forcedWasm = FileUtil.JoinPath(root, "forced.wasm")
            File.writeTo(llPath, pureIr.toArray())

            let (rcLlc, _, errLlc) = executeWithOutput(llc,
                ["-mtriple=wasm32-unknown-unknown", "-filetype=obj", llPath, "-o", objPath])
            if (rcLlc != 0) { println(String.fromUtf8(errLlc)) }
            @Assert(rcLlc, 0)

            let (rcPruned, _, errPruned) = executeWithOutput(wasmLd, [
                "--no-entry", "--gc-sections", "--strip-all",
                "--export=__wasm_call_ctors", "--export=_start",
                objPath, libc, "-o", prunedWasm
            ])
            if (rcPruned != 0) { println(String.fromUtf8(errPruned)) }
            @Assert(rcPruned, 0)

            let (rcForced, _, errForced) = executeWithOutput(wasmLd, [
                "--no-entry", "--gc-sections", "--strip-all",
                "--export=__wasm_call_ctors", "--export=_start",
                "--export=malloc", "--export=free",
                objPath, libc, "-o", forcedWasm
            ])
            if (rcForced != 0) { println(String.fromUtf8(errForced)) }
            @Assert(rcForced, 0)

            let prunedBytes = File.readFrom(prunedWasm)
            let forcedBytes = File.readFrom(forcedWasm)
            let prunedExports = ParseWasmFunctionExports(prunedBytes)
            let forcedExports = ParseWasmFunctionExports(forcedBytes)
            @Expect(prunedExports.contains("malloc"), false)
            @Expect(prunedExports.contains("free"), false)
            @Expect(forcedExports.contains("malloc"), true)
            @Expect(forcedExports.contains("free"), true)
            // Stripping dead allocator saves several kilobytes on an allocation-free Wasm binary.
            @Expect(prunedBytes.size * 4 < forcedBytes.size, true)
        } finally {
            let _ = removeIfExists(root, recursive: true)
        }
    }
}
