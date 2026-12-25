package cjcj::lltext

import std.collection.*

public const TK_VOID: Int32 = 0
public const TK_HALF: Int32 = 1
public const TK_FLOAT: Int32 = 2
public const TK_DOUBLE: Int32 = 3
public const TK_LABEL: Int32 = 7
public const TK_INT: Int32 = 8
public const TK_FUNC: Int32 = 9
public const TK_STRUCT: Int32 = 10
public const TK_ARRAY: Int32 = 11
public const TK_PTR: Int32 = 12
public const TK_VECTOR: Int32 = 13
public const TK_METADATA: Int32 = 14
public const TK_TOKEN: Int32 = 16

public class LLType <: LLObj {
    public var bits: UInt32 = 0 // integer width, or pointer address space
    public var count: UInt64 = 0
    public var elems: Array<LLType> = Array<LLType>()
    public var elem: Option<LLType> = None
    public var name: String = ""
    public var packed: Bool = false
    public var isOpaque: Bool = false
    public var vararg: Bool = false

    public LLType(public let ctx: LLContext, public let kind: Int32, public let text: String) {}

    public func IsAggregate(): Bool {
        return kind == TK_STRUCT || kind == TK_ARRAY
    }
}

public enum VK <: Equatable<VK> {
    | Inst | Arg | Block | Func | GVar | CInt | CFp | CNull | CUndef | CPoison | CAgg | CStr | CExpr | MdVal | Asm

    public operator func ==(that: VK): Bool {
        return Tag() == that.Tag()
    }

    public operator func !=(that: VK): Bool {
        return Tag() != that.Tag()
    }

    func Tag(): Int64 {
        match (this) {
            case Inst => 0
            case Arg => 1
            case Block => 2
            case Func => 3
            case GVar => 4
            case CInt => 5
            case CFp => 6
            case CNull => 7
            case CUndef => 8
            case CPoison => 9
            case CAgg => 10
            case CStr => 11
            case CExpr => 12
            case MdVal => 13
            case Asm => 14
        }
    }
}

public class LLUse <: LLObj {
    public var value: Option<LLValue> = None
    public var next: Option<LLUse> = None
    var prev: Option<LLUse> = None

    public LLUse(public let user: LLValue) {}

    public func Set(v: Option<LLValue>): Unit {
        if (let Some(old) <- value) {
            if (let Some(p) <- prev) {
                p.next = next
            } else {
                old.firstUse = next
            }
            if (let Some(n) <- next) {
                n.prev = prev
            }
        }
        value = v
        prev = None
        next = None
        if (let Some(target) <- v) {
            next = target.firstUse
            if (let Some(n) <- next) {
                n.prev = Some(this)
            }
            target.firstUse = Some(this)
        }
    }
}

public open class LLValue <: LLObj {
    public var name: String = ""
    public var ops: ArrayList<LLUse> = ArrayList<LLUse>(0)
    public var firstUse: Option<LLUse> = None
    // Intrusive list links for instructions, blocks and module globals.
    public var prev: Option<LLValue> = None
    public var next: Option<LLValue> = None
    public var num: Int64 = -1
    // Constant payloads.
    public var intBits: UInt64 = 0
    public var negWide: Bool = false
    public var fp: Float64 = 0.0
    public var bytes: Array<UInt8> = Array<UInt8>()
    public var opcode: Int32 = 0
    public var srcTy: Option<LLType> = None
    public var inbounds: Bool = false
    public var nuw: Bool = false
    public var md: Option<LLMD> = None
    public var text: String = ""
    var key: String = ""

    public LLValue(public let kind: VK, public var ty: LLType) {}

    public func Op(i: Int64): LLValue {
        return ops[i].value.getOrThrow()
    }

    public func AddOp(v: LLValue): Unit {
        let use = LLUse(this)
        ops.add(use)
        use.Set(Some(v))
    }

    public func DropOps(): Unit {
        for (use in ops) {
            use.Set(None)
        }
        ops.clear()
    }

    public prop isConstant: Bool {
        get() {
            let tag = kind.Tag()
            tag >= 3 && tag <= 12
        }
    }

