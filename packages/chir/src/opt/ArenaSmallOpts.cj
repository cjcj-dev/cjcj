package cjcj::chir.opt

import cjcj::chir.*
import cjcj::chir.bchir.BCHIRSwitchCaseValue
import cjcj::option.GlobalOptions
import cjcj::utils.{OverflowStrategy, REFLECT_PACKAGE_NAME}
import std.collection.*

private func OptDefinition(body: ChirBodyReader, value: ValId, kind: ExprKind): ExprId {
    if (ArenaValueTag(value) != ARENA_LOCAL) { return ARENA_INVALID_ID }
    let def = body.ReadValue(value).defExpr
    if (def != ARENA_INVALID_ID && ArenaExprKind(body.ReadExpr(def).kind) == kind) { def } else { ARENA_INVALID_ID }
}

func ArenaSmallOptType(types: ChirTypeArena, kind: TypeKind): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(kind))
    return types.InternType(row, [])
}

private func OptIntrinsic(body: ChirBodyReader, expr: ExprId, kind: IntrinsicKind): Bool {
    ArenaExprKind(body.ReadExpr(expr).kind) == ExprKind.INTRINSIC &&
        body.WordAt(body.Payload(expr), 1) == UInt64(ArenaIntrinsicOrdinal(kind))
}

public class ArenaSmallOpts {
    private let jobs: Int64
    private let pkg: ChirArenaPackage
    private let types: ChirTypeArena
    private let effects = ArenaOptEffectMap()

    public init(pkg: ChirArenaPackage, jobs!: Int64 = 1) {
        ArenaRequire(jobs > 0, "expected positive arena worker count")
        this.jobs = jobs
        this.pkg = pkg
        types = pkg.typeArena
    }

    public func GetEffectMap(): ArenaOptEffectMap { effects }

    public func RunArrayListOpt(): Int64 {
        let candidates = Array<Bool>(Int64(types.FunctionCount()), repeat: false)
        types.WithReadOnlyTypes({ =>
            ArenaForEachFunction(pkg, jobs, { id, body =>
                if (body.RootGroup() == ARENA_INVALID_ID) { return }
                let fn = types.ReadFunction(id)
                candidates[Int64(id)] = ArenaOptFunctionNamed(types, fn, "std.collection", "ArrayList", "[]") ||
                    ArenaOptFunctionNamed(types, fn, "std.collection", "ArrayList", "==") ||
                    ArenaOptFunctionNamed(types, fn, "std.collection", "ArrayListIterator", "next")
            })
        })
        if (!candidates.any({ selected => selected })) { return 0 }
        let inliner = ArenaFunctionInline(pkg, jobs: jobs)
        let localEffects = Array<Option<ArenaOptEffectMap>>(candidates.size, repeat: None)
        let changed = RunLocal({ body =>
            let id = Int64(body.FunctionId())
            let local = ArenaOptEffectMap()
            localEffects[id] = Some(local)
            var changes = 0i64
            for (expr in 0..body.ExprCount()) {
                if (body.IsDeleted(expr) || ArenaKind(body, expr) != ExprKind.APPLY) { continue }
                let callee = body.Operand(expr, 0)
                if (ArenaValueTag(callee) != ARENA_FUNCTION) { continue }
                let row = types.ReadFunction(body.ReadValue(callee).meta)
                if ((ArenaOptFunctionNamed(types, row, "std.core", "Array", "getUnchecked") ||
                    ArenaOptFunctionNamed(types, row, "std.core", "Array", "setUnchecked")) &&
                    inliner.TryInline(body, expr, force: true, localEffects: Some(local))) { changes++ }
            }
            changes + RewriteArrayListStart(body)
        }, readOnlyTypes: false, selected: { id => candidates[Int64(id)] })
        for (effect in localEffects) {
            if (let Some(local) <- effect) { effects.Merge(local) }
        }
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
        let unit = ArenaSmallOptType(types, TypeKind.TYPE_UNIT)
        RunLocal({ body => ArrayLambdaOpt(body, unit) })
    }

