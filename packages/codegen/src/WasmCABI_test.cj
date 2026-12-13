package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::basic.Linkage as BasicLinkage
import cjcj::chir.*
import cjcj::chir.opt.ArenaCFFIFuncWrapper
import cjcj::option.{ArchType, GlobalOptions, OSType, OutputMode, TripleInfo}
import cjcj::utils.CFFI_FUNC_SUFFIX
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private class WasmCABIFixture {
    let c = CHIRContext()
    let b: CHIRBuilder
    let pkg: Package

    init() {
        b = CHIRBuilder(c)
        pkg = b.CreatePackage("wasm_abi")
    }

    func Module(mode!: OutputMode = OutputMode.SHARED_LIB, arch!: ArchType = ArchType.WASM32,
        os!: OSType = OSType.LINUX, arena!: Option<ChirArenaPackage> = None): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = arch
        options.target.os = if (arch == ArchType.WASM32) { OSType.WASI } else { os }
        options.outputMode = mode
        let context = TestCodeGenContext(CHIRData(c, pkg), options, false, DiagnosticEngine(), arenaPackage: arena)
        let module = CGModule(SubCHIRPackage(1), context, llvmContext: LLVMContextHandle.Create())
        context.AddCGModule(module)
        return module
    }

    func Signature(params: Array<Type>, result: Type): FuncType {
        return c.GetFuncTy(ArrayList<Type>(params), result, isCFunc: true)
    }

    func Record(name: String, fields: Array<Type>, alignment!: Option<Int64> = None): StructType {
        let def = b.CreateStructDef(pkg.GetName(), name)
        def.SetCStruct(true)
        def.SetAlignment(alignment)
        pkg.AddStruct(def)
        let ty = c.GetStructTy(def, ArrayList<Type>())
        def.SetType(ty)
        for (index in 0..fields.size) {
            def.AddInstanceVar(MemberVarInfo("field" + index.toString(), fields[index]))
        }
        return ty
    }

    func Declare(name: String, sig: FuncType): Function {
        let fn = b.CreateFunction(sig, name, srcCodeIdentifier: name, packageName: pkg.GetName())
        fn.EnableAttr(Attribute.FOREIGN)
        fn.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
        return fn
    }

    func Entry(fn: Function): FixtureBlock {
        let group = FixtureGroup(b, fn)
        let entry = group.Block()
        group.SetEntryBlock(entry)
        return entry
    }

    func RoundTrip(name: String, ty: StructType): Array<Function> {
        let sig = Signature([ty], ty)
        let id = b.CreateFunction(sig, name)
        let param = b.CreateParameter(ty, INVALID_LOCATION, id)
        let entry = Entry(id)
        let ret = entry.Allocate(c.GetRefTy(ty), ty)
        ret.ReturnSlot()
        entry.Store(param, ret)
        entry.Exit()

        let caller = b.CreateFunction(c.GetFuncTy(ArrayList<Type>([sig, ty]), c.GetUnitTy()), "call_" + name)
        let callback = b.CreateParameter(sig, INVALID_LOCATION, caller)
        let arg = b.CreateParameter(ty, INVALID_LOCATION, caller)
        let body = Entry(caller)
        let args = FixtureCall(args: ArrayList<FixtureOperand>([arg]))
        body.Apply(ty, id, args)
        body.Apply(ty, callback, args)
        body.Exit()
        return [id, caller]
    }

    func UnitFunction(name: String, sourceName: String, sig: FuncType): Function {
        let fn = b.CreateFunction(sig, name, srcCodeIdentifier: sourceName, packageName: pkg.GetName())
        fn.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
        let entry = Entry(fn)
        entry.Exit()
        return fn
    }
}

private func VerifyWasmABIIR(module: CGModule): String {
    module.FinalizeDebugInfo()
    let handle = module.GetLLVMModule().getOrThrow()
    let verified = VerifyModule(handle)
    if (!verified.ok) { throw IllegalStateException(verified.message) }
    return handle.PrintToString()
}