    public prop isGlobal: Bool {
        get() {
            kind == VK.Func || kind == VK.GVar
        }
    }

    public func IsNull(): Bool {
        return kind == VK.CNull || (kind == VK.CInt && intBits == 0 && !negWide) ||
            (kind == VK.CFp && fp.toBits() == 0)
    }
}

public class LLList {
    public var first: Option<LLValue> = None
    public var last: Option<LLValue> = None
    public var size: Int64 = 0

    public func InsertBefore(v: LLValue, pos: Option<LLValue>): Unit {
        match (pos) {
            case Some(p) =>
                v.prev = p.prev
                v.next = Some(p)
                if (let Some(q) <- p.prev) {
                    q.next = Some(v)
                } else {
                    first = Some(v)
                }
                p.prev = Some(v)
            case None =>
                v.prev = last
                v.next = None
                if (let Some(q) <- last) {
                    q.next = Some(v)
                } else {
                    first = Some(v)
                }
                last = Some(v)
        }
        size++
    }

    public func Remove(v: LLValue): Unit {
        if (let Some(p) <- v.prev) {
            p.next = v.next
        } else {
            first = v.next
        }
        if (let Some(n) <- v.next) {
            n.prev = v.prev
        } else {
            last = v.prev
        }
        v.prev = None
        v.next = None
        size--
    }

    public func ToArray(): Array<LLValue> {
        let out = ArrayList<LLValue>()
        var cur = first
        while (let Some(v) <- cur) {
            out.add(v)
            cur = v.next
        }
        return out.toArray()
    }
}

public class LLSymtab {
    let map: HashMap<String, LLValue> = HashMap<String, LLValue>()
    private var unique: Int64 = 0

    public LLSymtab(let separator: String) {}

    public func Get(name: String): Option<LLValue> {
        return map.get(name)
    }

    func Add(v: LLValue): Unit {
        if (v.name.isEmpty()) {
            return
        }
        if (map.contains(v.name)) {
            let base = v.name
            do {
                unique++
                v.name = base + separator + unique.toString()
            } while (map.contains(v.name))
        }
        map[v.name] = v
    }

    func Remove(v: LLValue): Unit {
        if (let Some(owner) <- map.get(v.name) && refEq(owner, v)) {
            map.remove(v.name)
        }
    }
}

public class LLAttr <: LLObj {
    public var kindId: UInt32 = 0
    public var isString: Bool = false
    public var key: String = ""
    public var strValue: String = ""
    public var intValue: UInt64 = 0
    public var typeValue: Option<LLType> = None
}

public class LLAttrs {
    public let sets: TreeMap<UInt32, ArrayList<LLAttr>> = TreeMap<UInt32, ArrayList<LLAttr>>()

    public func At(index: UInt32): ArrayList<LLAttr> {
        return sets.get(index) ?? ArrayList<LLAttr>(0)
    }

    public func Find(index: UInt32, key: String, isString: Bool): Option<LLAttr> {
        for (a in At(index)) {
            if (a.isString == isString && a.key == key) {
                return Some(a)
            }
        }
        return None
    }

    public func Add(index: UInt32, attr: LLAttr): Unit {
        Remove(index, attr.key, attr.isString)
        if (!sets.contains(index)) {
            sets[index] = ArrayList<LLAttr>()
        }
        sets[index].add(attr)
    }

    public func Remove(index: UInt32, key: String, isString: Bool): Unit {
        if (sets.contains(index)) {
            sets[index].removeIf({a => a.isString == isString && a.key == key})
        }
    }
}

public class LLMDAttach {
    public let items: ArrayList<(UInt32, LLMD)> = ArrayList<(UInt32, LLMD)>(0)

    public func Get(kind: UInt32): Option<LLMD> {
        for ((k, m) in items) {
            if (k == kind) {
                return Some(m)
            }
        }
        return None
    }

    public func Erase(kind: UInt32): Unit {
        items.removeIf({e => e[0] == kind})
    }

    public func Set(kind: UInt32, node: Option<LLMD>): Unit {
        Erase(kind)
        if (let Some(m) <- node) {
            items.add((kind, m))
        }
    }
}

