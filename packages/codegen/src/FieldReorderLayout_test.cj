package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{ARENA_LOCAL, Attribute, ExprKind, INVALID_LOCATION}
import cjcj::option.{ArchType, GlobalOptions, OSType, OutputMode}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private class FieldReorderFixture {
    let decls = CGFixture("field_reorder")
    let part = SubCHIRPackage(1)
    let fields: Array<ArenaTypeRef>

    init() {
        fields = [decls.GetBoolTy(), decls.GetInt64Ty(), decls.GetBoolTy()]
    }

    func Record(name: String, members!: Option<Array<ArenaTypeRef>> = None,
        visibility!: Attribute = Attribute.PRIVATE, cStruct!: Bool = false, packed!: Bool = false,
        generic!: Bool = false, ffi!: Bool = false, alignment!: Option<Int64> = None): ArenaTypeRef {
        let def = decls.CreateStructDef(decls.pkg.name, name)
        def.EnableAttr(visibility)
        if (ffi) { def.EnableAttr(Attribute.OBJ_C_FOREIGN) }
        var row = def.row
        row.isCStruct = cStruct
        row.isPacked = packed
        if (let Some(value) <- alignment) {
            row.hasAlignment = true
            row.alignment = value
        }
        decls.pkg.typeArena.SetDefinition(def.id, row)
        let args = ArrayList<ArenaTypeRef>()
        if (generic) {
            let binder = decls.GetGenericTy(name + "_T", "T")
            args.add(binder)
            def.AddGenericTypeParam(binder)
            def.EnableAttr(Attribute.GENERIC)
        }
        let ty = decls.GetStructTy(def, args)
        def.SetType(ty)
        let types = members ?? fields
        for (i in 0..types.size) {
            let member = if (generic && i == types.size - 1) { args[0] } else { types[i] }
            def.AddField(["a", "b", "c", "d"][i], member)
        }
        part.AddCustomDef(def)
        return if (generic) { decls.GetStructTy(def, ArrayList<ArenaTypeRef>([decls.GetBoolTy()])) } else { ty }
    }

    func WithModule(test: (CGModule) -> Unit, reflection!: Bool = false, debug!: Bool = false,
        output!: OutputMode = OutputMode.EXECUTABLE, incremental!: Bool = false,
        arch!: ArchType = ArchType.X86_64): Unit {
        let options = GlobalOptions()
        options.target.arch = arch
        options.target.os = if (arch == ArchType.WASM32) { OSType.WASI } else { OSType.LINUX }
        options.disableReflection = !reflection
        options.enableCompileDebug = debug
        options.enIncrementalCompilation = incremental
        options.outputMode = output
        let context = TestCodeGenContext(FrozenPackage(decls.pkg), options, false, DiagnosticEngine())
        let module = CGModule(part, context)
        try { test(module) } finally {
            module.Clear()
            context.Clear()
        }
    }

    func FieldRoundTrip(ty: ArenaTypeRef): ArenaFunction {
        let boolTy = fields[0]
        let wordTy = fields[1]
        let signature = decls.GetFuncTy(ArrayList<ArenaTypeRef>(), wordTy)
        let fn = decls.CreateFunction(signature, "field_round_trip", packageName: decls.pkg.name)
        let block = CGGroup(fn).Block()
        let ret = block.Allocate(decls.GetRefTy(wordTy), wordTy)
        ret.ReturnSlot()
        let slot = block.Allocate(decls.GetRefTy(ty), ty)
        let _ = block.Store(block.Tuple(ty, [block.BoolConstant(true), block.Constant(wordTy, 77u64),
            block.BoolConstant(false)]), slot)
        let newValues = [block.BoolConstant(false), block.Constant(wordTy, 888u64), block.BoolConstant(true)]
        for (i in 0..fields.size) {
            let _ = block.StoreElementRef(newValues[i], slot, ArrayList<UInt64>([UInt64(i)]))
        }
        for (i in 0..fields.size) {
            let address = block.GetElementRef(decls.GetRefTy(fields[i]), slot, ArrayList<UInt64>([UInt64(i)]))
            let loaded = block.Load(fields[i], address)
            if (fields[i].id == boolTy.id) {
                let _ = block.Store(loaded, block.Allocate(decls.GetRefTy(boolTy), boolTy))
            } else {
                let _ = block.Store(loaded, ret)
            }
        }
        block.Exit()
        part.AddFunction(fn)
        return fn
    }

    func OptionType(name: String, payload: ArenaTypeRef): ArenaTypeRef {
        let def = decls.CreateEnumDef(decls.pkg.name, name)
        def.EnableAttr(Attribute.PRIVATE)
        let ty = decls.GetEnumTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(ty)
        def.AddCtor("Value", ArrayList<ArenaTypeRef>([payload]))
        def.AddCtor("Empty", ArrayList<ArenaTypeRef>())
        part.AddCustomDef(def)
        return ty
    }
}

