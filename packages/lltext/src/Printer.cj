package cjcj::lltext

import std.collection.*

private const HEX: String = "0123456789ABCDEF"

public class LLPrinter {
    private let body: StringBuilder = StringBuilder()
    private let mdQueue: ArrayList<LLMD> = ArrayList<LLMD>()
    private let structs: ArrayList<LLType> = ArrayList<LLType>()
    private let seenStructs: HashSet<String> = HashSet<String>()
    private let seenTypes: HashSet<String> = HashSet<String>()

    private LLPrinter(private let mod: LLModule) {}

    public static func Print(mod: LLModule): String {
        return LLPrinter(mod).Run()
    }

    static func AppendHex(sb: StringBuilder, value: UInt64, digits: Int64): Unit {
        for (i in digits..0 : -1) {
            let nibble = Int64((value >> UInt64((i - 1) * 4)) & 15)
            sb.append(HEX[nibble..nibble + 1])
        }
    }

    public static func Escape(bytes: Array<UInt8>): String {
        var clean = true
        for (b in bytes) {
            if (b < 32 || b > 126 || b == b'"' || b == b'\\') {
                clean = false
                break
            }
        }
        if (clean) {
            return String.fromUtf8(bytes)
        }
        let sb = StringBuilder()
        for (b in bytes) {
            if (b < 32 || b > 126 || b == b'"' || b == b'\\') {
                sb.append("\\")
                AppendHex(sb, UInt64(b), 2)
            } else {
                sb.append(Rune(UInt32(b)))
            }
        }
        return sb.toString()
    }

    static func QuoteName(name: String): String {
        var plain = name.size > 0 && !(name[0] >= b'0' && name[0] <= b'9')
        for (b in name) {
            let ok = (b >= b'a' && b <= b'z') || (b >= b'A' && b <= b'Z') || (b >= b'0' && b <= b'9') || b == b'-' ||
                b == b'$' || b == b'.' || b == b'_'
            if (!ok) {
                plain = false
                break
            }
        }
        return if (plain) { name } else { "\"" + Escape(name.toArray()) + "\"" }
    }

    // Every type reference goes through here so the named structs it reaches are defined.
    private func T(t: LLType): String {
        Visit(t)
        return t.text
    }

    private func Visit(t: LLType): Unit {
        match (t.kind) {
            case 9 | 10 | 11 | 13 => ()
            case _ => return
        }
        if (!t.name.isEmpty()) {
            if (seenStructs.add(t.name)) {
                structs.add(t)
                for (e in t.elems) {
                    Visit(e)
                }
            }
            return
        }
        if (!seenTypes.add(t.text)) {
            return
        }
        if (let Some(e) <- t.elem) {
            Visit(e)
        }
        for (e in t.elems) {
            Visit(e)
        }
    }

    private static func FpText(ty: LLType, value: Float64): String {
        let sb = StringBuilder()
        if (ty.kind == TK_HALF) {
            sb.append("0xH")
            AppendHex(sb, UInt64(Float16(value).toBits()), 4)
        } else {
            sb.append("0x")
            AppendHex(sb, value.toBits(), 16)
        }
        return sb.toString()
    }

    private static func CastName(op: Int32): String {
        return match (op) {
            case 30 => "trunc"
            case 31 => "zext"
            case 32 => "sext"
            case 33 => "fptoui"
            case 34 => "fptosi"
            case 35 => "uitofp"
            case 36 => "sitofp"
            case 37 => "fptrunc"
            case 38 => "fpext"
            case 39 => "ptrtoint"
            case 40 => "inttoptr"
            case 41 => "bitcast"
            case _ => "addrspacecast"
        }
    }

    private static func BinaryName(op: Int32): String {
        return ["add", "fadd", "sub", "fsub", "mul", "fmul", "udiv", "sdiv", "fdiv", "urem", "srem", "frem", "shl",
            "lshr", "ashr", "and", "or", "xor"][Int64(op) - 8]
    }

