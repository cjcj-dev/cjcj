package cjcj::chir

import std.collection.*
import cjcj::ast.{AttributePack as AstAttributePack, Attribute as AstAttribute, Decl as AstDecl,
    HasLocalModifier, TokenKind as SourceTokenKind, VarDecl as AstVarDecl}
import cjcj::ast.Position as AstPosition

public class ElementList {
    public let stableOrderValue: ArrayList<AstDecl> = ArrayList<AstDecl>()
    private let seen = HashMap<Int64, ArrayList<AstDecl>>()

    public init() {}

    public func AddElement(element: AstDecl): Unit {
        let key = element.hashCode()
        let bucket = seen.get(key) ?? ArrayList<AstDecl>()
        if (bucket.any({ item => item == element })) { return }
        bucket.add(element)
        seen[key] = bucket
        stableOrderValue.add(element)
    }

    public func AddElements(elements: ArrayList<AstDecl>): Unit {
        for (element in elements) {
            AddElement(element)
        }
    }

    public func HasElement(element: AstDecl): Bool {
        return seen.get(element.hashCode())?.any({ item => item == element }) ?? false
    }
}

private func BuildAttr(attrs: AstAttributePack): AttributeInfo {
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

func BuildVarDeclAttr(decl: AstVarDecl): AttributeInfo {
    let attrInfo = BuildAttr(decl.GetAttrs())
    if (HasLocalModifier(decl, SourceTokenKind.DEMODE)) { attrInfo.Enable(Attribute.DEMODE) }
    if (!decl.isVar) {
        attrInfo.Enable(Attribute.READONLY)
    }
    if (decl.IsConst()) {
        attrInfo.Enable(Attribute.CONST)
    }
    return attrInfo
}

func GetDeclLoc(context: CHIRContext, decl: AstDecl): DebugLocation {
    let begin = decl.identifier.Begin()
    return TranslateLocationWithoutScope(context, begin, decl.identifier.End())
}

// C++: CHIR/AST2CHIR/Utils.cpp:96-101 converts the AST int line/column with unsigned(), which wraps
// synthesized negative positions instead of failing.
func AsUnsignedPosition(value: Int64): UInt32 {
    return UInt32(value & 0xFFFF_FFFF)
}

func TranslateLocationWithoutScope(context: CHIRContext, beginPos: AstPosition,
    endPos: AstPosition): DebugLocation {
    let fileId = UInt32(beginPos.fileID)
    return DebugLocation(context.GetSourceFileName(fileId), fileId,
        Position(AsUnsignedPosition(Int64(beginPos.line)), AsUnsignedPosition(Int64(beginPos.column))),
        Position(AsUnsignedPosition(Int64(endPos.line)), AsUnsignedPosition(Int64(endPos.column))),
        scopeInfo: ArrayList<Int64>([0]))
}

foreign {
    func CJSelfhostStrtoldToFloat32(value: CString): Float64
}

// Single-entry memo for ChirStringTable.PreparedId keyed by the exact path string.
// Debug locations of consecutive AST nodes nearly always come from the same file, so a
// String equality check replaces the hash + table probe. Misses (and failures) defer to
// PreparedId unchanged, so returned ids and thrown errors are identical to the uncached call.
// Not thread-safe by design: each ArenaTranslator owns one instance and runs on one thread.
internal class ArenaLastPathId {
    private var hasLast: Bool = false
    private var lastPath: String = ""
    private var lastId: StrId = 0

    func Resolve(path: String, table: ChirStringTable): StrId {
        if (hasLast && lastPath == path) { return lastId }
        let id = table.PreparedId(path)
        lastPath = path
        lastId = id
        hasLast = true
        return id
    }
}

// Translators that are prepared but not yet run are the only owners of their
// prepare-time side tables, so direct lowering prepares and runs a fixed window
// of items at a time. The window is a constant rather than a function of the
// worker count: the items, their preparation order and the publish order are the
// same for every job count.
let ARENA_A2C_DIRECT_BATCH: Int64 = 1024

// End of the window that starts at `lo`; a non-positive batch still advances.
func ArenaDirectBatchEnd(lo: Int64, total: Int64, batch: Int64): Int64 {
    let step = if (batch > 0) { batch } else { 1 }
    if (total - lo > step) { lo + step } else { total }
}

// Import preserves the block order of each group and instruction order within each block.
// For a flat body only the block directory is needed to locate the recorded terminators.
private func IndexImportedBlocks(body: ChirFuncArena, group: BlockGroup, groupId: GroupId,
    ids: HashMap<Block, BlockId>): Unit {
    let row = body.ReadGroup(groupId)
    let span = ArenaSpan(start: row.blockStart, len: row.blockLen)
    let blocks = group.GetBlocksRef()
    for (i in 0..blocks.size) {
        let block = blocks[i]
        let id = body.IdAt(span, UInt32(i))
        ids[block] = id
        if (body.GroupCount() == 1) { continue }
        var exprId = body.ReadBlock(id).firstExpr
        for (expr in block.GetExpressionsRef()) {
            if (let Some(groups) <- expr.GetBlockGroupsRef()) {
                let children = body.OwnedGroups(exprId)
                for (j in 0..groups.size) {
                    IndexImportedBlocks(body, groups[j], body.IdAt(children, UInt32(j)), ids)
                }
            }
            exprId = body.ReadLink(exprId).next
        }
    }
}

func ArenaApplyMaybeUnreachable(arena: ChirArenaPackage, body: ChirFuncArena, group: BlockGroup,
    pending: HashMap<Block, Expression>): Unit {
    if (pending.isEmpty()) { return }
    let blocks = HashMap<Block, BlockId>()
    IndexImportedBlocks(body, group, body.RootGroup(), blocks)
    for ((block, id) in blocks) {
        let term = pending.remove(block) ?? continue
        let source = term.GetParentBlock() ?? continue
        let sourceId = blocks.get(source) ?? continue
        let exprs = source.GetExpressionsRef()
        var legacy = exprs.size
        var imported = body.ReadBlock(sourceId).lastExpr
        while (legacy > 0) {
            legacy--
            if (refEq(exprs[legacy], term)) {
                arena.maybeUnreachable[(UInt64(body.FunctionId()) << 32) | UInt64(id)] = imported
                break
            }
            imported = body.ReadLink(imported).prev
        }
    }
}
