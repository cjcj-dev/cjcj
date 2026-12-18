package cjcj::codegen

import cjcj::basic.DiagnosticEngine
import cjcj::chir.{ARENA_LOCAL, Attribute, ExprKind, INVALID_LOCATION}
import cjcj::option.{ArchType, GlobalOptions, OptimizationLevel, OutputMode}
import std.collection.ArrayList
import std.unittest.*
import std.unittest.testmacro.*

private class NicheFixture {
    let decls = CGFixture("niche_test")
    let part = SubCHIRPackage(1)

    func Record(name: String, fields: Array<ArenaTypeRef>, cStruct!: Bool = false,
        publicType!: Bool = false): ArenaTypeRef {
        let def = decls.CreateStructDef(decls.pkg.name, name)
        let ty = decls.GetStructTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(ty)
        if (publicType) { def.EnableAttr(Attribute.PUBLIC) }
        for (i in 0..fields.size) { def.AddField("field${i}", fields[i]) }
        if (cStruct) {
            var row = def.row
            row.isCStruct = true
            decls.pkg.typeArena.SetDefinition(def.id, row)
        }
        part.AddCustomDef(def)
        return ty
    }

    func ClassRef(): ArenaTypeRef {
        let def = decls.CreateClassDef(decls.pkg.name, "Object")
        let ty = decls.GetClassTy(def, ArrayList<ArenaTypeRef>())
        def.SetType(ty)
        part.AddCustomDef(def)
        return decls.GetRefTy(ty)
    }

    func RawArrayRef(): ArenaTypeRef {
        return decls.GetRefTy(decls.GetRawArrayTy(decls.GetInt64Ty()))
    }

    func OptionType(name: String, payload: ArenaTypeRef, emptyFirst!: Bool = false, privateType!: Bool = true,
        generic!: Bool = false, internalType!: Bool = false): ArenaTypeRef {
        let def = decls.CreateEnumDef(decls.pkg.name, name)
        let args = ArrayList<ArenaTypeRef>()
        if (generic) {
            let binder = decls.GetGenericTy("T")
            args.add(binder)
            def.AddGenericTypeParam(binder)
            def.EnableAttr(Attribute.GENERIC)
        }
        let ty = decls.GetEnumTy(def, args)
        def.SetType(ty)
        def.EnableAttr(if (internalType) { Attribute.INTERNAL } else if (privateType) { Attribute.PRIVATE } else {
            Attribute.PUBLIC
        })
        let associated = ArrayList<ArenaTypeRef>([if (generic) { args[0] } else { payload }])
        let empty = ArrayList<ArenaTypeRef>()
        if (emptyFirst) {
            def.AddCtor("Empty", empty)
            def.AddCtor("Value", associated)
        } else {
            def.AddCtor("Value", associated)
            def.AddCtor("Empty", empty)
        }
        part.AddCustomDef(def)
        return if (generic) { decls.GetEnumTy(def, ArrayList<ArenaTypeRef>([payload])) } else { ty }
    }

    func Module(reflection!: Bool = false, output!: OutputMode = OutputMode.EXECUTABLE,
        exportForTest!: Bool = false): CGModule {
        let options = GlobalOptions()
        options.exportForTest = exportForTest
        options.target.arch = ArchType.X86_64
        options.disableReflection = !reflection
        options.outputMode = output
        options.optimizationLevel = OptimizationLevel.O0
        return CGModule(part, TestCodeGenContext(FrozenPackage(decls.pkg), options, false, DiagnosticEngine()))
    }

    func HeapRoundTrip(ty: ArenaTypeRef): ArenaFunction {
        let holder = decls.CreateClassDef(decls.pkg.name, "Holder")
        let holderTy = decls.GetClassTy(holder, ArrayList<ArenaTypeRef>())
        holder.SetType(holderTy)
        holder.AddField("value", ty)
        part.AddCustomDef(holder)
        let holderRef = decls.GetRefTy(holderTy)
        let fn = decls.CreateFunction(decls.GetFuncTy(ArrayList<ArenaTypeRef>([holderRef, ty]), decls.GetBoolTy()),
            "heap_round_trip", packageName: decls.pkg.name)
        let owner = fn.Param(holderRef, INVALID_LOCATION)
        let value = fn.Param(ty, INVALID_LOCATION)
        let entry = CGGroup(fn).Block()
        let ret = entry.Allocate(decls.GetRefTy(decls.GetBoolTy()), decls.GetBoolTy())
        ret.ReturnSlot()
        let field = entry.GetElementRef(decls.GetRefTy(ty), owner, ArrayList<UInt64>([0u64]))
        entry.Store(value, field)
        let tagAddress = entry.GetElementRef(decls.GetRefTy(decls.GetBoolTy()), field, ArrayList<UInt64>([0u64]))
        entry.Store(entry.Load(decls.GetBoolTy(), tagAddress), ret)
        entry.Exit()
        part.AddFunction(fn)
        return fn
    }

