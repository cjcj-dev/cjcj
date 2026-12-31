package cjcj::codegen

import cjcj::basic.Linkage as BasicLinkage
import cjcj::basic.LinkageToInt as BasicLinkageIndex
import cjcj::chir.{ARENA_FUNCTION, ARENA_GLOBAL, ARENA_INVALID_ID, ARENA_LITERAL, ARENA_LOCAL, ARENA_PARAMETER,
    ArenaAnnotationSlot, ArenaEnumConstructorSlot, ArenaIntrinsicOrdinal, ArenaMemberSlot, ArenaSpan,
    ArenaVTableSlot, ArenaVirtualMethodSlot, Attribute, AttributeIndex, BlockId, CHIRMode, ChirArenaPackage,
    ChirFuncArena, ChirTypeArena, ChirTypeId, CustomDefKind, CustomDefKindIndex, DebugLocation, DefSlot, ExprId,
    ExprKind, FuncKind, FuncKindIndex, FuncSlot, GlobalSlot, GroupId, GroupSlot, IntrinsicKind, Linkage,
    LinkageToInt, ModalInfo, SourceExpr, SourceExprIndex, ToBinaryExprKind, ToExprKind, ToUnaryExprKind, ValId}
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}
import std.collection.ArrayList

// Keep the handles used by the tests and the module in the same ID space.
func CGFixture(name: String): ArenaCGDeclarations {
    ArenaCGDeclarations(ChirArenaPackage(ChirTypeArena(), name: name))
}

private func TypeIds(args: ArrayList<ArenaTypeRef>): Array<ChirTypeId> {
    args.toArray().map({ ty => ty.id })
}

private func AppendId(types: ChirTypeArena, span: ArenaSpan, id: UInt32): ArenaSpan {
    let ids = Array<UInt32>(Int64(span.len), { i => types.DeclarationIdAt(span, UInt32(i)) })
    types.StoreDeclarationIds(ids.concat([id]))
}

private func AttrBit(attr: Attribute): UInt64 { 1u64 << UInt64(AttributeIndex(attr) % 64) }

