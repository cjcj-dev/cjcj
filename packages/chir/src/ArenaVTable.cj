package cjcj::chir

import std.collection.*
import std.sort.sort
import cjcj::basic.Linkage as BasicLinkage
import cjcj::basic.LinkageToInt as BasicLinkageIndex
import cjcj::incremental_compilation.{CompilationCache, IncreKind, VirtualWrapperDepMap}
import cjcj::utils.{CJC_ASSERT, OverflowStrategy, OverflowStrategyIndex, ProfileRecorder, TaskQueue, TaskResult}

private func ArenaFuncTypeMatch(parentFuncType: FuncType, curFuncType: FuncType): Bool {
    let parentFuncParamTypes = parentFuncType.GetParamTypes()
    let curFuncParamTypes = curFuncType.GetParamTypes()
    CJC_ASSERT(parentFuncParamTypes.size == curFuncParamTypes.size)
    var idx: Int64 = 0
    while (idx < parentFuncParamTypes.size) {
        if (!VirMethodParamTypeIsMatched(parentFuncParamTypes[idx], curFuncParamTypes[idx])) {
            return false
        }
        idx++
    }
    return VirMethodReturnTypeIsMatched(parentFuncType.GetReturnType(), curFuncType.GetReturnType())
}

private func ArenaNeedsVirtualWrapper(parentFuncInfo: VirtualMethodInfo, virtualFunc: Function, selfTy: Type,
    builder: CHIRBuilder): Bool {
    if (!selfTy.IsClassOrArray() && !virtualFunc.TestAttr(Attribute.STATIC)) {
        return true
    }
    let funcParentType = virtualFunc.GetParentCustomTypeDef().getOrThrow().GetType().getOrThrow()
    if (funcParentType != selfTy && funcParentType.IsGenericRelated() &&
        !funcParentType.IsEqualOrSubTypeOf(parentFuncInfo.GetInstParentType(), builder)) {
        return true
    }
    let parentFuncType = parentFuncInfo.GetOriginalFuncType()
    return !ArenaFuncTypeMatch(parentFuncType, virtualFunc.GetFuncType().getOrThrow())
}

private class ArenaWrapperGenericTable {
    let funcGenericTypeParams = ArrayList<GenericType>()
    let replaceTable = HashMap<Int64, Type>()
}

public class ArenaVTable {
    private let pkg: ChirArenaPackage
    private let builder: CHIRBuilder
    private let wrappers = HashMap<String, Function>()
    private let mutWrappers = HashMap<DefId, HashMap<FuncId, ArrayList<FuncId>>>()
    private let wrappedIds = HashSet<FuncId>()
    private let newDeclarations = ArrayList<(Function, FuncId)>()

    public init(pkg: ChirArenaPackage, builder: CHIRBuilder) {
        this.pkg = pkg
        this.builder = builder
    }

    public func CreateDeclarationTables(candidateDefs: ArrayList<CustomTypeDef>, jobs: UInt64): Unit {
        try (recorder = ProfileRecorder("GenerateVTable", "CreateVTable")) {
            if (jobs == 1u64) {
                let vtableGenerator = VTableGenerator(builder)
                for (customDef in candidateDefs) {
                    vtableGenerator.GenerateVTable(customDef)
                }
            } else {
                let chunks = Int64(min(jobs, UInt64(candidateDefs.size)))
                if (chunks > 0) {
                    GenerateDeclarationChunks(candidateDefs, chunks)
                }
            }
            // Function instances are shared between definitions. Replay attribute snapshots
            // in candidate order only after all workers have finished reading them.
            for (customDef in candidateDefs) {
                if (customDef.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
                    continue
                }
                let vtable = customDef.GetDefVTable()
                for (typeVTable in vtable.GetModifiableTypeVTables()) {
                    for (info in typeVTable.GetModifiableVirtualMethods()) {
                        info.UpdateInstanceAttributeInfo()
                    }
                }
                UpdateInstanceAttr(vtable)
            }
        }
    }

    private func GenerateDeclarationChunks(defs: ArrayList<CustomTypeDef>, chunks: Int64): Unit {
        let queue = TaskQueue(chunks)
        let results = ArrayList<TaskResult<Unit>>(chunks)
        for (chunk in 0..chunks) {
            let start = defs.size * chunk / chunks
            let end = defs.size * (chunk + 1) / chunks
            results.add(queue.AddTask<Unit>({ =>
                let generator = VTableGenerator(builder)
                for (i in start..end) { generator.GenerateVTable(defs[i]) }
            }))
        }
        queue.RunAndWaitForAllTasksCompleted()
        for (result in results) { result.get() }
    }

    public func UpdateOperatorVirFunc(declarations: Package): Unit {
        let definitions = declarations.GetAllCustomTypeDef()
        let interfaces = ArrayList<ClassDef>()
        for (def in definitions) {
            if ((let Some(parent) <- (def as ClassDef)) && parent.IsInterface()) { interfaces.add(parent) }
        }
        sort(interfaces, by: { a: ClassDef, b: ClassDef =>
            let left = a.GetIdentifier()
            let right = b.GetIdentifier()
            if (left < right) { Ordering.LT } else if (left > right) { Ordering.GT } else { Ordering.EQ }
        })
        let affected = HashSet<Int64>()
        let users = HashMap<Int64, ArrayList<(CustomTypeDef, VTableInType)>>()
        for (def in definitions) {
            if (def.TestAttr(Attribute.SKIP_ANALYSIS)) { continue }
            for (table in def.GetDefVTable().GetTypeVTables()) {
                let parent = table.GetSrcParentType().getOrThrow().GetClassDef().nodeId
                let uses = users.get(parent) ?? ArrayList<(CustomTypeDef, VTableInType)>()
                if (uses.isEmpty()) { users[parent] = uses }
                uses.add((def, table))
            }
        }
        for (parent in interfaces) {
            let uses = users.get(parent.nodeId) ?? continue
            let parentType = (parent.GetType().getOrThrow() as ClassType).getOrThrow()
            let table = parent.GetDefVTable().GetExpectedTypeVTable(parentType)
            let entries = table.GetVirtualMethods()
            let indices = ArrayList<Int64>()
            for (i in 0..entries.size) { if (ArenaPossibleOverflowOperator(entries[i])) { indices.add(i) } }
            if (indices.isEmpty()) { continue }
            for ((def, target) in uses) {
                let methods = target.GetVirtualMethods()
                for (index in indices) { SplitOperator(def, target.GetSrcParentType().getOrThrow(), methods[index], index) }
                affected.add(def.nodeId)
            }
        }
        for (def in definitions) {
            if (affected.contains(def.nodeId)) { UpdateTables(def, setSourceTypes: false) }
        }
    }

    private func SplitOperator(def: CustomTypeDef, parent: ClassType, entry: VirtualMethodInfo, index: Int64): Unit {
        let strategies = [OverflowStrategy.WRAPPING, OverflowStrategy.THROWING, OverflowStrategy.SATURATING]
        let builtin = ArenaBuiltinOverflowOperator(def, entry)
        for (i in 0..strategies.size) {
            let strategy = strategies[i]
            let name = OverflowStrategyPrefix(strategy) + entry.GetMethodName()
            let target = if (builtin) {
                Some(EmitOperator((def as ExtendDef).getOrThrow(), entry.GetMethodName(), strategy,
                    ArenaOperatorOperands(entry).size == 1))
            } else { entry.GetVirtualMethod() }
            let self: Option<Type> = if (builtin) { def.GetType() } else { None }
            if (i + 1 == strategies.size) {
                def.UpdateVtableItem(parent, index, target, self, name)
            } else {
                let item = VirtualMethodInfo(FuncSigInfo(entry.GetMethodSigType(), funcName: name,
                    genericTypeParams: entry.GetGenericTypeParams()), target, entry.GetAttributeInfo(),
                    if (builtin) { target.getOrThrow().GetFuncType().getOrThrow() } else { entry.GetOriginalFuncType() },
                    self ?? entry.GetInstParentType(), entry.GetMethodInstRetType())
                def.AddVtableItem(parent, item)
            }
        }
    }

    private func EmitOperator(owner: ExtendDef, name: String, strategy: OverflowStrategy, binary: Bool): Function {
        let ty = (owner.GetExtendedType().getOrThrow() as BuiltinType).getOrThrow()
        let symbol = GenerateOverflowOperatorFuncMangleName(name, strategy, binary, ty)
        if (let Some(existing) <- wrappers.get(symbol)) { return existing }
        let args = ArrayList<Type>(if (binary) { [ty, ty] } else { [ty] })
        let signature = builder.context.GetFuncTy(args, ty)
        let fn = builder.CreateFunction(signature, symbol, srcCodeIdentifier: OverflowStrategyPrefix(strategy) + name,
            packageName: owner.GetPackageName())
        fn.EnableAttr(Attribute.NO_REFLECT_INFO)
        fn.EnableAttr(Attribute.NO_DEBUG_INFO)
        fn.EnableAttr(Attribute.COMPILER_ADD)
        fn.EnableAttr(Attribute.OPERATOR)
        fn.EnableAttr(Attribute.VIRTUAL)
        fn.EnableAttr(Attribute.FINAL)
        fn.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        let id = RegisterDeclaration(owner, fn, true)
        owner.AddMethod(fn)
        let types = pkg.typeArena
        let (body, entry, params) = ArenaCreateFunctionBody(pkg, id)
        let storage = AllocateReturn(body, entry, params, ty)
        let value = body.CreateValue(ARENA_LOCAL, types.ImportType(ty))
        body.AppendExpr(entry, if (binary) { ArenaOperatorKind(name) } else { ExprKind.NEG }, params, result: value,
            payload: [UInt64(OverflowStrategyIndex(strategy))])
        body.AppendExpr(entry, ExprKind.STORE, [value, storage])
        body.AppendExpr(entry, ExprKind.EXIT, [])
        pkg.AddFunctionBody(id, body)
        wrappers[symbol] = fn
        return fn
    }