    func Constructor(name: String, ty: ArenaTypeRef, argument: Option<ArenaTypeRef>, tag: Bool): ArenaFunction {
        let args = ArrayList<ArenaTypeRef>()
        if (let Some(arg) <- argument) { args.add(arg) }
        let fn = decls.CreateFunction(decls.GetFuncTy(args, ty), name, packageName: decls.pkg.name)
        let param = argument.map({ arg => fn.Param(arg, INVALID_LOCATION) })
        let entry = CGGroup(fn).Block()
        let ret = entry.Allocate(decls.GetRefTy(ty), ty)
        ret.ReturnSlot()
        let operands = ArrayList<CGOperand>([entry.BoolConstant(tag)])
        if (let Some(value) <- param) { operands.add(value) }
        entry.Store(entry.Tuple(ty, operands.toArray()), ret)
        entry.Exit()
        part.AddFunction(fn)
        return fn
    }

    func Reader(name: String, ty: ArenaTypeRef, associated!: Option<ArenaTypeRef> = None): ArenaFunction {
        let resultTy = associated ?? decls.GetBoolTy()
        let fn = decls.CreateFunction(decls.GetFuncTy(ArrayList<ArenaTypeRef>([ty]), resultTy), name,
            packageName: decls.pkg.name)
        let param = fn.Param(ty, INVALID_LOCATION)
        let entry = CGGroup(fn).Block()
        let ret = entry.Allocate(decls.GetRefTy(resultTy), resultTy)
        ret.ReturnSlot()
        let body = entry.group.body
        let value = body.CreateValue(ARENA_LOCAL, resultTy.id)
        var base = param.value
        var index = 0u64
        if (let Some(arg) <- associated) {
            let caseTy = decls.GetTupleTy(ArrayList<ArenaTypeRef>([decls.GetBoolTy(), arg]))
            base = body.CreateValue(ARENA_LOCAL, caseTy.id)
            body.AppendExpr(entry.id, ExprKind.CLASS_STATIC_CAST, [param.value], result: base)
            index = 1u64
        }
        body.AppendExpr(entry.id, ExprKind.FIELD, [base], result: value, payload: [index])
        entry.Store(CGOperand(body, value), ret)
        entry.Exit()
        part.AddFunction(fn)
        return fn
    }
}

@Test
class OptionNicheLayoutTest {
    private func FunctionIR(module: CGModule, fn: ArenaFunction): String {
        let raw = EmitFunctionIR(module, fn).getOrThrow().GetRawFunction()
        return LLVMConsumeMessage(unsafe { LLVMPrintValueToString(raw) })
    }

    private func CheckNiche(module: CGModule, ty: ArenaTypeRef, payload: ArenaTypeRef): Unit {
        let layout = module.GetArenaCGType(ty)
        let record = module.GetArenaCGType(payload)
        @Assert(layout.IsOptionLikeStructNiche())
        @Expect(layout.GetSize(), record.GetSize())
        @Expect(layout.GetAlign(), record.GetAlign())
        @Expect(layout.GetLLVMType().toUIntNative(), record.GetLLVMType().toUIntNative())
        // The pinned backend derives the TypeInfo bitmap from this LLVM type.
        let info = layout.GetTypeInfo()
        module.GenTypeInfo()
        let infos = ArrayList<LLVMValueRef>([info])
        for (i in 0..2) {
            EnumCtorTIOrTTGenerator(module, ty, i).Emit()
            infos.add(module.GetOrCreateEnumCtorTIOrTT(ty, i))
        }
        for (ti in infos) {
            let gcType = LLVMGetGlobalMetadata(module.GetLLVMContext(), ti, GC_TYPE_META_NAME).getOrThrow()
            @Expect(LLVMGetLayoutMetadataType(gcType).getOrThrow().toUIntNative(), record.GetLayoutType().toUIntNative())
            let values = unsafe { LLVMGetInitializer(ti) }
            let offsets = unsafe { LLVMGetOperand(values, UInt32(TypeInfoLayout.fieldOffsetsIndex)) }
            let text = LLVMConsumeMessage(unsafe { LLVMPrintValueToString(offsets) })
            @Expect(text.contains("[2 x i32] zeroinitializer"))
        }
    }

