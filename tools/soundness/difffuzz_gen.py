#!/usr/bin/env python3
"""
Permanent CI Cangjie Differential Fuzzer Generator (42 Templates across 6 Families)

Generates deterministic, self-checking Cangjie programs across 6 high-risk
optimization surfaces:
  1. fam1_pea_zero:       PEA Loop Hoisting + Cold-Branch Materialization + C8 Selective Zeroing
  2. fam2_bce_barrier:    BCE (CJSimpleRangeAnalysis) + Barrier CSE + gc-leaf-function SCC
  3. fam3_mtable_wpd:     Inline MTable/PIC (C1) + ThinLTO WPD (C7) + Generics
  4. fam4_abi_statepoint: Closed-Method & Scalar-Aggregate Register ABI (C3) + CJGCStatepoint
  5. fam5_tlab_stack_conc: Inline TLAB (C6) + C2N Stack Growth + M:N Concurrency
  6. fam6_wasm_stress:    Dedicated WASM32 differential stress (GEP32, barriers, EH, GC, structs, switches)
"""

import random
from typing import Dict, List, Optional, Tuple

COMMON_HEADER = """import std.env.*
import std.runtime.gc
import std.collection.ArrayList

@OverflowWrapping
func mix(h: Int64, v: Int64): Int64 {
    let x = (h ^ v) * 6364136223846793005 + 1442695040888963407
    return x ^ ((x >> 29) & 0x7fffffff)
}

func opaqueZero(): Int64 {
    return if (getVariable("CJ_FUZZ_OPAQUE_NEVER_SET").isSome()) { 1 } else { 0 }
}

func churnGC(rounds: Int64, heavy: Bool): Int64 {
    var acc: Int64 = 0
    var i: Int64 = 0
    while (i < rounds) {
        let tmp = Array<Int64>(16 + (i & 7), repeat: i)
        acc = mix(acc, tmp[0] + tmp[tmp.size - 1])
        i += 1
    }
    gc(heavy: heavy)
    return acc
}
"""


# =============================================================================
# FAMILY 1: PEA Loop Hoisting + Cold-Branch Materialization + C8 Selective Zeroing
# =============================================================================
def gen_fam1_pea_zero(rng: random.Random, seed: int, forced_variant: Optional[str] = None) -> str:
    variant = forced_variant if forced_variant is not None else rng.choice(["hoist_fields", "cold_escape_id", "try_catch_pea", "nested_escape_arr", "struct_in_class_zero", "loop_phi_escape", "nested_loop_hoist_reinit", "reassigned_var_pea", "pea_rawarray_iter_future_gc", "loop_hoist_newobj_str_array_licm"])
    if variant == "pea_rawarray_iter_future_gc":
        return _tpl_pea_rawarray_iter_future_gc(rng, seed)
    if variant == "loop_hoist_newobj_str_array_licm":
        return _tpl_loop_hoist_newobj_str_array_licm(rng, seed)
    n_outer = rng.randint(3, 6)
    n_inner = rng.randint(3, 8)
    rare_iter = rng.randint(1, n_outer - 1)
    gc_in_loop = rng.choice([True, False])
    use_helper_ctor = rng.choice([True, False])
    partial_cond_mod = rng.randint(2, 4)
    has_continue = rng.choice([True, False])
    has_break = rng.choice([True, False])

    if variant == "hoist_fields":
        # Attack PEA hoisting + selective zeroing of default-initialized fields,
        # inherited fields, conditional field writes, nested loops, and inlined factory helpers.
        extra_fields = rng.randint(2, 5)
        f_decls = "\n".join([f"    public var f{i}: Int64 = 0" for i in range(extra_fields)])
        f_cond_writes = []
        for i in range(extra_fields):
            if rng.random() < 0.7:
                f_cond_writes.append(f"            if (((r + j + {i}) % {partial_cond_mod}) == 0) {{ obj.f{i} += j + {i + 1} }}")
        f_cond_str = "\n".join(f_cond_writes)
        f_read_str = " + ".join([f"(obj.f{i} * {i + 3})" for i in range(extra_fields)])
        gc_stmt = "        if ((r % 2) == 0) { h = mix(h, churnGC(4, false)) }" if gc_in_loop else ""
        cont_stmt = "            if (j == 2) { j += 1; continue }" if has_continue else ""
        brk_stmt = f"            if (j == {n_inner - 1} && (r % 2) == 1) {{ break }}" if has_break else ""
        ctor_call = "makeChild(Leaf(r + z), r)" if use_helper_ctor else "Child(Leaf(r + z), r)"
        return COMMON_HEADER + f"""
class Leaf {{
    public var tag: Int64
    public var zeroed: Int64 = 0
    public var flag: Bool = false
    public init(t: Int64) {{ this.tag = t }}
}}

open class BaseAcc {{
    public var baseCount: Int64 = 0
    public var optLeaf: Option<Leaf> = None
    public init() {{}}
}}

class Child <: BaseAcc {{
    public var primary: Leaf
    public var seedVal: Int64
{f_decls}
    public var flagA: Bool = false
    public var flagB: Bool = false
    public init(p: Leaf, s: Int64) {{
        super()
        this.primary = p
        this.seedVal = s
    }}
}}

func makeChild(p: Leaf, s: Int64): Child {{
    return Child(p, s)
}}

var gEscape: Option<Child> = None

func run(nOuter: Int64, nInner: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    var r: Int64 = 0
    while (r < nOuter) {{
        let obj = {ctor_call}
        let arr = Array<Int64>({rng.randint(3, 7)} + z, repeat: 0)
        var j: Int64 = 0
        while (j < nInner) {{
{cont_stmt}
            obj.baseCount += 1
            if ((j % 2) == 0) {{
                obj.primary.zeroed += r + 1
                obj.flagA = true
                arr[j % arr.size] += j + 1
            }}
{f_cond_str}
            if (r == {rare_iter} && j == 1) {{
                obj.optLeaf = Some(Leaf(r * 10 + j))
                gEscape = Some(obj)
            }}
{brk_stmt}
            j += 1
        }}
{gc_stmt}
        let bVal = if (obj.flagA) {{ 11 }} else {{ 0 }} + if (obj.flagB) {{ 100 }} else {{ 0 }}
        let optVal = match (obj.optLeaf) {{
            case Some(lf) => lf.tag + lf.zeroed
            case None => -1
        }}
        var arrSum: Int64 = 0
        for (x in arr) {{ arrSum += x }}
        h = mix(h, obj.baseCount)
        h = mix(h, obj.primary.tag + obj.primary.zeroed + bVal + optVal)
        h = mix(h, {f_read_str})
        h = mix(h, arrSum)
        r += 1
    }}
    match (gEscape) {{
        case Some(e) =>
            h = mix(h, e.baseCount + e.seedVal + e.primary.zeroed + ({f_read_str.replace('obj.', 'e.')}))
        case None =>
            h = mix(h, -99)
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r1 = run({n_outer} + z, {n_inner} + z, z)
    let r2 = run({n_outer - 1} + z, {n_inner - 1} + z, z)
    println("cp1=${{r1}} cp2=${{r2}} final=${{mix(r1, r2)}}")
    return 0
}}
"""

    elif variant == "cold_escape_id":
        # Attack cold-branch materialization + distinct object identities across loop iterations
        # + partial writes before AND after rare escape!
        escape_every = rng.randint(2, 3)
        n_iters = rng.randint(8, 16)
        return COMMON_HEADER + f"""
class Inner {{
    public var x: Int64 = 0
    public var y: Int64 = 0
    public init() {{}}
}}

class Holder {{
    public var id: Int64
    public var a: Int64 = 0
    public var b: Int64 = 0
    public var inner: Inner
    public var optRef: Option<Inner> = None
    public init(id: Int64, inner: Inner) {{
        this.id = id
        this.inner = inner
    }}
}}

func allocHolder(id: Int64): Holder {{
    let inn = Inner()
    inn.x = id * 3
    return Holder(id, inn)
}}

func run(n: Int64, z: Int64): Int64 {{
    let sink = ArrayList<Holder>()
    let innerSink = ArrayList<Inner>()
    var h: Int64 = {seed}
    var i: Int64 = 0
    while (i < n) {{
        let obj = allocHolder(i + z)
        if ((i % 2) == 0) {{
            obj.a = i * 7 + 1
            obj.inner.y = i + 5
        }} else {{
            obj.b = i * 11 + 2
        }}
        if ((i % {escape_every}) == {rare_iter % escape_every}) {{
            sink.add(obj)
        }}
        if ((i % 4) == 1) {{
            obj.optRef = Some(obj.inner)
            innerSink.add(obj.inner)
        }}
        // Post-escape mutation MUST be visible through sink!
        obj.a += 100
        obj.inner.x += 1
        {"if ((i % 3) == 0) { h = mix(h, churnGC(3, true)) }" if gc_in_loop else ""}
        h = mix(h, obj.id + obj.a + obj.b + obj.inner.x + obj.inner.y)
        i += 1
    }}
    // Verify identity distinctness and preserved fields of all cold-materialized objects
    var k: Int64 = 0
    while (k < sink.size) {{
        let cur = sink[k]
        h = mix(h, cur.id * 13 + cur.a + cur.b + cur.inner.x + cur.inner.y)
        if (k > 0) {{
            let prev = sink[k - 1]
            let same = if (refEq(cur, prev)) {{ 1 }} else {{ 0 }}
            let sameIn = if (refEq(cur.inner, prev.inner)) {{ 1 }} else {{ 0 }}
            h = mix(h, same * 1000 + sameIn * 100 + k)
            prev.b += 1
        }}
        k += 1
    }}
    for (cur in sink) {{
        h = mix(h, cur.a + cur.b + cur.inner.x + cur.inner.y)
    }}
    for (inn in innerSink) {{
        h = mix(h, inn.x * 17 + inn.y)
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r1 = run({n_iters} + z, z)
    println("cp1=${{r1}} final=${{r1}}")
    return 0
}}
"""

    elif variant == "try_catch_pea":
        # Attack PEA + try/catch/finally where throw happens on rare iteration,
        # and local objects are mutated before throw, in catch, and in finally!
        throw_at = rng.randint(1, n_outer - 1)
        escape_in_catch = rng.choice([True, False])
        escape_in_finally = rng.choice([True, False])
        return COMMON_HEADER + f"""
class Boom <: Exception {{
    public let code: Int64
    public init(c: Int64) {{
        super("boom")
        this.code = c
    }}
}}

class State {{
    public var step: Int64 = 0
    public var touched: Int64 = 0
    public var zeroCheck: Int64 = 0
    public var arr: Array<Int64>
    public init(sz: Int64) {{
        this.arr = Array<Int64>(sz, repeat: 0)
    }}
}}

func maybeThrow(i: Int64, target: Int64, s: State): Int64 {{
    s.step += 1
    if (i == target) {{
        throw Boom(i * 10 + s.step)
    }}
    return s.step + i
}}

func run(n: Int64, target: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    let escaped = ArrayList<State>()
    var i: Int64 = 0
    while (i < n) {{
        let st = State({rng.randint(3, 6)} + z)
        var innerRes: Int64 = 0
        try {{
            st.touched = i * 5 + 1
            st.arr[0] = i + 2
            innerRes = maybeThrow(i, target, st)
            st.arr[1] = innerRes
            st.zeroCheck += 7
        }} catch (e: Boom) {{
            st.touched += e.code
            {"escaped.add(st)" if escape_in_catch else "h = mix(h, st.touched)"}
            h = mix(h, e.code + st.zeroCheck)
        }} finally {{
            st.step += 10
            {"if ((i % 2) == 1) { escaped.add(st) }" if escape_in_finally else ""}
            {"if (i == target) { h = mix(h, churnGC(3, false)) }" if gc_in_loop else ""}
        }}
        h = mix(h, st.step + st.touched + st.zeroCheck + st.arr[0] + st.arr[1] + innerRes)
        i += 1
    }}
    for (e in escaped) {{
        h = mix(h, e.step + e.touched + e.zeroCheck + e.arr[0] + e.arr[1])
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r1 = run({n_outer + 2} + z, {throw_at} + z, z)
    let r2 = run({n_outer + 2} + z, 99 + z, z)
    println("cp1=${{r1}} cp2=${{r2}} final=${{mix(r1, r2)}}")
    return 0
}}
"""

    elif variant == "nested_escape_arr":
        # Array<Object> and ArrayList<Object> allocated inside loops with selective zeroing + GC
        return COMMON_HEADER + f"""
class Node {{
    public var v: Int64
    public var next: Option<Node> = None
    public var acc: Int64 = 0
    public init(v: Int64) {{ this.v = v }}
}}

func run(n: Int64, m: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    let keep = ArrayList<Array<Option<Node>>>()
    var i: Int64 = 0
    while (i < n) {{
        let slots = Array<Option<Node>>(m, repeat: None)
        let list = ArrayList<Int64>()
        var j: Int64 = 0
        while (j < m) {{
            if (((i + j) % 2) == 0) {{
                let nd = Node(i * 10 + j)
                if (j > 0) {{
                    nd.next = slots[j - 1]
                }}
                nd.acc += j + 1
                slots[j] = Some(nd)
                list.add(nd.v)
            }} else {{
                list.add(-j)
            }}
            j += 1
        }}
        if (i == {rare_iter}) {{
            keep.add(slots)
        }}
        {"if ((i % 2) == 0) { h = mix(h, churnGC(4, true)) }" if gc_in_loop else ""}
        var k: Int64 = 0
        while (k < m) {{
            match (slots[k]) {{
                case Some(nd) =>
                    let nv = match (nd.next) {{ case Some(p) => p.v case None => -1 }}
                    h = mix(h, nd.v + nd.acc + nv)
                case None =>
                    h = mix(h, k * 31 + 7)
            }}
            k += 1
        }}
        for (x in list) {{ h = mix(h, x) }}
        i += 1
    }}
    for (arr in keep) {{
        for (slot in arr) {{
            match (slot) {{
                case Some(nd) => h = mix(h, nd.v * 3 + nd.acc)
                case None => h = mix(h, 13)
            }}
        }}
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run({n_outer + 1} + z, {n_inner} + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    elif variant == "struct_in_class_zero":
        # Struct fields inside classes & arrays inside loops (C8 selective zeroing on aggregates!)
        return COMMON_HEADER + f"""
