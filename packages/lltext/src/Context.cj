package cjcj::lltext

import std.collection.*

public class LLContext <: LLObj {
    private let types: HashMap<String, LLType> = HashMap<String, LLType>()
    public let namedStructs: HashMap<String, LLType> = HashMap<String, LLType>()
    private let consts: HashMap<String, LLValue> = HashMap<String, LLValue>()
    private let strings: HashMap<String, LLMD> = HashMap<String, LLMD>()
    private let nodes: HashMap<String, LLMD> = HashMap<String, LLMD>()
    private let valueMDs: HashMap<UIntNative, ArrayList<LLMD>> = HashMap<UIntNative, ArrayList<LLMD>>()
    private let mdValues: HashMap<UIntNative, LLValue> = HashMap<UIntNative, LLValue>()
    private let attrs: HashMap<String, LLAttr> = HashMap<String, LLAttr>()
    private var structSuffix: Int64 = 0
    private var disposed: Bool = false

    public init() {
        LLHandles.ContextCreated()
    }

    public func Dispose(): Unit {
        if (disposed) {
            return
        }
        disposed = true
        LLHandles.ContextDisposed()
    }

    public func Simple(kind: Int32, text: String): LLType {
        if (let Some(t) <- types.get(text)) {
            return t
        }
        let t = LLType(this, kind, text)
        types[text] = t
        return t
    }

    public func Int(bits: UInt32): LLType {
        let t = Simple(TK_INT, "i" + bits.toString())
        t.bits = bits
        return t
    }

    public func Ptr(space: UInt32): LLType {
        let t = Simple(TK_PTR, if (space == 0) { "ptr" } else { "ptr addrspace(" + space.toString() + ")" })
        t.bits = space
        return t
    }

    public func Void(): LLType {
        return Simple(TK_VOID, "void")
    }

    private func Sequence(kind: Int32, elem: LLType, count: UInt64, open: String, close: String): LLType {
        let t = Simple(kind, open + count.toString() + " x " + elem.text + close)
        t.elem = Some(elem)
        t.count = count
        return t
    }

    public func ArrayOf(elem: LLType, count: UInt64): LLType {
        return Sequence(TK_ARRAY, elem, count, "[", "]")
    }

    public func VectorOf(elem: LLType, count: UInt64): LLType {
        return Sequence(TK_VECTOR, elem, count, "<", ">")
    }

    static func Join(parts: Array<LLType>): String {
        let sb = StringBuilder()
        for (i in 0..parts.size) {
            if (i > 0) {
                sb.append(", ")
            }
            sb.append(parts[i].text)
        }
        return sb.toString()
    }

    public func StructOf(elems: Array<LLType>, packed: Bool): LLType {
        let body = if (elems.size == 0) { "{}" } else { "{ " + Join(elems) + " }" }
        let t = Simple(TK_STRUCT, if (packed) { "<" + body + ">" } else { body })
        t.elems = elems
        t.packed = packed
        return t
    }

    public func FuncOf(ret: LLType, params: Array<LLType>, vararg: Bool): LLType {
        let dots = if (!vararg) { "" } else if (params.size == 0) { "..." } else { ", ..." }
        let t = Simple(TK_FUNC, ret.text + " (" + Join(params) + dots + ")")
        t.elem = Some(ret)
        t.elems = params
        t.vararg = vararg
        return t
    }

    public func NamedStruct(name: String): LLType {
        var unique = if (name.isEmpty()) { "anon.0" } else { name }
        while (namedStructs.contains(unique)) {
            unique = (if (name.isEmpty()) { "anon" } else { name }) + "." + structSuffix.toString()
            structSuffix++
        }
        let t = LLType(this, TK_STRUCT, "%" + LLPrinter.QuoteName(unique))
        t.name = unique
        t.isOpaque = true
        namedStructs[unique] = t
        return t
    }

    private func Intern(key: String, make: () -> LLValue): LLValue {
        if (let Some(v) <- consts.get(key)) {
            return v
        }
        let v = make()
        v.key = key
        consts[key] = v
        return v
    }

