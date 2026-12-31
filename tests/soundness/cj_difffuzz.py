#!/usr/bin/env python3
"""
Permanent CI & Deep Differential Fuzzing Harness for Cangjie (v0.0.9+).

Compares Cangjie compiler optimization pipelines against `-O0` ground truth across
42 deterministic, self-checking attack templates covering 6 high-risk surfaces +
6 newly discovered soundness regression classes:
  - fam1_pea_zero:       PEA loop hoisting, cold materialization, C8 zeroing,
                         RawArray<Ref>->ArrayIterator across Future.get()+GC,
                         loop-hoisted NewObject/NewObjArray + String array LICM+ZGC
  - fam2_bce_barrier:    BCE (CJSimpleRangeAnalysis), Barrier CSE, gc-leaf SCC,
                         ArrayList stale cached size + aliased readonly mutation
  - fam3_mtable_wpd:     Inline MTable/PIC, ThinLTO WPD, Generics,
                         Full-LTO single-Int64-field class (%ArrayBase unification)
  - fam4_abi_statepoint: Scalar-Aggregate Register ABI, CJGCStatepoint,
                         C8 aggregate escape (Option<Class>, {Ref,Int64}) + AtomicInt64
  - fam5_tlab_stack_conc: Inline TLAB, C2N stack growth, M:N concurrency,
                          Huge Array OOM & negative-size preservation under -O2/LTO
  - fam6_wasm_stress:    Dedicated WASM32 differential stress

Modes:
  --mode ci    Fast (~20-35s): all 42 templates x 1 seed across -O0, -O2, -O2 --lto=full
               (+ wasm32-wasi -O0/-O2 if --wasm is passed).
  --mode deep  Exhaustive (1,080+ programs): all 6 families across -O0, -O2,
               -O2 -mcpu=native, -O2 --lto=full, -O2 --lto=thin --wpd (+ wasm32-wasi if --wasm).

Usage:
  python3 tests/soundness/cj_difffuzz.py --self-test
  python3 tests/soundness/cj_difffuzz.py --sdk /path/to/sdk/cangjie --mode ci
  python3 tests/soundness/cj_difffuzz.py --sdk /path/to/sdk/cangjie --mode deep --jobs 12
"""

from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from collections import defaultdict
from typing import Any, Dict, List, Optional, Sequence

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

import difffuzz_gen as dg

WASI_RUNNER = os.path.join(SCRIPT_DIR, "wasi_run.mjs")

DEFAULT_DEEP_COUNTS = (
    "fam1_pea_zero=220,"
    "fam2_bce_barrier=220,"
    "fam3_mtable_wpd=200,"
    "fam4_abi_statepoint=180,"
    "fam5_tlab_stack_conc=140,"
    "fam6_wasm_stress=120"
)


def load_sdk_env(sdk_root: str) -> Dict[str, str]:
    envsetup = os.path.join(sdk_root, "envsetup.sh")
    if not os.path.isfile(envsetup):
        raise FileNotFoundError(f"SDK envsetup.sh not found at {envsetup}")
    cmd = f'source "{envsetup}" && env'
    out = subprocess.check_output(["bash", "-c", cmd], text=True)
    env: Dict[str, str] = {}
    for line in out.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            env[k] = v
    return env