extend ArenaCGDeclarations {
    func FindFunction(name: String): ArenaFunction {
        for (fn in GetGlobalFunctions() where fn.GetIdentifier() == name) { return fn }
        throw IllegalStateException("Missing fixture function " + name)
    }

    func FindGlobal(name: String): ArenaGlobal {
        for (gv in GetGlobalVars() where gv.GetIdentifier() == name) { return gv }
        throw IllegalStateException("Missing fixture global " + name)
    }

    func GetVoidTy(): ArenaTypeRef { TypeAt(interner.GetVoidTy()) }
    func GetUInt16Ty(): ArenaTypeRef { TypeAt(interner.GetUInt16Ty()) }
    func GetUInt64Ty(): ArenaTypeRef { TypeAt(interner.GetUInt64Ty()) }
    func GetIntNativeTy(): ArenaTypeRef { TypeAt(interner.GetIntNativeTy()) }
    func GetUIntNativeTy(): ArenaTypeRef { TypeAt(interner.GetUIntNativeTy()) }
    func GetRuneTy(): ArenaTypeRef { TypeAt(interner.GetRuneTy()) }
    func GetBoxTy(ty: ArenaTypeRef): ArenaTypeRef { TypeAt(interner.GetBoxTy(ty.id)) }
    func GetVArrayTy(ty: ArenaTypeRef, size: UInt64): ArenaTypeRef { TypeAt(interner.GetVArrayTy(ty.id, size)) }
    func GetTupleTy(args: ArrayList<ArenaTypeRef>): ArenaTypeRef { TypeAt(interner.GetTupleTy(TypeIds(args))) }
    func WithModal(ty: ArenaTypeRef, modal: ModalInfo): ArenaTypeRef {
        TypeAt(interner.WithModal(ty.id, match (modal.local) {
            case CHIRMode.NONE => 0
            case CHIRMode.MAYBE => 1
            case CHIRMode.MUST => 2
        }))
    }
    func GetGenericTy(name: String, source: String, modal!: ModalInfo = ModalInfo()): ArenaTypeRef {
        WithModal(TypeAt(interner.InternGenericType(name, source)), modal)
    }
    func GetGenericTy(name: String): ArenaTypeRef { GetGenericTy(name, name) }

    func GetClassTy(def: ArenaDefinition, args: ArrayList<ArenaTypeRef>, modal!: ModalInfo = ModalInfo()): ArenaTypeRef {
        WithModal(TypeAt(interner.GetClassTy(def.id, TypeIds(args))), modal)
    }
    func GetStructTy(def: ArenaDefinition, args: ArrayList<ArenaTypeRef>): ArenaTypeRef {
        TypeAt(interner.GetStructTy(def.id, TypeIds(args)))
    }
    func GetEnumTy(def: ArenaDefinition, args: ArrayList<ArenaTypeRef>): ArenaTypeRef {
        TypeAt(interner.GetEnumTy(def.id, TypeIds(args)))
    }

    func Nominal(kind: CustomDefKind, owner: String, name: String, source!: String = "",
        isInterface!: Bool = false): ArenaDefinition {
        let arena = pkg.typeArena
        var def = DefSlot()
        def.kind = UInt8(CustomDefKindIndex(kind))
        def.packageName = arena.InternString(owner)
        let symbol = if (name.startsWith("$")) { name } else { "_" + name }
        def.name = arena.InternString(symbol)
        def.sourceName = if (source.isEmpty()) { def.name } else { arena.InternString(source) }
        def.isInterface = isInterface
        def.isExhaustive = kind == CustomDefKind.TYPE_ENUM
        return ArenaDefinition(this, arena.ReserveDefinition(def))
    }

    func CreateClassDef(owner: String, name: String, isClass!: Bool = true): ArenaDefinition {
        Nominal(CustomDefKind.TYPE_CLASS, owner, name, isInterface: !isClass)
    }

    func CreateClassDef(owner: String, name: String, source: String, isClass!: Bool = true): ArenaDefinition {
        Nominal(CustomDefKind.TYPE_CLASS, owner, name, source: source, isInterface: !isClass)
    }

    func CreateStructDef(owner: String, name: String): ArenaDefinition {
        Nominal(CustomDefKind.TYPE_STRUCT, owner, name)
    }

    func CreateEnumDef(owner: String, name: String): ArenaDefinition {
        Nominal(CustomDefKind.TYPE_ENUM, owner, name)
    }

    func CreateFunction(signature: ArenaTypeRef, name: String, srcCodeIdentifier!: String = "",
        rawMangledName!: String = "", packageName!: String = "",
        genericTypeParams!: ArrayList<ArenaTypeRef> = ArrayList<ArenaTypeRef>()): ArenaFunction {
        let arena = pkg.typeArena
        var fn = FuncSlot()
        fn.name = arena.InternString("@" + name)
        fn.sourceName = arena.InternString(srcCodeIdentifier)
        fn.linkageName = arena.InternString(rawMangledName)
        fn.packageName = arena.InternString(packageName)
        fn.signature = signature.id
        fn.kind = UInt8(FuncKindIndex(FuncKind.DEFAULT))
        fn.linkage = UInt8(LinkageToInt(Linkage.EXTERNAL))
        fn.genericParams = arena.StoreDeclarationIds(TypeIds(genericTypeParams))
        return FunctionReference(arena.AddFunction(fn))
    }

    func CreateGlobalVar(ty: ArenaTypeRef, name: String, srcCodeIdentifier!: String = "",
        rawMangledName!: String = "", packageName!: String = ""): ArenaGlobal {
        let arena = pkg.typeArena
        var gv = GlobalSlot()
        gv.name = arena.InternString("@" + name)
        gv.sourceName = arena.InternString(srcCodeIdentifier)
        gv.linkageName = arena.InternString(rawMangledName)
        gv.packageName = arena.InternString(packageName)
        gv.typeId = ty.id
        gv.linkage = UInt8(LinkageToInt(Linkage.EXTERNAL))
        let id = arena.AddGlobal(gv)
        pkg.globals.add(id)
        return GlobalReference(id, gv.name, ty.id)
    }
}

