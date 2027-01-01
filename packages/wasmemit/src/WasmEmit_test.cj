package cjcj::wasmemit

import cjcj::chir.*
import std.collection.*
import std.env.getTempDirectory
import std.unittest.*
import std.unittest.testmacro.*
import std.fs.*
import std.process.executeWithOutput

private func BuildRuntimeProbe(): Array<UInt8> {
    let mod = WasmModuleBuilder()
    let rt = WasmRuntime(mod)
    mod.addExport("runeToString", WASM_EXPORT_FUNC, rt.fnRuneToStr)
    mod.addExport("floatToString", WASM_EXPORT_FUNC, rt.fnF64ToStr)
    mod.addExport("alloc", WASM_EXPORT_FUNC, rt.fnAlloc)
    mod.addExport("rawArrayNew", WASM_EXPORT_FUNC, rt.fnRawArrayNew)
    mod.addExport("strNew", WASM_EXPORT_FUNC, rt.fnStrNew)
    mod.addExport("equal", WASM_EXPORT_FUNC, rt.fnStrEq)
    mod.addExport("concat", WASM_EXPORT_FUNC, rt.fnStrConcat)
    mod.addExport("initBuilder", WASM_EXPORT_FUNC, rt.fnSbInit)
    mod.addExport("append", WASM_EXPORT_FUNC, rt.fnSbAppendStr)
    mod.addExport("memory", WASM_EXPORT_MEMORY, 0u32)
    rt.finalizeHeapBase()
    mod.finish()
}

private func BuildVirtualDispatchProbe(): Array<UInt8> {
    let types = ChirTypeArena()
    let pkg = ChirArenaPackage(types, name: "dispatch")
    func ty(kind: TypeKind, args!: Array<ChirTypeId> = [], def!: DefId = ARENA_INVALID_ID): ChirTypeId {
        var row = TypeSlot()
        row.kind = UInt8(TypeKindIndex(kind))
        row.defId = def
        types.InternType(row, args)
    }
    func nominal(name: String, iface!: Bool = false): ChirTypeId {
        var row = DefSlot()
        row.name = types.strings.Intern(name)
        row.sourceName = row.name
        row.kind = 2
        row.isInterface = iface
        let id = types.ReserveDefinition(row)
        row.typeId = ty(TypeKind.TYPE_CLASS, def: id)
        types.SetDefinition(id, row)
        pkg.definitions.add(id)
        row.typeId
    }
    let iface = nominal("Callable", iface: true)
    let concrete = nominal("Named")
    let closure = nominal("Closure")
    let intTy = ty(TypeKind.TYPE_INT32)
    let exports = HashMap<String, String>()
    let methods = ArrayList<UInt32>()

    func declare(name: String, recv: ChirTypeId, arg: ChirTypeId, defined: Bool): FuncId {
        var fn = FuncSlot()
        fn.name = types.strings.Intern(name)
        fn.sourceName = fn.name
        fn.signature = ty(TypeKind.TYPE_FUNC, args: [recv, arg, intTy])
        fn.owner = types.ReadType(recv).defId
        fn.defined = defined
        fn.isClosureConversionFunc = recv == closure
        types.AddFunction(fn)
    }
    func define(name: String, recv: ChirTypeId, arg: ChirTypeId, value: Int64,
        target!: FuncId = ARENA_INVALID_ID, strategy!: UInt64 = 0, offset!: UInt64 = 0): FuncId {
        let id = declare(name, recv, arg, true)
        let body = ChirFuncArena(types, functionId: id)
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        body.SetRootGroup(group)
        body.SetGroupEntry(group, entry)
        let self = body.CreateValue(ARENA_PARAMETER, recv, meta: 0)
        let operand = body.CreateValue(ARENA_PARAMETER, arg, meta: 1)
        let result = body.CreateValue(ARENA_LOCAL, intTy)
        body.SetGroupParameters(group, [self, operand], returnValue: result)
        if (target == ARENA_INVALID_ID) {
            let literal = body.CreateValue(ARENA_LITERAL, intTy, meta: types.InternIntConstant(intTy, value))
            body.AppendExpr(entry, ExprKind.CONSTANT, [literal], result: result)
        } else {
            let callee = body.CreateValue(ARENA_FUNCTION, types.ReadFunction(target).signature, meta: target)
            body.AppendExpr(entry, ExprKind.INVOKE, [callee, self, operand], result: result,
                payload: [0u64, UInt64(iface), strategy, 1u64, offset])
            exports[name] = name
        }
        body.AppendExpr(entry, ExprKind.EXIT, [])
        body.Freeze(verify: true)
        pkg.AddFunctionBody(id, body)
        id
    }
    func slot(name: String, arg: ChirTypeId, value: Int64): Unit {
        var method = ArenaVirtualMethodSlot()
        method.name = types.strings.Intern(name)
        method.implementation = define(name + value.toString(), concrete, arg, value)
        method.signature = types.ReadFunction(method.implementation).signature
        methods.add(types.AddVirtualMethod(method))
    }
    // The first two overloads both lower to (i32, i32) -> i32.
    slot("run", concrete, 11)
    slot("run", intTy, 42)
    slot("&+", intTy, 43)
    slot("~+", intTy, 44)
    slot("%+", intTy, 45)
    var table = ArenaVTableSlot()
    table.parent = iface
    table.methods = types.StoreDeclarationIds(methods.toArray())
    types.UpdateDefVTable(types.ReadType(concrete).defId, [types.AddVTable(table)])
    define("implicitClosure", closure, intTy, 99)
    let run = declare("run", iface, intTy, false)
    let add = declare("+", iface, intTy, false)
    define("dispatch", iface, intTy, 0, target: run, offset: 1)
    for (strategy in 2u64..=4u64) {
        define("add" + strategy.toString(), iface, intTy, 0, target: add, strategy: strategy, offset: strategy)
    }
    let emitted = EmitChirPackageToWasm(pkg, options: WasmEmitOptions(exportMap: exports))
    if (!emitted.ok) { throw Exception(String.join(emitted.diagnostics, delimiter: ", ")) }
    emitted.wasmBytes
}

private func BuildBoxUnboxRefProbe(): Array<UInt8> {
    let types = ChirTypeArena()
    let pkg = ChirArenaPackage(types, name: "boxref")
    func ty(kind: TypeKind, args!: Array<ChirTypeId> = [], def!: DefId = ARENA_INVALID_ID): ChirTypeId {
        var row = TypeSlot()
        row.kind = UInt8(TypeKindIndex(kind))
        row.defId = def
        types.InternType(row, args)
    }
    let i64Ty = ty(TypeKind.TYPE_INT64)
    let unitTy = ty(TypeKind.TYPE_UNIT)
    var defRow = DefSlot()
    defRow.name = types.strings.Intern("Triple")
    defRow.sourceName = defRow.name
    defRow.kind = 0 // TYPE_STRUCT
    let structDef = types.ReserveDefinition(defRow)
    let structTy = ty(TypeKind.TYPE_STRUCT, def: structDef)
    defRow.typeId = structTy
    var m0 = ArenaMemberSlot()
    m0.name = types.strings.Intern("a")
    m0.typeId = i64Ty
    var m1 = ArenaMemberSlot()
    m1.name = types.strings.Intern("b")
    m1.typeId = i64Ty
    var m2 = ArenaMemberSlot()
    m2.name = types.strings.Intern("c")
    m2.typeId = i64Ty
    let f0 = types.AddMember(m0)
    let f1 = types.AddMember(m1)
    let f2 = types.AddMember(m2)
    defRow.members = types.StoreDeclarationIds([f0, f1, f2])
    types.SetDefinition(structDef, defRow)
    pkg.definitions.add(structDef)

    let structRefTy = ty(TypeKind.TYPE_REFTYPE, args: [structTy])
    let i64RefTy = ty(TypeKind.TYPE_REFTYPE, args: [i64Ty])
    let boxStructTy = ty(TypeKind.TYPE_REFTYPE, args: [ty(TypeKind.TYPE_BOXTYPE, args: [structTy])])
    let boxI64Ty = ty(TypeKind.TYPE_REFTYPE, args: [ty(TypeKind.TYPE_BOXTYPE, args: [i64Ty])])

    var fnRow = FuncSlot()
    fnRow.name = types.strings.Intern("probeBoxStruct")
    fnRow.sourceName = fnRow.name
    fnRow.signature = ty(TypeKind.TYPE_FUNC, args: [i64Ty, i64Ty, i64Ty, i64Ty])
    fnRow.defined = true
    let fnId = types.AddFunction(fnRow)

    let body = ChirFuncArena(types, functionId: fnId)
    let group = body.CreateGroup()
    let entry = body.CreateBlock(group)
    body.SetRootGroup(group)
    body.SetGroupEntry(group, entry)
    let p0 = body.CreateValue(ARENA_PARAMETER, i64Ty, meta: 0)
    let p1 = body.CreateValue(ARENA_PARAMETER, i64Ty, meta: 1)
    let p2 = body.CreateValue(ARENA_PARAMETER, i64Ty, meta: 2)
    let ret = body.CreateValue(ARENA_LOCAL, i64Ty)
    body.SetGroupParameters(group, [p0, p1, p2], returnValue: ret)

    // Allocate struct {p0, p1, p2}, load value, box it, unbox to ref, mutate field 1 (+100) and read field 2,
    // also box/unbox_to_ref a scalar i64 and verify both work without corrupting adjacent memory.
    let sAddr = body.CreateValue(ARENA_LOCAL, structRefTy)
    body.AppendExpr(entry, ExprKind.ALLOCATE, [], result: sAddr, payload: [UInt64(structTy)])
    body.AppendExpr(entry, ExprKind.STORE_ELEMENT_REF, [p0, sAddr], result: body.CreateValue(ARENA_LOCAL, unitTy), payload: [0u64])
    body.AppendExpr(entry, ExprKind.STORE_ELEMENT_REF, [p1, sAddr], result: body.CreateValue(ARENA_LOCAL, unitTy), payload: [1u64])
    body.AppendExpr(entry, ExprKind.STORE_ELEMENT_REF, [p2, sAddr], result: body.CreateValue(ARENA_LOCAL, unitTy), payload: [2u64])

    let sVal = body.CreateValue(ARENA_LOCAL, structTy)
    body.AppendExpr(entry, ExprKind.LOAD, [sAddr], result: sVal)
    let boxedS = body.CreateValue(ARENA_LOCAL, boxStructTy)
    body.AppendExpr(entry, ExprKind.BOX, [sVal], result: boxedS)

    // Mutate original struct's field 0 to 999 to verify BOX cloned the aggregate independently.
    let literal999 = body.CreateValue(ARENA_LITERAL, i64Ty, meta: types.InternIntConstant(i64Ty, 999))
    let v999 = body.CreateValue(ARENA_LOCAL, i64Ty)
    body.AppendExpr(entry, ExprKind.CONSTANT, [literal999], result: v999)
    body.AppendExpr(entry, ExprKind.STORE_ELEMENT_REF, [v999, sAddr], result: body.CreateValue(ARENA_LOCAL, unitTy), payload: [0u64])

    // UNBOX_TO_REF on boxed struct, mutate field 1 = 100, then UNBOX_TO_VALUE and sum fields 0 + 1 + 2.
    let unboxRef = body.CreateValue(ARENA_LOCAL, structRefTy)
    body.AppendExpr(entry, ExprKind.UNBOX_TO_REF, [boxedS], result: unboxRef)
    let literal100 = body.CreateValue(ARENA_LITERAL, i64Ty, meta: types.InternIntConstant(i64Ty, 100))
    let v100 = body.CreateValue(ARENA_LOCAL, i64Ty)
    body.AppendExpr(entry, ExprKind.CONSTANT, [literal100], result: v100)
    body.AppendExpr(entry, ExprKind.STORE_ELEMENT_REF, [v100, unboxRef], result: body.CreateValue(ARENA_LOCAL, unitTy), payload: [1u64])

    let unboxedVal = body.CreateValue(ARENA_LOCAL, structTy)
    body.AppendExpr(entry, ExprKind.UNBOX_TO_VALUE, [boxedS], result: unboxedVal)
    let r0 = body.CreateValue(ARENA_LOCAL, i64Ty)
    let r1 = body.CreateValue(ARENA_LOCAL, i64Ty)
    let r2 = body.CreateValue(ARENA_LOCAL, i64Ty)
    body.AppendExpr(entry, ExprKind.FIELD, [unboxedVal], result: r0, payload: [0u64])
    body.AppendExpr(entry, ExprKind.FIELD, [unboxedVal], result: r1, payload: [1u64])
    body.AppendExpr(entry, ExprKind.FIELD, [unboxedVal], result: r2, payload: [2u64])

    // Also verify scalar BOX -> UNBOX_TO_REF -> LOAD still reads box+8 directly.
    let boxedI = body.CreateValue(ARENA_LOCAL, boxI64Ty)
    body.AppendExpr(entry, ExprKind.BOX, [p1], result: boxedI)
    let unboxIRef = body.CreateValue(ARENA_LOCAL, i64RefTy)
    body.AppendExpr(entry, ExprKind.UNBOX_TO_REF, [boxedI], result: unboxIRef)
    let scalarRead = body.CreateValue(ARENA_LOCAL, i64Ty)
    body.AppendExpr(entry, ExprKind.LOAD, [unboxIRef], result: scalarRead)

    let sum01 = body.CreateValue(ARENA_LOCAL, i64Ty)
    let sum012 = body.CreateValue(ARENA_LOCAL, i64Ty)
    body.AppendExpr(entry, ExprKind.ADD, [r0, r1], result: sum01, payload: [0u64])
    body.AppendExpr(entry, ExprKind.ADD, [sum01, r2], result: sum012, payload: [0u64])
    body.AppendExpr(entry, ExprKind.ADD, [sum012, scalarRead], result: ret, payload: [0u64])
    body.AppendExpr(entry, ExprKind.EXIT, [])
    body.Freeze(verify: true)
    pkg.AddFunctionBody(fnId, body)

    let exports = HashMap<String, String>([("probeBoxStruct", "probeBoxStruct")])
    let emitted = EmitChirPackageToWasm(pkg, options: WasmEmitOptions(exportMap: exports))
    if (!emitted.ok) { throw Exception(String.join(emitted.diagnostics, delimiter: ", ")) }
    emitted.wasmBytes
}

