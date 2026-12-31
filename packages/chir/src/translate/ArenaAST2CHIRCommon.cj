package cjcj::chir.translate

import cjcj::chir.*
import cjcj::chir.ser.ChirArenaDeserializer
import cjcj::ast.IsExternalForeign
import std.collection.*
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.Decl as AstDecl

extend ArenaAST2CHIR {
    func NeedTranslate(decl: AstDecl): Bool {
        return !noNeedToTranslateDecls.contains(decl)
    }

    func TryToDeserializeCHIR(): Bool {
        try {
            let common = ChirArenaDeserializer.LoadCommonChirArena(opts.commonPartChirs)
            commonInput = Some(common)
            return true
        } catch (e: IllegalArgumentException) {
            eprintln(e.message)
            return false
        }
    }

    func PreserveCommonInput(arena: ChirArenaPackage): Unit {
        let common = commonInput ?? return ()
        for (id in 0..common.FunctionCount()) {
            let body = common.GetBody(id) ?? continue
            common.DetachBody(id)
            body.Unfreeze()
            for (i in 0..body.ValueCount()) {
                let value = body.ValueIdAt(i)
                let row = body.ReadValue(value)
                let ty = match (ArenaValueTag(value)) {
                    case tag where tag == ARENA_FUNCTION => arena.typeArena.ReadFunction(row.meta).signature
                    case tag where tag == ARENA_GLOBAL => arena.typeArena.ReadGlobal(row.meta).typeId
                    case _ => continue
                }
                // An operand alias can carry its own specialized signature.
                let (name, _) = body.ValueNames(value)
                let canonical = if (ArenaValueTag(value) == ARENA_FUNCTION) {
                    arena.typeArena.ReadFunction(row.meta).name
                } else { arena.typeArena.ReadGlobal(row.meta).name }
                if (row.typeId != ty && (name == ARENA_INVALID_ID || name == canonical)) {
                    body.UpdateValueType(value, ty)
                }
            }
            body.Freeze()
            PublishBody(arena, body)
        }
        commonInput = None
    }

    func BuildDeserializedTable(common: ChirArenaPackage): Unit {
        arena.wireMetadata = common.wireMetadata
        arena.globals.add(all: common.globals)
        arena.definitions.add(all: common.definitions)
        arena.srcCodeImportedVars.add(all: common.srcCodeImportedVars)
        let imported = HashSet<FuncId>()
        for (fn in common.srcCodeImportedFuncs where imported.add(fn)) { arena.srcCodeImportedFuncs.add(fn) }
        for (id in common.definitions) {
            let name = types.ReadString(types.ReadDefinition(id).name)
            if (!deserializedDefs.contains(name)) { deserializedDefs[name] = id }
        }
        for (id in common.globals) {
            let name = types.ReadString(types.ReadGlobal(id).name)
            if (!deserializedGlobals.contains(name)) { deserializedGlobals[name] = id }
            globalNames[name] = id
        }
        for (id in 0..common.FunctionCount()) {
            let fn = types.ReadFunction(id)
            if (fn.name == ARENA_INVALID_ID) { continue }
            let name = types.ReadString(fn.name)
            let key = if (HasFunctionAttr(fn, Attribute.FOREIGN)) { types.ReadString(fn.linkageName) } else { name }
            if (!deserializedFuncs.contains(key)) { deserializedFuncs[key] = id }
            functionNames[name] = id
        }
    }

    private func MaybeDeserialized(decl: AstDecl): Bool {
        if (opts.IsCompilingCJMPSpecific() &&
            (decl.TestAttr(AstAttribute.SPECIFIC) || decl.TestAttr(AstAttribute.FROM_COMMON_PART) ||
                decl.TestAttr(AstAttribute.GENERIC_INSTANTIATED) || decl.TestAttr(AstAttribute.IMPORTED))) {
            return true
        }
        if (let Some(outerDecl) <- decl.outerDecl) {
            return outerDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)
        }
        return false
    }

    func DeserializedId(decl: AstDecl, table: HashMap<String, UInt32>): Option<UInt32> {
        if (!MaybeDeserialized(decl)) {
            return None
        }
        let key = if (IsExternalForeign(decl) && decl.IsFunc()) {
            decl.rawMangleName
        } else {
            GLOBAL_VALUE_PREFIX + decl.mangledName
        }
        let result = table.get(key) ?? return None
        if (!decl.TestAttr(AstAttribute.SPECIFIC) &&
            !(decl.TestAttr(AstAttribute.COMMON) && decl.TestAttr(AstAttribute.IMPORTED))) {
            noNeedToTranslateDecls.add(decl)
        }
        return result
    }
}
