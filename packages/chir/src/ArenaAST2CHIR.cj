package cjcj::chir

import cjcj::basic.Linkage as BasicLinkage
import cjcj::basic.DiagArgument as BasicDiagArgument
import cjcj::basic.DiagKind as BasicDiagKind
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::basic.SourceManager as BasicSourceManager
import cjcj::ast.{GetReceiverMode, HasLocalModifier, MonoItem, TypeSubst}
import cjcj::sema.TypeManager
import cjcj::ast.TokenKind as SourceTokenKind
import cjcj::option.GlobalOptions
import cjcj::option.OSType
import cjcj::option.OutputMode
import std.collection.*
import std.convert.*
import std.core.Box as CoreBox
import std.sort.*
import std.sync.{AtomicBool, AtomicInt64}

import cjcj::ast.ASTKind
import cjcj::ast.ASTKindName
import cjcj::ast.Annotation as AstAnnotation
import cjcj::ast.AnnotationKind as AstAnnotationKind
import cjcj::ast.AccessLevel as AstAccessLevel
import cjcj::ast.ArrayExpr as AstArrayExpr
import cjcj::ast.AttributePack as AstAttributePack
import cjcj::ast.ArrayLit as AstArrayLit
import cjcj::ast.Attribute as AstAttribute
import cjcj::ast.CallExpr as AstCallExpr
import cjcj::ast.ClassDecl as AstClassDecl
import cjcj::ast.ClassLikeDecl as AstClassLikeDecl
import cjcj::ast.ClassLikeTy as AstClassLikeTy
import cjcj::ast.Decl as AstDecl
import cjcj::ast.EnumDecl as AstEnumDecl
import cjcj::ast.EnumTy as AstEnumTy
import cjcj::ast.EnumPattern as AstEnumPattern
import cjcj::ast.ExtendDecl as AstExtendDecl
import cjcj::ast.Expr as AstExpr
import cjcj::ast.File as AstFile
import cjcj::ast.FuncArg as AstFuncArg
import cjcj::ast.FuncDecl as AstFuncDecl
import cjcj::ast.FuncParam as AstFuncParam
import cjcj::ast.GenericsTy as AstGenericsTy
import cjcj::ast.IsPackageMemberAccess as AstIsPackageMemberAccess
import cjcj::ast.IntLiteral as AstIntLiteral
import cjcj::ast.LitConstExpr as AstLitConstExpr
import cjcj::ast.LitConstKind as AstLitConstKind
import cjcj::ast.MemberAccess as AstMemberAccess
import cjcj::ast.Node as AstNode
import cjcj::ast.Package as AstPackage
import cjcj::ast.Pattern as AstPattern
import cjcj::ast.PropDecl as AstPropDecl
import cjcj::ast.RefExpr as AstRefExpr
import cjcj::ast.StructDecl as AstStructDecl
import cjcj::ast.StructTy as AstStructTy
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
import cjcj::ast.IsImpl as AstIsImpl
import cjcj::ast.IsMirror as AstIsMirror
import cjcj::incremental_compilation.{CompilationCache, IncreKind}
import cjcj::sema.GenericInstantiation.GenericInstantiationManager
import cjcj::utils.{ANNOTATION_VAR_POSTFIX, CFFI_FUNC_SUFFIX, CJC_ABORT, CJC_ASSERT, FileUtil,
    MAIN_INVOKE, ProfileRecorder, STATIC_INIT_FUNC, STATIC_INIT_VAR}

private let ARENA_USER_MAIN_MANGLED_NAME: String = "user.main"
private let FALLBACK_BATCH_SIZE: Int64 = 256

private class FallbackBodySlot {
    var publish: Option<() -> Unit> = None
    var maybeUnreachable: HashMap<Block, Expression> = HashMap<Block, Expression>()
    var prepDelta: Option<PreparedDelta> = None
    var extraDeltas: Option<HashMap<Int64, PreparedDelta>> = None
    let mergedPtrGroupIds: ArrayList<Int64> = ArrayList<Int64>()
}

internal func ArenaCompactLambdaParams(values: ArrayList<Value>, start: Int64): Unit {
    let total = values.size
    if (total <= start) { return }
    var write = start
    for (read in start..total) {
        let value = values[read]
        if ((let Some(param) <- (value as Parameter)) && param.GetOwnerLambda().isSome()) {
            continue
        }
        if (write != read) { values[write] = value }
        write++
    }
    if (write < total) { values.remove(write..total) }
}

class ArenaInitFileVars {
    public let file: AstFile
    public let vars: ArrayList<AstDecl> = ArrayList<AstDecl>()

    public init(file: AstFile) {
        this.file = file
    }
}

func ArenaInitSameFile(left: AstFile, right: AstFile): Bool {
    return left.fileName == right.fileName && left.begin.hashCode() == right.begin.hashCode() &&
        left.end.hashCode() == right.end.hashCode()
}

/// Lookup index over per-file init entries, bucketed by file name. Bucket order is insertion order and
/// `ArenaInitSameFile` implies equal file names, so `Find` returns exactly the first entry a linear scan over
/// the source list would return, in O(bucket) instead of O(files) per lookup.
class ArenaInitFileVarsIndex {
    private let byName = HashMap<String, ArrayList<ArenaInitFileVars>>()

    public init() {}

    public init(values: ArrayList<ArenaInitFileVars>) {
        for (value in values) {
            Add(value)
        }
    }

    public func Add(value: ArenaInitFileVars): Unit {
        if (let Some(bucket) <- byName.get(value.file.fileName)) {
            bucket.add(value)
            return
        }
        let created = ArrayList<ArenaInitFileVars>()
        created.add(value)
        byName[value.file.fileName] = created
    }

    public func Find(file: AstFile): Option<ArenaInitFileVars> {
        if (let Some(bucket) <- byName.get(file.fileName)) {
            for (value in bucket) {
                if (ArenaInitSameFile(value.file, file)) {
                    return value
                }
            }
        }
        return None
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
    public let deps: ArrayList<AstFile>

    public init(file: AstFile, deps: ArrayList<AstFile>) {
        this.file = file
        this.deps = deps
    }
}

private class ArenaFileDepMap {
    public let stableOrderValue: ArrayList<ArenaFileDepMapEntry> = ArrayList<ArenaFileDepMapEntry>()
    private let randomOrderValue: HashMap<Int64, ArrayList<AstFile>> = HashMap<Int64, ArrayList<AstFile>>()

    public init() {}

    public func InitDeps(root: AstFile): Unit {
        if (Contains(root)) {
            return
        }
        let deps = ArrayList<AstFile>()
        randomOrderValue[root.objectId] = deps
        stableOrderValue.add(ArenaFileDepMapEntry(root, deps))
    }

    public func AddDep(root: AstFile, dep: AstFile): Unit {
        let deps = if (let Some(existing) <- randomOrderValue.get(root.objectId)) {
            existing
        } else {
            let createdDeps = ArrayList<AstFile>()
            randomOrderValue[root.objectId] = createdDeps
            createdDeps
        }
        for (existing in deps) {
            if (existing == dep) {
                return
            }
        }
        deps.add(dep)
        for (entry in stableOrderValue) {
            if (entry.file == root) {
                entry.deps.add(dep)
                return
            }
        }
    }

    public func GetDep(root: AstFile): ArrayList<AstFile> {
        return randomOrderValue.get(root.objectId) ?? ArrayList<AstFile>()
    }

    public func Contains(root: AstFile): Bool {
        return randomOrderValue.contains(root.objectId)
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
            if (existing.element == unit.element) {
                return
            }
        }
        depsUnits.add(unit)
    }

