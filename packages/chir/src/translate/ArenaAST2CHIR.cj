package cjcj::chir.translate

import cjcj::chir.*
import cjcj::chir.ser.ChirArenaDeserializer
import cjcj::ast.IsExternalForeign

import cjcj::basic.{Linkage as BasicLinkage, LinkageToInt as BasicLinkageIndex}
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::ast.{IsInstanceConstructor, MonoItem, NameReferenceExpr, TypeSubst}
import cjcj::ast.{ClassTy, FuncTy, InheritableDecl, IntersectionTy, TypeAliasTy, UnionTy}
import cjcj::sema.{OverrideFunctionResolver, TypeManager}
import cjcj::sema.GenericInstantiation.InstantiationPolicy
import cjcj::option.GlobalOptions
import cjcj::option.OutputMode
import std.collection.*
import std.convert.*
import std.core.Box as CoreBox
import std.sort.*
import std.sync.AtomicInt64

import cjcj::ast.ASTKind
import cjcj::ast.ASTKindName
import cjcj::ast.Annotation as AstAnnotation
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::ast.AccessLevel as AstAccessLevel
import cjcj::ast.ArrayExpr as AstArrayExpr
import cjcj::ast.ArrayLit as AstArrayLit
import cjcj::ast.AsmOperandKind as AstAsmOperandKind
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.CallExpr as AstCallExpr
import cjcj::ast.ClassDecl as AstClassDecl
import cjcj::ast.ClassLikeDecl as AstClassLikeDecl
import cjcj::ast.Decl as AstDecl
import cjcj::ast.EnumDecl as AstEnumDecl
import cjcj::ast.EnumPattern as AstEnumPattern
import cjcj::ast.ExtendDecl as AstExtendDecl
import cjcj::ast.Expr as AstExpr
import cjcj::ast.File as AstFile
import cjcj::ast.FuncArg as AstFuncArg
import cjcj::ast.GlobalAsmDecl as AstGlobalAsmDecl
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.FuncParam as AstFuncParam
import cjcj::ast.GenericsTy as AstGenericsTy
import cjcj::ast.IsPackageMemberAccess as AstIsPackageMemberAccess
import cjcj::ast.LitConstExpr as AstLitConstExpr
import cjcj::ast.LitConstKind as AstLitConstKind
import cjcj::ast.MemberAccess as AstMemberAccess
import cjcj::ast.Node as AstNode
import cjcj::ast.Package as AstPackage
import cjcj::ast.Pattern as AstPattern
import cjcj::ast.PropDecl as AstPropDecl
import cjcj::ast.RefExpr as AstRefExpr
import cjcj::ast.StructDecl as AstStructDecl
import cjcj::ast.TuplePattern as AstTuplePattern
import cjcj::ast.Ty as AstTy
import cjcj::ast.TypeKind as AstTypeKind
import cjcj::ast.VarDecl as AstVarDecl
import cjcj::ast.VarPattern as AstVarPattern
import cjcj::ast.VarWithPatternDecl as AstVarWithPatternDecl
import cjcj::ast.VisitAction as AstVisitAction
import cjcj::ast.Walker as AstWalker
import cjcj::ast.WildcardPattern as AstWildcardPattern
import cjcj::ast.IsStaticInitializer as AstIsStaticInitializer
import cjcj::incremental_compilation.{CompilationCache, IncreKind}
import cjcj::utils.{ANNOTATION_VAR_POSTFIX, CJC_ABORT, CJC_ASSERT, CORE_PACKAGE_NAME, FileUtil,
    ProfileRecorder, STATIC_INIT_VAR}

class ArenaInitFileVars {
    public let file: AstFile
    public let vars: ArrayList<AstDecl> = ArrayList<AstDecl>()

    public init(file: AstFile) {
        this.file = file
    }
}

func ArenaInitSameFile(left: AstFile, right: AstFile): Bool {
    return left.objectId == right.objectId
}

/// Lookup index over per-file init entries, keyed by `AstFile` node identity (`objectId`),
/// matching `ArenaFileDepMap` and `ArenaTarjanSort`. Preserves first-inserted entry semantics.
class ArenaInitFileVarsIndex {
    private let byId = HashMap<Int64, ArenaInitFileVars>()

    public init() {}

    public init(values: ArrayList<ArenaInitFileVars>) {
        for (value in values) {
            Add(value)
        }
    }

    public func Add(value: ArenaInitFileVars): Unit {
        let key = value.file.objectId
        if (!byId.contains(key)) {
            byId[key] = value
        }
    }

    public func Find(file: AstFile): Option<ArenaInitFileVars> {
        return byId.get(file.objectId)
    }
}

private class ArenaStaticInitInfo {
    public let staticInitFunc: AstFuncDecl
    public let staticInitVar: Option<AstDecl>
    public let vars: ArrayList<AstDecl>

    public init(staticInitFunc: AstFuncDecl, staticInitVar: Option<AstDecl>, vars: ArrayList<AstDecl>) {
        this.staticInitFunc = staticInitFunc
        this.staticInitVar = staticInitVar
        this.vars = vars
    }
}

private class ArenaStaticInitInfoEntry {
    public let decl: AstDecl
    public let info: ArenaStaticInitInfo

    public init(decl: AstDecl, info: ArenaStaticInitInfo) {
        this.decl = decl
        this.info = info
    }
}

private class ArenaStaticInitInfoMap {
    private let buckets: HashMap<Int64, ArrayList<ArenaStaticInitInfoEntry>> =
        HashMap<Int64, ArrayList<ArenaStaticInitInfoEntry>>()

    public init() {}

    public func Set(decl: AstDecl, info: ArenaStaticInitInfo): Unit {
        let key = ArenaInitDeclHash(decl)
        if (let Some(bucket) <- buckets.get(key)) {
            var idx: Int64 = 0
            while (idx < bucket.size) {
                if (ArenaInitSameDecl(bucket[idx].decl, decl)) {
                    bucket[idx] = ArenaStaticInitInfoEntry(decl, info)
                    return
                }
                idx++
            }
            bucket.add(ArenaStaticInitInfoEntry(decl, info))
            return
        }
        let bucket = ArrayList<ArenaStaticInitInfoEntry>()
        bucket.add(ArenaStaticInitInfoEntry(decl, info))
        buckets[key] = bucket
    }

    public func Get(decl: AstDecl): Option<ArenaStaticInitInfo> {
        let key = ArenaInitDeclHash(decl)
        if (let Some(bucket) <- buckets.get(key)) {
            for (entry in bucket) {
                if (ArenaInitSameDecl(entry.decl, decl)) {
                    return entry.info
                }
            }
        }
        return None
    }
}

private class ArenaInitDepsEntry {
    public let decl: AstDecl
    public let deps: ArrayList<AstDecl>

    public init(decl: AstDecl, deps: ArrayList<AstDecl>) {
        this.decl = decl
        this.deps = deps
    }
}

private class ArenaInitDeclSet {
    private let buckets: HashMap<Int64, ArrayList<AstDecl>> = HashMap<Int64, ArrayList<AstDecl>>()

    public init() {}

    public func Add(decl: AstDecl): Bool {
        let key = ArenaInitDeclHash(decl)
        if (let Some(bucket) <- buckets.get(key)) {
            for (item in bucket) {
                if (ArenaInitSameDecl(item, decl)) {
                    return false
                }
            }
            bucket.add(decl)
            return true
        }
        let bucket = ArrayList<AstDecl>()
        bucket.add(decl)
        buckets[key] = bucket
        return true
    }

    public func Contains(decl: AstDecl): Bool {
        let key = ArenaInitDeclHash(decl)
        if (let Some(bucket) <- buckets.get(key)) {
            for (item in bucket) {
                if (ArenaInitSameDecl(item, decl)) {
                    return true
                }
            }
        }
        return false
    }

    public func Remove(decl: AstDecl): Bool {
        let key = ArenaInitDeclHash(decl)
        if (let Some(bucket) <- buckets.get(key)) {
            var idx: Int64 = 0
            while (idx < bucket.size) {
                if (ArenaInitSameDecl(bucket[idx], decl)) {
                    bucket.remove(at: idx)
                    return true
                }
                idx++
            }
        }
        return false
    }
}

private class ArenaInitDepsMap {
    private let buckets: HashMap<Int64, ArrayList<ArenaInitDepsEntry>> =
        HashMap<Int64, ArrayList<ArenaInitDepsEntry>>()

    public init() {}

    public func Add(decl: AstDecl, deps: ArrayList<AstDecl>): Unit {
        let key = ArenaInitDeclHash(decl)
        if (let Some(bucket) <- buckets.get(key)) {
            bucket.add(ArenaInitDepsEntry(decl, deps))
            return
        }
        let bucket = ArrayList<ArenaInitDepsEntry>()
        bucket.add(ArenaInitDepsEntry(decl, deps))
        buckets[key] = bucket
    }

    public func Get(decl: AstDecl): Option<ArrayList<AstDecl>> {
        let key = ArenaInitDeclHash(decl)
        if (let Some(bucket) <- buckets.get(key)) {
            for (entry in bucket) {
                if (ArenaInitSameDecl(entry.decl, decl)) {
                    return entry.deps
                }
            }
        }
        return None
    }
}

private class ArenaDeclDepMap {
    public let stableOrderValue: ArrayList<ArenaInitDepsEntry> = ArrayList<ArenaInitDepsEntry>()
    private let randomOrderValue: ArenaInitDepsMap = ArenaInitDepsMap()

    public init() {}

    public func AddDeps(root: AstDecl, deps: ArrayList<AstDecl>): Unit {
        if (randomOrderValue.Get(root).isSome()) {
            return
        }
        let copiedDeps = ArrayList<AstDecl>()
        for (dep in deps) {
            copiedDeps.add(dep)
        }
        randomOrderValue.Add(root, copiedDeps)
        stableOrderValue.add(ArenaInitDepsEntry(root, copiedDeps))
    }

    public func AddDep(root: AstDecl, dep: AstDecl): Unit {
        let deps = if (let Some(existing) <- randomOrderValue.Get(root)) {
            existing
        } else {
            let createdDeps = ArrayList<AstDecl>()
            randomOrderValue.Add(root, createdDeps)
            stableOrderValue.add(ArenaInitDepsEntry(root, createdDeps))
            createdDeps
        }
        for (existing in deps) {
            if (ArenaInitSameDecl(existing, dep)) {
                return
            }
        }
        deps.add(dep)
    }

    public func GetDep(root: AstDecl): ArrayList<AstDecl> {
        return randomOrderValue.Get(root) ?? ArrayList<AstDecl>()
    }

    public func Contains(root: AstDecl): Bool {
        return randomOrderValue.Get(root).isSome()
    }
}

private class ArenaFileDepMapEntry {
    public let file: AstFile
    public let deps = ArrayList<AstFile>()
    private let depIds = HashSet<Int64>(0)

    public init(file: AstFile) {
        this.file = file
    }

    public func AddDep(dep: AstFile): Unit {
        if (depIds.add(dep.objectId)) {
            deps.add(dep)
        }
    }
}

private class ArenaFileDepMap {
    public let stableOrderValue: ArrayList<ArenaFileDepMapEntry> = ArrayList<ArenaFileDepMapEntry>()
    private let entriesById = HashMap<Int64, ArenaFileDepMapEntry>()

    public init() {}

    public func InitDeps(root: AstFile): Unit {
        let _ = GetOrCreate(root)
    }

    public func AddDep(root: AstFile, dep: AstFile): Unit {
        GetOrCreate(root).AddDep(dep)
    }

    public func GetDep(root: AstFile): ArrayList<AstFile> {
        if (let Some(entry) <- entriesById.get(root.objectId)) { return entry.deps }
        return ArrayList<AstFile>()
    }

    private func GetOrCreate(root: AstFile): ArenaFileDepMapEntry {
        if (let Some(entry) <- entriesById.get(root.objectId)) { return entry }
        let entry = ArenaFileDepMapEntry(root)
        entriesById[root.objectId] = entry
        stableOrderValue.add(entry)
        return entry
    }
}

private class ArenaDepsUnit<T> where T <: AstNode {
    public let element: T
    public let depsUnits: ArrayList<ArenaDepsUnit<T>> = ArrayList<ArenaDepsUnit<T>>()
    public let userUnits: ArrayList<ArenaDepsUnit<T>> = ArrayList<ArenaDepsUnit<T>>()
    public let circularDepElements: ArrayList<T> = ArrayList<T>()
    public var disc: Int64 = -1
    public var low: Int64 = -1
    public var stackMember: Bool = false

    public init(element: T) {
        this.element = element
    }

    public func AddDeps(unit: ArenaDepsUnit<T>): Unit {
        for (existing in depsUnits) {
            if (existing.element.objectId == unit.element.objectId) {
                return
            }
        }
        depsUnits.add(unit)
    }

    public func AddUsers(unit: ArenaDepsUnit<T>): Unit {
        for (existing in userUnits) {
            if (existing.element.objectId == unit.element.objectId) {
                return
            }
        }
        userUnits.add(unit)
    }
}

private abstract class ArenaTarjanSort<T> where T <: AstNode {
    protected let newSccUnits: ArrayList<ArenaDepsUnit<T>> = ArrayList<ArenaDepsUnit<T>>()
    protected let diagUnits: ArrayList<ArenaDepsUnit<T>> = ArrayList<ArenaDepsUnit<T>>()
    protected let units: ArrayList<ArenaDepsUnit<T>> = ArrayList<ArenaDepsUnit<T>>()
    private let unitsById = HashMap<Int64, ArenaDepsUnit<T>>()
    private let sccUnitsById = HashMap<Int64, ArenaDepsUnit<T>>()

    public init() {}

    public func InitDependency(rawElements: ArrayList<T>, dependencyMap: ArenaFileDepMap): Unit {
        for (element in rawElements) {
            AddUnit(element)
        }
        for (element in rawElements) {
            let varUnit = GetUnit(element)
            for (dep in dependencyMap.GetDep((element as AstFile).getOrThrow())) {
                let tempUnit = GetUnit((dep as T).getOrThrow())
                varUnit.depsUnits.add(tempUnit)
                tempUnit.userUnits.add(varUnit)
            }
        }
    }

    public func InitDependency(rawElements: ArrayList<AstDecl>, dependencyMap: ArenaDeclDepMap): Unit {
        for (element in rawElements) {
            AddUnit((element as T).getOrThrow())
        }
        for (element in rawElements) {
            let varUnit = GetUnit((element as T).getOrThrow())
            for (dep in dependencyMap.GetDep(element)) {
                let tempUnit = GetUnit((dep as T).getOrThrow())
                varUnit.depsUnits.add(tempUnit)
                tempUnit.userUnits.add(varUnit)
            }
        }
    }

    private func AddUnit(element: T): Unit {
        let unit = ArenaDepsUnit<T>(element)
        units.add(unit)
        unitsById[element.objectId] = unit
    }

    public func DoTarjanSort(): Unit {
        let stack = ArrayList<ArenaDepsUnit<T>>()
        let frames = ArrayList<(ArenaDepsUnit<T>, Int64)>()
        var index: Int64 = 0
        let discover = { node: ArenaDepsUnit<T>, discoveryIndex: Int64 =>
            node.disc = discoveryIndex
            node.low = discoveryIndex
            node.stackMember = true
            stack.add(node)
            frames.add((node, 0))
        }
        for (root in units) {
            if (root.disc != -1) { continue }
            discover(root, index)
            index++
            while (!frames.isEmpty()) {
                let top = frames.size - 1
                let (node, nextDep) = frames[top]
                if (nextDep < node.depsUnits.size) {
                    frames[top] = (node, nextDep + 1)
                    let dep = node.depsUnits[nextDep]
                    if (dep.disc == -1) {
                        discover(dep, index)
                        index++
                    } else if (dep.stackMember) { node.low = ArenaMinInt64(node.low, dep.disc) }
                    continue
                }
                FinishScc(node, stack)
                frames.remove(at: top)
                if (top > 0) {
                    let parent = frames[top - 1][0]
                    parent.low = ArenaMinInt64(parent.low, node.low)
                }
            }
        }
    }

    private func FinishScc(unit: ArenaDepsUnit<T>, stack: ArrayList<ArenaDepsUnit<T>>): Unit {
        if (unit.disc == unit.low) {
            diagUnits.add(unit)
            let newSccUnit = ArenaDepsUnit<T>(unit.element)
            sccUnitsById[unit.element.objectId] = newSccUnit
            newSccUnit.circularDepElements.add(unit.element)
            while (stack[stack.size - 1].element.objectId != unit.element.objectId) {
                let topUnit = stack[stack.size - 1]
                topUnit.stackMember = false
                diagUnits.add(topUnit)
                sccUnitsById[topUnit.element.objectId] = newSccUnit
                newSccUnit.circularDepElements.add(topUnit.element)
                stack.remove(at: stack.size - 1)
            }
            let topUnit = stack[stack.size - 1]
            topUnit.stackMember = false
            stack.remove(at: stack.size - 1)
            DetectCircularDep()
            newSccUnits.add(newSccUnit)
        }
        diagUnits.clear()
    }

    public func UpdateSccUnit(dependencyMap: ArenaFileDepMap): Unit {
        for (unit in newSccUnits) {
            UpdateSccUnitDeps(unit, dependencyMap)
        }
    }

    public func UpdateSccUnit(dependencyMap: ArenaDeclDepMap): Unit {
        for (unit in newSccUnits) {
            UpdateSccUnitDeps(unit, dependencyMap)
        }
    }

    public func UpdateSccUnitDeps(unit: ArenaDepsUnit<T>, dependencyMap: ArenaFileDepMap): Unit {
        let cirElements = unit.circularDepElements
        for (element in cirElements) {
            for (dep in dependencyMap.GetDep((element as AstFile).getOrThrow())) {
                let depScc = GetSccUnit((dep as T).getOrThrow())
                if (!refEq(unit, depScc)) {
                    unit.AddDeps(depScc)
                    depScc.AddUsers(unit)
                }
            }
        }
    }

    public func UpdateSccUnitDeps(unit: ArenaDepsUnit<T>, dependencyMap: ArenaDeclDepMap): Unit {
        let cirElements = unit.circularDepElements
        for (element in cirElements) {
            for (dep in dependencyMap.GetDep((element as AstDecl).getOrThrow())) {
                let depScc = GetSccUnit((dep as T).getOrThrow())
                if (!refEq(unit, depScc)) {
                    unit.AddDeps(depScc)
                    depScc.AddUsers(unit)
                }
            }
        }
    }

    public func GetOrderElement(): ArrayList<T> {
        let sortedNodes = ArrayList<T>()
        let freeNodes = ArrayList<ArenaDepsUnit<T>>()
        for (unit in newSccUnits) {
            if (unit.depsUnits.isEmpty()) {
                freeNodes.add(unit)
            }
        }
        while (!freeNodes.isEmpty()) {
            let curFreeUnit = freeNodes[freeNodes.size - 1]
            freeNodes.remove(at: freeNodes.size - 1)
            for (element in curFreeUnit.circularDepElements) {
                sortedNodes.add(element)
            }
            for (unit in curFreeUnit.userUnits) {
                var idx: Int64 = 0
                var erased = false
                while (idx < unit.depsUnits.size) {
                    if (unit.depsUnits[idx].element.objectId == curFreeUnit.element.objectId) {
                        unit.depsUnits.remove(at: idx)
                        erased = true
                        break
                    }
                    idx++
                }
                if (!erased) {
                    continue
                }
                if (unit.depsUnits.isEmpty()) {
                    freeNodes.add(unit)
                }
            }
        }
        sccUnitsById.clear()
        newSccUnits.clear()
        return sortedNodes
    }

    public func DetectCircularDep(): Unit
    public func GetEleStr(element: T): String

    private func GetUnit(element: T): ArenaDepsUnit<T> {
        return unitsById.get(element.objectId) ??
            throw IllegalStateException("ArenaTarjanSort missing unit: " + GetEleStr(element))
    }

    private func GetSccUnit(element: T): ArenaDepsUnit<T> {
        return sccUnitsById.get(element.objectId) ??
            throw IllegalStateException("ArenaTarjanSort missing SCC unit: " + GetEleStr(element))
    }
}

private class ArenaFileCirDepsChecker <: ArenaTarjanSort<AstFile> {
    private let diag: BasicDiagnosticEngine
    private let diagLog: ArrayList<String>

    public init(diag: BasicDiagnosticEngine, diagLog: ArrayList<String>) {
        super()
        this.diag = diag
        this.diagLog = diagLog
    }

    public func InitFileDep(depMap: ArenaFileDepMap): Unit {
        let files = ArrayList<AstFile>()
        for (dep in depMap.stableOrderValue) {
            files.add(dep.file)
        }
        InitDependency(files, depMap)
    }

    public override func DetectCircularDep(): Unit {
        if (diagUnits.size <= 1) {
            return
        }
        var diagStr = ""
        for (unit in diagUnits) {
            let fileName = unit.element.fileName
            if (diagStr.isEmpty()) {
                diagStr = fileName
            } else {
                diagStr += " and " + fileName
            }
        }
        diag.DiagnoseRefactor(BasicDiagKindRefactor.chir_file_might_circular_dependency,
            arguments: [diagStr]).Emit()
    }

    public override func GetEleStr(node: AstFile): String {
        return node.fileName
    }
}

private class ArenaVarCirDepsChecker <: ArenaTarjanSort<AstDecl> {
    public var hasCircularDependency: Bool = false

    public init() {
        super()
    }

    public override func DetectCircularDep(): Unit {
        if (diagUnits.size <= 1) {
            return
        }
        var hasVar = false
        for (unit in diagUnits) {
            if (IsVar(unit.element)) {
                hasVar = true
                break
            }
        }
        if (!hasVar) {
            return
        }
        hasCircularDependency = true
    }

    public override func GetEleStr(decl: AstDecl): String {
        return decl.identifier.Val()
    }

    private func IsVar(decl: AstDecl): Bool {
        return decl.astKind == ASTKind.VAR_DECL || decl.astKind == ASTKind.VAR_WITH_PATTERN_DECL
    }
}

private func ArenaMinInt64(left: Int64, right: Int64): Int64 {
    return if (left < right) { left } else { right }
}

private class ArenaInitDeclOwnerEntry {
    public let decl: AstDecl
    public let owner: AstDecl

    public init(decl: AstDecl, owner: AstDecl) {
        this.decl = decl
        this.owner = owner
    }
}

private class ArenaInitDeclOwnerMap {
    private let buckets: HashMap<Int64, ArrayList<ArenaInitDeclOwnerEntry>> =
        HashMap<Int64, ArrayList<ArenaInitDeclOwnerEntry>>()

    public init() {}

    public func Add(decl: AstDecl, owner: AstDecl): Unit {
        let key = ArenaInitDeclHash(decl)
        if (let Some(bucket) <- buckets.get(key)) {
            for (entry in bucket) {
                if (ArenaInitSameDecl(entry.decl, decl)) {
                    return
                }
            }
            bucket.add(ArenaInitDeclOwnerEntry(decl, owner))
            return
        }
        let bucket = ArrayList<ArenaInitDeclOwnerEntry>()
        bucket.add(ArenaInitDeclOwnerEntry(decl, owner))
        buckets[key] = bucket
    }

    public func Get(decl: AstDecl): Option<AstDecl> {
        let key = ArenaInitDeclHash(decl)
        if (let Some(bucket) <- buckets.get(key)) {
            for (entry in bucket) {
                if (ArenaInitSameDecl(entry.decl, decl)) {
                    return entry.owner
                }
            }
        }
        return None
    }
}

private func ArenaInitDeclHash(decl: AstDecl): Int64 {
    return decl.hashCode()
}

private func ArenaInitSameDecl(left: AstDecl, right: AstDecl): Bool {
    return left == right
}

let ARENA_MANGLE_CANGJIE_PREFIX: String = "_C"
let ARENA_MANGLE_SUFFIX: String = "E"
private let ARENA_MANGLE_NESTED_PREFIX: String = "N"
private let ARENA_MANGLE_GLOBAL_PACKAGE_INIT_PREFIX: String = "GP"
private let ARENA_MANGLE_GLOBAL_VARIABLE_INIT_PREFIX: String = "GV"
// Mirrors include/cangjie/Mangle/MangleUtils.h:22-36 for CHIR-local faithful init names.
private let ARENA_MANGLE_GLOBAL_FILE_INIT_PREFIX: String = "GF"
private let ARENA_MANGLE_FILE_ID_PREFIX: String = "U"
let ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX: String = "H"
let ARENA_MANGLE_VOID_TY_SUFFIX: String = "v"
private let ARENA_SPECIAL_NAME_FOR_INIT_FUNCTION: String = "ii"
private let ARENA_SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION: String = "il"
private let ARENA_SPECIAL_NAME_FOR_IMPORTS_INIT_FUNCTION: String = "fi"
private let ARENA_SPECIAL_NAME_FOR_LITERAL_IMPORTS_INIT_FUNCTION: String = "fl"
private let ARENA_GV_INIT_WILDCARD_PATTERN: String = "wildcard_pattern_"