// Each export builds an enum value and reads one payload field back through the
// constructor tuple type, which is how match lowering accesses payloads.
private func BuildEnumPayloadProbe(): Array<UInt8> {
    let types = ChirTypeArena()
    let pkg = ChirArenaPackage(types, name: "enumpayload")
    let tagTy = types.GetBuiltinTy(TypeKind.TYPE_UINT32)
    let payloadTys = [types.GetBoolTy(), types.GetBuiltinTy(TypeKind.TYPE_INT32), types.GetBuiltinTy(TypeKind.TYPE_INT64)]
    var defRow = DefSlot()
    defRow.name = types.strings.Intern("Payload")
    defRow.sourceName = defRow.name
    defRow.kind = 3 // TYPE_ENUM
    let enumDef = types.ReserveDefinition(defRow)
    let enumTy = types.GetEnumTy(enumDef, [])
    defRow.typeId = enumTy
    var ctor = ArenaEnumConstructorSlot()
    ctor.name = types.strings.Intern("Fields")
    ctor.payloadTypes = types.StoreDeclarationIds(payloadTys)
    ctor.signature = types.GetFuncTy(payloadTys, enumTy)
    defRow.constructors = types.StoreDeclarationIds([types.AddEnumConstructor(ctor)])
    types.SetDefinition(enumDef, defRow)
    pkg.definitions.add(enumDef)
    let ctorTupleTy = types.GetTupleTy([tagTy, payloadTys[0], payloadTys[1], payloadTys[2]])

    let exports = HashMap<String, String>()
    for (i in 0..payloadTys.size) {
        let name = "field${i}"
        var fnRow = FuncSlot()
        fnRow.name = types.strings.Intern(name)
        fnRow.sourceName = fnRow.name
        fnRow.signature = types.GetFuncTy(payloadTys, payloadTys[i])
        fnRow.defined = true
        let fnId = types.AddFunction(fnRow)
        let body = ChirFuncArena(types, functionId: fnId)
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        body.SetRootGroup(group)
        body.SetGroupEntry(group, entry)
        let params = Array<ValId>(payloadTys.size, {p => body.CreateValue(ARENA_PARAMETER, payloadTys[p], meta: UInt32(p))})
        let ret = body.CreateValue(ARENA_LOCAL, payloadTys[i])
        body.SetGroupParameters(group, params, returnValue: ret)
        let tagLiteral = body.CreateValue(ARENA_LITERAL, tagTy, meta: types.InternIntConstant(tagTy, 0))
        let tag = body.CreateValue(ARENA_LOCAL, tagTy)
        body.AppendExpr(entry, ExprKind.CONSTANT, [tagLiteral], result: tag)
        let value = body.CreateValue(ARENA_LOCAL, enumTy)
        body.AppendExpr(entry, ExprKind.TUPLE, [tag, params[0], params[1], params[2]], result: value)
        let fields = body.CreateValue(ARENA_LOCAL, ctorTupleTy)
        body.AppendExpr(entry, ExprKind.CLASS_STATIC_CAST, [value], result: fields)
        body.AppendExpr(entry, ExprKind.FIELD, [fields], result: ret, payload: [UInt64(i + 1)])
        body.AppendExpr(entry, ExprKind.EXIT, [])
        body.Freeze(verify: true)
        pkg.AddFunctionBody(fnId, body)
        exports[name] = name
    }
    let emitted = EmitChirPackageToWasm(pkg, options: WasmEmitOptions(exportMap: exports))
    if (!emitted.ok) { throw Exception(String.join(emitted.diagnostics, delimiter: ", ")) }
    emitted.wasmBytes
}

// Returns a raw Int32 array filled through STORE_ELEMENT_REF, which array literals of
// struct elements use, so the caller can inspect the header and element slots.
private func BuildRawArrayElementProbe(): Array<UInt8> {
    let types = ChirTypeArena()
    let pkg = ChirArenaPackage(types, name: "rawelements")
    let i32Ty = types.GetBuiltinTy(TypeKind.TYPE_INT32)
    let i64Ty = types.GetBuiltinTy(TypeKind.TYPE_INT64)
    let unitTy = types.GetUnitTy()
    var rawRow = TypeSlot()
    rawRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_RAWARRAY))
    rawRow.auxBits = 1
    let rawTy = types.InternType(rawRow, [i32Ty])
    var refRow = TypeSlot()
    refRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))
    let refTy = types.InternType(refRow, [rawTy])
    var fnRow = FuncSlot()
    fnRow.name = types.strings.Intern("fill")
    fnRow.sourceName = fnRow.name
    fnRow.signature = types.GetFuncTy([i32Ty, i32Ty], refTy)
    fnRow.defined = true
    let fnId = types.AddFunction(fnRow)
    let body = ChirFuncArena(types, functionId: fnId)
    let group = body.CreateGroup()
    let entry = body.CreateBlock(group)
    body.SetRootGroup(group)
    body.SetGroupEntry(group, entry)
    let first = body.CreateValue(ARENA_PARAMETER, i32Ty, meta: 0)
    let second = body.CreateValue(ARENA_PARAMETER, i32Ty, meta: 1)
    let ret = body.CreateValue(ARENA_LOCAL, types.InternType(refRow, [refTy]))
    body.SetGroupParameters(group, [first, second], returnValue: ret)
    body.AppendExpr(entry, ExprKind.ALLOCATE, [], result: ret, payload: [UInt64(refTy)])
    let lenLiteral = body.CreateValue(ARENA_LITERAL, i64Ty, meta: types.InternIntConstant(i64Ty, 2))
    let len = body.CreateValue(ARENA_LOCAL, i64Ty)
    body.AppendExpr(entry, ExprKind.CONSTANT, [lenLiteral], result: len)
    let array = body.CreateValue(ARENA_LOCAL, refTy)
    body.AppendExpr(entry, ExprKind.RAW_ARRAY_ALLOCATE, [len], result: array, payload: [UInt64(i32Ty)])
    for ((i, value) in [(0u64, first), (1u64, second)]) {
        body.AppendExpr(entry, ExprKind.STORE_ELEMENT_REF, [value, array],
            result: body.CreateValue(ARENA_LOCAL, unitTy), payload: [i])
    }
    body.AppendExpr(entry, ExprKind.STORE, [array, ret], result: body.CreateValue(ARENA_LOCAL, unitTy))
    body.AppendExpr(entry, ExprKind.EXIT, [])
    body.Freeze(verify: true)
    pkg.AddFunctionBody(fnId, body)
    let exports = HashMap<String, String>([("fill", "fill")])
    let emitted = EmitChirPackageToWasm(pkg, options: WasmEmitOptions(exportMap: exports))
    if (!emitted.ok) { throw Exception(String.join(emitted.diagnostics, delimiter: ", ")) }
    emitted.wasmBytes
}