    // The declaration phase computes inherited tables on the shells. Wrapper
    // generation updates those tables and emits their bodies directly in the arena.
    public func CreateWrapperBodies(definitions: ArrayList<CustomTypeDef>, targetIsWin!: Bool = false,
        incrementalKind!: IncreKind = IncreKind.INVALID, cache!: CompilationCache = CompilationCache(),
        currentWrappers!: VirtualWrapperDepMap = VirtualWrapperDepMap(),
        deletedWrappers!: VirtualWrapperDepMap = VirtualWrapperDepMap(), jobs!: Int64 = 1): Unit {
        currentWrappers.clear()
        deletedWrappers.clear()
        let entries = pkg.typeArena.WithReadOnlyTypes({ =>
            MapPassInputs<CustomTypeDef, ArrayList<(ClassType, Int64, VirtualMethodInfo, VirtualMethodInfo, Bool)>>(
                definitions, jobs, { def => FindVirtualWrappers(def, incrementalKind != IncreKind.INVALID) })
        })
        let emit = ArrayList<() -> ChirFuncArena>()
        for (d in 0..definitions.size) {
            let def = definitions[d]
            if (entries[d].isEmpty()) { continue }
            let self = def.GetType().getOrThrow()
            for ((parent, index, child, inherited, needsWrapper) in entries[d]) {
                let method = child.GetVirtualMethod().getOrThrow()
                if (IsPureAbstract(method)) { continue }
                let wrapper: Option<Function> = if (needsWrapper) {
                    Some(CreateVirtualWrapper(child, inherited, self, def, parent, targetIsWin, emit))
                } else { None }
                if (incrementalKind != IncreKind.INVALID) {
                    RecordIncremental(wrapper, method, incrementalKind, cache, currentWrappers, deletedWrappers)
                }
                if (let Some(fn) <- wrapper) { def.UpdateVtableItem(parent, index, fn, self, "") }
            }
        }
        // Mut wrappers see the installed virtual slots and unwrap the same raw methods as dispatch.
        let mutEntries = MapPassInputs<CustomTypeDef, ArrayList<(Function, ClassType)>>(definitions, jobs,
            { def => FindMutWrappers(def) })
        for (d in 0..definitions.size) {
            let def = definitions[d]
            if (!mutEntries[d].isEmpty()) {
                let self = def.GetType().getOrThrow()
                for ((raw, parent) in mutEntries[d]) { CreateMutWrapper(raw, def, parent, self, emit) }
            }
            UpdateTables(def)
        }
        let bodies = MapPassInputs<() -> ChirFuncArena, ChirFuncArena>(emit, jobs, { build => build() })
        for (body in bodies) { pkg.AddFunctionBody(body.FunctionId(), body) }
        ArenaCaptureNewFunctionMetadata(pkg, newDeclarations.toArray())
        newDeclarations.clear()
    }

    private func FindVirtualWrappers(def: CustomTypeDef, recordUnwrapped: Bool):
        ArrayList<(ClassType, Int64, VirtualMethodInfo, VirtualMethodInfo, Bool)> {
        let result = ArrayList<(ClassType, Int64, VirtualMethodInfo, VirtualMethodInfo, Bool)>()
        if (def.TestAttr(Attribute.SKIP_ANALYSIS)) { return result }
        let self = def.GetType().getOrThrow()
        for (table in def.GetDefVTable().GetTypeVTables()) {
            let parent = table.GetSrcParentType().getOrThrow()
            if (self == parent) { continue }
            let owner = parent.GetClassDef()
            let decl = owner.GetDefVTable().GetExpectedTypeVTable((owner.GetType().getOrThrow() as ClassType).getOrThrow())
            let inherited = decl.GetVirtualMethods()
            let entries = table.GetVirtualMethods()
            for (i in 0..entries.size) {
                let entry = entries[i]
                let method = entry.GetVirtualMethod().getOrThrow()
                if (method.TestAttr(Attribute.ABSTRACT) && (let Some(id) <- pkg.FindFunctionId(method)) &&
                    !pkg.typeArena.ReadFunction(id).defined) { continue }
                let needsWrapper = ArenaNeedsVirtualWrapper(inherited[i], method, self, builder)
                if (needsWrapper || recordUnwrapped) { result.add((parent, i, entry, inherited[i], needsWrapper)) }
            }
        }
        return result
    }

    private func RecordIncremental(wrapper: Option<Function>, raw: Function, kind: IncreKind,
        cache: CompilationCache, current: VirtualWrapperDepMap, deleted: VirtualWrapperDepMap): Unit {
        let name = raw.GetRawMangledName()
        if (name.isEmpty()) { return }
        if (let Some(fn) <- wrapper) { current[name] = fn.GetIdentifierWithoutPrefix() }
        if (kind == IncreKind.INCR) {
            if ((let Some(old) <- cache.virtualFuncDep.get(name)) && current.get(name) != Some(old)) {
                deleted[name] = old
            }
        }
    }

    private func IsPureAbstract(fn: Function): Bool {
        return fn.TestAttr(Attribute.ABSTRACT) && !pkg.typeArena.ReadFunction(FunctionId(fn)).defined
    }

    private func GetReplaceTableForVirtualFunc(parentTy: ClassType, funcIdentifier: String,
        parentFuncInfo: VirtualMethodInfo): ArenaWrapperGenericTable {
        let genericParentTypeArgs = parentTy.GetCustomTypeDef().GetGenericTypeParams()
        let instParentTypeArgs = parentTy.GetTypeArgs()
        if (!genericParentTypeArgs.isEmpty()) {
            CJC_ASSERT(genericParentTypeArgs.size == instParentTypeArgs.size)
        }
        let resultTable = ArenaWrapperGenericTable()
        var newGenericIdx: Int64 = 0
        var idx: Int64 = 0
        while (idx < genericParentTypeArgs.size) {
            resultTable.replaceTable[genericParentTypeArgs[idx].objectId] = instParentTypeArgs[idx]
            idx++
        }
        let parentMethodGenericTys = parentFuncInfo.GetGenericTypeParams()
        for (parentMethodGenericTy in parentMethodGenericTys) {
            let srcIdentifier = "fT" + newGenericIdx.toString()
            newGenericIdx++
            let tyIdentifier = funcIdentifier + "_" + srcIdentifier
            let funcGenericParam = builder.context.GetGenericTy(tyIdentifier, srcIdentifier)
            resultTable.funcGenericTypeParams.add(funcGenericParam)
            resultTable.replaceTable[parentMethodGenericTy.objectId] = funcGenericParam
        }
        CJC_ASSERT(resultTable.funcGenericTypeParams.size == parentMethodGenericTys.size)
        var boundIdx: Int64 = 0
        while (boundIdx < resultTable.funcGenericTypeParams.size) {
            let newUpperBounds = ArrayList<Type>()
            for (ty in parentMethodGenericTys[boundIdx].GetUpperBounds()) {
                newUpperBounds.add(ReplaceRawGenericArgType(ty, resultTable.replaceTable, builder))
            }
            resultTable.funcGenericTypeParams[boundIdx].SetUpperBounds(newUpperBounds)
            boundIdx++
        }
        return resultTable
    }

    private func GetWrapperFuncType(parentFuncTyWithoutThisArg: FuncType, selfTy: Type,
        replaceTable: HashMap<Int64, Type>, isStatic: Bool, modal: ModalInfo): FuncType {
        let erasedFuncTy = (ReplaceRawGenericArgType(parentFuncTyWithoutThisArg, replaceTable, builder) as FuncType)
            .getOrThrow()
        let wrapperParamTypes = erasedFuncTy.GetParamTypes()
        var wrapperRetTy = erasedFuncTy.GetReturnType()
        let parentParamTypes = parentFuncTyWithoutThisArg.GetParamTypes()
        let parentRetType = parentFuncTyWithoutThisArg.GetReturnType()
        CJC_ASSERT(wrapperParamTypes.size == parentParamTypes.size)
        var idx: Int64 = 0
        while (idx < wrapperParamTypes.size) {
            if (!VirMethodParamTypeIsMatched(wrapperParamTypes[idx], parentParamTypes[idx])) {
                wrapperParamTypes[idx] = CreateBoxRefTypeIfNeed(wrapperParamTypes[idx], builder)
            }
            idx++
        }
        if (!VirMethodReturnTypeIsMatched(wrapperRetTy, parentRetType)) {
            wrapperRetTy = CreateBoxRefTypeIfNeed(wrapperRetTy, builder)
        }
        if (!isStatic) {
            var thisArgTy: Type = builder.context.GetRefTy(selfTy)
            if (!selfTy.IsClassOrArray()) {
                thisArgTy = builder.context.GetRefTy(builder.context.GetAnyTy().getOrThrow())
            }
            wrapperParamTypes.add(builder.WithModal(thisArgTy, modal), at: 0)
        }
        return builder.context.GetFuncTy(wrapperParamTypes, wrapperRetTy)
    }

