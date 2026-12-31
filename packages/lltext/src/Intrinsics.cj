package cjcj::lltext

import std.collection.*

/*
 * LLVM 23 intrinsic signatures, including the Cangjie intrinsics compiled into
 * the toolchain's libLLVM. $N stands for the N-th overloaded type. Every
 * overloaded type also contributes one mangled suffix to the declared name.
 */
private let INTRINSIC_SIGNATURES: Array<(String, String)> = [
    ("llvm.cj.acquire.rawdata", "ptr (ptr addrspace(1), ptr)"),
    ("llvm.cj.alloca.generic", "ptr addrspace(1) (ptr, i32)"),
    ("llvm.cj.alloca.local.generic", "ptr addrspace(1) (ptr, i32)"),
    ("llvm.cj.array.copy.generic", "void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), $0)"),
    ("llvm.cj.array.copy.ref", "void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), $0)"),
    ("llvm.cj.array.copy.struct", "void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), $0)"),
    ("llvm.cj.assign.generic", "void (ptr addrspace(1), ptr addrspace(1), ptr)"),
    ("llvm.cj.assign.local.generic", "void (ptr addrspace(1), ptr addrspace(1), ptr)"),
    ("llvm.cj.atomic.compare.swap", "i1 (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32, i32)"),
    ("llvm.cj.atomic.load", "ptr addrspace(1) (ptr addrspace(1), ptr addrspace(1), i32)"),
    ("llvm.cj.atomic.store", "void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)"),
    ("llvm.cj.atomic.swap", "ptr addrspace(1) (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)"),
    ("llvm.cj.blackhole", "ptr (ptr)"),
    ("llvm.cj.copy.no.ref.struct", "void (ptr, ptr, $0)"),
    ("llvm.cj.copy.struct.field", "void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), $0)"),
    ("llvm.cj.create.export.handle", "i64 (ptr addrspace(1))"),
    ("llvm.cj.cross.access.barrier", "void (i64)"),
    ("llvm.cj.demode.write.ref", "void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1))"),
    ("llvm.cj.division.check.sdiv", "$0 ($1, $2)"),
    ("llvm.cj.division.check.srem", "$0 ($1, $2)"),
    ("llvm.cj.division.check.udiv", "$0 ($1, $2)"),
    ("llvm.cj.division.check.urem", "$0 ($1, $2)"),
    ("llvm.cj.dump.heap.data", "i1 (i32)"),
    ("llvm.cj.fill.in.stack.trace", "ptr addrspace(1) (ptr, ptr addrspace(1))"),
    ("llvm.cj.gc.relocate", "$0 (token, i32, i32)"),
    ("llvm.cj.gc.result", "$0 (token)"),
    ("llvm.cj.gc.statepoint", "token (i64, i32, ptr, i32, i32, ...)"),
    ("llvm.cj.gcread.generic", "void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)"),
    ("llvm.cj.gcread.generic.payload", "void (ptr, ptr addrspace(1), i32)"),
    ("llvm.cj.gcread.ref", "ptr addrspace(1) (ptr addrspace(1), ptr addrspace(1))"),
    ("llvm.cj.gcread.static.ref", "ptr addrspace(1) (ptr)"),
    ("llvm.cj.gcread.static.struct", "void (ptr, ptr, $0)"),
    ("llvm.cj.gcread.struct", "void (ptr, ptr addrspace(1), ptr addrspace(1), $0)"),
    ("llvm.cj.gcread.weakref", "ptr addrspace(1) (ptr addrspace(1), ptr addrspace(1))"),
    ("llvm.cj.gcwrite.generic", "void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)"),
    ("llvm.cj.gcwrite.generic.payload", "void (ptr addrspace(1), ptr, i32)"),
    ("llvm.cj.gcwrite.ref", "void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), ...)"),
    ("llvm.cj.gcwrite.static.ref", "void (ptr addrspace(1), ptr)"),
    ("llvm.cj.gcwrite.static.struct", "void (ptr, ptr, $0)"),
    ("llvm.cj.gcwrite.struct", "void (ptr addrspace(1), ptr addrspace(1), $0, $1)"),
    ("llvm.cj.get.allocated.heap.size", "$0 ()"),
    ("llvm.cj.get.blocking.thread.number", "$0 ()"),
    ("llvm.cj.get.exception.typeid", "i32 ()"),
    ("llvm.cj.get.exception.wrapper", "ptr ()"),
    ("llvm.cj.get.exported.ref", "ptr addrspace(1) (i64)"),
    ("llvm.cj.get.field.offset", "i64 (ptr, i64, i32)"),
    ("llvm.cj.get.gc.count", "$0 ()"),
    ("llvm.cj.get.gc.freed.size", "$0 ()"),
    ("llvm.cj.get.gc.time.us", "i64 ()"),
    ("llvm.cj.get.lambda.addr", "ptr (ptr addrspace(1))"),
    ("llvm.cj.get.max.heap.size", "$0 ()"),
    ("llvm.cj.get.method.outertype", "ptr (ptr, ptr, i64)"),
    ("llvm.cj.get.mtable.func", "ptr (ptr, ptr, i64)"),
    ("llvm.cj.get.mtable.func.outertype", "{ ptr, ptr } (ptr, ptr, i64)"),
    ("llvm.cj.get.native.thread.number", "$0 ()"),
    ("llvm.cj.get.obj.klass", "ptr (ptr addrspace(1))"),
    ("llvm.cj.get.real.heap.size", "$0 ()"),
    ("llvm.cj.get.thread.number", "$0 ()"),
    ("llvm.cj.get.type.info", "ptr (ptr, i32, ptr)"),
    ("llvm.cj.get.vtable.func", "ptr (ptr, i64, i64, ptr)"),
    ("llvm.cj.invoke.gc", "void (i1)"),
    ("llvm.cj.is.reference", "i1 (ptr)"),
    ("llvm.cj.is.subtype", "i1 (ptr, ptr)"),
    ("llvm.cj.is.tupletype.of", "i1 ($0, ptr, ptr)"),
    ("llvm.cj.is.typeinfo.equal", "i1 (ptr, ptr)"),
    ("llvm.cj.malloc.array", "ptr addrspace(1) (ptr, i64, i64)"),
    ("llvm.cj.malloc.array.generic", "ptr addrspace(1) (ptr, i64)"),
    ("llvm.cj.malloc.local.array", "ptr addrspace(1) (ptr, i64, i64)"),
    ("llvm.cj.malloc.local.array.generic", "ptr addrspace(1) (ptr, i64)"),
    ("llvm.cj.malloc.local.object", "ptr addrspace(1) (ptr, i32)"),
    ("llvm.cj.malloc.object", "ptr addrspace(1) (ptr, i32)"),
    ("llvm.cj.maybe.local.write.generic", "void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1), i32)"),
    ("llvm.cj.maybe.local.write.ref", "void (ptr addrspace(1), ptr addrspace(1), ptr addrspace(1))"),
    ("llvm.cj.maybe.local.write.struct", "void (ptr addrspace(1), ptr addrspace(1), $0, $1)"),
    ("llvm.cj.memset", "void ($0, i8, i64, i1)"),
    ("llvm.cj.post.throw.exception", "ptr addrspace(1) (ptr)"),
    ("llvm.cj.pre.initialize.package", "void (ptr)"),
    ("llvm.cj.register.implicit.exception.raisers", "void (ptr)"),
    ("llvm.cj.release.rawdata", "void (ptr addrspace(1), ptr, i32)"),
    ("llvm.cj.remove.exported.ref", "void (i64)"),
    ("llvm.cj.set.gc.threshold", "void (i64)"),
    ("llvm.cj.set.location", "void ()"),
    ("llvm.cj.stack.relocate", "$0 (token, i32)"),
    ("llvm.cj.start.cpu.profiling", "i1 ()"),
    ("llvm.cj.stop.cpu.profiling", "i1 (i32)"),
    ("llvm.cj.string.dedup.canonical", "ptr addrspace(1) (ptr, ptr addrspace(1))"),
    ("llvm.cj.throw.exception", "void (ptr addrspace(1))"),
    ("llvm.cj.vfe.info", "ptr (ptr, metadata, i64)"),
    ("llvm.abs", "$0 ($0, i1)"),
    ("llvm.bitreverse", "$0 ($0)"),
    ("llvm.bswap", "$0 ($0)"),
    ("llvm.ceil", "$0 ($0)"),
    ("llvm.cos", "$0 ($0)"),
    ("llvm.ctlz", "$0 ($0, i1)"),
    ("llvm.ctpop", "$0 ($0)"),
    ("llvm.cttz", "$0 ($0, i1)"),
    ("llvm.exp", "$0 ($0)"),
    ("llvm.exp2", "$0 ($0)"),
    ("llvm.expect", "$0 ($0, $0)"),
    ("llvm.fabs", "$0 ($0)"),
    ("llvm.floor", "$0 ($0)"),
    ("llvm.fptosi.sat", "$0 ($1)"),
    ("llvm.fptoui.sat", "$0 ($1)"),
    ("llvm.fshl", "$0 ($0, $0, $0)"),
    ("llvm.fshr", "$0 ($0, $0, $0)"),
    ("llvm.lifetime.start", "void ($0)"),
    ("llvm.lifetime.end", "void ($0)"),
    ("llvm.log", "$0 ($0)"),
    ("llvm.log10", "$0 ($0)"),
    ("llvm.log2", "$0 ($0)"),
    ("llvm.memset", "void ($0, i8, $1, i1)"),
    ("llvm.memcpy", "void ($0, $1, $2, i1)"),
    ("llvm.memmove", "void ($0, $1, $2, i1)"),
    ("llvm.pow", "$0 ($0, $0)"),
    ("llvm.powi", "$0 ($0, $1)"),
    ("llvm.ptr.annotation", "$0 ($0, $1, $1, i32, $1)"),
    ("llvm.round", "$0 ($0)"),
    ("llvm.sin", "$0 ($0)"),
    ("llvm.sqrt", "$0 ($0)"),
    ("llvm.trap", "void ()"),
    ("llvm.trunc", "$0 ($0)"),
    ("llvm.sadd.with.overflow", "{ $0, i1 } ($0, $0)"),
    ("llvm.ssub.with.overflow", "{ $0, i1 } ($0, $0)"),
    ("llvm.smul.with.overflow", "{ $0, i1 } ($0, $0)"),
    ("llvm.uadd.with.overflow", "{ $0, i1 } ($0, $0)"),
    ("llvm.usub.with.overflow", "{ $0, i1 } ($0, $0)"),
    ("llvm.umul.with.overflow", "{ $0, i1 } ($0, $0)"),
    ("llvm.sadd.sat", "$0 ($0, $0)"),
    ("llvm.ssub.sat", "$0 ($0, $0)"),
    ("llvm.uadd.sat", "$0 ($0, $0)"),
    ("llvm.usub.sat", "$0 ($0, $0)"),
    ("llvm.smax", "$0 ($0, $0)"),
    ("llvm.smin", "$0 ($0, $0)"),
    ("llvm.umax", "$0 ($0, $0)"),
    ("llvm.umin", "$0 ($0, $0)"),
    ("llvm.maxnum", "$0 ($0, $0)"),
    ("llvm.minnum", "$0 ($0, $0)"),
    ("llvm.rint", "$0 ($0)"),
    ("llvm.nearbyint", "$0 ($0)"),
    ("llvm.fma", "$0 ($0, $0, $0)"),
    ("llvm.copysign", "$0 ($0, $0)"),
    ("llvm.tan", "$0 ($0)"),
    ("llvm.donothing", "void ()"),
    ("llvm.assume", "void (i1)")
]

