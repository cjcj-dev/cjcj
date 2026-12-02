package cjcj::chir

import std.collection.*

private func OptDefinition(body: ChirBodyReader, value: ValId, kind: ExprKind): ExprId {
    if (ArenaValueTag(value) != ARENA_LOCAL) { return ARENA_INVALID_ID }
    let def = body.ReadValue(value).defExpr
    if (def != ARENA_INVALID_ID && ArenaExprKind(body.ReadExpr(def).kind) == kind) { def } else { ARENA_INVALID_ID }
}

private func OptType(types: ChirTypeArena, kind: TypeKind): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(kind))
    return types.InternType(row, [])
}

func ArenaOptParameters(body: ChirBodyReader, group: GroupSlot): Array<ValId> {
    Array<ValId>(Int64(group.paramLen), { i =>
        body.IdAt(ArenaSpan(start: group.paramStart, len: group.paramLen), UInt32(i))
    })
}

private func OptIntrinsic(body: ChirBodyReader, expr: ExprId, kind: IntrinsicKind): Bool {
    ArenaExprKind(body.ReadExpr(expr).kind) == ExprKind.INTRINSIC &&
        body.WordAt(body.Payload(expr), 1) == UInt64(ArenaIntrinsicOrdinal(kind))
}

public class ArenaSmallOpts {
    private let pkg: ChirArenaPackage
    private let types: ChirTypeArena
    private let effects = ArenaOptEffectMap()

    public init(pkg: ChirArenaPackage) {
        this.pkg = pkg
        types = pkg.typeArena
    }

    public func GetEffectMap(): ArenaOptEffectMap { effects }

    private func OptFinish(body: ChirFuncArena): Unit {
        ArenaOptClearWirePredecessors(pkg, body)
        body.Freeze(verify: true)
        body.Unfreeze()
    }

    public func RunArrayListOpt(): Int64 {
        let inliner = ArenaFunctionInline(pkg)
        var changed = 0i64
        for (id in 0..types.FunctionCount()) {
            let body = pkg.GetBody(id) ?? continue
            let fn = types.ReadFunction(id)
            if (body.RootGroup() == ARENA_INVALID_ID) { continue }
            if (!ArenaOptFunctionNamed(types, fn, "std.collection", "ArrayList", "[]") &&
                !ArenaOptFunctionNamed(types, fn, "std.collection", "ArrayList", "==") &&
                !ArenaOptFunctionNamed(types, fn, "std.collection", "ArrayListIterator", "next")) { continue }
            let before = changed
            body.Unfreeze()
            for (expr in 0..body.ExprCount()) {
                if (body.IsDeleted(expr) || ArenaExprKind(body.ReadExpr(expr).kind) != ExprKind.APPLY) { continue }
                let callee = body.Operand(expr, 0)
                if (ArenaValueTag(callee) != ARENA_FUNCTION) { continue }
                let row = types.ReadFunction(body.ReadValue(callee).meta)
                if ((ArenaOptFunctionNamed(types, row, "std.core", "Array", "getUnchecked") ||
                    ArenaOptFunctionNamed(types, row, "std.core", "Array", "setUnchecked")) &&
                    inliner.TryInline(body, expr, force: true)) { changed++ }
            }
            changed += RewriteArrayListStart(body)
            if (changed != before) { OptFinish(body) }
        }
        effects.Merge(inliner.GetEffectMap())
        if (changed != 0) { pkg.RebuildGlobalUses() }
        return changed
    }

