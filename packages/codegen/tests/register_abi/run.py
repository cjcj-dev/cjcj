"""With a sourced Linux x64 SDK, run python3 run.py CANDIDATE [BASELINE].

Pass a baseline compiler to also time paired runs on one CPU.
"""

import os
from pathlib import Path
from statistics import median
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
SDK = Path(os.environ["CANGJIE_HOME"])
CJC = Path(sys.argv[1]).resolve()
FLAGS = ["-O2", "--fno-chir-function-inlining"]


def run(work, *cmd):
    return subprocess.check_output(cmd, cwd=work, text=True, timeout=180)


def definitions(work, module):
    ir = run(work, SDK / "third_party/llvm/bin/llvm-dis", module + ".bc", "-o", "-")
    return [line for line in ir.splitlines() if line.startswith("define ")], ir


def check_direct(work, *extra):
    run(work, CJC, *FLAGS, *extra, "--save-temps", ".", HERE / "direct.cj", "-o", "direct")
    lines, ir = definitions(work, "direct")

    def signature(fragment):
        matches = [line for line in lines if fragment in line and ".cold." not in line]
        assert len(matches) == 1, (fragment, matches)
        return matches[0]

    for name in ("shiftH", "originH", "offsetH", "swappedH", "relayI", "checkedH"):
        line = signature(name)
        assert line.startswith('define internal %"') and "sret(" not in line, line
    for name in ("shiftH", "swappedH", "relayI"):
        line = signature(name)
        result_type = line.split()[2]
        assert result_type + " %" in line, line
    assert "ptr %outerTI, ptr %thisTI" in signature("originH")
    assert any("invoke " in line and "checkedH" in line for line in ir.splitlines())
    if "--disable-reflection" not in extra:
        assert "sret(" in signature("Visible7previewH")

    # map is present in an interface table even after call devirtualization.
    for name in ("Worker3mapH", "Worker4textH", "Worker6valuesH", "Worker8optionalH", "Worker7objectsH"):
        assert "sret(" in signature(name), name
    assert "ptr addrspace(1) @" in signature("Worker6objectH")
    assert run(work, "./direct").strip() == "ok"


def check_library(work, producer, consumer):
    run(work, producer, *FLAGS, "--save-temps", ".", "--output-type=staticlib",
        HERE / "library.cj", "-o", "libshapes.a")
    lines, _ = definitions(work, "shapes")
    for name in ("Service6changeH", "Derived6changeH", "Service5labelH", "throughInterfaceH"):
        assert any(name in line and "sret(" in line for line in lines), name
    run(work, consumer, *FLAGS, "--import-path", ".", "-L", ".", "-lshapes",
        HERE / "client.cj", "-o", "client")
    assert run(work, "./client").strip() == "ok"


def benchmark(work, baseline):
    cpu = str(min(os.sched_getaffinity(0)))
    for name, compiler in (("base", baseline), ("new", CJC)):
        run(work, compiler, *FLAGS, "--save-temps", ".", HERE / "bench.cj", "-o", name)
        for module in ("bench", "bench.opt"):
            _, ir = definitions(work, module)
            lines = ir.splitlines()
            slots = sum("sret" in line and " = alloca " in line for line in lines)
            zeros = sum("call " in line and "llvm.cj.memset" in line for line in lines)
            print(name, module, slots, "sret allocas,", zeros, "cj.memset calls")
        # Each callee has both a recursive call and a call from main.
        for target in ("chooseStrH", "chooseArrH", "maybeH", "stepH", "passIR"):
            assert sum("call " in line and target in line for line in lines) >= 2, target

    checksums = {}
    samples = {}
    for i in range(42):
        for name in (("base", "new") if i % 2 == 0 else ("new", "base")):
            output = run(work, "taskset", "-c", cpu, "./" + name, "sample")
            for row in output.splitlines():
                case, ns, checksum = row.split()
                assert checksums.setdefault(case, checksum) == checksum, row
                if i >= 2:
                    samples.setdefault((case, name), []).append(int(ns) / 1e6)
    for case in checksums:
        before = median(samples[case, "base"])
        after = median(samples[case, "new"])
        wins = sum(a > b for a, b in zip(samples[case, "base"], samples[case, "new"]))
        print(f"{case} {before:.3f} ms -> {after:.3f} ms ({before / after:.3f}x, {wins}/40 faster)")


with tempfile.TemporaryDirectory() as temp:
    check_direct(temp)
    check_direct(temp, "--disable-reflection")
    check_library(temp, CJC, SDK / "bin/cjc")
    check_library(temp, SDK / "bin/cjc", CJC)
    if len(sys.argv) > 2:
        benchmark(temp, Path(sys.argv[2]).resolve())
print("Register ABI checks passed")