@Test
class FieldReorderLayoutTest {
    private func CheckLayout(module: CGModule, ty: ArenaTypeRef, size: Int64, physical: Array<UInt32>,
        offsets: Array<UInt64>): Unit {
        let cgTy = module.GetArenaCGType(ty)
        @Expect(cgTy.GetSize(), Some(size))
        for (i in 0..physical.size) {
            let logical = UInt32(i)
            @Expect(cgTy.layout.PhysicalFieldIndex(logical), physical[i])
            @Expect(cgTy.layout.LogicalFieldIndex(physical[i]), logical)
            @Expect(module.GetOffsetOfElement(cgTy.GetLLVMType(), physical[i]), offsets[i])
        }
    }

    @TestCase
    func onlySmallerLocalRecordsReorder(): Unit {
        let f = FieldReorderFixture()
        let padded = f.Record("Padded")
        let internalRecord = f.Record("Internal", visibility: Attribute.INTERNAL)
        let cRecord = f.Record("ForeignC", cStruct: true)
        let publicRecord = f.Record("Public", visibility: Attribute.PUBLIC)
        let ffiRecord = f.Record("Foreign", ffi: true)
        let genericRecord = f.Record("Generic", generic: true)
        let alreadySorted = f.Record("Compact", members: [f.fields[1], f.fields[0], f.fields[2]])
        let sameSize = f.Record("SameSize", members: [f.fields[0], f.fields[2], f.fields[1]])
        f.WithModule({ module =>
            for (ty in [padded, internalRecord]) {
                CheckLayout(module, ty, 16, [1u32, 0u32, 2u32], [8u64, 0u64, 9u64])
            }
            for (ty in [cRecord, publicRecord, ffiRecord, genericRecord]) {
                CheckLayout(module, ty, 24, [0u32, 1u32, 2u32], [0u64, 8u64, 16u64])
            }
            CheckLayout(module, alreadySorted, 16, [0u32, 1u32, 2u32], [0u64, 8u64, 9u64])
            CheckLayout(module, sameSize, 16, [0u32, 1u32, 2u32], [0u64, 1u64, 8u64])
        })
        let checkUnchanged = { module: CGModule =>
            CheckLayout(module, padded, 24, [0u32, 1u32, 2u32], [0u64, 8u64, 16u64])
        }
        f.WithModule(checkUnchanged, reflection: true)
        f.WithModule(checkUnchanged, output: OutputMode.STATIC_LIB)
        f.WithModule(checkUnchanged, incremental: true)
    }

    private func FieldAddresses(fn: LLVMValueRef, prefix: String): Array<LLVMValueRef> {
        let addresses = ArrayList<LLVMValueRef>()
        var block = unsafe { LLVMGetFirstBasicBlock(fn) }
        while (!block.isNull()) {
            var inst = unsafe { LLVMGetFirstInstruction(block) }
            while (!inst.isNull()) {
                if (!unsafe { LLVMIsAGetElementPtrInst(inst) }.isNull() &&
                    FieldAddressName(inst).startsWith(prefix)) {
                    addresses.add(inst)
                }
                inst = unsafe { LLVMGetNextInstruction(inst) }
            }
            block = unsafe { LLVMGetNextBasicBlock(block) }
        }
        return addresses.toArray()
    }

    private func FieldAddressName(address: LLVMValueRef): String {
        LLVMCStringToString(unsafe { LLVMGetValueName(address) }).getOrThrow()
    }