    private func ArrayLambdaOpt(body: ChirFuncArena, unit: ChirTypeId): Int64 {
        var changed = 0i64
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr)) { continue }
            if (RewriteConstantArrayLambda(body, expr, unit) || DropZeroArrayInit(body, expr)) { changed++ }
        }
        return changed
    }

    internal static func RewriteConstantArrayLambda(body: ChirFuncArena, expr: ExprId, unit: ChirTypeId,
        freshIntegerOnly!: Bool = false): Bool {
        let types = body.Types()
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
        let constant = ConstantArrayLambda(body, lambda)
        if (constant == ARENA_INVALID_ID) { return false }
        if (row.result != ARENA_INVALID_ID && body.ReadValue(raw).typeId != body.ReadValue(row.result).typeId) {
            return false
        }
        let literal = body.Operand(constant, 0)
        let valueType = body.ReadValue(body.ReadExpr(constant).result).typeId
        let length = body.Operand(def, 0)
        if (freshIntegerOnly && (ArenaValueTag(literal) != ARENA_LITERAL ||
            types.ReadConstant(body.ReadValue(literal).meta).kind !=
            UInt8(LiteralKindIndex(LiteralKind.INT)) || !FreshArrayFill(body, expr, raw, length, lambda))) { return false }
        body.Unfreeze()
        let value = body.CreateValue(ARENA_LOCAL, valueType)
        body.InsertBefore(expr, ExprKind.CONSTANT, [literal], result: value,
            loc: body.ReadExpr(constant).packedLoc)
        let initialization = body.InsertBefore(expr, ExprKind.RAW_ARRAY_INIT_BY_VALUE, [raw, length, value],
            result: body.CreateValue(ARENA_LOCAL, unit), loc: row.packedLoc)
        CopyExprInfo(body, expr, initialization)
        if (row.result != ARENA_INVALID_ID) {
            body.ReplaceUses(row.result, raw)
            ArenaOptRetargetReturnSlots(body, row.result, raw)
        }
        body.RemoveExpr(expr)
        return true
    }

    private static func ConstantArrayLambda(body: ChirBodyReader, lambda: ExprId): ExprId {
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
        if (!ArenaIsFreshArrayFill(body, expr, body.Operand(expr, 0), body.Operand(expr, 1))) { return false }
        body.RemoveExpr(expr)
        let zeroResult = body.ReadExpr(zero).result
        if (body.ReadValue(zeroResult).userLen == 1) {
            let user = body.User(zeroResult, 0)
            if (ArenaExprKind(body.ReadExpr(user).kind) == ExprKind.DEBUGEXPR) { body.RemoveExpr(user) }
        }
        if (body.ReadValue(zeroResult).userLen == 0) { body.RemoveExpr(zero) }
        return true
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
        if (row.owner == ARENA_INVALID_ID || !ArenaOptConstructorReturnsReceiver(types, row) ||
            !NamedDefinition(types.ReadDefinition(row.owner), "std.core", "Future")) { return false }
        let closure = body.Operand(ctor, 2)
        if (!ArenaOptKind(types, body.ReadValue(closure).typeId, TypeKind.TYPE_FUNC)) { return false }
        let allocated = body.Operand(ctor, 1)
        let allocate = body.ReadValue(allocated).defExpr
        if (allocate == ARENA_INVALID_ID || !OnlyUser(body, allocated, ctor)) { return false }
        let allocKind = ArenaExprKind(body.ReadExpr(allocate).kind)
        if (allocKind != ExprKind.ALLOCATE && allocKind != ExprKind.TRY_ALLOCATE) { return false }
        let allocatedType = ArenaPayloadType(body, allocate)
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
        let refs = HashMap<ChirTypeId, ChirTypeId>()
        return RunPlannedLocal({ body =>
            let candidates = ArrayList<ExprId>()
            let protectedValues = ArenaOptProtectedValues(body)
            for (expr in 0..body.ExprCount()) {
                if (body.IsDeleted(expr) || !OptIntrinsic(body, expr, IntrinsicKind.ARRAY_GET_UNCHECKED)) { continue }
                let result = body.ReadExpr(expr).result
                if (result == ARENA_INVALID_ID || protectedValues.contains(result)) { continue }
                let count = body.ReadValue(result).userLen
                var i = 0u32
                while (i < count) {
                    let field = body.ReadExpr(body.User(result, i))
                    if (ArenaExprKind(field.kind) != ExprKind.FIELD || field.result == ARENA_INVALID_ID) { break }
                    i++
                }
                if (count != 0 && i == count) { candidates.add(expr) }
            }
            candidates.toArray()
        }, { body, candidates =>
            for (expr in candidates) {
                let result = body.ReadExpr(expr).result
                PrepareRef(refs, body.ReadValue(result).typeId)
                for (i in 0..body.ReadValue(result).userLen) {
                    PrepareRef(refs, body.ReadValue(body.ReadExpr(body.User(result, i)).result).typeId)
                }
            }
        }, { body, candidates =>
            for (expr in candidates) { RewriteArrayGet(body, expr, refs) }
            candidates.size
        })
    }

    private func PrepareRef(refs: HashMap<ChirTypeId, ChirTypeId>, base: ChirTypeId): Unit {
        if (!refs.contains(base)) { refs[base] = ArenaOptRef(types, base) }
    }

    private func RewriteArrayGet(body: ChirFuncArena, expr: ExprId, refs: HashMap<ChirTypeId, ChirTypeId>): Unit {
        let row = body.ReadExpr(expr)
        let result = row.result
        let fields = Array<ExprId>(Int64(body.ReadValue(result).userLen), { i => body.User(result, UInt32(i)) })
        let refTy = refs[body.ReadValue(result).typeId]
        let ref = body.CreateValue(ARENA_LOCAL, refTy)
        let word = body.WordAt(body.Payload(expr), 0)
        let newExpr = body.InsertBefore(expr, ExprKind.INTRINSIC, ArenaOptOperands(body, expr), result: ref,
            payload: [word, UInt64(ArenaIntrinsicOrdinal(IntrinsicKind.ARRAY_GET_REF_UNCHECKED))], loc: row.packedLoc)
        CopyExprInfo(body, expr, newExpr)
        for (field in fields) {
            let oldResult = body.ReadExpr(field).result
            let fieldType = body.ReadValue(oldResult).typeId
            let fieldRef = body.CreateValue(ARENA_LOCAL, refs[fieldType])
            body.SetValueMetadata(fieldRef, body.ReadValue(fieldRef).typeId, 1u64 << AttributeIndex(Attribute.READONLY), 0)
            let location = body.ReadExpr(field).packedLoc
            let element = body.InsertBefore(expr, ExprKind.GET_ELEMENT_REF, [ref], result: fieldRef,
                payload: ArenaOptWords(body, field), loc: location)
            CopyExprInfo(body, field, element)
            let load = ArenaOptRewrite(body, field, ExprKind.LOAD, [fieldRef], [])
            body.MoveExpr(load, body.ReadLink(expr).parent, before: expr)
        }
        body.RemoveExpr(expr)
    }

    private static func CopyExprInfo(body: ChirFuncArena, from: ExprId, to: ExprId): Unit {
        let (low, high) = body.ExprAttributes(from)
        let span = body.ExprAnnotations(from)
        ArenaOptCopyExprInfo(body, to, low, high,
            Array<ArenaAnnotationSlot>(Int64(span.len), { i => body.ReadAnnotation(span, UInt32(i)) }))
    }

    // Discover candidates per body, then reserve shared IDs in function order.
    // The editing phase can subsequently use the read-only type arena.
    private func RunPlannedLocal(collect: (ChirFuncArena) -> Array<UInt32>,
        prepare: (ChirFuncArena, Array<UInt32>) -> Unit, edit: (ChirFuncArena, Array<UInt32>) -> Int64): Int64 {
        if (jobs == 1) {
            return RunLocal({ body =>
                let plan = collect(body)
                if (plan.isEmpty()) { return 0i64 }
                prepare(body, plan)
                edit(body, plan)
            }, readOnlyTypes: false)
        }
        let plans = Array<Array<UInt32>>(Int64(types.FunctionCount()), repeat: [])
        types.WithReadOnlyTypes({ =>
            ArenaForEachFunction(pkg, jobs, { id, body =>
                if (body.RootGroup() != ARENA_INVALID_ID) { plans[Int64(id)] = collect(body) }
            })
        })
        for ((i, plan) in plans.enumerate() where !plan.isEmpty()) {
            prepare(pkg.GetBody(UInt32(i)).getOrThrow(), plan)
        }
        return RunLocal({ body => edit(body, plans[Int64(body.FunctionId())]) })
    }

    private func RunLocal(pass: (ChirFuncArena) -> Int64, readOnlyTypes!: Bool = true,
        selected!: (FuncId) -> Bool = { _ => true }, completeBatch!: Bool = false): Int64 {
        let changes = Array<Int64>(Int64(types.FunctionCount()), repeat: 0)
        let failures = Array<Option<Exception>>(if (completeBatch) { changes.size } else { 0 }, repeat: None)
        let visit = { id: FuncId, body: ChirFuncArena =>
            if (!selected(id) || body.RootGroup() == ARENA_INVALID_ID) { return }
            try {
                body.Unfreeze()
                // A failed edit may already have invalidated saved predecessor order.
                changes[Int64(id)] = -1
                changes[Int64(id)] = pass(body)
                if (changes[Int64(id)] != 0) {
                    body.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
                    body.Unfreeze()
                }
            } catch (e: Exception) {
                if (!completeBatch) { throw e }
                failures[Int64(id)] = Some(e)
            }
        }
        try {
            if (readOnlyTypes) {
                types.WithReadOnlyTypes({ => ArenaForEachFunction(pkg, jobs, visit) })
            } else { ArenaForEachFunction(pkg, jobs, visit) }
        } catch (e: Exception) {
            pkg.MarkGlobalUsesDirty()
            throw e
        } finally {
            // The wire permutation map is shared by all workers.
            for ((i, count) in changes.enumerate() where count != 0) {
                ArenaOptClearWirePredecessors(pkg, pkg.GetBody(UInt32(i)).getOrThrow())
            }
        }
        var changed = 0i64
        for (count in changes) { changed += count }
        if (changed != 0) { pkg.MarkGlobalUsesDirty() }
        for (failure in failures) {
            if (let Some(e) <- failure) {
                pkg.MarkGlobalUsesDirty()
                throw e
            }
        }
        return changed
    }

    public func RunUnitUnify(): Int64 {
        let literals = HashMap<ChirTypeId, ConstId>()
        return RunPlannedLocal({ body =>
            let candidates = ArrayList<ValId>()
            if (body.ReadGroup(body.RootGroup()).entry == ARENA_INVALID_ID) { return candidates.toArray() }
            let protectedValues = ArenaOptProtectedValues(body)
            for (expr in 0..body.ExprCount()) {
                if (body.IsDeleted(expr) || body.IsTerminator(expr)) { continue }
                let row = body.ReadExpr(expr)
                let kind = ArenaExprKind(row.kind)
                // These producers carry runtime type information in Unit-typed values.
                if (kind == ExprKind.GET_RTTI || kind == ExprKind.GET_RTTI_STATIC) { continue }
                let result = row.result
                if (result != ARENA_INVALID_ID && !protectedValues.contains(result) &&
                    body.ReadValue(result).userLen != 0 && kind != ExprKind.CONSTANT &&
                    ArenaOptKind(types, body.ReadValue(result).typeId, TypeKind.TYPE_UNIT)) { candidates.add(result) }
            }
            candidates.toArray()
        }, { body, results =>
            let ty = body.ReadValue(results[0]).typeId
            if (!literals.contains(ty)) {
                var row = ConstSlot()
                row.typeId = ty
                row.kind = UInt8(LiteralKindIndex(LiteralKind.UNIT))
                literals[ty] = types.InternConstant(row)
            }
        }, { body, results =>
            if (results.isEmpty()) { return 0i64 }
            let ty = body.ReadValue(results[0]).typeId
            let unit = body.CreateValue(ARENA_LOCAL, ty)
            let literal = body.CreateValue(ARENA_LITERAL, ty, meta: literals[ty])
            let entry = body.ReadGroup(body.RootGroup()).entry
            let first = body.ReadBlock(entry).firstExpr
            if (first == ARENA_INVALID_ID) {
                body.AppendExpr(entry, ExprKind.CONSTANT, [literal], result: unit)
            } else { body.InsertBefore(first, ExprKind.CONSTANT, [literal], result: unit) }
            for (result in results) { body.ReplaceUses(result, unit) }
            results.size
        })
    }

    public func RunUnit2Void(): Int64 {
        var usesByFunction: Option<HashMap<FuncId, ArrayList<(FuncId, ExprId)>>> = None
        let plans = Array<Option<ArrayList<(ExprId, ChirTypeId, ConstId)>>>(Int64(types.FunctionCount()), repeat: None)
        let append = { owner: FuncId, edit: (ExprId, ChirTypeId, ConstId) =>
            let index = Int64(owner)
            let plan = plans[index] ?? ArrayList<(ExprId, ChirTypeId, ConstId)>()
            plan.add(edit)
            plans[index] = Some(plan)
        }
        let noUses = ArrayList<(FuncId, ExprId)>(0)
        var voidTy = ARENA_INVALID_ID
        let unitConstants = HashMap<ChirTypeId, ConstId>()
        var changed = 0i64
        for (id in 0..types.FunctionCount()) {
            var fn = types.ReadFunction(id)
            let ctor = fn.kind >= UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) &&
                fn.kind <= UInt8(FuncKindIndex(FuncKind.PRIMAL_STRUCT_CONSTRUCTOR)) &&
                !ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.STATIC) && !ArenaOptConstructorReturnsReceiver(types, fn)
            if ((!ctor && fn.kind != UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) &&
                fn.kind != UInt8(FuncKindIndex(FuncKind.FINALIZER))) || fn.signature == ARENA_INVALID_ID) { continue }
            let sig = types.ReadType(fn.signature)
            if (sig.argLen == 0 ||
                !ArenaOptKind(types, types.TypeArgument(fn.signature, sig.argLen - 1), TypeKind.TYPE_UNIT)) { continue }
            if (usesByFunction.isNone()) {
                pkg.EnsureGlobalUses(jobs: jobs)
                usesByFunction = Some(pkg.funcUses)
            }
            let uses = usesByFunction.flatMap({ index => index.get(id) }) ?? noUses
            if (!OnlyDirectCalls(id, uses)) { continue }
            if (voidTy == ARENA_INVALID_ID) { voidTy = ArenaSmallOptType(types, TypeKind.TYPE_VOID) }
            let signatureVoid = voidTy
            let oldSignature = fn.signature
            let args = Array<ChirTypeId>(Int64(sig.argLen), { i =>
                if (UInt32(i) + 1 == sig.argLen) { signatureVoid } else { types.TypeArgument(oldSignature, UInt32(i)) }
            })
            fn.signature = types.InternType(sig, args)
            types.SetFunction(id, fn)
            append(id, (ARENA_INVALID_ID, ARENA_INVALID_ID, ARENA_INVALID_ID))
            for ((owner, expr) in uses) {
                let body = pkg.GetBody(owner).getOrThrow()
                let result = body.ReadExpr(expr).result
                var literal = ARENA_INVALID_ID
                if (result != ARENA_INVALID_ID && body.ReadValue(result).userLen != 0) {
                    let old = body.ReadValue(result).typeId
                    if (let Some(existing) <- unitConstants.get(old)) {
                        literal = existing
                    } else {
                        var row = ConstSlot()
                        row.typeId = old
                        row.kind = UInt8(LiteralKindIndex(LiteralKind.UNIT))
                        literal = types.InternConstant(row)
                        unitConstants[old] = literal
                    }
                }
                append(owner, (expr, fn.signature, literal))
            }
            changed++
        }
        if (changed == 0) { return 0 }
        let resultVoid = voidTy
        // Finalize all selected bodies even if one fails verification.
        RunLocal({ body =>
            let edits = plans[Int64(body.FunctionId())].getOrThrow()
            for ((expr, signature, literal) in edits) {
                if (expr == ARENA_INVALID_ID) {
                    RemoveUnitReturn(body)
                    continue
                }
                body.UpdateValueType(body.Operand(expr, 0), signature)
                let result = body.ReadExpr(expr).result
                if (result == ARENA_INVALID_ID) { continue }
                let old = body.ReadValue(result).typeId
                if (body.ReadValue(result).userLen != 0) {
                    let unit = body.InsertBefore(expr, ExprKind.CONSTANT,
                        [body.CreateValue(ARENA_LITERAL, old, meta: literal)], result: body.CreateValue(ARENA_LOCAL, old))
                    body.ReplaceUses(result, body.ReadExpr(unit).result)
                }
                body.UpdateValueType(result, resultVoid)
            }
            edits.size
        }, selected: { id => plans[Int64(id)].isSome() }, completeBatch: true)
        return changed
    }

    private func OnlyDirectCalls(id: FuncId, uses: ArrayList<(FuncId, ExprId)>): Bool {
        // The global-use index publishes each instruction's occurrences consecutively.
        var previousOwner = ARENA_INVALID_ID
        var previousExpr = ARENA_INVALID_ID
        for ((owner, expr) in uses) {
            let body = pkg.GetBody(owner).getOrThrow()
            let kind = ArenaExprKind(body.ReadExpr(expr).kind)
            if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { return false }
            let target = body.Operand(expr, 0)
            if (ArenaValueTag(target) != ARENA_FUNCTION || body.ReadValue(target).meta != id ||
                (previousOwner == owner && previousExpr == expr)) { return false }
            previousOwner = owner
            previousExpr = expr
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
                let boxType = ArenaOptStripRefs(types, body.ReadValue(value).typeId)
                // A typed Box<T> is a value copy with no CHIR unwind edge.
                if (inputType != body.ReadValue(result).typeId || body.ReadValue(value).userLen != 1 ||
                    protectedValues.contains(value) || ArenaOptKind(types, inputType, TypeKind.TYPE_REFTYPE) ||
                    ArenaIsGenericOrThisType(types, inputType) || !ArenaOptKind(types, boxType, TypeKind.TYPE_BOXTYPE) ||
                    types.TypeArgument(boxType, 0) != inputType) {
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
                    body.ValueAttributes(dest.value) != (0u64, 0u64) || body.ValueAnnotations(dest.value).len != 0 ||
                    ArenaExprKind(body.ReadExpr(dest.lastExpr).kind) != ExprKind.EXIT ||
                    body.FirstSuccessor(dest.lastExpr) != 0 || block.flags != 0 ||
                    body.ExprAnnotations(dest.lastExpr).len != 0 ||
                    body.ExprAttributes(dest.lastExpr) != (0u64, 0u64)) { continue }
                ArenaOptRewrite(body, expr, ExprKind.EXIT, [], [])
                changed++
            }
            changed
        })
    }

    public func RunMergeBlocks(selected!: (FuncId) -> Bool = { _ => true }): Int64 {
        RunLocal({ body =>
            let blocks = Int64(body.BlockCount())
            let revisit = ArrayList<BlockId>()
            var cursor = 0i64
            var changed = 0i64
            while (cursor < blocks + revisit.size) {
                let id = if (cursor < blocks) { UInt32(cursor) } else { revisit[cursor - blocks] }
                cursor++
                if (MergeGotoOnlyBlock(body, id, revisit)) {
                    changed++
                } else if (MergeSuccessor(body, id)) {
                    revisit.add(id)
                    changed++
                }
            }
            changed
        }, selected: selected)
    }

    private func CanRemoveMergedBlock(body: ChirFuncArena, id: BlockId, block: BlockSlot): Bool {
        if (block.flags != 0 || id == body.ReadGroup(block.group).entry ||
            body.ValueAttributes(block.value) != (0u64, 0u64)) { return false }
        let annotations = body.ValueAnnotations(block.value)
        for (i in 0..annotations.len) {
            if (body.ReadAnnotation(annotations, i).kind != CHIRFB_ANNOTATION_SKIP_CHECK) { return false }
        }
        return true
    }

    private func MergeSuccessor(body: ChirFuncArena, id: BlockId): Bool {
        let block = body.ReadBlock(id)
        let jump = block.lastExpr
        if (jump == ARENA_INVALID_ID || ArenaExprKind(body.ReadExpr(jump).kind) != ExprKind.GOTO) { return false }
        let to = body.ReadValue(body.Operand(jump, 0)).meta
        let next = body.ReadBlock(to)
        if (to == id || next.predLen != 1 || !CanRemoveMergedBlock(body, to, next) ||
            body.ReadValue(next.value).userLen != 1 || body.ReadExpr(jump).result != ARENA_INVALID_ID) { return false }
        ArenaCFGSimplify.PreserveSkipCheck(body, id, jump, next.value)
        body.RemoveExpr(jump)
        var expr = next.firstExpr
        while (expr != ARENA_INVALID_ID) {
            let following = body.ReadLink(expr).next
            body.MoveExpr(expr, id)
            expr = following
        }
        body.RemoveBlock(to)
        return true
    }

    private func MergeGotoOnlyBlock(body: ChirFuncArena, id: BlockId, revisit: ArrayList<BlockId>): Bool {
        let block = body.ReadBlock(id)
        let jump = block.lastExpr
        if (block.exprCount != 1 || ArenaKind(body, jump) != ExprKind.GOTO ||
            body.ReadExpr(jump).result != ARENA_INVALID_ID || !CanRemoveMergedBlock(body, id, block)) { return false }
        if (block.predLen == 1) {
            let pred = body.ReadBlock(body.Predecessor(id, 0)).lastExpr
            // A single incoming Goto can absorb this block and its annotations.
            if (ArenaKind(body, pred) == ExprKind.GOTO && body.ReadExpr(pred).result == ARENA_INVALID_ID) { return false }
        }
        let target = body.Operand(jump, 0)
        let targetId = body.ReadValue(target).meta
        let dest = body.ReadBlock(targetId)
        if (targetId == id || dest.flags != 0) { return false }
        let skip = CHIRFB_ANNOTATION_SKIP_CHECK
        let bits = ArenaAnnotationBits(body, body.ValueAnnotations(block.value), skip, 0)
        for (i in 0..block.predLen) {
            let pred = body.Predecessor(id, i)
            let term = body.ReadBlock(pred).lastExpr
            if (bits != 0 && ArenaAnnotationBits(body, body.ExprAnnotations(term), skip, 0) == 0) {
                ArenaSetExprAnnotation(body, term, skip, bits)
            }
            revisit.add(pred)
        }
        if (block.predLen != 0 && block.loc != 0 && dest.loc == 0) {
            let (name, source) = body.ValueNames(target)
            let (low, high) = body.ValueAttributes(target)
            body.SetValueMetadata(target, body.ReadValue(target).typeId, low, high,
                name: name, sourceName: source, loc: block.loc)
        }
        body.ReplaceUses(block.value, target)
        body.RemoveExpr(jump)
        body.RemoveBlock(id)
        if (block.predLen == 0 && body.ReadBlock(targetId).predLen == 1) {
            revisit.add(body.Predecessor(targetId, 0))
        }
        return true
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
        // Every edge reaching one block transfers control unconditionally; the
        // selector is pure, so its definition is left to dead code elimination.
        let data = body.FirstSuccessor(expr)
        let first = body.Operand(expr, data)
        var uniform = true
        for (i in data + 1..body.OperandCount(expr)) {
            if (body.Operand(expr, i) != first) { uniform = false; break }
        }
        if (uniform) { return first }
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
        if (kind == ExprKind.BRANCH) {
            if (literal.kind != UInt8(LiteralKindIndex(LiteralKind.BOOL))) { return ARENA_INVALID_ID }
            return body.Operand(expr, if (literal.bits != 0) { data } else { data + 1 })
        }
        if (literal.kind != UInt8(LiteralKindIndex(LiteralKind.BOOL)) &&
            literal.kind != UInt8(LiteralKindIndex(LiteralKind.INT)) &&
            literal.kind != UInt8(LiteralKindIndex(LiteralKind.RUNE))) { return ARENA_INVALID_ID }
        let words = body.Payload(expr)
        let is32BitPointer = pointerBits == 32
        let selector = BCHIRSwitchCaseValue(literal.bits, selectorKind, is32BitPointer: is32BitPointer)
        var matched = ARENA_INVALID_ID
        for (i in 1..words.len) {
            if (BCHIRSwitchCaseValue(body.WordAt(words, i), selectorKind, is32BitPointer: is32BitPointer) == selector) {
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
                let strategy = ArenaStrategy(body, expr)
                strategy == OverflowStrategy.WRAPPING || strategy == OverflowStrategy.SATURATING ||
                    ArenaAnnotationBits(body, body.ExprAnnotations(expr), CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO) != 0
            case ExprKind.NUMERIC_CAST =>
                // A Rune conversion can check the Unicode range independently of the overflow strategy.
                let strategy = ArenaStrategy(body, expr)
                row.result != ARENA_INVALID_ID &&
                    (strategy == OverflowStrategy.WRAPPING || strategy == OverflowStrategy.SATURATING ||
                        ArenaAnnotationBits(body, body.ExprAnnotations(expr), CHIRFB_ANNOTATION_NEVER_OVERFLOW_INFO) != 0) &&
                    !ArenaOptKind(types, body.ReadValue(row.result).typeId, TypeKind.TYPE_RUNE)
            case ExprKind.LOAD =>
                // Field and external addresses may require a volatile or weak runtime read.
                let def = body.ReadValue(body.Operand(expr, 0)).defExpr
                if (def == ARENA_INVALID_ID) { return false }
                let producer = ArenaExprKind(body.ReadExpr(def).kind)
                producer == ExprKind.ALLOCATE || producer == ExprKind.TRY_ALLOCATE
            case ExprKind.NOT | ExprKind.BITNOT | ExprKind.BITAND | ExprKind.BITOR | ExprKind.BITXOR |
                ExprKind.LT | ExprKind.GT | ExprKind.LE | ExprKind.GE | ExprKind.EQUAL | ExprKind.NOTEQUAL |
                ExprKind.AND | ExprKind.OR | ExprKind.GET_ELEMENT_REF | ExprKind.LAMBDA |
                ExprKind.CONSTANT | ExprKind.TUPLE | ExprKind.FIELD | ExprKind.VARRAY |
                ExprKind.CLASS_STATIC_CAST => true
            case _ => false
        }
    }

    // Peel zero-user bodies, keeping declaration IDs addressable by the wire catalog.
    // All out-of-band roots are collected centrally via CollectExternalReachableRoots.
    public func RunUselessFuncElimination(options: GlobalOptions): Int64 {
        let roots = types.WithReadOnlyTypes({ => CollectExternalReachableRoots(pkg, options) })
        return RunUselessFuncEliminationWithRoots(roots)
    }

    public func RunUselessFuncElimination(compileExecutable!: Bool = false,
        hostTargets!: HashSet<String> = HashSet<String>()): Int64 {
        return RunUselessFuncEliminationWithRoots(
            CollectExternalReachableRoots(pkg, compileExecutable: compileExecutable, hostTargets: hostTargets))
    }

    public func RunUselessFuncEliminationWithRoots(roots: HashSet<FuncId>): Int64 {
        let count = Int64(types.FunctionCount())
        let incoming = Array<Int64>(count, repeat: 0)
        // Only functions that reference another function get a list; most ids are
        // bodiless declarations.
        let outgoing = Array<Option<ArrayList<FuncId>>>(count, repeat: None)
        // Preserve every occurrence, including address-taken operands, SPAWN
        // payloads and annotation references, just as the use index does.
        pkg.EnsureGlobalUses(jobs: jobs)
        for ((callee, uses) in pkg.funcUses) {
            if (Int64(callee) >= count) { continue }
            incoming[Int64(callee)] = uses.size
            for ((caller, _) in uses) {
                let slot = Int64(caller)
                if (let Some(existing) <- outgoing[slot]) {
                    existing.add(callee)
                } else {
                    let created = ArrayList<FuncId>()
                    created.add(callee)
                    outgoing[slot] = Some(created)
                }
            }
        }
        let pending = ArrayList<FuncId>()
        for (i in 0..count) {
            if (incoming[i] == 0) { pending.add(UInt32(i)) }
        }
        var changed = 0i64
        var next = 0i64
        let removed = HashSet<FuncId>()
        let owners = HashSet<DefId>()
        while (next < pending.size) {
            let id = pending[next]
            next++
            let body = pkg.GetBody(id) ?? continue
            if (roots.contains(id)) { continue }
            var fn = types.ReadFunction(id)
            ArenaOptClearWirePredecessors(pkg, body)
            pkg.DetachBody(id)
            fn.defined = false
            types.SetFunction(id, fn)
            changed++
            if (fn.owner != ARENA_INVALID_ID) {
                removed.add(id)
                owners.add(fn.owner)
            }
            if (let Some(callees) <- outgoing[Int64(id)]) {
                for (callee in callees) {
                    let i = Int64(callee)
                    incoming[i]--
                    if (incoming[i] == 0) { pending.add(callee) }
                }
            }
        }
        for (id in owners) {
            var def = types.ReadDefinition(id)
            let methods = ArrayList<FuncId>()
            for (i in 0..def.methods.len) {
                let method = types.DeclarationIdAt(def.methods, i)
                if (!removed.contains(method)) { methods.add(method) }
            }
            def.methods = types.StoreDeclarationIds(methods.toArray())
            types.SetDefinition(id, def)
        }
        return changed
    }
}

