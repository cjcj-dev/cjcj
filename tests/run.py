#!/usr/bin/env python3
"""Run a regression suite from the checkout root. See tests/README.md for inputs."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
CODEGEN = (
    "primitive_loop_codegen", "fresh_array_fill", "sret_dse", "option_generic_return", "short_string_equality",
    "startup_section_codegen", "aggregate_and_literal_codegen", "cross_package_inline", "cross_package_inline_safety",
)
ENTRIES = (
    "run.py", "run.sh", "run.mjs", "check.py", "build.sh", "verify.py", "compare.py",
    "assert-stage.mjs", "linker-response.mjs", "check-machine.mjs", "generate_read_surface.py",
)


def discover():
    entries = {
        "diffopt": ROOT / "tests/diffopt_r2g.sh",
        "macro_stack": ROOT / "tests/integration/runtime_param_layout/stack/run.sh",
    }
    for area in ("tests", "tests/integration", "tests/gates"):
        for folder in (ROOT / area).glob("*"):
            if not folder.is_dir():
                continue
            for name in ENTRIES:
                if (folder / name).is_file():
                    if folder.name in entries:
                        raise ValueError(f"ambiguous test directory: {folder.name}")
                    entries[folder.name] = folder / name
                    break
    for script in (ROOT / "tests/gates").glob("*"):
        if script.suffix not in (".py", ".mjs", ".sh"):
            continue
        if script.stem in ("zx_gate_lib", "difftest-loader-fixtures", "difftest-summary"):
            continue
        entries[script.name] = script
    return entries


def wrap_windows_script(argv):
    executable = str(argv[0])
    if os.name == "nt" and executable.lower().endswith((".cmd", ".bat")):
        return [os.environ.get("COMSPEC", "cmd.exe"), "/c", executable, *argv[1:]]
    return argv


def local_zx():
    executable = shutil.which("zx")
    if executable:
        version = subprocess.run(wrap_windows_script([executable, "--version"]), capture_output=True, text=True)
        if version.returncode == 0 and version.stdout.startswith("8."):
            return Path(executable).resolve()


def command(file):
    if file.suffix == ".py":
        return [sys.executable, file]
    if file.suffix == ".sh":
        return ["bash", file]
    if file.name.endswith(".test.mjs"):
        return ["node", "--test", file]
    with file.open(encoding="utf-8") as source:
        if "zx" in source.readline():
            zx = local_zx()
            if zx:
                return wrap_windows_script([zx, file])
            return wrap_windows_script([shutil.which("npx") or "npx", "--yes", "zx@8", file])
    return ["node", file]


def run(argv):
    result = subprocess.run(argv, cwd=ROOT)
    if result.returncode:
        raise SystemExit(result.returncode if result.returncode > 0 else 128 - result.returncode)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--list", action="store_true", help="show suites and their entry points")
    parser.add_argument("suite", nargs="?")
    parser.add_argument("args", nargs=argparse.REMAINDER, help="arguments for the selected entry point")
    args = parser.parse_args()
    entries = discover()
    if args.list:
        print("sdk_build\tNode SDK build tests")
        print("host\tSDK, shim and standalone harness tests")
        print("codegen SDK OUT\t" + ", ".join(CODEGEN))
        for name, file in sorted(entries.items()):
            print(f"{name}\t{file.relative_to(ROOT)}")
    elif args.suite in ("sdk_build", "host"):
        files = sorted((ROOT / "tests/sdk_build").glob("*.test.mjs"))
        if args.suite == "host":
            zx = local_zx()
            if zx:
                os.environ.setdefault("DIFFTEST_TEST_ZX", str(zx))
            files.extend(sorted((ROOT / "runtime_shim/tests").glob("*.test.mjs")))
            files.extend(sorted((ROOT / "tests/gates").glob("*.test.mjs")))
            run([sys.executable, "tests/integration/store_strength/test_checker.py"])
        run(["node", "--test", *args.args, *files])
    elif args.suite == "codegen":
        if len(args.args) != 2:
            parser.error("codegen requires SDK and OUT")
        sdk, out = map(Path, args.args)
        for name in CODEGEN:
            run([*command(entries[name]), sdk, out / name])
    elif args.suite in entries:
        run([*command(entries[args.suite]), *args.args])
    else:
        parser.error("select a suite from --list")


if __name__ == "__main__":
    main()
