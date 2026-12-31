#!/usr/bin/env python3
"""Exercise fresh array fills and reference-bearing copies through an installed compiler."""

import argparse
import os
from pathlib import Path
import re
import subprocess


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


def read_ir(sdk, bitcode):
    env = {
        **os.environ,
        "LD_LIBRARY_PATH": ":".join(
            filter(None, (str(sdk / "third_party/llvm/lib"), os.environ.get("LD_LIBRARY_PATH")))
        ),
    }
    return subprocess.check_output(
        [sdk / "third_party/llvm/bin/llvm-dis", bitcode, "-o", "-"], env=env, text=True
    ).split("\n", 1)[1]


def optimized_function(modules, name):
    pattern = rf"^define [^\n]*@\S*{name}[^\n]*\n.*?^}}"
    for ir in modules:
        if match := re.search(pattern, ir, re.M | re.S):
            return match.group(0)
    raise AssertionError(f"missing optimized {name} IR")


def in_process_capture(sdk, output, env):
    # --save-temps selects the external backend. Capture bitcode at the
    # in-process LLVM entry points with the same probe as primitive_loop_codegen.
    probe = Path(__file__).resolve().parents[2] / "tests/integration/primitive_loop_codegen/capture_in_process.cpp"
    llvm = sdk / "third_party/llvm"
    library = output / "capture.so"
    subprocess.run([
        os.environ.get("CXX", "c++"), "-std=c++17", "-O2", "-fno-rtti", "-fno-exceptions",
        "-shared", "-fPIC", "-I", llvm / "include", probe, "-L", llvm / "lib",
        f"-Wl,-rpath,{llvm / 'lib'}", "-lLLVM", "-ldl", "-o", library,
    ], env=env, check=True)
    preload = os.pathsep.join(filter(None, (str(library), env.get("LD_PRELOAD"))))
    return dict(env, LD_PRELOAD=preload, CJCJ_TEST_IR_DIR=str(output), CJCJ_TEST_IR_ANCHOR="user.main")


def run(sdk, output, backend, check):
    source = Path(__file__).resolve().with_name("main.cj")
    output.mkdir(parents=True)
    env = {
        **os.environ,
        "CANGJIE_HOME": str(sdk),
        "CANGJIE_PATH": str(sdk / "modules/linux_x86_64_cjnative"),
        "LD_LIBRARY_PATH": ":".join(str(sdk / directory) for directory in (
            "runtime/lib/linux_x86_64_cjnative", "lib/linux_x86_64_cjnative",
            "third_party/llvm/lib", "tools/lib",
        )),
        "CJCJ_INPROCESS_BACKEND": backend,
    }
    binary = output / "check"
    compiler_env = in_process_capture(sdk, output, env) if backend == "1" else env
    save_temps = [] if backend == "1" else ["--save-temps", output]
    subprocess.run([sdk / "bin/cjc", source, "-O2", *save_temps, "-o", binary],
                   check=True, env=compiler_env, cwd=output)
    result = subprocess.check_output([binary, "513", "-1"], env=env, text=True)
    assert result.strip() == "fresh array fill and copy semantics passed", result
    print(f"backend={backend} {result.strip()}", flush=True)

    modules = []
    for bitcode in output.glob("*.opt.bc"):
        ir = subprocess.check_output([sdk / "third_party/llvm/bin/llvm-dis", bitcode, "-o", "-"],
                                     env=env, text=True)
        bitcode.with_suffix(".ll").write_text(ir)
        modules.append(ir)
    if check in ("both", "fill"):
        body = optimized_function(modules, "freshNullFill")
        assert re.search(r"store (?:i64 -7|[^\n]*<i64 -7)\b", body), "missing scalar initialization"
        barriers = len(re.findall(r"\b(?:call|invoke)\b[^\n]*@llvm\.cj\.gcwrite\.", body))
        print(f"backend={backend} freshNullFill write barriers={barriers}", flush=True)
        assert barriers == 0, "freshNullFill retained GC write barriers"
    if check in ("both", "copy"):
        body = optimized_function(modules, "copyEntries")
        blocks = re.split(r"^\S[^\n]*:\s+(?:;[^\n]*)?\n", body, flags=re.M)
        copies = [block for block in blocks if "call void @llvm.cj.array.copy.struct." in block]
        safepoint = "@CJ_MCC_HandleSafepoint"
        guarded = sum(safepoint in block for block in copies)
        # A fixed-size epilogue emitted by loop unrolling is still part of the
        # chunked path. Match the variable-length copy of the remainder.
        variable_copy = re.compile(r"@llvm\.cj\.array\.copy\.struct\.[^\n]*, i64 %[^)]*\)")
        remainder = sum(safepoint not in block and variable_copy.search(block) is not None for block in copies)
        print(f"backend={backend} copy blocks with loop safepoint={guarded}, remainder outside loop={remainder}",
              flush=True)
        assert guarded > 0, "missing chunked copy loop"
        assert remainder > 0, "variable-length copy still enters the safepoint loop"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sdk", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("backend", choices=["0", "1", "both"], nargs="?", default="both")
    parser.add_argument("check", choices=["fill", "copy", "both"], nargs="?", default="both")
    args = parser.parse_args()
    sdk, output = args.sdk.resolve(), args.output.resolve()
    if args.backend == "both":
        external, in_process = output / "external", output / "in-process"
        run(sdk, external, "0", args.check)
        run(sdk, in_process, "1", args.check)
        ext_ir = normalize_serializable_barriers(read_ir(sdk, external / "main.bc"))
        inp_ir = normalize_serializable_barriers(read_ir(sdk, in_process / "main.bc"))
        assert ext_ir == inp_ir, "frontend bitcode differs between backends"
        print("PASS fresh array external/in-process frontend bitcode parity")
    else:
        run(sdk, output, args.backend, args.check)