// Centralize side-table symbol names referenced outside CHIR (e.g. wasm32-js interop thunks
// emitted later in CodeGen). Add any new out-of-band symbol table here so all DCE passes stay safe.
public func CollectExternalTargetNames(options: GlobalOptions): HashSet<String> {
    let targets = HashSet<String>()
    if (let Some(interop) <- options.wasmJsInterop) {
        for (name in interop.TargetNames()) {
            let normalized = name.removePrefix(GLOBAL_VALUE_PREFIX)
            if (!normalized.isEmpty()) { targets.add(normalized) }
        }
    }
    return targets
}

// Single source of truth for externally reachable CHIR function roots across all DCE passes.
// Covers:
//  - Package/wire/structural roots (package/literal/const/global/member/def inits, vtables, defaults, wire metadata)
//  - Entry/finalizer/annotation/core-future roots (MAIN_ENTRY, NATIVE_ENTRY, FINALIZER, GLOBALVAR_INIT, ANNOFACTORY_FUNC)
//  - Foreign/ABI/FFI/WIT roots (@C functions via IsCFunc, CFFI wrappers, FOREIGN, OBJ_C_EXPORT, JAVA_EXPORT, RUNTIME_FN)
//  - Reflection roots (public functions without NO_REFLECT_INFO when std.reflect is referenced)
//  - Library visibility roots (external/public/const symbols when not compiling an executable)
//  - Side-table external roots (wasmJsInterop @JSExport / binding targets via GlobalOptions)
public func CollectExternalReachableRoots(pkg: ChirArenaPackage, options: GlobalOptions): HashSet<FuncId> {
    return CollectExternalReachableRoots(pkg, compileExecutable: options.CompileExecutable(),
        hostTargets: CollectExternalTargetNames(options))
}

