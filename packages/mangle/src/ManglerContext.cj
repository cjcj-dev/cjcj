package cjcj::mangle

import std.collection.*
import std.sync.Mutex
import cjcj::ast.*

private func GetDeclKey(node: Node): Option<Node> {
    if (let Some(lambda) <- (node as LambdaExpr)) { if (let Some(body) <- lambda.funcBody) { return body } }
    if (let Some(fd) <- (node as FuncDecl)) { if (let Some(body) <- fd.funcBody) { return body } }
    if (let Some(ctor) <- (node as PrimaryCtorDecl)) { if (let Some(body) <- ctor.funcBody) { return body } }
    if (let Some(vda) <- (node as VarDeclAbstract)) { return vda }
    return None
}

private func GetVariableKey(node: Node): Option<Node> {
    if (node is VarDeclAbstract && !node.TestAttr(Attribute.GLOBAL)) { return None }
    return GetDeclKey(node)
}

// Each group's first row records its size. Later rows carry their ordinal.
// The same probe table indexes first rows by scope/spelling and later rows by
// group/declaration. Replaying rows in insertion order preserves duplicates.
public struct MangleEntrySlot {
    let group: Int32
    let ordinal: Int32
    var count: Int32

    init(group: Int32, ordinal: Int32) {
        this.group = group
        this.ordinal = ordinal
        this.count = if (ordinal == 0) { 1 } else { 0 }
    }
}

private struct MangleRow<T> where T <: Node {
    let owner: Node
    let name: String
    let value: T
    var slot: MangleEntrySlot

    init(owner: Node, name: String, value: T, slot: MangleEntrySlot) {
        this.owner = owner
        this.name = name
        this.value = value
        this.slot = slot
    }
}

private type PlainGroups<T> = HashMap<Node, ArrayList<T>>
private type NamedGroups<T> = HashMap<Node, HashMap<String, ArrayList<T>>>

private class FlatGroups<T> where T <: Node {
    var rows: Array<MangleRow<T>>
    var size: Int64 = 1
    private var buckets: Array<Int32> = []
    private var indexed: Int64 = 1

    init(owner: Node, name: String, value: T) {
        rows = [MangleRow<T>(owner, name, value, MangleEntrySlot(0, 0))]
    }

    private func Append(row: MangleRow<T>): Unit {
        if (size == rows.size) {
            let grown = Array<MangleRow<T>>(2 * size, repeat: row)
            rows.copyTo(grown)
            rows = grown
        } else {
            rows[size] = row
        }
        size++
    }

    private func GroupHash(owner: Node, name: String): Int64 {
        return if (name.isEmpty()) { owner.objectId } else { owner.objectId ^ name.hashCode() }
    }

    private func GroupBucket(owner: Node, name: String, hash: Int64): Int64 {
        let mask = buckets.size - 1
        var bucket = hash & mask
        while (buckets[bucket] >= 0) {
            let row = rows[Int64(buckets[bucket])]
            if (row.slot.ordinal == 0 && row.owner.objectId == owner.objectId && row.name == name) { break }
            bucket = (bucket + 1) & mask
        }
        return bucket
    }

    private func ValueHash(group: Int32, value: T): Int64 {
        return Int64(group) * 2654435761 ^ value.objectId
    }

    private func ValueBucket(group: Int32, value: T, hash: Int64): Int64 {
        let mask = buckets.size - 1
        var bucket = hash & mask
        while (buckets[bucket] >= 0) {
            let row = rows[Int64(buckets[bucket])]
            if (row.slot.group == group && row.value.objectId == value.objectId) { break }
            bucket = (bucket + 1) & mask
        }
        return bucket
    }

