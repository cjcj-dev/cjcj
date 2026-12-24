#!/usr/bin/env python3
"""Check that calls into Cangjie preserve the callee-saved registers, at -O0 and -O2."""
import argparse
import os
from pathlib import Path
import platform
import subprocess
import sys


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sdk", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--self-check", action="store_true",
                        help="only check that a broken register is reported")
    args = parser.parse_args()
    sdk, out = args.sdk.resolve(), args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    fixtures = Path(__file__).resolve().parent
    system = {"Linux": "linux", "Darwin": "darwin"}.get(platform.system())
    arch = {"x86_64": "x86_64", "arm64": "aarch64", "aarch64": "aarch64"}.get(platform.machine())
    if not system or not arch:
        sys.exit(f"unsupported host: {platform.system()} {platform.machine()}")
    target = f"{system}_{arch}_cjnative"
    libraries = [sdk / "runtime/lib" / target, sdk / "lib" / target, sdk / "tools/lib", sdk / "third_party/llvm/lib"]
    variable = "DYLD_LIBRARY_PATH" if system == "darwin" else "LD_LIBRARY_PATH"
    env = dict(os.environ, CANGJIE_HOME=str(sdk), **{variable: os.pathsep.join(map(str, libraries))})
    # The C compiler belongs to the host and must not load the SDK's libraries.
    cc = os.environ.get("CC", "cc")
    objects = [out / "driver.o", out / "csr_call.o"]
    subprocess.run([cc, "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror", "-c", fixtures / "driver.c",
                    "-o", objects[0]], check=True)
    subprocess.run([cc, "-c", fixtures / "csr_call.S", "-o", objects[1]], check=True)

    failures = []
    for level in ["-O0", "-O2"]:
        binary = out / f"csr{level}"
        subprocess.run([sdk / "bin/cjc", fixtures / "cases.cj", *objects, level, "-o", binary],
                       env=env, cwd=out, check=True)
        for argv in [["--self-check"]] if args.self_check else [["--self-check"], []]:
            print(f"{binary.name} {' '.join(argv)}".rstrip(), flush=True)
            result = subprocess.run([binary, *argv], env=env, cwd=out, timeout=300)
            if result.returncode:
                failures.append(f"{binary.name} {' '.join(argv)} rc={result.returncode}")
    if failures:
        sys.exit("\n".join(failures))


if __name__ == "__main__":
    main()
