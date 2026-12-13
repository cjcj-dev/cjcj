package cjcj::codegen

import std.collection.{ArrayList, HashMap, HashSet}
import cjcj::chir.*

// Body builders resolve arena operand IDs to their canonical CHIR handles.
class ArenaCodeGenSymbols {
    let pkg: ChirArenaPackage
    private let declarations: ArenaCGDeclarations
    private var typeTable: Array<Type> = Array<Type>()
    private let definitions = HashMap<DefId, CustomTypeDef>()
    private let functionReferences = HashMap<UInt64, Function>()
    private let globalReferences = HashMap<UInt64, GlobalVar>()

    init(pkg: ChirArenaPackage, legacy: Package, handles: Array<Type>) {
        this.pkg = pkg
        declarations = ArenaCGDeclarations(pkg)
        typeTable = handles
        for (fn in legacy.GetGlobalFunctionsRef()) {
            let id = pkg.typeArena.BoundFunction(fn).getOrThrow()
            functionReferences[ReferenceKey(id, ReferenceName(fn))] = fn
        }
        for (global in legacy.GetGlobalVarsRef()) {
            let id = pkg.typeArena.BoundGlobal(global).getOrThrow()
            globalReferences[ReferenceKey(id, ReferenceName(global))] = global
        }
    }

