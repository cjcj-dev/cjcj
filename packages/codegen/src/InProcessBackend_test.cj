package cjcj::codegen

import cjcj::option.{ArchType, CGUOptTier, GlobalOptions, OptimizationLevel, OSType, ResolveTieredBackendConfig}
import std.env.getVariable
import std.fs.{Directory, File, removeIfExists}
import std.process.executeWithOutput
import std.unittest.*
import std.unittest.testmacro.*

// The managed pointer stays live across a collecting call. opt must generate
// a CJ statepoint/relocate pair before llc can emit the Cangjie stack map.
private let BACKEND_GC_IR = """
    source_filename = "gc_probe.cj"
    target triple = "x86_64-unknown-linux-gnu"
    declare void @gc_call() gc "cangjie"
    define ptr addrspace(1) @gc_probe(ptr addrspace(1) %live) gc "cangjie" {
      call void @gc_call()
      ret ptr addrspace(1) %live
    }
    """

private let BACKEND_GC_INVOKE_IR = """
    source_filename = "gc_invoke_probe.cj"
    target triple = "x86_64-unknown-linux-gnu"
    declare i32 @__cj_personality_v0$(...)
    declare void @gc_call() gc "cangjie"
    define ptr addrspace(1) @gc_invoke_probe(ptr addrspace(1) %live) gc "cangjie" personality ptr @__cj_personality_v0$ {
    entry:
      invoke void @gc_call() to label %normal unwind label %exception
    normal:
      ret ptr addrspace(1) %live
    exception:
      %pad = landingpad token cleanup
      ret ptr addrspace(1) %live
    }
    """

private let BACKEND_OBJECT_IR = "define i32 @object_probe() { ret i32 42 }"

private let BACKEND_LLVM23_FEATURE_IR = """
    source_filename = "llvm23_features.cj"
    target triple = "x86_64-unknown-linux-gnu"
    define hidden void @hidden_probe() { ret void }
    define internal void @internal_probe() { ret void }
    define void @feature_probe() {
      call void @hidden_probe()
      call void @internal_probe()
      ret void
    }
    """

private let BACKEND_ADDRSIG_IR = """
    source_filename = "addrsig.cj"
    target triple = "x86_64-unknown-linux-gnu"
    define hidden void @address_taken() { ret void }
    @address_table = hidden global ptr @address_taken
    """

// Reduced from propertyaccess's GetterSetterTest. Request one full period
// explicitly so the remainder check is independent of LLVM's unroll budget.
private let BACKEND_REMAINDER_IR = """
    source_filename = "getter-setter.cj"
    target datalayout = "e-m:e-i64:64-f80:128-n8:16:32:64-S128"
    target triple = "x86_64-unknown-linux-gnu"
    define void @GetterSetterTest(ptr %data, ptr %values) {
    entry:
      br label %loop
    loop:
      %i = phi i64 [ 0, %entry ], [ %next, %latch ]
      %index = urem i64 %i, 10
      %p = getelementptr inbounds i64, ptr %data, i64 %index
      %q = getelementptr inbounds i64, ptr %values, i64 %index
      %x = load i64, ptr %p
      %y = load i64, ptr %q
      %equal = icmp eq i64 %x, %y
      br i1 %equal, label %update, label %latch
    update:
      store i64 %index, ptr %p
      br label %latch
    latch:
      %next = add nuw nsw i64 %i, 1
      %end = icmp eq i64 %next, 10000000
      br i1 %end, label %done, label %loop, !llvm.loop !0
    done:
      ret void
    }
    !0 = distinct !{!0, !1}
    !1 = !{!"llvm.loop.unroll.count", i32 10}
    """

private let BACKEND_VECTOR_IR = """
    source_filename = "vector.cj"
    target triple = "x86_64-unknown-linux-gnu"
    define void @vector_add(ptr %out, ptr %left, ptr %right) "target-features"="+avx" {
      %x = load <4 x float>, ptr %left, align 16
      %y = load <4 x float>, ptr %right, align 16
      %sum = fadd <4 x float> %x, %y
      store <4 x float> %sum, ptr %out, align 16
      ret void
    }
    """

private func CheckSuccess(result: (Bool, String)): Unit {
    let (ok, message) = result
    @Assert(message, "")
    @Assert(ok)
}

