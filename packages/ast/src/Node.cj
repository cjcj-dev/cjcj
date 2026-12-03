package cjcj::ast

import std.collection.*
import std.sync.{AtomicInt64, Mutex}

public enum ForInKind {
    | FORIN_INVALID
    | FORIN_RANGE
    | FORIN_STRING
    | FORIN_ITER
}

public enum StringKind {
    | NORMAL
    | JSTRING
    | MULTILINE
    | MULTILINE_RAW
}

public func StringKindIndex(kind: StringKind): Int64 {
    return match (kind) {
        case StringKind.NORMAL => 0
        case StringKind.JSTRING => 1
        case StringKind.MULTILINE => 2
        case StringKind.MULTILINE_RAW => 3
    }
}

public enum SuffixKind {
    | NONE
    | QUEST
}

private func GetOutermostMacroInvocation(node: Node): Option<MacroInvocation> {
    var cur = node
    while (let Some(parent) <- cur.curMacroCall) {
        cur = parent
    }
    return cur.GetInvocation()
}

private func FindPositionByUInt64Key(entries: ArrayList<(UInt64, Position)>, key: UInt64): Option<Position> {
    for (entry in entries) {
        if (entry[0] == key) {
            return entry[1]
        }
    }
    return None
}

private class AstObjectIdAllocator {
    private static let nextId = AtomicInt64(1)

    public static func Next(): Int64 {
        return nextId.fetchAdd(1)
    }
}

private let nodeKindBUILTIN_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.BUILTIN_DECL))
private let nodeKindCLASS_BODY: UInt8 = UInt8(ASTKindIndex(ASTKind.CLASS_BODY))
private let nodeKindCLASS_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.CLASS_DECL))
private let nodeKindDECL: UInt8 = UInt8(ASTKindIndex(ASTKind.DECL))
private let nodeKindDO_WHILE_EXPR: UInt8 = UInt8(ASTKindIndex(ASTKind.DO_WHILE_EXPR))
private let nodeKindDUMMY_BODY: UInt8 = UInt8(ASTKindIndex(ASTKind.DUMMY_BODY))
private let nodeKindENUM_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.ENUM_DECL))
private let nodeKindEXCLAVE_EXPR: UInt8 = UInt8(ASTKindIndex(ASTKind.EXCLAVE_EXPR))
private let nodeKindEXPR: UInt8 = UInt8(ASTKindIndex(ASTKind.EXPR))
private let nodeKindEXTEND_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.EXTEND_DECL))
private let nodeKindFOR_IN_EXPR: UInt8 = UInt8(ASTKindIndex(ASTKind.FOR_IN_EXPR))
private let nodeKindFUNC_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.FUNC_DECL))
private let nodeKindGENERIC_PARAM_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.GENERIC_PARAM_DECL))
private let nodeKindINTERFACE_BODY: UInt8 = UInt8(ASTKindIndex(ASTKind.INTERFACE_BODY))
private let nodeKindINTERFACE_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.INTERFACE_DECL))
private let nodeKindINVALID_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.INVALID_DECL))
private let nodeKindINVALID_EXPR: UInt8 = UInt8(ASTKindIndex(ASTKind.INVALID_EXPR))
private let nodeKindINVALID_TYPE: UInt8 = UInt8(ASTKindIndex(ASTKind.INVALID_TYPE))
private let nodeKindLAMBDA_EXPR: UInt8 = UInt8(ASTKindIndex(ASTKind.LAMBDA_EXPR))
private let nodeKindMACRO_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.MACRO_DECL))
private let nodeKindMACRO_EXPAND_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.MACRO_EXPAND_DECL))
private let nodeKindMACRO_EXPAND_EXPR: UInt8 = UInt8(ASTKindIndex(ASTKind.MACRO_EXPAND_EXPR))
private let nodeKindMACRO_EXPAND_PARAM: UInt8 = UInt8(ASTKindIndex(ASTKind.MACRO_EXPAND_PARAM))
private let nodeKindPRIMARY_CTOR_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.PRIMARY_CTOR_DECL))
private let nodeKindPROP_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.PROP_DECL))
private let nodeKindSTRUCT_BODY: UInt8 = UInt8(ASTKindIndex(ASTKind.STRUCT_BODY))
private let nodeKindSTRUCT_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.STRUCT_DECL))
private let nodeKindTYPE_ALIAS_DECL: UInt8 = UInt8(ASTKindIndex(ASTKind.TYPE_ALIAS_DECL))
private let nodeKindWHILE_EXPR: UInt8 = UInt8(ASTKindIndex(ASTKind.WHILE_EXPR))

public open class Node <: Hashable & Equatable<Node> {
    private static let lazyFieldLocks = Array<Mutex>(64, { _ => Mutex() })

    // The 64 stripes synchronize lazy backing publication during parallel Sema.
    // Callers own mutations of the collections returned by the properties.
    internal func LazyFieldLock(): Mutex {
        return lazyFieldLocks[Int64(objectId & 63)]
    }

