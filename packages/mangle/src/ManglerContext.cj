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

// Groups are keyed by (scope.objectId, spelling). One primitive chain resolves
// group-hash collisions and another links declarations in collection order.
public struct MangleEntrySlot {
    let ownerId: Int64
    var collision: Int32
    var head: Int32 = -1
    var tail: Int32 = -1
    var count: Int32 = 0

    init(ownerId: Int64, collision: Int32) {
        this.ownerId = ownerId
        this.collision = collision
    }
}

private type PlainGroups<T> = HashMap<Node, ArrayList<T>>
private type NamedGroups<T> = HashMap<Node, HashMap<String, ArrayList<T>>>

private class FlatGroups<T> where T <: Node {
    private var buckets = Array<Int32>(8, repeat: -1)
    let slots = ArrayList<MangleEntrySlot>(0)
    // Keep the original keys and values for the public mutable map accessors.
    let owners = ArrayList<Node>(0)
    let names = ArrayList<String>(0)
    let values = ArrayList<T>(0)
    let nextValue = ArrayList<Int32>(0)

    func Find(owner: Node, name: String, hash: Int64): Int32 {
        var g = buckets[hash & (buckets.size - 1)]
        while (g >= 0) {
            let i = Int64(g)
            if (slots[i].ownerId == owner.objectId && names[i] == name) { return g }
            g = slots[i].collision
        }
        return -1
    }

    private func GrowBuckets(): Unit {
        let grown = Array<Int32>(buckets.size * 2, repeat: -1)
        for (i in 0..slots.size) {
            var slot = slots[i]
            let bucket = (slot.ownerId ^ names[i].hashCode()) & (grown.size - 1)
            slot.collision = grown[bucket]
            slots[i] = slot
            grown[bucket] = Int32(i)
        }
        buckets = grown
    }

    func Add(owner: Node, name: String, value: T): Unit {
        let hash = owner.objectId ^ name.hashCode()
        var group = Find(owner, name, hash)
        if (values.size >= Int64(Int32.Max)) { throw IllegalStateException("mangler table is full") }
        if (group < 0) {
            if (slots.size == buckets.size) { GrowBuckets() }
            let bucket = hash & (buckets.size - 1)
            group = Int32(slots.size)
            slots.add(MangleEntrySlot(owner.objectId, buckets[bucket]))
            owners.add(owner)
            names.add(name)
            buckets[bucket] = group
        }
        let i = Int64(group)
        let index = Int32(values.size)
        values.add(value)
        nextValue.add(-1)
        var slot = slots[i]
        if (slot.tail < 0) { slot.head = index }
        else { nextValue[Int64(slot.tail)] = index }
        slot.tail = index
        slot.count++
        slots[i] = slot
    }

    func CopyGroup(i: Int64): ArrayList<T> {
        let result = ArrayList<T>(Int64(slots[i].count))
        var link = slots[i].head
        while (link >= 0) {
            result.add(values[Int64(link)])
            link = nextValue[Int64(link)]
        }
        return result
    }
}

private let mapAccessMutex = Mutex()

// Collection is single-writer. Export workers only read the finished index.
// A client can retain and mutate the original HashMap or any nested list, so
// the first public map access transfers that index to the concrete map.

private class MangleIndex<T> where T <: Node {
    private var flat: Option<FlatGroups<T>> = None
    private var plain: Option<PlainGroups<T>> = None
    private var named: Option<NamedGroups<T>> = None

    func PlainMap(): PlainGroups<T> {
        synchronized(mapAccessMutex) {
            if (let Some(map) <- plain) { return map }
            let map = PlainGroups<T>()
            if (let Some(f) <- flat) {
                for (i in 0..f.slots.size) { map[f.owners[i]] = f.CopyGroup(i) }
            }
            plain = map
            flat = None
            return map
        }
    }

    func NamedMap(): NamedGroups<T> {
        synchronized(mapAccessMutex) {
            if (let Some(map) <- named) { return map }
            let map = NamedGroups<T>()
            if (let Some(f) <- flat) {
                for (i in 0..f.slots.size) {
                    let owner = f.owners[i]
                    if (!map.contains(owner)) { map[owner] = HashMap<String, ArrayList<T>>() }
                    map[owner][f.names[i]] = f.CopyGroup(i)
                }
            }
            named = map
            flat = None
            return map
        }
    }

    func Add(owner: Node, name: String, value: T): Unit {
        if (let Some(map) <- plain) {
            if (!map.contains(owner)) { map[owner] = ArrayList<T>() }
            map[owner].add(value)
        } else if (let Some(map) <- named) {
            if (!map.contains(owner)) { map[owner] = HashMap<String, ArrayList<T>>() }
            let groups = map[owner]
            if (!groups.contains(name)) { groups[name] = ArrayList<T>() }
            groups[name].add(value)
        } else {
            if (flat.isNone()) { flat = FlatGroups<T>() }
            flat.getOrThrow().Add(owner, name, value)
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
        if (let Some(f) <- flat) {
            let g = f.Find(owner, name, owner.objectId ^ name.hashCode())
            if (g >= 0) { return Int64(f.slots[Int64(g)].count) }
        } else if (let Some(values) <- ExposedGroup(owner, name)) { return values.size }
        return None
    }

    func Index(owner: Node, name: String, target: T): Option<Int64> {
        if (let Some(f) <- flat) {
            let g = f.Find(owner, name, owner.objectId ^ name.hashCode())
            if (g < 0) { return None }
            var link = f.slots[Int64(g)].head
            var index: Int64 = 0
            while (link >= 0) {
                if (f.values[Int64(link)].objectId == target.objectId) { return index }
                link = f.nextValue[Int64(link)]
                index++
            }
        } else if (let Some(values) <- ExposedGroup(owner, name)) {
            for (i in 0..values.size) {
                if (values[i].objectId == target.objectId) { return i }
            }
        }
        return None
    }
}

public class ManglerContext {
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
    public let fileIndexes = ArrayList<UInt64>()

