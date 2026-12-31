"""Check x86-64 optimized IR and execute both compiler backend entry points."""

import argparse
import os
from pathlib import Path
import re
import subprocess


MANAGED_REF_LOAD = re.compile(
    r'^[ \t]+%(?:"[^"\n]*"|[\w.$-]+) = load ptr addrspace\(1\), ptr addrspace\(1\) ', re.M,
)
SERIALIZABLE_GCWRITE_REF = re.compile(
    r"call void \(ptr addrspace\(1\), ptr addrspace\(1\), ptr addrspace\(1\), \.\.\.\) "
    r"@llvm\.cj\.gcwrite\.ref\(ptr addrspace\(1\) ([^,\n]+), ptr addrspace\(1\) [^,\n]+, "
    r"ptr addrspace\(1\) ([^,\n]+), i32 [12]\)"
)
GCWRITE_REF_DECL = re.compile(
    r"; Function Attrs: nounwind willreturn memory\(argmem: readwrite\)\n"
    r"declare void @llvm\.cj\.gcwrite\.ref\([^\n]+\) #[0-9]+\n\n"
)


def normalize_serializable_barriers(ir):
    # External/bitcode emission keeps known write-barrier strength via
    # @llvm.cj.gcwrite.ref because LLVM 23 bitcode omits StoreInst cjStoreStrength,
    # whereas the in-process backend retains StoreInst in memory.
    ir = SERIALIZABLE_GCWRITE_REF.sub(
        r"store ptr addrspace(1) \1, ptr addrspace(1) \2, align 8", ir
    )
    return GCWRITE_REF_DECL.sub("", ir)


def function(ir, symbol):
    match = re.search(rf"^define [^\n]*@{symbol}\([^\n]*\{{\n(.*?)^}}", ir, re.M | re.S)
    if match is None:
        raise AssertionError(f"missing function {symbol}")
    return match[1]


def check_vectorization(sdk, env, ir, binary):
    kernels = (
        ("_CN7default9transformHv", r"xor <[0-9]+ x i16>", r"v?(?:pxor|pcmpeqw)"),
        ("_CN7default6divideHv", r"sdiv <[0-9]+ x i8>", r"v?(?:pmulhw|pmullw)"),
    )
    assert not re.search(r"<(?:vscale x )?[0-9]+ x ptr addrspace\(1\)>", ir), "managed pointer vector"
    objdump = sdk / "third_party/llvm/bin/llvm-objdump"
    for symbol, vector_op, packed_op in kernels:
        assert re.search(vector_op, function(ir, symbol)), f"missing vector arithmetic in {symbol}"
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
    assert MANAGED_REF_LOAD.search(body), "missing managed array backing read"
    argument = re.search(r"^define [^\n]*@_CN7default13arrayArgument[^\n]*", ir, re.M)
    assert argument and re.search(r"\bptr [^,]*dereferenceable\(24\)[^,]* %values\b", argument[0]), (
        "array argument is missing dereferenceable view storage"
    )


def check_optimized_view(ir):
    body = function(ir, "_CN7default10updateViewHCNY_10ViewHolderE")
    assert "@llvm.cj.gcread.struct." not in body, "optimized array view kept an aggregate read barrier"
    # The view's start and size stay typed scalar loads, so the element update
    # indexes the backing array directly instead of copying the view through memory.
    assert re.search(r"load i64, ptr addrspace\(1\)", body), "view fields are not scalar loads"
    # LLVM 23 canonicalizes the typed element address to a byte offset.
    assert re.search(
        r"getelementptr (?:(?:inbounds|nusw|nuw) )*(?:%ArrayLayout\.Int64, ptr addrspace\(1\)|i8, ptr addrspace\(1\) [^,\n]+, i64 %)",
        body,
    ), "element access does not index the backing array"
    assert re.search(r"store (?:i64|<[0-9]+ x i64>) [^,\n]+, ptr addrspace\(1\)", body), (
        "missing inlined array element store"
    )
    assert "@llvm.memcpy" not in body, "array view is still copied as an aggregate"
    label = r'(?:"[^"\n]*"|[\w.$-]+)'
    blocks = dict(re.findall(rf"^({label}):[^\n]*\n(.*?)(?=^{label}:|\Z)", body, re.M | re.S))
    edges = {name: re.findall(rf"\blabel %({label})", instructions) for name, instructions in blocks.items()}
    read_blocks = [name for name, instructions in blocks.items() if MANAGED_REF_LOAD.search(instructions)]
    assert read_blocks, "optimized array view lost the managed backing read"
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
    # Managed allocations cannot carry allockind("alloc") because LLVM would
    # delete observable OutOfMemoryError checks, and references stored into an
    # array escape for ZGC stack-root safety. The unused array container and its
    # write barriers are still eliminated, while element allocations stay live.
    assert "@CJ_MCC_NewObjArray" not in discarded and "@CJ_MCC_NewArray" not in discarded, (
        "discarded array container still allocates"
    )
    assert "@llvm.cj.gcwrite." not in discarded, "discarded array still emits write barriers"
    assert "@CJ_MCC_NewObject" in discarded, "element allocation OOM check was eliminated"
    assert "@CJ_MCC_NewObject" in retained, "escaping array elements lost their allocations"


