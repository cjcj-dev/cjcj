package cjcj::codegen

import std.collection.{ArrayList, HashMap}
import cjcj::chir.*

// ABI and layout helpers still consume the canonical CHIR declaration and
// Type objects. Resolve session IDs here, before module workers start.
class ArenaCodeGenSymbols {
    let pkg: ChirArenaPackage
    private let types = HashMap<ChirTypeId, Type>()
    private let definitions = HashMap<DefId, CustomTypeDef>()
    private let functionReferences = HashMap<UInt64, Function>()
    private let globalReferences = HashMap<UInt64, GlobalVar>()

    init(pkg: ChirArenaPackage, legacy: Package, context: CHIRContext) {
        this.pkg = pkg
        for (fn in legacy.GetGlobalFunctionsRef()) { BindFunction(fn) }
        for (global in legacy.GetGlobalVarsRef()) { BindGlobal(global) }
        for (def in legacy.GetAllCustomTypeDef()) { BindDefinition(def) }
        if (let Some(fn) <- legacy.GetPackageInitFunc()) { BindFunction(fn) }
        if (let Some(fn) <- legacy.GetPackageLiteralInitFunc()) { BindFunction(fn) }

        BindContextTypes(context)
        for (value in context.GetAllocatedValues()) {
            if (let Some(fn) <- value.AsFunction()) { BindFunction(fn) }
            if (let Some(global) <- (value as GlobalVar)) { BindGlobal(global) }
        }

        pkg.typeArena.WithReadOnlyTypes({ => DecodeRemainingTypes(context) })
    }

    // Arguments precede their containing type. Bindings found on the cold
    // declarations above are already canonical and can be used directly.
    private func DecodeRemainingTypes(context: CHIRContext): Unit {
        let arena = pkg.typeArena
        let typeAt = { id: ChirTypeId => TypeAt(id) }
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
                bounds.add(TypeAt(arena.TypeAuxiliary(id, i)))
            }
            (TypeAt(id) as GenericType).getOrThrow().SetUpperBounds(bounds)
        }
    }

    private func BindContextTypes(context: CHIRContext): Unit {
        for (def in context.GetAllocatedStructs()) { BindDefinition(def) }
        for (def in context.GetAllocatedEnums()) { BindDefinition(def) }
        for (def in context.GetAllocatedClasses()) { BindDefinition(def) }
        for (def in context.GetAllocatedExtends()) { BindDefinition(def) }
        let generics = ArrayList<GenericType>()
        // A builder interns nominal types before MergeAllocatedInstance publishes its definitions.
        for (table in [context.constAllocatedTys, context.dynamicAllocatedTys]) {
            for ((_, bucket) in table) {
                for (ty in bucket) {
                    if (let Some(custom) <- (ty as CustomType)) { BindDefinition(custom.GetCustomTypeDef()) }
                    if (let Some(generic) <- (ty as GenericType)) { generics.add(generic) }
                }
            }
        }
        for (ty in generics) { BindType(ty) }
    }

    func TypeAt(id: ChirTypeId): Type { types.get(id).getOrThrow() }
    func OptionalType(id: ChirTypeId): Option<Type> {
        if (id == ARENA_INVALID_ID) { return None }
        return Some(TypeAt(id))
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

    private func BindType(ty: Type): Unit {
        let id = pkg.typeArena.ImportType(ty)
        if (types.contains(id)) { return }
        types[id] = ty
        for (arg in ty.GetTypeArgsRef()) { BindType(arg) }
        if (let Some(custom) <- (ty as CustomType)) { BindDefinition(custom.GetCustomTypeDef()) }
        if (let Some(generic) <- (ty as GenericType)) {
            for (bound in generic.GetUpperBounds()) { BindType(bound) }
        }
    }

    private func BindFunction(fn: Function): Unit {
        let owner = pkg.FindFunctionId(fn)
        let id = owner ?? pkg.typeArena.ImportFunctionDecl(fn)
        let key = ReferenceKey(id, ReferenceName(fn))
        if (let Some(existing) <- functionReferences.get(key) &&
            (pkg.FindFunctionId(existing).isSome() || owner.isNone())) {
            return
        }
        functionReferences[key] = fn
        if (let Some(ty) <- fn.GetType()) { BindType(ty) }
        if (let Some(ty) <- fn.GetOverrideSrcFuncType()) { BindType(ty) }
        for (ty in fn.GetGenericTypeParamsRef()) { BindType(ty) }
        if (let Some(decl) <- fn.GetGenericDecl()) { BindFunction(decl) }
        for (param in fn.GetParams()) {
            if (let Some(ty) <- param.GetType()) { BindType(ty) }
            if (let Some(helper) <- param.paramDftValFunc && let Some(f) <- helper.AsFunction()) { BindFunction(f) }
        }
    }

    private func BindGlobal(global: GlobalVar): Unit {
        let id = pkg.typeArena.ImportGlobal(global)
        let key = ReferenceKey(id, ReferenceName(global))
        if (globalReferences.contains(key)) { return }
        globalReferences[key] = global
        if (let Some(ty) <- global.GetType()) { BindType(ty) }
        if (let Some(fn) <- global.GetInitFunc()) { BindFunction(fn) }
    }

    private func BindDefinition(def: CustomTypeDef): Unit {
        let id = pkg.typeArena.ImportDefinition(def)
        if (definitions.contains(id)) { return }
        definitions[id] = def
        if (let Some(ty) <- def.GetType()) { BindType(ty) }
        for (ty in def.GetGenericTypeParamsOrStored()) { BindType(ty) }
        for (member in def.GetDirectInstanceVars()) {
            BindType(member.ty)
            if (let Some(fn) <- member.initializerFunc) { BindFunction(fn) }
        }
        for (ty in def.GetSuperTypesInCurDef()) { BindType(ty) }
        for (global in def.GetStaticMemberVars()) { BindGlobal(global) }
        for (method in def.GetMethods()) { BindFunction(method) }
        if (let Some(fn) <- def.GetVarInitializationFunc()) { BindFunction(fn) }
        if (let Some(decl) <- def.GetGenericDecl()) { BindDefinition(decl) }
    }
}
