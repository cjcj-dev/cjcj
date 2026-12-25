package cjcj::chir.opt

import cjcj::chir.*

// A nominal definition together with the type arguments one use supplies.
// CHIR keeps Box<Int64> as the generic definition plus arguments, so member
// types have to be read through those arguments. Every query only reads the
// type arena: optimizer workers run while it is closed to new types.
class ArenaConcreteClass {
    let id: DefId
    let def: DefSlot
    private let types: ChirTypeReader
    private let args: Array<ChirTypeId>

    private init(types: ChirTypeReader, id: DefId, args: Array<ChirTypeId>) {
        this.types = types
        this.id = id
        this.args = args
        def = types.ReadDefinition(id)
    }

    static func Of(types: ChirTypeReader, ty: ChirTypeId): Option<ArenaConcreteClass> {
        if (ty == ARENA_INVALID_ID) { return None }
        let row = types.ReadType(ty)
        if (row.defId == ARENA_INVALID_ID) { return None }
        let args = Array<ChirTypeId>(Int64(row.argLen), { i => types.TypeArgument(ty, UInt32(i)) })
        return Some(ArenaConcreteClass(types, row.defId, args))
    }

    func Arity(): UInt32 {
        if (def.genericParams.len != 0) { return def.genericParams.len }
        if (def.typeId == ARENA_INVALID_ID) { return 0 }
        return types.ReadType(def.typeId).argLen
    }

    func HasExpectedArity(): Bool { Int64(Arity()) == args.size }

    func TypeArgs(): Array<ChirTypeId> { args }

    func BoundArgument(ty: ChirTypeId): Option<ChirTypeId> {
        for (i in 0..args.size) {
            if (Parameter(UInt32(i)) == ty) {
                return if (args[i] == ARENA_INVALID_ID) { None } else { Some(args[i]) }
            }
        }
        return None
    }

    // Substitute concrete type arguments through parameters and compound types
    // using read-only lookups on the frozen type arena.
    func Resolve(ty: ChirTypeId): Option<ChirTypeId> {
        if (ty == ARENA_INVALID_ID) { return None }
        if (!IsGenericRelated(types, ty)) { return Some(ty) }
        if (let Some(bound) <- BoundArgument(ty)) { return Some(bound) }
        let row = types.ReadType(ty)
        if (row.typeKind == TypeKind.TYPE_GENERIC || row.argLen == 0) { return None }
        let resolved = Array<ChirTypeId>(Int64(row.argLen), repeat: ARENA_INVALID_ID)
        for (i in 0..row.argLen) {
            let arg = Resolve(types.TypeArgument(ty, i)) ?? return None
            resolved[Int64(i)] = arg
        }
        let found = types.LookupType(row, resolved)
        return if (found == ARENA_INVALID_ID) { None } else { Some(found) }
    }

    private func Parameter(index: UInt32): ChirTypeId {
        if (def.genericParams.len != 0) {
            return if (index < def.genericParams.len) { types.DeclarationIdAt(def.genericParams, index) } else {
                ARENA_INVALID_ID
            }
        }
        if (def.typeId == ARENA_INVALID_ID || index >= types.ReadType(def.typeId).argLen) { return ARENA_INVALID_ID }
        return types.TypeArgument(def.typeId, index)
    }

    func RawMemberType(index: UInt32): ChirTypeId {
        types.ReadMember(types.DeclarationIdAt(def.members, index)).typeId
    }

    // `index` counts only the members this class declares itself.
    func MemberType(index: UInt32): Option<ChirTypeId> {
        Resolve(RawMemberType(index))
    }

    // An argument that cannot be resolved stays invalid. It matters only if a
    // member of the superclass uses it.
    func Superclass(): Option<ArenaConcreteClass> {
        let parent = Of(types, def.superClass) ?? return None
        let resolved = Array<ChirTypeId>(parent.args.size, { i => Resolve(parent.args[i]) ?? ARENA_INVALID_ID })
        return Some(ArenaConcreteClass(types, parent.id, resolved))
    }

    func Names(ty: ChirTypeId): Bool {
        let row = types.ReadType(ty)
        if (row.defId != id || Int64(row.argLen) != args.size) { return false }
        for (i in 0..args.size) {
            if (args[i] == ARENA_INVALID_ID || types.TypeArgument(ty, UInt32(i)) != args[i]) { return false }
        }
        return true
    }

    func DeclaresFinalizer(): Bool {
        DeclaresFinalizer(def) ||
            (def.genericDecl != ARENA_INVALID_ID && DeclaresFinalizer(types.ReadDefinition(def.genericDecl)))
    }

    private func DeclaresFinalizer(owner: DefSlot): Bool {
        for (i in 0..owner.methods.len) {
            let method = types.ReadFunction(types.DeclarationIdAt(owner.methods, i))
            if (method.kind == UInt8(FuncKindIndex(FuncKind.FINALIZER))) { return true }
        }
        return false
    }

    // True only when every definition up to std.core's Object is visible in
    // this package and none of them declares ~init().
    func NeverFinalized(): Bool {
        var owner: ArenaConcreteClass = this
        while (true) {
            if (owner.DeclaresFinalizer()) { return false }
            if (IsObject(types, owner.def.typeId)) { return true }
            let attrs = (owner.def.attrBits, owner.def.attrHigh)
            if (ArenaHasAttr(attrs, Attribute.IMPORTED) || ArenaHasAttr(attrs, Attribute.FOREIGN)) { return false }
            if (owner.def.superClass == ARENA_INVALID_ID) { return true }
            owner = owner.Superclass() ?? return false
        }
        return false
    }
}