    private func TypedList(values: ArrayList<LLUse>): String {
        let sb = StringBuilder()
        for (i in 0..values.size) {
            if (i > 0) {
                sb.append(", ")
            }
            sb.append(TV(values[i].value.getOrThrow()))
        }
        return sb.toString()
    }

    // The operand text without its type.
    private func V(v: LLValue): String {
        return match (v.kind) {
            case Inst | Arg | Block =>
                "%" + (if (v.name.isEmpty()) { v.num.toString() } else { QuoteName(v.name) })
            case Func | GVar => "@" + QuoteName(v.name)
            case CInt =>
                if (v.ty.bits == 1) {
                    if (v.intBits == 0) { "false" } else { "true" }
                } else if (v.ty.bits > 64 && !v.negWide) {
                    v.intBits.toString()
                } else {
                    LLContext.Signed(v).toString()
                }
            case CFp => FpText(v.ty, v.fp)
            case CNull =>
                match (v.ty.kind) {
                    case 12 => "null"
                    case 16 => "none"
                    case _ => "zeroinitializer"
                }
            case CUndef => "undef"
            case CPoison => "poison"
            case CStr => "c\"" + Escape(v.bytes) + "\""
            case CAgg =>
                match (v.ty.kind) {
                    case 11 => "[" + TypedList(v.ops) + "]"
                    case 13 => "<" + TypedList(v.ops) + ">"
                    case _ => if (v.ty.packed) {
                        "<{ " + TypedList(v.ops) + " }>"
                    } else {
                        "{ " + TypedList(v.ops) + " }"
                    }
                }
            case CExpr =>
                if (v.opcode == OP_GEP) {
                    "getelementptr " + (if (v.inbounds) { "inbounds " } else { "" }) + "(" + T(v.srcTy.getOrThrow()) +
                        ", " + TypedList(v.ops) + ")"
                } else {
                    CastName(v.opcode) + " (" + TV(v.Op(0)) + " to " + T(v.ty) + ")"
                }
            case MdVal => M(v.md.getOrThrow())
            case Asm => v.text
        }
    }

    private func TV(v: LLValue): String {
        return T(v.ty) + " " + V(v)
    }

    private func M(m: LLMD): String {
        match (m.kind) {
            case 0 => return "!\"" + Escape(m.str.toArray()) + "\""
            case 2 => return TV(m.value.getOrThrow())
            case _ => ()
        }
        if (m.tag == "DIExpression") {
            return MDBody(m)
        }
        if (m.slot < 0) {
            m.slot = mdQueue.size
            mdQueue.add(m)
        }
        return "!" + m.slot.toString()
    }

    private func MDBody(m: LLMD): String {
        let sb = StringBuilder()
        if (m.isDistinct) {
            sb.append("distinct ")
        }
        if (m.kind == 1) {
            sb.append("!{")
            for (i in 0..m.ops.size) {
                if (i > 0) {
                    sb.append(", ")
                }
                let text = match (m.ops[i]) {
                    case Some(op) => M(op)
                    case None => "null"
                }
                sb.append(text)
            }
            sb.append("}")
            return sb.toString()
        }
        sb.append("!" + m.tag + "(")
        var first = true
        for (f in m.fields) {
            if (!first) {
                sb.append(", ")
            }
            first = false
            if (!f.key.isEmpty()) {
                sb.append(f.key + ": ")
            }
            let text = match (f.md) {
                case Some(md) => M(md)
                case None => f.text
            }
            sb.append(text)
        }
        sb.append(")")
        return sb.toString()
    }

    private static func ModRef(bits: UInt64): String {
        return ["none", "read", "write", "readwrite"][Int64(bits & 3)]
    }

    // MemoryEffects packs two ModRef bits per location, starting with argmem.
    private static func MemoryText(value: UInt64): String {
        let other = (value >> 6) & 3
        let sb = StringBuilder()
        sb.append("memory(" + ModRef(other))
        let names = ["argmem", "inaccessiblemem", "errnomem"]
        for (i in 0..3) {
            let bits = (value >> UInt64(i * 2)) & 3
            if (bits != other) {
                sb.append(", " + names[i] + ": " + ModRef(bits))
            }
        }
        sb.append(")")
        return sb.toString()
    }