def run_one_column(
    col: str,
    src_path: str,
    work_dir: str,
    env: Dict[str, str],
    compile_timeout: int,
    run_timeout: int,
    wasi_sysroot: Optional[str] = None,
) -> Dict[str, Any]:
    col_dir = os.path.join(work_dir, col)
    os.makedirs(col_dir, exist_ok=True)
    is_wasm = col.startswith("wasm_")
    out_path = os.path.join(col_dir, "prog.wasm" if is_wasm else "prog")

    if col == "O0":
        cmd = ["cjc", "-Woff", "all", "-O0", src_path, "-o", out_path]
    elif col == "O1":
        cmd = ["cjc", "-Woff", "all", "-O1", src_path, "-o", out_path]
    elif col == "O2":
        cmd = ["cjc", "-Woff", "all", "-O2", src_path, "-o", out_path]
    elif col == "O2_native":
        cmd = ["cjc", "-Woff", "all", "-O2", "-mcpu=native", src_path, "-o", out_path]
    elif col == "O2_lto_full":
        cmd = ["cjc", "-Woff", "all", "-O2", "--lto=full", src_path, "-o", out_path]
    elif col == "O2_lto_thin_wpd":
        cmd = ["cjc", "-Woff", "all", "-O2", "--lto=thin", "--wpd", src_path, "-o", out_path]
    elif col in ("wasm_O0", "wasm_O2"):
        if not wasi_sysroot:
            return {
                "col": col,
                "phase": "compile",
                "status": "WASI_SYSROOT_MISSING",
                "rc": -1,
                "stdout": "",
                "stderr": "pass --wasi-sysroot or set WASI_SYSROOT",
                "ms": 0,
            }
        opt = "-O0" if col == "wasm_O0" else "-O2"
        cmd = [
            "cjc",
            "-Woff",
            "all",
            "--target=wasm32-wasi",
            f"--sysroot={wasi_sysroot}",
            opt,
            src_path,
            "-o",
            out_path,
        ]
    else:
        raise ValueError(f"Unknown matrix column: {col}")

    t0 = time.monotonic()
    try:
        cr = subprocess.run(
            cmd, cwd=col_dir, env=env, capture_output=True, text=True, timeout=compile_timeout
        )
    except subprocess.TimeoutExpired:
        return {
            "col": col,
            "phase": "compile",
            "status": "COMPILE_TIMEOUT",
            "rc": -1,
            "stdout": "",
            "stderr": "compile timeout",
            "ms": int((time.monotonic() - t0) * 1000),
        }

    c_ms = int((time.monotonic() - t0) * 1000)
    if cr.returncode != 0:
        is_crash = (
            cr.returncode < 0
            or cr.returncode >= 128
            or "Assertion" in cr.stderr
            or "SIG" in cr.stderr
            or "ICE" in cr.stderr
            or "Stack dump" in cr.stderr
            or "LLVM ERROR" in cr.stderr
        )
        return {
            "col": col,
            "phase": "compile",
            "status": "COMPILER_CRASH" if is_crash else "COMPILE_ERROR",
            "rc": cr.returncode,
            "stdout": cr.stdout[-1000:],
            "stderr": cr.stderr[-2000:],
            "ms": c_ms,
        }

    if is_wasm:
        vr = subprocess.run(
            ["wasm-validate", "--enable-all", out_path],
            capture_output=True,
            text=True,
            timeout=15,
        )
        if vr.returncode != 0:
            return {
                "col": col,
                "phase": "validate",
                "status": "WASM_INVALID",
                "rc": vr.returncode,
                "stdout": vr.stdout[-500:],
                "stderr": vr.stderr[-2000:],
                "ms": c_ms,
            }
        run_cmd = ["node", "--no-warnings", WASI_RUNNER, out_path]
    else:
        run_cmd = [out_path]

    t1 = time.monotonic()
    try:
        rr = subprocess.run(
            run_cmd, cwd=col_dir, env=env, capture_output=True, text=True, timeout=run_timeout
        )
    except subprocess.TimeoutExpired:
        return {
            "col": col,
            "phase": "run",
            "status": "RUN_TIMEOUT",
            "rc": -1,
            "stdout": "",
            "stderr": "run timeout",
            "ms": c_ms + int((time.monotonic() - t1) * 1000),
        }

    r_ms = int((time.monotonic() - t1) * 1000)
    if rr.returncode != 0:
        status = "RUN_CRASH" if (rr.returncode < 0 or rr.returncode >= 128) else "RUN_NONZERO"
        return {
            "col": col,
            "phase": "run",
            "status": status,
            "rc": rr.returncode,
            "stdout": rr.stdout[-1000:],
            "stderr": rr.stderr[-2000:],
            "ms": c_ms + r_ms,
        }

    return {
        "col": col,
        "phase": "ok",
        "status": "OK",
        "rc": rr.returncode,
        "stdout": rr.stdout,
        "stderr": rr.stderr,
        "ms": c_ms + r_ms,
    }


