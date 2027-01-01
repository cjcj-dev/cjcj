package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*
import cjcj::utils.HAS_INITED_IDENT

func ArenaLiteral(body: ChirFuncArena, constant: ConstId): ValId {
    return body.CreateValue(ARENA_LITERAL, body.Types().ReadConstant(constant).typeId, meta: constant)
}

func ArenaConstant(body: ChirFuncArena, block: BlockId, constant: ConstId,
    before!: ExprId = ARENA_INVALID_ID): ValId {
    let literal = ArenaLiteral(body, constant)
    let result = body.CreateValue(ARENA_LOCAL, body.ReadValue(literal).typeId)
    if (before == ARENA_INVALID_ID) {
        body.AppendExpr(block, ExprKind.CONSTANT, [literal], result: result)
    } else {
        body.InsertBefore(before, ExprKind.CONSTANT, [literal], result: result)
    }
    return result
}

func ArenaConstOf(body: ChirBodyReader, value: ValId): Option<ConstSlot> {
    if (ArenaValueTag(value) == ARENA_LOCAL) {
        let expr = body.ReadValue(value).defExpr
        if (expr == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(expr).kind) != ExprKind.CONSTANT) { return None }
        return ArenaConstOf(body, body.Operand(expr, 0))
    }
    if (ArenaValueTag(value) != ARENA_LITERAL) { return None }
    return Some(body.Types().ReadConstant(body.ReadValue(value).meta))
}

// Substitution environments refer to the outer instantiation of each
// argument. A path can traverse nested instances of the same generic def.
private class ArenaMemberType {
    let id: ChirTypeId
    let bindings: Option<ArenaMemberBindings>

    init(id: ChirTypeId, bindings!: Option<ArenaMemberBindings> = None) {
        this.id = id
        this.bindings = bindings
    }

    func Resolve(types: ChirTypeReader): ArenaMemberType {
        if (let Some(env) <- bindings) {
            if (ArenaTypeIs(types, id, TypeKind.TYPE_GENERIC)) {
                if (let Some(arg) <- env.Find(types, id)) { return arg.Resolve(types) }
            }
        }
        return this
    }

    func Strip(types: ChirTypeReader): ArenaMemberType {
        let resolved = Resolve(types)
        if (ArenaTypeIs(types, resolved.id, TypeKind.TYPE_REFTYPE)) {
            return resolved.Arg(types, 0).Strip(types)
        }
        return resolved
    }

    func Arg(types: ChirTypeReader, index: UInt32): ArenaMemberType {
        return ArenaMemberType(types.TypeArgument(id, index), bindings: bindings)
    }

    func InDef(types: ChirTypeReader, def: DefSlot): Option<ArenaMemberBindings> {
        let count = types.ReadType(id).argLen
        if (count == 0) { return bindings }
        if (def.genericParams.len == count) {
            return Some(ArenaMemberBindings(this, def.genericParams, ARENA_INVALID_ID, count))
        }
        // CR01 nominal definitions carry the formal arguments in their self type.
        if (def.genericParams.len != 0 || def.typeId == ARENA_INVALID_ID ||
            types.ReadType(def.typeId).argLen != count) { return bindings }
        return Some(ArenaMemberBindings(this, ArenaSpan(), def.typeId, count))
    }
}

private class ArenaMemberBindings {
    let instance: ArenaMemberType
    let parameters: ArenaSpan
    let selfType: ChirTypeId
    let count: UInt32

    init(instance: ArenaMemberType, parameters: ArenaSpan, selfType: ChirTypeId, count: UInt32) {
        this.instance = instance
        this.parameters = parameters
        this.selfType = selfType
        this.count = count
    }

    func Find(types: ChirTypeReader, id: ChirTypeId): Option<ArenaMemberType> {
        let binder = types.ReadType(id).binderId
        for (i in 0..count) {
            let param = if (selfType == ARENA_INVALID_ID) { types.DeclarationIdAt(parameters, i) }
                else { types.TypeArgument(selfType, i) }
            if (ArenaTypeIs(types, param, TypeKind.TYPE_GENERIC) && types.ReadType(param).binderId == binder) {
                return Some(instance.Arg(types, i))
            }
        }
        if (let Some(parent) <- instance.bindings) { return parent.Find(types, id) }
        return None
    }
}

private class ArenaMemberLayout {
    let members = HashMap<StrId, (UInt32, UInt32)>()
    let directCount: UInt32
    let inheritedCount: UInt32

    init(types: ChirTypeReader, def: DefSlot, inheritedCount: UInt32) {
        this.inheritedCount = inheritedCount
        directCount = def.members.len
        for (i in 0..directCount) {
            let member = types.DeclarationIdAt(def.members, i)
            members[types.ReadMember(member).name] = (inheritedCount + i, member)
        }
    }
}

public class ArenaUpdateMemberVarPath {
    public init() {}

    public func RunOnPackage(pkg: ChirArenaPackage, jobs!: Int64 = 1): Unit {
        pkg.typeArena.WithReadOnlyTypes({ =>
            let layouts = HashMap<DefId, ArenaMemberLayout>()
            for (id in 0..pkg.typeArena.DefinitionCount()) { BuildLayout(pkg.typeArena, layouts, id) }
            ArenaForEachFunction(pkg, jobs, { _, body => Rewrite(body, layouts) })
        })
    }

    private func BuildLayout(types: ChirTypeReader, layouts: HashMap<DefId, ArenaMemberLayout>, id: DefId): UInt32 {
        if (let Some(layout) <- layouts.get(id)) { return layout.inheritedCount + layout.directCount }
        let def = types.ReadDefinition(id)
        let inherited = if (def.superClass == ARENA_INVALID_ID) { 0u32 }
            else { BuildLayout(types, layouts, types.ReadType(def.superClass).defId) }
        layouts[id] = ArenaMemberLayout(types, def, inherited)
        return inherited + def.members.len
    }

