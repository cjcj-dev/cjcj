package cjcj::sema.TypeCheckExpr

import std.collection.*
import std.convert.*
import cjcj::ast.*
import cjcj::basic.DiagKindRefactor as BasicDiagKindRefactor
import cjcj::basic.DiagnosticEngine as BasicDiagnosticEngine
import cjcj::mangle.{BaseMangler, MANGLE_CANGJIE_PREFIX}
import cjcj::option.{ArchType, GlobalOptions as OptionGlobalOptions, OSType}
import cjcj::sema.*

private enum AsmRegClass {
    | X86_REG       // r (GP)
    | X86_REG_BYTE  // q (8-bit GP)
    | X86_XMM       // x (XMM/SSE)
    | A64_REG       // r (GP x/w)
    | A64_VREG      // w (FP/SIMD v/d/s/h/b/q)
    | EXPLICIT      // explicit named register
}

private struct ResolvedRegSpec {
    let valid: Bool
    let isExplicit: Bool
    let regClass: AsmRegClass
    let llvmConstraint: String   // e.g. "r", "q", "x", "w", "{rax}", "{x0}"
    let canonicalGroup: String   // e.g. "rax" for rax/eax/ax/al, "x0" for x0/w0, "" for classes
    let explicitBitWidth: Int64  // 8/16/32/64/128 for explicit regs, 0 for classes
    let isFloatReg: Bool

    init(valid: Bool, isExplicit: Bool, regClass: AsmRegClass, llvmConstraint: String,
        canonicalGroup: String, explicitBitWidth: Int64, isFloatReg: Bool) {
        this.valid = valid
        this.isExplicit = isExplicit
        this.regClass = regClass
        this.llvmConstraint = llvmConstraint
        this.canonicalGroup = canonicalGroup
        this.explicitBitWidth = explicitBitWidth
        this.isFloatReg = isFloatReg
    }

    static func Invalid(): ResolvedRegSpec {
        return ResolvedRegSpec(false, false, AsmRegClass.EXPLICIT, "", "", 0, false)
    }
}

private func IsAArch64Arch(arch: ArchType): Bool {
    return arch == ArchType.AARCH64 || arch == ArchType.ARM64
}

private func ParseSmallNonNegInt(s: String): Option<Int64> {
    if (s.isEmpty() || s.size > 3) { return None }
    var acc: Int64 = 0
    for (b in s) {
        if (b < b'0' || b > b'9') { return None }
        acc = acc * 10 + Int64(b - b'0')
    }
    return Some(acc)
}

// LLVM register names have no leading zeros: xmm1, not xmm01.
private func ParseRegisterNumber(s: String): Option<Int64> {
    if (s.size > 1 && s[0] == b'0') { return None }
    return ParseSmallNonNegInt(s)
}

private func ResolveX86RegSpec(spec: String): ResolvedRegSpec {
    match (spec) {
        case "reg" => return ResolvedRegSpec(true, false, AsmRegClass.X86_REG, "r", "", 0, false)
        case "reg_byte" => return ResolvedRegSpec(true, false, AsmRegClass.X86_REG_BYTE, "q", "", 8, false)
        case "xmm_reg" => return ResolvedRegSpec(true, false, AsmRegClass.X86_XMM, "x", "", 0, true)
        // 64-bit GP
        case "rax" | "rbx" | "rcx" | "rdx" | "rsi" | "rdi" | "rbp" | "rsp" |
             "r8" | "r9" | "r10" | "r11" | "r12" | "r13" | "r14" | "r15" =>
            return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{${spec}}", spec, 64, false)
        // 32-bit GP
        case "eax" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{eax}", "rax", 32, false)
        case "ebx" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{ebx}", "rbx", 32, false)
        case "ecx" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{ecx}", "rcx", 32, false)
        case "edx" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{edx}", "rdx", 32, false)
        case "esi" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{esi}", "rsi", 32, false)
        case "edi" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{edi}", "rdi", 32, false)
        case "ebp" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{ebp}", "rbp", 32, false)
        case "esp" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{esp}", "rsp", 32, false)
        // 16-bit GP
        case "ax" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{ax}", "rax", 16, false)
        case "bx" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{bx}", "rbx", 16, false)
        case "cx" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{cx}", "rcx", 16, false)
        case "dx" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{dx}", "rdx", 16, false)
        case "si" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{si}", "rsi", 16, false)
        case "di" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{di}", "rdi", 16, false)
        case "bp" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{bp}", "rbp", 16, false)
        case "sp" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{sp}", "rsp", 16, false)
        // 8-bit GP
        case "al" | "ah" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{${spec}}", "rax", 8, false)
        case "bl" | "bh" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{${spec}}", "rbx", 8, false)
        case "cl" | "ch" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{${spec}}", "rcx", 8, false)
        case "dl" | "dh" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{${spec}}", "rdx", 8, false)
        case "sil" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{sil}", "rsi", 8, false)
        case "dil" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{dil}", "rdi", 8, false)
        case "bpl" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{bpl}", "rbp", 8, false)
        case "spl" => return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{spl}", "rsp", 8, false)
        case _ => ()
    }
    // r8d..r15d, r8w..r15w, r8b..r15b
    if (spec.startsWith("r") && spec.size >= 3) {
        let last = spec[spec.size - 1]
        if (last == b'd' || last == b'w' || last == b'b') {
            let numStr = spec[1..(spec.size - 1)]
            if (let Some(n) <- ParseRegisterNumber(numStr) && n >= 8 && n <= 15) {
                let bits = if (last == b'd') { 32 } else if (last == b'w') { 16 } else { 8 }
                return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{${spec}}", "r${n}", bits, false)
            }
        }
    }
    // xmm0..xmm15
    if (spec.startsWith("xmm") && spec.size >= 4) {
        if (let Some(n) <- ParseRegisterNumber(spec[3..spec.size]) && n >= 0 && n <= 15) {
            return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{${spec}}", spec, 128, true)
        }
    }
    return ResolvedRegSpec.Invalid()
}

private func ResolveAArch64RegSpec(spec: String): ResolvedRegSpec {
    match (spec) {
        case "reg" => return ResolvedRegSpec(true, false, AsmRegClass.A64_REG, "r", "", 0, false)
        case "vreg" => return ResolvedRegSpec(true, false, AsmRegClass.A64_VREG, "w", "", 0, true)
        case _ => ()
    }
    if (spec.size >= 2) {
        let prefix = spec[0]
        if (let Some(n) <- ParseRegisterNumber(spec[1..spec.size])) {
            if (prefix == b'x' && n >= 0 && n <= 30) {
                return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{${spec}}", "x${n}", 64, false)
            }
            if (prefix == b'w' && n >= 0 && n <= 30) {
                return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{${spec}}", "x${n}", 32, false)
            }
            if ((prefix == b'v' || prefix == b'q' || prefix == b'd' || prefix == b's' || prefix == b'h' || prefix == b'b') &&
                n >= 0 && n <= 31) {
                let bits = if (prefix == b'b') { 8 } else if (prefix == b'h') { 16 } else if (prefix == b's') { 32 }
                    else if (prefix == b'd') { 64 } else { 128 }
                return ResolvedRegSpec(true, true, AsmRegClass.EXPLICIT, "{${spec}}", "v${n}", bits, true)
            }
        }
    }
    return ResolvedRegSpec.Invalid()
}

private func ResolveRegSpec(arch: ArchType, spec: String): ResolvedRegSpec {
    if (IsAArch64Arch(arch)) {
        return ResolveAArch64RegSpec(spec)
    }
    if (arch == ArchType.X86_64) { return ResolveX86RegSpec(spec) }
    return ResolvedRegSpec.Invalid()
}

