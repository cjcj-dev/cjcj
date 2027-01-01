package cjcj::chir

import cjcj::ast.ASTMode

// CHIR local-region modal carried by every CHIR type. Mirrors the official CHIR
// `Mode`/`ModalInfo` pair (include/cangjie/CHIR/IR/Type/Type.h:71-90 and
// src/CHIR/IR/Type/Type.cpp:1795-1846 @63bf237b). NONE is the ordinary heap modal and
// never changes a type's identity, hash or printed form.
public enum CHIRMode <: Equatable<CHIRMode> {
    | NONE
    | MAYBE
    | MUST

    public operator func ==(other: CHIRMode): Bool {
        return match ((this, other)) {
            case (CHIRMode.NONE, CHIRMode.NONE) | (CHIRMode.MAYBE, CHIRMode.MAYBE) | (CHIRMode.MUST, CHIRMode.MUST) =>
                true
            case _ => false
        }
    }

    public operator func !=(other: CHIRMode): Bool {
        return !(this == other)
    }
}

public struct ModalInfo <: Equatable<ModalInfo> {
    public let local: CHIRMode

    public init() {
        this.local = CHIRMode.NONE
    }

    public init(local: CHIRMode) {
        this.local = local
    }

    public func Local(): CHIRMode {
        return local
    }

    public operator func ==(other: ModalInfo): Bool {
        return local == other.local
    }

    public operator func !=(other: ModalInfo): Bool {
        return local != other.local
    }

    public func ToString(): String {
        return match (local) {
            case CHIRMode.NONE => "@~local"
            case CHIRMode.MAYBE => "@local?"
            case CHIRMode.MUST => "@local!"
        }
    }

    func HashIndex(): Int64 {
        return match (local) {
            case CHIRMode.NONE => 0
            case CHIRMode.MAYBE => 1
            case CHIRMode.MUST => 2
        }
    }
}

// Official ASTModal2CHIRModal (src/CHIR/AST2CHIR/Utils.cpp:412-425 @63bf237b). The input must be a
// Sema-resolved mode (function slot or, once Sema provides it, a declaration/expression mode); a
// syntactic type-node suffix is not a resolved mode.
public func ASTModal2CHIRModal(mode: ASTMode): ModalInfo {
    return match (mode) {
        case ASTMode.NOT => ModalInfo(CHIRMode.NONE)
        case ASTMode.HALF => ModalInfo(CHIRMode.MAYBE)
        case ASTMode.FULL => ModalInfo(CHIRMode.MUST)
    }
}