func ArenaStartsWith(value: String, prefix: String): Bool {
    return value.size >= prefix.size && value[0..prefix.size] == prefix
}

private func ArenaEndsWith(value: String, suffix: String): Bool {
    return value.size >= suffix.size && value[value.size - suffix.size..] == suffix
}

private func ArenaIsDigit(ch: Byte): Bool {
    return ch >= b'0' && ch <= b'9'
}

private func ArenaIsAlpha(ch: Byte): Bool {
    return (ch >= b'a' && ch <= b'z') || (ch >= b'A' && ch <= b'Z')
}

// Mirrors BaseMangler::HashToBase62/IsHashable/FileNameWithoutExtension
// in src/Mangle/BaseMangler.cpp:1210-1241.
@OverflowWrapping
private func ArenaFnv1aHash(str: String): UInt64 {
    var hash: UInt64 = 14695981039346656037u64
    for (ch in str.toArray()) {
        hash = (hash ^ UInt64(ch)) * 1099511628211u64
    }
    return hash
}

private func ArenaToBase62(value: UInt64): String {
    let base62Chars = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
    var current = value
    var result = ""
    while (current > 0u64) {
        let idx = Int64(current % UInt64(base62Chars.size))
        result += base62Chars[idx..idx + 1]
        current /= UInt64(base62Chars.size)
    }
    let length: Int64 = 13
    while (result.size < length) {
        result += "0"
    }
    var reversed = ""
    var idx = result.size - 1
    while (idx >= 0) {
        reversed += result[idx..idx + 1]
        idx--
    }
    return if (reversed.size > length) { reversed[0..length] } else { reversed }
}

private func ArenaHashToBase62(input: String): String {
    return ArenaToBase62(ArenaFnv1aHash(input))
}

private func ArenaFileNameWithoutExtension(fileName: String): String {
    if (fileName.size > 3 && ArenaEndsWith(fileName, ".cj")) {
        return fileName[0..fileName.size - 3]
    }
    return fileName
}

private func ArenaIsHashableFileName(fileName: String): Bool {
    let nameWithoutExt = ArenaFileNameWithoutExtension(fileName)
    if (nameWithoutExt.size > 12) {
        return true
    }
    for (ch in nameWithoutExt.toArray()) {
        if (!(ArenaIsAlpha(ch) || ArenaIsDigit(ch) || ch == b'.' || ch == b'_' || ch == b'-')) {
            return true
        }
    }
    return false
}





private func ArenaBuildPackageAccessLevel(level: AstAccessLevel): AccessLevel {
    return match (level) {
        case AstAccessLevel.INTERNAL => AccessLevel.INTERNAL
        case AstAccessLevel.PROTECTED => AccessLevel.PROTECTED
        case AstAccessLevel.PUBLIC => AccessLevel.PUBLIC
        case AstAccessLevel.PRIVATE => throw IllegalArgumentException("invalid package access level")
    }
}

private func ArenaASTFunctionBodyEstimate(decl: AstDecl): Int64 {
    let fn = (decl as AstFuncDecl) ?? return 0
    let body = fn.funcBody ?? return 0
    let count = CoreBox<Int64>(0)
    AstWalker(body, localVisits: true, visitPre: { _: AstNode =>
        count.value++
        AstVisitAction.WALK_CHILDREN
    }).Walk()
    return count.value
}

public struct ArenaAST2CHIRBuildResult {
    public let arena: ChirArenaPackage
    // Counts every AST and synthesized body emitted into the arena.
    public let directTranslatedCount: Int64

    init(arena: ChirArenaPackage, directTranslatedCount: Int64) {
        this.arena = arena
        this.directTranslatedCount = directTranslatedCount
    }
}

protected func VerifyArenaASTTerminators(body: ChirFuncArena): Unit {
    for (i in 0..body.BlockCount()) {
        let block = body.ReadBlock(i)
        ArenaRequire(block.exprCount == 0 || body.IsTerminator(block.lastExpr),
            "non-empty arena AST block ends without a terminator")
    }
}

// Declaration ordering, global initialization and incremental inputs follow
// FaithfulAST2CHIR. Body publication is independent of the declaration graph.
public class ArenaAST2CHIR {
    private let localSlots: Bool
    private var published = false
    private var output: Option<ChirArenaPackage> = None
    private var typeCache: Option<ArenaCHIRType> = None
    prop arena: ChirArenaPackage { get() { output.getOrThrow() } }
    prop types: ChirTypeArena { get() { arena.typeArena } }
    prop chirType: ArenaCHIRType { get() { typeCache.getOrThrow() } }
    private let importedSignatures = HashMap<UInt64, HashMap<ChirTypeId, FuncId>>()
    let functionNames = HashMap<String, FuncId>()
    let globalNames = HashMap<String, GlobalId>()
    let paramAnnotations = ArrayList<(FuncId, UInt32, AnnoInfo)>()
    private let sourceManager: BasicSourceManager
    private let importedPackages: ArrayList<AstPackage>
    private let directImportedPackages: ArrayList<AstPackage>
    private let inlinePackages = HashSet<String>([CORE_PACKAGE_NAME])
    private let inlineBodyCache = HashMap<Int64, Bool>()
    private var currentPackageName = ""
    private let clonedDecls: ArrayList<AstDecl>
    private let clonesOf: Option<(AstDecl) -> ArrayList<AstDecl>>
    private let overrideSrcFuncResolver: Option<(AstFuncDecl) -> Option<AstFuncDecl>>
    let opts: GlobalOptions
    let kind: IncreKind
    private let cachedInfo: CompilationCache
    private let chirWFC: Bool
    private let chirOptOverO2: Bool
    private let diag: Option<BasicDiagnosticEngine>
    private prop declarations: DeclTranslator { get() { DeclTranslator(this) } }
    private var buildStarted = false
    private var failure: Bool = false
    private var failureReason: String = ""
    private var directTranslatedCount: Int64 = 0

    private let monoTypeManager: Option<TypeManager>
    private var mono: Option<ArenaMonoFunctions> = None

    let globalCache: FaithfulAST2CHIRNodeMap = FaithfulAST2CHIRNodeMap()
    let deserializedDefs = HashMap<String, DefId>()
    let deserializedFuncs = HashMap<String, FuncId>()
    let deserializedGlobals = HashMap<String, GlobalId>()
    private let noNeedToTranslateDecls: HashSet<AstDecl> = HashSet<AstDecl>()
    private let allTopLevelNodes: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let allTopLevelNodeSet: ArenaInitDeclSet = ArenaInitDeclSet()
    private let pkgFiles: ArrayList<AstFile> = ArrayList<AstFile>()

    let importedGlobalAndStaticVars: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let importedGlobalAndStaticVarSet: ArenaInitDeclSet = ArenaInitDeclSet()
    let importedGlobalAndMemberFuncs: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let importedGlobalAndMemberFuncSet: ArenaInitDeclSet = ArenaInitDeclSet()
    let importedNominalDecls: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let importedNominalDeclSet: ArenaInitDeclSet = ArenaInitDeclSet()
    let importedGenericInstantiatedNominalDecls: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let importedGenericInstantiatedNominalDeclSet: ArenaInitDeclSet = ArenaInitDeclSet()

    let globalAndStaticVars: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let globalAndStaticVarSet: ArenaInitDeclSet = ArenaInitDeclSet()
    let globalAndMemberFuncs: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let globalAndMemberFuncSet: ArenaInitDeclSet = ArenaInitDeclSet()
    private let varsInitedByStaticInitFunc: ArenaInitDeclSet = ArenaInitDeclSet()
    private let staticInitFuncInfoMap: ArenaStaticInitInfoMap = ArenaStaticInitInfoMap()
    let nominalDecls: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let nominalDeclSet: ArenaInitDeclSet = ArenaInitDeclSet()
    let genericNominalDecls: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let genericNominalDeclSet: ArenaInitDeclSet = ArenaInitDeclSet()
    let foreignFuncs: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let foreignFuncSet: ArenaInitDeclSet = ArenaInitDeclSet()
    var localConstVars: ElementList = ElementList()
    let localConstFuncs: ElementList = ElementList()
    private var funcsAndVarsDepMap: ArenaDeclDepMap = ArenaDeclDepMap()
    private var localConstVarsDepMap: ArenaDeclDepMap = ArenaDeclDepMap()
    private let initializerSteps = HashMap<FuncId, ArrayList<(Translator) -> Unit>>()
    private let initializerOrder = ArrayList<FuncId>()
    private let memberInitializers = ArrayList<(AstDecl, FuncId)>()
    private var commonInput: Option<ChirArenaPackage> = None
    private let initializerBodies = ArrayList<(AstDecl, FuncId)>()
    private let initFuncsForConstVar: ArrayList<FuncId> = ArrayList<FuncId>()
    private let initFuncsForAnnoFactory: ArrayList<FuncId> = ArrayList<FuncId>()
    private let annoFactoryFuncs: ArrayList<(AstDecl, FuncId)> = ArrayList<(AstDecl, FuncId)>()
    private let annotationTargets = ArrayList<(GlobalId, AstExpr)>()
    let classDeclWithAnnotation: ArrayList<(AstClassDecl, DefId)> = ArrayList<(AstClassDecl, DefId)>()
    private let isComputingAnnos: Bool
    private let captureWire: Bool

    public init(sourceManager: BasicSourceManager, localSlots!: Bool = false,
        importedPkgs!: ArrayList<AstPackage> = ArrayList<AstPackage>(),
        directImportedPkgs!: ArrayList<AstPackage> = ArrayList<AstPackage>(),
        clonedDecls!: ArrayList<AstDecl> = ArrayList<AstDecl>(),
        clonesOf!: Option<(AstDecl) -> ArrayList<AstDecl>> = None,
        overrideSrcFuncResolver!: Option<(AstFuncDecl) -> Option<AstFuncDecl>> = None,
        opts!: GlobalOptions = GlobalOptions(), kind!: IncreKind = IncreKind.INVALID,
        cachedInfo!: CompilationCache = CompilationCache(),
        chirWFC!: Bool = false, chirOptOverO2!: Bool = false,
        diag!: Option<BasicDiagnosticEngine> = None, isComputingAnnos!: Bool = false,
        captureWire!: Bool = true, monoTypeManager!: Option<TypeManager> = None) {
        this.captureWire = captureWire
        this.monoTypeManager = monoTypeManager
        this.localSlots = localSlots
        this.sourceManager = sourceManager
        this.importedPackages = importedPkgs
        this.directImportedPackages = directImportedPkgs
        for (pkg in directImportedPkgs) { inlinePackages.add(pkg.fullPackageName) }
        this.clonesOf = clonesOf
        this.clonedDecls = clonedDecls
        this.overrideSrcFuncResolver = overrideSrcFuncResolver
        this.opts = opts
        this.kind = kind
        this.cachedInfo = cachedInfo
        this.chirWFC = chirWFC
        this.chirOptOverO2 = chirOptOverO2
        this.diag = Some(diag ?? BasicDiagnosticEngine())
        this.isComputingAnnos = isComputingAnnos
    }

    public func BuildArenaPackage(node: AstPackage, workers!: Int64 = 1): ChirArenaPackage {
        return BuildArenaPackageWithStats(node, workers: workers).arena
    }

