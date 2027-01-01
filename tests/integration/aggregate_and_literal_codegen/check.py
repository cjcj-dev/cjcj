"""Compile and execute the aggregate and literal fixtures and inspect pre-optimization IR."""

import argparse
import os
from pathlib import Path
import re
import subprocess


def function(ir, name):
    found = re.search(rf"^define [^\n]*@{name}\([^\n]*\{{\n(.*?)^}}", ir, re.M | re.S)
    assert found, f"missing function {name}"
    return found[1]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("sdk", type=Path)
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    sdk, out = args.sdk.resolve(), args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    llvm = sdk / "third_party/llvm"
    env = dict(os.environ, CANGJIE_HOME=str(sdk), CJCJ_INPROCESS_BACKEND="0",
               LD_LIBRARY_PATH=":".join(str(sdk / p) for p in
                                         ("runtime/lib/linux_x86_64_cjnative", "tools/lib", "third_party/llvm/lib")))
    src = Path(__file__).with_name("main.cj").resolve()
    binary = out / "fixture"
    subprocess.run([sdk / "bin/cjc", src, "-O2", "--no-sub-pkg", "--int-overflow=wrapping",
                    f"--save-temps={out}", "-o", binary], cwd=out, env=env, check=True)
    run = subprocess.run([binary], cwd=out, env=env, check=True, capture_output=True, text=True)
    assert run.stdout == "aggregate and literal checks passed\n", repr(run.stdout)
    ir = subprocess.check_output([llvm / "bin/llvm-dis", out / "main.bc", "-o", "-"], env=env, text=True)
    (out / "frontend.ll").write_text(ir)
    main_ir = function(ir, '"_CN7default6<main>Hv"')
    callbacks = function(ir, "_CN7default13callbackListsHll")
    mutable_reads = [line for line in main_ir.splitlines() if "gcread.static" in line and "7controlE" in line]
    tagged = [line for line in ir.splitlines() if "!cj.heap.slot" in line]
    checks = {
        "literal_uses_shared_root": bool(re.search(r"gcread.static.ref\([^\n]*@\.cjstring.backing", main_ir)),
        "literal_slice_fields_invariant": bool(re.search(r"load i32,.*!invariant.load", main_ir)),
        "mutable_global_keeps_barrier": len(mutable_reads) == 2
        and all("gcread.static.struct" in line and "!invariant.load" not in line for line in mutable_reads),
        "callback_loops_expanded": callbacks.count("llvm.cj.malloc.array") == 2 and "arrayInitByFunction" not in callbacks
        and not re.search(r"\b(?:call|invoke)\b[^\n]*(?:\$Cl|\$i|%[^ ]+\()", callbacks),
        "heap_aggregate_slot": any("llvm.cj.gcwrite.struct" in line for line in tagged)
        and any("llvm.cj.gcread.struct" in line for line in tagged),
        "receiver_dereferenceable": bool(re.search(r"^define [^\n]*Holder[^\n]*sum[^\n]*dereferenceable\(", ir, re.M)),
    }
    for name, passed in checks.items():
        print(f"{'PASS' if passed else 'FAIL'} {name}")
    return int(not all(checks.values()))


if __name__ == "__main__":
    raise SystemExit(main())
