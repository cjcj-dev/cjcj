package cjcj::ast

import std.collection.*

public const ASM_OPT_PURE: UInt32            = 1u32 << 0
public const ASM_OPT_NOMEM: UInt32           = 1u32 << 1
public const ASM_OPT_READONLY: UInt32        = 1u32 << 2
public const ASM_OPT_PRESERVES_FLAGS: UInt32 = 1u32 << 3
public const ASM_OPT_NOSTACK: UInt32         = 1u32 << 4
public const ASM_OPT_NORETURN: UInt32        = 1u32 << 5
public const ASM_OPT_ATT_SYNTAX: UInt32      = 1u32 << 6

public enum AsmOperandKind {
    | IN
    | OUT
    | LATEOUT
    | INOUT
    | INLATEOUT
    | CONST
    | SYM
}

public func AsmOperandKindIndex(kind: AsmOperandKind): Int64 {
    return match (kind) {
        case AsmOperandKind.IN => 0
        case AsmOperandKind.OUT => 1
        case AsmOperandKind.LATEOUT => 2
        case AsmOperandKind.INOUT => 3
        case AsmOperandKind.INLATEOUT => 4
        case AsmOperandKind.CONST => 5
        case AsmOperandKind.SYM => 6
    }
}

public func AsmOperandKindName(kind: AsmOperandKind): String {
    return match (kind) {
        case AsmOperandKind.IN => "in"
        case AsmOperandKind.OUT => "out"
        case AsmOperandKind.LATEOUT => "lateout"
        case AsmOperandKind.INOUT => "inout"
        case AsmOperandKind.INLATEOUT => "inlateout"
        case AsmOperandKind.CONST => "const"
        case AsmOperandKind.SYM => "sym"
    }
}

extend AsmOperandKind <: Equatable<AsmOperandKind> {
    public operator func ==(right: AsmOperandKind): Bool {
        return AsmOperandKindIndex(this) == AsmOperandKindIndex(right)
    }

    public operator func !=(right: AsmOperandKind): Bool {
        return !(this == right)
    }
}

public class AsmOperand {
    public var name: String = ""
    public var namePos: Position = INVALID_POSITION
    public var kind: AsmOperandKind = AsmOperandKind.IN
    public var kindPos: Position = INVALID_POSITION
    public var regSpec: String = ""
    public var regIsQuoted: Bool = false
    public var regPos: Position = INVALID_POSITION
    public var inExpr: Option<Expr> = None
    public var outExpr: Option<Expr> = None
    public var isWildcardOut: Bool = false
    public var isSplitInOut: Bool = false
    public var constEvalValue: Option<String> = None
    public var symMangledName: Option<String> = None
    public var begin: Position = INVALID_POSITION
    public var end: Position = INVALID_POSITION

    public init() {}

    public func HasOutput(): Bool {
        return match (kind) {
            case AsmOperandKind.OUT | AsmOperandKind.LATEOUT |
                AsmOperandKind.INOUT | AsmOperandKind.INLATEOUT => true
            case _ => false
        }
    }

    public func HasInput(): Bool {
        return match (kind) {
            case AsmOperandKind.IN | AsmOperandKind.INOUT |
                AsmOperandKind.INLATEOUT | AsmOperandKind.SYM => true
            case _ => false
        }
    }

    public func OutputExpr(): Option<Expr> {
        if (isWildcardOut) { return None }
        if (kind == AsmOperandKind.OUT || kind == AsmOperandKind.LATEOUT) {
            return outExpr
        }
        if (kind == AsmOperandKind.INOUT || kind == AsmOperandKind.INLATEOUT) {
            return if (isSplitInOut) { outExpr } else { inExpr }
        }
        return None
    }

    public func ToString(): String {
        var out = if (!name.isEmpty()) { name + " = " } else { "" }
        out += AsmOperandKindName(kind)
        if (kind != AsmOperandKind.CONST && kind != AsmOperandKind.SYM) {
            out += "("
            if (regIsQuoted) { out += "\"" + regSpec + "\"" } else { out += regSpec }
            out += ")"
        }
        out += " "
        match (kind) {
            case AsmOperandKind.IN | AsmOperandKind.CONST | AsmOperandKind.SYM =>
                if (let Some(e) <- inExpr) { out += e.ToString() }
            case AsmOperandKind.OUT | AsmOperandKind.LATEOUT =>
                if (isWildcardOut) {
                    out += "_"
                } else if (let Some(e) <- outExpr) {
                    out += e.ToString()
                }
            case AsmOperandKind.INOUT | AsmOperandKind.INLATEOUT =>
                if (let Some(e) <- inExpr) { out += e.ToString() }
                if (isSplitInOut) {
                    out += " => "
                    if (isWildcardOut) {
                        out += "_"
                    } else if (let Some(e) <- outExpr) {
                        out += e.ToString()
                    }
                }
        }
        return out
    }
}