public class LLIntrinsics {
    private static let index: HashMap<String, UInt32> = BuildIndex()

    private static func BuildIndex(): HashMap<String, UInt32> {
        let map = HashMap<String, UInt32>()
        for (i in 0..INTRINSIC_SIGNATURES.size) {
            map[INTRINSIC_SIGNATURES[i][0]] = UInt32(i + 1)
        }
        return map
    }

    // Accepts overload suffixes, matching Intrinsic::lookupIntrinsicID.
    public static func Lookup(name: String): UInt32 {
        var cur = name
        while (true) {
            if (let Some(id) <- index.get(cur)) {
                return id
            }
            match (cur.lastIndexOf(".")) {
                case Some(dot) where dot > 4 => cur = cur[0..dot]
                case _ => return 0
            }
        }
        return 0
    }

    public static func BaseName(id: UInt32): String {
        if (id == 0 || Int64(id) > INTRINSIC_SIGNATURES.size) {
            throw IllegalArgumentException("lltext: invalid intrinsic id ${id} (table size ${INTRINSIC_SIGNATURES.size})")
        }
        return INTRINSIC_SIGNATURES[Int64(id) - 1][0]
    }

    public static func TypeOf(ctx: LLContext, id: UInt32, overloads: Array<LLType>): LLType {
        if (id == 0 || Int64(id) > INTRINSIC_SIGNATURES.size) {
            throw IllegalArgumentException("lltext: invalid intrinsic id ${id} (table size ${INTRINSIC_SIGNATURES.size})")
        }
        return SigParser(ctx, INTRINSIC_SIGNATURES[Int64(id) - 1][1], overloads).ParseFunction()
    }