private func WithBackend(test: (String) -> Unit): Unit {
    let root = Directory.createTemp(".").toString()
    try {
        CheckSuccess(InitInProcessLLVMBackend(["backend"]))
        test(root)
    } finally {
        let _ = removeIfExists(root, recursive: true)
    }
}

private func Config(level: Int32): InProcessBackendConfig {
    let cfg = InProcessBackendConfig()
    cfg.passes = if (level == 0) { "cangjie-o0" } else { "cangjie-o2" }
    cfg.cgOptLevel = level
    cfg.relocMode = 2
    cfg.functionSections = true
    cfg.framePointer = "non-leaf"
    return cfg
}

private func Compile(cfg: InProcessBackendConfig, path: String, ir!: String = BACKEND_GC_IR): (Bool, String) {
    var result = (false, "could not compile the GC test module")
    try (ctx = LLVMContextHandle.Create(),
        buffer = LLVMMemoryBufferHandle.CreateFromStringCopy(ir).getOrThrow()) {
        let parsed = LLVMParseIRModule(ctx, buffer)
        if (!parsed.ok) { throw Exception(parsed.message) }
        try (mod = parsed.module) {
            result = CompileModuleToObjectInProcess(mod, cfg, path)
        }
    }
    return result
}

@When[os == "Linux"]
@Test
class InProcessBackendTest {
    private func Tool(tool: String, args: Array<String>): String {
        let bin = getVariable("CANGJIE_HOME").getOrThrow() + "/third_party/llvm/bin/"
        // Mirror the external driver and the hosted ELF options in cjc_llvm_backend.cpp.
        let options = if (tool == "opt") {
            [CJPassPluginArg()].concat(args)
        } else if (tool == "llc" && args.contains("-O2")) {
            ["--addrsig", "--enable-ext-tsp-block-placement"].concat(args)
        } else { args }
        let (rc, output, error) = executeWithOutput(bin + tool, options)
        if (rc != 0) { throw Exception(tool + ": " + String.fromUtf8(error)) }
        return String.fromUtf8(output)
    }

    @TestCase
    func typedOptionsProducePortableVectorObject(): Unit {
        WithBackend({ root =>
            let opts = GlobalOptions()
            opts.host = opts.target
            opts.target.arch = ArchType.X86_64
            opts.host.arch = ArchType.X86_64
            opts.optimizationLevel = OptimizationLevel.Oz
            opts.enableFuncSections = true
            let input = root + "/vector.ll"
            let bc = root + "/vector.bc"
            let expected = root + "/reference.o"
            let actual = root + "/typed.o"
            File.writeTo(input, BACKEND_VECTOR_IR.toArray())
            Tool("opt", ["-passes=cangjie-oz", "-enable-merge-functions", "-mcpu=x86-64",
                "-function-sections", input, "-o", bc])
            Tool("llc", ["-O2", "-function-sections", "--frame-pointer=non-leaf",
                "--relocation-model=pic", "-mcpu=x86-64", "-filetype=obj", bc, "-o", expected])
            CheckSuccess(Compile(InProcessBackendConfig(opts, "x86-64"), actual, ir: BACKEND_VECTOR_IR))
            @Expect(File.readFrom(actual) == File.readFrom(expected))
        })
    }

    @TestCase
    func getterSetterUnrollMatchesOptBeforeLlcTargetOptions(): Unit {
        WithBackend({ root =>
            let cfg = Config(2)
            cfg.cpu = "generic"
            cfg.features = "-avx"
            let input = root + "/getter-setter.ll"
            let bc = root + "/reference.bc"
            let expected = root + "/reference.o"
            let actual = root + "/in-process.o"
            File.writeTo(input, BACKEND_REMAINDER_IR.toArray())
            Tool("opt", ["-passes=" + cfg.passes, "-mattr=" + cfg.features, "--only-verify-out", input, "-o", bc])
            @Assert(!Tool("llvm-dis", [bc, "-o", "-"]).contains("urem i64"))
            Tool("llc", ["-O2", "-function-sections", "--frame-pointer=non-leaf",
                "--relocation-model=pic", "-mcpu=generic", "-mattr=-avx", "-filetype=obj", bc, "-o", expected])
            try (ctx = LLVMContextHandle.Create(),
                buffer = LLVMMemoryBufferHandle.CreateFromStringCopy(BACKEND_REMAINDER_IR).getOrThrow()) {
                let parsed = LLVMParseIRModule(ctx, buffer)
                @Assert(parsed.ok)
                try (mod = parsed.module) {
                    CheckSuccess(CompileModuleToObjectInProcess(mod, cfg, actual))
                    @Expect(!mod.PrintToString().contains("urem i64"))
                    @Expect(File.readFrom(actual) == File.readFrom(expected))
                }
            }
        })
    }