    private func FindMember(types: ChirTypeReader, layouts: HashMap<DefId, ArenaMemberLayout>,
        base: ArenaMemberType, name: StrId): (UInt64, ArenaMemberType) {
        let current = base.Strip(types)
        let defId = if (current.id == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { types.ReadType(current.id).defId }
        let layout = layouts.get(defId) ??
            throw IllegalArgumentException("arena member path has no nominal definition for " + types.ReadString(name))
        let def = types.ReadDefinition(defId)
        let env = current.InDef(types, def)
        if (let Some((index, member)) <- layout.members.get(name)) {
            return (UInt64(index), ArenaMemberType(types.ReadMember(member).typeId, bindings: env))
        }
        if (def.superClass == ARENA_INVALID_ID) {
            throw IllegalArgumentException("unknown arena member " + types.ReadString(name))
        }
        return FindMember(types, layouts, ArenaMemberType(def.superClass, bindings: env), name)
    }

    private func Rewrite(body: ChirFuncArena, layouts: HashMap<DefId, ArenaMemberLayout>): Unit {
        body.Unfreeze()
        let types = body.Types()
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr)) { continue }
            let row = body.ReadExpr(expr)
            let kind = match (ArenaExprKind(row.kind)) {
                case ExprKind.GET_ELEMENT_BY_NAME => ExprKind.GET_ELEMENT_REF
                case ExprKind.STORE_ELEMENT_BY_NAME => ExprKind.STORE_ELEMENT_REF
                case ExprKind.FIELD_BY_NAME => ExprKind.FIELD
                case _ => continue
            }
            let location = body.Operand(expr, if (kind == ExprKind.STORE_ELEMENT_REF) { 1u32 } else { 0u32 })
            let names = ArenaSpan.Unpack(body.WordAt(body.Payload(expr), 0))
            var current = ArenaMemberType(body.ReadValue(location).typeId)
            let indices = Array<UInt64>(Int64(names.len), repeat: 0)
            for (i in 0..names.len) {
                let (index, next) = FindMember(types, layouts, current, body.IdAt(names, i))
                indices[Int64(i)] = index
                current = next
            }
            let old = row.result
            let replacementResult = if (old == ARENA_INVALID_ID) { ARENA_INVALID_ID }
                else { body.CreateValue(ARENA_LOCAL, body.ReadValue(old).typeId) }
            let operands = Array<ValId>(Int64(body.OperandCount(expr)), { i => body.Operand(expr, UInt32(i)) })
            let replacement = body.InsertBefore(expr, kind, operands,
                result: replacementResult, payload: indices, loc: row.packedLoc)
            ArenaExprMetadata(body, expr, replacement)
            if (old != ARENA_INVALID_ID) {
                ArenaCopyValueInfo(body, old, replacementResult)
                body.ReplaceUses(old, replacementResult)
            }
            body.RemoveExpr(expr)
        }
    }
}

func ArenaCopyValueInfo(body: ChirFuncArena, from: ValId, to: ValId): Unit {
    let (low, high) = body.ValueAttributes(from)
    let (name, source) = body.ValueNames(from)
    body.SetValueMetadata(to, body.ReadValue(to).typeId, low, high, name: name, sourceName: source,
        loc: body.ValueLocation(from))
    let span = body.ValueAnnotations(from)
    if (span.len != 0) {
        body.SetValueAnnotations(to, Array<ArenaAnnotationSlot>(Int64(span.len), { i =>
            body.ReadAnnotation(span, UInt32(i))
        }))
    }
}

public class ArenaMarkClassHasInited {
    public init() {}

    public func RunOnPackage(pkg: ChirArenaPackage, jobs!: Int64 = 1): Unit {
        let types = pkg.typeArena
        let boolType = ArenaPrimitive(types, TypeKind.TYPE_BOOLEAN)
        let refType = ArenaRefType(types, boolType)
        let falseConst = ArenaScalarConstant(types, boolType, LiteralKind.BOOL, 0)
        let trueConst = ArenaScalarConstant(types, boolType, LiteralKind.BOOL, 1)
        let name = types.strings.Intern(HAS_INITED_IDENT)
        let constructors = HashSet<FuncId>()
        let finalizers = HashSet<FuncId>()
        let unit = ArenaPrimitive(types, TypeKind.TYPE_UNIT)
        for (id in pkg.definitions) {
            let def = types.ReadDefinition(id)
            if (def.kind != 2) { continue }
            let methods = Array<FuncId>(Int64(def.methods.len), { i => types.DeclarationIdAt(def.methods, UInt32(i)) })
            var finalizer = ARENA_INVALID_ID
            for (method in methods) {
                if (types.ReadFunction(method).kind == UInt8(FuncKindIndex(FuncKind.FINALIZER))) {
                    finalizer = method
                    break
                }
            }
            if (finalizer == ARENA_INVALID_ID) { continue }
            finalizers.add(finalizer)
            let members = Array<UInt32>(Int64(def.members.len), { i => types.DeclarationIdAt(def.members, UInt32(i)) })
            if (!members.any({ m => types.ReadMember(m).name == name })) {
                var field = ArenaMemberSlot()
                field.name = name
                field.linkageName = types.strings.Intern("")
                field.typeId = boolType
                field.owner = id
                field.attrBits = ArenaAttr(Attribute.NO_REFLECT_INFO) | ArenaAttr(Attribute.COMPILER_ADD) |
                    ArenaAttr(Attribute.PRIVATE)
                var updated = def
                updated.members = types.StoreDeclarationIds(members.concat([types.AddMember(field)]))
                types.SetDefinition(id, updated)
            }
            for (method in methods) {
                let row = types.ReadFunction(method)
                if (row.kind >= 4 && row.kind <= 7 && (row.attrBits & ArenaAttr(Attribute.STATIC)) == 0) {
                    constructors.add(method)
                }
            }
        }
        if (finalizers.isEmpty()) { return }
        types.WithReadOnlyTypes({ =>
            ArenaForEachFunction(pkg, jobs, { id, body =>
                if (body.RootGroup() == ARENA_INVALID_ID) { return }
                if (constructors.contains(id)) {
                    MarkConstructor(body, name, falseConst, trueConst, unit)
                } else if (finalizers.contains(id)) {
                    GuardFinalizer(body, name, refType, boolType)
                }
            })
        })
    }

