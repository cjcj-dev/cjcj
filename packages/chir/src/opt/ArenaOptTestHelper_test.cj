package cjcj::chir.opt

import cjcj::chir.*
import cjcj::basic.{Linkage as BasicLinkage, LinkageToInt as BasicLinkageIndex}
import cjcj::utils.OverflowStrategy
import std.collection.*

// Emit directly into the package's ID space. Publish bodies only after the
// local pools have been committed, in declaration order.
@When[test]
class OptIR {
    let types: ChirTypeArena
    let pkg: ChirArenaPackage
    private let pending = ArrayList<OptFn>()

    init(name: String) {
        types = ChirTypeArena()
        pkg = ChirArenaPackage(types, name: name)
    }

    func Declare(signature: ChirTypeId, name: String, srcCodeIdentifier!: String = "",
        packageName!: String = "", generics!: Array<ChirTypeId> = []): OptFn {
        var row = FuncSlot()
        row.name = types.InternString(GLOBAL_VALUE_PREFIX + name)
        row.sourceName = types.InternString(srcCodeIdentifier)
        row.packageName = types.InternString(packageName)
        row.linkageName = types.InternString("")
        row.signature = signature
        row.kind = UInt8(FuncKindIndex(FuncKind.DEFAULT))
        row.linkage = UInt8(CHIRFB_LINKAGE_EXTERNAL)
        row.genericParams = types.StoreDeclarationIds(generics)
        let fn = OptFn(pkg, types.AddFunction(row))
        pending.add(fn)
        return fn
    }

    func Global(ty: ChirTypeId, name: String, packageName!: String = "", srcCodeIdentifier!: String = ""): GlobalId {
        var row = GlobalSlot()
        row.name = types.InternString(GLOBAL_VALUE_PREFIX + name)
        row.sourceName = types.InternString(srcCodeIdentifier)
        row.packageName = types.InternString(packageName)
        row.linkageName = types.InternString("")
        row.typeId = ty
        row.linkage = UInt8(CHIRFB_LINKAGE_EXTERNAL)
        let id = types.AddGlobal(row)
        pkg.globals.add(id)
        return id
    }

    func Nominal(kind: CustomDefKind, owner: String, name: String, source!: String = "",
        isClass!: Bool = true): DefId {
        var row = DefSlot()
        row.kind = UInt8(CustomDefKindIndex(kind))
        row.name = types.InternString("_" + name)
        row.sourceName = if (source.isEmpty()) { row.name } else { types.InternString(source) }
        row.packageName = types.InternString(owner)
        row.isInterface = !isClass
        row.isExhaustive = kind == CustomDefKind.TYPE_ENUM
        let id = types.ReserveDefinition(row)
        pkg.AddDefinition(id)
        return id
    }

    func SetNominalType(id: DefId, ty: ChirTypeId): Unit {
        var row = types.ReadDefinition(id)
        row.typeId = ty
        if (row.kind == UInt8(CustomDefKindIndex(CustomDefKind.TYPE_EXTEND))) { row.extendedType = ty }
        types.SetDefinition(id, row)
    }

    func Append(span: ArenaSpan, id: UInt32): ArenaSpan {
        let ids = Array<UInt32>(Int64(span.len), { i => types.DeclarationIdAt(span, UInt32(i)) })
        return types.StoreDeclarationIds(ids.concat([id]))
    }

    func Field(id: DefId, name: String, ty: ChirTypeId, isReadOnly!: Bool = false,
        loc!: DebugLocation = INVALID_LOCATION): Unit {
        var member = ArenaMemberSlot()
        member.name = types.InternString(name)
        member.linkageName = types.InternString("")
        member.typeId = ty
        member.owner = id
        if (isReadOnly) { member.attrBits = ArenaAttr(Attribute.READONLY) }
        let index = types.AddMember(member)
        var row = types.ReadDefinition(id)
        row.members = Append(row.members, index)
        types.SetDefinition(id, row)
        if (loc != INVALID_LOCATION) {
            var extra = WireDeclExtra()
            extra.loc = types.EncodeFunctionLocation(loc)
            pkg.wireMetadata.members[index] = extra
        }
    }