// Boxes structs and builtin values and tests each box against its own type and against other types.
private func BuildBoxedTypeTestProbe(): Array<UInt8> {
    let types = ChirTypeArena()
    let pkg = ChirArenaPackage(types, name: "boxtype")
    let i64Ty = types.GetBuiltinTy(TypeKind.TYPE_INT64)
    func addStruct(name: String): ChirTypeId {
        var row = DefSlot()
        row.name = types.strings.Intern(name)
        row.sourceName = row.name
        row.kind = 0 // TYPE_STRUCT
        let def = types.ReserveDefinition(row)
        var slot = TypeSlot()
        slot.kind = UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT))
        slot.defId = def
        row.typeId = types.InternType(slot, [])
        var member = ArenaMemberSlot()
        member.name = types.strings.Intern("value")
        member.typeId = i64Ty
        row.members = types.StoreDeclarationIds([types.AddMember(member)])
        types.SetDefinition(def, row)
        pkg.definitions.add(def)
        return row.typeId
    }
    func wrap(kind: TypeKind, arg: ChirTypeId): ChirTypeId {
        var slot = TypeSlot()
        slot.kind = UInt8(TypeKindIndex(kind))
        types.InternType(slot, [arg])
    }
    let boxedTy = addStruct("Boxed")
    let otherTy = addStruct("Other")
    let exports = HashMap<String, String>()
    let boolTy = types.GetBoolTy()
    for ((name, boxedTy, target) in [("isBoxed", boxedTy, boxedTy), ("isOther", boxedTy, otherTy),
        ("intIsInt", i64Ty, i64Ty), ("intIsBool", i64Ty, boolTy), ("intIsBoxed", i64Ty, boxedTy),
        ("boxedIsInt", boxedTy, i64Ty)]) {
        var fnRow = FuncSlot()
        fnRow.name = types.strings.Intern(name)
        fnRow.sourceName = fnRow.name
        fnRow.signature = types.GetFuncTy([], types.GetBoolTy())
        fnRow.defined = true
        let fnId = types.AddFunction(fnRow)
        let body = ChirFuncArena(types, functionId: fnId)
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        body.SetRootGroup(group)
        body.SetGroupEntry(group, entry)
        let ret = body.CreateValue(ARENA_LOCAL, types.GetBoolTy())
        body.SetGroupParameters(group, [], returnValue: ret)
        let addr = body.CreateValue(ARENA_LOCAL, wrap(TypeKind.TYPE_REFTYPE, boxedTy))
        body.AppendExpr(entry, ExprKind.ALLOCATE, [], result: addr, payload: [UInt64(boxedTy)])
        let value = body.CreateValue(ARENA_LOCAL, boxedTy)
        body.AppendExpr(entry, ExprKind.LOAD, [addr], result: value)
        let box = body.CreateValue(ARENA_LOCAL, wrap(TypeKind.TYPE_REFTYPE, wrap(TypeKind.TYPE_BOXTYPE, boxedTy)))
        body.AppendExpr(entry, ExprKind.BOX, [value], result: box)
        body.AppendExpr(entry, ExprKind.INSTANCEOF, [box], result: ret, payload: [UInt64(target)])
        body.AppendExpr(entry, ExprKind.EXIT, [])
        body.Freeze(verify: true)
        pkg.AddFunctionBody(fnId, body)
        exports[name] = name
    }
    let emitted = EmitChirPackageToWasm(pkg, options: WasmEmitOptions(exportMap: exports))
    if (!emitted.ok) { throw Exception(String.join(emitted.diagnostics, delimiter: ", ")) }
    emitted.wasmBytes
}

private func BuildAbsProbe(): WasmEmitResult {
    let types = ChirTypeArena()
    let pkg = ChirArenaPackage(types, name: "abs")
    let exports = HashMap<String, String>()
    func define(name: String, ty: ChirTypeId, kind: IntrinsicKind): Unit {
        var fn = FuncSlot()
        fn.name = types.strings.Intern(name)
        fn.sourceName = fn.name
        fn.signature = types.GetFuncTy([ty], ty)
        fn.defined = true
        let id = types.AddFunction(fn)
        let body = ChirFuncArena(types, functionId: id)
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        body.SetRootGroup(group)
        body.SetGroupEntry(group, entry)
        let arg = body.CreateValue(ARENA_PARAMETER, ty, meta: 0)
        let result = body.CreateValue(ARENA_LOCAL, ty)
        body.SetGroupParameters(group, [arg], returnValue: result)
        body.AppendExpr(entry, ExprKind.INTRINSIC, [arg], result: result,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(kind))])
        body.AppendExpr(entry, ExprKind.EXIT, [])
        body.Freeze(verify: true)
        pkg.AddFunctionBody(id, body)
        exports[name] = name
    }
    define("abs32", types.GetInt32Ty(), IntrinsicKind.ABS)
    define("abs64", types.GetInt64Ty(), IntrinsicKind.ABS)
    define("fabs32", types.GetFloat32Ty(), IntrinsicKind.FABS)
    define("fabs64", types.GetFloat64Ty(), IntrinsicKind.FABS)
    define("memory", types.GetInt32Ty(), IntrinsicKind.ABS)
    EmitChirPackageToWasm(pkg, options: WasmEmitOptions(exportMap: exports))
}

private func BuildLoweringProbe(unsupported!: String = "", nativeSizes!: Bool = false,
    nativeFormat!: Bool = false, runeCasts!: Bool = false, unsignedNeg!: Bool = false,
    powers!: Bool = false, checkedAdd!: Bool = false,
    vectorLength!: Option<UInt64> = None, vectorIndex!: Option<UInt64> = None): WasmEmitResult {
    let types = ChirTypeArena()
    let pkg = ChirArenaPackage(types, name: "lowering")
    let exports = HashMap<String, String>()
    func define(name: String, inputs: Array<ChirTypeId>, output: ChirTypeId,
        external!: String = "", strategy!: UInt64 = 0u64, op!: ExprKind = ExprKind.NUMERIC_CAST,
        payload!: Option<Array<UInt64>> = None): Unit {
        var fn = FuncSlot()
        fn.name = types.strings.Intern(name)
        fn.sourceName = fn.name
        fn.signature = types.GetFuncTy(inputs, output)
        fn.defined = true
        let id = types.AddFunction(fn)
        let body = ChirFuncArena(types, functionId: id)
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        body.SetRootGroup(group)
        body.SetGroupEntry(group, entry)
        let params = Array<ValId>(inputs.size, { i => body.CreateValue(ARENA_PARAMETER, inputs[i], meta: UInt32(i)) })
        let result = body.CreateValue(ARENA_LOCAL, output)
        body.SetGroupParameters(group, params, returnValue: result)
        if (external.isEmpty()) {
            body.AppendExpr(entry, op, params, result: result, payload: payload ?? [strategy])
        } else {
            var imported = FuncSlot()
            imported.name = types.strings.Intern(external)
            imported.sourceName = imported.name
            imported.signature = fn.signature
            imported.defined = false
            let target = types.AddFunction(imported)
            let args = ArrayList<ValId>()
            args.add(body.CreateValue(ARENA_FUNCTION, fn.signature, meta: target))
            args.add(all: params)
            body.AppendExpr(entry, ExprKind.APPLY, args.toArray(), result: result,
                payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
        }
        body.AppendExpr(entry, ExprKind.EXIT, [])
        body.Freeze(verify: true)
        pkg.AddFunctionBody(id, body)
        exports[name] = name
    }
    let ptr = types.GetInt32Ty()
    let len = types.GetInt64Ty()
    let half = types.GetFloat16Ty()
    if (let Some(count) <- vectorLength) {
        let vector = types.GetVArrayTy(types.GetUIntNativeTy(), count)
        if (let Some(index) <- vectorIndex) {
            define("field", [vector], types.GetUIntNativeTy(), op: ExprKind.FIELD, payload: [index])
        } else {
            define("vector", [], types.GetRefTy(vector), op: ExprKind.ALLOCATE, payload: [UInt64(vector)])
        }
    } else if (powers) {
        let u64 = types.GetUInt64Ty()
        let i8 = types.GetInt8Ty()
        define("pow", [len, u64], len, op: ExprKind.EXP, strategy: 3u64)
        define("wrapPow", [len, u64], len, op: ExprKind.EXP, strategy: 2u64)
        define("satPow", [len, u64], len, op: ExprKind.EXP, strategy: 4u64)
        define("pow8", [i8, u64], i8, op: ExprKind.EXP, strategy: 3u64)
    } else if (checkedAdd) {
        let i8 = types.GetInt8Ty()
        define("checked", [i8, i8], i8, op: ExprKind.ADD, strategy: 1u64)
        let intrinsic = match (LookupOverflowIntrinsicKind("checkedAdd")) {
            case Some(kind) => kind
            case None => throw IllegalStateException("Missing checkedAdd intrinsic")
        }
        define("libraryChecked", [i8, i8], i8, op: ExprKind.INTRINSIC,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(intrinsic))])
    } else if (runeCasts) {
        define("rune32", [ptr], types.GetRuneTy(), strategy: 2u64)
        define("rune64", [len], types.GetRuneTy(), strategy: 2u64)
        define("runeUnsigned", [types.GetUInt64Ty()], types.GetRuneTy(), strategy: 4u64)
    } else if (unsignedNeg) {
        for ((name, ty) in [("neg8", types.GetUInt8Ty()), ("neg16", types.GetUInt16Ty()),
            ("neg32", types.GetUInt32Ty()), ("neg64", types.GetUInt64Ty())]) {
            define(name, [ty], ty, op: ExprKind.NEG, strategy: 4u64)
        }
        let u64 = types.GetUInt64Ty()
        define("throw64", [u64], u64, op: ExprKind.NEG, strategy: 3u64)
        define("wrap64", [u64], u64, op: ExprKind.NEG, strategy: 2u64)
    } else if (nativeSizes) {
        let byte = types.GetUInt8Ty()
        let raw = types.GetRefTy(types.GetRawArrayTy(byte, 1))
        let native = types.GetUIntNativeTy()
        define("size", [raw], len, op: ExprKind.INTRINSIC,
            payload: [0u64, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_SIZE))])
        define("allocate", [native], raw, op: ExprKind.RAW_ARRAY_ALLOCATE, payload: [UInt64(byte)])
        define("fill", [raw, len, byte], types.GetUnitTy(), op: ExprKind.RAW_ARRAY_INIT_BY_VALUE,
            payload: Some(Array<UInt64>()))
        define("signed", [types.GetIntNativeTy()], len)
        define("unsigned", [native], len)
        define("user.main", [native], native, op: ExprKind.BITNOT)
    } else if (nativeFormat) {
        define("format", [types.GetUIntNativeTy()], ptr, external: "_CNatXr8toStringHv")
    } else if (!unsupported.isEmpty()) {
        define("unknown", [ptr], ptr, external: unsupported)
    } else {
        define("addHalf", [half, half], half, op: ExprKind.ADD)
        define("half32", [types.GetFloat32Ty()], half)
        define("half64", [types.GetFloat64Ty()], half)
        define("halfInt", [len], half)
        define("throw8", [types.GetFloat64Ty()], types.GetInt8Ty(), strategy: 3u64)
        define("sat8", [types.GetFloat64Ty()], types.GetInt8Ty(), strategy: 4u64)
        define("wrapU8", [types.GetFloat32Ty()], types.GetUInt8Ty(), strategy: 2u64)
        define("wrap64", [types.GetFloat64Ty()], len, strategy: 2u64)
        define("wrap8", [types.GetFloat64Ty()], types.GetInt8Ty(), strategy: 2u64)
        define("objectInit", [ptr], types.GetVoidTy(), external: "_CNat6Object6<init>Hv")
        define("errorInit", [ptr], ptr, external: "_CNat5Error6<init>Hv")
        define("exceptionInit", [ptr], ptr, external: "_CNat19ArithmeticException6<init>Hv")
        define("stringSize", [ptr], len, external: "_CNat6String4sizepgHv")
        define("fillBytes", [ptr, len, types.GetUInt8Ty()], types.GetUnitTy(), external: "_CNat5ArrayIG_E6<init>HlG_")
        define("fillHalves", [ptr, len, half], types.GetUnitTy(), external: "_CNat5ArrayIG_E6<init>HlG_")
        define("readHalf", [ptr, len], half, external: "_CNat5ArrayIG_EixHl")
    }
    EmitChirPackageToWasm(pkg, options: WasmEmitOptions(exportMap: exports))
}

