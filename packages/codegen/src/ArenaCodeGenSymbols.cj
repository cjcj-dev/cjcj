package cjcj::codegen

import std.collection.{ArrayList, HashMap}
import cjcj::chir.*

private let codeGenTypeKinds = [
    TypeKind.TYPE_INVALID, TypeKind.TYPE_INT8, TypeKind.TYPE_INT16, TypeKind.TYPE_INT32,
    TypeKind.TYPE_INT64, TypeKind.TYPE_INT_NATIVE, TypeKind.TYPE_UINT8, TypeKind.TYPE_UINT16,
    TypeKind.TYPE_UINT32, TypeKind.TYPE_UINT64, TypeKind.TYPE_UINT_NATIVE, TypeKind.TYPE_FLOAT16,
    TypeKind.TYPE_FLOAT32, TypeKind.TYPE_FLOAT64, TypeKind.TYPE_RUNE, TypeKind.TYPE_BOOLEAN,
    TypeKind.TYPE_UNIT, TypeKind.TYPE_NOTHING, TypeKind.TYPE_VOID, TypeKind.TYPE_TUPLE,
    TypeKind.TYPE_STRUCT, TypeKind.TYPE_ENUM, TypeKind.TYPE_FUNC, TypeKind.TYPE_CLASS,
    TypeKind.TYPE_RAWARRAY, TypeKind.TYPE_VARRAY, TypeKind.TYPE_CPOINTER, TypeKind.TYPE_CSTRING,
    TypeKind.TYPE_GENERIC, TypeKind.TYPE_REFTYPE, TypeKind.TYPE_BOXTYPE, TypeKind.TYPE_THIS
]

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

        BindContextDefinitions(context)
        for (table in [context.constAllocatedTys, context.dynamicAllocatedTys]) {
            for ((_, bucket) in table) {
                for (ty in bucket where ty is GenericType) { BindType(ty) }
            }
        }
        for (value in context.GetAllocatedValues()) {
            if (let Some(fn) <- value.AsFunction()) { BindFunction(fn) }
            if (let Some(global) <- (value as GlobalVar)) { BindGlobal(global) }
        }

        // Arguments precede their containing type. The context owns the
        // canonical types (including generic bounds) after bodies are freed.
        let newGenerics = ArrayList<ChirTypeId>()
        for (id in 0..pkg.typeArena.TypeCount()) {
            if (types.contains(id)) { continue }
            let row = pkg.typeArena.ReadType(id)
            let ty = DecodeType(context, id, row)
            types[id] = ty
            if (ty is GenericType && row.auxLen > 0) { newGenerics.add(id) }
        }
        // A bound can refer back to its binder or to a later type slot.
        for (id in newGenerics) {
            let bounds = ArrayList<Type>()
            for (i in 0..pkg.typeArena.ReadType(id).auxLen) {
                bounds.add(TypeAt(pkg.typeArena.TypeAuxiliary(id, i)))
            }
            (TypeAt(id) as GenericType).getOrThrow().SetUpperBounds(bounds)
        }
    }

    private func BindContextDefinitions(context: CHIRContext): Unit {
        for (def in context.GetAllocatedStructs()) { BindDefinition(def) }
        for (def in context.GetAllocatedEnums()) { BindDefinition(def) }
        for (def in context.GetAllocatedClasses()) { BindDefinition(def) }
        for (def in context.GetAllocatedExtends()) { BindDefinition(def) }
        // A builder interns nominal types before MergeAllocatedInstance publishes its definitions.
        for (table in [context.constAllocatedTys, context.dynamicAllocatedTys]) {
            for ((_, bucket) in table) {
                for (ty in bucket) {
                    if (let Some(custom) <- (ty as CustomType)) { BindDefinition(custom.GetCustomTypeDef()) }
                }
            }
        }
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
        let id = pkg.typeArena.ImportFunctionDecl(fn)
        let key = ReferenceKey(id, ReferenceName(fn))
        let owner = pkg.FindFunctionId(fn)
        if (let Some(bodyId) <- owner && bodyId != id) { functionReferences[ReferenceKey(bodyId, ReferenceName(fn))] = fn }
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
        for (ty in def.GetGenericTypeParamsRef()) { BindType(ty) }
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

    private func DecodeType(context: CHIRContext, id: ChirTypeId, row: TypeSlot): Type {
        let arena = pkg.typeArena
        let kind = codeGenTypeKinds[Int64(row.kind)]
        let modal = match (row.modal) {
            case 0 => ModalInfo()
            case 1 => ModalInfo(CHIRMode.MAYBE)
            case 2 => ModalInfo(CHIRMode.MUST)
            case _ => throw IllegalArgumentException("invalid type modal")
        }
        let args = ArrayList<Type>()
        for (i in 0..row.argLen) { args.add(TypeAt(arena.TypeArgument(id, i))) }
        return match (kind) {
            case TypeKind.TYPE_FUNC =>
                let ret = args.remove(at: args.size - 1)
                context.GetFuncTy(args, ret, hasVarLenParam: (row.flags & 1) != 0,
                    isCFunc: (row.flags & 2) != 0, modal: modal)
            case TypeKind.TYPE_TUPLE => context.GetTupleTy(args, modal: modal)
            case TypeKind.TYPE_RAWARRAY => context.GetRawArrayTy(args[0], dims: row.auxBits, modal: modal)
            case TypeKind.TYPE_VARRAY => context.GetVArrayTy(args[0], row.auxBits, modal: modal)
            case TypeKind.TYPE_REFTYPE => context.GetRefTy(args[0])
            case TypeKind.TYPE_BOXTYPE => context.GetBoxTy(args[0])
            case TypeKind.TYPE_CPOINTER => context.GetCPointerTy(args[0], modal: modal)
            case TypeKind.TYPE_STRUCT => context.GetStructTy((definitions[row.defId] as StructDef).getOrThrow(), args, modal: modal)
            case TypeKind.TYPE_ENUM => context.GetEnumTy((definitions[row.defId] as EnumDef).getOrThrow(), args, modal: modal)
            case TypeKind.TYPE_CLASS => context.GetClassTy((definitions[row.defId] as ClassDef).getOrThrow(), args, modal: modal)
            // ImportType maps a registered binder's object identity to its exact slot, including
            // binderId and modal. An unregistered binder needs its own object for that slot:
            // the context factory interns by identifier and modal alone.
            case TypeKind.TYPE_GENERIC => GenericType(arena.ReadString(row.nameId),
                arena.ReadString(UInt32(row.auxBits)), modal: modal)
            case TypeKind.TYPE_THIS => context.GetThisTy(modal: modal)
            case TypeKind.TYPE_INVALID => context.GetInvalidTy()
            case _ => context.WithModal(BuiltinTypeAt(context, kind), modal)
        }
    }

    private func BuiltinTypeAt(context: CHIRContext, kind: TypeKind): Type {
        return match (kind) {
            case TypeKind.TYPE_INT8 => context.GetInt8Ty()
            case TypeKind.TYPE_INT16 => context.GetInt16Ty()
            case TypeKind.TYPE_INT32 => context.GetInt32Ty()
            case TypeKind.TYPE_INT64 => context.GetInt64Ty()
            case TypeKind.TYPE_UINT8 => context.GetUInt8Ty()
            case TypeKind.TYPE_UINT16 => context.GetUInt16Ty()
            case TypeKind.TYPE_UINT32 => context.GetUInt32Ty()
            case TypeKind.TYPE_UINT64 => context.GetUInt64Ty()
            case TypeKind.TYPE_FLOAT16 => context.GetFloat16Ty()
            case TypeKind.TYPE_FLOAT32 => context.GetFloat32Ty()
            case TypeKind.TYPE_FLOAT64 => context.GetFloat64Ty()
            case TypeKind.TYPE_RUNE => context.GetRuneTy()
            case TypeKind.TYPE_UNIT => context.GetUnitTy()
            case TypeKind.TYPE_VOID => context.GetVoidTy()
            case TypeKind.TYPE_CSTRING => context.GetCStringTy()
            case TypeKind.TYPE_INT_NATIVE => context.GetIntNativeTy()
            case TypeKind.TYPE_UINT_NATIVE => context.GetUIntNativeTy()
            case TypeKind.TYPE_BOOLEAN => context.GetBoolTy()
            case TypeKind.TYPE_NOTHING => context.GetNothingType()
            case _ => throw IllegalArgumentException("invalid arena builtin type")
        }
    }
}
