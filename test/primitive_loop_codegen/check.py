"""Check x86-64 optimized IR and execute both compiler backend entry points."""

import argparse
import os
from pathlib import Path
import re
import subprocess


def function(ir, symbol):
    match = re.search(rf"^define [^\n]*@{symbol}\([^\n]*\{{\n(.*?)^}}", ir, re.M | re.S)
    if match is None:
        raise AssertionError(f"missing function {symbol}")
    return match[1]


def check_vectorization(sdk, env, ir, binaries):
    kernels = (
        ("_CN7default9transformHv", r"xor <[0-9]+ x i16>", r"v?(?:pxor|pcmpeqw)"),
        ("_CN7default6divideHv", r"sdiv <[0-9]+ x i8>", r"v?(?:pmulhw|pmullw)"),
    )
    assert not re.search(r"<(?:vscale x )?[0-9]+ x ptr addrspace\(1\)>", ir), "managed pointer vector"
    objdump = sdk / "third_party/llvm/bin/llvm-objdump"
    for symbol, vector_op, packed_op in kernels:
        assert re.search(vector_op, function(ir, symbol)), f"missing vector arithmetic in {symbol}"
        for binary in binaries:
            result = subprocess.run(
                [objdump, f"--disassemble-symbols={symbol}", binary], env=env, capture_output=True, text=True,
            )
            assert result.returncode == 0, f"llvm-objdump failed for {binary.name}:{symbol} (rc={result.returncode})"
            assert re.search(rf"\b{packed_op}\b", result.stdout), f"missing packed arithmetic in {binary.name}:{symbol}"

    infinite_loop = function(ir, r"_CN7default13unboundedLoop[A-Za-z0-9]+")
    assert re.search(r"@llvm\.cj\.gc\.statepoint.*@CJ_MCC_HandleSafepoint", infinite_loop), (
        "missing poll in the unbounded loop"
    )
    allocating_loop = function(ir, "_CN7default14allocatingLoopHl")
    assert re.search(r"@llvm\.cj\.gc\.statepoint.*@CJ_MCC_NewArray64", allocating_loop), (
        "missing array allocation statepoint"
    )


def check_mask(ir):
    folded = function(ir, "_CN7default12disjointMaskHl")
    assert "4294967296" in folded and "ret i64" in folded, "zero-trip result must retain the seed"
    assert not re.search(r"\band\s+(?:i64|<)", folded), "disjoint reduction still present"
    unknown = function(ir, "_CN7default11unknownMaskHlll")
    assert re.search(r"\band\s+(?:i64|<)", unknown), "unknown reduction was folded"


def check_view(ir):
    body = function(ir, "_CN7default10updateViewHCNY_10ViewHolderE")
    assert "@llvm.cj.gcread.struct." not in body, "array view uses an aggregate read barrier"
    assert "@llvm.cj.gcread.ref(" in body, "missing managed array backing read"
    argument = re.search(r"^define [^\n]*@_CN7default13arrayArgument[^\n]*", ir, re.M)
    assert argument and re.search(r"\bptr [^,]*dereferenceable\(24\)[^,]* %values\b", argument[0]), (
        "array argument is missing dereferenceable view storage"
    )


def check_optimized_view(ir):
    body = function(ir, "_CN7default10updateViewHCNY_10ViewHolderE")
    assert "@llvm.cj.gcread.struct." not in body, "optimized array view kept an aggregate read barrier"
    assert "@llvm.cj.gcread.ref(" in body, "optimized array view lost the backing read barrier"
    # The view's start and size stay typed scalar loads, so the element update
    # indexes the backing array directly instead of copying the view through memory.
    assert re.search(r"load i64, ptr addrspace\(1\)", body), "view fields are not scalar loads"
    assert re.search(r"getelementptr inbounds %ArrayLayout\.Int64, ptr addrspace\(1\)", body), \
        "element access does not index the backing array"
    assert "@llvm.memcpy" not in body, "array view is still copied as an aggregate"
    label = r'(?:"[^"\n]*"|[\w.$-]+)'
    blocks = dict(re.findall(rf"^({label}):[^\n]*\n(.*?)(?=^{label}:|\Z)", body, re.M | re.S))
    edges = {name: re.findall(rf"\blabel %({label})", instructions) for name, instructions in blocks.items()}
    read_blocks = [name for name, instructions in blocks.items() if "@llvm.cj.gcread.ref(" in instructions]
    assert read_blocks, "missing backing read block"
    for name in read_blocks:
        seen = set()
        pending = list(edges.get(name, ()))
        while pending:
            block = pending.pop()
            assert block != name, "array view's backing read is still inside a loop"
            if block not in seen:
                seen.add(block)
                pending.extend(edges.get(block, ()))


