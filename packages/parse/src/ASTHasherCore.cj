package cjcj::parse

import cjcj::ast.AnnotationKindIndex
import cjcj::utils.SipHash
import std.collection.*
import std.sort.*

let ALL: Int64 = 0
let ONLY_POSITION: Int64 = 1
let NON_POSITION: Int64 = 2

class ASTHasherImpl {
    let needLineInfo: Bool
    var value: UInt64 = 0u64

    init(needLineInfo!: Bool = false) {
        this.needLineInfo = needLineInfo
    }
}

extend ASTHasherImpl {
    func HashSpecs(pk: Package): UInt64 {
        HashPackage(pk, mode: NON_POSITION)
        return value
    }

    @OverflowWrapping
    func CombineTwoHashes(ha: UInt64): UInt64 {
        value = ASTHasher.CombineHash(value, ha)
        return value
    }

    func CombineHash(v: Bool): Unit {
        let _ = CombineTwoHashes(SipHash.GetHashValue(v))
    }

    func CombineHash(v: UInt8): Unit {
        let _ = CombineTwoHashes(SipHash.GetHashValue(v))
    }

    func CombineHash(v: UInt32): Unit {
        let _ = CombineTwoHashes(SipHash.GetHashValue(v))
    }

    func CombineHash(v: UInt64): Unit {
        let _ = CombineTwoHashes(SipHash.GetHashValue(v))
    }

    func CombineHash(v: Int64): Unit {
        let _ = CombineTwoHashes(SipHash.GetHashValue(v))
    }

    func CombineHash(v: String): Unit {
        let _ = CombineTwoHashes(SipHash.GetHashValue(v))
    }

    func CombineHash(pos: Position): Unit {
        match (pos.GetStatus()) {
            case PositionStatus.IGNORE => return
            case _ => ()
        }
        CombineHash(pos.line)
        CombineHash(pos.column)
        CombineHash(pos.isCurFile)
    }

    func CombineHash(id: Identifier): Unit {
        CombineHash(id.Val())
        CombineHash(id.Begin())
    }

    func CombineHash(id: SrcIdentifier): Unit {
        let identifier: Identifier = id
        CombineHash(identifier)
        CombineHash(id.IsRaw())
    }

    func CombineHash(modifiers: ArrayList<Modifier>): Unit {
        let modifierVec = ArrayList<TokenKind>()
        for (modifier in modifiers) {
            modifierVec.add(modifier.modifier)
        }
        sort(modifierVec, by: { left: TokenKind, right: TokenKind =>
            TokenKindIndex(left).compare(TokenKindIndex(right))
        }, stable: true)
        for (modifier in modifierVec) {
            CombineHash(Int64(TokenKindIndex(modifier)))
        }
    }

    func CombineHash(tok: Token, mode!: Int64 = ALL): Unit {
        SuperHash(UInt8(TokenKindIndex(tok.kind)), mode: mode)
        SuperHash(tok.Begin(), mode: mode)
        SuperHash(tok.Value(), mode: mode)
    }

    func CombineHash(sp: StringPart, mode!: Int64 = ALL): Unit {
        SuperHash(sp.begin, mode: mode)
        SuperHash(sp.end, mode: mode)
        SuperHash(Int64(StringPartKindIndex(sp.strKind)), mode: mode)
        SuperHash(sp.value, mode: mode)
    }

    func CombineHash(kind: AnnotationKind): Unit {
        CombineHash(AnnotationKindIndex(kind))
    }

    func CombineHash(kind: ImportKind): Unit {
        let value = match (kind) {
            case ImportKind.IMPORT_SINGLE => 0u8
            case ImportKind.IMPORT_ALIAS => 1u8
            case ImportKind.IMPORT_ALL => 2u8
            case ImportKind.IMPORT_MULTI => 3u8
        }
        CombineHash(value)
    }

    func CombineHash(kind: StringKind): Unit {
        let value = match (kind) {
            case StringKind.NORMAL => 0
            case StringKind.JSTRING => 1
            case StringKind.MULTILINE => 2
            case StringKind.MULTILINE_RAW => 3
        }
        CombineHash(Int64(value))
    }

    func SuperHash(v: Bool, mode!: Int64 = ALL): Unit {
        if (mode != ONLY_POSITION) {
            CombineHash(v)
        }
    }

    func SuperHash(v: UInt8, mode!: Int64 = ALL): Unit {
        if (mode != ONLY_POSITION) {
            CombineHash(v)
        }
    }

    func SuperHash(v: UInt32, mode!: Int64 = ALL): Unit {
        if (mode != ONLY_POSITION) {
            CombineHash(v)
        }
    }

    func SuperHash(v: UInt64, mode!: Int64 = ALL): Unit {
        if (mode != ONLY_POSITION) {
            CombineHash(v)
        }
    }

    func SuperHash(v: Int64, mode!: Int64 = ALL): Unit {
        if (mode != ONLY_POSITION) {
            CombineHash(v)
        }
    }

    func SuperHash(v: String, mode!: Int64 = ALL): Unit {
        if (mode != ONLY_POSITION) {
            CombineHash(v)
        }
    }

    func SuperHash(kind: AnnotationKind, mode!: Int64 = ALL): Unit {
        if (mode != ONLY_POSITION) {
            CombineHash(kind)
        }
    }

    func SuperHash(kind: ImportKind, mode!: Int64 = ALL): Unit {
        if (mode != ONLY_POSITION) {
            CombineHash(kind)
        }
    }

    func SuperHash(kind: StringKind, mode!: Int64 = ALL): Unit {
        if (mode != ONLY_POSITION) {
            CombineHash(kind)
        }
    }

    func SuperHash(pos: Position, mode!: Int64 = ALL): Unit {
        if (mode != NON_POSITION && needLineInfo) {
            CombineHash(pos)
        }
    }

    func SuperHash(id: Identifier, mode!: Int64 = ALL): Unit {
        // Member names and argument labels can move with an unrelated edit.
        if (mode == NON_POSITION) {
            CombineHash(id.Val())
        } else if (mode != ONLY_POSITION) {
            CombineHash(id)
        }
    }

    func SuperHash(id: SrcIdentifier, mode!: Int64 = ALL): Unit {
        if (mode == NON_POSITION) {
            CombineHash(id.Val())
            CombineHash(id.IsRaw())
        } else if (mode != ONLY_POSITION) {
            CombineHash(id)
        }
    }

    func SuperHash(modifiers: ArrayList<Modifier>, mode!: Int64 = ALL): Unit {
        if (mode != ONLY_POSITION) {
            CombineHash(modifiers)
        }
    }

    func SuperHash(sp: StringPart, mode!: Int64 = ALL): Unit {
        if (mode != ONLY_POSITION) {
            CombineHash(sp, mode: mode)
        }
    }

    func SuperHash<T>(node: T, mode!: Int64 = ALL): Unit where T <: Node {
        if (mode != ONLY_POSITION) {
            let _ = Hash(node, mode: mode)
        }
    }

    func SuperHash<T>(node: Option<T>, mode!: Int64 = ALL): Unit where T <: Node {
        if (mode == ONLY_POSITION) {
            return
        }
        if (let Some(valueNode) <- node) {
            let _ = Hash(valueNode, mode: mode)
        }
    }

    func SuperHash<T>(nodes: ArrayList<T>, mode!: Int64 = ALL): Unit where T <: Node {
        if (mode == ONLY_POSITION) {
            return
        }
        for (node in nodes) {
            let _ = Hash(node, mode: mode)
        }
    }

    func SuperHash(values: ArrayList<String>, mode!: Int64 = ALL): Unit {
        if (mode == ONLY_POSITION) {
            return
        }
        for (str in values) {
            SuperHash(str, mode: mode)
        }
    }

    func SuperHash(values: ArrayList<Position>, mode!: Int64 = ALL): Unit {
        if (mode == ONLY_POSITION) {
            return
        }
        for (pos in values) {
            SuperHash(pos, mode: mode)
        }
    }

    func SuperHash(values: ArrayList<StringPart>, mode!: Int64 = ALL): Unit {
        if (mode == ONLY_POSITION) {
            return
        }
        for (part in values) {
            SuperHash(part, mode: mode)
        }
    }
}