public class LLGlobal <: LLValue {
    public var linkage: Int32 = 0
    public var visibility: Int32 = 0
    public var dllStorage: Int32 = 0
    public var unnamedAddr: Int32 = 0
    public var isConst: Bool = false
    public var threadLocal: Int32 = 0
    public var section: String = ""
    public var align: UInt32 = 0
    public var comdat: String = ""
    public var gc: String = ""
    public var cc: UInt32 = 0
    public var personality: LLUse
    public let attrs: LLAttrs = LLAttrs()
    public let mds: LLMDAttach = LLMDAttach()
    public var subprogram: Option<LLMD> = None
    public var args: Array<LLArg> = Array<LLArg>()
    public let blocks: LLList = LLList()
    public let symtab: LLSymtab = LLSymtab("")

    public LLGlobal(kind: VK, ptrTy: LLType, public let mod: LLModule, public let valueTy: LLType) {
        super(kind, ptrTy)
        personality = LLUse(FAKE_USER.Get(ptrTy))
    }

    public func SetPersonality(v: Option<LLValue>): Unit {
        personality.Set(v)
    }

    public prop isDecl: Bool {
        get() {
            if (kind == VK.Func) { blocks.size == 0 } else { ops.size == 0 }
        }
    }
}

// Personality references must not appear as an operand index of the function,
// so they hang off a per-type placeholder user.
class FAKE_USER {
    static func Get(ty: LLType): LLValue {
        return LLValue(VK.CPoison, ty)
    }
}

public class LLArg <: LLValue {
    public LLArg(ty: LLType, public let fn: LLGlobal, public let index: Int64) {
        super(VK.Arg, ty)
    }
}

public class LLBlock <: LLValue {
    public var fn: Option<LLGlobal> = None
    public let insts: LLList = LLList()

    public init(ctx: LLContext) {
        super(VK.Block, ctx.Simple(TK_LABEL, "label"))
    }

    public prop terminator: Option<LLInst> {
        get() {
            match (insts.last) {
                case Some(v) =>
                    let inst = (v as LLInst).getOrThrow()
                    if (inst.IsTerminator()) { Some(inst) } else { None }
                case None => None
            }
        }
    }

    public func Successors(): Array<LLBlock> {
        return match (terminator) {
            case Some(t) => t.Successors()
            case None => Array<LLBlock>()
        }
    }

    // One entry per CFG edge, matching pred_begin/pred_end.
    public func Predecessors(): Array<LLBlock> {
        let out = ArrayList<LLBlock>()
        var cur = firstUse
        while (let Some(use) <- cur) {
            if (let Some(inst) <- (use.user as LLInst) && inst.IsTerminator() && let Some(b) <- inst.parent) {
                out.add(b)
            }
            cur = use.next
        }
        return out.toArray()
    }

    // The block owns the name in its function's symbol table while linked in.
    public func Attach(f: LLGlobal, before: Option<LLValue>): Unit {
        fn = Some(f)
        f.blocks.InsertBefore(this, before)
        f.symtab.Add(this)
        for (i in insts.ToArray()) {
            f.symtab.Add(i)
        }
    }

    public func Detach(): Unit {
        if (let Some(f) <- fn) {
            f.symtab.Remove(this)
            for (i in insts.ToArray()) {
                f.symtab.Remove(i)
            }
            f.blocks.Remove(this)
            fn = None
        }
    }
}