    private func Grow(): Unit {
        if (buckets.isEmpty()) {
            buckets = Array<Int32>(4, repeat: -1)
            buckets[GroupHash(rows[0].owner, rows[0].name) & 3] = 0
            return
        }
        let grown = Array<Int32>(2 * buckets.size, repeat: -1)
        let mask = grown.size - 1
        // Only indexed rows need reinsertion. Each key points to its first save.
        for (i in buckets where i >= 0) {
            let row = rows[Int64(i)]
            let hash = if (row.slot.ordinal == 0) {
                GroupHash(row.owner, row.name)
            } else {
                ValueHash(row.slot.group, row.value)
            }
            var bucket = hash & mask
            while (grown[bucket] >= 0) { bucket = (bucket + 1) & mask }
            grown[bucket] = i
        }
        buckets = grown
    }

    func Add(owner: Node, name: String, value: T): Unit {
        if (size >= Int64(Int32.Max)) { throw IllegalStateException("mangler table is full") }
        let index = Int32(size)
        let hash = GroupHash(owner, name)
        if (indexed >= buckets.size / 2) { Grow() }
        let bucket = GroupBucket(owner, name, hash)
        let group = buckets[bucket]
        if (group < 0) {
            Append(MangleRow<T>(owner, name, value, MangleEntrySlot(index, 0)))
            buckets[bucket] = index
            indexed++
        } else {
            let key = Int64(group)
            var first = rows[key]
            let ordinal = first.slot.count
            let valueHash = ValueHash(group, value)
            let valueBucket = ValueBucket(group, value, valueHash)
            Append(MangleRow<T>(owner, name, value, MangleEntrySlot(group, ordinal)))
            first.slot.count = ordinal + 1
            rows[key] = first
            if (first.value.objectId != value.objectId && buckets[valueBucket] < 0) {
                buckets[valueBucket] = index
                indexed++
            }
        }
    }

    func Find(owner: Node, name: String): Int32 {
        if (buckets.isEmpty()) {
            let row = rows[0]
            return if (row.owner.objectId == owner.objectId && row.name == name) { 0 } else { -1 }
        }
        return buckets[GroupBucket(owner, name, GroupHash(owner, name))]
    }

    func Index(group: Int32, value: T): Option<Int64> {
        let first = rows[Int64(group)]
        if (first.value.objectId == value.objectId) { return 0 }
        if (first.slot.count > 1) {
            let i = buckets[ValueBucket(group, value, ValueHash(group, value))]
            if (i >= 0) { return Int64(rows[Int64(i)].slot.ordinal) }
        }
        return None
    }
}

// A retained public map becomes authoritative. The index lock covers saves,
// lookups, and the complete copy-and-publish transition. Callers synchronize
// their own mutations through references returned by the public getters.
private class MangleIndex<T> where T <: Node {
    private let mutex = Mutex()
    private var flat: Option<FlatGroups<T>> = None
    private var plain: Option<PlainGroups<T>> = None
    private var named: Option<NamedGroups<T>> = None
    private var frozen = false

    func Freeze(): Unit {
        synchronized(mutex) { frozen = true }
    }

    private func RequireMutable(): Unit {
        if (frozen) { throw IllegalStateException("Mangler index is frozen") }
    }

    func PlainMap(): PlainGroups<T> {
        synchronized(mutex) {
            if (let Some(map) <- plain) { return map }
            RequireMutable()
            let map = PlainGroups<T>()
            if (let Some(f) <- flat) {
                for (i in 0..f.size) { Append(map, f.rows[i].owner, f.rows[i].value) }
            }
            plain = map
            flat = None
            return map
        }
    }

    private func MaterializeNamed(): NamedGroups<T> {
        if (let Some(map) <- named) { return map }
        RequireMutable()
        let map = NamedGroups<T>()
        if (let Some(f) <- flat) {
            for (i in 0..f.size) {
                let row = f.rows[i]
                Append(Names(map, row.owner), row.name, row.value)
            }
        }
        named = map
        flat = None
        return map
    }

    func NamedMap(): NamedGroups<T> {
        synchronized(mutex) { return MaterializeNamed() }
    }