public func CollectExternalReachableRoots(pkg: ChirArenaPackage, compileExecutable!: Bool = false,
    hostTargets!: HashSet<String> = HashSet<String>()): HashSet<FuncId> {
    let types = pkg.typeArena
    let roots = HashSet<FuncId>()
    let bodies = pkg.SnapshotBodies()
    func addRoot(id: FuncId): Unit {
        if (id != ARENA_INVALID_ID) { roots.add(id) }
    }
    addRoot(pkg.initFunc)
    addRoot(pkg.literalInit)
    addRoot(pkg.importsInitFunc)
    addRoot(pkg.literalImportsInitFunc)
    for (id in pkg.initFuncsForConstVar) { addRoot(id) }
    for (id in 0..types.GlobalCount()) {
        let row = types.ReadGlobal(id)
        if (row.initializerKind == 2) { addRoot(row.initializer) }
    }
    for (id in 0..types.FunctionCount()) {
        let row = types.ReadFunction(id)
        addRoot(row.genericDecl)
        if (let Some(extra) <- pkg.wireMetadata.funcs.get(id)) {
            addRoot(extra.hostFunc)
            for (i in 0..extra.annotations.len) {
                let annotation = pkg.wireMetadata.annotations[extra.annotations.start + i]
                if (annotation.present && annotation.kind == CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD) {
                    addRoot(UInt32(annotation.bits))
                }
            }
        }
        for (i in 0..row.defaultHelpers.len) { addRoot(types.DeclarationIdAt(row.defaultHelpers, i)) }
        if (Int64(id) < bodies.size && (let Some(body) <- bodies[Int64(id)]) && body.RootGroup() != ARENA_INVALID_ID) {
            let root = body.ReadGroup(body.RootGroup())
            let parameters = ArenaSpan(start: root.paramStart, len: root.paramLen)
            for (i in 0..parameters.len) { addRoot(body.ParameterDefault(body.IdAt(parameters, i))) }
        }
    }
    for (id in 0..types.DefinitionCount()) {
        let def = types.ReadDefinition(id)
        addRoot(def.initializer)
        for (i in 0..def.members.len) {
            addRoot(types.ReadMember(types.DeclarationIdAt(def.members, i)).initializer)
        }
        for (i in 0..def.vtables.len) {
            let table = types.ReadVTable(types.DeclarationIdAt(def.vtables, i))
            for (j in 0..table.methods.len) {
                addRoot(types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, j)).implementation)
            }
        }
    }
    let normalizedTargets = HashSet<String>()
    for (name in hostTargets) {
        let stripped = name.removePrefix(GLOBAL_VALUE_PREFIX)
        if (!stripped.isEmpty()) { normalizedTargets.add(stripped) }
    }
    for (name in pkg.moduleInlineAsmSymbols) {
        let stripped = name.removePrefix(GLOBAL_VALUE_PREFIX)
        if (!stripped.isEmpty()) { normalizedTargets.add(stripped) }
    }
    let usesReflection = PackageUsesReflection(pkg)
    let sourceImports = HashSet<FuncId>(pkg.srcCodeImportedFuncs)
    for (id in 0..types.FunctionCount()) {
        if (Int64(id) >= bodies.size || bodies[Int64(id)].isNone() || roots.contains(id)) { continue }
        let fn = types.ReadFunction(id)
        if (IsExternalFunctionRoot(types, fn, compileExecutable, usesReflection, sourceImports.contains(id))) {
            roots.add(id)
            continue
        }
        if (!normalizedTargets.isEmpty() && fn.name != ARENA_INVALID_ID &&
            normalizedTargets.contains(types.ReadString(fn.name).removePrefix(GLOBAL_VALUE_PREFIX))) {
            roots.add(id)
        }
    }
    return roots
}