struct Pair {{
    public var a: Int64
    public var b: Int64
    public init(a: Int64, b: Int64) {{ this.a = a; this.b = b }}
}}

class Wrapper {{
    public var p1: Pair = Pair(0, 0)
    public var p2: Pair
    public var flag: Bool = false
    public var tail: Int64 = 0
    public var opt: Option<Pair> = None
    public init(x: Int64) {{
        this.p2 = Pair(x, x + 1)
    }}
}}

func makeWrap(x: Int64): Wrapper {{
    return Wrapper(x)
}}

func run(n: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    var saved: Option<Wrapper> = None
    var i: Int64 = 0
    while (i < n) {{
        let w = makeWrap(i + z)
        let sarr = Array<Pair>(4 + z, repeat: Pair(0, 0))
        if ((i % 2) == 0) {{
            w.p1 = Pair(i + 1, i + 2)
            w.tail += 5
            sarr[i % sarr.size] = Pair(i, i * 2)
        }} else {{
            w.flag = true
            w.opt = Some(Pair(i * 3, i * 4))
        }}
        if (i == {rare_iter}) {{
            saved = Some(w)
        }}
        {"if ((i % 2) == 1) { h = mix(h, churnGC(3, false)) }" if gc_in_loop else ""}
        let ov = match (w.opt) {{ case Some(p) => p.a + p.b case None => 0 }}
        let fv = if (w.flag) {{ 1 }} else {{ 0 }}
        h = mix(h, w.p1.a + w.p1.b * 3 + w.p2.a * 5 + w.p2.b * 7 + w.tail + ov + fv)
        for (sp in sarr) {{ h = mix(h, sp.a * 11 + sp.b) }}
        i += 1
    }}
    match (saved) {{
        case Some(w) => h = mix(h, w.p1.a + w.p1.b + w.p2.a + w.tail)
        case None => h = mix(h, -7)
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run({n_outer + 3} + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    elif variant == "loop_phi_escape":
        # Two allocations in loop merged via PHI, escaping on cold branch + selective zeroing!
        return COMMON_HEADER + f"""
class Rec {{
    public var id: Int64
    public var acc: Int64 = 0
    public var extra: Int64 = 0
    public var flag: Bool = false
    public init(id: Int64) {{ this.id = id }}
}}

func run(n: Int64, rare: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    let escaped = ArrayList<Rec>()
    var i: Int64 = 0
    while (i < n) {{
        let a = Rec(i * 2 + z)
        let b = Rec(i * 2 + 1 + z)
        a.acc += i + 1
        if ((i % 3) == 0) {{ b.extra += 7; b.flag = true }}
        let chosen = if ((i % 2) == 0) {{ a }} else {{ b }}
        chosen.acc += 10
        if (i == rare || i == rare + 2) {{
            escaped.add(chosen)
        }}
        chosen.extra += 3
        {"if (i == rare) { h = mix(h, churnGC(3, true)) }" if gc_in_loop else ""}
        let fa = if (a.flag) {{ 1 }} else {{ 0 }}
        let fb = if (b.flag) {{ 1 }} else {{ 0 }}
        h = mix(h, a.id + a.acc + a.extra + fa + b.id + b.acc + b.extra + fb)
        i += 1
    }}
    for (r in escaped) {{
        h = mix(h, r.id * 13 + r.acc * 7 + r.extra * 5 + (if (r.flag) {{ 19 }} else {{ 0 }}))
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run({n_outer + 5} + z, {rare_iter} + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    elif variant == "nested_loop_hoist_reinit":
        # Triple-nested loop with outer+inner class allocations and default-zeroed fields + early break/continue
        return COMMON_HEADER + f"""
class InnerBox {{
    public var c: Int64 = 0
    public var d: Int64 = 0
    public var opt: Option<InnerBox> = None
    public init() {{}}
}}

class OuterBox {{
    public var sum: Int64 = 0
    public var inner: InnerBox
    public init(inn: InnerBox) {{ this.inner = inn }}
}}

func makeInner(): InnerBox {{ return InnerBox() }}

func run(n1: Int64, n2: Int64, n3: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    var a: Int64 = 0
    while (a < n1) {{
        let ob = OuterBox(makeInner())
        var b: Int64 = 0
        while (b < n2) {{
            let ib = makeInner()
            var k: Int64 = 0
            while (k < n3) {{
                if (k == 1 && (b % 2) == 1) {{ k += 1; continue }}
                ib.c += a + b + k
                if ((k % 2) == 0) {{ ib.d += 1 }}
                ob.sum += 1
                if (k == n3 - 1 && a == 1) {{ break }}
                k += 1
            }}
            ob.inner = ib
            h = mix(h, ib.c * 3 + ib.d * 7 + ob.sum)
            b += 1
        }}
        {"if (a == 1) { h = mix(h, churnGC(3, false)) }" if gc_in_loop else ""}
        h = mix(h, ob.sum + ob.inner.c + ob.inner.d)
        a += 1
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run(3 + z, {n_outer} + z, {n_inner} + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    else:  # reassigned_var_pea
        # Loop-carried var reassigned conditionally to fresh allocation (live-across-backedge alloca hazard!)
        return COMMON_HEADER + f"""
class Counter {{
    public var id: Int64
    public var hits: Int64 = 0
    public var stale: Int64 = 0
    public init(id: Int64) {{ this.id = id }}
}}

func run(n: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    var cur = Counter(0 + z)
    var prev: Option<Counter> = None
    var i: Int64 = 1
    while (i <= n) {{
        if ((i % 2) == 0) {{
            prev = Some(cur)
            cur = Counter(i)
        }} else {{
            cur.stale += i
        }}
        cur.hits += 1
        {"if ((i % 3) == 0) { h = mix(h, churnGC(2, true)) }" if gc_in_loop else ""}
        let pv = match (prev) {{ case Some(p) => p.id * 11 + p.hits * 3 + p.stale case None => -1 }}
        h = mix(h, cur.id * 7 + cur.hits * 5 + cur.stale + pv)
        i += 1
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run({n_outer + 6} + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""


# =============================================================================
# FAMILY 2: BCE (CJSimpleRangeAnalysis) + Barrier CSE + gc-leaf-function SCC
# =============================================================================
def gen_fam2_bce_barrier(rng: random.Random, seed: int, forced_variant: Optional[str] = None) -> str:
    variant = forced_variant if forced_variant is not None else rng.choice(["aliased_list_mutation", "index_edge_overflow", "multi_edge_phi_bce", "gc_leaf_scc_barrier", "string_and_countdown", "nested_2d_bce_and_alias", "barrier_cse_across_call", "arraylist_stale_size_alias_ro"])
    if variant == "arraylist_stale_size_alias_ro":
        return _tpl_arraylist_stale_size_alias_ro(rng, seed)
    arr_len = rng.randint(5, 14)

    if variant == "aliased_list_mutation":
        # ArrayList length mutates via alias / helper / closure / interface inside loop!
        # If BCE hoists size or drops bounds checks, it will misread or miss IndexOutOfBoundsException!
        mut_mode = rng.choice(["alias", "helper", "closure", "interface"])
        shrink_at = rng.randint(1, arr_len - 2)
        return COMMON_HEADER + f"""
interface Mutator {{
    func tick(i: Int64): Unit
}}

class ListShrinker <: Mutator {{
    public let target: ArrayList<Int64>
    public let trigger: Int64
    public init(t: ArrayList<Int64>, trig: Int64) {{
        this.target = t
        this.trigger = trig
    }}
    public func tick(i: Int64): Unit {{
        if (i == this.trigger && this.target.size > 2) {{
            let _ = this.target.remove(at: this.target.size - 1)
            let _ = this.target.remove(at: this.target.size - 1)
        }}
    }}
}}

func helperShrink(xs: ArrayList<Int64>, i: Int64, trig: Int64): Unit {{
    if (i == trig && xs.size > 2) {{
        let _ = xs.remove(at: xs.size - 1)
        let _ = xs.remove(at: xs.size - 1)
    }}
}}

func run(n: Int64, trig: Int64): Int64 {{
    var h: Int64 = {seed}
    let list = ArrayList<Int64>()
    var k: Int64 = 0
    while (k < n) {{
        list.add(k * 7 + 3)
        k += 1
    }}
    let aliasRef = list
    let m: Mutator = ListShrinker(list, trig)
    let fnMut = {{ i: Int64 =>
        if (i == trig && aliasRef.size > 2) {{
            let _ = aliasRef.remove(at: aliasRef.size - 1)
            let _ = aliasRef.remove(at: aliasRef.size - 1)
        }}
    }}
    let capturedN = list.size
    var i: Int64 = 0
    var oobCount: Int64 = 0
    while (i < capturedN) {{
        try {{
            let v = list[i]
            h = mix(h, v + i)
            {"if (i == trig && aliasRef.size > 2) { let _ = aliasRef.remove(at: aliasRef.size - 1); let _ = aliasRef.remove(at: aliasRef.size - 1) }" if mut_mode == "alias" else ""}
            {"helperShrink(aliasRef, i, trig)" if mut_mode == "helper" else ""}
            {"fnMut(i)" if mut_mode == "closure" else ""}
            {"m.tick(i)" if mut_mode == "interface" else ""}
        }} catch (e: IndexOutOfBoundsException) {{
            oobCount += 1
            h = mix(h, 9999 + i)
        }}
        i += 1
    }}
    h = mix(h, oobCount * 100 + list.size)
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r1 = run({arr_len} + z, {shrink_at} + z)
    let r2 = run({arr_len} + z, 999 + z)
    println("cp1=${{r1}} cp2=${{r2}} final=${{mix(r1, r2)}}")
    return 0
}}
"""

    elif variant == "index_edge_overflow":
        # Test i+1, i-1, len-1, start+offset, negative indices, Int64.Max/Min overflow traps!
        step = rng.randint(1, 3)
        offset = rng.randint(-2, 3)
        return COMMON_HEADER + f"""
func run(n: Int64, start: Int64, off: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    let arr = Array<Int64>(n, {{ idx => idx * 13 + 5 }})
    // 1. i + 1, i - 1, len - 1, start + offset with explicit OOB catches
    var i: Int64 = start
    while (i <= n + 1) {{
        for (idx in [i, i + 1, i - 1, n - 1 - i, start + i + off]) {{
            try {{
                h = mix(h, arr[idx])
            }} catch (e: IndexOutOfBoundsException) {{
                h = mix(h, -777 - idx)
            }}
        }}
        i += {step}
    }}
    // 2. Signed Int64.Max / Int64.Min overflow traps + BCE interaction
    let big: Int64 = 9223372036854775806 + z
    let negBig: Int64 = -9223372036854775807 + z
    var d: Int64 = 0
    while (d < 4) {{
        try {{
            let x = big + d
            let idx = x - 9223372036854775806
            h = mix(h, arr[idx])
        }} catch (e: OverflowException) {{
            h = mix(h, 40001 + d)
        }} catch (e: IndexOutOfBoundsException) {{
            h = mix(h, 50001 + d)
        }}
        try {{
            let y = negBig - d
            h = mix(h, y & 0xff)
        }} catch (e: OverflowException) {{
            h = mix(h, 60001 + d)
        }}
        d += 1
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r1 = run({arr_len} + z, -1 + z, {offset} + z, z)
    let r2 = run(1 + z, 0 + z, 0 + z, z)
    println("cp1=${{r1}} cp2=${{r2}} final=${{mix(r1, r2)}}")
    return 0
}}
"""

    elif variant == "multi_edge_phi_bce":
        # Multi-edge match/switch PHIs, multiple loop exits, unreachable-ish branch patterns
        # (Directly attacks commits 7df22912ed & b1f2584f7a!)
        n_cases = rng.randint(4, 6)
        return COMMON_HEADER + f"""
func computeBound(sel: Int64, arrLen: Int64): Int64 {{
    return match (sel) {{
        case 0 => arrLen
        case 1 => arrLen - 1
        case 2 => arrLen / 2
        case 3 => arrLen + 1
        case _ => 2
    }}
}}

func run(arrLen: Int64, mode: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    let a = Array<Int64>(arrLen, {{ idx => idx * 19 + mode }})
    let b = Array<Int64>(arrLen, {{ idx => (arrLen - idx) * 7 }})
    let bound = computeBound(mode, arrLen)
    var i: Int64 = 0
    var exitTag: Int64 = 0
    while (i < bound) {{
        let pick: Int64 = match ((i + mode) % {n_cases}) {{
            case 0 =>
                try {{ a[i] }} catch (e: IndexOutOfBoundsException) {{ -11 }}
            case 1 =>
                if (i == arrLen - 2 && mode == 0) {{
                    exitTag = 101
                    break
                }}
                try {{ b[i] + a[arrLen - 1 - i] }} catch (e: IndexOutOfBoundsException) {{ -22 }}
            case 2 =>
                if (i == 3 && mode == 1) {{
                    exitTag = 202
                    break
                }}
                try {{ a[i] ^ b[i] }} catch (e: IndexOutOfBoundsException) {{ -33 }}
            case 3 =>
                try {{ a[i - 1] + b[i] }} catch (e: IndexOutOfBoundsException) {{ -44 }}
            case _ =>
                if (i > 4 && mode == 2) {{
                    exitTag = 303
                    break
                }}
                try {{ a[i] * 3 }} catch (e: IndexOutOfBoundsException) {{ -55 }}
        }}
        h = mix(h, pick + i * 17)
        i += 1
    }}
    h = mix(h, exitTag * 1000 + i)
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    var total: Int64 = 0
    var m: Int64 = 0
    while (m < 5) {{
        total = mix(total, run({arr_len} + z, m + z, z))
        m += 1
    }}
    println("cp1=${{total}} final=${{total}}")
    return 0
}}
"""

    elif variant == "gc_leaf_scc_barrier":
        # Attack gc-leaf-function SCC inference & Barrier CSE!
        # Mutual recursion f <-> g where g invokes closure/interface that triggers heavy GC + relocation
        # AND mutates/reads chains of heap references across those calls!
        depth = rng.randint(4, 8)
        mutate_ref = rng.choice([True, False])
        return COMMON_HEADER + f"""
class Cell {{
    public var val: Int64
    public var next: Option<Cell> = None
    public init(v: Int64) {{ this.val = v }}
}}

interface Trigger {{
    func fire(c: Cell, k: Int64): Int64
}}

class GCTrigger <: Trigger {{
    public let doMut: Bool
    public init(m: Bool) {{ this.doMut = m }}
    public func fire(c: Cell, k: Int64): Int64 {{
        let g = churnGC(6, true)
        if (this.doMut && (k % 2) == 0) {{
            let fresh = Cell(c.val + k + 100)
            fresh.next = c.next
            c.next = Some(fresh)
        }}
        return g
    }}
}}

// Mutual recursion SCC: pure-looking sccA calls sccB, sccB calls interface + closure!
func sccA(n: Int64, root: Cell, trig: Trigger, cb: (Cell) -> Int64): Int64 {{
    if (n <= 0) {{ return root.val }}
    let before = root.next
    let sub = sccB(n - 1, root, trig, cb)
    // Barrier CSE must NOT reuse stale/unrelocated ref across sccB!
    let after = root.next
    let bVal = match (before) {{ case Some(x) => x.val case None => -1 }}
    let aVal = match (after) {{ case Some(x) => x.val case None => -2 }}
    return mix(sub, bVal * 31 + aVal * 17 + root.val)
}}

func sccB(n: Int64, root: Cell, trig: Trigger, cb: (Cell) -> Int64): Int64 {{
    if (n <= 0) {{ return cb(root) }}
    let t = trig.fire(root, n)
    let r = sccA(n - 1, root, trig, cb)
    return mix(t, r + root.val)
}}

func run(z: Int64): Int64 {{
    var h: Int64 = {seed}
    let root = Cell(10 + z)
    let c1 = Cell(20 + z)
    let c2 = Cell(30 + z)
    c1.next = Some(c2)
    root.next = Some(c1)
    let trig: Trigger = GCTrigger({"true" if mutate_ref else "false"})
    let cb = {{ c: Cell =>
        let g = churnGC(4, true)
        let nVal = match (c.next) {{ case Some(x) => x.val case None => 0 }}
        return mix(g, c.val + nVal)
    }}
    // Test repeated reads of root.next around GC & mutation (Barrier CSE test)
    var i: Int64 = 0
    while (i < 5) {{
        let r0 = root.next
        let s = sccA({depth} + z, root, trig, cb)
        let r1 = root.next
        let v0 = match (r0) {{ case Some(x) => x.val case None => -5 }}
        let v1 = match (r1) {{ case Some(x) => x.val case None => -6 }}
        h = mix(mix(h, s), v0 * 7 + v1 * 13)
        i += 1
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run(z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    elif variant == "string_and_countdown":
        # String indexing + countdown loops + strided loops + nested BCE
        s_len = rng.randint(6, 20)
        chars = "".join(rng.choice("abcdefghijklmnopqrstuvwxyz0123456789") for _ in range(s_len))
        return COMMON_HEADER + f"""
func run(z: Int64): Int64 {{
    var h: Int64 = {seed}
    let s = "{chars}"
    let n = s.size + z
    // Countdown i >= 0
    var i: Int64 = n - 1
    while (i >= 0) {{
        h = mix(h, Int64(s[i]) * (i + 1))
        i -= 1
    }}
    // Countdown i > 0 with s[i - 1]
    var j: Int64 = n
    while (j > 0) {{
        h = mix(h, Int64(s[j - 1]) + j)
        j -= 1
    }}
    // Strided access with OOB check at tail
    var k: Int64 = 0
    while (k < n) {{
        try {{
            h = mix(h, Int64(s[k]) + Int64(s[k + 2]))
        }} catch (e: IndexOutOfBoundsException) {{
            h = mix(h, 8888 + k)
        }}
        k += 2
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run(z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    elif variant == "nested_2d_bce_and_alias":
        # 2D jagged array where inner array is replaced mid-loop via aliased outer array!
        return COMMON_HEADER + f"""
func swapRow(rows: Array<Array<Int64>>, idx: Int64): Unit {{
    rows[idx] = Array<Int64>(1, repeat: 999)
}}

func run(n: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    let rows = Array<Array<Int64>>(4, {{ r => Array<Int64>(if (r == 2) {{ 0 }} else {{ n + r }}, {{ c => r * 100 + c }}) }})
    let aliasRows = rows
    var r: Int64 = 0
    while (r < rows.size) {{
        var c: Int64 = 0
        while (c < n) {{
            try {{
                let v = rows[r][c]
                h = mix(h, v + r * 7 + c)
                if (r == 1 && c == 2) {{
                    swapRow(aliasRows, 1)
                }}
            }} catch (e: IndexOutOfBoundsException) {{
                h = mix(h, -3000 - r * 10 - c)
            }}
            c += 1
        }}
        r += 1
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run({arr_len} + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    else:  # barrier_cse_across_call
        # Barrier CSE + TBAA/alias invalidation across opaque interface/closure call & GC
        return COMMON_HEADER + f"""
class Node {{
    public var v: Int64
    public var child: Option<Node> = None
    public init(v: Int64) {{ this.v = v }}
}}

interface Hook {{
    func run(n: Node, step: Int64): Int64
}}

class MutHook <: Hook {{
    public func run(n: Node, step: Int64): Int64 {{
        let g = churnGC(4, true)
        if ((step % 2) == 0) {{
            n.child = Some(Node(step * 17 + 3))
        }}
        return g
    }}
}}

class ReadOnlyHook <: Hook {{
    public func run(n: Node, step: Int64): Int64 {{
        return churnGC(3, true) ^ n.v
    }}
}}

func run(z: Int64): Int64 {{
    var h: Int64 = {seed}
    let root = Node(1 + z)
    root.child = Some(Node(2 + z))
    let hooks: Array<Hook> = [MutHook(), ReadOnlyHook()]
    var i: Int64 = 0
    while (i < 10) {{
        let c0 = root.child
        let g = hooks[i % hooks.size].run(root, i)
        let c1 = root.child
        let v0 = match (c0) {{ case Some(x) => x.v case None => -1 }}
        let v1 = match (c1) {{ case Some(x) => x.v case None => -2 }}
        let same = match ((c0, c1)) {{
            case (Some(a), Some(b)) => if (refEq(a, b)) {{ 1 }} else {{ 0 }}
            case _ => 2
        }}
        h = mix(mix(h, g), v0 * 13 + v1 * 29 + same * 101)
        i += 1
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run(z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""


# =============================================================================
# FAMILY 3: Inline MTable/PIC (C1) + ThinLTO WPD (C7) + Generics
# =============================================================================
def gen_fam3_mtable_wpd(rng: random.Random, seed: int, forced_variant: Optional[str] = None) -> str:
    variant = forced_variant if forced_variant is not None else rng.choice(["poly_hierarchy_pic", "generic_iface_extend", "closed_vs_open_wpd", "casts_and_match_type", "diamond_iface_default", "cold_new_subclass_pic", "lto_full_single_i64_arraybase", "struct_iface_default_mut"])
    if variant == "lto_full_single_i64_arraybase":
        return _tpl_lto_full_single_i64_arraybase(rng, seed)
    if variant == "struct_iface_default_mut":
        return _tpl_struct_iface_default_mut(rng, seed)
    n_iters = rng.randint(15, 35)
    gc_mid = rng.choice([True, False])

    if variant == "poly_hierarchy_pic":
        # Multi-level open class + multiple interfaces + default methods + mono/bi/megamorphic loops
        hot_ratio = rng.choice([1, 2, 5, 10])
        return COMMON_HEADER + f"""
interface ICalc {{
    func calc(x: Int64): Int64
    func tag(): Int64 {{ return 100 }}
}}

interface IExtra <: ICalc {{
    func bonus(x: Int64): Int64 {{ return this.calc(x) + 7 }}
}}

open class Base <: IExtra {{
    public var seed: Int64
    public init(s: Int64) {{ this.seed = s }}
    public open func calc(x: Int64): Int64 {{ return x + this.seed }}
    public open func tag(): Int64 {{ return 1 }}
}}

open class MidA <: Base {{
    public init(s: Int64) {{ super(s) }}
    public override open func calc(x: Int64): Int64 {{ return x * 2 + this.seed }}
    public override open func tag(): Int64 {{ return 2 }}
}}

class LeafA1 <: MidA {{
    public var extra: Int64
    public init(s: Int64, e: Int64) {{ super(s); this.extra = e }}
    public override func calc(x: Int64): Int64 {{ return x * 3 + this.seed + this.extra }}
}}

class LeafA2 <: MidA {{
    public init(s: Int64) {{ super(s) }}
    public override func tag(): Int64 {{ return 22 }}
    public override func bonus(x: Int64): Int64 {{ return this.calc(x) + 99 }}
}}

class MidB <: Base {{
    public init(s: Int64) {{ super(s) }}
    public override func calc(x: Int64): Int64 {{ return (x ^ this.seed) + 5 }}
    public override func tag(): Int64 {{ return 3 }}
}}

class Standalone <: ICalc {{
    public let k: Int64
    public init(k: Int64) {{ this.k = k }}
    public func calc(x: Int64): Int64 {{ return x * 5 - this.k }}
}}

func invokeIface(items: Array<ICalc>, n: Int64): Int64 {{
    var h: Int64 = {seed}
    var i: Int64 = 0
    while (i < n) {{
        let obj = items[i % items.size]
        h = mix(h, obj.calc(i) + obj.tag() * 17)
        {"if (i == n / 2) { h = mix(h, churnGC(3, false)) }" if gc_mid else ""}
        i += 1
    }}
    return h
}}

func invokeBase(items: Array<Base>, n: Int64): Int64 {{
    var h: Int64 = {seed + 7}
    var i: Int64 = 0
    while (i < n) {{
        let obj = items[i % items.size]
        h = mix(h, obj.calc(i) + obj.bonus(i) + obj.tag())
        i += 1
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    // 1. Monomorphic
    let mono: Array<ICalc> = [LeafA1(3 + z, 5), LeafA1(4 + z, 6)]
    // 2. Bimorphic (hot/cold skewed)
    let biList = ArrayList<ICalc>()
    var k: Int64 = 0
    while (k < {hot_ratio + 1}) {{
        if (k == {hot_ratio}) {{ biList.add(Standalone(9 + z)) }} else {{ biList.add(LeafA2(k + z)) }}
        k += 1
    }}
    let bi = biList.toArray()
    // 3. Megamorphic
    let mega: Array<ICalc> = [Base(1 + z), MidA(2), LeafA1(3, 4), LeafA2(5), MidB(6), Standalone(7)]
    let bases: Array<Base> = [Base(1 + z), MidA(2), LeafA1(3, 4), LeafA2(5), MidB(6)]
    let r1 = invokeIface(mono, {n_iters} + z)
    let r2 = invokeIface(bi, {n_iters} + z)
    let r3 = invokeIface(mega, {n_iters} + z)
    let r4 = invokeBase(bases, {n_iters} + z)
    println("cp1=${{r1}} cp2=${{r2}} cp3=${{r3}} cp4=${{r4}} final=${{mix(mix(r1, r2), mix(r3, r4))}}")
    return 0
}}
"""

    elif variant == "generic_iface_extend":
        # Generic classes implementing interfaces + extend on struct & class + generic bounds
        return COMMON_HEADER + f"""
interface Measurable {{
    func measure(scale: Int64): Int64
    func kind(): Int64 {{ return 10 }}
}}

struct Vec2 {{
    public let x: Int64
    public let y: Int64
    public init(x: Int64, y: Int64) {{ this.x = x; this.y = y }}
}}

extend Vec2 <: Measurable {{
    public func measure(scale: Int64): Int64 {{ return (this.x + this.y) * scale }}
    public func kind(): Int64 {{ return 42 }}
}}

extend Int64 <: Measurable {{
    public func measure(scale: Int64): Int64 {{ return this * scale + 1 }}
}}

class GenBox<T> <: Measurable where T <: Measurable {{
    public var payload: T
    public var bias: Int64
    public init(p: T, b: Int64) {{ this.payload = p; this.bias = b }}
    public func measure(scale: Int64): Int64 {{
        return this.payload.measure(scale) + this.bias
    }}
    public func kind(): Int64 {{ return this.payload.kind() + 100 }}
}}

func applyGeneric<T>(x: T, scale: Int64): Int64 where T <: Measurable {{
    return x.measure(scale) * 3 + x.kind()
}}

func run(z: Int64): Int64 {{
    var h: Int64 = {seed}
    let v = Vec2(3 + z, 5)
    let g1 = GenBox<Vec2>(v, 7)
    let g2 = GenBox<Int64>(11 + z, 13)
    let g3 = GenBox<GenBox<Vec2>>(g1, 17)
    let arr: Array<Measurable> = [v, 9 + z, g1, g2, g3]
    var i: Int64 = 0
    while (i < {n_iters}) {{
        let item = arr[i % arr.size]
        h = mix(h, item.measure(i + 1) + item.kind())
        i += 1
    }}
    {"h = mix(h, churnGC(4, true))" if gc_mid else ""}
    h = mix(h, applyGeneric<Vec2>(v, 4))
    h = mix(h, applyGeneric<Int64>(8 + z, 5))
    h = mix(h, applyGeneric<GenBox<Vec2>>(g1, 6))
    h = mix(h, applyGeneric<GenBox<GenBox<Vec2>>>(g3, 2))
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run(z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    elif variant == "closed_vs_open_wpd":
        # Specifically targets ThinLTO WPD (single-impl interface, closed class hierarchy,
        # virtual method with only 1 override vs 2 overrides, abstract base class)
        return COMMON_HEADER + f"""
interface SingleImplIface {{
    func onlyMethod(x: Int64): Int64
}}

class OnlyImpl <: SingleImplIface {{
    public var v: Int64
    public init(v: Int64) {{ this.v = v }}
    public func onlyMethod(x: Int64): Int64 {{ return x * 7 + this.v }}
}}

abstract class AbstractBase {{
    public func absOp(x: Int64): Int64
    public open func defaultOp(x: Int64): Int64 {{ return x + 11 }}
}}

class ConcreteSingle <: AbstractBase {{
    public let c: Int64
    public init(c: Int64) {{ this.c = c }}
    public override func absOp(x: Int64): Int64 {{ return x * this.c + 3 }}
}}

open class TwoImplBase {{
    public open func op(x: Int64): Int64 {{ return x + 1 }}
}}

class Sub1 <: TwoImplBase {{
    public override func op(x: Int64): Int64 {{ return x * 2 + 5 }}
}}

class Sub2 <: TwoImplBase {{
    public override func op(x: Int64): Int64 {{ return x * 3 - 2 }}
}}

func callSingleIface(s: SingleImplIface, n: Int64): Int64 {{
    var acc: Int64 = 0
    var i: Int64 = 0
    while (i < n) {{ acc = mix(acc, s.onlyMethod(i)); i += 1 }}
    return acc
}}

func callAbs(a: AbstractBase, n: Int64): Int64 {{
    var acc: Int64 = 0
    var i: Int64 = 0
    while (i < n) {{ acc = mix(acc, a.absOp(i) + a.defaultOp(i)); i += 1 }}
    return acc
}}

func callTwo(xs: Array<TwoImplBase>, n: Int64): Int64 {{
    var acc: Int64 = 0
    var i: Int64 = 0
    while (i < n) {{ acc = mix(acc, xs[i % xs.size].op(i)); i += 1 }}
    return acc
}}

main(): Int64 {{
    let z = opaqueZero()
    let r1 = callSingleIface(OnlyImpl(9 + z), {n_iters})
    let r2 = callAbs(ConcreteSingle(4 + z), {n_iters})
    let r3 = callTwo([TwoImplBase(), Sub1(), Sub2()], {n_iters})
    println("cp1=${{r1}} cp2=${{r2}} cp3=${{r3}} final=${{mix(mix(r1, r2), r3)}}")
    return 0
}}
"""

    elif variant == "casts_and_match_type":
        # Mix is / as / type-pattern match with virtual calls & GC
        return COMMON_HEADER + f"""
interface Tag {{
    func id(): Int64
}}

open class A <: Tag {{
    public var a: Int64
    public init(a: Int64) {{ this.a = a }}
    public open func id(): Int64 {{ return 1 + this.a }}
}}

class B <: A {{
    public var b: Int64
    public init(a: Int64, b: Int64) {{ super(a); this.b = b }}
    public override func id(): Int64 {{ return 10 + this.a + this.b }}
}}

class C <: Tag {{
    public var c: Int64
    public init(c: Int64) {{ this.c = c }}
    public func id(): Int64 {{ return 100 + this.c }}
}}

func run(z: Int64): Int64 {{
    var h: Int64 = {seed}
    let objs: Array<Tag> = [A(1 + z), B(2, 3), C(4), B(5, 6), A(7)]
    var i: Int64 = 0
    while (i < {n_iters}) {{
        let o = objs[i % objs.size]
        let isA = if (o is A) {{ 1 }} else {{ 0 }}
        let isB = if (o is B) {{ 2 }} else {{ 0 }}
        let asB = match (o as B) {{ case Some(x) => x.b * 13 case None => -1 }}
        let mt = match (o) {{
            case x: B => x.a * 7 + x.b * 11
            case x: A => x.a * 5
            case x: C => x.c * 19
            case _ => 0
        }}
        {"if (i == 7) { h = mix(h, churnGC(3, true)) }" if gc_mid else ""}
        h = mix(h, o.id() + isA + isB + asB + mt)
        i += 1
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run(z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    elif variant == "diamond_iface_default":
        # Diamond interface hierarchy + multiple inheritance + generic constraints
        return COMMON_HEADER + f"""
interface I0 {{
    func base(x: Int64): Int64
    func d0(x: Int64): Int64 {{ return this.base(x) + 1 }}
}}

interface I1 <: I0 {{
    func d1(x: Int64): Int64 {{ return this.d0(x) * 2 }}
}}

interface I2 <: I0 {{
    func d2(x: Int64): Int64 {{ return this.d0(x) + 17 }}
}}

open class DiamondA <: I1 & I2 {{
    public let k: Int64
    public init(k: Int64) {{ this.k = k }}
    public open func base(x: Int64): Int64 {{ return x + this.k }}
    public open func d0(x: Int64): Int64 {{ return this.base(x) + 1 }}
}}

class DiamondB <: DiamondA {{
    public init(k: Int64) {{ super(k) }}
    public override func base(x: Int64): Int64 {{ return x * 3 + this.k }}
    public override func d1(x: Int64): Int64 {{ return this.base(x) + 55 }}
}}

func useBoth<T>(obj: T, x: Int64): Int64 where T <: I1 & I2 {{
    return obj.d0(x) + obj.d1(x) + obj.d2(x)
}}

main(): Int64 {{
    let z = opaqueZero()
    let da = DiamondA(3 + z)
    let db = DiamondB(5 + z)
    let a0: Array<I0> = [da, db]
    let a1: Array<I1> = [da, db]
    let a2: Array<I2> = [da, db]
    var h: Int64 = {seed}
    var i: Int64 = 0
    while (i < {n_iters}) {{
        let idx = i % 2
        h = mix(h, a0[idx].d0(i) + a1[idx].d1(i) + a2[idx].d2(i))
        i += 1
    }}
    h = mix(h, useBoth<DiamondA>(da, 9) + useBoth<DiamondB>(db, 9))
    println("cp1=${{h}} final=${{h}}")
    return 0
}}
"""

    else:  # cold_new_subclass_pic
        # Warm PIC for 200 iters on SubA, then cold switch to SubB and SubC!
        return COMMON_HEADER + f"""
interface Op {{
    func eval(x: Int64): Int64
}}

class SubA <: Op {{
    public let bias: Int64
    public init(b: Int64) {{ this.bias = b }}
    public func eval(x: Int64): Int64 {{ return x * 2 + this.bias }}
}}

class SubB <: Op {{
    public let bias: Int64
    public init(b: Int64) {{ this.bias = b }}
    public func eval(x: Int64): Int64 {{ return x * 5 - this.bias }}
}}

class SubC <: Op {{
    public let bias: Int64
    public init(b: Int64) {{ this.bias = b }}
    public func eval(x: Int64): Int64 {{ return (x ^ this.bias) + 13 }}
}}

func runHotCold(n: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    let a: Op = SubA(3 + z)
    let b: Op = SubB(7 + z)
    let c: Op = SubC(11 + z)
    var i: Int64 = 0
    while (i < n) {{
        let cur: Op = if (i < n - 4) {{ a }} else if (i < n - 2) {{ b }} else {{ c }}
        h = mix(h, cur.eval(i))
        i += 1
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = runHotCold(120 + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""


# =============================================================================
# FAMILY 4: Closed-Method & Scalar-Aggregate Register ABI (C3) + CJGCStatepoint
# =============================================================================
def gen_fam4_abi_statepoint(rng: random.Random, seed: int, forced_variant: Optional[str] = None) -> str:
    variant = forced_variant if forced_variant is not None else rng.choice(["mixed_struct_abi", "option_struct_gc", "tuple_return_rec", "array_of_mixed_structs", "nested_struct_option_abi", "exception_across_abi_return", "c8_agg_escape_option_struct_atomic"])
    if variant == "c8_agg_escape_option_struct_atomic":
        return _tpl_c8_agg_escape_option_struct_atomic(rng, seed)
    depth = rng.randint(4, 10)
    loops = rng.randint(5, 12)

    if variant == "mixed_struct_abi":
        # Small 1-3 field structs with {Ref, Int64}, {Int64, Ref}, {Ref, Int64, Ref}
        # passed & returned across non-inlined interface + recursive calls with heavy GC!
        return COMMON_HEADER + f"""
class Payload {{
    public var v: Int64
    public var tag: Int64
    public init(v: Int64, t: Int64) {{ this.v = v; this.tag = t }}
}}

struct S1R {{
    public let r: Payload
    public init(r: Payload) {{ this.r = r }}
}}

struct S2RI {{
    public var r: Payload
    public var n: Int64
    public init(r: Payload, n: Int64) {{ this.r = r; this.n = n }}
    public mut func bump(d: Int64): Unit {{ this.n += d }}
}}

struct S2IR {{
    public let n: Int64
    public let r: Payload
    public init(n: Int64, r: Payload) {{ this.n = n; this.r = r }}
}}

struct S3RIR {{
    public let a: Payload
    public let mid: Int64
    public let b: Payload
    public init(a: Payload, mid: Int64, b: Payload) {{ this.a = a; this.mid = mid; this.b = b }}
}}

interface AbiPipe {{
    func stepRI(s: S2RI, k: Int64): S2IR
    func step3(s: S3RIR, k: Int64): S3RIR
}}

class PipeA <: AbiPipe {{
    public func stepRI(s: S2RI, k: Int64): S2IR {{
        var cur = s
        cur.bump(k)
        if ((k % 2) == 0) {{ let _ = churnGC(3, true) }}
        return S2IR(cur.n + cur.r.v, Payload(cur.r.v + 1, cur.r.tag + k))
    }}
    public func step3(s: S3RIR, k: Int64): S3RIR {{
        let _ = churnGC(2, false)
        return S3RIR(s.b, s.mid + s.a.v + k, Payload(s.a.v + s.b.v, k))
    }}
}}

class PipeB <: AbiPipe {{
    public func stepRI(s: S2RI, k: Int64): S2IR {{
        let _ = churnGC(2, true)
        return S2IR(s.n * 2 - k, s.r)
    }}
    public func step3(s: S3RIR, k: Int64): S3RIR {{
        return S3RIR(Payload(s.mid, s.a.tag), s.mid + 1, s.a)
    }}
}}

func recAbi(d: Int64, s: S3RIR, pipes: Array<AbiPipe>): S3RIR {{
    if (d <= 0) {{ return s }}
    let p = pipes[d % pipes.size]
    let ri = S2RI(s.a, s.mid + d)
    let ir = p.stepRI(ri, d)
    // Keep s.a, s.b, ir.r ALL live across GC safepoint and recursive call!
    let _ = churnGC(3, true)
    let nextS = p.step3(S3RIR(ir.r, ir.n, s.b), d)
    let sub = recAbi(d - 1, nextS, pipes)
    // Re-read original s.a, s.b and ir.r AFTER recursive call + GC!
    return S3RIR(sub.a, mix(sub.mid, s.a.v + s.b.v + ir.r.v + ir.n), sub.b)
}}

main(): Int64 {{
    let z = opaqueZero()
    let pipes: Array<AbiPipe> = [PipeA(), PipeB()]
    let initS = S3RIR(Payload(10 + z, 1), 5, Payload(20 + z, 2))
    let out = recAbi({depth} + z, initS, pipes)
    let s1 = S1R(out.a)
    let h = mix(mix(out.mid, s1.r.v + s1.r.tag), out.b.v + out.b.tag)
    println("cp1=${{h}} final=${{h}}")
    return 0
}}
"""

    elif variant == "option_struct_gc":
        # Option<Struct>, Option<Ref>, Option<MixedStruct> returned across GC safepoints
        return COMMON_HEADER + f"""
class Box {{
    public var x: Int64
    public init(x: Int64) {{ this.x = x }}
}}

struct PairRef {{
    public let b: Box
    public let k: Int64
    public init(b: Box, k: Int64) {{ this.b = b; this.k = k }}
}}

interface Maker {{
    func makeOpt(i: Int64): Option<PairRef>
    func makeOptBox(i: Int64): Option<Box>
}}

class Maker1 <: Maker {{
    public func makeOpt(i: Int64): Option<PairRef> {{
        if ((i % 3) == 0) {{ return None }}
        let b = Box(i * 11 + 3)
        let _ = churnGC(2, true)
        return Some(PairRef(b, i * 5))
    }}
    public func makeOptBox(i: Int64): Option<Box> {{
        if ((i % 2) == 0) {{ return Some(Box(i * 7)) }}
        return None
    }}
}}

class Maker2 <: Maker {{
    public func makeOpt(i: Int64): Option<PairRef> {{
        let _ = churnGC(2, false)
        return Some(PairRef(Box(i + 100), -i))
    }}
    public func makeOptBox(i: Int64): Option<Box> {{
        return Some(Box(i + 50))
    }}
}}

func run(n: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    let makers: Array<Maker> = [Maker1(), Maker2()]
    var i: Int64 = 0
    while (i < n) {{
        let m = makers[i % makers.size]
        let o1 = m.makeOpt(i + z)
        let o2 = m.makeOptBox(i + z)
        // Force GC while both Option<PairRef> and Option<Box> are live in SSA/registers!
        let g = churnGC(4, true)
        let v1 = match (o1) {{
            case Some(pr) => pr.b.x * 13 + pr.k
            case None => -17
        }}
        let v2 = match (o2) {{
            case Some(b) => b.x * 19
            case None => -23
        }}
        h = mix(h, mix(g, v1 + v2))
        i += 1
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run({loops} + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    elif variant == "tuple_return_rec":
        # Tuples (Node, Int64, Node) and Option<(Node, Int64)> returned across loops + recursion + GC
        return COMMON_HEADER + f"""
class Node {{
    public var v: Int64
    public init(v: Int64) {{ this.v = v }}
}}

interface TupFn {{
    func eval(a: Node, k: Int64, b: Node): (Node, Int64, Node)
}}

class TupImpl1 <: TupFn {{
    public func eval(a: Node, k: Int64, b: Node): (Node, Int64, Node) {{
        let _ = churnGC(2, true)
        return (Node(a.v + k), a.v * 3 + b.v, a)
    }}
}}

class TupImpl2 <: TupFn {{
    public func eval(a: Node, k: Int64, b: Node): (Node, Int64, Node) {{
        return (b, k * 7 + a.v, Node(b.v + 1))
    }}
}}

func walk(d: Int64, t: (Node, Int64, Node), fns: Array<TupFn>): (Node, Int64, Node) {{
    if (d <= 0) {{ return t }}
    let (n1, acc, n2) = t
    let f = fns[d % fns.size]
    let mid = f.eval(n1, d, n2)
    let _ = churnGC(3, true)
    let sub = walk(d - 1, mid, fns)
    let (s1, sacc, s2) = sub
    return (s1, mix(mix(acc, sacc), n1.v + n2.v + mid[0].v + mid[2].v), s2)
}}

main(): Int64 {{
    let z = opaqueZero()
    let fns: Array<TupFn> = [TupImpl1(), TupImpl2()]
    let res = walk({depth} + z, (Node(3 + z), 1, Node(9 + z)), fns)
    let h = mix(res[1], res[0].v * 29 + res[2].v)
    println("cp1=${{h}} final=${{h}}")
    return 0
}}
"""

    elif variant == "array_of_mixed_structs":
        # Array<MixedStruct> read/written across GC cycles + scalar-aggregate returns
        return COMMON_HEADER + f"""
class Item {{
    public var v: Int64
    public init(v: Int64) {{ this.v = v }}
}}

struct Entry {{
    public var key: Int64
    public var item: Item
    public var flag: Bool
    public init(k: Int64, it: Item, f: Bool) {{
        this.key = k; this.item = it; this.flag = f
    }}
}}

func transform(e: Entry, delta: Int64): Entry {{
    let _ = churnGC(2, (delta % 2) == 0)
    return Entry(e.key + delta, Item(e.item.v + delta), !e.flag)
}}

func run(n: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    let arr = Array<Entry>(n, {{ i => Entry(i + z, Item(i * 5 + 1), (i % 2) == 0) }})
    var i: Int64 = 0
    while (i < n) {{
        let old = arr[i]
        let upd = transform(old, i + 1)
        arr[i] = upd
        // Both old.item and upd.item live across GC!
        let _ = churnGC(2, true)
        h = mix(h, old.key + old.item.v + upd.key * 3 + upd.item.v * 7 + (if (upd.flag) {{ 1 }} else {{ 0 }}))
        i += 1
    }}
    for (e in arr) {{
        h = mix(h, e.key + e.item.v + (if (e.flag) {{ 11 }} else {{ 0 }}))
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run({loops} + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    elif variant == "nested_struct_option_abi":
        # Deeply nested scalar-aggregate structs + Option<Outer> returned across mutual recursion & GC
        return COMMON_HEADER + f"""
class Node {{
    public var v: Int64
    public init(v: Int64) {{ this.v = v }}
}}

struct InnerS {{
    public let n: Node
    public let tag: Int32
    public init(n: Node, t: Int32) {{ this.n = n; this.tag = t }}
}}

struct OuterS {{
    public let a: InnerS
    public let b: InnerS
    public let ok: Bool
    public init(a: InnerS, b: InnerS, ok: Bool) {{ this.a = a; this.b = b; this.ok = ok }}
}}

func stepA(d: Int64, cur: OuterS): Option<OuterS> {{
    if (d <= 0) {{ return Some(cur) }}
    let _ = churnGC(2, true)
    match (stepB(d - 1, OuterS(cur.b, InnerS(Node(cur.a.n.v + d), cur.a.tag + Int32(1)), !cur.ok))) {{
        case Some(res) =>
            return Some(OuterS(res.a, InnerS(Node(res.b.n.v + cur.a.n.v), res.b.tag), res.ok))
        case None =>
            return Some(cur)
    }}
}}

func stepB(d: Int64, cur: OuterS): Option<OuterS> {{
    if (d <= 0) {{ return None }}
    let _ = churnGC(2, false)
    return stepA(d - 1, cur)
}}

main(): Int64 {{
    let z = opaqueZero()
    let initO = OuterS(InnerS(Node(3 + z), Int32(1)), InnerS(Node(7 + z), Int32(2)), true)
    let res = stepA({depth} + z, initO)
    let h = match (res) {{
        case Some(o) => mix(o.a.n.v * 13 + Int64(o.a.tag), o.b.n.v * 17 + Int64(o.b.tag) + (if (o.ok) {{ 1 }} else {{ 0 }}))
        case None => -1
    }}
    println("cp1=${{h}} final=${{h}}")
    return 0
}}
"""

    else:  # exception_across_abi_return
        # Mixed {Ref, Int64} struct returned by throwing function, caller holds live structs across catch + GC!
        return COMMON_HEADER + f"""
class RefVal {{
    public var v: Int64
    public init(v: Int64) {{ this.v = v }}
}}

struct Mixed {{
    public let r: RefVal
    public let k: Int64
    public init(r: RefVal, k: Int64) {{ this.r = r; this.k = k }}
}}

class AbiErr <: Exception {{
    public let code: Int64
    public init(c: Int64) {{ super("abi"); this.code = c }}
}}

func mayFail(m: Mixed, i: Int64): Mixed {{
    let _ = churnGC(2, true)
    if ((i % 3) == 1) {{
        throw AbiErr(m.k + m.r.v + i)
    }}
    return Mixed(RefVal(m.r.v + i), m.k + 1)
}}

func run(n: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    var live = Mixed(RefVal(10 + z), 1)
    var i: Int64 = 0
    while (i < n) {{
        let before = Mixed(RefVal(i * 3 + 5), i)
        try {{
            let out = mayFail(before, i)
            live = out
            h = mix(h, out.r.v + out.k + before.r.v)
        }} catch (e: AbiErr) {{
            // Both `live` and `before` MUST survive GC inside catch landingpad!
            let g = churnGC(4, true)
            h = mix(mix(h, g), e.code + live.r.v + live.k + before.r.v + before.k)
        }}
        i += 1
    }}
    return mix(h, live.r.v + live.k)
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run({loops} + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""


# =============================================================================
# FAMILY 5: Inline TLAB (C6) + C2N Stack Growth + M:N Concurrency
# =============================================================================
def gen_fam5_tlab_stack_conc(rng: random.Random, seed: int, forced_variant: Optional[str] = None) -> str:
    variant = forced_variant if forced_variant is not None else rng.choice(["tlab_dyn_arrays", "deep_stack_c2n", "spawn_tlab_c2n_gc", "large_and_zero_tlab_mix", "huge_array_oom_preservation"])
    if variant == "huge_array_oom_preservation":
        return _tpl_huge_array_oom_preservation(rng, seed)

    if variant == "tlab_dyn_arrays":
        # Dynamic-length array/generic/tuple allocations: 0, 1, 7, 16, 1024, negative, huge
        sizes = [0, 1, 7, 15, 16, 17, 63, 64, 255, 1024, rng.choice([2048, 4096])]
        sizes_lit = ", ".join(str(x) for x in sizes)
        return COMMON_HEADER + f"""
class Elem {{
    public var v: Int64
    public init(v: Int64) {{ this.v = v }}
}}

class GenPair<A, B> {{
    public let a: A
    public let b: B
    public init(a: A, b: B) {{ this.a = a; this.b = b }}
}}

func run(z: Int64): Int64 {{
    var h: Int64 = {seed}
    let sizes: Array<Int64> = [{sizes_lit}]
    for (rawSz in sizes) {{
        let sz = rawSz + z
        let aInt = Array<Int64>(sz, repeat: sz + 3)
        let aObj = Array<Elem>(sz, {{ i => Elem(i + sz) }})
        if (sz > 0) {{
            h = mix(h, aInt[0] + aInt[sz - 1] + aObj[0].v + aObj[sz - 1].v)
        }} else {{
            h = mix(h, aInt.size + aObj.size + 77)
        }}
        let gp = GenPair<Int64, Elem>(sz, Elem(sz * 2))
        let tup = (sz, gp.b, sz + 1)
        h = mix(h, gp.a + tup[1].v + tup[2])
    }}
    // Negative lengths expecting exception
    for (neg in [-1, -16, -1024]) {{
        let n = neg + z
        try {{
            let bad = Array<Int64>(n, repeat: 0)
            h = mix(h, bad.size + 99999)
        }} catch (e: Exception) {{
            h = mix(h, 5555 - n)
        }}
    }}
    // Burst small allocations to force multiple TLAB refills + GC
    var k: Int64 = 0
    while (k < 600) {{
        let e = Elem(k)
        if ((k % 128) == 0) {{ gc(heavy: false) }}
        h = mix(h, e.v)
        k += 1
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run(z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    elif variant == "deep_stack_c2n":
        # Deep recursion crossing 16 KiB / 32 KiB / 64 KiB stack boundaries + C2N foreign calls + GC!
        depth = rng.choice([180, 320, 480])
        return COMMON_HEADER + f"""
foreign func getpid(): Int32
foreign func abs(x: Int32): Int32

class FrameObj {{
    public var depth: Int64
    public var val: Int64
    public init(d: Int64, v: Int64) {{ this.depth = d; this.val = v }}
}}

// Large frame locals to force multiple stack-segment growths across 16KB/32KB/64KB
func deepWalk(d: Int64, acc: Int64, hold: FrameObj): Int64 {{
    let a0 = d + 1; let a1 = d + 2; let a2 = d + 3; let a3 = d + 4
    let a4 = d + 5; let a5 = d + 6; let a6 = d + 7; let a7 = d + 8
    let localObj = FrameObj(d, (acc ^ a0) & 0xffff)
    if (d <= 0) {{
        let p = unsafe {{ getpid() }}
        let q = unsafe {{ abs(Int32(-42)) }}
        gc(heavy: false)
        let pidOk = if (p > 0) {{ 1 }} else {{ 0 }}
        return mix(acc, Int64(q) + pidOk + hold.depth + localObj.val)
    }}
    var cur = acc
    if ((d % 64) == 0) {{
        let q = unsafe {{ abs(Int32(-Int32(d & 0xff))) }}
        cur = mix(cur, Int64(q))
        gc(heavy: false)
    }}
    let sub = deepWalk(d - 1, mix(cur, a0 + a1 + a2 + a3 + a4 + a5 + a6 + a7), localObj)
    // Re-check live refs and stack locals on unwind across stack shrink/growth boundary!
    return mix(sub, hold.depth + hold.val + localObj.depth + localObj.val + a7)
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = deepWalk({depth} + z, {seed}, FrameObj(999, 123))
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    elif variant == "spawn_tlab_c2n_gc":
        # M:N spawned coroutines doing TLAB allocations + deep recursion + C2N + GC
        # Deterministic aggregation via per-worker Future<Int64> joined in index order!
        n_workers = rng.randint(4, 10)
        rec_depth = rng.choice([120, 220, 300])
        return "import std.sync.AtomicInt64\n" + COMMON_HEADER + f"""
foreign func getpid(): Int32
foreign func abs(x: Int32): Int32

class Msg {{
    public var wid: Int64
    public var seq: Int64
    public init(w: Int64, s: Int64) {{ this.wid = w; this.seq = s }}
}}

func workerDeep(wid: Int64, d: Int64, h0: Int64): Int64 {{
    let m = Msg(wid, d)
    let x1 = d * 3 + wid; let x2 = d * 5 + 1; let x3 = d * 7 + 2; let x4 = d * 11 + 3
    if (d <= 0) {{
        let p = unsafe {{ getpid() }}
        let q = unsafe {{ abs(Int32(-Int32(wid + 1))) }}
        let ok = if (p > 0) {{ 1 }} else {{ 0 }}
        return mix(h0, Int64(q) + ok + m.wid + m.seq)
    }}
    var h = h0
    if ((d % 40) == 0) {{
        let arr = Array<Int64>(32, repeat: wid + d)
        h = mix(h, arr[0] + arr[31])
        if ((d % 80) == 0) {{ gc(heavy: false) }}
    }}
    let sub = workerDeep(wid, d - 1, mix(h, x1 + x2 + x3 + x4))
    return mix(sub, m.wid * 13 + m.seq + x4)
}}

main(): Int64 {{
    let z = opaqueZero()
    let counter = AtomicInt64(0)
    let nW: Int64 = {n_workers} + z
    let futs = ArrayList<Future<Int64>>()
    var w: Int64 = 0
    while (w < nW) {{
        let myId = w
        let f = spawn {{
            let r = workerDeep(myId, {rec_depth} + z, {seed} + myId * 97)
            counter.fetchAdd(1)
            return r
        }}
        futs.add(f)
        w += 1
    }}
    var total: Int64 = {seed}
    var i: Int64 = 0
    while (i < futs.size) {{
        total = mix(total, futs[i].get())
        i += 1
    }}
    total = mix(total, counter.load())
    println("cp1=${{total}} final=${{total}}")
    return 0
}}
"""

    else:  # large_and_zero_tlab_mix
        # Alternating zero, tiny, TLAB-boundary, and large (>TLAB) allocations across spawned coroutines + GC
        n_workers = rng.randint(4, 8)
        return COMMON_HEADER + f"""
foreign func abs(x: Int32): Int32

main(): Int64 {{
    let z = opaqueZero()
    let futs = ArrayList<Future<Int64>>()
    let sizes: Array<Int64> = [0, 1, 7, 16, 64, 512, 1024, 4096, 16384]
    var w: Int64 = 0
    while (w < {n_workers} + z) {{
        let myId = w
        futs.add(spawn {{
            var h: Int64 = {seed} + myId * 31
            for (raw in sizes) {{
                let sz = raw + z
                let a = Array<Int64>(sz, repeat: myId + sz)
                let q = unsafe {{ abs(Int32(-Int32((myId + sz) & 0xff))) }}
                if (sz > 0) {{
                    h = mix(h, a[0] + a[sz - 1] + Int64(q))
                }} else {{
                    h = mix(h, a.size + Int64(q))
                }}
            }}
            if ((myId % 2) == 0) {{ gc(heavy: true) }}
            return h
        }})
        w += 1
    }}
    var total: Int64 = {seed}
    for (f in futs) {{ total = mix(total, f.get()) }}
    println("cp1=${{total}} final=${{total}}")
    return 0
}}
"""


# =============================================================================
# FAMILY 6: Dedicated WASM32 Differential Stress
# =============================================================================
def gen_fam6_wasm_stress(rng: random.Random, seed: int, forced_variant: Optional[str] = None) -> str:
    # Specifically targets wasm32 32-bit GEP indexing, read barriers in addrspace(0),
    # wasm EH (try/catch/finally + rethrow), large match/switch, float/int ops, closures, GC!
    variant = forced_variant if forced_variant is not None else rng.choice(["wasm_gep_barrier", "wasm_eh_nested", "wasm_closures_gc", "wasm_switch_and_bitops", "wasm_pea_bce_mtable_combo"])
    n = rng.randint(8, 20)

    if variant == "wasm_gep_barrier":
        return COMMON_HEADER + f"""
class BigObj {{
    public var a: Int64 = 0
    public var b: Int32 = 0
    public var c: Float64 = 0.0
    public var d: Bool = false
    public var ref1: Option<BigObj> = None
    public var arr: Array<Int32>
    public init(sz: Int64) {{
        this.arr = Array<Int32>(sz, repeat: Int32(0))
    }}
}}

func run(n: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    let objs = Array<BigObj>(n, {{ i => BigObj(4 + (i % 5)) }})
    var i: Int64 = 0
    while (i < n) {{
        let o = objs[i]
        o.a = i * 17 + z
        o.b = Int32(i * 3 - 5)
        o.c = Float64(i) * 1.5 + 0.25
        o.d = (i % 2) == 0
        if (i > 0) {{ o.ref1 = Some(objs[i - 1]) }}
        var j: Int64 = 0
        while (j < o.arr.size) {{
            o.arr[j] = Int32(i + j * 7)
            j += 1
        }}
        if ((i % 4) == 0) {{ h = mix(h, churnGC(3, false)) }}
        i += 1
    }}
    for (o in objs) {{
        let prevA = match (o.ref1) {{ case Some(p) => p.a case None => -1 }}
        let fInt = Int64(o.c * 4.0)
        var asum: Int64 = 0
        for (x in o.arr) {{ asum += Int64(x) }}
        h = mix(h, o.a + Int64(o.b) + fInt + (if (o.d) {{ 1 }} else {{ 0 }}) + prevA + asum)
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run({n} + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    elif variant == "wasm_eh_nested":
        return COMMON_HEADER + f"""
class ErrA <: Exception {{
    public let k: Int64
    public init(k: Int64) {{ super("A"); this.k = k }}
}}
class ErrB <: Exception {{
    public let k: Int64
    public init(k: Int64) {{ super("B"); this.k = k }}
}}

func inner(x: Int64): Int64 {{
    match (x % 4) {{
        case 0 => throw ErrA(x * 3)
        case 1 => throw ErrB(x * 5)
        case 2 => return x * 7
        case _ =>
            let a = Array<Int64>(2, repeat: x)
            return a[x] // OOB when x >= 2
    }}
}}

func run(n: Int64): Int64 {{
    var h: Int64 = {seed}
    var finCount: Int64 = 0
    var i: Int64 = 0
    while (i < n) {{
        try {{
            try {{
                h = mix(h, inner(i))
            }} catch (e: ErrA) {{
                h = mix(h, 1000 + e.k)
                if ((i % 8) == 0) {{ throw ErrB(e.k + 1) }}
            }} finally {{
                finCount += 1
            }}
        }} catch (e: ErrB) {{
            h = mix(h, 2000 + e.k)
        }} catch (e: IndexOutOfBoundsException) {{
            h = mix(h, 3000 + i)
        }} finally {{
            finCount += 10
        }}
        i += 1
    }}
    return mix(h, finCount)
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run({n} + z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    elif variant == "wasm_closures_gc":
        return COMMON_HEADER + f"""
class Counter {{
    public var v: Int64 = 0
    public init() {{}}
}}

func makeAdder(base: Int64, c: Counter): (Int64) -> Int64 {{
    return {{ x: Int64 =>
        c.v += x
        return base + c.v + x * 3
    }}
}}

func run(n: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    let c = Counter()
    let fns = ArrayList<(Int64) -> Int64>()
    var i: Int64 = 0
    while (i < n) {{
        fns.add(makeAdder(i * 5 + z, c))
        if ((i % 3) == 0) {{ h = mix(h, churnGC(2, false)) }}
        i += 1
    }}
    var j: Int64 = 0
    while (j < fns.size) {{
        h = mix(h, fns[j](j + 1))
        j += 1
    }}
    return mix(h, c.v)
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run({n} + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""

    elif variant == "wasm_switch_and_bitops":
        # Large 16-arm match/switch + 32/64-bit shifts, unsigned/signed & float conversions
        return COMMON_HEADER + f"""
func bigSwitch(k: Int64, x: Int64): Int64 {{
    return match (k & 15) {{
        case 0 => x + 1
        case 1 => x * 3
        case 2 => x ^ 0x55aa
        case 3 => (x << 2) - 7
        case 4 => (x >> 1) + 19
        case 5 => Int64(Int32(x) * Int32(5))
        case 6 => Int64(UInt32(x & 0xffff) >> 3)
        case 7 => Int64(Float64(x) * 1.25)
        case 8 => Int64(Float32(x) * Float32(0.5))
        case 9 => -x + 101
        case 10 => (x & 0xff) * 17
        case 11 => (x | 0x33) + 2
        case 12 => x / 3
        case 13 => x % 7
        case 14 => (x << 3) ^ (x >> 2)
        case _ => x + 999
    }}
}}

main(): Int64 {{
    let z = opaqueZero()
    var h: Int64 = {seed}
    var i: Int64 = 0
    while (i < {n + 20} + z) {{
        h = mix(h, bigSwitch(i, i * 11 - 50 + z))
        i += 1
    }}
    println("cp1=${{h}} final=${{h}}")
    return 0
}}
"""

    else:  # wasm_pea_bce_mtable_combo
        # Combined PEA + BCE + MTable + Try/Catch + GC targeting wasm32 -O0 vs -O2 vs native -O0
        return COMMON_HEADER + f"""
interface Eval {{ func f(x: Int64): Int64 }}
class E1 <: Eval {{ public func f(x: Int64): Int64 {{ return x * 2 + 1 }} }}
class E2 <: Eval {{ public func f(x: Int64): Int64 {{ return x * 3 - 2 }} }}

class Tmp {{
    public var a: Int64 = 0
    public var b: Int64 = 0
    public init() {{}}
}}

func run(n: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    let arr = Array<Int64>(n, {{ i => i * 5 + 1 }})
    let evs: Array<Eval> = [E1(), E2()]
    var saved: Option<Tmp> = None
    var i: Int64 = 0
    while (i <= n) {{
        let t = Tmp()
        try {{
            t.a = arr[i] + evs[i % 2].f(i)
            if ((i % 2) == 0) {{ t.b = i * 7 }}
        }} catch (e: IndexOutOfBoundsException) {{
            t.a = -77
        }}
        if (i == n / 2) {{ saved = Some(t); h = mix(h, churnGC(2, false)) }}
        h = mix(h, t.a * 13 + t.b)
        i += 1
    }}
    match (saved) {{
        case Some(s) => h = mix(h, s.a + s.b)
        case None => h = mix(h, -1)
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run({n} + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""



# =============================================================================
# NEW SOUNDNESS REGRESSION TEMPLATES (6 newly discovered bug classes)
# =============================================================================

def _tpl_pea_rawarray_iter_future_gc(rng: random.Random, seed: int) -> str:
    """PEA stack-promoted RawArray<Ref> stored into ArrayIterator across Future.get() + GC()."""
    n_rounds = rng.randint(4, 7)
    base_val = rng.randint(10, 50)
    return COMMON_HEADER + f"""
// Template: pea_rawarray_iter_future_gc (seed={seed})
// Attacks PEA stack-promoting a small fixed-size RawArray<Ref> whose reference
// escapes into an ArrayIterator held live across Future.get() + heavy GC.
class RefItem {{
    public var tag: Int64 = 0
    public var payload: String = ""
    public init(tag: Int64, payload: String) {{
        this.tag = tag
        this.payload = payload
    }}
}}

@OverflowWrapping
func runRound(r: Int64, z: Int64): Int64 {{
    let items: Array<RefItem> = [
        RefItem({base_val} + r + z, "a_" + r.toString()),
        RefItem({base_val} + r * 3 + 1 + z, "b_" + r.toString()),
        RefItem({base_val} + r * 5 + 2 + z, "c_" + r.toString()),
        RefItem({base_val} + r * 7 + 3 + z, "d_" + r.toString())
    ]
    let it = items.iterator()
    // Pull first element before crossing spawn/Future.get() + GC
    var h: Int64 = r
    match (it.next()) {{
        case Some(first) => h = mix(h, first.tag + first.payload.size)
        case None => h = mix(h, -11)
    }}
    let fut = spawn {{ =>
        var acc: Int64 = churnGC(6, true)
        let scratch = Array<RefItem>(8, {{ i => RefItem(i + r, "s") }})
        acc = mix(acc, scratch[0].tag + scratch[7].tag)
        return acc
    }}
    let futRes = fut.get()
    gc(heavy: true)
    h = mix(h, futRes)
    var count: Int64 = 1
    while (let Some(elem) <- it.next()) {{
        h = mix(h, elem.tag * 17 + elem.payload.size + count)
        if (count == 2) {{
            gc(heavy: false)
        }}
        count += 1
    }}
    return mix(h, count)
}}

main(): Int64 {{
    let z = opaqueZero()
    var h: Int64 = {seed}
    var r: Int64 = 0
    while (r < {n_rounds} + z) {{
        h = mix(h, runRound(r, z))
        r += 1
    }}
    println("cp1=${{h}} final=${{h}}")
    return 0
}}
"""


def _tpl_loop_hoist_newobj_str_array_licm(rng: random.Random, seed: int) -> str:
    """Loop-hoisted CJ_MCC_NewObject / NewObjArray with conditional writes & String array literals under LICM + ZGC."""
    iters = rng.randint(10, 18)
    cond_mod = rng.randint(2, 4)
    return COMMON_HEADER + f"""
// Template: loop_hoist_newobj_str_array_licm (seed={seed})
// Attacks PEA/LICM hoisting CJ_MCC_NewObject and CJ_MCC_NewObjArray (String array
// literals) out of loops with conditional writes and ZGC relocation polls.
class HoistCell {{
    public var a: Int64 = 0
    public var b: Int64 = 0
    public var label: String = "init"
    public var next: Option<HoistCell> = None
    public init() {{}}
}}

@OverflowWrapping
func run(n: Int64, z: Int64): Int64 {{
    var h: Int64 = {seed}
    var keep: Option<HoistCell> = None
    var keepArr: Option<Array<String>> = None
    var i: Int64 = 0
    while (i < n) {{
        let cell = HoistCell()
        let strs: Array<String> = ["k0", "k1_" + (i % 3).toString(), "k2", "k3"]
        if ((i % {cond_mod}) == 0) {{
            cell.a = i * 11 + 3
            cell.label = strs[1]
            strs[0] = "mut_" + i.toString()
        }}
        if ((i % 3) == 1) {{
            cell.b = i * 13 + 7
            cell.next = keep
        }}
        if ((i % 4) == 2) {{
            h = mix(h, churnGC(4, false))
        }}
        // Verify unwritten fields/elements never bleed from prior loop iterations
        h = mix(h, cell.a * 5 + cell.b * 7 + cell.label.size)
        h = mix(h, strs[0].size * 31 + strs[1].size * 19 + strs[2].size + strs[3].size)
        match (cell.next) {{
            case Some(prev) => h = mix(h, prev.a + prev.b)
            case None => h = mix(h, 999)
        }}
        if (i == n / 2 + z) {{
            keep = Some(cell)
            keepArr = Some(strs)
        }}
        i += 1
    }}
    gc(heavy: true)
    match (keep) {{
        case Some(c) => h = mix(h, c.a * 17 + c.b * 23 + c.label.size)
        case None => h = mix(h, -1)
    }}
    match (keepArr) {{
        case Some(sa) => h = mix(h, sa[0].size + sa[1].size + sa.size)
        case None => h = mix(h, -2)
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run({iters} + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""


def _tpl_arraylist_stale_size_alias_ro(rng: random.Random, seed: int) -> str:
    """ArrayList stale cached size across clear()/remove() + aliased (a, b) readonly loop mutation."""
    init_len = rng.randint(10, 18)
    cut_at = rng.randint(3, 6)
    return COMMON_HEADER + f"""
// Template: arraylist_stale_size_alias_ro (seed={seed})
// Attacks ArenaRangeAnalysis stale ArrayList.size caching across clear()/remove()
// and CJSimpleRangeAnalysis treating readonly-arg `a` as non-aliasing with `b`.
@OverflowWrapping
func readAliased(a: ArrayList<Int64>, b: ArrayList<Int64>, cutAt: Int64): Int64 {{
    var h: Int64 = 17
    var i: Int64 = 0
    // `a` is never directly written in this function (only `b` is mutated),
    // tempting LLVM to infer `readonly` on `a`. When called with (list, list),
    // `b.remove(at: ...)` and `b.clear()` shrink `a.size` mid-loop!
    while (i < a.size) {{
        h = mix(h, a[i] + a.size * 31)
        if (i == cutAt && b.size > 2) {{
            let _ = b.remove(at: b.size - 1)
            let _ = b.remove(at: 0)
        }}
        if (i == cutAt + 2) {{
            b.clear()
        }}
        i += 1
    }}
    // Re-check bounds after clear() — must throw IndexOutOfBoundsException, never read stale slot!
    var threw: Int64 = 0
    try {{
        let _ = a[0]
        threw = -1
    }} catch (_: IndexOutOfBoundsException) {{
        threw = 1
    }}
    return mix(h, a.size * 100 + threw * 7 + i)
}}

@OverflowWrapping
func staleCachedSizeDirect(n: Int64, z: Int64): Int64 {{
    let xs = ArrayList<Int64>()
    var i: Int64 = 0
    while (i < n) {{
        xs.add(i * 9 + 5 + z)
        i += 1
    }}
    var h: Int64 = xs.size
    let before = xs[n - 1]
    h = mix(h, before)
    let _ = xs.remove(at: n - 1)
    var oob1: Int64 = 0
    try {{
        let _ = xs[n - 1]
        oob1 = -1
    }} catch (_: IndexOutOfBoundsException) {{
        oob1 = 1
    }}
    xs.clear()
    var oob2: Int64 = 0
    try {{
        let _ = xs[0]
        oob2 = -1
    }} catch (_: IndexOutOfBoundsException) {{
        oob2 = 1
    }}
    xs.add(42 + z)
    return mix(h, oob1 * 13 + oob2 * 29 + xs.size * 7 + xs[0])
}}

main(): Int64 {{
    let z = opaqueZero()
    let list = ArrayList<Int64>()
    var i: Int64 = 0
    while (i < {init_len} + z) {{
        list.add(i * 13 + 7)
        i += 1
    }}
    let r1 = readAliased(list, list, {cut_at} + z)
    let r2 = staleCachedSizeDirect({init_len} + z, z)
    let finalH = mix(r1, r2)
    println("cp1=${{r1}} cp2=${{r2}} final=${{finalH}}")
    return 0
}}
"""


def _tpl_lto_full_single_i64_arraybase(rng: random.Random, seed: int) -> str:
    """Full-LTO single-Int64-field user class (%ArrayBase unification) with dynamic arrays."""
    dyn_base = rng.randint(96, 192)
    iters = rng.randint(5, 9)
    return COMMON_HEADER + f"""
// Template: lto_full_single_i64_arraybase (seed={seed})
// Attacks Full-LTO IRMover unifying %ArrayBase = {{ i64 }} with single-Int64-field
// user class %"ObjLayout.default:SingleI64Box", testing PEA dynamic-array guard.
class SingleI64Box {{
    public var v: Int64
    public init(v: Int64) {{ this.v = v }}
}}

var gKeepSingleBox: Option<SingleI64Box> = None

@OverflowWrapping
func run(nIters: Int64, z: Int64): Int64 {{
    gKeepSingleBox = Some(SingleI64Box(42 + z))
    var h: Int64 = {seed}
    var i: Int64 = 0
    while (i < nIters) {{
        let curI = i
        let dynLen = {dyn_base} + curI * 17 + z
        let primArr = Array<Int64>(dynLen, repeat: 0x11111111 + curI)
        let objArr = Array<SingleI64Box>(32 + curI + z, {{ idx => SingleI64Box(idx + curI) }})
        primArr[dynLen - 1] = i * 97 + 13
        h = mix(h, primArr[0] + primArr[dynLen / 2] + primArr[dynLen - 1])
        h = mix(h, objArr[0].v + objArr[objArr.size - 1].v)
        if ((i % 2) == 1) {{
            h = mix(h, churnGC(3, false))
        }}
        i += 1
    }}
    match (gKeepSingleBox) {{
        case Some(b) => h = mix(h, b.v)
        case None => h = mix(h, -1)
    }}
    return h
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run({iters} + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""


def _tpl_c8_agg_escape_option_struct_atomic(rng: random.Random, seed: int) -> str:
    """C8 aggregate escape (Option<Class>, {Ref, Int64} struct) + AtomicInt64 (atomicrmw) + GC."""
    iters = rng.randint(8, 14)
    return "import std.sync.AtomicInt64\n" + COMMON_HEADER + f"""
// Template: c8_agg_escape_option_struct_atomic (seed={seed})
// Attacks C8 selective-zeroing escape tracking through Option<Class> and
// {{Ref, Int64}} value structs combined with AtomicInt64 atomicrmw/CAS + GC.
class PayloadNode {{
    public var x: Int64 = 0
    public var y: Int64 = 0
    public var zField: Int64 = 0
    public var child: Option<PayloadNode> = None
    public init() {{}}
}}

struct RefIntPair {{
    public var node: PayloadNode
    public var tag: Int64
    public init(node: PayloadNode, tag: Int64) {{
        this.node = node
        this.tag = tag
    }}
}}

var gEscapedOpt: Option<PayloadNode> = None
var gEscapedPair: Option<RefIntPair> = None

@OverflowWrapping
func makePair(i: Int64, counter: AtomicInt64): RefIntPair {{
    let nd = PayloadNode()
    let seq = counter.fetchAdd(3)
    if ((i % 2) == 0) {{
        nd.x = seq + i * 7
    }}
    // Leave nd.y / nd.zField default-zeroed conditionally; escape via struct & Option
    if ((i % 3) == 0) {{
        nd.y = counter.load() * 5
        nd.child = gEscapedOpt
    }}
    gEscapedOpt = Some(nd)
    let p = RefIntPair(nd, seq ^ i)
    gEscapedPair = Some(p)
    return p
}}

@OverflowWrapping
func run(n: Int64, z: Int64): Int64 {{
    let counter = AtomicInt64(10 + z)
    var h: Int64 = {seed}
    var i: Int64 = 0
    while (i < n) {{
        let p = makePair(i, counter)
        let cur = counter.load()
        let swapped = counter.compareAndSwap(cur, cur + 1)
        if ((i % 3) == 1) {{
            h = mix(h, churnGC(4, false))
        }}
        h = mix(h, p.node.x * 11 + p.node.y * 13 + p.node.zField * 17 + p.tag)
        h = mix(h, if (swapped) {{ 1 }} else {{ 0 }})
        match (p.node.child) {{
            case Some(ch) => h = mix(h, ch.x + ch.y + ch.zField)
            case None => h = mix(h, 777)
        }}
        i += 1
    }}
    gc(heavy: true)
    match (gEscapedPair) {{
        case Some(ep) => h = mix(h, ep.node.x + ep.node.y + ep.node.zField + ep.tag)
        case None => h = mix(h, -1)
    }}
    return mix(h, counter.load())
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = run({iters} + z, z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""


def _tpl_huge_array_oom_preservation(rng: random.Random, seed: int) -> str:
    """Huge Array OOM preservation & negative-size exception preservation under -O2 / LTO."""
    shift = rng.randint(48, 54)
    neg_k = rng.randint(1, 17)
    return COMMON_HEADER + f"""
// Template: huge_array_oom_preservation (seed={seed})
// Attacks InstCombine deleting unused CJ_MCC_NewArray* / NewObjArray calls
// (e.g. if allockind("alloc") is mistakenly attached), ensuring OOM and
// negative-size exceptions are preserved identically under -O0, -O2, and LTO.
class DummyElem {{
    public var v: Int64 = 1
    public init() {{}}
}}

@OverflowWrapping
func checkUnusedOOM(z: Int64): Int64 {{
    var score: Int64 = 0
    // 1. Unused negative-size primitive array must throw (cannot be DCE'd!)
    try {{
        let _ = Array<Int64>(-{neg_k} - z, repeat: 0)
        score = mix(score, -101)
    }} catch (_: Exception) {{
        score = mix(score, 101)
    }} catch (_: Error) {{
        score = mix(score, 102)
    }}

    // 2. Unused huge primitive array must throw OutOfMemoryError (cannot be DCE'd!)
    try {{
        let huge: Int64 = (1 << {shift}) + z
        let _ = Array<Int64>(huge, repeat: 0)
        score = mix(score, -201)
    }} catch (_: OutOfMemoryError) {{
        score = mix(score, 201)
    }} catch (_: Error) {{
        score = mix(score, 202)
    }} catch (_: Exception) {{
        score = mix(score, 203)
    }}

    // 3. Unused huge reference array must also throw OutOfMemoryError!
    try {{
        let hugeRef: Int64 = (1 << {shift}) + z
        let _ = Array<Option<DummyElem>>(hugeRef, repeat: None)
        score = mix(score, -301)
    }} catch (_: OutOfMemoryError) {{
        score = mix(score, 301)
    }} catch (_: Error) {{
        score = mix(score, 302)
    }} catch (_: Exception) {{
        score = mix(score, 303)
    }}
    return score
}}

main(): Int64 {{
    let z = opaqueZero()
    let r = checkUnusedOOM(z)
    println("cp1=${{r}} final=${{r}}")
    return 0
}}
"""


def _tpl_struct_iface_default_mut(rng: random.Random, seed: int) -> str:
    """Struct inheriting interface default mut func (generic interface & generic method) under -O2."""
    step1 = rng.randint(1, 5)
    step2 = rng.randint(7, 15)
    iters = rng.randint(4, 9)
    return COMMON_HEADER + f"""
// Template: struct_iface_default_mut (seed={seed})
// Attacks generic monomorphization bypassing ArenaVTable mutWrappers when a struct
// inherits a default `mut func` from a generic interface or a generic `mut func<U>`
// from a non-generic interface.
interface Counter<T> {{
    mut func bump(): T {{
        this.inc()
        return this.get()
    }}
    mut func inc(): Unit
    func get(): T
}}

interface GenMutCounter {{
    mut func bumpGen<U>(u: U): U {{
        this.incBy()
        return u
    }}
    mut func incBy(): Unit
}}

struct S <: Counter<Int64> & GenMutCounter {{
    public var x: Int64
    public init(x: Int64) {{ this.x = x }}
    public mut func inc(): Unit {{ this.x += {step1} }}
    public func get(): Int64 {{ return this.x }}
    public mut func incBy(): Unit {{ this.x += {step2} }}
}}

main(): Int64 {{
    let z = opaqueZero()
    var s1 = S(z)
    var s2 = S(z)
    var h: Int64 = {seed}
    var i: Int64 = 0
    while (i < {iters}) {{
        let r1 = s1.bump()
        let r2 = s2.bumpGen<Int64>(i * 3 + 1)
        h = mix(h, r1 * 17 + s1.x * 31 + r2 * 7 + s2.x * 13)
        i += 1
    }}
    println("cp1=${{s1.x}} cp2=${{s2.x}} final=${{h}}")
    return 0
}}
"""


FAMILIES = {
    "fam1_pea_zero": (1, gen_fam1_pea_zero, True),
    "fam2_bce_barrier": (2, gen_fam2_bce_barrier, True),
    "fam3_mtable_wpd": (3, gen_fam3_mtable_wpd, True),
    "fam4_abi_statepoint": (4, gen_fam4_abi_statepoint, True),
    "fam5_tlab_stack_conc": (5, gen_fam5_tlab_stack_conc, False),
    "fam6_wasm_stress": (6, gen_fam6_wasm_stress, True),
}

# Explicit deterministic template catalog: (family_name, variant_name, wasm_ok)
# Covers all 36 base templates + 6 newly discovered soundness regression templates = 42 templates.
ALL_TEMPLATES: List[Tuple[str, str, bool]] = [
    # Family 1: PEA Loop Hoisting + Cold Materialization + C8 Selective Zeroing (10)
    ("fam1_pea_zero", "hoist_fields", True),
    ("fam1_pea_zero", "cold_escape_id", True),
    ("fam1_pea_zero", "try_catch_pea", True),
    ("fam1_pea_zero", "nested_escape_arr", True),
    ("fam1_pea_zero", "struct_in_class_zero", True),
    ("fam1_pea_zero", "loop_phi_escape", True),
    ("fam1_pea_zero", "nested_loop_hoist_reinit", True),
    ("fam1_pea_zero", "reassigned_var_pea", True),
    ("fam1_pea_zero", "pea_rawarray_iter_future_gc", False),
    ("fam1_pea_zero", "loop_hoist_newobj_str_array_licm", True),
    # Family 2: BCE + Barrier CSE + gc-leaf-function SCC (8)
    ("fam2_bce_barrier", "aliased_list_mutation", True),
    ("fam2_bce_barrier", "index_edge_overflow", True),
    ("fam2_bce_barrier", "multi_edge_phi_bce", True),
    ("fam2_bce_barrier", "gc_leaf_scc_barrier", True),
    ("fam2_bce_barrier", "string_and_countdown", True),
    ("fam2_bce_barrier", "nested_2d_bce_and_alias", True),
    ("fam2_bce_barrier", "barrier_cse_across_call", True),
    ("fam2_bce_barrier", "arraylist_stale_size_alias_ro", True),
    # Family 3: Inline MTable/PIC + ThinLTO WPD + Generics + Full-LTO %ArrayBase (7)
    ("fam3_mtable_wpd", "poly_hierarchy_pic", True),
    ("fam3_mtable_wpd", "generic_iface_extend", True),
    ("fam3_mtable_wpd", "closed_vs_open_wpd", True),
    ("fam3_mtable_wpd", "casts_and_match_type", True),
    ("fam3_mtable_wpd", "diamond_iface_default", True),
    ("fam3_mtable_wpd", "cold_new_subclass_pic", True),
    ("fam3_mtable_wpd", "lto_full_single_i64_arraybase", True),
    ("fam3_mtable_wpd", "struct_iface_default_mut", True),
    # Family 4: Scalar-Aggregate Register ABI + CJGCStatepoint + C8 Aggregate/Atomic (7)
    ("fam4_abi_statepoint", "mixed_struct_abi", True),
    ("fam4_abi_statepoint", "option_struct_gc", True),
    ("fam4_abi_statepoint", "tuple_return_rec", True),
    ("fam4_abi_statepoint", "array_of_mixed_structs", True),
    ("fam4_abi_statepoint", "nested_struct_option_abi", True),
    ("fam4_abi_statepoint", "exception_across_abi_return", True),
    ("fam4_abi_statepoint", "c8_agg_escape_option_struct_atomic", True),
    # Family 5: Inline TLAB + C2N Stack Growth + M:N Concurrency + OOM Preservation (5)
    ("fam5_tlab_stack_conc", "tlab_dyn_arrays", False),
    ("fam5_tlab_stack_conc", "deep_stack_c2n", False),
    ("fam5_tlab_stack_conc", "spawn_tlab_c2n_gc", False),
    ("fam5_tlab_stack_conc", "large_and_zero_tlab_mix", False),
    ("fam5_tlab_stack_conc", "huge_array_oom_preservation", True),
    # Family 6: Dedicated WASM32 Differential Stress (5)
    ("fam6_wasm_stress", "wasm_gep_barrier", True),
    ("fam6_wasm_stress", "wasm_eh_nested", True),
    ("fam6_wasm_stress", "wasm_closures_gc", True),
    ("fam6_wasm_stress", "wasm_switch_and_bitops", True),
    ("fam6_wasm_stress", "wasm_pea_bce_mtable_combo", True),
]

TEMPLATE_WASM_OK: Dict[Tuple[str, str], bool] = {
    (fam, var): wok for fam, var, wok in ALL_TEMPLATES
}


def generate_program(
    family_name: str, idx: int, forced_variant: Optional[str] = None
) -> Tuple[int, str, bool]:
    fam_id, fn, fam_wasm_ok = FAMILIES[family_name]
    seed = fam_id * 100000 + idx
    rng = random.Random(seed)
    code = fn(rng, seed, forced_variant=forced_variant)
    if forced_variant is not None:
        wasm_ok = TEMPLATE_WASM_OK.get((family_name, forced_variant), fam_wasm_ok)
    else:
        wasm_ok = fam_wasm_ok
    return seed, code, wasm_ok


if __name__ == "__main__":
    import sys
    fam = sys.argv[1] if len(sys.argv) > 1 else "fam1_pea_zero"
    idx = int(sys.argv[2]) if len(sys.argv) > 2 else 0
    variant = sys.argv[3] if len(sys.argv) > 3 else None
    seed, code, wasm_ok = generate_program(fam, idx, forced_variant=variant)
    print(f"// family={fam} variant={variant} idx={idx} seed={seed} wasm_ok={wasm_ok}")
    print(code)
