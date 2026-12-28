package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.{CORE_PACKAGE_NAME, REFLECT_PACKAGE_NAME}
import std.collection.*

// Pure std.* packages whose package initializers only initialize package-private
// constants/state with no external side effects when the importing package
// references zero non-init symbols from them.
// Excludes std.core, std.console, std.ast, std.runtime (tracing/atExit),
// std.deriving* (@Derive registration), std.unittest*, and all non-std packages.
private let PURE_STD_PACKAGES: HashSet<String> = HashSet<String>([
    "std.sync",
    "std.collection",
    "std.database",
    "std.net",
    "std.io",
    "std.convert",
    "std.argopt",
    "std.objectpool",
    "std.reflect",
    "std.fs",
    "std.overflow",
    "std.binary",
    "std.unicode",
    "std.random",
    "std.sort",
    "std.env",
    "std.process",
    "std.time",
    "std.regex",
    "std.posix",
    "std.crypto",
    "std.ref",
    "std.math",
    "std.collection.concurrent",
    "std.database.sql",
    "std.crypto.digest",
    "std.crypto.cipher",
    "std.math.numeric",
    "std.concurrent"
])

internal func IsCoreFutureMethod(types: ChirTypeArena, fn: FuncSlot): Bool {
    if (fn.owner == ARENA_INVALID_ID) { return false }
    let def = types.ReadDefinition(fn.owner)
    if (def.packageName != ARENA_INVALID_ID && def.sourceName != ARENA_INVALID_ID &&
        types.ReadString(def.packageName) == CORE_PACKAGE_NAME &&
        types.ReadString(def.sourceName) == "Future") {
        return true
    }
    if (def.extendedType != ARENA_INVALID_ID) {
        let extDefId = types.ReadType(def.extendedType).defId
        if (extDefId != ARENA_INVALID_ID) {
            let extDef = types.ReadDefinition(extDefId)
            return extDef.packageName != ARENA_INVALID_ID && extDef.sourceName != ARENA_INVALID_ID &&
                types.ReadString(extDef.packageName) == CORE_PACKAGE_NAME &&
                types.ReadString(extDef.sourceName) == "Future"
        }
    }
    return false
}

private struct PruneCandidate {
    PruneCandidate(let ownerId: FuncId, let exprId: ExprId, let calleeId: FuncId, let pkgName: String) {}
}

