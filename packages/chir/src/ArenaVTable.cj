package cjcj::chir

import std.collection.*
import std.sort.sort
import cjcj::basic.Linkage as BasicLinkage
import cjcj::basic.LinkageToInt as BasicLinkageIndex
import cjcj::mangle.{DecimalToManglingNumber, OperatorTypeMangle}
import cjcj::incremental_compilation.{CompilationCache, IncreKind, VirtualWrapperDepMap}
import cjcj::utils.{CJC_ASSERT, OverflowStrategy, OverflowStrategyIndex, ProfileRecorder}

public class ArenaVTable {
    private let pkg: ChirArenaPackage
    private let types: ChirTypeArena
    private let generator: VTableGenerator
    private let wrappers = HashMap<String, FuncId>()
    private let mutWrappers = HashMap<DefId, HashMap<FuncId, ArrayList<FuncId>>>()
    private let wrappedIds = HashSet<FuncId>()
    private let wrappedOwners = HashMap<FuncId, ChirTypeId>()

    public init(pkg: ChirArenaPackage) {
        this.pkg = pkg
        types = pkg.typeArena
        generator = VTableGenerator(pkg)
    }

    public init(pkg: ChirArenaPackage, builder: CHIRBuilder) {
        this(pkg)
        let _ = builder
    }

    private func Candidates(definitions: ArrayList<CustomTypeDef>): ArrayList<DefId> {
        ArrayList<DefId>(definitions.toArray().map({ def => types.BoundDefinition(def).getOrThrow() }))
    }

    public func CreateDeclarationTables(candidateDefs: ArrayList<CustomTypeDef>, jobs: UInt64): Unit {
        CreateDeclarationTables(Candidates(candidateDefs), Int64(jobs))
    }

    public func CreateDeclarationTables(definitions: ArrayList<DefId>, jobs: Int64): Unit {
        try (recorder = ProfileRecorder("GenerateVTable", "CreateVTable")) {
            let defs = ArrayList<DefId>(definitions.toArray().filter({ id =>
                !VTableAttr(types.ReadDefinition(id), Attribute.GENERIC_INSTANTIATED)
            }))
            let results = Array<Option<VTableRows>>(defs.size, repeat: None)
            types.RunTypeWorkers(defs.size, jobs, { i, _ =>
                results[i] = Some(generator.Generate(defs[i]))
            }, { i, maps =>
                if (let Some(rows) <- results[i]) { PatchTableTypes(rows, maps.typeMap) }
            })
            for (i in 0..defs.size) {
                let rows = results[i].getOrThrow()
                let tables = ArrayList<UInt32>()
                for ((parent, entries) in rows) {
                    let methods = entries.toArray().map({ entry =>
                        var slot = entry
                        let fn = types.ReadFunction(slot.implementation)
                        slot.attrBits = fn.attrBits
                        slot.attrHigh = fn.attrHigh
                        types.AddVirtualMethod(slot)
                    })
                    tables.add(StoreTable(parent, methods))
                }
                types.UpdateDefVTable(defs[i], tables.toArray())
                for ((_, entries) in rows) {
                    for (slot in entries) { SetFinal(slot.implementation) }
                }
            }
        }
    }

    private func PatchTableTypes(rows: VTableRows, ids: Array<ChirTypeId>): Unit {
        for (i in 0..rows.size) {
            let (parent, methods) = rows[i]
            rows[i] = (ArenaRemapId(parent, ids), methods)
            for (j in 0..methods.size) {
                var slot = methods[j]
                slot.signature = ArenaRemapId(slot.signature, ids)
                slot.originalType = ArenaRemapId(slot.originalType, ids)
                slot.parent = ArenaRemapId(slot.parent, ids)
                slot.returnType = ArenaRemapId(slot.returnType, ids)
                methods[j] = slot
            }
        }
    }

    private func SetFinal(id: FuncId): Unit {
        var fn = types.ReadFunction(id)
        if (!VTablePure(fn) && !VTableAttr(fn, Attribute.VIRTUAL) && !VTableAttr(fn, Attribute.FINAL)) {
            fn.attrBits = fn.attrBits | ArenaAttr(Attribute.FINAL)
            types.SetFunction(id, fn)
        }
    }

    private func StoreTable(parent: ChirTypeId, methods: Array<UInt32>): UInt32 {
        var table = ArenaVTableSlot()
        table.parent = parent
        table.methods = types.StoreDeclarationIds(methods)
        types.AddVTable(table)
    }

    private func Ids(span: ArenaSpan): Array<UInt32> {
        Array<UInt32>(Int64(span.len), { i => types.DeclarationIdAt(span, UInt32(i)) })
    }

    private func SourceTable(owner: DefId): ArenaVTableSlot {
        let def = types.ReadDefinition(owner)
        for (i in 0..def.vtables.len) {
            let table = types.ReadVTable(types.DeclarationIdAt(def.vtables, i))
            if (table.parent == def.typeId) { return table }
        }
        ArenaVTableSlot()
    }

    public func UpdateOperatorVirFunc(declarations: Package): Unit {
        let _ = declarations
        UpdateOperatorVirFunc()
    }

    public func UpdateOperatorVirFunc(): Unit {
        let users = HashMap<DefId, ArrayList<(DefId, Int64)>>()
        let interfaces = ArrayList<DefId>()
        for (id in pkg.definitions) {
            let def = types.ReadDefinition(id)
            if (def.isInterface) { interfaces.add(id) }
            if (VTableAttr(def, Attribute.SKIP_ANALYSIS)) { continue }
            for (i in 0..def.vtables.len) {
                let table = types.ReadVTable(types.DeclarationIdAt(def.vtables, i))
                let owner = types.ReadType(table.parent).defId
                if (!users.contains(owner)) { users[owner] = ArrayList<(DefId, Int64)>() }
                users[owner].add((id, Int64(i)))
            }
        }
        sort(interfaces, by: { a: DefId, b: DefId =>
            types.ReadString(types.ReadDefinition(a).name).compare(types.ReadString(types.ReadDefinition(b).name))
        })
        for (owner in interfaces) {
            let uses = users.get(owner) ?? continue
            let source = SourceTable(owner)
            let offsets = ArrayList<Int64>()
            for (i in 0..source.methods.len) {
                let method = types.ReadVirtualMethod(types.DeclarationIdAt(source.methods, i))
                if (OverflowOperator(method, ARENA_INVALID_ID)) { offsets.add(Int64(i)) }
            }
            if (offsets.isEmpty()) { continue }
            for ((def, index) in uses) {
                let tables = Ids(types.ReadDefinition(def).vtables)
                let table = types.ReadVTable(tables[index])
                let methods = ArrayList<UInt32>(Ids(table.methods))
                for (offset in offsets) { SplitOperator(def, methods, offset) }
                tables[index] = StoreTable(table.parent, methods.toArray())
                types.UpdateDefVTable(def, tables)
            }
        }
    }

    private func Integer(ty: ChirTypeId): Bool {
        let kind = types.ReadType(ty).kind
        kind >= UInt8(TypeKindIndex(TypeKind.TYPE_INT8)) && kind <= UInt8(TypeKindIndex(TypeKind.TYPE_UINT_NATIVE))
    }

    private func OperatorArgs(method: ArenaVirtualMethodSlot): ArrayList<ChirTypeId> {
        let args = VTableParams(types, method.signature)
        if (!ArenaOptAttr(method.attrBits, method.attrHigh, Attribute.STATIC)) { args.remove(at: 0) }
        args
    }

    private func OverflowOperator(method: ArenaVirtualMethodSlot, self: ChirTypeId): Bool {
        let name = types.ReadString(method.name)
        let args = OperatorArgs(method)
        let ret = method.returnType
        if (self != ARENA_INVALID_ID) {
            if (!Integer(self) || !Integer(ret)) { return false }
            return (args.size == 1 && args[0] == self && ret == self && IsOverflowOperator(name)) ||
                (args.isEmpty() && name == "-")
        }
        let integerLike = { ty: ChirTypeId => Integer(ty) || ArenaOptKind(types, ty, TypeKind.TYPE_GENERIC) }
        integerLike(ret) && ((args.size == 1 && IsOverflowOperator(name) && integerLike(args[0])) ||
            (args.isEmpty() && name == "-"))
    }