    func Finish(): ChirArenaPackage {
        for (fn in pending where fn.body.RootGroup() != ARENA_INVALID_ID) {
            fn.body.PatchProvisionalIds(fn.emit.pool.CommitTo(types))
            var row = types.ReadFunction(fn.id)
            row.defined = true
            types.SetFunction(fn.id, row)
            pkg.AddFunctionBody(fn.id, fn.body)
            if (ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.IMPORTED)) { pkg.srcCodeImportedFuncs.add(fn.id) }
        }
        pending.clear()
        return pkg
    }
}

@When[test]
class OptFn {
    let pkg: ChirArenaPackage
    let id: FuncId
    let body: ChirFuncArena
    let emit: ArenaBodyBuilder
    private let params = ArrayList<IrVal>()
    private let functions = HashMap<FuncId, IrVal>()
    private let globals = HashMap<GlobalId, IrVal>()
    prop types: ChirTypeArena { get() { pkg.typeArena } }

    init(pkg: ChirArenaPackage, id: FuncId) {
        this.pkg = pkg
        this.id = id
        body = ChirFuncArena(pkg.typeArena, functionId: id)
        emit = ArenaBodyBuilder(body, pkg.typeArena, ArenaLocalInternPool(pkg.typeArena))
    }

    func Group(): OptGroup {
        let group = emit.CreateBlockGroup()
        if (group == 0) {
            body.SetRootGroup(group)
            let signature = types.ReadFunction(id).signature
            for (i in 0..(types.ReadType(signature).argLen - 1)) {
                AddParam(types.TypeArgument(signature, i))
            }
        }
        return OptGroup(this, group)
    }

    func AddParam(ty: ChirTypeId): IrVal {
        let param = emit.CreateParameter(ty, INVALID_LOCATION, body.RootGroup())
        params.add(param)
        return param
    }

    func Param(i: Int64): IrVal { params[i] }

    func Verify(): Unit { ChirArenaVerifier.Verify(body) }

    func Ref(fn: OptFn): IrVal {
        if (let Some(value) <- functions.get(fn.id)) { return value }
        let row = types.ReadFunction(fn.id)
        let value = IrVal(body.CreateValue(ARENA_FUNCTION, row.signature, meta: fn.id), row.signature)
        body.SetValueMetadata(value.id, value.ty, row.attrBits, row.attrHigh, name: row.name, sourceName: row.sourceName)
        functions[fn.id] = value
        return value
    }

    func Global(index: GlobalId): IrVal {
        if (let Some(value) <- globals.get(index)) { return value }
        let row = types.ReadGlobal(index)
        let value = IrVal(body.CreateValue(ARENA_GLOBAL, row.typeId, meta: index), row.typeId)
        body.SetValueMetadata(value.id, value.ty, row.attrBits, row.attrHigh, name: row.name, sourceName: row.sourceName)
        globals[index] = value
        return value
    }

    func EnableAttr(attr: Attribute): Unit {
        var row = types.ReadFunction(id)
        if (AttributeIndex(attr) < 64) { row.attrBits |= ArenaAttr(attr) } else { row.attrHigh |= ArenaAttr(attr) }
        types.SetFunction(id, row)
    }

    func SetFuncKind(kind: FuncKind): Unit {
        var row = types.ReadFunction(id)
        row.kind = UInt8(FuncKindIndex(kind))
        types.SetFunction(id, row)
    }

    func SetOwner(owner: DefId): Unit {
        var row = types.ReadFunction(id)
        row.owner = owner
        types.SetFunction(id, row)
    }

    func SetLinkTypeInfo(linkage: BasicLinkage): Unit {
        Annotate(CHIRFB_ANNOTATION_LINK_TYPE_INFO, UInt64(BasicLinkageIndex(linkage)))
    }

    func SetLocation(loc: DebugLocation): Unit {
        var extra = pkg.wireMetadata.funcs.get(id) ?? WireDeclExtra()
        extra.loc = types.EncodeFunctionLocation(loc)
        pkg.wireMetadata.funcs[id] = extra
    }

