"""Run with tests/run.py option_generic_return SDK OUT in the SDK environment."""
import argparse
import os
from pathlib import Path
import re
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("sdk", type=Path)
parser.add_argument("out", type=Path)
args = parser.parse_args()
sdk = args.sdk.resolve()
source = Path(__file__).resolve().with_name("main.cj")
libs = (sdk / "runtime/lib/linux_x86_64_cjnative", sdk / "tools/lib", sdk / "third_party/llvm/lib")
env = dict(os.environ, CANGJIE_HOME=str(sdk), LD_LIBRARY_PATH=os.pathsep.join(map(str, libs)))

for name, flags in (("O0", ["-O0"]), ("O2", ["-O2"]), ("full", ["-O2", "--lto=full"])):
    work = args.out.resolve() / name
    work.mkdir(parents=True, exist_ok=True)
    if name == "O2":
        flags.extend(["--save-temps", "."])
    subprocess.run([sdk / "bin/cjc", *flags, source, "-o", "check"], cwd=work, env=env, check=True)
    output = subprocess.check_output(
        [work / "check"], cwd=work, env=dict(env, cjHeapSize="64MB"), text=True
    )
    if output.strip() != "ok":
        raise RuntimeError(output)
    if name == "O2":
        # Inspect CodeGen before LLVM can inline the callee or elide the copy.
        ir = subprocess.check_output(
            [sdk / "third_party/llvm/bin/llvm-dis", "main.bc", "-o", "-"], cwd=work, env=env, text=True
        )
        body = re.search(r"^define [^\n]*8snapshotIG_[^\n]*\{\n(.*?)^}", ir, re.M | re.S)
        if not body or not re.search(r"call void %\S+\(.*sret\(%CJ.DynamicResult\)", body[1]):
            raise RuntimeError("missing indirect generic call in snapshot")
        count = body[1].count("@llvm.cj.alloca.generic(")
        if count != 1:
            raise RuntimeError(f"expected one result box in snapshot, found {count}")
    print(name, "passed")