    public func ConstInt(ty: LLType, raw: UInt64, signExtend: Bool): LLValue {
        let bits = ty.bits
        let masked = if (bits >= 64) { raw } else { raw & ((1u64 << bits) - 1) }
        let neg = bits > 64 && signExtend && (raw >> 63) == 1
        return Intern("i|${ty.text}|${masked}|${neg}", {=>
            let v = LLValue(VK.CInt, ty)
            v.intBits = masked
            v.negWide = neg
            v
        })
    }

    public func ConstFp(ty: LLType, value: Float64): LLValue {
        let rounded = match (ty.kind) {
            case 1 => Float64(Float16(value))
            case 2 => Float64(Float32(value))
            case _ => value
        }
        return Intern("f|${ty.text}|${rounded.toBits()}", {=>
            let v = LLValue(VK.CFp, ty)
            v.fp = rounded
            v
        })
    }

    public func Null(ty: LLType): LLValue {
        return match (ty.kind) {
            case 8 => ConstInt(ty, 0, false)
            case 1 | 2 | 3 => ConstFp(ty, 0.0)
            case _ => Intern("0|${ty.text}", {=> LLValue(VK.CNull, ty)})
        }
    }

    public func Undef(ty: LLType): LLValue {
        return Intern("u|${ty.text}", {=> LLValue(VK.CUndef, ty)})
    }

    public func Poison(ty: LLType): LLValue {
        return Intern("p|${ty.text}", {=> LLValue(VK.CPoison, ty)})
    }

    public func ConstBytes(data: Array<UInt8>): LLValue {
        let ty = ArrayOf(Int(8), UInt64(data.size))
        var zero = true
        let sb = StringBuilder()
        sb.append("s|")
        for (b in data) {
            if (b != 0) {
                zero = false
            }
            sb.append(Rune(UInt32(b) + 0x100))
        }
        if (zero) {
            return Null(ty)
        }
        return Intern(sb.toString(), {=>
            let v = LLValue(VK.CStr, ty)
            v.bytes = data
            v
        })
    }

    public func ConstAggregate(ty: LLType, values: Array<LLValue>): LLValue {
        var allNull = true
        var allUndef = values.size > 0
        var allPoison = values.size > 0
        let sb = StringBuilder()
        sb.append("a|")
        sb.append(ty.text)
        for (v in values) {
            allNull = allNull && v.IsNull()
            allUndef = allUndef && v.kind == VK.CUndef
            allPoison = allPoison && v.kind == VK.CPoison
            sb.append("|${LLHandles.Of(v)}")
        }
        if (allNull) {
            return Intern("0|${ty.text}", {=> LLValue(VK.CNull, ty)})
        }
        if (allUndef) {
            return Undef(ty)
        }
        if (allPoison) {
            return Poison(ty)
        }
        return Intern(sb.toString(), {=>
            let v = LLValue(VK.CAgg, ty)
            for (e in values) {
                v.AddOp(e)
            }
            v
        })
    }

    private func ExprKey(op: Int32, ty: LLType, src: Option<LLType>, inbounds: Bool, ops: Array<LLValue>): String {
        let sb = StringBuilder()
        sb.append("e|${op}|${ty.text}|${src?.text ?? ""}|${inbounds}")
        for (v in ops) {
            sb.append("|${LLHandles.Of(v)}")
        }
        return sb.toString()
    }

    public func ConstExpr(op: Int32, ty: LLType, src: Option<LLType>, inbounds: Bool, ops: Array<LLValue>): LLValue {
        return Intern(ExprKey(op, ty, src, inbounds, ops), {=>
            let v = LLValue(VK.CExpr, ty)
            v.opcode = op
            v.srcTy = src
            v.inbounds = inbounds
            for (e in ops) {
                v.AddOp(e)
            }
            v
        })
    }

    public func ConstGEP(src: LLType, base: LLValue, idx: Array<LLValue>, inbounds: Bool): LLValue {
        var zero = true
        for (i in idx) {
            zero = zero && i.IsNull()
        }
        if (zero) {
            return base
        }
        let ops = ArrayList<LLValue>()
        ops.add(base)
        ops.add(all: idx)
        return ConstExpr(OP_GEP, base.ty, Some(src), inbounds, ops.toArray())
    }