// High and low x86 byte registers are disjoint, but each overlaps the
// wider aliases in its canonical group. All other groups overlap in full.
private func ReserveAsmRegister(used: HashMap<String, UInt8>, group: String, name: String): Bool {
    let mask = match (name) {
        case "al" | "bl" | "cl" | "dl" => 1u8
        case "ah" | "bh" | "ch" | "dh" => 2u8
        case _ => 3u8
    }
    let prior = used.get(group) ?? 0u8
    used[group] = prior | mask
    return (prior & mask) == 0u8
}

private func ContainsManagedRef(ty: Ty, typeManager: TypeManager, visited: HashSet<Ty>): Bool {
    let resolved = typeManager.SubstituteTypeAliasInTy(ty)
    if (!visited.add(resolved)) {
        return false
    }
    match (resolved.kind) {
        case TypeKind.TYPE_CLASS | TypeKind.TYPE_INTERFACE | TypeKind.TYPE_ARRAY =>
            return true
        case TypeKind.TYPE_FUNC =>
            if (let Some(ft) <- (resolved as FuncTy)) {
                return !ft.isC
            }
            return true
        case TypeKind.TYPE_STRUCT =>
            if (let Some(structTy) <- (resolved as StructTy)) {
                if (let Some(decl) <- structTy.declPtr) {
                    if (decl.fullPackageName == "std.core" &&
                        (decl.identifier.Val() == "String" || decl.identifier.Val() == "Array")) {
                        return true
                    }
                    for (member in decl.GetMemberDecls()) {
                        if (let Some(vd) <- (member as VarDecl)) {
                            if (!vd.TestAttr(Attribute.STATIC) && let Some(fieldTy) <- vd.GetTy()) {
                                if (ContainsManagedRef(fieldTy, typeManager, visited)) {
                                    return true
                                }
                            }
                        }
                    }
                }
            }
            for (arg in resolved.typeArgs) {
                if (ContainsManagedRef(arg, typeManager, visited)) { return true }
            }
            return false
        case TypeKind.TYPE_ENUM =>
            if (let Some(enumTy) <- (resolved as EnumTy)) {
                if (let Some(decl) <- enumTy.declPtr) {
                    for (ctor in decl.constructors) {
                        if (let Some(fd) <- (ctor as FuncDecl)) {
                            if (let Some(ft) <- (fd.GetTy() as FuncTy)) {
                                for (p in ft.paramTys) {
                                    if (ContainsManagedRef(p, typeManager, visited)) { return true }
                                }
                            }
                        }
                    }
                }
            }
            for (arg in resolved.typeArgs) {
                if (ContainsManagedRef(arg, typeManager, visited)) { return true }
            }
            return false
        case TypeKind.TYPE_TUPLE | TypeKind.TYPE_VARRAY =>
            for (arg in resolved.typeArgs) {
                if (ContainsManagedRef(arg, typeManager, visited)) { return true }
            }
            return false
        case _ =>
            return false
    }
}

// ZGC & Runtime Safety Gate: ONLY primitive scalars (Int*, UInt*, Float*, Bool),
// CPointer<T>, and CFunc<...> are permitted as inline assembly register operands.
// Managed GC references (class, interface, Array, String, RawArray, structs
// containing managed references / addrspace(1)) are strictly rejected.
private func DescribeRejectedAsmOperandType(ty: Ty, typeManager: TypeManager): Option<String> {
    let resolved = typeManager.SubstituteTypeAliasInTy(ty)
    if (!Ty.IsTyCorrect(resolved)) {
        return None
    }
    match (resolved.kind) {
        case TypeKind.TYPE_INT8 | TypeKind.TYPE_INT16 | TypeKind.TYPE_INT32 |
             TypeKind.TYPE_INT64 | TypeKind.TYPE_INT_NATIVE |
             TypeKind.TYPE_UINT8 | TypeKind.TYPE_UINT16 | TypeKind.TYPE_UINT32 |
             TypeKind.TYPE_UINT64 | TypeKind.TYPE_UINT_NATIVE |
             TypeKind.TYPE_FLOAT16 | TypeKind.TYPE_FLOAT32 | TypeKind.TYPE_FLOAT64 |
             TypeKind.TYPE_BOOLEAN => return None
        case TypeKind.TYPE_POINTER => return None
        case TypeKind.TYPE_FUNC =>
            if (let Some(ft) <- (resolved as FuncTy)) {
                if (ft.isC) { return None }
            }
            return Some("managed function/closure reference cannot be passed to 'asm'; only primitive scalars, CPointer<T>, and CFunc<...> are allowed")
        case TypeKind.TYPE_CLASS | TypeKind.TYPE_INTERFACE =>
            return Some("managed GC class/interface reference cannot be passed to 'asm' (would bypass ZGC barriers and StackMaps)")
        case TypeKind.TYPE_ARRAY =>
            return Some("managed GC RawArray reference cannot be passed to 'asm' (would bypass ZGC barriers and StackMaps)")
        case TypeKind.TYPE_STRUCT =>
            if (ContainsManagedRef(resolved, typeManager, HashSet<Ty>())) {
                return Some("managed GC reference type (String, Array, or struct containing managed references) cannot be passed to 'asm' (would bypass ZGC barriers and StackMaps)")
            }
            return Some("aggregate struct type cannot be passed to 'asm'; only primitive scalars (Int*, UInt*, Float*, Bool), CPointer<T>, and CFunc<...> are allowed")
        case _ =>
            if (ContainsManagedRef(resolved, typeManager, HashSet<Ty>())) {
                return Some("type containing managed GC reference cannot be passed to 'asm' (would bypass ZGC barriers and StackMaps)")
            }
            return Some("only primitive scalars (Int*, UInt*, Float*, Bool), CPointer<T>, and CFunc<...> are allowed as 'asm' register operands")
    }
}

private func IsTypeCompatibleWithRegSpec(ty: Ty, spec: ResolvedRegSpec, typeManager: TypeManager): Bool {
    let resolved = typeManager.SubstituteTypeAliasInTy(ty)
    if (!Ty.IsTyCorrect(resolved)) { return true }
    match (spec.regClass) {
        case AsmRegClass.X86_REG_BYTE =>
            return resolved.kind == TypeKind.TYPE_INT8 || resolved.kind == TypeKind.TYPE_UINT8 ||
                resolved.kind == TypeKind.TYPE_BOOLEAN
        case AsmRegClass.X86_XMM | AsmRegClass.A64_VREG =>
            return resolved.kind == TypeKind.TYPE_FLOAT16 || resolved.kind == TypeKind.TYPE_FLOAT32 ||
                resolved.kind == TypeKind.TYPE_FLOAT64 || resolved.kind == TypeKind.TYPE_INT32 ||
                resolved.kind == TypeKind.TYPE_INT64 || resolved.kind == TypeKind.TYPE_UINT32 ||
                resolved.kind == TypeKind.TYPE_UINT64
        case AsmRegClass.X86_REG | AsmRegClass.A64_REG =>
            return !resolved.IsFloating()
        case AsmRegClass.EXPLICIT =>
            if (spec.isFloatReg) {
                return resolved.IsFloating() || resolved.kind == TypeKind.TYPE_INT32 ||
                    resolved.kind == TypeKind.TYPE_INT64 || resolved.kind == TypeKind.TYPE_UINT32 ||
                    resolved.kind == TypeKind.TYPE_UINT64
            }
            return !resolved.IsFloating()
    }
}

private struct AsmConstVal {
    let bits: UInt64
    let width: Int64
    let isSigned: Bool

    init(bits: UInt64, width: Int64, isSigned: Bool) {
        this.bits = MaskAsmBits(bits, width)
        this.width = width
        this.isSigned = isSigned
    }