    @TestCase
    func llcFeaturesOverrideExistingFeaturesForDefaultAndExplicitCpus(): Unit {
        WithBackend({ root =>
            let cfg = Config(2)
            let input = root + "/vector.ll"
            let bc = root + "/reference.bc"
            let expected = root + "/reference.o"
            let actual = root + "/in-process.o"
            File.writeTo(input, BACKEND_VECTOR_IR.toArray())
            Tool("opt", ["-passes=" + cfg.passes, input, "-o", bc])
            let llc = ["-O2", "-function-sections", "--frame-pointer=non-leaf",
                "--relocation-model=pic", bc]
            let avx = Tool("llc", llc.concat(["-mcpu=x86-64", "-filetype=asm", "-o", "-"]))
            @Assert(avx.contains("vaddps"))
            cfg.features = "-avx"
            for (cpu in ["generic", "skylake", "native", "x86-64"]) {
                cfg.cpu = cpu
                let args = llc.concat(["-mcpu=" + cpu, "-mattr=" + cfg.features])
                let assembly = Tool("llc", args.concat(["-filetype=asm", "-o", "-"]))
                @Expect(assembly.contains("\taddps"))
                @Expect(!assembly.contains("vaddps"))
                Tool("llc", args.concat(["-filetype=obj", "-o", expected]))
                CheckSuccess(Compile(cfg, actual, ir: BACKEND_VECTOR_IR))
                @Expect(File.readFrom(actual) == File.readFrom(expected))
            }
        })
    }

    @TestCase
    func gcObjectMatchesOptAndLlc(): Unit {
        WithBackend({ root =>
            let input = root + "/probe.ll"
            File.writeTo(input, BACKEND_GC_IR.toArray())
            for (level in [0i32, 2i32]) {
                let cfg = Config(level)
                let obj = root + "/in-process.o"
                CheckSuccess(Compile(cfg, obj))
                let data = File.readFrom(obj)
                @Assert(data[0..4] == [0x7fu8, 0x45u8, 0x4cu8, 0x46u8])
                let sections = Tool("llvm-objdump", ["-h", obj])
                @Expect(sections.contains(".text.gc_probe "))
                @Expect(sections.contains("cjmeta_stackmap "))
                @Expect(sections.contains("cjmeta_methodinfo "))
                let bc = root + "/reference.bc"
                let refObj = root + "/reference.o"
                Tool("opt", ["-passes=" + cfg.passes, "-function-sections", input, "-o", bc])
                @Expect(Tool("llvm-dis", [bc, "-o", "-"]).contains("call cangjiegccc token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint"))
                Tool("llc", ["-O${level}", "-function-sections", "--frame-pointer=non-leaf",
                    "--relocation-model=pic", "-filetype=obj", bc, "-o", refObj])
                let symbols = Tool("llvm-nm", ["-a", "-S", obj])
                @Expect(symbols.contains(" T gc_probe"))
                @Expect(symbols, Tool("llvm-nm", ["-a", "-S", refObj]))
                @Expect(data == File.readFrom(refObj))
            }
        })
    }

    @TestCase
    func invokeStatepointAtO0MatchesOptAndLlcAfterO2(): Unit {
        WithBackend({ root =>
            let input = root + "/invoke.ll"
            File.writeTo(input, BACKEND_GC_INVOKE_IR.toArray())
            CheckSuccess(Compile(Config(2), root + "/optimized.o", ir: BACKEND_GC_INVOKE_IR))
            let obj = root + "/in-process.o"
            CheckSuccess(Compile(Config(0), obj, ir: BACKEND_GC_INVOKE_IR))

            let bc = root + "/reference.bc"
            Tool("opt", ["-passes=cangjie-o0", "-function-sections", input, "-o", bc])
            let ir = Tool("llvm-dis", [bc, "-o", "-"])
            @Assert(ir.contains("invoke token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint"))
            @Assert(ir.contains("%pad = landingpad token"))
            @Assert(ir.contains("@llvm.cj.gc.relocate.p1(token %pad,"))
            let refObj = root + "/reference.o"
            Tool("llc", ["-O0", "-function-sections", "--frame-pointer=non-leaf",
                "--relocation-model=pic", "-filetype=obj", bc, "-o", refObj])
            @Expect(File.readFrom(obj) == File.readFrom(refObj))
        })
    }