@Test
class WasmCABITest {
    @TestCase
    func scalarSignaturesHaveWasmWidthsAndClangExtensionAttrs(): Unit {
        let f = WasmCABIFixture()
        let c = f.c
        let pointer = c.GetCPointerTy(c.GetInt32Ty())
        let scalars: Array<(String, Type, String, String)> = [
            ("bool", c.GetBoolTy(), "i1", "zeroext"),
            ("i8", c.GetInt8Ty(), "i8", "signext"), ("u8", c.GetUInt8Ty(), "i8", "zeroext"),
            ("i16", c.GetInt16Ty(), "i16", "signext"), ("u16", c.GetUInt16Ty(), "i16", "zeroext"),
            ("i32", c.GetInt32Ty(), "i32", ""), ("u32", c.GetUInt32Ty(), "i32", ""),
            ("i64", c.GetInt64Ty(), "i64", ""), ("u64", c.GetUInt64Ty(), "i64", ""),
            ("f32", c.GetFloat32Ty(), "float", ""), ("f64", c.GetFloat64Ty(), "double", ""),
            ("ptr", pointer, "ptr", "")
        ]
        let declarations = ArrayList<Function>()
        for ((name, ty, _, _) in scalars) {
            declarations.add(f.Declare("scalar_" + name, f.Signature([ty], ty)))
        }
        let unit = f.Declare("scalar_unit", f.Signature([c.GetUnitTy()], c.GetUnitTy()))
        let module = f.Module()
        try {
            @Expect(module.GetPointerSize(), 4u32)
            for (index in 0..scalars.size) {
                let (_, _, irType, extension) = scalars[index]
                let raw = module.GetOrInsertCGFunction(declarations[index]).GetRawFunction()
                @Assert(unsafe { LLVMCountParams(raw) }, 1u32)
                let ret = unsafe { LLVMGetReturnType(LLVMGlobalGetValueType(raw)) }
                let arg = unsafe { LLVMTypeOf(LLVMGetParam(raw, 0u32)) }
                @Expect(LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(ret) }), irType)
                @Expect(SameLLVMType(ret, arg))
                for (attr in ["signext", "zeroext"]) {
                    @Expect(HasAttributeAtIndex(raw, 0u32, attr), attr == extension)
                    @Expect(HasAttributeAtIndex(raw, 1u32, attr), attr == extension)
                }
            }
            let rawUnit = module.GetOrInsertCGFunction(unit).GetRawFunction()
            @Expect(unsafe { LLVMCountParams(rawUnit) }, 0u32)
            @Expect(unsafe { LLVMGetTypeKind(LLVMGetReturnType(LLVMGlobalGetValueType(rawUnit))) }, 0)
            let _ = VerifyWasmABIIR(module)
        } finally { module.GetCGContext().GetCGPkgContext().Clear() }
    }

    @TestCase
    func singletonAndNestedAggregatesUseTheLeafScalar(): Unit {
        let f = WasmCABIFixture()
        let c = f.c
        let pointer = c.GetCPointerTy(c.GetInt32Ty())
        let floating = f.Record("FloatLeaf", [c.GetFloat64Ty()])
        let nested = f.Record("Nested", [floating])
        let examples: Array<(String, Type, Type)> = [
            ("narrow", f.Record("Narrow", [c.GetInt8Ty()]), c.GetInt8Ty()),
            ("pointer", f.Record("Pointer", [pointer]), pointer),
            ("floating", floating, c.GetFloat64Ty()),
            ("nested", nested, c.GetFloat64Ty()),
            ("array", f.Record("ArrayLeaf", [c.GetVArrayTy(c.GetUInt16Ty(), 1u64)]), c.GetUInt16Ty())
        ]
        let declarations = ArrayList<Function>()
        for ((name, record, _) in examples) {
            declarations.add(f.Declare("singleton_" + name, f.Signature([record], record)))
        }
        let module = f.Module()
        try {
            for (index in 0..examples.size) {
                let (_, _, scalar) = examples[index]
                let raw = module.GetOrInsertCGFunction(declarations[index]).GetRawFunction()
                let ty = CGType.GetOrCreate(module, scalar).GetLLVMType()
                @Assert(unsafe { LLVMCountParams(raw) }, 1u32)
                @Expect(SameLLVMType(unsafe { LLVMGetReturnType(LLVMGlobalGetValueType(raw)) }, ty))
                @Expect(SameLLVMType(unsafe { LLVMTypeOf(LLVMGetParam(raw, 0u32)) }, ty))
                @Expect(!HasAttributeAtIndex(raw, 1u32, "byval"))
                @Expect(!HasAttributeAtIndex(raw, 0u32, "signext") && !HasAttributeAtIndex(raw, 1u32, "signext"))
                @Expect(!HasAttributeAtIndex(raw, 0u32, "zeroext") && !HasAttributeAtIndex(raw, 1u32, "zeroext"))
            }
            let _ = VerifyWasmABIIR(module)
        } finally { module.GetCGContext().GetCGPkgContext().Clear() }
    }

    @TestCase
    func aggregateLayoutsHaveTypedByValAndSRetAfterAnEmptyParameter(): Unit {
        let f = WasmCABIFixture()
        let c = f.c
        let empty = f.Record("Empty", [])
        let records: Array<(String, Type, UInt64)> = [
            ("pair", f.Record("Pair", [c.GetFloat32Ty(), c.GetFloat32Ty()]), 4u64),
            ("large", f.Record("Large", [c.GetInt64Ty(), c.GetInt64Ty(), c.GetInt64Ty()]), 8u64),
            ("aligned", f.Record("Aligned", [c.GetInt32Ty()], alignment: Some(16)), 16u64)
        ]
        let declarations = ArrayList<Function>()
        for ((name, record, _) in records) {
            declarations.add(f.Declare("aggregate_" + name, f.Signature([empty, record, c.GetUInt16Ty()], record)))
        }
        let module = f.Module()
        try {
            for (index in 0..records.size) {
                let (_, record, alignment) = records[index]
                let raw = module.GetOrInsertCGFunction(declarations[index]).GetRawFunction()
                let layout = CGType.GetOrCreate(module, record).GetLLVMType()
                @Expect(unsafe { LLVMGetTypeKind(LLVMGetReturnType(LLVMGlobalGetValueType(raw))) }, 0)
                @Expect(unsafe { LLVMCountParams(raw) }, 3u32)
                @Expect(GetTypeAttributeValueAtIndex(raw, 1u32, "sret").map({ t => t.toUIntNative() }),
                    Some(layout.toUIntNative()))
                @Expect(GetTypeAttributeValueAtIndex(raw, 2u32, "byval").map({ t => t.toUIntNative() }),
                    Some(layout.toUIntNative()))
                for (arg in [1u32, 2u32]) {
                    let align = GetAttributeAtIndex(raw, arg, "align")
                    @Expect(if (align.isNull()) { 0u64 } else { unsafe { LLVMGetEnumAttributeValue(align) } },
                        alignment)
                }
                @Expect(HasAttributeAtIndex(raw, 3u32, "zeroext"))
            }
            let _ = VerifyWasmABIIR(module)
        } finally { module.GetCGContext().GetCGPkgContext().Clear() }
    }

    @TestCase
    func emptyAggregateIsOmittedInBothDirections(): Unit {
        let f = WasmCABIFixture()
        let empty = f.Record("Empty", [])
        let nested = f.Record("NestedEmpty", [empty, empty])
        let decl = f.Declare("empty", f.Signature([empty, nested], nested))
        let module = f.Module()
        try {
            let raw = module.GetOrInsertCGFunction(decl).GetRawFunction()
            @Expect(unsafe { LLVMCountParams(raw) }, 0u32)
            @Expect(unsafe { LLVMGetTypeKind(LLVMGetReturnType(LLVMGlobalGetValueType(raw))) }, 0)
            let _ = VerifyWasmABIIR(module)
        } finally { module.GetCGContext().GetCGPkgContext().Clear() }
    }

    @TestCase
    func aggregateDefinitionsAndDirectAndIndirectCallsVerify(): Unit {
        let f = WasmCABIFixture()
        let c = f.c
        let singleton = f.Record("SinglePtr", [c.GetCPointerTy(c.GetInt32Ty())])
        let pair = f.Record("Pair", [c.GetFloat32Ty(), c.GetFloat32Ty()])
        let functions = ArrayList<Function>()
        for ((name, ty) in [("single_ptr", singleton), ("pair", pair)]) {
            for (fn in f.RoundTrip(name, ty)) { functions.add(fn) }
        }
        let module = f.Module()
        try {
            for (fn in functions) { EmitFunctionIR(module, fn) }
            let ir = VerifyWasmABIIR(module)
            @Expect(ir.contains("call ptr @single_ptr("))
            let pairCalls = ir.split("\n").filter({ line => line.contains("call void") && line.contains("sret(") }).toArray()
            @Expect(pairCalls.size, 3)
            for (line in pairCalls) { @Expect(line.contains("byval(")) }
        } finally { module.GetCGContext().GetCGPkgContext().Clear() }
    }

    @TestCase
    func recordDefinitionsAndCallsUseTargetCoercions(): Unit {
        for ((arch, os, result) in [
            (ArchType.X86_64, OSType.LINUX, "{ i64, i64 }"),
            (ArchType.X86_64, OSType.WINDOWS, "void"),
            (ArchType.AARCH64, OSType.LINUX, "[2 x i64]"),
            (ArchType.AARCH64, OSType.DARWIN, "[2 x i64]"),
            (ArchType.ARM32, OSType.LINUX, "void"),
            (ArchType.WASM32, OSType.WASI, "void")]) {
            let f = WasmCABIFixture()
            let pair = f.Record("Words", [f.c.GetInt64Ty(), f.c.GetInt64Ty()])
            let functions = f.RoundTrip("words", pair)
            let module = f.Module(arch: arch, os: os)
            try {
                for (fn in functions) { EmitFunctionIR(module, fn) }
                let ir = VerifyWasmABIIR(module)
                @Expect(ir.contains("call " + result + " @words("))
                @Expect(ir.contains("call " + result + " @wrapper."))
                if (os == OSType.WINDOWS) { @Expect(ir.contains("arg.copy")) }
            } finally { module.GetCGContext().GetCGPkgContext().Clear() }
        }
    }

    @TestCase
    func reactorExportsOnlyThePublicCEntry(): Unit {
        for ((arch, mode) in [(ArchType.WASM32, OutputMode.SHARED_LIB), (ArchType.WASM32, OutputMode.STATIC_LIB),
            (ArchType.X86_64, OutputMode.SHARED_LIB)]) {
            let f = WasmCABIFixture()
            let sig = f.Signature([], f.c.GetUnitTy())
            let publicName = "reactor_export"
            let impl = f.UnitFunction(publicName + CFFI_FUNC_SUFFIX, publicName, sig)
            impl.EnableAttr(Attribute.PUBLIC)
            let privateName = "reactor_private"
            let privateFn = f.UnitFunction(privateName + CFFI_FUNC_SUFFIX, privateName, sig)
            privateFn.EnableAttr(Attribute.PRIVATE)
            let foreignDecl = f.Declare("reactor_foreign", sig)
            let managed = f.UnitFunction("reactor_managed", "reactor_managed",
                f.c.GetFuncTy(ArrayList<Type>(), f.c.GetUnitTy()))
            let arena = FixturePackage(f.pkg, freeze: true, metadata: false)
            ArenaCFFIFuncWrapper().RunOnPackage(arena, declarations: Some(f.pkg))
            SyncArenaDeclarationsToColdPackage(arena, f.pkg, f.b)
            let publicEntry = f.pkg.TryGetGlobalFunc("@" + publicName).getOrThrow()
            let privateEntry = f.pkg.TryGetGlobalFunc("@" + f.pkg.GetName() + ":" + privateName).getOrThrow()
            let module = f.Module(mode: mode, arch: arch, arena: Some(arena))
            try {
                @Assert(publicEntry.IsCFFIWrapper() && privateEntry.IsCFFIWrapper())
                let entry = EmitFunctionIR(module, publicEntry).getOrThrow().GetRawFunction()
                let expected: Option<String> = if (arch == ArchType.WASM32 && mode == OutputMode.SHARED_LIB) {
                    Some(publicName)
                } else { None }
                @Expect(GetStringAttributeValueAtIndex(entry, UInt32.Max, "wasm-export-name"), expected)
                for (fn in [impl, privateFn, privateEntry, foreignDecl, managed]) {
                    let raw = EmitFunctionIR(module, fn).getOrThrow().GetRawFunction()
                    @Expect(!HasStringAttributeAtIndex(raw, UInt32.Max, "wasm-export-name"))
                }
                let _ = VerifyWasmABIIR(module)
            } finally { module.GetCGContext().GetCGPkgContext().Clear() }
        }
    }
}