    @When[test]
    func HasNamedMap(): Bool {
        synchronized(mutex) { return named.isSome() }
    }

    func EnsureNamedOwner(owner: Node): Unit {
        synchronized(mutex) {
            RequireMutable()
            let _ = Names(MaterializeNamed(), owner)
        }
    }

    private func Names(map: NamedGroups<T>, owner: Node): HashMap<String, ArrayList<T>> {
        if (let Some(names) <- map.get(owner)) { return names }
        let names = HashMap<String, ArrayList<T>>()
        map[owner] = names
        return names
    }

    private func Append<K>(map: HashMap<K, ArrayList<T>>, key: K, value: T): Unit where K <: Hashable & Equatable<K> {
        if (let Some(values) <- map.get(key)) {
            values.add(value)
        } else {
            let values = ArrayList<T>()
            values.add(value)
            map[key] = values
        }
    }

    func Add(owner: Node, name: String, value: T): Unit {
        synchronized(mutex) {
            RequireMutable()
            if (let Some(map) <- plain) {
                Append(map, owner, value)
            } else if (let Some(map) <- named) {
                Append(Names(map, owner), name, value)
            } else if (let Some(f) <- flat) {
                f.Add(owner, name, value)
            } else {
                flat = FlatGroups<T>(owner, name, value)
            }
        }
    }

    private func ExposedGroup(owner: Node, name: String): Option<ArrayList<T>> {
        if (let Some(map) <- plain) { return map.get(owner) }
        if (let Some(map) <- named) {
            if (let Some(groups) <- map.get(owner)) { return groups.get(name) }
        }
        return None
    }

    func Count(owner: Node, name: String): Option<Int64> {
        if (frozen) { return CountGroup(owner, name) }
        synchronized(mutex) { return CountGroup(owner, name) }
    }

    private func CountGroup(owner: Node, name: String): Option<Int64> {
        if (let Some(f) <- flat) {
            let group = f.Find(owner, name)
            if (group >= 0) { return Int64(f.rows[Int64(group)].slot.count) }
        } else if (let Some(values) <- ExposedGroup(owner, name)) { return values.size }
        return None
    }

    func Index(owner: Node, name: String, target: T, requireGroup!: Bool = false): Option<Int64> {
        if (frozen) { return FindIndex(owner, name, target, requireGroup) }
        synchronized(mutex) { return FindIndex(owner, name, target, requireGroup) }
    }

    private func FindIndex(owner: Node, name: String, target: T, requireGroup: Bool): Option<Int64> {
        if (let Some(f) <- flat) {
            let group = f.Find(owner, name)
            if (group >= 0) { return f.Index(group, target) }
        } else if (let Some(values) <- ExposedGroup(owner, name)) {
            for (i in 0..values.size) {
                if (values[i].objectId == target.objectId) { return i }
            }
            return None
        }
        if (requireGroup) { throw NoneValueException("Value does not exist.") }
        return None
    }
}

private class LocalScopeEntries {
    let declarations = ArrayList<Node>(0)
    let functions = ArrayList<Node>(0)
}

public class ManglerContext {
    internal let localVisits: Bool

    public init(localVisits!: Bool = false) {
        this.localVisits = localVisits
    }

    // Call after collection, before publishing the context to lookup workers.
    // Any tables exposed during collection must also be treated as read-only.
    public func Freeze(): Unit {
        globalWildcards.Freeze()
        localWildcards.Freeze()
        lambdas.Freeze()
        variables.Freeze()
        functions.Freeze()
        extensions.Freeze()
    }