extend ArenaDefinition {
    private prop arena: ChirTypeArena { get() { decls.pkg.typeArena } }

    func SetType(ty: ArenaTypeRef): Unit {
        var def = row
        def.typeId = ty.id
        if (IsExtend()) { def.extendedType = ty.id }
        arena.SetDefinition(id, def)
    }

    func EnableAttr(attr: Attribute): Unit {
        var def = row
        if (AttributeIndex(attr) < 64) { def.attrBits |= AttrBit(attr) } else { def.attrHigh |= AttrBit(attr) }
        arena.SetDefinition(id, def)
    }

    func AddField(name: String, ty: ArenaTypeRef, demode!: Bool = false, readOnly!: Bool = false): Unit {
        var field = ArenaMemberSlot()
        field.name = arena.InternString(name)
        field.linkageName = arena.InternString("")
        field.typeId = ty.id
        field.owner = id
        if (demode) {
            let attr = Attribute.DEMODE
            if (AttributeIndex(attr) < 64) { field.attrBits |= AttrBit(attr) } else { field.attrHigh |= AttrBit(attr) }
        }
        if (readOnly) {
            let attr = Attribute.READONLY
            if (AttributeIndex(attr) < 64) { field.attrBits |= AttrBit(attr) } else { field.attrHigh |= AttrBit(attr) }
        }
        var def = row
        def.members = AppendId(arena, def.members, arena.AddMember(field))
        arena.SetDefinition(id, def)
    }

    func AddCtor(name: String, args: ArrayList<ArenaTypeRef>): Unit {
        var ctor = ArenaEnumConstructorSlot()
        ctor.name = arena.InternString(name)
        ctor.mangledName = arena.InternString("")
        ctor.payloadTypes = arena.StoreDeclarationIds(TypeIds(args))
        var def = row
        ctor.signature = arena.GetFuncTy(TypeIds(args), def.typeId)
        def.constructors = AppendId(arena, def.constructors, arena.AddEnumConstructor(ctor))
        arena.SetDefinition(id, def)
    }

    func AddGenericTypeParam(ty: ArenaTypeRef): Unit {
        var def = row
        def.genericParams = AppendId(arena, def.genericParams, ty.id)
        arena.SetDefinition(id, def)
    }

    func SetSuperClassTy(ty: ArenaTypeRef): Unit {
        var def = row
        def.superClass = ty.id
        def.parents = AppendId(arena, def.parents, ty.id)
        arena.SetDefinition(id, def)
    }

    func AddImplementedInterfaceTy(ty: ArenaTypeRef): Unit {
        var def = row
        def.parents = AppendId(arena, def.parents, ty.id)
        arena.SetDefinition(id, def)
    }

    func AddMethod(fn: ArenaFunction): Unit {
        arena.AddDefMethod(id, fn.id)
        fn.SetOwner(this)
    }

    func SetDispatch(parent: ArenaTypeRef, methods: Array<(String, ArenaFunction)>): Unit {
        var table = ArenaVTableSlot()
        table.parent = parent.id
        table.methods = arena.StoreDeclarationIds(methods.map({ pair =>
            let (name, fn) = pair
            var method = ArenaVirtualMethodSlot()
            method.name = arena.InternString(name)
            method.signature = fn.row.signature
            method.originalType = fn.row.signature
            method.parent = row.typeId
            method.returnType = fn.GetReturnType().getOrThrow().id
            method.implementation = fn.id
            method.attrBits = fn.row.attrBits
            method.attrHigh = fn.row.attrHigh
            arena.AddVirtualMethod(method)
        }))
        arena.UpdateDefVTable(id, [arena.AddVTable(table)])
    }
}

