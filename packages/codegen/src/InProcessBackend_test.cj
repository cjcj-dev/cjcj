package cjcj::codegen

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

private func CheckSuccess(result: (Bool, String)): Unit {
    let (ok, message) = result
    @Assert(message, "")
    @Assert(ok)
}

private func WithBackend(test: (String) -> Unit): Unit {
    let root = Directory.createTemp(".").toString()
    try {
        CheckSuccess(InitInProcessLLVMBackend(["backend", "--cangjie-pipeline"]))
        test(root)
    } finally {
        let _ = InitInProcessLLVMBackend(["backend"])
        let _ = removeIfExists(root, recursive: true)
    }
}

private func Config(level: Int32): InProcessBackendConfig {
    let cfg = InProcessBackendConfig()
    cfg.passes = "default<O${level}>"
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
        let (rc, output, error) = executeWithOutput(bin + tool, args)
        if (rc != 0) { throw Exception(tool + ": " + String.fromUtf8(error)) }
        return String.fromUtf8(output)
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
                @Expect(sections.contains(".cjmetadata.stackmap "))
                @Expect(sections.contains(".cjmetadata.methodinfo "))
                let bc = root + "/reference.bc"
                let refObj = root + "/reference.o"
                Tool("opt", ["--cangjie-pipeline", "-passes=" + cfg.passes, "-function-sections", input, "-o", bc])
                @Expect(Tool("llvm-dis", [bc, "-o", "-"]).contains("call cangjiegccc token (...) @llvm.cj.gc.statepoint"))
                Tool("llc", ["--cangjie-pipeline", "-O${level}", "-function-sections", "--frame-pointer=non-leaf",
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
            Tool("opt", ["--cangjie-pipeline", "-passes=default<O0>", "-function-sections", input, "-o", bc])
            let ir = Tool("llvm-dis", [bc, "-o", "-"])
            @Assert(ir.contains("invoke token (...) @llvm.cj.gc.statepoint"))
            @Assert(ir.contains("%pad = landingpad token"))
            @Assert(ir.contains("@llvm.cj.gc.relocate.p1(token %pad,"))
            let refObj = root + "/reference.o"
            Tool("llc", ["--cangjie-pipeline", "-O0", "-function-sections", "--frame-pointer=non-leaf",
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
                    @Expect(mod.PrintToString().contains("call cangjiegccc token (...) @llvm.cj.gc.statepoint"))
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
    func removingPipelineChangesStackMapFormat(): Unit {
        WithBackend({ root =>
            let obj = root + "/gc.o"
            let cfg = Config(0)
            CheckSuccess(Compile(cfg, obj))
            @Assert(Tool("llvm-objdump", ["-h", obj]).contains(".cjmetadata.stackmap "))
            CheckSuccess(InitInProcessLLVMBackend(["backend"]))
            CheckSuccess(Compile(cfg, obj))
            let sections = Tool("llvm-objdump", ["-h", obj])
            @Expect(!sections.contains(".cjmetadata.stackmap "))
            @Expect(sections.contains(".llvm_stackmaps "))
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
}

@Test
class InProcessBackendDestinationTest {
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