    private let globalWildcards = MangleIndex<VarWithPatternDecl>()
    public prop file2GlobalWildcardVar: HashMap<Node, ArrayList<VarWithPatternDecl>> {
        get() { globalWildcards.PlainMap() }
    }
    private let localWildcards = MangleIndex<VarWithPatternDecl>()
    public prop node2LocalWildcardVar: HashMap<Node, ArrayList<VarWithPatternDecl>> {
        get() { localWildcards.PlainMap() }
    }
    private let lambdas = MangleIndex<LambdaExpr>()
    public prop node2Lambda: HashMap<Node, ArrayList<LambdaExpr>> {
        get() { lambdas.PlainMap() }
    }
    private let variables = MangleIndex<VarDeclAbstract>()
    public prop node2LocalVar: HashMap<Node, HashMap<String, ArrayList<VarDeclAbstract>>> {
        get() { variables.NamedMap() }
    }
    private let functions = MangleIndex<FuncDecl>()
    public prop node2LocalFunc: HashMap<Node, HashMap<String, ArrayList<FuncDecl>>> {
        get() { functions.NamedMap() }
    }
    private let extensions = MangleIndex<ExtendDecl>()
    public prop file2ExtendDecl: HashMap<Node, HashMap<String, ArrayList<ExtendDecl>>> {
        get() { extensions.NamedMap() }
    }
    @When[test]
    internal func HasExtendMap(): Bool { extensions.HasNamedMap() }

    public let fileIndexes = ArrayList<UInt64>()

    public static func ReduceUnitTestPackageName(pkgName: String): String {
        let suffix = "$test"
        return if (pkgName.endsWith(suffix)) { pkgName[0..pkgName.size - suffix.size] } else { pkgName }
    }

    public static func CheckAllElementsWildcard(root: Pattern): Bool {
        if (root is WildcardPattern) { return true }
        var all = true
        if (let Some(tp) <- (root as TuplePattern)) {
            for (pattern in tp.patterns) { all = all && CheckAllElementsWildcard(pattern) }
        } else if (let Some(ep) <- (root as EnumPattern)) {
            if (ep.patterns.isEmpty()) { all = false }
            for (pattern in ep.patterns) { all = all && CheckAllElementsWildcard(pattern) }
        } else { all = false }
        return all
    }

    public func SaveGlobalWildcardVar(file: File, vpd: VarWithPatternDecl): Unit {
        if (CheckAllElementsWildcard(vpd.irrefutablePattern.getOrThrow())) {
            globalWildcards.Add(file, "", vpd)
        }
    }

    public func SaveFunc2CurDecl(node: Node): Unit {
        SaveFunctions(node, HashMap<Node, LocalScopeEntries>(), collectExports: false)
    }

    private func SaveFunctions(node: Node, bodies: HashMap<Node, LocalScopeEntries>, collectExports!: Bool): Unit {
        if (let Some(fd) <- (node as FuncDecl)) {
            if (fd.TestAttr(Attribute.GENERIC_INSTANTIATED) && !fd.TestAttr(Attribute.GLOBAL)) {
                if (let Some(outer) <- fd.outerDecl) {
                    if (!outer.IsNominalDecl()) {
                        if (let Some(key) <- GetDeclKey(outer)) {
                            functions.Add(key, fd.identifier.Val(), fd)
                        }
                    }
                }
            }
        }
        if (let Some(root) <- GetDeclKey(node)) {
            VisitScopeEntries(root, bodies, collectExports, functionsOnly: true, visit: { entry =>
                if (let Some(fd) <- (entry as FuncDecl)) { functions.Add(root, fd.identifier.Val(), fd) }
            })
        }
    }

    // Each function body is scanned once. Suspend the surrounding scan at a body
    // boundary and retain only the nodes that can affect mangling. The package
    // and each function scope replay those boundaries with independent visitation
    // so shared desugared nodes have the same first occurrence as in a full walk.
    private func ScanScope(root: Node, collectExports: Bool): LocalScopeEntries {
        let entries = LocalScopeEntries()
        Walker(root, localVisits: localVisits, visitPre: { node: Node =>
            if (node != root) {
                if (node is FuncBody) {
                    entries.declarations.add(node)
                    entries.functions.add(node)
                    return VisitAction.SKIP_CHILDREN
                }
                let isFunction = node is FuncDecl
                if (isFunction || node is VarDeclAbstract || node is LambdaExpr || node is ExtendDecl ||
                    (collectExports && node is Decl && node.TestAttr(Attribute.GLOBAL))) {
                    entries.declarations.add(node)
                }
                if (isFunction) { entries.functions.add(node) }
            }
            VisitAction.WALK_CHILDREN
        }).Walk()
        return entries
    }