def diff_against_oracle(oracle: Dict[str, Any], test: Dict[str, Any]) -> Optional[str]:
    if test["status"] != "OK":
        return str(test["status"])
    if test["rc"] != oracle["rc"]:
        return f"MISCOMPILE_RC({oracle['rc']}!={test['rc']})"
    if test["stdout"] != oracle["stdout"]:
        return "MISCOMPILE_STDOUT"
    if test["stderr"] != oracle["stderr"]:
        return "MISCOMPILE_STDERR"
    return None


def positive_control_self_check() -> None:
    """Verify the diff oracle detects RC, stdout, stderr, and crash mismatches."""
    base = {"col": "O0", "status": "OK", "rc": 0, "stdout": "cp1=1 final=1\n", "stderr": ""}
    assert diff_against_oracle(base, dict(base, stdout="cp1=2 final=2\n")) == "MISCOMPILE_STDOUT"
    assert diff_against_oracle(base, dict(base, stderr="warn\n")) == "MISCOMPILE_STDERR"
    assert diff_against_oracle(base, dict(base, rc=1)) == "MISCOMPILE_RC(0!=1)"
    assert diff_against_oracle(base, dict(base, status="COMPILER_CRASH", rc=-11)) == "COMPILER_CRASH"
    assert diff_against_oracle(base, dict(base, status="RUN_CRASH", rc=-11)) == "RUN_CRASH"
    assert diff_against_oracle(base, dict(base)) is None


def run_self_test() -> int:
    print("[SELF-TEST] Verifying differential oracle and all 42 program templates...")
    positive_control_self_check()
    print("  [PASS] diff_against_oracle catches stdout/stderr/rc/crash diffs and passes exact matches")
    seen_codes = set()
    for i, (fam, var, wok) in enumerate(dg.ALL_TEMPLATES):
        seed1, code1, w1 = dg.generate_program(fam, i, forced_variant=var)
        seed2, code2, w2 = dg.generate_program(fam, i, forced_variant=var)
        assert seed1 == seed2 and code1 == code2 and w1 == w2 == wok, f"Non-deterministic {fam}/{var}"
        assert "main()" in code1 and "println(" in code1, f"Malformed template {fam}/{var}"
        seen_codes.add((fam, var))
    assert len(seen_codes) == len(dg.ALL_TEMPLATES) >= 42
    print(f"  [PASS] All {len(dg.ALL_TEMPLATES)} templates generate deterministically")
    print("[SELF-TEST] PASS")
    return 0


def build_ci_tasks(
    seeds_per_template: int,
    enable_wasm: bool,
    only_filter: Optional[str],
    skip_lto: bool = False,
) -> List[Dict[str, Any]]:
    tasks: List[Dict[str, Any]] = []
    for t_idx, (fam, var, wasm_ok) in enumerate(dg.ALL_TEMPLATES):
        if only_filter and only_filter not in f"{fam}/{var}":
            continue
        for s in range(seeds_per_template):
            cols = ["O0", "O2"]
            if not skip_lto:
                cols.append("O2_lto_full")
            if enable_wasm and wasm_ok:
                cols.extend(["wasm_O0", "wasm_O2"])
            tasks.append(
                {
                    "family": fam,
                    "variant": var,
                    "idx": t_idx * 10 + s,
                    "columns": cols,
                }
            )
    return tasks