public class ArenaPruneUnusedStdInits {
    public static func RunOnPackage(pkg: ChirArenaPackage): Int64 {
        let types = pkg.typeArena
        let importsFuncs = HashSet<FuncId>()
        if (pkg.importsInitFunc != ARENA_INVALID_ID) { importsFuncs.add(pkg.importsInitFunc) }
        if (pkg.literalImportsInitFunc != ARENA_INVALID_ID) { importsFuncs.add(pkg.literalImportsInitFunc) }
        if (importsFuncs.isEmpty()) {
            return 0
        }

        // 1. Collect candidate calls to imported pure std.* package initializers inside
        //    the current package's imports-init helpers.
        let candidates = ArrayList<PruneCandidate>()
        let candidatePkgNames = HashSet<String>()
        for (initHelperId in importsFuncs) {
            let body = pkg.GetBody(initHelperId) ?? continue
            for (e in 0..body.ExprCount()) {
                if (body.IsDeleted(e)) { continue }
                let row = body.ReadExpr(e)
                if (ArenaExprKind(row.kind) != ExprKind.APPLY) { continue }
                if (body.OperandCount(e) == 0) { continue }
                let calleeValId = body.Operand(e, 0)
                if (ArenaValueTag(calleeValId) != ARENA_FUNCTION) { continue }
                let calleeId = body.ReadValue(calleeValId).meta
                let calleeRow = types.ReadFunction(calleeId)
                if ((calleeRow.attrBits & ArenaAttr(Attribute.IMPORTED)) == 0 ||
                    (calleeRow.attrBits & ArenaAttr(Attribute.INITIALIZER)) == 0 ||
                    calleeRow.packageName == ARENA_INVALID_ID) {
                    continue
                }
                let depPkg = types.ReadString(calleeRow.packageName)
                if (depPkg == pkg.name || !PURE_STD_PACKAGES.contains(depPkg)) { continue }
                if (row.result != ARENA_INVALID_ID && body.ReadValue(row.result).userLen != 0) { continue }
                candidates.add(PruneCandidate(initHelperId, e, calleeId, depPkg))
                candidatePkgNames.add(depPkg)
            }
        }
        if (candidates.isEmpty()) {
            return 0
        }

        // 2. Scan all live CHIR functions, globals, definitions, and types for referenced packages.
        let usedPackages = HashSet<String>()
        let visitedTypes = HashSet<ChirTypeId>()
        let visitedDefs = HashSet<DefId>()
        let visitedFuncs = HashSet<FuncId>()
        let visitedGlobals = HashSet<GlobalId>()

        func markPkg(strId: StrId): Unit {
            if (strId == ARENA_INVALID_ID) { return }
            let name = types.ReadString(strId)
            if (name == REFLECT_PACKAGE_NAME || candidatePkgNames.contains(name)) {
                usedPackages.add(name)
            }
        }

        let scanTypeBox = Box<Option<(ChirTypeId) -> Unit>>(None)
        let scanDefBox = Box<Option<(DefId) -> Unit>>(None)

        let scanDef = { defId: DefId =>
            if (defId == ARENA_INVALID_ID || !visitedDefs.add(defId)) { return }
            let def = types.ReadDefinition(defId)
            markPkg(def.packageName)
            let scanType = scanTypeBox.value.getOrThrow()
            if (def.superClass != ARENA_INVALID_ID) { scanType(def.superClass) }
            if (def.extendedType != ARENA_INVALID_ID) { scanType(def.extendedType) }
            for (i in 0..def.parents.len) {
                scanType(types.DeclarationIdAt(def.parents, i))
            }
        }
        scanDefBox.value = Some(scanDef)

        let scanType = { tyId: ChirTypeId =>
            if (tyId == ARENA_INVALID_ID || !visitedTypes.add(tyId)) { return }
            let ty = types.ReadType(tyId)
            if (ty.defId != ARENA_INVALID_ID) {
                scanDef(ty.defId)
            }
            for (i in 0..ty.argLen) {
                scanTypeBox.value.getOrThrow()(types.TypeArgument(tyId, i))
            }
        }
        scanTypeBox.value = Some(scanType)

        let scanFunc = { fnId: FuncId =>
            if (fnId == ARENA_INVALID_ID || !visitedFuncs.add(fnId)) { return }
            let fn = types.ReadFunction(fnId)
            markPkg(fn.packageName)
            if (fn.owner != ARENA_INVALID_ID) { scanDef(fn.owner) }
            if (fn.signature != ARENA_INVALID_ID) { scanType(fn.signature) }
            if (fn.sourceSignature != ARENA_INVALID_ID) { scanType(fn.sourceSignature) }
            for (i in 0..fn.genericParams.len) {
                scanType(types.DeclarationIdAt(fn.genericParams, i))
            }
        }

        let scanGlobal = { gvId: GlobalId =>
            if (gvId == ARENA_INVALID_ID || !visitedGlobals.add(gvId)) { return }
            let gv = types.ReadGlobal(gvId)
            markPkg(gv.packageName)
            if (gv.typeId != ARENA_INVALID_ID) { scanType(gv.typeId) }
            if (gv.initializerKind == 2 && gv.initializer != ARENA_INVALID_ID) { scanFunc(gv.initializer) }
        }

        // Conservative reflection guard: any std.reflect definition or source import aborts pruning.
        for (defId in pkg.definitions) {
            let def = types.ReadDefinition(defId)
            if (def.packageName != ARENA_INVALID_ID && types.ReadString(def.packageName) == REFLECT_PACKAGE_NAME) {
                return 0
            }
            if (def.packageName != ARENA_INVALID_ID && types.ReadString(def.packageName) == pkg.name) {
                scanDef(defId)
                for (i in 0..def.members.len) {
                    let member = types.ReadMember(types.DeclarationIdAt(def.members, i))
                    if (member.typeId != ARENA_INVALID_ID) { scanType(member.typeId) }
                }
                for (i in 0..def.constructors.len) {
                    let ctor = types.ReadEnumConstructor(types.DeclarationIdAt(def.constructors, i))
                    if (ctor.signature != ARENA_INVALID_ID) { scanType(ctor.signature) }
                }
                for (i in 0..def.methods.len) {
                    let mId = types.DeclarationIdAt(def.methods, i)
                    if (pkg.HasBody(mId) || !importsFuncs.contains(mId)) {
                        scanFunc(mId)
                    }
                }
                for (i in 0..def.vtables.len) {
                    let vt = types.ReadVTable(types.DeclarationIdAt(def.vtables, i))
                    if (vt.parent != ARENA_INVALID_ID) { scanType(vt.parent) }
                    for (j in 0..vt.methods.len) {
                        let entry = types.ReadVirtualMethod(types.DeclarationIdAt(vt.methods, j))
                        if (entry.implementation != ARENA_INVALID_ID) { scanFunc(entry.implementation) }
                        if (entry.signature != ARENA_INVALID_ID) { scanType(entry.signature) }
                    }
                }
            }
        }
        for (fnId in pkg.srcCodeImportedFuncs) {
            let fn = types.ReadFunction(fnId)
            if (fn.packageName != ARENA_INVALID_ID && types.ReadString(fn.packageName) == REFLECT_PACKAGE_NAME) {
                return 0
            }
        }
        for (gvId in pkg.globals) {
            scanGlobal(gvId)
        }

        // Only collect direct references in workers. The recursive walk of
        // signatures, supertypes and definitions still visits each ID once.
        if (usedPackages.contains(REFLECT_PACKAGE_NAME)) { return 0 }
        let refs = Array<PruneReferences>(pkg.passJobs, { _ => PruneReferences() })
        ArenaForEachFunctionWorker(pkg, pkg.passJobs, { w =>
            { id: FuncId, body: ChirFuncArena =>
                if (!importsFuncs.contains(id)) { refs[w].Scan(id, body) }
            }
        })
        for (worker in refs) {
            for (id in worker.funcIds) { scanFunc(id) }
            for (id in worker.globalIds) { scanGlobal(id) }
            for (id in worker.typeIds) { scanType(id) }
            if (usedPackages.contains(REFLECT_PACKAGE_NAME)) { return 0 }
        }

        // 3. Prune calls to unused pure std.* package initializers and sync dependentInitPackages.
        let prunedPackages = HashSet<String>()
        let modifiedBodies = HashSet<FuncId>()
        var prunedCount: Int64 = 0
        for (cand in candidates) {
            if (usedPackages.contains(cand.pkgName)) { continue }
            let body = pkg.GetBody(cand.ownerId) ?? continue
            if (modifiedBodies.add(cand.ownerId)) {
                body.Unfreeze()
            }
            body.RemoveExpr(cand.exprId)
            prunedPackages.add(cand.pkgName)
            prunedCount++
        }
        if (prunedCount > 0) {
            for (modId in modifiedBodies) {
                if (let Some(body) <- pkg.GetBody(modId)) {
                    let _ = body.Freeze(verify: false)
                }
            }
            if (!prunedPackages.isEmpty() && !pkg.dependentInitPackages.isEmpty()) {
                let kept = ArrayList<(String, FuncId)>()
                for (entry in pkg.dependentInitPackages) {
                    if (!prunedPackages.contains(entry[0])) {
                        kept.add(entry)
                    }
                }
                pkg.dependentInitPackages.clear()
                pkg.dependentInitPackages.add(all: kept)
            }
        }
        return prunedCount
    }
}

