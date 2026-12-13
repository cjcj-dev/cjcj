"""Compare string lowering with an installed STS SDK on Linux x86-64."""

import argparse
import os
from pathlib import Path
import re
import subprocess


def run(sdk, output, level, inspect):
    output.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, CANGJIE_HOME=str(sdk),
               CANGJIE_PATH=str(sdk / "modules/linux_x86_64_cjnative"),
               LD_LIBRARY_PATH=os.pathsep.join(str(sdk / directory) for directory in (
                   "runtime/lib/linux_x86_64_cjnative", "lib/linux_x86_64_cjnative",
                   "third_party/llvm/lib", "tools/lib")))
    source = Path(__file__).resolve().with_name("main.cj")
    binary = output / "fixture"
    flags = ["--save-temps", output] if inspect else []
    subprocess.run([sdk / "bin/cjc", source, level, *flags, "-o", binary],
                   cwd=output, env=env, check=True)
    result = subprocess.check_output([binary], cwd=output, env=env)
    if inspect:
        ir = subprocess.check_output([sdk / "third_party/llvm/bin/llvm-dis",
                                      output / "main.bc", "-o", "-"], text=True, env=env)
        (output / "frontend.ll").write_text(ir)
        scalar = re.search(r"^define [^\n]*@_CN7default12appendScalarH.*?^}", ir, re.M | re.S)
        assert scalar and "StringBuilder6appendHc(" in scalar[0], "missing direct Rune append"
        assert "RawArray<Rune>" not in scalar[0], "temporary Rune array survived"
        assert "string.compare.bytes" in ir, "missing short literal comparisons"
        for method in ("10startsWith", "8endsWith"):
            calls = [line for line in ir.splitlines() if f"call i1 @_CNat6String{method}" in line]
            assert calls and all("(ptr %string.literal" in line for line in calls), calls
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sdk", type=Path)
    parser.add_argument("sts", type=Path)
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    for level in ("-O0", "-O2"):
        directory = args.out.resolve() / level
        expected = run(args.sts.resolve(), directory / "sts", level, False)
        actual = run(args.sdk.resolve(), directory / "candidate", level, level == "-O2")
        assert actual == expected and actual.endswith(b"ok\n"), (actual, expected)
        print(f"PASS {level} UTF-8 views, Rune append, conversion failures and shared strings")


if __name__ == "__main__":
    main()