def build_deep_tasks(
    counts_spec: str,
    lto_full_stride: int,
    lto_wpd_stride: int,
    lto_wpd_fam3_stride: int,
    enable_wasm: bool,
    wasm_extra_per_fam: int,
    only_filter: Optional[str],
) -> List[Dict[str, Any]]:
    counts: Dict[str, int] = {}
    for item in counts_spec.split(","):
        if not item.strip():
            continue
        k, v = item.split("=")
        fam = k.strip()
        if only_filter and only_filter not in fam:
            continue
        counts[fam] = int(v.strip())

    # Include 1 guaranteed deterministic pass over every single template first,
    # then fill remaining family counts with seeded random variants.
    per_fam: Dict[str, List[Dict[str, Any]]] = {}
    fam_templates: Dict[str, List[str]] = defaultdict(list)
    for fam, var, _ in dg.ALL_TEMPLATES:
        fam_templates[fam].append(var)

    for fam, cnt in counts.items():
        _, _, fam_wasm_ok = dg.FAMILIES[fam]
        ft: List[Dict[str, Any]] = []
        tpls = fam_templates[fam]
        for idx in range(cnt):
            forced_var = tpls[idx] if idx < len(tpls) else None
            tpl_wasm_ok = (
                dg.TEMPLATE_WASM_OK.get((fam, forced_var), fam_wasm_ok)
                if forced_var is not None
                else fam_wasm_ok
            )
            cols = ["O0", "O2", "O2_native"]
            if (idx % lto_full_stride) == 0:
                cols.append("O2_lto_full")
            wpd_stride = lto_wpd_fam3_stride if fam == "fam3_mtable_wpd" else lto_wpd_stride
            if (idx % wpd_stride) == 0:
                cols.append("O2_lto_thin_wpd")
            if enable_wasm and (fam == "fam6_wasm_stress" or (tpl_wasm_ok and idx < wasm_extra_per_fam)):
                cols.extend(["wasm_O0", "wasm_O2"])
            ft.append({"family": fam, "variant": forced_var, "idx": idx, "columns": cols})
        per_fam[fam] = ft

    tasks: List[Dict[str, Any]] = []
    if not per_fam:
        return tasks
    max_len = max(len(v) for v in per_fam.values())
    for idx in range(max_len):
        for fam in counts:
            if idx < len(per_fam[fam]):
                tasks.append(per_fam[fam][idx])
    return tasks


def execute_case(
    task: Dict[str, Any],
    env: Dict[str, str],
    work_root: str,
    repro_dir: Optional[str],
    compile_timeout: int,
    run_timeout: int,
    wasi_sysroot: Optional[str],
) -> Dict[str, Any]:
    fam = task["family"]
    variant = task["variant"]
    idx = task["idx"]
    cols = task["columns"]
    seed, code, _ = dg.generate_program(fam, idx, forced_variant=variant)

    td = tempfile.mkdtemp(prefix=f"{fam}_{idx}_", dir=work_root)
    try:
        src_path = os.path.join(td, "prog.cj")
        with open(src_path, "w", encoding="utf-8") as f:
            f.write(code)

        # Always run -O0 first as ground truth
        o0 = run_one_column("O0", src_path, td, env, compile_timeout, run_timeout, wasi_sysroot)
        col_results: Dict[str, Dict[str, Any]] = {"O0": o0}
        findings: List[Dict[str, Any]] = []

        if o0["status"] != "OK":
            findings.append({"col": "O0", "kind": f"ORACLE_{o0['status']}", "detail": o0})
        else:
            for col in cols:
                if col == "O0":
                    continue
                res = run_one_column(col, src_path, td, env, compile_timeout, run_timeout, wasi_sysroot)
                col_results[col] = res
                diff = diff_against_oracle(o0, res)
                if diff is not None:
                    findings.append({"col": col, "kind": diff, "detail": res})

        if findings and repro_dir:
            tag = f"{fam}_{variant or 'rand'}_{idx:04d}_s{seed}"
            case_dir = os.path.join(repro_dir, tag)
            os.makedirs(case_dir, exist_ok=True)
            shutil.copy2(src_path, os.path.join(case_dir, "prog.cj"))
            with open(os.path.join(case_dir, "meta.json"), "w", encoding="utf-8") as mf:
                json.dump(
                    {
                        "family": fam,
                        "variant": variant,
                        "idx": idx,
                        "seed": seed,
                        "oracle": o0,
                        "findings": findings,
                        "all_columns": {
                            k: {kk: vv for kk, vv in v.items() if kk != "stdout" or len(str(vv)) < 400}
                            for k, v in col_results.items()
                        },
                    },
                    mf,
                    indent=2,
                )

        return {
            "family": fam,
            "variant": variant,
            "idx": idx,
            "seed": seed,
            "columns": list(col_results.keys()),
            "col_status": {k: v["status"] for k, v in col_results.items()},
            "findings": [(f["col"], f["kind"]) for f in findings],
            "total_ms": sum(v["ms"] for v in col_results.values()),
        }
    finally:
        shutil.rmtree(td, ignore_errors=True)