    public var begin: Position = INVALID_POSITION
    public var end: Position = INVALID_POSITION
    private var commentsOpt: Option<CommentGroups> = None
    private static let bodySymbol = BodyTypedField<Option<Symbol>>(bodySymbolBit,
        { edits => edits.symbol }, same: SameBodyReference<Symbol>,
        sema: ({ table, node => table.FindSymbol(node) }, { table, node, value => table.SetSymbol(node, value) }))
    private var storedSymbol: Option<Symbol> = None
    public mut prop symbol: Option<Symbol> {
        get() { return bodySymbol.Read(this, storedSymbol) }
        set(value) { if (!bodySymbol.Write(this, storedSymbol, value)) { storedSymbol = value } }
    }
    public var scopeName: String = ""
    public var exportId: String = ""
    private static let bodyCurFile = BodyField<Node, Option<File>>(
        { node, value => node.storedCurFile = value }, index: 11)
    private var storedCurFile: Option<File> = None
    public mut prop curFile: Option<File> {
        get() { return bodyCurFile.Read(this, storedCurFile) }
        set(value) { if (!bodyCurFile.Write(this, this, value)) { storedCurFile = value } }
    }
    private static let bodyCurMacroCall = BodyField<Node, Option<Node>>(
        { node, value => node.storedCurMacroCall = value })
    private var storedCurMacroCall: Option<Node> = None
    public mut prop curMacroCall: Option<Node> {
        get() { return bodyCurMacroCall.Read(this, storedCurMacroCall) }
        set(value) { if (!bodyCurMacroCall.Write(this, this, value)) { storedCurMacroCall = value } }
    }
    public var scopeLevel: UInt32 = 0u32
    public var visitedByWalkerID: UInt32 = 0u32
    public var mangleAdapterId: Int64 = -1
    public let objectId: Int64
    let bodyAllocation = if (IsParallelBodySemaActive()) { CurrentBodyAllocation() } else { 0 }
    // The package coordinator assigns this before publishing syntax to workers.
    var astIdentity: UInt64 = 0
    public prop nodeId: NodeId {
        get() { if (astIdentity == 0) { NodeId.INVALID } else { NodeId(UInt32(ASTNodeIdOwner.LocalIndex(astIdentity))) } }
    }
    var semaStorage: Option<PackageSemaTable> = None

    func ReadSemaTable(): Option<PackageSemaTable> {
        let table = semaStorage ?? return None
        return if (table.CanRead(this)) { Some(table) } else { None }
    }
    public let astKind: ASTKind
    public let astKindIndex: UInt8
    public var isInMacroCall: Bool = false
    // Concrete Sema mode of this occurrence; shared Ty objects remain unqualified.
    private static let bodyResolvedMode = BodyTypedField<ASTMode>(bodyResolvedModeBit,
        { edits => edits.resolvedMode }, same: { left, right => left == right },
        sema: ({ table, node => table.FindResolvedMode(node) }, { table, node, value => table.SetResolvedMode(node, value) }))
    private var storedResolvedMode: ASTMode = ASTMode.NOT
    func StoredResolvedMode(): ASTMode { storedResolvedMode }
    func SetStoredResolvedMode(mode: ASTMode): Unit { storedResolvedMode = mode }
    func SetStoredSymbol(value: Option<Symbol>): Unit { storedSymbol = value }
    func SetStoredTy(newTy: Option<Ty>): Unit { ty = newTy }
    func SetStoredAttributeBits(bits: ASTAttributeBits): Unit { attributes = bits }
    public mut prop resolvedMode: ASTMode {
        get() { return bodyResolvedMode.Read(this, storedResolvedMode) }
        set(value) { if (!bodyResolvedMode.Write(this, storedResolvedMode, value)) { storedResolvedMode = value } }
    }
    func ApplyBodyFields(row: BodyNodeEdit, edits: BodyTypedEdits): Unit {
        if (row.Has(bodySymbolBit)) { storedSymbol = edits.symbol[row.offset] }
        if (row.Has(bodyResolvedModeBit)) { storedResolvedMode = edits.resolvedMode[row.offset] }
    }

    private var attributes: ASTAttributeBits = ASTAttributeBits()
    private var ty: Option<Ty> = Ty.GetInitialTy()

    public init() {
        objectId = AstObjectIdAllocator.Next()
        astKind = ASTKind.NODE
        astKindIndex = UInt8(ASTKindIndex(ASTKind.NODE))
    }

    public init(kind: ASTKind) {
        objectId = AstObjectIdAllocator.Next()
        astKind = kind
        astKindIndex = UInt8(ASTKindIndex(kind))
    }

    // Attachment uses the mutable property. Readers and cloners inspect the
    // optional field so that visiting a node does not give it comment storage.
    public mut prop comments: CommentGroups {
        get() {
            if (let Some(groups) <- commentsOpt) {
                return groups
            }
            RequirePrivateBodySyntax(this)
            let groups = CommentGroups()
            commentsOpt = Some(groups)
            return groups
        }
        set(value) {
            RequirePrivateBodySyntax(this)
            commentsOpt = Some(value)
        }
    }

    public func GetCommentsOrNone(): Option<CommentGroups> {
        return commentsOpt
    }