    private func RewriteArrayListStart(body: ChirFuncArena): Int64 {
        var changed = 0i64
        let root = body.ReadGroup(body.RootGroup())
        let params = ArenaOptParameters(body, root)
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr) || ArenaExprKind(body.ReadExpr(expr).kind) != ExprKind.FIELD ||
                !Member(body, expr, "std.core", "Array", "start")) { continue }
            let list = LoadedMember(body, body.Operand(expr, 0), "ArrayList")
            if (list == ARENA_INVALID_ID) { continue }
            if (!params.contains(list)) {
                let iterator = LoadedMember(body, list, "ArrayListIterator")
                if (iterator == ARENA_INVALID_ID || !params.contains(iterator)) { continue }
            }
            let result = body.ReadExpr(expr).result
            if (result == ARENA_INVALID_ID || !ArenaOptKind(types, body.ReadValue(result).typeId, TypeKind.TYPE_INT64)) {
                continue
            }
            let zero = ArenaOptLiteral(body, body.ReadValue(result).typeId, LiteralKind.INT)
            ArenaOptRewrite(body, expr, ExprKind.CONSTANT, [zero], [])
            changed++
        }
        return changed
    }

    private func LoadedMember(body: ChirBodyReader, value: ValId, owner: String): ValId {
        let load = OptDefinition(body, value, ExprKind.LOAD)
        if (load == ARENA_INVALID_ID) { return load }
        let ref = OptDefinition(body, body.Operand(load, 0), ExprKind.GET_ELEMENT_REF)
        if (ref == ARENA_INVALID_ID || !Member(body, ref, "std.collection", owner, "myData")) { return ARENA_INVALID_ID }
        return body.Operand(ref, 0)
    }

    private func Member(body: ChirBodyReader, expr: ExprId, packageName: String, owner: String, name: String): Bool {
        let path = body.Payload(expr)
        if (path.len != 1) { return false }
        let base = ArenaOptStripRefs(types, body.ReadValue(body.Operand(expr, 0)).typeId)
        if (base == ARENA_INVALID_ID) { return false }
        let defId = types.ReadType(base).defId
        if (defId == ARENA_INVALID_ID) { return false }
        let def = types.ReadDefinition(defId)
        if (!NamedDefinition(def, packageName, owner)) { return false }
        let index = body.WordAt(path, 0)
        if (index >= UInt64(def.members.len)) { return false }
        let row = types.ReadMember(types.DeclarationIdAt(def.members, UInt32(index)))
        return row.name != ARENA_INVALID_ID && types.ReadString(row.name) == name
    }

    private func NamedDefinition(def: DefSlot, packageName: String, name: String): Bool {
        def.packageName != ARENA_INVALID_ID && def.sourceName != ARENA_INVALID_ID &&
            types.ReadString(def.packageName) == packageName && types.ReadString(def.sourceName) == name
    }

    public func RunArrayLambdaOpt(): Int64 {
        RunLocal({ body => ArrayLambdaOpt(body) })
    }

    private func ArrayLambdaOpt(body: ChirFuncArena): Int64 {
        var changed = 0i64
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr)) { continue }
            if (RewriteArrayLambda(body, expr) || DropZeroArrayInit(body, expr)) { changed++ }
        }
        return changed
    }

    private func RewriteArrayLambda(body: ChirFuncArena, expr: ExprId): Bool {
        let row = body.ReadExpr(expr)
        if (ArenaExprKind(row.kind) != ExprKind.APPLY || body.FirstSuccessor(expr) != 3) { return false }
        let callee = body.Operand(expr, 0)
        if (ArenaValueTag(callee) != ARENA_FUNCTION || !ArenaOptFunctionNamed(types,
            types.ReadFunction(body.ReadValue(callee).meta), "std.core", "", "arrayInitByFunction")) { return false }
        let raw = body.Operand(expr, 1)
        let def = body.ReadValue(raw).defExpr
        if (def == ARENA_INVALID_ID) { return false }
        let kind = ArenaExprKind(body.ReadExpr(def).kind)
        if (kind != ExprKind.RAW_ARRAY_ALLOCATE && kind != ExprKind.TRY_RAW_ARRAY_ALLOCATE) { return false }
        let lambda = OptDefinition(body, body.Operand(expr, 2), ExprKind.LAMBDA)
        if (lambda == ARENA_INVALID_ID) { return false }
        let constant = ConstantLambda(body, lambda)
        if (constant == ARENA_INVALID_ID) { return false }
        if (row.result != ARENA_INVALID_ID && body.ReadValue(raw).typeId != body.ReadValue(row.result).typeId) {
            return false
        }
        let value = body.CreateValue(ARENA_LOCAL, body.ReadValue(body.ReadExpr(constant).result).typeId)
        body.InsertBefore(expr, ExprKind.CONSTANT, [body.Operand(constant, 0)], result: value,
            loc: body.ReadExpr(constant).packedLoc)
        let initialization = body.InsertBefore(expr, ExprKind.RAW_ARRAY_INIT_BY_VALUE, [raw, body.Operand(def, 0), value],
            result: body.CreateValue(ARENA_LOCAL, OptType(types, TypeKind.TYPE_UNIT)), loc: row.packedLoc)
        CopyExprInfo(body, expr, initialization)
        if (row.result != ARENA_INVALID_ID) {
            body.ReplaceUses(row.result, raw)
            ArenaOptRetargetReturnSlots(body, row.result, raw)
        }
        body.RemoveExpr(expr)
        return true
    }

    private func ConstantLambda(body: ChirBodyReader, lambda: ExprId): ExprId {
        let groups = body.OwnedGroups(lambda)
        if (groups.len != 1) { return ARENA_INVALID_ID }
        let group = body.ReadGroup(body.IdAt(groups, 0))
        let ret = group.returnValue
        if (group.blockLen != 1 || group.entry == ARENA_INVALID_ID || ret == ARENA_INVALID_ID ||
            body.ReadValue(ret).userLen != 1) { return ARENA_INVALID_ID }
        let allocate = OptDefinition(body, ret, ExprKind.ALLOCATE)
        let store = body.User(ret, 0)
        if (allocate == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(store).kind) != ExprKind.STORE ||
            body.Operand(store, 1) != ret) { return ARENA_INVALID_ID }
        let constant = OptDefinition(body, body.Operand(store, 0), ExprKind.CONSTANT)
        if (constant == ARENA_INVALID_ID) { return constant }
        let block = body.ReadBlock(group.entry)
        if (block.lastExpr == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(block.lastExpr).kind) != ExprKind.EXIT) {
            return ARENA_INVALID_ID
        }
        var expr = block.firstExpr
        while (expr != ARENA_INVALID_ID) {
            if (expr != allocate && expr != store && expr != constant && expr != block.lastExpr &&
                ArenaExprKind(body.ReadExpr(expr).kind) != ExprKind.DEBUGEXPR) { return ARENA_INVALID_ID }
            expr = body.ReadLink(expr).next
        }
        if (body.ReadLink(allocate).parent != group.entry || body.ReadLink(store).parent != group.entry ||
            body.ReadLink(constant).parent != group.entry) { return ARENA_INVALID_ID }
        return constant
    }

    private func DropZeroArrayInit(body: ChirFuncArena, expr: ExprId): Bool {
        if (ArenaExprKind(body.ReadExpr(expr).kind) != ExprKind.RAW_ARRAY_INIT_BY_VALUE) { return false }
        let zero = OptDefinition(body, body.Operand(expr, 2), ExprKind.INTRINSIC)
        let result = body.ReadExpr(expr).result
        if (zero == ARENA_INVALID_ID || !OptIntrinsic(body, zero, IntrinsicKind.OBJECT_ZERO_VALUE) ||
            (result != ARENA_INVALID_ID && body.ReadValue(result).userLen != 0)) { return false }
        if (!IsFreshArrayInit(body, expr)) { return false }
        body.RemoveExpr(expr)
        let zeroResult = body.ReadExpr(zero).result
        if (body.ReadValue(zeroResult).userLen == 1) {
            let user = body.User(zeroResult, 0)
            if (ArenaExprKind(body.ReadExpr(user).kind) == ExprKind.DEBUGEXPR) { body.RemoveExpr(user) }
        }
        if (body.ReadValue(zeroResult).userLen == 0) { body.RemoveExpr(zero) }
        return true
    }

    private func IsFreshArrayInit(body: ChirBodyReader, initialization: ExprId): Bool {
        let array = body.Operand(initialization, 0)
        let alloc = OptDefinition(body, array, ExprKind.RAW_ARRAY_ALLOCATE)
        if (alloc == ARENA_INVALID_ID || body.ReadLink(alloc).parent != body.ReadLink(initialization).parent ||
            body.Operand(alloc, 0) != body.Operand(initialization, 1)) { return false }
        let element = UInt32(body.WordAt(body.Payload(alloc), 0))
        // BCHIR initializes raw-array elements to null.
        if (!ArenaOptKind(types, element, TypeKind.TYPE_REFTYPE)) { return false }
        // The same-block interval runs after every allocation. Any use in it
        // could observe, write, or expose the array before initialization.
        var expr = body.ReadLink(alloc).next
        while (expr != ARENA_INVALID_ID && expr != initialization) {
            if (body.OwnedGroups(expr).len != 0) { return false }
            for (i in 0..body.OperandCount(expr)) {
                if (body.Operand(expr, i) == array) { return false }
            }
            expr = body.ReadLink(expr).next
        }
        return expr == initialization
    }

    public func RunRedundantFutureOpt(): Int64 {
        var execute = ARENA_INVALID_ID
        for (id in 0..types.DefinitionCount()) {
            let def = types.ReadDefinition(id)
            if (!NamedDefinition(def, "std.core", "Future") ||
                ArenaOptAttr(def.attrBits, def.attrHigh, Attribute.GENERIC_INSTANTIATED)) { continue }
            for (i in 0..def.methods.len) {
                let candidate = types.DeclarationIdAt(def.methods, i)
                let fn = types.ReadFunction(candidate)
                if (fn.sourceName != ARENA_INVALID_ID && types.ReadString(fn.sourceName) == "executeClosure") {
                    execute = candidate
                    break
                }
            }
            if (execute != ARENA_INVALID_ID) { break }
        }
        if (execute == ARENA_INVALID_ID) { return 0 }
        let executeClosure = execute
        return RunLocal({ body =>
            var changed = 0i64
            for (expr in 0..body.ExprCount()) {
                if (!body.IsDeleted(expr) && RewriteFuture(body, expr, executeClosure)) { changed++ }
            }
            changed
        })
    }

    private func RewriteFuture(body: ChirFuncArena, expr: ExprId, execute: FuncId): Bool {
        let kind = ArenaExprKind(body.ReadExpr(expr).kind)
        if ((kind != ExprKind.SPAWN && kind != ExprKind.TRY_SPAWN) ||
            body.WordAt(body.Payload(expr), 0) != UInt64(ARENA_INVALID_ID)) { return false }
        let future = body.Operand(expr, 0)
        let ctor = body.ReadValue(future).defExpr
        if (ctor == ARENA_INVALID_ID || !OnlyUser(body, future, expr) || body.FirstSuccessor(ctor) != 3) { return false }
        let ctorKind = ArenaExprKind(body.ReadExpr(ctor).kind)
        if (ctorKind != ExprKind.APPLY && ctorKind != ExprKind.TRY_APPLY) { return false }
        let callee = body.Operand(ctor, 0)
        if (ArenaValueTag(callee) != ARENA_FUNCTION) { return false }
        let row = types.ReadFunction(body.ReadValue(callee).meta)
        if (row.owner == ARENA_INVALID_ID || !ArenaOptConstructorReturnsReceiver(row) ||
            !NamedDefinition(types.ReadDefinition(row.owner), "std.core", "Future")) { return false }
        let closure = body.Operand(ctor, 2)
        if (!ArenaOptKind(types, body.ReadValue(closure).typeId, TypeKind.TYPE_FUNC)) { return false }
        let allocated = body.Operand(ctor, 1)
        let allocate = body.ReadValue(allocated).defExpr
        if (allocate == ARENA_INVALID_ID || !OnlyUser(body, allocated, ctor)) { return false }
        let allocKind = ArenaExprKind(body.ReadExpr(allocate).kind)
        if (allocKind != ExprKind.ALLOCATE && allocKind != ExprKind.TRY_ALLOCATE) { return false }
        let allocatedType = UInt32(body.WordAt(body.Payload(allocate), 0))
        if (types.ReadType(allocatedType).defId != row.owner) { return false }
        body.ReplaceUses(future, closure)
        DeleteOrBypass(body, ctor)
        body.ReplaceUses(allocated, closure)
        DeleteOrBypass(body, allocate)
        let executeFn = types.ReadFunction(execute)
        body.SetExprPayload(expr, [UInt64(execute), UInt64(executeFn.name)])
        return true
    }

    private func OnlyUser(body: ChirBodyReader, value: ValId, expected: ExprId): Bool {
        var found = false
        for (i in 0..body.ReadValue(value).userLen) {
            let user = body.User(value, i)
            if (user == expected) { found = true }
            else if (ArenaExprKind(body.ReadExpr(user).kind) != ExprKind.DEBUGEXPR) { return false }
        }
        return found
    }

    private func DeleteOrBypass(body: ChirFuncArena, expr: ExprId): Unit {
        if (!body.IsTerminator(expr)) {
            body.RemoveExpr(expr)
            return
        }
        let block = body.ReadLink(expr).parent
        let loc = body.ReadExpr(expr).packedLoc
        let success = body.Operand(expr, body.FirstSuccessor(expr))
        body.RemoveExpr(expr)
        body.AppendExpr(block, ExprKind.GOTO, [success], loc: loc)
    }

    public func RunGetRefToArrayElem(): Int64 {
        RunLocal({ body =>
            var changed = 0i64
            let protectedValues = ArenaOptProtectedValues(body)
            for (expr in 0..body.ExprCount()) {
                if (!body.IsDeleted(expr) && OptIntrinsic(body, expr, IntrinsicKind.ARRAY_GET_UNCHECKED) &&
                    !protectedValues.contains(body.ReadExpr(expr).result) && RewriteArrayGet(body, expr)) { changed++ }
            }
            changed
        })
    }

    private func RewriteArrayGet(body: ChirFuncArena, expr: ExprId): Bool {
        let row = body.ReadExpr(expr)
        let result = row.result
        if (result == ARENA_INVALID_ID) { return false }
        let fields = ArrayList<ExprId>()
        for (i in 0..body.ReadValue(result).userLen) {
            let field = body.User(result, i)
            if (ArenaExprKind(body.ReadExpr(field).kind) != ExprKind.FIELD ||
                body.ReadExpr(field).result == ARENA_INVALID_ID) { return false }
            fields.add(field)
        }
        if (fields.isEmpty()) { return false }
        let refTy = ArenaOptRef(types, body.ReadValue(result).typeId)
        let ref = body.CreateValue(ARENA_LOCAL, refTy)
        let word = body.WordAt(body.Payload(expr), 0)
        let newExpr = body.InsertBefore(expr, ExprKind.INTRINSIC, ArenaOptOperands(body, expr), result: ref,
            payload: [word, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET_REF_UNCHECKED))], loc: row.packedLoc)
        CopyExprInfo(body, expr, newExpr)
        for (field in fields) {
            let oldResult = body.ReadExpr(field).result
            let fieldType = body.ReadValue(oldResult).typeId
            let fieldRef = body.CreateValue(ARENA_LOCAL, ArenaOptRef(types, fieldType))
            body.SetValueMetadata(fieldRef, body.ReadValue(fieldRef).typeId, 1u64 << AttributeIndex(Attribute.READONLY), 0)
            let location = body.ReadExpr(field).packedLoc
            let element = body.InsertBefore(expr, ExprKind.GET_ELEMENT_REF, [ref], result: fieldRef,
                payload: ArenaOptWords(body, field), loc: location)
            CopyExprInfo(body, field, element)
            let load = ArenaOptRewrite(body, field, ExprKind.LOAD, [fieldRef], [])
            body.MoveExpr(load, body.ReadLink(expr).parent, before: expr)
        }
        body.RemoveExpr(expr)
        return true
    }

    private func CopyExprInfo(body: ChirFuncArena, from: ExprId, to: ExprId): Unit {
        let (low, high) = body.ExprAttributes(from)
        let span = body.ExprAnnotations(from)
        ArenaOptCopyExprInfo(body, to, low, high,
            Array<ArenaAnnotationSlot>(Int64(span.len), { i => body.ReadAnnotation(span, UInt32(i)) }))
    }

    private func RunLocal(pass: (ChirFuncArena) -> Int64): Int64 {
        var changed = 0i64
        for (id in 0..types.FunctionCount()) {
            let body = pkg.GetBody(id) ?? continue
            if (body.RootGroup() == ARENA_INVALID_ID) { continue }
            body.Unfreeze()
            let count = pass(body)
            if (count != 0) { OptFinish(body) }
            changed += count
        }
        if (changed != 0) { pkg.RebuildGlobalUses() }
        return changed
    }

    public func RunUnitUnify(): Int64 {
        RunLocal({ body =>
            let root = body.ReadGroup(body.RootGroup())
            if (root.entry == ARENA_INVALID_ID) { return 0i64 }
            var unit = ARENA_INVALID_ID
            var changed = 0i64
            let protectedValues = ArenaOptProtectedValues(body)
            for (expr in 0..body.ExprCount()) {
                if (body.IsDeleted(expr) || body.IsTerminator(expr)) { continue }
                let row = body.ReadExpr(expr)
                let kind = ArenaExprKind(row.kind)
                // These producers carry runtime type information in Unit-typed values.
                if (kind == ExprKind.GET_RTTI || kind == ExprKind.GET_RTTI_STATIC) { continue }
                let result = row.result
                if (result == ARENA_INVALID_ID || protectedValues.contains(result) ||
                    body.ReadValue(result).userLen == 0 || kind == ExprKind.CONSTANT) { continue }
                let typeId = body.ReadValue(result).typeId
                if (!ArenaOptKind(types, typeId, TypeKind.TYPE_UNIT)) { continue }
                if (unit == ARENA_INVALID_ID) {
                    unit = body.CreateValue(ARENA_LOCAL, typeId)
                    let literal = ArenaOptLiteral(body, typeId, LiteralKind.UNIT)
                    let first = body.ReadBlock(root.entry).firstExpr
                    if (first == ARENA_INVALID_ID) {
                        body.AppendExpr(root.entry, ExprKind.CONSTANT, [literal], result: unit)
                    } else { body.InsertBefore(first, ExprKind.CONSTANT, [literal], result: unit) }
                }
                body.ReplaceUses(result, unit)
                changed++
            }
            changed
        })
    }

    public func RunUnit2Void(): Int64 {
        pkg.RebuildGlobalUses()
        var changed = 0i64
        for (id in 0..types.FunctionCount()) {
            var fn = types.ReadFunction(id)
            let ctor = fn.kind >= UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) &&
                fn.kind <= UInt8(FuncKindIndex(FuncKind.PRIMAL_STRUCT_CONSTRUCTOR)) &&
                !ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.STATIC) && !ArenaOptConstructorReturnsReceiver(fn)
            if ((!ctor && fn.kind != UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) &&
                fn.kind != UInt8(FuncKindIndex(FuncKind.FINALIZER))) || fn.signature == ARENA_INVALID_ID) { continue }
            let sig = types.ReadType(fn.signature)
            if (sig.argLen == 0 ||
                !ArenaOptKind(types, types.TypeArgument(fn.signature, sig.argLen - 1), TypeKind.TYPE_UNIT)) { continue }
            let uses = pkg.funcUses.get(id) ?? ArrayList<(FuncId, ExprId)>()
            if (!OnlyDirectCalls(id, uses)) { continue }
            let voidTy = OptType(types, TypeKind.TYPE_VOID)
            let oldSignature = fn.signature
            let args = Array<ChirTypeId>(Int64(sig.argLen), { i =>
                if (UInt32(i) + 1 == sig.argLen) { voidTy } else { types.TypeArgument(oldSignature, UInt32(i)) }
            })
            fn.signature = types.InternType(sig, args)
            types.SetFunction(id, fn)
            if (let Some(body) <- pkg.GetBody(id)) {
                body.Unfreeze()
                RemoveUnitReturn(body)
                OptFinish(body)
            }
            for ((owner, expr) in uses) {
                let body = pkg.GetBody(owner).getOrThrow()
                body.Unfreeze()
                let value = body.Operand(expr, 0)
                body.UpdateValueType(value, fn.signature)
                let result = body.ReadExpr(expr).result
                if (result != ARENA_INVALID_ID) {
                    let old = body.ReadValue(result).typeId
                    if (body.ReadValue(result).userLen != 0) {
                        let unit = body.InsertBefore(expr, ExprKind.CONSTANT,
                            [ArenaOptLiteral(body, old, LiteralKind.UNIT)], result: body.CreateValue(ARENA_LOCAL, old))
                        body.ReplaceUses(result, body.ReadExpr(unit).result)
                    }
                    body.UpdateValueType(result, voidTy)
                }
                OptFinish(body)
            }
            changed++
        }
        if (changed != 0) { pkg.RebuildGlobalUses() }
        return changed
    }

    private func OnlyDirectCalls(id: FuncId, uses: ArrayList<(FuncId, ExprId)>): Bool {
        let seen = HashSet<UInt64>()
        for ((owner, expr) in uses) {
            let body = pkg.GetBody(owner).getOrThrow()
            let kind = ArenaExprKind(body.ReadExpr(expr).kind)
            if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { return false }
            let target = body.Operand(expr, 0)
            if (ArenaValueTag(target) != ARENA_FUNCTION || body.ReadValue(target).meta != id ||
                !seen.add((UInt64(owner) << 32) | UInt64(expr))) { return false }
        }
        return true
    }

    private func RemoveUnitReturn(body: ChirFuncArena): Unit {
        if (body.RootGroup() == ARENA_INVALID_ID) { return }
        let root = body.ReadGroup(body.RootGroup())
        for (i in 0..root.blockLen) {
            let block = body.ReadBlock(body.IdAt(ArenaSpan(start: root.blockStart, len: root.blockLen), i))
            let exit = block.lastExpr
            if (exit != ARENA_INVALID_ID && ArenaExprKind(body.ReadExpr(exit).kind) == ExprKind.EXIT &&
                body.FirstSuccessor(exit) != 0) {
                ArenaOptRewrite(body, exit, ExprKind.EXIT, [], [])
            }
        }
        let ret = root.returnValue
        body.SetGroupParameters(body.RootGroup(), ArenaOptParameters(body, root))
        if (ret == ARENA_INVALID_ID || OptDefinition(body, ret, ExprKind.ALLOCATE) == ARENA_INVALID_ID) { return }
        let allocation = body.ReadValue(ret).defExpr
        let users = Array<ExprId>(Int64(body.ReadValue(ret).userLen), { i => body.User(ret, UInt32(i)) })
        for (store in users) {
            let row = body.ReadExpr(store)
            if (ArenaExprKind(row.kind) != ExprKind.STORE || body.Operand(store, 1) != ret ||
                body.Operand(store, 0) == ret ||
                (row.result != ARENA_INVALID_ID && body.ReadValue(row.result).userLen != 0)) { return }
        }
        for (store in users) { body.RemoveExpr(store) }
        body.RemoveExpr(allocation)
    }

    public func RunBoxOpt(): Int64 {
        RunLocal({ body =>
            var changed = 0i64
            let protectedValues = ArenaOptProtectedValues(body)
            for (expr in 0..body.ExprCount()) {
                if (body.IsDeleted(expr) || ArenaExprKind(body.ReadExpr(expr).kind) != ExprKind.UNBOX_TO_VALUE) {
                    continue
                }
                let result = body.ReadExpr(expr).result
                let value = body.Operand(expr, 0)
                let box = OptDefinition(body, value, ExprKind.BOX)
                if (result == ARENA_INVALID_ID || protectedValues.contains(result) || box == ARENA_INVALID_ID) {
                    continue
                }
                let input = body.Operand(box, 0)
                let inputType = body.ReadValue(input).typeId
                if (inputType != body.ReadValue(result).typeId || body.ReadValue(value).userLen != 1 ||
                    protectedValues.contains(value) || ArenaOptKind(types, inputType, TypeKind.TYPE_REFTYPE)) {
                    continue
                }
                body.ReplaceUses(result, input)
                body.RemoveExpr(expr)
                body.RemoveExpr(box)
                changed++
            }
            changed
        })
    }

    public func RunRedundantReturnRemoval(): Int64 {
        RunLocal({ body =>
            var changed = 0i64
            for (expr in 0..body.ExprCount()) {
                if (body.IsDeleted(expr) || ArenaExprKind(body.ReadExpr(expr).kind) != ExprKind.GOTO) { continue }
                let block = body.ReadBlock(body.ReadLink(expr).parent)
                let dest = body.ReadBlock(body.ReadValue(body.Operand(expr, 0)).meta)
                if (dest.exprCount != 1 || dest.flags != 0 || dest.loc != 0 ||
                    ArenaExprKind(body.ReadExpr(dest.lastExpr).kind) != ExprKind.EXIT ||
                    body.FirstSuccessor(dest.lastExpr) != 0 || block.flags != 0) { continue }
                ArenaOptRewrite(body, expr, ExprKind.EXIT, [], [])
                changed++
            }
            changed
        })
    }

    public func RunMergeBlocks(): Int64 {
        RunLocal({ body =>
            var count = 0i64
            var again = true
            while (again) {
                again = false
                for (id in 0..body.BlockCount()) {
                    let block = body.ReadBlock(id)
                    let jump = block.lastExpr
                    if (jump == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(jump).kind) != ExprKind.GOTO) { continue }
                    let to = body.ReadValue(body.Operand(jump, 0)).meta
                    let next = body.ReadBlock(to)
                    let (low, high) = body.ValueAttributes(next.value)
                    if (to == id || next.predLen != 1 || next.flags != 0 || next.loc != 0 || low != 0 || high != 0 ||
                        to == body.ReadGroup(block.group).entry || body.ReadValue(next.value).userLen != 1) { continue }
                    body.RemoveExpr(jump)
                    var expr = next.firstExpr
                    while (expr != ARENA_INVALID_ID) {
                        let following = body.ReadLink(expr).next
                        body.MoveExpr(expr, id)
                        expr = following
                    }
                    body.RemoveBlock(to)
                    count++
                    again = true
                }
            }
            count
        })
    }

    public func RunRemoveUnreachableBlocks(pointerBits!: UInt64 = UInt64(sizeOf<IntNative>() * 8)): Int64 {
        RunLocal({ body =>
            var changed = 0i64
            for (expr in 0..body.ExprCount()) {
                if (body.IsDeleted(expr)) { continue }
                let target = ConstantSuccessor(body, expr, pointerBits)
                if (target == ARENA_INVALID_ID) { continue }
                ArenaOptRewrite(body, expr, ExprKind.GOTO, [target], [])
                changed++
            }
            changed + ArenaDeadRegion(body).Sweep()
        })
    }

    private func ConstantSuccessor(body: ChirBodyReader, expr: ExprId, pointerBits: UInt64): ValId {
        let kind = ArenaExprKind(body.ReadExpr(expr).kind)
        if (kind != ExprKind.BRANCH && kind != ExprKind.MULTIBRANCH) { return ARENA_INVALID_ID }
        var condition = body.Operand(expr, 0)
        let selectorKind = ArenaWireTypeKind(types.ReadType(body.ReadValue(condition).typeId).kind)
        if (kind == ExprKind.MULTIBRANCH) {
            let cast = OptDefinition(body, condition, ExprKind.CLASS_STATIC_CAST)
            if (cast != ARENA_INVALID_ID) {
                let source = body.Operand(cast, 0)
                if (types.ReadType(body.ReadValue(source).typeId).kind == UInt8(TypeKindIndex(selectorKind))) {
                    condition = source
                }
            }
        }
        if (ArenaValueTag(condition) != ARENA_LITERAL) {
            let def = OptDefinition(body, condition, ExprKind.CONSTANT)
            if (def == ARENA_INVALID_ID) { return def }
            condition = body.Operand(def, 0)
        }
        let literal = types.ReadConstant(body.ReadValue(condition).meta)
        let data = body.FirstSuccessor(expr)
        if (kind == ExprKind.BRANCH) {
            if (literal.kind != UInt8(LiteralKindIndex(LiteralKind.BOOL))) { return ARENA_INVALID_ID }
            return body.Operand(expr, if (literal.bits != 0) { data } else { data + 1 })
        }
        if (literal.kind != UInt8(LiteralKindIndex(LiteralKind.BOOL)) &&
            literal.kind != UInt8(LiteralKindIndex(LiteralKind.INT)) &&
            literal.kind != UInt8(LiteralKindIndex(LiteralKind.RUNE))) { return ARENA_INVALID_ID }
        let words = body.Payload(expr)
        // Switch equality uses the same unsigned bit patterns for signed and unsigned selectors.
        let caseKind = match (selectorKind) {
            case TypeKind.TYPE_INT_NATIVE | TypeKind.TYPE_UINT_NATIVE =>
                if (pointerBits == 32) { TypeKind.TYPE_UINT32 } else { TypeKind.TYPE_UINT64 }
            case _ => selectorKind
        }
        let selector = BCHIRSwitchCaseValue(literal.bits, caseKind)
        var matched = ARENA_INVALID_ID
        for (i in 1..words.len) {
            if (BCHIRSwitchCaseValue(body.WordAt(words, i), caseKind) == selector) {
                let target = body.Operand(expr, data + i)
                if (matched != ARENA_INVALID_ID && matched != target) { return ARENA_INVALID_ID }
                matched = target
            }
        }
        return if (matched == ARENA_INVALID_ID) { body.Operand(expr, data) } else { matched }
    }

    public func RunDeadCodeElimination(): Int64 {
        RunLocal({ body =>
            let protectedValues = ArenaOptProtectedValues(body)
            let pending = ArrayList<ExprId>()
            for (i in 0..body.ExprCount()) { pending.add(body.ExprCount() - 1 - i) }
            var changed = 0i64
            var i = 0i64
            while (i < pending.size) {
                let expr = pending[i]
                i++
                if (!IsDead(body, expr, protectedValues)) { continue }
                let operands = ArenaOptOperands(body, expr)
                if (body.OwnedGroups(expr).len != 0) {
                    let removed = ArenaDeadRegion(body).Sweep(excluded: expr, preserveUnreachable: true)
                    if (removed == 0) { continue }
                    changed += removed
                } else {
                    body.RemoveExpr(expr)
                    changed++
                }
                for (value in operands) {
                    let def = body.ReadValue(value).defExpr
                    if (def != ARENA_INVALID_ID) { pending.add(def) }
                }
            }
            changed
        })
    }

    private func IsDead(body: ChirBodyReader, expr: ExprId, protectedValues: HashSet<ValId>): Bool {
        if (body.IsDeleted(expr) || body.IsTerminator(expr)) { return false }
        let row = body.ReadExpr(expr)
        if (row.result != ARENA_INVALID_ID && (body.ReadValue(row.result).userLen != 0 ||
            protectedValues.contains(row.result))) { return false }
        let kind = ArenaExprKind(row.kind)
        match (kind) {
            case ExprKind.DIV | ExprKind.MOD | ExprKind.LSHIFT | ExprKind.RSHIFT => false
            case ExprKind.NEG | ExprKind.ADD | ExprKind.SUB | ExprKind.MUL | ExprKind.EXP =>
                body.WordAt(body.Payload(expr), 0) != 3u64
            case ExprKind.NOT | ExprKind.BITNOT | ExprKind.BITAND | ExprKind.BITOR | ExprKind.BITXOR |
                ExprKind.LT | ExprKind.GT | ExprKind.LE | ExprKind.GE | ExprKind.EQUAL | ExprKind.NOTEQUAL |
                ExprKind.AND | ExprKind.OR | ExprKind.LOAD | ExprKind.GET_ELEMENT_REF | ExprKind.LAMBDA |
                ExprKind.CONSTANT | ExprKind.TUPLE | ExprKind.FIELD | ExprKind.VARRAY |
                ExprKind.CLASS_STATIC_CAST => true
            case _ => false
        }
    }

    // Package-owned private functions can be peeled using the arena's use
    // index. Declaration-only rows stay addressable by the wire catalog.
    public func RunUselessFuncElimination(): Int64 {
        let roots = FunctionRoots()
        var changed = 0i64
        var again = true
        while (again) {
            again = false
            pkg.RebuildGlobalUses()
            for (id in 0..types.FunctionCount()) {
                if (!pkg.HasBody(id) || roots.contains(id) || pkg.funcUses.contains(id)) { continue }
                var fn = types.ReadFunction(id)
                if (fn.linkage != UInt8(CHIRFB_LINKAGE_INTERNAL) ||
                    !ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.PRIVATE) ||
                    ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.IMPORTED) ||
                    ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.VIRTUAL) ||
                    ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.FINAL) ||
                    fn.kind == UInt8(FuncKindIndex(FuncKind.ANNOFACTORY_FUNC)) ||
                    fn.kind == UInt8(FuncKindIndex(FuncKind.FINALIZER)) ||
                    fn.kind == UInt8(FuncKindIndex(FuncKind.MAIN_ENTRY))) { continue }
                ArenaOptClearWirePredecessors(pkg, pkg.GetBody(id).getOrThrow())
                pkg.DetachBody(id)
                fn.defined = false
                types.SetFunction(id, fn)
                changed++
                again = true
            }
        }
        return changed
    }

    private func FunctionRoots(): HashSet<FuncId> {
        let roots = HashSet<FuncId>([pkg.initFunc, pkg.literalInit])
        for (id in pkg.initFuncsForConstVar) { roots.add(id) }
        for (id in pkg.srcCodeImportedFuncs) { roots.add(id) }
        for (id in 0..types.GlobalCount()) {
            let row = types.ReadGlobal(id)
            if (row.initializerKind == 2) { roots.add(row.initializer) }
        }
        for (id in 0..types.FunctionCount()) {
            let row = types.ReadFunction(id)
            roots.add(row.genericDecl)
            if (let Some(extra) <- pkg.wireMetadata.funcs.get(id)) {
                roots.add(extra.hostFunc)
                for (i in 0..extra.annotations.len) {
                    let annotation = pkg.wireMetadata.annotations[extra.annotations.start + i]
                    if (annotation.present && annotation.kind == CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD) {
                        roots.add(UInt32(annotation.bits))
                    }
                }
            }
            for (i in 0..row.defaultHelpers.len) { roots.add(types.DeclarationIdAt(row.defaultHelpers, i)) }
            if (let Some(body) <- pkg.GetBody(id)) {
                for (i in 0..body.ValueCount()) {
                    let value = body.ValueIdAt(i)
                    if (ArenaValueTag(value) == ARENA_PARAMETER) { roots.add(body.ParameterDefault(value)) }
                }
            }
        }
        for (id in 0..types.DefinitionCount()) {
            let def = types.ReadDefinition(id)
            roots.add(def.initializer)
            for (i in 0..def.methods.len) { roots.add(types.DeclarationIdAt(def.methods, i)) }
            for (i in 0..def.members.len) {
                roots.add(types.ReadMember(types.DeclarationIdAt(def.members, i)).initializer)
            }
            for (i in 0..def.vtables.len) {
                let table = types.ReadVTable(types.DeclarationIdAt(def.vtables, i))
                for (j in 0..table.methods.len) {
                    roots.add(types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, j)).implementation)
                }
            }
        }
        return roots
    }
}

