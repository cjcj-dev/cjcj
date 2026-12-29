#!/usr/bin/env bash
# Run with the compiler and LLVM pass plugin staged in CANGJIE_HOME.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$here"/{builder,main}.cj "$work/"
cd "$work"
cjc="$CANGJIE_HOME/bin/cjc"
dis="$CANGJIE_HOME/third_party/llvm/bin/llvm-dis"
"$cjc" -O2 builder.cj --output-type=staticlib -o libbuilder.a
"$cjc" -O2 --save-temps . main.cj --import-path . -L . -lbuilder -o stress
"$dis" main.bc -o before.ll
"$dis" main.opt.bc -o after.ll
"$CANGJIE_HOME/third_party/llvm/bin/opt" \
    -load-pass-plugin="$CANGJIE_HOME/third_party/llvm/lib/libcjcj-llvm-passes-plugin.so" \
    -passes='cj-ir-verify<post-statepoint>,verify' -disable-output main.opt.bc

python3 - <<'PY'
import re
from pathlib import Path

def body(stage, name):
    ir = Path(stage + ".ll").read_text()
    fn = re.search(r"^define [^\n]*" + name + r"H[^\n]*\{\n(.*?)^}", ir, re.M | re.S)
    assert fn, name
    return fn[1]

# Check before LLVM can independently stack-promote the builder.
assert "llvm.cj.malloc.object" not in body("before", "buildPair")
assert "CJ_MCC_NewObject" not in body("after", "buildPair")
report = body("after", "report")
branch = re.search(r"br i1 %failed, label %([\w.]+), label %", report)
assert branch and report.count("@CJ_MCC_NewObject") == 1, report
cold = re.search(r"^" + re.escape(branch[1]) + r":.*?(?=^\S|\Z)", report, re.M | re.S)
assert cold and "@CJ_MCC_NewObject" in cold[0], report
assert re.search(r'@CJ_MCC_InvokeGC.*"gc-live".*%child', report), report
assert re.search(r'@CJ_MCC_NewObject.*"gc-live".*%child', cold[0]), report
alias = body("after", "alias")
assert alias.index("@CJ_MCC_NewObject") < alias.index("br i1 %failed"), alias
PY
cjHeapSize=256MB ./stress