private let runtimeProbeRunner = """
const fs = require('fs');
const wasm = fs.readFileSync(process.argv[2]);
const mode = process.argv[3];
WebAssembly.instantiate(wasm, { cj: {
  print() {},
  panic() { throw new Error('panic'); }
}}).then(({ instance }) => {
  const assert = require('assert').strict;
  const e = instance.exports;
  const trap = action => assert.throws(action, WebAssembly.RuntimeError);
  if (mode === 'data') {
    assert.equal(e.memory.buffer.byteLength, 17 * 65536);
    assert.equal(new Uint8Array(e.memory.buffer)[16 * 65536], 42);
    process.stdout.write('ok');
  } else if (mode === 'signature') {
    assert.equal(e.identity(42), 42);
    process.stdout.write('ok');
  } else if (mode === 'emptyTable') {
    trap(() => e.invoke(0));
    process.stdout.write('ok');
  } else if (mode === 'native') {
    const view = new DataView(e.memory.buffer);
    assert.equal(e.signed(-1), -1n);
    assert.equal(e.unsigned(-1), 4294967295n);
    assert.equal(e.main(), 4294967295n);
    // local.get 0, i64.extend_i32_u, i32.const 1, call rawArrayNew.
    assert.ok(wasm.includes(Buffer.from('2000ad410110', 'hex')));
    const raw = e.allocate(3);
    e.fill(raw, 3n, 255);
    assert.deepEqual([...new Uint8Array(e.memory.buffer, raw + 8, 3)], [255, 255, 255]);
    trap(() => e.fill(raw, 4294967296n, 7));
    view.setUint32(raw, 0x80000000, true);
    assert.equal(e.size(raw), 2147483648n);
    // Exercise the high bit without allocating 2 GiB. The first byte is writable,
    // and the next iteration must trap at the end of the linear memory.
    trap(() => e.fill(e.memory.buffer.byteLength - 9, 2147483648n, 7));
    process.stdout.write('ok');
  } else if (mode === 'format') {
    const view = new DataView(e.memory.buffer);
    const str = e.format(-1);
    const start = view.getUint32(str, true) + 8 + view.getUint32(str + 4, true);
    assert.equal(Buffer.from(e.memory.buffer, start, view.getUint32(str + 8, true)).toString(), '4294967295');
    process.stdout.write('ok');
  } else if (mode === 'lowering') {
    assert.equal(e.addHalf(2048, 1), 2048);
    assert.equal(e.half32(2049), 2048);
    assert.equal(e.halfInt(2051n), 2052);
    assert.equal(e.half64(2049 + 2 ** -20), 2050);
    assert.equal(e.half64(-0), -0);
    assert.equal(e.half64(2 ** -25), 0);
    assert.equal(e.half64(3 * 2 ** -25), 2 ** -23);
    assert.equal(e.half64(-65520), -Infinity);
    assert.equal(e.half64(65519), 65504);
    assert.ok(Number.isNaN(e.half64(NaN)));
    assert.equal(e.throw8(127.5), 127);
    assert.throws(() => e.throw8(128), /panic/);
    assert.equal(e.sat8(128), 127);
    assert.equal(e.wrap8(128), -128);
    assert.equal(e.wrap8(-129.75), 127);
    assert.equal(e.wrapU8(-1.75), 255);
    assert.equal(e.wrap64(2 ** 63), -(2n ** 63n));
    assert.equal(e.wrap64(2 ** 64 + 4096), 4096n);
    assert.equal(e.wrap64(-(2 ** 64) - 4096), -4096n);
    for (const x of [NaN, Infinity, -Infinity, Number.MAX_VALUE]) assert.equal(e.wrap64(x), 0n);
    assert.equal(e.objectInit(1024), undefined);
    assert.equal(e.errorInit(1024), 1024);
    assert.equal(e.exceptionInit(1024), 1024);
    const view = new DataView(e.memory.buffer);
    view.setUint32(1032, 0x80000000, true);
    assert.equal(e.stringSize(1024), 2147483648n);
    e.fillBytes(1024, 3n, 255);
    const bytes = view.getUint32(1024, true) + 8;
    assert.deepEqual([...new Uint8Array(e.memory.buffer, bytes, 3)], [255, 255, 255]);
    // The memory cap prevents allocating a 2 GiB array. Check the actual loop exit
    // for unsigned ge followed by br_if 1, once for each fill function.
    assert.equal(wasm.toString('hex').split('4f0d01').length - 1, 2);
    e.fillHalves(1024, 2n, -2049);
    const raw = view.getUint32(1024, true);
    assert.equal(view.getUint32(raw + 4, true), 2);
    assert.equal(view.getUint16(raw + 10, true), 0xe800);
    assert.equal(e.readHalf(1024, 1n), -2048);
    // Decode every binary16 pattern and check rounding at every positive midpoint.
    for (let bits = 0; bits < 65536; bits++) {
      const exp = (bits >> 10) & 31, frac = bits & 1023, sign = bits & 32768 ? -1 : 1;
      const step = 2 ** (Math.max(1, exp) - 25);
      const value = sign * (exp === 31 ? (frac ? NaN : Infinity) : ((exp ? 1024 : 0) + frac) * step);
      view.setUint16(raw + 8, bits, true);
      assert.equal(e.readHalf(1024, 0n), value);
      assert.equal(e.half64(value), value);
      if (bits < 0x7bff) assert.equal(e.half64(value + step / 2), value + (bits & 1) * step);
    }
    process.stdout.write('ok');
  } else if (mode === 'abs') {
    assert.ok(e.memory instanceof WebAssembly.Memory);
    for (const x of [-7, 0, 42, -2147483648]) assert.equal(e.abs32(x), Math.abs(x) | 0);
    for (const x of [-7n, 0n, 42n, -(1n << 50n), -(1n << 63n)]) {
      assert.equal(e.abs64(x), BigInt.asIntN(64, x < 0n ? -x : x));
    }
    for (const x of [-0, -1.5, 2.25, -Infinity, NaN]) {
      assert.equal(e.fabs32(x), Math.abs(x));
      assert.equal(e.fabs64(x), Math.abs(x));
    }
    process.stdout.write('ok');
  } else if (mode === 'powers') {
    assert.equal(e.pow(0n, 0n), 1n);
    assert.equal(e.pow(2n, 3n), 8n);
    assert.equal(e.pow(-2n, 63n), -(2n ** 63n));
    assert.equal(e.pow(-1n, -1n), -1n);
    assert.throws(() => e.pow(2n, 63n), /panic/);
    assert.equal(e.wrapPow(2n, 64n), 0n);
    assert.equal(e.satPow(-3n, 45n), -(2n ** 63n));
    assert.equal(e.satPow(-3n, 44n), 2n ** 63n - 1n);
    assert.equal(e.pow8(-2, 7n), -128);
    assert.throws(() => e.pow8(2, 7n), /panic/);
    process.stdout.write('ok');
  } else if (mode === 'runeCasts') {
    for (const cp of [0, 0xd7ff, 0xe000, 0x10ffff]) {
      assert.equal(e.rune32(cp), cp);
      assert.equal(e.rune64(BigInt(cp)), cp);
      assert.equal(e.runeUnsigned(BigInt(cp)), cp);
    }
    for (const cp of [-1, 0xd800, 0xdfff, 0x110000]) {
      assert.throws(() => e.rune32(cp), /panic/);
      assert.throws(() => e.rune64(BigInt(cp)), /panic/);
      assert.throws(() => e.runeUnsigned(BigInt(cp)), /panic/);
    }
    assert.throws(() => e.rune64(0x100000041n), /panic/);
    process.stdout.write('ok');
  } else if (mode === 'saturatingNeg') {
    for (const neg of [e.neg8, e.neg16, e.neg32]) {
      assert.equal(neg(0), 0);
      assert.equal(neg(1), 0);
    }
    assert.equal(e.neg64(1n), 0n);
    assert.equal(e.neg64(-1n), 0n);
    process.stdout.write('ok');
  } else if (mode === 'throwingNeg') {
    assert.equal(e.throw64(0n), 0n);
    assert.equal(e.wrap64(1n), -1n);
    assert.throws(() => e.throw64(1n), /panic/);
    assert.throws(() => e.throw64(-1n), /panic/);
    process.stdout.write('ok');
  } else if (mode === 'runes') {
    const dv = new DataView(e.memory.buffer);
    const out = [65, 162, 20013, 128512, 0xd7ff, 0xe000].map(cp => {
      const str = e.runeToString(cp);
      const raw = dv.getUint32(str, true);
      const start = dv.getUint32(str + 4, true);
      const len = dv.getUint32(str + 8, true);
      return Buffer.from(e.memory.buffer, raw + 8 + start, len).toString('hex');
    });
    for (const cp of [0xd800, 0xdbff, 0xdfff, 0x110000]) trap(() => e.runeToString(cp));
    process.stdout.write(out.join(','));
  } else if (mode === 'floats') {
    const dv = new DataView(e.memory.buffer);
    // The second row holds exact ties (k / 128) and values just below or above a tie.
    const out = [Infinity, -Infinity, NaN, -0, 0, -1.5,
      0.0078125, 0.0234375, -0.0000005, 0.0000015, 0.1234565, 0.9999995, 0.99999949999, 5e-324].map(value => {
      const str = e.floatToString(value);
      const raw = dv.getUint32(str, true);
      return Buffer.from(e.memory.buffer, raw + 8 + dv.getUint32(str + 4, true), dv.getUint32(str + 8, true)).toString();
    });
    process.stdout.write(out.join(','));
  } else if (mode === 'alloc') {
    assert.equal(e.memory.buffer.byteLength / 65536, 16);
    e.alloc(0x100000);
    assert.equal(e.memory.buffer.byteLength / 65536, 17);
    const before = e.alloc(0);
    for (const size of [0x80000000, 0xfffffff8, 0xffffffff]) trap(() => e.alloc(size));
    assert.equal(e.alloc(1), before + 8);
    process.stdout.write('ok');
  } else if (mode === 'array') {
    const array = e.rawArrayNew(3n, 8);
    const dv = new DataView(e.memory.buffer);
    assert.equal(dv.getUint32(array, true), 3);
    assert.equal(dv.getUint32(array + 4, true), 8);
    for (const len of [1n << 29n, -1n, (1n << 32n) + 1n]) trap(() => e.rawArrayNew(len, 8));
    trap(() => e.rawArrayNew(2n, 0x80000000));
    assert.equal(e.alloc(1), array + 32);
    process.stdout.write('ok');
  } else if (mode === 'capacity') {
    const sb = e.alloc(12);
    e.initBuilder(sb, 1n);
    assert.equal(new DataView(e.memory.buffer).getUint32(sb + 4, true), 32);
    for (const cap of [2147483648n, 4294967297n]) trap(() => e.initBuilder(sb, cap));
    process.stdout.write('ok');
  } else if (mode === 'strings') {
    const a = e.runeToString(65), b = e.runeToString(66);
    const sb = e.alloc(12);
    const view = new DataView(e.memory.buffer);
    const set = (p, v) => view.setUint32(p, v, true);
    const get = p => view.getUint32(p, true);
    e.append(sb, e.concat(a, b));
    assert.equal(get(sb + 8), 2);
    assert.equal(view.getUint16(get(sb), true), 0x4241);
    // Different first bytes must terminate equality even when bit 31 of the length is set.
    set(a + 8, 0x80000000);
    set(b + 8, 0x80000000);
    assert.equal(e.equal(a, b), 0);
    set(b + 8, 1);
    const before = e.alloc(8);
    trap(() => e.strNew(0, 0xfffffff8));
    set(a + 8, 0xffffffff);
    trap(() => e.concat(a, b));
    trap(() => e.append(sb, a));
    set(a + 8, 0xfffffff7);
    trap(() => e.concat(a, b));
    trap(() => e.append(sb, a));
    set(sb + 4, 0x80000000);
    set(a + 8, 0x80000000);
    trap(() => e.append(sb, a));
    assert.equal(e.alloc(1), before + 8);
    assert.equal(get(sb + 8), 2);
    process.stdout.write('ok');
  } else if (mode === 'boxref') {
    // r0=10 (not 999), r1=100 (mutated via UNBOX_TO_REF), r2=30, scalarRead=20 => 160n
    assert.equal(e.probeBoxStruct(10n, 20n, 30n), 160n);
    process.stdout.write('ok');
  } else if (mode === 'rawElements') {
    const array = e.fill(-7, 42);
    const view = new DataView(e.memory.buffer);
    // Length, element size, then the packed elements.
    assert.deepEqual([0, 4, 8, 12].map(offset => view.getInt32(array + offset, true)), [2, 4, -7, 42]);
    process.stdout.write('ok');
  } else if (mode === 'boxedType') {
    assert.deepEqual([e.isBoxed(), e.isOther()], [1, 0]);
    assert.deepEqual([e.intIsInt(), e.intIsBool(), e.intIsBoxed(), e.boxedIsInt()], [1, 0, 0, 0]);
    process.stdout.write('ok');
  } else if (mode === 'enumPayload') {
    for (const flag of [0, 1]) {
      const args = [flag, -123456789, -(1n << 40n)];
      assert.deepEqual([e.field0(...args), e.field1(...args), e.field2(...args)], args);
    }
    process.stdout.write('ok');
  } else {
    const receiver = new DataView(e.memory.buffer, 1024, 4);
    // Definition order assigns IDs 1 (interface), 2 (named), 3 (closure).
    receiver.setUint32(0, 2, true);
    assert.equal(e.dispatch(1024, 7), 42);
    assert.equal(e.add2(1024, 7), 43);
    assert.equal(e.add3(1024, 7), 44);
    assert.equal(e.add4(1024, 7), 45);
    receiver.setUint32(0, 3, true);
    assert.equal(e.dispatch(1024, 7), 99);
    receiver.setUint32(0, 4, true);
    assert.throws(() => e.dispatch(1024, 7), /panic/);
    process.stdout.write('ok');
  }
}).catch(error => { console.error(error); process.exit(1); });
"""

