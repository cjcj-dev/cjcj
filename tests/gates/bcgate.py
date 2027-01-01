#!/usr/bin/env python3
"""Compare normalized LLVM function bodies emitted by two compilers.

Require successful compilation, disassembly and nonempty matching function maps
for every sample. Use difftest.mjs separately for execution parity.
"""
import argparse
import hashlib
import os
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HOST_RUNTIME = os.environ.get("CJ_HOST_RTLIB", "")
REPO = Path(__file__).resolve().parents[2]

sys.path.insert(0, str(Path(__file__).resolve().parent))
from cmpir import CANGJIE_HOME, DIS, normalize as _normalize, canonicalize as _canonicalize  # noqa: E402

TARGET_RUNTIME = f"{CANGJIE_HOME}/runtime/lib/linux_x86_64_cjnative"


def env():
    e = dict(os.environ)
    e["CANGJIE_HOME"] = CANGJIE_HOME
    libs = [f"{CANGJIE_HOME}/third_party/llvm/lib",
            *([HOST_RUNTIME] if HOST_RUNTIME else []),
            TARGET_RUNTIME,
            f"{CANGJIE_HOME}/tools/lib", e.get("LD_LIBRARY_PATH", "")]
    e["LD_LIBRARY_PATH"] = ":".join(p for p in libs if p)
    e["cjHeapSize"] = "8GB"
    return e


def runtime_mask_count(runtime):
    library = Path(runtime) / "libcangjie-runtime.so"
    if not library.is_file():
        raise RuntimeError(f"runtime not found: {library}")
    result = subprocess.run(["nm", "-D", str(library)], capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"cannot inspect runtime mask: {library}")
    return sum(1 for line in result.stdout.splitlines() if re.search(r"\bg_cjLoadBadMask\b", line))


def report_runtime_split():
    if not HOST_RUNTIME:
        return
    print(f"[bcgate] host/target split: host-rt={HOST_RUNTIME} target-rt={TARGET_RUNTIME}")
    print(f"[bcgate]   host mask={runtime_mask_count(HOST_RUNTIME)} (expect 0)")
    print(f"[bcgate]   target mask={runtime_mask_count(TARGET_RUNTIME)} (expect 1)")


def norm_ir(text):
    return _canonicalize(_normalize(text))


_DEFNAME = re.compile(r'define[^@]*@("[^"]+"|[^ (]+)')


def emit_funcs(compiler, src, workdir, e):
    """Compile src to bitcode; return {functionMangledName: canonicalized body} (robust to how the two
    backends split a package into modules — we match function-by-function, not by module layout)."""
    d = workdir / hashlib.md5(compiler.encode()).hexdigest()[:8]
    d.mkdir(parents=True, exist_ok=True)
    cmd = [compiler, str(src), "--save-temps", str(d), "-o", str(d / "a")]
    return compile_funcs(cmd, workdir, d, e)


def compile_funcs(cmd, cwd, d, e, timeout=600):
    try:
        subprocess.run(cmd, cwd=cwd, env=e, capture_output=True, text=True, check=True, timeout=timeout)
        return disassemble_funcs(d, e, timeout)
    except subprocess.CalledProcessError as exc:
        detail = (exc.stderr or exc.stdout or '').strip().splitlines()
        return None, f"{exc.cmd[0]} exited {exc.returncode}: {detail[-1] if detail else ''}"
    except (OSError, subprocess.TimeoutExpired) as exc:
        return None, str(exc)