    func Annotate(kind: UInt8, bits: UInt64): Unit {
        let metadata = pkg.wireMetadata
        var extra = metadata.funcs.get(id) ?? WireDeclExtra()
        let span = extra.annotations
        let entries = Array<ArenaAnnotationSlot>(Int64(span.len), { i => metadata.annotations[span.start + UInt32(i)] })
        extra.annotations = metadata.annotations.Append(entries.concat([ArenaAnnotationSlot(kind, bits)]))
        metadata.funcs[id] = extra
    }
}

@When[test]
struct OptGroup {
    let fn: OptFn
    let id: GroupId

    init(fn: OptFn, id: GroupId) { this.fn = fn; this.id = id }

    func Block(): OptBlock {
        let block = fn.emit.CreateBlock(id)
        if (fn.body.ReadGroup(id).entry == ARENA_INVALID_ID) { fn.body.SetGroupEntry(id, block) }
        return OptBlock(this, block)
    }

    func ReturnSlot(value: IrVal): Unit {
        let body = fn.body
        body.SetGroupParameters(id, ArenaOptParameters(body, body.ReadGroup(id)), returnValue: value.id)
    }
}

@When[test]
struct OptBlock {
    let group: OptGroup
    let id: BlockId
    prop emit: ArenaBodyBuilder { get() { group.fn.emit } }
    prop body: ChirFuncArena { get() { group.fn.body } }

    init(group: OptGroup, id: BlockId) { this.group = group; this.id = id }

    func Exit(value!: Option<IrVal> = None): ExprId { emit.CreateExit(value, id) }
    func Jump(target: OptBlock): ExprId { emit.CreateGoTo(target.id, id) }
    func Branch(cond: IrVal, yes: OptBlock, no: OptBlock, source!: SourceExpr = SourceExpr.OTHER): ExprId {
        emit.CreateBranch(cond, yes.id, no.id, id, source: source)
    }
    func Allocate(ty: ChirTypeId, allocated: ChirTypeId): IrVal { emit.CreateAllocate(ty, allocated, id) }
    func Store(value: IrVal, dest: IrVal): IrVal { emit.CreateStore(value, dest, id) }
    func Store(value: IrVal, dest: GlobalId): IrVal { Store(value, group.fn.Global(dest)) }
    func Load(ty: ChirTypeId, ptr: IrVal): IrVal { emit.CreateLoad(ty, ptr, id) }
    func Load(ty: ChirTypeId, ptr: GlobalId): IrVal { Load(ty, group.fn.Global(ptr)) }
    func Debug(ty: ChirTypeId, value: IrVal, name: String): IrVal { emit.CreateDebug(ty, value, name, id) }
    func Int(ty: ChirTypeId, n: Int64): IrVal { emit.CreateIntConstant(ty, n, id) }
    func BoolConst(value: Bool): IrVal { emit.CreateBoolConstant(emit.types.GetBoolTy(), value, id) }
    func Binary(kind: ExprKind, ty: ChirTypeId, lhs: IrVal, rhs: IrVal,
        overflowStrategy!: OverflowStrategy = OverflowStrategy.NA): IrVal {
        emit.CreateBinaryExpression(kind, ty, lhs, rhs, id, overflowStrategy: overflowStrategy)
    }
    func Apply(ty: ChirTypeId, fn: OptFn, args!: Array<IrVal> = [], thisType!: Option<ChirTypeId> = None): IrVal {
        Apply(ty, fn, ArenaCallContext(args: args, thisType: thisType))
    }
    func Apply(ty: ChirTypeId, fn: OptFn, call: ArenaCallContext): IrVal {
        emit.CreateApply(ty, group.fn.Ref(fn), call, id)
    }
    func TryApply(ty: ChirTypeId, fn: OptFn, call: ArenaCallContext, ok: OptBlock, error: OptBlock): IrVal {
        emit.CreateTryApply(ty, group.fn.Ref(fn), call, ok.id, error.id, id)
    }
    func SetDebugLocation(loc: DebugLocation): Unit {
        let value = body.ReadBlock(id).value
        body.SetValueMetadata(value, ARENA_INVALID_ID, 0, 0, name: body.ValueNames(value)[0], loc: emit.Encode(loc))
    }

    func Locate(value: IrVal, loc: DebugLocation): Unit {
        body.SetExprLocation(emit.DefExpr(value), emit.Encode(loc))
    }
}