@Test
class WasmBinaryTest {
    @TestCase
    func activeDataFitsAtInstantiation(): Unit {
        let mod = WasmModuleBuilder()
        mod.addExport("memory", WASM_EXPORT_MEMORY, 0)
        mod.addData(Array<UInt8>(1047553, repeat: 42))
        runProbe(mod.finish(), "data", "ok")
        mod.maxPages = 16
        let _ = @ExpectThrows[IllegalArgumentException](mod.finish())
    }

    @TestCase
    func rejectsInvalidMemoryLimits(): Unit {
        let mod = WasmModuleBuilder()
        mod.initialPages = 1
        mod.maxPages = 0
        let _ = @ExpectThrows[IllegalArgumentException](mod.finish())
        mod.maxPages = 65537
        let _ = @ExpectThrows[IllegalArgumentException](mod.finish())
        mod.maxPages = 65536
        @Expect(!mod.finish().isEmpty())
    }

    @TestCase
    func dataRequiresPowerOfTwoAlignment(): Unit {
        let mod = WasmModuleBuilder()
        let _ = @ExpectThrows[IllegalArgumentException](mod.addData([1], align: 3))
        let _ = @ExpectThrows[IllegalArgumentException](mod.addData([1], align: 0))
        @Expect(mod.addData([1], align: 1), 1024u32)
        @Expect(mod.addData([1], align: 8), 1032u32)
    }

    @TestCase
    func rejectsDataPaddingAndEndOverflowWithoutMovingCursor(): Unit {
        let mod = WasmModuleBuilder()
        // Sparse alignments place the cursor at 0xfffffff1 with only 28 bytes.
        var alignment = 0x80000000u32
        while (alignment >= 16) {
            mod.addData([1], align: alignment)
            alignment >>= 1
        }
        let _ = @ExpectThrows[IllegalArgumentException](mod.currentDataEnd())
        let _ = @ExpectThrows[IllegalArgumentException](mod.addData([1], align: 16))
        let _ = @ExpectThrows[IllegalArgumentException](mod.addData(Array<UInt8>(15, repeat: 0), align: 1))
        @Expect(mod.addData([1], align: 1), 0xfffffff1u32)
    }

    @TestCase
    func highMemory32AddressesAreI32BitPatterns(): Unit {
        let mod = WasmModuleBuilder()
        mod.maxPages = 65536
        let rt = WasmRuntime(mod)
        let _ = rt.gHeapPtr
        @Expect(mod.addData([42], align: 0x80000000), 0x80000000u32)
        func fits(action: () -> Unit): Bool {
            try { action(); true } catch (_: OverflowException) { false }
        }
        @Expect(fits({ => rt.finalizeHeapBase() }))
        @Expect(fits({ =>
            let bytes = mod.finish()
            // i32.const 0x80000000, end, one byte of data
            let suffix: Array<UInt8> = [0x41, 0x80, 0x80, 0x80, 0x80, 0x78, 0x0b, 1, 42]
            @Expect(bytes[bytes.size - suffix.size..], suffix)
        }))
        @Expect(fits({ => let _ = rt.fnPrintlnBool }))
        @Expect(fits({ => let _ = rt.fnPrintlnF64 }))
        @Expect(fits({ => let _ = rt.fnPanicDefault }))
    }

    @TestCase
    func rejectsUnrepresentableLengthsBeforeWriting(): Unit {
        let buf = ByteBuf()
        let _ = @ExpectThrows[IllegalArgumentException](buf.u32(-1i64))
        let _ = @ExpectThrows[IllegalArgumentException](buf.u32(4294967296i64))
        @Expect(buf.size(), 0)
        buf.u32(Int64(UInt32.Max))
        @Expect(buf.size(), 5)
    }

    @TestCase
    func localCountIncludesParameters(): Unit {
        let f = WasmFuncBuilder(0, UInt32.Max - 1)
        @Expect(f.addLocal(WASM_I32), UInt32.Max - 1)
        let _ = @ExpectThrows[IllegalArgumentException](f.addLocal(WASM_I32))
        @Expect(f.localTypes.size, 1)
        // Direct edits to the local list must also be checked at encode time.
        f.localTypes.add(WASM_I32)
        let _ = @ExpectThrows[IllegalArgumentException](f.encode())
    }

    @TestCase
    func rejectsLateImportsBeforeInterningTheirTypes(): Unit {
        let mod = WasmModuleBuilder()
        @Expect(mod.addFunc([], [])[0], 0u32)
        let _ = @ExpectThrows[IllegalArgumentException](mod.addImportFunc("cj", "late", [WASM_I64], []))
        @Expect(mod.internType([WASM_I32], []), 1u32)
        @Expect(mod.addFunc([], [])[0], 1u32)
    }

    @TestCase
    func globalReplacementChecksIndexAndType(): Unit {
        let mod = WasmModuleBuilder()
        let _ = @ExpectThrows[IllegalArgumentException](mod.setGlobalI32(0, 1))
        let idx = mod.addGlobal(WasmGlobalEntry(WASM_I64, true, initI64: 7))
        let before = mod.finish()
        let _ = @ExpectThrows[IllegalArgumentException](mod.setGlobalI32(idx, 1))
        @Expect(mod.finish(), before)
    }

    @TestCase
    func internedSignatureOwnsBothArrays(): Unit {
        let mod = WasmModuleBuilder()
        let params = [WASM_I32]
        let results = [WASM_I32]
        let (idx, f) = mod.addFunc(params, results)
        params[0] = WASM_I64
        results[0] = WASM_I64
        f.localGet(0)
        mod.addExport("identity", WASM_EXPORT_FUNC, idx)
        runProbe(mod.finish(), "signature", "ok")
    }

    @TestCase
    func indirectCallWithoutStaticTargetsHasAnEmptyTable(): Unit {
        let mod = WasmModuleBuilder()
        let ty = mod.internType([], [])
        let (idx, f) = mod.addFunc([WASM_I32], [])
        f.localGet(0)
        f.callIndirect(ty)
        mod.addExport("invoke", WASM_EXPORT_FUNC, idx)
        runProbe(mod.finish(), "emptyTable", "ok")
    }

    @TestCase
    func emitsValidHeaderAndExportedAddFunction(): Unit {
        let mod = WasmModuleBuilder()
        let (fnAdd, f) = mod.addFunc([WASM_I64, WASM_I64], [WASM_I64])
        f.localGet(0u32)
        f.localGet(1u32)
        f.op(0x7Cu8) // i64.add
        mod.addExport("add", WASM_EXPORT_FUNC, fnAdd)
        mod.addExport("memory", WASM_EXPORT_MEMORY, 0u32)

        let bytes = mod.finish()
        @Assert(bytes.size > 16)
        // WebAssembly magic \0asm + version 1
        @Assert(bytes[0], 0x00u8)
        @Assert(bytes[1], 0x61u8)
        @Assert(bytes[2], 0x73u8)
        @Assert(bytes[3], 0x6Du8)
        @Assert(bytes[4], 0x01u8)
        @Assert(bytes[5], 0x00u8)
        @Assert(bytes[6], 0x00u8)
        @Assert(bytes[7], 0x00u8)
    }

    @TestCase
    func runtimeHelpersEmitCleanModule(): Unit {
        let mod = WasmModuleBuilder()
        let rt = WasmRuntime(mod)
        let (fnMain, f) = mod.addFunc([], [WASM_I64])
        f.i64Const(42)
        f.call(rt.fnPrintlnI64)
        f.i64Const(0)
        mod.addExport("main", WASM_EXPORT_FUNC, fnMain)
        mod.addExport("memory", WASM_EXPORT_MEMORY, 0u32)
        rt.finalizeHeapBase()

        let bytes = mod.finish()
        @Assert(bytes.size > 100)
        @Assert(bytes[0], 0x00u8)
        @Assert(bytes[1], 0x61u8)
    }