def disassemble_funcs(d, e, timeout):
    bcs = sorted(b for b in d.glob("*.bc") if not b.name.endswith(".opt.bc"))
    if not bcs:
        return None, "no bitcode emitted"
    chunks = []
    for bc in bcs:
        dr = subprocess.run([DIS, str(bc), "-o", "-"], env=e, capture_output=True, text=True,
                            check=True, timeout=timeout)
        if not dr.stdout.strip():
            return None, f"empty disassembly: {bc.name}"
        chunks.append(dr.stdout)
    lines = norm_ir("\n".join(chunks))
    funcs, cur, name = {}, None, None
    for ln in lines:
        if ln.startswith("define "):
            m = _DEFNAME.match(ln)
            if not m or cur is not None:
                return None, f"invalid function definition: {ln}"
            name = m.group(1)
            cur = [ln]
        elif cur is not None:
            cur.append(ln)
            if ln == "}":
                funcs[name] = "\n".join(cur)
                cur = None
    if cur is not None or not funcs:
        return None, "incomplete or empty function map"
    return funcs, None


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--self", dest="cand", required=True, help="candidate compiler path")
    ap.add_argument("--base", default=f"{CANGJIE_HOME}/bin/cjc", help="baseline compiler (default: reference cjc)")
    ap.add_argument("--corpus", default=str(REPO / "tests/gates/difftest_corpus"))
    ap.add_argument("-j", "--jobs", type=int, default=min(16, os.cpu_count() or 4),
                    help="parallel samples to process at once (default: min(16, nproc))")
    args = ap.parse_args()
    try:
        report_runtime_split()
    except RuntimeError as error:
        print(f"HARNESS: {error}", file=sys.stderr)
        return 2
    e = env()
    samples = sorted(Path(args.corpus).resolve().glob("*.cj"))
    if not samples:
        print(f"no .cj in {args.corpus}", file=sys.stderr)
        return 2

    samples_identical, errors = [], []
    tot_fn = tot_same = 0
    from collections import Counter
    differ = Counter()           # function-name -> how many samples it differs in
    only_one_side = Counter()

    def process(src, work):
        """Per-sample work (independent, isolated workdirs) -> partial result. No shared state."""
        cand, cerr = emit_funcs(args.cand, src, work / "c" / src.stem, e)
        base, berr = emit_funcs(args.base, src, work / "b" / src.stem, e)
        if not cand or not base:
            return {"name": src.name, "error": f"candidate: {cerr}" if not cand else f"baseline: {berr}"}
        shared = set(cand) & set(base)
        return {
            "name": src.name,
            "error": None,
            "shared": len(shared),
            "same": sum(1 for n in shared if cand[n] == base[n]),
            "differ": [n for n in shared if cand[n] != base[n]],
            "one_side": list(set(cand) ^ set(base)),
        }

    with tempfile.TemporaryDirectory() as work:
        work = Path(work)
        with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
            results = list(pool.map(lambda s: process(s, work), samples))
    # Aggregate serially (sorted by name) so output is identical regardless of completion order.
    for res in sorted(results, key=lambda r: r["name"]):
        if res["error"] is not None:
            errors.append((res["name"], res["error"]))
            continue
        tot_fn += res["shared"]
        tot_same += res["same"]
        for n in res["differ"]:
            differ[n] += 1
        for n in res["one_side"]:
            only_one_side[n] += 1
        if res["same"] == res["shared"] and not res["one_side"]:
            samples_identical.append(res["name"])
            print(f"PASS  {res['name']}")
        else:
            print(f"MISMATCH  {res['name']}")

    pct = (100.0 * tot_same / tot_fn) if tot_fn else 0.0
    print(f"\n=== bcgate PER-FUNCTION parity (candidate vs baseline) over {len(samples)} samples ===")
    print(f"shared functions: {tot_fn}  |  byte-identical: {tot_same} ({pct:.1f}%)  |  differing: {tot_fn - tot_same}")
    print(f"fully-identical samples: {len(samples_identical)}/{len(samples)}  |  compile-errors: {len(errors)}")
    if differ:
        print("top differing functions (name: #samples):")
        for n, c in differ.most_common(15):
            print(f"  {c:3d}  {n}")
    if only_one_side:
        print(f"functions present on only one side (module/emission-set divergence): {sum(only_one_side.values())} occurrences, {len(only_one_side)} distinct")
    for name, err in errors:
        print(f"  ERROR  {name}  {err}")
    return int(len(samples_identical) != len(samples))


if __name__ == "__main__":
    sys.exit(main())