public const OP_RET: Int32 = 1
public const OP_CONDBR: Int32 = 2
public const OP_SWITCH: Int32 = 3
public const OP_INVOKE: Int32 = 5
public const OP_UNREACHABLE: Int32 = 7
public const OP_ALLOCA: Int32 = 26
public const OP_LOAD: Int32 = 27
public const OP_STORE: Int32 = 28
public const OP_GEP: Int32 = 29
public const OP_ICMP: Int32 = 42
public const OP_FCMP: Int32 = 43
public const OP_PHI: Int32 = 44
public const OP_CALL: Int32 = 45
public const OP_SELECT: Int32 = 46
public const OP_INSERTELEMENT: Int32 = 51
public const OP_SHUFFLE: Int32 = 52
public const OP_EXTRACTVALUE: Int32 = 53
public const OP_INSERTVALUE: Int32 = 54
public const OP_FENCE: Int32 = 55
public const OP_CMPXCHG: Int32 = 56
public const OP_RMW: Int32 = 57
public const OP_RESUME: Int32 = 58
public const OP_LANDINGPAD: Int32 = 59
public const OP_CLEANUPRET: Int32 = 61
public const OP_CATCHRET: Int32 = 62
public const OP_CATCHPAD: Int32 = 63
public const OP_CLEANUPPAD: Int32 = 64
public const OP_CATCHSWITCH: Int32 = 65
public const OP_FNEG: Int32 = 66
public const OP_BR: Int32 = 70

public class LLInst <: LLValue {
    public var parent: Option<LLBlock> = None
    public var fnTy: Option<LLType> = None
    public let attrs: LLAttrs = LLAttrs()
    public let mds: LLMDAttach = LLMDAttach()
    public var dbg: Option<LLMD> = None
    public var align: UInt32 = 0
    public var volatile: Bool = false
    public var ordering: UInt32 = 0 // LLVMAtomicOrdering; 0 is not atomic
    public var failOrdering: UInt32 = 0
    public var weak: Bool = false
    public var singleThread: Bool = false
    public var pred: Int32 = 0 // compare predicate or atomicrmw operation
    public var tail: Int32 = 0 // 0 none, 1 tail, 2 musttail, 3 notail
    public var cc: UInt32 = 0
    public var fast: Bool = false
    public var cleanup: Bool = false
    public var index: UInt32 = 0
    public let phiBlocks: ArrayList<LLBlock> = ArrayList<LLBlock>(0)

    public init(op: Int32, ty: LLType) {
        super(VK.Inst, ty)
        opcode = op
    }

    public func IsTerminator(): Bool {
        return match (opcode) {
            case 1 | 2 | 3 | 5 | 7 | 58 | 61 | 62 | 65 | 70 => true
            case _ => false
        }
    }

    public prop isCall: Bool {
        get() {
            opcode == OP_CALL || opcode == OP_INVOKE
        }
    }

    // LLVM operand order: args..., [normal, unwind], callee.
    public prop argCount: Int64 {
        get() {
            if (opcode == OP_INVOKE) { ops.size - 3 } else { ops.size - 1 }
        }
    }

    public prop callee: LLValue {
        get() {
            Op(ops.size - 1)
        }
    }

    // Operand slots that hold successors, in successor order.
    func SuccessorSlots(): Array<Int64> {
        let slots = ArrayList<Int64>()
        match (opcode) {
            case 70 => slots.add(0)
            case 2 =>
                slots.add(2)
                slots.add(1)
            case 3 =>
                var i = 1
                while (i < ops.size) {
                    slots.add(i)
                    i += 2
                }
            case 5 =>
                slots.add(ops.size - 3)
                slots.add(ops.size - 2)
            case 61 => if (ops.size > 1) { slots.add(1) }
            case 62 => slots.add(1)
            case 65 =>
                for (i in 0..ops.size) {
                    if (Op(i).kind == VK.Block) {
                        slots.add(i)
                    }
                }
            case _ => ()
        }
        return slots.toArray()
    }

    public func Successors(): Array<LLBlock> {
        let slots = SuccessorSlots()
        return Array<LLBlock>(slots.size, {i => (Op(slots[i]) as LLBlock).getOrThrow()})
    }

    public func SetSuccessor(i: Int64, b: LLBlock): Unit {
        ops[SuccessorSlots()[i]].Set(Some(b))
    }

    public func Unlink(): Unit {
        if (let Some(b) <- parent) {
            if (let Some(f) <- b.fn) {
                f.symtab.Remove(this)
            }
            b.insts.Remove(this)
            parent = None
        }
    }

    public func Erase(): Unit {
        Unlink()
        DropOps()
    }