    /* Folds a cast of a constant, or returns None when an instruction is needed. */
    public func FoldCast(op: Int32, v: LLValue, ty: LLType): Option<LLValue> {
        if (!v.isConstant) {
            return None
        }
        if (v.kind == VK.CPoison) {
            return Poison(ty)
        }
        if (v.kind == VK.CNull && v.ty.kind == TK_PTR && (op == 39 || op == 41)) {
            return Null(ty)
        }
        if (v.kind == VK.CInt && ty.kind == TK_INT && v.ty.bits <= 64 && ty.bits <= 64) {
            match (op) {
                case 30 | 31 => return ConstInt(ty, v.intBits, false)
                case 32 => return ConstInt(ty, UInt64(Signed(v)), true)
                case _ => ()
            }
        }
        if (v.kind == VK.CFp && (op == 37 || op == 38)) {
            return ConstFp(ty, v.fp)
        }
        if (v.kind == VK.CInt && v.ty.bits <= 64 && (op == 35 || op == 36)) {
            let fp = if (ty.kind == TK_FLOAT) {
                if (op == 35) { Float64(Float32(v.intBits)) } else { Float64(Float32(Signed(v))) }
            } else {
                if (op == 35) { Float64(v.intBits) } else { Float64(Signed(v)) }
            }
            return ConstFp(ty, fp)
        }
        return match (op) {
            case 39 | 40 | 41 | 60 => ConstExpr(op, ty, None, false, [v])
            case _ => None
        }
    }

    @OverflowWrapping
    public static func Signed(v: LLValue): Int64 {
        let bits = v.ty.bits
        if (bits >= 64) {
            return Int64(v.intBits)
        }
        let sign = 1u64 << (bits - 1)
        return Int64(v.intBits ^ sign) - Int64(sign)
    }

    @OverflowWrapping
    public func FoldBinary(op: Int32, a: LLValue, b: LLValue): Option<LLValue> {
        if (a.kind != VK.CInt || b.kind != VK.CInt || a.ty.bits > 64) {
            return None
        }
        let x = a.intBits
        let y = b.intBits
        let width = UInt64(a.ty.bits)
        let result = match (op) {
            case 8 => x + y
            case 10 => x - y
            case 12 => x * y
            case 14 => if (y == 0) { return None } else { x / y }
            case 17 => if (y == 0) { return None } else { x % y }
            case 20 => if (y >= width) { return None } else { x << y }
            case 21 => if (y >= width) { return None } else { x >> y }
            case 22 => if (y >= width) { return None } else { UInt64(Signed(a) >> y) }
            case 23 => x & y
            case 24 => x | y
            case 25 => x ^ y
            case _ => return None
        }
        return ConstInt(a.ty, result, false)
    }

    public func FoldICmp(pred: Int32, a: LLValue, b: LLValue): Option<LLValue> {
        if (a.kind != VK.CInt || b.kind != VK.CInt || a.ty.bits > 64) {
            return None
        }
        let (x, y) = (a.intBits, b.intBits)
        let (sx, sy) = (Signed(a), Signed(b))
        let r = match (pred) {
            case 32 => x == y
            case 33 => x != y
            case 34 => x > y
            case 35 => x >= y
            case 36 => x < y
            case 37 => x <= y
            case 38 => sx > sy
            case 39 => sx >= sy
            case 40 => sx < sy
            case _ => sx <= sy
        }
        return ConstInt(Int(1), if (r) { 1 } else { 0 }, false)
    }

    /*
     * Constants are uniqued by operand identity, so a constant user of the
     * replaced value is rebuilt and replaced in turn, as LLVM does.
     */
    public func ReplaceAll(from: LLValue, to: LLValue): Unit {
        while (let Some(use) <- from.firstUse) {
            let user = use.user
            if (user.isConstant && !user.isGlobal) {
                let ops = Array<LLValue>(user.ops.size, {i =>
                    let v = user.Op(i)
                    if (refEq(v, from)) { to } else { v }
                })
                let rebuilt = if (user.kind == VK.CAgg) {
                    ConstAggregate(user.ty, ops)
                } else {
                    ConstExpr(user.opcode, user.ty, user.srcTy, user.inbounds, ops)
                }
                ReplaceAll(user, rebuilt)
                consts.remove(user.key)
                user.DropOps()
            } else {
                use.Set(Some(to))
            }
        }
        if (from.handle != 0 && let Some(list) <- valueMDs.get(from.handle)) {
            valueMDs.remove(from.handle)
            let toId = LLHandles.Of(to)
            let dest = valueMDs.get(toId) ?? ArrayList<LLMD>()
            for (m in list) {
                m.value = Some(to)
                dest.add(m)
            }
            valueMDs[toId] = dest
        }
    }