    public func AddUsers(unit: ArenaDepsUnit<T>): Unit {
        for (existing in userUnits) {
            if (existing.element == unit.element) {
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
    private let visitedUnits: ArrayList<ArenaDepsUnit<T>> = ArrayList<ArenaDepsUnit<T>>()
    private let node2SccUnitMap: ArrayList<ArenaDepsUnit<T>> = ArrayList<ArenaDepsUnit<T>>()

    public init() {}

    public func InitDependency(rawElements: ArrayList<T>, dependencyMap: ArenaFileDepMap): Unit {
        for (element in rawElements) {
            let unit = ArenaDepsUnit<T>(element)
            units.add(unit)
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
            let unit = ArenaDepsUnit<T>((element as T).getOrThrow())
            units.add(unit)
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

    public func DoTarjanSort(): Unit {
        let stack = ArrayList<ArenaDepsUnit<T>>()
        var index: Int64 = 1
        for (unit in units) {
            if (!ContainsUnit(visitedUnits, unit)) {
                TarjanSortImpl(unit, index, stack)
            }
        }
    }

    public func TarjanSortImpl(unit: ArenaDepsUnit<T>, index: Int64, stack: ArrayList<ArenaDepsUnit<T>>): Int64 {
        var nextIndex = index
        unit.disc = nextIndex
        unit.low = nextIndex
        nextIndex++
        stack.add(unit)
        unit.stackMember = true
        visitedUnits.add(unit)

        for (dep in unit.depsUnits) {
            if (dep.disc == -1) {
                nextIndex = TarjanSortImpl(dep, nextIndex, stack)
                unit.low = ArenaMinInt64(unit.low, dep.low)
            } else {
                if (dep.stackMember) {
                    unit.low = ArenaMinInt64(unit.low, dep.disc)
                }
            }
        }

        if (unit.disc == unit.low) {
            diagUnits.add(unit)
            let newSccUnit = ArenaDepsUnit<T>(unit.element)
            SetSccUnit(unit.element, newSccUnit)
            newSccUnit.circularDepElements.add(unit.element)
            while (stack[stack.size - 1].element != unit.element) {
                let topUnit = stack[stack.size - 1]
                topUnit.stackMember = false
                diagUnits.add(topUnit)
                SetSccUnit(topUnit.element, newSccUnit)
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
        return nextIndex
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
                let typedDep = (dep as T).getOrThrow()
                if (!ContainsElement(cirElements, typedDep)) {
                    let depScc = GetSccUnit(typedDep)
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
                let typedDep = (dep as T).getOrThrow()
                if (!ContainsElement(cirElements, typedDep)) {
                    let depScc = GetSccUnit(typedDep)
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
                    if (unit.depsUnits[idx].element == curFreeUnit.element) {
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
        visitedUnits.clear()
        node2SccUnitMap.clear()
        newSccUnits.clear()
        return sortedNodes
    }

    public func DetectCircularDep(): Unit
    public func GetEleStr(element: T): String

    private func GetUnit(element: T): ArenaDepsUnit<T> {
        for (unit in units) {
            if (unit.element == element) {
                return unit
            }
        }
        throw IllegalStateException("ArenaTarjanSort missing unit: " + GetEleStr(element))
    }

    private func SetSccUnit(element: T, unit: ArenaDepsUnit<T>): Unit {
        var idx: Int64 = 0
        while (idx < node2SccUnitMap.size) {
            if (node2SccUnitMap[idx].element == element) {
                node2SccUnitMap[idx] = unit
                return
            }
            idx++
        }
        node2SccUnitMap.add(unit)
    }

    private func GetSccUnit(element: T): ArenaDepsUnit<T> {
        for (unit in node2SccUnitMap) {
            for (item in unit.circularDepElements) {
                if (item == element) {
                    return unit
                }
            }
        }
        throw IllegalStateException("ArenaTarjanSort missing SCC unit: " + GetEleStr(element))
    }

    private func ContainsUnit(values: ArrayList<ArenaDepsUnit<T>>, unit: ArenaDepsUnit<T>): Bool {
        for (value in values) {
            if (value.element == unit.element) {
                return true
            }
        }
        return false
    }

    private func ContainsElement(values: ArrayList<T>, element: T): Bool {
        for (value in values) {
            if (value == element) {
                return true
            }
        }
        return false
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
        diag.Diagnose(BasicDiagKind.chir_file_might_circular_dependency,
            args: [BasicDiagArgument(diagStr)]).Emit()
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

private let ARENA_MANGLE_CANGJIE_PREFIX: String = "_C"
private let ARENA_MANGLE_SUFFIX: String = "E"
private let ARENA_MANGLE_NESTED_PREFIX: String = "N"
private let ARENA_MANGLE_GLOBAL_PACKAGE_INIT_PREFIX: String = "GP"
private let ARENA_MANGLE_GLOBAL_VARIABLE_INIT_PREFIX: String = "GV"
// Mirrors include/cangjie/Mangle/MangleUtils.h:22-36 for CHIR-local faithful init names.
private let ARENA_MANGLE_GLOBAL_FILE_INIT_PREFIX: String = "GF"
private let ARENA_MANGLE_FUNC_PARA_INIT_PREFIX: String = "PI"
private let ARENA_MANGLE_FILE_ID_PREFIX: String = "U"
private let ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX: String = "H"
private let ARENA_MANGLE_VOID_TY_SUFFIX: String = "v"
private let ARENA_MANGLE_TYPE_STRUCT_PREFIX: String = "R"
private let ARENA_MANGLE_TYPE_CLASS_PREFIX: String = "C"
private let ARENA_MANGLE_TYPE_ENUM_PREFIX: String = "N"
private let ARENA_MANGLE_TYPE_ARRAY_PREFIX: String = "A"
private let ARENA_MANGLE_POINTER_PREFIX: String = "P"
private let ARENA_MANGLE_VARRAY_PREFIX: String = "V"
private let ARENA_MANGLE_TUPLE_PREFIX: String = "T"
private let ARENA_MANGLE_GENERIC_TYPE_PREFIX: String = "G"
private let ARENA_MANGLE_GENERAL_FUNC_PREFIX: String = "F0"
private let ARENA_MANGLE_CFUNC_PREFIX: String = "FC"
private let ARENA_MANGLE_DOT_PREFIX: String = "."
private let ARENA_MANGLE_AT_PREFIX: String = "@"
private let ARENA_MANGLE_WILDCARD_PREFIX: String = "_"
private let ARENA_SPECIAL_NAME_FOR_INIT_FUNCTION: String = "ii"
private let ARENA_SPECIAL_NAME_FOR_INIT_LITERAL_FUNCTION: String = "il"
private let ARENA_SPECIAL_NAME_FOR_IMPORTS_INIT_FUNCTION: String = "fi"
private let ARENA_SPECIAL_NAME_FOR_LITERAL_IMPORTS_INIT_FUNCTION: String = "fl"
private let ARENA_GV_INIT_WILDCARD_PATTERN: String = "wildcard_pattern_"

private func ArenaStartsWith(value: String, prefix: String): Bool {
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
private func ArenaFnv1aHash(str: String): UInt64 {
    var hash: UInt64 = 2166136261u64
    for (ch in str.toArray()) {
        hash = ((hash ^ UInt64(ch)) * 16777619u64) & 0xffffffffu64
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

private func ArenaBuildAttr(attrs: AstAttributePack): AttributeInfo {
    let attrInfo = AttributeInfo()
    if (attrs.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) { attrInfo.Enable(Attribute.GENERIC_INSTANTIATED) }
    if (attrs.TestAttr(AstAttribute.STATIC)) { attrInfo.Enable(Attribute.STATIC) }
    if (attrs.TestAttr(AstAttribute.FOREIGN)) { attrInfo.Enable(Attribute.FOREIGN) }
    if (attrs.TestAttr(AstAttribute.MUT)) { attrInfo.Enable(Attribute.MUT) }
    if (attrs.TestAttr(AstAttribute.INTERNAL)) { attrInfo.Enable(Attribute.INTERNAL) }
    if (attrs.TestAttr(AstAttribute.PUBLIC)) { attrInfo.Enable(Attribute.PUBLIC) }
    if (attrs.TestAttr(AstAttribute.PRIVATE)) { attrInfo.Enable(Attribute.PRIVATE) }
    if (attrs.TestAttr(AstAttribute.PROTECTED)) { attrInfo.Enable(Attribute.PROTECTED) }
    if (attrs.TestAttr(AstAttribute.ABSTRACT)) { attrInfo.Enable(Attribute.ABSTRACT) }
    if (attrs.TestAttr(AstAttribute.OPEN)) { attrInfo.Enable(Attribute.VIRTUAL) }
    if (attrs.TestAttr(AstAttribute.OVERRIDE)) { attrInfo.Enable(Attribute.OVERRIDE) }
    if (attrs.TestAttr(AstAttribute.REDEF)) { attrInfo.Enable(Attribute.REDEF) }
    if (attrs.TestAttr(AstAttribute.SEALED)) { attrInfo.Enable(Attribute.SEALED) }
    if (attrs.TestAttr(AstAttribute.OPERATOR)) { attrInfo.Enable(Attribute.OPERATOR) }
    if (attrs.TestAttr(AstAttribute.COMPILER_ADD)) { attrInfo.Enable(Attribute.COMPILER_ADD) }
    if (attrs.TestAttr(AstAttribute.IMPLICIT_ADD)) { attrInfo.Enable(Attribute.NO_DEBUG_INFO) }
    if (attrs.TestAttr(AstAttribute.GENERIC)) { attrInfo.Enable(Attribute.GENERIC) }
    if (attrs.TestAttr(AstAttribute.IMPORTED)) { attrInfo.Enable(Attribute.IMPORTED) }
    if (attrs.TestAttr(AstAttribute.NO_REFLECT_INFO)) { attrInfo.Enable(Attribute.NO_REFLECT_INFO) }
    if (attrs.TestAttr(AstAttribute.COMMON)) { attrInfo.Enable(Attribute.COMMON) }
    if (attrs.TestAttr(AstAttribute.SPECIFIC)) { attrInfo.Enable(Attribute.SPECIFIC) }
    if (attrs.TestAttr(AstAttribute.JAVA_FOREIGN)) { attrInfo.Enable(Attribute.JAVA_FOREIGN) }
    if (attrs.TestAttr(AstAttribute.OBJ_C_FOREIGN)) { attrInfo.Enable(Attribute.OBJ_C_FOREIGN) }
    if (attrs.TestAttr(AstAttribute.UNSAFE)) { attrInfo.Enable(Attribute.UNSAFE) }
    if (attrs.TestAttr(AstAttribute.DOES_NOT_THROW)) { attrInfo.Enable(Attribute.DOES_NOT_THROW) }
    if (attrs.TestAttr(AstAttribute.OBJ_C_EXPORT)) { attrInfo.Enable(Attribute.OBJ_C_EXPORT) }
    return attrInfo
}

private func ArenaGetFuncLinkage(opts: GlobalOptions, funcDecl: AstFuncDecl): BasicLinkage {
    if (funcDecl.TestAttr(AstAttribute.IMPORTED)) {
        return funcDecl.linkage
    }
    if (funcDecl.linkage == BasicLinkage.EXTERNAL || funcDecl.linkage == BasicLinkage.WEAK_ODR) {
        if (funcDecl.TestAttr(AstAttribute.IMPORTED)) {
            return BasicLinkage.INTERNAL
        } else if (opts.target.IsMinGW()) {
            return BasicLinkage.EXTERNAL
        }
    }
    return funcDecl.linkage
}

private func ArenaIsStaticInit(funcDecl: AstFuncDecl): Bool {
    return funcDecl.TestAttr(AstAttribute.STATIC) && funcDecl.TestAttr(AstAttribute.CONSTRUCTOR) &&
        funcDecl.identifier.Val() == STATIC_INIT_FUNC
}

private func ArenaSetGlobalVarLinkageType(value: GlobalValue, decl: AstVarDecl, isLiftedLocalConst: Bool, isWin: Bool): Unit {
    if (isLiftedLocalConst) {
        value.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        return
    }
    if (decl.isConst && !isWin) {
        value.SetLinkTypeInfo(BasicLinkage.WEAK_ODR)
        return
    }
    value.SetLinkTypeInfo(decl.linkage)
}

private func ArenaBuildPackageAccessLevel(level: AstAccessLevel): AccessLevel {
    return match (level) {
        case AstAccessLevel.INTERNAL => AccessLevel.INTERNAL
        case AstAccessLevel.PROTECTED => AccessLevel.PROTECTED
        case AstAccessLevel.PUBLIC => AccessLevel.PUBLIC
        case AstAccessLevel.PRIVATE => throw IllegalArgumentException("invalid package access level")
    }
}

public struct ArenaAST2CHIRBuildResult {
    public let arena: ChirArenaPackage
    // Counts source functions and AST global initializer bodies, including annotation targets.
    public let directTranslatedCount: Int64
    public let fallbackTranslatedCount: Int64

    init(arena: ChirArenaPackage, directTranslatedCount: Int64, fallbackTranslatedCount: Int64) {
        this.arena = arena
        this.directTranslatedCount = directTranslatedCount
        this.fallbackTranslatedCount = fallbackTranslatedCount
    }
}

// Runs `run` over every Some slot of `inputs` on up to `jobs` workers (ArenaRunSlotWorkers). Each slot writes
// only its own output/error index, so the arrays are identical for every job count and the caller can
// commit results and rethrow failures in input order.
func ArenaRunPreparedSlots<T, R>(inputs: Array<Option<T>>, outputs: Array<Option<R>>,
    errors: Array<Option<Exception>>, jobs: Int64, run: (T) -> Option<R>): Unit {
    ArenaRunSlotWorkers(inputs.size, jobs, { _ =>
        { i: Int64 =>
            if (let Some(input) <- inputs[i]) {
                try {
                    outputs[i] = run(input)
                } catch (e: Exception) {
                    errors[i] = Some(e)
                }
            }
        }
    })
}

func VerifyArenaASTTerminators(body: ChirFuncArena): Unit {
    for (i in 0..body.BlockCount()) {
        let block = body.ReadBlock(i)
        ArenaRequire(block.exprCount == 0 || body.IsTerminator(block.lastExpr),
            "non-empty arena AST block ends without a terminator")
    }
}

// Declaration ordering, global initialization and incremental inputs follow
// FaithfulAST2CHIR. Body publication is independent of the declaration graph.
public class ArenaAST2CHIR {
    private let builder: CHIRBuilder
    private let chirType: CHIRType
    private let sourceManager: BasicSourceManager
    private let importedPackages: ArrayList<AstPackage>
    private let directImportedPackages: ArrayList<AstPackage>
    private let gim: Option<GenericInstantiationManager>
    private let overrideSrcFuncResolver: Option<(AstFuncDecl) -> Option<AstFuncDecl>>
    private let opts: GlobalOptions
    private let kind: IncreKind
    private let cachedInfo: CompilationCache
    private let chirWFC: Bool
    private let chirOptOverO2: Bool
    private let diag: Option<BasicDiagnosticEngine>
    private var buildStarted = false
    private var outputPackage: Option<Package> = None
    private var failure: Bool = false
    private var failureReason: String = ""
    private var directTranslatedCount: Int64 = 0
    private var fallbackTranslatedCount: Int64 = 0

    private let monoTypeManager: Option<TypeManager>
    private var mono: Option<ArenaMonoFunctions> = None

    private let globalCache: FaithfulAST2CHIRNodeMap = FaithfulAST2CHIRNodeMap()
    private let deserializedDefs: HashMap<String, CustomTypeDef> = HashMap<String, CustomTypeDef>()
    private let deserializedVals: HashMap<String, Value> = HashMap<String, Value>()
    private let noNeedToTranslateDecls: HashSet<AstDecl> = HashSet<AstDecl>()
    private let allTopLevelNodes: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let allTopLevelNodeSet: ArenaInitDeclSet = ArenaInitDeclSet()
    private let pkgFiles: ArrayList<AstFile> = ArrayList<AstFile>()

    private let importedGlobalAndStaticVars: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let importedGlobalAndStaticVarSet: ArenaInitDeclSet = ArenaInitDeclSet()
    private let importedGlobalAndMemberFuncs: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let importedGlobalAndMemberFuncSet: ArenaInitDeclSet = ArenaInitDeclSet()
    private let importedNominalDecls: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let importedNominalDeclSet: ArenaInitDeclSet = ArenaInitDeclSet()
    private let importedGenericInstantiatedNominalDecls: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let importedGenericInstantiatedNominalDeclSet: ArenaInitDeclSet = ArenaInitDeclSet()

    private let globalAndStaticVars: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let globalAndStaticVarSet: ArenaInitDeclSet = ArenaInitDeclSet()
    private let globalAndMemberFuncs: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let globalAndMemberFuncSet: ArenaInitDeclSet = ArenaInitDeclSet()
    private let varsInitedByStaticInitFunc: ArenaInitDeclSet = ArenaInitDeclSet()
    private let staticInitFuncInfoMap: ArenaStaticInitInfoMap = ArenaStaticInitInfoMap()
    private let nominalDecls: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let nominalDeclSet: ArenaInitDeclSet = ArenaInitDeclSet()
    private let genericNominalDecls: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let genericNominalDeclSet: ArenaInitDeclSet = ArenaInitDeclSet()
    private let foreignFuncs: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let foreignFuncSet: ArenaInitDeclSet = ArenaInitDeclSet()
    private var localConstVars: ElementList = ElementList()
    private let localConstFuncs: ElementList = ElementList()
    private var funcsAndVarsDepMap: ArenaDeclDepMap = ArenaDeclDepMap()
    private var localConstVarsDepMap: ArenaDeclDepMap = ArenaDeclDepMap()
    private let packageInitializerBlocks: HashMap<Int64, Block> = HashMap<Int64, Block>()
    private let initializerBodies = ArrayList<(AstDecl, Function)>()
    private let initFuncsForConstVar: ArrayList<Function> = ArrayList<Function>()
    private let initFuncsForAnnoFactory: ArrayList<Function> = ArrayList<Function>()
    private let annoFactoryFuncs: ArrayList<(AstDecl, Function)> = ArrayList<(AstDecl, Function)>()
    private let annotationTargets = HashMap<GlobalVar, (AstDecl, AstExpr)>()
    private let classDeclWithAnnotation: ArrayList<(AstClassDecl, ClassDef)> = ArrayList<(AstClassDecl, ClassDef)>()
    private let maybeUnreachable: HashMap<Block, Expression> = HashMap<Block, Expression>()
    private let isComputingAnnos: Bool

    public init(builder: CHIRBuilder, chirType: CHIRType, sourceManager: BasicSourceManager,
        importedPkgs!: ArrayList<AstPackage> = ArrayList<AstPackage>(),
        directImportedPkgs!: ArrayList<AstPackage> = ArrayList<AstPackage>(),
        gim!: Option<GenericInstantiationManager> = None,
        overrideSrcFuncResolver!: Option<(AstFuncDecl) -> Option<AstFuncDecl>> = None,
        opts!: GlobalOptions = GlobalOptions(), kind!: IncreKind = IncreKind.INVALID,
        cachedInfo!: CompilationCache = CompilationCache(),
        chirWFC!: Bool = false, chirOptOverO2!: Bool = false,
        diag!: Option<BasicDiagnosticEngine> = None, isComputingAnnos!: Bool = false,
        monoTypeManager!: Option<TypeManager> = None) {
        this.monoTypeManager = monoTypeManager
        this.builder = builder
        this.chirType = chirType
        this.sourceManager = sourceManager
        this.importedPackages = importedPkgs
        this.directImportedPackages = directImportedPkgs
        this.gim = gim
        this.overrideSrcFuncResolver = overrideSrcFuncResolver
        this.opts = opts
        this.kind = kind
        this.cachedInfo = cachedInfo
        this.chirWFC = chirWFC
        this.chirOptOverO2 = chirOptOverO2
        this.diag = Some(diag ?? BasicDiagnosticEngine())
        this.isComputingAnnos = isComputingAnnos
    }

    // Returns editable arena bodies and leaves the cold declarations in GetPackage().
    public func BuildArenaPackage(node: AstPackage, workers!: Int64 = 1): ChirArenaPackage {
        return BuildArenaPackageWithStats(node, workers: workers).arena
    }

    public func BuildArenaPackageWithStats(node: AstPackage, workers!: Int64 = 1): ArenaAST2CHIRBuildResult {
        ArenaRequire(workers >= 1, "arena AST lowering needs at least one worker")
        ArenaRequire(!buildStarted, "arena AST lowering already started")
        buildStarted = true
        if (!opts.IsCompilingCJMPSpecific()) {
            builder.CreatePackage(node.fullPackageName)
        } else if (TryToDeserializeCHIR()) {
            BuildDeserializedTable()
        } else {
            failure = true
            failureReason = "arena AST lowering could not load the common CHIR package"
            throw IllegalStateException(failureReason)
        }
        let cold = CurrentPackage()
        cold.SetPackageAccessLevel(ArenaBuildPackageAccessLevel(node.accessible))
        if (let Some(catalog) <- node.monoCatalog) {
            mono = Some(ArenaMonoFunctions(catalog, monoTypeManager ?? TypeManager()))
        }
        let lowerWorkers = if (opts.disableLoweringConcurrency || opts.codegenDebugMode) { 1 } else { workers }
        // Main-thread phase timers: every scope below is one step of the lowering driver, so the
        // profile shows where the translation stage spends its time without changing any order.
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C CollectDecls")) {
            RegisterAllSources()
            CollectImportedDecls(node)
            CollectDeclsInCurPkg(node)
        }
        let analysisTimer = ProfileRecorder("AST to CHIR Translation", "A2C GlobalDeclAnalysis")
        let initOrder = try { GlobalDeclAnalysis(node, lowerWorkers) } finally { analysisTimer.close() }
        if (failure) { throw IllegalStateException(failureReason) }
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C NominalDecls")) {
            CacheTopLevelDeclToGlobalSymbolTable()
            AliasDuplicateInstantiatedDecls()
            TranslateNominalDecls(node)
            builder.context.MergeTypes()
        }
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C GlobalVarInits")) {
            TranslateInitOfGlobalVars(initOrder)
            builder.context.MergeTypes()
            for ((decl, def) in classDeclWithAnnotation) { SetAnnotationTargets(def, decl) }
        }

        if (let Some(registry) <- mono) {
            for (item in registry.catalog.funcItems) {
                registry.Register(item, CreateMonoFunction(item))
            }
        }
        let types = ChirTypeArena()
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C ImportPackageDecls")) {
            types.ImportPackageDecls(cold, distinctDefinitions: true)
        }
        let arena = ChirArenaPackage(types, name: cold.GetName(),
            access: UInt8(AccessLevelIndex(cold.GetPackageAccessLevel())))
        let bodies = ArrayList<(AstDecl, Function, Option<TypeSubst>)>()
        let scheduled = HashSet<Int64>()
        let schedule = { decl: AstDecl =>
            let fn = ChIRFunction(decl).getOrThrow()
            if (scheduled.add(fn.nodeId)) { bodies.add((decl, fn, None)) }
        }
        for (decl in globalAndMemberFuncs where NeedTranslate(decl)) { schedule(decl) }
        for (decl in localConstFuncs.stableOrderValue) { schedule(decl) }
        if (let Some(registry) <- mono) {
            for (item in registry.catalog.funcItems) {
                let fn = registry.Shell(item)
                registry.Bind(types.ImportFunctionDecl(fn), fn)
                scheduled.add(fn.nodeId)
                if (fn.GetBody().isSome()) { bodies.add((item.genericDecl, fn, Some(item.subst))) }
            }
        }
        let deferred = HashSet<Int64>()
        if (let Some(initializer) <- cold.GetPackageInitFunc()) { deferred.add(initializer.nodeId) }
        if (let Some(initializer) <- cold.GetPackageLiteralInitFunc()) { deferred.add(initializer.nodeId) }
        for ((_, fn) in annoFactoryFuncs) { deferred.add(fn.nodeId) }
        for ((_, fn) in initializerBodies) { deferred.add(fn.nodeId) }
        for ((global, _) in annotationTargets) { deferred.add(global.GetInitFunc().getOrThrow().nodeId) }
        MergeColdAllocations()
        for (fn in cold.GetGlobalFunctionsRef()) {
            if (fn.TestAttr(Attribute.INITIALIZER) && !annoFactoryFuncs.isEmpty()) { continue }
            if (!scheduled.contains(fn.nodeId) && !deferred.contains(fn.nodeId)) { PublishFallback(arena, fn) }
        }
        // Initializer bodies: serial in-order Prepare (shared type/string interning keeps one order for every
        // job count), parallel Run into per-slot arrays, then serial in-order publish/fallback commit.
        let initCount = initializerBodies.size
        let initWorks = Array<Option<ArenaTranslator>>(initCount, repeat: None)
        let initBodies = Array<Option<ChirFuncArena>>(initCount, repeat: None)
        let initErrors = Array<Option<Exception>>(initCount, repeat: None)
        for (i in 0..initCount) {
            let (decl, fn) = initializerBodies[i]
            try {
                initWorks[i] = ArenaTranslator.PrepareInitializer(decl, fn, arena.typeArena,
                    chirType, builder.context, globalCache, opts, mono: mono)
            } catch (e: Exception) {
                initErrors[i] = Some(e)
                break
            }
        }
        ArenaRunPreparedSlots<ArenaTranslator, ChirFuncArena>(initWorks, initBodies, initErrors, lowerWorkers,
            { work: ArenaTranslator => work.Run() })
        for (i in 0..initCount) {
            let (decl, fn) = initializerBodies[i]
            let oldCount = cold.GetGlobalFunctionsRef().size
            var published = false
            try {
                if (let Some(e) <- initErrors[i]) { throw e }
                // An earlier fallback may have given this shell an entry block after phase 1 prepared it;
                // the interleaved loop rejected such shells in PrepareInitializer, so reject them here.
                if ((let Some(work) <- initWorks[i]) && (let Some(body) <- initBodies[i]) &&
                    ((decl as AstVarDecl).isNone() || fn.GetEntryBlock().isNone())) {
                    PublishDirectBody(arena, work, body)
                    published = true
                    continue
                }
                if (let Some(registry) <- mono) { registry.CheckFallbackBody(decl) }
                let trans = CreateTranslator()
                if (let Some(varDecl) <- (decl as AstVarDecl)) {
                    let global = RequireGlobalVar(globalCache.Get(varDecl))
                    EnsureInitializerEntry(fn)
                    trans.TranslateInitializerToFunctionImpl(fn, varDecl, global)
                } else {
                    trans.TranslateGlobalVarWithPatternInitializer(fn, (decl as AstVarWithPatternDecl).getOrThrow())
                }
                MergeColdAllocations()
                PublishFallback(arena, fn)
                fallbackTranslatedCount++
                published = true
            } finally {
                if (!published) {
                    maybeUnreachable.clear()
                    MergeColdAllocations()
                    ChirArenaImporter.ReleaseLegacyBody(fn, Some(builder.context))
                    ReleaseNewLegacyBodies(oldCount)
                }
            }
        }
        initializerBodies.clear()
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C FunctionBodies")) {
            TranslateFunctionBodies(arena, bodies, workers)
        }
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C Finish")) {
            TranslateVecDecl(globalAndStaticVars, CreateTranslator())
            TranslateAnnotationRelatedDecls(arena)
            packageInitializerBlocks.clear()
            MergeColdAllocations()
            for (fn in cold.GetGlobalFunctionsRef()) {
                let id = types.ImportFunctionDecl(fn)
                arena.RegisterFunctionId(fn, id)
                if (fn.GetBody().isSome() && !arena.HasBody(id)) { PublishFallback(arena, fn) }
            }
            FillArenaMetadata(arena)
            CaptureArenaDeclarationMetadata(arena, cold)
        }
        maybeUnreachable.clear()
        let useWorkers = if (opts.disableLoweringConcurrency || opts.codegenDebugMode) { 1 } else { workers }
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C RebuildGlobalUses")) {
            arena.RebuildGlobalUses(jobs: useWorkers)
        }
        if (opts.enableTimer) {
            ProfileRecorder.RecordCodeInfo("AST2CHIR direct bodies", directTranslatedCount)
            ProfileRecorder.RecordCodeInfo("AST2CHIR fallback bodies", fallbackTranslatedCount)
        }
        let result = ArenaAST2CHIRBuildResult(arena, directTranslatedCount, fallbackTranslatedCount)
        outputPackage = Some(cold)
        return result
    }

    private func MergeColdAllocations(): Unit {
        let values = builder.context.GetAllocatedValues()
        let start = values.size
        builder.MergeAllocatedInstance()
        // CHIRBuilder puts lambda parameters in the global allocation list.
        // Their owner edge keeps the lambda and its result reachable after detachment.
        ArenaCompactLambdaParams(values, start)
    }

    private func ChIRFunction(decl: AstDecl): Option<Function> {
        if (let Some(value) <- globalCache.TryGet(decl)) { return value as Function }
        return None
    }

    private func FillArenaMetadata(arena: ChirArenaPackage): Unit {
        let types = arena.typeArena
        let globals = HashSet<GlobalId>()
        for (global in CurrentPackage().GetGlobalVarsRef()) {
            let id = types.ImportGlobal(global)
            if (globals.contains(id)) { continue }
            globals.add(id)
            arena.globals.add(id)
            if (global.IsSrcCodeImported()) { arena.srcCodeImportedVars.add(id) }
        }
        let defs = HashSet<DefId>()
        for (def in CurrentPackage().GetAllCustomTypeDef()) {
            let id = types.ImportDefinition(def)
            if (defs.contains(id)) { continue }
            defs.add(id)
            arena.definitions.add(id)
        }
        let imported = HashSet<FuncId>()
        for (fn in GetSrcCodeImportedFuncs()) {
            let id = types.ImportFunctionDecl(fn)
            if (imported.contains(id)) { continue }
            imported.add(id)
            arena.srcCodeImportedFuncs.add(id)
        }
        let initializers = HashSet<FuncId>()
        for (fn in GetInitFuncsForConstVar()) {
            let id = types.ImportFunctionDecl(fn)
            if (initializers.contains(id)) { continue }
            initializers.add(id)
            arena.initFuncsForConstVar.add(id)
        }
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
            builder.context.RegisterSourceFileName(UInt32(source.fileID), filePath)
        }
    }

    public func HasFailed(): Bool {
        return failure
    }

    public func GetFailureReason(): String {
        return failureReason
    }

    public func GetPackage(): Option<Package> {
        return outputPackage
    }

    public func GetGlobalCache(): FaithfulAST2CHIRNodeMap {
        return globalCache
    }

    func GetPendingUnreachableCount(): Int64 { return maybeUnreachable.size }

    public func GetInitFuncsForConstVar(): ArrayList<Function> {
        for (fn in initFuncsForAnnoFactory) {
            initFuncsForConstVar.add(fn)
        }
        return initFuncsForConstVar
    }

    public func GetSrcCodeImportedFuncs(): ArrayList<Function> {
        let funcs = ArrayList<Function>()
        let seen = HashSet<Int64>()
        for (decl in globalAndMemberFuncs) {
            if (!IsSrcCodeImportedGlobalDecl(decl)) {
                continue
            }
            if (let Some(fn) <- (globalCache.Get(decl) as Function)) {
                if (seen.add(fn.nodeId)) {
                    funcs.add(fn)
                }
            }
        }
        return funcs
    }

    private func CurrentPackage(): Package {
        return builder.context.GetCurPackage() ?? throw IllegalStateException("arena AST2CHIR package has not been created")
    }

    private func CollectImportedDecls(node: AstPackage): Unit {
        let mangledNameSet = HashSet<String>()
        let keptByMangledName = HashMap<String, AstDecl>()
        for (decl in node.genericInstantiatedDecls) {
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
        if (IsSrcCodeImportedGlobalDecl(funcDecl)) {
            CollectDeclToList(funcDecl, globalAndMemberFuncs, globalAndMemberFuncSet)
            CollectDesugaredDefaultParams(funcDecl, globalAndMemberFuncs, globalAndMemberFuncSet)
            return
        }
        CollectDeclToList(funcDecl, importedGlobalAndMemberFuncs, importedGlobalAndMemberFuncSet)
        CollectDesugaredDefaultParams(funcDecl, importedGlobalAndMemberFuncs, importedGlobalAndMemberFuncSet)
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
            case ASTKind.VAR_DECL =>
                CollectVarandVarwithpatternDecl(decl)
            case ASTKind.VAR_WITH_PATTERN_DECL =>
                CollectVarandVarwithpatternDecl(decl)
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
        if (curPackage.fullPackageName != CurrentPackage().GetName()) {
            return
        }
        let manager = match (gim) {
            case Some(value) => value
            case None => return
        }
        let instantiatedDecls = ArrayList<AstDecl>()
        let instantiatedDeclIds = HashSet<Int64>()
        for (instantiatedDecl in manager.GetInstantiatedDecls(decl)) {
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
        if (funcDecl.TestAttr(AstAttribute.FOREIGN)) {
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

    private let pendingDefaultArgs = ArrayList<(Parameter, AstFuncDecl)>()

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

    private func CacheTopLevelDeclToGlobalSymbolTable(): Unit {
        CacheCustomTypeDefToGlobalSymbolTable()
        TranslateAllCustomTypeTy()
        for (decl in foreignFuncs) {
            CreateImportedFuncSignatureAndSetGlobalCache(RequireFuncDecl(decl))
        }
        for (decl in importedGlobalAndMemberFuncs) {
            CreateImportedFuncSignatureAndSetGlobalCache(RequireFuncDecl(decl))
        }
        for (decl in importedGlobalAndStaticVars) {
            CreateImportedValueSignatureAndSetGlobalCache(RequireVarDecl(decl))
        }
        for (decl in globalAndMemberFuncs) {
            if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
                CreateFuncSignatureAndSetGlobalCache(funcDecl)
            } else {
                throw IllegalArgumentException(
                    "faithful AST2CHIR expected function-like decl, got ${ASTKindName(decl.astKind)}")
            }
        }
        CreateGlobalVarSignature(globalAndStaticVars)
        CreateGlobalVarSignature(localConstVars.stableOrderValue, isLocalConst: true)
        for (decl in localConstFuncs.stableOrderValue) {
            CreateFuncSignatureAndSetGlobalCache(RequireFuncDecl(decl))
        }
        for ((param, decl) in pendingDefaultArgs) {
            globalCache.Get(decl).AsFunction().getOrThrow().SetParamDftValHostParam(param)
        }
        pendingDefaultArgs.clear()
    }

    private func CacheCustomTypeDefToGlobalSymbolTable(): Unit {
        for (decl in nominalDecls) {
            CreateCustomTypeDef(decl, isImported: false)
        }
        for (decl in genericNominalDecls) {
            CreateCustomTypeDef(decl, isImported: false)
        }
        for (decl in importedNominalDecls) {
            CreateCustomTypeDef(decl, isImported: true)
        }
        for (decl in importedGenericInstantiatedNominalDecls) {
            CreateCustomTypeDef(decl, isImported: false)
        }
    }

    private func CreateCustomTypeDef(decl: AstDecl, isImported!: Bool): Unit {
        let loc = TranslateLocationWithoutScope(builder.context, decl.begin, decl.end)
        let packageName = if (let Some(genericDecl) <- decl.genericDecl) {
            genericDecl.fullPackageName
        } else {
            decl.fullPackageName
        }
        let identifier = decl.mangledName
        let srcIdentifier = decl.identifier.Val()
        var uniqueDecl: Option<AstDecl> = None
        var customTypeDef = TryGetDeserialized<CustomTypeDef>(decl)
        if (let Some(def) <- customTypeDef) {
            def.SetDebugLocation(loc)
        }
        match (decl.astKind) {
            case ASTKind.STRUCT_DECL =>
                if (customTypeDef.isNone()) {
                    customTypeDef = builder.CreateStruct(loc, srcIdentifier, identifier, packageName, isImported)
                }
                if (let Some(unique) <- (RequireAstTy(decl) as AstStructTy).getOrThrow().decl) {
                    uniqueDecl = unique as AstDecl
                }
            case ASTKind.CLASS_DECL | ASTKind.INTERFACE_DECL =>
                if (customTypeDef.isNone()) {
                    customTypeDef = builder.CreateClass(loc, srcIdentifier, identifier, packageName,
                        decl.astKind == ASTKind.CLASS_DECL, isImported)
                }
                if (let Some(unique) <- (RequireAstTy(decl) as AstClassLikeTy).getOrThrow().commonDecl) {
                    uniqueDecl = unique as AstDecl
                }
            case ASTKind.ENUM_DECL =>
                if (customTypeDef.isNone()) {
                    let enumDecl = (decl as AstEnumDecl).getOrThrow()
                    customTypeDef = builder.CreateEnum(loc, srcIdentifier, identifier, packageName, isImported,
                        enumDecl.hasEllipsis)
                }
                if (let Some(unique) <- (RequireAstTy(decl) as AstEnumTy).getOrThrow().decl) {
                    uniqueDecl = unique as AstDecl
                }
            case ASTKind.EXTEND_DECL =>
                if (customTypeDef.isNone()) {
                    customTypeDef = builder.CreateExtend(loc, identifier, packageName, isImported,
                        GetGenericParamType(decl))
                }
            case _ =>
                throw IllegalArgumentException(
                    "faithful AST2CHIR CreateCustomTypeDef expected nominal decl, got ${ASTKindName(decl.astKind)}")
        }
        let def = customTypeDef.getOrThrow()
        if (kind == IncreKind.INCR && decl.TestAttr(AstAttribute.GENERIC_INSTANTIATED) &&
            !decl.toBeCompiled) {
            def.EnableAttr(Attribute.NON_RECOMPILE)
        }
        if (!def.TestAttr(Attribute.DESERIALIZED)) {
            ApplyDeclAttrs(def, decl)
            if (decl.TestAttr(AstAttribute.IS_ANNOTATION)) {
                classDeclWithAnnotation.add(((decl as AstClassDecl).getOrThrow(),
                    (def as ClassDef).getOrThrow()))
            }
        }
        MaybeSetCoreBuiltinClassTy(def)
        chirType.SetGlobalNominalCache(decl, def)
        if (let Some(unique) <- uniqueDecl) {
            if (unique != decl) {
                chirType.SetGlobalNominalCache(unique, def)
            }
        }
        if (decl.TestAttr(AstAttribute.COMMON) && !decl.TestAttr(AstAttribute.FROM_COMMON_PART)) {
            // CJO encodes platform specifics as COMMON + COMMON_WITH_DEFAULT.
            // Only imported extends recover SPECIFIC; class dispatch must retain COMMON.
            if (isImported && decl.astKind == ASTKind.EXTEND_DECL &&
                decl.TestAttr(AstAttribute.COMMON_WITH_DEFAULT)) {
                def.EnableAttr(Attribute.SPECIFIC)
                def.DisableAttr(Attribute.COMMON)
            } else {
                def.EnableAttr(Attribute.COMMON)
            }
        }
        if (decl.TestAttr(AstAttribute.SPECIFIC)) {
            def.EnableAttr(Attribute.SPECIFIC)
            def.DisableAttr(Attribute.COMMON)
        }
    }

    // C++: CHIR/AST2CHIR/ASTPackage2CHIR.cpp:950-967.
    private func CreateAnnotationTargetVar(decl: AstClassDecl, expr: AstExpr, index: Int64): GlobalVar {
        let varMangledName = decl.mangledName + ANNOTATION_VAR_POSTFIX + index.toString()
        let loc = TranslateLocationWithoutScope(builder.context, expr.begin, expr.end)
        let annotationTargetType = chirType.TranslateType(expr)
        let varType = builder.context.GetRefTy(annotationTargetType)
        let srcCodeIdentifier = decl.identifier.Val() + ANNOTATION_VAR_POSTFIX + index.toString()
        let globalVar = builder.CreateGlobalVar(varType, varMangledName,
            srcCodeIdentifier: srcCodeIdentifier, rawMangledName: varMangledName,
            packageName: decl.fullPackageName)
        globalVar.SetDebugLocation(loc)
        globalVar.SetSkipCheck(SkipKind.SKIP_DCE_WARNING)
        globalVar.EnableAttr(Attribute.COMPILER_ADD)
        globalVar.EnableAttr(Attribute.NO_DEBUG_INFO)
        globalVar.EnableAttr(Attribute.CONST)
        globalVar.EnableAttr(Attribute.NO_REFLECT_INFO)
        globalVar.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        return globalVar
    }

    // C++: CHIR/AST2CHIR/ASTPackage2CHIR.cpp:969-1001.
    private func CreateInitFuncForAnnotationTargetVar(globalVar: GlobalVar): Function {
        let mangledName = ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_GLOBAL_VARIABLE_INIT_PREFIX +
            FaithfulMangleName(globalVar.GetPackageName()) + FaithfulMangleName(globalVar.GetSrcCodeIdentifier()) +
            ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX + ARENA_MANGLE_VOID_TY_SUFFIX
        if (let Some(value) <- deserializedVals.get(GLOBAL_VALUE_PREFIX + mangledName)) {
            return (value as Function).getOrThrow()
        }
        let funcType = builder.context.GetFuncTy(ArrayList<Type>(), builder.context.GetUnitTy())
        let fn = builder.CreateFunction(funcType, mangledName, srcCodeIdentifier: "",
            rawMangledName: mangledName, packageName: globalVar.GetPackageName())
        fn.SetDebugLocation(globalVar.GetDebugLocation())
        fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        fn.EnableAttr(Attribute.NO_REFLECT_INFO)
        fn.EnableAttr(Attribute.NO_INLINE)
        fn.EnableAttr(Attribute.COMPILER_ADD)
        fn.EnableAttr(Attribute.INITIALIZER)
        fn.EnableAttr(Attribute.NO_DEBUG_INFO)
        fn.EnableAttr(Attribute.CONST)
        let blockGroup = builder.CreateBlockGroup(fn)
        fn.InitBody(blockGroup)
        fn.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        let entry = builder.CreateBlock(blockGroup)
        blockGroup.SetEntryBlock(entry)
        let allocate = builder.CreateAllocate(builder.context.GetRefTy(builder.context.GetUnitTy()),
            builder.context.GetUnitTy(), entry)
        entry.AppendExpression(allocate)
        fn.SetReturnValue(RequireResult(allocate))
        return fn
    }

    // C++: CHIR/AST2CHIR/ASTPackage2CHIR.cpp:1004-1041.
    private func SetAnnotationTargets(customTypeDef: CustomTypeDef, decl: AstDecl): Unit {
        if (!decl.TestAttr(AstAttribute.IS_ANNOTATION)) {
            return
        }
        let classDef = (customTypeDef as ClassDef).getOrThrow()
        var annotation: Option<AstAnnotation> = None
        for (candidate in decl.GetAnnotationsOrNone().getOrThrow()) {
            if (candidate.kind == AstAnnotationKind.ANNOTATION) {
                annotation = Some(candidate)
                break
            }
        }
        let anno = annotation.getOrThrow()
        if (anno.args.isEmpty()) {
            classDef.SetAnnotationTargets(ArrayList<GlobalVar>())
        } else {
            let children = (anno.args[0].expr.getOrThrow() as AstArrayLit).getOrThrow().children
            let vars = ArrayList<GlobalVar>()
            for (index in 0..children.size) {
                let globalVar = CreateAnnotationTargetVar((decl as AstClassDecl).getOrThrow(), children[index], index)
                vars.add(globalVar)
                let initFunc = CreateInitFuncForAnnotationTargetVar(globalVar)
                globalVar.SetInitFunc(initFunc)
                initFuncsForConstVar.add(initFunc)
                annotationTargets[globalVar] = (decl, children[index])
            }
            classDef.SetAnnotationTargets(vars)
        }
    }

    private func MaybeSetCoreBuiltinClassTy(def: CustomTypeDef): Unit {
        if (let Some(classDef) <- (def as ClassDef)) {
            let ty = builder.context.GetClassTy(classDef, ArrayList<Type>())
            if (def.GetSrcCodeIdentifier() == "Object") {
                builder.context.SetObjectTy(ty)
            } else if (def.GetSrcCodeIdentifier() == "Any") {
                builder.context.SetAnyTy(ty)
            }
        }
    }

    private func TranslateAllCustomTypeTy(): Unit {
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

    private func BuildGenericTypeMapping(commonDecls: ArrayList<AstDecl>): HashMap<Int64, Type> {
        let commonGenericTy2specificGenericTy = HashMap<Int64, Type>()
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
                            (chirType.TranslateType(commonTypeArg) as GenericType).getOrThrow()
                        commonGenericTy2specificGenericTy[commonGenericTy.objectId] =
                            chirType.TranslateType(specificTypeArg)
                    }
                }
            }
        }
        return commonGenericTy2specificGenericTy
    }

    private func ConvertSpecificMemberMethods(chirPkg: Package, replaceGenericFunc: ConvertTypeFunc): Unit {
        let converter = PrivateTypeConverter(replaceGenericFunc, builder)
        let preVisit = { expr: Expression =>
            converter.VisitExpr(expr)
            VisitResult.CONTINUE
        }
        for (decl in chirPkg.GetExtends()) {
            if (!decl.TestAttr(Attribute.SPECIFIC)) {
                continue
            }
            for (funcDef in decl.GetMethods()) {
                if (!funcDef.TestAttr(Attribute.DESERIALIZED)) {
                    continue
                }
                if (!funcDef.IsFuncWithBody()) {
                    continue
                }
                if (funcDef.GetBody().isSome()) {
                    Visitor.Visit(funcDef, preVisit)
                }
                converter.VisitValue(funcDef)
            }
        }
    }

    private func CollectMethodNames(extendDef: ExtendDef): HashSet<String> {
        let names = HashSet<String>()
        for (method in extendDef.GetMethods()) {
            names.add(method.GetIdentifier())
        }
        return names
    }

    private func ProcessExtends(extends: ArrayList<ExtendDef>): ArrayList<ExtendDef> {
        let commonExtends = ArrayList<ExtendDef>()
        let specificExtends = ArrayList<ExtendDef>()
        for (ed in extends) {
            if (ed.TestAttr(Attribute.COMMON)) {
                commonExtends.add(ed)
            } else if (ed.TestAttr(Attribute.SPECIFIC)) {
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

        let commonToRemove = HashSet<Int64>()
        for (commonEd in commonExtends) {
            for (method in commonEd.GetMethods()) {
                if (specificMethodNames.contains(method.GetIdentifier())) {
                    commonToRemove.add(commonEd.nodeId)
                    break
                }
            }
        }

        var idx: Int64 = 0
        while (idx < extends.size) {
            if (commonToRemove.contains(extends[idx].nodeId)) {
                extends.remove(at: idx)
            } else {
                idx++
            }
        }
        return extends
    }

    private func ProcessExtendsByCommonDecl(extends: ArrayList<ExtendDef>,
        commonDecls: ArrayList<AstDecl>): ArrayList<ExtendDef> {
        let commonDeclMangledNames = HashSet<String>()
        for (commonDecl in commonDecls) {
            commonDeclMangledNames.add(commonDecl.mangledName)
        }

        var idx: Int64 = 0
        while (idx < extends.size) {
            let ed = extends[idx]
            if (ed.TestAttr(Attribute.COMMON) &&
                commonDeclMangledNames.contains(ed.GetIdentifierWithoutPrefix())) {
                extends.remove(at: idx)
            } else {
                idx++
            }
        }
        return extends
    }

    private func RemoveUnusedCJMPExtends(chirPkg: Package, commonDecls: ArrayList<AstDecl>): Unit {
        chirPkg.SetExtends(ProcessExtendsByCommonDecl(chirPkg.GetExtends(), commonDecls))
        chirPkg.SetImportedExtends(ProcessExtends(chirPkg.GetImportedExtends()))
    }

    private func ProcessCommonAndSpecificExtends(): Unit {
        if (!opts.IsCompilingCJMPSpecific()) {
            return
        }
        let commonDecls = CollectCommonMatchedDecls(ArrayList<ArrayList<AstDecl>>([
            importedNominalDecls, importedGenericInstantiatedNominalDecls, nominalDecls, genericNominalDecls]))
        let commonGenericTy2specificGenericTy = BuildGenericTypeMapping(commonDecls)
        if (!commonGenericTy2specificGenericTy.isEmpty()) {
            ConvertSpecificMemberMethods(CurrentPackage(), { ty: Type =>
                ReplaceRawGenericArgType(ty, commonGenericTy2specificGenericTy, builder)
            })
        }
        RemoveUnusedCJMPExtends(CurrentPackage(), commonDecls)
    }

    private func ProcessClassStructVarInits(trans: Translator): Unit {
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
                    if ((let Some(registry) <- mono) && !decl.TestAttr(AstAttribute.IMPORTED) &&
                        decl.TestAnyAttr(AstAttribute.COMMON, AstAttribute.SPECIFIC)) {
                        for (field in decl.GetMemberDeclPtrs() where field.astKind == ASTKind.VAR_DECL &&
                            !field.TestAttr(AstAttribute.STATIC) && trans.ShouldTranslateMember(decl, field)) {
                            registry.CheckFallbackBody(field)
                        }
                    }
                    trans.CreateClassStructDeclVarInit(decl)
                }
            }
        }
    }

    private func ParentIsOtherExtendGrandParent(parent: ClassType, curDef: ExtendDef): Bool {
        let extendDefs = curDef.GetExtendedType().getOrThrow().GetExtends(builder)
        let allGrandParents = HashMap<Int64, ClassType>()
        for (extendDef in extendDefs) {
            if (refEq(extendDef, curDef)) {
                continue
            }
            for (extendParent in extendDef.GetImplementedInterfaceTys()) {
                for (grandParent in extendParent.GetSuperTypesRecusively(builder)) {
                    allGrandParents[grandParent.objectId] = grandParent
                }
            }
        }
        if (allGrandParents.contains(parent.objectId)) {
            return true
        }
        let curParentTypeArgs = parent.GetGenericArgs()
        let curParentDef = parent.GetClassDef()
        for (grandParent in allGrandParents.values()) {
            if (!refEq(grandParent.GetClassDef(), curParentDef)) {
                continue
            }
            let grandParentTypeArgs = grandParent.GetGenericArgs()
            CJC_ASSERT(curParentTypeArgs.size == grandParentTypeArgs.size)
            for (idx in 0..curParentTypeArgs.size) {
                let typeArg1 = curParentTypeArgs[idx]
                let typeArg2 = grandParentTypeArgs[idx]
                if (!refEq(typeArg1, typeArg2) && !typeArg1.IsGeneric() && !typeArg2.IsGeneric()) {
                    return false
                }
            }
            return true
        }
        return false
    }

    private func UpdateExtendParent(): Unit {
        try (recorder = ProfileRecorder("TranslateNominalDecls", "UpdateExtendParent")) {
            for (customDef in CurrentPackage().GetAllCustomTypeDef()) {
                if (!customDef.IsExtend()) {
                    continue
                }
                let extendDef = (customDef as ExtendDef).getOrThrow()
                for (parent in extendDef.GetImplementedInterfaceTys()) {
                    if (ParentIsOtherExtendGrandParent(parent, extendDef)) {
                        extendDef.RemoveParent(parent)
                    }
                }
            }
        }
    }

    private func AttachCustomTypeGenericParams(decl: AstDecl): Unit {
        let def = chirType.GetGlobalNominalCache(decl)
        if (let Some(generic) <- decl.GetGeneric()) {
            for (param in generic.typeParameters) {
                if (let Some(paramAstTy) <- param.GetTy()) {
                    if (let Some(genericTy) <- (paramAstTy as AstGenericsTy)) {
                        if (let Some(paramTy) <- (chirType.TranslateType(genericTy) as GenericType)) {
                            AddGenericTypeParamIfMissing(def, paramTy)
                        }
                    }
                }
            }
        }
    }

    private func AddGenericTypeParamIfMissing(def: CustomTypeDef, paramTy: GenericType): Unit {
        for (existing in def.GetGenericTypeParams()) {
            if (existing.IsEqual(paramTy)) {
                return
            }
        }
        def.AddGenericTypeParam(paramTy)
    }

    private func AddGenericTypeParamIfMissing(fn: Function, paramTy: GenericType): Unit {
        for (existing in fn.GetGenericTypeParams()) {
            if (existing.IsEqual(paramTy)) {
                return
            }
        }
        fn.AddGenericTypeParam(paramTy)
    }

    private func AttachFunctionGenericParams(funcDecl: AstFuncDecl, fn: Function): Unit {
        if (let Some(generic) <- funcDecl.GetGeneric()) {
            let genericTys = ArrayList<AstGenericsTy>()
            for (param in generic.typeParameters) {
                if (let Some(paramAstTy) <- param.GetTy()) {
                    if (let Some(genericTy) <- (paramAstTy as AstGenericsTy)) {
                        if (let Some(paramTy) <- (chirType.TranslateType(genericTy) as GenericType)) {
                            AddGenericTypeParamIfMissing(fn, paramTy)
                            genericTys.add(genericTy)
                        }
                    }
                }
            }
            for (genericTy in genericTys) {
                chirType.FillGenericArgType(genericTy)
            }
        }
    }

    private func TranslateCustomTypeTyIfReady(decl: AstDecl): Option<Type> {
        if (decl.astKind == ASTKind.STRUCT_DECL || decl.astKind == ASTKind.CLASS_DECL ||
            decl.astKind == ASTKind.INTERFACE_DECL || decl.astKind == ASTKind.ENUM_DECL) {
            if (let Some(ty) <- decl.GetTy()) {
                let translated = chirType.TranslateType(ty)
                let customType = (translated.StripAllRefs() as CustomType).getOrThrow()
                chirType.GetGlobalNominalCache(decl).SetType(customType)
                return Some(translated)
            }
        }
        return None
    }

    private func TranslateNominalDecls(node: AstPackage): Unit {
        let trans = CreateTranslator()
        try (recorder = ProfileRecorder("TranslateNominalDecls", "SetGenericFuncMap")) {
            let _ = recorder
            trans.SetGenericFuncMap(BuildGenericFuncMap(node))
        }
        TranslateVecDecl(importedNominalDecls, trans)
        TranslateVecDecl(importedGenericInstantiatedNominalDecls, trans)
        TranslateVecDecl(nominalDecls, trans)
        TranslateVecDecl(genericNominalDecls, trans)
        ProcessCommonAndSpecificExtends()
        SetExtendInfo()
        UpdateExtendParent()
        ProcessClassStructVarInits(trans)
    }

    private func BuildGenericFuncMap(pkg: AstPackage): GenericFuncMap {
        let genericFuncMap = GenericFuncMap()
        for (decl in pkg.genericInstantiatedDecls) {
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

    private func SetExtendInfo(): Unit {
        try (recorder = ProfileRecorder("TranslateNominalDecls", "SetExtendInfo")) {
            for (customDef in CurrentPackage().GetAllCustomTypeDef()) {
                if (customDef.TestAttr(Attribute.GENERIC_INSTANTIATED)) {
                    continue
                }
                let extendDef = customDef as ExtendDef
                if (let None <- extendDef) {
                    continue
                }
                let ext = extendDef.getOrThrow()
                let extendedType = ext.GetExtendedType().getOrThrow()
                if (let Some(builtinType) <- (extendedType as BuiltinType)) {
                    GetBuiltinTypeWithVTable(builtinType, builder).AddExtend(ext)
                } else {
                    let customType = (extendedType as CustomType).getOrThrow()
                    let customTypeDef = customType.GetCustomTypeDef()
                    CJC_ASSERT(customTypeDef.GetCustomKind() != CustomDefKind.TYPE_EXTEND)
                    customTypeDef.AddExtend(ext)
                }
            }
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
                    if (fn.TestAttr(AstAttribute.GENERIC) && (let Some(manager) <- gim)) {
                        var insts = manager.GetInstantiatedDecls(fn)
                        if (insts.isEmpty()) {
                            if (let Some(genericDecl) <- fn.genericDecl) {
                                insts = manager.GetInstantiatedDecls(genericDecl)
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
        bodies: ArrayList<(AstDecl, Function, Option<TypeSubst>)>, workers: Int64): Unit {
        let workerCount = if (opts.disableLoweringConcurrency || opts.codegenDebugMode) { 1 } else { workers }
        let directPending = ArrayList<ArenaTranslator>()
        let fallbackPending = ArrayList<(AstDecl, Function)>()
        let items = ArrayList<(AstDecl, Function, Option<TypeSubst>)>()
        let scheduled = HashSet<FuncId>()
        let rootIds = HashSet<Int64>()
        for ((decl, fn, activeSubst) in bodies) {
            let id = arena.typeArena.ImportFunctionDecl(fn)
            if (arena.HasBody(id) || !scheduled.add(id)) { continue }
            items.add((decl, fn, activeSubst))
            if (activeSubst.isNone()) { rootIds.add(decl.objectId) }
        }
        let itemCount = items.size
        let seenGenericFuncs = HashSet<Int64>()
        let tryDirectPreFilter = mono.isNone() && kind != IncreKind.INCR
        let directOutput = ArrayList<Option<ChirFuncArena>>()
        var preFilter: Option<Array<Bool>> = None
        if (workerCount > 1 && itemCount > 1) {
            let discovered = Array<Option<ArrayList<AstFuncDecl>>>(itemCount, repeat: None)
            let canPrepare = Array<Bool>(itemCount, repeat: false)
            let activeWorkers = min(workerCount, itemCount)
            let nextIdx = AtomicInt64(0)
            let tasks = Array<Future<Unit>>(activeWorkers, { _ =>
                spawn {
                    while (true) {
                        let start = nextIdx.fetchAdd(16)
                        if (start >= itemCount) { break }
                        let end = min(start + 16, itemCount)
                        for (i in start..end) {
                            let (decl, fn, activeSubst) = items[i]
                            if (activeSubst.isNone()) {
                                discovered[i] = DiscoverLoweringGenericBounds(decl, rootIds, localVisits: true)
                            }
                            if (tryDirectPreFilter) {
                                canPrepare[i] = ArenaTranslator.CanPrepare(decl, fn, opts)
                            }
                        }
                    }
                }
            })
            var firstError: Option<Exception> = None
            for (task in tasks) {
                try { task.get() } catch (e: Exception) {
                    if (firstError.isNone()) { firstError = Some(e) }
                }
            }
            if (let Some(e) <- firstError) { throw e }
            for (i in 0..itemCount) {
                if (let Some(fns) <- discovered[i]) {
                    for (fnDecl in fns) { ApplyLoweringGenericBounds(fnDecl, seenGenericFuncs) }
                }
            }
            if (tryDirectPreFilter) { preFilter = Some(canPrepare) }
        } else {
            let sharedSeen = HashSet<Int64>()
            for ((decl, _, activeSubst) in items) {
                if (activeSubst.isNone()) {
                    if (let Some(fns) <- DiscoverLoweringGenericBounds(decl, rootIds, sharedSeen: Some(sharedSeen))) {
                        for (fnDecl in fns) { ApplyLoweringGenericBounds(fnDecl, seenGenericFuncs) }
                    }
                }
            }
        }
        // Prepare and run one fixed window of items at a time, so only that window's
        // prepare-time tables are alive at once. Items are still prepared in list order
        // and every body is published in the single ordered pass below, which keeps
        // string and declaration interning identical to preparing the whole list first.
        var lo = 0i64
        while (true) {
            let hi = ArenaDirectBatchEnd(lo, itemCount, ARENA_A2C_DIRECT_BATCH)
            try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C Prepare")) {
                PrepareDirectWindow(arena, items, lo, hi, preFilter, directPending, fallbackPending)
            }
            try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C PublishDirect")) {
                RunDirectBatch(directPending, directOutput, workerCount)
            }
            lo = hi
            if (lo >= itemCount) { break }
        }
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C PublishDirect")) {
            PublishDirect(arena, directPending, directOutput, fallbackPending)
        }
        try (recorder = ProfileRecorder("AST to CHIR Translation", "A2C FallbackBodies")) {
            TranslateFallbackBodies(arena, fallbackPending, workerCount)
        }
    }

    private func TranslateFallbackBodies(arena: ChirArenaPackage,
        fallbackPending: ArrayList<(AstDecl, Function)>, workerCount: Int64): Unit {
        let filtered = ArrayList<(AstDecl, Function)>()
        let seen = HashSet<FuncId>()
        for ((decl, fn) in fallbackPending) {
            let id = arena.typeArena.ImportFunctionDecl(fn)
            if (!arena.HasBody(id) && seen.add(id)) {
                if (let Some(registry) <- mono) { registry.CheckFallbackBody(decl) }
                filtered.add((decl, fn))
            }
        }
        if (filtered.isEmpty()) { return }
        if (workerCount <= 1 || filtered.size <= 1) {
            for ((decl, fn) in filtered) {
                let id = arena.typeArena.ImportFunctionDecl(fn)
                if (arena.HasBody(id)) { continue }
                TranslateFallbackDecl(arena, decl, fn)
            }
            return
        }
        let snapshotPkgInit = CurrentPackage().GetPackageInitFunc()
        let snapshotBaseExcTy = ResolveBaseExceptionObjectType()
        builder.context.MergeTypes()
        let ownerThreadId = Thread.currentThread.id
        let knownStrings = HashSet<String>()
        var batchStart: Int64 = 0
        while (batchStart < filtered.size) {
            let baseOffset = batchStart
            let batchEnd = min(baseOffset + FALLBACK_BATCH_SIZE, filtered.size)
            let batchLen = batchEnd - baseOffset
            let activeWorkers = min(workerCount, batchLen)
            let slots = Array<FallbackBodySlot>(batchLen, { _ => FallbackBodySlot() })
            let workerChirTypes = Array<Option<CHIRType>>(activeWorkers, repeat: None)
            let publishArmed = AtomicBool(false)
            let newWorker = builder.FunctionWorkerFactory({ =>
                publishArmed.load() && Thread.currentThread.id == ownerThreadId
            })
            let initialCompileTimeMark = builder.GetCompileTimeValueMark()
            let extraFuncs = ArrayList<(Function, Int64)>()
            var canSkip = true
            for (k in 0..batchLen) {
                if (filtered[baseOffset + k][1].GetBody().map({ b => !b.GetBlocksRef().isEmpty() }) ?? false) {
                    canSkip = false
                    break
                }
            }
            let canSkipSharedUsers = canSkip
            try {
                // Step A: Parallel legacy translation, CONST flagging, FlatForInExpr, and read-only Prepare scan.
                arena.typeArena.WithReadOnlyTypes({ =>
                    builder.context.WithFunctionWorkers({ =>
                        let nextIdx = AtomicInt64(0)
                        let workers = Array<Future<Unit>>(activeWorkers, { w =>
                            let workerBuilder = newWorker(w)
                            let workerChirType = chirType.Fork(workerBuilder)
                            workerChirTypes[w] = Some(workerChirType)
                            spawn {
                                let runLoop = { =>
                                    while (true) {
                                        let k = nextIdx.fetchAdd(1)
                                        if (k >= batchLen) { break }
                                        let (decl, fn) = filtered[baseOffset + k]
                                        let localUnreach = HashMap<Block, Expression>()
                                        workerBuilder.SetCompileTimeValueMark(initialCompileTimeMark)
                                        let trans = CreateWorkerTranslator(workerBuilder, workerChirType, localUnreach,
                                            snapshotPkgInit, snapshotBaseExcTy)
                                        trans.SetTopLevel(decl)
                                        let _ = Translator.TranslateASTNode(decl, trans)
                                        if (let Some(group) <- fn.GetBody()) {
                                            if (fn.TestAttr(Attribute.CONST)) { SetCompileTimeValueFlagRecursively(group) }
                                            FlatForInExpr(workerBuilder).RunOnFunc(fn)
                                            slots[k].prepDelta = Some(ChirArenaImporter.ScanForPrepare(fn, arena, knownStrings))
                                        }
                                        for (v in workerBuilder.GetUnpublishedValues()) {
                                            if (let Some(extraFn) <- (v as Function)) {
                                                if (let Some(extraGroup) <- extraFn.GetBody()) {
                                                    if (extraFn.TestAttr(Attribute.CONST)) {
                                                        SetCompileTimeValueFlagRecursively(extraGroup)
                                                    }
                                                    FlatForInExpr(workerBuilder).RunOnFunc(extraFn)
                                                    let map = if (let Some(existing) <- slots[k].extraDeltas) {
                                                        existing
                                                    } else {
                                                        let fresh = HashMap<Int64, PreparedDelta>()
                                                        slots[k].extraDeltas = Some(fresh)
                                                        fresh
                                                    }
                                                    map[extraFn.nodeId] = ChirArenaImporter.ScanForPrepare(extraFn, arena, knownStrings)
                                                }
                                            }
                                        }
                                        slots[k].publish = workerBuilder.FinishFunction()
                                        slots[k].maybeUnreachable = localUnreach
                                    }
                                }
                                if (canSkipSharedUsers) { WithSkipSharedUserTracking(runLoop) } else { runLoop() }
                            }
                        })
                        var firstError: Option<Exception> = None
                        for (worker in workers) {
                            try { worker.get() } catch (e: Exception) {
                                if (firstError.isNone()) { firstError = Some(e) }
                            }
                        }
                        if (let Some(e) <- firstError) { throw e }
                    })
                })

                // Step B: Deterministic merge, ordered delta commit, parallel arena import, and serial publish.
                for (w in 0..activeWorkers) {
                    if (let Some(wt) <- workerChirTypes[w]) { chirType.MergeFrom(wt) }
                }
                builder.context.MergeTypes()

                publishArmed.store(true)
                let pkgFunctions = CurrentPackage().GetGlobalFunctionsRef()
                let contextValues = builder.context.GetAllocatedValues()
                let toImport = ArrayList<(Function, Int64, Option<PreparedDelta>)>()
                for (k in 0..batchLen) {
                    let oldFuncCount = pkgFunctions.size
                    if (let Some(publish) <- slots[k].publish) {
                        let start = contextValues.size
                        builder.context.SetMergedPtrKeySink(Some(slots[k].mergedPtrGroupIds))
                        try {
                            publish()
                        } finally {
                            builder.context.SetMergedPtrKeySink(None)
                        }
                        ArenaCompactLambdaParams(contextValues, start)
                    }
                    let (_, fn) = filtered[baseOffset + k]
                    if (fn.GetBody().isSome()) {
                        toImport.add((fn, k, slots[k].prepDelta))
                    }
                    for (fi in oldFuncCount..pkgFunctions.size) {
                        let extraFn = pkgFunctions[fi]
                        extraFuncs.add((extraFn, k))
                        if (extraFn.GetBody().isSome()) {
                            let extraDelta: Option<PreparedDelta> = if (let Some(map) <- slots[k].extraDeltas) {
                                map.get(extraFn.nodeId)
                            } else { None }
                            toImport.add((extraFn, k, extraDelta))
                        }
                    }
                }

                let importCount = toImport.size
                let importIds = Array<FuncId>(importCount, repeat: ARENA_INVALID_ID)
                for (j in 0..importCount) {
                    let (fn, _, deltaOpt) = toImport[j]
                    let id = arena.FindFunctionId(fn) ?? arena.typeArena.ImportFunctionDecl(fn)
                    importIds[j] = id
                    var declaration = arena.typeArena.ReadFunction(id)
                    if (!declaration.defined) {
                        declaration.defined = true
                        let attrs = fn.SnapshotAttrs()
                        declaration.attrBits = attrs.GetRawAttrs()
                        declaration.attrHigh = attrs.GetHiAttrs()
                        arena.typeArena.SetFunction(id, declaration)
                    }
                    if (let Some(delta) <- deltaOpt) {
                        ChirArenaImporter.CommitPreparedDelta(delta, arena, knownStrings)
                    } else {
                        ChirArenaImporter.PrepareFunction(fn, arena)
                    }
                }

                let importedBodies = Array<Option<ChirFuncArena>>(importCount, repeat: None)
                let importedMat = Array<Option<(ChirFuncArena, Array<Value>, Array<Expression>)>>(importCount, repeat: None)
                if (importCount > 0) {
                    arena.typeArena.WithReadOnlyTypes({ =>
                        let importWorkers = min(activeWorkers, importCount)
                        if (importWorkers <= 1) {
                            for (j in 0..importCount) {
                                let (fn, slotIdx, _) = toImport[j]
                                if (slots[slotIdx].maybeUnreachable.isEmpty()) {
                                    importedBodies[j] = Some(ChirArenaImporter.ImportPreparedFunction(fn, arena,
                                        skipSharedUserOrder: canSkipSharedUsers))
                                } else {
                                    importedMat[j] = Some(ChirArenaImporter.ImportPreparedForMaterialization(fn, arena,
                                        skipSharedUserOrder: canSkipSharedUsers))
                                }
                            }
                        } else {
                            let nextImport = AtomicInt64(0)
                            let workers = Array<Future<Unit>>(importWorkers, { _ =>
                                spawn {
                                    while (true) {
                                        let j = nextImport.fetchAdd(1)
                                        if (j >= importCount) { break }
                                        let (fn, slotIdx, _) = toImport[j]
                                        if (slots[slotIdx].maybeUnreachable.isEmpty()) {
                                            importedBodies[j] = Some(ChirArenaImporter.ImportPreparedFunction(fn, arena,
                                                skipSharedUserOrder: canSkipSharedUsers))
                                        } else {
                                            importedMat[j] = Some(ChirArenaImporter.ImportPreparedForMaterialization(fn, arena,
                                                skipSharedUserOrder: canSkipSharedUsers))
                                        }
                                    }
                                }
                            })
                            var importError: Option<Exception> = None
                            for (worker in workers) {
                                try { worker.get() } catch (e: Exception) {
                                    if (importError.isNone()) { importError = Some(e) }
                                }
                            }
                            if (let Some(e) <- importError) { throw e }
                        }
                    })
                }

                for (j in 0..importCount) {
                    let (fn, slotIdx, _) = toImport[j]
                    let id = importIds[j]
                    if (let Some((body, values, expressions)) <- importedMat[j]) {
                        ApplyMaybeUnreachable(arena, id, body, values, expressions, slots[slotIdx].maybeUnreachable)
                        PublishBody(arena, body)
                        arena.RecordDefinedDeclaration(id, fn)
                    } else {
                        let body = importedBodies[j].getOrThrow()
                        PublishBody(arena, body)
                        arena.RecordDefinedDeclaration(id, fn)
                    }
                }
                fallbackTranslatedCount += batchLen
            } finally {
                let takenBySlot = Array<ArrayList<ArrayList<Base>>>(batchLen, { k =>
                    builder.context.TakeAllocatedPtrsByIds(slots[k].mergedPtrGroupIds)
                })
                let extraBySlot = Array<ArrayList<Function>>(batchLen, { _ => ArrayList<Function>() })
                for ((extraFn, slotIdx) in extraFuncs) { extraBySlot[slotIdx].add(extraFn) }
                let releaseSlot = { k: Int64 =>
                    let (_, fn) = filtered[baseOffset + k]
                    let taken = takenBySlot[k]
                    if (!taken.isEmpty()) {
                        if (let Some(group) <- fn.GetBody()) { CHIRContext.ClearBlocksAndGroupFast(group) }
                        for (extraFn in extraBySlot[k]) {
                            if (let Some(extraGroup) <- extraFn.GetBody()) {
                                CHIRContext.ClearBlocksAndGroupFast(extraGroup)
                            }
                        }
                        CHIRContext.FreeDetachedPtrLists(taken, skipSharedUsers: canSkipSharedUsers)
                        fn.DestroyFuncBody()
                        for (extraFn in extraBySlot[k]) { extraFn.DestroyFuncBody() }
                    } else {
                        let releaseEmpty = { =>
                            ChirArenaImporter.ReleaseLegacyBody(fn, None)
                            for (extraFn in extraBySlot[k]) { ChirArenaImporter.ReleaseLegacyBody(extraFn, None) }
                        }
                        if (canSkipSharedUsers) { WithSkipSharedUserTracking(releaseEmpty) } else { releaseEmpty() }
                    }
                }
                if (activeWorkers <= 1) {
                    for (k in 0..batchLen) { releaseSlot(k) }
                } else {
                    let nextRelease = AtomicInt64(0)
                    let releaseWorkers = Array<Future<Unit>>(activeWorkers, { _ =>
                        spawn {
                            while (true) {
                                let k = nextRelease.fetchAdd(1)
                                if (k >= batchLen) { break }
                                releaseSlot(k)
                            }
                        }
                    })
                    var releaseError: Option<Exception> = None
                    for (worker in releaseWorkers) {
                        try { worker.get() } catch (e: Exception) {
                            if (releaseError.isNone()) { releaseError = Some(e) }
                        }
                    }
                    if (let Some(e) <- releaseError) { throw e }
                }
            }
            batchStart = batchEnd
        }
    }

    private func TranslateFallbackDecl(arena: ChirArenaPackage, decl: AstDecl, fn: Function): Unit {
        if (let Some(registry) <- mono) { registry.CheckFallbackBody(decl) }
        // Compatibility for AST forms or compilation modes the direct translator cannot represent yet.
        let canSkipShared = !(fn.GetBody().map({ b => !b.GetBlocksRef().isEmpty() }) ?? false)
        let runDecl = { =>
            let oldCount = CurrentPackage().GetGlobalFunctionsRef().size
            let trans = CreateTranslator()
            trans.SetTopLevel(decl)
            var published = false
            try {
                let _ = Translator.TranslateASTNode(decl, trans)
                MergeColdAllocations()
                PublishFallback(arena, fn, skipSharedUserOrder: canSkipShared)
                let functions = CurrentPackage().GetGlobalFunctionsRef()
                for (i in oldCount..functions.size) {
                    PublishFallback(arena, functions[i], skipSharedUserOrder: canSkipShared)
                }
                fallbackTranslatedCount++
                published = true
            } finally {
                if (!published) { maybeUnreachable.clear() }
                MergeColdAllocations()
                ChirArenaImporter.ReleaseLegacyBody(fn, Some(builder.context))
                ReleaseNewLegacyBodies(oldCount)
            }
        }
        if (canSkipShared) { WithSkipSharedUserTracking(runDecl) } else { runDecl() }
    }

    private func ReleaseNewLegacyBodies(oldCount: Int64): Unit {
        let functions = CurrentPackage().GetGlobalFunctionsRef()
        for (i in oldCount..functions.size) {
            ChirArenaImporter.ReleaseLegacyBody(functions[i], Some(builder.context))
        }
    }

    // Prepares items [lo, hi) in list order. A pre-filter verdict computed by the
    // parallel pre-pass replaces the translator's own admission check.
    private func PrepareDirectWindow(arena: ChirArenaPackage,
        items: ArrayList<(AstDecl, Function, Option<TypeSubst>)>, lo: Int64, hi: Int64,
        preFilter: Option<Array<Bool>>, directPending: ArrayList<ArenaTranslator>,
        fallbackPending: ArrayList<(AstDecl, Function)>): Unit {
        for (i in lo..hi) {
            let (decl, fn, activeSubst) = items[i]
            let admitted = match (preFilter) {
                case Some(flags) => flags[i]
                case None => true
            }
            if ((activeSubst.isSome() || kind != IncreKind.INCR) && admitted &&
                (let Some(native) <- ArenaTranslator.Prepare(decl, fn, arena.typeArena, chirType,
                    builder.context, globalCache, opts, mono: mono, activeSubst: activeSubst,
                    preFiltered: preFilter.isSome()))) {
                directPending.add(native)
                continue
            }
            if (activeSubst.isSome()) {
                throw IllegalStateException("cannot prepare arena specialization " + fn.GetIdentifier())
            }
            if (let Some(registry) <- mono) { registry.CheckFallbackBody(decl) }
            fallbackPending.add((decl, fn))
        }
    }

    // Runs the translators prepared since the previous call and drops their
    // prepare-time tables. `output` stays index-aligned with `pending`, so the
    // publish pass still walks every translator in preparation order.
    private func RunDirectBatch(pending: ArrayList<ArenaTranslator>,
        output: ArrayList<Option<ChirFuncArena>>, workerCount: Int64): Unit {
        let start = output.size
        let total = pending.size - start
        if (total <= 0) { return }
        let results = Array<Option<ChirFuncArena>>(total, repeat: None)
        let count = min(workerCount, total)
        if (count <= 1) {
            for (i in 0..total) {
                let work = pending[start + i]
                results[i] = work.Run()
                work.ReleasePrepared()
            }
        } else {
            let nextIdx = AtomicInt64(0)
            let workers = Array<Future<Unit>>(count, { _ =>
                spawn {
                    while (true) {
                        let i = nextIdx.fetchAdd(1)
                        if (i >= total) { break }
                        let work = pending[start + i]
                        results[i] = work.Run()
                        work.ReleasePrepared()
                    }
                }
            })
            var error: Option<Exception> = None
            for (worker in workers) {
                try { worker.get() } catch (e: Exception) {
                    if (error.isNone()) { error = Some(e) }
                }
            }
            if (let Some(e) <- error) { throw e }
        }
        for (result in results) { output.add(result) }
    }

    private func PublishDirect(arena: ChirArenaPackage, pending: ArrayList<ArenaTranslator>,
        output: ArrayList<Option<ChirFuncArena>>, fallbackPending: ArrayList<(AstDecl, Function)>): Unit {
        let total = pending.size
        for (i in 0..total) {
            let work = pending[i]
            if (arena.HasBody(arena.typeArena.PreparedFunction(work.shell))) { continue }
            if (let Some(body) <- output[i]) {
                PublishDirectBody(arena, work, body)
            } else {
                if (work.activeSubst.isSome()) {
                    throw IllegalStateException("cannot lower arena specialization " + work.shell.GetIdentifier())
                }
                fallbackPending.add((work.decl, work.shell))
            }
        }
        pending.clear()
        output.clear()
    }

    private func PublishDirectBody(arena: ChirArenaPackage, work: ArenaTranslator, body: ChirFuncArena): Unit {
        work.PublishMetadata(arena)
        PublishBody(arena, body)
        directTranslatedCount++
        arena.RecordDefinedDeclaration(body.FunctionId(), work.shell)
        ChirArenaImporter.ReleaseLegacyBody(work.shell, Some(builder.context))
    }

    private func PublishBody(arena: ChirArenaPackage, body: ChirFuncArena): Unit {
        if (chirWFC) {
            ChirArenaVerifier.Verify(body)
            VerifyArenaASTTerminators(body)
        }
        arena.AddFunctionBody(body.FunctionId(), body)
    }

    private func ApplyMaybeUnreachable(arena: ChirArenaPackage, id: FuncId, body: ChirFuncArena,
        values: Array<Value>, expressions: Array<Expression>,
        pendingUnreachable: HashMap<Block, Expression>): Unit {
        let index = HashMap<Int64, ExprId>()
        for (i in 0..expressions.size) { index[expressions[i].nodeId] = UInt32(i) }
        for (i in 0..values.size) {
            if (let Some(block) <- (values[i] as Block)) {
                if (let Some(term) <- pendingUnreachable.remove(block)) {
                    if (let Some(expr) <- index.get(term.nodeId)) {
                        let blockId = body.ReadValue(body.ValueIdAt(UInt32(i))).meta
                        arena.maybeUnreachable[(UInt64(id) << 32) | UInt64(blockId)] = expr
                    }
                }
            }
        }
    }

    private func PublishFallback(arena: ChirArenaPackage, fn: Function,
        skipSharedUserOrder!: Bool = false): Unit {
        if (let Some(group) <- fn.GetBody()) {
            let id = arena.FindFunctionId(fn) ?? arena.typeArena.ImportFunctionDecl(fn)
            var declaration = arena.typeArena.ReadFunction(id)
            if (!declaration.defined) {
                declaration.defined = true
                let attrs = fn.SnapshotAttrs()
                declaration.attrBits = attrs.GetRawAttrs()
                declaration.attrHigh = attrs.GetHiAttrs()
                arena.typeArena.SetFunction(id, declaration)
            }
            try {
                if (fn.TestAttr(Attribute.CONST)) { SetCompileTimeValueFlagRecursively(group) }
                FlatForInExpr(builder).RunOnFunc(fn)
                MergeColdAllocations()
                ChirArenaImporter.PrepareFunction(fn, arena)
                if (maybeUnreachable.isEmpty()) {
                    PublishBody(arena, ChirArenaImporter.ImportPreparedFunction(fn, arena,
                        skipSharedUserOrder: skipSharedUserOrder))
                } else {
                    let (body, values, expressions) = ChirArenaImporter.ImportPreparedForMaterialization(fn, arena,
                        skipSharedUserOrder: skipSharedUserOrder)
                    ApplyMaybeUnreachable(arena, id, body, values, expressions, maybeUnreachable)
                    PublishBody(arena, body)
                }
                arena.RecordDefinedDeclaration(id, fn)
            } finally {
                ChirArenaImporter.ReleaseLegacyBody(fn, Some(builder.context))
            }
        }
    }

    // C++: CHIR/AST2CHIR/AST2CHIR.cpp:365-390.
    private func TranslateAnnotationRelatedDecls(arena: ChirArenaPackage): Unit {
        for ((globalVar, (decl, expr)) in annotationTargets) {
            let initFunc = globalVar.GetInitFunc().getOrThrow()
            if ((kind != IncreKind.INCR &&
                (let Some(work) <- ArenaTranslator.PrepareAnnotationTarget(decl, expr, globalVar, initFunc,
                    arena.typeArena, chirType, builder.context, globalCache, opts, mono: mono))) &&
                (let Some(body) <- work.Run())) {
                PublishDirectBody(arena, work, body)
                continue
            }
            if (let Some(registry) <- mono) { registry.CheckFallbackBody(expr) }
            let entry = initFunc.GetBody().getOrThrow().GetEntryBlock().getOrThrow()
            let trans = CreateTranslator()
            trans.SetCurrentBlock(entry)
            let value = Translator.TranslateASTNode(expr, trans).getOrThrow()
            let parentBlock = trans.GetCurrentBlock()
            let store = builder.CreateStore(value, globalVar, parentBlock)
            parentBlock.AppendExpression(store)
            store.SetDebugLocation(globalVar.GetDebugLocation())
            CJC_ASSERT(parentBlock.GetTerminator().isNone())
            let createdExpression2202 = builder.CreateExit(None, parentBlock)
            parentBlock.AppendExpression(createdExpression2202)
            fallbackTranslatedCount++
        }
        for ((decl, funcDef) in annoFactoryFuncs) {
            let trans = CreateTranslator()
            trans.SetTopLevel(decl)
            trans.TranslateAnnoFactoryFuncBody(decl, funcDef)
        }
    }

    private func NeedTranslate(decl: AstDecl): Bool {
        return !noNeedToTranslateDecls.contains(decl)
    }

    private func SetCompileTimeValueFlagRecursively(body: BlockGroup): Unit {
        for (block in body.GetBlocksRef()) {
            for (expr in block.GetExpressionsRef()) {
                if (let Some(lambda) <- (expr as Lambda)) {
                    lambda.SetCompileTimeValue()
                    if (let Some(lambdaBody) <- lambda.GetBody()) {
                        SetCompileTimeValueFlagRecursively(lambdaBody)
                    }
                } else {
                    for (blockGroup in expr.GetBlockGroups()) {
                        SetCompileTimeValueFlagRecursively(blockGroup)
                    }
                }
            }
        }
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
            let skippedStaticVarInCHIR = (skippedStaticVarValue.getOrThrow() as GlobalVar).getOrThrow()
            let outerDecl = skippedStaticVar.outerDecl.getOrThrow()
            let staticInitInfo = staticInitFuncInfoMap.Get(outerDecl).getOrThrow()
            let staticInitFuncInCHIR = (globalCache.Get(staticInitInfo.staticInitFunc) as Function).getOrThrow()
            skippedStaticVarInCHIR.SetInitFunc(staticInitFuncInCHIR)
        }
    }

    private func TranslateVecDecl(decls: ArrayList<AstDecl>, trans: Translator): Unit {
        for (decl in decls) {
            if (noNeedToTranslateDecls.contains(decl)) {
                continue
            }
            let _ = Translator.TranslateASTNode(decl, trans)
        }
    }

    private func TryToDeserializeCHIR(): Bool {
        CJC_ASSERT(!opts.commonPartChirs.isEmpty())
        let phase = CoreBox<ToCHIRPhase>(ToCHIRPhase.RAW)
        var success = true
        for (chirFile in opts.commonPartChirs) {
            success = CHIRDeserializer.Deserialize(chirFile, builder, phase, compilePlatform: true) && success
        }
        return success
    }

    private func BuildDeserializedTable(): Unit {
        for (def in CurrentPackage().GetAllCustomTypeDef()) {
            let identifier = def.GetIdentifier()
            if (!deserializedDefs.contains(identifier)) {
                deserializedDefs.add(identifier, def)
            }
        }
        for (globalVar in CurrentPackage().GetGlobalVars()) {
            let identifier = globalVar.GetIdentifier()
            if (!deserializedVals.contains(identifier)) {
                deserializedVals.add(identifier, globalVar)
            }
        }
        for (fn in CurrentPackage().GetGlobalFunctions(includePureAbstract: true)) {
            let identifier = if (fn.TestAttr(Attribute.FOREIGN)) {
                fn.GetRawMangledName()
            } else {
                fn.GetIdentifier()
            }
            if (!deserializedVals.contains(identifier)) {
                deserializedVals.add(identifier, fn)
            }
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

    private func TryGetDeserialized<T>(decl: AstDecl): Option<T> where T <: Base {
        if (!MaybeDeserialized(decl)) {
            return None
        }
        let key = if (decl.TestAttr(AstAttribute.FOREIGN) && decl.IsFunc()) {
            decl.rawMangleName
        } else {
            GLOBAL_VALUE_PREFIX + decl.mangledName
        }
        var result: Option<T> = None
        if (let Some(def) <- deserializedDefs.get(key)) {
            result = def as T
        }
        if (result.isNone()) {
            if (let Some(value) <- deserializedVals.get(key)) {
                result = value as T
            }
        }
        if (result.isSome() && !decl.TestAttr(AstAttribute.SPECIFIC) &&
            !(decl.TestAttr(AstAttribute.COMMON) && decl.TestAttr(AstAttribute.IMPORTED))) {
            noNeedToTranslateDecls.add(decl)
        }
        return result
    }

    private func CreateTranslator(): Translator {
        return Translator(builder, chirType, globalCache, localConstVars: localConstVars, localConstFuncs: localConstFuncs,
            deserializedVals: deserializedVals, gim: gim, overrideSrcFuncResolver: overrideSrcFuncResolver, opts: opts,
            increKind: kind,
            annoFactoryFuncs: annoFactoryFuncs,
            maybeUnreachable: maybeUnreachable,
            isComputingAnnos: isComputingAnnos,
            initFuncsForAnnoFactory: initFuncsForAnnoFactory)
    }

    private func ResolveBaseExceptionObjectType(): Option<Type> {
        if (let Some(objectTy) <- builder.context.GetObjectTy()) {
            return Some(builder.context.GetRefTy(objectTy))
        }
        if (let Some(anyTy) <- builder.context.GetAnyTy()) {
            return Some(builder.context.GetRefTy(anyTy))
        }
        for (classDef in CurrentPackage().GetAllClassDef()) {
            if (classDef.GetPackageName() == "std.core" && classDef.GetSrcCodeIdentifier() == "Object") {
                return Some(builder.context.GetRefTy(builder.context.GetClassTy(classDef, ArrayList<Type>())))
            }
        }
        for (classDef0 in CurrentPackage().GetAllClassDef()) {
            if (classDef0.GetSrcCodeIdentifier() == "Object") {
                return Some(builder.context.GetRefTy(builder.context.GetClassTy(classDef0, ArrayList<Type>())))
            }
        }
        return None
    }

    private func CreateWorkerTranslator(workerBuilder: CHIRBuilder, workerChirType: CHIRType,
        localMaybeUnreachable: HashMap<Block, Expression>, snapshotPkgInit: Option<Function>,
        snapshotBaseExcTy: Option<Type>): Translator {
        return Translator(workerBuilder, workerChirType, globalCache, localConstVars: localConstVars,
            localConstFuncs: localConstFuncs, deserializedVals: deserializedVals, gim: gim,
            overrideSrcFuncResolver: overrideSrcFuncResolver, opts: opts, increKind: kind,
            annoFactoryFuncs: annoFactoryFuncs, maybeUnreachable: localMaybeUnreachable,
            isComputingAnnos: isComputingAnnos, initFuncsForAnnoFactory: initFuncsForAnnoFactory,
            packageInitFunc: snapshotPkgInit, baseExceptionObjectTy: snapshotBaseExcTy,
            usePackageSnapshots: true)
    }

    private func GlobalDeclAnalysis(pkg: AstPackage, workers: Int64): ArrayList<ArenaInitFileVars> {
        let funcsAndVars = ElementList()
        let fileAndVarMap = ArrayList<ArenaInitFileVars>()
        funcsAndVarsDepMap = ArenaDeclDepMap()
        localConstVarsDepMap = ArenaDeclDepMap()
        CollectStaticInitFuncInfo()
        CollectFuncsAndVars(funcsAndVars, fileAndVarMap)
        CollectLocalConstFuncAndVars(pkg, workers)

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
            if (funcDecl.TestAttr(AstAttribute.MAIN_ENTRY) || funcDecl.identifier.Val() == MAIN_INVOKE) {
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

    private func GetOuterDecl(decl: AstDecl): Option<AstDecl> {
        if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
            if (let Some(ownerFunc) <- funcDecl.ownerFunc) {
                return ownerFunc.outerDecl
            }
        }
        return decl.outerDecl
    }

    private func IsLocalFunc(funcDecl: AstFuncDecl): Bool {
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
        let activeWorkers = min(workers, total)
        let nextIdx = AtomicInt64(0)
        let tasks = Array<Future<Unit>>(activeWorkers, { _ =>
            spawn {
                while (true) {
                    let start = nextIdx.fetchAdd(16)
                    if (start >= total) { break }
                    let end = min(start + 16, total)
                    for (i in start..end) {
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
                }
            }
        })
        var firstError: Option<Exception> = None
        for (task in tasks) {
            try { task.get() } catch (e: Exception) {
                if (firstError.isNone()) { firstError = Some(e) }
            }
        }
        if (let Some(e) <- firstError) { throw e }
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

    private func CollectLocalConstFuncAndVars(pkg: AstPackage, workers: Int64): Unit {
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
        for (decl in pkg.genericInstantiatedDecls) {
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

    private func WillCompile(decl: AstVarDecl): Bool {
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
                FlattenGlobalVarWithPatternDecl(RequirePattern(varWithPattern.irrefutablePattern,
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
            let file = decl.curFile.getOrThrow()
            if (!fileDependencyMap.Contains(file)) {
                fileDependencyMap.InitDeps(file)
            }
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
        let activeWorkers = min(workers, total)
        let nextIdx = AtomicInt64(0)
        let tasks = Array<Future<Unit>>(activeWorkers, { _ =>
            spawn {
                while (true) {
                    let start = nextIdx.fetchAdd(16)
                    if (start >= total) { break }
                    let end = min(start + 16, total)
                    for (i in start..end) {
                        let node = nodes[i]
                        if (let Some(varDecl) <- (node as AstVarDecl)) {
                            if (varDecl.TestAttr(AstAttribute.STATIC) && !varDecl.TestAttr(AstAttribute.DEFAULT)) {
                                continue
                            }
                        }
                        results[i] = Some(CollectDirectDependencies(node, candidateSet, globalVarSet,
                            patternOwnerMap, localVisits: true))
                    }
                }
            }
        })
        var firstError: Option<Exception> = None
        for (task in tasks) {
            try { task.get() } catch (e: Exception) {
                if (firstError.isNone()) { firstError = Some(e) }
            }
        }
        if (let Some(e) <- firstError) { throw e }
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
                if (rootFile == depFile) {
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
                        diagValue.Diagnose(BasicDiagKind.chir_used_before_initialization,
                            args: [BasicDiagArgument(dep.identifier.Val())]).Emit()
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
                if (let Some(manager) <- gim && funcDecl.TestAttr(AstAttribute.GENERIC)) {
                    for (instance in manager.GetInstantiatedDecls(funcDecl)) {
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

    private func OutputCHIR(): Bool {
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
        if (decl.TestAnyAttr(AstAttribute.FOREIGN, AstAttribute.INTRINSIC, AstAttribute.ENUM_CONSTRUCTOR)) {
            return false
        }
        if (decl.TestAttr(AstAttribute.IMPORTED) && !decl.TestAttr(AstAttribute.SRC_IMPORTED)) {
            return false
        }
        return candidateSet.Contains(decl)
    }

    private func IsSrcCodeImportedGlobalDecl(decl: AstDecl): Bool {
        return IsSrcImportedDecl(decl) && !IsLocalVarDecl(decl)
    }

    private func IsSymbolImportedDecl(decl: AstDecl): Bool {
        return decl.TestAttr(AstAttribute.IMPORTED) && !IsSrcImportedDecl(decl)
    }

    private func IsSrcImportedDecl(decl: AstDecl): Bool {
        if (!decl.TestAttr(AstAttribute.IMPORTED)) {
            return false
        }
        if (decl.IsConst()) {
            return true
        }
        if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
            if (chirOptOverO2 && funcDecl.isFrozen && !funcDecl.TestAttr(AstAttribute.ABSTRACT)) {
                return true
            }
        }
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
        let (packageInit, initBlock, createdPackageInit) = if (suffix == "_literal") {
            PreparePackageLiteralInit()
        } else {
            PreparePackageInit()
        }
        packageInit.EnableAttr(Attribute.PUBLIC)
        if (createdPackageInit && suffix != "_literal") {
            AddGenericInstantiatedInit(initBlock)
        }
        if (suffix != "_literal") {
            InsertAnnoFactoryInitsIntoPackageInit(packageInit)
        }
        for (fileVars in nodeInitOrder) {
            if (suffix == "_literal") {
                if (fileVars.vars.isEmpty()) {
                    continue
                }
                if (IsImportedInitEntry(fileVars)) {
                    TranslateImportedFileLiteralInitializer(fileVars, initBlock)
                    continue
                }
                if (IsSymbolImportedDecl(fileVars.vars[0])) {
                    continue
                }
                if (let Some(fileLiteralInit) <- TranslateFileLiteralInitializer(fileVars)) {
                    InsertInitializerIntoPackageInitializer(fileLiteralInit, packageInit)
                }
            } else {
                if (!fileVars.vars.isEmpty() || kind == IncreKind.INCR) {
                    if (!fileVars.vars.isEmpty() && IsSymbolImportedDecl(fileVars.vars[0])) {
                        continue
                    }
                    if (let Some(fileInit) <- TranslateFileInitializer(fileVars)) {
                        InsertInitializerIntoPackageInitializer(fileInit, packageInit)
                    }
                }
            }
        }
        if (initBlock.GetTerminator().isNone()) {
            let createdExit3446 = builder.CreateExit(None, initBlock)
            initBlock.AppendExpression(createdExit3446)
        }
    }

    private func PreparePackageInit(): (Function, Block, Bool) {
        let pkg = CurrentPackage()
        if (let Some(packageInit) <- pkg.GetPackageInitFunc()) {
            let curBlock = DropExitNodeOfInitializer(packageInit)
            let importsInitFunc = GetImportsInitFunc("")
            UpdateImportsInit(importsInitFunc, "")
            return (packageInit, curBlock, false)
        }
        let packageInit = GeneratePackageInitBase("")
        pkg.SetPackageInitFunc(packageInit)
        let curBlock = GetBlockWithInitializers(packageInit)
        let importsInitFunc = CreateImportsInitFunc("")
        InsertInitializerIntoPackageInitializer(importsInitFunc, packageInit)
        UpdateImportsInit(importsInitFunc, "")
        return (packageInit, curBlock, true)
    }

    private func PreparePackageLiteralInit(): (Function, Block, Bool) {
        let pkg = CurrentPackage()
        if (let Some(packageLiteralInit) <- pkg.GetPackageLiteralInitFunc()) {
            let curBlock = DropExitNodeOfInitializer(packageLiteralInit)
            let importsInitFunc = GetImportsInitFunc("_literal")
            UpdateImportsInit(importsInitFunc, "_literal")
            return (packageLiteralInit, curBlock, false)
        }
        let packageLiteralInit = GeneratePackageInitBase("_literal")
        pkg.SetPackageLiteralInitFunc(packageLiteralInit)
        let curBlock = GetBlockWithInitializers(packageLiteralInit)
        let importsInitFunc = CreateImportsInitFunc("_literal")
        InsertInitializerIntoPackageInitializer(importsInitFunc, packageLiteralInit)
        UpdateImportsInit(importsInitFunc, "_literal")
        return (packageLiteralInit, curBlock, true)
    }

    private func GeneratePackageInitBase(suffix: String): Function {
        let pkg = CurrentPackage()
        let packageInit = CreateTranslator().CreateEmptyGVInitFunc(PackageInitFuncName(pkg.GetName(), suffix),
            PackageInitFuncName(pkg.GetName(), suffix), "", pkg.GetName(), BasicLinkage.EXTERNAL,
            INVALID_LOCATION, false)
        let boolTy = builder.context.GetBoolTy()
        let entry = RequireEntryBlock(packageInit)
        let initFlag = CreatePackageInitOnceFlag(if (suffix.isEmpty()) {
            "$has_applied_pkg_init_func"
        } else {
            "has_invoked_pkg_init_literal"
        })
        let createdLoad3496 = builder.CreateLoad(boolTy, initFlag, entry)
        entry.AppendExpression(createdLoad3496)
        let flagRef = RequireResult(createdLoad3496)
        let body = packageInit.GetBody() ??
            throw IllegalStateException("faithful AST2CHIR package init function has no body")
        let returnBlock = builder.CreateBlock(body)
        let applyInitFuncBlock = builder.CreateBlock(body)
        let createdBranch3501 = builder.CreateBranch(flagRef, returnBlock, applyInitFuncBlock, entry)
        entry.AppendExpression(createdBranch3501)
        let createdExit3502 = builder.CreateExit(None, returnBlock)
        returnBlock.AppendExpression(createdExit3502)
        applyInitFuncBlock.EnableAttr(Attribute.INITIALIZER)
        let createdConstant3504 = builder.CreateConstant(boolTy, BoolLiteral(true), applyInitFuncBlock)
        applyInitFuncBlock.AppendExpression(createdConstant3504)
        let trueLit = RequireResult(createdConstant3504)
        let createdStore3505 = builder.CreateStore(trueLit, initFlag, applyInitFuncBlock)
        applyInitFuncBlock.AppendExpression(createdStore3505)
        packageInitializerBlocks[packageInit.nodeId] = applyInitFuncBlock
        return packageInit
    }

    private func CreatePackageInitOnceFlag(name: String): GlobalVar {
        let pkg = CurrentPackage()
        if (let Some(existing) <- pkg.TryGetGlobalVar(GLOBAL_VALUE_PREFIX + name)) {
            return existing
        }
        let boolTy = builder.context.GetBoolTy()
        let initFlag = builder.CreateGlobalVar(builder.context.GetRefTy(boolTy), name,
            srcCodeIdentifier: name, rawMangledName: "", packageName: pkg.GetName())
        initFlag.EnableAttr(Attribute.NO_REFLECT_INFO)
        initFlag.EnableAttr(Attribute.COMPILER_ADD)
        initFlag.EnableAttr(Attribute.INITIALIZER)
        initFlag.EnableAttr(Attribute.NO_DEBUG_INFO)
        initFlag.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        initFlag.SetInitializer(builder.CreateLiteralValue(BoolLiteral(false), boolTy))
        return initFlag
    }

    private func CreateImportsInitFunc(suffix: String): Function {
        let pkg = CurrentPackage()
        let importsInit = CreateTranslator().CreateEmptyGVInitFunc(
            PackageInitFuncName(pkg.GetName(), suffix + "_importsInit"),
            PackageInitFuncName(pkg.GetName(), suffix + "_importsInit"), "", pkg.GetName(), BasicLinkage.EXTERNAL,
            INVALID_LOCATION, false)
        importsInit.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        let entry = RequireEntryBlock(importsInit)
        entry.EnableAttr(Attribute.INITIALIZER)
        if (entry.GetTerminator().isNone()) {
            let createdExit3537 = builder.CreateExit(None, entry)
            entry.AppendExpression(createdExit3537)
        }
        return importsInit
    }

    private func GetImportsInitFunc(suffix: String): Function {
        let pkg = CurrentPackage()
        let initializerName = PackageInitFuncName(pkg.GetName(), suffix + "_importsInit")
        return pkg.TryGetGlobalFunc(GLOBAL_VALUE_PREFIX + initializerName) ??
            throw IllegalStateException("faithful AST2CHIR missing imports init func: " + initializerName)
    }

    private func UpdateImportsInit(importsInitFunc: Function, suffix: String): Unit {
        let block = DropExitNodeOfInitializer(importsInitFunc)
        for (importedPackage in DirectImportedPackages()) {
            if (importedPackage.isMacroPackage) {
                continue
            }
            let pkgName = importedPackage.fullPackageName
            let initFuncName = PackageInitFuncName(pkgName, suffix)
            if (let Some(existing) <- CurrentPackage().TryGetGlobalFunc(GLOBAL_VALUE_PREFIX + initFuncName)) {
                if (existing.TestAttr(Attribute.DESERIALIZED) ||
                    existing.TestAttr(Attribute.PREVIOUSLY_DESERIALIZED)) {
                    continue
                }
            }
            let initFuncTy = builder.context.GetFuncTy(ArrayList<Type>(), builder.context.GetUnitTy())
            let attrs = AttributeInfo()
            attrs.Enable(Attribute.INITIALIZER)
            let fn = builder.CreateFunction(initFuncTy, initFuncName,
                srcCodeIdentifier: initFuncName, rawMangledName: "", packageName: pkgName)
            fn.EnableAttr(Attribute.IMPORTED)
            fn.AppendAttributeInfo(attrs)
            fn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            fn.EnableAttr(Attribute.PUBLIC)
            InsertInitializerIntoPackageInitializer(fn, importsInitFunc)
        }
        if (block.GetTerminator().isNone()) {
            let createdExit3575 = builder.CreateExit(None, block)
            block.AppendExpression(createdExit3575)
        }
    }

    private func InsertInitializerIntoPackageInitializer(initFn: Function, packageInit: Function): Unit {
        let block = GetBlockWithInitializers(packageInit)
        if (initFn.TestAttr(Attribute.DESERIALIZED) && packageInit.TestAttr(Attribute.DESERIALIZED)) {
            if (let Some(initCallExpr) <- FindApplyIn(block, initFn)) {
                let expressions = block.GetExpressions()
                if (!expressions.isEmpty()) {
                    let lastExpr = expressions[expressions.size - 1]
                    if (initCallExpr.nodeId != lastExpr.nodeId) {
                        initCallExpr.MoveAfter(lastExpr)
                    }
                }
            } else {
                let trans = CreateTranslator()
                trans.SetCurrentBlock(block)
                let _ = trans.CreateAndAppendGVInitFuncCall(initFn)
            }
            return
        }
        let trans = CreateTranslator()
        trans.SetCurrentBlock(block)
        let _ = trans.CreateAndAppendGVInitFuncCall(initFn)
    }

    private func InsertAnnoFactoryInitsIntoPackageInit(packageInit: Function): Unit {
        if (initFuncsForAnnoFactory.isEmpty()) {
            return
        }
        let block = GetBlockWithInitializers(packageInit)
        var insertAfter: Option<Expression> = None
        for (expression in block.GetExpressions()) {
            if (let Some(intrinsic) <- (expression as Intrinsic)) {
                if (intrinsic.GetIntrinsicKind() == IntrinsicKind.PREINITIALIZE) {
                    insertAfter = Some(expression)
                    break
                }
            }
        }
        let trans = CreateTranslator()
        trans.SetCurrentBlock(block)
        var previous = insertAfter ??
            throw IllegalStateException("faithful AST2CHIR package init has no preinitialize intrinsic")
        for (initFunc in initFuncsForAnnoFactory) {
            let initCallExpr = FindApplyIn(block, initFunc) ??
                (trans.CreateAndAppendGVInitFuncCall(initFunc) as Apply).getOrThrow()
            initCallExpr.MoveAfter(previous)
            previous = initCallExpr
        }
    }

    private func FindApplyIn(block: Block, applyCallee: Function): Option<Apply> {
        for (expression in block.GetExpressions()) {
            if (let Some(apply) <- (expression as Apply)) {
                if (apply.GetCallee().nodeId == applyCallee.nodeId) {
                    return apply
                }
            }
        }
        return None
    }

    private func AddGenericInstantiatedInit(block: Block): Unit {
        let callContext = IntrisicCallContext(kind: IntrinsicKind.PREINITIALIZE)
        let createdIntrinsic3641 = builder.CreateIntrinsic(builder.context.GetUnitTy(), callContext, block)
        block.AppendExpression(createdIntrinsic3641)
    }

    private func DropExitNodeOfInitializer(fn: Function): Block {
        let block = GetBlockWithInitializers(fn)
        if (let Some(term) <- block.GetTerminator()) {
            term.RemoveSelfFromBlock()
        }
        return block
    }

    private func GetBlockWithInitializers(fn: Function): Block {
        if (let Some(body) <- fn.GetBody()) {
            for (block in body.GetBlocks()) {
                if (block.TestAttr(Attribute.INITIALIZER)) {
                    return block
                }
            }
        }
        if (let Some(block) <- packageInitializerBlocks.get(fn.nodeId)) {
            return block
        }
        return RequireEntryBlock(fn)
    }

    private func TryGetFileInitializer(file: AstFile, suffix: String): Option<Function> {
        let initializerName = GetFileInitFuncName(file, suffix)
        return CurrentPackage().TryGetGlobalFunc(GLOBAL_VALUE_PREFIX + initializerName)
    }

    private func RemoveInitializerForVarDecl(varDecl: AstVarDecl, fileInit: Function): Unit {
        let declInitName = GLOBAL_VALUE_PREFIX + GlobalVarInitFuncName(varDecl)
        let body = fileInit.GetBody() ??
            throw IllegalStateException("faithful AST2CHIR file init has no body")
        let blocks = body.GetBlocks()
        if (blocks.isEmpty()) {
            return
        }
        let blockWithInitializers = blocks[blocks.size - 1]
        for (expr in blockWithInitializers.GetExpressions()) {
            if (let Some(apply) <- (expr as Apply)) {
                let initFunc = apply.GetCallee()
                CJC_ASSERT(initFunc.TestAttr(Attribute.INITIALIZER))
                if (initFunc.GetIdentifier() == declInitName) {
                    expr.RemoveSelfFromBlock()
                    return
                }
            }
        }
    }

    private func RemoveCommonInitializersReplacedWithSpecific(fileInit: Function,
        decls: ArrayList<AstDecl>): Unit {
        for (decl in decls) {
            if (decl.IsCommonMatchedWithSpecific()) {
                RemoveInitializerForVarDecl(RequireVarDecl(decl), fileInit)
            }
        }
    }

    private func TranslateFileInitializer(fileVars: ArenaInitFileVars): Option<Function> {
        if (let Some(fileInit) <- TryGetFileInitializer(fileVars.file, "")) {
            CJC_ASSERT(fileInit.TestAttr(Attribute.INITIALIZER))
            RemoveCommonInitializersReplacedWithSpecific(fileInit, fileVars.vars)
            return fileInit
        }
        if (!fileVars.vars.isEmpty() && IsSymbolImportedDecl(fileVars.vars[0])) {
            return None
        }
        let initFuncs = ArrayList<Function>()
        for (decl in fileVars.vars) {
            if (let Some(varDecl) <- (decl as AstVarDecl)) {
                if (let Some(initFunc) <- TranslateSingleInitializer(varDecl)) {
                    initFunc.SetFeatures(fileVars.file.GetFeatures())
                    initFuncs.add(initFunc)
                }
            } else if (let Some(varWithPattern) <- (decl as AstVarWithPatternDecl)) {
                if (let Some(initFunc) <- TranslateVarWithPatternInitializer(varWithPattern)) {
                    initFunc.SetFeatures(fileVars.file.GetFeatures())
                    initFuncs.add(initFunc)
                }
            }
        }
        let trans = CreateTranslator()
        let fileInit = trans.CreateEmptyGVInitFunc(GetFileInitFuncName(fileVars.file, ""),
            GetFileInitFuncName(fileVars.file, ""), "", FileOwnerPackageName(fileVars.file), BasicLinkage.INTERNAL,
            trans.TranslateFileLocation(fileVars.file.begin.fileID), false)
        let entry = RequireEntryBlock(fileInit)
        for (initFunc in initFuncs) {
            let _ = trans.CreateAndAppendGVInitFuncCall(initFunc)
        }
        if (entry.GetTerminator().isNone()) {
            let createdExit3733 = builder.CreateExit(None, entry)
            entry.AppendExpression(createdExit3733)
        }
        if (initFuncs.isEmpty()) {
            fileInit.DisableAttr(Attribute.NO_INLINE)
        }
        return fileInit
    }

    private func IsImportedInitEntry(fileVars: ArenaInitFileVars): Bool {
        if (fileVars.vars.isEmpty()) {
            return false
        }
        return fileVars.vars[0].TestAttr(AstAttribute.IMPORTED)
    }

    private func TranslateImportedFileLiteralInitializer(fileVars: ArenaInitFileVars, block: Block): Unit {
        for (decl in fileVars.vars) {
            if (let Some(varDecl) <- (decl as AstVarDecl)) {
                if (varDecl.IsCommonOrSpecific()) {
                    continue
                }
                if (NeedVarLiteralInitFunc(varDecl)) {
                    StoreLiteralInitializerInBlock(varDecl, block)
                }
            }
        }
    }

    private func StoreLiteralInitializerInBlock(varDecl: AstVarDecl, block: Block): Unit {
        let litExpr = (RequireExpr(varDecl.initializer, "literal global initializer") as AstLitConstExpr) ??
            throw IllegalStateException("faithful AST2CHIR literal global initializer expected LitConstExpr")
        let globalVar = RequireGlobalVar(globalCache.Get(varDecl))
        let literal = TranslateLiteralValue(litExpr)
        let createdConstant3766 = builder.CreateConstant(chirType.TranslateType(varDecl), literal, block)
        block.AppendExpression(createdConstant3766)
        let value = RequireResult(createdConstant3766)
        let createdStore3767 = builder.CreateStore(value, globalVar, block)
        block.AppendExpression(createdStore3767)
    }

    private func TranslateFileLiteralInitializer(fileVars: ArenaInitFileVars): Option<Function> {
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
        let trans = CreateTranslator()
        let fileInit = trans.CreateEmptyGVInitFunc(GetFileInitFuncName(fileVars.file, "_literal"),
            GetFileInitFuncName(fileVars.file, "_literal"), "", FileOwnerPackageName(fileVars.file),
            BasicLinkage.INTERNAL, trans.TranslateFileLocation(fileVars.file.begin.fileID), false)
        fileInit.DisableAttr(Attribute.NO_INLINE)
        fileInit.SetDebugLocation(INVALID_LOCATION)
        let entry = RequireEntryBlock(fileInit)
        for (varDecl in varsToGenInit) {
            StoreLiteralInitializerInBlock(varDecl, entry)
        }
        if (entry.GetTerminator().isNone()) {
            let createdExit3793 = builder.CreateExit(None, entry)
            entry.AppendExpression(createdExit3793)
        }
        return fileInit
    }

    private func TranslateSingleInitializer(varDecl: AstVarDecl): Option<Function> {
        if (!CanInitBeGenerated(varDecl)) {
            return None
        }
        if (varDecl.specificImplementation.isSome()) {
            return None
        }
        if (let Some(initFunc) <- CurrentPackage().TryGetGlobalFunc(GLOBAL_VALUE_PREFIX + GlobalVarInitFuncName(varDecl))) {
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

    private func TranslateIncrementalNoChangeVar(varDecl: AstVarDecl): Function {
        let funcTy = builder.context.GetFuncTy(ArrayList<Type>(), builder.context.GetUnitTy())
        let initFn = builder.CreateFunction(funcTy, GlobalVarInitFuncName(varDecl),
            srcCodeIdentifier: "gv$_" + varDecl.identifier.Val(), rawMangledName: EffectiveRawMangledName(varDecl),
            packageName: EffectivePackageName(varDecl))
        initFn.SetFuncKind(FuncKind.GLOBALVAR_INIT)
        initFn.EnableAttr(Attribute.IMPORTED)
        initFn.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        if (varDecl.IsConst()) {
            initFn.EnableAttr(Attribute.CONST)
        }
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
        globalVar.SetInitializer(TranslateLitConstant(litExpr, RequireAstTy(litExpr)))
        if (!varDecl.isVar) {
            return false
        }
        return true
    }

    private func TranslateVarWithPatternInitializer(decl: AstVarWithPatternDecl): Option<Function> {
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

    private func TranslateInitializerToFunction(varDecl: AstVarDecl, suffix!: String): Function {
        let trans = CreateTranslator()
        let loc = trans.TranslateLocation(varDecl)
        let name = GlobalVarInitFuncName(varDecl)
        let sourceName = "gv$_" + varDecl.identifier.Val() + suffix
        let rawName = EffectiveRawMangledName(varDecl)
        let pkgName = EffectivePackageName(varDecl)
        let initFn = if (deserializedVals.contains(GLOBAL_VALUE_PREFIX + name)) {
            trans.CreateEmptyGVInitFunc(name, sourceName, rawName, pkgName, BasicLinkage.INTERNAL, loc, varDecl.IsConst())
        } else {
            let unit = builder.context.GetUnitTy()
            let signature = builder.context.GetFuncTy(ArrayList<Type>(), unit)
            let shell = builder.CreateFunction(signature, name, srcCodeIdentifier: sourceName,
                rawMangledName: rawName, packageName: pkgName)
            shell.SetFuncKind(FuncKind.GLOBALVAR_INIT)
            shell.EnableAttr(Attribute.NO_REFLECT_INFO)
            shell.EnableAttr(Attribute.NO_INLINE)
            shell.EnableAttr(Attribute.COMPILER_ADD)
            shell.EnableAttr(Attribute.INITIALIZER)
            if (varDecl.IsConst()) { shell.EnableAttr(Attribute.CONST) }
            shell.SetLinkTypeInfo(BasicLinkage.INTERNAL)
            shell.SetDebugLocation(loc)
            shell.InitBody(builder.CreateBlockGroup(shell))
            shell
        }
        if (varDecl.IsConst()) {
            if (suffix != "$literal") {
                initFuncsForConstVar.add(initFn)
            }
        }
        let globalVar = RequireGlobalVar(globalCache.Get(varDecl))
        if (suffix != "$literal") {
            globalVar.SetInitFunc(initFn)
        }
        initializerBodies.add((varDecl, initFn))
        return initFn
    }

    private func EnsureInitializerEntry(fn: Function): Unit {
        if (fn.GetEntryBlock().isSome()) { return }
        let group = fn.GetBody().getOrThrow()
        let entry = builder.CreateBlock(group)
        group.SetEntryBlock(entry)
        let unit = builder.context.GetUnitTy()
        let result = builder.CreateAllocate(builder.context.GetRefTy(unit), unit, entry)
        entry.AppendExpression(result)
        fn.SetReturnValue(RequireResult(result))
    }

    private func CreateGlobalVarWithPatternInitFunc(decl: AstVarWithPatternDecl): Function {
        let trans = CreateTranslator()
        let initFn = trans.CreateEmptyGVInitFunc(GlobalVarWithPatternInitFuncName(decl),
            GlobalVarWithPatternInitSrcName(decl), EffectiveRawMangledName(decl), EffectivePackageName(decl),
            BasicLinkage.INTERNAL, trans.TranslateLocation(decl), decl.IsConst())
        if (decl.IsConst()) {
            initFuncsForConstVar.add(initFn)
        }
        let varDecls = ArrayList<AstVarDecl>()
        FlattenGlobalVarWithPatternDecl(RequirePattern(decl.irrefutablePattern, "global var-with-pattern pattern"),
            varDecls)
        for (varDecl in varDecls) {
            RequireGlobalVar(globalCache.Get(varDecl)).SetInitFunc(initFn)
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
                return !declTy.IsEqual(initTy)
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

    private func TranslateLiteralValue(expr: AstLitConstExpr): LiteralValue {
        let kind = RequireAstTy(expr).kind
        return match (kind) {
            case AstTypeKind.TYPE_FLOAT16 | AstTypeKind.TYPE_FLOAT64 | AstTypeKind.TYPE_IDEAL_FLOAT =>
                FloatLiteral(expr.constNumValue.asFloat.value)
            case AstTypeKind.TYPE_FLOAT32 =>
                let stringVal = expr.stringValue.replace("_", "")
                var value = 0.0
                try (cStringVal = unsafe { LibC.mallocCString(stringVal) }.asResource()) {
                    value = unsafe { CJSelfhostStrtoldToFloat32(cStringVal.value) }
                }
                FloatLiteral(value)
            case AstTypeKind.TYPE_UINT8 | AstTypeKind.TYPE_UINT16 | AstTypeKind.TYPE_UINT32 |
                AstTypeKind.TYPE_UINT64 | AstTypeKind.TYPE_UINT_NATIVE =>
                IntLiteral(expr.constNumValue.asInt.Uint64())
            case AstTypeKind.TYPE_INT8 | AstTypeKind.TYPE_INT16 | AstTypeKind.TYPE_INT32 |
                AstTypeKind.TYPE_INT64 | AstTypeKind.TYPE_INT_NATIVE | AstTypeKind.TYPE_IDEAL_INT =>
                IntLiteral(expr.constNumValue.asInt.`Int64`())
            case AstTypeKind.TYPE_RUNE => RuneLiteral(Rune(expr.codepoint[0]))
            case AstTypeKind.TYPE_BOOLEAN => BoolLiteral(expr.stringValue == "true")
            case AstTypeKind.TYPE_STRUCT =>
                CJC_ASSERT(expr.kind == AstLitConstKind.STRING)
                StringLiteral(expr.stringValue)
            case AstTypeKind.TYPE_UNIT =>
                CJC_ABORT()
                UnitLiteral()
            case _ =>
                CJC_ABORT()
                UnitLiteral()
        }
    }

    private func TranslateLitConstant(expr: AstLitConstExpr, realTy: AstTy): LiteralValue {
        let chirTyToTrans = chirType.TranslateType(realTy)
        return match (realTy.kind) {
            case AstTypeKind.TYPE_FLOAT16 | AstTypeKind.TYPE_FLOAT64 | AstTypeKind.TYPE_IDEAL_FLOAT =>
                builder.CreateLiteralValue(FloatLiteral(expr.constNumValue.asFloat.value), chirTyToTrans)
            case AstTypeKind.TYPE_FLOAT32 =>
                let stringVal = expr.stringValue.replace("_", "")
                var value = 0.0
                try (cStringVal = unsafe { LibC.mallocCString(stringVal) }.asResource()) {
                    value = unsafe { CJSelfhostStrtoldToFloat32(cStringVal.value) }
                }
                builder.CreateLiteralValue(FloatLiteral(value), chirTyToTrans)
            case AstTypeKind.TYPE_UINT8 | AstTypeKind.TYPE_UINT16 | AstTypeKind.TYPE_UINT32 |
                AstTypeKind.TYPE_UINT64 | AstTypeKind.TYPE_UINT_NATIVE =>
                builder.CreateLiteralValue(
                    IntLiteral(UInt64LiteralBitsToInt64(expr.constNumValue.asInt.Uint64())), chirTyToTrans)
            case AstTypeKind.TYPE_INT8 | AstTypeKind.TYPE_INT16 | AstTypeKind.TYPE_INT32 |
                AstTypeKind.TYPE_INT64 | AstTypeKind.TYPE_INT_NATIVE | AstTypeKind.TYPE_IDEAL_INT =>
                builder.CreateLiteralValue(IntLiteral(expr.constNumValue.asInt.`Int64`()), chirTyToTrans)
            case AstTypeKind.TYPE_RUNE =>
                builder.CreateLiteralValue(RuneLiteral(Rune(expr.codepoint[0])), chirTyToTrans)
            case AstTypeKind.TYPE_BOOLEAN =>
                builder.CreateLiteralValue(BoolLiteral(expr.stringValue == "true"), chirTyToTrans)
            case AstTypeKind.TYPE_STRUCT =>
                CJC_ASSERT(expr.kind == AstLitConstKind.STRING)
                builder.CreateLiteralValue(StringLiteral(expr.stringValue), chirTyToTrans)
            case AstTypeKind.TYPE_UNIT =>
                CJC_ABORT()
                builder.CreateLiteralValue(UnitLiteral(), chirTyToTrans)
            case _ =>
                CJC_ABORT()
                builder.CreateLiteralValue(UnitLiteral(), chirTyToTrans)
        }
    }

    private func UInt64LiteralBitsToInt64(value: UInt64): Int64 {
        if (value <= UInt64(Int64.Max)) {
            return Int64(value)
        }
        return -Int64(UInt64.Max - value) - 1
    }

    private func RequireResult(expr: Expression): LocalVar {
        return expr.GetResult() ??
            throw IllegalStateException("faithful AST2CHIR expected expression result")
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
        return CurrentPackage().GetName()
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
            return GVInitFuncNameForName("tuple_pattern", EffectivePackageName(decl)) + FlattenPatternName(pattern)
        }
        if ((pattern as AstEnumPattern).isSome()) {
            return GVInitFuncNameForName("enum_pattern", EffectivePackageName(decl)) + FlattenPatternName(pattern)
        }
        if ((pattern as AstWildcardPattern).isSome()) {
            return GVInitFuncNameForName(ARENA_GV_INIT_WILDCARD_PATTERN + pattern.begin.line.toString() + "_" +
                pattern.begin.column.toString(), EffectivePackageName(decl))
        }
        throw IllegalArgumentException(
            "faithful AST2CHIR unsupported global var-with-pattern: ${ASTKindName(pattern.astKind)}")
    }

    private func GVInitFuncNameForName(gvName: String, pkgName: String): String {
        return ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_GLOBAL_VARIABLE_INIT_PREFIX +
            FaithfulOptPackageName(pkgName) + FaithfulMangleName(gvName) + ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX +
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

    private func RequireEntryBlock(fn: Function): Block {
        return fn.GetEntryBlock() ??
            throw IllegalStateException("faithful AST2CHIR initializer function has no entry block")
    }

    private func IsLocalConstFuncInStaticMember(funcDecl: AstFuncDecl): Bool {
        if (!funcDecl.isConst || !IsLocalFunc(funcDecl)) {
            return false
        }
        let outerDecl = GetOuterDecl(funcDecl) ??
            throw IllegalStateException("faithful local const function has no outer declaration")
        return outerDecl.TestAttr(AstAttribute.STATIC)
    }

    private func TranslateFunctionGenericUpperBounds(funcDecl: AstFuncDecl): Unit {
        let funcBody = funcDecl.funcBody ??
            throw IllegalStateException("faithful generic function has no body")
        if (let Some(generic) <- funcBody.generic) {
            for (typeParam in generic.typeParameters) {
                let _ = chirType.TranslateType(typeParam)
            }
            for (typeParam in generic.typeParameters) {
                chirType.FillGenericArgType((RequireAstTy(typeParam) as AstGenericsTy).getOrThrow())
            }
        }
    }

    private func SetFuncAttributeAndLinkageType(funcDecl: AstFuncDecl, fn: Function): Unit {
        fn.AppendAttributeInfo(ArenaBuildAttr(funcDecl.GetAttrs()))
        if (HasLocalModifier(funcDecl, SourceTokenKind.EXCLAVE)) { fn.EnableAttr(Attribute.EXCLAVE) }
        if (funcDecl.HasAnno(AstAnnotationKind.NO_HEAP_ALLOC)) { fn.EnableAttr(Attribute.NO_HEAP_ALLOC) }
        if (funcDecl.HasAnno(AstAnnotationKind.NO_WRITE_BARRIER)) { fn.EnableAttr(Attribute.NO_WRITE_BARRIER) }
        if (funcDecl.HasAnno(AstAnnotationKind.NO_WRITE_BARRIER_REC)) {
            fn.EnableAttr(Attribute.NO_WRITE_BARRIER_REC)
        }
        if (funcDecl.HasAnno(AstAnnotationKind.NO_STACK_GROW)) { fn.EnableAttr(Attribute.NO_STACK_GROW) }
        if (funcDecl.HasAnno(AstAnnotationKind.SYSTEM_STACK)) { fn.EnableAttr(Attribute.SYSTEM_STACK) }
        if (funcDecl.isConst) {
            fn.EnableAttr(Attribute.CONST)
        }
        if (IsLocalConstFuncInStaticMember(funcDecl)) {
            fn.DisableAttr(Attribute.STATIC)
        }
        if (ArenaIsStaticInit(funcDecl)) {
            fn.DisableAttr(Attribute.STATIC)
            fn.DisableAttr(Attribute.PRIVATE)
            fn.EnableAttr(Attribute.INTERNAL)
        }
        if (kind == IncreKind.INCR && !funcDecl.toBeCompiled) {
            fn.EnableAttr(Attribute.NON_RECOMPILE)
            fn.EnableAttr(Attribute.IMPORTED)
        }
        if (funcDecl.TestAttr(AstAttribute.IN_EXTEND) || funcDecl.TestAttr(AstAttribute.UNSAFE) ||
            funcDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED) || !funcDecl.TestAttr(AstAttribute.PUBLIC)) {
            fn.EnableAttr(Attribute.NO_REFLECT_INFO)
        }
        if (funcDecl.TestAttr(AstAttribute.MAIN_ENTRY) || funcDecl.mangledName == ARENA_USER_MAIN_MANGLED_NAME ||
            ArenaStartsWith(funcDecl.mangledName, "rt$")) {
            fn.EnableAttr(Attribute.NO_INLINE)
        }
        if (funcDecl.TestAttr(AstAttribute.FOREIGN)) {
            fn.EnableAttr(Attribute.IMPORTED)
        }
        fn.SetLinkTypeInfo(ArenaGetFuncLinkage(opts, funcDecl))
        fn.SetFuncKind(GetFuncKindFromAST(funcDecl))
        fn.SetFastNative(funcDecl.isFastNative)
    }

    private func CreateMonoFunction(item: MonoItem): Function {
        let decl = RequireFuncDecl(item.genericDecl)
        let receiver = item.ownerMono.map({ owner => chirType.TranslateType(owner.instTy) })
        let sig = AdjustFuncType(decl, RequireFuncType(chirType.TranslateType(item.instTy)), receiver: receiver)
        let fn = builder.CreateFunction(sig, item.mangledName, srcCodeIdentifier: EffectiveFunctionSrcIdentifier(decl),
            rawMangledName: item.mangledName, packageName: GetNameOfDefinedPackage(decl))
        fn.SetDebugLocation(TranslateLocationWithoutScope(builder.context, decl.begin, decl.end))
        SetFuncAttributeAndLinkageType(decl, fn)
        fn.DisableAttr(Attribute.GENERIC)
        fn.DisableAttr(Attribute.IMPORTED)
        fn.SetLinkTypeInfo(BasicLinkage.INTERNAL)
        fn.EnableAttr(Attribute.GENERIC_INSTANTIATED)
        fn.EnableAttr(Attribute.NO_REFLECT_INFO)
        if (let Some(source) <- ChIRFunction(decl)) {
            fn.SetGenericDecl(source)
            if (let Some(parent) <- source.GetParentCustomTypeDef()) { parent.AddMethod(fn) }
        }
        if (!decl.TestAttr(AstAttribute.ABSTRACT)) { fn.InitBody(builder.CreateBlockGroup(fn)) }
        TranslateFuncParams(decl, fn, cacheSourceParams: false)
        return fn
    }

    private func CreateFuncSignatureAndSetGlobalCache(funcDecl: AstFuncDecl): Unit {
        if (funcDecl.TestAttr(AstAttribute.GENERIC)) {
            TranslateFunctionGenericUpperBounds(funcDecl)
        }
        if (kind == IncreKind.INCR && !funcDecl.toBeCompiled && !IsSrcCodeImportedGlobalDecl(funcDecl)) {
            CreatePseudoImportedFuncSignatureAndSetGlobalCache(funcDecl)
            return
        }
        if (let Some(fn) <- TryGetDeserialized<Function>(funcDecl)) {
            if (funcDecl.TestAttr(AstAttribute.SPECIFIC)) {
                ResetSpecificFunc(funcDecl, fn)
            }
            globalCache.Set(funcDecl, fn)
            if (let Some(file) <- funcDecl.curFile) {
                fn.SetFeatures(file.GetFeatures())
            }
            return
        }
        let funcTy = AdjustFuncType(funcDecl, RequireFuncType(chirType.TranslateType(funcDecl)))
        var mangledName = EffectiveFunctionIdentifier(funcDecl)
        if (funcDecl.TestAttr(AstAttribute.NO_MANGLE) && funcTy.IsCFunc()) {
            mangledName += CFFI_FUNC_SUFFIX
        }
        let fn = builder.CreateFunction(funcTy, mangledName,
            srcCodeIdentifier: EffectiveFunctionSrcIdentifier(funcDecl), rawMangledName: EffectiveFunctionRawName(funcDecl),
            packageName: GetNameOfDefinedPackage(funcDecl))
        fn.SetDebugLocation(TranslateLocationWithoutScope(builder.context, funcDecl.begin, funcDecl.end))
        AttachFunctionGenericParams(funcDecl, fn)
        if (funcDecl.TestAttr(AstAttribute.COMMON)) {
            fn.EnableAttr(Attribute.COMMON)
            if (OutputCHIR() && !funcDecl.TestAttr(AstAttribute.COMMON_WITH_DEFAULT)) {
                fn.EnableAttr(Attribute.SKIP_ANALYSIS)
            }
        }
        if (!funcDecl.TestAttr(AstAttribute.ABSTRACT)) {
            let body = builder.CreateBlockGroup(fn)
            fn.InitBody(body)
        }
        SetFuncAttributeAndLinkageType(funcDecl, fn)
        TranslateFuncParams(funcDecl, fn)
        globalCache.Set(funcDecl, fn)
        if (funcDecl.TestAttr(AstAttribute.GLOBAL) &&
            !funcDecl.TestAttr(AstAttribute.GENERIC_INSTANTIATED)) {
            let translator = CreateTranslator()
            translator.CreateAnnoFactoryFuncsForFuncDecl(funcDecl, None)
        }
    }

    private func CreatePseudoImportedFuncSignatureAndSetGlobalCache(funcDecl: AstFuncDecl): Unit {
        let funcTy = AdjustFuncType(funcDecl, RequireFuncType(chirType.TranslateType(funcDecl)))
        let fn = builder.CreateFunction(funcTy, funcDecl.mangledName, srcCodeIdentifier: funcDecl.identifier.Val(),
            rawMangledName: funcDecl.rawMangleName, packageName: funcDecl.fullPackageName)
        AttachFunctionGenericParams(funcDecl, fn)
        fn.EnableAttr(Attribute.IMPORTED)
        SetFuncAttributeAndLinkageType(funcDecl, fn)
        if (HasImplicitThisParam(funcDecl)) {
            let thisParam = builder.CreateParameter(funcTy.GetParamType(0), INVALID_LOCATION, fn)
            thisParam.SetSrcCodeIdentifier("this")
        }
        let body = funcDecl.funcBody ??
            throw IllegalStateException("faithful pseudo imported function has no body")
        CJC_ASSERT(body.paramLists.size == 1)
        let params = body.paramLists[0].params
        let offset = if (HasImplicitThisParam(funcDecl)) { 1 } else { 0 }
        for (i in 0..params.size) {
            let param = params[i]
            let paramTy = funcTy.GetParamType(i + offset)
            let paramLoc = TranslateLocationWithoutScope(builder.context, param.begin, param.end)
            let chirParam = builder.CreateParameter(paramTy, paramLoc, fn)
            if (let Some(decl) <- param.desugarDecl) { pendingDefaultArgs.add((chirParam, decl)) }
            chirParam.SetSrcCodeIdentifier(param.identifier.GetRawText())
        }
        globalCache.Set(funcDecl, fn)
    }

    private func CreateImportedFuncSignatureAndSetGlobalCache(funcDecl: AstFuncDecl): Unit {
        if (let Some(fn) <- TryGetDeserialized<Function>(funcDecl)) {
            ConvertImportedFunctionType(fn, funcDecl)
            globalCache.Set(funcDecl, fn)
            fn.SetDebugLocation(GetDeclLoc(builder.context, funcDecl))
            return
        }
        if (funcDecl.TestAttr(AstAttribute.GENERIC)) {
            TranslateFunctionGenericUpperBounds(funcDecl)
        }
        let funcTy = AdjustFuncType(funcDecl, RequireFuncType(chirType.TranslateType(funcDecl)))
        let fn = builder.CreateFunction(funcTy, EffectiveMangledName(funcDecl),
            srcCodeIdentifier: funcDecl.identifier.Val(), rawMangledName: EffectiveRawMangledName(funcDecl),
            packageName: EffectivePackageName(funcDecl))
        fn.SetDebugLocation(TranslateLocationWithoutScope(builder.context, funcDecl.begin, funcDecl.end))
        AttachFunctionGenericParams(funcDecl, fn)
        fn.EnableAttr(Attribute.IMPORTED)
        SetFuncAttributeAndLinkageType(funcDecl, fn)
        if (HasImplicitThisParam(funcDecl)) {
            let thisParam = builder.CreateParameter(funcTy.GetParamType(0), INVALID_LOCATION, fn)
            thisParam.SetSrcCodeIdentifier("this")
        }
        let body = funcDecl.funcBody ??
            throw IllegalStateException("faithful imported function has no body")
        CJC_ASSERT(!body.paramLists.isEmpty())
        let params = body.paramLists[0].params
        let offset = if (HasImplicitThisParam(funcDecl)) { 1 } else { 0 }
        for (i in 0..params.size) {
            let param = params[i]
            let paramTy = funcTy.GetParamType(i + offset)
            let paramLoc = TranslateLocationWithoutScope(builder.context, param.begin, param.end)
            let chirParam = builder.CreateParameter(paramTy, paramLoc, fn)
            if (let Some(decl) <- param.desugarDecl) { pendingDefaultArgs.add((chirParam, decl)) }
            chirParam.SetSrcCodeIdentifier(param.identifier.GetRawText())
        }
        globalCache.Set(funcDecl, fn)
    }

    private func ConvertImportedFunctionType(fn: Function, funcDecl: AstFuncDecl): Unit {
        let funcTy = AdjustFuncType(funcDecl, RequireFuncType(chirType.TranslateType(funcDecl)))
        if (fn.GetFuncType().getOrThrow() == funcTy) {
            return
        }
        let replaceTable = fn.GetFuncType().getOrThrow().CalculateGenericTyMapping(funcTy)[1]
        let converter = PrivateTypeConverter({ ty: Type => ReplaceRawGenericArgType(ty, replaceTable, builder) }, builder)
        converter.VisitSubValue(fn)
    }

    private func ResetSpecificFunc(funcDecl: AstFuncDecl, fn: Function): Unit {
        fn.DestroyFuncBody()
        if (!funcDecl.TestAttr(AstAttribute.ABSTRACT)) {
            let body = builder.CreateBlockGroup(fn)
            fn.InitBody(body)
            fn.DisableAttr(Attribute.ABSTRACT)
        }
        fn.SetDebugLocation(TranslateLocationWithoutScope(builder.context, funcDecl.begin, funcDecl.end))
        SetFuncAttributeAndLinkageType(funcDecl, fn)
        fn.EnableAttr(Attribute.SPECIFIC)
        fn.DisableAttr(Attribute.COMMON)
        fn.DisableAttr(Attribute.SKIP_ANALYSIS)

        let newGenericParamTys = GetGenericParamType(funcDecl)
        let oldGenericParamTys = fn.GetGenericTypeParams()
        if (oldGenericParamTys.isEmpty()) {
            return
        }
        CJC_ASSERT(newGenericParamTys.size == oldGenericParamTys.size)
        let replaceTable = HashMap<GenericType, Type>()
        var idx: Int64 = 0
        while (idx < oldGenericParamTys.size) {
            if (oldGenericParamTys[idx] != newGenericParamTys[idx]) {
                replaceTable[oldGenericParamTys[idx]] = newGenericParamTys[idx]
            }
            idx++
        }
        if (replaceTable.isEmpty()) {
            return
        }
        let converter = PrivateTypeConverter({ ty: Type => ReplaceRawGenericArgType(ty, replaceTable, builder) }, builder)
        converter.VisitSubValue(fn)
    }

    private func GetGenericParamType(funcDecl: AstFuncDecl): ArrayList<GenericType> {
        let genericParamTys = ArrayList<GenericType>()
        if (!funcDecl.TestAttr(AstAttribute.GENERIC)) {
            return genericParamTys
        }
        let funcBody = funcDecl.funcBody ??
            throw IllegalStateException("faithful generic function has no body")
        let generic = funcBody.generic ??
            throw IllegalStateException("faithful generic function has no generic parameters")
        for (genericTy in generic.typeParameters) {
            genericParamTys.add((chirType.TranslateType(genericTy) as GenericType).getOrThrow())
        }
        return genericParamTys
    }

    private func GetGenericParamType(decl: AstDecl): ArrayList<GenericType> {
        let genericParamTys = ArrayList<GenericType>()
        if (!decl.TestAttr(AstAttribute.GENERIC)) {
            return genericParamTys
        }
        let generic = decl.GetGeneric().getOrThrow()
        for (genericTy in generic.typeParameters) {
            genericParamTys.add((chirType.TranslateType(genericTy) as GenericType).getOrThrow())
        }
        return genericParamTys
    }

    private func CreateImportedValueSignatureAndSetGlobalCache(varDecl: AstVarDecl): Unit {
        if (let Some(globalVar) <- TryGetDeserialized<GlobalVar>(varDecl)) {
            globalCache.Set(varDecl, globalVar)
            return
        }
        let varTy = chirType.TranslateType(varDecl)
        let globalVar = builder.CreateGlobalVar(builder.context.GetRefTy(varTy), EffectiveMangledName(varDecl),
            srcCodeIdentifier: varDecl.identifier.Val(), rawMangledName: EffectiveRawMangledName(varDecl),
            packageName: EffectivePackageName(varDecl))
        globalVar.EnableAttr(Attribute.IMPORTED)
        ApplyDeclAttrs(globalVar, varDecl)
        if (varDecl.IsConst()) {
            globalVar.EnableAttr(Attribute.CONST)
        }
        globalCache.Set(varDecl, globalVar)
    }

    private func CreateGlobalVarSignature(decls: ArrayList<AstDecl>, isLocalConst!: Bool = false): Unit {
        let translator = CreateTranslator()
        for (decl in decls) {
            if (let Some(varDecl) <- (decl as AstVarDecl)) {
                let globalVar = CreateAndCacheGlobalVar(varDecl, isLocalConst: isLocalConst)
                if (globalVar.TestAttr(Attribute.STATIC)) {
                    continue
                }
                let annoInfo = translator.CreateAnnoFactoryFuncSig(decl, None)
                if (annoInfo.IsAvailable()) {
                    globalVar.SetAnnoInfo(annoInfo)
                }
            } else if (let Some(varWithPattern) <- (decl as AstVarWithPatternDecl)) {
                let varDecls = ArrayList<AstVarDecl>()
                FlattenGlobalVarWithPatternDecl(RequirePattern(varWithPattern.irrefutablePattern,
                    "global var-with-pattern pattern"), varDecls)
                for (varDecl in varDecls) {
                    let globalVar = CreateAndCacheGlobalVar(varDecl, isLocalConst: isLocalConst)
                    let annoInfo = translator.CreateAnnoFactoryFuncSig(decl, None)
                    if (annoInfo.IsAvailable()) {
                        CJC_ASSERT(!globalVar.TestAttr(Attribute.STATIC))
                        globalVar.SetAnnoInfo(annoInfo)
                    }
                }
            }
        }
    }

    private func FlattenGlobalVarWithPatternDecl(pattern: AstPattern, varDecls: ArrayList<AstVarDecl>): Unit {
        if (let Some(varPattern) <- (pattern as AstVarPattern)) {
            let varDecl = varPattern.varDecl ??
                throw IllegalStateException("faithful AST2CHIR var pattern has no VarDecl")
            varDecls.add(varDecl)
            return
        }
        if (let Some(tuplePattern) <- (pattern as AstTuplePattern)) {
            for (subPattern in tuplePattern.patterns) {
                FlattenGlobalVarWithPatternDecl(subPattern, varDecls)
            }
            return
        }
        if (let Some(enumPattern) <- (pattern as AstEnumPattern)) {
            for (subPattern in enumPattern.patterns) {
                FlattenGlobalVarWithPatternDecl(subPattern, varDecls)
            }
            return
        }
        if ((pattern as AstWildcardPattern).isSome()) {
            return
        }
        throw IllegalArgumentException(
            "faithful AST2CHIR unsupported global var-with-pattern: ${ASTKindName(pattern.astKind)}")
    }

    private func CreateAndCacheGlobalVar(decl: AstVarDecl, isLocalConst!: Bool = false): GlobalVar {
        if (let Some(globalVar) <- TryGetDeserialized<GlobalVar>(decl)) {
            globalCache.Set(decl, globalVar)
            globalVar.SetDebugLocation(GetDeclLoc(builder.context, decl))
            return globalVar
        }
        let loc = TranslateLocationWithoutScope(builder.context, decl.begin, decl.end)
        let varTy = chirType.TranslateType(decl)
        let globalVar = builder.CreateGlobalVar(builder.context.GetRefTy(varTy), EffectiveMangledName(decl),
            srcCodeIdentifier: decl.identifier.Val(), rawMangledName: EffectiveRawMangledName(decl),
            packageName: EffectivePackageName(decl))
        if (kind == IncreKind.INCR && !WillCompile(decl) && !IsSrcCodeImportedGlobalDecl(decl)) {
            globalVar.EnableAttr(Attribute.IMPORTED)
        } else {
            globalVar.SetDebugLocation(loc)
            if (isLocalConst) {
                globalVar.EnableAttr(Attribute.COMPILER_ADD)
            }
        }
        if (kind == IncreKind.INCR && !WillCompile(decl)) {
            globalVar.EnableAttr(Attribute.NON_RECOMPILE)
        }
        globalVar.SetDebugLocationInfoForWarning(GetDeclLoc(builder.context, decl))
        globalVar.AppendAttributeInfo(BuildVarDeclAttr(decl))
        ArenaSetGlobalVarLinkageType(globalVar, decl, isLocalConst, opts.target.os == OSType.WINDOWS)
        if (decl.IsConst()) {
            globalVar.EnableAttr(Attribute.CONST)
        }
        if (decl.TestAttr(AstAttribute.COMMON)) {
            globalVar.EnableAttr(Attribute.COMMON)
        }
        globalCache.Set(decl, globalVar)
        return globalVar
    }

    private func TranslateFuncParams(funcDecl: AstFuncDecl, fn: Function, cacheSourceParams!: Bool = true): Unit {
        let funcTy = fn.GetFuncType() ??
            throw IllegalStateException("faithful AST2CHIR function has no FuncType: ${fn.GetIdentifier()}")
        let paramTys = funcTy.GetParamTypes()
        let paramLoc = ArrayList<DebugLocation>()
        let paramSrcCodeIdentifiers = ArrayList<String>()
        if (HasImplicitThisParam(funcDecl)) {
            paramLoc.add(INVALID_LOCATION)
            paramSrcCodeIdentifiers.add("this")
        }
        let body = funcDecl.funcBody ??
            throw IllegalStateException("faithful AST2CHIR function has no body: ${fn.GetIdentifier()}")
        if (body.paramLists.isEmpty()) {
            throw IllegalStateException("faithful AST2CHIR function has no parameter list: ${fn.GetIdentifier()}")
        }
        for (param in body.paramLists[0].params) {
            paramLoc.add(TranslateLocationWithoutScope(builder.context, param.begin, param.end))
            paramSrcCodeIdentifiers.add(param.identifier.GetRawText())
        }
        if (paramTys.size != paramLoc.size || paramTys.size != paramSrcCodeIdentifiers.size) {
            throw IllegalStateException("faithful AST2CHIR function parameter count mismatch: ${fn.GetIdentifier()}")
        }
        var paramIndex: Int64 = 0
        while (paramIndex < paramTys.size) {
            let parameter = builder.CreateParameter(paramTys[paramIndex], paramLoc[paramIndex], fn)
            parameter.SetSrcCodeIdentifier(paramSrcCodeIdentifiers[paramIndex])
            let astIndex = paramIndex - (paramTys.size - body.paramLists[0].params.size)
            if (astIndex >= 0 && (let Some(decl) <- body.paramLists[0].params[astIndex].desugarDecl)) {
                pendingDefaultArgs.add((parameter, decl))
            }
            paramIndex++
        }
        if (!cacheSourceParams) { return }
        let offset: Int64 = if (HasImplicitThisParam(funcDecl)) { 1 } else { 0 }
        var explicitIndex: Int64 = 0
        for (param in body.paramLists[0].params) {
            globalCache.Set(param, fn.GetParam(explicitIndex + offset))
            explicitIndex++
        }
    }

    private func AdjustFuncType(funcDecl: AstFuncDecl, funcTy: FuncType, receiver!: Option<Type> = None): FuncType {
        if (!HasImplicitThisParam(funcDecl)) {
            return funcTy
        }
        let outerDecl = funcDecl.outerDecl ??
            throw IllegalStateException("faithful AST2CHIR instance member function has no owner decl")
        let baseParams = funcTy.GetParamTypes()
        let explicitParamCount = GetExplicitParamCount(funcDecl)
        let astTypeAlreadyHasThis = baseParams.size > explicitParamCount
        let params = ArrayList<Type>()
        let ownerTy = receiver ?? chirType.TranslateType(outerDecl)
        // Keep the declared receiver mode without --enable-local-mode too (see Translator.GetThisTypeWithModal):
        // otherwise imported mode overloads collapse into one vtable slot key.
        let receiverTy = builder.WithModal(ownerTy, ASTModal2CHIRModal(GetReceiverMode(funcDecl)))
        params.add(AddRefIfFuncIsMutOrClass(receiverTy, funcDecl))
        var paramIndex: Int64 = if (astTypeAlreadyHasThis) { 1 } else { 0 }
        while (paramIndex < baseParams.size) {
            params.add(baseParams[paramIndex])
            paramIndex++
        }
        let retTy = if (ConstructorReturnsReceiver(funcDecl)) {
            params[0]
        } else if (funcDecl.TestAttr(AstAttribute.CONSTRUCTOR)) {
            builder.context.GetUnitTy()
        } else {
            funcTy.GetReturnType()
        }
        return builder.context.GetFuncTy(params, retTy)
    }

    private func HasImplicitThisParam(funcDecl: AstFuncDecl): Bool {
        return funcDecl.IsMemberDecl() && !funcDecl.TestAttr(AstAttribute.STATIC)
    }

    private func GetExplicitParamCount(funcDecl: AstFuncDecl): Int64 {
        if (let Some(body) <- funcDecl.funcBody) {
            if (!body.paramLists.isEmpty()) {
                return body.paramLists[0].params.size
            }
        }
        return 0
    }

    private func AddRefIfFuncIsMutOrClass(thisTy: Type, funcDecl: AstFuncDecl): Type {
        if (thisTy.IsRef()) {
            return thisTy
        }
        if (thisTy.IsClassOrArray() || funcDecl.TestAnyAttr(AstAttribute.MUT, AstAttribute.CONSTRUCTOR)) {
            return builder.context.GetRefTy(thisTy)
        }
        return thisTy
    }

    private func GetFuncKindFromAST(funcDecl: AstFuncDecl): FuncKind {
        if (funcDecl.isGetter) {
            return FuncKind.GETTER
        }
        if (funcDecl.isSetter) {
            return FuncKind.SETTER
        }
        if (funcDecl.IsFinalizer()) {
            return FuncKind.FINALIZER
        }
        if (funcDecl.TestAttr(AstAttribute.MAIN_ENTRY)) {
            return FuncKind.MAIN_ENTRY
        }
        if (funcDecl.TestAttr(AstAttribute.MACRO_FUNC)) {
            return FuncKind.MACRO_FUNC
        }
        if (funcDecl.TestAttr(AstAttribute.PRIMARY_CONSTRUCTOR)) {
            if (funcDecl.TestAttr(AstAttribute.IN_STRUCT)) {
                return FuncKind.PRIMAL_STRUCT_CONSTRUCTOR
            } else if (funcDecl.TestAttr(AstAttribute.IN_CLASSLIKE)) {
                return FuncKind.PRIMAL_CLASS_CONSTRUCTOR
            } else {
                CJC_ABORT()
            }
        } else if (funcDecl.TestAttr(AstAttribute.CONSTRUCTOR)) {
            if (funcDecl.TestAttr(AstAttribute.IN_STRUCT)) {
                return FuncKind.STRUCT_CONSTRUCTOR
            } else if (funcDecl.TestAttr(AstAttribute.IN_CLASSLIKE)) {
                return FuncKind.CLASS_CONSTRUCTOR
            } else {
                CJC_ABORT()
            }
        }
        if (funcDecl.TestAttr(AstAttribute.HAS_INITIAL)) {
            return FuncKind.DEFAULT_PARAMETER_FUNC
        }
        return FuncKind.DEFAULT
    }

    private func ApplyDeclAttrs(target: Base, decl: AstDecl): Unit {
        target.AppendAttributeInfo(ArenaBuildAttr(decl.GetAttrs()))
        if (decl.TestAttr(AstAttribute.C)) {
            if (let Some(structDef) <- (target as StructDef)) {
                structDef.SetCStruct(true)
                ApplyCStructLayoutAttrs(structDef, decl)
            }
        }
        if (let Some(customTypeDef) <- (target as CustomTypeDef)) {
            if (AstIsImpl(decl)) {
                customTypeDef.EnableAttr(Attribute.JAVA_EXPORT)
            } else if (AstIsMirror(decl)) {
                customTypeDef.EnableAttr(Attribute.JAVA_FOREIGN)
            }
        }
    }

    private func ApplyCStructLayoutAttrs(structDef: StructDef, decl: AstDecl): Unit {
        for (annotation in decl.GetAnnotationsOrNone() ?? return) {
            if (annotation.kind != AstAnnotationKind.C) { continue }
            for (arg in annotation.args) {
                let expr = arg.expr ?? continue
                let name = arg.name.Val()
                if (name == "align" || name == "packed") {
                    let literal = (expr as AstLitConstExpr) ?? continue
                    let value = AstIntLiteral(literal.stringValue, AstTypeKind.TYPE_INT64).`Int64`()
                    if (let Some(current) <- structDef.GetAlignment()) {
                        structDef.SetAlignment(Some(if (value > current) { value } else { current }))
                    } else {
                        structDef.SetAlignment(Some(value))
                    }
                    if (name == "packed") { structDef.SetPacked(true) }
                } else if (name.isEmpty()) {
                    if (let Some(refExpr) <- (expr as AstRefExpr)) {
                        if (refExpr.ref.identifier.Val() == "packed") { structDef.SetPacked(true) }
                    }
                }
            }
            return
        }
    }

    private func EffectiveMangledName(decl: AstDecl): String {
        if (let Some(name) <- EffectiveDefaultParamMangledName(decl)) {
            return name
        }
        if (!decl.mangledName.isEmpty()) {
            return decl.mangledName
        }
        if (!decl.rawMangleName.isEmpty()) {
            return decl.rawMangleName
        }
        if (decl.IsMemberDecl() && !decl.TestAttr(AstAttribute.IMPORTED)) {
            return EffectiveMemberMangledName(decl)
        }
        return decl.identifier.Val()
    }

    private func EffectiveMemberMangledName(decl: AstDecl): String {
        let outerDecl = decl.outerDecl ??
            throw IllegalStateException("faithful AST2CHIR member declaration has no owner")
        return EffectiveMangledName(outerDecl) + "." + decl.identifier.Val()
    }

    private func EffectiveRawMangledName(decl: AstDecl): String {
        if (let Some(rawName) <- EffectiveDefaultParamRawName(decl)) {
            return rawName
        }
        if (!decl.rawMangleName.isEmpty()) {
            return decl.rawMangleName
        }
        return EffectiveMangledName(decl)
    }

    private func EffectiveDefaultParamMangledName(decl: AstDecl): Option<String> {
        if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
            if (funcDecl.TestAttr(AstAttribute.HAS_INITIAL) && funcDecl.ownerFunc.isSome()) {
                if (ArenaStartsWith(funcDecl.mangledName,
                    ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_FUNC_PARA_INIT_PREFIX)) {
                    return Some(funcDecl.mangledName)
                }
                return Some(MangleDefaultParamFunction(funcDecl))
            }
        }
        return None
    }

    private func EffectiveDefaultParamRawName(decl: AstDecl): Option<String> {
        if (let Some(funcDecl) <- (decl as AstFuncDecl)) {
            if (funcDecl.TestAttr(AstAttribute.HAS_INITIAL)) {
                if (let Some(owner) <- funcDecl.ownerFunc) {
                    if (!owner.rawMangleName.isEmpty()) {
                        return Some(owner.rawMangleName)
                    }
                    if (!owner.mangledName.isEmpty()) {
                        return Some(owner.mangledName)
                    }
                }
                return EffectiveDefaultParamMangledName(decl)
            }
        }
        return None
    }

    private func MangleDefaultParamFunction(funcDecl: AstFuncDecl): String {
        let owner = funcDecl.ownerFunc ??
            throw IllegalStateException("faithful AST2CHIR default parameter function has no owner")
        return ARENA_MANGLE_CANGJIE_PREFIX + ARENA_MANGLE_FUNC_PARA_INIT_PREFIX +
            MangleDefaultParamOwner(owner) + ARENA_MANGLE_SUFFIX + MangleDefaultParamName(funcDecl.identifier.Val()) +
            ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX + MangleFuncDeclParamTypes(funcDecl)
    }

    private func MangleDefaultParamOwner(owner: AstFuncDecl): String {
        let parts = ArrayList<AstDecl>()
        var outerDecl = owner.outerDecl
        while (let Some(outer) <- outerDecl) {
            parts.add(outer)
            outerDecl = outer.outerDecl
        }
        var idx = parts.size - 1
        var out = FaithfulMangleName(EffectivePackageName(owner))
        while (idx >= 0) {
            out += FaithfulMangleName(parts[idx].identifier.Val())
            idx--
        }
        out += FaithfulMangleName(owner.identifier.Val())
        out += ARENA_MANGLE_FUNC_PARAM_TYPE_PREFIX + MangleFuncDeclParamTypes(owner)
        return out
    }

    private func MangleDefaultParamName(identifier: String): String {
        var name = identifier
        if (let Some(pos) <- identifier.indexOf(ARENA_MANGLE_DOT_PREFIX)) {
            name = identifier[0..pos]
        }
        return FaithfulMangleName(name)
    }

    private func MangleFuncDeclParamTypes(funcDecl: AstFuncDecl): String {
        let genericsTypeStack = MangleFuncDeclGenericsTypeStack(funcDecl)
        if (let Some(body) <- funcDecl.funcBody) {
            if (!body.paramLists.isEmpty()) {
                return MangleFuncParamList(body.paramLists[0].params, genericsTypeStack)
            }
        }
        return ARENA_MANGLE_VOID_TY_SUFFIX
    }

    private func MangleFuncDeclGenericsTypeStack(funcDecl: AstFuncDecl): ArrayList<String> {
        let out = ArrayList<String>()
        if (let Some(generic) <- funcDecl.GetGeneric()) {
            for (param in generic.typeParameters) {
                if (let Some(paramAstTy) <- param.GetTy()) {
                    if (let Some(genericTy) <- (paramAstTy as AstGenericsTy)) {
                        out.add(genericTy.name)
                    }
                }
            }
        }
        return out
    }

    private func MangleFuncParamList(params: ArrayList<AstFuncParam>, genericsTypeStack: ArrayList<String>): String {
        if (params.isEmpty()) {
            return ARENA_MANGLE_VOID_TY_SUFFIX
        }
        var out = ""
        for (param in params) {
            out += FaithfulMangleType(chirType.TranslateType(param), genericsTypeStack)
        }
        return out
    }

    private func FaithfulMangleName(value: String): String {
        return value.size.toString() + value
    }

    private func FaithfulStripCangjiePrefix(value: String): String {
        if (ArenaStartsWith(value, ARENA_MANGLE_CANGJIE_PREFIX)) {
            return value[ARENA_MANGLE_CANGJIE_PREFIX.size..]
        }
        return value
    }

    private func FaithfulCustomTypeIdentifier(def: CustomTypeDef): String {
        let identifier = def.GetIdentifier()
        if (ArenaStartsWith(identifier, ARENA_MANGLE_AT_PREFIX)) {
            return identifier[ARENA_MANGLE_AT_PREFIX.size..]
        }
        return FaithfulStripCangjiePrefix(identifier)
    }

    private func FaithfulDecimalToManglingNumber(decimal: String): String {
        let base62Chars = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
        var parsed: Int64 = 0
        var decimalIdx: Int64 = 0
        while (decimalIdx < decimal.size) {
            let byte = decimal[decimalIdx]
            if (byte < b'0' || byte > b'9') {
                return ""
            }
            parsed = parsed * 10 + Int64(byte - b'0')
            decimalIdx++
        }
        var num = parsed - 1
        if (num < 0) {
            return ARENA_MANGLE_WILDCARD_PREFIX
        }
        var out = if (num > 0) { "" } else { "0" }
        while (num > 0) {
            let idx = num % base62Chars.size
            out += base62Chars[idx..idx + 1]
            num /= base62Chars.size
        }
        return out + ARENA_MANGLE_WILDCARD_PREFIX
    }

    private func FaithfulPrimitiveTypeMangle(kind: TypeKind): String {
        return match (kind) {
            case TypeKind.TYPE_INT8 => "a"
            case TypeKind.TYPE_INT16 => "s"
            case TypeKind.TYPE_INT32 => "i"
            case TypeKind.TYPE_INT64 => "l"
            case TypeKind.TYPE_INT_NATIVE => "q"
            case TypeKind.TYPE_UINT8 => "h"
            case TypeKind.TYPE_UINT16 => "t"
            case TypeKind.TYPE_UINT32 => "j"
            case TypeKind.TYPE_UINT64 => "m"
            case TypeKind.TYPE_UINT_NATIVE => "r"
            case TypeKind.TYPE_FLOAT16 => "Dh"
            case TypeKind.TYPE_FLOAT32 => "f"
            case TypeKind.TYPE_FLOAT64 => "d"
            case TypeKind.TYPE_RUNE => "c"
            case TypeKind.TYPE_BOOLEAN => "b"
            case TypeKind.TYPE_UNIT => "u"
            case TypeKind.TYPE_NOTHING => "n"
            case TypeKind.TYPE_CSTRING => "k"
            case TypeKind.TYPE_VOID => "u"
            case _ => ""
        }
    }

    private func FaithfulMangleGenericType(genericTy: GenericType, genericsTypeStack: ArrayList<String>): String {
        var idx = genericsTypeStack.size - 1
        while (idx >= 0) {
            if (genericsTypeStack[idx] == genericTy.GetSrcCodeIdentifier()) {
                return ARENA_MANGLE_GENERIC_TYPE_PREFIX + FaithfulDecimalToManglingNumber(idx.toString())
            }
            idx--
        }
        throw IllegalArgumentException("Using undeclared generic type: " + genericTy.GetSrcCodeIdentifier())
    }

    private func FaithfulMangleType(ty: Type, genericsTypeStack: ArrayList<String>): String {
        let primitive = FaithfulPrimitiveTypeMangle(ty.GetTypeKind())
        if (!primitive.isEmpty()) {
            return primitive
        }
        if (let Some(tupleTy) <- (ty as TupleType)) {
            let items = tupleTy.GetTypeArgs()
            var out = ARENA_MANGLE_TUPLE_PREFIX + FaithfulDecimalToManglingNumber(items.size.toString())
            for (item in items) {
                out += FaithfulMangleType(item, genericsTypeStack)
            }
            return out + ARENA_MANGLE_SUFFIX
        }
        if (let Some(structTy) <- (ty as StructType)) {
            var out = ARENA_MANGLE_TYPE_STRUCT_PREFIX + FaithfulCustomTypeIdentifier(structTy.GetCustomTypeDef())
            for (arg in structTy.GetGenericArgs()) {
                out += FaithfulMangleType(arg, genericsTypeStack)
            }
            return out
        }
        if (let Some(enumTy) <- (ty as EnumType)) {
            var out = ARENA_MANGLE_TYPE_ENUM_PREFIX + FaithfulCustomTypeIdentifier(enumTy.GetCustomTypeDef())
            for (arg in enumTy.GetGenericArgs()) {
                out += FaithfulMangleType(arg, genericsTypeStack)
            }
            return out
        }
        if (let Some(classTy) <- (ty as ClassType)) {
            var out = ARENA_MANGLE_TYPE_CLASS_PREFIX + FaithfulCustomTypeIdentifier(classTy.GetCustomTypeDef())
            for (arg in classTy.GetGenericArgs()) {
                out += FaithfulMangleType(arg, genericsTypeStack)
            }
            return out
        }
        if (let Some(funcTy) <- (ty as FuncType)) {
            var out = if (funcTy.IsCFunc()) { ARENA_MANGLE_CFUNC_PREFIX } else {
                ARENA_MANGLE_GENERAL_FUNC_PREFIX
            }
            out += FaithfulMangleType(funcTy.GetReturnType(), genericsTypeStack)
            let params = funcTy.GetParamTypes()
            if (params.isEmpty()) {
                return out + ARENA_MANGLE_VOID_TY_SUFFIX + ARENA_MANGLE_SUFFIX
            }
            for (param in params) {
                out += FaithfulMangleType(param, genericsTypeStack)
            }
            return out + ARENA_MANGLE_SUFFIX
        }
        if (let Some(rawArrayTy) <- (ty as RawArrayType)) {
            return ARENA_MANGLE_TYPE_ARRAY_PREFIX + FaithfulDecimalToManglingNumber(rawArrayTy.GetDims().toString()) +
                FaithfulMangleType(rawArrayTy.GetElementType(), genericsTypeStack)
        }
        if (let Some(refTy) <- (ty as RefType)) {
            return FaithfulMangleType(refTy.GetBaseType(), genericsTypeStack)
        }
        if (let Some(varrayTy) <- (ty as VArrayType)) {
            return ARENA_MANGLE_VARRAY_PREFIX + FaithfulDecimalToManglingNumber(varrayTy.size.toString()) +
                FaithfulMangleType(varrayTy.GetElementType(), genericsTypeStack)
        }
        if (let Some(pointerTy) <- (ty as CPointerType)) {
            return ARENA_MANGLE_POINTER_PREFIX + FaithfulMangleType(pointerTy.GetElementType(), genericsTypeStack)
        }
        if (let Some(genericTy) <- (ty as GenericType)) {
            return FaithfulMangleGenericType(genericTy, genericsTypeStack)
        }
        if (let Some(boxTy) <- (ty as BoxType)) {
            return ARENA_MANGLE_TYPE_CLASS_PREFIX + FaithfulMangleName("Box") +
                FaithfulMangleType(boxTy.GetBaseType(), genericsTypeStack)
        }
        if (let Some(thisTy) <- (ty as ThisType)) {
            return ARENA_MANGLE_TYPE_CLASS_PREFIX + FaithfulMangleName(thisTy.ToString())
        }
        return FaithfulMangleName(ty.ToString())
    }

    private func EffectiveFunctionIdentifier(funcDecl: AstFuncDecl): String {
        return EffectiveMangledName(funcDecl)
    }

    private func EffectiveFunctionRawName(funcDecl: AstFuncDecl): String {
        return EffectiveRawMangledName(funcDecl)
    }

    private func EffectiveFunctionSrcIdentifier(funcDecl: AstFuncDecl): String {
        let identifier = funcDecl.identifier.Val()
        return if (identifier.isEmpty() && funcDecl.TestAttr(AstAttribute.MAIN_ENTRY)) { "main" } else { identifier }
    }

    private func EffectivePackageName(decl: AstDecl): String {
        if (!decl.fullPackageName.isEmpty()) {
            return decl.fullPackageName
        }
        return CurrentPackage().GetName()
    }

    private func RequireAstTy(node: AstDecl): AstTy {
        return node.GetTy() ??
            throw IllegalStateException("faithful AST2CHIR requires Sema type for decl: ${node.identifier.Val()}")
    }

    private func RequireAstTy(node: AstExpr): AstTy {
        return node.GetTy() ??
            throw IllegalStateException("faithful AST2CHIR requires Sema type for expr: ${ASTKindName(node.astKind)}")
    }

    private func RequireExpr(expr: Option<AstExpr>, context: String): AstExpr {
        return expr ?? throw IllegalStateException("faithful AST2CHIR requires ${context}")
    }

    private func RequirePattern(pattern: Option<AstPattern>, context: String): AstPattern {
        return pattern ?? throw IllegalStateException("faithful AST2CHIR requires ${context}")
    }

    private func RequireFuncType(ty: Type): FuncType {
        return (ty as FuncType) ?? throw IllegalStateException("faithful AST2CHIR expected FuncType: ${ty.ToString()}")
    }

    private func RequireGlobalVar(value: Value): GlobalVar {
        return (value as GlobalVar) ??
            throw IllegalStateException("faithful AST2CHIR expected GlobalVar: ${value.GetIdentifier()}")
    }

    private func RequireFuncDecl(decl: AstDecl): AstFuncDecl {
        return (decl as AstFuncDecl) ??
            throw IllegalArgumentException("faithful AST2CHIR expected func_decl, got ${ASTKindName(decl.astKind)}")
    }

    private func RequireVarDecl(decl: AstDecl): AstVarDecl {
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

}