    private func Attr(a: LLAttr): String {
        if (a.isString) {
            let key = "\"" + Escape(a.key.toArray()) + "\""
            return if (a.strValue.isEmpty()) { key } else { key + "=\"" + Escape(a.strValue.toArray()) + "\"" }
        }
        if (let Some(t) <- a.typeValue) {
            return a.key + "(" + T(t) + ")"
        }
        return match (a.key) {
            case "align" => "align " + a.intValue.toString()
            case "alignstack" | "dereferenceable" | "dereferenceable_or_null" => a.key + "(" + a.intValue.toString() + ")"
            case "allocsize" =>
                let elem = (a.intValue >> 32) & 0xFFFFFFFFu64
                let num = a.intValue & 0xFFFFFFFFu64
                if (num == 0xFFFFFFFFu64) { "allocsize(${elem})" } else { "allocsize(${elem}, ${num})" }
            case "memory" => MemoryText(a.intValue)
            case "captures" => if (a.intValue == 0) { "captures(none)" } else {
                throw UnsupportedException("lltext: captures(${a.intValue})")
            }
            case _ => a.key
        }
    }

    private func Attrs(list: ArrayList<LLAttr>): String {
        let sb = StringBuilder()
        for (a in list) {
            sb.append(" ")
            sb.append(Attr(a))
        }
        return sb.toString()
    }

    private static func Linkage(l: Int32): String {
        return match (l) {
            case 0 => ""
            case 1 => "available_externally "
            case 2 => "linkonce "
            case 3 => "linkonce_odr "
            case 5 => "weak "
            case 6 => "weak_odr "
            case 7 => "appending "
            case 8 => "internal "
            case 9 => "private "
            case 12 => "extern_weak "
            case 14 => "common "
            case _ => throw UnsupportedException("lltext: linkage ${l}")
        }
    }

    private static func Visibility(g: LLGlobal): String {
        return match (g.visibility) {
            case 1 => "hidden "
            case 2 => "protected "
            case _ => ""
        }
    }

    private static func DllStorage(g: LLGlobal): String {
        return match (g.dllStorage) {
            case 1 => "dllimport "
            case 2 => "dllexport "
            case _ => ""
        }
    }

    private static func Unnamed(g: LLGlobal): String {
        return match (g.unnamedAddr) {
            case 1 => "local_unnamed_addr "
            case 2 => "unnamed_addr "
            case _ => ""
        }
    }

    private static func ComdatText(g: LLGlobal): String {
        if (g.comdat.isEmpty()) {
            return ""
        }
        return if (g.comdat == g.name) { " comdat" } else { " comdat($" + QuoteName(g.comdat) + ")" }
    }

    private func Attachments(sep: String, mds: LLMDAttach): Unit {
        for ((kind, m) in mds.items) {
            body.append(sep + "!" + EscapeMDName(LLNames.Name(kind)) + " " + M(m))
        }
    }

    private func GVar(g: LLGlobal): Unit {
        let linkage = if (g.isDecl && g.linkage == 0) { "external " } else { Linkage(g.linkage) }
        body.append(V(g) + " = " + linkage + Visibility(g) + DllStorage(g))
        match (g.threadLocal) {
            case 0 => ()
            case 1 => body.append("thread_local ")
            case 2 => body.append("thread_local(localdynamic) ")
            case 3 => body.append("thread_local(initialexec) ")
            case _ => body.append("thread_local(localexec) ")
        }
        body.append(Unnamed(g))
        body.append(if (g.isConst) { "constant " } else { "global " })
        body.append(T(g.valueTy))
        if (!g.isDecl) {
            body.append(" " + V(g.Op(0)))
        }
        if (!g.section.isEmpty()) {
            body.append(", section \"" + Escape(g.section.toArray()) + "\"")
        }
        if (!g.comdat.isEmpty()) {
            body.append("," + ComdatText(g))
        }
        if (g.align != 0) {
            body.append(", align " + g.align.toString())
        }
        Attachments(", ", g.mds)
        body.append(Attrs(g.attrs.At(0xFFFFFFFF)))
        body.append("\n")
    }