    private func runProbe(bytes: Array<UInt8>, mode: String, expected: String): Unit {
        let root = Directory.createTemp(getTempDirectory())
        try {
            let wasm = root.join("probe.wasm")
            let runner = root.join("probe.js")
            File.writeTo(wasm, bytes)
            File.writeTo(runner, runtimeProbeRunner.toArray())
            let (rc, out, err) = executeWithOutput("node", [runner.toString(), wasm.toString(), mode])
            if (rc != 0) { println(String.fromUtf8(err)) }
            @Expect(rc, 0)
            @Expect(String.fromUtf8(out), expected)
        } finally {
            remove(root, recursive: true)
        }
    }

    @TestCase
    func wasm32StringBuilderCapacityIsCheckedBeforeNarrowing(): Unit {
        runProbe(BuildRuntimeProbe(), "capacity", "ok")
    }

    @TestCase
    func wasm32UnsignedSizesAndNativeValues(): Unit {
        let emitted = BuildLoweringProbe(nativeSizes: true)
        @Assert(emitted.diagnostics.isEmpty())
        runProbe(emitted.wasmBytes, "native", "ok")
    }

    @TestCase
    func wasm32FormatsUIntNativeWithoutSignExtension(): Unit {
        let emitted = BuildLoweringProbe(nativeFormat: true)
        @Assert(emitted.diagnostics.isEmpty())
        runProbe(emitted.wasmBytes, "format", "ok")
    }

    @TestCase
    func wasm32VectorSizeFitsAnUnsignedAddress(): Unit {
        @Expect(BuildLoweringProbe(vectorLength: Some(536870912u64)).ok)
        for (count in [1073741824u64, 4294967297u64]) {
            let emitted = BuildLoweringProbe(vectorLength: Some(count))
            @Expect(!emitted.ok)
            @Expect(emitted.diagnostics.contains("VArray layout exceeds wasm32 address space"))
        }
    }

    @TestCase
    func wasm32VectorOffsetIsCheckedBeforeMultiplication(): Unit {
        let valid = BuildLoweringProbe(vectorLength: Some(536870913u64), vectorIndex: Some(536870912u64))
        @Expect(valid.ok)
        let tooLarge = BuildLoweringProbe(vectorLength: Some(1073741825u64), vectorIndex: Some(1073741824u64))
        @Expect(!tooLarge.ok)
        @Expect(tooLarge.diagnostics.contains("VArray offset exceeds wasm32 address space"))
    }

    @TestCase
    func integerPowersRespectOverflowStrategy(): Unit {
        let emitted = BuildLoweringProbe(powers: true)
        @Assert(emitted.ok)
        runProbe(emitted.wasmBytes, "powers", "ok")
    }

    @TestCase
    func checkedArithmeticRequiresOptionLowering(): Unit {
        let emitted = BuildLoweringProbe(checkedAdd: true)
        @Expect(!emitted.ok)
        @Expect(emitted.diagnostics.contains("checked arithmetic requires Option lowering: Add"))
        @Expect(emitted.diagnostics.contains("unsupported CHIR intrinsic: OVERFLOW_CHECKED_ADD"))
    }

    @TestCase
    func runeCastsValidateBeforeNarrowing(): Unit {
        runProbe(BuildLoweringProbe(runeCasts: true).wasmBytes, "runeCasts", "ok")
    }

    @TestCase
    func unsignedNegationSaturatesAtZero(): Unit {
        runProbe(BuildLoweringProbe(unsignedNeg: true).wasmBytes, "saturatingNeg", "ok")
    }

    @TestCase
    func unsignedNegationThrowsOnNonzeroUInt64(): Unit {
        runProbe(BuildLoweringProbe(unsignedNeg: true).wasmBytes, "throwingNeg", "ok")
    }

    @TestCase
    func numericCastsAndExternalCallsRunInWasm(): Unit {
        let emitted = BuildLoweringProbe()
        @Assert(emitted.diagnostics.isEmpty())
        runProbe(emitted.wasmBytes, "lowering", "ok")
    }

    @TestCase
    func unrelatedConstructorsAreNotRuntimeStubs(): Unit {
        for (name in ["_CNat10ErrorMeter6<init>Hv", "_CNat14ExceptionMeter6<init>Hv", "_CN4demo5Error6<init>Hv"]) {
            let emitted = BuildLoweringProbe(unsupported: name)
            @Expect(!emitted.ok)
            @Expect(emitted.diagnostics.contains("unsupported external call: " + name))
        }
    }

    @TestCase
    func coreInitializersAndThrowableConstructorsAreAccepted(): Unit {
        for (name in ["_CGPatiiHv", "_CGPatilHv", "_CNat9Exception6<init>HRNat6StringE",
            "_CNat24IllegalArgumentException6<init>Hv", "_CNat17OverflowException6<init>HRNat6StringE"]) {
            let emitted = BuildLoweringProbe(unsupported: name)
            @Expect(emitted.diagnostics.isEmpty(), true)
            @Expect(emitted.ok)
        }
    }

    @TestCase
    func otherInitializersAndConstructorsAreReported(): Unit {
        for (name in ["_CGPaciiHv", "_CGPbgilHv", "_CGP4demoiiHv", "_CGPatfiHv", "_CGPatiiHvE", "_CGVat5valueHv",
            "_CNat9Exception6<init>HRNat6StringERNat9ExceptionE", "_CNat9Exception6<init>HRNat9ExceptionE",
            "_CNat8MyObject6<init>Hv", "_CNat18StackOverflowError6<init>Hv"]) {
            let emitted = BuildLoweringProbe(unsupported: name)
            @Expect(!emitted.ok)
            @Expect(emitted.wasmBytes.isEmpty())
            @Expect(String.join(emitted.diagnostics, delimiter: ";").contains("unsupported external call: " + name))
        }
    }

    @TestCase
    func absoluteValuesAndReservedMemoryExport(): Unit {
        let emitted = BuildAbsProbe()
        @Assert(emitted.diagnostics.isEmpty(), true)
        @Expect(emitted.exportedNames, ["abs32", "abs64", "fabs32", "fabs64", "memory"])
        runProbe(emitted.wasmBytes, "abs", "ok")
    }

    @TestCase
    func runeToStringEncodesScalarsAndRejectsSurrogates(): Unit {
        runProbe(BuildRuntimeProbe(), "runes", "41,c2a2,e4b8ad,f09f9880,ed9fbf,ee8080")
    }

    @TestCase
    func floatToStringMatchesNativeSpecialValues(): Unit {
        runProbe(BuildRuntimeProbe(), "floats", "inf,-inf,nan,-0.000000,0.000000,-1.500000," +
            "0.007812,0.023438,-0.000000,0.000002,0.123456,1.000000,0.999999,0.000000")
    }

    @TestCase
    func allocatorGrowsByPagesAndTrapsOnOverflow(): Unit {
        runProbe(BuildRuntimeProbe(), "alloc", "ok")
    }

    @TestCase
    func rawArrayChecksLengthAndSizeBeforeAllocating(): Unit {
        runProbe(BuildRuntimeProbe(), "array", "ok")
    }

    @TestCase
    func stringAndBuilderLengthsCannotWrap(): Unit {
        runProbe(BuildRuntimeProbe(), "strings", "ok")
    }

    @TestCase
    func virtualDispatchMatchedCallsSkipPanicAndUnmatchedCallsTrap(): Unit {
        runProbe(BuildVirtualDispatchProbe(), "dispatch", "ok")
    }

    @TestCase
    func boxUnboxToRefDereferencesAggregatePayloadAndPreservesScalarSlot(): Unit {
        runProbe(BuildBoxUnboxRefProbe(), "boxref", "ok")
    }

    @TestCase
    func boxedStructCarriesItsTypeId(): Unit {
        runProbe(BuildBoxedTypeTestProbe(), "boxedType", "ok")
    }

    @TestCase
    func enumPayloadsReadBackThroughConstructorTuple(): Unit {
        runProbe(BuildEnumPayloadProbe(), "enumPayload", "ok")
    }

    @TestCase
    func rawArrayElementStoresSkipTheHeader(): Unit {
        runProbe(BuildRawArrayElementProbe(), "rawElements", "ok")
    }

