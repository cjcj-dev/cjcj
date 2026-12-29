"""With the SDK environment loaded, run tests/run.py generic_tlab CJC OUT [--baseline CJC]."""
import argparse
import os
from pathlib import Path
from statistics import median
import subprocess

src = Path(__file__).resolve().parent
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("compiler", type=Path)
parser.add_argument("out", type=Path)
parser.add_argument("--baseline", type=Path)
parser.add_argument("--pairs", type=int, default=25)
args = parser.parse_args()


def build(compiler, name):
    work = args.out.resolve() / name
    work.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, CJCJ_INPROCESS_BACKEND="1")
    cjc = compiler.resolve()

    def compile_cj(*options):
        subprocess.run([cjc, "-O2", *options], cwd=work, env=env, check=True)

    compile_cj("--output-type=staticlib", src / "tlab.cj", "-o", "libtlab.a")
    compile_cj("--import-path=.", "--output-type=obj", src / "main.cj", "-o", "caller.o")
    # Cross-package specialization would benchmark concrete types instead.
    symbols = subprocess.check_output(["nm", "-u", work / "caller.o"], text=True)
    for fn in ("objects", "arrays", "check"):
        if f"tlab{len(fn)}{fn}IG_" not in symbols:
            raise RuntimeError(f"missing generic call to {fn}")
    binary = work / "stress"
    compile_cj("--import-path=.", "-L", ".", "-ltlab", src / "main.cj", "-o", binary)
    output = subprocess.check_output([binary], env=dict(env, cjHeapSize="64MB"), text=True)
    if output.strip() != "ok":
        raise RuntimeError(output)
    print(name, "GC stress passed", flush=True)
    return binary


candidate = build(args.compiler, "candidate")
if args.baseline:
    base = build(args.baseline, "baseline")
    env = dict(os.environ, cjHeapSize="512MB", cjProcessor="1")
    for case in ("objects", "tuples", "arrays"):
        pairs = []
        for i in range(-1, args.pairs):
            order = (candidate, base) if i % 2 else (base, candidate)
            times = {p: int(subprocess.check_output([p, case], env=env)) / 1e6 for p in order}
            if i >= 0:
                a, b = times[base], times[candidate]
                pairs.append((a, b, a / b))
                print(case, i + 1, a, b)
        a, b, ratio = map(median, zip(*pairs))
        print(f"{case} median {a:.3f} ms to {b:.3f} ms, median paired speedup {ratio:.3f}x")
