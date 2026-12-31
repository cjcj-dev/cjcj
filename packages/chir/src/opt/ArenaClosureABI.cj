package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*

private let ccReconcileClosure: UInt8 = 1u8
private let ccReconcileSpecialized: UInt8 = 2u8
private let ccReconcileGeneric: UInt8 = 4u8

extend ArenaClosureConversionPass {
    private func CastOperand(body: ChirFuncArena, expr: ExprId, index: UInt32, expected: ChirTypeId): Unit {
        let value = body.Operand(expr, index)
        let replacement = Adapt(body, body.ReadLink(expr).parent, expr, value, expected)
        if (replacement != value) {
            EnsureUnfrozen(body)
            body.ReplaceOperand(expr, index, replacement)
        }
    }

    private func CastArguments(body: ChirFuncArena, expr: ExprId, start: UInt32, args: Array<ChirTypeId>): Unit {
        let count = min(body.FirstSuccessor(expr) - start, UInt32(args.size))
        for (i in 0..count) { CastOperand(body, expr, start + i, args[Int64(i)]) }
    }

    private func HasClosureOperand(body: ChirBodyReader, expr: ExprId, start: UInt32): Bool {
        let end = body.FirstSuccessor(expr)
        if (start >= end) { return false }
        for (i in start..end) {
            if (IsClosureClass(ValueType(body, body.Operand(expr, i)))) { return true }
        }
        return false
    }

    private func ReconcileCall(body: ChirFuncArena, expr: ExprId, kind: ExprKind): Unit {
        let callee = body.Operand(expr, 0)
        if (ArenaValueTag(callee) != ARENA_FUNCTION) { return }
        let isDispatch = Dispatch(kind)
        let argStart = if (isDispatch) { 2u32 } else { 1u32 }
        let hasClosureArg = HasClosureOperand(body, expr, argStart)
        let thisType = ArenaCallPayload(body, body.Payload(expr)).receiver
        let isCgDispatch = isDispatch && thisType != ARENA_INVALID_ID && IsGenericBase(thisType)
        let result = body.ReadExpr(expr).result
        let actualRet = if (result != ARENA_INVALID_ID) { ValueType(body, result) } else { ARENA_INVALID_ID }
        let needsRetCheck = actualRet != ARENA_INVALID_ID && IsSpecializedBase(actualRet)
        if (!hasClosureArg && !isCgDispatch && !needsRetCheck) { return }
        let fn = types.ReadFunction(body.ReadValue(callee).meta)
        if (hasClosureArg) {
            let original = Args(fn.signature)
            let mapping = GenericMap(Decls(fn.genericParams), Ids(body, ArenaSpan.Unpack(Word(body, expr, 0))))
            if (fn.owner != ARENA_INVALID_ID && thisType != ARENA_INVALID_ID) {
                let def = types.ReadDefinition(fn.owner)
                for ((key, value) in GenericMap(Decls(def.genericParams), Args(StripRefs(thisType)))) { mapping[key] = value }
            }
            let params = original.map({ ty => Substitute(ty, mapping) })
            let staticDispatch = kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC
            let drop = if (isDispatch && !staticDispatch) { 1 } else { 0 }
            CastArguments(body, expr, argStart, params[drop..params.size - 1])
        }
        if (result == ARENA_INVALID_ID) { return }
        if (isCgDispatch) {
            let parent = StripRefs(thisType)
            let expected = Args(parent)
            let block = body.ReadLink(expr).parent
            for (i in 0..expected.size - 1) {
                let value = body.Operand(expr, UInt32(i + 2))
                let ty = expected[i]
                if (!IsReferenceABI(ty)) {
                    let boxed = ConvertABIValue(body, block, expr, value, BoxRef(ty))
                    EnsureUnfrozen(body)
                    body.ReplaceOperand(expr, UInt32(i + 2), boxed)
                }
            }
            let ret = expected[expected.size - 1]
            let abiType = if (types.ReadType(ret).kind == ccGenericKind) { ret } else { BoxRef(ret) }
            if (actualRet != abiType) { RewriteResult(body, expr, abiType, actualRet, adaptClosure: IsClosureClass(actualRet)) }
            return
        }
        if (needsRetCheck) {
            let sigRow = types.ReadType(fn.signature)
            let origRet = types.TypeArgument(fn.signature, sigRow.argLen - 1)
            if (!IsSpecializedBase(origRet)) {
                let base = StripRefs(actualRet)
                let generic = Ref(WithMode(Parent(base), types.ReadType(base).modal))
                RewriteResult(body, expr, generic, actualRet, adaptClosure: true)
            }
        }
    }

    private func RewriteResult(body: ChirFuncArena, expr: ExprId, newType: ChirTypeId, oldType: ChirTypeId,
        adaptClosure!: Bool): Unit {
        EnsureUnfrozen(body)
        let result = body.ReadExpr(expr).result
        let users = Users(body, result)
        body.UpdateValueType(result, newType)
        let adapt = { block: BlockId, before: ExprId =>
            if (adaptClosure) { Adapt(body, block, before, result, oldType) }
            else { ConvertABIValue(body, block, before, result, oldType) }
        }
        var replacement = ARENA_INVALID_ID
        for (user in users) {
            if (ArenaKind(body, user) == ExprKind.INSTANCEOF) { continue }
            if (body.IsTerminator(expr)) {
                // The result of a throwing operation is available only on success.
                ReplaceOperands(body, user, result, adapt(body.ReadLink(user).parent, user))
            } else {
                if (replacement == ARENA_INVALID_ID) {
                    let link = body.ReadLink(expr)
                    replacement = adapt(link.parent, link.next)
                }
                ReplaceOperands(body, user, result, replacement)
            }
        }
    }

    private func FieldType(start: ChirTypeId, path: Array<UInt64>): ChirTypeId {
        var ty = start
        for (index in path) {
            let base = StripRefs(ty)
            let row = types.ReadType(base)
            if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_TUPLE))) {
                if (index >= UInt64(row.argLen)) { return ARENA_INVALID_ID }
                ty = types.TypeArgument(base, UInt32(index))
                continue
            }
            if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_RAWARRAY))) {
                ty = types.TypeArgument(base, 0)
                continue
            }
            if (row.defId == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
            var owner = base
            var member = UInt32(index)
            while (owner != ARENA_INVALID_ID) {
                let def = types.ReadDefinition(types.ReadType(owner).defId)
                let parent = if (def.superClass == ARENA_INVALID_ID) { ARENA_INVALID_ID } else { Parent(owner) }
                let inherited = MemberCount(parent)
                if (member >= inherited) {
                    member -= inherited
                    if (member >= def.members.len) { return ARENA_INVALID_ID }
                    let field = types.ReadMember(types.DeclarationIdAt(def.members, member))
                    ty = Substitute(field.typeId, GenericMap(Decls(def.genericParams), Args(owner)))
                    break
                }
                owner = parent
            }
        }
        return ty
    }

    private func MemberCount(ty: ChirTypeId): UInt32 {
        if (ty == ARENA_INVALID_ID) { return 0 }
        let def = types.ReadDefinition(types.ReadType(ty).defId)
        return def.members.len + MemberCount(def.superClass)
    }

    private func ReconcileField(body: ChirFuncArena, expr: ExprId, kind: ExprKind): Unit {
        let value = body.ReadExpr(expr).result
        let old = ValueType(body, value)
        if (!IsSpecializedBase(old)) { return }
        let base = StripRefs(old)
        let generic = Ref(WithMode(Parent(base), types.ReadType(base).modal))
        let field = FieldType(ValueType(body, body.Operand(expr, 0)), Words(body, expr))
        if (field != ARENA_INVALID_ID && IsSpecializedBase(field)) { return }
        if (kind == ExprKind.FIELD) {
            RewriteResult(body, expr, generic, old, adaptClosure: true)
            return
        }
        EnsureUnfrozen(body)
        let updated = Ref(generic)
        let users = Users(body, value)
        body.UpdateValueType(value, updated)
        for (user in users) {
            if (ArenaKind(body, user) == ExprKind.LOAD) {
                RewriteResult(body, user, generic, types.TypeArgument(old, 0), adaptClosure: true)
            } else if (ArenaKind(body, user) == ExprKind.STORE && body.Operand(user, 1) == value) {
                CastOperand(body, user, 0, generic)
            }
        }
    }

    // Inlining Array<T> operations exposes the RawArray storage ABI. Its
    // elements can still use the generic base after the result is specialized.
    private func ArrayAccess(body: ChirBodyReader, expr: ExprId, kind: UInt8): (ChirTypeId, Bool) {
        var read = false
        if (kind == ccIntrinsicKind || kind == ccTryIntrinsicKind) {
            match (ArenaPayloadIntrinsic(body, expr)) {
                case IntrinsicKind.ARRAY_GET | IntrinsicKind.ARRAY_GET_UNCHECKED => read = true
                case IntrinsicKind.ARRAY_SET | IntrinsicKind.ARRAY_SET_UNCHECKED => ()
                case _ => return (ARENA_INVALID_ID, false)
            }
        }
        let array = StripRefs(ValueType(body, body.Operand(expr, 0)))
        if (!ArenaOptKind(types, array, TypeKind.TYPE_RAWARRAY)) { return (ARENA_INVALID_ID, false) }
        (types.TypeArgument(array, 0), read)
    }

    private func ReconcileArray(body: ChirFuncArena, expr: ExprId): Unit {
        let row = body.ReadExpr(expr)
        let (element, read) = ArrayAccess(body, expr, row.kind)
        if (!IsClosureClass(element)) { return }
        if (read) {
            if (row.result == ARENA_INVALID_ID || !IsGenericBase(element)) { return }
            let actual = ValueType(body, row.result)
            if (IsSpecializedBase(actual)) { RewriteResult(body, expr, element, actual, adaptClosure: true) }
        } else if (row.kind == ccRawArrayLiteralKind) {
            for (i in 1u32..body.FirstSuccessor(expr)) { CastOperand(body, expr, i, element) }
        } else {
            CastOperand(body, expr, 2, element)
        }
    }

    private func ReconcileOverride(body: ChirFuncArena): Unit {
        let fn = types.ReadFunction(body.FunctionId())
        if (fn.sourceSignature == ARENA_INVALID_ID) { return }
        let root = body.ReadGroup(body.RootGroup())
        let sigRow = types.ReadType(fn.sourceSignature)
        let limit = min(root.paramLen, sigRow.argLen - 1)
        for (i in 0..limit) {
            let param = body.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), i)
            let actual = ValueType(body, param)
            let ancestor = types.TypeArgument(fn.sourceSignature, i)
            if (!IsSpecializedBase(actual) || !IsGenericBase(ancestor)) { continue }
            let users = Users(body, param)
            if (users.isEmpty()) { continue }
            EnsureUnfrozen(body)
            let base = StripRefs(actual)
            body.UpdateValueType(param, Ref(WithMode(Parent(base), types.ReadType(base).modal)))
            var before = body.ReadBlock(root.entry).firstExpr
            if (types.ReadType(base).modal != 0) {
                var cursor = before
                while (cursor != ARENA_INVALID_ID) {
                    let kind = ArenaKind(body, cursor)
                    if (kind == ExprKind.END_REGION) { break }
                    if (kind == ExprKind.START_REGION) { before = body.ReadLink(cursor).next; break }
                    cursor = body.ReadLink(cursor).next
                }
            }
            let wrapped = Adapt(body, root.entry, before, param, actual)
            for (user in users) {
                if (ArenaKind(body, user) != ExprKind.INSTANCEOF) { ReplaceOperands(body, user, param, wrapped) }
            }
        }
    }

    private func ComputeReconcileTypeFlags(): Array<UInt8> {
        let typeCount = types.TypeCount()
        let flags = Array<UInt8>(Int64(typeCount), repeat: 0u8)
        for (ty in 0..typeCount) {
            let row = types.ReadType(StripRefs(ty))
            if (row.kind == ccClassKind) {
                let dIdx = Int64(row.defId)
                if (dIdx < defFlags.size) {
                    let df = defFlags[dIdx]
                    if (df != 0u8) {
                        var rf = 0u8
                        if ((df & ccDefFlagClosure) != 0) { rf |= ccReconcileClosure }
                        if ((df & ccDefFlagSpecialized) != 0) { rf |= ccReconcileSpecialized }
                        if ((df & (ccDefFlagClosure | ccDefFlagGeneric)) == (ccDefFlagClosure | ccDefFlagGeneric)) {
                            rf |= ccReconcileGeneric
                        }
                        flags[Int64(ty)] = rf
                    }
                }
            }
        }
        return flags
    }

    func ReconcileABIAll(count: UInt32, bodies: Array<Option<ChirFuncArena>>, skip: Array<Bool>): Unit {
        let scanCount = min(Int64(count), bodies.size)
        let typeFlags = ComputeReconcileTypeFlags()
        let needsReconcile = Array<Bool>(scanCount, repeat: false)
        types.WithReadOnlyTypes({ =>
            RunParallel(scanCount, { id =>
                if (skip[id]) { return }
                let body = bodies[id] ?? return
                let rootId = body.RootGroup()
                if (rootId == ARENA_INVALID_ID) { return }
                var hasClosureVal = false
                for (i in 0..body.ValueCount()) {
                    let ty = body.ReadValue(body.ValueIdAt(i)).typeId
                    if (ty != ARENA_INVALID_ID &&
                        (typeFlags[Int64(ty)] & (ccReconcileClosure | ccReconcileSpecialized)) != 0) {
                        hasClosureVal = true
                        break
                    }
                }
                if (!hasClosureVal) { return }
                let fn = types.ReadFunction(UInt32(id))
                if (fn.sourceSignature != ARENA_INVALID_ID) {
                    let root = body.ReadGroup(rootId)
                    let sigRow = types.ReadType(fn.sourceSignature)
                    let limit = min(root.paramLen, sigRow.argLen - 1)
                    for (i in 0..limit) {
                        let param = body.IdAt(ArenaSpan(start: root.paramStart, len: root.paramLen), i)
                        let actual = ValueType(body, param)
                        let ancestor = types.TypeArgument(fn.sourceSignature, i)
                        if (actual != ARENA_INVALID_ID && ancestor != ARENA_INVALID_ID &&
                            (typeFlags[Int64(actual)] & ccReconcileSpecialized) != 0 &&
                            (typeFlags[Int64(ancestor)] & ccReconcileGeneric) != 0) {
                            needsReconcile[id] = true
                            return
                        }
                    }
                }
                for (expr in 0..body.ExprCount()) {
                    let row = body.ReadExpr(expr)
                    if ((row.flags & ARENA_DELETED) != 0) { continue }
                    let kind = row.kind
                    if (IsDirectCallCode(kind) || IsDispatchCode(kind)) {
                        let callee = body.Operand(expr, 0)
                        if (ArenaValueTag(callee) != ARENA_FUNCTION) { continue }
                        let isDisp = IsDispatchCode(kind)
                        let argStart = if (isDisp) { 2u32 } else { 1u32 }
                        let firstSucc = body.FirstSuccessor(expr)
                        for (i in argStart..firstSucc) {
                            let ty = ValueType(body, body.Operand(expr, i))
                            if (ty != ARENA_INVALID_ID && (typeFlags[Int64(ty)] & ccReconcileClosure) != 0) {
                                needsReconcile[id] = true
                                return
                            }
                        }
                        if (isDisp) {
                            let thisType = ArenaCallPayload(body, body.Payload(expr)).receiver
                            if (thisType != ARENA_INVALID_ID && (typeFlags[Int64(thisType)] & ccReconcileGeneric) != 0) {
                                needsReconcile[id] = true
                                return
                            }
                        }
                        if (row.result != ARENA_INVALID_ID) {
                            let retTy = ValueType(body, row.result)
                            if (retTy != ARENA_INVALID_ID && (typeFlags[Int64(retTy)] & ccReconcileSpecialized) != 0) {
                                needsReconcile[id] = true
                                return
                            }
                        }
                    } else if (kind == ccFieldKind || kind == ccGetElemRefKind) {
                        let ty = ValueType(body, row.result)
                        if (ty != ARENA_INVALID_ID && (typeFlags[Int64(ty)] & ccReconcileSpecialized) != 0) {
                            needsReconcile[id] = true
                            return
                        }
                    } else if (kind == ccCastKind) {
                        let target = ValueType(body, row.result)
                        let source = ValueType(body, body.Operand(expr, 0))
                        if (target != ARENA_INVALID_ID && source != ARENA_INVALID_ID &&
                            (typeFlags[Int64(target)] & ccReconcileSpecialized) != 0 &&
                            (typeFlags[Int64(source)] & ccReconcileClosure) != 0) {
                            needsReconcile[id] = true
                            return
                        }
                    } else if (kind == ccStoreKind) {
                        let srcTy = ValueType(body, body.Operand(expr, 0))
                        if (srcTy != ARENA_INVALID_ID && (typeFlags[Int64(srcTy)] & ccReconcileClosure) != 0) {
                            let dest = ValueType(body, body.Operand(expr, 1))
                            if (types.ReadType(dest).kind == ccRefKind && types.TypeArgument(dest, 0) != srcTy) {
                                needsReconcile[id] = true
                                return
                            }
                        }
                    } else if (kind == ccStoreElemRefKind) {
                        let srcTy = ValueType(body, body.Operand(expr, 0))
                        if (srcTy != ARENA_INVALID_ID && (typeFlags[Int64(srcTy)] & ccReconcileClosure) != 0) {
                            needsReconcile[id] = true
                            return
                        }
                    } else if (kind == ccTupleKind || kind == ccSpawnKind || kind == ccTrySpawnKind) {
                        let firstSucc = body.FirstSuccessor(expr)
                        for (i in 0..firstSucc) {
                            let ty = ValueType(body, body.Operand(expr, i))
                            if (ty != ARENA_INVALID_ID && (typeFlags[Int64(ty)] & ccReconcileClosure) != 0) {
                                needsReconcile[id] = true
                                return
                            }
                        }
                    } else if (kind == ccRawArrayInitKind || kind == ccRawArrayLiteralKind ||
                        kind == ccIntrinsicKind || kind == ccTryIntrinsicKind) {
                        let (elemTy, _) = ArrayAccess(body, expr, kind)
                        if (elemTy != ARENA_INVALID_ID && (typeFlags[Int64(elemTy)] & ccReconcileClosure) != 0) {
                            needsReconcile[id] = true
                            return
                        }
                    }
                }
            })
        })
        for (id in 0..scanCount) {
            if (needsReconcile[id]) { ReconcileABI(bodies[id].getOrThrow()) }
        }
    }

    private func ReconcileABI(body: ChirFuncArena): Unit {
        let rootId = body.RootGroup()
        if (rootId == ARENA_INVALID_ID) { return }
        let exprs = ArrayList<ExprId>()
        let groups = ArrayList<GroupId>([rootId])
        var gi = 0
        while (gi < groups.size) {
            let row = body.ReadGroup(groups[gi])
            let blockSpan = ArenaSpan(start: row.blockStart, len: row.blockLen)
            for (i in 0..blockSpan.len) {
                let block = body.IdAt(blockSpan, i)
                var expr = body.ReadBlock(block).firstExpr
                while (expr != ARENA_INVALID_ID) {
                    exprs.add(expr)
                    let owned = body.OwnedGroups(expr)
                    for (j in 0..owned.len) { groups.add(body.IdAt(owned, j)) }
                    expr = body.ReadLink(expr).next
                }
            }
            gi++
        }
        for (expr in exprs) {
            let kind = ArenaKind(body, expr)
            match (kind) {
                case ExprKind.APPLY | ExprKind.TRY_APPLY | ExprKind.INVOKE | ExprKind.TRY_INVOKE |
                    ExprKind.INVOKESTATIC | ExprKind.TRY_INVOKESTATIC => ReconcileCall(body, expr, kind)
                case ExprKind.FIELD | ExprKind.GET_ELEMENT_REF => ReconcileField(body, expr, kind)
                case ExprKind.CLASS_STATIC_CAST =>
                    let value = body.Operand(expr, 0)
                    let target = ValueType(body, body.ReadExpr(expr).result)
                    let source = ValueType(body, value)
                    if (IsSpecializedBase(target) && IsClosureClass(source)) {
                        let base = StripRefs(target)
                        if (!CanDirectCastSpecializedClosure(StripRefs(source), base)) {
                            let block = body.ReadLink(expr).parent
                            EnsureUnfrozen(body)
                            body.ReplaceOperand(expr, 0, WrapSpecializedBase(body, block, expr, value, base))
                        }
                    }
                case ExprKind.STORE =>
                    let srcTy = ValueType(body, body.Operand(expr, 0))
                    if (IsClosureClass(srcTy)) {
                        let dest = ValueType(body, body.Operand(expr, 1))
                        if (types.ReadType(dest).kind == ccRefKind) { CastOperand(body, expr, 0, types.TypeArgument(dest, 0)) }
                    }
                case ExprKind.STORE_ELEMENT_REF =>
                    if (IsClosureClass(ValueType(body, body.Operand(expr, 0)))) {
                        let field = FieldType(ValueType(body, body.Operand(expr, 1)), Words(body, expr))
                        if (field != ARENA_INVALID_ID) { CastOperand(body, expr, 0, field) }
                    }
                case ExprKind.TUPLE =>
                    if (HasClosureOperand(body, expr, 0)) {
                        let tuple = ValueType(body, body.ReadExpr(expr).result)
                        let row = types.ReadType(tuple)
                        if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_TUPLE))) {
                            CastArguments(body, expr, 0, Args(tuple))
                        } else if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_ENUM))) {
                            let def = types.ReadDefinition(row.defId)
                            let selector = body.ReadValue(body.Operand(expr, 0)).defExpr
                            if (selector != ARENA_INVALID_ID && ArenaKind(body, selector) == ExprKind.CONSTANT) {
                                let literal = types.ReadConstant(body.ReadValue(body.Operand(selector, 0)).meta)
                                if (literal.bits < UInt64(def.constructors.len)) {
                                    let ctor = types.ReadEnumConstructor(types.DeclarationIdAt(def.constructors, UInt32(literal.bits)))
                                    let mapping = GenericMap(Decls(def.genericParams), Args(tuple))
                                    let expected = Decls(ctor.payloadTypes).map({ ty => Substitute(ty, mapping) })
                                    CastArguments(body, expr, 1, expected)
                                }
                            }
                        }
                    }
                case ExprKind.RAW_ARRAY_INIT_BY_VALUE | ExprKind.RAW_ARRAY_LITERAL_INIT |
                    ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC => ReconcileArray(body, expr)
                case ExprKind.SPAWN | ExprKind.TRY_SPAWN =>
                    if (HasClosureOperand(body, expr, 0)) {
                        let execute = ArenaSpawnClosure(body, body.Payload(expr))
                        if (execute != ARENA_INVALID_ID) {
                            let args = Args(types.ReadFunction(execute).signature)
                            CastArguments(body, expr, 0, args[0..args.size - 1])
                        }
                    }
                case _ => ()
            }
        }
        ReconcileOverride(body)
    }
}