    public static func Declare(mod: LLModule, id: UInt32, overloads: Array<LLType>): LLGlobal {
        let sb = StringBuilder()
        sb.append(BaseName(id))
        for (t in overloads) {
            sb.append(".")
            sb.append(Mangle(t))
        }
        let name = sb.toString()
        if (let Some(f) <- mod.symtab.Get(name)) {
            return (f as LLGlobal).getOrThrow()
        }
        return mod.AddFunction(name, TypeOf(mod.ctx, id, overloads))
    }

    static func Mangle(t: LLType): String {
        return match (t.kind) {
            case 12 => "p" + t.bits.toString()
            case 1 => "f16"
            case 2 => "f32"
            case 3 => "f64"
            case 11 => "a" + t.count.toString() + Mangle(t.elem.getOrThrow())
            case 13 => "v" + t.count.toString() + Mangle(t.elem.getOrThrow())
            case 10 =>
                if (!t.name.isEmpty()) {
                    "s_" + t.name + "s"
                } else {
                    let sb = StringBuilder()
                    sb.append("sl_")
                    for (e in t.elems) {
                        sb.append(Mangle(e))
                    }
                    sb.append("s")
                    sb.toString()
                }
            case _ => t.text
        }
    }
}

class SigParser {
    private var pos: Int64 = 0

