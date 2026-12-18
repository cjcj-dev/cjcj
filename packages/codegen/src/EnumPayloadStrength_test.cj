package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{CHIRMode, INVALID_LOCATION, ModalInfo}
import cjcj::option.{ArchType, EnvironmentType, GlobalOptions, OptimizationLevel, OSType, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

// A freshly allocated enum payload slot is never a Reference._value referent,
// so its reference writes must carry an explicit strong strength.
@Test
class EnumPayloadStrengthTest {
    private func NewModule(c: ArenaCGDeclarations): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.target.os = OSType.LINUX
        options.target.env = EnvironmentType.GNU
        options.optimizationLevel = OptimizationLevel.O0
        return CGModule(SubCHIRPackage(1), TestCodeGenContext(FrozenPackage(c.pkg), options, false, DiagnosticEngine()))
    }

    private func ObjectType(c: ArenaCGDeclarations): ArenaTypeRef {
        let def = c.CreateClassDef("std.core", "Object", "Object")
        let ty = c.GetClassTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(ty)
        c.pkg.typeArena.SetObjectDef(def.id)
        return ty
    }

    // Returns the IR body of `make_choice`, which builds Choice.First(value).
    private func EmitConstructor(fixture: String, generic: Bool, mode: CHIRMode): String {
        let c = CGFixture(fixture)
        let objectTy = ObjectType(c)
        let refObject = c.GetRefTy(objectTy)
        let choice = c.CreateEnumDef(c.pkg.name, "Choice")
        let payloadTy = if (generic) {
            let t = c.GetGenericTy("T")
            choice.AddGenericTypeParam(t)
            choice.SetType(c.GetEnumTy(choice, ArrayList<ArenaTypeRef>([t])))
            t
        } else {
            choice.SetType(c.GetEnumTy(choice, ArrayList<ArenaTypeRef>()))
            refObject
        }
        choice.AddCtor("Empty", ArrayList<ArenaTypeRef>())
        choice.AddCtor("First", ArrayList<ArenaTypeRef>([payloadTy]))
        choice.AddCtor("Second", ArrayList<ArenaTypeRef>([payloadTy]))
        c.pkg.definitions.add(choice.id)
        let args = if (generic) { ArrayList<ArenaTypeRef>([objectTy]) } else { ArrayList<ArenaTypeRef>() }
        let enumTy = c.WithModal(c.GetEnumTy(choice, args), ModalInfo(mode))
        let fn = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([refObject]), c.GetVoidTy()), "make_choice")
        let value = fn.Param(refObject, INVALID_LOCATION)
        let block = CGGroup(fn).Block()
        let tag = block.Constant(c.GetUInt32Ty(), 1u64)
        block.Tuple(enumTy, [tag, value])
        block.Exit()
        let module = NewModule(c)
        try {
            let cgType = module.GetArenaCGType(enumTy)
            @Assert(cgType.IsCommonEnum())
            EmitFunctionIR(module, fn)
            let llvm = module.GetLLVMModule().getOrThrow()
            // The bare fixture leaves the instantiated type-argument table as
            // an unlinked declaration, so only the concrete module is verified.
            if (!generic) {
                let result = VerifyModule(llvm)
                @Expect(result.message, "")
                @Expect(result.ok, true)
            }
            let ir = llvm.PrintToString()
            return ir.split("@make_choice(")[1].split("\n}")[0]
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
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
    func HeapEnumPayloadWriteIsStrong(): Unit {
        let body = EmitConstructor("enum_payload_strong", false, CHIRMode.NONE)
        @Expect(StrengthWrites(body, 1), 1)
        @Expect(StrengthWrites(body, 0), 0)
        @Expect(StrengthWrites(body, 2), 0)
        @Expect(!body.contains("maybe.local.write.ref"))
    }

    @TestCase
    func GenericHeapEnumPayloadWriteIsStrong(): Unit {
        let body = EmitConstructor("generic_enum_payload_strong", true, CHIRMode.NONE)
        @Expect(StrengthWrites(body, 1), 1)
        @Expect(StrengthWrites(body, 0), 0)
        @Expect(StrengthWrites(body, 2), 0)
    }

    @TestCase
    func LocalEnumPayloadKeepsModalWrite(): Unit {
        // Region writes carry no strength operand; the strong hint must not
        // turn them into ordinary heap stores.
        let body = EmitConstructor("local_enum_payload_modal", false, CHIRMode.MUST)
        @Expect(body.split("\n").filter({ line => line.contains("call void @llvm.cj.maybe.local.write.ref(") })
            .toArray().size, 1)
        @Expect(StrengthWrites(body, 1), 0)
        @Expect(StrengthWrites(body, 0), 0)
    }
}