    @TestCase
    func optimizerCreatedFunctionsReceiveTargetAttributes(): Unit {
        WithBackend({ root =>
            let cfg = Config(2)
            cfg.cpu = "x86-64"
            cfg.features = "+sse4.2"
            let ir = BACKEND_GC_IR.replace("%live) gc", "%live) \"frame-pointer\"=\"all\" gc")
            try (ctx = LLVMContextHandle.Create(),
                buffer = LLVMMemoryBufferHandle.CreateFromStringCopy(ir).getOrThrow()) {
                let parsed = LLVMParseIRModule(ctx, buffer)
                @Assert(parsed.ok)
                try (mod = parsed.module,
                    original = unsafe { LibC.mallocCString("gc_probe") }.asResource(),
                    generated = unsafe { LibC.mallocCString("CJ_MCC_StackCheck") }.asResource()) {
                    @Assert(unsafe { LLVMGetNamedFunction(mod.raw, generated.value) }.isNull())
                    CheckSuccess(CompileModuleToObjectInProcess(mod, cfg, root + "/attrs.o"))
                    @Expect(mod.PrintToString().contains("call cangjiegccc token (i64, i32, ptr, i32, i32, ...) @llvm.cj.gc.statepoint"))
                    let probe = unsafe { LLVMGetNamedFunction(mod.raw, original.value) }
                    let check = unsafe { LLVMGetNamedFunction(mod.raw, generated.value) }
                    let fnIndex = 0xffffffffu32
                    @Expect(GetStringAttributeValueAtIndex(probe, fnIndex, "frame-pointer"), Some("all"))
                    @Expect(GetStringAttributeValueAtIndex(check, fnIndex, "frame-pointer"), Some("non-leaf"))
                    @Expect(GetStringAttributeValueAtIndex(check, fnIndex, "target-cpu"), Some(cfg.cpu))
                    @Expect(GetStringAttributeValueAtIndex(check, fnIndex, "target-features"), Some(cfg.features))
                }
            }
        })
    }

    @TestCase
    func llvm23LocalityAndRtLibUseGOTAreGatedToOptimizedElf(): Unit {
        WithBackend({ root =>
            let optimized = Config(2)
            let optimizedObj = root + "/llvm23-o2.o"
            try (ctx = LLVMContextHandle.Create(),
                buffer = LLVMMemoryBufferHandle.CreateFromStringCopy(BACKEND_LLVM23_FEATURE_IR).getOrThrow()) {
                let parsed = LLVMParseIRModule(ctx, buffer)
                @Assert(parsed.ok)
                try (mod = parsed.module) {
                    CheckSuccess(CompileModuleToObjectInProcess(mod, optimized, optimizedObj))
                    let ir = mod.PrintToString()
                    // Hidden definitions are implicitly local and LLVM omits the redundant keyword.
                    @Expect(unsafe { LLVMSelfhostIsDSOLocal(RequireLLVMFunction(mod, "hidden_probe")) }, 1u8)
                    @Expect(unsafe { LLVMSelfhostIsDSOLocal(RequireLLVMFunction(mod, "feature_probe")) }, 0u8)
                    @Assert(ir.contains("RtLibUseGOT"))
                }
            }

            let unoptimized = Config(0)
            let unoptimizedObj = root + "/llvm23-o0.o"
            try (ctx = LLVMContextHandle.Create(),
                buffer = LLVMMemoryBufferHandle.CreateFromStringCopy(BACKEND_LLVM23_FEATURE_IR).getOrThrow()) {
                let parsed = LLVMParseIRModule(ctx, buffer)
                @Assert(parsed.ok)
                try (mod = parsed.module) {
                    CheckSuccess(CompileModuleToObjectInProcess(mod, unoptimized, unoptimizedObj))
                    @Assert(!mod.PrintToString().contains("RtLibUseGOT"))
                }
            }
        })
    }