// Constructors stay even when they are unreferenced generic instances: DCE does not
// model their implicit uses, and imports must already satisfy the link boundary in lowering.
private func IsExternalFunctionRoot(types: ChirTypeArena, fn: FuncSlot, compileExecutable: Bool,
    usesReflection: Bool, sourceImport: Bool): Bool {
    let attrs = AttributeInfoBits(fn.attrBits, hi: fn.attrHigh)
    if ((attrs.Test(Attribute.IMPORTED) && !sourceImport) || attrs.Test(Attribute.NON_RECOMPILE) ||
        attrs.Test(Attribute.VIRTUAL) || attrs.Test(Attribute.FINAL) || attrs.Test(Attribute.FOREIGN) ||
        attrs.Test(Attribute.OBJ_C_EXPORT) || attrs.Test(Attribute.JAVA_EXPORT) ||
        attrs.Test(Attribute.RUNTIME_FN) || fn.isCFFIWrapper ||
        fn.kind == UInt8(FuncKindIndex(FuncKind.ANNOFACTORY_FUNC)) ||
        fn.kind == UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) ||
        fn.kind == UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT)) ||
        fn.kind == UInt8(FuncKindIndex(FuncKind.FINALIZER)) ||
        fn.kind == UInt8(FuncKindIndex(FuncKind.MAIN_ENTRY)) ||
        fn.kind == UInt8(FuncKindIndex(FuncKind.NATIVE_ENTRY))) { return true }
    let publicFn = attrs.Test(Attribute.PUBLIC)
    // @C and WIT exported functions carry the CFunc type flag.
    if (fn.signature != ARENA_INVALID_ID && IsCFunc(types, fn.signature)) { return true }
    if (publicFn && usesReflection && !attrs.Test(Attribute.NO_REFLECT_INFO)) { return true }
    if (fn.isAnnoInit || fn.isStaticInit || IsCoreFutureMethod(types, fn)) { return true }
    if (compileExecutable || sourceImport) { return false }
    let internalLinkage = fn.linkage == UInt8(CHIRFB_LINKAGE_INTERNAL)
    // A monomorphized instance has internal linkage even if its source method is public.
    return fn.linkage == UInt8(CHIRFB_LINKAGE_EXTERNAL) ||
        fn.linkage == UInt8(CHIRFB_LINKAGE_EXTERNAL_WEAK) ||
        (publicFn && !(internalLinkage && attrs.Test(Attribute.GENERIC_INSTANTIATED))) ||
        (attrs.Test(Attribute.CONST) && !attrs.Test(Attribute.PRIVATE))
}

