package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::option.{ArchType, EnvironmentType, GlobalOptions, OptimizationLevel, OSType, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

// CreateRefStore only knows the access is strong when the caller proves the
// slot is not a Reference._value referent (VArray elements, array elements).
@Test
class RefStoreStrengthTest {
    private func NewModule(c: ArenaCGDeclarations): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.target.os = OSType.LINUX
        options.target.env = EnvironmentType.GNU
        options.optimizationLevel = OptimizationLevel.O0
        return CGModule(SubCHIRPackage(1), TestCodeGenContext(FrozenPackage(c.pkg), options, false, DiagnosticEngine()))
    }

    private func EmitStore(fixture: String, strength: Option<GCWriteStrength>): String {
        let c = CGFixture(fixture)
        let def = c.CreateClassDef(c.pkg.name, "Node", "Node")
        let nodeTy = c.GetClassTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(nodeTy)
        c.pkg.definitions.add(def.id)
        let module = NewModule(c)
        var out = ""
        try (ir = IRBuilder2(module)) {
            let ctx = module.GetLLVMContext()
            let ref = ArenaCGType.GetRefType(ctx)
            let refCGType = module.GetArenaCGType(c.GetRefTy(nodeTy))
            let unit = unsafe { LLVMVoidTypeInContext(ctx.raw) }
            let fn = module.GetOrInsertFunction("store_slot",
                ArenaCGType.GetCodeGenFunctionType(ctx, unit, ArrayList<LLVMTypeRef>([ref, ref])))
            SetCangjieGC(fn)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            let owner = unsafe { LLVMGetParam(fn, 0u32) }
            let value = unsafe { LLVMGetParam(fn, 1u32) }
            let slotTy = GetOrCreateNamedStructType(ctx, "SlotHolder")
            SetStructTypeBody(slotTy, ArrayList<LLVMTypeRef>([ref]))
            let slot = ir.CreateStructGEP(slotTy, ir.GetPayloadFromObject(owner), 0u32, name: "slot")
            match (strength) {
                case Some(s) => ir.CreateRefStore(CGValue(value, refCGType), owner, slot, false, strength: s)
                case None => ir.CreateRefStore(CGValue(value, refCGType), owner, slot, false)
            }
            ir.CreateRetVoid()
            let ir2 = module.GetLLVMModule().getOrThrow().PrintToString()
            out = ir2.split("@store_slot(")[1].split("\n}")[0]
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
        return out
    }

    private func StrengthWrites(body: String, strength: Int64): Int64 {
        var count: Int64 = 0
        for (line in body.split("\n")) {
            if (line.contains("store cj_strength(${strength}) ptr addrspace(1)") ||
                (line.contains("@llvm.cj.gcwrite.ref(") && line.contains("i32 ${strength})"))) {
                count++
            }
        }
        return count
    }

    @TestCase
    func ProvenSlotStoreIsStrong(): Unit {
        let body = EmitStore("ref_store_strong", Some(GCWriteStrength.STRONG))
        @Expect(StrengthWrites(body, 1), 1)
        @Expect(StrengthWrites(body, 0), 0)
        @Expect(StrengthWrites(body, 2), 0)
    }

    @TestCase
    func UnprovenSlotStoreStaysUnknown(): Unit {
        // Without a proof from the caller the slot could be a weak referent.
        let body = EmitStore("ref_store_unknown", None)
        @Expect(StrengthWrites(body, 0), 1)
        @Expect(StrengthWrites(body, 1), 0)
    }
}