    @TestCase
    func optimizedHostedElfObjectsEmitAddressSignificance(): Unit {
        WithBackend({ root =>
            let hosted = Config(2)
            let hostedObj = root + "/hosted-addrsig.o"
            CheckSuccess(Compile(hosted, hostedObj, ir: BACKEND_ADDRSIG_IR))
            @Expect(Tool("llvm-objdump", ["-h", hostedObj]).contains(".llvm_addrsig"), true)

            let freestanding = Config(2)
            freestanding.freestanding = true
            let freestandingObj = root + "/freestanding-addrsig.o"
            CheckSuccess(Compile(freestanding, freestandingObj, ir: BACKEND_ADDRSIG_IR))
            @Expect(Tool("llvm-objdump", ["-h", freestandingObj]).contains(".llvm_addrsig"), false)
        })
    }

    @TestCase
    func changingProcessOptionsCannotInvalidateStackMaps(): Unit {
        WithBackend({ root =>
            let obj = root + "/gc.o"
            let cfg = Config(0)
            CheckSuccess(Compile(cfg, obj))
            let gcSections = Tool("llvm-objdump", ["-h", obj])
            @Assert(gcSections.contains("cjmeta_stackmap "))
            let reference = File.readFrom(obj)
            let (ok, message) = InitInProcessLLVMBackend(["backend", "--cj-stack-grow=false"])
            @Expect(!ok)
            @Expect(message.contains("fixed at initialization"))
            CheckSuccess(InitInProcessLLVMBackend(["backend"]))
            CheckSuccess(Compile(cfg, obj))
            @Expect(File.readFrom(obj) == reference)
        })
    }

    @TestCase
    func invalidPipelineReportsError(): Unit {
        WithBackend({ root =>
            let cfg = Config(0)
            cfg.passes = "no-such-backend-pass"
            let (compiled, passError) = Compile(cfg, root + "/bad.o")
            @Expect(!compiled)
            @Expect(passError.contains(cfg.passes))
        })
    }

    @TestCase
    func assemblerDiagnosticPreservesPreviousObject(): Unit {
        WithBackend({ root =>
            let obj = root + "/retained.o"
            let cfg = Config(0)
            CheckSuccess(Compile(cfg, obj))
            let before = File.readFrom(obj)
            let invalid = """
                target triple = "x86_64-unknown-linux-gnu"
                define void @asm_probe() {
                  call void asm sideeffect "invalid_mnemonic", ""()
                  ret void
                }
                """
            let (ok, error) = Compile(cfg, obj, ir: invalid)
            @Expect(!ok)
            @Expect(error.contains("invalid_mnemonic"))
            @Expect(before == File.readFrom(obj))
        })
    }

    @TestCase
    func concurrentWorkersMatchSingleWorkerAtO0AndO1(): Unit {
        WithBackend({ root =>
            for (level in [0i32, 1i32]) {
                let cfg = Config(level)
                CheckSuccess(Compile(cfg, root + "/serial.o"))
                let worker = spawn { Compile(cfg, root + "/worker.o") }
                let mainResult = Compile(cfg, root + "/main.o")
                CheckSuccess(worker.get())
                CheckSuccess(mainResult)
                let serial = File.readFrom(root + "/serial.o")
                @Expect(serial == File.readFrom(root + "/worker.o"))
                @Expect(serial == File.readFrom(root + "/main.o"))
            }
        })
    }

