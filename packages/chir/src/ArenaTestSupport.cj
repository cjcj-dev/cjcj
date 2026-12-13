package cjcj::chir

@When[test]
foreign {
    func CJ_MCC_getTypeByQualifiedName(name: CString): CPointer<UInt8>
}

@When[test]
struct ArenaReferenceControl {
    let expr: ExprSlot = ExprSlot()
    let managed: Array<UInt8> = [0u8]
}

// Keep the operation in a closure so exception assertions check runtime behavior
// even when the compiler can infer the concrete exception type at the call site.
@When[test]
func ArenaThrows<E>(operation: () -> Unit): Bool where E <: Exception {
    try {
        operation()
    } catch (e: Exception) {
        if (e is E) { return true }
        throw e
    }
    return false
}

// Populate CR01 sidecars that are private to the CHIR module.
@When[test]
public class ArenaWireFixture {
    public static func SetDefinitionLocation(pkg: ChirArenaPackage, id: DefId, loc: DebugLocation): Unit {
        var extra = WireDeclExtra()
        extra.loc = pkg.typeArena.EncodeFunctionLocation(loc)
        pkg.wireMetadata.defs[id] = extra
    }

    public static func SetDefaultHost(pkg: ChirArenaPackage, helper: FuncId, owner: FuncId, param: ValId): Unit {
        var extra = WireDeclExtra()
        extra.hostFunc = owner
        extra.hostParam = param
        pkg.wireMetadata.funcs[helper] = extra
    }

    public static func DefaultHost(pkg: ChirArenaPackage, helper: FuncId): (FuncId, ValId) {
        let extra = pkg.wireMetadata.funcs[helper]
        return (extra.hostFunc, extra.hostParam)
    }

    public static func SetWarning(body: ChirFuncArena, param: ValId, loc: DebugLocation): Unit {
        body.SetValueAnnotations(param, [ArenaAnnotationSlot(CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING,
            body.EncodeLocation(loc))])
    }

    public static func Warning(body: ChirFuncArena, param: ValId): DebugLocation {
        let entry = body.ReadAnnotation(body.ValueAnnotations(param), 0)
        ArenaRequire(entry.kind == CHIRFB_ANNOTATION_DEBUG_LOCATION_INFO_FOR_WARNING, "missing parameter location")
        return body.DecodeLocation(entry.bits)
    }

    public static func SetFeatures(pkg: ChirArenaPackage, id: UInt32, features: Array<String>,
        global!: Bool = false): Unit {
        let table = if (global) { pkg.wireMetadata.globals } else { pkg.wireMetadata.funcs }
        let types = pkg.typeArena
        let linkage = if (global) { types.ReadGlobal(id).linkage } else { types.ReadFunction(id).linkage }
        var extra = table.get(id) ?? WireDeclExtra()
        extra.features = types.StoreDeclarationIds(features.map(types.InternString))
        extra.annotations = pkg.wireMetadata.annotations.Append(
            [ArenaAnnotationSlot(CHIRFB_ANNOTATION_LINK_TYPE_INFO, UInt64(linkage))])
        table[id] = extra
    }

    public static func Features(pkg: ChirArenaPackage, id: UInt32, global!: Bool = false): Array<String> {
        let extra = if (global) { pkg.wireMetadata.globals[id] } else { pkg.wireMetadata.funcs[id] }
        let types = pkg.typeArena
        return Array<String>(Int64(extra.features.len), { i =>
            types.ReadString(types.DeclarationIdAt(extra.features, UInt32(i)))
        })
    }
}
