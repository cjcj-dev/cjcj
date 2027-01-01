package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*
import cjcj::option.OptimizationLevel

// Non-escaping lambdas that are only called directly pass their captures as
// leading parameters instead of allocating an environment class and instance at
// every call site.
private let ccLiftDirectCaptures = true
private let ccMaxLiftedCaptures = 6

extend ArenaClosureConversionPass {
    func VisibleGenerics(fn: FuncId): Array<ChirTypeId> {
        let row = types.ReadFunction(fn)
        let outer = if (HasVisibleOwnerGenerics(row)) { Decls(types.ReadDefinition(row.owner).genericParams) }
            else { Array<ChirTypeId>() }
        return AppendArrays(outer, Decls(row.genericParams))
    }

    // A monomorphized member still points at its generic owner row (e.g. SocketCommon<NS>) while its
    // signature and body are substituted. Returns the concrete owner instantiation (receiver for
    // instance members, owner pattern bound against genericDecl's signature for statics), or
    // ARENA_INVALID_ID when the member still depends on the owner's parameters (e.g. a deserialized
    // partial instantiation Box<T>.foo<Int64>) or the instantiation cannot be recovered.
    func MonomorphizedOwnerType(row: FuncSlot): ChirTypeId {
        if (row.owner == ARENA_INVALID_ID || row.genericDecl == ARENA_INVALID_ID ||
            ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.GENERIC)) { return ARENA_INVALID_ID }
        let def = types.ReadDefinition(row.owner)
        let pattern = if (def.kind == 3) { def.extendedType } else { def.typeId }
        if (def.genericParams.len == 0 || pattern == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
        let params = Args(row.signature)
        var candidate = ARENA_INVALID_ID
        if (!ArenaHasAttr((row.attrBits, row.attrHigh), Attribute.STATIC) && params.size > 1) {
            candidate = WithMode(StripRefs(params[0]), 0)
        } else {
            let bindings = HashMap<ChirTypeId, ChirTypeId>()
            BindPattern(types.ReadFunction(row.genericDecl).signature, row.signature, bindings)
            for (param in Decls(def.genericParams)) {
                if (!bindings.contains(param)) { return ARENA_INVALID_ID }
            }
            candidate = Substitute(pattern, bindings)
        }
        if (candidate == ARENA_INVALID_ID || HasGenerics(candidate)) { return ARENA_INVALID_ID }
        let expected = types.ReadType(pattern)
        let actual = types.ReadType(candidate)
        return if (actual.kind == expected.kind && actual.defId == expected.defId) { candidate } else { ARENA_INVALID_ID }
    }

    func HasVisibleOwnerGenerics(row: FuncSlot): Bool {
        row.owner != ARENA_INVALID_ID && MonomorphizedOwnerType(row) == ARENA_INVALID_ID
    }

    private func LambdaGenerics(body: ChirFuncArena, lambda: ExprId): Array<ChirTypeId> {
        let owner = body.FunctionId()
        let scopes = ArrayList<Array<ChirTypeId>>()
        var inCFunc = !IsCJFunction(types.ReadFunction(owner).signature)
        var current = lambda
        while (current != ARENA_INVALID_ID) {
            if (ArenaKind(body, current) == ExprKind.LAMBDA) {
                let payload = ArenaLambdaPayload(body, body.Payload(current))
                scopes.add(Ids(body, payload.generics.span))
                // A lifted C function has no type arguments from its enclosing CJ function.
                if (!IsCJFunction(payload.signature)) {
                    inCFunc = true
                    break
                }
            }
            let block = body.ReadLink(current).parent
            current = body.ReadGroup(body.ReadBlock(block).group).ownerExpr
        }
        let args = ArrayList<ChirTypeId>()
        if (!inCFunc) { args.add(all: VisibleGenerics(owner)) }
        for (i in 0..scopes.size) { args.add(all: scopes[scopes.size - 1 - i]) }
        let outside = HostClass(owner)
        if (!inCFunc && outside != ARENA_INVALID_ID) {
            let parent = types.ReadDefinition(types.ReadType(outside).defId)
            if (parent.isInterface || ArenaHasAttr((parent.attrBits, parent.attrHigh), Attribute.VIRTUAL) ||
                ArenaHasAttr((parent.attrBits, parent.attrHigh), Attribute.ABSTRACT)) {
                args.add(MakeType(ccThisKind, []), at: 0)
            }
        }
        return args.toArray()
    }

    private func HostClass(fn: FuncId): ChirTypeId {
        let row = types.ReadFunction(fn)
        if (row.owner == ARENA_INVALID_ID) { return ARENA_INVALID_ID }
        let def = types.ReadDefinition(row.owner)
        let concrete = MonomorphizedOwnerType(row)
        let ty = if (concrete != ARENA_INVALID_ID) { concrete } else if (def.kind == 3) { def.extendedType }
            else { def.typeId }
        return if (ty != ARENA_INVALID_ID && types.ReadType(ty).kind == ccClassKind) { ty }
            else { ARENA_INVALID_ID }
    }

    func ImplClass(name: String, sig: ChirTypeId, visible: Array<ChirTypeId>, host: FuncId): (DefId, HashMap<ChirTypeId, ChirTypeId>) {
        let params = Array<ChirTypeId>(visible.size, { i =>
            let row = types.ReadType(visible[i])
            let source = if (row.kind == ccThisKind) { "This" } else { Name(UInt32(row.auxBits)) }
            NewGeneric(name + "_" + i.toString(), source)
        })
        let mapping = GenericMap(visible, params)
        for (i in 0..params.size) {
            let generic = visible[i]
            let row = types.ReadType(generic)
            let bounds = if (row.kind == ccThisKind) {
                [Ref(Substitute(HostClass(host), mapping))]
            } else {
                Array<ChirTypeId>(Int64(row.auxLen), { j => Substitute(types.TypeAuxiliary(generic, UInt32(j)), mapping) })
            }
            if (bounds.size != 0) { types.SetTypeAuxiliary(params[i], bounds) }
        }
        let parent = BaseType(Base(sig), Substitute(WithMode(sig, 0), mapping))
        return (AddClass(name, params, parent, ClosureClassKind.ENV_IMPL), mapping)
    }

    func DirectCall(kind: ExprKind): Bool { kind == ExprKind.APPLY || kind == ExprKind.TRY_APPLY }

    func Dispatch(kind: ExprKind): Bool {
        kind == ExprKind.INVOKE || kind == ExprKind.TRY_INVOKE ||
            kind == ExprKind.INVOKESTATIC || kind == ExprKind.TRY_INVOKESTATIC
    }

    func IsDirectOperand(body: ChirFuncArena, expr: ExprId, index: UInt32): Bool {
        let kind = ArenaKind(body, expr)
        return index == 0 && (DirectCall(kind) || Dispatch(kind))
    }

    private func LambdaEscapes(body: ChirFuncArena, value: ValId, scope!: Option<HashSet<GroupId>> = None): Bool {
        for (user in Users(body, value)) {
            if (ArenaKind(body, user) == ExprKind.GET_INSTANTIATE_VALUE) {
                if (LambdaEscapes(body, body.ReadExpr(user).result, scope: scope)) { return true }
                continue
            }
            if (ArenaKind(body, user) == ExprKind.DEBUGEXPR) { continue }
            if (let Some(groups) <- scope) {
                let block = body.ReadLink(user).parent
                if (!groups.contains(body.ReadBlock(block).group)) { continue }
            }
            for (i in 0..body.FirstSuccessor(user)) {
                if (body.Operand(user, i) == value && !IsDirectOperand(body, user, i)) { return true }
            }
        }
        return false
    }

    func HasModalType(ty: ChirTypeId): Bool {
        if (ty == ARENA_INVALID_ID) { return false }
        let row = types.ReadType(ty)
        if (row.modal != 0) { return true }
        // A previous lambda may already have rewritten this capture to its shared box.
        if (row.kind == ccClassKind && Int64(row.defId) < defFlags.size &&
            (defFlags[Int64(row.defId)] & ccDefFlagModalBox) != 0) { return true }
        for (i in 0..row.argLen) {
            if (HasModalType(types.TypeArgument(ty, i))) { return true }
        }
        return false
    }

    private func OnlyDirectCallUses(body: ChirFuncArena, value: ValId): Bool {
        if (IsReturnSlot(body, value)) { return false }
        for (user in Users(body, value)) {
            let kind = ArenaKind(body, user)
            if (kind == ExprKind.DEBUGEXPR) { continue }
            if (kind == ExprKind.GET_INSTANTIATE_VALUE) {
                if (body.FirstSuccessor(user) != 1 || body.Operand(user, 0) != value) { return false }
                if (!OnlyDirectCallUses(body, body.ReadExpr(user).result)) { return false }
                continue
            }
            if (!DirectCall(kind) || Word(body, user, 2) != 0) { return false }
            if (body.FirstSuccessor(user) == 0 || body.Operand(user, 0) != value) { return false }
            for (i in 1u32..body.FirstSuccessor(user)) {
                if (body.Operand(user, i) == value) { return false }
            }
        }
        return true
    }

    private func CanLiftDirectCaptures(source: ChirFuncArena, value: ValId, sig: ChirTypeId,
        captures: Array<ValId>, defaults: HashMap<ValId, ArrayList<ValId>>, payload: Array<UInt64>): Bool {
        if (!ccLiftDirectCaptures || captures.isEmpty() || captures.size > ccMaxLiftedCaptures) { return false }
        if (opts.enableCompileDebug) { return false }
        match (opts.optimizationLevel) {
            case OptimizationLevel.O0 => return false
            case _ => ()
        }
        if (defaults.contains(value) || payload[5] != UInt64(ARENA_INVALID_ID)) { return false }
        if (HasModalType(sig)) { return false }
        for (capture in captures) {
            let ty = ValueType(source, capture)
            if (ty == ARENA_INVALID_ID || HasModalType(ty)) { return false }
        }
        return OnlyDirectCallUses(source, value)
    }

    func LiftLambda(source: ChirFuncArena, lambda: ExprId,
        defaults: HashMap<ValId, ArrayList<ValId>>, imported: Bool): Unit {
        let value = source.ReadExpr(lambda).result
        let payload = Words(source, lambda)
        let sig = UInt32(payload[0])
        let cfunc = !IsCJFunction(sig)
        let group = source.IdAt(source.OwnedGroups(lambda), 0)
        let groups = ArrayList<GroupId>()
        let rawCaptures = CollectCaptures(source, group, value, groups)
        ArenaRequire(!cfunc || rawCaptures.size == 0, "CFunc lambda cannot capture local values")
        // A copyable @local? var is boxed with a non-modal reference.
        let liftCaptures = !cfunc && CanLiftDirectCaptures(source, value, sig, rawCaptures, defaults, payload)
        let captures = rawCaptures.map({ capture => BoxMutableCapture(source, capture) })
        let inLambda = HashSet<GroupId>()
        for (child in groups) { inLambda.add(child) }
        let hasEnv = (!liftCaptures && captures.size != 0) ||
            (!cfunc && LambdaEscapes(source, value, scope: Some(inLambda)))
        let requiresClass = !cfunc && (hasEnv || LambdaEscapes(source, value))
        let rawName = Name(UInt32(payload[1]))
        let count = lambdaNames.get(rawName) ?? 0
        lambdaNames[rawName] = count + 1
        let name = if (count == 0) { rawName } else { rawName + "$" + count.toString() }
        let originalGenerics = Ids(source, ArenaSpan.Unpack(payload[4]))
        let visible = if (cfunc) { originalGenerics } else { LambdaGenerics(source, lambda) }
        let (def, mapping) = if (requiresClass) {
            ImplClass(Mangled(rawName, "$Cl") + "$" + count.toString(), sig, visible, source.FunctionId())
        } else { (ARENA_INVALID_ID, HashMap<ChirTypeId, ChirTypeId>()) }
        if (!requiresClass && visible.size != 0 && types.ReadType(visible[0]).kind == ccThisKind) {
            let generic = NewGeneric(name + "_This", "This")
            types.SetTypeAuxiliary(generic, [Ref(HostClass(source.FunctionId()))])
            mapping[visible[0]] = generic
        }
        let classTy = if (requiresClass) { types.ReadDefinition(def).typeId } else { ARENA_INVALID_ID }
        let envRef = if (hasEnv) { Ref(classTy) } else { ARENA_INVALID_ID }
        let oldArgs = Args(sig)
        let argTypes = oldArgs[0..oldArgs.size - 1].map({ ty => Substitute(ty, mapping) })
        let ret = Substitute(oldArgs[oldArgs.size - 1], mapping)
        let capTypes = if (liftCaptures) {
            captures.map({ capture => Substitute(ValueType(source, capture), mapping) })
        } else { Array<ChirTypeId>() }
        let lifted = if (cfunc) { sig }
            else if (hasEnv) { FunctionType(AppendArrays([envRef], argTypes), ret) }
            else if (liftCaptures) { FunctionType(AppendArrays(capTypes, argTypes), ret) }
            else { FunctionType(argTypes, ret) }
        let generics = visible.map({ ty => mapping.get(ty) ?? ty })
        let attrs = ArrayList<Attribute>([Attribute.COMPILER_ADD, Attribute.NO_REFLECT_INFO, Attribute.INTERNAL])
        if (generics.size != 0) { attrs.add(Attribute.GENERIC) }
        if ((payload[3] & 2) != 0) { attrs.add(Attribute.CONST) }
        let groupValue = source.ReadGroup(group).value
        if (ArenaHasAttr(source.ValueAttributes(groupValue), Attribute.NO_INLINE)) { attrs.add(Attribute.NO_INLINE) }
        let loc = types.EncodeFunctionLocation(source.DecodeLocation(source.ReadExpr(lambda).packedLoc))
        let fn = NewFunction(name, UInt32(payload[2]), lifted, attrs.toArray(), generics: generics, lambda: true, loc: loc)
        var extra = pkg.wireMetadata.funcs[fn]
        extra.originalName = UInt32(payload[2])
        extra.originalSig = sig
        extra.originalGenerics = types.StoreDeclarationIds(originalGenerics)
        if (payload[5] != UInt64(ARENA_INVALID_ID)) { liftedDefaultHelpers.add(fn) }
        pkg.wireMetadata.funcs[fn] = extra
        let (target, root, entry) = NewBody(fn)
        let substitutions = HashMap<ValId, ValId>()
        let selfEnv = if (hasEnv) { source.CreateValue(ARENA_LOCAL, Ref(ClassType(def, visible))) } else { ARENA_INVALID_ID }
        if (hasEnv) {
            let env = target.CreateValue(ARENA_PARAMETER, envRef, meta: 0)
            target.SetGroupParameters(root, [env])
            substitutions[selfEnv] = env
            let envName = types.strings.Intern("$env")
            target.SetValueMetadata(env, envRef, 0, 0, sourceName: envName)
            Insert(target, entry, ARENA_INVALID_ID, ExprKind.DEBUGEXPR, [env], ty: unit, payload: [UInt64(envName)])
            for (i in 0..captures.size) {
                let capture = captures[i]
                let ty = Substitute(ValueType(source, capture), mapping)
                AddMember(def, CaptureName(source, capture, i), ty)
                let field = Insert(target, entry, ARENA_INVALID_ID, ExprKind.GET_ELEMENT_REF, [env],
                    ty: Ref(ty), payload: [UInt64(i)])
                substitutions[capture] = Insert(target, entry, ARENA_INVALID_ID, ExprKind.LOAD, [field], ty: ty)
            }
        } else if (liftCaptures) {
            let capParams = Array<ValId>(captures.size, { i =>
                let capParam = target.CreateValue(ARENA_PARAMETER, capTypes[i], meta: UInt32(i))
                substitutions[captures[i]] = capParam
                let capName = types.strings.Intern(CaptureName(source, captures[i], i))
                target.SetValueMetadata(capParam, capTypes[i], 0, 0, sourceName: capName)
                capParam
            })
            target.SetGroupParameters(root, capParams)
        }
        let fnRef = FuncRef(source, fn)
        RewriteLambdaUses(source, value, sig, fnRef, def, visible, captures, selfEnv, inLambda, [], liftCaptures)
        if (let Some(params) <- defaults.get(value)) {
            for (param in params) { source.SetParameterDefaultValue(param, fnRef) }
        }
        let typeMap = CloneTypes(source, groups, mapping)
        ChirArenaClone.CloneGroupInto(source, group, target, entry, substitutions, typeMap: Some(typeMap))
        let original = source.ReadGroup(group)
        UpdateFunctionDefaults(target, root, oldHost: source.FunctionId(),
            oldParams: Ids(source, ArenaSpan(start: original.paramStart, len: original.paramLen)))
        pkg.AddFunctionBody(fn, target)
        // A direct-call lambda can allocate a nested closure's environment even
        // when it needs no class of its own. Drop both with the imported body.
        if (imported) {
            result.uselessLambdas.add(fn)
            if (requiresClass) { result.uselessClasses.add(def) }
        }
        if (requiresClass) {
            // The lambda identifier is not unique across packages when this body is a
            // package-local instantiation of an imported generic (e.g. a devirtualized
            // `$devirt$` clone): every package numbers its copies `$1`, `$2`, ... while
            // binding different type arguments. Multi-CGU codegen (--apc > 1) also
            // promotes cross-CGU internal vtable methods to external linkage within a
            // package. Qualify non-imported wrapper symbols with the owning package tag
            // and keep them internal so they neither merge across packages (ODR clash)
            // nor collide as duplicate symbols when promoted across CGUs.
            let wrapperLinkage = if (imported) { Linkage.LINKONCE_ODR } else { Linkage.INTERNAL }
            let wrapperName = if (imported) { name } else { name + "$P" + PackageSymbolTag() }
            MakeOverrides(def, fn, Substitute(sig, mapping), generics, hasEnv,
                ARENA_INVALID_ID, wrapperName, wrapperLinkage: wrapperLinkage)
        }
        EraseLambdaBody(source, lambda, groups)
    }

    func ParameterDefaults(body: ChirFuncArena): HashMap<ValId, ArrayList<ValId>> {
        let parameters = HashMap<ValId, ArrayList<ValId>>()
        for (i in 0..body.ValueCount()) {
            let value = body.ValueIdAt(i)
            if (ArenaValueTag(value) != ARENA_PARAMETER) { continue }
            let helper = body.ParameterDefaultValue(value)
            if (helper == ARENA_INVALID_ID) { continue }
            let users = parameters.get(helper) ?? ArrayList<ValId>()
            users.add(value)
            parameters[helper] = users
        }
        return parameters
    }

    private func CloneTypes(body: ChirFuncArena, groups: ArrayList<GroupId>,
        substitutions: HashMap<ChirTypeId, ChirTypeId>): HashMap<ChirTypeId, ChirTypeId> {
        let mapping = HashMap<ChirTypeId, ChirTypeId>()
        if (substitutions.isEmpty()) { return mapping }
        let record = { ty: ChirTypeId =>
            if (ty != ARENA_INVALID_ID && !mapping.contains(ty)) { mapping[ty] = Substitute(ty, substitutions) }
        }
        let valueType = { value: ValId =>
            if (value != ARENA_INVALID_ID) { record(ValueType(body, value)) }
        }
        let annotations = { span: ArenaSpan =>
            for (i in 0..span.len) {
                let row = body.ReadAnnotation(span, i)
                if (row.present && row.kind == CHIRFB_ANNOTATION_OVERRIDE_SRC_FUNC_TYPE) { record(UInt32(row.bits)) }
            }
        }
        for (group in groups) {
            let row = body.ReadGroup(group)
            valueType(row.returnValue)
            for (param in Ids(body, ArenaSpan(start: row.paramStart, len: row.paramLen))) {
                valueType(param)
                valueType(body.ParameterDefaultValue(param))
                annotations(body.ValueAnnotations(param))
            }
            for (block in Blocks(body, group)) {
                annotations(body.ValueAnnotations(body.ReadBlock(block).value))
                for (ty in Ids(body, body.CatchTypes(block))) { record(ty) }
            }
            for (expr in Expressions(body, group)) {
                let result = body.ReadExpr(expr).result
                valueType(result)
                if (result != ARENA_INVALID_ID) { annotations(body.ValueAnnotations(result)) }
                annotations(body.ExprAnnotations(expr))
                for (i in 0..body.FirstSuccessor(expr)) { valueType(body.Operand(expr, i)) }
                let kind = ArenaKind(body, expr)
                match (ArenaOpcodePayload(kind)) {
                    case ArenaPayloadFormat.Type => record(ArenaPayloadType(body, expr))
                    case ArenaPayloadFormat.Apply | ArenaPayloadFormat.Dispatch | ArenaPayloadFormat.Intrinsic |
                        ArenaPayloadFormat.Instantiation =>
                        for (ty in Ids(body, ArenaSpan.Unpack(Word(body, expr, 0)))) { record(ty) }
                        if (DirectCall(kind) || Dispatch(kind)) { SubstituteCallThisType(body, expr, substitutions) }
                    case _ => ()
                }
            }
        }
        return mapping
    }

    func UpdateFunctionDefaults(body: ChirFuncArena, group: GroupId, oldHost!: FuncId = ARENA_INVALID_ID,
        oldParams!: Array<ValId> = []): Unit {
        let row = body.ReadGroup(group)
        let params = Ids(body, ArenaSpan(start: row.paramStart, len: row.paramLen))
        var fn = types.ReadFunction(body.FunctionId())
        let helpers = params.map({ param => body.ParameterDefault(param) })
        fn.defaultHelpers = types.StoreDeclarationIds(helpers)
        types.SetFunction(body.FunctionId(), fn)
        let offset = params.size - oldParams.size
        for (i in 0..params.size) {
            let oldParam = if (i >= offset) { oldParams[i - offset] } else { ARENA_INVALID_ID }
            if (oldParam != ARENA_INVALID_ID) {
                let key = (UInt64(oldHost) << 32) | UInt64(oldParam)
                if (let Some(metadata) <- pkg.wireMetadata.params.get(key)) {
                    pkg.wireMetadata.params[(UInt64(body.FunctionId()) << 32) | UInt64(params[i])] = metadata
                }
                if (let Some(existing) <- existingDefaultHosts.get(key)) {
                    for (helper in existing) { SetDefaultHelperHost(helper, body.FunctionId(), params[i]) }
                }
            }
            let helper = helpers[i]
            if (liftedDefaultHelpers.contains(helper)) { SetDefaultHelperHost(helper, body.FunctionId(), params[i]) }
        }
    }

    private func SetDefaultHelperHost(helper: FuncId, host: FuncId, param: ValId): Unit {
        var extra = pkg.wireMetadata.funcs[helper]
        extra.hostFunc = host
        extra.hostParam = param
        pkg.wireMetadata.funcs[helper] = extra
    }

    private func CaptureName(body: ChirFuncArena, value: ValId, index: Int64): String {
        let (name, source) = body.ValueNames(value)
        if (!Name(source).isEmpty()) { return Name(source) }
        let def = body.ReadValue(value).defExpr
        if (def != ARENA_INVALID_ID && ArenaKind(body, def) == ExprKind.LOAD) {
            let sourceName = Name(body.ValueNames(body.Operand(def, 0))[1])
            if (!sourceName.isEmpty()) { return sourceName }
        }
        return if (Name(name).isEmpty()) { "$" + index.toString() } else { Name(name) }
    }

    func InstantiateTail(params: Array<ChirTypeId>, args: Array<ChirTypeId>): Array<ChirTypeId> {
        let count = min(params.size, args.size)
        return AppendArrays(params[0..params.size - count], args[args.size - count..args.size])
    }
}