def main(argv: Optional[Sequence[str]] = None) -> int:
    default_jobs = min(32, max(4, os.cpu_count() or 4))
    ap = argparse.ArgumentParser(
        description="Permanent CI & Deep Differential Fuzzer for Cangjie (42 templates, 6 families)."
    )
    ap.add_argument("--sdk", default=os.environ.get("CANGJIE_HOME"), help="Path to Cangjie SDK root")
    ap.add_argument("--mode", choices=["ci", "deep"], default="ci", help="Execution mode (default: ci)")
    ap.add_argument("--jobs", type=int, default=default_jobs, help=f"Parallel workers (default: {default_jobs})")
    ap.add_argument("--seeds-per-template", type=int, default=1, help="Seeds per template in --mode ci (default: 1)")
    ap.add_argument("--counts", default=DEFAULT_DEEP_COUNTS, help="Family counts in --mode deep")
    ap.add_argument("--lto-full-stride", type=int, default=6, help="Run --lto=full on 1 in N programs in --mode deep")
    ap.add_argument("--lto-wpd-stride", type=int, default=6, help="Run --lto=thin --wpd on 1 in N programs in --mode deep")
    ap.add_argument("--lto-wpd-fam3-stride", type=int, default=4, help="Run --lto=thin --wpd on 1 in N fam3 programs in --mode deep")
    ap.add_argument("--wasm", action="store_true", help="Also compile/validate/run wasm32-wasi (-O0, -O2)")
    ap.add_argument("--wasi-sysroot", default=os.environ.get("WASI_SYSROOT"), help="WASI sysroot path for --wasm")
    ap.add_argument("--wasm-extra-per-fam", type=int, default=15, help="Extra wasm-compatible programs per fam1..fam4 in --mode deep")
    ap.add_argument("--skip-lto", action="store_true", help="Skip -O2 --lto=full in --mode ci (faster smoke mode)")
    ap.add_argument("--only", default=None, help="Filter templates/families containing this substring")
    ap.add_argument("--out-dir", default=None, help="Directory to persist results.jsonl, run_stats.json, and repros/")
    ap.add_argument("--compile-timeout", type=int, default=60)
    ap.add_argument("--run-timeout", type=int, default=20)
    ap.add_argument("--self-test", action="store_true", help="Run oracle & generator self-tests (no SDK required)")
    ap.add_argument("--list-templates", action="store_true", help="List all 42 templates and exit")
    args = ap.parse_args(argv)

    if args.list_templates:
        for i, (fam, var, wok) in enumerate(dg.ALL_TEMPLATES, 1):
            print(f"{i:2d}. {fam:22s} {var:38s} wasm_ok={wok}")
        return 0

    if args.self_test:
        return run_self_test()

    if not args.sdk:
        print("ERROR: --sdk <path> (or CANGJIE_HOME env var) is required", file=sys.stderr)
        return 2

    positive_control_self_check()
    env = load_sdk_env(args.sdk)
    cjc_path = os.path.join(args.sdk, "bin", "cjc")
    with open(cjc_path, "rb") as cf:
        cjc_sha = hashlib.sha256(cf.read()).hexdigest()

    wasi_sysroot = args.wasi_sysroot
    if args.wasm and not wasi_sysroot:
        candidate = os.path.join(args.sdk, "third_party", "wasi-sysroot")
        if os.path.isdir(candidate):
            wasi_sysroot = candidate

    if args.mode == "ci":
        tasks = build_ci_tasks(
            seeds_per_template=args.seeds_per_template,
            enable_wasm=args.wasm,
            only_filter=args.only,
            skip_lto=args.skip_lto,
        )
    else:
        tasks = build_deep_tasks(
            counts_spec=args.counts,
            lto_full_stride=args.lto_full_stride,
            lto_wpd_stride=args.lto_wpd_stride,
            lto_wpd_fam3_stride=args.lto_wpd_fam3_stride,
            enable_wasm=args.wasm,
            wasm_extra_per_fam=args.wasm_extra_per_fam,
            only_filter=args.only,
        )

    if not tasks:
        print("ERROR: no tasks selected", file=sys.stderr)
        return 2

    col_planned: Dict[str, int] = defaultdict(int)
    for t in tasks:
        for c in t["columns"]:
            col_planned[c] += 1

    print(
        f"[INIT] mode={args.mode} sdk={args.sdk} cjc_sha256={cjc_sha[:16]} "
        f"jobs={args.jobs} programs={len(tasks)} columns={dict(col_planned)}",
        flush=True,
    )

    temp_out_dir: Optional[str] = None
    if args.out_dir:
        out_dir = os.path.abspath(args.out_dir)
        os.makedirs(out_dir, exist_ok=True)
    else:
        temp_out_dir = tempfile.mkdtemp(prefix="cj_difffuzz_")
        out_dir = temp_out_dir

    work_root = os.path.join(out_dir, "work")
    repro_dir = os.path.join(out_dir, "repros")
    os.makedirs(work_root, exist_ok=True)

    t_start = time.monotonic()
    done = 0
    col_tested: Dict[str, int] = defaultdict(int)
    col_fail: Dict[str, Dict[str, int]] = defaultdict(lambda: defaultdict(int))
    fam_fail: Dict[str, int] = defaultdict(int)
    failed_cases: List[Dict[str, Any]] = []
    lock = threading.Lock()
    log_interval = 10 if args.mode == "ci" else 25

    log_path = os.path.join(out_dir, "results.jsonl")
    try:
        with open(log_path, "w", encoding="utf-8") as logf:
            with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as ex:
                futs = [
                    ex.submit(
                        execute_case,
                        t,
                        env,
                        work_root,
                        repro_dir,
                        args.compile_timeout,
                        args.run_timeout,
                        wasi_sysroot,
                    )
                    for t in tasks
                ]
                for fut in concurrent.futures.as_completed(futs):
                    res = fut.result()
                    with lock:
                        done += 1
                        logf.write(json.dumps(res) + "\n")
                        for c in res["columns"]:
                            col_tested[c] += 1
                        if res["findings"]:
                            fam_fail[res["family"]] += 1
                            failed_cases.append(res)
                            for col, kind in res["findings"]:
                                col_fail[col][kind] += 1
                        if done % log_interval == 0 or done == len(tasks) or res["findings"]:
                            elapsed = time.monotonic() - t_start
                            rate = done / max(elapsed, 0.01)
                            tag = (
                                f"FINDING {res['family']}/{res['variant'] or res['idx']} {res['findings']}"
                                if res["findings"]
                                else "PROGRESS"
                            )
                            print(
                                f"[{tag}] {done}/{len(tasks)} ({elapsed:.1f}s, {rate:.2f} prog/s) "
                                f"fails={len(failed_cases)}",
                                flush=True,
                            )
                            logf.flush()

        elapsed = time.monotonic() - t_start
        summary = {
            "mode": args.mode,
            "sdk": args.sdk,
            "cjc_sha256": cjc_sha,
            "total_programs": len(tasks),
            "total_runs": sum(col_tested.values()),
            "elapsed_sec": round(elapsed, 2),
            "col_tested": dict(col_tested),
            "col_failures": {k: dict(v) for k, v in col_fail.items()},
            "fam_failures": dict(fam_fail),
            "passed": len(failed_cases) == 0,
        }
        if args.out_dir or failed_cases:
            with open(os.path.join(out_dir, "run_stats.json"), "w", encoding="utf-8") as sf:
                json.dump(summary, sf, indent=2)

        print(f"[DONE] {json.dumps(summary, indent=2)}", flush=True)
        if failed_cases:
            print(f"[FAIL] {len(failed_cases)} failing program(s); repros saved to {repro_dir}", file=sys.stderr)
            return 1
        return 0
    finally:
        if temp_out_dir and not failed_cases:
            shutil.rmtree(temp_out_dir, ignore_errors=True)
        elif os.path.isdir(work_root):
            shutil.rmtree(work_root, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
