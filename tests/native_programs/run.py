"""Compile and execute standalone semantic regressions against a Linux x64 SDK."""
import argparse
import os
from pathlib import Path
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sdk", type=Path)
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    sdk, out = args.sdk.resolve(), args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    fixtures = Path(__file__).resolve().parent
    libraries = [sdk / "runtime/lib/linux_x86_64_cjnative", sdk / "lib/linux_x86_64_cjnative",
                 sdk / "tools/lib", sdk / "third_party/llvm/lib"]
    env = dict(os.environ, CANGJIE_HOME=str(sdk), LD_LIBRARY_PATH=os.pathsep.join(map(str, libraries)))
    cases = {
        fixtures / "catch_unit_any.cj": [["unit"], ["control"]],
        fixtures / "debug_phi.cj": [[]],
        fixtures / "slp_gc_relocate.cj": [[]],
        fixtures / "for_in_finally.cj": [[]],
        fixtures / "subassign_r5_min.cj": [[]],
        fixtures / "stack_overflow_alignment.cj": [[]],
        fixtures.parent / "constructor_receiver/consumer.cj": [[]],
    }
    options = {"debug_phi.cj": ["-g"]}
    failures = []
    for source, runs in cases.items():
        for level in ["-O0", "-O2"]:
            binary = out / (source.stem + level)
            result = subprocess.run([sdk / "bin/cjc", *options.get(source.name, []), source, level, "-o", binary],
                                    env=env, cwd=out)
            if result.returncode:
                failures.append(f"{binary.name} compile rc={result.returncode}")
                continue
            for argv in runs:
                result = subprocess.run([binary, *argv], env=env, cwd=out)
                if result.returncode:
                    failures.append(f"{binary.name} {argv} run rc={result.returncode}")
                else:
                    print("PASS", source.name, level, *argv, flush=True)
    if failures:
        raise SystemExit("\n".join(failures))


if __name__ == "__main__":
    main()