    private func RemoveThisArg(funcTy: FuncType): FuncType {
        let paramTys = funcTy.GetParamTypes()
        let retTy = funcTy.GetReturnType()
        paramTys.remove(at: 0)
        return builder.context.GetFuncTy(paramTys, retTy)
    }

    private func CreateVirtualWrapper(funcInfo: VirtualMethodInfo, parentFuncInfo: VirtualMethodInfo,
        selfTy: Type, customTypeDef: CustomTypeDef, parentTy: ClassType, targetIsWin: Bool,
        emit: ArrayList<() -> ChirFuncArena>): Function {
        let curFunc = funcInfo.GetVirtualMethod().getOrThrow()
        let isStatic = curFunc.TestAttr(Attribute.STATIC)
        let parentFuncTy = parentFuncInfo.GetOriginalFuncType()
        let parentFuncTyWithoutThisArg = if (!isStatic) { RemoveThisArg(parentFuncTy) } else { parentFuncTy }
        let funcIdentifier = GenerateVirtualFuncMangleName(curFunc, customTypeDef, parentTy, true)
        if (let Some(cached) <- wrappers.get(funcIdentifier)) {
            return cached
        }
        let genericTable = GetReplaceTableForVirtualFunc(parentTy, funcIdentifier, parentFuncInfo)
        let modal = if (isStatic) { ModalInfo() } else {
            curFunc.GetFuncType().getOrThrow().GetParamTypes()[0].StripAllRefs().GetModalInfo()
        }
        let wrapperTy = GetWrapperFuncType(parentFuncTyWithoutThisArg, selfTy, genericTable.replaceTable, isStatic, modal)
        let packageName = customTypeDef.GetPackageName()
        let isImported = customTypeDef.TestAttr(Attribute.IMPORTED) &&
            parentTy.GetCustomTypeDef().TestAttr(Attribute.IMPORTED)
        let parentIsFromExtend = ParentDefIsFromExtend(customTypeDef, parentTy.GetClassDef())
        let wrapperFunc = builder.CreateFunction(wrapperTy, funcIdentifier, srcCodeIdentifier: "",
            rawMangledName: "", packageName: packageName, genericTypeParams: genericTable.funcGenericTypeParams)
        wrapperFunc.SetWrappedRawMethod(curFunc)
        wrapperFunc.AppendAttributeInfo(curFunc.GetAttributeInfo())
        wrapperFunc.EnableAttr(Attribute.NO_REFLECT_INFO)
        wrapperFunc.EnableAttr(Attribute.NO_DEBUG_INFO)
        if (isImported && !parentIsFromExtend) {
            wrapperFunc.EnableAttr(Attribute.IMPORTED)
        } else {
            wrapperFunc.DisableAttr(Attribute.IMPORTED)
        }
        wrapperFunc.SetLinkTypeInfo(BasicLinkage.EXTERNAL)
        if (parentIsFromExtend) {
            if (targetIsWin) {
                wrapperFunc.SetLinkTypeInfo(BasicLinkage.INTERNAL)
            } else {
                wrapperFunc.SetLinkTypeInfo(BasicLinkage.WEAK_ODR)
            }
        }
        wrappers[funcIdentifier] = wrapperFunc
        let id = RegisterWrapper(customTypeDef, wrapperFunc, curFunc, defined: !isImported || parentIsFromExtend)
        customTypeDef.AddMethod(wrapperFunc)
        if (!isImported || parentIsFromExtend) {
            let rawId = FunctionId(curFunc)
            let parent = funcInfo.GetInstParentType()
            emit.add({ => EmitVirtualBody(id, wrapperFunc, curFunc, rawId, parent, selfTy, genericTable) })
        }
        return wrapperFunc
    }


    private func FunctionId(fn: Function): FuncId {
        return pkg.FindFunctionId(fn) ?? pkg.typeArena.ImportFunctionDecl(fn)
    }

    private func RegisterDeclaration(owner: CustomTypeDef, wrapper: Function, defined: Bool): FuncId {
        let types = pkg.typeArena
        let def = types.ImportDefinition(owner)
        var fn = FuncSlot()
        let attrs = wrapper.SnapshotAttrs()
        fn.defined = defined
        fn.owner = def
        fn.signature = types.ImportType(wrapper.GetFuncType().getOrThrow())
        fn.name = types.strings.Intern(wrapper.GetIdentifier())
        fn.sourceName = types.strings.Intern(wrapper.GetSrcCodeIdentifier())
        fn.linkageName = types.strings.Intern(wrapper.GetRawMangledName())
        fn.packageName = types.strings.Intern(wrapper.GetPackageName())
        fn.attrBits = attrs.GetRawAttrs()
        fn.attrHigh = attrs.GetHiAttrs()
        fn.genericParams = types.StoreDeclarationIds(wrapper.GetGenericTypeParams().toArray().map({ t =>
            types.ImportType(t)
        }))
        fn.linkage = UInt8(BasicLinkageIndex(wrapper.GetLinkTypeInfo()))
        let id = types.AddFunction(fn)
        pkg.RegisterFunctionId(wrapper, id)
        types.AddDefMethod(def, id)
        ArenaSetFunctionLinkage(pkg, id, fn.linkage)
        newDeclarations.add((wrapper, id))
        return id
    }

    private func RegisterWrapper(owner: CustomTypeDef, wrapper: Function, raw: Function, defined!: Bool): FuncId {
        let id = RegisterDeclaration(owner, wrapper, defined)
        wrappedIds.add(id)
        var extra = pkg.wireMetadata.funcs[id]
        let linkage = pkg.wireMetadata.annotations[extra.annotations.start]
        extra.annotations = pkg.wireMetadata.annotations.Append([
            ArenaAnnotationSlot(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD, UInt64(FunctionId(raw))),
            linkage
        ])
        pkg.wireMetadata.funcs[id] = extra
        if (!defined) { ArenaPublishDeclaration(pkg, id) }
        return id
    }

    private func EmitVirtualBody(id: FuncId, wrapper: Function, raw: Function, rawId: FuncId, parentType: Type,
        self: Type, genericTable: ArenaWrapperGenericTable): ChirFuncArena {
        let types = pkg.typeArena
        let (body, entry, params) = ArenaCreateFunctionBody(pkg, id)
        let resultType = wrapper.GetReturnType().getOrThrow()
        let returnSlot = AllocateReturn(body, entry, params, resultType)
        var parent = parentType
        if (parent.IsClassOrArray() || (parent.IsStruct() && raw.TestAttr(Attribute.MUT))) {
            parent = builder.context.GetRefTy(parent)
        }
        let expected = wrapper.GetFuncType().getOrThrow().GetParamTypes()
        for (i in 0..expected.size) { expected[i] = RemoveBoxTypeShellIfNeed(expected[i]) }
        if (!raw.TestAttr(Attribute.STATIC)) {
            let modal = raw.GetFuncType().getOrThrow().GetParamType(0).StripAllRefs().GetModalInfo()
            expected[0] = if (modal == ModalInfo()) { parent } else { builder.WithModal(parent, modal) }
        }
        let args = Array<ValId>(params.size, { i =>
            Adapt(body, entry, params[i], wrapper.GetFuncType().getOrThrow().GetParamType(i), expected[i])
        })
        let rawRet = raw.GetReturnType().getOrThrow()
        let callRet = if (rawRet.IsGenericRelated()) { RemoveBoxTypeShellIfNeed(resultType) } else { rawRet }
        let receiver = if (self.IsClassOrArray()) { builder.context.GetRefTy(self) } else { self }
        let result = ArenaEmitCall(body, entry, rawId, args, receiver: types.ImportType(receiver),
            instTypes: genericTable.funcGenericTypeParams.toArray().map({ t => types.ImportType(t) }),
            resultType: types.ImportType(callRet), loc: body.EncodeLocation(raw.GetDebugLocation()))
        body.AppendExpr(entry, ExprKind.STORE, [Adapt(body, entry, result, callRet, resultType), returnSlot])
        body.AppendExpr(entry, ExprKind.EXIT, [])
        return body
    }

    private func AllocateReturn(body: ChirFuncArena, entry: BlockId, params: Array<ValId>, ty: Type): ValId {
        let types = pkg.typeArena
        let result = types.ImportType(ty)
        let storage = body.CreateValue(ARENA_LOCAL, ArenaRefType(types, result))
        body.AppendExpr(entry, ExprKind.ALLOCATE, [], result: storage, payload: [UInt64(result)])
        body.SetGroupParameters(body.RootGroup(), params, returnValue: storage)
        return storage
    }