    private func GetScopeEntries(root: Node, bodies: HashMap<Node, LocalScopeEntries>,
        collectExports: Bool): LocalScopeEntries {
        if (let Some(entries) <- bodies.get(root)) { return entries }
        let entries = ScanScope(root, collectExports)
        if (root is FuncBody || root is VarDeclAbstract) { bodies[root] = entries }
        return entries
    }

    private func VisitScopeEntries(root: Node, bodies: HashMap<Node, LocalScopeEntries>, collectExports: Bool,
        functionsOnly!: Bool = false, visit!: (Node) -> Unit): Unit {
        let first = GetScopeEntries(root, bodies, collectExports)
        let initial = if (functionsOnly) { first.functions } else { first.declarations }
        if (initial.isEmpty()) { return }
        let seen = HashSet<Node>()
        seen.add(root)
        let stack = ArrayList<(ArrayList<Node>, Int64)>()
        stack.add((initial, 0))
        while (!stack.isEmpty()) {
            let top = stack.size - 1
            let (entries, index) = stack[top]
            if (index == entries.size) {
                stack.remove(at: top)
                continue
            }
            stack[top] = (entries, index + 1)
            let node = entries[index]
            if (!seen.add(node)) { continue }
            if (node is FuncBody) {
                let nested = GetScopeEntries(node, bodies, collectExports)
                let children = if (functionsOnly) { nested.functions } else { nested.declarations }
                if (!children.isEmpty()) { stack.add((children, 0)) }
            } else {
                visit(node)
            }
        }
    }

    internal func CollectLocalDecls(pkg: Package, visitExportRoot!: Option<(Decl) -> Unit> = None): Unit {
        let bodies = HashMap<Node, LocalScopeEntries>()
        let collectExports = visitExportRoot.isSome()
        let instantiatedExtends = ArrayList<ExtendDecl>()
        VisitScopeEntries(pkg, bodies, collectExports, visit: { node =>
            if (let Some(ed) <- (node as ExtendDecl)) { CollectExtend(ed, instantiatedExtends) }
            if (let Some(vpd) <- (node as VarWithPatternDecl)) {
                if (vpd.TestAttr(Attribute.GLOBAL)) { SaveGlobalWildcardVar(vpd.curFile.getOrThrow(), vpd) }
            }
            let hasVariableScope = if (let Some(vda) <- (node as VarDeclAbstract)) { HasLambdaScope(vda) } else { false }
            if (node is FuncDecl || node is LambdaExpr || hasVariableScope) {
                let root = GetDeclKey(node).getOrThrow()
                let locals = !(root is VarDeclAbstract) || root.TestAttr(Attribute.GLOBAL)
                for (child in GetScopeEntries(root, bodies, collectExports).declarations) {
                    SaveLocalEntry(root, child, locals, locals, true)
                }
                if ((let Some(decl) <- (node as Decl)) && (let Some(array) <- decl.annotationsArray)) {
                    CollectLocalScope(array, collectLambdas: true)
                }
                SaveFunctions(node, bodies, collectExports: collectExports)
            }
            if ((let Some(visit) <- visitExportRoot) && (let Some(decl) <- (node as Decl)) &&
                decl.TestAttr(Attribute.GLOBAL) && Ty.IsTyCorrect(decl.GetTy())) {
                visit(decl)
            }
        })
        for (ed in instantiatedExtends) { SaveExtend2CurFile(ed.curFile.getOrThrow(), ed) }
    }

