package cjcj::codegen

import cjcj::chir.*
import std.collection.*
import cjcj::option.CGUOptTier
import std.sort.*

public class SubCHIRPackage {
    public var mainModule: Bool = false
    public var subCHIRPackageIdx: Int64 = 0
    public var exprNumInChirFuncs: Int64 = 0
    internal var importedExprNum: Int64 = 0
    internal var backendCost: Int64 = 0
    public var optTier: CGUOptTier = CGUOptTier.Hot
    public var splitNum: Int64
    public let chirCustomDefs: ArrayList<ArenaDefinition> = ArrayList<ArenaDefinition>()
    public let chirGVs: ArrayList<ArenaGlobal> = ArrayList<ArenaGlobal>()
    public let chirFuncs: ArrayList<ArenaFunction> = ArrayList<ArenaFunction>()
    public let chirImportedInlineFuncs = ArrayList<ArenaFunction>()
    private let importedInlineFuncNames = HashSet<String>()
    public let chirForeigns: ArrayList<ArenaFunction> = ArrayList<ArenaFunction>()
    public let chirImportedCFuncs: ArrayList<ArenaFunction> = ArrayList<ArenaFunction>()
    private let ownedCustomDefNames: HashSet<String> = HashSet<String>()
    private let ownedGlobalVarNames: HashSet<String> = HashSet<String>()
    private let ownedFuncNames: HashSet<String> = HashSet<String>()
    private let ownedForeignNames: HashSet<String> = HashSet<String>()
    private let ownedImportedCFuncNames: HashSet<String> = HashSet<String>()
    private let ownedTypeTemplateNames: HashSet<String> = HashSet<String>()

    public init(splitNum: Int64, index!: Int64 = 0) {
        this.splitNum = splitNum
        subCHIRPackageIdx = index
    }

    public func Clear(): Unit {
        chirCustomDefs.clear()
        chirGVs.clear()
        chirFuncs.clear()
        exprNumInChirFuncs = 0
        importedExprNum = 0
        backendCost = 0
        optTier = CGUOptTier.Hot
        chirImportedInlineFuncs.clear()
        importedInlineFuncNames.clear()
        chirForeigns.clear()
        chirImportedCFuncs.clear()
        ownedCustomDefNames.clear()
        ownedGlobalVarNames.clear()
        ownedFuncNames.clear()
        ownedForeignNames.clear()
        ownedImportedCFuncNames.clear()
        ownedTypeTemplateNames.clear()
    }

    public func OwnsCustomDef(def: ArenaDefinition): Bool {
        return OwnsCustomDefName(def.GetIdentifierWithoutPrefix())
    }

    func OwnsCustomDefName(name: String): Bool {
        if (ownedCustomDefNames.size == chirCustomDefs.size) {
            return ownedCustomDefNames.contains(name)
        }
        for (ownedDef in chirCustomDefs) {
            if (ownedDef.GetIdentifierWithoutPrefix() == name) {
                return true
            }
        }
        return false
    }

    public func OwnsGlobalVar(globalVar: ArenaGlobal): Bool {
        let name = globalVar.GetIdentifierWithoutPrefix()
        if (ownedGlobalVarNames.size == chirGVs.size) {
            return ownedGlobalVarNames.contains(name)
        }
        for (ownedGV in chirGVs) {
            if (ownedGV.GetIdentifierWithoutPrefix() == name) {
                return true
            }
        }
        return false
    }

    public func AddGlobalVar(globalVar: ArenaGlobal): Bool {
        let name = globalVar.GetIdentifierWithoutPrefix()
        if (ownedGlobalVarNames.contains(name)) {
            return false
        }
        ownedGlobalVarNames.add(name)
        chirGVs.add(globalVar)
        backendCost += 4
        return true
    }

    public func AddCustomDef(def: ArenaDefinition): Bool {
        let name = def.GetIdentifierWithoutPrefix()
        if (ownedCustomDefNames.contains(name)) {
            return false
        }
        ownedCustomDefNames.add(name)
        chirCustomDefs.add(def)
        // TypeInfo layout, field lists, method metadata and generic callbacks.
        let row = def.row
        backendCost += 8 + Int64(row.members.len) + Int64(row.methods.len) +
            Int64(row.constructors.len) + 4 * Int64(row.genericParams.len)
        return true
    }

    public func OwnsFunction(fn: ArenaFunction): Bool {
        let name = fn.GetIdentifierWithoutPrefix()
        if (ownedFuncNames.size == chirFuncs.size) {
            return ownedFuncNames.contains(name)
        }
        for (ownedFn in chirFuncs) {
            if (ownedFn.GetIdentifierWithoutPrefix() == name) {
                return true
            }
        }
        return false
    }

    public func AddFunction(fn: ArenaFunction): Bool {
        return AddFunctionTo(chirFuncs, ownedFuncNames, fn)
    }

    private func AddFunctionTo(functions: ArrayList<ArenaFunction>, names: HashSet<String>, fn: ArenaFunction): Bool {
        let name = fn.GetIdentifierWithoutPrefix()
        if (names.contains(name)) {
            return false
        }
        names.add(name)
        functions.add(fn)
        return true
    }

    internal func AddImportedInlineFunc(fn: ArenaFunction): Bool {
        return AddFunctionTo(chirImportedInlineFuncs, importedInlineFuncNames, fn)
    }