    @TestCase
    func compactTrapsAndAnnotationElisionShrinkWasmBinary(): Unit {
        let buildArith = { compact: Bool, markNeverOverflow: Bool =>
            let types = ChirTypeArena()
            let pkg = ChirArenaPackage(types, name: "trap_compact")
            var i64Row = TypeSlot()
            i64Row.kind = UInt8(TypeKindIndex(TypeKind.TYPE_INT64))
            let i64Ty = types.InternType(i64Row, [])
            var fnSigRow = TypeSlot()
            fnSigRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_FUNC))
            let fnSig = types.InternType(fnSigRow, [i64Ty, i64Ty, i64Ty])
            var fnRow = FuncSlot()
            fnRow.name = types.strings.Intern("checkedAddDiv")
            fnRow.sourceName = fnRow.name
            fnRow.signature = fnSig
            fnRow.defined = true
            let fnId = types.AddFunction(fnRow)
            let body = ChirFuncArena(types, functionId: fnId)
            let group = body.CreateGroup()
            let entry = body.CreateBlock(group)
            body.SetRootGroup(group)
            body.SetGroupEntry(group, entry)
            let p0 = body.CreateValue(ARENA_PARAMETER, i64Ty, meta: 0)
            let p1 = body.CreateValue(ARENA_PARAMETER, i64Ty, meta: 1)
            let sum = body.CreateValue(ARENA_LOCAL, i64Ty)
            let ret = body.CreateValue(ARENA_LOCAL, i64Ty)
            body.SetGroupParameters(group, [p0, p1], returnValue: ret)
            let addExpr = body.AppendExpr(entry, ExprKind.ADD, [p0, p1], result: sum, payload: [3u64])
            let divExpr = body.AppendExpr(entry, ExprKind.DIV, [sum, p1], result: ret, payload: [3u64])
            if (markNeverOverflow) {
                body.SetExprAnnotations(addExpr, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1u64)])
                body.SetExprAnnotations(divExpr, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO, 1u64)])
            }
            body.AppendExpr(entry, ExprKind.EXIT, [])
            body.Freeze(verify: true)
            pkg.AddFunctionBody(fnId, body)
            let exports = HashMap<String, String>([("checkedAddDiv", "checkedAddDiv")])
            let res = EmitChirPackageToWasm(pkg, options: WasmEmitOptions(exportMap: exports, compactTraps: compact))
            @Assert(res.ok)
            res.wasmBytes
        }
        let verboseChecked = buildArith(false, false)
        let compactChecked = buildArith(true, false)
        let elidedCompact = buildArith(true, true)
        @Expect(compactChecked.size < verboseChecked.size, true)
        @Expect(elidedCompact.size < compactChecked.size, true)
        // Verify compact trap module still executes and traps on div-by-zero via cj.panic.
        let root = Directory.createTemp(getTempDirectory())
        try {
            let wasmCompact = root.join("compact.wasm")
            let wasmElided = root.join("elided.wasm")
            let js = root.join("check.js")
            File.writeTo(wasmCompact, compactChecked)
            File.writeTo(wasmElided, elidedCompact)
            let script = """
const fs = require('fs');
const assert = require('assert').strict;
(async () => {
  const imports = { cj: { print() {}, panic() { throw new Error('panic'); } } };
  const c = (await WebAssembly.instantiate(fs.readFileSync(process.argv[2]), imports)).instance.exports;
  assert.equal(c.checkedAddDiv(20n, 4n), 6n);
  assert.throws(() => c.checkedAddDiv(20n, 0n), /panic/);
  const e = (await WebAssembly.instantiate(fs.readFileSync(process.argv[3]), imports)).instance.exports;
  assert.equal(e.checkedAddDiv(20n, 4n), 6n);
  process.stdout.write('ok');
})().catch(err => { console.error(err); process.exit(1); });
"""
            File.writeTo(js, script.toArray())
            let (rc, out, err) = executeWithOutput("node", [js.toString(), wasmCompact.toString(), wasmElided.toString()])
            if (rc != 0) { println(String.fromUtf8(err)) }
            @Expect(rc, 0)
            @Expect(String.fromUtf8(out), "ok")
        } finally {
            remove(root, recursive: true)
        }
    }

    @TestCase
    func demandDrivenAllocatorAndRuntimePruning(): Unit {
        let buildPureAdd = { requireHostAlloc: Bool =>
            let types = ChirTypeArena()
            let pkg = ChirArenaPackage(types, name: "pure_add")
            let i64Ty = types.GetInt64Ty()
            var fnRow = FuncSlot()
            fnRow.name = types.strings.Intern("pureAdd")
            fnRow.sourceName = fnRow.name
            fnRow.signature = types.GetFuncTy([i64Ty, i64Ty], i64Ty)
            fnRow.defined = true
            let fnId = types.AddFunction(fnRow)
            let body = ChirFuncArena(types, functionId: fnId)
            let group = body.CreateGroup()
            let entry = body.CreateBlock(group)
            body.SetRootGroup(group)
            body.SetGroupEntry(group, entry)
            let p0 = body.CreateValue(ARENA_PARAMETER, i64Ty, meta: 0)
            let p1 = body.CreateValue(ARENA_PARAMETER, i64Ty, meta: 1)
            let ret = body.CreateValue(ARENA_LOCAL, i64Ty)
            body.SetGroupParameters(group, [p0, p1], returnValue: ret)
            // OverflowStrategy.WRAPPING (2) -> no panic helper needed, no allocation needed.
            body.AppendExpr(entry, ExprKind.ADD, [p0, p1], result: ret, payload: [2u64])
            body.AppendExpr(entry, ExprKind.EXIT, [])
            body.Freeze(verify: true)
            pkg.AddFunctionBody(fnId, body)
            let exports = HashMap<String, String>([("pureAdd", "pureAdd")])
            let res = EmitChirPackageToWasm(pkg, options: WasmEmitOptions(
                exportMap: exports, requireHostAlloc: requireHostAlloc))
            @Assert(res.ok)
            res
        }

        let buildAllocating = { =>
            let types = ChirTypeArena()
            let pkg = ChirArenaPackage(types, name: "alloc_box")
            let i64Ty = types.GetInt64Ty()
            let boxI64Ty = { =>
                var boxRow = TypeSlot()
                boxRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_BOXTYPE))
                let innerBox = types.InternType(boxRow, [i64Ty])
                var refRow = TypeSlot()
                refRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_REFTYPE))
                types.InternType(refRow, [innerBox])
            }()
            var fnRow = FuncSlot()
            fnRow.name = types.strings.Intern("boxRoundTrip")
            fnRow.sourceName = fnRow.name
            fnRow.signature = types.GetFuncTy([i64Ty], i64Ty)
            fnRow.defined = true
            let fnId = types.AddFunction(fnRow)
            let body = ChirFuncArena(types, functionId: fnId)
            let group = body.CreateGroup()
            let entry = body.CreateBlock(group)
            body.SetRootGroup(group)
            body.SetGroupEntry(group, entry)
            let p0 = body.CreateValue(ARENA_PARAMETER, i64Ty, meta: 0)
            let boxed = body.CreateValue(ARENA_LOCAL, boxI64Ty)
            let ret = body.CreateValue(ARENA_LOCAL, i64Ty)
            body.SetGroupParameters(group, [p0], returnValue: ret)
            body.AppendExpr(entry, ExprKind.BOX, [p0], result: boxed)
            body.AppendExpr(entry, ExprKind.UNBOX_TO_VALUE, [boxed], result: ret)
            body.AppendExpr(entry, ExprKind.EXIT, [])
            body.Freeze(verify: true)
            pkg.AddFunctionBody(fnId, body)
            let exports = HashMap<String, String>([("boxRoundTrip", "boxRoundTrip")])
            let res = EmitChirPackageToWasm(pkg, options: WasmEmitOptions(exportMap: exports))
            @Assert(res.ok)
            res
        }

        let pureRes = buildPureAdd(false)
        let hostAllocRes = buildPureAdd(true)
        let allocRes = buildAllocating()

        // Allocation-free module omits cj_alloc; host-alloc and allocating modules retain it.
        @Expect(pureRes.exportedNames, ["pureAdd", "memory"])
        @Expect(hostAllocRes.exportedNames.contains("cj_alloc"), true)
        @Expect(allocRes.exportedNames.contains("cj_alloc"), true)
        // Pruning dead allocator, heap global, indirect table, and unused imports shrinks pure binary.
        @Expect(pureRes.wasmBytes.size < hostAllocRes.wasmBytes.size, true)

        // Verify sections, zero-import instantiation, and runtime semantics in Node.js.
        let root = Directory.createTemp(getTempDirectory())
        try {
            let purePath = root.join("pure.wasm")
            let hostPath = root.join("host_alloc.wasm")
            let allocPath = root.join("alloc.wasm")
            let jsPath = root.join("verify.js")
            File.writeTo(purePath, pureRes.wasmBytes)
            File.writeTo(hostPath, hostAllocRes.wasmBytes)
            File.writeTo(allocPath, allocRes.wasmBytes)
            let script = """
const fs = require('fs');
const assert = require('assert').strict;
function sectionIds(buf) {
  const ids = [];
  let pos = 8;
  while (pos < buf.length) {
    const id = buf[pos++];
    let size = 0, shift = 0;
    while (true) {
      const b = buf[pos++];
      size |= (b & 0x7f) << shift;
      if ((b & 0x80) === 0) break;
      shift += 7;
    }
    ids.push(id);
    pos += size;
  }
  return ids;
}
(async () => {
  const pureBuf = fs.readFileSync(process.argv[2]);
  const hostBuf = fs.readFileSync(process.argv[3]);
  const allocBuf = fs.readFileSync(process.argv[4]);

  // 1. Allocation-free module has ZERO imports, NO table (4), NO globals (6), NO elem (9), NO cj_alloc.
  const pureMod = new WebAssembly.Module(pureBuf);
  assert.equal(WebAssembly.Module.imports(pureMod).length, 0);
  const pureSections = sectionIds(pureBuf);
  assert.equal(pureSections.includes(2), false, 'unused import section should be omitted');
  assert.equal(pureSections.includes(4), false, 'unused table section should be omitted');
  assert.equal(pureSections.includes(6), false, 'unused gHeapPtr global section should be omitted');
  assert.equal(pureSections.includes(9), false, 'unused element section should be omitted');
  const pureInst = await WebAssembly.instantiate(pureMod, {});
  assert.equal(pureInst.exports.cj_alloc, undefined);
  assert.equal(pureInst.exports.pureAdd(19n, 23n), 42n);

  // 2. Explicit requireHostAlloc materializes gHeapPtr (section 6) and exports cj_alloc.
  const hostSections = sectionIds(hostBuf);
  assert.equal(hostSections.includes(6), true, 'host-alloc module must emit gHeapPtr global');
  const { instance: hostInst } = await WebAssembly.instantiate(hostBuf, {});
  assert.equal(typeof hostInst.exports.cj_alloc, 'function');
  const p1 = hostInst.exports.cj_alloc(16);
  const p2 = hostInst.exports.cj_alloc(16);
  assert.ok(p1 >= 4096 && p2 >= p1 + 16);
  assert.equal(hostInst.exports.pureAdd(10n, 32n), 42n);

  // 3. Allocating module retains cj_alloc and executes heap BOX/UNBOX cleanly.
  const allocSections = sectionIds(allocBuf);
  assert.equal(allocSections.includes(6), true, 'allocating module must emit gHeapPtr global');
  const { instance: allocInst } = await WebAssembly.instantiate(allocBuf, {});
  assert.equal(typeof allocInst.exports.cj_alloc, 'function');
  assert.equal(allocInst.exports.boxRoundTrip(123456789n), 123456789n);
  process.stdout.write('ok');
})().catch(err => { console.error(err); process.exit(1); });
"""
            File.writeTo(jsPath, script.toArray())
            let (rc, out, err) = executeWithOutput("node", [jsPath.toString(), purePath.toString(),
                hostPath.toString(), allocPath.toString()])
            if (rc != 0) { println(String.fromUtf8(err)) }
            @Expect(rc, 0)
            @Expect(String.fromUtf8(out), "ok")
        } finally {
            remove(root, recursive: true)
        }
    }
}

@Test
class WasmLookupTest {
    private func emitValueProbe(source: String, indexed!: Bool = false): WasmEmitResult {
        let types = ChirTypeArena()
        let ty = types.GetInt32Ty()
        var global = GlobalSlot()
        global.typeId = types.GetRefTy(ty)
        let gid = types.AddGlobal(global)
        var fn = FuncSlot()
        fn.name = types.strings.Intern("probe")
        fn.signature = types.GetFuncTy([], ty)
        fn.defined = true
        let body = ChirFuncArena(types, functionId: types.AddFunction(fn))
        let root = body.CreateGroup()
        let entry = body.CreateBlock(root)
        body.SetRootGroup(root)
        body.SetGroupEntry(root, entry)
        let ptr = body.CreateValue(ARENA_GLOBAL, global.typeId, meta: gid)
        let zero = body.CreateValue(ARENA_LITERAL, ty, meta: types.InternIntConstant(ty, 0))
        let ret = body.CreateValue(ARENA_LOCAL, ty)
        if (source != "missing return") { body.SetGroupParameters(root, [], returnValue: ret) }
        match (source) {
            case "missing return" | "undefined return" => ()
            case "local" => body.AppendExpr(entry, ExprKind.CONSTANT, [body.CreateValue(ARENA_LOCAL, ty)], result: ret)
            case "parameter" => body.AppendExpr(entry, ExprKind.CONSTANT, [body.CreateValue(ARENA_PARAMETER, ty)], result: ret)
            case "global" => body.AppendExpr(entry, ExprKind.CONSTANT, [ptr], result: ret)
            case "load" => body.AppendExpr(entry, ExprKind.LOAD, [ptr], result: ret)
            case "store" =>
                body.AppendExpr(entry, ExprKind.STORE, [zero, ptr])
                body.AppendExpr(entry, ExprKind.CONSTANT, [zero], result: ret)
            case "literal" =>
                var invalid = ConstSlot()
                invalid.kind = 255u8
                invalid.typeId = ty
                let literal = body.CreateValue(ARENA_LITERAL, ty, meta: types.InternConstant(invalid))
                body.AppendExpr(entry, ExprKind.CONSTANT, [literal], result: ret)
            case _ => body.AppendExpr(entry, ExprKind.CONSTANT, [zero], result: ret)
        }
        body.AppendExpr(entry, ExprKind.EXIT, [])
        let globals: Array<GlobalId> = if (indexed) { [gid] } else { [] }
        EmitChirWirePackageToWasm(ChirArenaWirePackage("probe", types, [body], globals: globals))
    }