extend ArenaFunction {
    private prop arena: ChirTypeArena { get() { decls.pkg.typeArena } }

    func Alias(symbol: String): ArenaFunction {
        decls.FunctionReference(id, arena.InternString("@" + symbol), row.signature)
    }

    func SetDebugLocation(loc: DebugLocation): Unit {
        var fn = row
        fn.propLoc = arena.EncodeFunctionLocation(loc)
        arena.SetFunction(id, fn)
    }

    func AddGenericTypeParam(ty: ArenaTypeRef): Unit {
        var fn = row
        fn.genericParams = AppendId(arena, fn.genericParams, ty.id)
        arena.SetFunction(id, fn)
    }

    func SetOwner(def: ArenaDefinition): Unit {
        var fn = row
        fn.owner = def.id
        arena.SetFunction(id, fn)
    }

    func SetFuncKind(kind: FuncKind): Unit {
        var fn = row
        fn.kind = UInt8(FuncKindIndex(kind))
        arena.SetFunction(id, fn)
    }

    func EnableAttr(attr: Attribute): Unit {
        var fn = row
        if (AttributeIndex(attr) < 64) { fn.attrBits |= AttrBit(attr) } else { fn.attrHigh |= AttrBit(attr) }
        arena.SetFunction(id, fn)
    }

    func SetLinkTypeInfo(linkage: BasicLinkage): Unit {
        var fn = row
        fn.linkage = UInt8(BasicLinkageIndex(linkage))
        arena.SetFunction(id, fn)
    }

    func SetRawMangledName(symbol: String): Unit {
        var fn = row
        fn.linkageName = arena.InternString(symbol)
        arena.SetFunction(id, fn)
    }

    func SetType(signature: ArenaTypeRef): Unit {
        var fn = row
        fn.signature = signature.id
        arena.SetFunction(id, fn)
    }

    func CreateBody(): ChirFuncArena {
        let pkg = decls.pkg
        if (let Some(body) <- pkg.GetBody(id)) { return body }
        let body = ChirFuncArena(arena, functionId: id)
        let group = body.CreateGroup()
        body.SetRootGroup(group)
        pkg.AddFunctionBody(id, body)
        var fn = row
        fn.defined = true
        arena.SetFunction(id, fn)
        return body
    }

    func Param(ty: ArenaTypeRef, loc: DebugLocation): CGOperand {
        let body = CreateBody()
        let group = body.RootGroup()
        let root = body.ReadGroup(group)
        let value = body.CreateValue(ARENA_PARAMETER, ty.id, meta: root.paramLen)
        body.SetValueMetadata(value, ty.id, AttrBit(Attribute.READONLY), 0,
            name: arena.InternString("%" + root.paramLen.toString()), loc: body.EncodeLocation(loc))
        body.SetGroupParameters(group, GroupParams(body, root).concat([value]), returnValue: root.returnValue)
        return CGOperand(body, value)
    }
}

extend ArenaGlobal {
    func EnableAttr(attr: Attribute): Unit {
        var gv = row
        if (AttributeIndex(attr) < 64) { gv.attrBits |= AttrBit(attr) } else { gv.attrHigh |= AttrBit(attr) }
        decls.pkg.typeArena.SetGlobal(id, gv)
    }
}

private func GroupParams(body: ChirFuncArena, row: GroupSlot): Array<ValId> {
    let span = ArenaSpan(start: row.paramStart, len: row.paramLen)
    Array<ValId>(Int64(row.paramLen), { i => body.IdAt(span, UInt32(i)) })
}

struct CGOperand {
    let body: ChirFuncArena
    let value: ValId
    let id: ExprId

    init(body: ChirFuncArena, value: ValId, expr!: ExprId = ARENA_INVALID_ID) {
        this.body = body
        this.value = value
        id = expr
    }

    func ReturnSlot(): Unit {
        let root = body.RootGroup()
        body.SetGroupParameters(root, GroupParams(body, body.ReadGroup(root)), returnValue: value)
    }

    func SetDebugLocation(loc: DebugLocation): Unit { body.SetExprLocation(id, body.EncodeLocation(loc)) }

    func SetOverflowStrategy(strategy: OverflowStrategy): Unit {
        body.SetExprPayload(id, [UInt64(OverflowStrategyIndex(strategy))])
    }

    func Annotate(kind: UInt8, bits: UInt64): Unit {
        body.SetExprAnnotations(id, [ArenaAnnotationSlot(kind, bits)])
    }

