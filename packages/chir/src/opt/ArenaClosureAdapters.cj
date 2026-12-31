package cjcj::chir.opt

import cjcj::chir.*
import std.collection.*
import cjcj::utils.{OverflowStrategy, OverflowStrategyIndex}

extend ArenaClosureConversionPass {
    func IsReferenceABI(ty: ChirTypeId): Bool {
        let row = types.ReadType(ty)
        return row.kind == ccRefKind || row.kind == ccGenericKind || IsCJFunction(ty)
    }

    func BoxRef(ty: ChirTypeId): ChirTypeId {
        if (types.ReadType(ty).kind == ccRefKind) { ty } else { Ref(MakeType(ccBoxKind, [ty])) }
    }

    func ConvertABIValue(body: ChirFuncArena, block: BlockId, before: ExprId, value: ValId,
        expected: ChirTypeId): ValId {
        let actual = ValueType(body, value)
        if (actual == expected) { return value }
        let actualRow = types.ReadType(actual)
        let expectedRow = types.ReadType(expected)
        let kind = if (expectedRow.kind == ccGenericKind) { ExprKind.CAST_TO_GENERIC }
            else if (actualRow.kind == ccGenericKind) { ExprKind.CAST_TO_CONCRETE }
            else if (expectedRow.kind == ccRefKind && types.ReadType(types.TypeArgument(expected, 0)).kind == ccBoxKind) { ExprKind.BOX }
            else if (actualRow.kind == ccRefKind && types.ReadType(types.TypeArgument(actual, 0)).kind == ccBoxKind) { ExprKind.UNBOX_TO_VALUE }
            else { ExprKind.CLASS_STATIC_CAST }
        return Insert(body, block, before, kind, [value], ty: expected)
    }

    private func CreateMethodBody(method: FuncId): (ChirFuncArena, BlockId, Array<ValId>, ChirTypeId, ValId) {
        let (body, root, entry) = NewBody(method)
        let args = Args(types.ReadFunction(method).signature)
        let ret = args[args.size - 1]
        let params = Array<ValId>(args.size - 1, { i => body.CreateValue(ARENA_PARAMETER, args[i], meta: UInt32(i)) })
        let slot = Insert(body, entry, ARENA_INVALID_ID, ExprKind.ALLOCATE, [], ty: Ref(ret),
            payload: [UInt64(ret)], valueMeta: 1u32)
        body.SetGroupParameters(root, params, returnValue: slot)
        return (body, entry, params, ret, slot)
    }

    private func Return(body: ChirFuncArena, entry: BlockId, value: ValId, slot: ValId): Unit {
        Insert(body, entry, ARENA_INVALID_ID, ExprKind.STORE, [value, slot])
        Insert(body, entry, ARENA_INVALID_ID, ExprKind.EXIT, [])
        pkg.AddFunctionBody(body.FunctionId(), body)
    }

    func MakeOverrides(def: DefId, target: FuncId, sig: ChirTypeId, inst: Array<ChirTypeId>, hasEnv: Bool,
        thisType: ChirTypeId, name: String, wrapperLinkage!: Linkage): Unit {
        let source = types.ReadFunction(target)
        let attrs = ArrayList<Attribute>([Attribute.COMPILER_ADD, Attribute.NO_REFLECT_INFO, Attribute.INTERNAL,
            Attribute.PUBLIC, Attribute.NO_DEBUG_INFO])
        if (ArenaHasAttr((source.attrBits, source.attrHigh), Attribute.CONST)) { attrs.add(Attribute.CONST) }
        let data = Args(sig)
        let params = data[0..data.size - 1]
        let ret = data[data.size - 1]
        let env = Ref(types.ReadDefinition(def).typeId)
        let prefix = Mangled(name, "_CC")
        let genericParams = params.map({ ty => if (IsReferenceABI(ty)) { ty } else { BoxRef(ty) } })
        let genericRet = if (types.ReadType(ret).kind == ccGenericKind) { ret } else { BoxRef(ret) }
        let generic = NewFunction(prefix + "$g", types.strings.Intern(ccGenericMethod),
            FunctionType(AppendArrays([env], genericParams), genericRet), attrs.toArray(), owner: def,
            linkage: Some(wrapperLinkage))
        Forward(generic, target, params, ret, inst, hasEnv, thisType)
        if (!HasGenerics(sig)) {
            let specialized = NewFunction(prefix + "$i", types.strings.Intern(ccInstMethod),
                FunctionType(AppendArrays([env], params), ret), attrs.toArray(), owner: def,
                linkage: Some(wrapperLinkage))
            Forward(specialized, target, params, ret, inst, hasEnv, thisType)
        }
    }

    private func Forward(method: FuncId, target: FuncId, argTypes: Array<ChirTypeId>, resultType: ChirTypeId,
        inst: Array<ChirTypeId>, hasEnv: Bool, thisType: ChirTypeId): Unit {
        let (body, entry, params, ret, slot) = CreateMethodBody(method)
        let callee = FuncRef(body, target)
        let args = Array<ValId>(argTypes.size, { i =>
            ConvertABIValue(body, entry, ARENA_INVALID_ID, params[i + 1], argTypes[i])
        })
        let operands = AppendArrays(if (hasEnv) { [callee, params[0]] } else { [callee] }, args)
        let called = Insert(body, entry, ARENA_INVALID_ID, ExprKind.APPLY, operands, ty: resultType,
            payload: [body.StoreIds(inst).Pack(), UInt64(thisType), 0u64])
        let result = ConvertABIValue(body, entry, ARENA_INVALID_ID, called, ret)
        Return(body, entry, result, slot)
    }

    func Adapt(body: ChirFuncArena, block: BlockId, before: ExprId, input: ValId, needed: ChirTypeId): ValId {
        let actual = ValueType(body, input)
        if (actual == needed) { return input }
        if (!IsClosureClass(actual) || !IsClosureClass(needed)) { return input }
        let wanted = StripRefs(needed)
        let have = StripRefs(actual)
        let boxed = if (IsSpecializedBase(wanted) && !CanDirectCastSpecializedClosure(have, wanted)) {
            WrapSpecializedBase(body, block, before, input, wanted)
        } else { input }
        if (ValueType(body, boxed) == needed) { return boxed }
        return Insert(body, block, before, ExprKind.CLASS_STATIC_CAST, [boxed], ty: needed)
    }

    private func InheritsClosureBase(derived: ChirTypeId, base: DefId): Bool {
        var current = derived
        while (IsClosureClass(current)) {
            if (types.ReadType(current).defId == base) { return true }
            current = Parent(current)
        }
        return false
    }

    // Mirrors C++ CHIR/Transformation/ClosureConversion.cpp:705-707,2880-2890:
    // Only wrap $Cg-only closures (or ABI-incompatible specialized bases) in $Cw.
    // Preserving the original closure object across variance upcasts keeps its runtime
    // TypeInfo intact for `is` checks while reusing the ABI-identical inline $i slot.
    func CanDirectCastSpecializedClosure(derived: ChirTypeId, wantedBase: ChirTypeId): Bool {
        let wantedDefId = types.ReadType(wantedBase).defId
        if (InheritsClosureBase(derived, wantedDefId)) { return true }
        let wantedModal = types.ReadType(wantedBase).modal
        if (types.ReadType(derived).modal != wantedModal) { return false }
        var current = derived
        var haveSpec = ARENA_INVALID_ID
        while (IsClosureClass(current)) {
            if (IsSpecializedBase(current)) {
                haveSpec = current
                break
            }
            current = Parent(current)
        }
        if (haveSpec == ARENA_INVALID_ID || types.ReadType(haveSpec).modal != wantedModal) { return false }
        let haveDef = types.ReadDefinition(types.ReadType(haveSpec).defId)
        let wantedDef = types.ReadDefinition(wantedDefId)
        if (haveDef.methods.len == 0 || wantedDef.methods.len == 0) { return false }
        let haveSig = Args(types.ReadFunction(types.DeclarationIdAt(haveDef.methods, 0)).signature)
        let wantedSig = Args(types.ReadFunction(types.DeclarationIdAt(wantedDef.methods, 0)).signature)
        if (haveSig.size != wantedSig.size || haveSig.size < 1) { return false }
        for (i in 1..haveSig.size) {
            if (!SamePhysicalClosureSlotABI(haveSig[i], wantedSig[i])) { return false }
        }
        return true
    }

    private func SamePhysicalClosureSlotABI(a: ChirTypeId, b: ChirTypeId): Bool {
        if (a == b) { return true }
        let rowA = types.ReadType(a)
        let rowB = types.ReadType(b)
        if (rowA.kind == ccRefKind && rowB.kind == ccRefKind) {
            // Nested specialized functions are called through their own inline slot.
            if (IsSpecializedBase(a) && IsSpecializedBase(b)) {
                return CanDirectCastSpecializedClosure(StripRefs(a), StripRefs(b))
            }
            return true
        }
        let tupleKind = UInt8(TypeKindIndex(TypeKind.TYPE_TUPLE))
        if (rowA.kind == tupleKind && rowB.kind == tupleKind && rowA.argLen == rowB.argLen) {
            for (i in 0..rowA.argLen) {
                if (!SamePhysicalClosureSlotABI(types.TypeArgument(a, i), types.TypeArgument(b, i))) { return false }
            }
            return true
        }
        return false
    }

    func WrapSpecializedBase(body: ChirFuncArena, block: BlockId, before: ExprId, input: ValId,
        base: ChirTypeId): ValId {
        let adapter = Adapter(base)
        let have = StripRefs(ValueType(body, input))
        let mode = types.ReadType(have).modal
        if (mode == 0 && types.ReadType(base).modal == 0 && IsGenericBase(have)) {
            if (let Some(factory) <- adapterFactories.get(adapter)) {
                let expectedParam = types.TypeArgument(types.ReadFunction(factory).signature, 0)
                let arg = if (ValueType(body, input) == expectedParam) { input } else {
                    Insert(body, block, before, ExprKind.CLASS_STATIC_CAST, [input], ty: expectedParam)
                }
                return Insert(body, block, before, ExprKind.APPLY, [FuncRef(body, factory), arg],
                    ty: Ref(base), payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
            }
        }
        return PopulateEnv(body, block, before, ClassType(adapter, [], mode: mode), [input])
    }

    private func Adapter(specialized: ChirTypeId): DefId {
        let def = types.ReadDefinition(types.ReadType(specialized).defId)
        let name = "$Cw" + Name(def.name)
        if (let Some(existing) <- classes.get(name)) { return existing }
        let parent = Parent(def.typeId)
        let adapter = AddClass(name, [], def.typeId, ClosureClassKind.ADAPTER)
        AddMember(adapter, "v", Ref(parent))
        let parentDef = types.ReadDefinition(types.ReadType(parent).defId)
        let parentMethod = types.DeclarationIdAt(parentDef.methods, 0)
        let data = Args(types.ReadFunction(types.DeclarationIdAt(def.methods, 0)).signature)
        let params = data[1..data.size - 1]
        let ret = data[data.size - 1]
        let self = Ref(types.ReadDefinition(adapter).typeId)
        let attrs = [Attribute.COMPILER_ADD, Attribute.NO_REFLECT_INFO, Attribute.INTERNAL, Attribute.PUBLIC, Attribute.NO_DEBUG_INFO]
        let genericParams = params.map({ ty => if (IsReferenceABI(ty)) { ty } else { BoxRef(ty) } })
        let genericRet = if (types.ReadType(ret).kind == ccGenericKind) { ret } else { BoxRef(ret) }
        let generic = NewFunction("_CC" + name + "$g", types.strings.Intern(ccGenericMethod),
            FunctionType(AppendArrays([self], genericParams), genericRet), attrs, owner: adapter,
            linkage: Some(Linkage.LINKONCE_ODR))
        let (body, entry, values, returnType, slot) = CreateMethodBody(generic)
        let field = Insert(body, entry, ARENA_INVALID_ID, ExprKind.GET_ELEMENT_REF, [values[0]],
            ty: Ref(Ref(parent)), payload: [0u64])
        let target = Insert(body, entry, ARENA_INVALID_ID, ExprKind.LOAD, [field], ty: Ref(parent))
        let invoked = Insert(body, entry, ARENA_INVALID_ID, ExprKind.INVOKE,
            AppendArrays([FuncRef(body, parentMethod), target], values[1..values.size]), ty: returnType,
            payload: [0u64, UInt64(parent), UInt64(OverflowStrategyIndex(OverflowStrategy.NA)), 1u64, 0u64])
        Return(body, entry, invoked, slot)
        let method = NewFunction("_CC" + name + "$i", types.strings.Intern(ccInstMethod),
            FunctionType(AppendArrays([self], params), ret), attrs, owner: adapter,
            linkage: Some(Linkage.LINKONCE_ODR))
        let (directBody, directEntry, directParams, directRet, directSlot) = CreateMethodBody(method)
        let boxed = Array<ValId>(params.size, { i =>
            ConvertABIValue(directBody, directEntry, ARENA_INVALID_ID, directParams[i + 1], genericParams[i])
        })
        let called = Insert(directBody, directEntry, ARENA_INVALID_ID, ExprKind.APPLY,
            AppendArrays([FuncRef(directBody, generic), directParams[0]], boxed),
            ty: genericRet, payload: [0u64, UInt64(types.ReadDefinition(adapter).typeId), 0u64])
        let unboxed = ConvertABIValue(directBody, directEntry, ARENA_INVALID_ID, called, directRet)
        Return(directBody, directEntry, unboxed, directSlot)
        let adaptSig = FunctionType([Ref(parent)], Ref(def.typeId))
        let slowAttrs = [Attribute.COMPILER_ADD, Attribute.NO_REFLECT_INFO, Attribute.INTERNAL,
            Attribute.NO_DEBUG_INFO, Attribute.NO_INLINE]
        let slowWrap = NewFunction("_CC" + name + "$w", types.strings.Intern("_CC" + name + "$w"),
            adaptSig, slowAttrs, linkage: Some(Linkage.LINKONCE_ODR),
            closureAdapterKind: CLOSURE_ADAPTER_SLOW_WRAPPER)
        let (slowBody, slowEntry, slowParams, slowRet, slowSlot) = CreateMethodBody(slowWrap)
        let slowEnv = PopulateEnv(slowBody, slowEntry, ARENA_INVALID_ID, ClassType(adapter, []), [slowParams[0]])
        let slowCast = Insert(slowBody, slowEntry, ARENA_INVALID_ID, ExprKind.CLASS_STATIC_CAST, [slowEnv], ty: slowRet)
        Return(slowBody, slowEntry, slowCast, slowSlot)
        let fastAttrs = [Attribute.COMPILER_ADD, Attribute.NO_REFLECT_INFO, Attribute.INTERNAL,
            Attribute.NO_DEBUG_INFO]
        let fastAdapt = NewFunction("_CC" + name + "$a", types.strings.Intern("_CC" + name + "$a"),
            adaptSig, fastAttrs, linkage: Some(Linkage.LINKONCE_ODR),
            closureAdapterKind: CLOSURE_ADAPTER_FACTORY)
        let (adaptBody, adaptEntry, adaptParams, adaptRet, adaptSlot) = CreateMethodBody(fastAdapt)
        let wrapped = Insert(adaptBody, adaptEntry, ARENA_INVALID_ID, ExprKind.APPLY,
            [FuncRef(adaptBody, slowWrap), adaptParams[0]], ty: adaptRet,
            payload: [0u64, UInt64(ARENA_INVALID_ID), 0u64])
        Return(adaptBody, adaptEntry, wrapped, adaptSlot)
        adapterFactories[adapter] = fastAdapt
        return adapter
    }
}
