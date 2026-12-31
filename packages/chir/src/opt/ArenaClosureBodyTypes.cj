package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*

private let ccTypeHasCJFunc: UInt8 = 1u8
private let ccTypeArgsHaveCJFunc: UInt8 = 2u8

extend ArenaClosureConversionPass {
    private func ComputeCJFuncFlags(): Array<UInt8> {
        let typeCount = Int64(types.TypeCount())
        let flags = Array<UInt8>(typeCount, repeat: 0u8)
        let done = Array<Bool>(typeCount, repeat: false)
        func visit(ty: ChirTypeId): UInt8 {
            let idx = Int64(ty)
            if (done[idx]) { return flags[idx] }
            let row = types.ReadType(ty)
            var f = if (row.kind == ccFuncKind && (row.flags & 2) == 0) { ccTypeHasCJFunc } else { 0u8 }
            var argsHave = false
            for (i in 0..row.argLen) {
                let child = types.TypeArgument(ty, i)
                if ((visit(child) & ccTypeHasCJFunc) != 0) { argsHave = true }
            }
            if (argsHave) { f |= ccTypeHasCJFunc | ccTypeArgsHaveCJFunc }
            flags[idx] = f
            done[idx] = true
            return f
        }
        for (ty in 0..types.TypeCount()) {
            if (!done[Int64(ty)]) { visit(ty) }
        }
        return flags
    }

    func ConvertBodyTypesParallel(): Unit {
        let fnCount = types.FunctionCount()
        let bodies = pkg.SnapshotBodies()
        let scanCount = min(Int64(fnCount), bodies.size)
        let cjFuncFlags = ComputeCJFuncFlags()
        let preSpec = specializedCache.toArray()
        let preConv = convertedCache.toArray()
        let preSigNorm = sigNormalCache.toArray()
        let preSigGen = sigGenericCache.toArray()
        let bodyDirty = Array<Bool>(scanCount, repeat: false)
        let neededTypes = Array<Option<ArrayList<(ChirTypeId, UInt8)>>>(scanCount, repeat: None)
        let literalRetypes = Array<Option<ArrayList<(ValId, ChirTypeId)>>>(scanCount, repeat: None)
        types.WithReadOnlyTypes({ =>
            RunParallel(scanCount, { id =>
                let body = bodies[id] ?? return
                let genericMethod = types.ReadFunction(UInt32(id)).sourceName == genericMethodName
                var dirty = false
                var needed: Option<ArrayList<(ChirTypeId, UInt8)>> = None
                var litRetypes: Option<ArrayList<(ValId, ChirTypeId)>> = None
                func recordNeed(ty: ChirTypeId, mode: UInt8): Unit {
                    if (ty == ARENA_INVALID_ID) { return }
                    let idx = Int64(ty)
                    let flag = if (mode <= 1u8) { ccTypeHasCJFunc } else { ccTypeArgsHaveCJFunc }
                    if ((cjFuncFlags[idx] & flag) == 0) { return }
                    dirty = true
                    let cache = match (mode) {
                        case 0u8 => preSpec
                        case 1u8 => preConv
                        case 2u8 => preSigNorm
                        case _ => preSigGen
                    }
                    if (idx >= cache.size || cache[idx] == ARENA_INVALID_ID) {
                        needed = Some(AppendClosureItem(needed, (ty, mode)))
                    }
                }
                for (i in 0..body.ValueCount()) {
                    let value = body.ValueIdAt(i)
                    let row = body.ReadValue(value)
                    let tag = ArenaValueTag(value)
                    if (row.typeId == ARENA_INVALID_ID || (tag == ARENA_LOCAL &&
                        row.defExpr == ARENA_INVALID_ID && row.userLen == 0)) { continue }
                    match (tag) {
                        case 4 =>
                            let isGen = types.ReadFunction(row.meta).sourceName == genericMethodName
                            recordNeed(row.typeId, if (isGen) { 3u8 } else { 2u8 })
                        case 3 =>
                            if (types.ReadGlobal(row.meta).typeId != row.typeId) { dirty = true }
                        case 2 =>
                            if ((cjFuncFlags[Int64(row.typeId)] & ccTypeHasCJFunc) != 0) {
                                recordNeed(row.typeId, 0u8)
                                litRetypes = Some(AppendClosureItem(litRetypes, (value, row.typeId)))
                            }
                        case 1 =>
                            recordNeed(row.typeId, if (genericMethod && IsCJFunction(row.typeId)) { 1u8 } else { 0u8 })
                        case _ => recordNeed(row.typeId, 0u8)
                    }
                }
                for (block in 0..body.BlockCount()) {
                    let span = body.CatchTypes(block)
                    for (k in 0..span.len) { recordNeed(body.IdAt(span, k), 0u8) }
                }
                for (expr in 0..body.ExprCount()) {
                    let row = body.ReadExpr(expr)
                    if ((row.flags & ARENA_DELETED) != 0) { continue }
                    let span = body.Payload(expr)
                    if (span.len == 0) { continue }
                    let kind = ArenaExprKind(row.kind)
                    match (ArenaOpcodePayload(kind)) {
                        case ArenaPayloadFormat.Type =>
                            let genericArray = kind == ExprKind.RAW_ARRAY_ALLOCATE || kind == ExprKind.TRY_RAW_ARRAY_ALLOCATE
                            recordNeed(UInt32(body.WordAt(span, 0)), if (genericArray) { 1u8 } else { 0u8 })
                        case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch | ArenaPayloadFormat.Intrinsic |
                            ArenaPayloadFormat.Instantiation | ArenaPayloadFormat.Lambda =>
                            let index = if (kind == ExprKind.LAMBDA) { 4u32 } else { 0u32 }
                            let argSpan = ArenaSpan.Unpack(body.WordAt(span, index))
                            for (k in 0..argSpan.len) { recordNeed(body.IdAt(argSpan, k), 0u8) }
                            if (DirectCall(kind) || Dispatch(kind)) { recordNeed(UInt32(body.WordAt(span, 1)), 0u8) }
                            if (kind == ExprKind.LAMBDA) { recordNeed(UInt32(body.WordAt(span, 0)), 2u8) }
                        case _ => ()
                    }
                }
                if (dirty) { bodyDirty[id] = true }
                neededTypes[id] = needed
                literalRetypes[id] = litRetypes
            })
        })
        let rewriteIds = ArrayList<Int64>()
        for (id in 0..scanCount) {
            if (let Some(list) <- neededTypes[id]) {
                for ((ty, mode) in list) {
                    match (mode) {
                        case 0u8 => ConvertType(ty, concrete: true)
                        case 1u8 => ConvertType(ty, concrete: false)
                        case 2u8 => ConvertSignature(ty, genericMethod: false)
                        case _ => ConvertSignature(ty, genericMethod: true)
                    }
                }
            }
            if (let Some(lits) <- literalRetypes[id]) {
                let body = bodies[id].getOrThrow()
                for ((valId, oldTy) in lits) {
                    let newTy = ConvertType(oldTy, concrete: true)
                    if (newTy != oldTy) {
                        EnsureUnfrozen(body)
                        body.UpdateValueType(valId, newTy)
                    }
                }
            }
            if (bodyDirty[id]) { rewriteIds.add(id) }
        }
        if (!rewriteIds.isEmpty()) {
            let rewriteArr = rewriteIds.toArray()
            let specArr = specializedCache.toArray()
            let convArr = convertedCache.toArray()
            let sigNormArr = sigNormalCache.toArray()
            let sigGenArr = sigGenericCache.toArray()
            types.WithReadOnlyTypes({ =>
                RunParallel(rewriteArr.size, { k =>
                    let id = rewriteArr[k]
                    let body = bodies[id].getOrThrow()
                    ConvertBodyTypesFast(body, cjFuncFlags, specArr, convArr, sigNormArr, sigGenArr)
                })
            })
        }
        var tailId = fnCount
        while (tailId < types.FunctionCount()) {
            if (let Some(body) <- pkg.GetBody(tailId)) { ConvertBodyTypes(body) }
            tailId++
        }
    }

    private func ConvertBodyTypesFast(body: ChirFuncArena, cjFuncFlags: Array<UInt8>,
        specArr: Array<ChirTypeId>, convArr: Array<ChirTypeId>,
        sigNormArr: Array<ChirTypeId>, sigGenArr: Array<ChirTypeId>): Unit {
        let fastType = { ty: ChirTypeId, concrete: Bool =>
            if (ty == ARENA_INVALID_ID) { return ty }
            let idx = Int64(ty)
            if (idx >= cjFuncFlags.size || (cjFuncFlags[idx] & ccTypeHasCJFunc) == 0) { return ty }
            if (concrete) { specArr[idx] } else { convArr[idx] }
        }
        let fastSig = { ty: ChirTypeId, genericMethod: Bool =>
            if (ty == ARENA_INVALID_ID) { return ty }
            let idx = Int64(ty)
            if (idx >= cjFuncFlags.size || (cjFuncFlags[idx] & ccTypeArgsHaveCJFunc) == 0) { return ty }
            if (genericMethod) { sigGenArr[idx] } else { sigNormArr[idx] }
        }
        let genericMethod = types.ReadFunction(body.FunctionId()).sourceName == genericMethodName
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            let row = body.ReadValue(value)
            let tag = ArenaValueTag(value)
            if (row.typeId == ARENA_INVALID_ID || tag == ARENA_LITERAL || (tag == ARENA_LOCAL &&
                row.defExpr == ARENA_INVALID_ID && row.userLen == 0)) { continue }
            let ty = match (tag) {
                case 4 => fastSig(row.typeId, types.ReadFunction(row.meta).sourceName == genericMethodName)
                case 3 => types.ReadGlobal(row.meta).typeId
                case 1 => fastType(row.typeId, !(genericMethod && IsCJFunction(row.typeId)))
                case _ => fastType(row.typeId, true)
            }
            if (ty != row.typeId) {
                EnsureUnfrozen(body)
                body.UpdateValueType(value, ty)
            }
        }
        for (block in 0..body.BlockCount()) {
            let span = body.CatchTypes(block)
            if (span.len == 0) { continue }
            var changed = false
            for (k in 0..span.len) {
                let oldTy = body.IdAt(span, k)
                if (fastType(oldTy, true) != oldTy) { changed = true; break }
            }
            if (changed) {
                EnsureUnfrozen(body)
                let updated = Array<UInt32>(Int64(span.len), { k => fastType(body.IdAt(span, UInt32(k)), true) })
                body.SetCatchTypes(block, updated)
            }
        }
        for (expr in 0..body.ExprCount()) {
            let row = body.ReadExpr(expr)
            if ((row.flags & ARENA_DELETED) != 0) { continue }
            let span = body.Payload(expr)
            if (span.len == 0) { continue }
            let kind = ArenaExprKind(row.kind)
            match (ArenaOpcodePayload(kind)) {
                case ArenaPayloadFormat.Type =>
                    let old = UInt32(body.WordAt(span, 0))
                    let genericArray = kind == ExprKind.RAW_ARRAY_ALLOCATE || kind == ExprKind.TRY_RAW_ARRAY_ALLOCATE
                    let ty = fastType(old, !genericArray)
                    if (old != ty) {
                        EnsureUnfrozen(body)
                        body.SetExprPayload(expr, [UInt64(ty)])
                    }
                case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch | ArenaPayloadFormat.Intrinsic |
                    ArenaPayloadFormat.Instantiation | ArenaPayloadFormat.Lambda =>
                    let index = if (kind == ExprKind.LAMBDA) { 4u32 } else { 0u32 }
                    let argSpan = ArenaSpan.Unpack(body.WordAt(span, index))
                    var argsChanged = false
                    for (k in 0..argSpan.len) {
                        let oldArg = body.IdAt(argSpan, k)
                        if (fastType(oldArg, true) != oldArg) { argsChanged = true; break }
                    }
                    let isCallOrDispatch = DirectCall(kind) || Dispatch(kind)
                    let oldThis = if (isCallOrDispatch) { UInt32(body.WordAt(span, 1)) } else { ARENA_INVALID_ID }
                    let newThis = if (isCallOrDispatch) { fastType(oldThis, true) } else { ARENA_INVALID_ID }
                    let oldLambdaSig = if (kind == ExprKind.LAMBDA) { UInt32(body.WordAt(span, 0)) } else { ARENA_INVALID_ID }
                    let newLambdaSig = if (kind == ExprKind.LAMBDA) { fastSig(oldLambdaSig, false) } else { ARENA_INVALID_ID }
                    if (argsChanged || newThis != oldThis || newLambdaSig != oldLambdaSig) {
                        EnsureUnfrozen(body)
                        let words = Words(body, expr)
                        if (argsChanged) {
                            let updated = Array<UInt32>(Int64(argSpan.len), { k => fastType(body.IdAt(argSpan, UInt32(k)), true) })
                            words[Int64(index)] = body.StoreIds(updated).Pack()
                        }
                        if (isCallOrDispatch) { words[1] = UInt64(newThis) }
                        if (kind == ExprKind.LAMBDA) { words[0] = UInt64(newLambdaSig) }
                        body.SetExprPayload(expr, words)
                    }
                case _ => ()
            }
        }
    }

    private func ConvertBodyTypes(body: ChirFuncArena): Unit {
        let genericMethod = types.ReadFunction(body.FunctionId()).sourceName == genericMethodName
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            let row = body.ReadValue(value)
            if (row.typeId == ARENA_INVALID_ID || (ArenaValueTag(value) == ARENA_LOCAL &&
                row.defExpr == ARENA_INVALID_ID && row.userLen == 0)) { continue }
            let ty = match (ArenaValueTag(value)) {
                case 4 => ConvertSignature(row.typeId, genericMethod: types.ReadFunction(row.meta).sourceName == genericMethodName)
                case 3 => types.ReadGlobal(row.meta).typeId
                case 1 => ConvertType(row.typeId, concrete: !(genericMethod && IsCJFunction(row.typeId)))
                case _ => ConvertType(row.typeId)
            }
            if (ty != row.typeId) {
                EnsureUnfrozen(body)
                body.UpdateValueType(value, ty)
            }
        }
        for (block in 0..body.BlockCount()) {
            let span = body.CatchTypes(block)
            if (span.len == 0) { continue }
            let old = Ids(body, span)
            let updated = old.map({ ty => ConvertType(ty) })
            if (old != updated) {
                EnsureUnfrozen(body)
                body.SetCatchTypes(block, updated)
            }
        }
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr)) { continue }
            let kind = ArenaKind(body, expr)
            let span = body.Payload(expr)
            if (span.len == 0) { continue }
            let format = ArenaOpcodePayload(kind)
            match (format) {
                case ArenaPayloadFormat.Type =>
                    let old = ArenaPayloadType(body, expr)
                    let genericArray = kind == ExprKind.RAW_ARRAY_ALLOCATE || kind == ExprKind.TRY_RAW_ARRAY_ALLOCATE
                    let ty = ConvertType(old, concrete: !genericArray)
                    if (old != ty) {
                        EnsureUnfrozen(body)
                        body.SetExprPayload(expr, [UInt64(ty)])
                    }
                case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch | ArenaPayloadFormat.Intrinsic |
                    ArenaPayloadFormat.Instantiation | ArenaPayloadFormat.Lambda =>
                    let words = Words(body, expr)
                    let old = words.clone()
                    let index = if (kind == ExprKind.LAMBDA) { 4 } else { 0 }
                    let args = Ids(body, ArenaSpan.Unpack(words[index]))
                    let updated = args.map({ ty => ConvertType(ty) })
                    if (args != updated) { words[index] = body.StoreIds(updated).Pack() }
                    if (DirectCall(kind) || Dispatch(kind)) { words[1] = UInt64(ConvertType(UInt32(words[1]))) }
                    if (kind == ExprKind.LAMBDA) { words[0] = UInt64(ConvertSignature(UInt32(words[0]))) }
                    if (words != old) {
                        EnsureUnfrozen(body)
                        body.SetExprPayload(expr, words)
                    }
                case _ => ()
            }
        }
    }
}