    public func RemoveDeadConstantUsers(v: LLValue): Unit {
        var cur = v.firstUse
        while (let Some(use) <- cur) {
            let user = use.user
            if (user.isConstant && !user.isGlobal) {
                RemoveDeadConstantUsers(user)
                if (user.firstUse.isNone()) {
                    consts.remove(user.key)
                    user.DropOps()
                    cur = v.firstUse
                    continue
                }
            }
            cur = use.next
        }
    }

    public func MDString(text: String): LLMD {
        if (let Some(m) <- strings.get(text)) {
            return m
        }
        let m = LLMD(0)
        m.str = text
        strings[text] = m
        return m
    }

    public func MDNode(ops: Array<Option<LLMD>>): LLMD {
        let sb = StringBuilder()
        for (op in ops) {
            sb.append(match (op) {
                case Some(m) => "${LLHandles.Of(m)}|"
                case None => "0|"
            })
        }
        let key = sb.toString()
        if (let Some(m) <- nodes.get(key)) {
            return m
        }
        let m = LLMD(1)
        m.ops = ops
        nodes[key] = m
        return m
    }

    public func ValueMD(v: LLValue): LLMD {
        if (v.kind == VK.MdVal) {
            return v.md.getOrThrow()
        }
        let id = LLHandles.Of(v)
        if (let Some(list) <- valueMDs.get(id)) {
            if (!list.isEmpty()) {
                return list[0]
            }
        }
        let m = LLMD(2)
        m.value = Some(v)
        let list = ArrayList<LLMD>()
        list.add(m)
        valueMDs[id] = list
        return m
    }

    public func MDValue(m: LLMD): LLValue {
        let id = LLHandles.Of(m)
        if (let Some(v) <- mdValues.get(id)) {
            return v
        }
        let v = LLValue(VK.MdVal, Simple(TK_METADATA, "metadata"))
        v.md = Some(m)
        mdValues[id] = v
        return v
    }

    // A named or attached operand must be a node, never a bare value or MDString.
    public func NodeOf(v: LLValue): LLMD {
        let m = ValueMD(v)
        return if (m.kind == 0 || m.kind == 2) { MDNode([Some(m)]) } else { m }
    }

    // Specialized nodes are uniqued by their complete field list.
    public func DINode(tag: String, isDistinct: Bool, fields: Array<LLField>): LLMD {
        let sb = StringBuilder()
        // The prefix separates these keys from MDNode tuples. Names and raw
        // text can themselves contain delimiters or look like node handles.
        sb.append("DI${tag.size}:${tag}")
        for (f in fields) {
            sb.append("${f.key.size}:${f.key}")
            if (let Some(m) <- f.md) {
                sb.append("M${LLHandles.Of(m)}|")
            } else {
                sb.append("T${f.text.size}:${f.text}")
            }
        }
        let key = sb.toString()
        if (!isDistinct && let Some(m) <- nodes.get(key)) {
            return m
        }
        let m = LLMD(3)
        m.tag = tag
        m.isDistinct = isDistinct
        m.fields = ArrayList<LLField>(fields)
        if (!isDistinct) {
            nodes[key] = m
        }
        return m
    }

    public func EnumAttr(kindId: UInt32, value: UInt64, ty: Option<LLType>): LLAttr {
        let key = "e|${kindId}|${value}|${ty?.text ?? ""}"
        if (let Some(a) <- attrs.get(key)) {
            return a
        }
        let a = LLAttr()
        a.kindId = kindId
        a.key = LLNames.Name(kindId)
        a.intValue = value
        a.typeValue = ty
        attrs[key] = a
        return a
    }

    public func StringAttr(name: String, value: String): LLAttr {
        let key = "s|${name.size}|${name}|${value}"
        if (let Some(a) <- attrs.get(key)) {
            return a
        }
        let a = LLAttr()
        a.isString = true
        a.key = name
        a.strValue = value
        attrs[key] = a
        return a
    }
}