    private func MarkConstructor(body: ChirFuncArena, name: StrId, falseConst: ConstId, trueConst: ConstId,
        unit: ChirTypeId): Unit {
        body.Unfreeze()
        let root = body.ReadGroup(body.RootGroup())
        let receiver = body.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), 0)
        let entry = body.ReadBlock(root.entry).firstExpr
        let path = [body.StoreIds([name]).Pack()]
        let initial = ArenaConstant(body, root.entry, falseConst, before: entry)
        body.InsertBefore(entry, ExprKind.STORE_ELEMENT_BY_NAME, [initial, receiver], payload: path,
            result: body.CreateValue(ARENA_LOCAL, unit))
        let fn = body.Types().ReadFunction(body.FunctionId())
        let returnsReceiver = ConstructorReturnsReceiver(body.Types(), fn)
        let blocks = ArrayList<BlockId>(ArenaGroupBlocks(body, body.RootGroup()))
        var index = 0
        while (index < blocks.size) {
            let block = blocks[index]
            index++
            // Delegation sets the shared flag before the outer constructor
            // finishes. Reset it on the normal edge in case the outer body throws.
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let next = body.ReadLink(expr).next
                let kind = ArenaKind(body, expr)
                // Exclave exits still return from this constructor; lambda exits do not.
                if (kind != ExprKind.LAMBDA) {
                    let owned = body.OwnedGroups(expr)
                    for (i in 0..owned.len) { blocks.add(all: ArenaGroupBlocks(body, body.IdAt(owned, i))) }
                }
                if ((kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) &&
                    body.FirstSuccessor(expr) > 1 && body.Operand(expr, 1) == receiver) {
                    let callee = body.Operand(expr, 0)
                    if (ArenaValueTag(callee) == ARENA_FUNCTION) {
                        let target = body.Types().ReadFunction(body.ReadValue(callee).meta)
                        if (target.owner == fn.owner && target.kind >= 4 && target.kind <= 7) {
                            let success = if (kind == ExprKind.TRY_APPLY) {
                                body.ReadValue(body.Operand(expr, body.FirstSuccessor(expr))).meta
                            } else { block }
                            let before = if (kind == ExprKind.TRY_APPLY) { body.ReadBlock(success).firstExpr } else { next }
                            let reset = ArenaConstant(body, success, falseConst, before: before)
                            body.InsertBefore(before, ExprKind.STORE_ELEMENT_BY_NAME, [reset, receiver],
                                payload: path, result: body.CreateValue(ARENA_LOCAL, unit))
                        }
                    }
                }
                expr = next
            }
            let term = body.ReadBlock(block).lastExpr
            if (term == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(term).kind) != ExprKind.EXIT) { continue }
            let target = if (returnsReceiver) {
                let value = body.CreateValue(ARENA_LOCAL, ArenaFuncResult(body.Types(), fn.signature))
                body.InsertBefore(term, ExprKind.LOAD, [root.returnValue], result: value)
                value
            } else {
                receiver
            }
            let initialized = ArenaConstant(body, block, trueConst, before: term)
            body.InsertBefore(term, ExprKind.STORE_ELEMENT_BY_NAME, [initialized, target], payload: path,
                result: body.CreateValue(ARENA_LOCAL, unit))
        }
    }

    private func GuardFinalizer(body: ChirFuncArena, name: StrId, refType: ChirTypeId, boolType: ChirTypeId): Unit {
        body.Unfreeze()
        let group = body.RootGroup()
        let root = body.ReadGroup(group)
        let receiver = body.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), 0)
        let guardBlock = body.CreateBlock(group)
        let flag = body.CreateValue(ARENA_LOCAL, refType)
        body.AppendExpr(guardBlock, ExprKind.GET_ELEMENT_BY_NAME, [receiver], result: flag,
            payload: [body.StoreIds([name]).Pack()])
        let initialized = body.CreateValue(ARENA_LOCAL, boolType)
        body.AppendExpr(guardBlock, ExprKind.LOAD, [flag], result: initialized)
        let exit = body.CreateBlock(group)
        body.AppendExpr(exit, ExprKind.EXIT, [])
        body.AppendExpr(guardBlock, ExprKind.BRANCH, [initialized, body.ReadBlock(root.entry).value,
            body.ReadBlock(exit).value], payload: [UInt64(SourceExprIndex(SourceExpr.OTHER))])
        body.SetGroupEntry(group, guardBlock)
    }
}

public class ArenaNoSideEffectMarker {
    public init() {}

    public func RunOnPackage(pkg: ChirArenaPackage, jobs!: Int64 = 1): Int64 {
        let types = pkg.typeArena
        let marked = Array<Bool>(Int64(types.FunctionCount()), repeat: false)
        let marker = ArenaAttr(Attribute.NO_SIDE_EFFECT)
        types.WithReadOnlyTypes({ =>
            ArenaRunSlotWorkers(marked.size, max(1, jobs), { _ =>
                { i: Int64 =>
                    let row = types.ReadFunction(UInt32(i))
                    marked[i] = (row.attrBits & marker) == 0 && Matches(types, row)
                }
            })
        })
        var count = 0i64
        for (i in 0..marked.size) {
            if (!marked[i]) { continue }
            let id = UInt32(i)
            var row = types.ReadFunction(id)
            row.attrBits |= marker
            types.SetFunction(id, row)
            count++
        }
        return count
    }

    private func Matches(types: ChirTypeReader, row: FuncSlot): Bool {
        if (row.signature == ARENA_INVALID_ID || row.sourceName == ARENA_INVALID_ID ||
            row.packageName == ARENA_INVALID_ID || (!row.defined && (row.attrBits & ArenaAttr(Attribute.ABSTRACT)) != 0)) {
            return false
        }
        let pkg = types.ReadString(row.packageName)
        if (pkg != "std.core" && pkg != "std.math") { return false }
        let name = types.ReadString(row.sourceName)
        if (pkg == "std.core" && name != "hashCode" && name != "compare" && name != "==") { return false }
        if (pkg == "std.math" && name != "round") { return false }
        let owner = if (row.owner == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { types.ReadDefinition(row.owner).typeId }
        let signature = types.ReadType(row.signature)
        let skipReceiver = owner != ARENA_INVALID_ID && (row.attrBits & ArenaAttr(Attribute.STATIC)) == 0 && signature.argLen > 1
        let first = if (skipReceiver) { 1u32 } else { 0u32 }
        let count = signature.argLen - first - 1
        let result = ArenaFuncResult(types, row.signature)
        if (pkg == "std.math") {
            if (owner != ARENA_INVALID_ID || count != 1) { return false }
            let arg = types.TypeArgument(row.signature, first)
            return ArenaTypeName(types, arg) == ArenaTypeName(types, result) &&
                ["Float16", "Float32", "Float64"].contains(ArenaTypeName(types, arg))
        }
        if (owner == ARENA_INVALID_ID) { return false }
        let receiver = ArenaTypeName(types, owner)
        if (name == "hashCode") {
            return count == 0 && (receiver == "Int64" || receiver == "Float64") && ArenaTypeName(types, result) == "Int64"
        }
        if (count != 1 || ArenaTypeName(types, types.TypeArgument(row.signature, first)) != receiver) { return false }
        let ret = ArenaTypeName(types, result)
        return (name == "compare" && (receiver == "String" || receiver == "Ordering") && ret == "Ordering") ||
            (name == "==" && receiver == "String" && ret == "Bool")
    }

    private func ArenaTypeName(types: ChirTypeReader, id: ChirTypeId): String {
        let row = types.ReadType(ArenaStripRefs(types, id))
        if (row.defId != ARENA_INVALID_ID) { return types.ReadString(types.ReadDefinition(row.defId).sourceName) }
        return TypeKindName(ArenaWireTypeKind(row.kind))
    }
}

private func ArenaInstantiate(types: ChirTypeArena, ty: ArenaMemberType): ChirTypeId {
    let resolved = ty.Resolve(types)
    let row = types.ReadType(resolved.id)
    if (resolved.bindings.isNone() || row.argLen == 0) { return resolved.id }
    let args = Array<ChirTypeId>(Int64(row.argLen), { i => ArenaInstantiate(types, resolved.Arg(types, UInt32(i))) })
    return types.ResolveOptType(row, args)
}

private func AppendArenaLayoutTypes(types: ChirTypeArena, ty: ArenaMemberType, result: ArrayList<ChirTypeId>): Unit {
    let def = types.ReadDefinition(types.ReadType(ty.id).defId)
    let bindings = ty.InDef(types, def)
    if (def.superClass != ARENA_INVALID_ID) {
        AppendArenaLayoutTypes(types, ArenaMemberType(def.superClass, bindings: bindings), result)
    }
    for (i in 0..def.members.len) {
        let member = types.ReadMember(types.DeclarationIdAt(def.members, i))
        result.add(ArenaInstantiate(types, ArenaMemberType(member.typeId, bindings: bindings)))
    }
}

func ArenaLayoutTypes(types: ChirTypeArena, ty: ChirTypeId): ArrayList<ChirTypeId> {
    let result = ArrayList<ChirTypeId>()
    AppendArenaLayoutTypes(types, ArenaMemberType(ty), result)
    return result
}

func ArenaEnumPayloadTypes(types: ChirTypeArena, ty: ChirTypeId, index: UInt32): Array<ChirTypeId> {
    let def = types.ReadDefinition(types.ReadType(ty).defId)
    let ctor = types.ReadEnumConstructor(types.DeclarationIdAt(def.constructors, index))
    let bindings = ArenaMemberType(ty).InDef(types, def)
    let hasSignature = ctor.signature != ARENA_INVALID_ID
    let count = if (hasSignature) { types.ReadType(ctor.signature).argLen - 1 } else { ctor.payloadTypes.len }
    return Array<ChirTypeId>(Int64(count), { i =>
        let param = if (hasSignature) { types.TypeArgument(ctor.signature, UInt32(i)) }
            else { types.DeclarationIdAt(ctor.payloadTypes, UInt32(i)) }
        ArenaInstantiate(types, ArenaMemberType(param, bindings: bindings))
    })
}

func ArenaEnumTrivial(types: ChirTypeReader, def: DefSlot): Bool {
    for (i in 0..def.constructors.len) {
        let ctor = types.ReadEnumConstructor(types.DeclarationIdAt(def.constructors, i))
        if (ctor.signature != ARENA_INVALID_ID) {
            if (types.ReadType(ctor.signature).argLen > 1) { return false }
        } else if (ctor.payloadTypes.len != 0) {
            return false
        }
    }
    return true
}

func ArenaOptionLike(types: ChirTypeReader, def: DefSlot): Bool {
    if (!def.isExhaustive || def.constructors.len != 2) { return false }
    let a = types.ReadEnumConstructor(types.DeclarationIdAt(def.constructors, 0)).payloadTypes.len
    let b = types.ReadEnumConstructor(types.DeclarationIdAt(def.constructors, 1)).payloadTypes.len
    return (a == 0 && b == 1) || (a == 1 && b == 0)
}

private func ArenaBoxReference(types: ChirTypeArena, ty: ChirTypeId): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(TypeKind.TYPE_BOXTYPE))
    return ArenaOptRef(types, types.ResolveOptType(row, [ty]))
}

