"""Check array-length ranges, inferred GC leaves and size-level function merging, in Cangjie and in fixed IR."""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess


def body(ir, name):
    match = re.search(rf"^define [^\n]*@{name}\(.*?^}}", ir, re.M | re.S)
    if not match:
        raise SystemExit(f"missing definition: {name}")
    return match[0]


def attributes(ir, name):
    header = body(ir, name).split("\n", 1)[0]
    group = re.search(r" #(\d+) ", header)
    return re.search(rf"^attributes #{group[1]} = .*$", ir, re.M)[0] if group else ""


def check_passes(run, sdk):
    """Check on fixed IR what the pass plugin must refuse to mark or to merge."""
    tests, plugin = Path(__file__).resolve().parent, sdk / "third_party/llvm/lib/libcjcj-llvm-passes-plugin.so"

    def opt(file, passes, *options):
        return run(sdk / "third_party/llvm/bin/opt", f"--load-pass-plugin={plugin}", f"--passes={passes}", *options,
                   "-S", tests / file, "-o", "-")

    def leaves(*options):
        ir = opt("leaf.ll", "cj-specific-opt<O2>", *options)
        names = re.findall(r"^define [^\n]*@(\w+)\(", ir, re.M)
        return {name for name in names if '"gc-leaf-function"' in attributes(ir, name)}

    marked = leaves()
    if marked != {"plain"}:
        raise SystemExit(f"GC leaves are {sorted(marked)}, expected only plain")
    print("PASS barrier and library calls block GC leaf inference")
    for option in ("--control-flow-flatten", "--control-flow-bogus", "--obf-string", "--obf-const"):
        if leaves(option):
            raise SystemExit(f"{option} does not disable GC leaf inference")
    print("PASS obfuscation disables GC leaf inference")

    keyed = opt("merge.ll", "cj-merge-key")
    keys = {name: re.search(r'"cj-merge-key"(?:="([^"]*)")?', attributes(keyed, name))[1]
            for name in ("agg0", "agg1", "obj0", "obj1", "same0", "same1")}
    if keys["agg0"] == keys["agg1"] or keys["obj0"] == keys["obj1"] or keys["same0"] != keys["same1"]:
        raise SystemExit(f"unexpected merge keys: {keys}")
    merged = opt("merge.ll", "cj-merge-key,mergefunc,cj-merge-key-cleanup")
    for name in ("agg0", "agg1", "obj0", "obj1"):
        if " mul " not in body(merged, name):
            raise SystemExit(f"{name} was merged with a body of another layout")
    thunks = [name for name in ("same0", "same1") if " mul " not in body(merged, name)]
    if len(thunks) != 1 or not re.search(r"= call i64 @same\d\(", body(merged, thunks[0])):
        raise SystemExit(f"expected one forwarding function without a tail call: {thunks}")
    if "cj-merge-key" in merged:
        raise SystemExit("cj-merge-key remains after cleanup")
    for name, call in (("forward", "tail call"), ("forwardMust", "musttail call"), ("selfRecursive", "tail call")):
        if f"= {call} i64 @" not in body(merged, name):
            raise SystemExit(f"{name} lost its {call}")
    print("PASS layouts separate functions and only merged functions are rewritten")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sdk", type=Path)
    parser.add_argument("out", type=Path)
    args = parser.parse_args()
    sdk, out = args.sdk.resolve(), args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    source = Path(__file__).resolve().parent / "main.cj"
    libraries = [sdk / "runtime/lib/linux_x86_64_cjnative", sdk / "lib/linux_x86_64_cjnative",
                 sdk / "tools/lib", sdk / "third_party/llvm/lib"]
    env = dict(os.environ, CANGJIE_HOME=str(sdk), LD_LIBRARY_PATH=os.pathsep.join(map(str, libraries)))

    def run(*command):
        return subprocess.run(command, env=env, cwd=out, check=True, text=True, stdout=subprocess.PIPE).stdout

    check_passes(run, sdk)
    outputs, ir = {}, {}
    for level in ("-O0", "-O2", "-Os", "-Oz"):
        # The default path runs LLVM in process; --save-temps runs external opt and llc.
        for external in (False, True):
            key = level + ("-external" if external else "")
            temps = out / f"temps{key}"
            if external:
                shutil.rmtree(temps, ignore_errors=True)
                temps.mkdir()
            binary = out / f"main{key}"
            run(sdk / "bin/cjc", source, level, *(["--save-temps", temps] if external else []), "-o", binary)
            outputs[key] = run(binary)
            if external:
                for kind in ("bc", "opt.bc"):
                    ir[level, kind] = "".join(run(sdk / "third_party/llvm/bin/llvm-dis", file, "-o", "-")
                                              for file in sorted(temps.glob(f"*.{kind}"))
                                              if kind == "opt.bc" or not file.name.endswith(".opt.bc"))
    for key, text in outputs.items():
        if text != outputs["-O0"]:
            raise SystemExit(f"{key} output differs from -O0:\n{text}")
    print("PASS output at all levels, in process and external")

    raw, optimized = ir["-O2", "bc"], ir["-O2", "opt.bc"]
    ranges = re.findall(r"^(!\d+) = !{i64 0, i64 (?:-9223372036854775808|9223372036854775807)}$", raw, re.M)
    if not any(f"!range {node}" in body(raw, "_CN7default7lastSumHRNat5ArrayIlE") for node in ranges):
        raise SystemExit("array length load has no non-negative range")
    print("PASS array length range")

    if '"gc-leaf-function"' not in attributes(optimized, "_CN7default7leafMixHll"):
        raise SystemExit("leafMix is not a GC leaf")
    for name in ("_CN7default5recurHl", "_CN7default11loopUnknownHl"):
        if '"gc-leaf-function"' in attributes(optimized, name):
            raise SystemExit(f"{name} must not be a GC leaf")
        if "statepoint" not in body(optimized, name):
            raise SystemExit(f"{name} lost its safepoints")
    print("PASS GC leaf inference")

    copies = {level: len(re.findall(r"i64 %\S+, i64 7919\b", ir[level, "opt.bc"])) for level in ("-O2", "-Os", "-Oz")}
    if copies["-O2"] < 2 or copies["-Os"] != 1 or copies["-Oz"] != 1:
        raise SystemExit(f"unexpected copies of the duplicated body: {copies}")
    print("PASS identical functions merged at -Os and -Oz only")
    if any("cj-merge-key" in text for text in ir.values()):
        raise SystemExit("cj-merge-key remains in the final IR")
    print("PASS no merge key in the final IR")


if __name__ == "__main__":
    main()