    private func Adapt(body: ChirFuncArena, entry: BlockId, arg: ValId, source: Type, target: Type): ValId {
        if (source == target || source.IsNothing()) { return arg }
        let types = pkg.typeArena
        let from = source.StripAllRefs()
        let to = target.StripAllRefs()
        let result = body.CreateValue(ARENA_LOCAL, types.ImportType(target))
        var value = arg
        let kind = if (from.IsValueType() && target.IsRef() && to.IsReferenceType()) {
            if (source.IsRef()) {
                value = body.CreateValue(ARENA_LOCAL, types.ImportType(from))
                body.AppendExpr(entry, ExprKind.LOAD, [arg], result: value)
            }
            ExprKind.BOX
        } else if (source.IsRef() && from.IsReferenceType() && to.IsValueType()) {
            if (target.IsRef()) { ExprKind.UNBOX_TO_REF } else { ExprKind.UNBOX_TO_VALUE }
        } else if (RemoveBoxTypeShellIfNeed(source) == target) {
            ExprKind.UNBOX_TO_VALUE
        } else if (RemoveBoxTypeShellIfNeed(target) == source) {
            ExprKind.BOX
        } else if (ArenaWrapperGenericCast(source, target)) {
            ExprKind.CAST_TO_GENERIC
        } else if (ArenaWrapperGenericCast(target, source)) {
            ExprKind.CAST_TO_CONCRETE
        } else if (source.IsNumeric() && target.IsNumeric()) {
            ExprKind.NUMERIC_CAST
        } else {
            if (source.IsRef() && from.IsGeneric()) {
                value = body.CreateValue(ARENA_LOCAL, types.ImportType(from))
                body.AppendExpr(entry, ExprKind.LOAD, [arg], result: value)
            }
            ExprKind.CLASS_STATIC_CAST
        }
        let payload: Array<UInt64> = if (kind == ExprKind.NUMERIC_CAST) { [UInt64(OverflowStrategyIndex(OverflowStrategy.NA))] } else { [] }
        let expr = body.AppendExpr(entry, kind, [value], result: result, payload: payload)
        if (kind == ExprKind.NUMERIC_CAST || kind == ExprKind.CLASS_STATIC_CAST) {
            body.SetExprAnnotations(expr, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_NEED_CHECK_CAST, 1)])
        }
        return result
    }

    private func FindMutWrappers(def: CustomTypeDef): ArrayList<(Function, ClassType)> {
        let result = ArrayList<(Function, ClassType)>()
        if (def.TestAttr(Attribute.SKIP_ANALYSIS)) { return result }
        let self = def.GetType().getOrThrow()
        if (!self.IsStruct() || (def.GetCustomKind() != CustomDefKind.TYPE_EXTEND &&
            def.GetImplementedInterfacesNum() == 0)) { return result }
        for (table in def.GetDefVTable().GetTypeVTables()) {
            for (method in table.GetVirtualMethods()) {
                var raw = method.GetVirtualMethod().getOrThrow()
                if (IsPureAbstract(raw)) { continue }
                while (let Some(original) <- raw.GetWrappedRawMethod()) { raw = original }
                let owner = raw.GetParentCustomTypeDef().getOrThrow()
                if (!raw.TestAttr(Attribute.MUT) || owner.nodeId == def.nodeId) { continue }
                if ((let Some(extension) <- (def as ExtendDef)) &&
                    (let Some(extended) <- extension.GetExtendedCustomTypeDef()) && extended.nodeId == owner.nodeId) {
                    continue
                }
                result.add((raw, table.GetSrcParentType().getOrThrow()))
            }
        }
        return result
    }

    private func CreateMutWrapper(raw: Function, def: CustomTypeDef, parent: ClassType, self: Type,
        emit: ArrayList<() -> ChirFuncArena>): Unit {
        let types = pkg.typeArena
        let name = GenerateVirtualFuncMangleName(raw, def, parent, false)
        if (wrappers.contains(name)) { return }
        let substitutions = ArenaCollectReplaceTable(def, parent, raw, builder)
        let generics = ArenaCreateWrapperFuncGenericParams(raw, name, substitutions, builder)
        let inst = (ReplaceRawGenericArgType(raw.GetFuncType().getOrThrow(), substitutions, builder) as FuncType).getOrThrow()
        let paramTypes = inst.GetParamTypes()
        paramTypes[0] = builder.context.GetRefTy(self)
        let ret = inst.GetReturnType()
        let signature = builder.context.GetFuncTy(paramTypes, ret)
        let wrapper = builder.CreateFunction(signature, name, packageName: def.GetPackageName(), genericTypeParams: generics)
        wrappers[name] = wrapper
        wrapper.SetWrappedRawMethod(raw)
        wrapper.AppendAttributeInfo(raw.GetAttributeInfo())
        wrapper.DisableAttr(Attribute.VIRTUAL)
        wrapper.EnableAttr(Attribute.NO_REFLECT_INFO)
        let imported = def.TestAttr(Attribute.IMPORTED)
        if (imported) { wrapper.EnableAttr(Attribute.IMPORTED) } else { wrapper.DisableAttr(Attribute.IMPORTED) }
        let id = RegisterWrapper(def, wrapper, raw, defined: !imported)
        def.AddMethod(wrapper)
        let selfId = types.ImportType(self)
        let receiverDef = types.ReadType(selfId).defId
        let byCallee = mutWrappers.get(receiverDef) ?? HashMap<FuncId, ArrayList<FuncId>>()
        let rawId = FunctionId(raw)
        if (byCallee.isEmpty()) { mutWrappers[receiverDef] = byCallee }
        let candidates = byCallee.get(rawId) ?? ArrayList<FuncId>()
        if (candidates.isEmpty()) { byCallee[rawId] = candidates }
        candidates.add(id)
        if (imported) { return }
        let receiver = builder.context.GetRefTy(GetInstSubType(
            raw.GetFuncType().getOrThrow().GetParamType(0).StripAllRefs(), parent, builder))
        emit.add({ => EmitMutBody(id, rawId, selfId, paramTypes[0], ret, receiver, generics) })
    }

    private func EmitMutBody(id: FuncId, rawId: FuncId, selfId: ChirTypeId, parameter: Type, ret: Type,
        receiver: Type, generics: ArrayList<GenericType>): ChirFuncArena {
        let types = pkg.typeArena
        let (body, entry, params) = ArenaCreateFunctionBody(pkg, id)
        let returnSlot = AllocateReturn(body, entry, params, ret)
        let args = params.clone()
        args[0] = Adapt(body, entry, params[0], parameter, receiver)
        let result = ArenaEmitCall(body, entry, rawId, args, receiver: selfId, resultType: types.ImportType(ret),
            instTypes: generics.toArray().map({ t => types.ImportType(t) }))
        body.AppendExpr(entry, ExprKind.STORE, [result, returnSlot])
        let updated = Adapt(body, entry, args[0], receiver, parameter)
        let structValue = body.CreateValue(ARENA_LOCAL, selfId)
        body.AppendExpr(entry, ExprKind.LOAD, [updated], result: structValue)
        let fields = ArenaLayoutTypes(types, selfId)
        for (i in 0..fields.size) {
            let field = body.CreateValue(ARENA_LOCAL, fields[i])
            body.AppendExpr(entry, ExprKind.FIELD, [structValue], result: field, payload: [UInt64(i)])
            body.AppendExpr(entry, ExprKind.STORE_ELEMENT_REF, [field, params[0]], payload: [UInt64(i)])
        }
        body.AppendExpr(entry, ExprKind.EXIT, [])
        return body
    }

    private func UpdateTables(def: CustomTypeDef, setSourceTypes!: Bool = true): Unit {
        let types = pkg.typeArena
        let id = types.ImportDefinition(def)
        let tables = def.GetDefVTable().GetTypeVTables()
        let ids = Array<UInt32>(tables.size, { i =>
            let table = tables[i]
            let parent = table.GetSrcParentType().getOrThrow()
            let owner = parent.GetClassDef()
            let sourceTable = owner.GetDefVTable().GetExpectedTypeVTable(
                (owner.GetType().getOrThrow() as ClassType).getOrThrow()).GetVirtualMethods()
            let entries = table.GetVirtualMethods()
            let methods = Array<UInt32>(entries.size, { j =>
                let entry = entries[j]
                let method = entry.GetVirtualMethod().getOrThrow()
                let implementation = FunctionId(method)
                var fn = types.ReadFunction(implementation)
                if (!IsPureAbstract(method)) {
                    if (!method.TestAttr(Attribute.VIRTUAL)) { method.EnableAttr(Attribute.FINAL) }
                    // The source ABI belongs to the vtable's final entry after wrapping.
                    if (setSourceTypes && j < sourceTable.size) {
                        let signature = sourceTable[j].GetOriginalFuncType()
                        method.SetOverrideSrcFuncType(signature)
                        fn.sourceSignature = types.ImportType(signature)
                    }
                    let attrs = method.SnapshotAttrs()
                    fn.attrBits = attrs.GetRawAttrs()
                    fn.attrHigh = attrs.GetHiAttrs()
                    types.SetFunction(implementation, fn)
                }
                var row = ArenaVirtualMethodSlot()
                row.name = types.strings.Intern(entry.GetMethodName())
                let attrs = entry.GetAttributeInfo().GetBits()
                row.attrBits = attrs.GetRawAttrs()
                row.attrHigh = attrs.GetHiAttrs()
                row.signature = types.ImportType(entry.GetMethodSigType())
                row.originalType = types.ImportType(entry.GetOriginalFuncType())
                row.parent = types.ImportType(entry.GetInstParentType())
                row.returnType = types.ImportType(entry.GetMethodInstRetType())
                row.implementation = implementation
                row.genericParams = types.StoreDeclarationIds(entry.GetGenericTypeParams().toArray().map({ t => types.ImportType(t) }))
                return types.AddVirtualMethod(row)
            })
            var row = ArenaVTableSlot()
            row.parent = types.ImportType(parent)
            row.methods = types.StoreDeclarationIds(methods)
            return types.AddVTable(row)
        })
        types.UpdateDefVTable(id, ids)
    }

    public func UpdateFuncCall(jobs!: Int64 = 1): Unit {
        pkg.typeArena.WithReadOnlyTypes({ =>
            ArenaForEachFunction(pkg, jobs, { _, body => UpdateCalls(body) })
        })
    }

    private func UpdateCalls(body: ChirFuncArena): Unit {
        body.Unfreeze()
        let types = pkg.typeArena
        let owner = types.ReadFunction(body.FunctionId())
        let normalize = (owner.attrBits & ArenaAttr(Attribute.DESERIALIZED)) != 0
        for (expr in 0..body.ExprCount()) {
            if (body.IsDeleted(expr)) { continue }
            let kind = ArenaExprKind(body.ReadExpr(expr).kind)
            match (kind) {
                case ExprKind.INVOKE | ExprKind.INVOKESTATIC | ExprKind.TRY_INVOKE | ExprKind.TRY_INVOKESTATIC =>
                    UpdateInvoke(body, expr, normalize)
                case ExprKind.APPLY | ExprKind.TRY_APPLY =>
                    if (wrappedIds.contains(body.FunctionId())) { continue }
                    let callee = body.Operand(expr, 0)
                    if (ArenaValueTag(callee) != ARENA_FUNCTION) { continue }
                    let receiver = ArenaStripRefs(types, UInt32(body.WordAt(body.Payload(expr), 1)))
                    if (!ArenaTypeIs(types, receiver, TypeKind.TYPE_STRUCT)) { continue }
                    let def = types.ReadType(receiver).defId
                    let candidates = mutWrappers.get(def).flatMap({ table => table.get(body.ReadValue(callee).meta) }) ??
                        continue
                    if (let Some(wrapper) <- ResolveMutWrapper(body, expr, receiver, candidates)) {
                        body.ReplaceOperand(expr, 0, body.CreateValue(ARENA_FUNCTION,
                            types.ReadFunction(wrapper).signature, meta: wrapper))
                    }
                case _ => ()
            }
        }
    }

    private func ResolveMutWrapper(body: ChirBodyReader, expr: ExprId, receiver: ChirTypeId,
        candidates: ArrayList<FuncId>): Option<FuncId> {
        let types = body.Types()
        let args = ArenaSpan.Unpack(body.WordAt(body.Payload(expr), 0))
        let count = body.FirstSuccessor(expr)
        var matched: Option<FuncId> = None
        var ambiguous = false
        for (id in candidates) {
            let fn = types.ReadFunction(id)
            let sig = fn.signature
            let bindings = HashMap<UInt32, ChirTypeId>()
            let expected = ArenaStripRefs(types, types.TypeArgument(sig, 0))
            if (!MatchMutType(types, expected, receiver, bindings)) { continue }
            if (candidates.size == 1) { return Some(id) }
            if (types.ReadType(sig).argLen != count || fn.genericParams.len != args.len) { continue }
            for (i in 0..args.len) {
                let param = types.DeclarationIdAt(fn.genericParams, i)
                bindings[types.ReadType(param).binderId] = body.IdAt(args, i)
            }
            var matches = true
            for (i in 2u32..count) {
                if (!MatchMutType(types, types.TypeArgument(sig, i - 1),
                    body.ReadValue(body.Operand(expr, i)).typeId, bindings)) {
                    matches = false
                    break
                }
            }
            let result = body.ReadExpr(expr).result
            if (!matches || (result != ARENA_INVALID_ID &&
                !MatchMutType(types, ArenaFuncResult(types, sig), body.ReadValue(result).typeId, bindings))) { continue }
            // A direct implementation takes precedence over extension implementations.
            if (fn.owner == types.ReadType(receiver).defId) { return Some(id) }
            ambiguous = matched.isSome()
            matched = Some(id)
        }
        ArenaRequire(!ambiguous, "ambiguous arena mut wrapper")
        return matched
    }

    private func MatchMutType(types: ChirTypeReader, pattern: ChirTypeId, actual: ChirTypeId,
        bindings: HashMap<UInt32, ChirTypeId>): Bool {
        if (pattern == ARENA_INVALID_ID || actual == ARENA_INVALID_ID) { return false }
        let lhs = types.ReadType(pattern)
        if (ArenaTypeIs(types, pattern, TypeKind.TYPE_GENERIC)) {
            if (let Some(previous) <- bindings.get(lhs.binderId)) { return previous == actual }
            bindings[lhs.binderId] = actual
            return true
        }
        if (pattern == actual) { return true }
        let rhs = types.ReadType(actual)
        if (lhs.kind != rhs.kind || lhs.defId != rhs.defId || lhs.argLen != rhs.argLen ||
            lhs.flags != rhs.flags || lhs.auxBits != rhs.auxBits) { return false }
        for (i in 0..lhs.argLen) {
            if (!MatchMutType(types, types.TypeArgument(pattern, i), types.TypeArgument(actual, i), bindings)) {
                return false
            }
        }
        return true
    }

    private func UpdateInvoke(body: ChirFuncArena, expr: ExprId, normalize: Bool): Unit {
        let types = pkg.typeArena
        let callee = body.Operand(expr, 0)
        if (ArenaValueTag(callee) != ARENA_FUNCTION) { return }
        let id = body.ReadValue(callee).meta
        let fn = types.ReadFunction(id)
        if (fn.owner == ARENA_INVALID_ID) { return }
        let def = types.ReadDefinition(fn.owner)
        let words = ArenaExprWords(body, expr)
        if (words[3] != 0 && !normalize) { return }
        let prefix = match (words[2]) {
            case 0 => ""
            case 2 => OverflowStrategyPrefix(OverflowStrategy.WRAPPING)
            case 3 => OverflowStrategyPrefix(OverflowStrategy.THROWING)
            case _ => OverflowStrategyPrefix(OverflowStrategy.SATURATING)
        }
        let name = prefix + types.ReadString(fn.sourceName)
        for (i in 0..def.vtables.len) {
            let table = types.ReadVTable(types.DeclarationIdAt(def.vtables, i))
            let parent = types.ReadType(table.parent).defId
            if (!normalize && parent != fn.owner) { continue }
            for (j in 0..table.methods.len) {
                let method = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, j))
                if (method.implementation != id || types.ReadString(method.name) != name ||
                    (words[3] != 0 && words[4] != UInt64(j))) { continue }
                if (normalize && parent != fn.owner) {
                    let original = SourceMethod(types, parent, j)
                    if (original != ARENA_INVALID_ID && original != id) {
                        body.ReplaceOperand(expr, 0, body.CreateValue(ARENA_FUNCTION,
                            types.ReadFunction(original).signature, meta: original))
                        words[1] = body.WordAt(body.Payload(expr), 1)
                    }
                }
                words[3] = 1
                words[4] = UInt64(j)
                body.SetExprPayload(expr, words)
                return
            }
        }
        ArenaRequire(words[3] != 0, "virtual method offset is unavailable")
    }

    private func SourceMethod(types: ChirTypeReader, parent: DefId, offset: UInt32): FuncId {
        let row = types.ReadDefinition(parent)
        for (i in 0..row.vtables.len) {
            let table = types.ReadVTable(types.DeclarationIdAt(row.vtables, i))
            if (types.ReadType(table.parent).defId == parent && offset < table.methods.len) {
                return types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, offset)).implementation
            }
        }
        return ARENA_INVALID_ID
    }
}