private func ArenaRecursiveValueType(types: ChirTypeArena, expected: ChirTypeId, current: ChirTypeId,
    visited: HashSet<ChirTypeId>, checkSelf: Bool): Bool {
    if (checkSelf && current == expected) { return true }
    if (!visited.add(current)) { return false }
    let row = types.ReadType(current)
    match (ArenaWireTypeKind(row.kind)) {
        case TypeKind.TYPE_TUPLE =>
            for (i in 0..row.argLen) {
                if (ArenaRecursiveValueType(types, expected, types.TypeArgument(current, i), visited, true)) { return true }
            }
        case TypeKind.TYPE_STRUCT =>
            for (member in ArenaLayoutTypes(types, current)) {
                if (ArenaRecursiveValueType(types, expected, member, visited, true)) { return true }
            }
        case TypeKind.TYPE_ENUM =>
            let def = types.ReadDefinition(row.defId)
            for (i in 0..def.constructors.len) {
                for (param in ArenaEnumPayloadTypes(types, current, i)) {
                    if (ArenaRecursiveValueType(types, expected, param, visited, true)) { return true }
                }
            }
        case _ => ()
    }
    return false
}

private func ArenaGenericOrEqual(types: ChirTypeReader, left: ChirTypeId, right: ChirTypeId): Bool {
    let a = ArenaStripRefs(types, left)
    let b = ArenaStripRefs(types, right)
    if (a == b || ArenaTypeIs(types, a, TypeKind.TYPE_GENERIC)) { return true }
    let lhs = types.ReadType(a)
    let rhs = types.ReadType(b)
    if (lhs.kind != rhs.kind || lhs.argLen != rhs.argLen || lhs.defId != rhs.defId) { return false }
    for (i in 0..lhs.argLen) {
        if (!ArenaGenericOrEqual(types, types.TypeArgument(a, i), types.TypeArgument(b, i))) { return false }
    }
    return true
}

private func ArenaIsBoxOf(types: ChirTypeReader, left: ChirTypeId, right: ChirTypeId): Bool {
    let box = ArenaStripRefs(types, left)
    return ArenaTypeIs(types, box, TypeKind.TYPE_BOXTYPE) && ArenaGenericOrEqual(types, types.TypeArgument(box, 0), right)
}

public class ArenaBoxRecursionValueType {
    public init() {}

    public func RunOnPackage(pkg: ChirArenaPackage, jobs!: Int64 = 1): Unit {
        let types = pkg.typeArena
        let visited = HashSet<ChirTypeId>()
        for (id in pkg.definitions) {
            let def = types.ReadDefinition(id)
            if (def.kind == 1) { BoxEnum(pkg, id, def, visited) }
        }
        for (id in pkg.definitions) {
            let def = types.ReadDefinition(id)
            if (def.kind != 0) { continue }
            for (i in 0..def.members.len) {
                let member = types.DeclarationIdAt(def.members, i)
                let ty = types.ReadMember(member).typeId
                if (IsRecursive(types, ty, visited)) {
                    types.UpdateMemberType(member, ArenaBoxReference(types, ty))
                }
            }
        }
        let boxedDefs = types.WithReadOnlyTypes({ => BoxedDefinitions(types) })
        if (boxedDefs.isEmpty()) { return }
        let bodies = pkg.SnapshotBodies()
        types.RunTypeWorkers(bodies.size, jobs, { i, _ =>
            let body = bodies[i] ?? return;
            let end = body.ExprCount()
            body.Unfreeze()
            for (expr in 0..end) { RunOnExpr(body, types, boxedDefs, expr) }
        }, { i, maps => bodies[i].getOrThrow().PatchProvisionalIds(maps) })
    }