    public func BuildArenaPackageWithStats(node: AstPackage, workers!: Int64 = 1): ArenaAST2CHIRBuildResult {
        ArenaRequire(workers >= 1, "arena AST lowering needs at least one worker")
        ArenaRequire(!buildStarted, "arena AST lowering already started")
        buildStarted = true
        if (opts.IsCompilingCJMPSpecific() && !TryToDeserializeCHIR()) {
            failure = true
            failureReason = "arena AST lowering could not load the common CHIR package"
            throw IllegalStateException(failureReason)
        }
        // A specific package shares the decoded type arena and metadata. Its
        // directory also includes declarations introduced by the specific AST.
        output = Some(ChirArenaPackage(commonInput?.typeArena ?? ChirTypeArena(),
            name: commonInput?.name ?? node.fullPackageName,
            access: UInt8(AccessLevelIndex(ArenaBuildPackageAccessLevel(node.accessible)))))
        typeCache = Some(ArenaCHIRType(types, localSlots: localSlots))
        if (let Some(common) <- commonInput) { BuildDeserializedTable(common) }
        arena.wireMetadata.captureWire = captureWire
        arena.nativeTypeGuards = !opts.interpFullBchir && !opts.target.IsWasm()
        let lowerWorkers = if (opts.disableLoweringConcurrency || opts.codegenDebugMode) { 1 } else { workers }
        if (let Some(catalog) <- node.monoCatalog) {
            mono = Some(ArenaMonoFunctions(arena, catalog, monoTypeManager ?? TypeManager(), options: opts,
                deferAliases: lowerWorkers > 1))
        }
        // Sema may discover imported instances in worker-dependent order. Their
        // declarations reserve wire IDs before any function bodies are emitted.
        if (!opts.freestanding && !node.fullPackageName.startsWith("std.") && !node.fullPackageName.startsWith("stdx.")) {
            let publicStdPkgs = HashSet<String>()
            for (pkg in importedPackages) {
                match (pkg.accessible) {
                    case AstAccessLevel.PUBLIC => publicStdPkgs.add(pkg.fullPackageName)
                    case _ => ()
                }
            }
            for (stdPkg in node.GetAllDependentStdPkgs()) {
                if (publicStdPkgs.contains(stdPkg)) {
                    inlinePackages.add(stdPkg)
                }
            }
        }
        let instances = ArrayList<AstDecl>(clonedDecls)
        sort(instances, by: { a: AstDecl, b: AstDecl =>
            if (a.begin.fileID != b.begin.fileID) { return a.begin.fileID.compare(b.begin.fileID) }
            if (a.begin != b.begin) { return if (a.begin < b.begin) { Ordering.LT } else { Ordering.GT } }
            return a.mangledName.compare(b.mangledName)
        }, stable: true)
        // Main-thread phase timers: every scope below is one step of the lowering driver, so the
        // profile shows where the translation stage spends its time without changing any order.
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C CollectDecls")) {
            RegisterAllSources()
            let genericImports = ArrayList<MonoItem>()
            if (lowerWorkers > 1 && (let Some(registry) <- mono)) {
                registry.BuildAliasesDuring({ => CollectImportedDecls(node, instances, genericImports) })
            } else {
                CollectImportedDecls(node, instances, genericImports)
            }
            if (let Some(registry) <- mono) {
                for (item in genericImports) { registry.useGenericSymbol.add(item.mangledName) }
            }
            CollectDeclsInCurPkg(node)
        }
        let analysisTimer = ProfileRecorder("AST to CHIR Translation", "A2C GlobalDeclAnalysis")
        let initOrder = try { GlobalDeclAnalysis(instances, lowerWorkers) } finally { analysisTimer.close() }
        if (failure) { throw IllegalStateException(failureReason) }
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C NominalDecls")) {
            declarations.CacheTopLevelDeclToGlobalSymbolTable()
            AliasDuplicateInstantiatedDecls()
            TranslateNominalDecls(instances)
        }
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C GlobalVarInits")) {
            TranslateInitOfGlobalVars(initOrder)
            for ((decl, def) in classDeclWithAnnotation) { SetAnnotationTargets(def, decl) }
        }

        // Keep the selected shells in catalog order. Default helpers can
        // refer to later shells, so link them only after registration.
        let registered = ArrayList<(MonoItem, FuncId)>()
        if (let Some(registry) <- mono) {
            for (item in registry.catalog.funcItems) {
                if (registry.IsLoweredFunction(item)) {
                    let constEvalOnly = item.isConst && registry.useGenericSymbol.contains(item.mangledName)
                    let fn = declarations.CreateMonoFunction(item, constEvalOnly, registry.manager)
                    registry.Register(item, fn)
                    registered.add((item, fn))
                }
            }
            registry.LinkDefaultParameters(registered)
        }
        PreserveCommonInput(arena)
        let imported = HashSet<FuncId>(arena.srcCodeImportedFuncs)
        for (fn in GetSrcCodeImportedFuncs() where imported.add(fn)) { arena.srcCodeImportedFuncs.add(fn) }
        arena.initFuncsForConstVar.add(all: GetInitFuncsForConstVar())
        let bodies = ArrayList<(AstDecl, FuncId, Option<TypeSubst>)>()
        let scheduled = HashSet<FuncId>()
        let schedule = { decl: AstDecl =>
            if (kind == IncreKind.INCR && decl.astKind == ASTKind.FUNC_DECL && !decl.toBeCompiled &&
                !NeedsImportedFunctionBody(decl)) { return }
            let fn = ChIRFunction(decl).getOrThrow()
            if (scheduled.add(fn)) { bodies.add((decl, fn, None)) }
        }
        for (decl in globalAndMemberFuncs where NeedTranslate(decl)) { schedule(decl) }
        for (decl in localConstFuncs.stableOrderValue) { schedule(decl) }
        for ((item, fn) in registered) {
            if (types.ReadFunction(fn).defined) { bodies.add((item.genericDecl, fn, Some(item.subst))) }
        }
        for ((decl, fn) in memberInitializers) {
            EmitInitializer(arena, fn, { trans => trans.LowerMemberInitializer(decl) })
        }
        for ((decl, fn) in initializerBodies) {
            EmitInitializer(arena, fn, { trans => trans.LowerVariableInitializer(decl) })
        }
        initializerBodies.clear()
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C FunctionBodies")) {
            TranslateFunctionBodies(arena, bodies, workers)
            if (chirOptOverO2) {
                for ((decl, fn, _) in bodies) {
                    if (let Some(funcDecl) <- (decl as AstFuncDecl) && funcDecl.isFrozen &&
                        !HasFunctionAttr(types.ReadFunction(fn), Attribute.IMPORTED)) {
                        arena.localFrozenFuncs.add(fn)
                    }
                }
            }
        }
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C Finish")) {
            TranslateAnnotationRelatedDecls(arena)
            for (fn in initializerOrder) {
                let steps = initializerSteps[fn]
                EmitInitializer(arena, fn, { trans => for (step in steps) { step(trans) } },
                    existing: arena.GetBody(fn))
            }
            initializerSteps.clear()
            initializerOrder.clear()
            FinishParameters()
            for (id in 0..arena.FunctionCount()) {
                let row = types.ReadFunction(id)
                if (row.defined && !arena.HasBody(id)) {
                    throw IllegalStateException("missing directly translated body: " + types.ReadString(row.name))
                }
                // Body parameters now have their final value IDs. Resolve the
                // host again after all helpers and root groups are present.
                RefreshDefaultHosts(arena, id, row.defaultHelpers)
            }
        }
        if (opts.enableTimer) {
            ProfileRecorder.RecordCodeInfo("AST2CHIR direct bodies", directTranslatedCount)
        }
        published = true
        return ArenaAST2CHIRBuildResult(arena, directTranslatedCount)
    }

    func ChIRFunction(decl: AstDecl): Option<FuncId> {
        globalCache.TryGet(decl).flatMap({ value => value.FunctionId() })
    }

    private func RegisterAllSources(): Unit {
        let sources = sourceManager.GetSources()
        for ((_, source) in sources) {
            var filePath = source.path
            if (let Some(absPath) <- FileUtil.GetAbsPath(source.path)) {
                filePath = absPath
            } else {
                filePath = FileUtil.Normalize(filePath)
            }
            types.RegisterSourceFileName(UInt32(source.fileID), filePath)
        }
    }

    public func HasFailed(): Bool {
        return failure
    }

    public func GetFailureReason(): String {
        return failureReason
    }

    public func GetPackage(): Option<ChirArenaPackage> {
        if (published) { output } else { None }
    }

    public func GetGlobalCache(): FaithfulAST2CHIRNodeMap {
        return globalCache
    }


    public func GetInitFuncsForConstVar(): ArrayList<FuncId> {
        let result = ArrayList<FuncId>(initFuncsForConstVar)
        result.add(all: initFuncsForAnnoFactory)
        return result
    }

    public func GetSrcCodeImportedFuncs(): ArrayList<FuncId> {
        let funcs = ArrayList<FuncId>()
        let seen = HashSet<FuncId>()
        for (decl in globalAndMemberFuncs where IsSrcCodeImportedGlobalDecl(decl)) {
            if (let Some(fn) <- globalCache.Get(decl).FunctionId() && seen.add(fn)) { funcs.add(fn) }
        }
        return funcs
    }

    private func CollectImportedDecls(node: AstPackage, instances: ArrayList<AstDecl>,
        genericImports: ArrayList<MonoItem>): Unit {
        currentPackageName = node.fullPackageName
        let mangledNameSet = HashSet<String>()
        let keptByMangledName = HashMap<String, AstDecl>()
        for (decl in instances) {
            if (let Some(genericDecl) <- decl.genericDecl) {
                if (let Some(curFile) <- genericDecl.curFile) {
                    if (let Some(curPackage) <- curFile.curPackage) {
                        if (curPackage.fullPackageName == node.fullPackageName) {
                            continue
                        }
                    }
                }
                if (let Some(genericFunc) <- (genericDecl as AstFuncDecl)) {
                    if (let Some(outer) <- genericFunc.outerDecl) {
                        if ((outer as AstFuncDecl).isSome()) {
                            continue
                        }
                    }
                }
            }
            if (decl.astKind != ASTKind.EXTEND_DECL) {
                if (mangledNameSet.contains(decl.mangledName)) {
                    // Instantiations of distinct generic overloads that share one mangled name (e.g. the plain and
                    // the exclave `@local?` acquireArrayRawData<Byte>) are one symbol; the call sites still refer to
                    // their own instantiated decl, so it must resolve to the kept decl's CHIR value.
                    if (let Some(kept) <- keptByMangledName.get(decl.mangledName)) {
                        if (kept != decl) { duplicateInstantiatedDecls.add((decl, kept)) }
                    }
                    continue
                }
                mangledNameSet.add(decl.mangledName)
                keptByMangledName[decl.mangledName] = decl
            }
            CollectDecls(decl, instantiated: true)
        }
        if (let Some(registry) <- mono) {
            // Keep instances required even at O0 (e.g. const evaluation). Optional
            // specializations must obey the same link boundary as ordinary inlining.
            let required = InstantiationPolicy()
            for (item in registry.catalog.funcItems) {
                let decl = RequireFuncDecl(item.genericDecl)
                if (decl.TestAttr(AstAttribute.IMPORTED) && !registry.IsNestedLambda(item) &&
                    !decl.TestAttr(AstAttribute.ENUM_CONSTRUCTOR)) {
                    if ((item.isConst || !required.RequireInstantiation(decl)) && !CanImportMonoItem(item, decl)) {
                        genericImports.add(item)
                    }
                    CollectImportedFuncDeclAndDesugarParams(decl)
                }
            }
        }
        for (importedPackage in importedPackages) {
            if (importedPackage.fullPackageName == node.fullPackageName) {
                continue
            }
            for (file in importedPackage.files) {
                for (decl in file.decls) {
                    CollectImportedDeclUsedInCurPkg(decl)
                }
                for (decl in file.exportedInternalDecls) {
                    CollectImportedDeclUsedInCurPkg(decl)
                }
            }
        }
    }

    private func CollectDeclsInCurPkg(node: AstPackage): Unit {
        for (file in node.files) {
            pkgFiles.add(file)
            for (decl in file.decls) {
                CollectDecls(decl, instantiated: false)
            }
        }
    }

    private func CollectDeclToList(decl: AstDecl, astNodes: ArrayList<AstDecl>,
        astNodeSet: ArenaInitDeclSet): Unit {
        if (allTopLevelNodeSet.Add(decl)) {
            allTopLevelNodes.add(decl)
        }
        if (astNodeSet.Add(decl)) {
            astNodes.add(decl)
        }
    }

    private func CollectImportedDeclUsedInCurPkg(decl: AstDecl): Unit {
        if (decl.TestAttr(AstAttribute.INTRINSIC)) {
            return
        }
        if (decl.TestAttr(AstAttribute.IMPORTED) && !decl.isUsedImports) {
            return
        }
        if (decl.TestAttr(AstAttribute.GENERIC) ||
            (decl.outerDecl.isSome() && decl.outerDecl.getOrThrow().TestAttr(AstAttribute.GENERIC))) {
            CollectImportedGenericDecl(decl)
            return
        }
        if (decl.IsNominalDecl()) {
            CollectDeclToList(decl, importedNominalDecls, importedNominalDeclSet)
            for (member in decl.GetMemberDecls()) {
                CollectImportedDeclUsedInCurPkg(member)
            }
            return
        }
        if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
            CollectImportedFuncDeclAndDesugarParams(funcDecl)
            return
        }
        if (let Some(propDecl) <- (decl as AstPropDecl)) {
            CollectImportedPropDecl(propDecl)
            return
        }
        if (let Some(varDecl) <- (decl as AstVarDecl)) {
            if (varDecl.TestAnyAttr(AstAttribute.GLOBAL, AstAttribute.STATIC)) {
                CollectImportedGlobalOrStaticVarDecl(varDecl)
            }
        }
    }

    private func CollectImportedGenericDecl(decl: AstDecl): Unit {
        if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
            CollectImportedFuncDeclAndDesugarParams(funcDecl)
            return
        }
        if (decl.IsNominalDecl()) {
            CollectDeclToList(decl, importedNominalDecls, importedNominalDeclSet)
            for (member in decl.GetMemberDecls()) {
                CollectImportedGenericDecl(member)
            }
            return
        }
        if (let Some(propDecl) <- (decl as AstPropDecl)) {
            CollectImportedPropDecl(propDecl)
            return
        }
        if (let Some(varDecl) <- (decl as AstVarDecl)) {
            if (varDecl.TestAttr(AstAttribute.STATIC)) {
                CollectImportedGlobalOrStaticVarDecl(varDecl)
            }
        }
    }

    private func CollectImportedFuncDeclAndDesugarParams(funcDecl: AstFuncDecl): Unit {
        if (let Some(outer) <- funcDecl.outerDecl) {
            if (outer.IsNominalDecl()) {
                CollectDeclToList(outer, importedNominalDecls, importedNominalDeclSet)
            }
        }
        CollectImportedFuncDecl(funcDecl)
        // A default parameter function is also reached as a member of its own, so it must be classified by itself:
        // following the owner's choice would put it in both lists and declare it twice.
        if (let Some(body) <- funcDecl.funcBody) {
            if (!body.paramLists.isEmpty()) {
                for (param in body.paramLists[0].params) {
                    if (let Some(desugarDecl) <- param.desugarDecl) { CollectImportedFuncDecl(desugarDecl) }
                }
            }
        }
    }

    private func CollectImportedFuncDecl(funcDecl: AstFuncDecl): Unit {
        if (NeedsImportedFunctionBody(funcDecl)) {
            CollectDeclToList(funcDecl, globalAndMemberFuncs, globalAndMemberFuncSet)
        } else {
            CollectDeclToList(funcDecl, importedGlobalAndMemberFuncs, importedGlobalAndMemberFuncSet)
        }
    }

    private func CollectImportedPropDecl(propDecl: AstPropDecl): Unit {
        for (getter in propDecl.getters) {
            CollectImportedFuncDeclAndDesugarParams(getter)
        }
        for (setter in propDecl.setters) {
            CollectImportedFuncDeclAndDesugarParams(setter)
        }
    }

    private func CollectImportedGlobalOrStaticVarDecl(varDecl: AstVarDecl): Unit {
        if (IsSrcCodeImportedGlobalDecl(varDecl)) {
            CollectDeclToList(varDecl, globalAndStaticVars, globalAndStaticVarSet)
            return
        }
        CollectDeclToList(varDecl, importedGlobalAndStaticVars, importedGlobalAndStaticVarSet)
    }

    private func CollectDecls(decl: AstDecl, instantiated!: Bool): Unit {
        match (decl.astKind) {
            case ASTKind.STRUCT_DECL =>
                if (decl.TestAttr(AstAttribute.GENERIC)) {
                    CollectInstantiatedDecls(decl)
                }
                CollectDeclsFromStructDecl(RequireStructDecl(decl))
                CollectNominalDecl(decl, instantiated)
            case ASTKind.CLASS_DECL =>
                if (decl.TestAttr(AstAttribute.GENERIC)) {
                    CollectInstantiatedDecls(decl)
                }
                CollectDeclsFromClassLikeDecl(RequireClassLikeDecl(decl))
                CollectNominalDecl(decl, instantiated)
            case ASTKind.INTERFACE_DECL =>
                if (decl.TestAttr(AstAttribute.GENERIC)) {
                    CollectInstantiatedDecls(decl)
                }
                CollectDeclsFromClassLikeDecl(RequireClassLikeDecl(decl))
                CollectNominalDecl(decl, instantiated)
            case ASTKind.ENUM_DECL =>
                if (decl.TestAttr(AstAttribute.GENERIC)) {
                    CollectInstantiatedDecls(decl)
                }
                CollectDeclsFromEnumDecl(RequireEnumDecl(decl))
                CollectNominalDecl(decl, instantiated)
            case ASTKind.EXTEND_DECL =>
                if (decl.TestAttr(AstAttribute.GENERIC)) {
                    CollectInstantiatedDecls(decl)
                }
                CollectDeclsFromExtendDecl(RequireExtendDecl(decl))
                CollectNominalDecl(decl, instantiated)
            case ASTKind.FUNC_DECL =>
                CollectFuncDecl(RequireFuncDecl(decl))
            case ASTKind.MAIN_DECL =>
                CollectDesugarDecl(decl)
            case ASTKind.MACRO_DECL =>
                CollectDesugarDecl(decl)
            case ASTKind.PROP_DECL =>
                CollectMemberDecl(decl)
            case ASTKind.VAR_DECL =>
                CollectVarandVarwithpatternDecl(decl)
            case ASTKind.VAR_WITH_PATTERN_DECL =>
                CollectVarandVarwithpatternDecl(decl)
            case ASTKind.GLOBAL_ASM_DECL =>
                if (let Some(gasm) <- (decl as AstGlobalAsmDecl)) {
                    if (!gasm.loweredAsm.isEmpty()) {
                        arena.moduleInlineAsms.add(gasm.loweredAsm)
                    }
                    for (op in gasm.operands) {
                        if (op.kind == AstAsmOperandKind.SYM && let Some(symName) <- op.symMangledName) {
                            if (!symName.isEmpty()) {
                                arena.moduleInlineAsmSymbols.add(symName)
                            }
                        }
                    }
                }
            case _ => ()
        }
    }

    private func CollectNominalDecl(decl: AstDecl, instantiated: Bool): Unit {
        if (instantiated) {
            CollectDeclToList(decl, importedGenericInstantiatedNominalDecls,
                importedGenericInstantiatedNominalDeclSet)
            return
        }
        if (decl.TestAttr(AstAttribute.GENERIC)) {
            CollectDeclToList(decl, genericNominalDecls, genericNominalDeclSet)
            return
        }
        CollectDeclToList(decl, nominalDecls, nominalDeclSet)
    }

    private func CollectDeclsFromEnumDecl(enumDecl: AstEnumDecl): Unit {
        for (member in enumDecl.members) {
            CollectMemberDecl(member)
        }
    }

    private func CollectDeclsFromClassLikeDecl(classLikeDecl: AstClassLikeDecl): Unit {
        for (member in classLikeDecl.GetMemberDecls()) {
            if (member.astKind == ASTKind.VAR_DECL && !member.TestAttr(AstAttribute.STATIC)) {
                continue
            }
            CollectMemberDecl(member)
        }
    }

    private func CollectDeclsFromStructDecl(structDecl: AstStructDecl): Unit {
        for (member in structDecl.GetMemberDecls()) {
            if (member.astKind == ASTKind.VAR_DECL && !member.TestAttr(AstAttribute.STATIC)) {
                continue
            }
            CollectMemberDecl(member)
        }
    }

    private func CollectDeclsFromExtendDecl(extendDecl: AstExtendDecl): Unit {
        for (member in extendDecl.members) {
            CollectMemberDecl(member)
        }
    }

    private func CollectMemberDecl(decl: AstDecl): Unit {
        if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
            CollectFuncDecl(funcDecl)
            return
        }
        if (let Some(propDecl) <- (decl as AstPropDecl)) {
            for (getter in propDecl.getters) {
                CollectFuncDecl(getter)
            }
            for (setter in propDecl.setters) {
                CollectFuncDecl(setter)
            }
            return
        }
        if (let Some(varDecl) <- (decl as AstVarDecl)) {
            if (varDecl.TestAttr(AstAttribute.STATIC)) {
                CollectDeclToList(varDecl, globalAndStaticVars, globalAndStaticVarSet)
            }
        }
    }

    private func CollectInstantiatedDecls(decl: AstDecl): Unit {
        if (mono.isSome()) { return }
        CJC_ASSERT(decl.TestAttr(AstAttribute.GENERIC))
        let curFile = decl.curFile.getOrThrow()
        let curPackage = curFile.curPackage.getOrThrow()
        if (curPackage.fullPackageName != arena.name) {
            return
        }
        let lookup = match (clonesOf) {
            case Some(value) => value
            case None => return
        }
        let instantiatedDecls = ArrayList<AstDecl>()
        let instantiatedDeclIds = HashSet<Int64>()
        for (instantiatedDecl in lookup(decl)) {
            if (!instantiatedDeclIds.contains(instantiatedDecl.objectId)) {
                instantiatedDeclIds.add(instantiatedDecl.objectId)
                instantiatedDecls.add(instantiatedDecl)
            }
        }

        sort(instantiatedDecls, by: { left: AstDecl, right: AstDecl =>
            CJC_ASSERT(left.mangledName != right.mangledName)
            if (left.mangledName < right.mangledName) {
                Ordering.LT
            } else if (left.mangledName > right.mangledName) {
                Ordering.GT
            } else {
                Ordering.EQ
            }
        })
        for (instance in instantiatedDecls) {
            CollectDecls(instance, instantiated: false)
        }
    }

    private func CollectFuncDecl(funcDecl: AstFuncDecl): Unit {
        if (funcDecl.TestAttr(AstAttribute.INTRINSIC)) {
            return
        }
        if (IsExternalForeign(funcDecl)) {
            CollectDeclToList(funcDecl, foreignFuncs, foreignFuncSet)
            return
        }
        if (funcDecl.TestAttr(AstAttribute.GENERIC)) {
            CollectInstantiatedDecls(funcDecl)
        }
        CollectDeclToList(funcDecl, globalAndMemberFuncs, globalAndMemberFuncSet)
        CollectDesugaredDefaultParams(funcDecl, globalAndMemberFuncs, globalAndMemberFuncSet)
    }

    private func CollectDesugarDecl(decl: AstDecl): Unit {
        if (decl.astKind == ASTKind.MAIN_DECL) {
            // The desugarDecl has the attribute MAIN_ENTRY.
            if (let Some(desugared) <- decl.GetDesugarDecl()) {
                CollectFuncDecl(desugared)
            }
            return
        }
        if (decl.astKind == ASTKind.MACRO_DECL) {
            // The desugarDecl has the attribute MACRO_FUNC.
            if (let Some(desugared) <- decl.GetDesugarDecl()) {
                CollectFuncDecl(desugared)
            }
        }
    }

    private func CollectDesugaredDefaultParams(funcDecl: AstFuncDecl, list: ArrayList<AstDecl>,
        listSet: ArenaInitDeclSet): Unit {
        if (let Some(body) <- funcDecl.funcBody) {
            if (!body.paramLists.isEmpty()) {
                for (param in body.paramLists[0].params) {
                    if (let Some(desugarDecl) <- param.desugarDecl) {
                        CollectDeclToList(desugarDecl, list, listSet)
                    }
                }
            }
        }
    }

    private func CollectVarandVarwithpatternDecl(decl: AstDecl): Unit {
        CollectDeclToList(decl, globalAndStaticVars, globalAndStaticVarSet)
    }

    let pendingDefaultArgs = ArrayList<(FuncId, UInt32, AstFuncDecl)>()

    // (skipped instantiated decl, kept instantiated decl with the same mangled name), see CollectImportedDecls.
    private let duplicateInstantiatedDecls = ArrayList<(AstDecl, AstDecl)>()

    private func AliasDuplicateInstantiatedDecls(): Unit {
        for ((dup, kept) in duplicateInstantiatedDecls) {
            if (globalCache.TryGet(dup).isSome()) {
                continue
            }
            if (let Some(value) <- globalCache.TryGet(kept)) {
                globalCache.Set(dup, value)
            }
        }
    }

    // C++: CHIR/AST2CHIR/ASTPackage2CHIR.cpp:950-967.
    private func CreateAnnotationTargetVar(decl: AstClassDecl, expr: AstExpr, index: Int64): GlobalId {
        let varMangledName = decl.mangledName + ANNOTATION_VAR_POSTFIX + index.toString()
        let loc = TranslateLocationWithoutScope(types, expr.begin, expr.end)
        let annotationTargetType = chirType.TranslateType(expr)
        let varType = types.GetRefTy(annotationTargetType)
        let srcCodeIdentifier = decl.identifier.Val() + ANNOTATION_VAR_POSTFIX + index.toString()
        let globalVar = this.DeclareGlobal(varType, varMangledName,
            srcCodeIdentifier: srcCodeIdentifier, rawMangledName: varMangledName,
            packageName: decl.fullPackageName)
        var extra = WireDeclExtra()
        extra.loc = types.EncodeFunctionLocation(loc)
        arena.wireMetadata.globals[globalVar] = WithAnnotations(arena, extra,
            [ArenaAnnotationSlot(CHIRFB_ANNOTATION_SKIP_CHECK, UInt64(SkipKindIndex(SkipKind.SKIP_DCE_WARNING)))])
        var row = types.ReadGlobal(globalVar)
        row.attrBits = ArenaAttr(Attribute.COMPILER_ADD) | ArenaAttr(Attribute.NO_DEBUG_INFO) |
            ArenaAttr(Attribute.CONST) | ArenaAttr(Attribute.NO_REFLECT_INFO)
        row.linkage = UInt8(BasicLinkageIndex(BasicLinkage.INTERNAL))
        types.SetGlobal(globalVar, row)
        return globalVar
    }

    // C++: CHIR/AST2CHIR/ASTPackage2CHIR.cpp:969-1001.
    private func CreateInitFuncForAnnotationTargetVar(globalVar: GlobalId): FuncId {
        let mangledName = ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_GLOBAL_VARIABLE_INIT_PREFIX +
            declarations.FaithfulMangleName(types.ReadString(types.ReadGlobal(globalVar).packageName)) +
            declarations.FaithfulMangleName(types.ReadString(types.ReadGlobal(globalVar).linkageName)) +
            ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX + ARENA_MANGLE_VOID_TY_SUFFIX
        if (let Some(value) <- deserializedFuncs.get(GLOBAL_VALUE_PREFIX + mangledName)) {
            return value
        }
        let funcType = types.GetFuncTy([], types.GetUnitTy())
        let fn = this.DeclareFunction(funcType, mangledName, srcCodeIdentifier: "",
            rawMangledName: mangledName, packageName: types.ReadString(types.ReadGlobal(globalVar).packageName))
        this.SetFunctionLocation(fn, arena.GlobalLocation(globalVar))
        var row = types.ReadFunction(fn)
        row.kind = UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))
        row.attrBits = ArenaAttr(Attribute.NO_REFLECT_INFO) | ArenaAttr(Attribute.NO_INLINE) |
            ArenaAttr(Attribute.COMPILER_ADD) | ArenaAttr(Attribute.INITIALIZER) |
            ArenaAttr(Attribute.NO_DEBUG_INFO) | ArenaAttr(Attribute.CONST)
        row.defined = true
        row.isAnnoInit = true
        row.linkage = UInt8(BasicLinkageIndex(BasicLinkage.INTERNAL))
        types.SetFunction(fn, row)
        return fn
    }

    // C++: CHIR/AST2CHIR/ASTPackage2CHIR.cpp:1004-1041.
    private func SetAnnotationTargets(customTypeDef: DefId, decl: AstDecl): Unit {
        if (!decl.TestAttr(AstAttribute.IS_ANNOTATION)) {
            return
        }
        var extra = arena.wireMetadata.defs.get(customTypeDef) ?? WireDeclExtra()
        extra.annotationFlag = true
        var annotation: Option<AstAnnotation> = None
        for (candidate in decl.GetAnnotationsOrNone().getOrThrow()) {
            if (candidate.kind == AstAnnotationKind.ANNOTATION) {
                annotation = Some(candidate)
                break
            }
        }
        let anno = annotation.getOrThrow()
        if (anno.args.isEmpty()) {
            extra.annotationTargets = None
        } else {
            let children = (anno.args[0].expr.getOrThrow() as AstArrayLit).getOrThrow().children
            let vars = ArrayList<GlobalId>()
            for (index in 0..children.size) {
                let globalVar = CreateAnnotationTargetVar((decl as AstClassDecl).getOrThrow(), children[index], index)
                vars.add(globalVar)
                let initFunc = CreateInitFuncForAnnotationTargetVar(globalVar)
                this.SetGlobalInit(globalVar, initFunc)
                initFuncsForConstVar.add(initFunc)
                annotationTargets.add((globalVar, children[index]))
            }
            extra.annotationTargets = Some(types.StoreDeclarationIds(vars.toArray()))
        }
        arena.wireMetadata.defs[customTypeDef] = extra
    }

    func TranslateAllCustomTypeTy(): Unit {
        let translatedGenericDecls = ArrayList<AstDecl>()
        let translatedGenericDeclSet = ArenaInitDeclSet()
        for (decl in importedNominalDecls) {
            if (TranslateCustomTypeTyIfReady(decl).isSome() && decl.TestAttr(AstAttribute.GENERIC)) {
                CollectDeclToList(decl, translatedGenericDecls, translatedGenericDeclSet)
            }
        }
        for (decl in genericNominalDecls) {
            if (TranslateCustomTypeTyIfReady(decl).isSome()) {
                CollectDeclToList(decl, translatedGenericDecls, translatedGenericDeclSet)
            }
        }
        for (decl in nominalDecls) { let _ = TranslateCustomTypeTyIfReady(decl) }
        for (decl in translatedGenericDecls) {
            AttachCustomTypeGenericParams(decl)
            if (let Some(ty) <- decl.GetTy()) {
                for (arg in ty.typeArgs) {
                    if (let Some(genericTy) <- (arg as AstGenericsTy)) {
                        chirType.FillGenericArgType(genericTy)
                    }
                }
            }
        }
        for (decl in importedGenericInstantiatedNominalDecls) { TranslateCustomTypeTyIfReady(decl) }
    }

    private func CollectCommonMatchedDecls(declContainers: ArrayList<ArrayList<AstDecl>>): ArrayList<AstDecl> {
        let commonDecls = ArrayList<AstDecl>()
        for (container in declContainers) {
            for (decl in container) {
                if (decl.IsCommonMatchedWithSpecific() && decl.astKind == ASTKind.EXTEND_DECL) {
                    commonDecls.add(decl)
                }
            }
        }
        return commonDecls
    }

    private func BuildGenericTypeMapping(commonDecls: ArrayList<AstDecl>): HashMap<ChirTypeId, ChirTypeId> {
        let commonGenericTy2specificGenericTy = HashMap<ChirTypeId, ChirTypeId>()
        for (commonDecl in commonDecls) {
            if (commonDecl.TestAttr(AstAttribute.GENERIC)) {
                let commonGeneric = commonDecl.GetGeneric().getOrThrow()
                let specificGeneric = commonDecl.specificImplementation.getOrThrow().GetGeneric().getOrThrow()
                let commonTypeParameters = commonGeneric.typeParameters
                let specificTypeParameters = specificGeneric.typeParameters
                CJC_ASSERT(commonTypeParameters.size == specificTypeParameters.size &&
                    !commonTypeParameters.isEmpty())
                for (idx in 0..commonTypeParameters.size) {
                    let commonTypeArg = commonTypeParameters[idx].GetTy().getOrThrow()
                    let specificTypeArg = specificTypeParameters[idx].GetTy().getOrThrow()
                    if (commonTypeArg.IsGeneric() && specificTypeArg.IsGeneric()) {
                        let commonGenericTy =
                            chirType.TranslateType(commonTypeArg)
                        commonGenericTy2specificGenericTy[commonGenericTy] =
                            chirType.TranslateType(specificTypeArg)
                    }
                }
            }
        }
        return commonGenericTy2specificGenericTy
    }

    private func ConvertSpecificMemberMethods(mapping: HashMap<ChirTypeId, ChirTypeId>): Unit {
        let common = commonInput.getOrThrow()
        let methods = HashSet<FuncId>()
        for (id in arena.definitions) {
            let row = types.ReadDefinition(id)
            if (row.extendedType == ARENA_INVALID_ID || !HasDefAttr(row, Attribute.SPECIFIC)) { continue }
            for (fn in DeclarationIds(types, row.methods)) {
                let fnRow = types.ReadFunction(fn)
                if (!HasFunctionAttr(fnRow, Attribute.DESERIALIZED) || !fnRow.defined) { continue }
                methods.add(fn)
            }
        }
        ChirArenaDeserializer.ConvertCommonPrivateTypes(common, methods, mapping)
        for (id in methods) { UpdateParameterTypes(id) }
    }

    private func UpdateParameterTypes(fn: FuncId): Unit {
        let params = arena.wireMetadata.declarationParams.get(fn) ?? return
        let signature = types.ReadFunction(fn).signature
        for (i in 0..params.size) {
            let old = params[i]
            params[i] = WireParameter(types.TypeArgument(signature, UInt32(i)), old.name, old.sourceName, old.loc,
                attrBits: old.attrBits, attrHigh: old.attrHigh, annotations: old.annotations)
        }
    }

    func ConvertImportedCommonTypes(fn: FuncId, mapping: HashMap<ChirTypeId, ChirTypeId>): Unit {
        ChirArenaDeserializer.ConvertCommonFunctionTypes(commonInput.getOrThrow(), fn, mapping)
        UpdateParameterTypes(fn)
    }

    func DiscardCommonBody(fn: FuncId): Unit {
        if (let Some(common) <- commonInput) { common.DetachBody(fn) }
    }

    private func CollectMethodNames(extendDef: DefId): HashSet<String> {
        let names = HashSet<String>()
        for (method in DeclarationIds(types, types.ReadDefinition(extendDef).methods)) {
            names.add(types.ReadString(types.ReadFunction(method).name))
        }
        return names
    }

    private func ProcessExtends(extends: ArrayList<DefId>): ArrayList<DefId> {
        let commonExtends = ArrayList<DefId>()
        let specificExtends = ArrayList<DefId>()
        for (ed in extends) {
            if (HasDefAttr(types.ReadDefinition(ed), Attribute.COMMON)) {
                commonExtends.add(ed)
            } else if (HasDefAttr(types.ReadDefinition(ed), Attribute.SPECIFIC)) {
                specificExtends.add(ed)
            }
        }

        let specificMethodNames = HashSet<String>()
        for (specificEd in specificExtends) {
            let names = CollectMethodNames(specificEd)
            for (name in names) {
                specificMethodNames.add(name)
            }
        }

        let commonToRemove = HashSet<DefId>()
        for (commonEd in commonExtends) {
            for (method in DeclarationIds(types, types.ReadDefinition(commonEd).methods)) {
                if (specificMethodNames.contains(types.ReadString(types.ReadFunction(method).name))) {
                    commonToRemove.add(commonEd)
                    break
                }
            }
        }

        var idx: Int64 = 0
        while (idx < extends.size) {
            if (commonToRemove.contains(extends[idx])) {
                extends.remove(at: idx)
            } else {
                idx++
            }
        }
        return extends
    }

    private func ProcessExtendsByCommonDecl(extends: ArrayList<DefId>,
        commonDecls: ArrayList<AstDecl>): ArrayList<DefId> {
        let commonDeclMangledNames = HashSet<String>()
        for (commonDecl in commonDecls) {
            commonDeclMangledNames.add(commonDecl.mangledName)
        }

        var idx: Int64 = 0
        while (idx < extends.size) {
            let ed = extends[idx]
            if (HasDefAttr(types.ReadDefinition(ed), Attribute.COMMON) &&
                commonDeclMangledNames.contains(ArenaSymbolName(types, types.ReadDefinition(ed).name))) {
                extends.remove(at: idx)
            } else {
                idx++
            }
        }
        return extends
    }

    private func RemoveUnusedCJMPExtends(commonDecls: ArrayList<AstDecl>): Unit {
        let local = ArrayList<DefId>()
        let imported = ArrayList<DefId>()
        for (id in arena.definitions) {
            let def = types.ReadDefinition(id)
            if (def.extendedType == ARENA_INVALID_ID) { continue }
            if (HasDefAttr(def, Attribute.IMPORTED)) { imported.add(id) } else { local.add(id) }
        }
        let keep = HashSet<DefId>(ProcessExtendsByCommonDecl(local, commonDecls))
        keep.add(all: ProcessExtends(imported))
        let removed = HashSet<DefId>()
        arena.definitions.removeIf({ id =>
            var row = types.ReadDefinition(id)
            if (row.extendedType == ARENA_INVALID_ID || keep.contains(id)) { return false }
            removed.add(id)
            row.extendedType = ARENA_INVALID_ID
            row.name = ARENA_INVALID_ID
            types.SetDefinition(id, row)
            true
        })
        if (removed.isEmpty()) { return }
        // CR01 omits tombstoned definitions but retains their live declarations.
        for (id in 0..types.FunctionCount()) {
            var fn = types.ReadFunction(id)
            if (removed.contains(fn.owner)) {
                fn.owner = ARENA_INVALID_ID
                types.SetFunction(id, fn)
            }
        }
        for (id in 0..types.GlobalCount()) {
            var global = types.ReadGlobal(id)
            if (removed.contains(global.owner)) {
                global.owner = ARENA_INVALID_ID
                types.SetGlobal(id, global)
            }
        }
    }

    private func ProcessCommonAndSpecificExtends(): Unit {
        if (!opts.IsCompilingCJMPSpecific()) {
            return
        }
        let commonDecls = CollectCommonMatchedDecls(ArrayList<ArrayList<AstDecl>>([
            importedNominalDecls, importedGenericInstantiatedNominalDecls, nominalDecls, genericNominalDecls]))
        let commonGenericTy2specificGenericTy = BuildGenericTypeMapping(commonDecls)
        if (!commonGenericTy2specificGenericTy.isEmpty()) {
            ConvertSpecificMemberMethods(commonGenericTy2specificGenericTy)
        }
        RemoveUnusedCJMPExtends(commonDecls)
    }

    private func ProcessClassStructVarInits(trans: NominalDeclTranslator): Unit {
        if (!opts.IsCompilingCJMP()) {
            return
        }
        let declContainers = ArrayList<ArrayList<AstDecl>>([
            importedNominalDecls, importedGenericInstantiatedNominalDecls, nominalDecls, genericNominalDecls])
        for (container in declContainers) {
            for (decl in container) {
                if (decl.TestAttr(AstAttribute.FROM_COMMON_PART)) {
                    continue
                }
                if (decl.astKind == ASTKind.CLASS_DECL || decl.astKind == ASTKind.STRUCT_DECL) {
                    trans.CreateClassStructDeclVarInit(decl)
                }
            }
        }
    }

    private func ParentIsOtherExtendGrandParent(parent: ChirTypeId, curDef: DefId): Bool {
        let work = ArrayList<ChirTypeId>()
        let seen = HashSet<ChirTypeId>()
        for (id in ArenaExtensions(types, types.ReadDefinition(curDef).extendedType) where id != curDef) {
            for (ty in DeclarationIds(types, types.ReadDefinition(id).parents)) {
                work.add(all: ArenaParents(types, ty))
            }
        }
        while (!work.isEmpty()) {
            let ty = work.remove(at: work.size - 1)
            if (!seen.add(ty)) { continue }
            if (parent == ty) { return true }
            if (DefOf(types, ty) == DefOf(types, parent)) {
                let args = TypeArgsOf(types, ty)
                let actual = TypeArgsOf(types, parent)
                var matches = args.size == actual.size
                for (i in 0..args.size where matches) {
                    if (args[i] != actual[i] && !IsGeneric(types, args[i]) && !IsGeneric(types, actual[i])) {
                        matches = false
                    }
                }
                if (matches) { return true }
            }
            work.add(all: ArenaParents(types, ty))
        }
        return false
    }

    private func UpdateExtendParent(): Unit {
        try (recorder = ProfileRecorder("TranslateNominalDecls", "UpdateExtendParent")) {
            for (id in arena.definitions) {
                var row = types.ReadDefinition(id)
                if (row.extendedType == ARENA_INVALID_ID) { continue }
                let parents = DeclarationIds(types, row.parents)
                let kept = parents.filter({ parent => !ParentIsOtherExtendGrandParent(parent, id) })
                if (kept.size != parents.size) {
                    row.parents = types.StoreDeclarationIds(kept)
                    types.SetDefinition(id, row)
                }
            }
        }
    }

    private func GenericParams(decl: AstDecl, fillBounds: Bool): ArenaSpan {
        let generic = decl.GetGeneric() ?? return ArenaSpan()
        let params = ArrayList<ChirTypeId>()
        let binders = ArrayList<AstGenericsTy>()
        for (param in generic.typeParameters) {
            let binder = param.GetTy().flatMap({ ty => ty as AstGenericsTy }) ?? continue
            let id = chirType.TranslateType(binder)
            if (!params.contains(id)) { params.add(id) }
            binders.add(binder)
        }
        if (fillBounds) {
            for (binder in binders) { chirType.FillGenericArgType(binder) }
        }
        return types.StoreDeclarationIds(params.toArray())
    }

    private func AttachCustomTypeGenericParams(decl: AstDecl): Unit {
        let def = chirType.GetGlobalNominalCache(decl)
        var row = types.ReadDefinition(def)
        row.genericParams = GenericParams(decl, false)
        types.SetDefinition(def, row)
    }

    func AttachFunctionGenericParams(funcDecl: AstFuncDecl, fn: FuncId): Unit {
        var row = types.ReadFunction(fn)
        row.genericParams = GenericParams(funcDecl, true)
        types.SetFunction(fn, row)
    }

    private func TranslateCustomTypeTyIfReady(decl: AstDecl): Option<ChirTypeId> {
        if (decl.astKind == ASTKind.STRUCT_DECL || decl.astKind == ASTKind.CLASS_DECL ||
            decl.astKind == ASTKind.INTERFACE_DECL || decl.astKind == ASTKind.ENUM_DECL) {
            if (let Some(ty) <- decl.GetTy()) {
                let translated = chirType.TranslateType(ty)
                let id = chirType.GetGlobalNominalCache(decl)
                var row = types.ReadDefinition(id)
                row.typeId = StripAllRefs(types, translated)
                types.SetDefinition(id, row)
                return Some(translated)
            }
        }
        return None
    }

    private func TranslateNominalDecls(instances: ArrayList<AstDecl>): Unit {
        let trans = CreateNominalTranslator()
        try (recorder = ProfileRecorder("TranslateNominalDecls", "SetGenericFuncMap")) {
            let _ = recorder
            if (mono.isNone()) { trans.SetGenericFuncMap(BuildGenericFuncMap(instances)) }
        }
        TranslateVecDecl(importedNominalDecls, trans)
        TranslateVecDecl(importedGenericInstantiatedNominalDecls, trans)
        TranslateVecDecl(nominalDecls, trans)
        TranslateVecDecl(genericNominalDecls, trans)
        ProcessCommonAndSpecificExtends()
        UpdateExtendParent()
        SetExtendInfo()
        ProcessClassStructVarInits(trans)
    }

    private func BuildGenericFuncMap(instances: ArrayList<AstDecl>): GenericFuncMap {
        let genericFuncMap = GenericFuncMap()
        for (decl in instances) {
            if (decl.astKind != ASTKind.FUNC_DECL || decl.outerDecl.isNone()) {
                continue
            }
            let funcDecl = (decl as AstFuncDecl).getOrThrow()
            let genericFunc = (funcDecl.genericDecl.getOrThrow() as AstFuncDecl).getOrThrow()
            genericFuncMap.Add(genericFunc, funcDecl)

            let funcBody = funcDecl.funcBody.getOrThrow()
            let genericFuncBody = genericFunc.funcBody.getOrThrow()
            CJC_ASSERT(!funcBody.paramLists.isEmpty())
            CJC_ASSERT(!genericFuncBody.paramLists.isEmpty())
            let funcParams = funcBody.paramLists[0].params
            let genericParams = genericFuncBody.paramLists[0].params
            CJC_ASSERT(funcParams.size == genericParams.size)
            var idx: Int64 = 0
            while (idx < funcParams.size) {
                if (funcParams[idx].desugarDecl.isNone() ||
                    funcParams[idx].desugarDecl.getOrThrow().astKind != ASTKind.FUNC_DECL) {
                    idx++
                    continue
                }
                let desugarDecl = (funcParams[idx].desugarDecl.getOrThrow() as AstFuncDecl).getOrThrow()
                // C++ can store a nullptr key here; objectId-keyed selfhost maps cannot.
                // Such an entry is never found by real FuncDecl lookups, so skipping preserves behavior.
                if (let Some(genericParamDesugarDecl) <- genericParams[idx].desugarDecl) {
                    genericFuncMap.Add((genericParamDesugarDecl as AstFuncDecl).getOrThrow(), desugarDecl)
                }
                idx++
            }
        }
        return genericFuncMap
    }

    func SetExtendInfo(): Unit {
        for (id in arena.definitions) {
            var row = types.ReadDefinition(id)
            if (row.extendedType != ARENA_INVALID_ID) { continue }
            let extensions = types.ExtendsOf(id)
            if (extensions.isEmpty() && row.extendInterfaces.len < 2) { continue }
            // Imported specializations can carry interfaces absent from the extension index.
            let interfaces = ArrayList<ChirTypeId>()
            let seen = HashSet<ChirTypeId>()
            let merge = { span: ArenaSpan =>
                for (ty in DeclarationIds(types, span) where seen.add(ty)) { interfaces.add(ty) }
            }
            merge(row.extendInterfaces)
            for (ext in extensions) { merge(types.ReadDefinition(ext).parents) }
            row.extendInterfaces = types.StoreDeclarationIds(interfaces.toArray())
            types.SetDefinition(id, row)
        }
    }

    private func DiscoverLoweringGenericBounds(root: AstNode, skipRootIds: HashSet<Int64>,
        sharedSeen!: Option<HashSet<Int64>> = None, localVisits!: Bool = false): Option<ArrayList<AstFuncDecl>> {
        if (let Some(seen) <- sharedSeen) {
            if (!seen.add(root.objectId)) { return None }
        }
        let worklist = ArrayList<AstNode>([root])
        let localSeen: Option<HashSet<Int64>> = if (sharedSeen.isNone()) { Some(HashSet<Int64>([root.objectId])) } else { None }
        let found = CoreBox<Option<ArrayList<AstFuncDecl>>>(None)
        var idx: Int64 = 0
        while (idx < worklist.size) {
            let current = worklist[idx]
            idx++
            AstWalker(current, localVisits: localVisits || mono.isSome(), visitPre: { node: AstNode =>
                if (let Some(fn) <- (node as AstFuncDecl)) {
                    if ((let Some(body) <- fn.funcBody) && body.generic.isSome()) {
                        let list = if (let Some(existing) <- found.value) {
                            existing
                        } else {
                            let fresh = ArrayList<AstFuncDecl>()
                            found.value = Some(fresh)
                            fresh
                        }
                        list.add(fn)
                    }
                    if (fn.TestAttr(AstAttribute.GENERIC) && (let Some(lookup) <- clonesOf)) {
                        var insts = lookup(fn)
                        if (insts.isEmpty()) {
                            if (let Some(genericDecl) <- fn.genericDecl) {
                                insts = lookup(genericDecl)
                            }
                        }
                        for (inst in insts) {
                            if (skipRootIds.contains(inst.objectId)) { continue }
                            let fresh = if (let Some(seen) <- sharedSeen) {
                                seen.add(inst.objectId)
                            } else {
                                localSeen.getOrThrow().add(inst.objectId)
                            }
                            if (fresh) { worklist.add(inst) }
                        }
                    }
                }
                return AstVisitAction.WALK_CHILDREN
            }).Walk()
        }
        return found.value
    }

    private func ApplyLoweringGenericBounds(fn: AstFuncDecl, seenGenericFuncs: HashSet<Int64>): Unit {
        if (!seenGenericFuncs.add(fn.objectId)) { return }
        if (let Some(body) <- fn.funcBody) {
            if (let Some(generic) <- body.generic) {
                // Instantiation retains the parameter declarations but substitutes their
                // types (e.g. T -> Int64). Only residual generic types have bounds to freeze.
                // Missing/invalid Sema types are still errors, not instantiated parameters.
                let genericTys = ArrayList<AstGenericsTy>()
                for (param in generic.typeParameters) {
                    let paramTy = RequireAstTy(param)
                    if (!AstTy.IsTyCorrect(paramTy)) {
                        throw IllegalStateException("lowering generic parameter has invalid Sema type: ${param.identifier.Val()}")
                    }
                    let _ = chirType.TranslateType(paramTy)
                    if (let Some(genericTy) <- (paramTy as AstGenericsTy)) {
                        genericTys.add(genericTy)
                    }
                }
                for (genericTy in genericTys) {
                    chirType.FillGenericArgType(genericTy)
                }
            }
        }
    }

    private func TranslateFunctionBodies(arena: ChirArenaPackage,
        bodies: ArrayList<(AstDecl, FuncId, Option<TypeSubst>)>, workers: Int64): Unit {
        let workerCount = if (opts.disableLoweringConcurrency || opts.codegenDebugMode) { 1 } else { workers }
        let items = ArrayList<(AstDecl, FuncId, Option<TypeSubst>)>()
        let scheduled = HashSet<FuncId>()
        let rootIds = HashSet<Int64>()
        for ((decl, fn, activeSubst) in bodies) {
            let id = fn
            if (arena.HasBody(id) || !scheduled.add(id)) { continue }
            items.add((decl, fn, activeSubst))
            rootIds.add(decl.objectId)
        }
        let itemCount = items.size
        if (itemCount == 0) { return }
        let bodySizes = Array<Int64>(itemCount, repeat: 0)
        let seenGenericFuncs = HashSet<Int64>()
        if (workerCount > 1 && itemCount > 1) {
            let discovered = Array<Option<ArrayList<AstFuncDecl>>>(itemCount, repeat: None)
            // Specializations share their declaration AST. Estimate its size
            // once, in the worker already responsible for discovering bounds.
            let first = HashMap<Int64, Int64>()
            let source = Array<Int64>(itemCount, { i =>
                let key = items[i][0].objectId
                if (let Some(index) <- first.get(key)) { return index }
                first[key] = i
                i
            })
            ArenaRunSlotWorkers(itemCount, workerCount, { _ =>
                { i: Int64 =>
                    let decl = items[i][0]
                    if (source[i] == i) {
                        bodySizes[i] = ArenaASTFunctionBodyEstimate(decl)
                        discovered[i] = DiscoverLoweringGenericBounds(decl, rootIds, localVisits: true)
                    }
                }
            })
            for (i in 0..itemCount) {
                bodySizes[i] = bodySizes[source[i]]
                if (let Some(fns) <- discovered[i]) {
                    for (fnDecl in fns) { ApplyLoweringGenericBounds(fnDecl, seenGenericFuncs) }
                }
            }
        } else {
            let sharedSeen = HashSet<Int64>()
            for (i in 0..itemCount) {
                let decl = items[i][0]
                bodySizes[i] = ArenaASTFunctionBodyEstimate(decl)
                if (let Some(fns) <- DiscoverLoweringGenericBounds(decl, rootIds, sharedSeen: Some(sharedSeen))) {
                    for (fnDecl in fns) { ApplyLoweringGenericBounds(fnDecl, seenGenericFuncs) }
                }
            }
        }
        // LPT keeps the largest bodies visible first, while the cursor lets idle
        // workers claim the next body instead of waiting behind a static range.
        // The original item index remains the tie-break and output key.
        let schedule = Array<Int64>(itemCount, { i => i })
        sort(schedule, by: { left: Int64, right: Int64 =>
            if (bodySizes[left] != bodySizes[right]) {
                return bodySizes[right].compare(bodySizes[left])
            }
            return left.compare(right)
        }, stable: true)
        let slots = min(max(1, workerCount), itemCount)
        let baseExceptionType = ResolveBaseExceptionObjectType()
        let packageInit = arena.initFunc
        let names = ArenaBodyNames(arena.typeArena)
        let contexts = Array<ArenaBodyTranslationContext>(slots, { slot =>
            let ctx = ArenaBodyTranslationContext(arena.typeArena, chirType, isComputingAnnos,
                mono: mono.map({ registry => ArenaMonoFunctions(registry, UInt64(slot)) }))
            ctx
        })
        let output = Array<Option<ArenaBodyBuilder>>(itemCount, repeat: None)
        let owners = Array<Int64>(itemCount, repeat: -1)
        let errors = Array<Option<(Int64, Exception)>>(slots, repeat: None)
        let next = AtomicInt64(0)
        arena.WithMethodIndex({ =>
            ArenaRunSlotWorkers(slots, slots, { _ =>
                { slot: Int64 =>
                    let ctx = contexts[slot]
                    var current = -1i64
                    try {
                        while (true) {
                            let rank = next.fetchAdd(1)
                            if (rank >= itemCount) { break }
                            let i = schedule[rank]
                            current = i
                            ctx.mono?.manager.BeginBodySlot(i)
                            ctx.state.Reset()
                            let (decl, fn, subst) = items[i]
                            let body = ChirFuncArena(arena.typeArena, functionId: fn)
                            let emit = ArenaBodyBuilder(body, arena.typeArena, ctx.pool, names: names)
                            let translator = Translator(arena, ctx.chirType, globalCache, emit, fn, opts,
                                localConstVars, localConstFuncs, clonesOf, overrideSrcFuncResolver, packageInit,
                                baseExceptionType, ctx.state, ctx.mono, subst)
                            if (translator.Lower(decl)) {
                                output[i] = Some(emit)
                                owners[i] = slot
                            }
                        }
                    } catch (e: Exception) {
                        errors[slot] = Some((current, e))
                    }
                }
            })
        })
        for (error in errors) {
            if (let Some((index, failure)) <- error && index >= 0) {
                var firstIndex = index
                var firstFailure = failure
                for (other in errors) {
                    if (let Some((otherIndex, otherFailure)) <- other && otherIndex >= 0 && otherIndex < firstIndex) {
                        firstIndex = otherIndex
                        firstFailure = otherFailure
                    }
                }
                throw firstFailure
            }
        }
        let remaps = contexts.map({ ctx => ctx.pool.CommitTo(arena.typeArena) })
        for (i in 0..contexts.size) { chirType.MergeFrom(contexts[i].chirType, remaps[i]) }
        // Retyped literals can intern constants. Patch those bodies in the
        // original order, and leave only body-local writes for the workers.
        for (i in 0..itemCount) {
            if (let Some(emit) <- output[i] && emit.body.HasPendingLiteralRetypes()) {
                emit.body.PatchProvisionalIds(remaps[owners[i]])
            }
        }
        ArenaRunSlotWorkers(itemCount, workerCount, { _ =>
            { i: Int64 =>
                if (let Some(emit) <- output[i]) {
                    emit.body.PatchProvisionalIds(remaps[owners[i]])
                    emit.body.Freeze()
                }
            }
        })
        for (i in 0..itemCount) {
            if (let Some(emit) <- output[i]) {
                output[i] = None
                let body = emit.body
                let id = body.FunctionId()
                for ((block, term) in emit.maybeUnreachable) {
                    arena.maybeUnreachable[(UInt64(id) << 32) | UInt64(block)] = term
                }
                PublishBody(arena, body)
                directTranslatedCount++
            }
        }
    }

    private func EmitInitializer(arena: ChirArenaPackage, fn: FuncId, lower: (Translator) -> Unit,
        unitSlot!: Bool = true, existing!: Option<ChirFuncArena> = None): Unit {
        let types = arena.typeArena
        let pool = ArenaLocalInternPool(types)
        let body = existing ?? ChirFuncArena(types, functionId: fn)
        let emit = ArenaBodyBuilder(body, types, pool)
        let worker = chirType.Fork(pool)
        let trans = Translator(arena, worker, globalCache, emit, fn, opts, localConstVars, localConstFuncs,
            clonesOf, overrideSrcFuncResolver, arena.initFunc, ResolveBaseExceptionObjectType(),
            ArenaFunctionValues(isComputingAnnos), mono, None)
        if (existing.isSome()) {
            arena.DetachBody(fn)
            body.Unfreeze()
            trans.ResumeInitializer()
        } else {
            trans.BeginInitializer(unitSlot: unitSlot)
        }
        lower(trans)
        trans.FinishInitializer()
        let maps = pool.CommitTo(types)
        chirType.MergeFrom(worker, maps)
        body.PatchProvisionalIds(maps)
        for ((block, term) in emit.maybeUnreachable) {
            arena.maybeUnreachable[(UInt64(fn) << 32) | UInt64(block)] = term
        }
        var row = types.ReadFunction(fn)
        row.defined = true
        types.SetFunction(fn, row)
        PublishBody(arena, body)
        directTranslatedCount++
    }

    private func PublishBody(arena: ChirArenaPackage, body: ChirFuncArena): Unit {
        if (chirWFC) {
            ChirArenaVerifier.Verify(body)
            VerifyArenaASTTerminators(body)
        }
        arena.AddFunctionBody(body.FunctionId(), body)
    }

    private func TranslateAnnotationRelatedDecls(arena: ChirArenaPackage): Unit {
        for ((global, expr) in annotationTargets) {
            EmitInitializer(arena, types.ReadGlobal(global).initializer, { trans => trans.LowerAnnotationTarget(global, expr) })
        }
        for ((decl, factory) in annoFactoryFuncs) {
            let span = arena.wireMetadata.funcs[factory].annotations
            let instances = ArrayList<GlobalId>()
            for (i in 0..span.len) {
                let entry = arena.wireMetadata.annotations[span.start + i]
                if (entry.kind == ARENA_ANNOTATION_FACTORY_INFO) {
                    instances.add(all: DeclarationIds(types, ArenaSpan.Unpack(entry.bits)))
                }
            }
            EmitInitializer(arena, factory, { trans => trans.LowerAnnotationFactory(instances) }, unitSlot: false)
            var index = 0
            for (expr in decl.annotationsArray.getOrThrow().children) {
                if (isComputingAnnos && expr.TestAttr(AstAttribute.NO_REFLECT_INFO)) { continue }
                let global = instances[index]
                let fn = types.ReadGlobal(global).initializer
                EmitInitializer(arena, fn, { trans => trans.LowerAnnotationInstance(global, expr) })
                AddInitStep(arena.initFunc, { trans => trans.CallInitializer(fn) })
                index++
            }
            CJC_ASSERT(index == instances.size)
        }
    }

    private func NeedTranslate(decl: AstDecl): Bool {
        return !noNeedToTranslateDecls.contains(decl)
    }

    private func TranslateInitOfGlobalVars(initOrder: ArrayList<ArenaInitFileVars>): Unit {
        CreatePackageInit(nodeInitOrder: initOrder, suffix: "")
        CreatePackageInit(nodeInitOrder: initOrder, suffix: "_literal")
        SetInitFuncForStaticVar()
    }

    private func SetInitFuncForStaticVar(): Unit {
        for (skippedStaticVar in globalAndStaticVars) {
            if (!varsInitedByStaticInitFunc.Contains(skippedStaticVar)) {
                continue
            }
            let skippedStaticVarValue = globalCache.TryGet(skippedStaticVar)
            if (skippedStaticVarValue.isNone() || skippedStaticVar.specificImplementation.isSome()) {
                continue
            }
            CJC_ASSERT(skippedStaticVar.astKind == ASTKind.VAR_DECL)
            let skippedStaticVarInCHIR = skippedStaticVarValue.getOrThrow().GlobalIdOf().getOrThrow()
            let outerDecl = skippedStaticVar.outerDecl.getOrThrow()
            let staticInitInfo = staticInitFuncInfoMap.Get(outerDecl).getOrThrow()
            let staticInitFuncInCHIR = globalCache.Get(staticInitInfo.staticInitFunc).FunctionId().getOrThrow()
            this.SetGlobalInit(skippedStaticVarInCHIR, staticInitFuncInCHIR)
        }
    }

    private func TranslateVecDecl(decls: ArrayList<AstDecl>, trans: NominalDeclTranslator): Unit {
        for (decl in decls) {
            if (noNeedToTranslateDecls.contains(decl)) {
                continue
            }
            trans.Translate(decl)
        }
    }

    private func TryToDeserializeCHIR(): Bool {
        try {
            let common = ChirArenaDeserializer.LoadCommonChirArena(opts.commonPartChirs)
            commonInput = Some(common)
            return true
        } catch (e: IllegalArgumentException) {
            eprintln(e.message)
            return false
        }
    }

    private func PreserveCommonInput(arena: ChirArenaPackage): Unit {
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

    private func BuildDeserializedTable(common: ChirArenaPackage): Unit {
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
        let result = table.get(key)
        if (result.isSome() && !decl.TestAttr(AstAttribute.SPECIFIC) &&
            !(decl.TestAttr(AstAttribute.COMMON) && decl.TestAttr(AstAttribute.IMPORTED))) {
            noNeedToTranslateDecls.add(decl)
        }
        return result
    }

    func CreateNominalTranslator(): NominalDeclTranslator {
        NominalDeclTranslator(this, chirType, globalCache, deserializedFuncs: deserializedFuncs, opts: opts,
            isSourceImport: { decl => IsSrcCodeImportedGlobalDecl(decl) },
            annoFactoryFuncs: annoFactoryFuncs, isComputingAnnos: isComputingAnnos,
            initFuncsForAnnoFactory: initFuncsForAnnoFactory, memberInitializers: memberInitializers)
    }

    private func ResolveBaseExceptionObjectType(): Option<ChirTypeId> {
        let objectTy = types.GetObjectTy()
        if (objectTy != ARENA_INVALID_ID) { return types.GetRefTy(objectTy) }
        let anyTy = types.GetAnyTy()
        if (anyTy != ARENA_INVALID_ID) { return types.GetRefTy(anyTy) }
        // Standalone packages can provide their own exception root without
        // registering it as the core Object used by type queries.
        if (let Some(id) <- FindDefinition(arena, arena.name, "Object")) {
            let ty = types.ReadDefinition(id).typeId
            if (ty != ARENA_INVALID_ID && IsClass(types, ty)) { return types.GetRefTy(ty) }
        }
        return None
    }

    private func GlobalDeclAnalysis(instances: ArrayList<AstDecl>, workers: Int64): ArrayList<ArenaInitFileVars> {
        let funcsAndVars = ElementList()
        let fileAndVarMap = ArrayList<ArenaInitFileVars>()
        funcsAndVarsDepMap = ArenaDeclDepMap()
        localConstVarsDepMap = ArenaDeclDepMap()
        CollectStaticInitFuncInfo()
        CollectFuncsAndVars(funcsAndVars, fileAndVarMap)
        CollectLocalConstFuncAndVars(instances, workers)

        let nodesWithDeps = ElementList()
        for (element in funcsAndVars.stableOrderValue) {
            if (kind == IncreKind.INCR && !element.toBeCompiled && element.identifier.Val() != STATIC_INIT_VAR) {
                continue
            }
            nodesWithDeps.AddElement(element)
        }
        let initOrder = Run(nodesWithDeps, fileAndVarMap, funcsAndVars, workers)
        FlatternLocalConstVars()
        return initOrder
    }

    private func CollectStaticInitFuncInfo(): Unit {
        for (funcDecl in globalAndMemberFuncs) {
            if (!AstIsStaticInitializer(funcDecl)) {
                continue
            }
            let staticVars = ArrayList<AstDecl>()
            var staticInitVar: Option<AstDecl> = None
            let outerDecl = funcDecl.outerDecl.getOrThrow()
            for (memberVar in GetStaticMemberVars(outerDecl)) {
                if (memberVar.identifier.Val() == STATIC_INIT_VAR) {
                    staticInitVar = memberVar
                    continue
                }
                if (memberVar.initializer.isSome()) {
                    continue
                }
                staticVars.add(memberVar)
                varsInitedByStaticInitFunc.Add(memberVar)
            }
            staticInitFuncInfoMap.Set(outerDecl, ArenaStaticInitInfo(RequireFuncDecl(funcDecl), staticInitVar, staticVars))
        }
    }

    private func CollectFuncsAndVars(funcsAndVars: ElementList,
        fileAndVarMap: ArrayList<ArenaInitFileVars>): Unit {
        let fileIndex = ArenaInitFileVarsIndex(fileAndVarMap)
        for (varDecl in globalAndStaticVars) {
            if (varDecl.TestAttr(AstAttribute.STATIC) && varDecl.identifier.Val() != STATIC_INIT_VAR) {
                let fromCommon = varDecl.TestAttr(AstAttribute.FROM_COMMON_PART)
                let initedInStaticInit = varsInitedByStaticInitFunc.Contains(varDecl)
                if (!fromCommon && initedInStaticInit) {
                    continue
                }
            }
            funcsAndVars.AddElement(varDecl)
            let file = varDecl.curFile.getOrThrow()
            let entry = if (let Some(existing) <- fileIndex.Find(file)) {
                existing
            } else {
                let createdEntry = ArenaInitFileVars(file)
                fileAndVarMap.add(createdEntry)
                fileIndex.Add(createdEntry)
                createdEntry
            }
            entry.vars.add(varDecl)
        }
        for (funcDecl in globalAndMemberFuncs) {
            let isMainInvoke = (funcDecl as AstFuncDecl).map({ fn => fn.isMainInvoke }) ?? false
            if (funcDecl.TestAttr(AstAttribute.MAIN_ENTRY) || isMainInvoke) {
                continue
            }
            funcsAndVars.AddElement(funcDecl)
        }
    }

    private func ShouldSkipSelf(funcDecl: AstFuncDecl, funcStack: Int64): Bool {
        if (funcDecl.ownerFunc.isSome() && funcStack == 1) {
            return true
        }
        if (funcDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) {
            let genericDecl = funcDecl.genericDecl ??
                throw IllegalStateException("faithful CollectLocalConstDecl generic instantiated func has no generic decl")
            let genericFunc = (genericDecl as AstFuncDecl) ??
                throw IllegalStateException("faithful CollectLocalConstDecl generic decl is not FuncDecl")
            if (!localConstFuncs.HasElement(genericFunc)) {
                return true
            }
        }
        return false
    }

    private func ShouldSkipChildren(funcDecl: AstFuncDecl): Bool {
        if (let Some(outerDecl) <- funcDecl.outerDecl) {
            if (outerDecl.IsNominalDecl()) {
                return true
            }
        }
        if (funcDecl.TestAttr(AstAttribute.GENERIC)) {
            return true
        }
        if (let Some(outerDecl) <- funcDecl.outerDecl) {
            if (outerDecl.TestAttr(AstAttribute.GENERIC)) {
                return true
            }
        }
        if (funcDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED) && IsLocalFunc(funcDecl)) {
            return true
        }
        return false
    }

    func GetOuterDecl(decl: AstDecl): Option<AstDecl> {
        if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
            if (let Some(ownerFunc) <- funcDecl.ownerFunc) {
                return ownerFunc.outerDecl
            }
        }
        return decl.outerDecl
    }

    func IsLocalFunc(funcDecl: AstFuncDecl): Bool {
        if (let Some(outerDecl) <- GetOuterDecl(funcDecl)) {
            return outerDecl.astKind == ASTKind.FUNC_DECL || outerDecl.astKind == ASTKind.VAR_DECL
        }
        return false
    }

    private func CollectLocalConstDeclSingle(decl: AstDecl, rootIsGlobalDecl: Bool): Unit {
        let funcStack = ArrayList<Int64>()
        funcStack.add(if (rootIsGlobalDecl) { 0 } else { 1 })
        let preVisit = { node: AstNode =>
            if (let Some(funcDecl) <- (node as AstFuncDecl)) {
                if (ShouldSkipSelf(funcDecl, funcStack[0])) {
                    funcStack[0]++
                    return AstVisitAction.SKIP_CHILDREN
                }
            }
            if (funcStack[0] != 0) {
                if (let Some(varDecl) <- (node as AstVarDecl)) {
                    if (varDecl.IsConst()) {
                        localConstVars.AddElement(varDecl)
                    }
                } else if (let Some(funcDecl) <- (node as AstFuncDecl)) {
                    if (funcDecl.IsConst()) {
                        localConstFuncs.AddElement(funcDecl)
                        let funcBody = funcDecl.funcBody ??
                            throw IllegalStateException("faithful CollectLocalConstDecl const func has no FuncBody")
                        if (!funcBody.paramLists.isEmpty()) {
                            for (param in funcBody.paramLists[0].params) {
                                if (let Some(desugarDecl) <- param.desugarDecl) {
                                    localConstFuncs.AddElement(desugarDecl)
                                }
                            }
                        }
                    }
                }
            }
            if (node.astKind == ASTKind.LAMBDA_EXPR || node.astKind == ASTKind.MACRO_DECL ||
                node.astKind == ASTKind.FUNC_DECL) {
                funcStack[0]++
            }
            if (let Some(funcDecl) <- (node as AstFuncDecl)) {
                if (ShouldSkipChildren(funcDecl)) {
                    return AstVisitAction.SKIP_CHILDREN
                }
            }
            return AstVisitAction.WALK_CHILDREN
        }
        let postVisit = { node: AstNode =>
            if (node.astKind == ASTKind.LAMBDA_EXPR || node.astKind == ASTKind.MACRO_DECL ||
                node.astKind == ASTKind.FUNC_DECL) {
                funcStack[0]--
                CJC_ASSERT(funcStack[0] >= 0)
            }
            return AstVisitAction.WALK_CHILDREN
        }
        AstWalker(decl, localVisits: mono.isSome(), visitPre: preVisit, visitPost: postVisit).Walk()
    }

    private func CollectLocalConstDecl(decls: ArrayList<AstDecl>, rootIsGlobalDecl: Bool, workers: Int64): Unit {
        let total = decls.size
        if (workers <= 1 || total <= 1) {
            for (decl in decls) {
                CollectLocalConstDeclSingle(decl, rootIsGlobalDecl)
            }
            return
        }
        let slotVars = Array<Option<ArrayList<AstDecl>>>(total, repeat: None)
        let slotFuncs = Array<Option<ArrayList<AstDecl>>>(total, repeat: None)
        let needsReplay = Array<Bool>(total, repeat: false)
        ArenaRunSlotWorkers(total, workers, { _ =>
            { i: Int64 =>
                let decl = decls[i]
                let funcStack = Array<Int64>(1, repeat: if (rootIsGlobalDecl) { 0 } else { 1 })
                let foundVars = CoreBox<Option<ArrayList<AstDecl>>>(None)
                let foundFuncs = CoreBox<Option<ArrayList<AstDecl>>>(None)
                let replay = CoreBox<Bool>(false)
                let preVisit = { node: AstNode =>
                    if (let Some(funcDecl) <- (node as AstFuncDecl)) {
                        if (funcDecl.ownerFunc.isSome() && funcStack[0] == 1) {
                            funcStack[0]++
                            return AstVisitAction.SKIP_CHILDREN
                        }
                        if (funcDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) {
                            let genericDecl = funcDecl.genericDecl ??
                                throw IllegalStateException("faithful CollectLocalConstDecl generic instantiated func has no generic decl")
                            let genericFunc = (genericDecl as AstFuncDecl) ??
                                throw IllegalStateException("faithful CollectLocalConstDecl generic decl is not FuncDecl")
                            if (rootIsGlobalDecl) {
                                if (!genericFunc.IsConst()) {
                                    funcStack[0]++
                                    return AstVisitAction.SKIP_CHILDREN
                                }
                                replay.value = true
                                return AstVisitAction.STOP_NOW
                            } else if (!localConstFuncs.HasElement(genericFunc)) {
                                funcStack[0]++
                                return AstVisitAction.SKIP_CHILDREN
                            }
                        }
                    }
                    if (funcStack[0] != 0) {
                        if (let Some(varDecl) <- (node as AstVarDecl)) {
                            if (varDecl.IsConst()) {
                                let list = if (let Some(existing) <- foundVars.value) {
                                    existing
                                } else {
                                    let fresh = ArrayList<AstDecl>()
                                    foundVars.value = Some(fresh)
                                    fresh
                                }
                                list.add(varDecl)
                            }
                        } else if (let Some(funcDecl) <- (node as AstFuncDecl)) {
                            if (funcDecl.IsConst()) {
                                let list = if (let Some(existing) <- foundFuncs.value) {
                                    existing
                                } else {
                                    let fresh = ArrayList<AstDecl>()
                                    foundFuncs.value = Some(fresh)
                                    fresh
                                }
                                list.add(funcDecl)
                                let funcBody = funcDecl.funcBody ??
                                    throw IllegalStateException("faithful CollectLocalConstDecl const func has no FuncBody")
                                if (!funcBody.paramLists.isEmpty()) {
                                    for (param in funcBody.paramLists[0].params) {
                                        if (let Some(desugarDecl) <- param.desugarDecl) {
                                            list.add(desugarDecl)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if (node.astKind == ASTKind.LAMBDA_EXPR || node.astKind == ASTKind.MACRO_DECL ||
                        node.astKind == ASTKind.FUNC_DECL) {
                        funcStack[0]++
                    }
                    if (let Some(funcDecl) <- (node as AstFuncDecl)) {
                        if (ShouldSkipChildren(funcDecl)) {
                            return AstVisitAction.SKIP_CHILDREN
                        }
                    }
                    return AstVisitAction.WALK_CHILDREN
                }
                let postVisit = { node: AstNode =>
                    if (node.astKind == ASTKind.LAMBDA_EXPR || node.astKind == ASTKind.MACRO_DECL ||
                        node.astKind == ASTKind.FUNC_DECL) {
                        funcStack[0]--
                        CJC_ASSERT(funcStack[0] >= 0)
                    }
                    return AstVisitAction.WALK_CHILDREN
                }
                AstWalker(decl, localVisits: true, visitPre: preVisit, visitPost: postVisit).Walk()
                if (replay.value) {
                    needsReplay[i] = true
                } else {
                    slotVars[i] = foundVars.value
                    slotFuncs[i] = foundFuncs.value
                }
            }
        })
        for (i in 0..total) {
            if (needsReplay[i]) {
                CollectLocalConstDeclSingle(decls[i], rootIsGlobalDecl)
                continue
            }
            if (let Some(vars) <- slotVars[i]) {
                for (v in vars) { localConstVars.AddElement(v) }
            }
            if (let Some(fns) <- slotFuncs[i]) {
                for (f in fns) { localConstFuncs.AddElement(f) }
            }
        }
    }

    private func CollectLocalConstFuncAndVars(instances: ArrayList<AstDecl>, workers: Int64): Unit {
        let instanceMemberVars = ArrayList<AstDecl>()
        for (decl in nominalDecls) {
            for (member in decl.GetMemberDeclPtrs()) {
                if (member.astKind == ASTKind.VAR_DECL && !member.TestAttr(AstAttribute.STATIC)) {
                    instanceMemberVars.add(member)
                }
            }
        }
        if (workers > 1) {
            let combined = ArrayList<AstDecl>(globalAndStaticVars.size + globalAndMemberFuncs.size +
                instanceMemberVars.size)
            for (d in globalAndStaticVars) { combined.add(d) }
            for (d in globalAndMemberFuncs) { combined.add(d) }
            for (d in instanceMemberVars) { combined.add(d) }
            CollectLocalConstDecl(combined, true, workers)
        } else {
            CollectLocalConstDecl(globalAndStaticVars, true, 1)
            CollectLocalConstDecl(globalAndMemberFuncs, true, 1)
            CollectLocalConstDecl(instanceMemberVars, true, 1)
        }

        let instLocalconstFuncs = ArrayList<AstDecl>()
        for (decl in instances) {
            if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
                if (funcDecl.IsConst() && IsLocalFunc(funcDecl)) {
                    instLocalconstFuncs.add(funcDecl)
                }
            }
        }
        CollectLocalConstDecl(instLocalconstFuncs, false, workers)
    }

    private func MarkLocalConstForCompilation(decl: AstDecl): Unit {
        if (mono.isNone()) { decl.toBeCompiled = true }
    }

    func WillCompile(decl: AstVarDecl): Bool {
        return decl.toBeCompiled || (mono.isSome() && localConstVars.HasElement(decl))
    }

    private func FlatternLocalConstVars(): Unit {
        let flatternedLocalConstVars = ElementList()
        for (element in localConstVars.stableOrderValue) {
            if (element.astKind == ASTKind.VAR_DECL) {
                MarkLocalConstForCompilation(element)
                flatternedLocalConstVars.AddElement(element)
            } else if (let Some(varWithPattern) <- (element as AstVarWithPatternDecl)) {
                MarkLocalConstForCompilation(varWithPattern)
                let allPatterns = ArrayList<AstVarDecl>()
                declarations.FlattenGlobalVarWithPatternDecl(RequirePattern(varWithPattern.irrefutablePattern,
                    "local const var-with-pattern pattern"), allPatterns)
                for (varDecl in allPatterns) {
                    MarkLocalConstForCompilation(varDecl)
                    flatternedLocalConstVars.AddElement(varDecl)
                }
            }
        }
        localConstVars = flatternedLocalConstVars
    }

    private func Run(nodesWithDeps: ElementList, fileAndVarMap: ArrayList<ArenaInitFileVars>,
        funcsAndVars: ElementList, workers: Int64): ArrayList<ArenaInitFileVars> {
        let orderedFiles = SortGlobalVarDep(nodesWithDeps, fileAndVarMap, funcsAndVars, workers)
        if (failure) {
            return ArrayList<ArenaInitFileVars>()
        }
        let initOrder = ArrayList<ArenaInitFileVars>()
        let fileIndex = ArenaInitFileVarsIndex(fileAndVarMap)
        for (file in orderedFiles) {
            let entry = ArenaInitFileVars(file)
            if (let Some(varsInFile) <- fileIndex.Find(file)) {
                for (varDecl in varsInFile.vars) {
                    entry.vars.add(varDecl)
                }
            }
            initOrder.add(entry)
        }
        funcsAndVars.AddElements(localConstVars.stableOrderValue)
        return SortLocalConstVarDep(initOrder, funcsAndVars, workers)
    }

    private func SortGlobalVarDep(nodesWithDeps: ElementList, fileAndVarMap: ArrayList<ArenaInitFileVars>,
        funcsAndVars: ElementList, workers: Int64): ArrayList<AstFile> {
        AnalysisDependency(nodesWithDeps, funcsAndVars, workers)
        // GAP_TODO(sortglobalvardep-cache-merge): needs CompilationCache.h:149 varAndFuncDep over AST Decl identity.
        // Resume at GlobalDeclAnalysis.cpp:484-490 after the AST Decl identity carrier exists in selfhost.

        let fileDependencyMap = ArenaFileDepMap()
        for (decl in funcsAndVars.stableOrderValue) {
            fileDependencyMap.InitDeps(decl.curFile.getOrThrow())
        }
        let var2varDepsInFile = ArenaDeclDepMap()
        AnalysisFileDependency(funcsAndVarsDepMap, fileDependencyMap, var2varDepsInFile)

        let fileChecker = ArenaFileCirDepsChecker(diag.getOrThrow(), ArrayList<String>())
        fileChecker.InitFileDep(fileDependencyMap)
        fileChecker.DoTarjanSort()
        fileChecker.UpdateSccUnit(fileDependencyMap)
        let sortedFiles = fileChecker.GetOrderElement()
        if (kind == IncreKind.INCR) {
            for (fileVars in fileAndVarMap) {
                CheckUseBeforeInit(fileVars.vars, var2varDepsInFile)
            }
        }
        return sortedFiles
    }

    private func AnalysisDependency(nodesWithDeps: ElementList, funcsAndVars: ElementList, workers: Int64): Unit {
        let globalVarSet = BuildDeclSet(globalAndStaticVars)
        let candidateSet = BuildDeclSet(funcsAndVars.stableOrderValue)
        for (localConstVar in localConstVars.stableOrderValue) {
            candidateSet.Add(localConstVar)
        }
        let patternOwnerMap = BuildPatternDependencyOwnerMap()
        let nodes = nodesWithDeps.stableOrderValue
        for (node in nodes) {
            if (let Some(varWithPattern) <- (node as AstVarWithPatternDecl)) {
                ParseVarWithPatternDecl(varWithPattern, patternOwnerMap)
            }
        }
        let total = nodes.size
        if (workers <= 1 || total <= 1) {
            for (node in nodes) {
                if (let Some(varDecl) <- (node as AstVarDecl)) {
                    if (varDecl.TestAttr(AstAttribute.STATIC) && !varDecl.TestAttr(AstAttribute.DEFAULT)) {
                        continue
                    }
                }
                let (dependencies, localConstVarDeps) =
                    CollectDirectDependencies(node, candidateSet, globalVarSet, patternOwnerMap)
                if (MergingSpecific()) {
                    ReplaceCommonDependenciesWithSpecific(dependencies)
                    RestoreCJMPDependencies(node, dependencies)
                }
                if (OutputCHIR()) {
                    SaveCJMPDependencies(node, dependencies)
                }
                funcsAndVarsDepMap.AddDeps(node, dependencies)
                localConstVarsDepMap.AddDeps(node, localConstVarDeps)
            }
            return
        }
        let results = Array<Option<(ArrayList<AstDecl>, ArrayList<AstDecl>)>>(total, repeat: None)
        ArenaRunSlotWorkers(total, workers, { _ =>
            { i: Int64 =>
                let node = nodes[i]
                if (let Some(varDecl) <- (node as AstVarDecl)) {
                    if (varDecl.TestAttr(AstAttribute.STATIC) && !varDecl.TestAttr(AstAttribute.DEFAULT)) {
                        return
                    }
                }
                results[i] = Some(CollectDirectDependencies(node, candidateSet, globalVarSet,
                    patternOwnerMap, localVisits: true))
            }
        })
        for (i in 0..total) {
            if (let Some((dependencies, localConstVarDeps)) <- results[i]) {
                let node = nodes[i]
                if (MergingSpecific()) {
                    ReplaceCommonDependenciesWithSpecific(dependencies)
                    RestoreCJMPDependencies(node, dependencies)
                }
                if (OutputCHIR()) {
                    SaveCJMPDependencies(node, dependencies)
                }
                funcsAndVarsDepMap.AddDeps(node, dependencies)
                localConstVarsDepMap.AddDeps(node, localConstVarDeps)
            }
        }
    }

    private func AnalysisFileDependency(funcsAndVarsDepMap: ArenaDeclDepMap, fileDependencyMap: ArenaFileDepMap,
        var2varDepsInFile: ArenaDeclDepMap): Unit {
        for (element in funcsAndVarsDepMap.stableOrderValue) {
            let srcDecl = element.decl
            if (srcDecl.astKind != ASTKind.VAR_DECL && srcDecl.astKind != ASTKind.VAR_WITH_PATTERN_DECL) {
                continue
            }
            let visited = ArenaInitDeclSet()
            AnalysisFileDependencyImpl(srcDecl, srcDecl, visited, funcsAndVarsDepMap, fileDependencyMap,
                var2varDepsInFile)
        }
    }

    private func AnalysisFileDependencyImpl(rootDecl: AstDecl, curDecl: AstDecl, visited: ArenaInitDeclSet,
        funcsAndVarsDepMap: ArenaDeclDepMap, fileDependencyMap: ArenaFileDepMap, var2varDepsInFile: ArenaDeclDepMap): Unit {
        if (!funcsAndVarsDepMap.Contains(curDecl)) {
            CJC_ASSERT(curDecl.TestAttr(AstAttribute.SRC_IMPORTED))
            return
        }
        let directDepsOfCurDecl = funcsAndVarsDepMap.GetDep(curDecl)
        for (dep in directDepsOfCurDecl) {
            if (visited.Contains(dep)) {
                continue
            }
            visited.Add(dep)
            if (dep.astKind == ASTKind.VAR_DECL || dep.astKind == ASTKind.VAR_WITH_PATTERN_DECL) {
                let rootFile = rootDecl.curFile.getOrThrow()
                let depFile = dep.curFile.getOrThrow()
                if (ArenaInitSameFile(rootFile, depFile)) {
                    var2varDepsInFile.AddDep(rootDecl, dep)
                } else {
                    fileDependencyMap.AddDep(rootFile, depFile)
                }
            } else {
                AnalysisFileDependencyImpl(rootDecl, dep, visited, funcsAndVarsDepMap, fileDependencyMap,
                    var2varDepsInFile)
            }
        }
    }

    private func CheckUseBeforeInit(vars: ArrayList<AstDecl>, var2varDepsInFile: ArenaDeclDepMap): Unit {
        let alreadyInited = ArenaInitDeclSet()
        for (varDecl in vars) {
            alreadyInited.Add(varDecl)
            if (varDecl.identifier.Val() == STATIC_INIT_VAR) {
                continue
            }
            for (dep in var2varDepsInFile.GetDep(varDecl)) {
                if (!alreadyInited.Contains(dep)) {
                    if (let Some(diagValue) <- diag) {
                        diagValue.DiagnoseRefactor(BasicDiagKindRefactor.chir_used_before_initialization,
                            arguments: [dep.identifier.Val()]).Emit()
                    } else {
                        failure = true
                        failureReason = "variable '${dep.identifier.Val()}' is used before initialization"
                    }
                }
            }
        }
    }

    private func SortLocalConstVarDep(initOrder: ArrayList<ArenaInitFileVars>,
        funcsAndVars: ElementList, workers: Int64): ArrayList<ArenaInitFileVars> {
        let globalVarsAndLocalConstVars = ArrayList<AstDecl>()
        for (element in funcsAndVars.stableOrderValue) {
            if (element.astKind == ASTKind.VAR_DECL || element.astKind == ASTKind.VAR_WITH_PATTERN_DECL) {
                globalVarsAndLocalConstVars.add(element)
            }
        }
        if (globalVarsAndLocalConstVars.isEmpty()) {
            return initOrder
        }

        AnalysisDependency(localConstVars, funcsAndVars, workers)
        for (element in localConstVarsDepMap.stableOrderValue) {
            for (dep in element.deps) {
                funcsAndVarsDepMap.AddDep(element.decl, dep)
            }
        }
        let globalVarsAndLocalConstVarsDepMap = ArenaDeclDepMap()
        AnalysisGlobalVarsAndLocalConstVarsDependency(initOrder, globalVarsAndLocalConstVarsDepMap)

        let varDepsChecker = ArenaVarCirDepsChecker()
        varDepsChecker.InitDependency(globalVarsAndLocalConstVars, globalVarsAndLocalConstVarsDepMap)
        varDepsChecker.DoTarjanSort()
        varDepsChecker.UpdateSccUnit(globalVarsAndLocalConstVarsDepMap)
        let sortedVars = varDepsChecker.GetOrderElement()
        if (varDepsChecker.hasCircularDependency) {
            return initOrder
        }
        return MergeLocalConstVarInitOrder(initOrder, sortedVars)
    }

    private func AnalysisGlobalVarsAndLocalConstVarsDependency(initOrder: ArrayList<ArenaInitFileVars>,
        globalVarsAndLocalConstVarsDepMap: ArenaDeclDepMap): Unit {
        var previous: Option<AstDecl> = None
        for (element in initOrder) {
            for (globalVar in element.vars) {
                if (let Some(previousVar) <- previous) {
                    globalVarsAndLocalConstVarsDepMap.AddDep(globalVar, previousVar)
                }
                previous = globalVar
            }
        }
        for (localConstVar in localConstVars.stableOrderValue) {
            let visited = ArenaInitDeclSet()
            AnalysisGlocalVarsAndLocalConstVarsDependencyImpl(localConstVar, localConstVar, visited,
                globalVarsAndLocalConstVarsDepMap)
        }
    }

    private func AnalysisGlocalVarsAndLocalConstVarsDependencyImpl(rootDecl: AstDecl, curDecl: AstDecl,
        visited: ArenaInitDeclSet, globalVarsAndLocalConstVarsDepMap: ArenaDeclDepMap): Unit {
        CJC_ASSERT(funcsAndVarsDepMap.Contains(curDecl))
        let directDepsOfCurDecl = funcsAndVarsDepMap.GetDep(curDecl)
        for (dep in directDepsOfCurDecl) {
            if (visited.Contains(dep)) {
                continue
            }
            visited.Add(dep)
            if (dep.astKind == ASTKind.VAR_DECL || dep.astKind == ASTKind.VAR_WITH_PATTERN_DECL) {
                globalVarsAndLocalConstVarsDepMap.AddDep(rootDecl, dep)
            } else {
                AnalysisGlocalVarsAndLocalConstVarsDependencyImpl(rootDecl, dep, visited,
                    globalVarsAndLocalConstVarsDepMap)
            }
        }
    }

    private func MergeLocalConstVarInitOrder(initOrder: ArrayList<ArenaInitFileVars>,
        sortedVars: ArrayList<AstDecl>): ArrayList<ArenaInitFileVars> {
        let finalInitOrder = ArrayList<ArenaInitFileVars>()
        var sortedIdx: Int64 = 0
        for (pair in initOrder) {
            let fileEntry = ArenaInitFileVars(pair.file)
            if (pair.vars.isEmpty()) {
                finalInitOrder.add(fileEntry)
                continue
            }

            var originalIdx: Int64 = 0
            while (sortedIdx < sortedVars.size) {
                if (ArenaInitSameDecl(pair.vars[originalIdx], sortedVars[sortedIdx])) {
                    originalIdx++
                }
                fileEntry.vars.add(sortedVars[sortedIdx])
                sortedIdx++
                if (originalIdx == pair.vars.size) {
                    break
                }
            }
            while (originalIdx < pair.vars.size) {
                fileEntry.vars.add(pair.vars[originalIdx])
                originalIdx++
            }
            finalInitOrder.add(fileEntry)
        }
        if (sortedIdx < sortedVars.size) {
            if (finalInitOrder.isEmpty()) {
                let fileEntry = ArenaInitFileVars(sortedVars[sortedIdx].curFile.getOrThrow())
                while (sortedIdx < sortedVars.size) {
                    fileEntry.vars.add(sortedVars[sortedIdx])
                    sortedIdx++
                }
                finalInitOrder.add(fileEntry)
            } else {
                let fileEntry = finalInitOrder[finalInitOrder.size - 1]
                while (sortedIdx < sortedVars.size) {
                    fileEntry.vars.add(sortedVars[sortedIdx])
                    sortedIdx++
                }
            }
        }
        return finalInitOrder
    }

    private func CollectDirectDependencies(root: AstDecl, candidateSet: ArenaInitDeclSet,
        globalVarSet: ArenaInitDeclSet, patternOwnerMap: ArenaInitDeclOwnerMap,
        localVisits!: Bool = false): (ArrayList<AstDecl>, ArrayList<AstDecl>) {
        let dependencies = ArrayList<AstDecl>()
        let localConstVarDeps = ArrayList<AstDecl>()
        let dependencySet = ArenaInitDeclSet()
        let localConstVarDepSet = ArenaInitDeclSet()
        AnalysisDepOf(root, dependencies, localConstVarDeps, dependencySet, localConstVarDepSet, candidateSet,
            globalVarSet, patternOwnerMap, localVisits: localVisits)
        return (dependencies, localConstVarDeps)
    }

    private func WalkAndCollectDep(root: AstNode, dependencies: ArrayList<AstDecl>,
        localConstVarDeps: ArrayList<AstDecl>, dependencySet: ArenaInitDeclSet,
        localConstVarDepSet: ArenaInitDeclSet, candidateSet: ArenaInitDeclSet,
        globalVarSet: ArenaInitDeclSet, patternOwnerMap: ArenaInitDeclOwnerMap,
        localVisits!: Bool = false): Unit {
        let visitor = { node: AstNode =>
            if (let Some(expr) <- (node as AstExpr)) {
                if (expr.desugarExpr.isSome()) {
                    var realExpr = expr
                    while (realExpr.desugarExpr.isSome()) {
                        realExpr = realExpr.desugarExpr.getOrThrow()
                    }
                    WalkAndCollectDep(realExpr, dependencies, localConstVarDeps, dependencySet, localConstVarDepSet,
                        candidateSet, globalVarSet, patternOwnerMap, localVisits: localVisits)
                    return AstVisitAction.SKIP_CHILDREN
                }
                return VisitExprAction(expr, dependencies, localConstVarDeps, dependencySet, localConstVarDepSet,
                    candidateSet, globalVarSet, patternOwnerMap)
            }
            if (let Some(param) <- (node as AstFuncParam)) {
                if (param.assignment.isSome()) {
                    if (let Some(desugarDecl) <- param.desugarDecl) {
                        WalkAndCollectDep(desugarDecl, dependencies, localConstVarDeps, dependencySet,
                            localConstVarDepSet, candidateSet, globalVarSet, patternOwnerMap, localVisits: localVisits)
                    }
                    return AstVisitAction.SKIP_CHILDREN
                }
                return AstVisitAction.WALK_CHILDREN
            }
            if (let Some(arg) <- (node as AstFuncArg)) {
                if (arg.TestAttr(AstAttribute.HAS_INITIAL)) {
                    return AstVisitAction.SKIP_CHILDREN
                }
                return AstVisitAction.WALK_CHILDREN
            }
            if (let Some(funcDecl) <- (node as AstFuncDecl)) {
                if (let Some(lookup) <- clonesOf && funcDecl.TestAttr(AstAttribute.GENERIC)) {
                    for (instance in lookup(funcDecl)) {
                        WalkAndCollectDep(instance, dependencies, localConstVarDeps, dependencySet,
                            localConstVarDepSet, candidateSet, globalVarSet, patternOwnerMap, localVisits: localVisits)
                    }
                }
                return AstVisitAction.WALK_CHILDREN
            }
            return AstVisitAction.WALK_CHILDREN
        }
        AstWalker(root, localVisits: localVisits || mono.isSome(), visitPre: visitor).Walk()
    }

    private func BuildPatternDependencyOwnerMap(): ArenaInitDeclOwnerMap {
        let out = ArenaInitDeclOwnerMap()
        for (candidate in globalAndStaticVars) {
            if (let Some(varWithPattern) <- (candidate as AstVarWithPatternDecl)) {
                ParseVarWithPatternDecl(varWithPattern, out)
            }
        }
        return out
    }

    private func ParseVarWithPatternDecl(root: AstVarWithPatternDecl, out: ArenaInitDeclOwnerMap): Unit {
        ParsePattern(root, RequirePattern(root.irrefutablePattern, "global var-with-pattern pattern"), out)
    }

    private func ParsePattern(rootDecl: AstVarWithPatternDecl, pattern: AstPattern,
        out: ArenaInitDeclOwnerMap): Unit {
        AddPatternDependencyOwners(pattern, rootDecl, out)
    }

    private func AddPatternDependencyOwners(pattern: AstPattern, owner: AstDecl,
        out: ArenaInitDeclOwnerMap): Unit {
        if (let Some(varPattern) <- (pattern as AstVarPattern)) {
            if (let Some(varDecl) <- varPattern.varDecl) {
                out.Add(varDecl, owner)
            }
            return
        }
        if (let Some(tuplePattern) <- (pattern as AstTuplePattern)) {
            for (subPattern in tuplePattern.patterns) {
                AddPatternDependencyOwners(subPattern, owner, out)
            }
            return
        }
        if (let Some(enumPattern) <- (pattern as AstEnumPattern)) {
            for (subPattern in enumPattern.patterns) {
                AddPatternDependencyOwners(subPattern, owner, out)
            }
        }
    }

    private func BuildDeclSet(decls: ArrayList<AstDecl>): ArenaInitDeclSet {
        let out = ArenaInitDeclSet()
        for (decl in decls) {
            out.Add(decl)
        }
        return out
    }

    private func VisitExprAction(expr: AstExpr, dependencies: ArrayList<AstDecl>,
        localConstVarDeps: ArrayList<AstDecl>, dependencySet: ArenaInitDeclSet,
        localConstVarDepSet: ArenaInitDeclSet, candidateSet: ArenaInitDeclSet, globalVarSet: ArenaInitDeclSet,
        patternOwnerMap: ArenaInitDeclOwnerMap): AstVisitAction {
        if ((let Some(registry) <- mono) &&
            (let Some(targets) <- registry.catalog.methodTargets.get(expr.objectId))) {
            for (target in targets) {
                AddDependency(target, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
            }
        }
        if (let Some(callExpr) <- (expr as AstCallExpr)) {
            return CollectDepInCallExpr(callExpr, dependencies, dependencySet, candidateSet, globalVarSet,
                patternOwnerMap)
        }
        if (let Some(member) <- (expr as AstMemberAccess)) {
            if (let Some(target) <- member.target) {
                if (target.astKind == ASTKind.FUNC_DECL) {
                    AddDependency(target, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
                }
                if (target.astKind == ASTKind.VAR_DECL && target.TestAttr(AstAttribute.STATIC)) {
                    AddDependency(target, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
                }
                if (AstIsPackageMemberAccess(member) && target.astKind == ASTKind.VAR_DECL) {
                    AddDependency(target, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
                }
            }
            return AstVisitAction.WALK_CHILDREN
        }
        if (let Some(refExpr) <- (expr as AstRefExpr)) {
            if (let Some(target) <- refExpr.ref.target) {
                let hasRefTarget = target.astKind == ASTKind.FUNC_DECL || target.astKind == ASTKind.VAR_DECL
                if (hasRefTarget && target.TestAnyAttr(AstAttribute.GLOBAL, AstAttribute.STATIC)) {
                    AddDependency(target, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
                } else if (hasRefTarget && target.IsConst()) {
                    AddDependency(target, localConstVarDeps, localConstVarDepSet, candidateSet, globalVarSet,
                        patternOwnerMap)
                }
            }
            return AstVisitAction.SKIP_CHILDREN
        }
        if (let Some(arrayExpr) <- (expr as AstArrayExpr)) {
            if (let Some(initFunc) <- arrayExpr.initFunc) {
                AddDependency(initFunc, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
            }
            return AstVisitAction.WALK_CHILDREN
        }
        if (let Some(arrayLit) <- (expr as AstArrayLit)) {
            if (let Some(initFunc) <- arrayLit.initFunc) {
                AddDependency(initFunc, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
            }
            return AstVisitAction.WALK_CHILDREN
        }
        if (let Some(litConstExpr) <- (expr as AstLitConstExpr)) {
            return CollectDepInLitConstExpr(litConstExpr, dependencies, dependencySet, candidateSet, globalVarSet,
                patternOwnerMap)
        }
        return AstVisitAction.WALK_CHILDREN
    }

    private func CollectDepInCallExpr(callExpr: AstCallExpr, dependencies: ArrayList<AstDecl>,
        dependencySet: ArenaInitDeclSet, candidateSet: ArenaInitDeclSet, globalVarSet: ArenaInitDeclSet,
        patternOwnerMap: ArenaInitDeclOwnerMap): AstVisitAction {
        if (let Some(callee) <- callExpr.resolvedFunction) {
            AddDependency(callee, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
        }
        if (let None <- callExpr.desugarArgs) {
            return AstVisitAction.WALK_CHILDREN
        }
        let argExprs = callExpr.desugarArgs.getOrThrow()
        var argIndex: Int64 = 0
        while (argIndex < argExprs.size) {
            if (argExprs[argIndex].getOrThrow().TestAttr(AstAttribute.HAS_INITIAL)) {
                let resolved = callExpr.resolvedFunction ??
                    throw IllegalStateException("faithful GlobalDeclAnalysis default arg call has no resolved function")
                let funcBody = resolved.funcBody ??
                    throw IllegalStateException("faithful GlobalDeclAnalysis default arg function has no body")
                let param = funcBody.paramLists[0].params[argIndex]
                let desugarDecl = param.desugarDecl ??
                    throw IllegalStateException("faithful GlobalDeclAnalysis default arg has no desugar decl")
                AddDependency(desugarDecl, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
            }
            argIndex++
        }
        return AstVisitAction.WALK_CHILDREN
    }

    private func CollectDepInLitConstExpr(litConstExpr: AstLitConstExpr, dependencies: ArrayList<AstDecl>,
        dependencySet: ArenaInitDeclSet, candidateSet: ArenaInitDeclSet, globalVarSet: ArenaInitDeclSet,
        patternOwnerMap: ArenaInitDeclOwnerMap): AstVisitAction {
        if (litConstExpr.kind == AstLitConstKind.JSTRING || litConstExpr.ref.isNone()) {
            return AstVisitAction.WALK_CHILDREN
        }
        let target = litConstExpr.ref.getOrThrow().ref.target ?? return AstVisitAction.WALK_CHILDREN
        let structDecl = (target as AstStructDecl) ?? return AstVisitAction.WALK_CHILDREN
        if (!litConstExpr.stringValue.isEmpty()) {
            return AstVisitAction.WALK_CHILDREN
        }
        let body = structDecl.body ?? return AstVisitAction.WALK_CHILDREN
        for (decl in body.decls) {
            if (decl.astKind == ASTKind.VAR_DECL && decl.identifier.Val() == "empty" &&
                decl.TestAttr(AstAttribute.STATIC)) {
                AddDependency(decl, dependencies, dependencySet, candidateSet, globalVarSet, patternOwnerMap)
            }
        }
        return AstVisitAction.WALK_CHILDREN
    }

    private func AnalysisDepOf(rootDecl: AstDecl, dependencies: ArrayList<AstDecl>,
        localConstVarDeps: ArrayList<AstDecl>, dependencySet: ArenaInitDeclSet,
        localConstVarDepSet: ArenaInitDeclSet, candidateSet: ArenaInitDeclSet, globalVarSet: ArenaInitDeclSet,
        patternOwnerMap: ArenaInitDeclOwnerMap, localVisits!: Bool = false): Unit {
        WalkAndCollectDep(rootDecl, dependencies, localConstVarDeps, dependencySet, localConstVarDepSet, candidateSet,
            globalVarSet, patternOwnerMap, localVisits: localVisits)
        if (let Some(funcDecl) <- (rootDecl as AstFuncDecl)) {
            if (funcDecl.TestAttr(AstAttribute.CONSTRUCTOR)) {
                if (funcDecl.TestAttr(AstAttribute.STATIC)) {
                    AdditionalAnalysisDepOfStaticInit(funcDecl, dependencies, dependencySet)
                } else {
                    AdditionalAnalysisDepOfNonStaticCtor(funcDecl, dependencies, localConstVarDeps, dependencySet,
                        localConstVarDepSet, candidateSet, globalVarSet, patternOwnerMap, localVisits: localVisits)
                }
            }
        }
    }

    private func AdditionalAnalysisDepOfNonStaticCtor(funcDecl: AstFuncDecl, dependencies: ArrayList<AstDecl>,
        localConstVarDeps: ArrayList<AstDecl>, dependencySet: ArenaInitDeclSet,
        localConstVarDepSet: ArenaInitDeclSet, candidateSet: ArenaInitDeclSet,
        globalVarSet: ArenaInitDeclSet, patternOwnerMap: ArenaInitDeclOwnerMap,
        localVisits!: Bool = false): Unit {
        let funcBody = funcDecl.funcBody ??
            throw IllegalStateException("faithful GlobalDeclAnalysis constructor has no body")
        let parentDecl: AstDecl = if (let Some(parentClassLike) <- funcBody.parentClassLike) {
            parentClassLike
        } else {
            funcBody.parentStruct.getOrThrow()
        }
        for (memberVar in GetNonStaticMemberVars(parentDecl)) {
            if (memberVar.initializer.isSome()) {
                WalkAndCollectDep(memberVar, dependencies, localConstVarDeps, dependencySet, localConstVarDepSet,
                    candidateSet, globalVarSet, patternOwnerMap, localVisits: localVisits)
            }
        }
    }

    private func AdditionalAnalysisDepOfStaticInit(staticInit: AstFuncDecl, dependencies: ArrayList<AstDecl>,
        dependencySet: ArenaInitDeclSet): Unit {
        let parentDecl = staticInit.outerDecl ??
            throw IllegalStateException("faithful GlobalDeclAnalysis static init has no outer decl")
        let staticVars = GetStaticMemberVars(parentDecl)
        let filteredDependencies = ArrayList<AstDecl>()
        let filteredSet = ArenaInitDeclSet()
        for (dep in dependencies) {
            if (ContainsDecl(staticVars, dep)) {
                continue
            }
            if (filteredSet.Add(dep)) {
                filteredDependencies.add(dep)
            }
        }
        for (staticVar in staticVars) {
            if (DoesStaticInitDependOnStaticVar(staticInit, staticVar) && filteredSet.Add(staticVar)) {
                filteredDependencies.add(staticVar)
            }
        }
        dependencies.clear()
        for (dep in filteredDependencies) {
            dependencies.add(dep)
            dependencySet.Add(dep)
        }
    }

    private func DoesStaticInitDependOnStaticVar(staticInit: AstFuncDecl, staticVar: AstVarDecl): Bool {
        var staticVarInitializerFileId: Option<UInt64> = None
        if (let Some(specific) <- staticVar.specificImplementation) {
            if (let Some(specificStaticVar) <- (specific as AstVarDecl)) {
                if (let Some(initializer) <- specificStaticVar.initializer) {
                    staticVarInitializerFileId = UInt64(initializer.begin.fileID)
                }
            }
        } else if (let Some(initializer) <- staticVar.initializer) {
            staticVarInitializerFileId = UInt64(initializer.begin.fileID)
        }
        let staticInitFileId = UInt64(staticInit.begin.fileID)
        if (let Some(initializerFileId) <- staticVarInitializerFileId) {
            return staticInitFileId != initializerFileId
        }
        return true
    }

    private func GetStaticMemberVars(decl: AstDecl): ArrayList<AstVarDecl> {
        let out = ArrayList<AstVarDecl>()
        for (member in decl.GetMemberDeclPtrs()) {
            if (member.astKind == ASTKind.VAR_DECL) {
                let varDecl = (member as AstVarDecl).getOrThrow()
                if (varDecl.TestAttr(AstAttribute.STATIC)) {
                    out.add(varDecl)
                }
            }
        }
        return out
    }

    private func GetNonStaticMemberVars(decl: AstDecl): ArrayList<AstVarDecl> {
        let out = ArrayList<AstVarDecl>()
        for (member in decl.GetMemberDeclPtrs()) {
            if (member.astKind == ASTKind.VAR_DECL) {
                let varDecl = (member as AstVarDecl).getOrThrow()
                if (!varDecl.TestAttr(AstAttribute.STATIC)) {
                    out.add(varDecl)
                }
            }
        }
        return out
    }

    private func ContainsDecl(decls: ArrayList<AstVarDecl>, target: AstDecl): Bool {
        for (decl in decls) {
            if (ArenaInitSameDecl(decl, target)) {
                return true
            }
        }
        return false
    }

    private func ReplaceCommonDependenciesWithSpecific(dependencies: ArrayList<AstDecl>): Unit {
        var idx: Int64 = 0
        while (idx < dependencies.size) {
            if (let Some(specific) <- dependencies[idx].specificImplementation) {
                dependencies[idx] = specific
            }
            idx++
        }
    }

    private func SaveCJMPDependencies(decl: AstDecl, dependencies: ArrayList<AstDecl>): Unit {
        for (dependency in dependencies) {
            decl.dependencies.add(dependency)
        }
    }

    private func RestoreCJMPDependencies(decl: AstDecl, dependencies: ArrayList<AstDecl>): Unit {
        for (dependencyOpt in decl.dependencies) {
            if (let Some(dependency) <- dependencyOpt) {
                dependencies.add(dependency)
                if (let Some(specific) <- dependency.specificImplementation) {
                    dependencies.add(specific)
                }
            }
        }
    }

    private func MergingSpecific(): Bool {
        return opts.IsCompilingCJMPSpecific()
    }

    func OutputCHIR(): Bool {
        return opts.outputMode == OutputMode.CHIR
    }

    private func AddDependency(dep: AstDecl, dependencies: ArrayList<AstDecl>, dependencySet: ArenaInitDeclSet,
        candidateSet: ArenaInitDeclSet, globalVarSet: ArenaInitDeclSet,
        patternOwnerMap: ArenaInitDeclOwnerMap): Unit {
        if (let Some(varDecl) <- (dep as AstVarDecl)) {
            if (varDecl.TestAttr(AstAttribute.STATIC) && varDecl.initializer.isNone()) {
                if (let Some(outerDecl) <- varDecl.outerDecl) {
                    if (let Some(info) <- staticInitFuncInfoMap.Get(outerDecl)) {
                        let staticInitVar = info.staticInitVar ??
                            throw IllegalStateException("faithful GlobalDeclAnalysis missing static init var")
                        AddDependencyImpl(staticInitVar, dependencies, dependencySet)
                        return
                    }
                }
            }
        }
        let resolvedDep = ResolveVarWithPatternDependency(dep, globalVarSet, patternOwnerMap)
        if (!IsFuncOrVarCandidate(resolvedDep, candidateSet)) {
            return
        }
        AddDependencyImpl(resolvedDep, dependencies, dependencySet)
    }

    private func AddDependencyImpl(depDecl: AstDecl, dependencies: ArrayList<AstDecl>,
        dependencySet: ArenaInitDeclSet): Unit {
        if (dependencySet.Add(depDecl)) {
            dependencies.add(depDecl)
        }
    }

    private func ResolveVarWithPatternDependency(dep: AstDecl, globalVarSet: ArenaInitDeclSet,
        patternOwnerMap: ArenaInitDeclOwnerMap): AstDecl {
        if (globalVarSet.Contains(dep)) {
            return dep
        }
        if ((dep as AstVarDecl).isSome()) {
            if (let Some(owner) <- patternOwnerMap.Get(dep)) {
                return owner
            }
        }
        return dep
    }

    private func IsFuncOrVarCandidate(decl: AstDecl, candidateSet: ArenaInitDeclSet): Bool {
        if (IsExternalForeign(decl) || decl.TestAnyAttr(AstAttribute.INTRINSIC, AstAttribute.ENUM_CONSTRUCTOR)) {
            return false
        }
        if (decl.TestAttr(AstAttribute.IMPORTED) && !decl.TestAttr(AstAttribute.SRC_IMPORTED)) {
            return false
        }
        return candidateSet.Contains(decl)
    }

    protected func IsSrcCodeImportedGlobalDecl(decl: AstDecl): Bool {
        return IsSrcImportedDecl(decl) && !IsLocalVarDecl(decl)
    }

    private func IsSymbolImportedDecl(decl: AstDecl): Bool {
        return decl.TestAttr(AstAttribute.IMPORTED) && !IsSrcImportedDecl(decl)
    }

    private func IsIndirectImport(decl: AstDecl): Bool {
        return !decl.fullPackageName.isEmpty() && !inlinePackages.contains(decl.fullPackageName)
    }

    private func IsInlineTypeAvailable(ty: AstTy, visited: HashSet<Int64>): Bool {
        if (!visited.add(ty.objectId)) { return true }
        if (let Some(unionTy) <- (ty as UnionTy)) {
            for (part in unionTy.tys where !IsInlineTypeAvailable(part, visited)) { return false }
        }
        if (let Some(intersection) <- (ty as IntersectionTy)) {
            for (part in intersection.tys where !IsInlineTypeAvailable(part, visited)) { return false }
        }
        for (i in 0..ty.TypeArgCount()) {
            if (!IsInlineTypeAvailable(ty.TypeArgAt(i), visited)) { return false }
        }
        if (let Some(alias) <- (ty as TypeAliasTy) && (let Some(aliasDecl) <- alias.declPtr) &&
            (let Some(underlying) <- (aliasDecl.typeNode?.GetTy() ?? None)) &&
            !IsInlineTypeAvailable(underlying, visited)) { return false }
        let decl = AstTy.GetDeclPtrOfTy(ty) ?? return true
        // This package emits its own TypeInfo, whatever its fields and ancestors use.
        if (!currentPackageName.isEmpty() && decl.fullPackageName == currentPackageName) { return true }
        if (IsIndirectImport(decl)) { return false }
        if (ty.TypeArgCount() == 0) { return true }

        // Generic TypeInfo includes inherited fields even across non-generic bases.
        if (!AreInlineFieldsAvailable(decl, visited)) { return false }
        if (let Some(cls) <- (ty as ClassTy)) {
            let ancestors = HashSet<Int64>()
            var cur = cls.GetSuperClassTy()
            while (let Some(parent) <- cur) {
                if (!ancestors.add(parent.objectId)) { break }
                if (!IsInlineTypeAvailable(parent, visited)) { return false }
                if (let Some(base) <- AstTy.GetDeclPtrOfTy(parent) &&
                    !AreInlineFieldsAvailable(base, visited)) { return false }
                cur = parent.GetSuperClassTy()
            }
        }
        if (let Some(enumDecl) <- (decl as AstEnumDecl)) {
            for (ctor in enumDecl.constructors) {
                if (let Some(sig) <- ctor.GetTy().flatMap({ t => t as FuncTy })) {
                    for (payload in sig.paramTys where !IsInlineTypeAvailable(payload, visited)) { return false }
                }
            }
        }
        return true
    }

    private func AreInlineFieldsAvailable(decl: AstDecl, visited: HashSet<Int64>): Bool {
        for (member in decl.GetMemberDecls()) {
            if (let Some(field) <- (member as AstVarDecl) && !field.TestAttr(AstAttribute.STATIC) &&
                (let Some(fieldTy) <- field.GetTy()) && !IsInlineTypeAvailable(fieldTy, visited)) { return false }
        }
        return true
    }

    private func AreInlineSupertypesAvailable(owner: InheritableDecl, visited: HashSet<Int64>,
        seen: HashSet<Int64>): Bool {
        if (!seen.add(owner.objectId)) { return true }
        // Check each instantiated superclass and interface before following its declaration.
        for (node in owner.inheritedTypes) {
            let ty = node.GetTy() ?? continue
            if (!IsInlineTypeAvailable(ty, visited)) { return false }
            if (let Some(parent) <- AstTy.GetInheritableDeclPtrOfTy(ty) &&
                !AreInlineSupertypesAvailable(parent, visited, seen)) { return false }
        }
        return true
    }

    private func IsInlineOwnerAvailable(decl: AstDecl, visited: HashSet<Int64>): Bool {
        if (IsIndirectImport(decl)) { return false }
        let owner = decl.outerDecl ?? return true
        if (IsIndirectImport(owner)) { return false }
        if (let Some(ext) <- (owner as AstExtendDecl) && (let Some(base) <- ext.extendedType) &&
            (let Some(ty) <- base.GetTy()) && !IsInlineTypeAvailable(ty, visited)) { return false }
        return true
    }

    private func IsInlineTargetAvailable(target: AstDecl, visited: HashSet<Int64>): Bool {
        if (!IsInlineOwnerAvailable(target, visited)) { return false }
        let fn = (target as AstFuncDecl) ?? return true
        if (!TranslatorAST.FuncDeclIsOpen(fn) && !fn.TestAttr(AstAttribute.OVERRIDE)) { return true }
        // Dispatch uses the introducing type, which can live outside the override's package.
        if (let Some(owner) <- fn.outerDecl.flatMap({ d => d as InheritableDecl }) &&
            !AreInlineSupertypesAvailable(owner, visited, HashSet<Int64>())) { return false }
        if (let Some(manager) <- monoTypeManager && (let Some(owner) <- fn.outerDecl) &&
            (let Some(base) <- owner.GetTy())) {
            let seed = fn.genericDecl.flatMap({ d => d as AstFuncDecl }) ?? fn
            for (root in OverrideFunctionResolver(manager).GetTopOverriddenFuncs(base, seed)) {
                if (!IsInlineOwnerAvailable(root, visited)) { return false }
            }
        } else if (let Some(resolve) <- overrideSrcFuncResolver && (let Some(root) <- resolve(fn))) {
            return IsInlineOwnerAvailable(root, visited)
        }
        return true
    }

    // A template can satisfy the link boundary while its type arguments do not: lowering
    // Array<Item> here references Item's TypeInfo even if only the provider imports Item.
    private func CanImportMonoItem(item: MonoItem, decl: AstFuncDecl): Bool {
        if (!CanImportInlineBody(decl)) { return false }
        let visited = HashSet<Int64>()
        var current = Some(item)
        while (let Some(instance) <- current) {
            if (!IsInlineTypeAvailable(instance.instTy, visited)) { return false }
            for (i in 0..instance.subst.entries.size) {
                if (!IsInlineTypeAvailable(instance.subst.entries.ValueAt(i), visited)) { return false }
            }
            current = instance.ownerMono
        }
        return true
    }

    private func CanImportInlineBody(fn: AstFuncDecl): Bool {
        if (let Some(allowed) <- inlineBodyCache.get(fn.objectId)) { return allowed }
        // Cache only the root result. A recursive callee can reach unchecked dependencies through its caller.
        let allowed = CheckInlineDependencies(fn, HashSet<Int64>())
        inlineBodyCache[fn.objectId] = allowed
        return allowed
    }

    private func CheckInlineDependencies(fn: AstFuncDecl, visitedDecls: HashSet<Int64>): Bool {
        if (!visitedDecls.add(fn.objectId)) { return true }
        if (!inlinePackages.contains(fn.fullPackageName)) { return false }
        let body = fn.funcBody ?? return false
        if (body.body.isNone()) { return false }
        let visited = HashSet<Int64>()
        if (!IsInlineTargetAvailable(fn, visited)) { return false }
        let walker = AstWalker(body, localVisits: true, visitPre: { node: AstNode =>
            if (let Some(target) <- node.GetTarget() && !IsInlineTargetAvailable(target, visited)) {
                return AstVisitAction.STOP_NOW
            }
            if (let Some(call) <- (node as AstCallExpr) && (let Some(callee) <- call.resolvedFunction)) {
                if (!IsInlineTargetAvailable(callee, visited)) { return AstVisitAction.STOP_NOW }
                // Const wrappers must also be evaluation-only when a callee needs a temporary instance.
                if (fn.IsConst() && callee.IsConst() && callee.TestAttr(AstAttribute.IMPORTED) &&
                    !(inlineBodyCache.get(callee.objectId) ?? CheckInlineDependencies(callee, visitedDecls))) {
                    return AstVisitAction.STOP_NOW
                }
            }
            if (let Some(ty) <- node.GetTy() && !IsInlineTypeAvailable(ty, visited)) { return AstVisitAction.STOP_NOW }
            if (let Some(ref) <- (node as NameReferenceExpr) && let Some(args) <- ref.GetInstantiationTypesOrNone()) {
                for (arg in args) {
                    if (!IsInlineTypeAvailable(arg, visited)) { return AstVisitAction.STOP_NOW }
                }
            }
            AstVisitAction.WALK_CHILDREN
        })
        if (walker.Walk().isStopNow()) { return false }
        // Constructor lowering inserts field initializers and conversions to the declared types.
        if (IsInstanceConstructor(fn) && (let Some(owner) <- fn.outerDecl)) {
            for (member in owner.GetMemberDecls()) {
                if (let Some(field) <- (member as AstVarDecl) && !field.TestAttr(AstAttribute.STATIC) &&
                    field.initializer.isSome() && walker.WalkNode(field).isStopNow()) { return false }
            }
        }
        return true
    }

    // Const evaluation needs the body even when runtime callers must use the provider's symbol.
    protected func NeedsImportedFunctionBody(decl: AstDecl): Bool {
        return (decl.TestAttr(AstAttribute.IMPORTED) && decl.IsConst()) || IsSrcCodeImportedGlobalDecl(decl)
    }

    private func IsSrcImportedDecl(decl: AstDecl): Bool {
        if (!decl.TestAttr(AstAttribute.IMPORTED)) {
            return false
        }
        if (let Some(fn) <- (decl as AstFuncDecl)) {
            // Properties, generic owners and default parameters can bring in signatures
            // whose bodies Sema never visited. Only marked imports have their body
            // dependencies collected and mangled. Const evaluation still needs source.
            return (decl.IsConst() || (chirOptOverO2 && fn.isUsedImports && (fn.isFrozen || fn.isInline))) &&
                !fn.TestAttr(AstAttribute.ABSTRACT) && CanImportInlineBody(fn)
        }
        if (decl.IsConst()) { return true }
        if (let Some(varDecl) <- (decl as AstVarDecl)) {
            if (varDecl.TestAttr(AstAttribute.STATIC)) {
                if (let Some(outer) <- varDecl.outerDecl) {
                    if (outer.IsNominalDecl()) {
                        for (member in outer.GetMemberDecls()) {
                            if (member.TestAttr(AstAttribute.CONSTRUCTOR) && member.TestAttr(AstAttribute.STATIC) &&
                                IsSrcCodeImportedGlobalDecl(member)) {
                                return true
                            }
                        }
                    }
                }
            }
        }
        return false
    }

    private func IsLocalVarDecl(decl: AstDecl): Bool {
        return decl.astKind == ASTKind.VAR_DECL && !decl.TestAttr(AstAttribute.STATIC) &&
            !decl.TestAttr(AstAttribute.GLOBAL)
    }

    private func CreatePackageInit(nodeInitOrder!: ArrayList<ArenaInitFileVars>, suffix!: String): Unit {
        let literal = suffix == "_literal"
        let existing = if (literal) { arena.literalInit } else { arena.initFunc }
        let packageInit = if (existing == ARENA_INVALID_ID) { GeneratePackageInitBase(suffix) } else { existing }
        var row = types.ReadFunction(packageInit)
        row.attrBits |= ArenaAttr(Attribute.PUBLIC)
        types.SetFunction(packageInit, row)
        if (literal) { types.SetPackageInitFuncIds(arena.initFunc, packageInit) }
        else { types.SetPackageInitFuncIds(packageInit, arena.literalInit) }
        let imports = if (existing != ARENA_INVALID_ID) {
            let fn = GetImportsInitFunc(suffix)
            fn
        } else {
            let fn = CreateImportsInitFunc(suffix)
            AddInitStep(packageInit, { trans => trans.CallInitializer(fn) })
            fn
        }
        UpdateImportsInit(imports, suffix)
        if (!literal) {
            if (existing == ARENA_INVALID_ID) { AddInitStep(packageInit, { trans => trans.Preinitialize() }) }
            AddInitStep(packageInit, { trans => trans.InsertAnnotationInitializers(initFuncsForAnnoFactory) })
        }
        for (fileVars in nodeInitOrder) {
            if (suffix == "_literal") {
                if (fileVars.vars.isEmpty()) {
                    continue
                }
                if (IsImportedInitEntry(fileVars)) {
                    TranslateImportedFileLiteralInitializer(fileVars, packageInit)
                    continue
                }
                if (IsSymbolImportedDecl(fileVars.vars[0])) {
                    continue
                }
                if (let Some(fileLiteralInit) <- TranslateFileLiteralInitializer(fileVars)) {
                    AddInitStep(packageInit, { trans => trans.CallInitializer(fileLiteralInit) })
                }
            } else if (!fileVars.vars.isEmpty() || kind == IncreKind.INCR) {
                if (IsImportedInitEntry(fileVars) || FileOwnerPackageName(fileVars.file) != arena.name) {
                    // The imported package runs its file initializers through importsInit.
                    TranslateImportedFileConstInitializers(fileVars, packageInit)
                    continue
                }
                if (let Some(fileInit) <- TranslateFileInitializer(fileVars)) {
                    AddInitStep(packageInit, { trans => trans.CallInitializer(fileInit) })
                }
            }
        }
    }

    private func AddInitStep(fn: FuncId, step: (Translator) -> Unit): Unit {
        if (!initializerSteps.contains(fn)) {
            initializerSteps[fn] = ArrayList<(Translator) -> Unit>()
            initializerOrder.add(fn)
        }
        initializerSteps[fn].add(step)
    }

    private func GeneratePackageInitBase(suffix: String): FuncId {
        let name = PackageInitFuncName(arena.name, suffix)
        let fn = CreateInitShell(name, name, "", arena.name, BasicLinkage.EXTERNAL, INVALID_LOCATION, false)
        let flag = CreatePackageInitOnceFlag(if (suffix.isEmpty()) { "$has_applied_pkg_init_func" }
            else { "has_invoked_pkg_init_literal" })
        AddInitStep(fn, { trans => trans.GuardPackageInitializer(flag) })
        return fn
    }

    private func CreatePackageInitOnceFlag(name: String): GlobalId {
        if (let Some(existing) <- globalNames.get(GLOBAL_VALUE_PREFIX + name)) {
            return existing
        }
        let boolTy = types.GetBoolTy()
        let initFlag = this.DeclareGlobal(types.GetRefTy(boolTy), name,
            srcCodeIdentifier: name, rawMangledName: "", packageName: arena.name)
        var row = types.ReadGlobal(initFlag)
        row.attrBits = ArenaAttr(Attribute.NO_REFLECT_INFO) | ArenaAttr(Attribute.COMPILER_ADD) |
            ArenaAttr(Attribute.INITIALIZER) | ArenaAttr(Attribute.NO_DEBUG_INFO)
        row.linkage = UInt8(BasicLinkageIndex(BasicLinkage.INTERNAL))
        row.initializerKind = 1
        row.initializer = types.InternBoolConstant(boolTy, false)
        types.SetGlobal(initFlag, row)
        return initFlag
    }

    private func CreateImportsInitFunc(suffix: String): FuncId {
        let name = PackageInitFuncName(arena.name, suffix + "_importsInit")
        let importsInit = CreateInitShell(name, name, "", arena.name, BasicLinkage.INTERNAL, INVALID_LOCATION, false)
        AddInitStep(importsInit, { trans => trans.MarkInitializerBlock() })
        if (suffix == "_literal") {
            arena.literalImportsInitFunc = importsInit
        } else {
            arena.importsInitFunc = importsInit
        }
        return importsInit
    }

    private func GetImportsInitFunc(suffix: String): FuncId {
        let initializerName = PackageInitFuncName(arena.name, suffix + "_importsInit")
        let fn = functionNames.get(GLOBAL_VALUE_PREFIX + initializerName) ??
            throw IllegalStateException("faithful AST2CHIR missing imports init func: " + initializerName)
        if (suffix == "_literal") {
            arena.literalImportsInitFunc = fn
        } else {
            arena.importsInitFunc = fn
        }
        return fn
    }

    private func UpdateImportsInit(importsInitFunc: FuncId, suffix: String): Unit {
        for (importedPackage in DirectImportedPackages()) {
            if (importedPackage.isMacroPackage) {
                continue
            }
            let pkgName = importedPackage.fullPackageName
            let initFuncName = PackageInitFuncName(pkgName, suffix)
            if (let Some(existing) <- functionNames.get(GLOBAL_VALUE_PREFIX + initFuncName)) {
                if (HasFunctionAttr(types.ReadFunction(existing), Attribute.DESERIALIZED) ||
                    HasFunctionAttr(types.ReadFunction(existing), Attribute.PREVIOUSLY_DESERIALIZED)) {
                    if (suffix != "_literal" && !arena.dependentInitPackages.any({ e => e[0] == pkgName })) {
                        arena.dependentInitPackages.add((pkgName, existing))
                    }
                    continue
                }
            }
            let initFuncTy = types.GetFuncTy([], types.GetUnitTy())
            let fn = this.DeclareFunction(initFuncTy, initFuncName,
                srcCodeIdentifier: initFuncName, rawMangledName: "", packageName: pkgName)
            var row = types.ReadFunction(fn)
            row.attrBits = ArenaAttr(Attribute.IMPORTED) | ArenaAttr(Attribute.INITIALIZER) | ArenaAttr(Attribute.PUBLIC)
            row.kind = UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))
            types.SetFunction(fn, row)
            if (suffix != "_literal" && !arena.dependentInitPackages.any({ e => e[0] == pkgName })) {
                arena.dependentInitPackages.add((pkgName, fn))
            }
            AddInitStep(importsInitFunc, { trans => trans.CallInitializer(fn) })
        }
    }

    private func TryGetFileInitializer(file: AstFile, suffix: String): Option<FuncId> {
        let initializerName = GetFileInitFuncName(file, suffix)
        return functionNames.get(GLOBAL_VALUE_PREFIX + initializerName)
    }

    private func RemoveInitializerForVarDecl(varDecl: AstVarDecl, fileInit: FuncId): Unit {
        let declInitName = GLOBAL_VALUE_PREFIX + GlobalVarInitFuncName(varDecl)
        if (let Some(fn) <- functionNames.get(declInitName)) {
            AddInitStep(fileInit, { trans => trans.RemoveInitializerCall(fn) })
        }
    }

    private func RemoveCommonInitializersReplacedWithSpecific(fileInit: FuncId,
        decls: ArrayList<AstDecl>): Unit {
        for (decl in decls) {
            if (decl.IsCommonMatchedWithSpecific()) {
                RemoveInitializerForVarDecl(RequireVarDecl(decl), fileInit)
            }
        }
    }

    private func TranslateFileInitializer(fileVars: ArenaInitFileVars): Option<FuncId> {
        if (IsImportedInitEntry(fileVars) || FileOwnerPackageName(fileVars.file) != arena.name) {
            return None
        }
        if (let Some(fileInit) <- TryGetFileInitializer(fileVars.file, "")) {
            CJC_ASSERT(HasFunctionAttr(types.ReadFunction(fileInit), Attribute.INITIALIZER))
            RemoveCommonInitializersReplacedWithSpecific(fileInit, fileVars.vars)
            return fileInit
        }
        let initFuncs = ArrayList<FuncId>()
        for (decl in fileVars.vars) {
            if (let Some(varDecl) <- (decl as AstVarDecl)) {
                if (let Some(initFunc) <- TranslateSingleInitializer(varDecl)) {
                    this.SetFunctionFeatures(initFunc, fileVars.file.GetFeatures())
                    initFuncs.add(initFunc)
                }
            } else if (let Some(varWithPattern) <- (decl as AstVarWithPatternDecl)) {
                if (let Some(initFunc) <- TranslateVarWithPatternInitializer(varWithPattern)) {
                    this.SetFunctionFeatures(initFunc, fileVars.file.GetFeatures())
                    initFuncs.add(initFunc)
                }
            }
        }
        let trans = CreateNominalTranslator()
        let fileInit = CreateInitShell(GetFileInitFuncName(fileVars.file, ""),
            GetFileInitFuncName(fileVars.file, ""), "", FileOwnerPackageName(fileVars.file), BasicLinkage.INTERNAL,
            trans.TranslateFileLocation(fileVars.file.begin.fileID), false)
        AddInitStep(fileInit, { body => for (fn in initFuncs) { body.CallInitializer(fn) } })
        if (initFuncs.isEmpty()) {
            var row = types.ReadFunction(fileInit)
            row.attrBits &= UInt64.Max ^ ArenaAttr(Attribute.NO_INLINE)
            types.SetFunction(fileInit, row)
        }
        return fileInit
    }

    private func IsImportedInitEntry(fileVars: ArenaInitFileVars): Bool {
        if (fileVars.vars.isEmpty()) {
            return false
        }
        return fileVars.vars[0].TestAttr(AstAttribute.IMPORTED)
    }

    private func TranslateImportedFileConstInitializers(fileVars: ArenaInitFileVars, packageInit: FuncId): Unit {
        // Dependency sorting can place a consumer's local consts in an imported file entry.
        for (decl in fileVars.vars) {
            if (let Some(varDecl) <- (decl as AstVarDecl) && varDecl.IsConst() && NeedInitGlobalVarByInitFunc(varDecl)) {
                if (let Some(initFunc) <- TranslateSingleInitializer(varDecl)) {
                    this.SetFunctionFeatures(initFunc, (varDecl.curFile ?? fileVars.file).GetFeatures())
                    if (!varDecl.TestAttr(AstAttribute.IMPORTED)) {
                        AddInitStep(packageInit, { trans => trans.CallInitializer(initFunc) })
                    }
                }
            }
        }
    }

    private func TranslateImportedFileLiteralInitializer(fileVars: ArenaInitFileVars, fn: FuncId): Unit {
        for (decl in fileVars.vars) {
            if (let Some(varDecl) <- (decl as AstVarDecl)) {
                if (varDecl.IsCommonOrSpecific()) {
                    continue
                }
                if (NeedVarLiteralInitFunc(varDecl)) {
                    StoreLiteralInitializer(varDecl, fn)
                }
            }
        }
    }

    private func StoreLiteralInitializer(varDecl: AstVarDecl, fn: FuncId): Unit {
        let litExpr = (RequireExpr(varDecl.initializer, "literal global initializer") as AstLitConstExpr) ??
            throw IllegalStateException("faithful AST2CHIR literal global initializer expected LitConstExpr")
        let globalVar = RequireGlobalVar(globalCache.Get(varDecl))
        let ty = chirType.TranslateType(varDecl)
        let literal = TranslateLiteralValue(litExpr, ty)
        AddInitStep(fn, { trans => trans.StoreLiteral(globalVar, ty, literal) })
    }

    private func TranslateFileLiteralInitializer(fileVars: ArenaInitFileVars): Option<FuncId> {
        let varsToGenInit = ArrayList<AstVarDecl>()
        for (decl in fileVars.vars) {
            if (let Some(varDecl) <- (decl as AstVarDecl)) {
                if (NeedVarLiteralInitFunc(varDecl)) {
                    varsToGenInit.add(varDecl)
                }
            }
        }
        if (varsToGenInit.isEmpty()) {
            return None
        }
        let trans = CreateNominalTranslator()
        let fileInit = CreateInitShell(GetFileInitFuncName(fileVars.file, "_literal"),
            GetFileInitFuncName(fileVars.file, "_literal"), "", FileOwnerPackageName(fileVars.file),
            BasicLinkage.INTERNAL, trans.TranslateFileLocation(fileVars.file.begin.fileID), false)
        var row = types.ReadFunction(fileInit)
        row.attrBits &= UInt64.Max ^ ArenaAttr(Attribute.NO_INLINE)
        types.SetFunction(fileInit, row)
        this.SetFunctionLocation(fileInit, INVALID_LOCATION)
        for (varDecl in varsToGenInit) { StoreLiteralInitializer(varDecl, fileInit) }
        return fileInit
    }

    private func TranslateSingleInitializer(varDecl: AstVarDecl): Option<FuncId> {
        if (!CanInitBeGenerated(varDecl)) {
            return None
        }
        if (varDecl.specificImplementation.isSome()) {
            return None
        }
        if (let Some(initFunc) <- functionNames.get(GLOBAL_VALUE_PREFIX + GlobalVarInitFuncName(varDecl))) {
            if (!varDecl.TestAttr(AstAttribute.SPECIFIC)) {
                return initFunc
            }
        }
        if (!NeedInitGlobalVarByInitFunc(varDecl)) {
            SetLiteralInitializer(varDecl)
            return None
        }
        if (IsIncrementalNoChange(varDecl) && !IsSrcCodeImportedGlobalDecl(varDecl)) {
            if (varDecl.identifier.Val() == STATIC_INIT_VAR) {
                return TranslateInitializerToFunction(varDecl, suffix: "")
            }
            return TranslateIncrementalNoChangeVar(varDecl)
        }
        return TranslateInitializerToFunction(varDecl, suffix: "")
    }

    private func CanInitBeGenerated(varDecl: AstVarDecl): Bool {
        return varDecl.initializer.isSome()
    }

    private func IsIncrementalNoChange(varDecl: AstVarDecl): Bool {
        return kind == IncreKind.INCR && !WillCompile(varDecl)
    }

    private func TranslateIncrementalNoChangeVar(varDecl: AstVarDecl): FuncId {
        let funcTy = types.GetFuncTy([], types.GetUnitTy())
        let initFn = this.DeclareFunction(funcTy, GlobalVarInitFuncName(varDecl),
            srcCodeIdentifier: "gv$_" + varDecl.identifier.Val(), rawMangledName: declarations.EffectiveRawMangledName(varDecl),
            packageName: declarations.EffectivePackageName(varDecl))
        var row = types.ReadFunction(initFn)
        row.kind = UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))
        row.attrBits = ArenaAttr(Attribute.IMPORTED)
        row.linkage = UInt8(BasicLinkageIndex(BasicLinkage.INTERNAL))
        if (varDecl.IsConst()) { row.attrBits |= ArenaAttr(Attribute.CONST) }
        types.SetFunction(initFn, row)
        return initFn
    }

    private func SetLiteralInitializer(varDecl: AstVarDecl): Unit {
        let _ = NeedVarLiteralInitFunc(varDecl)
    }

    private func NeedVarLiteralInitFunc(varDecl: AstVarDecl): Bool {
        if (varDecl.initializer.isNone() || NeedInitGlobalVarByInitFunc(varDecl)) {
            return false
        }
        if (varDecl.TestAttr(AstAttribute.COMMON) && varDecl.specificImplementation.isSome()) {
            return false
        }
        if (IsIncrementalNoChange(varDecl)) {
            return false
        }
        let litExpr = (RequireExpr(varDecl.initializer, "literal global initializer") as AstLitConstExpr) ??
            throw IllegalStateException("faithful AST2CHIR literal global initializer expected LitConstExpr")
        let globalVar = RequireGlobalVar(globalCache.Get(varDecl))
        this.SetGlobalInit(globalVar, TranslateLiteralValue(litExpr, chirType.TranslateType(RequireAstTy(litExpr))), constant: true)
        if (!varDecl.isVar) {
            return false
        }
        return true
    }

    private func TranslateVarWithPatternInitializer(decl: AstVarWithPatternDecl): Option<FuncId> {
        if (decl.initializer.isNone()) {
            return None
        }
        let pattern = RequirePattern(decl.irrefutablePattern, "global var-with-pattern pattern")
        if ((pattern as AstTuplePattern).isSome() || (pattern as AstEnumPattern).isSome() ||
            (pattern as AstWildcardPattern).isSome()) {
            return Some(CreateGlobalVarWithPatternInitFunc(decl))
        }
        throw IllegalArgumentException(
            "faithful AST2CHIR unsupported global var-with-pattern: ${ASTKindName(pattern.astKind)}")
    }

    private func TranslateInitializerToFunction(varDecl: AstVarDecl, suffix!: String): FuncId {
        let trans = CreateNominalTranslator()
        let loc = trans.TranslateLocation(varDecl)
        let name = GlobalVarInitFuncName(varDecl)
        let sourceName = "gv$_" + varDecl.identifier.Val() + suffix
        let rawName = declarations.EffectiveRawMangledName(varDecl)
        let pkgName = declarations.EffectivePackageName(varDecl)
        let initFn = CreateInitShell(name, sourceName, rawName, pkgName, BasicLinkage.INTERNAL, loc, varDecl.IsConst())
        if (varDecl.IsConst()) {
            if (suffix != "$literal") {
                initFuncsForConstVar.add(initFn)
            }
        }
        let globalVar = RequireGlobalVar(globalCache.Get(varDecl))
        if (suffix != "$literal") {
            this.SetGlobalInit(globalVar, initFn)
        }
        initializerBodies.add((varDecl, initFn))
        return initFn
    }

    private func CreateInitShell(name: String, sourceName: String, rawName: String, pkgName: String,
        linkage: BasicLinkage, loc: DebugLocation, isConst: Bool): FuncId {
        let cached = deserializedFuncs.get(GLOBAL_VALUE_PREFIX + name)
        let fn = cached ?? this.DeclareFunction(types.GetFuncTy([], types.GetUnitTy()), name,
            srcCodeIdentifier: sourceName, rawMangledName: rawName, packageName: pkgName)
        var row = types.ReadFunction(fn)
        if (cached.isSome()) {
            DiscardCommonBody(fn)
        } else {
            row.kind = UInt8(FuncKindIndex(FuncKind.GLOBALVAR_INIT))
            row.attrBits = ArenaAttr(Attribute.NO_REFLECT_INFO) | ArenaAttr(Attribute.NO_INLINE) |
                ArenaAttr(Attribute.COMPILER_ADD) | ArenaAttr(Attribute.INITIALIZER)
            if (isConst) { row.attrBits |= ArenaAttr(Attribute.CONST) }
        }
        row.defined = true
        row.linkage = UInt8(BasicLinkageIndex(linkage))
        types.SetFunction(fn, row)
        this.SetFunctionLocation(fn, loc)
        return fn
    }

    private func CreateGlobalVarWithPatternInitFunc(decl: AstVarWithPatternDecl): FuncId {
        let trans = CreateNominalTranslator()
        let initFn = CreateInitShell(GlobalVarWithPatternInitFuncName(decl),
            GlobalVarWithPatternInitSrcName(decl), declarations.EffectiveRawMangledName(decl), declarations.EffectivePackageName(decl),
            BasicLinkage.INTERNAL, trans.TranslateLocation(decl), decl.IsConst())
        if (decl.IsConst()) {
            initFuncsForConstVar.add(initFn)
        }
        let varDecls = ArrayList<AstVarDecl>()
        declarations.FlattenGlobalVarWithPatternDecl(RequirePattern(decl.irrefutablePattern, "global var-with-pattern pattern"),
            varDecls)
        for (varDecl in varDecls) {
            this.SetGlobalInit(RequireGlobalVar(globalCache.Get(varDecl)), initFn)
        }
        initializerBodies.add((decl, initFn))
        return initFn
    }

    private func NeedInitGlobalVarByInitFunc(varDecl: AstVarDecl): Bool {
        if (let None <- varDecl.initializer) {
            return false
        }
        if (varDecl.IsCommonOrSpecific()) {
            return true
        }
        let initExpr = RequireExpr(varDecl.initializer, "global variable initializer")
        if (IsSimpleLiteralValue(initExpr)) {
            if (let Some(litExpr) <- (Translator.GetDesugaredExpr(initExpr) as AstLitConstExpr)) {
                let declTy = chirType.TranslateType(varDecl)
                let initTy = chirType.TranslateType(initExpr)
                return !ArenaOptSameType(types, declTy, initTy)
            }
        }
        return true
    }

    private func IsSimpleLiteralValue(node: AstExpr): Bool {
        let realNode = Translator.GetDesugaredExpr(node)
        if (realNode.astKind != ASTKind.LIT_CONST_EXPR) {
            return false
        }
        let realExpr = (realNode as AstExpr) ??
            throw IllegalStateException("faithful AST2CHIR simple literal expected expr")
        let realTy = RequireAstTy(realExpr)
        return match (realTy.kind) {
            case AstTypeKind.TYPE_FLOAT16 | AstTypeKind.TYPE_FLOAT64 | AstTypeKind.TYPE_IDEAL_FLOAT |
                AstTypeKind.TYPE_FLOAT32 | AstTypeKind.TYPE_UINT8 | AstTypeKind.TYPE_UINT16 |
                AstTypeKind.TYPE_UINT32 | AstTypeKind.TYPE_UINT64 | AstTypeKind.TYPE_UINT_NATIVE |
                AstTypeKind.TYPE_INT8 | AstTypeKind.TYPE_INT16 | AstTypeKind.TYPE_INT32 |
                AstTypeKind.TYPE_INT64 | AstTypeKind.TYPE_INT_NATIVE | AstTypeKind.TYPE_IDEAL_INT |
                AstTypeKind.TYPE_RUNE | AstTypeKind.TYPE_BOOLEAN => true
            case AstTypeKind.TYPE_STRUCT => RequireAstTy(node).IsString()
            case _ => false
        }
    }

    private func TranslateLiteralValue(expr: AstLitConstExpr, ty: ChirTypeId): ConstId {
        let kind = RequireAstTy(expr).kind
        return match (kind) {
            case AstTypeKind.TYPE_FLOAT16 | AstTypeKind.TYPE_FLOAT64 | AstTypeKind.TYPE_IDEAL_FLOAT =>
                types.InternFloatConstant(ty, expr.constNumValue.asFloat.value)
            case AstTypeKind.TYPE_FLOAT32 =>
                let stringVal = expr.stringValue.replace("_", "")
                var value = 0.0
                try (cStringVal = unsafe { LibC.mallocCString(stringVal) }.asResource()) {
                    value = unsafe { CJSelfhostStrtoldToFloat32(cStringVal.value) }
                }
                types.InternFloatConstant(ty, value)
            case AstTypeKind.TYPE_UINT8 | AstTypeKind.TYPE_UINT16 | AstTypeKind.TYPE_UINT32 |
                AstTypeKind.TYPE_UINT64 | AstTypeKind.TYPE_UINT_NATIVE =>
                types.InternUIntConstant(ty, expr.constNumValue.asInt.Uint64())
            case AstTypeKind.TYPE_INT8 | AstTypeKind.TYPE_INT16 | AstTypeKind.TYPE_INT32 |
                AstTypeKind.TYPE_INT64 | AstTypeKind.TYPE_INT_NATIVE | AstTypeKind.TYPE_IDEAL_INT =>
                types.InternIntConstant(ty, expr.constNumValue.asInt.`Int64`())
            case AstTypeKind.TYPE_RUNE => types.InternRuneConstant(ty, Rune(expr.codepoint[0]))
            case AstTypeKind.TYPE_BOOLEAN => types.InternBoolConstant(ty, expr.stringValue == "true")
            case AstTypeKind.TYPE_STRUCT =>
                CJC_ASSERT(expr.kind == AstLitConstKind.STRING)
                types.InternStringConstant(ty, expr.stringValue)
            case AstTypeKind.TYPE_UNIT =>
                CJC_ABORT()
                types.InternUnitConstant(ty)
            case _ =>
                CJC_ABORT()
                types.InternUnitConstant(ty)
        }
    }

    private func DirectImportedPackages(): ArrayList<AstPackage> {
        return directImportedPackages
    }

    private func PackageInitFuncName(pkgName: String, suffix: String): String {
        let specialName = if (suffix == "_literal") {
            ARENA_SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION
        } else if (suffix == "_importsInit") {
            ARENA_SPECIAL_NAME_FOR_IMPORTS_INIT_FUNCTION
        } else if (suffix == "_literal_importsInit") {
            ARENA_SPECIAL_NAME_FOR_LITERAL_IMPORTS_INIT_FUNCTION
        } else {
            ARENA_SPECIAL_NAME_FOR_INIT_FUNCTION
        }
        return ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_GLOBAL_PACKAGE_INIT_PREFIX +
            FaithfulOptPackageName(pkgName) + specialName + ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX +
            ARENA_MANGLE_VOID_TY_SUFFIX
    }

    private func FaithfulOptPackageName(pkgName: String): String {
        if (let Some(shortName) <- FaithfulStdPackageMangle(pkgName)) {
            return shortName
        }
        return "${pkgName.size}${pkgName}"
    }

    // CHIR cannot import the mangle package here because mangle already depends on CHIR.
    private func FaithfulStdPackageMangle(pkgName: String): Option<String> {
        return match (pkgName) {
            case "std.ad" => "aa"
            case "std.sync" => "ab"
            case "std.collection" => "ac"
            case "std.deriving" => "ad"
            case "std.database" => "ae"
            case "std.net" => "af"
            case "std.chirad" => "ag"
            case "std.io" => "ah"
            case "std.convert" => "ai"
            case "std.ffi" => "aj"
            case "std.argopt" => "ak"
            case "std.objectpool" => "al"
            case "std.reflect" => "am"
            case "std.fs" => "an"
            case "std.runtime" => "ao"
            case "std.overflow" => "ap"
            case "std.unittest" => "aq"
            case "std.binary" => "ar"
            case "std.unicode" => "as"
            case "std.core" => "at"
            case "std.console" => "au"
            case "std.random" => "av"
            case "std.sort" => "aw"
            case "std.ast" => "ax"
            case "std.env" => "ay"
            case "std.process" => "ba"
            case "std.time" => "bb"
            case "std.regex" => "bc"
            case "std.posix" => "bd"
            case "std.crypto" => "be"
            case "std.ref" => "bf"
            case "std.math" => "bg"
            case "std.collection.concurrent" => "bh"
            case "std.collection.concurrent.native" => "bi"
            case "std.deriving.impl" => "bj"
            case "std.deriving.builtins" => "bk"
            case "std.deriving.api" => "bl"
            case "std.deriving.resolve" => "bm"
            case "std.database.sql" => "bn"
            case "std.net.native" => "bo"
            case "std.convert.native" => "bq"
            case "std.objectpool.native" => "bs"
            case "std.fs.native" => "bt"
            case "std.runtime.native" => "bu"
            case "std.unittest.mock" => "bv"
            case "std.unittest.testmacro" => "bw"
            case "std.unittest.prop_test" => "bx"
            case "std.unittest.common" => "by"
            case "std.unittest.native" => "ca"
            case "std.unittest.diff" => "cb"
            case "std.unittest.mock.mockmacro" => "cc"
            case "std.unittest.mock.internal" => "cd"
            case "std.core.native" => "ce"
            case "std.random.native" => "cf"
            case "std.ast.native" => "cg"
            case "std.env.native" => "ch"
            case "std.process.native" => "ci"
            case "std.time.native" => "cj"
            case "std.regex.native" => "ck"
            case "std.posix.native" => "cl"
            case "std.crypto.digest" => "cm"
            case "std.crypto.cipher" => "cn"
            case "std.math.numeric" => "co"
            case "std.math.native" => "cp"
            case "std.math.numeric.native" => "cq"
            case "std.concurrent" => "cr"
            case "std.interop.arkts" => "cs"
            case _ => None
        }
    }

    private func GetFileInitFuncName(file: AstFile, suffix: String): String {
        let specialName = if (suffix.isEmpty()) {
            ARENA_SPECIAL_NAME_FOR_INIT_FUNCTION
        } else {
            ARENA_SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION
        }
        let fileId = if (ArenaIsHashableFileName(file.fileName)) {
            ArenaHashToBase62(file.fileName)
        } else {
            ArenaFileNameWithoutExtension(file.fileName) + "$"
        }
        return ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_GLOBAL_FILE_INIT_PREFIX +
            FaithfulOptPackageName(FileOwnerPackageName(file)) + ARENA_MANGLE_FILE_ID_PREFIX + fileId +
            specialName + ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX + ARENA_MANGLE_VOID_TY_SUFFIX
    }

    private func FileOwnerPackageName(file: AstFile): String {
        if (let Some(pkg) <- file.curPackage) {
            return pkg.fullPackageName
        }
        return arena.name
    }

    private func GlobalVarInitFuncName(varDecl: AstVarDecl): String {
        return GlobalVarInitFuncNameFromMangledName(varDecl.mangledName)
    }

    private func GlobalVarWithPatternInitFuncName(decl: AstVarWithPatternDecl): String {
        return GlobalVarInitFuncNameFromMangledName(decl.mangledName)
    }

    private func GlobalVarInitFuncNameFromMangledName(mangledName: String): String {
        let prefix = ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_NESTED_PREFIX
        if (!ArenaStartsWith(mangledName, prefix) || !ArenaEndsWith(mangledName, ARENA_MANGLE_SUFFIX) ||
            mangledName.size <= prefix.size + ARENA_MANGLE_SUFFIX.size) {
            throw IllegalArgumentException("faithful AST2CHIR global var init requires nested mangled name: " +
                mangledName)
        }
        return ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_GLOBAL_VARIABLE_INIT_PREFIX +
            mangledName[prefix.size..mangledName.size - ARENA_MANGLE_SUFFIX.size] +
            ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX + ARENA_MANGLE_VOID_TY_SUFFIX
    }

    private func GlobalVarWithPatternInitSrcName(decl: AstVarWithPatternDecl): String {
        let pattern = RequirePattern(decl.irrefutablePattern, "global var-with-pattern pattern")
        if ((pattern as AstTuplePattern).isSome()) {
            return GVInitFuncNameForName("tuple_pattern", declarations.EffectivePackageName(decl)) + FlattenPatternName(pattern)
        }
        if ((pattern as AstEnumPattern).isSome()) {
            return GVInitFuncNameForName("enum_pattern", declarations.EffectivePackageName(decl)) + FlattenPatternName(pattern)
        }
        if ((pattern as AstWildcardPattern).isSome()) {
            return GVInitFuncNameForName(ARENA_GV_INIT_WILDCARD_PATTERN + pattern.begin.line.toString() + "_" +
                pattern.begin.column.toString(), declarations.EffectivePackageName(decl))
        }
        throw IllegalArgumentException(
            "faithful AST2CHIR unsupported global var-with-pattern: ${ASTKindName(pattern.astKind)}")
    }

    private func GVInitFuncNameForName(gvName: String, pkgName: String): String {
        return ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_GLOBAL_VARIABLE_INIT_PREFIX +
            FaithfulOptPackageName(pkgName) + declarations.FaithfulMangleName(gvName) + ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX +
            ARENA_MANGLE_VOID_TY_SUFFIX
    }

    private func FlattenPatternName(pattern: AstPattern): String {
        if (let Some(varPattern) <- (pattern as AstVarPattern)) {
            let varDecl = varPattern.varDecl ??
                throw IllegalStateException("faithful AST2CHIR var pattern has no VarDecl")
            return ":" + varDecl.identifier.Val()
        }
        if (let Some(tuplePattern) <- (pattern as AstTuplePattern)) {
            var out = ""
            for (subPattern in tuplePattern.patterns) {
                out += FlattenPatternName(subPattern)
            }
            return out
        }
        if (let Some(enumPattern) <- (pattern as AstEnumPattern)) {
            var out = ""
            for (subPattern in enumPattern.patterns) {
                out += FlattenPatternName(subPattern)
            }
            return out
        }
        if ((pattern as AstWildcardPattern).isSome()) {
            return ":_"
        }
        return ""
    }

    func RequireAstTy(node: AstDecl): AstTy {
        return node.GetTy() ??
            throw IllegalStateException("faithful AST2CHIR requires Sema type for decl: ${node.identifier.Val()}")
    }

    func RequireAstTy(node: AstExpr): AstTy {
        return node.GetTy() ??
            throw IllegalStateException("faithful AST2CHIR requires Sema type for expr: ${ASTKindName(node.astKind)}")
    }

    private func RequireExpr(expr: Option<AstExpr>, context: String): AstExpr {
        return expr ?? throw IllegalStateException("faithful AST2CHIR requires ${context}")
    }

    func RequirePattern(pattern: Option<AstPattern>, context: String): AstPattern {
        return pattern ?? throw IllegalStateException("faithful AST2CHIR requires ${context}")
    }

    func RequireFuncType(ty: ChirTypeId): ChirTypeId { TranslatorAST.RequireFuncType(types, ty) }

    private func RequireGlobalVar(value: ArenaDeclRef): GlobalId { value.GlobalIdOf().getOrThrow() }

    func RequireFuncDecl(decl: AstDecl): AstFuncDecl {
        return (decl as AstFuncDecl) ??
            throw IllegalArgumentException("faithful AST2CHIR expected func_decl, got ${ASTKindName(decl.astKind)}")
    }

    func RequireVarDecl(decl: AstDecl): AstVarDecl {
        return (decl as AstVarDecl) ??
            throw IllegalArgumentException("faithful AST2CHIR expected var_decl, got ${ASTKindName(decl.astKind)}")
    }

    private func RequireStructDecl(decl: AstDecl): AstStructDecl {
        return (decl as AstStructDecl) ??
            throw IllegalArgumentException("faithful AST2CHIR expected struct_decl, got ${ASTKindName(decl.astKind)}")
    }

    private func RequireClassLikeDecl(decl: AstDecl): AstClassLikeDecl {
        return (decl as AstClassLikeDecl) ??
            throw IllegalArgumentException("faithful AST2CHIR expected class_like_decl, got ${ASTKindName(decl.astKind)}")
    }

    private func RequireEnumDecl(decl: AstDecl): AstEnumDecl {
        return (decl as AstEnumDecl) ??
            throw IllegalArgumentException("faithful AST2CHIR expected enum_decl, got ${ASTKindName(decl.astKind)}")
    }

    private func RequireExtendDecl(decl: AstDecl): AstExtendDecl {
        return (decl as AstExtendDecl) ??
            throw IllegalArgumentException("faithful AST2CHIR expected extend_decl, got ${ASTKindName(decl.astKind)}")
    }


    func DeclareFunction(signature: ChirTypeId, identifier: String, srcCodeIdentifier!: String = "",
        rawMangledName!: String = "", packageName!: String = "", imported!: Bool = false): FuncId {
        var row = FuncSlot()
        row.signature = signature
        row.name = types.InternString(GLOBAL_VALUE_PREFIX + identifier)
        row.sourceName = types.InternString(srcCodeIdentifier)
        row.linkageName = types.InternString(rawMangledName)
        row.packageName = types.InternString(packageName)
        row.linkage = UInt8(BasicLinkageIndex(BasicLinkage.EXTERNAL))
        row.kind = UInt8(FuncKindIndex(FuncKind.DEFAULT))
        // An import can precede its definition. Both cache entries must refer
        // to the defining row, while two definitions keep distinct IDs.
        let symbol = if (rawMangledName.isEmpty()) { row.name } else { row.linkageName }
        let key = (UInt64(row.packageName) << 32) | UInt64(symbol)
        let aliases = importedSignatures.get(key)
        if (let Some(id) <- aliases.flatMap({ bySig => bySig.get(signature) })) {
            if (!imported && !types.ReadFunction(id).defined) {
                types.SetFunction(id, row)
                functionNames[GLOBAL_VALUE_PREFIX + identifier] = id
                return id
            }
        }
        let id = types.AddFunction(row)
        if (imported) {
            let bySig = aliases ?? HashMap<ChirTypeId, FuncId>()
            bySig[signature] = id
            importedSignatures[key] = bySig
        }
        functionNames[GLOBAL_VALUE_PREFIX + identifier] = id
        arena.wireMetadata.declarationParams[id] = []
        return id
    }

    func DeclareGlobal(ty: ChirTypeId, identifier: String, srcCodeIdentifier!: String = "",
        rawMangledName!: String = "", packageName!: String = ""): GlobalId {
        var row = GlobalSlot()
        row.typeId = ty
        row.name = types.InternString(GLOBAL_VALUE_PREFIX + identifier)
        row.sourceName = types.InternString(srcCodeIdentifier)
        row.linkageName = types.InternString(rawMangledName)
        row.packageName = types.InternString(packageName)
        row.linkage = UInt8(BasicLinkageIndex(BasicLinkage.EXTERNAL))
        let id = types.AddGlobal(row)
        arena.globals.add(id)
        globalNames[GLOBAL_VALUE_PREFIX + identifier] = id
        return id
    }

    func SetGlobalInit(id: GlobalId, value: UInt32, constant!: Bool = false): Unit {
        var row = types.ReadGlobal(id)
        row.initializer = value
        row.initializerKind = if (constant) { 1u8 } else { 2u8 }
        types.SetGlobal(id, row)
        if (ArenaOptAttr(row.attrBits, row.attrHigh, Attribute.IMPORTED) &&
            !arena.srcCodeImportedVars.contains(id)) { arena.srcCodeImportedVars.add(id) }
    }

    func SetParameters(id: FuncId, params: Array<WireParameter>): Unit {
        var row = types.ReadFunction(id)
        row.defaultHelpers = types.StoreDeclarationIds(Array<FuncId>(params.size, repeat: ARENA_INVALID_ID))
        types.SetFunction(id, row)
        arena.wireMetadata.declarationParams[id] = params
        var extra = arena.wireMetadata.funcs.get(id) ?? WireDeclExtra()
        extra.localCounter = UInt64(params.size)
        arena.wireMetadata.funcs[id] = extra
    }

    func SetFunctionFeatures(id: FuncId, features: ArrayList<String>): Unit {
        var extra = arena.wireMetadata.funcs.get(id) ?? WireDeclExtra()
        extra.features = types.StoreDeclarationIds(features.toArray().map(types.InternString))
        arena.wireMetadata.funcs[id] = extra
    }

    func SetFunctionLocation(id: FuncId, loc: DebugLocation): Unit {
        var extra = arena.wireMetadata.funcs.get(id) ?? WireDeclExtra()
        extra.loc = types.EncodeFunctionLocation(loc)
        arena.wireMetadata.funcs[id] = extra
    }

    func AddMethod(owner: DefId, id: FuncId): Unit {
        var method = types.ReadFunction(id)
        if (method.owner == owner) { return }
        method.owner = owner
        types.SetFunction(id, method)
        types.AddDefMethod(owner, id)
    }

    func SaveParamAnnotations(id: FuncId, ordinal: UInt32, info: AnnoInfo): Unit {
        if (info.IsAvailable()) { paramAnnotations.add((id, ordinal, info)) }
    }

    func FinishParameters(): Unit {
        for ((id, ordinal, info) in paramAnnotations) {
            let key = (UInt64(id) << 32) | UInt64(ParameterValue(arena, id, ordinal))
            SaveAnnotations(arena, arena.wireMetadata.params, key, info)
        }
        paramAnnotations.clear()
    }
}
