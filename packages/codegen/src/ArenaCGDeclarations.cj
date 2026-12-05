package cjcj::codegen

import std.collection.ArrayList
import cjcj::chir.*

// Declaration IDs and spans belong to one package. Keep them in the arena's
// original order: vtable indices and inherited field positions are ABI data.
public class ArenaCGDeclarations {
    public let types: ChirTypeReader

    public init(pkg: ChirArenaPackage) {
        types = pkg.typeArena
    }

    public func Name(id: StrId): String {
        if (id == ARENA_INVALID_ID) { "" } else { types.ReadString(id) }
    }

    public func DefinitionOf(id: ChirTypeId): DefSlot {
        types.ReadDefinition(types.ReadType(id).defId)
    }

    public func MemberAt(fields: ArenaSpan, index: UInt32): ArenaMemberSlot {
        types.ReadMember(types.DeclarationIdAt(fields, index))
    }

    public func ConstructorAt(constructors: ArenaSpan, index: UInt32): ArenaEnumConstructorSlot {
        types.ReadEnumConstructor(types.DeclarationIdAt(constructors, index))
    }

    // The type of an inherited member is expressed in the declaring type's
    // binders. Supply its owner along with the member so callers can specialize it.
    public func VisitDeclaredFields(id: DefId, visit: (DefId, ArenaMemberSlot) -> Unit): Unit {
        let def = types.ReadDefinition(id)
        if (def.superClass != ARENA_INVALID_ID) {
            VisitDeclaredFields(types.ReadType(def.superClass).defId, visit)
        }
        for (i in 0..def.members.len) { visit(id, MemberAt(def.members, i)) }
    }

    public func DirectInterfaces(id: DefId): ArrayList<ChirTypeId> {
        let def = types.ReadDefinition(id)
        let result = ArrayList<ChirTypeId>()
        for (i in 0..def.parents.len) {
            let parent = types.DeclarationIdAt(def.parents, i)
            if (parent != def.superClass) { result.add(parent) }
        }
        return result
    }

    public func VTableSizeOf(id: DefId): UInt16 {
        var def = types.ReadDefinition(id)
        if (def.isInterface) { return 0 }
        var count = 1u16
        while (def.superClass != ARENA_INVALID_ID) {
            def = DefinitionOf(def.superClass)
            count++
        }
        return count
    }

    public func VirtualMethods(id: DefId, parent: ChirTypeId): ArenaSpan {
        let tables = types.ReadDefinition(id).vtables
        for (i in 0..tables.len) {
            let table = types.ReadVTable(types.DeclarationIdAt(tables, i))
            if (table.parent == parent) { return table.methods }
        }
        return ArenaSpan()
    }

    public func VirtualMethodAt(methods: ArenaSpan, index: UInt32): ArenaVirtualMethodSlot {
        types.ReadVirtualMethod(types.DeclarationIdAt(methods, index))
    }

    // References to coalesced declarations can carry their own symbol name.
    public func FunctionName(id: FuncId, referenceName!: StrId = ARENA_INVALID_ID): String {
        Name(if (referenceName == ARENA_INVALID_ID) { types.ReadFunction(id).name } else { referenceName })
    }

    public func GlobalName(id: GlobalId, referenceName!: StrId = ARENA_INVALID_ID): String {
        Name(if (referenceName == ARENA_INVALID_ID) { types.ReadGlobal(id).name } else { referenceName })
    }
}