    @TestCase
    func classNicheAndIdentityConstruction(): Unit {
        let f = NicheFixture()
        let payload = f.Record("ClassRecord", [f.ClassRef(), f.decls.GetInt64Ty()])
        let ty = f.OptionType("MaybeClassRecord", payload)
        let none = f.Constructor("none_class", ty, None, true)
        let some = f.Constructor("some_class", ty, payload, false)
        let tag = f.Reader("tag_class", ty)
        let associated = f.Reader("payload_class", ty, associated: payload)
        let module = f.Module()
        try {
            CheckNiche(module, ty, payload)
            @Expect(module.GetArenaCGType(ty).GetSize(), Some(16i64))
            let llvmType = module.GetArenaCGType(payload).GetLLVMType()
            let payloadName = LLVMConsumeMessage(unsafe { LLVMPrintTypeToString(llvmType) }).split(" = type")[0]
            let noneIR = FunctionIR(module, none)
            @Expect(noneIR.contains("store " + payloadName + " zeroinitializer"))
            let someIR = FunctionIR(module, some)
            let associatedIR = FunctionIR(module, associated)
            for (ir in [someIR, associatedIR]) {
                @Expect(ir.contains("sret(" + payloadName + ")"))
                @Expect(ir.contains("typed.copy.src.field"))
                @Expect(!ir.contains("enum.val") && !ir.contains("enum.some") && !ir.contains("store i1"))
            }
            @Expect(FunctionIR(module, tag).contains("icmp eq ptr addrspace(1) %enum.niche, null"))
            @Assert(module.Verify())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func recursiveRawArrayNicheAndReverseTag(): Unit {
        let f = NicheFixture()
        let word = f.decls.GetInt64Ty()
        let inner = f.Record("StringShape", [f.RawArrayRef(), f.decls.GetInt32Ty(), f.decls.GetInt32Ty()])
        let array = f.Record("ArrayShape", [f.RawArrayRef(), word, word])
        let outer = f.Record("NestedArrayShape", [inner, word])
        let stringOption = f.OptionType("MaybeStringShape", inner)
        let arrayOption = f.OptionType("MaybeArrayShape", array)
        let nestedOption = f.OptionType("MaybeNestedArray", outer, emptyFirst: true)
        let tag = f.Reader("tag_array", nestedOption)
        let module = f.Module()
        try {
            CheckNiche(module, stringOption, inner)
            CheckNiche(module, arrayOption, array)
            CheckNiche(module, nestedOption, outer)
            @Expect(module.GetArenaCGType(stringOption).GetSize(), Some(16i64))
            @Expect(module.GetArenaCGType(arrayOption).GetSize(), Some(24i64))
            @Expect(module.GetArenaCGType(nestedOption).GetSize(), Some(24i64))
            @Expect(FunctionIR(module, tag).contains("icmp ne ptr addrspace(1) %enum.niche, null"))
            @Assert(module.Verify())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func managedCopiesUseAggregateBarriers(): Unit {
        let f = NicheFixture()
        let payload = f.Record("ClassRecord", [f.ClassRef(), f.decls.GetInt64Ty()])
        let ty = f.OptionType("MaybeClassRecord", payload)
        let fn = f.HeapRoundTrip(ty)
        let module = f.Module()
        try {
            @Assert(module.GetArenaCGType(ty).IsOptionLikeStructNiche())
            let ir = FunctionIR(module, fn)
            @Expect(ir.contains("@llvm.cj.gcwrite.struct."))
            @Expect(ir.contains("@llvm.cj.gcread.struct."))
            @Expect(ir.contains("!untrusted_ref"))
            @Expect(ir.contains("icmp eq ptr addrspace(1) %enum.niche, null"))
            @Assert(module.Verify())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
    }

    @TestCase
    func nullablePrimitiveInteropAndSharedLayoutsKeepTags(): Unit {
        let f = NicheFixture()
        let word = f.decls.GetInt64Ty()
        let refTy = f.ClassRef()
        let nullable = f.OptionType("MaybeRef", refTy)
        let primitive = f.Record("PrimitiveOnly", [word])
        let nullableRecord = f.Record("Nullable", [nullable])
        let cRecord = f.Record("CRecord", [refTy], cStruct: true)
        let nonzeroOffset = f.Record("NonzeroOffset", [word, refTy])
        let sharedPayload = f.Record("SharedPayload", [refTy])
        let controls = [f.OptionType("MaybeWord", word), f.OptionType("MaybePrimitive", primitive),
            f.OptionType("MaybeNullable", nullableRecord), f.OptionType("MaybeC", cRecord),
            f.OptionType("MaybeNonzero", nonzeroOffset),
            f.OptionType("PublicMaybe", sharedPayload, privateType: false),
            f.OptionType("GenericMaybe", sharedPayload, generic: true)]
        let reflectionControl = f.OptionType("MaybeReflected", sharedPayload)
        let module = f.Module()
        try {
            @Assert(module.GetArenaCGType(nullable).IsOptionLikeRef())
            for (ty in controls) {
                let layout = module.GetArenaCGType(ty)
                @Expect(layout.IsOptionLikeNonRef())
                @Expect(unsafe { LLVMCountStructElementTypes(layout.GetLLVMType()) }, 2u32)
                @Expect(unsafe { LLVMGetIntTypeWidth(LLVMStructGetTypeAtIndex(layout.GetLLVMType(), 0u32)) }, 1u32)
            }
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
        for (shared in [f.Module(reflection: true), f.Module(output: OutputMode.STATIC_LIB)]) {
            try {
                @Expect(shared.GetArenaCGType(reflectionControl).IsOptionLikeNonRef())
            } finally {
                shared.Clear()
                shared.GetCGContext().GetCGPkgContext().Clear()
            }
        }
    }
    @TestCase
    func internalEnumsOverPublicStringAndArrayShapesUseNiche(): Unit {
        let f = NicheFixture()
        let word = f.decls.GetInt64Ty()
        // Public payload structs shaped like std.core.String and Array<Int64>.
        let stringShape = f.Record("PublicStringShape", [f.RawArrayRef(), f.decls.GetInt32Ty(), f.decls.GetInt32Ty()],
            publicType: true)
        let arrayShape = f.Record("PublicArrayShape", [f.RawArrayRef(), word, word], publicType: true)
        let classShape = f.Record("PublicClassShape", [f.ClassRef(), word], publicType: true)
        let stringOption = f.OptionType("InternalMaybeString", stringShape, internalType: true)
        let arrayOption = f.OptionType("InternalMaybeArray", arrayShape, internalType: true, emptyFirst: true)
        let classOption = f.OptionType("InternalMaybeClass", classShape, internalType: true)
        let tag = f.Reader("tag_internal_array", arrayOption)
        let module = f.Module()
        try {
            CheckNiche(module, stringOption, stringShape)
            CheckNiche(module, arrayOption, arrayShape)
            CheckNiche(module, classOption, classShape)
            @Expect(module.GetArenaCGType(stringOption).GetSize(), Some(16i64))
            @Expect(module.GetArenaCGType(arrayOption).GetSize(), Some(24i64))
            @Expect(module.GetArenaCGType(classOption).GetSize(), Some(16i64))
            @Expect(FunctionIR(module, tag).contains("icmp ne ptr addrspace(1) %enum.niche, null"))
            @Assert(module.Verify())
        } finally {
            module.Clear()
            module.GetCGContext().GetCGPkgContext().Clear()
        }
        // Internal enums can be seen by test packages built with --export-for-test,
        // and shared or reflective builds keep the tagged ABI.
        for (shared in [f.Module(exportForTest: true), f.Module(reflection: true),
            f.Module(output: OutputMode.STATIC_LIB)]) {
            try {
                for (ty in [stringOption, arrayOption]) {
                    let layout = shared.GetArenaCGType(ty)
                    @Expect(layout.IsOptionLikeNonRef())
                    @Expect(unsafe { LLVMCountStructElementTypes(layout.GetLLVMType()) }, 2u32)
                }
            } finally {
                shared.Clear()
                shared.GetCGContext().GetCGPkgContext().Clear()
            }
        }
    }
}
