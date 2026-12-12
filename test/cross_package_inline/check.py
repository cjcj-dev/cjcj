"""Build a library and its consumer independently, then check CHIR and LLVM IR."""

import argparse
import os
from pathlib import Path
import re
import subprocess


def function(text, prefix, name):
    match = re.search(rf"^{prefix}[^\n]*{name}H[^\n]*\{{\n(.*?)^}}", text, re.M | re.S)
    return match[1] if match else ""


def stage(out, name):
    paths = list((out / "fixture_CHIR").glob(f"*_{name}.chirtxt"))
    assert len(paths) == 1, (name, paths)
    return paths[0].read_text()


def check_stages(out):
    raw = stage(out, "AST_CHIR")
    inlined = stage(out, "FunctionInline")
    try:
        lambdas = stage(out, "LambdaInline")
    except AssertionError:
        lambdas = inlined

    simple = function(inlined, "func ", "simpleProbe")
    closure = function(lambdas, "func ", "closureProbe")
    dispatch = function(inlined, "func ", "dispatchProbe")
    iterator = function(inlined, "func ", "iteratorProbe")
    raw_dispatch = function(raw, "func ", "dispatchProbe")
    raw_iterator = function(raw, "func ", "iteratorProbe")
    assert "Invoke " in raw_dispatch and "Invoke " in raw_iterator, "the controls must begin as dispatches"
    return {
        "cross-package function, generic constructor and getter": bool(simple)
        and not re.search(r"\b(?:Apply|Invoke)\b[^\n]*waveinline|\b(?:Box|UnBoxToValue|UnBoxToRef)\b", simple),
        "generic method and constructor callbacks before RLE": bool(closure)
        and "Lambda" not in closure
        and not re.search(r"\b(?:Apply|Invoke)\s+(?:@_CN10waveinline|%)", closure),
        "non-generic imported interface target before RLE": bool(dispatch)
        and not re.search(r"\bInvoke\b|\bApply\b[^\n]*ConcreteAdjust5apply", dispatch),
        "imported iterator next before RLE": bool(iterator)
        and not re.search(r"\b(?:Invoke|Apply)\b[^\n]*4next", iterator),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sdk", type=Path)
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    sdk, out = args.sdk.resolve(), args.out.resolve()
    sources = Path(__file__).resolve().parent
    runtime = sdk / "runtime/lib/linux_x86_64_cjnative"
    llvm = sdk / "third_party/llvm"
    env = dict(os.environ, CANGJIE_HOME=str(sdk), CJCJ_INPROCESS_BACKEND="0",
               LD_LIBRARY_PATH=os.pathsep.join(map(str, (runtime, sdk / "tools/lib", llvm / "lib"))))
    cjc = sdk / "bin/cjc"

    def run(argv, cwd):
        return subprocess.run(argv, cwd=cwd, env=env, check=True, text=True)

    provider = out / "provider"
    provider.mkdir(parents=True, exist_ok=True)
    flags = ["-O2", "-j", "12", "--no-sub-pkg", "--int-overflow=wrapping"]
    run([cjc, sources / "provider.cj", *flags, "--output-type=staticlib", "-o", "libwaveinline.a"], provider)
    assert (provider / "waveinline.cjo").is_file()

    consumer = out / "consumer"
    consumer.mkdir(exist_ok=True)
    link = [f"--import-path={provider}", "-L", provider, "-lwaveinline"]
    run([cjc, sources / "main.cj", *flags, *link, "--dump-chir", "-o", "fixture"], consumer)
    run([consumer / "fixture"], consumer)
    checks = check_stages(consumer)

    llvm_only = out / "llvm-only"
    llvm_only.mkdir(exist_ok=True)
    run([cjc, sources / "main.cj", *flags, *link, "--fno-chir-function-inlining",
         f"--save-temps={llvm_only}", "-o", "fixture"], llvm_only)
    run([llvm_only / "fixture"], llvm_only)
    for suffix, path in (("", "frontend.ll"), (".opt", "optimized.ll")):
        run([llvm / "bin/llvm-dis", f"main{suffix}.bc", "-o", path], llvm_only)
    frontend = (llvm_only / "frontend.ll").read_text()
    optimized = (llvm_only / "optimized.ll").read_text()
    caller = function(optimized, "define ", "simpleProbe")
    checks["LLVM second chance with CHIR inlining disabled"] = (
        bool(re.search(r"^define available_externally [^\n]*@_CN10waveinline4stepHl\(", frontend, re.M))
        and bool(caller) and not re.search(r"\b(?:call|invoke)\b[^\n]*waveinline4step", caller)
        and '@":.ti"' not in frontend
    )
    for check, passed in checks.items():
        print(f"{'PASS' if passed else 'FAIL'} {check}")
    return int(not all(checks.values()))


if __name__ == "__main__":
    raise SystemExit(main())