    public func InsertAt(b: LLBlock, before: Option<LLValue>): Unit {
        parent = Some(b)
        b.insts.InsertBefore(this, before)
        if (let Some(f) <- b.fn) {
            f.symtab.Add(this)
        }
    }
}

public class LLMD <: LLObj {
    public var str: String = ""
    public var ops: Array<Option<LLMD>> = Array<Option<LLMD>>()
    public var value: Option<LLValue> = None
    public var isDistinct: Bool = false
    public var tag: String = ""
    public var fields: ArrayList<LLField> = ArrayList<LLField>(0)
    public var slot: Int64 = -1

    public LLMD(public let kind: Int64) {} // 0 string, 1 tuple, 2 value, 3 specialized node

    public func Field(key: String): Option<LLField> {
        for (f in fields) {
            if (f.key == key) {
                return Some(f)
            }
        }
        return None
    }
}

public class LLField {
    public var text: String = ""
    public var md: Option<LLMD> = None
    public var num: UInt64 = 0
    public var raw: String = ""

    public LLField(public let key: String) {}
}

public class LLNamedMD <: LLObj {
    public let ops: ArrayList<LLMD> = ArrayList<LLMD>()
    public var next: Option<LLNamedMD> = None

    public LLNamedMD(public let name: String) {}
}

public class LLModule <: LLObj {
    public var sourceName: String
    public var layoutText: String = ""
    public var layout: LLLayout = LLLayout("")
    public var triple: String = ""
    public let globals: LLList = LLList()
    public let functions: LLList = LLList()
    public let symtab: LLSymtab = LLSymtab(".")
    public let named: ArrayList<LLNamedMD> = ArrayList<LLNamedMD>()
    public let comdats: TreeMap<String, Int64> = TreeMap<String, Int64>()
    public var inlineAsm: String = ""

    public LLModule(public let ctx: LLContext, public let id: String) {
        sourceName = id
    }

    public func SetLayout(text: String): Unit {
        layoutText = text
        layout = LLLayout(text)
    }

    public func AddFunction(name: String, fnTy: LLType): LLGlobal {
        let f = LLGlobal(VK.Func, ctx.Ptr(0), this, fnTy)
        f.name = name
        f.args = Array<LLArg>(fnTy.elems.size, {i => LLArg(fnTy.elems[i], f, i)})
        symtab.Add(f)
        functions.InsertBefore(f, None)
        return f
    }

    public func AddGlobal(name: String, ty: LLType): LLGlobal {
        let g = LLGlobal(VK.GVar, ctx.Ptr(0), this, ty)
        g.name = name
        symtab.Add(g)
        globals.InsertBefore(g, None)
        return g
    }

    public func Rename(g: LLGlobal, name: String): Unit {
        symtab.Remove(g)
        g.name = name
        symtab.Add(g)
    }

    public func Delete(g: LLGlobal): Unit {
        symtab.Remove(g)
        for (b in g.blocks.ToArray()) {
            for (i in ((b as LLBlock).getOrThrow()).insts.ToArray()) {
                i.DropOps()
            }
        }
        g.DropOps()
        g.personality.Set(None)
        if (g.kind == VK.Func) { functions.Remove(g) } else { globals.Remove(g) }
    }

    public func NamedMD(name: String, create: Bool): Option<LLNamedMD> {
        for (n in named) {
            if (n.name == name) {
                return Some(n)
            }
        }
        if (!create) {
            return None
        }
        let n = LLNamedMD(name)
        if (named.size > 0) {
            named[named.size - 1].next = Some(n)
        }
        named.add(n)
        return Some(n)
    }
}

public class LLBuilder <: LLObj {
    public var block: Option<LLBlock> = None
    public var before: Option<LLValue> = None
    public var dbg: Option<LLMD> = None
    public var fast: Bool = false

    public LLBuilder(public let ctx: LLContext) {}

    public func Insert(inst: LLInst, name: String): LLInst {
        if (inst.ty.kind != TK_VOID) {
            inst.name = name
        }
        inst.dbg = dbg
        if (let Some(b) <- block) {
            inst.InsertAt(b, before)
        }
        return inst
    }
}