    func ToDecimalString(): String {
        if (isSigned) {
            return SignExtendAsmBits(bits, width).toString()
        }
        return MaskAsmBits(bits, width).toString()
    }
}

@OverflowWrapping
private func MaskAsmBits(v: UInt64, width: Int64): UInt64 {
    if (width >= 64) { return v }
    if (width <= 0) { return 0u64 }
    return v & ((1u64 << UInt64(width)) - 1u64)
}

@OverflowWrapping
private func SignExtendAsmBits(v: UInt64, width: Int64): Int64 {
    let masked = MaskAsmBits(v, width)
    if (width >= 64) { return Int64(masked) }
    if (width <= 0) { return 0i64 }
    let signBit = 1u64 << UInt64(width - 1)
    if ((masked & signBit) != 0u64) {
        let extMask = !((1u64 << UInt64(width)) - 1u64)
        return Int64(masked | extMask)
    }
    return Int64(masked)
}

private func ResolveAsmIntType(expr: Expr, ptrBits: Int64): (Int64, Bool) {
    if (let Some(ty) <- expr.GetTy()) {
        return match (ty.kind) {
            case TypeKind.TYPE_INT8 => (8, true)
            case TypeKind.TYPE_INT16 => (16, true)
            case TypeKind.TYPE_INT32 => (32, true)
            case TypeKind.TYPE_INT64 | TypeKind.TYPE_IDEAL_INT => (64, true)
            case TypeKind.TYPE_INT_NATIVE => (ptrBits, true)
            case TypeKind.TYPE_UINT8 => (8, false)
            case TypeKind.TYPE_UINT16 => (16, false)
            case TypeKind.TYPE_UINT32 => (32, false)
            case TypeKind.TYPE_UINT64 => (64, false)
            case TypeKind.TYPE_UINT_NATIVE => (ptrBits, false)
            case TypeKind.TYPE_BOOLEAN => (1, false)
            case _ => (64, true)
        }
    }
    return (64, true)
}

@OverflowWrapping
private func ParseAsmIntegerString(raw: String, width: Int64, isSigned: Bool): Option<AsmConstVal> {
    let sb = StringBuilder()
    for (b in raw) {
        if (b != b'_') { sb.append(Rune(UInt32(b))) }
    }
    var s = sb.toString()
    if (s.isEmpty()) { return None }
    var neg = false
    if (s.startsWith("-")) {
        neg = true
        s = s[1..s.size]
    } else if (s.startsWith("+")) {
        s = s[1..s.size]
    }
    // Strip integer type suffix (e.g. i64, u32, u8)
    var endIdx = s.size
    for (i in 0..s.size) {
        let c = s[i]
        if (i >= 2 && (s.startsWith("0x") || s.startsWith("0X"))) {
            if (c == b'i' || c == b'u') { endIdx = i; break }
        } else if (c == b'i' || c == b'u') {
            endIdx = i; break
        }
    }
    s = s[0..endIdx]
    var radix: UInt64 = 10u64
    if (s.startsWith("0x") || s.startsWith("0X")) {
        radix = 16u64
        s = s[2..s.size]
    } else if (s.startsWith("0b") || s.startsWith("0B")) {
        radix = 2u64
        s = s[2..s.size]
    } else if (s.startsWith("0o") || s.startsWith("0O")) {
        radix = 8u64
        s = s[2..s.size]
    }
    if (s.isEmpty()) { return None }
    var acc: UInt64 = 0u64
    for (b in s) {
        let d: UInt64 = if (b >= b'0' && b <= b'9') {
            UInt64(b - b'0')
        } else if (b >= b'a' && b <= b'f') {
            10u64 + UInt64(b - b'a')
        } else if (b >= b'A' && b <= b'F') {
            10u64 + UInt64(b - b'A')
        } else {
            return None
        }
        if (d >= radix) { return None }
        acc = acc * radix + d
    }
    let val = if (neg) { 0u64 - acc } else { acc }
    return Some(AsmConstVal(val, width, isSigned))
}

private func ResolveAsmSymTarget(inE: Expr): Option<Decl> {
    if (let Some(t) <- inE.GetTarget()) {
        return Some(t)
    }
    if (let Some(refExpr) <- (inE as RefExpr)) {
        if (refExpr.ref.targets.size == 1) {
            if (let Some(t) <- refExpr.ref.targets[0]) {
                refExpr.ref.target = Some(t)
                return Some(t)
            }
        }
    }
    if (let Some(ma) <- (inE as MemberAccess)) {
        if (ma.targets.size == 1) {
            if (let Some(t) <- ma.targets[0]) {
                ma.target = Some(t)
                return Some(t)
            }
        }
    }
    return None
}

@OverflowWrapping
private func EvalAsmBinary(op: TokenKind, lv: AsmConstVal, rv: AsmConstVal, width: Int64, isSigned: Bool): Option<AsmConstVal> {
    let lu = MaskAsmBits(lv.bits, width)
    let ru = MaskAsmBits(rv.bits, width)
    let ls = SignExtendAsmBits(lv.bits, width)
    let rs = SignExtendAsmBits(rv.bits, width)
    return match (op) {
        case TokenKind.ADD => Some(AsmConstVal(lu + ru, width, isSigned))
        case TokenKind.SUB => Some(AsmConstVal(lu - ru, width, isSigned))
        case TokenKind.MUL => Some(AsmConstVal(lu * ru, width, isSigned))
        case TokenKind.DIV =>
            if (isSigned) {
                if (rs == 0) { None } else { Some(AsmConstVal(UInt64(ls / rs), width, isSigned)) }
            } else {
                if (ru == 0u64) { None } else { Some(AsmConstVal(lu / ru, width, isSigned)) }
            }
        case TokenKind.MOD =>
            if (isSigned) {
                if (rs == 0) { None } else { Some(AsmConstVal(UInt64(ls % rs), width, isSigned)) }
            } else {
                if (ru == 0u64) { None } else { Some(AsmConstVal(lu % ru, width, isSigned)) }
            }
        case TokenKind.BITAND => Some(AsmConstVal(lu & ru, width, isSigned))
        case TokenKind.BITOR => Some(AsmConstVal(lu | ru, width, isSigned))
        case TokenKind.BITXOR => Some(AsmConstVal(lu ^ ru, width, isSigned))
        case TokenKind.LSHIFT =>
            let shiftAmt: Option<UInt64> = if (rv.isSigned) {
                let sc = SignExtendAsmBits(rv.bits, rv.width)
                if (sc < 0 || sc >= width) { None } else { Some(UInt64(sc)) }
            } else {
                let sc = MaskAsmBits(rv.bits, rv.width)
                if (sc >= UInt64(width)) { None } else { Some(sc) }
            }
            if (let Some(amt) <- shiftAmt) {
                Some(AsmConstVal(lu << amt, width, isSigned))
            } else {
                None
            }
        case TokenKind.RSHIFT =>
            let shiftAmt: Option<UInt64> = if (rv.isSigned) {
                let sc = SignExtendAsmBits(rv.bits, rv.width)
                if (sc < 0 || sc >= width) { None } else { Some(UInt64(sc)) }
            } else {
                let sc = MaskAsmBits(rv.bits, rv.width)
                if (sc >= UInt64(width)) { None } else { Some(sc) }
            }
            if (let Some(amt) <- shiftAmt) {
                if (isSigned) {
                    Some(AsmConstVal(UInt64(ls >> Int64(amt)), width, isSigned))
                } else {
                    Some(AsmConstVal(lu >> amt, width, isSigned))
                }
            } else {
                None
            }
        case _ => None
    }
}