private func PackageUsesReflection(pkg: ChirArenaPackage): Bool {
    let types = pkg.typeArena
    for (id in pkg.definitions) {
        let name = types.ReadDefinition(id).packageName
        if (name != ARENA_INVALID_ID && types.ReadString(name) == REFLECT_PACKAGE_NAME) { return true }
    }
    for (id in pkg.srcCodeImportedFuncs) {
        let name = types.ReadFunction(id).packageName
        if (name != ARENA_INVALID_ID && types.ReadString(name) == REFLECT_PACKAGE_NAME) { return true }
    }
    for (id in pkg.srcCodeImportedVars) {
        let name = types.ReadGlobal(id).packageName
        if (name != ARENA_INVALID_ID && types.ReadString(name) == REFLECT_PACKAGE_NAME) { return true }
    }
    return false
}

func ArenaOptProtectedValues(body: ChirBodyReader): HashSet<ValId> {
    let values = HashSet<ValId>()
    for (id in 0..body.GroupCount()) { values.add(body.ReadGroup(id).returnValue) }
    for (i in 0..body.ValueCount()) {
        let value = body.ValueIdAt(i)
        if (ArenaValueTag(value) == ARENA_PARAMETER) { values.add(body.ParameterDefaultValue(value)) }
    }
    for (id in 0..body.ExprCount()) {
        if (body.IsDeleted(id) || ArenaExprKind(body.ReadExpr(id).kind) != ExprKind.LAMBDA) { continue }
        let payload = body.Payload(id)
        let declaration = ArenaLambdaPayload(body, payload).genericDecl
        if (declaration != ARENA_INVALID_ID) { values.add(body.ReadExpr(declaration).result) }
    }
    return values
}