    private func BoxedDefinitions(types: ChirTypeArena): HashSet<DefId> {
        let boxed = HashSet<DefId>()
        let memo = Array<UInt8>(Int64(types.TypeCount()), repeat: 0)
        for (id in 0..types.DefinitionCount()) {
            let def = types.ReadDefinition(id)
            if (def.kind == 0) {
                for (i in 0..def.members.len) {
                    let ty = types.ReadMember(types.DeclarationIdAt(def.members, i)).typeId
                    if (HasBoxMemo(types, ty, memo)) { boxed.add(id); break }
                }
            } else if (def.kind == 1) {
                for (i in 0..def.constructors.len) {
                    let ctor = types.ReadEnumConstructor(types.DeclarationIdAt(def.constructors, i))
                    if (ctor.signature == ARENA_INVALID_ID) {
                        for (j in 0..ctor.payloadTypes.len) {
                            if (HasBoxMemo(types, types.DeclarationIdAt(ctor.payloadTypes, j), memo)) { boxed.add(id); break }
                        }
                    } else {
                        let arity = types.ReadType(ctor.signature).argLen
                        if (arity == 0) { continue }
                        for (j in 0..(arity - 1)) {
                            if (HasBoxMemo(types, types.TypeArgument(ctor.signature, j), memo)) { boxed.add(id); break }
                        }
                    }
                    if (boxed.contains(id)) { break }
                }
            }
        }
        return boxed
    }

    private func HasBoxMemo(types: ChirTypeReader, id: ChirTypeId, memo: Array<UInt8>): Bool {
        if (id == ARENA_INVALID_ID) { return false }
        let index = Int64(id)
        if (index < 0 || index >= memo.size) { return HasBox(types, id) }
        if (memo[index] != 0) { return memo[index] == 2 }
        let row = types.ReadType(id)
        var hasBox = row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_BOXTYPE))
        if (!hasBox) {
            for (i in 0..row.argLen) {
                if (HasBoxMemo(types, types.TypeArgument(id, i), memo)) { hasBox = true; break }
            }
        }
        memo[index] = if (hasBox) { 2u8 } else { 1u8 }
        return hasBox
    }

    private func HasBox(types: ChirTypeReader, id: ChirTypeId): Bool {
        if (id == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(id)
        if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_BOXTYPE))) { return true }
        for (i in 0..row.argLen) {
            if (HasBox(types, types.TypeArgument(id, i))) { return true }
        }
        return false
    }

    private func IsRecursive(types: ChirTypeArena, ty: ChirTypeId, visited: HashSet<ChirTypeId>): Bool {
        let kind = ArenaWireTypeKind(types.ReadType(ty).kind)
        if (kind != TypeKind.TYPE_TUPLE && kind != TypeKind.TYPE_STRUCT && kind != TypeKind.TYPE_ENUM) { return false }
        visited.clear()
        return ArenaRecursiveValueType(types, ty, ty, visited, false)
    }

    private func BoxEnum(pkg: ChirArenaPackage, id: DefId, def: DefSlot, visited: HashSet<ChirTypeId>): Unit {
        let types = pkg.typeArena
        var changed = false
        let ids = ArrayList<UInt32>(Int64(def.constructors.len))
        for (i in 0..def.constructors.len) {
            let ctorId = types.DeclarationIdAt(def.constructors, i)
            let ctor = types.ReadEnumConstructor(ctorId)
            let signature = ctor.signature
            if (signature == ARENA_INVALID_ID) {
                ids.add(ctorId)
                continue
            }
            let sig = types.ReadType(signature)
            var parameters: Option<Array<ChirTypeId>> = None
            for (j in 0..(max(sig.argLen, 1u32) - 1)) {
                let ty = types.TypeArgument(signature, j)
                if (!IsRecursive(types, ty, visited)) { continue }
                let args = parameters ?? Array<ChirTypeId>(Int64(sig.argLen), { k => types.TypeArgument(signature, UInt32(k)) })
                args[Int64(j)] = ArenaBoxReference(types, ty)
                parameters = Some(args)
            }
            if (let Some(args) <- parameters) {
                changed = true
                var updated = ctor
                updated.signature = types.InternType(sig, args)
                let newCtorId = types.AddEnumConstructor(updated)
                if (let Some(extra) <- pkg.wireMetadata.ctors.get(ctorId)) { pkg.wireMetadata.ctors[newCtorId] = extra }
                ids.add(newCtorId)
            } else {
                ids.add(ctorId)
            }
        }
        if (changed) {
            var row = def
            row.constructors = types.StoreDeclarationIds(ids.toArray())
            types.SetDefinition(id, row)
        }
    }

    private func RunOnExpr(body: ChirFuncArena, types: ChirTypeArena, boxedDefs: HashSet<DefId>, expr: ExprId): Unit {
        if (body.IsDeleted(expr)) { return }
        let row = body.ReadExpr(expr)
        match (ArenaExprKind(row.kind)) {
            case ExprKind.STORE_ELEMENT_REF =>
                let target = TargetType(body, types, boxedDefs, expr, 1)
                BoxOperand(body, types, expr, 0, target)
            case ExprKind.GET_ELEMENT_REF =>
                let base = ArenaStripRefs(types, body.ReadValue(body.Operand(expr, 0)).typeId)
                if (ArenaTypeIs(types, base, TypeKind.TYPE_ENUM)) { return }
                let field = TargetType(body, types, boxedDefs, expr, 0)
                let target = ArenaStripRefs(types, body.ReadValue(row.result).typeId)
                if (!ArenaIsBoxOf(types, field, target)) { return }
                ArenaRequire(body.ReadValue(row.result).userLen == 1, "recursive arena field must have one load")
                let load = body.User(row.result, 0)
                ArenaRequire(ArenaExprKind(body.ReadExpr(load).kind) == ExprKind.LOAD, "recursive arena field load expected")
                let ref = ArenaBoxReference(types, target)
                body.UpdateValueType(row.result, ArenaOptRef(types, ref))
                UnboxResult(body, load, target, ref)
            case ExprKind.TUPLE =>
                let ty = body.ReadValue(row.result).typeId
                if (!ArenaTypeIs(types, ty, TypeKind.TYPE_ENUM) || body.OperandCount(expr) == 0 ||
                    !MayHaveBox(types, boxedDefs, ty)) { return }
                let tag = ArenaConstOf(body, body.Operand(expr, 0)) ?? return
                let args = ArenaEnumPayloadTypes(types, ty, UInt32(tag.bits))
                let boxes = Array<ChirTypeId>(args.size, { i =>
                    let ty = body.ReadValue(body.Operand(expr, UInt32(i + 1))).typeId
                    if (ArenaIsBoxOf(types, args[i], ty)) { ArenaBoxReference(types, ty) } else { ARENA_INVALID_ID }
                })
                for (i in 0..boxes.size) {
                    if (boxes[i] != ARENA_INVALID_ID) { InsertBox(body, expr, UInt32(i + 1), boxes[i]) }
                }
            case ExprKind.CLASS_STATIC_CAST => RewriteEnumCast(body, types, boxedDefs, expr)
            case ExprKind.FIELD =>
                let base = body.ReadValue(body.Operand(expr, 0)).typeId
                if (ArenaTypeIs(types, base, TypeKind.TYPE_ENUM)) { return }
                let field = TargetType(body, types, boxedDefs, expr, 0)
                let target = body.ReadValue(row.result).typeId
                if (ArenaIsBoxOf(types, field, target)) { UnboxResult(body, expr, target, ArenaBoxReference(types, target)) }
            case _ => ()
        }
    }

    private func MayHaveBox(types: ChirTypeReader, boxedDefs: HashSet<DefId>, ty: ChirTypeId): Bool {
        return boxedDefs.contains(types.ReadType(ty).defId) || HasBox(types, ty)
    }

    private func TargetType(body: ChirBodyReader, types: ChirTypeArena, boxedDefs: HashSet<DefId>,
        expr: ExprId, operand: UInt32): ChirTypeId {
        var ty = body.ReadValue(body.Operand(expr, operand)).typeId
        let path = body.Payload(expr)
        for (i in 0..path.len) {
            ty = ArenaStripRefs(types, ty)
            let index = UInt32(body.WordAt(path, i))
            if (ty == ARENA_INVALID_ID) { return ty }
            let row = types.ReadType(ty)
            match (ArenaWireTypeKind(row.kind)) {
                case TypeKind.TYPE_RAWARRAY | TypeKind.TYPE_VARRAY =>
                    ty = types.TypeArgument(ty, 0)
                case TypeKind.TYPE_TUPLE =>
                    if (index >= row.argLen) { return ARENA_INVALID_ID }
                    ty = types.TypeArgument(ty, index)
                case TypeKind.TYPE_ENUM =>
                    // The only direct member is the unboxed selector.
                    return ARENA_INVALID_ID
                case TypeKind.TYPE_STRUCT | TypeKind.TYPE_CLASS =>
                    if (row.defId == ARENA_INVALID_ID ||
                        (i + 1 == path.len && row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_STRUCT)) &&
                            !MayHaveBox(types, boxedDefs, ty))) { return ARENA_INVALID_ID }
                    let members = ArenaLayoutTypes(types, ty)
                    if (Int64(index) >= members.size) { return ARENA_INVALID_ID }
                    ty = members[Int64(index)]
                case _ => return ARENA_INVALID_ID
            }
        }
        return ty
    }

    private func BoxOperand(body: ChirFuncArena, types: ChirTypeArena, expr: ExprId,
        operand: UInt32, target: ChirTypeId): Unit {
        let value = body.Operand(expr, operand)
        let ty = body.ReadValue(value).typeId
        if (ArenaIsBoxOf(types, target, ty)) { InsertBox(body, expr, operand, ArenaBoxReference(types, ty)) }
    }

    private func InsertBox(body: ChirFuncArena, expr: ExprId, operand: UInt32, ty: ChirTypeId): Unit {
        let value = body.Operand(expr, operand)
        let box = body.CreateValue(ARENA_LOCAL, ty)
        body.InsertBefore(expr, ExprKind.BOX, [value], result: box)
        body.ReplaceOperand(expr, operand, box)
    }

    private func UnboxResult(body: ChirFuncArena, expr: ExprId, target: ChirTypeId, box: ChirTypeId): Unit {
        let source = body.ReadExpr(expr).result
        let value = body.CreateValue(ARENA_LOCAL, target)
        body.UpdateValueType(source, box)
        body.ReplaceUses(source, value)
        let next = body.ReadLink(expr).next
        if (next != ARENA_INVALID_ID) {
            body.InsertBefore(next, ExprKind.UNBOX_TO_VALUE, [source], result: value)
        } else {
            body.AppendExpr(body.ReadLink(expr).parent, ExprKind.UNBOX_TO_VALUE, [source], result: value)
        }
    }

    private func RewriteEnumCast(body: ChirFuncArena, types: ChirTypeArena, boxedDefs: HashSet<DefId>,
        expr: ExprId): Unit {
        let source = body.ReadValue(body.Operand(expr, 0)).typeId
        let result = body.ReadExpr(expr).result
        let tuple = body.ReadValue(result).typeId
        if (!ArenaTypeIs(types, source, TypeKind.TYPE_ENUM) || !ArenaTypeIs(types, tuple, TypeKind.TYPE_TUPLE) ||
            !MayHaveBox(types, boxedDefs, source)) { return }
        let def = types.ReadDefinition(types.ReadType(source).defId)
        let desc = types.ReadType(tuple)
        for (i in 0..def.constructors.len) {
            let args = ArenaEnumPayloadTypes(types, source, i)
            if (args.size + 1 != Int64(desc.argLen)) { continue }
            let items = Array<ChirTypeId>(Int64(desc.argLen), { j => types.TypeArgument(tuple, UInt32(j)) })
            var changed = false
            var compatible = true
            for (j in 0..args.size) {
                if (ArenaIsBoxOf(types, args[j], items[j + 1])) {
                    items[j + 1] = ArenaBoxReference(types, items[j + 1])
                    changed = true
                } else if (!ArenaGenericOrEqual(types, args[j], items[j + 1])) {
                    compatible = false
                    break
                }
            }
            if (changed && compatible) {
                body.UpdateValueType(result, types.ResolveOptType(desc, items))
                return
            }
        }
    }
}