    @TestCase
    func undefinedValuesCannotBecomeZero(): Unit {
        @Expect(emitValueProbe("zero").ok)
        for (source in ["local", "parameter", "missing return", "undefined return", "literal"]) {
            let result = emitValueProbe(source)
            @Expect(!result.ok)
            @Expect(result.wasmBytes.isEmpty())
            @Expect(String.join(result.diagnostics).contains("CHIR"))
        }
    }

    @TestCase
    func unindexedGlobalAccessIsRejected(): Unit {
        for (source in ["global", "load", "store"]) {
            @Expect(emitValueProbe(source, indexed: true).ok)
            let result = emitValueProbe(source)
            @Expect(!result.ok)
            @Expect(result.wasmBytes.isEmpty())
            @Expect(String.join(result.diagnostics).contains("global"))
        }
    }

    @TestCase
    func missingSuccessorCannotAliasEntry(): Unit {
        let body = ChirFuncArena(ChirTypeArena())
        let group = body.CreateGroup()
        let entry = body.CreateBlock(group)
        let missing = body.CreateBlock(group)
        let indices = HashMap<BlockId, Int32>()
        indices[entry] = 0
        @Expect(blockTargetIndex(body, body.ReadBlock(entry).value, indices), 0i32)
        let err = @ExpectThrows[IllegalArgumentException](blockTargetIndex(body, body.ReadBlock(missing).value, indices))
        @Expect((err?.message ?? "").contains("successor"))
    }

    private func emitProbe(extraParam!: Bool = false, occupySlot!: Bool = false): WasmEmitResult {
        let types = ChirTypeArena()
        var fn = FuncSlot()
        fn.name = types.strings.Intern("probe")
        fn.signature = types.GetFuncTy([], types.GetUnitTy())
        fn.defined = true
        let id = types.AddFunction(fn)
        let body = ChirFuncArena(types, functionId: id)
        let root = body.CreateGroup()
        let entry = body.CreateBlock(root)
        body.SetRootGroup(root)
        body.SetGroupEntry(root, entry)
        if (extraParam) {
            body.SetGroupParameters(root, [body.CreateValue(ARENA_PARAMETER, types.GetInt32Ty(), meta: 0)])
        } else {
            func materialize(fid: FuncId): Unit {
                let value = body.CreateValue(ARENA_FUNCTION, fn.signature, meta: fid)
                body.AppendExpr(entry, ExprKind.CONSTANT, [value], result: body.CreateValue(ARENA_LOCAL, fn.signature))
            }
            if (occupySlot) { materialize(id) }
            var decl = FuncSlot()
            decl.name = types.strings.Intern("external")
            decl.signature = fn.signature
            materialize(types.AddFunction(decl))
        }
        body.AppendExpr(entry, ExprKind.EXIT, [])
        EmitChirWirePackageToWasm(ChirArenaWirePackage("probe", types, [body]))
    }

    @TestCase
    func missingFunctionCannotAliasTableSlotZero(): Unit {
        for (occupied in [false, true]) {
            let result = emitProbe(occupySlot: occupied)
            @Expect(!result.ok)
            @Expect(result.wasmBytes.isEmpty())
            @Expect(String.join(result.diagnostics).contains("function table"))
        }
    }

    private func emitGenericCall(argKind: TypeKind): WasmEmitResult {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "generic")
        let argTy = types.GetBuiltinTy(argKind)
        var genericRow = TypeSlot()
        genericRow.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
        let genericTy = types.InternType(genericRow, [])
        func addFunction(name: String, ty: ChirTypeId): (FuncId, ChirFuncArena, BlockId, ValId, ValId) {
            var fn = FuncSlot()
            fn.name = types.strings.Intern(name)
            fn.sourceName = fn.name
            fn.signature = types.GetFuncTy([ty], ty)
            fn.defined = true
            let id = types.AddFunction(fn)
            let body = ChirFuncArena(types, functionId: id)
            let root = body.CreateGroup()
            let entry = body.CreateBlock(root)
            body.SetRootGroup(root)
            body.SetGroupEntry(root, entry)
            let param = body.CreateValue(ARENA_PARAMETER, ty, meta: 0)
            let ret = body.CreateValue(ARENA_LOCAL, ty)
            body.SetGroupParameters(root, [param], returnValue: ret)
            return (id, body, entry, param, ret)
        }
        let (identity, identityBody, identityEntry, identityParam, identityRet) = addFunction("identity", genericTy)
        identityBody.AppendExpr(identityEntry, ExprKind.CAST_TO_GENERIC, [identityParam], result: identityRet)
        identityBody.AppendExpr(identityEntry, ExprKind.EXIT, [])
        identityBody.Freeze()
        pkg.AddFunctionBody(identity, identityBody)
        let (caller, body, entry, param, ret) = addFunction("caller", argTy)
        let callee = body.CreateValue(ARENA_FUNCTION, types.ReadFunction(identity).signature, meta: identity)
        body.AppendExpr(entry, ExprKind.APPLY, [callee, param], result: ret)
        body.AppendExpr(entry, ExprKind.EXIT, [])
        body.Freeze()
        pkg.AddFunctionBody(caller, body)
        EmitChirPackageToWasm(pkg, options: WasmEmitOptions(exportMap: HashMap<String, String>([("caller", "caller")])))
    }

    @TestCase
    func genericCallWithWiderArgumentIsReported(): Unit {
        @Expect(emitGenericCall(TypeKind.TYPE_INT32).ok)
        for (kind in [TypeKind.TYPE_INT64, TypeKind.TYPE_FLOAT64]) {
            let result = emitGenericCall(kind)
            @Expect(result.ok, false)
            @Expect(String.join(result.diagnostics, delimiter: ";").contains("unsupported call signature: identity"))
        }
    }

    // probe(a, b) ends its entry block with `terminator`. Both successors just exit.
    private func emitTerminatorProbe(
        terminator: (ChirFuncArena, BlockId, ValId, ValId, UInt32, UInt32) -> Unit): WasmEmitResult {
        let types = ChirTypeArena()
        let pkg = ChirArenaPackage(types, name: "terminator")
        let ty = types.GetBuiltinTy(TypeKind.TYPE_INT64)
        var fn = FuncSlot()
        fn.name = types.strings.Intern("probe")
        fn.sourceName = fn.name
        fn.signature = types.GetFuncTy([ty, ty], ty)
        fn.defined = true
        let id = types.AddFunction(fn)
        let body = ChirFuncArena(types, functionId: id)
        let root = body.CreateGroup()
        let entry = body.CreateBlock(root)
        let normal = body.CreateBlock(root)
        let handler = body.CreateBlock(root)
        body.SetRootGroup(root)
        body.SetGroupEntry(root, entry)
        let a = body.CreateValue(ARENA_PARAMETER, ty, meta: 0)
        let b = body.CreateValue(ARENA_PARAMETER, ty, meta: 1)
        let ret = body.CreateValue(ARENA_LOCAL, ty)
        body.SetGroupParameters(root, [a, b], returnValue: ret)
        let zero = body.CreateValue(ARENA_LITERAL, ty, meta: types.InternIntConstant(ty, 0))
        body.AppendExpr(entry, ExprKind.CONSTANT, [zero], result: ret)
        terminator(body, entry, a, b, body.ReadBlock(normal).value, body.ReadBlock(handler).value)
        body.AppendExpr(normal, ExprKind.EXIT, [])
        body.AppendExpr(handler, ExprKind.EXIT, [])
        body.Freeze()
        pkg.AddFunctionBody(id, body)
        EmitChirPackageToWasm(pkg, options: WasmEmitOptions(exportMap: HashMap<String, String>([("probe", "probe")])))
    }

    private func expectHandlerRejected(result: WasmEmitResult): Unit {
        @Expect(!result.ok)
        @Expect(result.wasmBytes.isEmpty())
        @Assert(result.diagnostics.size, 1)
        @Expect(result.diagnostics[0].contains("unsupported exception handling in function 'probe'"))
        @Expect(result.diagnostics[0].contains("LLVM Wasm backend"))
    }

    @TestCase
    func everyTryTerminatorIsRejected(): Unit {
        for (kind in [ExprKind.TRY_APPLY, ExprKind.TRY_INVOKE, ExprKind.TRY_INVOKESTATIC, ExprKind.TRY_ADD,
            ExprKind.TRY_SUB, ExprKind.TRY_MUL, ExprKind.TRY_DIV, ExprKind.TRY_MOD, ExprKind.TRY_NEG, ExprKind.TRY_EXP,
            ExprKind.TRY_LSHIFT, ExprKind.TRY_RSHIFT, ExprKind.TRY_NUMERIC_CAST, ExprKind.TRY_INTRINSIC,
            ExprKind.TRY_ALLOCATE, ExprKind.TRY_RAW_ARRAY_ALLOCATE]) {
            expectHandlerRejected(emitTerminatorProbe({ body, entry, a, b, normal, handler =>
                let result = body.CreateValue(ARENA_LOCAL, body.ReadValue(a).typeId)
                body.AppendExpr(entry, kind, [a, b, normal, handler], result: result, payload: [2u64])
            }))
        }
    }

    @TestCase
    func raiseIsRejectedOnlyWithAHandler(): Unit {
        expectHandlerRejected(emitTerminatorProbe({ body, entry, a, _, _, handler =>
            body.AppendExpr(entry, ExprKind.RAISE_EXCEPTION, [a, handler])
        }))
        let uncaught = emitTerminatorProbe({ body, entry, a, _, _, _ =>
            body.AppendExpr(entry, ExprKind.RAISE_EXCEPTION, [a])
        })
        @Expect(uncaught.diagnostics.isEmpty(), true)
        @Expect(uncaught.ok)
    }

    @TestCase
    func plainArithmeticAndBranchesStillCompile(): Unit {
        for (kind in [ExprKind.ADD, ExprKind.SUB, ExprKind.MUL, ExprKind.DIV]) {
            let result = emitTerminatorProbe({ body, entry, a, b, normal, _ =>
                let value = body.CreateValue(ARENA_LOCAL, body.ReadValue(a).typeId)
                body.AppendExpr(entry, kind, [a, b], result: value, payload: [2u64])
                body.AppendExpr(entry, ExprKind.GOTO, [normal])
            })
            @Expect(result.diagnostics.isEmpty(), true)
            @Expect(result.ok)
        }
    }

    @TestCase
    func rootArityMustMatchSignature(): Unit {
        let result = emitProbe(extraParam: true)
        @Expect(!result.ok)
        @Expect(result.wasmBytes.isEmpty())
        @Expect(String.join(result.diagnostics).contains("arity"))
    }
}