    private func Function(f: LLGlobal): Unit {
        body.append(if (f.isDecl) { "declare" } else { "define" })
        if (f.isDecl) {
            Attachments(" ", f.mds)
        }
        body.append(" " + Linkage(f.linkage) + Visibility(f) + DllStorage(f))
        if (f.cc != 0) {
            body.append("cc " + f.cc.toString() + " ")
        }
        for (a in f.attrs.At(0)) {
            body.append(Attr(a) + " ")
        }
        body.append(T(f.valueTy.elem.getOrThrow()) + " " + V(f) + "(")
        var num = 0
        for (i in 0..f.args.size) {
            if (i > 0) {
                body.append(", ")
            }
            let arg = f.args[i]
            body.append(T(arg.ty) + Attrs(f.attrs.At(UInt32(i + 1))))
            if (!f.isDecl) {
                if (arg.name.isEmpty()) {
                    arg.num = num
                    num++
                }
                body.append(" " + V(arg))
            }
        }
        if (f.valueTy.vararg) {
            body.append(if (f.args.size > 0) { ", ..." } else { "..." })
        }
        body.append(") " + Unnamed(f))
        body.append(Attrs(f.attrs.At(0xFFFFFFFF)))
        if (!f.section.isEmpty()) {
            body.append(" section \"" + Escape(f.section.toArray()) + "\"")
        }
        body.append(ComdatText(f))
        if (f.align != 0) {
            body.append(" align " + f.align.toString())
        }
        if (!f.gc.isEmpty()) {
            body.append(" gc \"" + Escape(f.gc.toArray()) + "\"")
        }
        if (let Some(p) <- f.personality.value) {
            body.append(" personality " + TV(p))
        }
        if (f.isDecl) {
            body.append("\n")
            return
        }
        if (let Some(sp) <- f.subprogram) {
            body.append(" !dbg " + M(sp))
        }
        Attachments(" ", f.mds)
        body.append(" {\n")
        let blocks = f.blocks.ToArray()
        for (b in blocks) {
            if (b.name.isEmpty()) {
                b.num = num
                num++
            }
            for (i in (b as LLBlock).getOrThrow().insts.ToArray()) {
                if (i.name.isEmpty() && i.ty.kind != TK_VOID) {
                    i.num = num
                    num++
                }
            }
        }
        for (b in blocks) {
            body.append((if (b.name.isEmpty()) { b.num.toString() } else { QuoteName(b.name) }) + ":\n")
            var cur = (b as LLBlock).getOrThrow().insts.first
            while (let Some(v) <- cur) {
                Instruction((v as LLInst).getOrThrow())
                cur = v.next
            }
        }
        body.append("}\n")
    }

    private static func Ordering(o: UInt32): String {
        return match (o) {
            case 1 => "unordered"
            case 2 => "monotonic"
            case 4 => "acquire"
            case 5 => "release"
            case 6 => "acq_rel"
            case _ => "seq_cst"
        }
    }

    private static func Predicate(p: Int32): String {
        if (p < 32) {
            return ["false", "oeq", "ogt", "oge", "olt", "ole", "one", "ord", "uno", "ueq", "ugt", "uge", "ult", "ule",
                "une", "true"][Int64(p)]
        }
        return ["eq", "ne", "ugt", "uge", "ult", "ule", "sgt", "sge", "slt", "sle"][Int64(p) - 32]
    }

    private static func RmwName(op: Int32): String {
        return ["xchg", "add", "sub", "and", "nand", "or", "xor", "max", "min", "umax", "umin", "fadd", "fsub"][Int64(op)]
    }