private func ArenaOptProtectedValues(body: ChirBodyReader): HashSet<ValId> {
    let values = HashSet<ValId>()
    for (id in 0..body.GroupCount()) { values.add(body.ReadGroup(id).returnValue) }
    for (i in 0..body.ValueCount()) {
        let value = body.ValueIdAt(i)
        if (ArenaValueTag(value) == ARENA_PARAMETER) { values.add(body.ParameterDefaultValue(value)) }
    }
    for (id in 0..body.ExprCount()) {
        if (body.IsDeleted(id) || ArenaExprKind(body.ReadExpr(id).kind) != ExprKind.LAMBDA) { continue }
        let payload = body.Payload(id)
        let declaration = UInt32(body.WordAt(payload, 6))
        if (declaration != ARENA_INVALID_ID) { values.add(body.ReadExpr(declaration).result) }
    }
    return values
}

private class ArenaDeadRegion {
    private let body: ChirFuncArena
    private let groups: Array<Bool>
    private let blocks: Array<Bool>
    private let exprs: Array<Bool>
    private let work = ArrayList<BlockId>()

    init(body: ChirFuncArena) {
        this.body = body
        groups = Array<Bool>(Int64(body.GroupCount()), repeat: false)
        blocks = Array<Bool>(Int64(body.BlockCount()), repeat: false)
        exprs = Array<Bool>(Int64(body.ExprCount()), repeat: false)
    }

