package cjcj::chir.opt

import cjcj::chir.*
import cjcj::utils.CORE_PACKAGE_NAME
import std.collection.*
import std.sort.sort

public class ArenaScalarReplacement {
    public static func RunOnPackage(pkg: ChirArenaPackage, jobs!: Int64 = 1): Int64 {
        let analysis = ArenaEscapeAnalysis.AnalyzePackage(pkg)
        pkg.typeArena.WithReadOnlyTypes({ =>
            RunArenaLocalPass(pkg, jobs, { body =>
                let facts = analysis.FunctionFacts(body.FunctionId()) ?? return 0
                Rewrite(body, facts)
            })
        })
    }

    public static func Run(body: ChirFuncArena): Int64 {
        Rewrite(body, ArenaEscapeAnalysis.AnalyzeFunction(body))
    }

    private static func Rewrite(body: ChirFuncArena, facts: ArenaEscapeFunctionFacts): Int64 {
        let root = body.RootGroup()
        if (root == ARENA_INVALID_ID) { return 0 }
        let candidates = facts.NonEscapingAllocations()
        if (candidates.isEmpty()) { return 0 }
        let fn = body.Types().ReadFunction(body.FunctionId())
        if (ArenaOptAttr(fn.attrBits, fn.attrHigh, Attribute.EXCLAVE)) { return 0 }

        let scalarizer = ArenaFieldScalarizer(body, root)
        var changed = 0i64
        for (value in candidates) {
            // Escape analysis also checks fixed layout, weak references and
            // inherited finalizers. Keep region-managed storage in CHIR.
            if (facts.RegionEscape(value) || facts.LocalMode(value) != CHIRMode.NONE) { continue }
            let plan = scalarizer.Plan(value) ?? continue
            if (changed == 0) { body.Unfreeze() }
            for ((expr, source) in plan where source != ARENA_INVALID_ID) {
                body.ReplaceUses(body.ReadExpr(expr).result, source)
            }
            for (i in 0..plan.size) { body.RemoveExpr(plan[plan.size - 1 - i][0]) }
            changed++
        }
        if (changed != 0) { ChirArenaVerifier.Verify(body) }
        return changed
    }
}

private class ArenaFieldScalarizer {
    private let body: ChirFuncArena
    private let types: ChirTypeReader
    private let params: HashSet<ValId>
    private let protectedValues: HashSet<ValId>
    private let order: Array<Int64>
    private let segment: Array<ExprId>

    init(body: ChirFuncArena, root: GroupId) {
        this.body = body
        types = body.Types()
        let group = body.ReadGroup(root)
        params = HashSet<ValId>(ArenaOptParameters(body, group))
        protectedValues = ArenaOptProtectedValues(body)
        order = Array<Int64>(Int64(body.ExprCount()), repeat: -1)
        segment = Array<ExprId>(order.size, repeat: ARENA_INVALID_ID)
        IndexPaths(group)
    }

    // Each segment follows plain gotos into blocks with a unique predecessor.
    // The entry, joins, EH edges and region boundaries start a new segment.
    private func IndexPaths(group: GroupSlot): Unit {
        var position = 0i64
        for (i in 0..group.blockLen) {
            var block = ArenaBlockAt(body, group, i)
            if (LinearPredecessor(block, group.entry) != ARENA_INVALID_ID) { continue }
            var start = body.ReadBlock(block).firstExpr
            while (block != ARENA_INVALID_ID) {
                let row = body.ReadBlock(block)
                var expr = row.firstExpr
                while (expr != ARENA_INVALID_ID) {
                    let kind = ArenaKind(body, expr)
                    if (kind == ExprKind.START_REGION || kind == ExprKind.END_REGION) { start = expr }
                    order[Int64(expr)] = position
                    segment[Int64(expr)] = start
                    position++
                    expr = body.ReadLink(expr).next
                }
                if (row.lastExpr == ARENA_INVALID_ID || ArenaKind(body, row.lastExpr) != ExprKind.GOTO) { break }
                let next = body.ReadValue(body.Operand(row.lastExpr, 0)).meta
                if (LinearPredecessor(next, group.entry) != block) { break }
                block = next
            }
        }
    }

    private func LinearPredecessor(block: BlockId, entry: BlockId): BlockId {
        let row = body.ReadBlock(block)
        if (block == entry || row.predLen != 1 || row.flags != 0) { return ARENA_INVALID_ID }
        let prev = body.Predecessor(block, 0)
        let term = body.ReadBlock(prev).lastExpr
        if (term == ARENA_INVALID_ID || ArenaKind(body, term) != ExprKind.GOTO) { return ARENA_INVALID_ID }
        return prev
    }

    private func Earlier(def: ExprId, use: ExprId): Bool {
        def != ARENA_INVALID_ID && !body.IsDeleted(def) && segment[Int64(def)] != ARENA_INVALID_ID &&
            segment[Int64(def)] == segment[Int64(use)] && order[Int64(def)] < order[Int64(use)]
    }

