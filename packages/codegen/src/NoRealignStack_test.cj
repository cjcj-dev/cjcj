package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, OSType, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class CangjieGCNoRealignStackTest {
    private func CreateModule(arch: ArchType): CGModule {
        let b = CGFixture("no_realign_stack")
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = arch
        options.target.os = OSType.LINUX
        options.optimizationLevel = OptimizationLevel.O2
        let context = TestCodeGenContext(FrozenPackage(b.pkg), options, false, DiagnosticEngine())
        return CGModule(SubCHIRPackage(1), context, llvmContext: LLVMContextHandle.Create())
    }

    @TestCase
    func setCangjieGCAttachesNoRealignStackAttribute(): Unit {
        let module = CreateModule(ArchType.X86_64)
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let fnTy = ArenaCGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>())

            let managed = module.GetOrInsertFunction("managed_fn", fnTy)
            SetCangjieGC(managed)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(managed, "entry"))
            ir.CreateRetVoid()

            let native = module.GetOrInsertFunction("plain_native_fn", fnTy)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(native, "entry"))
            ir.CreateRetVoid()

            let handle = module.GetLLVMModule().getOrThrow()
            let verified = VerifyModule(handle)
            @Assert(verified.ok)

            @Expect(HasAttributeAtIndex(managed, UInt32.Max, "no-realign-stack"))
            @Expect(!HasAttributeAtIndex(native, UInt32.Max, "no-realign-stack"))

            let irText = handle.PrintToString()
            @Expect(irText.contains("gc \"cangjie\""))
            @Expect(irText.contains("\"no-realign-stack\""))
            @Expect(HasAttributeAtIndex(managed, UInt32.Max, "frame-pointer"))
            @Expect(!HasAttributeAtIndex(native, UInt32.Max, "frame-pointer"))
            @Expect(irText.contains("\"frame-pointer\"=\"all\""))
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }
}