private func EvaluateAsmConstExpr(expr: Expr, ptrBits!: Int64 = 64): Option<AsmConstVal> {
    return EvaluateAsmConstExprImpl(expr, ptrBits, ArrayList<Decl>())
}

@OverflowWrapping
private func EvaluateAsmConstExprImpl(expr: Expr, ptrBits: Int64, visited: ArrayList<Decl>): Option<AsmConstVal> {
    if (let Some(paren) <- (expr as ParenExpr)) {
        if (let Some(inner) <- paren.expr) { return EvaluateAsmConstExprImpl(inner, ptrBits, visited) }
        return None
    }
    if (let Some(lit) <- (expr as LitConstExpr)) {
        if (lit.kind == LitConstKind.INTEGER) {
            let (w, s) = ResolveAsmIntType(expr, ptrBits)
            return ParseAsmIntegerString(lit.stringValue, w, s)
        }
        if (lit.kind == LitConstKind.BOOL) {
            return Some(AsmConstVal(if (lit.stringValue == "true") { 1u64 } else { 0u64 }, 1, false))
        }
        return None
    }
    if (let Some(un) <- (expr as UnaryExpr)) {
        if (let Some(inner) <- un.expr) {
            if (let Some(v) <- EvaluateAsmConstExprImpl(inner, ptrBits, visited)) {
                let (w, s) = ResolveAsmIntType(expr, ptrBits)
                return match (un.op) {
                    case TokenKind.SUB => Some(AsmConstVal(0u64 - v.bits, w, s))
                    case TokenKind.ADD => Some(AsmConstVal(v.bits, w, s))
                    case TokenKind.NOT | TokenKind.BITNOT => Some(AsmConstVal(!v.bits, w, s))
                    case _ => None
                }
            }
        }
        return None
    }
    if (let Some(bin) <- (expr as BinaryExpr)) {
        if (let Some(le) <- bin.leftExpr && let Some(re) <- bin.rightExpr) {
            if (let Some(lv) <- EvaluateAsmConstExprImpl(le, ptrBits, visited) &&
                let Some(rv) <- EvaluateAsmConstExprImpl(re, ptrBits, visited)) {
                let (w, s) = ResolveAsmIntType(expr, ptrBits)
                return EvalAsmBinary(bin.op, lv, rv, w, s)
            }
        }
        return None
    }
    if (let Some(conv) <- (expr as TypeConvExpr)) {
        if (let Some(inner) <- conv.expr) {
            if (let Some(v) <- EvaluateAsmConstExprImpl(inner, ptrBits, visited)) {
                let (w, s) = ResolveAsmIntType(expr, ptrBits)
                let extended = if (v.isSigned) { UInt64(SignExtendAsmBits(v.bits, v.width)) } else { MaskAsmBits(v.bits, v.width) }
                return Some(AsmConstVal(extended, w, s))
            }
        }
        return None
    }
    if (let Some(refExpr) <- (expr as RefExpr)) {
        if (let Some(target) <- refExpr.ref.target && let Some(vd) <- (target as VarDecl)) {
            if ((vd.isConst || !vd.isVar) && let Some(initExpr) <- vd.initializer) {
                for (seen in visited) { if (refEq(seen, vd)) { return None } }
                visited.add(vd)
                let res = EvaluateAsmConstExprImpl(initExpr, ptrBits, visited)
                visited.remove(at: visited.size - 1)
                if (let Some(v) <- res) {
                    let (w, s) = ResolveAsmIntType(expr, ptrBits)
                    let extended = if (v.isSigned) { UInt64(SignExtendAsmBits(v.bits, v.width)) } else { MaskAsmBits(v.bits, v.width) }
                    return Some(AsmConstVal(extended, w, s))
                }
            }
        }
    }
    if (let Some(ma) <- (expr as MemberAccess)) {
        if (let Some(target) <- ma.target && let Some(vd) <- (target as VarDecl)) {
            if (vd.TestAttr(Attribute.STATIC) && (vd.isConst || !vd.isVar) && let Some(initExpr) <- vd.initializer) {
                for (seen in visited) { if (refEq(seen, vd)) { return None } }
                visited.add(vd)
                let res = EvaluateAsmConstExprImpl(initExpr, ptrBits, visited)
                visited.remove(at: visited.size - 1)
                if (let Some(v) <- res) {
                    let (w, s) = ResolveAsmIntType(expr, ptrBits)
                    let extended = if (v.isSigned) { UInt64(SignExtendAsmBits(v.bits, v.width)) } else { MaskAsmBits(v.bits, v.width) }
                    return Some(AsmConstVal(extended, w, s))
                }
            }
        }
    }
    return None
}

private func MapTemplateModifier(arch: ArchType, rustMod: String): Option<String> {
    if (rustMod.isEmpty()) { return Some("") }
    if (IsAArch64Arch(arch)) {
        return match (rustMod) {
            case "x" | "w" | "v" | "d" | "s" | "h" | "b" | "q" => Some(rustMod)
            case _ => None
        }
    }
    if (arch != ArchType.X86_64) { return None }
    // x86_64 Rust -> LLVM modifier mapping
    return match (rustMod) {
        case "r" => Some("q")
        case "e" => Some("k")
        case "x" => Some("w")
        case "l" => Some("b")
        case "h" => Some("h")
        case "v" => Some("x")
        case _ => None
    }
}

private func BuildClobberAbiRegs(abi: String, arch: ArchType, isWindows: Bool): Option<Array<String>> {
    if (IsAArch64Arch(arch)) {
        if (abi == "C" || abi == "aapcs") {
            return Some([
                "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9",
                "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17", "x30",
                "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7",
                "v16", "v17", "v18", "v19", "v20", "v21", "v22", "v23",
                "v24", "v25", "v26", "v27", "v28", "v29", "v30", "v31"
            ])
        }
        return None
    }
    if (arch != ArchType.X86_64) { return None }
    let useWin64 = abi == "win64" || (abi == "C" && isWindows)
    let useSysV64 = abi == "sysv64" || (abi == "C" && !isWindows)
    if (useWin64) {
        return Some([
            "rax", "rcx", "rdx", "r8", "r9", "r10", "r11",
            "xmm0", "xmm1", "xmm2", "xmm3", "xmm4", "xmm5"
        ])
    }
    if (useSysV64) {
        return Some([
            "rax", "rcx", "rdx", "rsi", "rdi", "r8", "r9", "r10", "r11",
            "xmm0", "xmm1", "xmm2", "xmm3", "xmm4", "xmm5", "xmm6", "xmm7",
            "xmm8", "xmm9", "xmm10", "xmm11", "xmm12", "xmm13", "xmm14", "xmm15"
        ])
    }
    return None
}

private func IsValidAsmOptionName(name: String): Bool {
    return match (name) {
        case "pure" | "nomem" | "readonly" | "preserves_flags" |
             "nostack" | "noreturn" | "att_syntax" => true
        case _ => false
    }
}

