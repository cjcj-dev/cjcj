"""Check short String equality for byte slices and the ordinary fallback."""

import argparse
import os
from pathlib import Path
import subprocess


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("sdk", type=Path)
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    sdk, out = args.sdk.resolve(), args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, CANGJIE_HOME=str(sdk), CJCJ_INPROCESS_BACKEND="0",
               LD_LIBRARY_PATH=str(sdk / "runtime/lib/linux_x86_64_cjnative"))
    source = Path(__file__).with_name("main.cj").resolve()
    binary = out / "fixture"
    subprocess.run([sdk / "bin/cjc", source, "-O2", f"--save-temps={out}", "-o", binary],
                   env=env, cwd=out, check=True)
    tests = {"": 1, "å": 2, "abcde": 4, "12345678": 5, "123456789": 6,
             "axcde": 0, "abcdx": 0, "a": 0, "åx": 0}
    for value, want in tests.items():
        result = subprocess.run([binary, f"xx{value}yy", value], env=env, cwd=out,
                                text=True, capture_output=True, check=True)
        assert result.stdout == f"{want}\n3\ntrue\n", (value, result.stdout, result.stderr)
    print("PASS matching and mismatching byte slices, empty and non-ASCII strings, embedded NUL")
    frontend = subprocess.check_output([sdk / "third_party/llvm/bin/llvm-dis", out / "main.bc", "-o", "-"],
                                       env=env, text=True)
    (out / "frontend.ll").write_text(frontend)
    short = frontend.count("\nstring.compare.bytes")
    fallback = frontend.count("call i1 @_CNat6StringeqHRNatY0_E")
    print(f"{'PASS' if short == 4 else 'FAIL'} short byte comparison blocks = {short}")
    print(f"{'PASS' if fallback == 2 else 'FAIL'} dynamic and long String equality calls = {fallback}")
    return int(short != 4 or fallback != 2)


if __name__ == "__main__":
    raise SystemExit(main())
