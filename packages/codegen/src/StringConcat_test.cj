package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{CustomDefKind, INVALID_LOCATION}
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class StringConcatTest {
    private func Emit(shared!: Bool = false, effect!: Bool = false, owner!: String = "std.core",
        level!: OptimizationLevel = OptimizationLevel.O2, compileTest!: Bool = false): String {
        let c = CGFixture("concat")
        let def = c.Nominal(CustomDefKind.TYPE_STRUCT, "std.core", "String", source: "String")
        let ty = c.GetStructTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(ty)
        def.AddField("myData", c.GetRefTy(c.GetRawArrayTy(c.GetUInt8Ty())))
        def.AddField("start", c.GetUInt32Ty())
        def.AddField("length", c.GetUInt32Ty())
        c.pkg.definitions.add(def.id)
        let sig = c.GetFuncTy(ArrayList<ArenaTypeRef>([ty, ty]), ty)
        let plus = c.CreateFunction(sig, "_CNat6StringplHRNatY0_E", packageName: owner)
        let fn = c.CreateFunction(sig, "chain", packageName: c.pkg.name)
        let x = fn.Param(ty, INVALID_LOCATION)
        let y = fn.Param(ty, INVALID_LOCATION)
        let entry = CGGroup(fn).Block()
        let ret = entry.Allocate(c.GetRefTy(ty), ty)
        ret.ReturnSlot()
        let first = entry.Apply(ty, plus, args: [x, y])
        if (effect) {
            let other = c.CreateFunction(sig, "other", packageName: c.pkg.name)
            entry.Apply(ty, other, args: [x, y])
        }
        let last = entry.Apply(ty, plus, args: [first, if (shared) { first } else { x }])
        entry.Store(last, ret)
        entry.Exit()
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.optimizationLevel = level
        options.enableCompileTest = compileTest
        let ctx = TestCodeGenContext(FrozenPackage(c.pkg), options, false, DiagnosticEngine())
        let module = CGModule(SubCHIRPackage(1), ctx, llvmContext: LLVMContextHandle.Create())
        ctx.AddCGModule(module)
        try {
            EmitFunctionIR(module, fn).getOrThrow()
            module.FinalizeDebugInfo()
            let handle = module.GetLLVMModule().getOrThrow()
            let verified = VerifyModule(handle)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
            return handle.PrintToString()
        } finally { module.GetCGContext().GetCGPkgContext().Clear() }
    }

    @TestCase
    func oneArrayWithThreeCopiesAndOriginalOverflowPath(): Unit {
        let ir = Emit()
        @Expect(ir.contains("icmp ugt i64") && ir.contains("4294967295"))
        @Expect(ir.contains("icmp eq i32"))
        @Expect(ir.split("call void @_CNat6StringplHRNatY0_E(").size, 3)
        @Expect(ir.split("call noalias ptr addrspace(1) @llvm.cj.malloc.array").size, 2)
        @Expect(ir.split("call void @llvm.memcpy.p1.p1").size, 4)
    }

    @TestCase
    func keepsObservableIntermediatesAndOtherCalls(): Unit {
        @Expect(!Emit(shared: true).contains("@llvm.cj.malloc.array"))
        @Expect(!Emit(effect: true).contains("@llvm.cj.malloc.array"))
        @Expect(!Emit(owner: "user").contains("@llvm.cj.malloc.array"))
        @Expect(!Emit(level: OptimizationLevel.O0).contains("@llvm.cj.malloc.array"))
        @Expect(!Emit(compileTest: true).contains("@llvm.cj.malloc.array"))
    }
}