func ArenaHasGenericValueLayout(types: ChirTypeReader, ty: ChirTypeId): Bool {
    if (ty == ARENA_INVALID_ID) { return false }
    let row = types.ReadType(ty)
    return match (ArenaWireTypeKind(row.kind)) {
        case TypeKind.TYPE_GENERIC => true
        case TypeKind.TYPE_ENUM | TypeKind.TYPE_STRUCT | TypeKind.TYPE_TUPLE | TypeKind.TYPE_VARRAY =>
            for (i in 0..row.argLen) {
                if (ArenaHasGenericValueLayout(types, types.TypeArgument(ty, i))) { return true }
            }
            false
        case _ => false
    }
}

private func ArenaLocalMode(types: ChirTypeReader, ty: ChirTypeId): UInt8 {
    let base = ArenaStripRefs(types, ty)
    if (base == ARENA_INVALID_ID) { return 0 }
    let mode = types.ReadType(base).modal
    return if (mode == 0 || IsCopyable(types, base)) { 0 } else { mode }
}

/**
 * Whether a CastToConcrete from `from` to the local-region type `to` may become a local Box after
 * instantiation. Keeps the heap-box widening rules of boxing: a Copyable or non-modal value converted
 * to a maybe-local interface does not allocate in the local region.
 */