    @TestCase
    func constructionLoadsAndStoresUsePhysicalIndices(): Unit {
        let f = FieldReorderFixture()
        let fn = f.FieldRoundTrip(f.Record("Padded"))
        f.WithModule({ module =>
            let raw = EmitFunctionIR(module, fn).getOrThrow().GetRawFunction()
            @Assert(module.Verify())
            let ir = LLVMConsumeMessage(unsafe { LLVMPrintValueToString(raw) })
            let lines = ir.split("\n")
            let writes = FieldAddresses(raw, "store.elem.addr")
            let reads = FieldAddresses(raw, "gep")
            let construction = FieldAddresses(raw, "struct.field")
            @Assert(writes.size, 3)
            @Assert(reads.size, 3)
            @Assert(construction.size, 3)
            let physical = [1u64, 0u64, 2u64]
            let types = ["i1", "i64", "i1"]
            let original = ["true", "77", "false"]
            let assigned = ["false", "888", "true"]
            for (i in 0..physical.size) {
                for (gep in [construction[i], writes[i], reads[i]]) {
                    @Expect(unsafe { LLVMConstIntGetZExtValue(LLVMGetOperand(gep, 2u32)) }, physical[i])
                }
                let initializer = "store " + types[i] + " " + original[i] + ", ptr %" + FieldAddressName(construction[i]) + ","
                let write = "store " + types[i] + " " + assigned[i] + ", ptr %" + FieldAddressName(writes[i]) + ","
                let read = "load " + types[i] + ", ptr %" + FieldAddressName(reads[i]) + ","
                @Expect(lines.any({ line => line.contains(initializer) }))
                @Expect(lines.any({ line => line.contains(write) }))
                @Expect(lines.any({ line => line.contains(read) }))
            }
        })
    }

    @TestCase
    func nestedSsaFieldExtractionUsesEachStructLayout(): Unit {
        let f = FieldReorderFixture()
        let inner = f.Record("Inner")
        let outer = f.Record("Outer", members: [f.fields[0], inner, f.fields[2]])
        let word = f.fields[1]
        let fn = f.decls.CreateFunction(f.decls.GetFuncTy(ArrayList<ArenaTypeRef>([outer]), word),
            "read_nested", packageName: f.decls.pkg.name)
        let input = fn.Param(outer, INVALID_LOCATION)
        let block = CGGroup(fn).Block()
        let body = block.group.body
        let result = body.CreateValue(ARENA_LOCAL, word.id)
        let field = body.AppendExpr(block.id, ExprKind.FIELD, [input.value], result: result, payload: [1u64, 1u64])
        block.Exit()
        f.part.AddFunction(fn)
        f.WithModule({ module =>
            // Supply an LLVM SSA aggregate to exercise FIELD's extractvalue path.
            let outerCG = module.GetArenaCGType(outer)
            let wordCG = module.GetArenaCGType(word)
            let signature = ArenaCGType.GetCodeGenFunctionType(module.GetLLVMContext(), wordCG.GetLLVMType(),
                ArrayList<LLVMTypeRef>([outerCG.GetLLVMType()]))
            let raw = module.GetOrInsertFunction("read_nested", signature)
            try (ir = IRBuilder2(module)) {
                ir.SetInsertPoint(ir.CreateEntryBasicBlock(raw, "entry"))
                module.WithArenaBody(fn, module.GetFrozenBody(fn).getOrThrow(), { state =>
                    module.SetOrUpdateMappedCGValue(state.ParameterAt(0), CGValue(unsafe { LLVMGetParam(raw, 0u32) },
                        outerCG))
                    let value = GenerateFieldExpression(ir, state.ExpressionAt(field))
                    @Assert(unsafe { LLVMTypeOf(value) }.toUIntNative(), wordCG.GetLLVMType().toUIntNative())
                    let _ = ir.CreateRet(value)
                })
            }
            @Assert(module.Verify())
            let text = LLVMConsumeMessage(unsafe { LLVMPrintValueToString(raw) })
            let extracts = text.split("\n").filter({ line => line.contains(" = extractvalue ") }).toArray()
            @Assert(extracts.size, 2)
            for (extract in extracts) { @Expect(extract.endsWith(", 0")) }
        })
    }