private func CheckLValueMutability(expr: Expr, diag: Option<BasicDiagnosticEngine>, label: String): Bool {
    let targetExpr = UnwrapParenExpr(expr)
    if (let Some(refExpr) <- (targetExpr as RefExpr)) {
        if (refExpr.isThis) {
            if (let Some(d) <- diag) {
                DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand, expr,
                    arguments: [label, "cannot write 'asm' output to 'this'"]).Emit()
            }
            return false
        }
        if (let Some(target) <- refExpr.ref.target) {
            if (let Some(vd) <- (target as VarDecl)) {
                if (!vd.isVar) {
                    if (let Some(d) <- diag) {
                        DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand, expr,
                            arguments: [label, "output operand '${vd.identifier.Val()}' must be a mutable 'var'"]).Emit()
                    }
                    return false
                }
                return true
            }
            if (target.astKind == ASTKind.FUNC_PARAM) {
                if (let Some(d) <- diag) {
                    DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand, expr,
                        arguments: [label, "cannot write 'asm' output to immutable function parameter"]).Emit()
                }
                return false
            }
            if (let Some(d) <- diag) {
                DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand, expr,
                    arguments: [label, "output operand must be an assignable variable"]).Emit()
            }
            return false
        }
        return true
    }
    if (let Some(ma) <- (targetExpr as MemberAccess)) {
        if (let Some(target) <- ma.target && let Some(vd) <- (target as VarDecl)) {
            if (!vd.isVar) {
                if (let Some(d) <- diag) {
                    DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand, expr,
                        arguments: [label, "output field '${vd.identifier.Val()}' must be mutable"]).Emit()
                }
                return false
            }
            if (!vd.TestAttr(Attribute.STATIC)) {
                if (let Some(rawBase) <- ma.baseExpr) {
                    let base = UnwrapParenExpr(rawBase)
                    if (let Some(baseTy) <- base.GetTy() && baseTy.IsStruct()) {
                        if (let Some(baseRef) <- (base as RefExpr) && baseRef.isThis) {
                            if (!baseRef.TestAttr(Attribute.MUT)) {
                                if (let Some(d) <- diag) {
                                    DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand, expr,
                                        arguments: [label, "output field '${vd.identifier.Val()}' requires a mutable struct receiver"]).Emit()
                                }
                                return false
                            }
                            return true
                        }
                        if (!CheckLValueMutability(base, diag, label)) {
                            return false
                        }
                    }
                }
            }
            return true
        }
    }
    if (let Some(d) <- diag) {
        DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand, expr,
            arguments: [label, "output operand must be an assignable lvalue or '_'"]).Emit()
    }
    return false
}

// Quoted assembler data (e.g. .ascii "a;b" or .byte ';') is not a separator.
// Keep quote state local to a line so an apostrophe in a comment cannot hide
// a separator in the next instruction or template argument.
private func HasUnquotedAsmSemicolon(template: String): Bool {
    if (!template.contains(";")) { return false }
    var quoteChar: UInt8 = 0
    var escaped = false
    for (ch in template) {
        if (ch == b'\n' || ch == b'\r') {
            quoteChar = 0
            escaped = false
        } else if (quoteChar != 0) {
            if (escaped) {
                escaped = false
            } else if (ch == b'\\') {
                escaped = true
            } else if (ch == quoteChar) {
                quoteChar = 0
            }
        } else if (ch == b'"' || ch == b'\'') {
            quoteChar = ch
        } else if (ch == b';') {
            return true
        }
    }
    return false
}

private func ValidateAndLowerTemplate(
    joined: String,
    isGlobalAsm: Bool,
    arch: ArchType,
    operands: ArrayList<AsmOperand>,
    opToLlvmIdx: Array<Int64>,
    diag: Option<BasicDiagnosticEngine>,
    diagNode: Node,
    label: String
): (Bool, String) {
    if (HasUnquotedAsmSemicolon(joined)) {
        if (let Some(d) <- diag) {
            DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_template, diagNode,
                arguments: [label, "unquoted ';' starts a comment on Darwin/Mach-O AArch64 and drops the rest of the line. " +
                    "Separate instructions with ${label}(\"inst1\", \"inst2\") or \\n"]).Emit()
        }
        return (false, "")
    }
    let out = StringBuilder()
    var ok = true
    var i: Int64 = 0
    let n = joined.size
    var nextAutoIdx: Int64 = 0
    while (i < n) {
        let ch = joined[i]
        if (ch == b'$') {
            if (isGlobalAsm) {
                out.append("$")
            } else {
                // Escape literal '$' for LLVM InlineAsm template.
                out.append("$$")
            }
            i++
            continue
        }
        if (ch == b'}') {
            if (i + 1 < n && joined[i + 1] == b'}') {
                out.append("}")
                i += 2
                continue
            }
            if (let Some(d) <- diag) {
                DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_template, diagNode,
                    arguments: [label, "unmatched '}' in template string (use '}}' for a literal '}')"]).Emit()
            }
            ok = false
            i++
            continue
        }
        if (ch == b'{') {
            if (i + 1 < n && joined[i + 1] == b'{') {
                out.append("{")
                i += 2
                continue
            }
            // Parse placeholder `{[name_or_index][:modifier]}`
            var closeIdx: Int64 = i + 1
            while (closeIdx < n && joined[closeIdx] != b'}' && joined[closeIdx] != b'{') {
                closeIdx++
            }
            if (closeIdx >= n || joined[closeIdx] != b'}') {
                if (let Some(d) <- diag) {
                    DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_template, diagNode,
                        arguments: [label, "unclosed '{' in template string (use '{{' for a literal '{')"]).Emit()
                }
                ok = false
                break
            }
            let content = joined[(i + 1)..closeIdx]
            var key = content
            var mod = ""
            var colonIdx: Int64 = -1
            for (k in 0..content.size) {
                if (content[k] == b':') {
                    colonIdx = k
                    break
                }
            }
            if (colonIdx >= 0) {
                key = content[0..colonIdx]
                mod = content[(colonIdx + 1)..content.size]
            }

            var resolvedOpIdx: Int64 = -1
            if (key.isEmpty()) {
                resolvedOpIdx = nextAutoIdx
                nextAutoIdx++
            } else if (let Some(idx) <- ParseSmallNonNegInt(key)) {
                resolvedOpIdx = idx
            } else {
                for (opIdx in 0..operands.size) {
                    if (operands[opIdx].name == key) {
                        resolvedOpIdx = opIdx
                        break
                    }
                }
            }

            if (resolvedOpIdx < 0 || resolvedOpIdx >= operands.size) {
                if (let Some(d) <- diag) {
                    let desc = if (key.isEmpty()) {
                        "positional placeholder '{}' refers to operand ${resolvedOpIdx}, but only ${operands.size} operand(s) were provided"
                    } else {
                        "placeholder '{${key}}' does not match any operand"
                    }
                    DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_template, diagNode,
                        arguments: [label, desc]).Emit()
                }
                ok = false
                i = closeIdx + 1
                continue
            }

            let op = operands[resolvedOpIdx]
            if (op.kind == AsmOperandKind.CONST) {
                if (!mod.isEmpty()) {
                    if (let Some(d) <- diag) {
                        DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_template, diagNode,
                            arguments: [label, "template modifier ':${mod}' is not allowed on 'const' operand"]).Emit()
                    }
                    ok = false
                }
                if (let Some(cv) <- op.constEvalValue) {
                    out.append(cv)
                } else {
                    out.append("0")
                }
            } else if (op.kind == AsmOperandKind.SYM) {
                if (!mod.isEmpty()) {
                    if (let Some(d) <- diag) {
                        DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_template, diagNode,
                            arguments: [label, "template modifier ':${mod}' is not allowed on 'sym' operand"]).Emit()
                    }
                    ok = false
                }
                if (isGlobalAsm) {
                    out.append(op.symMangledName ?? "__asm_sym__")
                } else {
                    let llvmIdx = opToLlvmIdx[resolvedOpIdx]
                    out.append("\${${llvmIdx}:c}")
                }
            } else {
                if (isGlobalAsm) {
                    ok = false
                } else if (let Some(llvmMod) <- MapTemplateModifier(arch, mod)) {
                    let llvmIdx = opToLlvmIdx[resolvedOpIdx]
                    if (llvmMod.isEmpty()) {
                        out.append("\${${llvmIdx}}")
                    } else {
                        out.append("\${${llvmIdx}:${llvmMod}}")
                    }
                } else {
                    if (let Some(d) <- diag) {
                        DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_template, diagNode,
                            arguments: [label, "invalid register template modifier ':${mod}'"]).Emit()
                    }
                    ok = false
                }
            }
            i = closeIdx + 1
            continue
        }
        // Copy a whole run of multi-byte characters so their UTF-8 bytes stay unchanged.
        let start = i
        i++
        while (ch >= 0x80u8 && i < n && joined[i] >= 0x80u8) { i++ }
        out.append(joined[start..i])
    }
    return (ok, out.toString())
}