func ArenaCastMayBoxInLocalRegion(types: ChirTypeReader, from: ChirTypeId, to: ChirTypeId): Bool {
    if (from == ARENA_INVALID_ID || to == ARENA_INVALID_ID || ArenaOptRefDepth(types, to) == 0) { return false }
    let source = ArenaStripRefs(types, from)
    let target = ArenaStripRefs(types, to)
    if (!ArenaTypeIs(types, source, TypeKind.TYPE_GENERIC) && !IsValueType(types, source)) { return false }
    let targetIsClass = ArenaTypeIs(types, target, TypeKind.TYPE_CLASS)
    if (!targetIsClass && !ArenaTypeIs(types, target, TypeKind.TYPE_BOXTYPE)) { return false }
    if (ArenaLocalMode(types, to) == 0) { return false }
    let targetRow = types.ReadType(target)
    if (targetIsClass && types.ReadDefinition(targetRow.defId).isInterface && targetRow.modal == 1 &&
        (IsCopyable(types, source) || types.ReadType(source).modal == 0)) {
        return false
    }
    return true
}

public class ArenaSetMemRegion {
    public init() {}

    public func RunOnPackage(pkg: ChirArenaPackage, jobs!: Int64 = 1): Unit {
        let types = pkg.typeArena
        let hasModalTypes = types.WithReadOnlyTypes({ =>
            for (id in 0..types.TypeCount()) {
                if (types.ReadType(id).modal != 0) { return true }
            }
            false
        })
        let wrappers = HashSet<FuncId>()
        if (hasModalTypes) {
            for ((id, extra) in pkg.wireMetadata.funcs) {
                for (i in 0..extra.annotations.len) {
                    let annotation = pkg.wireMetadata.annotations[extra.annotations.start + i]
                    if (annotation.kind == CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD && annotation.present) { wrappers.add(id) }
                }
            }
        }
        let exclave = ArenaAttr(Attribute.EXCLAVE)
        let flagged = Array<Bool>(Int64(types.FunctionCount()), repeat: false)
        types.WithReadOnlyTypes({ =>
            ArenaForEachFunction(pkg, jobs, { id, body =>
                if (body.RootGroup() == ARENA_INVALID_ID) { return }
                let isExclave = (types.ReadFunction(id).attrBits & exclave) != 0
                flagged[Int64(id)] = isExclave
                // Exclave blocks and lambdas can also occur in ordinary functions.
                if (hasModalTypes || isExclave || body.MayHaveNestedExclave()) {
                    ArenaRegionMarker(body).Run(wrappers.contains(id), analyze: hasModalTypes)
                }
            })
        })
        for (i in 0..flagged.size) {
            if (!flagged[i]) { continue }
            let id = UInt32(i)
            var fn = types.ReadFunction(id)
            fn.attrBits &= (UInt64.Max ^ exclave)
            types.SetFunction(id, fn)
        }
    }
}

private class ArenaRegionMarker {
    private let body: ChirFuncArena
    private let types: ChirTypeReader
    private let owners = HashSet<GroupId>()
    private let paramOwners = HashMap<ValId, GroupId>()

    init(body: ChirFuncArena) {
        this.body = body
        types = body.Types()
    }

    func Run(wrapped: Bool, analyze!: Bool): Unit {
        body.Unfreeze()
        if (analyze && !wrapped) {
            for (id in 0..body.GroupCount()) {
                let group = body.ReadGroup(id)
                let params = ArenaSpan(start: group.paramStart, len: group.paramLen)
                for (i in 0..params.len) { paramOwners[body.IdAt(params, i)] = id }
            }
            for (expr in 0..body.ExprCount()) {
                if (!body.IsDeleted(expr)) { Analyze(expr) }
            }
            for (id in 0..body.GroupCount()) {
                if (owners.contains(id) && !IsExclaveBody(id)) { SetBoundaries(id) }
            }
        }
        Flatten(body.RootGroup())
    }

    private func GroupOf(expr: ExprId): GroupId { body.ReadBlock(body.ReadLink(expr).parent).group }

    private func IsLambda(expr: ExprId): Bool { ArenaExprKind(body.ReadExpr(expr).kind) == ExprKind.LAMBDA }

    private func FunctionGroup(group: GroupId): GroupId {
        let owner = body.ReadGroup(group).ownerExpr
        if (owner == ARENA_INVALID_ID || IsLambda(owner)) { return group }
        return FunctionGroup(GroupOf(owner))
    }

    private func IsExclaveBody(group: GroupId): Bool {
        let owner = body.ReadGroup(group).ownerExpr
        if (owner == ARENA_INVALID_ID) {
            return (types.ReadFunction(body.FunctionId()).attrBits & ArenaAttr(Attribute.EXCLAVE)) != 0
        }
        return ArenaExprKind(body.ReadExpr(owner).kind) == ExprKind.EXCLAVE ||
            (IsLambda(owner) && (body.ExprAttributes(owner)[0] & ArenaAttr(Attribute.EXCLAVE)) != 0)
    }

    private func IsInExclave(group: GroupId): Bool {
        if (IsExclaveBody(group)) { return true }
        let owner = body.ReadGroup(group).ownerExpr
        if (owner == ARENA_INVALID_ID || IsLambda(owner)) { return false }
        return IsInExclave(GroupOf(owner))
    }

    private func ReturnOnlyInExclave(value: ValId, enclosing: GroupId): Bool {
        if (body.ReadGroup(enclosing).returnValue != value) { return false }
        for (i in 0..body.ReadValue(value).userLen) {
            let user = body.User(value, i)
            if (ArenaExprKind(body.ReadExpr(user).kind) != ExprKind.STORE || body.Operand(user, 1) != value ||
                ArenaTypeIs(types, body.ReadValue(body.Operand(user, 0)).typeId, TypeKind.TYPE_NOTHING)) { continue }
            if (!IsInExclave(GroupOf(user))) { return false }
        }
        return true
    }

