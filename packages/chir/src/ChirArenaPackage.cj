package cjcj::chir

import std.collection.HashMap

// Build and publish on one thread. After publication each body slot has one
// owner. CodeGen can give other workers a reader before the owner detaches it.
public class ChirArenaPackage {
    public let typeArena: ChirTypeArena
    private let functionIds: HashMap<Int64, FuncId>
    private let bodies: Array<Option<ChirFuncArena>>

    private init(types: ChirTypeArena, ids: HashMap<Int64, FuncId>, bodies: Array<Option<ChirFuncArena>>) {
        typeArena = types
        functionIds = ids
        this.bodies = bodies
    }

    public static func BuildFromLegacyPackage(pkg: Package): ChirArenaPackage {
        let types = ChirTypeArena()
        types.ImportPackageDecls(pkg)
        let ids = HashMap<Int64, FuncId>()
        let imported = HashMap<FuncId, ChirFuncArena>()
        var size: Int64 = 0
        for (fn in pkg.GetGlobalFuncsWithBody()) {
            if (ids.contains(fn.nodeId)) { continue }
            let body = try {
                let importedBody = ChirArenaImporter.ImportFunction(fn, types)
                importedBody.Freeze()
                importedBody
            } catch (e: IllegalArgumentException) {
                throw IllegalArgumentException("cannot freeze " + fn.GetIdentifier() + " for CodeGen: " + e.message)
            }
            let symbol = body.FunctionId()
            // The importer groups references by raw mangled name. Distinct
            // optimized definitions can share that name while each has its
            // own LLVM linkage name and body owner.
            let id = if (imported.contains(symbol)) { AddDefinition(types, fn) } else { symbol }
            ids[fn.nodeId] = id
            imported[id] = body
            size = max(size, Int64(id) + 1)
        }
        return ChirArenaPackage(types, ids, Array<Option<ChirFuncArena>>(size, { i => imported.get(UInt32(i)) }))
    }

    private static func AddDefinition(types: ChirTypeArena, fn: Function): FuncId {
        var row = FuncSlot()
        let attrs = fn.SnapshotAttrs()
        row.attrBits = attrs.GetRawAttrs()
        row.attrHigh = attrs.GetHiAttrs()
        row.signature = types.ImportOptionalType(fn.GetType())
        if (let Some(sig) <- fn.GetOverrideSrcFuncType()) { row.sourceSignature = types.ImportType(sig) }
        row.name = types.strings.Intern(fn.GetIdentifier())
        row.sourceName = types.strings.Intern(fn.GetSrcCodeIdentifier())
        row.linkageName = types.strings.Intern(fn.GetRawMangledName())
        row.packageName = types.strings.Intern(fn.GetPackageName())
        row.defined = true
        row.kind = UInt8(FuncKindIndex(fn.GetFuncKind()))
        row.linkage = UInt8(LinkageToInt(fn.GetLinkage()))
        row.isCFFIWrapper = fn.IsCFFIWrapper()
        row.propLoc = types.EncodeFunctionLocation(fn.GetPropLocation())
        if (let Some(owner) <- fn.GetParentCustomTypeDef()) { row.owner = types.ImportDefinition(owner) }
        if (let Some(decl) <- fn.GetGenericDecl()) { row.genericDecl = types.ImportFunctionDecl(decl) }
        let generics = fn.GetGenericTypeParamsRef()
        row.genericParams = types.StoreDeclarationIds(Array<ChirTypeId>(generics.size, { i =>
            types.ImportType(generics[i])
        }))
        let params = fn.GetParams()
        row.defaultHelpers = types.StoreDeclarationIds(Array<FuncId>(params.size, { i =>
            types.ImportDefaultHelper(params[i])
        }))
        return types.AddFunction(row)
    }

    public func FindFunctionId(fn: Function): Option<FuncId> { functionIds.get(fn.nodeId) }

    public func GetBody(id: FuncId): Option<ChirFuncArena> {
        if (Int64(id) >= bodies.size) { return None }
        return bodies[Int64(id)]
    }

    public func HasBody(id: FuncId): Bool { GetBody(id).isSome() }

    public func DetachBody(id: FuncId): Unit {
        bodies[Int64(id)] = None
    }
}