def check_row_view(optimized_ir):
    symbol = r"_CN7default10rowProduct[^\s(]+"
    optimized = function(optimized_ir, symbol)
    assert ".peel" in optimized, "checked row accesses were not peeled"
    assert re.search(r"\bphi i64\b", optimized), "missing matrix induction"
    assert MANAGED_REF_LOAD.search(optimized), "matrix lost its managed row read"
    short = function(optimized_ir, r"_CN7default15shortRowProduct[^\s(]+")
    assert ".peel" not in short, "a short counted loop was peeled"


def check_checked_sum(ir):
    checked = function(ir, "_CN7default10checkedSumHlll")
    sibling = function(ir, r"_CN7default21checkedSumWithSiblingH[^\s(]+")
    varying = function(ir, "_CN7default10varyingSumHl")
    div_rem = function(ir, r"_CN7default13checkedDivRemH[^\s(]+")
    fast_path = re.compile(r"(?:checked\.sum\.fast:|\bmul nsw i128\b)")
    for body in (checked, sibling):
        assert fast_path.search(body), "invariant checked sum has no fast path"
        assert "@llvm.sadd.with.overflow.i64" in body, (
            "invariant checked sum lost its original overflow path"
        )
    assert not fast_path.search(varying), "loop-varying additions were folded"
    assert not fast_path.search(div_rem), "loop with division or remainder was folded"
    for op in ("sdiv", "srem"):
        assert re.search(rf"\b{op} i64\b", div_rem), f"missing {op} in the checked loop"


def build_probe(llvm, source, output, env, *flags):
    subprocess.run([
        os.environ.get("CXX", "c++"), "-std=c++17", "-O2", "-fno-rtti", "-fno-exceptions",
        "-I", llvm / "include", source, "-L", llvm / "lib", f"-Wl,-rpath,{llvm / 'lib'}",
        "-lLLVM", *flags, "-o", output,
    ], env=env, check=True)


def read_ir(llvm, bitcode, env):
    ir = subprocess.check_output([llvm / "bin/llvm-dis", bitcode, "-o", "-"], env=env, text=True)
    bitcode.with_suffix(".ll").write_text(ir)
    return ir


def check_backend(sdk, env, check, binary, frontend_ir, optimized_ir):
    if check in ("all", "vector"):
        check_vectorization(sdk, env, optimized_ir, binary)
    if check in ("all", "mask"):
        check_mask(optimized_ir)
    if check in ("all", "range"):
        check_stepped_ranges(optimized_ir)
    if check in ("all", "alloc"):
        check_allocations(optimized_ir)
    if check in ("all", "view"):
        check_view(frontend_ir)
        check_optimized_view(optimized_ir)
    if check in ("all", "row"):
        check_row_view(optimized_ir)
    if check in ("all", "sum"):
        check_checked_sum(optimized_ir)
    print(f"PASS primitive loop codegen ({check}, {binary.name})")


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
    llvm = sdk / "third_party/llvm"
    libdirs = (sdk / "runtime/lib/linux_x86_64_cjnative", llvm / "lib", sdk / "tools/lib")
    inherited = [path for path in os.environ.get("LD_LIBRARY_PATH", "").split(os.pathsep) if path]
    env = dict(os.environ, CANGJIE_HOME=str(sdk), LD_LIBRARY_PATH=os.pathsep.join([*map(str, libdirs), *inherited]))
    # Non-debug Linux ELF executables default to `-s`; `--export-dynamic` retains
    # `.dynsym` for `llvm-objdump --disassemble-symbols` without adding `-g` IR
    # metadata or forcing the external backend via `--save-temps`.
    # Pin `--apc=1` so adaptive `-O2` CGU splitting does not shard `main.bc`
    # across `0-main.bc`/`1-main.bc` when checking single-module IR parity.
    compile_args = [
        cjc, src, "-O2", "--apc=1", "--int-overflow", "wrapping", "--link-options=--export-dynamic",
    ]
    external, in_process = out / "external", out / "in-process"
    in_process_ir = out / "in-process-ir"
    in_process_ir.mkdir(exist_ok=True)
    for directory in (out, in_process_ir):
        for name in ("main.bc", "main.opt.bc"):
            (directory / name).unlink(missing_ok=True)
    capture = out / "capture-in-process.so"
    build_probe(llvm, src.with_name("capture_in_process.cpp"), capture, env, "-shared", "-fPIC", "-ldl")
    preload = os.pathsep.join(filter(None, (str(capture), env.get("LD_PRELOAD"))))
    subprocess.run(
        [*compile_args, f"--save-temps={out}", "-o", external], cwd=out,
        env=dict(env, CJCJ_INPROCESS_BACKEND="0"), check=True,
    )
    subprocess.run(
        [*compile_args, "-o", in_process], cwd=out,
        env=dict(env, CJCJ_INPROCESS_BACKEND="1", CJCJ_TEST_IR_DIR=str(in_process_ir), LD_PRELOAD=preload),
        check=True,
    )
    frontend = []
    for binary, directory in ((external, out), (in_process, in_process_ir)):
        subprocess.run([binary], cwd=out, env=env, check=True)
        frontend_ir = read_ir(llvm, directory / "main.bc", env)
        optimized_ir = read_ir(llvm, directory / "main.opt.bc", env)
        check_backend(sdk, env, args.check, binary, frontend_ir, optimized_ir)
        # llvm-dis adds a ModuleID comment containing the input bitcode path.
        frontend.append(normalize_serializable_barriers(frontend_ir.split("\n", 1)[1]))
    assert frontend[0] == frontend[1], "frontend LLVM IR differs between backends"
    print("PASS external/in-process frontend IR parity")


if __name__ == "__main__":
    main()