    private func CheckOffsets(ti: LLVMValueRef, size: UInt64, offsets: String): Unit {
        let initializer = unsafe { LLVMGetInitializer(ti) }
        let sizeValue = unsafe { LLVMGetOperand(initializer, UInt32(TypeInfoLayout.instanceSizeIndex)) }
        @Expect(unsafe { LLVMConstIntGetZExtValue(sizeValue) }, size)
        let table = unsafe { LLVMGetOperand(initializer, UInt32(TypeInfoLayout.fieldOffsetsIndex)) }
        @Expect(LLVMConsumeMessage(unsafe { LLVMPrintValueToString(table) }).contains(offsets))
    }

    private func CheckBitmap(ti: LLVMValueRef, bits: UInt64): Unit {
        let initializer = unsafe { LLVMGetInitializer(ti) }
        let bitmap = unsafe { LLVMGetOperand(initializer, UInt32(TypeInfoLayout.gctibIndex)) }
        @Assert(!unsafe { LLVMIsAConstantExpr(bitmap) }.isNull())
        @Expect(unsafe { LLVMConstIntGetZExtValue(LLVMGetOperand(bitmap, 0u32)) }, (1u64 << 63) | bits)
    }

    @TestCase
    func wasmReflectionDescribesFourByteReferenceFields(): Unit {
        let f = FieldReorderFixture()
        let ref = f.decls.GetRefTy(f.decls.GetRawArrayTy(f.decls.GetInt64Ty()))
        let record = f.Record("Pair", members: [ref, f.decls.GetIntNativeTy()], visibility: Attribute.PUBLIC)
        f.WithModule({ module =>
            let ti = module.GetArenaCGType(record).GetTypeInfo()
            module.GenTypeInfo()
            GenerateReflectionMetadata(module, f.part)
            CheckOffsets(ti, 8, "[i32 0, i32 4]")
            let reflect = LLVMGetGlobalMetadata(module.GetLLVMContext(), ti, "Reflection").getOrThrow()
            let fields = LLVMGetMDNodeOperands(LLVMGetMDNodeOperands(reflect)[2])
            @Assert(fields.size, 2)
            for (i in 0..fields.size) {
                let descriptor = LLVMGetMDNodeOperands(fields[i])
                @Expect(unsafe { LLVMConstIntGetZExtValue(descriptor[0]) }, UInt64(i))
                @Expect(LLVMGetMDStringValue(descriptor[1]).getOrThrow(), ["a", "b"][i])
            }
            @Assert(module.Verify())
        }, reflection: true, arch: ArchType.WASM32)
    }

    @TestCase
    func typeInfoOffsetsAndBackendBitmapDescribePhysicalStorage(): Unit {
        let f = FieldReorderFixture()
        let padded = f.Record("Padded")
        let ref = f.decls.GetRefTy(f.decls.GetRawArrayTy(f.fields[1]))
        let traced = f.Record("Traced", members: f.fields.concat([ref]))
        f.WithModule({ module =>
            let paddedTI = module.GetArenaCGType(padded).GetTypeInfo()
            let tracedTI = module.GetArenaCGType(traced).GetTypeInfo()
            module.GenTypeInfo()
            CheckOffsets(paddedTI, 16, "[i32 0, i32 8, i32 9]")
            let fieldTypes = unsafe { LLVMGetOperand(LLVMGetInitializer(paddedTI), UInt32(TypeInfoLayout.fieldsIndex)) }
            @Expect(LLVMConsumeMessage(unsafe { LLVMPrintValueToString(fieldTypes) })
                .contains("[ptr @Int64.ti, ptr @Bool.ti, ptr @Bool.ti]"))
            CheckOffsets(tracedTI, 24, "[i32 0, i32 8, i32 16, i32 17]")
            let llvm = module.GetLLVMModule().getOrThrow()
            GenerateReflectionMetadata(module, f.part)
            let reflect = LLVMGetGlobalMetadata(module.GetLLVMContext(), paddedTI, "Reflection").getOrThrow()
            let names = ["b", "a", "c"]
            let fields = LLVMGetMDNodeOperands(LLVMGetMDNodeOperands(reflect)[1])
            @Assert(fields.size, names.size)
            for (i in 0..fields.size) {
                let descriptor = LLVMGetMDNodeOperands(fields[i])
                @Expect(unsafe { LLVMConstIntGetZExtValue(descriptor[0]) }, UInt64(i))
                @Expect(LLVMGetMDStringValue(descriptor[1]).getOrThrow(), names[i])
            }
            @Assert(RunLLVMPasses(llvm, "cj-ir-verifier,cj-fill-metadata").ok)
            CheckOffsets(paddedTI, 16, "[i32 0, i32 8, i32 9]")
            CheckOffsets(tracedTI, 24, "[i32 0, i32 8, i32 16, i32 17]")
            CheckBitmap(paddedTI, 0u64)
            CheckBitmap(tracedTI, 1u64 << 1)
        })
    }