extend TypeChecker {
    // Only an unbound, unqualified asm(...) can be template-only assembly.
    // A visible declaration owns the call even if overload resolution fails.
    internal func DesugarUnboundAsm(ctx: ASTContext, call: CallExpr, base: RefExpr): Bool {
        if (base.ref.identifier.IsRaw() || base.HasNonEmptyTypeArguments() || base.ref.target.isSome() ||
            call.callKind == CallKind.CALL_ANNOTATION || !impl.Lookup(ctx, "asm", base.scopeName, base).isEmpty()) {
            return false
        }
        let expr = InlineAsmExpr()
        CopyBasicInfo(call, expr)
        expr.leftParenPos = call.leftParenPos
        expr.rightParenPos = call.rightParenPos
        if (call.TestAttr(Attribute.UNSAFE)) { expr.EnableAttr(Attribute.UNSAFE) }
        if (call.args.isEmpty()) {
            if (let Some(d) <- impl.diag) {
                DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_template, call,
                    arguments: ["asm", "'asm' requires at least one assembly template string"]).Emit()
            }
            expr.EnableAttr(Attribute.IS_BROKEN)
        }
        for (arg in call.args) {
            if (arg.name.Empty() && !arg.withInout && (let Some(value) <- arg.expr) &&
                (let Some(lit) <- (value as LitConstExpr)) && lit.siExpr.isNone() &&
                (lit.kind == LitConstKind.STRING || lit.kind == LitConstKind.JSTRING)) {
                expr.templates.add(lit.stringValue)
                expr.templatePositions.add(lit.begin)
            } else {
                if (let Some(d) <- impl.diag) {
                    DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_template, arg,
                        arguments: ["asm", "assembly template must be a plain string literal without interpolation"]).Emit()
                }
                expr.EnableAttr(Attribute.IS_BROKEN)
            }
        }
        call.desugarExpr = expr
        return true
    }

    internal func SynthesizeInlineAsmExpr(ctx: ASTContext, expr: InlineAsmExpr): Ty {
        let triple = (impl.ci?.globalOptions ?? OptionGlobalOptions()).target
        let arch = triple.arch
        let isWindows = triple.os == OSType.WINDOWS
        let archName = triple.ArchToString()
        var isValid = !expr.TestAttr(Attribute.IS_BROKEN)

        // 1. Enforce unsafe block / unsafe function requirement.
        if (!expr.TestAttr(Attribute.UNSAFE)) {
            if (let Some(d) <- impl.diag) {
                DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_requires_unsafe, expr).Emit()
            }
            isValid = false
        }

        // 2. Validate options & option combinations.
        var optMask: UInt32 = 0u32
        for (opt in expr.optionEntries) {
            if (!IsValidAsmOptionName(opt.name)) {
                if (let Some(d) <- impl.diag) {
                    DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_option, expr,
                        arguments: [opt.name, "asm", "unknown option (allowed: pure, nomem, readonly, preserves_flags, nostack, noreturn, att_syntax)"]).Emit()
                }
                isValid = false
            } else {
                match (opt.name) {
                    case "pure" => optMask |= ASM_OPT_PURE
                    case "nomem" => optMask |= ASM_OPT_NOMEM
                    case "readonly" => optMask |= ASM_OPT_READONLY
                    case "preserves_flags" => optMask |= ASM_OPT_PRESERVES_FLAGS
                    case "nostack" => optMask |= ASM_OPT_NOSTACK
                    case "noreturn" => optMask |= ASM_OPT_NORETURN
                    case "att_syntax" => optMask |= ASM_OPT_ATT_SYNTAX
                    case _ => ()
                }
            }
        }
        expr.optionsMask = optMask
        let isPure = expr.HasOption(ASM_OPT_PURE)
        let isNomem = expr.HasOption(ASM_OPT_NOMEM)
        let isReadonly = expr.HasOption(ASM_OPT_READONLY)
        let isPreservesFlags = expr.HasOption(ASM_OPT_PRESERVES_FLAGS)
        let isNoReturn = expr.HasOption(ASM_OPT_NORETURN)
        let isAttSyntax = expr.HasOption(ASM_OPT_ATT_SYNTAX)

        if (isPure && !isNomem && !isReadonly) {
            if (let Some(d) <- impl.diag) {
                DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_option, expr,
                    arguments: ["pure", "asm", "'pure' option requires either 'nomem' or 'readonly'"]).Emit()
            }
            isValid = false
        }
        if (isPure && isNoReturn) {
            if (let Some(d) <- impl.diag) {
                DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_option, expr,
                    arguments: ["pure", "asm", "'pure' and 'noreturn' options cannot be combined"]).Emit()
            }
            isValid = false
        }

        // 3. Typecheck and validate all operands (including ZGC safety gate & register specs).
        let resolvedRegs = ArrayList<ResolvedRegSpec>(expr.operands.size)
        let inputRegs = HashMap<String, UInt8>()
        let outputRegs = HashMap<String, UInt8>()

        for (op in expr.operands) {
            if (op.HasOutput()) {
                if (isNoReturn) {
                    if (let Some(d) <- impl.diag) {
                        DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_option, expr,
                            arguments: ["noreturn", "asm", "'noreturn' assembly cannot have output operands"]).Emit()
                    }
                    isValid = false
                }
            }

            if (op.kind == AsmOperandKind.CONST) {
                resolvedRegs.add(ResolvedRegSpec.Invalid())
                if (let Some(inE) <- op.inExpr) {
                    let ty = Synthesize(ctx, SynPos.EXPR_ARG, inE)
                    let _ = ReplaceIdealTy(impl.typeManager, inE, diag: impl.diag)
                    let ptrBits = if (arch == ArchType.WASM32 || arch == ArchType.ARM32) { 32 } else { 64 }
                    if (!Ty.IsTyCorrect(ty)) {
                        isValid = false
                    } else if (let Some(v) <- EvaluateAsmConstExpr(inE, ptrBits: ptrBits)) {
                        op.constEvalValue = Some(v.ToDecimalString())
                    } else {
                        if (let Some(d) <- impl.diag) {
                            DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand, inE,
                                arguments: ["asm", "'const' operand must be a compile-time integer constant expression"]).Emit()
                        }
                        isValid = false
                    }
                }
                continue
            }

            if (op.kind == AsmOperandKind.SYM) {
                resolvedRegs.add(ResolvedRegSpec.Invalid())
                if (let Some(inE) <- op.inExpr) {
                    let ty = Synthesize(ctx, SynPos.EXPR_ARG, inE)
                    let target = ResolveAsmSymTarget(inE)
                    if (!Ty.IsTyCorrect(ty) && target.isNone()) {
                        isValid = false
                    } else {
                        var validSym = false
                        if (let Some(tDecl) <- target) {
                            if (let Some(fd) <- (tDecl as FuncDecl)) {
                                validSym = true
                                op.symMangledName = Some(if (fd.TestAttr(Attribute.FOREIGN) || fd.TestAttr(Attribute.C)) {
                                    fd.identifier.Val()
                                } else if (!fd.mangledName.isEmpty()) {
                                    fd.mangledName
                                } else {
                                    fd.identifier.Val()
                                })
                            } else if (let Some(vd) <- (tDecl as VarDecl)) {
                                if (vd.TestAttr(Attribute.GLOBAL) || vd.TestAttr(Attribute.STATIC)) {
                                    validSym = true
                                    op.symMangledName = Some(if (!vd.mangledName.isEmpty()) { vd.mangledName } else { vd.identifier.Val() })
                                }
                            }
                        }
                        if (!validSym) {
                            if (let Some(d) <- impl.diag) {
                                DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand, inE,
                                    arguments: ["asm", "'sym' operand must refer to a function or static/global variable"]).Emit()
                            }
                            isValid = false
                        }
                    }
                }
                continue
            }

            // Register operand: validate register class / explicit register.
            let regSpec = ResolveRegSpec(arch, op.regSpec)
            resolvedRegs.add(regSpec)
            if (!regSpec.valid) {
                if (let Some(d) <- impl.diag) {
                    DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_register, expr,
                        arguments: [op.regSpec, archName]).Emit()
                }
                isValid = false
            } else if (!regSpec.canonicalGroup.isEmpty()) {
                // Early outputs occupy the register during input consumption.
                // A lateout may share an input, while an inlateout has its own input.
                let group = regSpec.canonicalGroup
                let inputConflict = (op.HasInput() || op.kind == AsmOperandKind.OUT) &&
                    !ReserveAsmRegister(inputRegs, group, op.regSpec)
                let outputConflict = op.HasOutput() && !ReserveAsmRegister(outputRegs, group, op.regSpec)
                if (inputConflict || outputConflict) {
                    if (let Some(d) <- impl.diag) {
                        DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand, expr,
                            arguments: ["asm", "register '${op.regSpec}' conflicts with another operand"]).Emit()
                    }
                    isValid = false
                }
            }

            // Typecheck input expression if present.
            var inTy: Option<Ty> = None
            if (let Some(inE) <- op.inExpr) {
                let rawInTy = Synthesize(ctx, SynPos.EXPR_ARG, inE)
                let _ = ReplaceIdealTy(impl.typeManager, inE, diag: impl.diag)
                let finalInTy = inE.GetTy() ?? rawInTy
                inTy = Some(finalInTy)
                if (!Ty.IsTyCorrect(finalInTy)) {
                    isValid = false
                } else {
                    if (let Some(reason) <- DescribeRejectedAsmOperandType(finalInTy, impl.typeManager)) {
                        if (let Some(d) <- impl.diag) {
                            DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand_type, inE,
                                arguments: [finalInTy.String(), reason]).Emit()
                        }
                        isValid = false
                    } else if (regSpec.valid && !IsTypeCompatibleWithRegSpec(finalInTy, regSpec, impl.typeManager)) {
                        if (let Some(d) <- impl.diag) {
                            DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand_type, inE,
                                arguments: [finalInTy.String(), "type is not compatible with register '${op.regSpec}'"]).Emit()
                        }
                        isValid = false
                    }
                }
                // Single-variable `inout(reg) x` / `inlateout(reg) x` must also be a mutable lvalue.
                if ((op.kind == AsmOperandKind.INOUT || op.kind == AsmOperandKind.INLATEOUT) && !op.isSplitInOut) {
                    if (!CheckLValueMutability(inE, impl.diag, "asm")) {
                        isValid = false
                    }
                }
            }

            // Typecheck output destination expression if distinct from inExpr.
            if (let Some(outE) <- op.outExpr) {
                if (op.isSplitInOut || op.inExpr.isNone()) {
                    let rawOutTy = Synthesize(ctx, SynPos.EXPR_ARG, outE)
                    let _ = ReplaceIdealTy(impl.typeManager, outE, diag: impl.diag)
                    let finalOutTy = outE.GetTy() ?? rawOutTy
                    if (!Ty.IsTyCorrect(finalOutTy)) {
                        isValid = false
                    } else {
                        if (let Some(reason) <- DescribeRejectedAsmOperandType(finalOutTy, impl.typeManager)) {
                            if (let Some(d) <- impl.diag) {
                                DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand_type, outE,
                                    arguments: [finalOutTy.String(), reason]).Emit()
                            }
                            isValid = false
                        } else if (regSpec.valid && !IsTypeCompatibleWithRegSpec(finalOutTy, regSpec, impl.typeManager)) {
                            if (let Some(d) <- impl.diag) {
                                DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand_type, outE,
                                    arguments: [finalOutTy.String(), "type is not compatible with register '${op.regSpec}'"]).Emit()
                            }
                            isValid = false
                        }
                        if (op.isSplitInOut && !regSpec.isExplicit && let Some(it) <- inTy) {
                            let resolvedIn = impl.typeManager.SubstituteTypeAliasInTy(it)
                            let resolvedOut = impl.typeManager.SubstituteTypeAliasInTy(finalOutTy)
                            if (Ty.IsTyCorrect(resolvedIn) && resolvedIn != resolvedOut) {
                                if (let Some(d) <- impl.diag) {
                                    DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand, outE,
                                        arguments: ["asm", "split inout register-class operand requires matching input ('${resolvedIn.String()}') and output ('${resolvedOut.String()}') types"]).Emit()
                                }
                                isValid = false
                            }
                        }
                    }
                    if (!CheckLValueMutability(outE, impl.diag, "asm")) {
                        isValid = false
                    }
                }
            }
        }

        // 4. Build LLVM operand index mapping and constraint string:
        //    [outputs..., inputs..., clobbers...]
        let constraints = ArrayList<String>()
        let opToLlvmIdx = Array<Int64>(expr.operands.size, repeat: -1)
        let opToOutIdx = Array<Int64>(expr.operands.size, repeat: -1)
        var nextLlvmIdx: Int64 = 0

        // Pass 1: outputs (`out`, `lateout`, `inout`, `inlateout`)
        for (idx in 0..expr.operands.size) {
            let op = expr.operands[idx]
            if (!op.HasOutput()) { continue }
            let regSpec = resolvedRegs[idx]
            let isLate = op.kind == AsmOperandKind.LATEOUT || op.kind == AsmOperandKind.INLATEOUT
            let prefix = if (isLate) { "=" } else { "=&" }
            constraints.add(prefix + regSpec.llvmConstraint)
            opToLlvmIdx[idx] = nextLlvmIdx
            opToOutIdx[idx] = nextLlvmIdx
            nextLlvmIdx++
        }

        // Pass 2: inputs (`in`, `inout`, `inlateout`, `sym`)
        for (idx in 0..expr.operands.size) {
            let op = expr.operands[idx]
            if (!op.HasInput()) { continue }
            if (op.kind == AsmOperandKind.IN) {
                constraints.add(resolvedRegs[idx].llvmConstraint)
                opToLlvmIdx[idx] = nextLlvmIdx
                nextLlvmIdx++
            } else if (op.kind == AsmOperandKind.SYM) {
                constraints.add("s")
                opToLlvmIdx[idx] = nextLlvmIdx
                nextLlvmIdx++
            } else {
                // INOUT / INLATEOUT tied input
                let regSpec = resolvedRegs[idx]
                let tiedOutIdx = opToOutIdx[idx]
                // If explicit register has different input/output types, bind explicitly rather than numeric tie.
                var useExplicitBind = false
                if (op.isSplitInOut && !op.isWildcardOut && regSpec.isExplicit) {
                    if (let Some(inE) <- op.inExpr && let Some(outE) <- op.outExpr) {
                        if (let Some(it) <- inE.GetTy() && let Some(ot) <- outE.GetTy()) {
                            if (impl.typeManager.SubstituteTypeAliasInTy(it) != impl.typeManager.SubstituteTypeAliasInTy(ot)) {
                                useExplicitBind = true
                            }
                        }
                    }
                }
                if (useExplicitBind) {
                    constraints.add(regSpec.llvmConstraint)
                } else {
                    constraints.add(tiedOutIdx.toString())
                }
                nextLlvmIdx++
            }
        }

        // Pass 3: clobbers (`clobber_abi`, flags, memory)
        let addedClobbers = HashSet<String>()
        for (abiEntry in expr.clobberAbis) {
            if (let Some(regs) <- BuildClobberAbiRegs(abiEntry.abi, arch, isWindows)) {
                for (r in regs) {
                    if (!inputRegs.contains(r) && !outputRegs.contains(r) && addedClobbers.add(r)) {
                        constraints.add("~{${r}}")
                    }
                }
            } else {
                if (let Some(d) <- impl.diag) {
                    DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_option, expr,
                        arguments: [abiEntry.abi, "clobber_abi", "unsupported ABI for target '${archName}'"]).Emit()
                }
                isValid = false
            }
        }
        if (!isPreservesFlags) {
            if (IsAArch64Arch(arch)) {
                constraints.add("~{cc}")
            } else if (arch == ArchType.X86_64) {
                constraints.add("~{dirflag}")
                constraints.add("~{fpsr}")
                constraints.add("~{flags}")
            }
        }
        if (!isNomem && !isReadonly) {
            constraints.add("~{memory}")
        }

        // 5. Lower template string.
        let joinedBuilder = StringBuilder()
        for (i in 0..expr.templates.size) {
            if (i > 0) { joinedBuilder.append("\n") }
            joinedBuilder.append(expr.templates[i])
        }
        let (tplOk, loweredTpl) = ValidateAndLowerTemplate(
            joinedBuilder.toString(), false, arch, expr.operands, opToLlvmIdx, impl.diag, expr, "asm")
        if (!tplOk) { isValid = false }

        let constraintBuilder = StringBuilder()
        for (i in 0..constraints.size) {
            if (i > 0) { constraintBuilder.append(",") }
            constraintBuilder.append(constraints[i])
        }
        expr.loweredTemplate = loweredTpl
        expr.loweredConstraints = if (isValid) { constraintBuilder.toString() } else { "" }
        expr.isIntelDialect = arch == ArchType.X86_64 && !isAttSyntax

        let resTy = if (!isValid) {
            TypeManager.GetInvalidTy()
        } else if (isNoReturn) {
            TypeManager.GetPrimitiveTy(TypeKind.TYPE_NOTHING)
        } else {
            TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT)
        }
        expr.SetTy(resTy)
        return resTy
    }

    // Module assembly is rendered before the frontend's CHIR mangling pass.
    // A raw name can also be an incremental AST key, which is not a linker symbol.
    internal func GlobalAsmLinkageName(target: Decl): String {
        let ident = target.identifier.Val()
        if (target.TestAnyAttr(Attribute.FOREIGN, Attribute.C, Attribute.NO_MANGLE)) { return ident }
        if (!target.mangledName.isEmpty() && target.mangledName != ident) { return target.mangledName }
        if (target.rawMangleName.startsWith(MANGLE_CANGJIE_PREFIX)) { return target.rawMangleName }
        let mangler = impl.ci.map({ ci => ci.mangler }) ?? BaseMangler()
        // BaseMangler normally reuses a nonempty function cache. A provisional
        // source spelling must be recomputed without changing the shared AST.
        if (target is FuncDecl && target.mangledName == ident) {
            return mangler.MangleDeclWithSubst(target, TypeSubst())
        }
        return mangler.Mangle(target)
    }

    internal func SynthesizeGlobalAsmDecl(ctx: ASTContext, decl: GlobalAsmDecl): Ty {
        let arch = (impl.ci?.globalOptions ?? OptionGlobalOptions()).target.arch
        var isValid = !decl.TestAttr(Attribute.IS_BROKEN)

        var optMask: UInt32 = 0u32
        for (opt in decl.optionEntries) {
            if (opt.name == "att_syntax") {
                optMask |= ASM_OPT_ATT_SYNTAX
            } else {
                if (let Some(d) <- impl.diag) {
                    DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_option, decl,
                        arguments: [opt.name, "globalAsm", "only 'att_syntax' is supported in 'globalAsm'"]).Emit()
                }
                isValid = false
            }
        }
        decl.optionsMask = optMask

        let opToLlvmIdx = Array<Int64>(decl.operands.size, repeat: -1)
        for (op in decl.operands) {
            if (op.kind == AsmOperandKind.CONST) {
                if (let Some(inE) <- op.inExpr) {
                    let ty = Synthesize(ctx, SynPos.EXPR_ARG, inE)
                    let _ = ReplaceIdealTy(impl.typeManager, inE, diag: impl.diag)
                    let ptrBits = if (arch == ArchType.WASM32 || arch == ArchType.ARM32) { 32 } else { 64 }
                    if (!Ty.IsTyCorrect(ty)) {
                        isValid = false
                    } else if (let Some(v) <- EvaluateAsmConstExpr(inE, ptrBits: ptrBits)) {
                        op.constEvalValue = Some(v.ToDecimalString())
                    } else {
                        if (let Some(d) <- impl.diag) {
                            DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand, inE,
                                arguments: ["globalAsm", "'const' operand must be a compile-time integer constant"]).Emit()
                        }
                        isValid = false
                    }
                }
            } else if (op.kind == AsmOperandKind.SYM) {
                if (let Some(inE) <- op.inExpr) {
                    let ty = Synthesize(ctx, SynPos.EXPR_ARG, inE)
                    let target = ResolveAsmSymTarget(inE)
                    if (!Ty.IsTyCorrect(ty) && target.isNone()) {
                        isValid = false
                    } else {
                        if ((let Some(tDecl) <- target) && (tDecl is FuncDecl ||
                            (tDecl is VarDecl && tDecl.TestAnyAttr(Attribute.GLOBAL, Attribute.STATIC)))) {
                            op.symMangledName = Some(GlobalAsmLinkageName(tDecl))
                        } else {
                            if (let Some(d) <- impl.diag) {
                                DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand, inE,
                                    arguments: ["globalAsm", "'sym' operand must refer to a function or static/global variable"]).Emit()
                            }
                            isValid = false
                        }
                    }
                }
            } else {
                if (let Some(d) <- impl.diag) {
                    DiagnoseRefactor(d, BasicDiagKindRefactor.sema_inline_asm_invalid_operand, decl,
                        arguments: ["globalAsm", "only 'const' and 'sym' operands are allowed in 'globalAsm'"]).Emit()
                }
                isValid = false
            }
        }

        let joinedBuilder = StringBuilder()
        for (i in 0..decl.templates.size) {
            if (i > 0) { joinedBuilder.append("\n") }
            joinedBuilder.append(decl.templates[i])
        }
        let (tplOk, rendered) = ValidateAndLowerTemplate(
            joinedBuilder.toString(), true, arch, decl.operands, opToLlvmIdx, impl.diag, decl, "globalAsm")
        if (!tplOk) { isValid = false }

        // On x86_64, LLVM module inline asm defaults to AT&T syntax; wrap Intel-dialect
        // globalAsm in `.intel_syntax noprefix` ... `.att_syntax` just like rustc.
        if (arch == ArchType.X86_64 && !decl.HasOption(ASM_OPT_ATT_SYNTAX)) {
            decl.loweredAsm = ".intel_syntax noprefix\n${rendered}\n.att_syntax"
        } else {
            decl.loweredAsm = rendered
        }

        let unitTy = if (isValid) { TypeManager.GetPrimitiveTy(TypeKind.TYPE_UNIT) } else { TypeManager.GetInvalidTy() }
        decl.SetTy(unitTy)
        return unitTy
    }
}