private class ArenaDeadRegion {
    private let body: ChirFuncArena
    private let groups: Array<Bool>
    private let blocks: Array<Bool>
    private let work = ArrayList<BlockId>()

    init(body: ChirFuncArena) {
        this.body = body
        groups = Array<Bool>(Int64(body.GroupCount()), repeat: false)
        blocks = Array<Bool>(Int64(body.BlockCount()), repeat: false)
    }

    func Sweep(excluded!: ExprId = ARENA_INVALID_ID, preserveUnreachable!: Bool = false): Int64 {
        MarkGroup(body.RootGroup(), preserveUnreachable)
        var next = 0i64
        while (next < work.size) {
            let block = work[next]
            next++
            let row = body.ReadBlock(block)
            if (groups.size > 1) {
                var expr = row.firstExpr
                while (expr != ARENA_INVALID_ID) {
                    if (expr != excluded) {
                        let children = body.OwnedGroups(expr)
                        for (i in 0..children.len) { MarkGroup(body.IdAt(children, i), preserveUnreachable) }
                    }
                    expr = body.ReadLink(expr).next
                }
            }
            let term = row.lastExpr
            if (term != ARENA_INVALID_ID && term != excluded) {
                for (i in body.FirstSuccessor(term)..body.OperandCount(term)) {
                    MarkBlock(ArenaTarget(body, term, i))
                }
            }
        }
        if (excluded == ARENA_INVALID_ID && !HasDeadRegion()) { return 0 }
        let exprs = Array<Bool>(Int64(body.ExprCount()), repeat: false)
        for (block in work) {
            var expr = body.ReadBlock(block).firstExpr
            while (expr != ARENA_INVALID_ID) {
                if (expr != excluded) { exprs[Int64(expr)] = true }
                expr = body.ReadLink(expr).next
            }
        }
        if (!CanErase(exprs)) { return 0 }
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            if (ArenaValueTag(value) == ARENA_PARAMETER && !LiveDefinition(body.ParameterDefaultValue(value), exprs)) {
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

    private func HasDeadRegion(): Bool {
        var liveBlocks: Int64 = 0
        for (id in 0..groups.size) {
            let group = body.ReadGroup(UInt32(id))
            if ((group.flags & ARENA_GROUP_FLAG_DELETED) != 0) { continue }
            if (!groups[id]) { return true }
            liveBlocks += Int64(group.blockLen)
        }
        return liveBlocks != work.size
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

    private func LiveDefinition(value: ValId, exprs: Array<Bool>): Bool {
        if (value == ARENA_INVALID_ID) { return true }
        let def = body.ReadValue(value).defExpr
        return def == ARENA_INVALID_ID || exprs[Int64(def)]
    }

    private func CanErase(exprs: Array<Bool>): Bool {
        for (id in 0..body.GroupCount()) {
            if (!groups[Int64(id)]) { continue }
            let row = body.ReadGroup(id)
            if (!LiveDefinition(row.returnValue, exprs)) { return false }
            let params = ArenaSpan(start: row.paramStart, len: row.paramLen)
            for (i in 0..params.len) {
                if (!LiveDefinition(body.ParameterDefaultValue(body.IdAt(params, i)), exprs)) { return false }
            }
        }
        for (id in 0..body.ExprCount()) {
            if (!exprs[Int64(id)]) { continue }
            if (ArenaExprKind(body.ReadExpr(id).kind) == ExprKind.LAMBDA) {
                let declaration = ArenaLambdaPayload(body, body.Payload(id)).genericDecl
                if (declaration != ARENA_INVALID_ID && !exprs[Int64(declaration)]) { return false }
            }
            for (i in 0..body.FirstSuccessor(id)) {
                let value = body.Operand(id, i)
                if (!LiveDefinition(value, exprs)) { return false }
                if (ArenaValueTag(value) == ARENA_GROUP && !groups[Int64(body.ReadValue(value).meta)]) { return false }
            }
        }
        return true
    }
}