    private func CallText(i: LLInst): String {
        let sb = StringBuilder()
        if (i.opcode == OP_CALL) {
            sb.append(["", "tail ", "musttail ", "notail "][Int64(i.tail)] + "call ")
            if (i.fast) {
                sb.append("fast ")
            }
        } else {
            sb.append("invoke ")
        }
        if (i.cc != 0) {
            sb.append("cc " + i.cc.toString() + " ")
        }
        for (a in i.attrs.At(0)) {
            sb.append(Attr(a) + " ")
        }
        let fnTy = i.fnTy.getOrThrow()
        sb.append(if (fnTy.vararg) { T(fnTy) } else { T(fnTy.elem.getOrThrow()) })
        sb.append(" " + V(i.callee) + "(")
        for (n in 0..i.argCount) {
            if (n > 0) {
                sb.append(", ")
            }
            let arg = i.Op(n)
            sb.append(T(arg.ty) + Attrs(i.attrs.At(UInt32(n + 1))) + " " + V(arg))
        }
        sb.append(")" + Attrs(i.attrs.At(0xFFFFFFFF)))
        if (i.opcode == OP_INVOKE) {
            sb.append(" to " + TV(i.Op(i.ops.size - 3)) + " unwind " + TV(i.Op(i.ops.size - 2)))
        }
        return sb.toString()
    }

    private static func AlignText(a: UInt32): String {
        return if (a == 0) { "" } else { ", align " + a.toString() }
    }

    // Atomic accesses must spell out their ordering and alignment.
    private func AccessTail(i: LLInst, ty: LLType): String {
        if (i.ordering == 0) {
            return AlignText(i.align)
        }
        let align = if (i.align != 0) { i.align } else { UInt32(mod.layout.StoreSize(ty)) }
        return Scope(i) + " " + Ordering(i.ordering) + AlignText(align)
    }

    private static func Scope(i: LLInst): String {
        return if (i.singleThread) { " syncscope(\"singlethread\")" } else { "" }
    }

    private func PadArgs(i: LLInst): String {
        let sb = StringBuilder()
        for (n in 1..i.ops.size) {
            if (n > 1) {
                sb.append(", ")
            }
            sb.append(TV(i.Op(n)))
        }
        return "within " + V(i.Op(0)) + " [" + sb.toString() + "]"
    }

    private func SwitchText(i: LLInst): String {
        let sb = StringBuilder()
        sb.append("switch " + TV(i.Op(0)) + ", " + TV(i.Op(1)) + " [\n")
        var n = 2
        while (n < i.ops.size) {
            sb.append("    " + TV(i.Op(n)) + ", " + TV(i.Op(n + 1)) + "\n")
            n += 2
        }
        sb.append("  ]")
        return sb.toString()
    }

    private func PhiText(i: LLInst): String {
        let sb = StringBuilder()
        sb.append("phi " + T(i.ty) + " ")
        for (n in 0..i.ops.size) {
            if (n > 0) {
                sb.append(", ")
            }
            sb.append("[ " + V(i.Op(n)) + ", " + V(i.phiBlocks[n]) + " ]")
        }
        return sb.toString()
    }

    private func LandingPadText(i: LLInst): String {
        let sb = StringBuilder()
        sb.append("landingpad " + T(i.ty))
        if (i.cleanup) {
            sb.append(" cleanup")
        }
        for (n in 0..i.ops.size) {
            let clause = i.Op(n)
            sb.append((if (clause.ty.kind == TK_ARRAY) { " filter " } else { " catch " }) + TV(clause))
        }
        return sb.toString()
    }

    private func CatchSwitchText(i: LLInst): String {
        let sb = StringBuilder()
        sb.append("catchswitch within " + V(i.Op(0)) + " [")
        let start = if (i.cleanup) { 2 } else { 1 }
        for (n in start..i.ops.size) {
            if (n > start) {
                sb.append(", ")
            }
            sb.append(TV(i.Op(n)))
        }
        sb.append("] unwind " + (if (i.cleanup) { TV(i.Op(1)) } else { "to caller" }))
        return sb.toString()
    }

