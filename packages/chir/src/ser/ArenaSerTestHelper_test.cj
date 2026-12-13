package cjcj::chir.ser

import cjcj::chir.*
import cjcj::utils.OverflowStrategy
import std.collection.ArrayList

@When[test]
func SerFunction(pkg: ChirArenaPackage, name: String, signature: ChirTypeId, linkageName!: String = "",
    generics!: Array<ChirTypeId> = []): FuncId {
    let types = pkg.typeArena
    var row = FuncSlot()
    row.name = types.InternString("@" + name)
    row.sourceName = types.InternString(name)
    row.packageName = types.InternString(pkg.name)
    row.linkageName = types.InternString(linkageName)
    row.linkage = UInt8(LinkageToInt(Linkage.EXTERNAL))
    row.kind = UInt8(FuncKindIndex(FuncKind.DEFAULT))
    row.signature = signature
    row.genericParams = types.StoreDeclarationIds(generics)
    return types.AddFunction(row)
}

@When[test]
func SerGlobal(pkg: ChirArenaPackage, name: String, ty: ChirTypeId, initFunc!: FuncId = ARENA_INVALID_ID,
    constant!: ConstId = ARENA_INVALID_ID): GlobalId {
    let types = pkg.typeArena
    var row = GlobalSlot()
    row.name = types.InternString("@" + name)
    row.sourceName = types.InternString(name)
    row.packageName = types.InternString(pkg.name)
    row.linkageName = types.InternString("")
    row.linkage = UInt8(LinkageToInt(Linkage.EXTERNAL))
    row.typeId = ty
    if (initFunc != ARENA_INVALID_ID) {
        row.attrBits = ArenaAttr(Attribute.CONST)
        row.initializerKind = 2
        row.initializer = initFunc
        if (!pkg.initFuncsForConstVar.contains(initFunc)) { pkg.initFuncsForConstVar.add(initFunc) }
    } else if (constant != ARENA_INVALID_ID) {
        row.initializerKind = 1
        row.initializer = constant
    }
    let id = types.AddGlobal(row)
    pkg.globals.add(id)
    return id
}

@When[test]
func SerNominal(pkg: ChirArenaPackage, kind: CustomDefKind, name: String, isInterface!: Bool = false,
    args!: Array<ChirTypeId> = [], symbol!: String = ""): DefId {
    let types = pkg.typeArena
    var row = DefSlot()
    row.kind = UInt8(CustomDefKindIndex(kind))
    row.name = types.InternString(if (symbol.isEmpty()) { "_" + name } else { symbol })
    row.sourceName = types.InternString(name)
    row.packageName = types.InternString(pkg.name)
    row.isInterface = isInterface
    row.genericParams = types.StoreDeclarationIds(args)
    if (!args.isEmpty()) { row.attrBits = ArenaAttr(Attribute.GENERIC) }
    let id = types.ReserveDefinition(row)
    row.typeId = match (kind) {
        case CustomDefKind.TYPE_CLASS => types.GetClassTy(id, args)
        case CustomDefKind.TYPE_STRUCT => types.GetStructTy(id, args)
        case CustomDefKind.TYPE_ENUM => types.GetEnumTy(id, args)
        case _ => throw IllegalArgumentException("expected nominal definition")
    }
    types.SetDefinition(id, row)
    pkg.definitions.add(id)
    return id
}

@When[test]
class SerBody {
    let body: ChirFuncArena
    let b: ArenaBodyBuilder
    let group: GroupId
    let entry: BlockId

    init(pkg: ChirArenaPackage, fn: FuncId) {
        let types = pkg.typeArena
        var row = types.ReadFunction(fn)
        row.defined = true
        types.SetFunction(fn, row)
        body = ChirFuncArena(types, functionId: fn)
        b = ArenaBodyBuilder(body, types, ArenaLocalInternPool(types))
        group = b.CreateBlockGroup()
        body.SetRootGroup(group)
        entry = b.CreateBlock(group)
        body.SetGroupEntry(group, entry)
        pkg.AddFunctionBody(fn, body)
    }

    func Callee(id: FuncId): IrVal {
        let row = b.types.ReadFunction(id)
        let value = body.CreateValue(ARENA_FUNCTION, row.signature, meta: id)
        body.SetValueMetadata(value, row.signature, row.attrBits, row.attrHigh, name: row.name, sourceName: row.sourceName)
        return IrVal(value, row.signature)
    }

    func Global(id: GlobalId): IrVal {
        let row = b.types.ReadGlobal(id)
        let value = body.CreateValue(ARENA_GLOBAL, row.typeId, meta: id)
        body.SetValueMetadata(value, row.typeId, row.attrBits, row.attrHigh, name: row.name, sourceName: row.sourceName)
        return IrVal(value, row.typeId)
    }

    func Finish(): ChirFuncArena {
        if (body.hasProvisionalIds) { body.PatchProvisionalIds(b.pool.CommitTo(b.types)) }
        return body
    }

    func Dispatch(kind: ExprKind, method: FuncId, object: IrVal, inst!: Array<ChirTypeId> = [],
        overflow!: OverflowStrategy = OverflowStrategy.NA): ExprId {
        let normal = b.CreateBlock(group)
        let error = b.CreateBlock(group)
        b.CreateExit(None, normal)
        b.CreateExit(None, error)
        let ty = object.ty
        let receiver = if (kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC) {
            b.CreateGetRTTIStatic(b.types.GetUnitTy(), ty, entry)
        } else { object }
        let call = ArenaInvokeContext(Callee(method), receiver, ArenaCallContext(instTypeArgs: inst, thisType: ty),
            overflow: overflow)
        let result = match (kind) {
            case ExprKind.INVOKE => b.CreateInvoke(ty, call, entry)
            case ExprKind.INVOKESTATIC => b.CreateInvokeStatic(ty, call, entry)
            case ExprKind.TRY_INVOKE => b.CreateTryInvoke(ty, call, normal, error, entry)
            case ExprKind.TRY_INVOKESTATIC => b.CreateTryInvokeStatic(ty, call, normal, error, entry)
            case _ => throw IllegalArgumentException("expected dispatch")
        }
        if (!body.IsTerminator(b.DefExpr(result))) { b.CreateExit(None, entry) }
        return b.DefExpr(result)
    }
}
