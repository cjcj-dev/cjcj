package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{Attribute, ChirArenaPackage, INVALID_LOCATION}
import cjcj::chir.opt.ArenaCFFIFuncWrapper
import cjcj::option.{ArchType, GlobalOptions, OSType, OutputMode, TripleInfo}
import cjcj::utils.CFFI_FUNC_SUFFIX
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private class WasmCABIFixture {
    let c = CGFixture("wasm_abi")
    prop pkg: ChirArenaPackage { get() { c.pkg } }

    func Module(mode!: OutputMode = OutputMode.SHARED_LIB, arch!: ArchType = ArchType.WASM32,
        os!: OSType = OSType.LINUX): CGModule {
        let options = GlobalOptions()
        options.target = TripleInfo()
        options.target.arch = arch
        options.target.os = if (arch == ArchType.WASM32) { OSType.WASI } else { os }
        options.outputMode = mode
        let context = TestCodeGenContext(FrozenPackage(pkg), options, false, DiagnosticEngine())
        let module = CGModule(SubCHIRPackage(1), context, llvmContext: LLVMContextHandle.Create())
        context.AddCGModule(module)
        return module
    }

    func Signature(params: Array<ArenaTypeRef>, result: ArenaTypeRef): ArenaTypeRef {
        return c.GetFuncTy(ArrayList<ArenaTypeRef>(params), result, isCFunc: true)
    }

    func Record(name: String, fields: Array<ArenaTypeRef>, alignment!: Option<Int64> = None): ArenaTypeRef {
        let def = c.CreateStructDef(pkg.name, name)
        var row = def.row
        row.isCStruct = true
        row.hasAlignment = alignment.isSome()
        row.alignment = alignment ?? 0
        pkg.typeArena.SetDefinition(def.id, row)
        pkg.definitions.add(def.id)
        let ty = c.GetStructTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(ty)
        for (index in 0..fields.size) {
            def.AddField("field" + index.toString(), fields[index])
        }
        return ty
    }

    func Declare(name: String, sig: ArenaTypeRef): ArenaFunction {
        let fn = c.CreateFunction(sig, name, srcCodeIdentifier: name, packageName: pkg.name)
        fn.EnableAttr(Attribute.FOREIGN)
        return fn
    }

    func Entry(fn: ArenaFunction): CGBlock {
        let group = CGGroup(fn)
        let entry = group.Block()
        return entry
    }

    func RoundTrip(name: String, ty: ArenaTypeRef): Array<ArenaFunction> {
        let sig = Signature([ty], ty)
        let id = c.CreateFunction(sig, name)
        let param = id.Param(ty, INVALID_LOCATION)
        let entry = Entry(id)
        let ret = entry.Allocate(c.GetRefTy(ty), ty)
        ret.ReturnSlot()
        entry.Store(param, ret)
        entry.Exit()

        let caller = c.CreateFunction(c.GetFuncTy(ArrayList<ArenaTypeRef>([sig, ty]), c.GetUnitTy()), "call_" + name)
        let callback = caller.Param(sig, INVALID_LOCATION)
        let arg = caller.Param(ty, INVALID_LOCATION)
        let body = Entry(caller)
        let args = [arg]
        body.Apply(ty, id, args: args)
        body.Apply(ty, callback, args: args)
        body.Exit()
        return [id, caller]
    }

    func UnitFunction(name: String, sourceName: String, sig: ArenaTypeRef): ArenaFunction {
        let fn = c.CreateFunction(sig, name, srcCodeIdentifier: sourceName, packageName: pkg.name)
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
        let scalars: Array<(String, ArenaTypeRef, String, String)> = [
            ("bool", c.GetBoolTy(), "i1", "zeroext"),
            ("i8", c.GetInt8Ty(), "i8", "signext"), ("u8", c.GetUInt8Ty(), "i8", "zeroext"),
            ("i16", c.GetInt16Ty(), "i16", "signext"), ("u16", c.GetUInt16Ty(), "i16", "zeroext"),
            ("i32", c.GetInt32Ty(), "i32", ""), ("u32", c.GetUInt32Ty(), "i32", ""),
            ("i64", c.GetInt64Ty(), "i64", ""), ("u64", c.GetUInt64Ty(), "i64", ""),
            ("f32", c.GetFloat32Ty(), "float", ""), ("f64", c.GetFloat64Ty(), "double", ""),
            ("ptr", pointer, "ptr", "")
        ]
        let declarations = ArrayList<ArenaFunction>()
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
        let examples: Array<(String, ArenaTypeRef, ArenaTypeRef)> = [
            ("narrow", f.Record("Narrow", [c.GetInt8Ty()]), c.GetInt8Ty()),
            ("pointer", f.Record("Pointer", [pointer]), pointer),
            ("floating", floating, c.GetFloat64Ty()),
            ("nested", nested, c.GetFloat64Ty()),
            ("array", f.Record("ArrayLeaf", [c.GetVArrayTy(c.GetUInt16Ty(), 1u64)]), c.GetUInt16Ty())
        ]
        let declarations = ArrayList<ArenaFunction>()
        for ((name, record, _) in examples) {
            declarations.add(f.Declare("singleton_" + name, f.Signature([record], record)))
        }
        let module = f.Module()
        try {
            for (index in 0..examples.size) {
                let (_, _, scalar) = examples[index]
                let raw = module.GetOrInsertCGFunction(declarations[index]).GetRawFunction()
                let ty = module.GetArenaCGType(scalar).GetLLVMType()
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
        let records: Array<(String, ArenaTypeRef, UInt64)> = [
            ("pair", f.Record("Pair", [c.GetFloat32Ty(), c.GetFloat32Ty()]), 4u64),
            ("large", f.Record("Large", [c.GetInt64Ty(), c.GetInt64Ty(), c.GetInt64Ty()]), 8u64),
            ("aligned", f.Record("Aligned", [c.GetInt32Ty()], alignment: Some(16)), 16u64)
        ]
        let declarations = ArrayList<ArenaFunction>()
        for ((name, record, _) in records) {
            declarations.add(f.Declare("aggregate_" + name, f.Signature([empty, record, c.GetUInt16Ty()], record)))
        }
        let module = f.Module()
        try {
            for (index in 0..records.size) {
                let (_, record, alignment) = records[index]
                let raw = module.GetOrInsertCGFunction(declarations[index]).GetRawFunction()
                let layout = module.GetArenaCGType(record).GetLLVMType()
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
        let functions = ArrayList<ArenaFunction>()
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
    func overAlignedCRecordCallsAndSpillsMatchAppleAndLinuxABI(): Unit {
        for ((arch, os, expectedCall16, sysVByVal) in [
            (ArchType.AARCH64, OSType.DARWIN, "call i128 @rt16(i128 ", false),
            (ArchType.ARM64, OSType.IOS, "call i128 @rt16(i128 ", false),
            (ArchType.AARCH64, OSType.LINUX, "call i128 @rt16([2 x i64] ", false),
            (ArchType.X86_64, OSType.DARWIN, "call i64 @rt16(i64 ", true)]) {
            let f = WasmCABIFixture()
            let i32Ty = f.c.GetInt32Ty()
            let i64Ty = f.c.GetInt64Ty()
            let unitTy = f.c.GetUnitTy()
            let a16 = f.Record("Aligned16", [i32Ty, i32Ty], alignment: Some(16))
            let a32 = f.Record("Aligned32", [i32Ty, i32Ty], alignment: Some(32))
            let a64 = f.Record("Aligned64", [i32Ty, i32Ty], alignment: Some(64))

            let functions = ArrayList<ArenaFunction>()
            for ((name, ty) in [("rt16", a16), ("rt32", a32), ("rt64", a64)]) {
                for (fn in f.RoundTrip(name, ty)) { functions.add(fn) }
            }

            let spill16 = f.Declare("spill16",
                f.Signature([i64Ty, i64Ty, i64Ty, i64Ty, i64Ty, i64Ty, i64Ty, i64Ty, i32Ty, a16], unitTy))
            let spill32 = f.Declare("spill32",
                f.Signature([i64Ty, i64Ty, i64Ty, i64Ty, i64Ty, i64Ty, i64Ty, i64Ty, i32Ty, a32], unitTy))
            let spill64 = f.Declare("spill64",
                f.Signature([i64Ty, i64Ty, i64Ty, i64Ty, i64Ty, i64Ty, i64Ty, i64Ty, i32Ty, a64], unitTy))

            let spillCaller = f.c.CreateFunction(
                f.c.GetFuncTy(ArrayList<ArenaTypeRef>([a16, a32, a64]), unitTy), "call_spills")
            let p16 = spillCaller.Param(a16, INVALID_LOCATION)
            let p32 = spillCaller.Param(a32, INVALID_LOCATION)
            let p64 = spillCaller.Param(a64, INVALID_LOCATION)
            let body = f.Entry(spillCaller)
            let zero = body.Constant(i64Ty, 0u64)
            let odd = body.Constant(i32Ty, 9u64)
            body.Apply(unitTy, spill16, args: [zero, zero, zero, zero, zero, zero, zero, zero, odd, p16])
            body.Apply(unitTy, spill32, args: [zero, zero, zero, zero, zero, zero, zero, zero, odd, p32])
            body.Apply(unitTy, spill64, args: [zero, zero, zero, zero, zero, zero, zero, zero, odd, p64])
            body.Exit()
            functions.add(spillCaller)

            let module = f.Module(arch: arch, os: os)
            try {
                for (fn in functions) { EmitFunctionIR(module, fn) }
                let name16 = LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(module.GetArenaCGType(a16).GetLLVMType()) }).split(" = type")[0]
                let name32 = LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(module.GetArenaCGType(a32).GetLLVMType()) }).split(" = type")[0]
                let name64 = LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(module.GetArenaCGType(a64).GetLLVMType()) }).split(" = type")[0]
                let ir = VerifyWasmABIIR(module)
                @Expect(ir.contains(expectedCall16), true)
                let spill16Line = ir.split("\n").filter({ line => line.contains("call void @spill16(") }).toArray()
                @Expect(spill16Line.size, 1)
                let expectedSpill16Suffix = if (sysVByVal) {
                    "byval(${name16}) align 16 "
                } else if (arch == ArchType.AARCH64 && os == OSType.LINUX) {
                    ", i32 9, [2 x i64] "
                } else {
                    ", i32 noundef 9, i128 "
                }
                @Expect(spill16Line[0].contains(expectedSpill16Suffix), true)

                if (sysVByVal) {
                    @Expect(ir.contains("byval(${name32}) align 32"), true)
                    @Expect(ir.contains("byval(${name64}) align 64"), true)
                } else {
                    @Expect(ir.contains("alloca ${name32}, align 32"), true)
                    @Expect(ir.contains("alloca ${name64}, align 64"), true)
                    let copies32 = ir.split("\n").filter({ line =>
                        line.contains("arg.copy") && line.contains("= alloca ${name32}, align 32")
                    }).toArray()
                    let copies64 = ir.split("\n").filter({ line =>
                        line.contains("arg.copy") && line.contains("= alloca ${name64}, align 64")
                    }).toArray()
                    @Expect(copies32.size >= 3, true)
                    @Expect(copies64.size >= 3, true)
                }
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
                f.c.GetFuncTy(ArrayList<ArenaTypeRef>(), f.c.GetUnitTy()))
            let arena = FrozenPackage(f.pkg)
            ArenaCFFIFuncWrapper().RunOnPackage(arena)
            let publicEntry = f.c.FindFunction("@" + publicName)
            let privateEntry = f.c.FindFunction("@" + f.pkg.name + ":" + privateName)
            let module = f.Module(mode: mode, arch: arch)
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

    @TestCase
    func sysvExpandPairWidensLowEightbyteAndCoercesLoneBoolToI8(): Unit {
        let f = WasmCABIFixture()
        let c = f.c
        let i32 = c.GetInt32Ty()
        let i64 = c.GetInt64Ty()
        let f32 = c.GetFloat32Ty()
        let boolTy = c.GetBoolTy()

        let innerI32 = f.Record("AlignedI32", [i32], alignment: Some(8))
        let outerI32 = f.Record("OuterI32", [i32, innerI32])
        let innerF32 = f.Record("AlignedF32", [f32], alignment: Some(8))
        let outerF32 = f.Record("OuterF32", [f32, innerF32])
        let outerMix = f.Record("OuterMix", [i32, innerF32])
        let flag = f.Record("Flag", [boolTy])
        let pairBool = f.Record("PairBool", [i64, boolTy])

        let cases: Array<(String, ArenaTypeRef, Array<String>, String)> = [
            ("take_outer_i32", outerI32, ["i64", "i32"], "{ i64, i32 }"),
            ("take_outer_f32", outerF32, ["double", "float"], "{ double, float }"),
            ("take_outer_mix", outerMix, ["i64", "float"], "{ i64, float }"),
            ("take_flag", flag, ["i8"], "i8"),
            ("take_pair_bool", pairBool, ["i64", "i8"], "{ i64, i8 }")
        ]
        let functions = ArrayList<ArenaFunction>()
        let entries = ArrayList<ArenaFunction>()
        for ((name, ty, _, _) in cases) {
            let pair = f.RoundTrip(name, ty)
            entries.add(pair[0])
            for (fn in pair) { functions.add(fn) }
        }
        let module = f.Module(arch: ArchType.X86_64, os: OSType.LINUX)
        try {
            for (fn in functions) { EmitFunctionIR(module, fn) }
            for (index in 0..cases.size) {
                let (_, _, expectedParams, expectedRet) = cases[index]
                let raw = module.GetOrInsertCGFunction(entries[index]).GetRawFunction()
                @Assert(unsafe { LLVMCountParams(raw) }, UInt32(expectedParams.size))
                let retStr = LLVMConsumeMessage(unsafe {
                    LLVMPrintTypeToString(LLVMGetReturnType(LLVMGlobalGetValueType(raw)))
                })
                @Expect(retStr, expectedRet)
                for (p in 0..expectedParams.size) {
                    let argStr = LLVMConsumeMessage(unsafe {
                        LLVMPrintTypeToString(LLVMTypeOf(LLVMGetParam(raw, UInt32(p))))
                    })
                    @Expect(argStr, expectedParams[p])
                }
            }
            let _ = VerifyWasmABIIR(module)
        } finally { module.GetCGContext().GetCGPkgContext().Clear() }
    }
}