    private func InstText(i: LLInst): String {
        let op = i.opcode
        let fast = if (i.fast) { "fast " } else { "" }
        let vol = (if (i.ordering != 0) { "atomic " } else { "" }) + (if (i.volatile) { "volatile " } else { "" })
        if (op >= 8 && op <= 25) {
            return BinaryName(op) + " " + fast + TV(i.Op(0)) + ", " + V(i.Op(1))
        }
        if ((op >= 30 && op <= 41) || op == 60) {
            return CastName(op) + " " + TV(i.Op(0)) + " to " + T(i.ty)
        }
        return match (op) {
            case 1 => if (i.ops.size == 0) { "ret void" } else { "ret " + TV(i.Op(0)) }
            case 70 => "br " + TV(i.Op(0))
            case 2 => "br " + TV(i.Op(0)) + ", " + TV(i.Op(2)) + ", " + TV(i.Op(1))
            case 3 => SwitchText(i)
            case 7 => "unreachable"
            case 26 =>
                "alloca " + T(i.srcTy.getOrThrow()) + (if (i.ops.size > 0) { ", " + TV(i.Op(0)) } else { "" }) +
                    AlignText(i.align)
            case 27 => "load " + vol + T(i.ty) + ", " + TV(i.Op(0)) + AccessTail(i, i.ty)
            case 28 => "store " + vol + TV(i.Op(0)) + ", " + TV(i.Op(1)) + AccessTail(i, i.Op(0).ty)
            case 29 =>
                "getelementptr " + (if (i.inbounds) { "inbounds " } else { "" }) + (if (i.nuw) { "nuw " } else { "" }) +
                    T(i.srcTy.getOrThrow()) + ", " + TypedList(i.ops)
            case 42 => "icmp " + Predicate(i.pred) + " " + TV(i.Op(0)) + ", " + V(i.Op(1))
            case 43 => "fcmp " + fast + Predicate(i.pred) + " " + TV(i.Op(0)) + ", " + V(i.Op(1))
            case 44 => PhiText(i)
            case 45 | 5 => CallText(i)
            case 46 => "select " + TypedList(i.ops)
            case 51 => "insertelement " + TypedList(i.ops)
            case 52 => "shufflevector " + TypedList(i.ops)
            case 53 => "extractvalue " + TV(i.Op(0)) + ", " + i.index.toString()
            case 54 => "insertvalue " + TV(i.Op(0)) + ", " + TV(i.Op(1)) + ", " + i.index.toString()
            case 55 => "fence" + Scope(i) + " " + Ordering(i.ordering)
            case 56 =>
                "cmpxchg " + (if (i.weak) { "weak " } else { "" }) + (if (i.volatile) { "volatile " } else { "" }) +
                    TypedList(i.ops) + Scope(i) + " " + Ordering(i.ordering) + " " +
                    Ordering(i.failOrdering) + AlignText(i.align)
            case 57 =>
                "atomicrmw " + (if (i.volatile) { "volatile " } else { "" }) + RmwName(i.pred) + " " +
                    TypedList(i.ops) + Scope(i) + " " + Ordering(i.ordering) + AlignText(i.align)
            case 58 => "resume " + TV(i.Op(0))
            case 59 => LandingPadText(i)
            case 61 =>
                "cleanupret from " + V(i.Op(0)) + " unwind " + (if (i.ops.size > 1) { TV(i.Op(1)) } else { "to caller" })
            case 62 => "catchret from " + V(i.Op(0)) + " to " + TV(i.Op(1))
            case 63 => "catchpad " + PadArgs(i)
            case 64 => "cleanuppad " + PadArgs(i)
            case 65 => CatchSwitchText(i)
            case 66 => "fneg " + fast + TV(i.Op(0))
            case _ => throw UnsupportedException("lltext: opcode ${op}")
        }
    }

    private func Instruction(i: LLInst): Unit {
        body.append("  ")
        if (i.ty.kind != TK_VOID) {
            body.append(V(i) + " = ")
        }
        body.append(InstText(i))
        if (let Some(d) <- i.dbg) {
            body.append(", !dbg " + M(d))
        }
        Attachments(", ", i.mds)
        body.append("\n")
    }