    public static func ReduceUnitTestPackageName(pkgName: String): String {
        let suffix = "$test"
        return if (EndsWith(pkgName, suffix)) { pkgName[0..pkgName.size - suffix.size] } else { pkgName }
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
        if (let Some(key) <- GetDeclKey(node)) {
            Walker(key, visitPre: { child: Node =>
                if (let Some(fd) <- (child as FuncDecl)) {
                    if (child != key) {
                        functions.Add(key, fd.identifier.Val(), fd)
                    }
                }
                VisitAction.WALK_CHILDREN
            }).Walk()
        }
    }

    public func SaveLocalWildcardVar2Decl(node: Node): Unit {
        if (let Some(root) <- GetVariableKey(node)) {
            Walker(root, visitPre: { child: Node =>
                if (let Some(vda) <- (child as VarWithPatternDecl)) {
                    if (child != root) {
                        localWildcards.Add(root, "", vda)
                    }
                } else if (child is FuncBody && child != root) { return VisitAction.SKIP_CHILDREN }
                VisitAction.WALK_CHILDREN
            }).Walk()
        }
    }

    public func SaveVar2CurDecl(node: Node): Unit {
        if (let Some(root) <- GetVariableKey(node)) {
            Walker(root, visitPre: { child: Node =>
                if (let Some(vda) <- (child as VarDeclAbstract)) {
                    if (child != root) {
                        variables.Add(root, vda.identifier.Val(), vda)
                    }
                } else if (child is FuncBody && child != root) { return VisitAction.SKIP_CHILDREN }
                VisitAction.WALK_CHILDREN
            }).Walk()
        }
    }

    public func SaveLambda2CurDecl(node: Node): Unit {
        let keys = ArrayList<Node>()
        if (let Some(lambda) <- (node as LambdaExpr)) { keys.add(lambda.funcBody.getOrThrow()) }
        else if (let Some(fd) <- (node as FuncDecl)) {
            keys.add(fd.funcBody.getOrThrow())
            if (let Some(array) <- fd.annotationsArray) { keys.add(array) }
        } else if (let Some(ctor) <- (node as PrimaryCtorDecl)) {
            keys.add(ctor.funcBody.getOrThrow())
            if (let Some(array) <- ctor.annotationsArray) { keys.add(array) }
        } else if (let Some(vda) <- (node as VarDeclAbstract)) {
            if (vda.TestAttr(Attribute.GLOBAL) || (if (let Some(outer) <- vda.outerDecl) {
                outer.astKind == ASTKind.CLASS_DECL || outer.astKind == ASTKind.INTERFACE_DECL ||
                outer.astKind == ASTKind.STRUCT_DECL || outer.astKind == ASTKind.ENUM_DECL
            } else { false })) {
                keys.add(vda)
                if (let Some(array) <- vda.annotationsArray) { keys.add(array) }
            }
        }
        for (key in keys) {
            Walker(key, visitPre: { child: Node =>
                if (let Some(lambda) <- (child as LambdaExpr)) {
                    if (child != key) {
                        lambdas.Add(key, "", lambda)
                    }
                } else if (child is FuncBody && child != key) { return VisitAction.SKIP_CHILDREN }
                VisitAction.WALK_CHILDREN
            }).Walk()
        }
    }

    public func SaveExtend2CurFile(file: File, node: ExtendDecl): Unit {
        extensions.Add(file, node.extendedType.getOrThrow().GetTy().getOrThrow().String(), node)
    }

    public func GetIndexOfGlobalWildcardVar(file: File, target: VarWithPatternDecl): Option<Int64> {
        if (file.fileHash == 0) { return None }
        return globalWildcards.Index(file, "", target)
    }

    public func GetIndexOfExtend(file: File, target: ExtendDecl): Option<Int64> {
        let extendedTy = target.extendedType.getOrThrow().GetTy().getOrThrow().String()
        if (let Some(i) <- extensions.Index(file, extendedTy, target)) {
            return i + CountExtendsInLaterSameNamedFiles(file, extendedTy)
        }
        // The original subscript throws for an unregistered file/type group.
        if (extensions.Count(file, extendedTy).isNone()) { let _ = file2ExtendDecl[file][extendedTy] }
        return None
    }

    // Extend names carry the file name without its path, so files with the same name in one package must
    // share an index space. Common-part files follow the specific-part files, so the extends of later
    // same-named files are counted first; this keeps the names already used by the common CHIR
    // (BaseMangler.cpp GetIndexOfExtend, upstream !2300).
    private func CountExtendsInLaterSameNamedFiles(file: File, extendedTy: String): Int64 {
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
                count += extensions.Count(other, extendedTy) ?? 0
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
            if (vda.TestAttr(Attribute.GLOBAL) || (if (let Some(outer) <- vda.outerDecl) {
                outer.astKind == ASTKind.CLASS_DECL || outer.astKind == ASTKind.INTERFACE_DECL ||
                outer.astKind == ASTKind.STRUCT_DECL || outer.astKind == ASTKind.ENUM_DECL
            } else { false })) { key = vda; annotation = vda.annotationsArray }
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
