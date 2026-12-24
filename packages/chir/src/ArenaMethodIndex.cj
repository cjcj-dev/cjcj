package cjcj::chir

import std.collection.*

// Every condition ArenaGetExpectedFunc tests before it compares signatures.
struct ArenaMethodKey <: Hashable & Equatable<ArenaMethodKey> {
    ArenaMethodKey(let owner: DefId, let name: String, let isStatic: Bool, let arity: Int64, let params: Int64) {}

    public func hashCode(): Int64 {
        var hasher = DefaultHasher()
        hasher.write(owner)
        hasher.write(name)
        hasher.write(isStatic)
        hasher.write(arity)
        hasher.write(params)
        return hasher.finish()
    }

    public operator func ==(that: ArenaMethodKey): Bool {
        owner == that.owner && arity == that.arity && params == that.params && isStatic == that.isStatic &&
            name == that.name
    }

    public operator func !=(that: ArenaMethodKey): Bool { !(this == that) }
}

// Immutable after construction, so body-lowering workers share it without a lock.
// Each candidate list keeps the owner's declaration order: the first match wins.
class ArenaMethodIndex {
    private let methods = HashMap<ArenaMethodKey, ArrayList<(FuncId, FuncId)>>()

    init(pkg: ChirArenaPackage) {
        let types = pkg.typeArena
        for (owner in 0..types.DefinitionCount()) {
            let span = types.ReadDefinition(owner).methods
            for (i in 0..span.len) {
                let id = types.DeclarationIdAt(span, i)
                let method = types.ReadFunction(id)
                if (method.signature == ARENA_INVALID_ID) { continue }
                let raw = pkg.WrappedRawMethod(id) ?? id
                let sourceName = types.ReadFunction(raw).sourceName
                if (sourceName == ARENA_INVALID_ID) { continue }
                let key = ArenaMethodKey(owner, types.ReadString(sourceName),
                    ArenaOptAttr(method.attrBits, method.attrHigh, Attribute.STATIC),
                    Int64(method.genericParams.len), Int64(types.ReadType(method.signature).argLen))
                if (let Some(list) <- methods.get(key)) {
                    list.add((id, raw))
                } else {
                    methods[key] = ArrayList<(FuncId, FuncId)>([(id, raw)])
                }
            }
        }
    }

    // (method, wrapped raw method or the method itself)
    func Candidates(key: ArenaMethodKey): Option<ArrayList<(FuncId, FuncId)>> { methods.get(key) }
}
