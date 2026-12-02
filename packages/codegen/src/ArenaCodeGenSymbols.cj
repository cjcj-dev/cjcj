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

    init(pkg: ChirArenaPackage, legacy: Package) {
        this.pkg = pkg
        for (fn in legacy.GetGlobalFunctionsRef()) { BindFunction(fn) }
        for (global in legacy.GetGlobalVarsRef()) { BindGlobal(global) }
        for (def in legacy.GetAllCustomTypeDef()) { BindDefinition(def) }
        if (let Some(fn) <- legacy.GetPackageInitFunc()) { BindFunction(fn) }
        if (let Some(fn) <- legacy.GetPackageLiteralInitFunc()) { BindFunction(fn) }

        // Arguments are interned before their containing type. Generic bounds
        // can refer back to that type, so restore them after all rows exist.
        let generics = ArrayList<(ChirTypeId, GenericType)>()
        for (id in 0..pkg.typeArena.TypeCount()) {
            if (types.contains(id)) { continue }
            let row = pkg.typeArena.ReadType(id)
            let ty = DecodeType(id, row)
            types[id] = ty
            if (let Some(generic) <- (ty as GenericType)) { generics.add((id, generic)) }
        }
        for ((id, generic) in generics) {
            let bounds = ArrayList<Type>()
            for (i in 0..pkg.typeArena.ReadType(id).auxLen) {
                bounds.add(TypeAt(pkg.typeArena.TypeAuxiliary(id, i)))
            }
            generic.SetUpperBounds(bounds)
        }
    }

    func TypeAt(id: ChirTypeId): Type { types.get(id).getOrThrow() }
    func OptionalType(id: ChirTypeId): Option<Type> {
        if (id == ARENA_INVALID_ID) { return None }
        return Some(TypeAt(id))
    }

    func FunctionReference(id: FuncId, name: StrId): Function {
        return functionReferences.get(ReferenceKey(id, name)).getOrThrow()
    }

    func GlobalReference(id: GlobalId, name: StrId): GlobalVar {
        return globalReferences.get(ReferenceKey(id, name)).getOrThrow()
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

    private func DecodeType(id: ChirTypeId, row: TypeSlot): Type {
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
                FuncType(args, ret, hasVarLenParam: (row.flags & 1) != 0, isCFunc: (row.flags & 2) != 0, modal: modal)
            case TypeKind.TYPE_TUPLE => TupleType(args, modal: modal)
            case TypeKind.TYPE_RAWARRAY => RawArrayType(args[0], dims: row.auxBits, modal: modal)
            case TypeKind.TYPE_VARRAY => VArrayType(args[0], row.auxBits, modal: modal)
            case TypeKind.TYPE_REFTYPE => RefType(args[0])
            case TypeKind.TYPE_BOXTYPE => BoxType(args[0])
            case TypeKind.TYPE_CPOINTER => CPointerType(args[0], modal: modal)
            case TypeKind.TYPE_STRUCT => StructType((definitions[row.defId] as StructDef).getOrThrow(), args, modal: modal)
            case TypeKind.TYPE_ENUM => EnumType((definitions[row.defId] as EnumDef).getOrThrow(), args, modal: modal)
            case TypeKind.TYPE_CLASS => ClassType((definitions[row.defId] as ClassDef).getOrThrow(), args, modal: modal)
            case TypeKind.TYPE_GENERIC => GenericType(arena.ReadString(row.nameId), arena.ReadString(UInt32(row.auxBits)), modal: modal)
            case TypeKind.TYPE_THIS => ThisType(modal: modal)
            case TypeKind.TYPE_CSTRING => CStringType(modal: modal)
            case TypeKind.TYPE_BOOLEAN => BooleanType(modal: modal)
            case TypeKind.TYPE_RUNE => RuneType(modal: modal)
            case TypeKind.TYPE_UNIT => UnitType(modal: modal)
            case TypeKind.TYPE_NOTHING => NothingType(modal: modal)
            case TypeKind.TYPE_VOID => VoidType(modal: modal)
            case TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 | TypeKind.TYPE_FLOAT64 => FloatType(kind, modal: modal)
            case TypeKind.TYPE_INVALID => Type(kind)
            case _ => IntType(kind, modal: modal)
        }
    }
}