    public func SaveLocalWildcardVar2Decl(node: Node): Unit {
        if (let Some(root) <- GetVariableKey(node)) {
            CollectLocalScope(root, collectWildcards: true)
        }
    }

    public func SaveVar2CurDecl(node: Node): Unit {
        if (let Some(root) <- GetVariableKey(node)) {
            CollectLocalScope(root, collectVariables: true)
        }
    }

    private func HasLambdaScope(decl: VarDeclAbstract): Bool {
        if (decl.TestAttr(Attribute.GLOBAL)) { return true }
        if (let Some(outer) <- decl.outerDecl) {
            return match (outer.astKind) {
                case ASTKind.CLASS_DECL | ASTKind.INTERFACE_DECL | ASTKind.STRUCT_DECL | ASTKind.ENUM_DECL => true
                case _ => false
            }
        }
        return false
    }

    public func SaveLambda2CurDecl(node: Node): Unit {
        if (let Some(lambda) <- (node as LambdaExpr)) {
            CollectLocalScope(lambda.funcBody.getOrThrow(), collectLambdas: true)
            return
        }
        let decl = if (let Some(d) <- (node as Decl)) { d } else { return }
        let root: Node = if (let Some(fd) <- (decl as FuncDecl)) { fd.funcBody.getOrThrow() }
            else if (let Some(ctor) <- (decl as PrimaryCtorDecl)) { ctor.funcBody.getOrThrow() }
            else if ((let Some(vda) <- (decl as VarDeclAbstract)) && HasLambdaScope(vda)) { node }
            else { return }
        CollectLocalScope(root, collectLambdas: true)
        if (let Some(array) <- decl.annotationsArray) {
            CollectLocalScope(array, collectLambdas: true)
        }
    }

    // The three indexes use the same walk order and all prune nested function bodies.
    // Each index receives its entries in the same order as when collected independently.
    private func CollectLocalScope(root: Node, collectVariables!: Bool = false, collectWildcards!: Bool = false,
        collectLambdas!: Bool = false): Unit {
        Walker(root, localVisits: localVisits, visitPre: { child: Node =>
            if (child.objectId == root.objectId) { return VisitAction.WALK_CHILDREN }
            if (child is FuncBody) { return VisitAction.SKIP_CHILDREN }
            SaveLocalEntry(root, child, collectVariables, collectWildcards, collectLambdas)
            VisitAction.WALK_CHILDREN
        }).Walk()
    }

    private func SaveLocalEntry(root: Node, child: Node, collectVariables: Bool, collectWildcards: Bool,
        collectLambdas: Bool): Unit {
        if ((collectVariables || collectWildcards) && (let Some(vda) <- (child as VarDeclAbstract))) {
            if (collectVariables) { variables.Add(root, vda.identifier.Val(), vda) }
            if (collectWildcards && (let Some(vpd) <- (vda as VarWithPatternDecl))) {
                localWildcards.Add(root, "", vpd)
            }
        } else if (collectLambdas && (let Some(lambda) <- (child as LambdaExpr))) {
            lambdas.Add(root, "", lambda)
        }
    }

    internal func CollectExtend(node: ExtendDecl, instantiatedExtends: ArrayList<ExtendDecl>): Unit {
        // The package walker visits GI roots first. Reserve the source ordinals
        // before adding specializations to the same file and type group.
        if (node.TestAttr(Attribute.GENERIC_INSTANTIATED)) { instantiatedExtends.add(node) }
        else { SaveExtend2CurFile(node.curFile.getOrThrow(), node) }
    }

    public func SaveExtend2CurFile(file: File, node: ExtendDecl): Unit {
        let name = try {
            node.extendedType.getOrThrow().GetTy().getOrThrow().String()
        } catch (e: Exception) {
            extensions.EnsureNamedOwner(file)
            throw e
        }
        extensions.Add(file, name, node)
    }