    init(pkg: ChirArenaPackage, legacy: Package, context: CHIRContext) {
        this.pkg = pkg
        declarations = ArenaCGDeclarations(pkg)
        let types = HashMap<ChirTypeId, Type>()
        let seenTypes = HashSet<Int64>()
        let seenDefs = HashSet<Int64>()
        let seenFuncs = HashSet<Int64>()
        let seenGlobals = HashSet<Int64>()
        for (fn in legacy.GetGlobalFunctionsRef()) {
            BindFunction(fn, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
        for (global in legacy.GetGlobalVarsRef()) {
            BindGlobal(global, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
        for (def in legacy.GetAllCustomTypeDef()) {
            BindDefinition(def, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
        if (let Some(fn) <- legacy.GetPackageInitFunc()) {
            BindFunction(fn, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
        if (let Some(fn) <- legacy.GetPackageLiteralInitFunc()) {
            BindFunction(fn, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }

        BindContextTypes(context, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        for (value in context.GetAllocatedValues()) {
            if (let Some(fn) <- value.AsFunction()) {
                BindFunction(fn, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
            }
            if (let Some(global) <- (value as GlobalVar)) {
                BindGlobal(global, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
            }
        }

        pkg.typeArena.WithReadOnlyTypes({ => DecodeRemainingTypes(context, types) })
        let typeCount = Int64(pkg.typeArena.TypeCount())
        typeTable = Array<Type>(typeCount, { i => types[UInt32(i)] })
    }

    // Arguments precede their containing type. Bindings found on the cold
    // declarations above are already canonical and can be used directly.
    private func DecodeRemainingTypes(context: CHIRContext, types: HashMap<ChirTypeId, Type>): Unit {
        let arena = pkg.typeArena
        let typeAt = { id: ChirTypeId => types.get(id).getOrThrow() }
        let definitionAt = { id: DefId => definitions[id] }
        let genericAt = { _: ChirTypeId, row: TypeSlot, modal: ModalInfo =>
            // A body-only binder needs its own identity even when names coincide.
            GenericType(arena.ReadString(row.nameId), arena.ReadString(UInt32(row.auxBits)), modal: modal)
        }
        let newGenerics = ArrayList<ChirTypeId>()
        for (id in 0..arena.TypeCount()) {
            if (types.contains(id)) { continue }
            let row = arena.ReadType(id)
            let ty = DecodeArenaColdType(context, arena, id, row, typeAt, definitionAt, genericAt)
            types[id] = ty
            if (ty is GenericType && row.auxLen > 0) { newGenerics.add(id) }
        }
        // A bound can refer back to its binder or to a later type slot.
        for (id in newGenerics) {
            let bounds = ArrayList<Type>()
            for (i in 0..arena.ReadType(id).auxLen) {
                bounds.add(typeAt(arena.TypeAuxiliary(id, i)))
            }
            (typeAt(id) as GenericType).getOrThrow().SetUpperBounds(bounds)
        }
    }

    private func BindContextTypes(context: CHIRContext, types: HashMap<ChirTypeId, Type>,
        seenTypes: HashSet<Int64>, seenDefs: HashSet<Int64>, seenFuncs: HashSet<Int64>,
        seenGlobals: HashSet<Int64>): Unit {
        for (def in context.GetAllocatedStructs()) {
            BindDefinition(def, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
        for (def in context.GetAllocatedEnums()) {
            BindDefinition(def, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
        for (def in context.GetAllocatedClasses()) {
            BindDefinition(def, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
        for (def in context.GetAllocatedExtends()) {
            BindDefinition(def, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
        let generics = ArrayList<GenericType>()
        // A builder interns nominal types before MergeAllocatedInstance publishes its definitions.
        for (table in [context.constAllocatedTys, context.dynamicAllocatedTys]) {
            for ((_, bucket) in table) {
                for (ty in bucket) {
                    if (let Some(custom) <- (ty as CustomType)) {
                        BindDefinition(custom.GetCustomTypeDef(), types, seenTypes, seenDefs, seenFuncs, seenGlobals)
                    }
                    if (let Some(generic) <- (ty as GenericType)) { generics.add(generic) }
                }
            }
        }
        for (ty in generics) { BindType(ty, types, seenTypes, seenDefs, seenFuncs, seenGlobals) }
    }

    prop typeCount: UInt32 { get() { UInt32(typeTable.size) } }
    func TypeAt(id: ChirTypeId): Type { typeTable[Int64(id)] }
    func OptionalType(id: ChirTypeId): Option<Type> {
        if (id == ARENA_INVALID_ID) { return None }
        return Some(TypeAt(id))
    }

    func VirtualMethods(def: CustomTypeDef, parent: Type): ArenaSpan {
        let arena = pkg.typeArena
        if (let Some(typeId) <- arena.BoundType(parent)) {
            return declarations.VirtualMethods(arena.BoundDefinition(def).getOrThrow(), typeId)
        }
        return ArenaSpan()
    }

    func VirtualMethod(methods: ArenaSpan, index: UInt32): ArenaVirtualMethodSlot {
        declarations.VirtualMethodAt(methods, index)
    }

    func VirtualMethodOffset(callee: Function, name: String): UInt64 {
        let def = callee.GetParentCustomTypeDef().getOrThrow()
        let methods = VirtualMethods(def, def.GetType().getOrThrow())
        for (i in 0..methods.len) {
            let method = VirtualMethod(methods, i)
            if (method.implementation != ARENA_INVALID_ID && pkg.typeArena.ReadString(method.name) == name &&
                refEq(FunctionReference(method.implementation, ARENA_INVALID_ID), callee)) { return UInt64(i) }
        }
        throw IllegalStateException("missing virtual method offset for ${callee.GetIdentifier()} (${name})")
    }

    func FunctionReference(id: FuncId, name: StrId): Function {
        if (name == ARENA_INVALID_ID) {
            let canonical = pkg.typeArena.ReadFunction(id).name
            if (let Some(fn) <- functionReferences.get(ReferenceKey(id, canonical))) { return fn }
        }
        return functionReferences.get(ReferenceKey(id, name)) ??
            throw IllegalStateException("arena function ${id} (name ${name}) has no package or context declaration")
    }

    func GlobalReference(id: GlobalId, name: StrId): GlobalVar {
        if (name == ARENA_INVALID_ID) {
            let canonical = pkg.typeArena.ReadGlobal(id).name
            if (let Some(global) <- globalReferences.get(ReferenceKey(id, canonical))) { return global }
        }
        return globalReferences.get(ReferenceKey(id, name)) ??
            throw IllegalStateException("arena global ${id} (name ${name}) has no package or context declaration")
    }

    // The declaration table coalesces imported declarations by raw mangled
    // name. A reference can still have its own linker name, as with a modal
    // specialization of a standard-library method.
    private func ReferenceKey(id: UInt32, name: StrId): UInt64 {
        return (UInt64(id) << 32) | UInt64(name)
    }

    private func ReferenceName(value: Value): StrId {
        let name = value.GetIdentifier()
        if (name.isEmpty()) { return ARENA_INVALID_ID }
        return pkg.typeArena.strings.Intern(name)
    }

    private func BindType(ty: Type, types: HashMap<ChirTypeId, Type>, seenTypes: HashSet<Int64>,
        seenDefs: HashSet<Int64>, seenFuncs: HashSet<Int64>, seenGlobals: HashSet<Int64>): Unit {
        if (!seenTypes.add(ty.objectId)) { return }
        let id = pkg.typeArena.ImportType(ty)
        if (types.contains(id)) { return }
        types[id] = ty
        for (arg in ty.GetTypeArgsRef()) { BindType(arg, types, seenTypes, seenDefs, seenFuncs, seenGlobals) }
        if (let Some(custom) <- (ty as CustomType)) {
            BindDefinition(custom.GetCustomTypeDef(), types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
        if (let Some(generic) <- (ty as GenericType)) {
            for (bound in generic.GetUpperBounds()) {
                BindType(bound, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
            }
        }
    }

    private func BindFunction(fn: Function, types: HashMap<ChirTypeId, Type>, seenTypes: HashSet<Int64>,
        seenDefs: HashSet<Int64>, seenFuncs: HashSet<Int64>, seenGlobals: HashSet<Int64>): Unit {
        if (!seenFuncs.add(fn.nodeId)) { return }
        let owner = pkg.FindFunctionId(fn)
        let id = owner ?? pkg.typeArena.ImportFunctionDecl(fn)
        let key = ReferenceKey(id, ReferenceName(fn))
        if (let Some(existing) <- functionReferences.get(key) &&
            (pkg.FindFunctionId(existing).isSome() || owner.isNone())) {
            return
        }
        functionReferences[key] = fn
        if (let Some(ty) <- fn.GetType()) { BindType(ty, types, seenTypes, seenDefs, seenFuncs, seenGlobals) }
        if (let Some(ty) <- fn.GetOverrideSrcFuncType()) {
            BindType(ty, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
        for (ty in fn.GetGenericTypeParamsRef()) { BindType(ty, types, seenTypes, seenDefs, seenFuncs, seenGlobals) }
        if (let Some(decl) <- fn.GetGenericDecl()) {
            BindFunction(decl, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
        for (param in fn.GetParams()) {
            if (let Some(ty) <- param.GetType()) { BindType(ty, types, seenTypes, seenDefs, seenFuncs, seenGlobals) }
            if (let Some(helper) <- param.paramDftValFunc && let Some(f) <- helper.AsFunction()) {
                BindFunction(f, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
            }
        }
    }

    private func BindGlobal(global: GlobalVar, types: HashMap<ChirTypeId, Type>, seenTypes: HashSet<Int64>,
        seenDefs: HashSet<Int64>, seenFuncs: HashSet<Int64>, seenGlobals: HashSet<Int64>): Unit {
        if (!seenGlobals.add(global.nodeId)) { return }
        let id = pkg.typeArena.ImportGlobal(global)
        let key = ReferenceKey(id, ReferenceName(global))
        if (globalReferences.contains(key)) { return }
        globalReferences[key] = global
        if (let Some(ty) <- global.GetType()) { BindType(ty, types, seenTypes, seenDefs, seenFuncs, seenGlobals) }
        if (let Some(fn) <- global.GetInitFunc()) {
            BindFunction(fn, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
    }

    private func BindDefinition(def: CustomTypeDef, types: HashMap<ChirTypeId, Type>, seenTypes: HashSet<Int64>,
        seenDefs: HashSet<Int64>, seenFuncs: HashSet<Int64>, seenGlobals: HashSet<Int64>): Unit {
        if (!seenDefs.add(def.nodeId)) { return }
        let id = pkg.typeArena.ImportDefinition(def)
        if (definitions.contains(id)) { return }
        definitions[id] = def
        if (let Some(ty) <- def.GetType()) { BindType(ty, types, seenTypes, seenDefs, seenFuncs, seenGlobals) }
        for (ty in def.GetGenericTypeParamsOrStored()) {
            BindType(ty, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
        for (member in def.GetDirectInstanceVars()) {
            BindType(member.ty, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
            if (let Some(fn) <- member.initializerFunc) {
                BindFunction(fn, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
            }
        }
        for (ty in def.GetSuperTypesInCurDef()) { BindType(ty, types, seenTypes, seenDefs, seenFuncs, seenGlobals) }
        for (global in def.GetStaticMemberVars()) {
            BindGlobal(global, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
        for (method in def.GetMethods()) { BindFunction(method, types, seenTypes, seenDefs, seenFuncs, seenGlobals) }
        if (let Some(fn) <- def.GetVarInitializationFunc()) {
            BindFunction(fn, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
        if (let Some(decl) <- def.GetGenericDecl()) {
            BindDefinition(decl, types, seenTypes, seenDefs, seenFuncs, seenGlobals)
        }
    }
}