private func ArenaWrapperGenericCast(source: Type, target: Type): Bool {
    if ((source.IsEnum() && (target.IsTuple() || target.IsUnsignedInteger())) ||
        ((source.IsTuple() || source.IsUnsignedInteger()) && target.IsEnum()) ||
        (source.IsStructArray() && target.IsStructArray())) { return false }
    return !ArenaWrapperHasGeneric(source) && ArenaWrapperHasGeneric(target)
}

private func ArenaWrapperHasGeneric(ty: Type): Bool {
    let hasGenericInNonFuncScope = ArrayList<Bool>()
    hasGenericInNonFuncScope.add(false)
    ty.VisitTypeRecursively({ current: Type =>
        if (current.IsFunc()) {
            return false
        }
        if (current.IsGeneric()) {
            hasGenericInNonFuncScope[0] = true
        }
        return true
    })
    return hasGenericInNonFuncScope[0]
}

private func ArenaFindPathToTarget(cur: ClassType, targetParent: ClassType, builder: CHIRBuilder,
    replaceTable: HashMap<GenericType, Type>, outPath: ArrayList<ClassType>, onPath: HashSet<Int64>): Bool {
    if (cur == targetParent) {
        outPath.add((ReplaceRawGenericArgType(cur, replaceTable, builder) as ClassType).getOrThrow())
        return true
    }
    if (onPath.contains(cur.objectId)) {
        return false
    }
    onPath.add(cur.objectId)
    for (ex in cur.GetCustomTypeDef().GetExtends()) {
        let res = ex.GetExtendedType().getOrThrow().CalculateGenericTyMapping(cur)
        if (!res[0]) {
            continue
        }
        for (interfaceTy in ex.GetImplementedInterfaceTys()) {
            if (ArenaFindPathToTarget(interfaceTy, targetParent, builder, res[1], outPath, onPath)) {
                outPath.add((ReplaceRawGenericArgType(cur, replaceTable, builder) as ClassType).getOrThrow())
                onPath.remove(cur.objectId)
                return true
            }
        }
    }
    for (interfaceTy in cur.GetImplementedInterfaceTys(builder)) {
        if (ArenaFindPathToTarget(interfaceTy, targetParent, builder, replaceTable, outPath, onPath)) {
            outPath.add((ReplaceRawGenericArgType(cur, replaceTable, builder) as ClassType).getOrThrow())
            onPath.remove(cur.objectId)
            return true
        }
    }
    if (let Some(superClass) <- cur.GetSuperClassTy(builder: builder)) {
        if (ArenaFindPathToTarget(superClass, targetParent, builder, replaceTable, outPath, onPath)) {
            outPath.add((ReplaceRawGenericArgType(cur, replaceTable, builder) as ClassType).getOrThrow())
            onPath.remove(cur.objectId)
            return true
        }
    }
    onPath.remove(cur.objectId)
    return false
}