    public func GetIndexOfGlobalWildcardVar(file: File, target: VarWithPatternDecl): Option<Int64> {
        if (file.fileHash == 0) { return None }
        return globalWildcards.Index(file, "", target)
    }

    public func GetIndexOfExtend(file: File, target: ExtendDecl): Option<Int64> {
        return FindExtendIndex(file, target, requireGroup: true)
    }

    internal func FindExtendIndex(file: File, target: ExtendDecl, requireGroup!: Bool = false): Option<Int64> {
        let extendedTy = target.extendedType.getOrThrow().GetTy().getOrThrow().String()
        if (let Some(i) <- extensions.Index(file, extendedTy, target, requireGroup: requireGroup)) {
            return i + CountExtendsInLaterSameNamedFiles(file, extendedTy)
        }
        return None
    }

    public func CountExtendsInFile(file: File, extendedTy: String): Int64 {
        return extensions.Count(file, extendedTy) ?? 0
    }

    // Extend names carry the file name without its path, so files with the same name in one package must
    // share an index space. Common-part files follow the specific-part files, so the extends of later
    // same-named files are counted first; this keeps the names already used by the common CHIR
    // (BaseMangler.cpp GetIndexOfExtend, upstream !2300).
    public func CountExtendsInLaterSameNamedFiles(file: File, extendedTy: String): Int64 {
        var count: Int64 = 0
        if (let Some(curPackage) <- file.curPackage) {
            var afterFile = false
            for (other in curPackage.files) {
                if (refEq(other, file)) {
                    afterFile = true
                    continue
                }
                if (!afterFile || other.fileName != file.fileName) {
                    continue
                }
                count += CountExtendsInFile(other, extendedTy)
            }
        }
        return count
    }

    public func GetIndexOfLocalWildcardVar(node: Node, target: VarWithPatternDecl): Option<Int64> {
        if (let Some(root) <- GetVariableKey(node)) {
            return localWildcards.Index(root, "", target)
        }
        return None
    }

    public func GetIndexOfVar(node: Node, target: VarDeclAbstract): Option<Int64> {
        if (let Some(root) <- GetVariableKey(node)) {
            return variables.Index(root, target.identifier.Val(), target)
        }
        return None
    }

    internal func CountFuncs(node: Node, name: String): Int64 {
        let key = GetDeclKey(node) ?? return 0
        return functions.Count(key, name) ?? 0
    }

    public func GetIndexOfFunc(node: Node, target: FuncDecl): Option<Int64> {
        if (let Some(key) <- GetDeclKey(node)) {
            return functions.Index(key, target.identifier.Val(), target)
        }
        return None
    }

    public func GetIndexOfLambda(node: Node, target: LambdaExpr): Option<Int64> {
        var key: Option<Node> = None
        var annotation: Option<ArrayLit> = None
        if (let Some(lambda) <- (node as LambdaExpr)) { if (let Some(body) <- lambda.funcBody) { key = body } }
        else if (let Some(fd) <- (node as FuncDecl)) { if (let Some(body) <- fd.funcBody) { key = body }; annotation = fd.annotationsArray }
        else if (let Some(ctor) <- (node as PrimaryCtorDecl)) { if (let Some(body) <- ctor.funcBody) { key = body }; annotation = ctor.annotationsArray }
        else if (let Some(vda) <- (node as VarDeclAbstract)) {
            if (HasLambdaScope(vda)) { key = vda; annotation = vda.annotationsArray }
        }
        var offset: Int64 = 0
        if (let Some(root) <- key) {
            if (let Some(i) <- lambdas.Index(root, "", target)) { return i }
            offset = lambdas.Count(root, "") ?? 0
        }
        if (let Some(root) <- annotation) {
            if (let Some(i) <- lambdas.Index(root, "", target)) { return offset + i }
        }
        throw IllegalArgumentException("index of lambda has no value")
    }
}
