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
    define i8 addrspace(1)* @gc_probe(i8 addrspace(1)* %live) gc "cangjie" {
      call void @gc_call()
      ret i8 addrspace(1)* %live
    }
    """

@When[os == "Linux"]
@Test
class InProcessBackendTest {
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
            let pointerMode = if (getVariable("CJCJ_OPAQUE_POINTERS") == Some("1")) {
                "-opaque-pointers=1"
            } else { "-opaque-pointers=0" }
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
                Tool("opt", [pointerMode, "--cangjie-pipeline", "-passes=" + cfg.passes, "-function-sections", input, "-o", bc])
                @Expect(Tool("llvm-dis", [bc, "-o", "-"]).contains("call cangjiegccc token (...) @llvm.cj.gc.statepoint"))
                Tool("llc", [pointerMode, "--cangjie-pipeline", "-O${level}", "-function-sections", "--frame-pointer=non-leaf",
                    "--relocation-model=pic", "-filetype=obj", bc, "-o", refObj])
                let symbols = Tool("llvm-nm", ["-a", "-S", obj])
                @Expect(symbols.contains(" T gc_probe"))
                @Expect(symbols, Tool("llvm-nm", ["-a", "-S", refObj]))
                @Expect(data == File.readFrom(refObj))
            }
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
    func invalidPipelineAndOutputReportErrors(): Unit {
        WithBackend({ root =>
            let cfg = Config(0)
            cfg.passes = "no-such-backend-pass"
            let (compiled, passError) = Compile(cfg, root + "/bad.o")
            @Expect(!compiled)
            @Expect(passError.contains(cfg.passes))
            let (saved, fileError) = Compile(Config(0), root + "/missing/file.o")
            @Expect(!saved)
            @Expect(!fileError.isEmpty())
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