private func ArenaGetTargetInheritanceList(curDef: CustomTypeDef, targetParent: ClassType,
    builder: CHIRBuilder): ArrayList<ClassType> {
    let path = ArrayList<ClassType>()
    let onPath = HashSet<Int64>()
    let emptyTable = HashMap<GenericType, Type>()
    let structTy = (curDef.GetType().getOrThrow() as StructType).getOrThrow()
    for (interfaceTy in structTy.GetImplementedInterfaceTys(builder)) {
        path.clear()
        onPath.clear()
        if (ArenaFindPathToTarget(interfaceTy, targetParent, builder, emptyTable, path, onPath)) {
            return path
        }
    }
    CJC_ASSERT(false)
    return path
}

private func ArenaCollectReplaceTable(curDef: CustomTypeDef, targetParent: ClassType, rawFunc: Function,
    builder: CHIRBuilder): HashMap<GenericType, Type> {
    let inheritanceList = ArenaGetTargetInheritanceList(curDef, targetParent, builder)
    var replaceTable = HashMap<GenericType, Type>()
    let targetParentDef = rawFunc.GetParentCustomTypeDef().getOrThrow()
    for (parent in inheritanceList) {
        if (parent.GetCustomTypeDef().nodeId != targetParentDef.nodeId) {
            continue
        }
        let res = parent.GetCustomTypeDef().GetType().getOrThrow().CalculateGenericTyMapping(parent)
        CJC_ASSERT(res[0])
        replaceTable = res[1]
        break
    }
    return replaceTable
}

private func ArenaCreateWrapperFuncGenericParams(rawFunc: Function, funcIdentifier: String,
    replaceTable: HashMap<GenericType, Type>, builder: CHIRBuilder): ArrayList<GenericType> {
    let wrapperGenericParams = ArrayList<GenericType>()
    let rawFuncGenericParams = rawFunc.GetGenericTypeParams()
    var idx: Int64 = 0
    while (idx < rawFuncGenericParams.size) {
        let srcIdentifier = "fT" + idx.toString()
        let tyIdentifier = funcIdentifier + "_" + srcIdentifier
        let wrapperGenericParam = builder.context.GetGenericTy(tyIdentifier, srcIdentifier)
        wrapperGenericParams.add(wrapperGenericParam)
        replaceTable[rawFuncGenericParams[idx]] = wrapperGenericParam
        idx++
    }
    idx = 0
    while (idx < wrapperGenericParams.size) {
        let newUpperBounds = ArrayList<Type>()
        for (ty in rawFuncGenericParams[idx].GetUpperBounds()) {
            newUpperBounds.add(ReplaceRawGenericArgType(ty, replaceTable, builder))
        }
        wrapperGenericParams[idx].SetUpperBounds(newUpperBounds)
        idx++
    }
    return wrapperGenericParams
}

private func ArenaOperatorOperands(info: VirtualMethodInfo): ArrayList<Type> {
    let params = info.GetMethodSigType().GetParamTypes()
    if (!info.TestAttr(Attribute.STATIC)) { params.remove(at: 0) }
    return params
}

private func ArenaPossibleOverflowOperator(info: VirtualMethodInfo): Bool {
    let name = info.GetMethodName()
    let paramTypes = ArenaOperatorOperands(info)
    if (paramTypes.size == 1 && IsOverflowOperator(name)) {
        return CanBeIntegerType(paramTypes[0]) && CanBeIntegerType(info.GetMethodInstRetType())
    }
    if (paramTypes.size == 0 && name == "-") {
        return CanBeIntegerType(info.GetMethodInstRetType())
    }
    return false
}

private func ArenaBuiltinOverflowOperator(def: CustomTypeDef, info: VirtualMethodInfo): Bool {
    let defType = def.GetType().getOrThrow()
    let builtinDefType = (defType as BuiltinType) ?? return false
    if (!builtinDefType.IsInteger()) {
        return false
    }
    let name = info.GetMethodName()
    let paramTypes = ArenaOperatorOperands(info)
    if (paramTypes.size == 1 && paramTypes[0].IsEqual(defType) && paramTypes[0].IsInteger() &&
        paramTypes[0].IsEqual(info.GetMethodInstRetType())) {
        return IsOverflowOperator(name)
    }
    if (paramTypes.size == 0 && info.GetMethodInstRetType().IsInteger()) {
        return name == "-"
    }
    return false
}

private func ArenaOperatorKind(name: String): ExprKind {
    if (name == "+") {
        return ExprKind.ADD
    }
    if (name == "-") {
        return ExprKind.SUB
    }
    if (name == "*") {
        return ExprKind.MUL
    }
    CJC_ASSERT(name == "/")
    return ExprKind.DIV
}

private let OVERFLOW_OPERATOR_NAMES: Array<String> = ["+", "-", "*", "/"]

public func IsVirtualFunction(funcDecl: Function): Bool {
    let parent = funcDecl.GetParentCustomTypeDef() ?? return false
    let parentClass = (parent as ClassDef) ?? return false
    if (parentClass.IsInterface()) {
        return true
    }
    if (!parentClass.CanBeInherited()) {
        return false
    }
    if (funcDecl.TestAttr(Attribute.STATIC)) {
        return true
    }
    if (funcDecl.GetFuncKind() == FuncKind.CLASS_CONSTRUCTOR || funcDecl.GetFuncKind() == FuncKind.FINALIZER) {
        return false
    }
    if (funcDecl.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
        return false
    }
    if (!funcDecl.TestAttr(Attribute.PUBLIC) && !funcDecl.TestAttr(Attribute.PROTECTED)) {
        return false
    }
    return funcDecl.TestAttr(Attribute.VIRTUAL) || funcDecl.TestAttr(Attribute.ABSTRACT) ||
        funcDecl.TestAttr(Attribute.OVERRIDE)
}

private func CollectNonExtendParentDefs(cur: ClassDef, allParents: HashSet<Int64>): Unit {
    if (allParents.contains(cur.nodeId)) {
        return
    }
    allParents.add(cur.nodeId)
    for (parent in cur.GetImplementedInterfaceDefs()) {
        CollectNonExtendParentDefs(parent, allParents)
    }
    if (let Some(superDef) <- cur.GetSuperClassDef()) {
        CollectNonExtendParentDefs(superDef, allParents)
    }
}

public func ParentDefIsFromExtend(cur: CustomTypeDef, parent: ClassDef): Bool {
    let allParents = HashSet<Int64>()
    for (parentDef in cur.GetImplementedInterfaceDefs()) {
        CollectNonExtendParentDefs(parentDef, allParents)
    }
    if (let Some(clsDef) <- (cur as ClassDef)) {
        if (let Some(superDef) <- clsDef.GetSuperClassDef()) {
            CollectNonExtendParentDefs(superDef, allParents)
        }
    }
    return cur.nodeId != parent.nodeId && !allParents.contains(parent.nodeId)
}

