package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::option.{ArchType, GlobalOptions, OSType, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class RuntimeMemoryAttributesTest {
    // Returns the attributes that LLVM prints above the declaration.
    private func Attributes(name: String): String {
        let b = CGFixture("runtime_memory")
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.target.os = OSType.LINUX
        let context = TestCodeGenContext(FrozenPackage(b.pkg), options, false, DiagnosticEngine())
        let module = CGModule(SubCHIRPackage(1), context, llvmContext: LLVMContextHandle.Create())
        var ir = ""
        try {
            let ctx = module.GetLLVMContext()
            let bool = unsafe { LLVMIntTypeInContext(ctx.raw, 1u32) }
            let ref = ArenaCGType.GetRefType(ctx)
            let fn = module.GetOrInsertFunction(name,
                ArenaCGType.GetCodeGenFunctionType(ctx, bool, ArrayList<LLVMTypeRef>([ref])))
            ApplyPreciseRuntimeAttributes(fn, name)
            let handle = module.GetLLVMModule().getOrThrow()
            let verified = VerifyModule(handle)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
            ir = handle.PrintToString()
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
        // LLVM does not use a string attribute with the name of an enum attribute.
        @Assert(!ir.contains("\"memory\""))
        return ir.split("; Function Attrs: ")[1].split("\n")[0]
    }

    @TestCase
    func typeKindQueriesOnlyReadMemory(): Unit {
        for (kind in ["Interface", "Class", "Primitive", "Struct", "Generic", "Tuple", "Function", "Enum", "Box"]) {
            @Expect(Attributes("CJ_MCC_Is${kind}").contains("memory(read)"))
        }
    }

    // The subtype checks can fill the subtype cache. TypeInfoEqual is not known to
    // be read-only.
    @TestCase
    func otherQueriesMayWriteMemory(): Unit {
        for (query in ["SubType", "TupleTypeOf", "TypeInfoEqual"]) {
            let attributes = Attributes("CJ_MCC_Is${query}")
            @Expect(attributes.contains("willreturn"))
            @Expect(!attributes.contains("memory("))
        }
    }
}
