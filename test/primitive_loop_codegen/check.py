"""Check x86-64 native lowering through both compiler backend entry points."""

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
        ("_CN7default6divideHv", r"sdiv <[0-9]+ x i8>", r"v?pmul(?:h|l)w"),
    )
    assert not re.search(r"<(?:vscale x )?[0-9]+ x ptr addrspace\(1\)>", ir), "managed pointer vector"
    for symbol, vector_op, packed_op in kernels:
        assert re.search(vector_op, function(ir, symbol)), f"missing vector arithmetic in {symbol}"
        for binary in binaries:
            asm = subprocess.check_output(
                [sdk / "third_party/llvm/bin/llvm-objdump", f"--disassemble-symbols={symbol}", binary],
                env=env, text=True,
            )
            assert re.search(rf"\b{packed_op}\b", asm), f"missing packed arithmetic in {binary.name}:{symbol}"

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


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("sdk", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--check", choices=("all", "vector", "mask", "view"), default="all")
    args = parser.parse_args()
    sdk, out = args.sdk.resolve(), args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    src = Path(__file__).resolve().with_name("main.cj")
    cjc = sdk / "bin/cjc"
    libdirs = (sdk / "runtime/lib/linux_x86_64_cjnative", sdk / "third_party/llvm/lib", sdk / "tools/lib")
    env = dict(os.environ, CANGJIE_HOME=str(sdk), LD_LIBRARY_PATH=os.pathsep.join(map(str, libdirs)))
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
    if args.check in ("all", "view"):
        frontend_ir = subprocess.check_output([dis, out / "main.bc", "-o", "-"], env=env, text=True)
        (out / "main.ll").write_text(frontend_ir)
        check_view(frontend_ir)
    print(f"PASS primitive loop codegen ({args.check})")


if __name__ == "__main__":
    main()