    SigParser(private let ctx: LLContext, private let text: String, private let overloads: Array<LLType>) {}

    private func Eat(token: String): Bool {
        if (pos + token.size <= text.size && text[pos..pos + token.size] == token) {
            pos += token.size
            return true
        }
        return false
    }

    private func Number(): Int64 {
        var n = 0
        while (pos < text.size && text[pos] >= b'0' && text[pos] <= b'9') {
            n = n * 10 + Int64(text[pos] - b'0')
            pos++
        }
        return n
    }

    private func ParseType(): LLType {
        if (Eat("$")) {
            let n = Number()
            if (n >= overloads.size) {
                throw IllegalArgumentException("lltext: missing overload type for " + text)
            }
            return overloads[n]
        }
        if (Eat("void")) {
            return ctx.Void()
        }
        if (Eat("token")) {
            return ctx.Simple(TK_TOKEN, "token")
        }
        if (Eat("metadata")) {
            return ctx.Simple(TK_METADATA, "metadata")
        }
        if (Eat("ptr addrspace(")) {
            let space = Number()
            Eat(")")
            return ctx.Ptr(UInt32(space))
        }
        if (Eat("ptr")) {
            return ctx.Ptr(0)
        }
        if (Eat("i")) {
            return ctx.Int(UInt32(Number()))
        }
        if (Eat("{ ")) {
            let parts = ArrayList<LLType>()
            do {
                parts.add(ParseType())
            } while (Eat(", "))
            Eat(" }")
            return ctx.StructOf(parts.toArray(), false)
        }
        throw IllegalArgumentException("lltext: bad intrinsic signature " + text)
    }

    func ParseFunction(): LLType {
        let ret = ParseType()
        Eat(" (")
        let params = ArrayList<LLType>()
        var vararg = false
        while (!Eat(")")) {
            Eat(", ")
            if (Eat("...")) {
                vararg = true
            } else {
                params.add(ParseType())
            }
        }
        return ctx.FuncOf(ret, params.toArray(), vararg)
    }
}