public func GetInstSubType(genericSubType: Type, instParentType: ClassType, builder: CHIRBuilder): Type {
    if (!genericSubType.IsGenericRelated()) {
        return genericSubType
    }
    if (genericSubType == instParentType) {
        return genericSubType
    }
    var pair = genericSubType.CalculateGenericTyMapping(instParentType)
    var res = pair[0]
    var replaceTable = pair[1]
    if (!res) {
        for (parent in genericSubType.GetSuperTypesRecusively(builder)) {
            pair = parent.CalculateGenericTyMapping(instParentType)
            res = pair[0]
            replaceTable = pair[1]
            if (res) {
                break
            }
        }
    }
    CJC_ASSERT(res)
    return ReplaceRawGenericArgType(genericSubType, replaceTable, builder)
}

public func RemoveBoxTypeShellIfNeed(ty: Type): Type {
    if (!ty.IsRef()) {
        return ty
    }
    let baseType = (ty as RefType).getOrThrow().GetBaseType()
    if (!baseType.IsBox()) {
        return ty
    }
    return (baseType as BoxType).getOrThrow().GetBaseType()
}

public func CreateBoxRefTypeIfNeed(baseType: Type, builder: CHIRBuilder): Type {
    if (baseType.IsRef()) {
        return baseType
    }
    return builder.context.GetRefTy(builder.context.GetBoxTy(baseType))
}

public func IsOverflowOperator(name: String): Bool {
    for (operatorName in OVERFLOW_OPERATOR_NAMES) {
        if (operatorName == name) {
            return true
        }
    }
    return false
}

public func CanBeIntegerType(ty: Type): Bool {
    return ty.IsInteger() || ty.IsGeneric()
}

public func IsOverflowOperator(name: String, funcTy: FuncType): Bool {
    let params = funcTy.GetParamTypes()
    if (params.size == 1 && IsOverflowOperator(name)) {
        return CanBeIntegerType(params[0]) && CanBeIntegerType(funcTy.GetReturnType())
    }
    if (params.size == 0 && name == "-") {
        return CanBeIntegerType(funcTy.GetReturnType())
    }
    return false
}

public func OverflowStrategyPrefix(ovf: OverflowStrategy): String {
    return match (ovf) {
        case OverflowStrategy.WRAPPING => "&"
        case OverflowStrategy.THROWING => "~"
        case _ => "%"
    }
}

private func GetInstMapFromDefAndExtends(customTy: CustomType): HashMap<GenericType, Type> {
    let replaceTable = HashMap<GenericType, Type>()
    let def = customTy.GetCustomTypeDef()
    if (!def.TestAttr(Attribute.GENERIC)) {
        return replaceTable
    }
    let genericParams = def.GetGenericTypeParams()
    let instantiatedArgs = customTy.GetTypeArgs()
    if (!genericParams.isEmpty()) {
        CJC_ASSERT(genericParams.size == instantiatedArgs.size)
    }
    var idx: Int64 = 0
    while (idx < genericParams.size) {
        replaceTable[genericParams[idx]] = instantiatedArgs[idx]
        idx++
    }
    for (exDef in def.GetExtends()) {
        let genericParamsInExtendTy = exDef.GetExtendedType().getOrThrow().GetTypeArgs()
        CJC_ASSERT(genericParamsInExtendTy.size == instantiatedArgs.size)
        var extendIdx: Int64 = 0
        while (extendIdx < genericParamsInExtendTy.size) {
            if (let Some(genericTy) <- (genericParamsInExtendTy[extendIdx] as GenericType)) {
                replaceTable[genericTy] = instantiatedArgs[extendIdx]
            }
            extendIdx++
        }
    }
    return replaceTable
}

private func FuncMayBeInVtable(fn: Function): Bool {
    if (fn.IsConstructor() || fn.IsFinalizer()) {
        return false
    }
    if (fn.GetFuncKind() == FuncKind.ANNOFACTORY_FUNC) {
        return false
    }
    if (fn.GetWrappedRawMethod().isSome()) {
        return false
    }
    if (fn.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
        return false
    }
    return fn.TestAttr(Attribute.PUBLIC) || fn.TestAttr(Attribute.PROTECTED) ||
        (fn.TestAttr(Attribute.STATIC) && !fn.TestAttr(Attribute.PRIVATE))
}

private func UpdateInstanceAttr(vtable: VTableInDef): Unit {
    for (vtableIt in vtable.GetModifiableTypeVTables()) {
        for (infoIt in vtableIt.GetModifiableVirtualMethods()) {
            let method = infoIt.GetVirtualMethod().getOrThrow()
            if (method.IsPureAbstract()) {
                continue
            }
            if (!method.TestAttr(Attribute.VIRTUAL)) {
                method.EnableAttr(Attribute.FINAL)
            }
        }
    }
}

private func TypeIsMatchedForVTable(type1: Type, type2: Type): Bool {
    if (type1 == type2) {
        return true
    }
    if (type1.IsGeneric() || type2.IsGeneric()) {
        return true
    }
    if (!type1.IsSameTypeKind(type2)) {
        return false
    }
    if (let Some(customType1) <- (type1 as CustomType)) {
        let customType2 = (type2 as CustomType).getOrThrow()
        if (customType1.GetCustomTypeDef().nodeId != customType2.GetCustomTypeDef().nodeId) {
            return false
        }
    }
    let type1Args = type1.GetTypeArgs()
    let type2Args = type2.GetTypeArgs()
    if (type1Args.size != type2Args.size) {
        return false
    }
    var idx: Int64 = 0
    while (idx < type1Args.size) {
        if (!TypeIsMatchedForVTable(type1Args[idx], type2Args[idx])) {
            return false
        }
        idx++
    }
    return true
}

private func CollectBrotherDefs(curExtend: ExtendDef, builder: CHIRBuilder): ArrayList<CustomTypeDef> {
    let extendDefs = curExtend.GetExtendedType().getOrThrow().GetExtends(builder)
    CJC_ASSERT(!extendDefs.isEmpty())
    let brotherDefs = ArrayList<CustomTypeDef>()
    for (def in extendDefs) {
        if (def.nodeId != curExtend.nodeId &&
            TypeIsMatchedForVTable(def.GetExtendedType().getOrThrow(), curExtend.GetExtendedType().getOrThrow())) {
            brotherDefs.add(def)
        }
    }
    if (let Some(extendedTy) <- (curExtend.GetExtendedType().getOrThrow() as CustomType)) {
        brotherDefs.add(extendedTy.GetCustomTypeDef())
    }
    return brotherDefs
}

public class VTableGenerator {
    private let builder: CHIRBuilder

    public init(builder: CHIRBuilder) {
        this.builder = builder
    }

    private func GetAllMethods(ty: Type): ArrayList<Function> {
        let methods = ArrayList<Function>()
        if (let Some(customTy) <- (ty as CustomType)) {
            for (method in customTy.GetCustomTypeDef().GetMethods()) {
                methods.add(method)
            }
        }
        for (extendDef in ty.GetExtends(builder)) {
            for (method in extendDef.GetMethods()) {
                methods.add(method)
            }
        }
        return methods
    }

    private func GetAllMethods(def: CustomTypeDef): ArrayList<Function> {
        if (let Some(extendDef) <- (def as ExtendDef)) {
            if (let Some(ty) <- extendDef.GetExtendedType()) {
                return GetAllMethods(ty)
            }
            return ArrayList<Function>()
        }
        return GetAllMethods(def.GetType().getOrThrow())
    }

    private func CollectCurDefMethodsMayBeInVtable(def: CustomTypeDef, publicFuncs: ArrayList<Function>): Unit {
        for (fn in GetAllMethods(def)) {
            if (FuncMayBeInVtable(fn)) {
                publicFuncs.add(fn)
            }
        }
    }

    private func CreateVirtualFuncInfo(method: Function, originalParentType: Type,
        replaceTable: HashMap<GenericType, Type>): VirtualMethodInfo {
        let originalFuncType = method.GetFuncType().getOrThrow()
        let originalParamTypes = originalFuncType.GetParamTypes()
        let instParamTypes = ArrayList<Type>()
        for (paramTy in originalParamTypes) {
            instParamTypes.add(ReplaceRawGenericArgType(paramTy, replaceTable, builder))
        }
        let sigType = builder.context.GetFuncTy(instParamTypes, builder.context.GetUnitTy())
        let instParentType = ReplaceRawGenericArgType(originalParentType, replaceTable, builder)
        let instRetType = ReplaceRawGenericArgType(originalFuncType.GetReturnType(), replaceTable, builder)
        let condition = FuncSigInfo(sigType, funcName: method.GetSrcCodeIdentifier(),
            genericTypeParams: method.GetGenericTypeParams())
        return VirtualMethodInfo(condition, method, method.GetAttributeInfo(), originalFuncType, instParentType,
            instRetType)
    }