    func SetDebugLocationInfoForWarning(loc: DebugLocation): Unit {
        Annotate(3, body.EncodeLocation(loc)) // CR01 debug location for diagnostics
    }
}

struct CGGroup {
    let fn: ArenaFunction
    let body: ChirFuncArena
    let id: GroupId

    init(fn: ArenaFunction, nested!: Bool = false) {
        this.fn = fn
        body = fn.CreateBody()
        id = if (nested) { body.CreateGroup() } else { body.RootGroup() }
    }

    func Block(): CGBlock {
        let block = body.CreateBlock(id)
        if (body.ReadGroup(id).entry == ARENA_INVALID_ID) { body.SetGroupEntry(id, block) }
        return CGBlock(this, block)
    }

    func Entry(): CGBlock { CGBlock(this, body.ReadGroup(id).entry) }
}

struct CGBlock {
    let group: CGGroup
    let id: BlockId
    private prop body: ChirFuncArena { get() { group.body } }
    private prop types: ChirTypeArena { get() { group.fn.decls.pkg.typeArena } }
    private prop target: ValId { get() { body.ReadBlock(id).value } }

    init(group: CGGroup, block: BlockId) {
        this.group = group
        id = block
    }

    func LandingPad(): Unit { body.SetCatchTypes(id, []) }

    private func Emit(kind: ExprKind, ty: ArenaTypeRef, args: Array<ValId>,
        payload!: Array<UInt64> = []): CGOperand {
        let value = body.CreateValue(ARENA_LOCAL, ty.id)
        let expr = body.AppendExpr(id, kind, args, result: value, payload: payload)
        return CGOperand(body, value, expr: expr)
    }

    func Exit(): CGOperand { CGOperand(body, ARENA_INVALID_ID, expr: body.AppendExpr(id, ExprKind.EXIT, [])) }

    func Jump(to: CGBlock): Unit { body.AppendExpr(id, ExprKind.GOTO, [to.target]) }

    func RaiseException(value: CGOperand, handler: CGBlock): Unit {
        body.AppendExpr(id, ExprKind.RAISE_EXCEPTION, [value.value, handler.target])
    }

    func MultiBranch(cond: CGOperand, fallback: CGBlock, cases: Array<UInt64>, targets: Array<CGBlock>): Unit {
        body.AppendExpr(id, ExprKind.MULTIBRANCH, [cond.value, fallback.target].concat(targets.map({ b => b.target })),
            payload: [UInt64(SourceExprIndex(SourceExpr.OTHER))].concat(cases))
    }

    func Constant(ty: ArenaTypeRef, bits: UInt64): CGOperand {
        let literal = types.InternUIntConstant(ty.id, bits)
        Emit(ExprKind.CONSTANT, ty, [body.CreateValue(ARENA_LITERAL, ty.id, meta: literal)])
    }

    func BoolConstant(value: Bool): CGOperand {
        let ty = group.fn.decls.GetBoolTy()
        let literal = types.InternBoolConstant(ty.id, value)
        Emit(ExprKind.CONSTANT, ty, [body.CreateValue(ARENA_LITERAL, ty.id, meta: literal)])
    }

    func Allocate(ty: ArenaTypeRef, allocated: ArenaTypeRef): CGOperand {
        Emit(ExprKind.ALLOCATE, ty, [], payload: [UInt64(allocated.id)])
    }

    func TryAllocate(ty: ArenaTypeRef, allocated: ArenaTypeRef, normal: CGBlock, unwind: CGBlock): CGOperand {
        Emit(ExprKind.TRY_ALLOCATE, ty, [normal.target, unwind.target], payload: [UInt64(allocated.id)])
    }

    func Load(ty: ArenaTypeRef, ptr: CGOperand): CGOperand { Emit(ExprKind.LOAD, ty, [ptr.value]) }

    func Store(value: CGOperand, ptr: CGOperand): CGOperand {
        Emit(ExprKind.STORE, group.fn.decls.GetUnitTy(), [value.value, ptr.value])
    }