    func Sweep(excluded!: ExprId = ARENA_INVALID_ID, preserveUnreachable!: Bool = false): Int64 {
        MarkGroup(body.RootGroup(), preserveUnreachable)
        var next = 0i64
        while (next < work.size) {
            let block = work[next]
            next++
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                if (expr != excluded) {
                    exprs[Int64(expr)] = true
                    let children = body.OwnedGroups(expr)
                    for (i in 0..children.len) { MarkGroup(body.IdAt(children, i), preserveUnreachable) }
                    for (i in body.FirstSuccessor(expr)..body.OperandCount(expr)) {
                        MarkBlock(body.ReadValue(body.Operand(expr, i)).meta)
                    }
                }
                expr = body.ReadLink(expr).next
            }
        }
        if (!CanErase()) { return 0 }
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            if (ArenaValueTag(value) == ARENA_PARAMETER && !LiveDefinition(body.ParameterDefaultValue(value))) {
                body.SetParameterDefaultValue(value, ARENA_INVALID_ID)
            }
        }
        // Drop dead data references first. Then results and CFG edges can be
        // removed in any order, including cyclic definitions in dead blocks.
        for (id in 0..body.ExprCount()) {
            if (body.IsDeleted(id) || exprs[Int64(id)]) { continue }
            let value = body.ReadExpr(id).result
            if (value != ARENA_INVALID_ID && body.ReadValue(value).userLen != 0) {
                body.ReplaceUses(value, body.CreateValue(ARENA_LOCAL, body.ReadValue(value).typeId))
            }
        }
        var removed = 0i64
        for (id in 0..body.ExprCount()) {
            if (body.IsDeleted(id) || exprs[Int64(id)]) { continue }
            if (body.OwnedGroups(id).len != 0) { body.DetachOwnedGroups(id) }
            body.RemoveExpr(id)
            removed++
        }
        for (id in 0..body.BlockCount()) {
            if (!blocks[Int64(id)] && body.ReadBlock(id).group != ARENA_INVALID_ID) {
                body.RemoveBlock(id)
                removed++
            }
        }
        for (id in 0..body.GroupCount()) {
            if (!groups[Int64(id)] && (body.ReadGroup(id).flags & ARENA_GROUP_FLAG_DELETED) == 0) {
                body.RemoveGroup(id)
            }
        }
        return removed
    }

    private func MarkGroup(id: GroupId, all: Bool): Unit {
        groups[Int64(id)] = true
        let group = body.ReadGroup(id)
        if (all) {
            let span = ArenaSpan(start: group.blockStart, len: group.blockLen)
            for (i in 0..span.len) { MarkBlock(body.IdAt(span, i)) }
        } else if (group.entry != ARENA_INVALID_ID) { MarkBlock(group.entry) }
    }

    private func MarkBlock(id: BlockId): Unit {
        if (!blocks[Int64(id)]) {
            blocks[Int64(id)] = true
            work.add(id)
        }
    }

    private func LiveDefinition(value: ValId): Bool {
        if (value == ARENA_INVALID_ID) { return true }
        let def = body.ReadValue(value).defExpr
        return def == ARENA_INVALID_ID || exprs[Int64(def)]
    }

    private func CanErase(): Bool {
        for (id in 0..body.GroupCount()) {
            if (!groups[Int64(id)]) { continue }
            let row = body.ReadGroup(id)
            if (!LiveDefinition(row.returnValue)) { return false }
            for (param in ArenaOptParameters(body, row)) {
                if (!LiveDefinition(body.ParameterDefaultValue(param))) { return false }
            }
        }
        for (id in 0..body.ExprCount()) {
            if (!exprs[Int64(id)]) { continue }
            if (ArenaExprKind(body.ReadExpr(id).kind) == ExprKind.LAMBDA) {
                let declaration = UInt32(body.WordAt(body.Payload(id), 6))
                if (declaration != ARENA_INVALID_ID && !exprs[Int64(declaration)]) { return false }
            }
            for (i in 0..body.FirstSuccessor(id)) {
                let value = body.Operand(id, i)
                if (!LiveDefinition(value)) { return false }
                if (ArenaValueTag(value) == ARENA_GROUP && !groups[Int64(body.ReadValue(value).meta)]) { return false }
            }
        }
        return true
    }
}