    func CopyCommentsFrom(source: Node): Unit {
        RequirePrivateBodySyntax(this)
        commentsOpt = if ((let Some(groups) <- source.commentsOpt) && !groups.IsEmpty()) {
            Some(CloneCommentGroups(groups))
        } else {
            None
        }
    }

    public operator func ==(right: Node): Bool {
        return objectId == right.objectId
    }

    public operator func !=(right: Node): Bool {
        return objectId != right.objectId
    }

    public func hashCode(): Int64 {
        return objectId.hashCode()
    }

    func StoredTy(): Option<Ty> { ty }

    public func GetTy(): Option<Ty> {
        if (let Some(table) <- semaStorage) {
            return if (table.CanRead(this)) { table.GetTy(this) } else { ty }
        }
        if (astIdentity != 0 && (let Some(results) <- CurrentBodyResults())) {
            let offset = results.Offset(this)
            if (offset >= 0) {
                let result = results.tys[offset]
                if (result.isSome()) { return result }
            }
        }
        return ty
    }

    public func TyKind(): TypeKind {
        if (let Some(value) <- GetTy()) {
            return value.kind
        }
        return TypeKind.TYPE_INITIAL
    }

    public func SetTy(newTy: Ty): Unit {
        if (let Some(table) <- semaStorage) {
            table.SetTy(this, Some(newTy))
            return
        }
        if (let Some(results) <- CurrentBodyResults()) {
            let offset = results.WriteOffset(this)
            if (offset >= 0) {
                results.SetTyAt(this, offset, Some(newTy))
                return
            }
        }
        ty = Some(newTy)
    }

    func ApplyBodyFacts(newTy: Option<Ty>, attrPresent: Bool, bits: ASTAttributeBits): Unit {
        if (newTy.isSome()) { ty = newTy }
        if (attrPresent) { attributes = bits }
    }

    public open func ToString(): String {
        return ""
    }

    func StoredAttributeBits(): ASTAttributeBits { attributes }

    private func AttributeBits(): ASTAttributeBits {
        if (let Some(table) <- semaStorage) {
            return if (table.CanRead(this)) { table.GetAttrs(this).GetBits() } else { attributes }
        }
        if (astIdentity != 0 && (let Some(results) <- CurrentBodyResults())) {
            let offset = results.Offset(this)
            if (offset >= 0 && ((results.editedMask[offset] & bodyAttrsBit) != 0)) { return results.attrs[offset] }
        }
        return attributes
    }

    private func SetAttributeBits(bits: ASTAttributeBits): Unit {
        if (let Some(table) <- semaStorage) {
            table.SetAttrs(this, bits)
            return
        }
        if (let Some(results) <- CurrentBodyResults()) {
            let offset = results.WriteOffset(this)
            if (offset >= 0) {
                results.SetAttrsAt(this, offset, bits)
                return
            }
        }
        attributes = bits
    }

    public func GetAttrs(): AttributePack {
        return AttributePack(AttributeBits())
    }

    public func CopyAttrs(attrs: AttributePack): Unit {
        SetAttributeBits(attrs.GetBits())
    }

    public func CloneAttrs(other: Node): Unit {
        SetAttributeBits(other.AttributeBits())
    }

    private func SetAttribute(attr: Attribute, enable: Bool): Unit {
        if (let Some(table) <- semaStorage) {
            table.SetAttr(this, attr, enable)
            return
        }
        if (let Some(results) <- CurrentBodyResults()) {
            let offset = results.WriteOffset(this)
            if (offset >= 0) {
                var bits = if (((results.editedMask[offset] & bodyAttrsBit) != 0)) { results.attrs[offset] } else { attributes }
                bits.SetAttr(attr, enable)
                results.SetAttrsAt(this, offset, bits)
                return
            }
        }
        attributes.SetAttr(attr, enable)
    }

    public func EnableAttr(attr: Attribute): Unit { SetAttribute(attr, true) }

    public func DisableAttr(attr: Attribute): Unit { SetAttribute(attr, false) }

    public func TestAttr(attr: Attribute): Bool {
        return AttributeBits().TestAttr(attr)
    }

    public func TestAnyAttr(attr: Attribute): Bool {
        return TestAttr(attr)
    }

    public func TestAnyAttr(first: Attribute, second: Attribute): Bool {
        let bits = AttributeBits()
        return bits.TestAttr(first) || bits.TestAttr(second)
    }

    public func TestAnyAttr(first: Attribute, second: Attribute, third: Attribute): Bool {
        let bits = AttributeBits()
        return bits.TestAttr(first) || bits.TestAttr(second) || bits.TestAttr(third)
    }

    public mut prop isBroken: Bool {
        get() { return TestAttr(Attribute.IS_BROKEN) }
        set(value) { if (value) { EnableAttr(Attribute.IS_BROKEN) } else { DisableAttr(Attribute.IS_BROKEN) } }
    }

    public mut prop hasBroken: Bool {
        get() { return TestAttr(Attribute.HAS_BROKEN) }
        set(value) { if (value) { EnableAttr(Attribute.HAS_BROKEN) } else { DisableAttr(Attribute.HAS_BROKEN) } }
    }