    @TestCase
    func coveragePipelineEmitsGcnoAndMatchesOptAndLlc(): Unit {
        WithBackend({ root =>
            let gcno = root + "/cov_probe.gcno"
            let gcda = root + "/cov_probe.gcda"
            let ir = """
                source_filename = "cov_probe.cj"
                target triple = "x86_64-unknown-linux-gnu"
                define i32 @cov_probe(i32 %x) !dbg !4 {
                  %r = add i32 %x, 1, !dbg !7
                  ret i32 %r, !dbg !7
                }
                !llvm.dbg.cu = !{!0}
                !llvm.module.flags = !{!2, !3}
                !llvm.gcov = !{!8}
                !0 = distinct !DICompileUnit(language: DW_LANG_C_plus_plus_14, file: !1, producer: "Cangjie Compiler", isOptimized: false, runtimeVersion: 0, emissionKind: FullDebug)
                !1 = !DIFile(filename: "cov_probe.cj", directory: "${root}")
                !2 = !{i32 7, !"Dwarf Version", i32 4}
                !3 = !{i32 2, !"Debug Info Version", i32 3}
                !4 = distinct !DISubprogram(name: "cov_probe", scope: !1, file: !1, line: 1, type: !5, scopeLine: 1, spFlags: DISPFlagDefinition, unit: !0)
                !5 = !DISubroutineType(types: !6)
                !6 = !{null}
                !7 = !DILocation(line: 2, column: 3, scope: !4)
                !8 = !{!"${gcno}", !"${gcda}", !0}
                """
            let cfg = Config(0)
            cfg.passes = "cangjie-o0,insert-gcov-profiling"
            let actual = root + "/cov_inproc.o"
            CheckSuccess(Compile(cfg, actual, ir: ir))
            let gcnoBytes = File.readFrom(gcno)
            @Assert(gcnoBytes.size >= 12)
            // GCOV notes header magic "oncg" (little-endian 'gcno').
            @Expect(gcnoBytes[0..4] == [0x6fu8, 0x6eu8, 0x63u8, 0x67u8])

            let refGcno = root + "/cov_ref.gcno"
            let refIr = ir.replace(gcno, refGcno)
            let input = root + "/cov_ref.ll"
            let bc = root + "/cov_ref.bc"
            let expected = root + "/cov_ref.o"
            File.writeTo(input, refIr.toArray())
            Tool("opt", ["-passes=" + cfg.passes, "-function-sections", input, "-o", bc])
            Tool("llc", ["-O0", "-function-sections", "--frame-pointer=non-leaf",
                "--relocation-model=pic", "-filetype=obj", bc, "-o", expected])
            @Expect(gcnoBytes == File.readFrom(refGcno))
            @Expect(File.readFrom(actual) == File.readFrom(expected))
        })
    }

    @TestCase
    func tieredColdAndMetadataPipelinesEmitValidCangjieGCObjects(): Unit {
        WithBackend({ root =>
            let opts = GlobalOptions()
            opts.host = opts.target
            opts.target.arch = ArchType.X86_64
            opts.host.arch = ArchType.X86_64
            opts.optimizationLevel = OptimizationLevel.O2
            opts.enableFuncSections = true
            let base = InProcessBackendConfig(opts, "")
            for (tier in [CGUOptTier.MetadataOnly, CGUOptTier.ColdGlue]) {
                let tiered = ResolveTieredBackendConfig(base, tier, opts)
                @Expect(tiered.cgOptLevel, 0i32)
                for (ir in [BACKEND_GC_IR, BACKEND_GC_INVOKE_IR]) {
                    let obj = root + "/tiered.o"
                    CheckSuccess(Compile(tiered, obj, ir: ir))
                    let data = File.readFrom(obj)
                    @Assert(data[0..4] == [0x7fu8, 0x45u8, 0x4cu8, 0x46u8])
                    let sections = Tool("llvm-objdump", ["-h", obj])
                    @Expect(sections.contains("cjmeta_stackmap "))
                }
            }
        })
    }
}

@Test
class InProcessBackendDestinationTest {
    @TestCase
    func typedTargetOptionsReachBackendConfig(): Unit {
        let opts = GlobalOptions()
        opts.target.arch = ArchType.X86_64
        opts.optimizationLevel = OptimizationLevel.Oz
        opts.enableDataSections = true
        opts.fastMathMode = true
        let cfg = InProcessBackendConfig(opts, "generic")
        @Expect(cfg.passes, "default<Oz>")
        @Expect(cfg.cgOptLevel, 2i32)
        @Expect(cfg.features, "")
        @Expect(cfg.cpu, "generic")
        @Expect(cfg.dataSections && !cfg.useDefaultDataSections && cfg.fastMathContract)
        @Expect(cfg.relocMode, 2i32)
        @Expect(cfg.framePointer, "non-leaf")
        opts.target.arch = ArchType.ARM32
        opts.optimizationLevel = OptimizationLevel.O2
        opts.disableBackendOpt = true
        let arm = InProcessBackendConfig(opts, "")
        @Expect(arm.passes, "default<O0>")
        @Expect(arm.cgOptLevel, 0i32)
        @Expect(arm.framePointer, "all")
        @Expect(arm.features, "")
        opts.target.arch = ArchType.AARCH64
        opts.target.os = OSType.IOS
        @Expect(InProcessBackendConfig(opts, "").codeModel, 1i32)

        let wasm = GlobalOptions()
        wasm.target.arch = ArchType.WASM32
        wasm.target.os = OSType.WASI
        let wasmBase = "+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,+simd128," +
            "-multivalue,+reference-types,+extended-const,+exception-handling"
        let wasmCfg = InProcessBackendConfig(wasm, "")
        @Expect(wasmCfg.relocMode, 1i32)
        @Expect(wasmCfg.features, wasmBase)
        wasm.wasmThreads = true
        wasm.wasmTailCall = true
        wasm.wasmRelaxedSimd = true
        @Expect(InProcessBackendConfig(wasm, "").features, wasmBase + ",+atomics,+tail-call,+relaxed-simd")
    }

