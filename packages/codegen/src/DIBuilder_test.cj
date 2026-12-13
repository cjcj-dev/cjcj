package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.*
import cjcj::option.{ArchType, GlobalOptions, OSType, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class DIBuilderTest {
    private func MemberIR(os: OSType): Array<String> {
        let builder = CHIRBuilder(CHIRContext())
        let ctx = builder.context
        let pkg = builder.CreatePackage("debug_scope")
        let record = builder.CreateStructDef(pkg.GetName(), "Record")
        record.SetType(ctx.GetStructTy(record, ArrayList<Type>()))
        pkg.AddStruct(record)
        let method = builder.CreateFunction(ctx.GetFuncTy(ArrayList<Type>(), ctx.GetUnitTy()), "Record_run",
            srcCodeIdentifier: "run", packageName: pkg.GetName())
        method.EnableAttr(Attribute.STATIC)
        method.SetOuterDeclaredOrExtendedDef(record)
        method.SetDebugLocation(DebugLocation("scope.cj", 1u32, Position(2u32, 1u32), Position(2u32, 12u32)))
        record.AddMethod(method)

        let options = GlobalOptions()
        options.enableCompileDebug = true
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.target.os = os
        let context = TestCodeGenContext(pkg, options, false, DiagnosticEngine())
        let module = CGModule(SubCHIRPackage(1), context)
        var result = ""
        try (ir = IRBuilder2(module)) {
            let llvm = module.GetLLVMContext()
            let signature = ArenaCGType.GetCodeGenFunctionType(llvm, unsafe { LLVMVoidTypeInContext(llvm.raw) },
                ArrayList<LLVMTypeRef>())
            let fn = module.GetOrInsertFunction("Record_run", signature)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            ir.CreateRetVoid()
            module.GetDIBuilder().getOrThrow().SetSubprogram(module.FixtureFunction(method), fn)
            module.FinalizeDebugInfo()
            let handle = module.GetLLVMModule().getOrThrow()
            let verified = VerifyModule(handle)
            if (!verified.ok) { throw IllegalStateException(verified.message) }
            result = handle.PrintToString()
        } finally {
            module.Clear()
            context.Clear()
        }
        return result.split("\n")
    }

    @TestCase
    func memberScopeFollowsTargetOS(): Unit {
        for ((os, apple) in [(OSType.LINUX, false), (OSType.WINDOWS, false),
            (OSType.DARWIN, true), (OSType.IOS, true)]) {
            let lines = MemberIR(os)
            let definitions = lines.filter({ line => line.contains("distinct !DISubprogram(name: \"run\"") }).toArray()
            @Assert(definitions.size, 1)
            let definition = definitions[0]
            @Expect(definition.contains("DIFlagPrototyped"))
            @Expect(definition.contains("DISPFlagDefinition"))
            let scope = definition.split("scope: ")[1].split(",")[0]
            let kind = if (apple) { "!DINamespace(" } else { "!DICompositeType(tag: DW_TAG_structure_type" }
            @Expect(lines.any({ line => line.startsWith(scope + " = ") && line.contains(kind) }))
            @Expect(definition.contains("declaration: "), !apple)
            if (!apple) {
                let decl = definition.split("declaration: ")[1].split(",")[0].split(")")[0]
                @Expect(lines.any({ line => line.startsWith(decl + " = !DISubprogram(") &&
                    line.contains("DIFlagStaticMember") && line.contains("linkageName: \"Record_run\"") }))
            }
        }
    }
}