    private func Available(value: ValId, use: ExprId): Bool {
        let tag = ArenaValueTag(value)
        if (tag == ARENA_LOCAL) { return Earlier(body.ReadValue(value).defExpr, use) }
        if (tag == ARENA_PARAMETER) { return params.contains(value) }
        return tag == ARENA_LITERAL || tag == ARENA_GLOBAL
    }

    private func Discardable(expr: ExprId): Bool {
        let result = body.ReadExpr(expr).result
        result == ARENA_INVALID_ID || (!protectedValues.contains(result) && body.ReadValue(result).userLen == 0)
    }

    private func CanReplace(result: ValId, expr: ExprId, ty: ChirTypeId): Bool {
        if (result == ARENA_INVALID_ID || protectedValues.contains(result) || body.ReadValue(result).typeId != ty) {
            return false
        }
        for (i in 0..body.ReadValue(result).userLen) {
            if (!Earlier(expr, body.User(result, i))) { return false }
        }
        return true
    }

    // The entire use graph and each reaching store must be proven before editing.
    // An empty key denotes an address projection or debug instruction to erase.
    func Plan(value: ValId): Option<Array<(ExprId, ValId)>> {
        let alloc = body.ReadValue(value).defExpr
        if (alloc == ARENA_INVALID_ID || body.IsDeleted(alloc) || protectedValues.contains(value) ||
            segment[Int64(alloc)] == ARENA_INVALID_ID) { return None }
        let kind = ArenaKind(body, alloc)
        let boxed = kind == ExprKind.BOX
        let resultTy = body.ReadValue(value).typeId
        let rootTy = if (boxed) {
            let payloadTy = body.ReadValue(body.Operand(alloc, 0)).typeId
            if (!IsBox(types, StripRef(types, resultTy)) ||
                types.TypeArgument(StripRef(types, resultTy), 0) != payloadTy ||
                !IsValueType(types, payloadTy) || IsFunc(types, payloadTy) ||
                !Available(body.Operand(alloc, 0), alloc)) { return None }
            payloadTy
        } else {
            if (kind != ExprKind.ALLOCATE) { return None }
            let ty = ArenaPayloadType(body, alloc)
            if (!IsRef(types, resultTy) || StripRef(types, resultTy) != ty ||
                !(IsClass(types, ty) || IsStruct(types, ty) || IsTuple(types, ty))) { return None }
            if ((IsClass(types, ty) || IsStruct(types, ty)) && !OrdinaryNominal(ty)) { return None }
            ty
        }

        let accesses = ArrayList<(ExprId, String)>()
        let paths = HashSet<String>()
        let prefixes = HashSet<String>()
        for (i in 0..body.ReadValue(value).userLen) {
            let user = body.User(value, i)
            if (!Earlier(alloc, user)) { return None }
            if (ArenaKind(body, user) == ExprKind.DEBUGEXPR && Discardable(user)) {
                accesses.add((user, ""))
            } else if (boxed) {
                if (!CollectUnbox(user, rootTy, accesses)) { return None }
            } else if (!CollectField(user, value, rootTy, paths, prefixes, accesses)) {
                return None
            }
        }
        sort(accesses, by: { a: (ExprId, String), b: (ExprId, String) => order[Int64(a[0])].compare(order[Int64(b[0])]) })

        let latest = HashMap<String, ValId>()
        let forwarded = HashMap<ValId, ValId>()
        let plan = ArrayList<(ExprId, ValId)>(accesses.size + 1)
        plan.add((alloc, ARENA_INVALID_ID))
        if (boxed) { latest["box/"] = body.Operand(alloc, 0) }
        for ((expr, path) in accesses) {
            var replacement = ARENA_INVALID_ID
            if (!path.isEmpty()) {
                let op = ArenaKind(body, expr)
                if (op == ExprKind.STORE || op == ExprKind.STORE_ELEMENT_REF) {
                    let input = body.Operand(expr, 0)
                    if (!Available(input, expr)) { return None }
                    latest[path] = forwarded.get(input) ?? input
                } else {
                    replacement = latest.get(path) ?? return None
                    forwarded[body.ReadExpr(expr).result] = replacement
                }
            }
            plan.add((expr, replacement))
        }
        return Some(plan.toArray())
    }

    private func CollectUnbox(expr: ExprId, ty: ChirTypeId, accesses: ArrayList<(ExprId, String)>): Bool {
        let result = body.ReadExpr(expr).result
        match (ArenaKind(body, expr)) {
            case ExprKind.UNBOX_TO_VALUE =>
                if (!CanReplace(result, expr, ty)) { return false }
                accesses.add((expr, "box/"))
                true
            case ExprKind.UNBOX_TO_REF => CollectAddress(expr, result, ty, "box/", accesses)
            case _ => false
        }
    }