    private func SplitOperator(def: DefId, methods: ArrayList<UInt32>, index: Int64): Unit {
        let entry = types.ReadVirtualMethod(methods[index])
        let self = VTableDefType(types.ReadDefinition(def))
        let name = types.ReadString(entry.name)
        for (strategy in [OverflowStrategy.WRAPPING, OverflowStrategy.THROWING, OverflowStrategy.SATURATING]) {
            var slot = entry
            slot.name = types.strings.Intern(OverflowStrategyPrefix(strategy) + name)
            if (OverflowOperator(entry, self)) {
                slot.implementation = EmitOperator(def, name, strategy, OperatorArgs(entry).size == 1)
                slot.originalType = types.ReadFunction(slot.implementation).signature
                slot.parent = self
            }
            if (strategy == OverflowStrategy.SATURATING) {
                slot.originalType = types.ReadFunction(slot.implementation).signature
                methods[index] = types.AddVirtualMethod(slot)
            } else { methods.add(types.AddVirtualMethod(slot)) }
            SetFinal(slot.implementation)
        }
    }

    private func EmitOperator(owner: DefId, name: String, strategy: OverflowStrategy, binary: Bool): FuncId {
        let self = types.ReadDefinition(owner).extendedType
        let symbol = ArenaMangleOverflowOpName(types, name, strategy, self, binary)
        if (let Some(id) <- wrappers.get(symbol)) { return id }
        let args = ArrayList<ChirTypeId>([self])
        if (binary) { args.add(self) }
        var fn = FuncSlot()
        fn.signature = VTableSignature(types, args, self)
        fn.defined = true
        for (attr in [Attribute.NO_REFLECT_INFO, Attribute.NO_DEBUG_INFO, Attribute.COMPILER_ADD, Attribute.OPERATOR,
            Attribute.VIRTUAL, Attribute.FINAL]) { fn = VTableSetAttr(fn, attr, true) }
        let id = Register(owner, fn, symbol, OverflowStrategyPrefix(strategy) + name, BasicLinkage.INTERNAL)
        let (body, entry, params) = ArenaCreateFunctionBody(pkg, id)
        let storage = AllocateReturn(body, entry, params, self, ArenaRefType(types, self))
        let value = body.CreateValue(ARENA_LOCAL, self)
        body.AppendExpr(entry, if (binary) { ArenaOperatorKind(name) } else { ExprKind.NEG }, params, result: value,
            payload: [UInt64(OverflowStrategyIndex(strategy))])
        body.AppendExpr(entry, ExprKind.STORE, [value, storage])
        body.AppendExpr(entry, ExprKind.EXIT, [])
        pkg.AddFunctionBody(id, body)
        id
    }