    // AST clearing runs on one thread between phases, after readers have finished.
    public open func Clear(): Unit {
        DisableAttr(Attribute.INITIALIZED)
        DisableAttr(Attribute.INITIALIZATION_CHECKED)
        DisableAttr(Attribute.IS_CHECK_VISITED)
        SetTy(Ty.GetInitialTy())
        resolvedMode = ASTMode.NOT
    }

    public func IsStructOrClassDecl(): Bool {
        return astKindIndex == nodeKindCLASS_DECL || astKindIndex == nodeKindSTRUCT_DECL
    }

    public func IsNominalDecl(): Bool {
        return astKindIndex == nodeKindCLASS_DECL || astKindIndex == nodeKindINTERFACE_DECL ||
            astKindIndex == nodeKindSTRUCT_DECL || astKindIndex == nodeKindEXTEND_DECL || astKindIndex == nodeKindENUM_DECL
    }

    public func IsNominalDeclBody(): Bool {
        return astKindIndex == nodeKindCLASS_BODY || astKindIndex == nodeKindINTERFACE_BODY ||
            astKindIndex == nodeKindSTRUCT_BODY || astKindIndex == nodeKindDUMMY_BODY
    }

    public func IsClassLikeDecl(): Bool {
        return astKindIndex == nodeKindCLASS_DECL || astKindIndex == nodeKindINTERFACE_DECL
    }

    public func IsInterfaceDecl(): Bool {
        return astKindIndex == nodeKindINTERFACE_DECL
    }

    public func IsAbstractClass(): Bool {
        return astKindIndex == nodeKindCLASS_DECL && TestAttr(Attribute.ABSTRACT)
    }

    public func IsClassLikeDeclBody(): Bool {
        return astKindIndex == nodeKindCLASS_BODY || astKindIndex == nodeKindINTERFACE_BODY
    }

    public func IsFuncLike(): Bool {
        return astKindIndex == nodeKindFUNC_DECL || astKindIndex == nodeKindLAMBDA_EXPR ||
            astKindIndex == nodeKindPRIMARY_CTOR_DECL || astKindIndex == nodeKindMACRO_DECL
    }

    public func IsFunc(): Bool {
        return astKindIndex == nodeKindFUNC_DECL
    }

    public func IsFuncOrProp(): Bool {
        return astKindIndex == nodeKindFUNC_DECL || astKindIndex == nodeKindPROP_DECL
    }

    public func IsDecl(): Bool {
        return astKindIndex >= nodeKindDECL &&
            astKindIndex <= nodeKindINVALID_DECL
    }

    public func IsExpr(): Bool {
        return astKindIndex == nodeKindEXCLAVE_EXPR || astKindIndex >= nodeKindEXPR &&
            astKindIndex <= nodeKindINVALID_EXPR
    }

    public func IsInvalid(): Bool {
        return astKindIndex == nodeKindINVALID_DECL || astKindIndex == nodeKindINVALID_EXPR || astKindIndex == nodeKindINVALID_TYPE
    }

    public func IsLoopExpr(): Bool {
        return astKindIndex == nodeKindFOR_IN_EXPR || astKindIndex == nodeKindWHILE_EXPR || astKindIndex == nodeKindDO_WHILE_EXPR
    }

    public func IsStaticOrGlobal(): Bool {
        return TestAttr(Attribute.GLOBAL) || TestAttr(Attribute.STATIC)
    }

    public func IsTypeDecl(): Bool {
        return astKindIndex == nodeKindCLASS_DECL || astKindIndex == nodeKindINTERFACE_DECL ||
            astKindIndex == nodeKindSTRUCT_DECL || astKindIndex == nodeKindENUM_DECL || astKindIndex == nodeKindTYPE_ALIAS_DECL ||
            astKindIndex == nodeKindGENERIC_PARAM_DECL || astKindIndex == nodeKindBUILTIN_DECL
    }

    public func IsMacroCallNode(): Bool {
        return astKindIndex == nodeKindMACRO_EXPAND_DECL || astKindIndex == nodeKindMACRO_EXPAND_EXPR ||
            astKindIndex == nodeKindMACRO_EXPAND_PARAM
    }

    public open func IsOpen(): Bool {
        return false
    }

    public open func Children(): ArrayList<Node> {
        return ArrayList<Node>(0)
    }

    public func ShouldDiagnose(allowCompilerAdd!: Bool = false): Bool {
        if (!allowCompilerAdd && TestAttr(Attribute.COMPILER_ADD) && !TestAttr(Attribute.IS_CLONED_SOURCE_CODE)) {
            return false
        }
        if (allowCompilerAdd && TestAttr(Attribute.COMPILER_ADD) && begin.IsZero()) {
            return false
        }
        if (TestAttr(Attribute.MACRO_INVOKE_FUNC) || TestAttr(Attribute.MACRO_INVOKE_BODY)) {
            return false
        }
        if (let Some(exprNode) <- (this as Expr)) {
            if (let Some(_) <- exprNode.sourceExpr) {
                return false
            }
        }
        return true
    }