private class PruneReferences {
    let typeIds = HashSet<ChirTypeId>()
    let funcIds = HashSet<FuncId>()
    let globalIds = HashSet<GlobalId>()

    func Scan(fnId: FuncId, body: ChirFuncArena): Unit {
        funcIds.add(fnId)
        for (v in 0..body.ValueCount()) {
            let valId = body.ValueIdAt(v)
            if (ArenaValueTag(valId) == ARENA_PARAMETER) {
                typeIds.add(body.ReadValue(valId).typeId)
            }
        }
        for (b in 0..body.BlockCount()) {
            if (body.ReadBlock(b).group == ARENA_INVALID_ID) { continue }
            let catches = body.CatchTypes(b)
            for (k in 0..catches.len) {
                typeIds.add(body.IdAt(catches, k))
            }
        }
        for (e in 0..body.ExprCount()) {
            if (body.IsDeleted(e)) { continue }
            let row = body.ReadExpr(e)
            if (row.result != ARENA_INVALID_ID) {
                typeIds.add(body.ReadValue(row.result).typeId)
            }
            let opCount = body.OperandCount(e)
            for (i in 0..opCount) {
                let opId = body.Operand(e, i)
                let op = body.ReadValue(opId)
                if (op.typeId != ARENA_INVALID_ID) { typeIds.add(op.typeId) }
                let opTag = ArenaValueTag(opId)
                if (opTag == ARENA_FUNCTION) {
                    funcIds.add(op.meta)
                } else if (opTag == ARENA_GLOBAL) {
                    globalIds.add(op.meta)
                }
            }
            let kind = ArenaExprKind(row.kind)
            let payload = body.Payload(e)
            match (kind) {
                case ExprKind.ALLOCATE | ExprKind.TRY_ALLOCATE |
                     ExprKind.RAW_ARRAY_ALLOCATE | ExprKind.TRY_RAW_ARRAY_ALLOCATE |
                     ExprKind.INSTANCEOF | ExprKind.GET_RTTI_STATIC =>
                    if (payload.len > 0) {
                        typeIds.add(UInt32(body.WordAt(payload, 0)))
                    }
                case ExprKind.APPLY | ExprKind.TRY_APPLY |
                     ExprKind.INVOKE | ExprKind.TRY_INVOKE |
                     ExprKind.INVOKESTATIC | ExprKind.TRY_INVOKESTATIC =>
                    if (payload.len > 0) {
                        let span = ArenaSpan.Unpack(body.WordAt(payload, 0))
                        for (k in 0..span.len) { typeIds.add(body.IdAt(span, k)) }
                    }
                    if (payload.len > 1) {
                        let thisTy = UInt32(body.WordAt(payload, 1))
                        if (thisTy != ARENA_INVALID_ID) { typeIds.add(thisTy) }
                    }
                case ExprKind.GET_INSTANTIATE_VALUE |
                     ExprKind.INTRINSIC | ExprKind.TRY_INTRINSIC =>
                    if (payload.len > 0) {
                        let span = ArenaSpan.Unpack(body.WordAt(payload, 0))
                        for (k in 0..span.len) { typeIds.add(body.IdAt(span, k)) }
                    }
                case ExprKind.SPAWN | ExprKind.TRY_SPAWN =>
                    if (payload.len > 0) {
                        let spawned = UInt32(body.WordAt(payload, 0))
                        if (spawned != ARENA_INVALID_ID) { funcIds.add(spawned) }
                    }
                case _ => ()
            }
        }
    }
}
