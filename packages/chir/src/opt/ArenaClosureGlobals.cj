package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*
import cjcj::basic.Linkage as BasicLinkage

extend ArenaClosureConversionPass {
    func ConvertGlobalUsesAndScanLambdas(count: UInt32, bodies: Array<Option<ChirFuncArena>>,
        skipOriginal: Array<Bool>, hasLambda: Array<Bool>): Unit {
        let countInt = Int64(count)
        let eligibleGlobal = Array<Bool>(countInt, repeat: false)
        for (fn in 0..count) {
            let row = types.ReadFunction(fn)
            if (!row.isCFFIWrapper && !row.isClosureConversionFunc && IsCJFunction(row.signature)) {
                eligibleGlobal[Int64(fn)] = true
            }
        }
        let scanCount = min(countInt, bodies.size)
        let perBodyUses = Array<Option<ArrayList<(FuncId, ExprId)>>>(scanCount, repeat: None)
        types.WithReadOnlyTypes({ =>
            RunParallel(scanCount, { ownerIdx =>
                let body = bodies[ownerIdx] ?? return
                let skip = skipOriginal[ownerIdx]
                var foundLambda = false
                var uses: Option<ArrayList<(FuncId, ExprId)>> = None
                let exprCount = body.ExprCount()
                for (expr in 0..exprCount) {
                    let row = body.ReadExpr(expr)
                    if ((row.flags & ARENA_DELETED) != 0) { continue }
                    let kind = row.kind
                    if (!skip && kind == ccLambdaKind) { foundLambda = true }
                    let firstSucc = body.FirstSuccessor(expr)
                    let start = if (IsDirectCallCode(kind) || IsDispatchCode(kind)) { 1u32 } else { 0u32 }
                    if (start >= firstSucc) { continue }
                    for (i in start..firstSucc) {
                        let value = body.Operand(expr, i)
                        if (ArenaValueTag(value) != ARENA_FUNCTION) { continue }
                        let fn = body.ReadValue(value).meta
                        if (fn < count && eligibleGlobal[Int64(fn)]) {
                            uses = Some(AppendClosureItem(uses, (fn, expr)))
                        }
                    }
                }
                if (foundLambda) { hasLambda[ownerIdx] = true }
                perBodyUses[ownerIdx] = uses
            })
        })
        let usesByFunction = Array<Option<ArrayList<(FuncId, ExprId)>>>(countInt, repeat: None)
        for (ownerIdx in 0..scanCount) {
            if (let Some(list) <- perBodyUses[ownerIdx]) {
                let owner = UInt32(ownerIdx)
                for ((fn, expr) in list) {
                    let fnIdx = Int64(fn)
                    usesByFunction[fnIdx] = Some(AppendClosureItem(usesByFunction[fnIdx], (owner, expr)))
                }
            }
        }
        var anyConverted = false
        for (fn in 0..count) {
            if (let Some(uses) <- usesByFunction[Int64(fn)]) {
                let row = types.ReadFunction(fn)
                var converted = false
                var prevOwner = ARENA_INVALID_ID
                var prevExpr = ARENA_INVALID_ID
                for ((owner, expr) in uses) {
                    if (owner == prevOwner && expr == prevExpr) { continue }
                    prevOwner = owner
                    prevExpr = expr
                    let body = bodies[Int64(owner)].getOrThrow()
                    if (body.IsDeleted(expr)) { continue }
                    let kind = ArenaKind(body, expr)
                    var closure = ARENA_INVALID_ID
                    for (i in 0..body.FirstSuccessor(expr)) {
                        let value = body.Operand(expr, i)
                        if (IsDirectOperand(body, expr, i) || ArenaValueTag(value) != ARENA_FUNCTION ||
                            body.ReadValue(value).meta != fn) { continue }
                        EnsureUnfrozen(body)
                        if (closure == ARENA_INVALID_ID) { closure = WrapGlobalFunction(body, expr, fn, value) }
                        converted = true
                        anyConverted = true
                        if (kind == ExprKind.GET_INSTANTIATE_VALUE) {
                            body.ReplaceUses(body.ReadExpr(expr).result, closure)
                            body.RemoveExpr(expr)
                            break
                        }
                        body.ReplaceOperand(expr, i, closure)
                    }
                }
                if (converted) { RecordChange(row) }
            }
        }
        if (anyConverted) { pkg.MarkGlobalUsesDirty() }
    }

    private func WrapGlobalFunction(body: ChirFuncArena, user: ExprId, fn: FuncId, value: ValId): ValId {
        let row = types.ReadFunction(fn)
        let sig = ValueType(body, value)
        let visible = VisibleGenerics(fn)
        let owner = row.owner
        let def = if (let Some(existing) <- globalEnvs.get(fn)) { existing } else {
            let (env, mapping) = ImplClass(Mangled(Name(row.name), "$Cf"), sig, visible, fn)
            let inst = Decls(types.ReadDefinition(env).genericParams)
            let functionArgs = inst[inst.size - Int64(row.genericParams.len)..inst.size]
            let concrete = MonomorphizedOwnerType(row)
            let thisType = if (owner == ARENA_INVALID_ID) { ARENA_INVALID_ID } else if (concrete != ARENA_INVALID_ID) {
                concrete
            } else {
                let outer = types.ReadDefinition(owner)
                Substitute(if (outer.kind == 3) { outer.extendedType } else { outer.typeId }, mapping)
            }
            // Forwarders to package-local targets must not be merged across packages.
            let isLocal = pkg.FunctionLinkTypeInfo(fn) == BasicLinkage.INTERNAL
            let name = StripGlobal(Name(row.name))
            let wrapperName = if (isLocal) { name + "$P" + PackageSymbolTag() } else { name }
            let wrapperLinkage = if (isLocal) { Linkage.INTERNAL } else { Linkage.LINKONCE_ODR }
            MakeOverrides(env, fn, Substitute(sig, mapping), functionArgs, false, thisType, wrapperName,
                wrapperLinkage: wrapperLinkage)
            globalEnvs[fn] = env
            env
        }
        let instantiate = ArenaKind(body, user) == ExprKind.GET_INSTANTIATE_VALUE
        let args = if (instantiate) { Ids(body, ArenaSpan.Unpack(Word(body, user, 0))) } else { Array<ChirTypeId>() }
        let actual = GlobalInstantiation(row, visible, args)
        let view = if (instantiate) { ValueType(body, body.ReadExpr(user).result) } else { sig }
        let env = AllocateEnv(body, user, def, actual, [], types.ReadType(view).modal)
        return ClosureView(body, user, env, view)
    }

    func BindPattern(pattern: ChirTypeId, actual: ChirTypeId,
        bindings: HashMap<ChirTypeId, ChirTypeId>): Unit {
        let row = types.ReadType(pattern)
        if (row.kind == ccGenericKind) {
            if (!bindings.contains(pattern)) { bindings[pattern] = actual }
            return
        }
        let other = types.ReadType(actual)
        if (row.kind != other.kind || row.defId != other.defId || row.argLen != other.argLen) { return }
        for (i in 0..row.argLen) { BindPattern(types.TypeArgument(pattern, i), types.TypeArgument(actual, i), bindings) }
    }

    private func GlobalInstantiation(fn: FuncSlot, visible: Array<ChirTypeId>, args: Array<ChirTypeId>): Array<ChirTypeId> {
        if (fn.owner == ARENA_INVALID_ID || args.size == 0 || !HasVisibleOwnerGenerics(fn)) {
            return InstantiateTail(visible, args)
        }
        let owner = types.ReadDefinition(fn.owner)
        if (owner.kind != 3 || owner.extendedType == ARENA_INVALID_ID) { return InstantiateTail(visible, args) }
        let patterns = Args(owner.extendedType)
        let binders = HashMap<ChirTypeId, ChirTypeId>()
        let outerCount = args.size - min(Int64(fn.genericParams.len), args.size)
        for (i in 0..min(patterns.size, outerCount)) { BindPattern(patterns[i], args[i], binders) }
        let actual = InstantiateTail(visible, args[outerCount..args.size])
        for (i in 0..Int64(owner.genericParams.len)) { actual[i] = Substitute(visible[i], binders) }
        return actual
    }
}