    public func IsSamePackage(other: Node): Bool {
        let otherFile = other.curFile
        if (let None <- curFile) {
            return true
        }
        if (let None <- otherFile) {
            return true
        }
        if (let Some(file) <- curFile) {
            if (let Some(rightFile) <- otherFile) {
                let curPackage = file.curPackage
                let otherPackage = rightFile.curPackage
                if (let None <- curPackage) {
                    return true
                }
                if (let None <- otherPackage) {
                    return true
                }
                if (let Some(leftPkg) <- curPackage) {
                    if (let Some(rightPkg) <- otherPackage) {
                        return refEq(leftPkg, rightPkg)
                    }
                }
            }
        }
        return true
    }

    public func GetTargets(): ArrayList<Option<Decl>> {
        let out = ArrayList<Option<Decl>>()
        if (let Some(refType) <- (this as RefType)) {
            if (let Some(targets) <- refType.ref.GetTargetsOrNone()) {
                for (target in targets) { out.add(target) }
            }
        } else if (let Some(refExpr) <- (this as RefExpr)) {
            if (let Some(targets) <- refExpr.ref.GetTargetsOrNone()) {
                for (target in targets) { out.add(target) }
            }
        } else if (let Some(member) <- (this as MemberAccess)) {
            if (let Some(targets) <- member.GetTargetsOrNone()) {
                for (target in targets) {
                    match (target) {
                        case Some(funcDecl) => out.add(Some(funcDecl))
                        case None => out.add(None)
                    }
                }
            }
        }
        return out
    }

    public func GetTarget(): Option<Decl> {
        if (let Some(refType) <- (this as RefType)) {
            return refType.ref.target
        }
        if (let Some(refExpr) <- (this as RefExpr)) {
            return refExpr.ref.target
        }
        if (let Some(qualified) <- (this as QualifiedType)) {
            return qualified.target
        }
        if (let Some(member) <- (this as MemberAccess)) {
            return member.target
        }
        if (let Some(expandDecl) <- (this as MacroExpandDecl)) {
            return expandDecl.invocation.target
        }
        if (let Some(expandExpr) <- (this as MacroExpandExpr)) {
            return expandExpr.invocation.target
        }
        if (let Some(expandParam) <- (this as MacroExpandParam)) {
            return expandParam.invocation.target
        }
        return None
    }

    public func SetTarget(target: Option<Decl>): Unit {
        if (let Some(refType) <- (this as RefType)) {
            refType.ref.target = target
        } else if (let Some(refExpr) <- (this as RefExpr)) {
            refExpr.ref.target = target
        } else if (let Some(qualified) <- (this as QualifiedType)) {
            qualified.target = target
        } else if (let Some(member) <- (this as MemberAccess)) {
            member.target = target
        } else if (let Some(expandDecl) <- (this as MacroExpandDecl)) {
            RequirePrivateBodySyntax(expandDecl)
            expandDecl.invocation.target = target
        } else if (let Some(expandExpr) <- (this as MacroExpandExpr)) {
            RequirePrivateBodySyntax(expandExpr)
            expandExpr.invocation.target = target
        } else if (let Some(expandParam) <- (this as MacroExpandParam)) {
            RequirePrivateBodySyntax(expandParam)
            expandParam.invocation.target = target
        }
    }

    public func GetInvocation(): Option<MacroInvocation> {
        if (let Some(expandExpr) <- (this as MacroExpandExpr)) {
            return expandExpr.invocation
        }
        if (let Some(expandDecl) <- (this as MacroExpandDecl)) {
            return expandDecl.invocation
        }
        if (let Some(expandParam) <- (this as MacroExpandParam)) {
            return expandParam.invocation
        }
        return None
    }

    public func GetConstInvocation(): Option<MacroInvocation> {
        return GetInvocation()
    }

    public func GetMacroCallPos(originPos: Position, isLowerBound!: Bool = false): Position {
        if (let Some(macroCall) <- curMacroCall) {
            if (originPos.line != macroCall.begin.line) {
                return originPos
            }
            if (let Some(invocation) <- macroCall.GetConstInvocation()) {
                if (IsPureAnnotation(invocation)) {
                    return originPos
                }
                return invocation.macroCallDiagInfo.MapPos(originPos, isLowerBound: isLowerBound)
            }
        }
        if (let Some(invocation) <- GetConstInvocation()) {
            if (begin.fileID != originPos.fileID) {
                return originPos
            }
            return invocation.macroCallDiagInfo.MapPos(originPos, isLowerBound: isLowerBound)
        }
        return originPos
    }

    public func GetBegin(): Position {
        return GetMacroCallPos(begin)
    }

    public func GetEnd(): Position {
        let beginPos = GetMacroCallPos(begin)
        var endPos = GetMacroCallPos(end, isLowerBound: true)
        if (beginPos.fileID != endPos.fileID) {
            endPos = beginPos + 1
        }
        return endPos
    }