    private func IsSigTypeMatched(curFuncInfo: VirtualMethodInfo, funcInfoInVtable: VirtualMethodInfo): Bool {
        if (curFuncInfo.GetAttributeInfo().Test(Attribute.STATIC) !=
            funcInfoInVtable.GetAttributeInfo().Test(Attribute.STATIC)) {
            return false
        }
        if (curFuncInfo.GetVirtualMethod().getOrThrow().IsPureAbstract() &&
            !funcInfoInVtable.GetVirtualMethod().getOrThrow().IsPureAbstract()) {
            return false
        }
        return funcInfoInVtable.FuncSigIsMatched(curFuncInfo.GetCondition(), builder)
    }

    private func VirtualFuncShouldAddToVTableInItsOwnParent(ownParent: ClassType, alreadyIn: ClassType): Bool {
        let inheritanceList = ArrayList<ClassType>()
        let res = ownParent.GetCustomTypeDef().GetType().getOrThrow().CalculateGenericTyMapping(ownParent)
        CJC_ASSERT(res[0])
        for (ty in ownParent.GetCustomTypeDef().GetImplementedInterfaceTys()) {
            let instTy = (ReplaceRawGenericArgType(ty, res[1], builder) as ClassType).getOrThrow()
            GetAllInstantiatedParentType(instTy, builder, inheritanceList)
        }
        if (let Some(superClass) <- ownParent.GetSuperClassTy(builder: builder)) {
            GetAllInstantiatedParentType(superClass, builder, inheritanceList)
        }
        for (parent in inheritanceList) {
            if (parent == alreadyIn) {
                return false
            }
        }
        return true
    }

    private func UpdateVtable(curFuncInfo: VirtualMethodInfo, vtable: VTableInDef): Bool {
        var maybeAddNewItemToVtable = true
        for (vtableIt in vtable.GetModifiableTypeVTables()) {
            for (funcInfo in vtableIt.GetModifiableVirtualMethods()) {
                if (IsSigTypeMatched(curFuncInfo, funcInfo)) {
                    funcInfo.UpdateMethodInfo(curFuncInfo)
                    let parentTy = curFuncInfo.GetInstParentType() as ClassType
                    if (parentTy.isNone()) {
                        maybeAddNewItemToVtable = false
                    } else {
                        maybeAddNewItemToVtable = maybeAddNewItemToVtable &&
                            VirtualFuncShouldAddToVTableInItsOwnParent(parentTy.getOrThrow(),
                                vtableIt.GetSrcParentType().getOrThrow())
                    }
                    break
                }
            }
        }
        return maybeAddNewItemToVtable
    }

    private func MergeVtable(instParentTy: ClassType, vtable: VTableInDef): Unit {
        let replaceTable = GetInstMapFromDefAndExtends(instParentTy)
        let parentDef = instParentTy.GetClassDef()
        let funcsMayBeInVtable = ArrayList<Function>()
        CollectCurDefMethodsMayBeInVtable(parentDef, funcsMayBeInVtable)
        for (fn in funcsMayBeInVtable) {
            let parentType = fn.GetParentCustomTypeOrExtendedType().getOrThrow()
            let funcInfo = CreateVirtualFuncInfo(fn, parentType, replaceTable)
            let maybeAddNewItemToVtable = UpdateVtable(funcInfo, vtable)
            if (maybeAddNewItemToVtable && IsVirtualFunction(funcInfo.GetVirtualMethod().getOrThrow())) {
                vtable.AddNewItemToTypeVTable(instParentTy, funcInfo)
            }
        }
    }

    private func UpdateAbstractMethodWithImplementedMethod(vtable: VTableInDef, curParentTy: ClassType,
        abstractFuncInfo: VirtualMethodInfo): Unit {
        var done = false
        for (vtableIt in vtable.GetModifiableTypeVTables()) {
            let srcParent = vtableIt.GetSrcParentType().getOrThrow()
            if (srcParent.GetClassDef().IsClass() || srcParent == curParentTy) {
                continue
            }
            for (funcInfo in vtableIt.GetModifiableVirtualMethods()) {
                if (funcInfo.GetVirtualMethod().getOrThrow().IsPureAbstract()) {
                    continue
                }
                if (IsSigTypeMatched(funcInfo, abstractFuncInfo)) {
                    abstractFuncInfo.UpdateMethodInfo(funcInfo)
                    done = true
                    break
                }
            }
            if (done) {
                break
            }
        }
    }

    private func UpdateAbstractMethodInVtable(vtable: VTableInDef): Unit {
        for (vtableIt in vtable.GetModifiableTypeVTables()) {
            for (funcInfo in vtableIt.GetModifiableVirtualMethods()) {
                if (!funcInfo.GetVirtualMethod().getOrThrow().IsPureAbstract()) {
                    continue
                }
                UpdateAbstractMethodWithImplementedMethod(vtable, vtableIt.GetSrcParentType().getOrThrow(), funcInfo)
            }
        }
    }

    private func GetInstMapFromDefIncludeParents(def: CustomTypeDef, curType: Type): HashMap<GenericType, Type> {
        let inheritanceList = def.GetSuperTypesRecusively(builder)
        let replaceTable = HashMap<GenericType, Type>()
        for (parent in inheritanceList) {
            let fromParent = GetInstMapFromDefAndExtends(parent)
            for ((key, value) in fromParent) {
                if (!replaceTable.contains(key)) {
                    replaceTable[key] = value
                }
            }
        }
        let res = def.GetType().getOrThrow().CalculateGenericTyMapping(curType)
        for ((key, value) in replaceTable) {
            replaceTable[key] = ReplaceRawGenericArgType(value, res[1], builder)
        }
        for ((key, value) in res[1]) {
            if (!replaceTable.contains(key)) {
                replaceTable[key] = value
            }
        }
        return replaceTable
    }

    private func CollectMethodsFromAncestorInterfaceMayBeInVTable(curDef: CustomTypeDef,
        methods: ArrayList<Function>): Unit {
        for (parent in curDef.GetImplementedInterfaceDefs()) {
            CollectCurDefMethodsMayBeInVtable(parent, methods)
            CollectMethodsFromAncestorInterfaceMayBeInVTable(parent, methods)
        }
    }

    private func CollectMethodsIncludeParentsMayBeInVtable(curDef: CustomTypeDef): ArrayList<Function> {
        let methods = ArrayList<Function>()
        CollectMethodsFromAncestorInterfaceMayBeInVTable(curDef, methods)
        if (let Some(clsDef) <- (curDef as ClassDef)) {
            var superOpt = clsDef.GetSuperClassDef()
            while (let Some(superDef) <- superOpt) {
                CollectCurDefMethodsMayBeInVtable(superDef, methods)
                CollectMethodsFromAncestorInterfaceMayBeInVTable(superDef, methods)
                superOpt = superDef.GetSuperClassDef()
            }
        }
        for (fn in curDef.GetMethods()) {
            if (FuncMayBeInVtable(fn)) {
                methods.add(fn)
            }
        }
        return methods
    }

    private func CollectAllPublicAndProtectedMethods(curDef: CustomTypeDef): ArrayList<VirtualMethodInfo> {
        let allMethods = ArrayList<VirtualMethodInfo>()
        if (let Some(extendDef) <- (curDef as ExtendDef)) {
            let brotherDefs = CollectBrotherDefs(extendDef, builder)
            for (brotherDef in brotherDefs) {
                let replaceTable = GetInstMapFromDefIncludeParents(brotherDef, extendDef.GetExtendedType().getOrThrow())
                let publicFuncs = CollectMethodsIncludeParentsMayBeInVtable(brotherDef)
                for (fn in publicFuncs) {
                    let parentType = fn.GetParentCustomTypeOrExtendedType().getOrThrow()
                    let funcInfo = CreateVirtualFuncInfo(fn, parentType, replaceTable)
                    allMethods.add(funcInfo)
                }
            }
        }
                let emptyTable = HashMap<GenericType, Type>()
        for (fn in curDef.GetMethods()) {
            if (FuncMayBeInVtable(fn)) {
                let parentType = fn.GetParentCustomTypeOrExtendedType().getOrThrow()
                let funcInfo = CreateVirtualFuncInfo(fn, parentType, emptyTable)
                allMethods.add(funcInfo)
            }
        }
        return allMethods
    }

    public func GenerateVTable(customTypeDef: CustomTypeDef): Unit {
        if (customTypeDef.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
            return
        }
        let inheritanceList = customTypeDef.GetSuperTypesRecusively(builder)
        let vtable = VTableInDef()
        for (parent in inheritanceList) {
            MergeVtable(parent, vtable)
        }
        UpdateAbstractMethodInVtable(vtable)
        let publicAndProtectedMethods = CollectAllPublicAndProtectedMethods(customTypeDef)
        for (funcInfo in publicAndProtectedMethods) {
            let maybeAddNewItemToVtable = UpdateVtable(funcInfo, vtable)
            if (!maybeAddNewItemToVtable) {
                continue
            }
            if (customTypeDef.IsClassLike() && IsVirtualFunction(funcInfo.GetVirtualMethod().getOrThrow())) {
                let srcParentType = (funcInfo.GetVirtualMethod().getOrThrow().GetParentCustomTypeOrExtendedType()
                    .getOrThrow() as ClassType).getOrThrow()
                vtable.AddNewItemToTypeVTable(srcParentType, funcInfo)
            }
        }
        customTypeDef.SetVTable(vtable)
    }
}
