package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*

// Source-imported bodies are available until ArenaReplaceSrcCodeImportedVal.
// A specialization is a local definition, with the original declaration
// retained for its external symbol and the existing vtable.
class ArenaFrozenInstances {
    private let pkg: ChirArenaPackage
    private let types: ChirTypeArena
    private let imported: HashSet<FuncId>
    private let instances = HashMap<String, FuncId>()
    private let monoByGeneric = HashMap<FuncId, ArrayList<FuncId>>()
    let functions = ArrayList<FuncId>()

    init(pkg: ChirArenaPackage) {
        this.pkg = pkg
        types = pkg.typeArena
        imported = HashSet<FuncId>(pkg.srcCodeImportedFuncs)
        for (id in 0u32..types.FunctionCount()) {
            let row = types.ReadFunction(id)
            if (!row.defined || row.genericDecl == ARENA_INVALID_ID || row.genericParams.len != 0 ||
                !ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.GENERIC_INSTANTIATED) ||
                ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.IMPORTED) ||
                pkg.GetBody(id).isNone()) {
                continue
            }
            if (!monoByGeneric.contains(row.genericDecl)) {
                monoByGeneric[row.genericDecl] = ArrayList<FuncId>()
            }
            monoByGeneric[row.genericDecl].add(id)
        }
    }

    // Retarget a devirtualized concrete APPLY of a generic template directly to an
    // existing package-local monomorphized instance when the concrete signature
    // matches bit-for-bit. Only instance methods without method-level type params
    // are matched so the concrete `this` type uniquely pins all owner type args.
    func FindExistingMono(body: ChirFuncArena, expr: ExprId): Option<ExprId> {
        let kind = ArenaExprKind(body.ReadExpr(expr).kind)
        if (kind != ExprKind.APPLY && kind != ExprKind.TRY_APPLY) { return None }
        let opCount = body.FirstSuccessor(expr)
        if (opCount < 2) { return None }
        let target = body.ReadValue(body.Operand(expr, 0)).meta
        let candidates = monoByGeneric.get(target) ?? return None
        let targetRow = types.ReadFunction(target)
        if (targetRow.genericParams.len != 0 ||
            ArenaOptAttr(targetRow.attrBits, targetRow.attrHigh, Attribute.STATIC)) {
            return None
        }
        let resultVal = body.ReadExpr(expr).result
        if (resultVal == ARENA_INVALID_ID) { return None }
        let oldWords = ArenaOptWords(body, expr)
        let origThisType = if (oldWords.size > 1) { UInt32(oldWords[1]) } else { ARENA_INVALID_ID }
        let isSuperCall = if (oldWords.size > 2) { oldWords[2] } else { 0u64 }
        let thisType = if (origThisType != ARENA_INVALID_ID && !ArenaOptGeneric(types, origThisType)) {
            origThisType
        } else {
            let selfTy = body.ReadValue(body.Operand(expr, 1)).typeId
            if (ArenaOptKind(types, selfTy, TypeKind.TYPE_REFTYPE)) { types.TypeArgument(selfTy, 0) } else { selfTy }
        }
        if (thisType == ARENA_INVALID_ID || ArenaOptGeneric(types, thisType)) { return None }
        let expectedRet = body.ReadValue(resultVal).typeId
        let expectedArgCount = Int64(opCount - 1)
        for (instId in candidates) {
            let instRow = types.ReadFunction(instId)
            let sig = instRow.signature
            if (sig == ARENA_INVALID_ID || !ArenaOptKind(types, sig, TypeKind.TYPE_FUNC)) { continue }
            let paramCount = Int64(types.ReadType(sig).argLen) - 1
            if (paramCount != expectedArgCount) { continue }
            if (types.TypeArgument(sig, UInt32(paramCount)) != expectedRet) { continue }
            var matched = true
            for (i in 0..paramCount) {
                if (types.TypeArgument(sig, UInt32(i)) != body.ReadValue(body.Operand(expr, UInt32(i + 1))).typeId) {
                    matched = false
                    break
                }
            }
            if (!matched) { continue }
            let argsAndTargets = ArenaOptOperands(body, expr)
            body.Unfreeze()
            argsAndTargets[0] = body.CreateValue(ARENA_FUNCTION, sig, meta: instId)
            return Some(ArenaOptRewrite(body, expr, kind, argsAndTargets,
                [0u64, UInt64(thisType), isSuperCall]))
        }
        return None
    }

    func Specialize(body: ChirFuncArena, expr: ExprId, tables: ArenaDispatchTables): Option<ExprId> {
        let target = body.ReadValue(body.Operand(expr, 0)).meta
        if (!imported.contains(target)) { return None }
        let source = pkg.GetBody(target) ?? return None
        let fn = types.ReadFunction(target)
        let words = ArenaOptWords(body, expr)
        let receiver = UInt32(words[1])
        if (receiver == ARENA_INVALID_ID || ArenaOptGeneric(types, receiver)) { return None }
        let args = ArenaSpan.Unpack(words[0])
        let bindings = HashMap<ChirTypeId, ChirTypeId>()
        if (args.len != fn.genericParams.len) { return None }
        var key = target.toString() + ":" + receiver.toString()
        for (i in 0..args.len) {
            let actual = body.IdAt(args, i)
            if (ArenaOptGeneric(types, actual)) { return None }
            let binder = types.DeclarationIdAt(fn.genericParams, i)
            // A clone erases its parameter list. Keep the original call if a
            // bound would need a separate witness before that erasure.
            if (binder == ARENA_INVALID_ID || types.ReadType(binder).auxLen != 0) { return None }
            bindings[binder] = actual
            key += ":" + actual.toString()
        }
        if (fn.owner != ARENA_INVALID_ID) {
            let owner = types.ReadDefinition(fn.owner)
            let pattern = if (owner.extendedType == ARENA_INVALID_ID) { owner.typeId } else { owner.extendedType }
            if (owner.genericParams.len != 0 &&
                !ArenaOptBind(types, pattern, tables.DeclaringReceiver(target, receiver), bindings)) { return None }
            for (i in 0..owner.genericParams.len) {
                let binder = types.DeclarationIdAt(owner.genericParams, i)
                if (binder == ARENA_INVALID_ID || types.ReadType(binder).auxLen != 0 ||
                    !bindings.contains(binder)) { return None }
            }
        }
        if (bindings.isEmpty()) { return None }
        let specialized = instances.get(key) ?? CreateInstFuncIfPossible(source, fn, receiver, bindings) ?? return None
        instances[key] = specialized
        let argsAndTargets = ArenaOptOperands(body, expr)
        body.Unfreeze()
        argsAndTargets[0] = body.CreateValue(ARENA_FUNCTION, types.ReadFunction(specialized).signature, meta: specialized)
        return Some(ArenaOptRewrite(body, expr, ArenaExprKind(body.ReadExpr(expr).kind), argsAndTargets,
            [0u64, UInt64(ARENA_INVALID_ID), 0u64]))
    }

    private func CreateInstFuncIfPossible(source: ChirFuncArena, raw: FuncSlot, receiver: ChirTypeId,
        bindings: HashMap<ChirTypeId, ChirTypeId>): Option<FuncId> {
        let root = source.RootGroup()
        if (root == ARENA_INVALID_ID || source.ReadGroup(root).entry == ARENA_INVALID_ID ||
            raw.name == ARENA_INVALID_ID || ArenaOptAttr(raw.attrBits, raw.attrHigh, Attribute.NO_INLINE)) { return None }
        let map = HashMap<ChirTypeId, ChirTypeId>()
        let register = { ty: ChirTypeId => RegisterType(ty, receiver, bindings, map) }
        let signature = register(raw.signature)
        if (ArenaOptGeneric(types, signature)) { return None }
        for (i in 0..source.ValueCount()) {
            let value = source.ValueIdAt(i)
            let row = source.ReadValue(value)
            register(row.typeId)
            if (ArenaValueTag(value) == ARENA_LITERAL) { register(types.ReadConstant(row.meta).typeId) }
            RegisterAnnotations(source, source.ValueAnnotations(value), register)
        }
        for (block in 0..source.BlockCount()) {
            let catches = source.CatchTypes(block)
            for (i in 0..catches.len) { register(source.IdAt(catches, i)) }
        }
        for (expr in 0..source.ExprCount()) {
            if (source.IsDeleted(expr)) { continue }
            RegisterAnnotations(source, source.ExprAnnotations(expr), register)
            let payload = source.Payload(expr)
            match (ArenaOpcodePayload(ArenaExprKind(source.ReadExpr(expr).kind))) {
                case ArenaPayloadFormat.Type =>
                    register(UInt32(source.WordAt(payload, 0)))
                case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch =>
                    let call = ArenaCallPayload(source, payload)
                    register(call.receiver)
                    RegisterTypeList(source, call.typeArgs, register)
                case ArenaPayloadFormat.Intrinsic | ArenaPayloadFormat.Instantiation =>
                    RegisterTypeList(source, ArenaTypeArgs(source.WordAt(payload, 0)), register)
                case ArenaPayloadFormat.Lambda =>
                    let lambda = ArenaLambdaPayload(source, payload)
                    register(lambda.signature)
                    RegisterTypeList(source, lambda.generics, register)
                case _ => ()
            }
        }
        var fn = raw
        fn.signature = signature
        fn.sourceSignature = ARENA_INVALID_ID
        // Multi-CGU codegen (--apc > 1) promotes cross-CGU INTERNAL functions to weak/linkonce
        // globals so sibling CGUs can link to them. Qualify `$devirt$` clones with the owning
        // package tag so distinct packages instantiating the same imported generic at the same
        // FunctionCount() cannot collide in the linker with incompatible ABIs.
        let pkgTag = ArenaPackageSymbolTag(pkg.name)
        let suffix = if (pkgTag.isEmpty()) { "" } else { "$P" + pkgTag }
        fn.name = types.strings.Intern(types.ReadString(raw.name) + "$devirt$" + types.FunctionCount().toString() + suffix)
        fn.linkageName = types.strings.Intern("")
        fn.owner = ARENA_INVALID_ID
        fn.genericDecl = source.FunctionId()
        fn.genericParams = ArenaSpan()
        fn.defaultHelpers = ArenaSpan()
        fn.attrBits &= UInt64.Max ^ (ArenaAttr(Attribute.IMPORTED) | ArenaAttr(Attribute.GENERIC) |
            ArenaAttr(Attribute.STATIC) | ArenaAttr(Attribute.VIRTUAL) | ArenaAttr(Attribute.OVERRIDE))
        fn.attrBits |= ArenaAttr(Attribute.GENERIC_INSTANTIATED) | ArenaAttr(Attribute.NO_REFLECT_INFO) |
            ArenaAttr(Attribute.COMPILER_ADD)
        fn.linkage = UInt8(CHIRFB_LINKAGE_INTERNAL)
        let id = types.AddFunction(fn)
        let clone = ChirFuncArena(types, functionId: id)
        let group = clone.CreateGroup()
        let entry = clone.CreateBlock(group)
        clone.SetRootGroup(group)
        clone.SetGroupEntry(group, entry)
        ChirArenaClone.CloneGroupInto(source, root, clone, entry, HashMap<ValId, ValId>(), typeMap: Some(map))
        FixCasts(clone)
        clone.Freeze(verify: ChirArenaVerifier.ShouldVerifyByDefault())
        clone.Unfreeze()
        pkg.AddFunctionBody(id, clone)
        if (let Some(extra) <- pkg.wireMetadata.funcs.get(source.FunctionId())) {
            var info = WireDeclExtra()
            info.loc = extra.loc
            pkg.wireMetadata.funcs[id] = info
        }
        functions.add(id)
        return Some(id)
    }

    private func RegisterType(id: ChirTypeId, receiver: ChirTypeId, bindings: HashMap<ChirTypeId, ChirTypeId>,
        map: HashMap<ChirTypeId, ChirTypeId>): ChirTypeId {
        if (id == ARENA_INVALID_ID) { return id }
        if (let Some(ty) <- map.get(id)) { return ty }
        let row = types.ReadType(id)
        let next = if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))) {
                ArenaOptSubstitute(types, id, bindings)
            } else if (row.kind == UInt8(TypeKindIndex(TypeKind.TYPE_THIS))) {
                if (row.modal != 0) { ArenaOptWithModal(types, receiver, row.modal) } else { receiver }
            } else if (let Some(ty) <- bindings.get(id)) {
                ty
            } else if (row.argLen == 0) {
                id
            } else {
                let args = Array<ChirTypeId>(Int64(row.argLen), { i =>
                    RegisterType(types.TypeArgument(id, UInt32(i)), receiver, bindings, map)
                })
                var changed = false
                for (i in 0..args.size) {
                    if (args[i] != types.TypeArgument(id, UInt32(i))) { changed = true; break }
                }
                if (changed) { types.InternType(row, args) } else { id }
            }
        map[id] = next
        return next
    }

    private func RegisterTypeList(body: ChirBodyReader, args: ArenaTypeArgs, register: (ChirTypeId) -> ChirTypeId): Unit {
        for (i in 0..args.len) { register(args.At(body, i)) }
    }

    private func RegisterAnnotations(body: ChirBodyReader, span: ArenaSpan,
        register: (ChirTypeId) -> ChirTypeId): Unit {
        for (i in 0..span.len) {
            let annotation = body.ReadAnnotation(span, i)
            if (annotation.present && annotation.kind == CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE) {
                register(UInt32(annotation.bits))
            }
        }
    }

    private func FixCasts(body: ChirFuncArena): Unit {
        let count = body.ExprCount()
        for (expr in 0u32..count) {
            if (body.IsDeleted(expr)) { continue }
            let kind = ArenaExprKind(body.ReadExpr(expr).kind)
            if (kind != ExprKind.CAST_TO_GENERIC && kind != ExprKind.CAST_TO_CONCRETE &&
                kind != ExprKind.CLASS_STATIC_CAST) { continue }
            let _ = ArenaOptFixInstantiatedCast(types, body, expr, kind)
        }
    }
}