    public func GetMacroCallNewPos(originPos: Position): Position {
        var invocation: Option<MacroInvocation> = None
        if (isInMacroCall) {
            if (let Some(macroCall) <- curMacroCall) {
                invocation = GetOutermostMacroInvocation(macroCall)
            }
        }
        if (IsMacroCallNode()) {
            invocation = GetOutermostMacroInvocation(this)
        }
        if (let Some(value) <- invocation) {
            if (value.macroCallDiagInfo.originPosMap.size() == 0 || value.origin2newPosMap.isEmpty()) {
                return INVALID_POSITION
            }
            let key = originPos.Hash32()
            if (let Some(entry) <- value.macroCallDiagInfo.originPosMap.lowerBound(key)) {
                let newKey = entry[1].Hash64()
                if (let Some(pos) <- FindPositionByUInt64Key(value.origin2newPosMap, newKey)) {
                    return pos
                }
            }
        }
        return INVALID_POSITION
    }

    @OverflowWrapping
    public func GetDebugPos(curPos: Position): Position {
        var invocation = GetConstInvocation()
        if (let None <- invocation) {
            if (curPos == INVALID_POSITION) {
                return curPos
            }
            if (let Some(macroCall) <- curMacroCall) {
                invocation = macroCall.GetConstInvocation()
            } else {
                return curPos
            }
            if (let Some(value) <- invocation) {
                if (value.macroDebugMap.isEmpty()) {
                    return curPos
                }
            } else {
                return curPos
            }
        }
        if (let Some(value) <- invocation) {
            let key = UInt64(UInt32(curPos.column))
            if (let Some(pos) <- FindPositionByUInt64Key(value.macroDebugMap, key)) {
                return pos
            }
        }
        return curPos
    }

    public func GetFullPackageName(): String {
        if (let Some(decl) <- (this as Decl)) {
            if (!decl.fullPackageName.isEmpty()) {
                return decl.fullPackageName
            }
        }
        if (let Some(file) <- curFile) {
            if (let Some(pkg) <- file.curPackage) {
                return pkg.fullPackageName
            }
        }
        return ""
    }
}

// C++: include/cangjie/AST/Node.h:3181-3191.
public func CompNodeByPos(n1: Node, n2: Node): Bool {
    return n1.begin.fileID < n2.begin.fileID ||
        (n1.begin.fileID == n2.begin.fileID && n1.begin < n2.begin) ||
        (n1.begin.fileID == n2.begin.fileID && n1.begin == n2.begin && n1.objectId < n2.objectId)
}

public class Modifier <: Node {
    public var modifier: TokenKind = TokenKind.ILLEGAL
    public var isExplicit: Bool = false

    public init() {
        super(ASTKind.MODIFIER)
    }

    public init(kind: TokenKind, pos: Position) {
        super(ASTKind.MODIFIER)
        modifier = kind
        begin = pos
        end = Position(pos.fileID, pos.line, pos.column + Len(kind))
        isExplicit = true
    }

    public override func ToString(): String {
        return if (isExplicit) { TokenKindText(modifier) } else { "" }
    }

    public operator func <(right: Modifier): Bool {
        return TokenKindIndex(modifier) < TokenKindIndex(right.modifier)
    }
}

public enum AnnotationKind {
    | JAVA
    | CALLING_CONV
    | C
    | JAVA_MIRROR
    | JAVA_IMPL
    | JAVA_HAS_DEFAULT
    | OBJ_C_MIRROR
    | OBJ_C_IMPL
    | OBJ_C_INIT
    | OBJ_C_OPTIONAL
    | FOREIGN_NAME
    | FOREIGN_GETTER_NAME
    | FOREIGN_SETTER_NAME
    | ATTRIBUTE
    | NUMERIC_OVERFLOW
    | INTRINSIC
    | WHEN
    | FASTNATIVE
    | ANNOTATION
    | CUSTOM
    | CONSTSAFE
    | DEPRECATED
    | FROZEN
    | ENSURE_PREPARED_TO_MOCK
    | NON_PRODUCT
    | UNKNOWN
    | NO_HEAP_ALLOC
    | NO_WRITE_BARRIER
    | NO_WRITE_BARRIER_REC
    | NO_STACK_GROW
    | SYSTEM_STACK
    | OBJ_C
}

public func AnnotationKindIndex(kind: AnnotationKind): Int64 {
    return match (kind) {
        case AnnotationKind.JAVA => 0
        case AnnotationKind.CALLING_CONV => 1
        case AnnotationKind.C => 2
        case AnnotationKind.JAVA_MIRROR => 3
        case AnnotationKind.JAVA_IMPL => 4
        case AnnotationKind.JAVA_HAS_DEFAULT => 5
        case AnnotationKind.OBJ_C_MIRROR => 6
        case AnnotationKind.OBJ_C_IMPL => 7
        case AnnotationKind.OBJ_C_INIT => 8
        case AnnotationKind.OBJ_C_OPTIONAL => 9
        case AnnotationKind.FOREIGN_NAME => 10
        case AnnotationKind.FOREIGN_GETTER_NAME => 11
        case AnnotationKind.FOREIGN_SETTER_NAME => 12
        case AnnotationKind.ATTRIBUTE => 13
        case AnnotationKind.NUMERIC_OVERFLOW => 14
        case AnnotationKind.INTRINSIC => 15
        case AnnotationKind.WHEN => 16
        case AnnotationKind.FASTNATIVE => 17
        case AnnotationKind.ANNOTATION => 18
        case AnnotationKind.CUSTOM => 19
        case AnnotationKind.CONSTSAFE => 20
        case AnnotationKind.DEPRECATED => 21
        case AnnotationKind.FROZEN => 22
        case AnnotationKind.ENSURE_PREPARED_TO_MOCK => 23
        case AnnotationKind.NON_PRODUCT => 24
        case AnnotationKind.UNKNOWN => 25
        case AnnotationKind.NO_HEAP_ALLOC => 26
        case AnnotationKind.NO_WRITE_BARRIER_REC => 27
        case AnnotationKind.NO_STACK_GROW => 28
        case AnnotationKind.NO_WRITE_BARRIER => 29
        case AnnotationKind.SYSTEM_STACK => 30
        case AnnotationKind.OBJ_C => 31
    }
}