    func ChargeBody(exprNum: Int64, cost: Int64, imported!: Bool = false): Unit {
        if (imported) { importedExprNum += exprNum } else { exprNumInChirFuncs += exprNum }
        backendCost += cost
    }

    public func AddForeign(fn: ArenaFunction): Bool {
        return AddFunctionTo(chirForeigns, ownedForeignNames, fn)
    }

    public func AddImportedCFunc(fn: ArenaFunction): Bool {
        return AddFunctionTo(chirImportedCFuncs, ownedImportedCFuncNames, fn)
    }

    public func SortOwnedLists(): Unit {
        SortCustomDefsByIdentifier(chirCustomDefs)
        SortGlobalVarsByIdentifier(chirGVs)
        SortFunctionsByIdentifier(chirFuncs)
        SortFunctionsByIdentifier(chirImportedInlineFuncs)
        SortFunctionsByIdentifier(chirForeigns)
        SortFunctionsByIdentifier(chirImportedCFuncs)
    }

    public func AddOwnedTypeTemplateName(name: String): Unit {
        ownedTypeTemplateNames.add(name)
    }

    public func OwnsTypeTemplateName(name: String): Bool {
        return ownedTypeTemplateNames.contains(name)
    }
}

func CompareIdentifiers(left: String, right: String): Ordering {
    if (left < right) {
        return Ordering.LT
    } else if (left > right) {
        return Ordering.GT
    }
    return Ordering.EQ
}

private func SortCustomDefsByIdentifier(items: ArrayList<ArenaDefinition>): Unit {
    if (items.size <= 1) { return }
    sort(items, by: { left: ArenaDefinition, right: ArenaDefinition =>
        CompareIdentifiers(left.GetIdentifierWithoutPrefix(), right.GetIdentifierWithoutPrefix())
    }, stable: true)
}

private func SortGlobalVarsByIdentifier(items: ArrayList<ArenaGlobal>): Unit {
    if (items.size <= 1) { return }
    sort(items, by: { left: ArenaGlobal, right: ArenaGlobal =>
        CompareIdentifiers(left.GetIdentifierWithoutPrefix(), right.GetIdentifierWithoutPrefix())
    }, stable: true)
}

private func SortFunctionsByIdentifier(items: ArrayList<ArenaFunction>): Unit {
    if (items.size <= 1) { return }
    sort(items, by: { left: ArenaFunction, right: ArenaFunction =>
        CompareIdentifiers(left.GetIdentifierWithoutPrefix(), right.GetIdentifierWithoutPrefix())
    }, stable: true)
}

internal func IsInitOnlyCHIRFunc(decls: ArenaCGDeclarations, fn: ArenaFunction): Bool {
    let row = decls.types.ReadFunction(fn.id)
    let attr = { a: Attribute => ArenaDeclAttr(row.attrBits, row.attrHigh, a) }
    let kind = { k: FuncKind => row.kind == UInt8(FuncKindIndex(k)) }
    if (kind(FuncKind.MAIN_ENTRY)) { return false }
    let ctor = kind(FuncKind.CLASS_CONSTRUCTOR) || kind(FuncKind.STRUCT_CONSTRUCTOR)
    return kind(FuncKind.GLOBALVAR_INIT) || kind(FuncKind.INSTANCEVAR_INIT) ||
        kind(FuncKind.ANNOFACTORY_FUNC) || attr(Attribute.INITIALIZER) ||
        (ctor && decls.Name(row.sourceName) == "static.init")
}

internal func IsColdOrGlueCHIRFunc(decls: ArenaCGDeclarations, fn: ArenaFunction): Bool {
    if (IsInitOnlyCHIRFunc(decls, fn)) { return true }
    let row = decls.types.ReadFunction(fn.id)
    let attr = { a: Attribute => ArenaDeclAttr(row.attrBits, row.attrHigh, a) }
    if (row.kind == UInt8(FuncKindIndex(FuncKind.MAIN_ENTRY))) { return false }
    if (attr(Attribute.FOREIGN) || row.isCFFIWrapper) { return true }
    let retTy: Option<ArenaTypeRef> = if (row.signature != ARENA_INVALID_ID) {
        let sigRow = decls.TypeRow(row.signature)
        if (sigRow.argLen > 0) {
            Some(decls.TypeAt(decls.types.TypeArgument(row.signature, sigRow.argLen - 1)))
        } else { None }
    } else { None }
    if (!attr(Attribute.FOREIGN) && let Some(ty) <- retTy && ty.IsNothing()) { return true }
    return IsColdNoReturnSignature(attr(Attribute.NO_INLINE), attr(Attribute.FOREIGN), retTy)
}

internal func ClassifySubCHIRPackageOptTier(decls: ArenaCGDeclarations, subPkg: SubCHIRPackage): CGUOptTier {
    if (subPkg.chirFuncs.isEmpty()) {
        return CGUOptTier.MetadataOnly
    }
    var allInitOnly = true
    var allColdOrGlue = true
    for (fn in subPkg.chirFuncs) {
        if (!IsInitOnlyCHIRFunc(decls, fn)) {
            allInitOnly = false
        }
        if (!IsColdOrGlueCHIRFunc(decls, fn)) {
            allColdOrGlue = false
            break
        }
    }
    if (allInitOnly) { return CGUOptTier.MetadataOnly }
    if (allColdOrGlue) { return CGUOptTier.ColdGlue }
    return CGUOptTier.Hot
}