    private func Analyze(expr: ExprId): Unit {
        let group = GroupOf(expr)
        let kind = ArenaExprKind(body.ReadExpr(expr).kind)
        if (kind != ExprKind.LAMBDA && IsInExclave(group)) { return }
        let enclosing = FunctionGroup(group)
        let result = body.ReadExpr(expr).result
        let ty = if (result == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { body.ReadValue(result).typeId }
        let mode = ArenaLocalMode(types, ty)
        let needed = match (kind) {
            case ExprKind.APPLY | ExprKind.TRY_APPLY | ExprKind.INVOKE | ExprKind.INVOKESTATIC |
                ExprKind.TRY_INVOKE | ExprKind.TRY_INVOKESTATIC => mode != 0 || CallNeedsRegion(expr, kind)
            case ExprKind.LAMBDA => AnalyzeLambda(expr, group)
            case ExprKind.RAW_ARRAY_ALLOCATE | ExprKind.TRY_RAW_ARRAY_ALLOCATE => mode != 0
            // Boxing a Nothing operand never runs, so it allocates nothing in the region.
            case ExprKind.BOX => mode != 0 &&
                !ArenaTypeIs(types, body.ReadValue(body.Operand(expr, 0)).typeId, TypeKind.TYPE_NOTHING)
            case ExprKind.ALLOCATE | ExprKind.TRY_ALLOCATE | ExprKind.TUPLE =>
                let base = ArenaStripRefs(types, ty)
                mode != 0 && (IsGenericRelated(types, base) || (ArenaTypeIs(types, base, TypeKind.TYPE_ENUM) &&
                    !ArenaEnumTrivial(types, types.ReadDefinition(types.ReadType(base).defId)))) &&
                    !ReturnOnlyInExclave(result, enclosing)
            case ExprKind.CONSTANT => mode == 2
            // Instantiation during inlining or devirtualization can turn this conversion into a local Box.
            // Reserve its region now, while exclave boundaries are still available.
            case ExprKind.CAST_TO_CONCRETE => mode != 0 && ArenaCastMayBoxInLocalRegion(types,
                body.ReadValue(body.Operand(expr, 0)).typeId, ty)
            case _ => false
        }
        if (needed) { owners.add(enclosing) }
    }

    private func AnalyzeLambda(expr: ExprId, parent: GroupId): Bool {
        let owned = body.OwnedGroups(expr)
        if (owned.len != 0) {
            let group = body.IdAt(owned, 0)
            for (value in body.GetCapturedVariables(expr)) {
                if (ArenaLocalMode(types, body.ReadValue(value).typeId) == 0) { continue }
                let captured = if (ArenaValueTag(value) == ARENA_PARAMETER) { paramOwners.get(value) ?? continue }
                    else {
                        let defining = body.ReadValue(value).defExpr
                        if (defining == ARENA_INVALID_ID) { continue }
                        FunctionGroup(GroupOf(defining))
                    }
                var cursor = group
                while (cursor != captured) {
                    owners.add(cursor)
                    let owner = body.ReadGroup(cursor).ownerExpr
                    if (owner == ARENA_INVALID_ID) { break }
                    cursor = FunctionGroup(GroupOf(owner))
                }
                owners.add(captured)
            }
        }
        let ty = ArenaPayloadType(body, expr)
        return ArenaLocalMode(types, ty) != 0 && !IsInExclave(parent)
    }

    // A value passed to a generic-sized `@local?` parameter is boxed by the caller, in the caller's region.
    private func BoxesLocalArgument(expr: ExprId, index: UInt32, argOffset: UInt32, declared: ChirTypeId): Bool {
        let declaredBase = ArenaStripRefs(types, declared)
        let operandIndex = index + argOffset
        if (!ArenaHasGenericValueLayout(types, declaredBase) || operandIndex >= body.FirstSuccessor(expr)) {
            return false
        }
        let actualBase = ArenaStripRefs(types, body.ReadValue(body.Operand(expr, operandIndex)).typeId)
        return IsValueType(types, actualBase) && !IsCopyable(types, actualBase)
    }

    private func CallNeedsRegion(expr: ExprId, kind: ExprKind): Bool {
        let callee = body.Operand(expr, 0)
        let argOffset = if (kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC) { 2u32 } else { 1u32 }
        if (ArenaValueTag(callee) == ARENA_FUNCTION) {
            let raw = types.ReadFunction(body.ReadValue(callee).meta)
            if ((kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY) && raw.kind >= 4 && raw.kind <= 7 &&
                raw.owner != ARENA_INVALID_ID && types.ReadType(raw.signature).argLen > 1 &&
                ArenaLocalMode(types, types.TypeArgument(raw.signature, 0)) != 0) { return true }
            let row = if (raw.genericDecl != ARENA_INVALID_ID) { types.ReadFunction(raw.genericDecl) } else { raw }
            if (ArenaLocalMode(types, ArenaFuncResult(types, row.signature)) != 0) { return true }
            for (i in 0..(types.ReadType(row.signature).argLen - 1)) {
                let declared = types.TypeArgument(row.signature, i)
                let mode = ArenaLocalMode(types, declared)
                if (mode == 1 && BoxesLocalArgument(expr, i, argOffset, declared)) { return true }
                if (mode == 2 || (mode == 1 && i < row.defaultHelpers.len &&
                    types.DeclarationIdAt(row.defaultHelpers, i) != ARENA_INVALID_ID)) { return true }
            }
        } else if (ArenaValueTag(callee) == ARENA_LOCAL) {
            let def = body.ReadValue(callee).defExpr
            if (def == ARENA_INVALID_ID || !IsLambda(def)) { return false }
            let decl = ArenaLambdaPayload(body, body.Payload(def)).genericDecl
            let lambda = if (decl == ARENA_INVALID_ID) { def } else { decl }
            let signature = ArenaLambdaPayload(body, body.Payload(lambda)).signature
            if (ArenaLocalMode(types, ArenaFuncResult(types, signature)) != 0) { return true }
            let params = body.LambdaParameters(lambda)
            for (i in 0..params.len) {
                let value = body.IdAt(params, i)
                let declared = body.ReadValue(value).typeId
                let mode = ArenaLocalMode(types, declared)
                if (mode == 1 && BoxesLocalArgument(expr, i, argOffset, declared)) { return true }
                if (mode == 2 || (mode == 1 && body.ParameterDefaultValue(value) != ARENA_INVALID_ID)) { return true }
            }
        }
        return false
    }

    private func SetBoundaries(group: GroupId): Unit {
        let entry = body.ReadGroup(group).entry
        body.InsertBefore(body.ReadBlock(entry).firstExpr, ExprKind.START_REGION, [])
        for (block in ArenaGroupBlocks(body, group)) {
            let term = body.ReadBlock(block).lastExpr
            let kind = ArenaExprKind(body.ReadExpr(term).kind)
            if (kind == ExprKind.EXIT || kind == ExprKind.EXCLAVE) { body.InsertBefore(term, ExprKind.END_REGION, []) }
        }
    }

    private func Flatten(group: GroupId): Unit {
        for (block in ArenaGroupBlocks(body, group)) {
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                let children = body.OwnedGroups(expr)
                for (i in 0..children.len) { Flatten(body.IdAt(children, i)) }
                let next = body.ReadLink(expr).next
                if (ArenaExprKind(body.ReadExpr(expr).kind) == ExprKind.EXCLAVE) {
                    let owned = body.DetachOwnedGroups(expr)
                    let entry = ArenaMoveGroupBlocks(body, owned[0], group)
                    body.RemoveExpr(expr)
                    ArenaAppendGoto(body, block, entry)
                } else if (IsLambda(expr)) {
                    let (low, high) = body.ExprAttributes(expr)
                    if ((low & ArenaAttr(Attribute.EXCLAVE)) != 0) {
                        body.SetExprAttributes(expr, low & (UInt64.Max ^ ArenaAttr(Attribute.EXCLAVE)), high)
                    }
                }
                expr = next
            }
        }
    }
}