extend AnnotationKind <: Equatable<AnnotationKind> {
    public operator func ==(right: AnnotationKind): Bool {
        return AnnotationKindIndex(this) == AnnotationKindIndex(right)
    }

    public operator func !=(right: AnnotationKind): Bool {
        return !(this == right)
    }
}

public enum AnnotationTarget {
    | TYPE
    | PARAMETER
    | INIT
    | MEMBER_PROPERTY
    | MEMBER_FUNCTION
    | MEMBER_VARIABLE
    | ENUM_CONSTRUCTOR
    | GLOBAL_FUNCTION
    | GLOBAL_VARIABLE
    | EXTEND
}

private func AnnotationTargetIndex(target: AnnotationTarget): Int64 {
    return match (target) {
        case AnnotationTarget.TYPE => 0
        case AnnotationTarget.PARAMETER => 1
        case AnnotationTarget.INIT => 2
        case AnnotationTarget.MEMBER_PROPERTY => 3
        case AnnotationTarget.MEMBER_FUNCTION => 4
        case AnnotationTarget.MEMBER_VARIABLE => 5
        case AnnotationTarget.ENUM_CONSTRUCTOR => 6
        case AnnotationTarget.GLOBAL_FUNCTION => 7
        case AnnotationTarget.GLOBAL_VARIABLE => 8
        case AnnotationTarget.EXTEND => 9
    }
}

private func AnnotationTargetMask(target: AnnotationTarget): UInt16 {
    var mask: UInt16 = 1u16
    for (_ in 0..AnnotationTargetIndex(target)) {
        mask = mask << 1
    }
    return mask
}

public class Annotation <: Node {
    public var isCompileTimeVisible: Bool = false
    public var kind: AnnotationKind = AnnotationKind.UNKNOWN
    public var identifier: Identifier = Identifier()
    public var lsquarePos: Position = INVALID_POSITION
    public let args: ArrayList<FuncArg> = ArrayList<FuncArg>(0)
    public var rsquarePos: Position = INVALID_POSITION
    public var overflowStrategy: OverflowStrategy = OverflowStrategy.NA
    public let attrs: ArrayList<Token> = ArrayList<Token>(0)
    public let attrCommas: ArrayList<Position> = ArrayList<Position>(0)
    public var definedPackage: String = ""
    public var condExpr: Option<Expr> = None
    public var target: UInt16 = 0u16
    public var runtimeVisible: Bool = false
    public var baseExpr: Option<Expr> = None

    public init() {
        super(ASTKind.ANNOTATION)
    }

    public init(name: String, annoKind: AnnotationKind, pos: Position) {
        super(ASTKind.ANNOTATION)
        kind = annoKind
        identifier = Identifier(name, INVALID_POSITION, INVALID_POSITION)
        begin = pos
    }

    public func TestTarget(target: AnnotationTarget): Bool {
        return (this.target & AnnotationTargetMask(target)) != 0u16
    }

    public func EnableTarget(target: AnnotationTarget): Unit {
        this.target = this.target | AnnotationTargetMask(target)
    }

    public func EnableAllTargets(): Unit {
        this.target = 0xffffu16
    }

    public operator func <(right: Annotation): Bool {
        return AnnotationKindIndex(kind) < AnnotationKindIndex(right.kind)
    }
}

public class Reference {
    private static let targetsLocks = Array<Mutex>(64, { _ => Mutex() })
    private static let nextTargetsStripe = AtomicInt64(0)
    // References can be renamed after construction, so keep their stripe independent of the identifier.
    private let targetsStripe = UInt8(nextTargetsStripe.fetchAdd(1) & 63)
    private let allocation = if (IsParallelBodySemaActive()) { CurrentBodyAllocation() } else { 0 }
    private var owner: Option<Node> = None

    func SetOwner(node: Node, replacing!: Option<Reference> = None): Unit {
        if ((let Some(results) <- CurrentBodyResults()) && allocation != results.allocation) {
            throw ForeignBodyWriteException()
        }
        if ((let Some(previous) <- replacing) && !refEq(this, previous) && (let Some(table) <- node.semaStorage)) {
            let incomingTarget = this.target
            let previousTarget = previous.target
            table.SetTarget(node, incomingTarget)
            previous.storedTarget = previousTarget
        }
        owner = Some(node)
    }