    @TestCase
    func crossTargetObjectEmissionProducesValidObjects(): Unit {
        WithBackend({ root =>
            let check = { name: String, triple: String, codeModel: Int32, framePointer: String, magic: Array<UInt8>,
                elfMachine: Int64 =>
                let cfg = Config(0)
                cfg.triple = triple
                cfg.codeModel = codeModel
                cfg.framePointer = framePointer
                let obj = root + "/" + name + ".o"
                CheckSuccess(Compile(cfg, obj, ir: BACKEND_OBJECT_IR))
                let bytes = File.readFrom(obj)
                @Assert(bytes.size >= 20)
                for (i in 0..magic.size) { @Expect(bytes[i], magic[i]) }
                if (elfMachine >= 0) {
                    let machine = Int64(bytes[18]) + (Int64(bytes[19]) << 8)
                    @Expect(machine, elfMachine)
                }
            }
            let elfMagic: Array<UInt8> = [0x7fu8, 0x45u8, 0x4cu8, 0x46u8]
            let macho64Magic: Array<UInt8> = [0xcfu8, 0xfau8, 0xedu8, 0xfeu8]
            let coffAmd64Magic: Array<UInt8> = [0x64u8, 0x86u8]
            check("linux_aarch64", "aarch64-linux-gnu", 0i32, "non-leaf", elfMagic, 183)
            check("linux_x64", "x86_64-linux-gnu", 0i32, "non-leaf", elfMagic, 62)
            check("windows_x64", "x86_64-w64-mingw32", 0i32, "non-leaf", coffAmd64Magic, -1)
            check("darwin_arm64", "arm64-apple-darwin", 0i32, "non-leaf", macho64Magic, -1)
            check("darwin_x64", "x86_64-apple-darwin", 0i32, "non-leaf", macho64Magic, -1)
            check("ios_arm64", "aarch64-apple-ios", 1i32, "non-leaf", macho64Magic, -1)
        })
    }

    @TestCase
    func emitsObjectAtFreshDestination(): Unit {
        WithBackend({ root =>
            let obj = root + "/fresh output.o"
            CheckSuccess(Compile(Config(0), obj, ir: BACKEND_OBJECT_IR))
            @Expect(File.readFrom(obj).size > 0)
        })
    }

    @TestCase
    func replacesExistingRegularFile(): Unit {
        WithBackend({ root =>
            let obj = root + "/existing.o"
            let oldContents = "previous contents".toArray()
            File.writeTo(obj, oldContents)
            CheckSuccess(Compile(Config(0), obj, ir: BACKEND_OBJECT_IR))
            @Expect(File.readFrom(obj).size > oldContents.size)
        })
    }

    @TestCase
    func rejectsDirectoryDestination(): Unit {
        WithBackend({ root =>
            let obj = root + "/directory.o"
            Directory.create(obj)
            let (saved, fileError) = Compile(Config(0), obj, ir: BACKEND_OBJECT_IR)
            @Expect(!saved)
            @Expect(fileError, "object destination must be a regular file")
        })
    }

    @TestCase
    func reportsMissingOutputParent(): Unit {
        WithBackend({ root =>
            let (saved, fileError) = Compile(Config(0), root + "/missing/file.o", ir: BACKEND_OBJECT_IR)
            @Expect(!saved)
            @Expect(!fileError.isEmpty())
        })
    }
}