    private func CollectField(expr: ExprId, base: ValId, rootTy: ChirTypeId, paths: HashSet<String>,
        prefixes: HashSet<String>, accesses: ArrayList<(ExprId, String)>): Bool {
        let kind = ArenaKind(body, expr)
        if (kind != ExprKind.GET_ELEMENT_REF && kind != ExprKind.FIELD && kind != ExprKind.STORE_ELEMENT_REF) {
            return false
        }
        let span = body.Payload(expr)
        if (span.len == 0) { return false }
        var ty = rootTy
        var path = ""
        for (i in 0..span.len) {
            // Traversing another reference would access a different allocation.
            if (i != 0 && !(IsStruct(types, ty) || IsTuple(types, ty))) { return false }
            let index = body.WordAt(span, i)
            ty = MemberType(ty, index) ?? return false
            path += index.toString() + "/"
            if (i + 1 < span.len) {
                if (paths.contains(path)) { return false }
                prefixes.add(path)
            }
        }
        if (prefixes.contains(path) || types.ReadType(StripAllRefs(types, ty)).modal != 0) { return false }
        paths.add(path)
        let result = body.ReadExpr(expr).result
        if (kind == ExprKind.GET_ELEMENT_REF) { return CollectAddress(expr, result, ty, path, accesses) }
        if (kind == ExprKind.FIELD) {
            if (!CanReplace(result, expr, ty)) { return false }
        } else if (!IsStore(expr, base, ty)) { return false }
        accesses.add((expr, path))
        return true
    }

    private func CollectAddress(expr: ExprId, addr: ValId, ty: ChirTypeId, path: String,
        accesses: ArrayList<(ExprId, String)>): Bool {
        if (addr == ARENA_INVALID_ID || protectedValues.contains(addr)) { return false }
        let refTy = body.ReadValue(addr).typeId
        if (!IsRef(types, refTy) || StripRef(types, refTy) != ty) { return false }
        accesses.add((expr, ""))
        for (i in 0..body.ReadValue(addr).userLen) {
            let user = body.User(addr, i)
            if (!Earlier(expr, user)) { return false }
            match (ArenaKind(body, user)) {
                case ExprKind.DEBUGEXPR =>
                    if (!Discardable(user)) { return false }
                    accesses.add((user, ""))
                case ExprKind.LOAD =>
                    if (!CanReplace(body.ReadExpr(user).result, user, ty)) { return false }
                    accesses.add((user, path))
                case ExprKind.STORE =>
                    if (!IsStore(user, addr, ty)) { return false }
                    accesses.add((user, path))
                case _ => return false
            }
        }
        return true
    }

    private func IsStore(expr: ExprId, addr: ValId, ty: ChirTypeId): Bool {
        let value = body.Operand(expr, 0)
        body.Operand(expr, 1) == addr && value != addr && body.ReadValue(value).typeId == ty &&
            !ArenaHasAttr(body.ValueAttributes(value), Attribute.FOREIGN) && Discardable(expr)
    }

    private func OrdinaryNominal(ty: ChirTypeId, inherited!: Bool = false): Bool {
        let row = types.ReadType(ty)
        if (row.defId == ARENA_INVALID_ID || row.modal != 0) { return false }
        let def = types.ReadDefinition(row.defId)
        let generic = row.argLen != 0 || def.genericDecl != ARENA_INVALID_ID || def.genericParams.len != 0
        if ((generic && (!inherited || def.members.len != 0)) || def.isCStruct ||
            ArenaHasAttr((def.attrBits, def.attrHigh), Attribute.IMPORTED) ||
            ArenaHasAttr((def.attrBits, def.attrHigh), Attribute.FOREIGN)) { return false }
        // The backend gives these classes special GC and volatile accesses.
        return def.packageName == ARENA_INVALID_ID || types.ReadString(def.packageName) != CORE_PACKAGE_NAME ||
            def.sourceName == ARENA_INVALID_ID ||
            (types.ReadString(def.sourceName) != "Reference" && types.ReadString(def.sourceName) != "ReferenceQueue")
    }

    private func MemberType(ty: ChirTypeId, index: UInt64): Option<ChirTypeId> {
        if (IsTuple(types, ty)) {
            if (index >= UInt64(types.ReadType(ty).argLen)) { return None }
            return Some(types.TypeArgument(ty, UInt32(index)))
        }
        // CHIR numbers inherited fields before fields declared in the class.
        let members = ArrayList<ArenaSpan>()
        var owner = ty
        while (owner != ARENA_INVALID_ID) {
            if (!(IsClass(types, owner) || IsStruct(types, owner)) ||
                !OrdinaryNominal(owner, inherited: owner != ty)) { return None }
            let def = types.ReadDefinition(types.ReadType(owner).defId)
            members.add(def.members)
            owner = def.superClass
        }
        var offset = index
        for (i in 0..members.size) {
            let span = members[members.size - 1 - i]
            if (offset < UInt64(span.len)) {
                let member = types.ReadMember(types.DeclarationIdAt(span, UInt32(offset)))
                if (member.typeId == ARENA_INVALID_ID) { return None }
                return Some(member.typeId)
            }
            offset -= UInt64(span.len)
        }
        return None
    }
}