    // References embedded in RefExpr and RefType have the same lifetime and
    // ownership as their containing node. Unattached references can only be
    // changed by the worker that allocated them.
    static func AttachedTo(node: Node): Option<Reference> {
        return match (node) {
            case ref: RefExpr => Some(ref.ref)
            case ref: RefType => Some(ref.ref)
            case _ => None
        }
    }

    private func IsAttachedTo(node: Node): Bool {
        if (let Some(ref) <- AttachedTo(node)) { return refEq(ref, this) }
        return false
    }

    private func WriteOwner(results: BodyTypeckResults): Option<Node> {
        if (allocation == results.allocation) { return None }
        let node = owner ?? throw ForeignBodyWriteException()
        if (!IsAttachedTo(node) || results.IsFresh(node)) { throw ForeignBodyWriteException() }
        return Some(node)
    }

    private static let bodyIdentifier = BodyField<Reference, SrcIdentifier>(
        { ref, value => ref.storedIdentifier = value }, index: 12)
    private var storedIdentifier = SrcIdentifier()
    public mut prop identifier: SrcIdentifier {
        get() {
            if ((let Some(results) <- CurrentBodyResults()) && (let Some(node) <- owner) &&
                (let Some(value) <- bodyIdentifier.Find(results, node)) && IsAttachedTo(node)) { return value }
            return storedIdentifier
        }
        set(value) {
            if ((let Some(results) <- CurrentBodyResults()) && (let Some(node) <- WriteOwner(results)) &&
                bodyIdentifier.Write(results, this, node, value)) { return }
            storedIdentifier = value
        }
    }

    private var storedTarget: Option<Decl> = None
    func SetStoredTarget(value: Option<Decl>): Unit { storedTarget = value }
    public mut prop target: Option<Decl> {
        get() {
            if ((let Some(node) <- owner) && node.semaStorage.isSome() && IsAttachedTo(node)) {
                return bodyTargetField.Read(node, storedTarget)
            }
            if ((let Some(results) <- CurrentBodyResults()) && (let Some(node) <- owner) &&
                (let Some(value) <- bodyTargetField.Find(results, node)) && IsAttachedTo(node)) { return value }
            return storedTarget
        }
        set(value) {
            if ((let Some(node) <- owner) && node.semaStorage.isSome() && IsAttachedTo(node)) {
                let _ = bodyTargetField.Write(node, storedTarget, value)
                return
            }
            if ((let Some(results) <- CurrentBodyResults()) && (let Some(node) <- WriteOwner(results))) {
                let offset = results.WriteOffset(node)
                bodyTargetField.SetChangedAt(results, node, offset, storedTarget, value)
                return
            }
            storedTarget = value
        }
    }

    private static let bodyTargets = BodyField<Reference, Option<ArrayList<Option<Decl>>>>(
        { ref, value, cleared =>
            synchronized(targetsLocks[Int64(ref.targetsStripe)]) {
                ref.storedTargets = ApplyBodyList(ref.storedTargets, value, cleared)
            }
        }, index: 13)
    private var storedTargets: Option<ArrayList<Option<Decl>>> = None
    public prop targets: ArrayList<Option<Decl>> {
        get() {
            if ((let Some(results) <- CurrentBodyResults()) && (let Some(node) <- WriteOwner(results)) &&
                (let Some(value) <- bodyTargets.Edit(results, this, node,
                    { => synchronized(targetsLocks[Int64(targetsStripe)]) { CopyBodyList(storedTargets) } },
                    EnsureBodyList<Option<Decl>>))) { return value.getOrThrow() }
            if (let Some(value) <- storedTargets) {
                return value
            }
            return synchronized(targetsLocks[Int64(targetsStripe)]) {
                if (let Some(value) <- storedTargets) {
                    value
                } else {
                    let value = ArrayList<Option<Decl>>(0)
                    storedTargets = Some(value)
                    value
                }
            }
        }
    }

    public func HasTargets(): Bool { GetTargetsOrNone().isSome() }

    public func HasNonEmptyTargets(): Bool {
        if (let Some(value) <- GetTargetsOrNone()) {
            return !value.isEmpty()
        }
        return false
    }

    public func GetTargetsOrNone(): Option<ArrayList<Option<Decl>>> {
        if ((let Some(results) <- CurrentBodyResults()) && (let Some(node) <- owner) &&
            (let Some(value) <- bodyTargets.Find(results, node)) && IsAttachedTo(node)) { return value }
        return storedTargets
    }

    public func ClearTargets(): Unit {
        if ((let Some(results) <- CurrentBodyResults()) && (let Some(node) <- WriteOwner(results)) &&
            bodyTargets.Clear(results, this, node, None, ClearBodyList<Option<Decl>>)) { return }
        if (!IsParallelBodySemaActive()) {
            ClearBodyList(storedTargets)
            storedTargets = None
            return
        }
        synchronized(targetsLocks[Int64(targetsStripe)]) {
            ClearBodyList(storedTargets)
            storedTargets = None
        }
    }


    public init() {}

    public init(id: SrcIdentifier) {
        identifier = id
    }

    public init(name: String) {
        identifier = SrcIdentifier(name, INVALID_POSITION, INVALID_POSITION, false)
    }
}