    // LLVM reads `!0` as a node number, so a leading digit is escaped too.
    internal static func EscapeMDName(name: String): String {
        var clean = name.isEmpty() || name[0] < b'0' || name[0] > b'9'
        for (b in name) {
            let ok = (b >= b'a' && b <= b'z') || (b >= b'A' && b <= b'Z') || (b >= b'0' && b <= b'9') ||
                b == b'-' || b == b'$' || b == b'.' || b == b'_'
            if (!ok) {
                clean = false
                break
            }
        }
        if (clean) { return name }
        let sb = StringBuilder()
        for (i in 0..name.size) {
            let b = name[i]
            let ok = (b >= b'a' && b <= b'z') || (b >= b'A' && b <= b'Z') || (i > 0 && b >= b'0' && b <= b'9') ||
                b == b'-' || b == b'$' || b == b'.' || b == b'_'
            if (ok) {
                sb.append(Rune(UInt32(b)))
            } else {
                sb.append("\\")
                AppendHex(sb, UInt64(b), 2)
            }
        }
        return sb.toString()
    }

    private func NameAnonymousGlobals(): Unit {
        let all = ArrayList<LLValue>(mod.globals.ToArray())
        all.add(all: mod.functions.ToArray())
        let used = HashSet<String>()
        for (g in all) {
            if (!g.name.isEmpty()) { used.add(g.name) }
        }
        var unnamed = 0
        for (g in all) {
            if (g.name.isEmpty()) {
                var candidate = ".lltext.unnamed." + unnamed.toString()
                while (used.contains(candidate)) {
                    unnamed++
                    candidate = ".lltext.unnamed." + unnamed.toString()
                }
                mod.Rename((g as LLGlobal).getOrThrow(), candidate)
                used.add(candidate)
                unnamed++
            }
        }
    }

    private func Run(): String {
        NameAnonymousGlobals()
        try {
            for (g in mod.globals.ToArray()) {
                GVar((g as LLGlobal).getOrThrow())
            }
            for (f in mod.functions.ToArray()) {
                Function((f as LLGlobal).getOrThrow())
            }
            for (n in mod.named) {
                body.append("!" + EscapeMDName(n.name) + " = !{")
                for (i in 0..n.ops.size) {
                    if (i > 0) {
                        body.append(", ")
                    }
                    body.append(M(n.ops[i]))
                }
                body.append("}\n")
            }
            // Printing a node may enqueue more nodes.
            var next = 0
            while (next < mdQueue.size) {
                let m = mdQueue[next]
                body.append("!" + next.toString() + " = " + MDBody(m) + "\n")
                next++
            }
        } finally {
            for (m in mdQueue) {
                m.slot = -1
            }
        }
        let head = StringBuilder()
        head.append("source_filename = \"" + Escape(mod.sourceName.toArray()) + "\"\n")
        if (!mod.layoutText.isEmpty()) {
            head.append("target datalayout = \"" + mod.layoutText + "\"\n")
        }
        if (!mod.triple.isEmpty()) {
            head.append("target triple = \"" + mod.triple + "\"\n")
        }
        // Each module asm directive supplies its own trailing newline.
        let lines = mod.inlineAsm.split("\n", removeEmpty: false)
        for (i in 0..lines.size) {
            let line = lines[i]
            if (i == lines.size - 1 && line.isEmpty()) { break }
            head.append("module asm \"" + Escape(line.toArray()) + "\"\n")
        }
        for (t in structs) {
            let inner = if (t.elems.size == 0) { "{}" } else { "{ " + LLContext.Join(t.elems) + " }" }
            let text = if (t.isOpaque) { "opaque" } else if (t.packed) { "<" + inner + ">" } else { inner }
            head.append(t.text + " = type " + text + "\n")
        }
        for ((name, sel) in mod.comdats) {
            let kind = match (sel) {
                case 1 => "exactmatch"
                case 2 => "largest"
                case 3 => "nodeduplicate"
                case 4 => "samesize"
                case _ => "any"
            }
            head.append("$" + QuoteName(name) + " = comdat " + kind + "\n")
        }
        head.append(body.toString())
        return head.toString()
    }
}