public class AsmOptionEntry {
    public var name: String = ""
    public var pos: Position = INVALID_POSITION

    public init() {}

    public init(name: String, pos: Position) {
        this.name = name
        this.pos = pos
    }
}

public class AsmClobberAbiEntry {
    public var abi: String = ""
    public var pos: Position = INVALID_POSITION

    public init() {}

    public init(abi: String, pos: Position) {
        this.abi = abi
        this.pos = pos
    }
}

public class InlineAsmExpr <: Expr {
    public var templates: ArrayList<String> = ArrayList<String>()
    public var templatePositions: ArrayList<Position> = ArrayList<Position>()
    public var operands: ArrayList<AsmOperand> = ArrayList<AsmOperand>()
    public var optionEntries: ArrayList<AsmOptionEntry> = ArrayList<AsmOptionEntry>()
    public var clobberAbis: ArrayList<AsmClobberAbiEntry> = ArrayList<AsmClobberAbiEntry>()
    public var optionsMask: UInt32 = 0u32
    public var loweredTemplate: String = ""
    public var loweredConstraints: String = ""
    public var isIntelDialect: Bool = true
    public var asmBangPos: Position = INVALID_POSITION
    public var leftParenPos: Position = INVALID_POSITION
    public var rightParenPos: Position = INVALID_POSITION

    public init() { super(ASTKind.INLINE_ASM_EXPR) }

    public func HasOption(flag: UInt32): Bool {
        return (optionsMask & flag) != 0u32
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>()
        for (op in operands) {
            if (let Some(inE) <- op.inExpr) {
                out.add(inE)
            }
            if (let Some(outE) <- op.outExpr) {
                if (!op.isSplitInOut && op.inExpr.isSome()) {
                    // Single-variable inout stores only in inExpr; guard against accidental aliasing.
                } else {
                    out.add(outE)
                }
            }
        }
        return out
    }

    public override func ToString(): String {
        var out = "asm!("
        var first = true
        for (tpl in templates) {
            if (!first) { out += ", " }
            first = false
            out += "\"" + tpl + "\""
        }
        for (op in operands) {
            if (!first) { out += ", " }
            first = false
            out += op.ToString()
        }
        if (!optionEntries.isEmpty()) {
            if (!first) { out += ", " }
            first = false
            out += "options("
            for (i in 0..optionEntries.size) {
                if (i > 0) { out += ", " }
                out += optionEntries[i].name
            }
            out += ")"
        }
        for (abi in clobberAbis) {
            if (!first) { out += ", " }
            first = false
            out += "clobber_abi(\"" + abi.abi + "\")"
        }
        out += ")"
        return out
    }
}

public class GlobalAsmDecl <: Decl {
    public var templates: ArrayList<String> = ArrayList<String>()
    public var templatePositions: ArrayList<Position> = ArrayList<Position>()
    public var operands: ArrayList<AsmOperand> = ArrayList<AsmOperand>()
    public var optionEntries: ArrayList<AsmOptionEntry> = ArrayList<AsmOptionEntry>()
    public var optionsMask: UInt32 = 0u32
    public var loweredAsm: String = ""
    public var asmBangPos: Position = INVALID_POSITION
    public var leftParenPos: Position = INVALID_POSITION
    public var rightParenPos: Position = INVALID_POSITION

    public init() {
        super(ASTKind.GLOBAL_ASM_DECL)
        this.identifier = SrcIdentifier("__global_asm__", "__global_asm__", INVALID_POSITION, INVALID_POSITION, false)
    }

    public func HasOption(flag: UInt32): Bool {
        return (optionsMask & flag) != 0u32
    }

    public override func Children(): ArrayList<Node> {
        let out = ArrayList<Node>()
        for (op in operands) {
            if (let Some(inE) <- op.inExpr) {
                out.add(inE)
            }
        }
        return out
    }

    public override func ToString(): String {
        var out = "global_asm!("
        var first = true
        for (tpl in templates) {
            if (!first) { out += ", " }
            first = false
            out += "\"" + tpl + "\""
        }
        for (op in operands) {
            if (!first) { out += ", " }
            first = false
            out += op.ToString()
        }
        if (!optionEntries.isEmpty()) {
            if (!first) { out += ", " }
            first = false
            out += "options("
            for (i in 0..optionEntries.size) {
                if (i > 0) { out += ", " }
                out += optionEntries[i].name
            }
            out += ")"
        }
        out += ")"
        return out
    }
}
