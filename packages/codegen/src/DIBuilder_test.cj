package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{Attribute, CHIRMode, DebugLocation, ModalInfo, Position}
import cjcj::option.{ArchType, GlobalOptions, OSType, TripleInfo}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

@Test
class DIBuilderTest {
    private func MemberIR(os: OSType): Array<String> {
        let builder = CGFixture("debug_scope")
        let pkg = builder.pkg
        let record = builder.CreateStructDef(pkg.name, "Record")
        record.SetType(builder.GetStructTy(record, ArrayList<ArenaTypeRef>()))
        pkg.definitions.add(record.id)
        let method = builder.CreateFunction(builder.GetFuncTy(ArrayList<ArenaTypeRef>(), builder.GetUnitTy()), "Record_run",
            srcCodeIdentifier: "run", packageName: pkg.name)
        method.EnableAttr(Attribute.STATIC)
        method.SetOwner(record)
        method.SetDebugLocation(DebugLocation("scope.cj", 1u32, Position(2u32, 1u32), Position(2u32, 12u32)))
        record.AddMethod(method)

        let options = GlobalOptions()
        options.enableCompileDebug = true
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.target.os = os
        let context = TestCodeGenContext(FrozenPackage(pkg), options, false, DiagnosticEngine())
        let module = CGModule(SubCHIRPackage(1), context)
        var result = ""
        try (ir = IRBuilder2(module)) {
            let llvm = module.GetLLVMContext()
            let signature = ArenaCGType.GetCodeGenFunctionType(llvm, unsafe { LLVMVoidTypeInContext(llvm.raw) },
                ArrayList<LLVMTypeRef>())
            let fn = module.GetOrInsertFunction("Record_run", signature)
            ir.SetInsertPoint(ir.CreateEntryBasicBlock(fn, "entry"))
            ir.CreateRetVoid()
            module.GetDIBuilder().getOrThrow().SetSubprogram(method, fn)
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

    @TestCase
    func interfaceDebugTypeIsSharedAcrossModesAndKeepsQualifiersAndTypeArguments(): Unit {
        let builder = CGFixture("debug_interface")
        let iface = builder.CreateClassDef(builder.pkg.name, "View", "View", isClass: false)
        let param = builder.GetGenericTy("View_T", "T")
        iface.AddGenericTypeParam(param)
        let generic = builder.GetClassTy(iface, ArrayList<ArenaTypeRef>([param]))
        iface.SetType(generic)
        builder.pkg.definitions.add(iface.id)
        let method = builder.CreateFunction(builder.GetFuncTy(ArrayList<ArenaTypeRef>([builder.GetRefTy(generic)]),
            param), "View_get", srcCodeIdentifier: "get", packageName: builder.pkg.name)
        method.EnableAttr(Attribute.ABSTRACT)
        method.SetOwner(iface)
        iface.AddMethod(method)

        let intView = builder.GetClassTy(iface, ArrayList<ArenaTypeRef>([builder.GetInt64Ty()]))
        let boolView = builder.GetClassTy(iface, ArrayList<ArenaTypeRef>([builder.GetBoolTy()]))
        let vars = [
            ("local", builder.WithModal(intView, ModalInfo(CHIRMode.MUST))),
            ("ordinary", intView),
            ("maybeLocal", builder.WithModal(intView, ModalInfo(CHIRMode.MAYBE))),
            ("readOnly", builder.WithModal(intView, ModalInfo(CHIRMode.MAYBE))),
            ("other", boolView)
        ].map({ pair =>
            let (name, ty) = pair
            let global = builder.CreateGlobalVar(builder.GetRefTy(ty), name, srcCodeIdentifier: name)
            if (name == "readOnly") { global.EnableAttr(Attribute.READONLY) }
            global
        })
        let options = GlobalOptions()
        options.enableCompileDebug = true
        options.target = TripleInfo()
        options.target.arch = ArchType.X86_64
        options.target.os = OSType.LINUX
        let context = TestCodeGenContext(FrozenPackage(builder.pkg), options, false, DiagnosticEngine())
        let module = CGModule(SubCHIRPackage(1), context)
        try {
            let di = module.GetDIBuilder().getOrThrow()
            for (global in vars) { di.CreateGlobalVar(global) }
            module.FinalizeDebugInfo()
            @Assert(module.Verify())
            let lines = module.GetLLVMModule().getOrThrow().PrintToString().split("\n")
            let debugType = { name: String =>
                let row = lines.filter({ line => line.contains("!DIGlobalVariable(name: \"" + name + "\"") })
                    .toArray()[0]
                row.split("type: ")[1].split(",")[0]
            }
            let intType = debugType("ordinary")
            @Expect(debugType("local"), intType)
            @Expect(debugType("maybeLocal"), intType)
            @Expect(debugType("other") != intType)
            let readOnlyType = debugType("readOnly")
            @Expect(lines.any({ line => line.startsWith(readOnlyType + " = !DIDerivedType(tag: DW_TAG_const_type,") &&
                line.contains("baseType: " + intType + ")") }))
            @Expect(lines.filter({ line => line.contains("!DICompositeType(tag: DW_TAG_class_type, name: \"Interface$View<") })
                .toArray().size, 2)
        } finally {
            module.Clear()
            context.Clear()
        }
    }
}