    private func Register(owner: DefId, row: FuncSlot, symbol: String, source: String, linkage: BasicLinkage,
        raw!: FuncId = ARENA_INVALID_ID): FuncId {
        var fn = row
        fn.owner = owner
        fn.name = types.strings.Intern("@" + symbol)
        fn.sourceName = types.strings.Intern(source)
        fn.linkageName = types.strings.Intern("")
        fn.packageName = types.ReadDefinition(owner).packageName
        fn.linkage = UInt8(BasicLinkageIndex(linkage))
        let id = types.AddFunction(fn)
        types.AddDefMethod(owner, id)
        wrappers[symbol] = id
        let annotations = ArrayList<ArenaAnnotationSlot>()
        if (raw != ARENA_INVALID_ID) {
            annotations.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD, UInt64(raw)))
            wrappedIds.add(id)
        }
        annotations.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO, UInt64(fn.linkage)))
        annotations.add(ArenaAnnotationSlot(CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(SkipKindIndex(SkipKind.NO_SKIP))))
        var extra = WireDeclExtra()
        extra.factory = types.strings.Intern("none")
        extra.annotations = pkg.wireMetadata.annotations.Append(annotations.toArray())
        pkg.wireMetadata.funcs[id] = extra
        if (!fn.defined) { ArenaPublishDeclaration(pkg, id) }
        id
    }

    public func CreateWrapperBodies(definitions: ArrayList<CustomTypeDef>, targetIsWin!: Bool = false,
        incrementalKind!: IncreKind = IncreKind.INVALID, cache!: CompilationCache = CompilationCache(),
        currentWrappers!: VirtualWrapperDepMap = VirtualWrapperDepMap(),
        deletedWrappers!: VirtualWrapperDepMap = VirtualWrapperDepMap(), jobs!: Int64 = 1): Unit {
        CreateWrapperBodiesForDefs(Candidates(definitions), targetIsWin: targetIsWin, incrementalKind: incrementalKind,
            cache: cache, currentWrappers: currentWrappers, deletedWrappers: deletedWrappers, jobs: jobs)
    }

    public func CreateWrapperBodiesForDefs(definitions: ArrayList<DefId>, targetIsWin!: Bool = false,
        incrementalKind!: IncreKind = IncreKind.INVALID, cache!: CompilationCache = CompilationCache(),
        currentWrappers!: VirtualWrapperDepMap = VirtualWrapperDepMap(),
        deletedWrappers!: VirtualWrapperDepMap = VirtualWrapperDepMap(), jobs!: Int64 = 1): Unit {
        currentWrappers.clear()
        deletedWrappers.clear()
        let emit = ArrayList<() -> ChirFuncArena>()
        for (id in definitions) {
            let def = types.ReadDefinition(id)
            let self = VTableDefType(def)
            let tables = Ids(def.vtables)
            var changed = false
            for (i in 0..tables.size) {
                let table = types.ReadVTable(tables[i])
                if (self == table.parent || VTableAttr(def, Attribute.SKIP_ANALYSIS)) { continue }
                let decl = SourceTable(types.ReadType(table.parent).defId)
                let methods = Ids(table.methods)
                var replaced = false
                for (j in 0..methods.size) {
                    var slot = types.ReadVirtualMethod(methods[j])
                    let raw = types.ReadFunction(slot.implementation)
                    if (VTablePure(raw)) { continue }
                    let inherited = types.ReadVirtualMethod(types.DeclarationIdAt(decl.methods, UInt32(j)))
                    let wrapper = if (NeedsWrapper(raw, inherited, self)) {
                        let fn = CreateVirtualWrapper(id, table.parent, slot, inherited, targetIsWin, emit)
                        slot.implementation = fn
                        slot.originalType = types.ReadFunction(fn).signature
                        slot.parent = self
                        methods[j] = types.AddVirtualMethod(slot)
                        replaced = true
                        Some(fn)
                    } else { None<FuncId> }
                    if (incrementalKind != IncreKind.INVALID && raw.linkageName != ARENA_INVALID_ID) {
                        let name = types.ReadString(raw.linkageName)
                        if (name.isEmpty()) { continue }
                        if (let Some(fn) <- wrapper) { currentWrappers[name] = ArenaSymbolName(types, types.ReadFunction(fn).name) }
                        if (incrementalKind == IncreKind.INCR && (let Some(old) <- cache.virtualFuncDep.get(name)) &&
                            currentWrappers.get(name) != Some(old)) { deletedWrappers[name] = old }
                    }
                }
                if (replaced) { tables[i] = StoreTable(table.parent, methods); changed = true }
            }
            if (changed) { types.UpdateDefVTable(id, tables) }
        }
        for (id in definitions) {
            let def = types.ReadDefinition(id)
            let self = VTableDefType(def)
            for (tableId in Ids(def.vtables)) {
                let table = types.ReadVTable(tableId)
                let source = SourceTable(types.ReadType(table.parent).defId)
                for (i in 0..table.methods.len) {
                    let slot = types.ReadVirtualMethod(types.DeclarationIdAt(table.methods, i))
                    let fn = slot.implementation
                    if (VTablePure(types.ReadFunction(fn))) { continue }
                    SetFinal(fn)
                    if (i < source.methods.len) {
                        var row = types.ReadFunction(fn)
                        row.sourceSignature = types.ReadVirtualMethod(types.DeclarationIdAt(source.methods, i)).originalType
                        types.SetFunction(fn, row)
                    }
                    if (!VTableAttr(def, Attribute.SKIP_ANALYSIS) && ArenaOptKind(types, self, TypeKind.TYPE_STRUCT) &&
                        (def.extendedType != ARENA_INVALID_ID || def.parents.len > 0)) {
                        CreateMutWrapper(id, table.parent, slot, emit)
                    }
                }
            }
        }
        let bodies = types.WithReadOnlyTypes({ =>
            MapPassInputs<() -> ChirFuncArena, ChirFuncArena>(emit, jobs, { build => build() })
        })
        for (body in bodies) { pkg.AddFunctionBody(body.FunctionId(), body) }
    }

    private func ClassOrArray(ty: ChirTypeId): Bool {
        ArenaOptKind(types, ty, TypeKind.TYPE_CLASS) || ArenaOptKind(types, ty, TypeKind.TYPE_RAWARRAY)
    }

    private func NeedsWrapper(fn: FuncSlot, inherited: ArenaVirtualMethodSlot, self: ChirTypeId): Bool {
        if (!ClassOrArray(self) && !VTableAttr(fn, Attribute.STATIC)) { return true }
        let owner = VTableDefType(types.ReadDefinition(fn.owner))
        if (owner != self && ArenaOptIsGenericRelated(types, owner) && !generator.Subtype(owner, inherited.parent)) {
            return true
        }
        let sig = inherited.originalType
        let count = types.ReadType(sig).argLen
        ArenaRequire(count == types.ReadType(fn.signature).argLen, "virtual method arity differs from source")
        for (i in 0..count) {
            if (!VTableAbiMatch(types, types.TypeArgument(sig, i), types.TypeArgument(fn.signature, i), i + 1 == count)) {
                return true
            }
        }
        false
    }

    private func WrapperGenerics(span: ArenaSpan, symbol: String, bindings: VTableBindings): Array<ChirTypeId> {
        let raw = Ids(span)
        let fresh = Array<ChirTypeId>(raw.size, { i =>
            let source = "fT" + i.toString()
            var row = TypeSlot()
            row.kind = UInt8(TypeKindIndex(TypeKind.TYPE_GENERIC))
            row.binderId = types.ReserveBinder()
            row.nameId = types.strings.Intern(symbol + "_" + source)
            row.auxBits = UInt64(types.strings.Intern(source))
            let id = types.InternType(row, [])
            bindings[raw[i]] = id
            id
        })
        for (i in 0..raw.size) {
            let count = types.ReadType(raw[i]).auxLen
            if (count > 0) {
                types.SetTypeAuxiliary(fresh[i], Array<ChirTypeId>(Int64(count), { j =>
                    ArenaOptSubstitute(types, types.TypeAuxiliary(raw[i], UInt32(j)), bindings)
                }))
            }
        }
        fresh
    }

    private func BoxIfNeeded(ty: ChirTypeId): ChirTypeId {
        if (ArenaOptKind(types, ty, TypeKind.TYPE_REFTYPE)) { return ty }
        ArenaRefType(types, VTableType(types, TypeKind.TYPE_BOXTYPE, [ty]))
    }

    private func WrapperRow(raw: FuncSlot, sig: ChirTypeId, generics: Array<ChirTypeId>, imported: Bool): FuncSlot {
        var row = FuncSlot()
        row.signature = sig
        row.genericParams = types.StoreDeclarationIds(generics)
        row.attrBits = raw.attrBits
        row.attrHigh = raw.attrHigh
        row.defined = !imported
        row = VTableSetAttr(row, Attribute.IMPORTED, imported)
        VTableSetAttr(row, Attribute.NO_REFLECT_INFO, true)
    }

    private func FromExtend(def: DefId, parent: DefId): Bool {
        let seen = HashSet<DefId>()
        let work = ArrayList<DefId>([def])
        while (!work.isEmpty()) {
            let id = work.remove(at: work.size - 1)
            if (id == parent) { return false }
            if (!seen.add(id)) { continue }
            for (ty in generator.DirectParents(types.ReadDefinition(id), VTableBindings())) {
                work.add(types.ReadType(ty).defId)
            }
        }
        true
    }

    private func CreateVirtualWrapper(id: DefId, parent: ChirTypeId, slot: ArenaVirtualMethodSlot,
        inherited: ArenaVirtualMethodSlot, windows: Bool, emit: ArrayList<() -> ChirFuncArena>): FuncId {
        let raw = types.ReadFunction(slot.implementation)
        let def = types.ReadDefinition(id)
        let symbol = ArenaMangleVirtualFuncName(types, raw, def, parent, true)
        if (let Some(existing) <- wrappers.get(symbol)) { return existing }
        let base = types.ReadDefinition(types.ReadType(parent).defId)
        let bindings = VTableBindings()
        ArenaOptBind(types, base.typeId, parent, bindings)
        let generics = WrapperGenerics(inherited.genericParams, symbol, bindings)
        let orig = inherited.originalType
        let inst = ArenaOptSubstitute(types, orig, bindings)
        let params = VTableParams(types, inst)
        let isStatic = VTableAttr(raw, Attribute.STATIC)
        let self = VTableDefType(def)
        for (i in 0..params.size) {
            if (i == 0 && !isStatic) { continue }
            if (!VTableAbiMatch(types, params[i], types.TypeArgument(orig, UInt32(i)), false)) {
                params[i] = BoxIfNeeded(params[i])
            }
        }
        let instRet = ArenaFuncResult(types, inst)
        let ret = if (VTableAbiMatch(types, instRet, ArenaFuncResult(types, orig), true)) { instRet }
            else { BoxIfNeeded(instRet) }
        let expected = params.toArray().map({ ty => VTableUnbox(types, ty) })
        if (!isStatic) {
            let modal = types.ReadType(ArenaOptStripRefs(types, types.TypeArgument(raw.signature, 0))).modal
            let receiver = if (ClassOrArray(self)) { self } else { generator.anyTypeId }
            ArenaRequire(receiver != ARENA_INVALID_ID, "std.core.Any is missing from the arena")
            params[0] = ArenaOptWithModal(types, ArenaRefType(types, receiver), modal)
            var rawSelf = slot.parent
            if (ClassOrArray(rawSelf) || (ArenaOptKind(types, rawSelf, TypeKind.TYPE_STRUCT) && VTableAttr(raw, Attribute.MUT))) {
                rawSelf = ArenaRefType(types, rawSelf)
            }
            expected[0] = if (modal == 0) { rawSelf } else { ArenaOptWithModal(types, rawSelf, modal) }
        }
        let viaExtend = FromExtend(id, types.ReadType(parent).defId)
        let imported = VTableAttr(def, Attribute.IMPORTED) && VTableAttr(base, Attribute.IMPORTED) && !viaExtend
        let row = VTableSetAttr(WrapperRow(raw, VTableSignature(types, params, ret), generics, imported),
            Attribute.NO_DEBUG_INFO, true)
        let linkage = if (!viaExtend) { BasicLinkage.EXTERNAL } else if (windows) { BasicLinkage.INTERNAL }
            else { BasicLinkage.WEAK_ODR }
        let fn = Register(id, row, symbol, "", linkage, raw: slot.implementation)
        wrappedOwners[fn] = slot.parent
        if (!imported) {
            let receiver = if (ClassOrArray(self)) { ArenaRefType(types, self) } else { self }
            let rawRet = ArenaFuncResult(types, raw.signature)
            let callRet = if (ArenaOptIsGenericRelated(types, rawRet)) { VTableUnbox(types, ret) } else { rawRet }
            let returnRef = ArenaRefType(types, ret)
            let loc = ArenaFunctionDebugLocation(pkg, slot.implementation)
            let path = if (loc == INVALID_LOCATION) { ARENA_INVALID_ID } else { types.strings.Intern(loc.GetAbsPath()) }
            emit.add({ =>
                let (body, entry, args) = ArenaCreateFunctionBody(pkg, fn)
                let storage = AllocateReturn(body, entry, args, ret, returnRef)
                let adapted = Array<ValId>(args.size, { i => Adapt(body, entry, args[i], params[i], expected[i]) })
                let result = ArenaEmitCall(body, entry, slot.implementation, adapted, receiver: receiver,
                    instTypes: generics, resultType: callRet, loc: body.EncodeLocationWithPath(loc, path))
                body.AppendExpr(entry, ExprKind.STORE, [Adapt(body, entry, result, callRet, ret), storage])
                body.AppendExpr(entry, ExprKind.EXIT, [])
                body
            })
        }
        fn
    }

    private func CreateMutWrapper(id: DefId, parent: ChirTypeId, slot: ArenaVirtualMethodSlot,
        emit: ArrayList<() -> ChirFuncArena>): Unit {
        var current = slot.implementation
        while (let Some(extra) <- pkg.wireMetadata.funcs.get(current)) {
            let original = VTableAnnotation(pkg, extra, CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD) ?? break
            current = UInt32(original)
        }
        let rawId = current
        let raw = types.ReadFunction(rawId)
        let def = types.ReadDefinition(id)
        let self = VTableDefType(def)
        let receiverDef = types.ReadType(self).defId
        if (!VTableAttr(raw, Attribute.MUT) || raw.owner == id ||
            (def.extendedType != ARENA_INVALID_ID && raw.owner == receiverDef)) { return }
        let name = ArenaMangleVirtualFuncName(types, raw, def, parent, false)
        if (wrappers.contains(name)) { return }
        let bindings = VTableBindings()
        let rawSelf = ArenaOptStripRefs(types, types.TypeArgument(raw.signature, 0))
        let rawOwner = VTableDefType(types.ReadDefinition(raw.owner))
        let instantiated = wrappedOwners.get(slot.implementation) ?? slot.parent
        if (!ArenaOptBind(types, rawOwner, instantiated, bindings)) {
            bindings.clear()
            // A wrapper imported from the wire may already have replaced the owner.
            for (ty in generator.Ancestors(def, VTableBindings())) {
                if (types.ReadType(ty).defId == raw.owner && generator.Subtype(ty, parent)) {
                    ArenaOptBind(types, rawOwner, ty, bindings)
                    break
                }
            }
        }
        let generics = WrapperGenerics(raw.genericParams, name, bindings)
        let inst = ArenaOptSubstitute(types, raw.signature, bindings)
        let params = VTableParams(types, inst)
        let parameter = ArenaRefType(types, self)
        params[0] = parameter
        let ret = ArenaFuncResult(types, inst)
        let imported = VTableAttr(def, Attribute.IMPORTED)
        let row = VTableSetAttr(WrapperRow(raw, VTableSignature(types, params, ret), generics, imported),
            Attribute.VIRTUAL, false)
        let fn = Register(id, row, name, "", BasicLinkage.EXTERNAL, raw: rawId)
        if (!mutWrappers.contains(receiverDef)) { mutWrappers[receiverDef] = HashMap<FuncId, ArrayList<FuncId>>() }
        let byCallee = mutWrappers[receiverDef]
        if (!byCallee.contains(rawId)) { byCallee[rawId] = ArrayList<FuncId>() }
        byCallee[rawId].add(fn)
        if (imported) { return }
        let receiver = ArenaRefType(types, ArenaOptSubstitute(types, rawSelf, bindings))
        let fields = ArenaLayoutTypes(types, self)
        let returnRef = ArenaRefType(types, ret)
        emit.add({ =>
            let (body, entry, args) = ArenaCreateFunctionBody(pkg, fn)
            let storage = AllocateReturn(body, entry, args, ret, returnRef)
            let adapted = args.clone()
            adapted[0] = Adapt(body, entry, args[0], parameter, receiver)
            let result = ArenaEmitCall(body, entry, rawId, adapted, receiver: self, resultType: ret, instTypes: generics)
            body.AppendExpr(entry, ExprKind.STORE, [result, storage])
            let updated = Adapt(body, entry, adapted[0], receiver, parameter)
            let value = body.CreateValue(ARENA_LOCAL, self)
            body.AppendExpr(entry, ExprKind.LOAD, [updated], result: value)
            for (i in 0..fields.size) {
                let field = body.CreateValue(ARENA_LOCAL, fields[i])
                body.AppendExpr(entry, ExprKind.FIELD, [value], result: field, payload: [UInt64(i)])
                body.AppendExpr(entry, ExprKind.STORE_ELEMENT_REF, [field, args[0]], payload: [UInt64(i)])
            }
            body.AppendExpr(entry, ExprKind.EXIT, [])
            body
        })
    }

    private func AllocateReturn(body: ChirFuncArena, entry: BlockId, params: Array<ValId>, ty: ChirTypeId,
        returnRef: ChirTypeId): ValId {
        let storage = body.CreateValue(ARENA_LOCAL, returnRef)
        body.AppendExpr(entry, ExprKind.ALLOCATE, [], result: storage, payload: [UInt64(ty)])
        body.SetGroupParameters(body.RootGroup(), params, returnValue: storage)
        storage
    }

    private func Adapt(body: ChirFuncArena, entry: BlockId, arg: ValId, source: ChirTypeId, target: ChirTypeId): ValId {
        if (source == target || ArenaOptKind(types, source, TypeKind.TYPE_NOTHING)) { return arg }
        let from = ArenaOptStripRefs(types, source)
        let to = ArenaOptStripRefs(types, target)
        let fromKind = ArenaWireTypeKind(types.ReadType(from).kind)
        let toKind = ArenaWireTypeKind(types.ReadType(to).kind)
        let sourceRef = ArenaOptKind(types, source, TypeKind.TYPE_REFTYPE)
        let targetRef = ArenaOptKind(types, target, TypeKind.TYPE_REFTYPE)
        let result = body.CreateValue(ARENA_LOCAL, target)
        var value = arg
        let kind = if (ArenaOptIsValueKind(fromKind) && targetRef && ArenaOptIsReferenceKind(toKind)) {
            if (sourceRef) {
                value = body.CreateValue(ARENA_LOCAL, from)
                body.AppendExpr(entry, ExprKind.LOAD, [arg], result: value)
            }
            ExprKind.BOX
        } else if (sourceRef && ArenaOptIsReferenceKind(fromKind) && ArenaOptIsValueKind(toKind)) {
            if (targetRef) { ExprKind.UNBOX_TO_REF } else { ExprKind.UNBOX_TO_VALUE }
        } else if (VTableUnbox(types, source) == target) {
            ExprKind.UNBOX_TO_VALUE
        } else if (VTableUnbox(types, target) == source) {
            ExprKind.BOX
        } else if (WrapperGenericCast(source, target)) {
            ExprKind.CAST_TO_GENERIC
        } else if (WrapperGenericCast(target, source)) {
            ExprKind.CAST_TO_CONCRETE
        } else if (!sourceRef && !targetRef && ArenaOptIsNumericKind(fromKind) && ArenaOptIsNumericKind(toKind)) {
            ExprKind.NUMERIC_CAST
        } else {
            if (sourceRef && ArenaOptKind(types, from, TypeKind.TYPE_GENERIC)) {
                value = body.CreateValue(ARENA_LOCAL, from)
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

    private func WrapperGenericCast(source: ChirTypeId, target: ChirTypeId): Bool {
        let tupleOrUInt = { ty: ChirTypeId =>
            let kind = types.ReadType(ty).kind
            ArenaOptKind(types, ty, TypeKind.TYPE_TUPLE) || (kind >= UInt8(TypeKindIndex(TypeKind.TYPE_UINT8)) &&
                kind <= UInt8(TypeKindIndex(TypeKind.TYPE_UINT_NATIVE)))
        }
        let structArray = { ty: ChirTypeId =>
            let base = if (ArenaOptKind(types, ty, TypeKind.TYPE_REFTYPE)) { types.TypeArgument(ty, 0) } else { ty }
            if (!ArenaOptKind(types, base, TypeKind.TYPE_STRUCT)) { return false }
            let def = types.ReadDefinition(types.ReadType(base).defId)
            types.ReadString(def.packageName) == "std.core" && types.ReadString(def.sourceName) == "Array"
        }
        if ((ArenaOptKind(types, source, TypeKind.TYPE_ENUM) && tupleOrUInt(target)) ||
            (ArenaOptKind(types, target, TypeKind.TYPE_ENUM) && tupleOrUInt(source)) ||
            (structArray(source) && structArray(target))) { return false }
        !ArenaOptHasGenericInNonFuncScope(types, source) && ArenaOptHasGenericInNonFuncScope(types, target)
    }

    public func UpdateFuncCall(jobs!: Int64 = 1): Unit {
        pkg.typeArena.WithReadOnlyTypes({ =>
            ArenaForEachFunction(pkg, jobs, { _, body => UpdateCalls(body) })
        })
    }

    private func UpdateCalls(body: ChirFuncArena): Unit {
        body.Unfreeze()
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
                    let receiver = ArenaStripRefs(types, ArenaCallPayload(body, body.Payload(expr)).receiver)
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
        let args = ArenaCallPayload(body, body.Payload(expr)).typeArgs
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
                bindings[types.ReadType(param).binderId] = args.At(body, i)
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
            if (let Some(previous) <- bindings.get(lhs.binderId)) { return ArenaOptSameType(types, previous, actual) }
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

private type VTableRows = ArrayList<(ChirTypeId, ArrayList<ArenaVirtualMethodSlot>)>
private type VTableBindings = HashMap<ChirTypeId, ChirTypeId>

private func VTableType(types: ChirTypeArena, kind: TypeKind, args: Array<ChirTypeId>): ChirTypeId {
    var row = TypeSlot()
    row.kind = UInt8(TypeKindIndex(kind))
    types.ResolveOptType(row, args)
}

private func VTableParams(types: ChirTypeReader, sig: ChirTypeId): ArrayList<ChirTypeId> {
    ArrayList<ChirTypeId>(Array<ChirTypeId>(Int64(types.ReadType(sig).argLen) - 1, { i =>
        types.TypeArgument(sig, UInt32(i))
    }))
}

private func VTableSignature(types: ChirTypeArena, params: ArrayList<ChirTypeId>, ret: ChirTypeId): ChirTypeId {
    let args = params.clone()
    args.add(ret)
    VTableType(types, TypeKind.TYPE_FUNC, args.toArray())
}

private func VTableUnbox(types: ChirTypeReader, ty: ChirTypeId): ChirTypeId {
    if (ArenaOptKind(types, ty, TypeKind.TYPE_REFTYPE)) {
        let base = types.TypeArgument(ty, 0)
        if (ArenaOptKind(types, base, TypeKind.TYPE_BOXTYPE)) { return types.TypeArgument(base, 0) }
    }
    ty
}

private func VTableDefType(def: DefSlot): ChirTypeId {
    if (def.extendedType != ARENA_INVALID_ID) { def.extendedType } else { def.typeId }
}

private func VTableAttr(fn: FuncSlot, attr: Attribute): Bool { ArenaOptAttr(fn.attrBits, fn.attrHigh, attr) }
private func VTableAttr(def: DefSlot, attr: Attribute): Bool { ArenaOptAttr(def.attrBits, def.attrHigh, attr) }
private func VTablePure(fn: FuncSlot): Bool { !fn.defined && VTableAttr(fn, Attribute.ABSTRACT) }

private func VTableAnnotation(pkg: ChirArenaPackage, extra: WireDeclExtra, kind: UInt8): Option<UInt64> {
    for (i in 0..extra.annotations.len) {
        let annotation = pkg.wireMetadata.annotations[extra.annotations.start + i]
        if (annotation.present && annotation.kind == kind) { return annotation.bits }
    }
    None
}

private func VTableParamEquivalent(pkg: ChirArenaPackage, decl: ChirTypeId, actual: ChirTypeId): Bool {
    let types = pkg.typeArena
    if (ArenaOptSameType(types, decl, actual) || ArenaOptKind(types, actual, TypeKind.TYPE_NOTHING)) { return true }
    let declUnboxed = VTableUnbox(types, decl)
    if (declUnboxed != decl && ArenaOptSameType(types, declUnboxed, actual)) { return true }
    let actualUnboxed = VTableUnbox(types, actual)
    if (actualUnboxed != actual && ArenaOptSameType(types, decl, actualUnboxed)) { return true }
    let child = types.ReadType(ArenaOptStripRefs(types, actual))
    let parent = ArenaOptStripRefs(types, decl)
    let base = types.ReadType(parent)
    if (child.defId == ARENA_INVALID_ID || base.defId == ARENA_INVALID_ID || child.argLen != 0 ||
        base.argLen == 0 || !ArenaOptSameType(types, types.ReadDefinition(child.defId).superClass, parent)) { return false }
    for (id in [child.defId, base.defId]) {
        if (!VTableAttr(types.ReadDefinition(id), Attribute.ABSTRACT)) { return false }
        let extra = pkg.wireMetadata.defs.get(id) ?? return false
        if (VTableAnnotation(pkg, extra, CHIRFB_ANNOTATION_IS_AUTO_ENV_CLASS) != Some(1u64)) { return false }
    }
    true
}

private func ArenaFuncSigIsMatched(pkg: ChirArenaPackage, slot: ArenaVirtualMethodSlot,
    candidate: ArenaVirtualMethodSlot): Bool {
    let types = pkg.typeArena
    if (slot.name != candidate.name || slot.genericParams.len != candidate.genericParams.len ||
        types.ReadType(slot.signature).argLen != types.ReadType(candidate.signature).argLen) { return false }
    let isStatic = ArenaOptAttr(slot.attrBits, slot.attrHigh, Attribute.STATIC)
    if (isStatic != ArenaOptAttr(candidate.attrBits, candidate.attrHigh, Attribute.STATIC) ||
        (VTablePure(types.ReadFunction(candidate.implementation)) && !VTablePure(types.ReadFunction(slot.implementation)))) {
        return false
    }
    let bindings = VTableBindings()
    for (i in 0..slot.genericParams.len) {
        bindings[types.DeclarationIdAt(slot.genericParams, i)] = types.DeclarationIdAt(candidate.genericParams, i)
    }
    for (i in 0..types.ReadType(slot.signature).argLen - 1) {
        let declared = ArenaOptSubstitute(types, types.TypeArgument(slot.signature, i), bindings)
        let actual = types.TypeArgument(candidate.signature, i)
        if (i == 0 && !isStatic) {
            if (types.ReadType(ArenaOptStripRefs(types, declared)).modal !=
                types.ReadType(ArenaOptStripRefs(types, actual)).modal) { return false }
        } else if (!VTableParamEquivalent(pkg, declared, actual)) { return false }
    }
    true
}

private func VTableOverride(slot: ArenaVirtualMethodSlot, method: ArenaVirtualMethodSlot): ArenaVirtualMethodSlot {
    var result = method
    result.name = slot.name
    result.signature = slot.signature
    result.genericParams = slot.genericParams
    result
}

private class VTableGenerator {
    let pkg: ChirArenaPackage
    let types: ChirTypeArena
    let extendsByDef = HashMap<DefId, ArrayList<DefId>>()
    let extendsByBuiltinKind = HashMap<UInt8, ArrayList<DefId>>()
    let unit: ChirTypeId
    var anyTypeId = ARENA_INVALID_ID

    init(pkg: ChirArenaPackage) {
        this.pkg = pkg
        types = pkg.typeArena
        unit = ArenaPrimitive(types, TypeKind.TYPE_UNIT)
        for (id in 0..types.DefinitionCount()) {
            let def = types.ReadDefinition(id)
            if (def.packageName != ARENA_INVALID_ID && def.sourceName != ARENA_INVALID_ID &&
                types.ReadString(def.packageName) == "std.core" && types.ReadString(def.sourceName) == "Any") {
                anyTypeId = def.typeId
            }
            if (def.extendedType == ARENA_INVALID_ID || VTableAttr(def, Attribute.GENERIC_INSTANTIATED)) { continue }
            let target = types.ReadType(def.extendedType)
            if (target.defId != ARENA_INVALID_ID) {
                if (!extendsByDef.contains(target.defId)) { extendsByDef[target.defId] = ArrayList<DefId>() }
                extendsByDef[target.defId].add(id)
            } else {
                // All CPointer<T> extensions share the CPointer<Unit> registry bucket.
                if (!extendsByBuiltinKind.contains(target.kind)) { extendsByBuiltinKind[target.kind] = ArrayList<DefId>() }
                extendsByBuiltinKind[target.kind].add(id)
            }
        }
    }

    func Extensions(ty: ChirTypeId): ArrayList<DefId> {
        let row = types.ReadType(ty)
        if (row.defId != ARENA_INVALID_ID) { return extendsByDef.get(row.defId) ?? ArrayList<DefId>() }
        let extensions = extendsByBuiltinKind.get(row.kind) ?? return ArrayList<DefId>()
        if (ArenaOptKind(types, ty, TypeKind.TYPE_CPOINTER)) { return extensions }
        return ArrayList<DefId>(extensions.toArray().filter({ id =>
            ArenaOptSameTypeIgnoringModal(types, types.ReadDefinition(id).extendedType, ty)
        }))
    }

    func DirectParents(def: DefSlot, bindings: VTableBindings): ArrayList<ChirTypeId> {
        let result = ArrayList<ChirTypeId>()
        for (i in 0..def.parents.len) {
            let parent = types.DeclarationIdAt(def.parents, i)
            if (parent != def.superClass) { result.add(ArenaOptSubstitute(types, parent, bindings)) }
        }
        if (def.superClass != ARENA_INVALID_ID) { result.add(ArenaOptSubstitute(types, def.superClass, bindings)) }
        result
    }

    private func InstanceParents(ty: ChirTypeId, checking: HashSet<UInt64>): ArrayList<ChirTypeId> {
        let parents = ArrayList<ChirTypeId>()
        for (id in Extensions(ty)) {
            let ext = types.ReadDefinition(id)
            let bindings = VTableBindings()
            // Builtin extensions are registered on the underlying data type.
            let target = if (types.ReadType(ty).defId == ARENA_INVALID_ID) {
                ArenaOptWithModal(types, ty, types.ReadType(ext.extendedType).modal)
            } else { ty }
            if (!ArenaOptBind(types, ext.extendedType, target, bindings)) { continue }
            var applicable = true
            for ((param, actual) in bindings) {
                for (i in 0..types.ReadType(param).auxLen) {
                    let bound = ArenaOptSubstitute(types, types.TypeAuxiliary(param, i), bindings)
                    if (!Subtype(actual, bound, checking)) { applicable = false; break }
                }
                if (!applicable) { break }
            }
            if (applicable) { parents.add(all: DirectParents(ext, bindings)) }
        }
        let owner = types.ReadType(ty).defId
        if (owner != ARENA_INVALID_ID) {
            let def = types.ReadDefinition(owner)
            let bindings = VTableBindings()
            ArenaOptBind(types, def.typeId, ty, bindings)
            parents.add(all: DirectParents(def, bindings))
        }
        parents
    }

    private func VisitParent(ty: ChirTypeId, seen: HashSet<ChirTypeId>, order: ArrayList<ChirTypeId>): Unit {
        if (!seen.add(ty)) { return }
        for (parent in InstanceParents(ty, HashSet<UInt64>())) { VisitParent(parent, seen, order) }
        order.add(ty)
    }

    func Subtype(child: ChirTypeId, parent: ChirTypeId): Bool {
        Subtype(child, parent, HashSet<UInt64>())
    }

    private func Subtype(child: ChirTypeId, parent: ChirTypeId, checking: HashSet<UInt64>): Bool {
        if (child == ARENA_INVALID_ID || parent == ARENA_INVALID_ID) { return false }
        if (ArenaOptKind(types, child, TypeKind.TYPE_REFTYPE) && ArenaOptKind(types, parent, TypeKind.TYPE_REFTYPE)) {
            return Subtype(types.TypeArgument(child, 0), types.TypeArgument(parent, 0), checking)
        }
        let childDeref = ArenaOptStripRefs(types, child)
        let parentDeref = ArenaOptStripRefs(types, parent)
        if (ArenaOptSameType(types, childDeref, parentDeref)) { return ArenaOptSameType(types, child, parent) }
        if (ArenaOptKind(types, childDeref, TypeKind.TYPE_NOTHING) || parentDeref == anyTypeId) { return true }
        if (ArenaOptKind(types, childDeref, TypeKind.TYPE_INVALID) ||
            ArenaOptKind(types, parentDeref, TypeKind.TYPE_INVALID) || ArenaOptKind(types, parentDeref, TypeKind.TYPE_GENERIC)) {
            return false
        }

        let key = (UInt64(child) << 32) | UInt64(parent)
        if (!checking.add(key)) { return false }
        try {
            if (ArenaOptKind(types, parentDeref, TypeKind.TYPE_CLASS)) {
                let base = types.ReadDefinition(types.ReadType(parentDeref).defId)
                if (base.packageName != ARENA_INVALID_ID && base.sourceName != ARENA_INVALID_ID &&
                    types.ReadString(base.packageName) == "std.core" && types.ReadString(base.sourceName) == "CType") {
                    return SatisfiesCType(child)
                }
            }
            if (ArenaOptKind(types, childDeref, TypeKind.TYPE_GENERIC)) {
                for (i in 0..types.ReadType(childDeref).auxLen) {
                    let bound = ArenaOptStripRefs(types, types.TypeAuxiliary(childDeref, i))
                    if (!Subtype(bound, parentDeref, checking)) { return false }
                }
                return true
            }
            let isFunction = ArenaOptKind(types, childDeref, TypeKind.TYPE_FUNC)
            if (isFunction || ArenaOptKind(types, childDeref, TypeKind.TYPE_TUPLE)) {
                let left = types.ReadType(childDeref)
                let right = types.ReadType(parentDeref)
                return left.kind == right.kind && left.flags == right.flags &&
                    SubtypeArguments(childDeref, parentDeref, isFunction, checking)
            }
            if (IsAutoEnv(childDeref)) {
                if (!IsAutoEnv(parentDeref)) { return false }
                return SubtypeArguments(AutoEnvBase(childDeref), AutoEnvBase(parentDeref), true, checking)
            }
            if (!ArenaOptKind(types, parentDeref, TypeKind.TYPE_CLASS)) { return false }
            let seen = HashSet<ChirTypeId>([childDeref])
            let pending = ArrayList<ChirTypeId>([childDeref])
            while (!pending.isEmpty()) {
                for (ancestor in InstanceParents(pending.remove(at: pending.size - 1), checking)) {
                    if (ArenaOptSameType(types, ancestor, parentDeref) ||
                        ArenaOptBind(types, parentDeref, ancestor, VTableBindings())) {
                        return true
                    }
                    if (seen.add(ancestor)) { pending.add(ancestor) }
                }
            }
            false
        } finally { checking.remove(key) }
    }

    // Tuple fields and function results are covariant. Function parameters are contravariant.
    private func SubtypeArguments(child: ChirTypeId, parent: ChirTypeId, isFunction: Bool,
        checking: HashSet<UInt64>): Bool {
        if (child == ARENA_INVALID_ID || parent == ARENA_INVALID_ID) { return false }
        let count = types.ReadType(child).argLen
        if (count != types.ReadType(parent).argLen) { return false }
        for (i in 0..count) {
            let childArg = types.TypeArgument(child, i)
            let parentArg = types.TypeArgument(parent, i)
            if (isFunction && i + 1 < count) {
                if (!Subtype(parentArg, childArg, checking)) { return false }
            } else if (!Subtype(childArg, parentArg, checking)) { return false }
        }
        true
    }

    private func IsAutoEnv(ty: ChirTypeId): Bool {
        if (!ArenaOptKind(types, ty, TypeKind.TYPE_CLASS)) { return false }
        let extra = pkg.wireMetadata.defs.get(types.ReadType(ty).defId) ?? return false
        VTableAnnotation(pkg, extra, CHIRFB_ANNOTATION_IS_AUTO_ENV_CLASS) == Some(1u64)
    }

    private func AutoEnvBase(ty: ChirTypeId): ChirTypeId {
        var current = ty
        let seen = HashSet<DefId>()
        while (IsAutoEnv(current)) {
            let row = types.ReadType(current)
            let def = types.ReadDefinition(row.defId)
            if (VTableAttr(def, Attribute.ABSTRACT) && row.argLen != 0) { return current }
            if (!seen.add(row.defId) || def.superClass == ARENA_INVALID_ID) { break }
            let bindings = VTableBindings()
            ArenaOptBind(types, def.typeId, current, bindings)
            current = ArenaOptSubstitute(types, def.superClass, bindings)
        }
        ARENA_INVALID_ID
    }

    private func SatisfiesCType(ty: ChirTypeId): Bool {
        let row = types.ReadType(ty)
        if (ArenaOptKind(types, ty, TypeKind.TYPE_VARRAY)) { return SatisfiesCType(types.TypeArgument(ty, 0)) }
        (row.kind >= UInt8(TypeKindIndex(TypeKind.TYPE_INT8)) && row.kind <= UInt8(TypeKindIndex(TypeKind.TYPE_UNIT))) ||
            ArenaOptKind(types, ty, TypeKind.TYPE_CPOINTER) || ArenaOptKind(types, ty, TypeKind.TYPE_CSTRING) ||
            (ArenaOptKind(types, ty, TypeKind.TYPE_FUNC) && (row.flags & 2) != 0) ||
            (ArenaOptKind(types, ty, TypeKind.TYPE_STRUCT) && types.ReadDefinition(row.defId).isCStruct)
    }

    func Ancestors(def: DefSlot, bindings: VTableBindings): ArrayList<ChirTypeId> {
        let order = ArrayList<ChirTypeId>()
        let seen = HashSet<ChirTypeId>()
        for (p in DirectParents(def, bindings)) { VisitParent(p, seen, order) }
        order
    }

    private func Eligible(id: FuncId): Bool {
        let fn = types.ReadFunction(id)
        let staticMethod = VTableAttr(fn, Attribute.STATIC)
        let kind = fn.kind
        if (!staticMethod && (kind == UInt8(FuncKindIndex(FuncKind.CLASS_CONSTRUCTOR)) ||
            kind == UInt8(FuncKindIndex(FuncKind.STRUCT_CONSTRUCTOR)) ||
            kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_CLASS_CONSTRUCTOR)) ||
            kind == UInt8(FuncKindIndex(FuncKind.PRIMAL_STRUCT_CONSTRUCTOR)))) { return false }
        if (kind == UInt8(FuncKindIndex(FuncKind.FINALIZER)) || kind == UInt8(FuncKindIndex(FuncKind.ANNOFACTORY_FUNC)) ||
            VTableAttr(fn, Attribute.GENERIC_INSTANTIATED)) { return false }
        if (let Some(extra) <- pkg.wireMetadata.funcs.get(id)) {
            if (VTableAnnotation(pkg, extra, CHIRFB_ANNOTATION_WRAPPED_RAW_METHOD).isSome()) { return false }
        }
        VTableAttr(fn, Attribute.PUBLIC) || VTableAttr(fn, Attribute.PROTECTED) ||
            (staticMethod && !VTableAttr(fn, Attribute.PRIVATE))
    }

    private func Virtual(fn: FuncSlot): Bool {
        let owner = types.ReadDefinition(fn.owner)
        if (owner.isInterface) { return true }
        if (owner.extendedType != ARENA_INVALID_ID || !ArenaOptKind(types, owner.typeId, TypeKind.TYPE_CLASS) ||
            !(VTableAttr(owner, Attribute.ABSTRACT) || VTableAttr(owner, Attribute.VIRTUAL))) { return false }
        VTableAttr(fn, Attribute.STATIC) || VTableAttr(fn, Attribute.ABSTRACT) ||
            VTableAttr(fn, Attribute.OVERRIDE) || VTableAttr(fn, Attribute.VIRTUAL)
    }

    private func Method(id: FuncId, bindings: VTableBindings): ArenaVirtualMethodSlot {
        let fn = types.ReadFunction(id)
        var slot = ArenaVirtualMethodSlot()
        slot.name = fn.sourceName
        slot.genericParams = fn.genericParams
        slot.attrBits = fn.attrBits
        slot.attrHigh = fn.attrHigh
        let inst = ArenaOptSubstitute(types, fn.signature, bindings)
        slot.signature = VTableSignature(types, VTableParams(types, inst), unit)
        slot.originalType = fn.signature
        slot.returnType = ArenaFuncResult(types, inst)
        slot.parent = ArenaOptSubstitute(types, VTableDefType(types.ReadDefinition(fn.owner)), bindings)
        slot.implementation = id
        slot
    }

    private func Merge(rows: VTableRows, method: ArenaVirtualMethodSlot, newParent: ChirTypeId): Unit {
        var add = newParent != ARENA_INVALID_ID && Virtual(types.ReadFunction(method.implementation))
        for ((parent, entries) in rows) {
            for (i in 0..entries.size) {
                if (ArenaFuncSigIsMatched(pkg, entries[i], method)) {
                    entries[i] = VTableOverride(entries[i], method)
                    if (add && (!ArenaOptKind(types, method.parent, TypeKind.TYPE_CLASS) ||
                        (!ArenaOptSameType(types, method.parent, parent) && IsAncestor(method.parent, parent)))) {
                        add = false
                    }
                    break
                }
            }
        }
        if (!add) { return }
        for ((parent, entries) in rows) {
            if (parent == newParent) { entries.add(method); return }
        }
        rows.add((newParent, ArrayList<ArenaVirtualMethodSlot>([method])))
    }

    private func IsAncestor(child: ChirTypeId, parent: ChirTypeId): Bool {
        if (ArenaOptSubtype(types, child, parent)) { return true }
        let def = types.ReadDefinition(types.ReadType(child).defId)
        let bindings = VTableBindings()
        ArenaOptBind(types, def.typeId, child, bindings)
        for (ancestor in Ancestors(def, bindings)) {
            if (ArenaOptSameType(types, ancestor, parent)) { return true }
        }
        false
    }

    private func MergeMethods(rows: VTableRows, def: DefSlot, bindings: VTableBindings, parent: ChirTypeId): Unit {
        for (i in 0..def.methods.len) {
            let id = types.DeclarationIdAt(def.methods, i)
            if (Eligible(id)) { Merge(rows, Method(id, bindings), parent) }
        }
    }

    private func BindOwner(ty: ChirTypeId, bindings: VTableBindings): Unit {
        let def = types.ReadDefinition(types.ReadType(ty).defId)
        ArenaOptBind(types, def.typeId, ty, bindings)
        for (ext in Extensions(ty)) {
            let pattern = types.ReadDefinition(ext).extendedType
            for (i in 0..types.ReadType(pattern).argLen) {
                let param = types.TypeArgument(pattern, i)
                if (ArenaOptKind(types, param, TypeKind.TYPE_GENERIC)) { bindings[param] = types.TypeArgument(ty, i) }
            }
        }
    }

    private func MergeType(rows: VTableRows, ty: ChirTypeId, bindings: VTableBindings, parent: ChirTypeId): Unit {
        let owner = types.ReadType(ty).defId
        if (owner != ARENA_INVALID_ID) { MergeMethods(rows, types.ReadDefinition(owner), bindings, parent) }
        for (id in Extensions(ty)) { MergeMethods(rows, types.ReadDefinition(id), bindings, parent) }
    }

    private func FillAbstract(rows: VTableRows): Unit {
        for ((parent, entries) in rows) {
            for (i in 0..entries.size) {
                if (!VTablePure(types.ReadFunction(entries[i].implementation))) { continue }
                var filled = false
                for ((other, candidates) in rows) {
                    if (other == parent || !types.ReadDefinition(types.ReadType(other).defId).isInterface) { continue }
                    for (candidate in candidates) {
                        if (!VTablePure(types.ReadFunction(candidate.implementation)) &&
                            ArenaFuncSigIsMatched(pkg, entries[i], candidate)) {
                            entries[i] = VTableOverride(entries[i], candidate)
                            filled = true
                            break
                        }
                    }
                    if (filled) { break }
                }
            }
        }
    }

    private func MergeInterfaces(rows: VTableRows, def: DefSlot, bindings: VTableBindings): Unit {
        for (i in 0..def.parents.len) {
            let ty = types.DeclarationIdAt(def.parents, i)
            if (ty == def.superClass) { continue }
            MergeType(rows, ty, bindings, ARENA_INVALID_ID)
            MergeInterfaces(rows, types.ReadDefinition(types.ReadType(ty).defId), bindings)
        }
    }

    private func Compatible(a: ChirTypeId, b: ChirTypeId): Bool {
        if (a == b || ArenaOptKind(types, a, TypeKind.TYPE_GENERIC) || ArenaOptKind(types, b, TypeKind.TYPE_GENERIC)) {
            return true
        }
        let left = types.ReadType(a)
        let right = types.ReadType(b)
        if (left.kind != right.kind || left.defId != right.defId || left.argLen != right.argLen) { return false }
        for (i in 0..left.argLen) {
            if (!Compatible(types.TypeArgument(a, i), types.TypeArgument(b, i))) { return false }
        }
        true
    }

    private func MergeSibling(rows: VTableRows, sibling: DefSlot, ty: ChirTypeId): Unit {
        let bindings = VTableBindings()
        ArenaOptBind(types, VTableDefType(sibling), ty, bindings)
        for (p in Ancestors(sibling, bindings)) {
            let inherited = VTableBindings()
            BindOwner(p, inherited)
            for ((key, value) in inherited where !bindings.contains(key)) { bindings[key] = value }
        }
        MergeInterfaces(rows, sibling, bindings)
        var parent = sibling.superClass
        while (parent != ARENA_INVALID_ID) {
            MergeType(rows, parent, bindings, ARENA_INVALID_ID)
            let base = types.ReadDefinition(types.ReadType(parent).defId)
            MergeInterfaces(rows, base, bindings)
            parent = base.superClass
        }
        MergeMethods(rows, sibling, bindings, ARENA_INVALID_ID)
    }

    func Generate(id: DefId): VTableRows {
        let def = types.ReadDefinition(id)
        let rows = VTableRows()
        let empty = VTableBindings()
        for (parent in Ancestors(def, empty)) {
            let bindings = VTableBindings()
            BindOwner(parent, bindings)
            MergeType(rows, parent, bindings, parent)
        }
        FillAbstract(rows)
        if (def.extendedType != ARENA_INVALID_ID) {
            for (sibling in Extensions(def.extendedType)) {
                let other = types.ReadDefinition(sibling)
                if (sibling != id && Compatible(other.extendedType, def.extendedType)) {
                    MergeSibling(rows, other, def.extendedType)
                }
            }
            let owner = types.ReadType(def.extendedType).defId
            if (owner != ARENA_INVALID_ID) { MergeSibling(rows, types.ReadDefinition(owner), def.extendedType) }
        }
        let ownParent = if (def.extendedType == ARENA_INVALID_ID && ArenaOptKind(types, def.typeId, TypeKind.TYPE_CLASS)) {
            def.typeId
        } else { ARENA_INVALID_ID }
        MergeMethods(rows, def, empty, ownParent)
        rows
    }
}

private func VTableSetAttr(row: FuncSlot, attr: Attribute, enabled: Bool): FuncSlot {
    var fn = row
    let bit = ArenaAttr(attr)
    if (AttributeIndex(attr) < 64) {
        fn.attrBits = if (enabled) { fn.attrBits | bit } else { fn.attrBits & !bit }
    } else { fn.attrHigh = if (enabled) { fn.attrHigh | bit } else { fn.attrHigh & !bit } }
    fn
}

private func VTableShapeMatch(types: ChirTypeReader, a: ChirTypeId, b: ChirTypeId): Bool {
    if (a == b) { return true }
    let left = types.ReadType(a)
    let right = types.ReadType(b)
    if (left.kind != right.kind || left.argLen != right.argLen) { return false }
    for (i in 0..left.argLen) {
        if (!VTableShapeMatch(types, types.TypeArgument(a, i), types.TypeArgument(b, i))) { return false }
    }
    true
}

private func VTableAbiMatch(types: ChirTypeReader, a: ChirTypeId, b: ChirTypeId, result: Bool): Bool {
    let pointerAbi = { ty: ChirTypeId =>
        ArenaOptKind(types, ty, TypeKind.TYPE_REFTYPE) ||
            (ArenaOptKind(types, ty, TypeKind.TYPE_FUNC) && (types.ReadType(ty).flags & 2) == 0) ||
            (!result && ArenaOptKind(types, ty, TypeKind.TYPE_GENERIC))
    }
    (pointerAbi(a) && pointerAbi(b)) || VTableShapeMatch(types, a, b)
}

private func VTableDefSymbol(types: ChirTypeReader, def: DefSlot): String {
    let name = types.ReadString(def.name)
    if (name.startsWith("_") || name.startsWith("@")) { name[1..] } else { name }
}

private func VTableMangleType(types: ChirTypeReader, ty: ChirTypeId, generics: ArenaSpan): String {
    let row = types.ReadType(ty)
    let kind = ArenaWireTypeKind(row.kind)
    var token = ManglePrimitive(kind)
    if (token.isEmpty()) {
        let args = Array<String>(Int64(row.argLen), { i => VTableMangleType(types, types.TypeArgument(ty, UInt32(i)), generics) })
        let items = String.join(args, delimiter: "")
        token = match (kind) {
            case TypeKind.TYPE_TUPLE => "T" + DecimalToManglingNumber(args.size.toString()) + items + "E"
            case TypeKind.TYPE_CLASS | TypeKind.TYPE_STRUCT | TypeKind.TYPE_ENUM =>
                let prefix = if (kind == TypeKind.TYPE_CLASS) { "C" } else if (kind == TypeKind.TYPE_STRUCT) { "R" } else { "N" }
                prefix + StripCangjiePrefix(VTableDefSymbol(types, types.ReadDefinition(row.defId))) + items
            case TypeKind.TYPE_FUNC =>
                let params = if (args.size == 1) { "v" } else { String.join(args[0..args.size - 1], delimiter: "") }
                (if ((row.flags & 2) != 0) { "FC" } else { "F0" }) + args[args.size - 1] + params + "E"
            case TypeKind.TYPE_RAWARRAY => "A" + DecimalToManglingNumber(row.auxBits.toString()) + items
            case TypeKind.TYPE_VARRAY => "V" + DecimalToManglingNumber(row.auxBits.toString()) + items
            case TypeKind.TYPE_REFTYPE => items
            case TypeKind.TYPE_CPOINTER => "P" + items
            case TypeKind.TYPE_GENERIC =>
                var i = Int64(generics.len) - 1
                while (i >= 0 && types.ReadType(types.DeclarationIdAt(generics, UInt32(i))).auxBits != row.auxBits) { i-- }
                ArenaRequire(i >= 0, "undeclared generic in virtual wrapper name")
                "G" + DecimalToManglingNumber(i.toString())
            case _ => throw IllegalArgumentException("cannot mangle virtual wrapper type " + TypeKindName(kind))
        }
    }
    token + (if (row.modal == 0) { "" } else if (row.modal == 1) { "QlE" } else { "QLE" })
}

private func ArenaMangleVirtualFuncName(types: ChirTypeReader, raw: FuncSlot, def: DefSlot, parent: ChirTypeId,
    virtual: Bool): String {
    let symbol = ArenaSymbolName(types, raw.name)
    var name = ReplaceManglePrefixWith(symbol, if (virtual) { "_CV" } else { "_CM" })
    if (def.extendedType != ARENA_INVALID_ID) {
        name += "$X" + VTableMangleType(types, def.extendedType, def.genericParams)
        let interfaces = Array<String>(Int64(def.parents.len), { i =>
            VTableMangleType(types, types.DeclarationIdAt(def.parents, UInt32(i)), def.genericParams)
        })
        sort(interfaces)
        let packageName = types.ReadString(def.packageName)
        name += String.join(interfaces, delimiter: "") + packageName.size.toString() + packageName
    } else { name += "$" + ReplaceManglePrefixWith(VTableDefSymbol(types, def), "") }
    name + "$" + VTableMangleType(types, parent, def.genericParams)
}

private func ArenaMangleOverflowOpName(types: ChirTypeReader, name: String, strategy: OverflowStrategy,
    ty: ChirTypeId, binary: Bool): String {
    let op = OperatorTypeMangle(name) ?? throw IllegalArgumentException("unsupported overflow operator " + name)
    let arg = VTableMangleType(types, ty, ArenaSpan())
    "_CO" + OverflowStrategyPrefix(strategy) + op + "H" + arg + (if (binary) { arg } else { "" })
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
