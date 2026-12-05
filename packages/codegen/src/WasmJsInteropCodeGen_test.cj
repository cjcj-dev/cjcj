package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{CHIRBuilder, CHIRContext}
import cjcj::option.{GlobalOptions, ParseTargetTriple, WasmJsBinding, WasmJsInterop}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class WasmJsInteropCodeGenTest {
    @TestCase
    func exactImportAndExportSymbolsInBothPointerModes(): Unit {
        for (opaque in [0,1]) {
            let b = CHIRBuilder(CHIRContext())
            let pkg = b.CreatePackage("bindings")
            let opts = GlobalOptions()
            @Assert(ParseTargetTriple(opts,"wasm32-js"))
            let context = TestCodeGenContext(CHIRData(b.context,pkg), opts, false, DiagnosticEngine())
            let raw = unsafe { LLVMContextCreate() }
            unsafe { LLVMContextSetOpaquePointers(raw,Int32(opaque)) }
            let mod = CGModule(SubCHIRPackage(1),context,llvmContext: LLVMContextHandle(raw))
            try {
                let i32 = unsafe { LLVMInt32TypeInContext(raw) }
                let params = ArrayList<LLVMTypeRef>([i32])
                let ty = CGType.GetCodeGenFunctionType(mod.GetLLVMContext(), i32, params)
                let host = mod.GetOrInsertFunction("host",ty)
                let guest = mod.GetOrInsertFunction("guest",ty)
                try (ir = IRBuilder2(mod)) {
                    ir.SetInsertPoint(ir.CreateBasicBlockAtEnd(guest,"entry"))
                    let args = ArrayList<LLVMValueRef>([unsafe { LLVMGetParam(guest,0u32) }])
                    let _ = ir.CreateRet(ir.CreateCallOrInvoke(host,args))
                }
                EmitWasmJsInterop(mod,WasmJsInterop("",["bindings"],[
                    WasmJsBinding("import","host","exact_host","Int32",["Int32"]),
                    WasmJsBinding("func","guest","exact_guest","Int32",["Int32"])]))
                mod.FinalizeDebugInfo()
                let llvm = mod.GetLLVMModule().getOrThrow()
                @Assert(VerifyModule(llvm).ok)
                let text = llvm.PrintToString()
                @Expect(text.contains(#""wasm-import-module"="cangjie_js""#))
                @Expect(text.contains(#""wasm-import-name"="exact_host""#))
                @Expect(text.contains(#""wasm-export-name"="exact_guest""#))
                @Expect(text.contains("define i32 @exact_guest(i32"))
                @Expect(text.contains("call i32 @guest(i32"))
            } finally {
                mod.Clear()
                context.Clear()
            }
        }
    }
}