def check_stepped_ranges(ir):
    for symbol in (r"_CN7default10steppedSumHll", r"_CN7default9storedSumH[^\s(]+"):
        body = function(ir, symbol)
        assert re.search(r"\bphi i(?:8|64)\b", body), f"missing scalar induction in {symbol}"
        assert not re.search(r"@CJ_MCC_NewObject|\b(?:call|invoke)\b[^\n]*Countable", body), (
            f"boxed range iteration in {symbol}"
        )
        assert not re.search(r"@llvm\.cj\.gc\.statepoint[^\n]*ptr(?: addrspace\(1\))? %", body), (
            f"indirect range dispatch in {symbol}"
        )


def check_allocations(ir):
    discarded = function(ir, "_CN7default15discardedValuesHv")
    retained = function(ir, "_CN7default14retainedValuesHl")
    assert "@CJ_MCC_NewObject" not in discarded, "discarded array elements still allocate"
    assert "@CJ_MCC_NewObject" in retained, "escaping array elements lost their allocations"


def check_row_view(frontend_ir, optimized_ir):
    symbol = r"_CN7default10rowProduct[^\s(]+"
    frontend = function(frontend_ir, symbol)
    optimized = function(optimized_ir, symbol)
    assert ".peel" in frontend, "checked row accesses were not peeled"
    assert re.search(r"\bphi i64\b", optimized), "missing matrix induction"
    assert "@llvm.cj.gcread.ref(" in optimized, "matrix lost its managed read barrier"
    short = function(frontend_ir, r"_CN7default15shortRowProduct[^\s(]+")
    assert ".peel" not in short, "a short counted loop was peeled"


def check_checked_sum(ir):
    checked = function(ir, "_CN7default10checkedSumHlll")
    varying = function(ir, "_CN7default10varyingSumHl")
    assert "checked.sum.fast:" in checked, "invariant checked sum has no fast path"
    assert "checked.sum.loop:" in checked and "@llvm.sadd.with.overflow.i64" in checked, (
        "invariant checked sum lost its original overflow path"
    )
    assert "checked.sum.fast:" not in varying, "loop-varying additions were folded"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("sdk", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument(
        "--check", choices=("all", "vector", "mask", "view", "range", "alloc", "row", "sum"), default="all",
    )
    args = parser.parse_args()
    sdk, out = args.sdk.resolve(), args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    src = Path(__file__).resolve().with_name("main.cj")
    cjc = sdk / "bin/cjc"
    libdirs = (sdk / "runtime/lib/linux_x86_64_cjnative", sdk / "third_party/llvm/lib", sdk / "tools/lib")
    inherited = [path for path in os.environ.get("LD_LIBRARY_PATH", "").split(os.pathsep) if path]
    env = dict(os.environ, CANGJIE_HOME=str(sdk), LD_LIBRARY_PATH=os.pathsep.join([*map(str, libdirs), *inherited]))
    compile_args = [cjc, src, "-O2", "--int-overflow", "wrapping"]
    external, in_process = out / "external", out / "in-process"
    subprocess.run([*compile_args, f"--save-temps={out}", "-o", external], cwd=out, env=env, check=True)
    subprocess.run(
        [*compile_args, "-o", in_process], cwd=out, env=dict(env, CJCJ_INPROCESS_BACKEND="1"), check=True,
    )
    for binary in (external, in_process):
        subprocess.run([binary], cwd=out, env=env, check=True)

    dis = sdk / "third_party/llvm/bin/llvm-dis"
    ir = subprocess.check_output([dis, out / "main.opt.bc", "-o", "-"], env=env, text=True)
    (out / "main.opt.ll").write_text(ir)
    if args.check in ("all", "vector"):
        check_vectorization(sdk, env, ir, (external, in_process))
    if args.check in ("all", "mask"):
        check_mask(ir)
    if args.check in ("all", "range"):
        check_stepped_ranges(ir)
    if args.check in ("all", "alloc"):
        check_allocations(ir)
    if args.check in ("all", "view", "row", "sum"):
        frontend_ir = subprocess.check_output([dis, out / "main.bc", "-o", "-"], env=env, text=True)
        (out / "main.ll").write_text(frontend_ir)
        if args.check in ("all", "view"):
            check_view(frontend_ir)
            check_optimized_view(ir)
        if args.check in ("all", "row"):
            check_row_view(frontend_ir, ir)
        if args.check in ("all", "sum"):
            check_checked_sum(frontend_ir)
    print(f"PASS primitive loop codegen ({args.check})")


if __name__ == "__main__":
    main()