    func Field(ty: ArenaTypeRef, value: CGOperand, index: UInt64): CGOperand {
        Emit(ExprKind.FIELD, ty, [value.value], payload: [index])
    }

    func GetElementRef(ty: ArenaTypeRef, ptr: CGOperand, path: ArrayList<UInt64>): CGOperand {
        Emit(ExprKind.GET_ELEMENT_REF, ty, [ptr.value], payload: path.toArray())
    }

    func StoreElementRef(value: CGOperand, ptr: CGOperand, path: ArrayList<UInt64>): CGOperand {
        Emit(ExprKind.STORE_ELEMENT_REF, group.fn.decls.GetUnitTy(), [value.value, ptr.value], payload: path.toArray())
    }

    func UnBoxToValue(ty: ArenaTypeRef, value: CGOperand): CGOperand {
        Emit(ExprKind.UNBOX_TO_VALUE, ty, [value.value])
    }

    func ClassStaticCast(ty: ArenaTypeRef, value: CGOperand): CGOperand {
        Emit(ExprKind.CLASS_STATIC_CAST, ty, [value.value])
    }

    func TypeCast(ty: ArenaTypeRef, value: CGOperand,
        strategy!: OverflowStrategy = OverflowStrategy.NA): CGOperand {
        Emit(ExprKind.NUMERIC_CAST, ty, [value.value], payload: [UInt64(OverflowStrategyIndex(strategy))])
    }

    func Debug(ty: ArenaTypeRef, value: CGOperand, name: String): CGOperand {
        Emit(ExprKind.DEBUGEXPR, ty, [value.value], payload: [UInt64(types.InternString(name))])
    }

    func Tuple(ty: ArenaTypeRef, values: Array<CGOperand>): CGOperand {
        Emit(ExprKind.TUPLE, ty, values.map({ v => v.value }))
    }

    func ArrayValue(ty: ArenaTypeRef, values: Array<CGOperand>): CGOperand {
        Emit(ExprKind.VARRAY, ty, values.map({ v => v.value }))
    }

    func RawArrayLiteralInit(ty: ArenaTypeRef, array: CGOperand, values: Array<CGOperand>): CGOperand {
        Emit(ExprKind.RAW_ARRAY_LITERAL_INIT, ty, [array.value].concat(values.map({ v => v.value })))
    }

    func Binary(kind: ExprKind, ty: ArenaTypeRef, left: CGOperand, right: CGOperand,
        overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): CGOperand {
        Emit(kind, ty, [left.value, right.value], payload: [UInt64(OverflowStrategyIndex(overflowStrategy))])
    }