    @TestCase
    func optionNicheKeepsItsReferenceAtOffsetZero(): Unit {
        let f = FieldReorderFixture()
        let ref = f.decls.GetRefTy(f.decls.GetRawArrayTy(f.fields[1]))
        let payload = f.Record("NichePayload", members: [ref].concat(f.fields))
        let option = f.OptionType("MaybePayload", payload)
        let aligned = f.Record("Aligned", members: [f.fields[1]], cStruct: true, alignment: 16i64)
        let pinned = f.Record("PinnedNiche", members: [ref, f.fields[0], aligned, f.fields[2]])
        let pinnedOption = f.OptionType("MaybePinnedNiche", pinned)
        f.WithModule({ module =>
            CheckLayout(module, payload, 24, [0u32, 2u32, 1u32, 3u32], [0u64, 16u64, 8u64, 17u64])
            let enumLayout = module.GetArenaCGType(option)
            @Expect(enumLayout.IsOptionLikeStructNiche())
            @Expect(enumLayout.GetSize(), Some(24i64))
            @Expect(enumLayout.GetLLVMType().toUIntNative(), module.GetArenaCGType(payload).GetLLVMType().toUIntNative())
            CheckLayout(module, pinned, 48, [0u32, 1u32, 2u32, 3u32], [0u64, 8u64, 16u64, 32u64])
            @Expect(module.GetArenaCGType(pinnedOption).IsOptionLikeStructNiche())
        })
    }

    @TestCase
    func debugMembersRespectPackingAndTupleFieldAlignment(): Unit {
        let f = FieldReorderFixture()
        let packed = f.Record("Packed", members: [f.fields[0], f.fields[1]], cStruct: true, packed: true)
        let tuple = f.decls.GetTupleTy(ArrayList<ArenaTypeRef>([f.fields[0], f.fields[1]]))
        let globals = [("record", packed), ("pair", tuple)].map({ pair =>
            f.decls.CreateGlobalVar(f.decls.GetRefTy(pair[1]), pair[0], srcCodeIdentifier: pair[0])
        })
        f.WithModule({ module =>
            for (global in globals) { module.GetDIBuilder().getOrThrow().CreateGlobalVar(global) }
            module.FinalizeDebugInfo()
            @Assert(module.Verify())
            let lines = module.GetLLVMModule().getOrThrow().PrintToString().split("\n")
            let member = { name: String =>
                lines.filter({ line => line.contains("DW_TAG_member, name: \"" + name + "\"") }).toArray()[0]
            }
            @Expect(member("b").contains("align: 8, offset: 8"))
            @Expect(member("_0").contains("align: 8"))
            @Expect(member("_1").contains("align: 64, offset: 64"))
        }, debug: true)
    }

    @TestCase
    func debugMembersUseLogicalNamesAndPhysicalOffsets(): Unit {
        let f = FieldReorderFixture()
        let padded = f.Record("Padded")
        let global = f.decls.CreateGlobalVar(f.decls.GetRefTy(padded), "record", srcCodeIdentifier: "record")
        f.WithModule({ module =>
            module.GetDIBuilder().getOrThrow().CreateGlobalVar(global)
            module.FinalizeDebugInfo()
            @Assert(module.Verify())
            let lines = module.GetLLVMModule().getOrThrow().PrintToString().split("\n")
            let member = { name: String =>
                lines.filter({ line => line.contains("DW_TAG_member, name: \"" + name + "\"") }).toArray()[0]
            }
            @Expect(lines.any({ line => line.contains("DW_TAG_structure_type") && line.contains("Padded") &&
                line.contains("size: 128, align: 64") }))
            @Expect(member("a").contains("align: 8"))
            @Expect(member("b").contains("align: 64"))
            @Expect(member("a").contains("offset: 64"))
            @Expect(member("b").contains("size: 64") && !member("b").contains("offset:"))
            @Expect(member("c").contains("offset: 72"))
        }, debug: true)
    }
}