    func TryBinary(ty: ArenaTypeRef, kind: ExprKind, left: CGOperand, right: CGOperand,
        normal: CGBlock, unwind: CGBlock): CGOperand {
        Emit(ToExprKind(ToBinaryExprKind(kind), true), ty, [left.value, right.value, normal.target, unwind.target],
            payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.NA))])
    }

    func TryUnary(ty: ArenaTypeRef, kind: ExprKind, input: CGOperand, normal: CGBlock, unwind: CGBlock): CGOperand {
        Emit(ToExprKind(ToUnaryExprKind(kind), true), ty, [input.value, normal.target, unwind.target],
            payload: [UInt64(OverflowStrategyIndex(OverflowStrategy.NA))])
    }

    func Intrinsic(ty: ArenaTypeRef, kind: IntrinsicKind, args!: Array<CGOperand> = [],
        inst!: Array<ArenaTypeRef> = []): CGOperand {
        let params = body.StoreTypeIds(inst.map({ arg => arg.id }))
        Emit(ExprKind.INTRINSIC, ty, args.map({ arg => arg.value }),
            payload: [params.Pack(), UInt64(ArenaIntrinsicOrdinal(kind))])
    }

    // An operand can name a different specialization of the same directory row.
    func Symbol(sym: ArenaSymbol): CGOperand {
        let tag = if (sym is ArenaFunction) { ARENA_FUNCTION } else { ARENA_GLOBAL }
        let ty = sym.GetType().getOrThrow().id
        let ref = body.CreateValue(tag, ty, meta: sym.id)
        let (low, high) = if (let Some(fn) <- (sym as ArenaFunction)) {
            (fn.row.attrBits, fn.row.attrHigh)
        } else {
            let gv = (sym as ArenaGlobal).getOrThrow()
            (gv.row.attrBits, gv.row.attrHigh)
        }
        body.SetValueMetadata(ref, ty, low, high, name: sym.name, sourceName: types.InternString(sym.GetSrcCodeIdentifier()))
        return CGOperand(body, ref)
    }

    func Apply(ty: ArenaTypeRef, fn: ArenaFunction, args!: Array<CGOperand> = [],
        thisType!: Option<ArenaTypeRef> = None): CGOperand {
        Apply(ty, Symbol(fn), args: args, thisType: thisType)
    }

    func Apply(ty: ArenaTypeRef, fn: CGOperand, args!: Array<CGOperand> = [],
        thisType!: Option<ArenaTypeRef> = None): CGOperand {
        let thisTyId = thisType.map({ t => UInt64(t.id) }) ?? UInt64(ARENA_INVALID_ID)
        Emit(ExprKind.APPLY, ty, [fn.value].concat(args.map({ v => v.value })),
            payload: [0u64, thisTyId, 0u64])
    }

    func TryApply(ty: ArenaTypeRef, fn: ArenaFunction, args: Array<CGOperand>,
        normal: CGBlock, unwind: CGBlock): CGOperand {
        let values = [Symbol(fn).value].concat(args.map({ v => v.value }))
        Emit(ExprKind.TRY_APPLY, ty, values.concat([normal.target, unwind.target]),
            payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
    }

    func Invoke(ty: ArenaTypeRef, fn: ArenaFunction, receiver: CGOperand, thisTy: ArenaTypeRef,
        args!: Array<CGOperand> = [], offset!: Option<UInt64> = None, successors!: Array<CGBlock> = []): CGOperand {
        let kind = if (successors.isEmpty()) { ExprKind.INVOKE } else { ExprKind.TRY_INVOKE }
        let values = [Symbol(fn).value, receiver.value].concat(args.map({ v => v.value }))
        let hasOffset = if (offset.isSome()) { 1u64 } else { 0u64 }
        Emit(kind, ty, values.concat(successors.map({ b => b.target })),
            payload: [0u64, UInt64(thisTy.id), UInt64(OverflowStrategyIndex(OverflowStrategy.NA)), hasOffset, offset ?? 0u64])
    }

    func Spawn(ty: ArenaTypeRef, obj: CGOperand, closure!: ArenaFunction, successors!: Array<CGBlock> = []): CGOperand {
        let kind = if (successors.isEmpty()) { ExprKind.SPAWN } else { ExprKind.TRY_SPAWN }
        Emit(kind, ty, [obj.value].concat(successors.map({ b => b.target })),
            payload: [UInt64(closure.id), UInt64(closure.name)])
    }

    func Lambda(child: CGGroup, ty: ArenaTypeRef, name!: String = "", source!: String = ""): CGOperand {
        let absent = UInt64(ARENA_INVALID_ID)
        let symbol = { s: String => if (s.isEmpty()) { absent } else { UInt64(types.InternString(s)) } }
        let lambda = Emit(ExprKind.LAMBDA, ty, [],
            payload: [UInt64(ty.id), symbol(name), symbol(source), 0u64, 0u64, absent, absent])
        body.SetOwnedGroups(lambda.id, [child.id])
        return lambda
    }
}

func FrozenPackage(pkg: ChirArenaPackage): ChirArenaPackage {
    pkg.FreezeCodeGenBodies()
    return pkg
}

// Retain the arena directory and drop every reference in the producing package.
func TakeFixture(pkg: ChirArenaPackage): ChirArenaPackage {
    let arena = ChirArenaPackage.BuildFromWirePackage(pkg.ToWirePackage())
    arena.FreezeCodeGenBodies()
    for (id in 0..pkg.FunctionCount()) { pkg.DetachBody(id) }
    return arena
}
