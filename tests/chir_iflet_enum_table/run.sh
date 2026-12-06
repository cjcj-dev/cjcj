#!/bin/bash
# usage: run.sh SDK OUT  -- compiles iflet_enum.cj and iflet_runtime.cj with SDK/bin/cjc at -O0 and -O2
set -u
SDK=$1; OUT=$2; HERE=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$OUT"
export CANGJIE_HOME=$SDK LD_LIBRARY_PATH=$SDK/runtime/lib/linux_x86_64_cjnative:$SDK/tools/lib:$SDK/third_party/llvm/lib
rc=0
for f in iflet_enum iflet_runtime; do for opt in -O0 -O2; do
  ( cd "$OUT" && "$SDK/bin/cjc" $opt --diagnostic-format=noColor "$HERE/$f.cj" -o "$OUT/$f$opt" ) > "$OUT/$f.compile$opt.log" 2>&1 \
    || { echo "COMPILE_FAIL $f $opt"; grep -m3 -E "Exception|error" "$OUT/$f.compile$opt.log"; rc=1; continue; }
  "$OUT/$f$opt" > "$OUT/$f.run$opt.log" 2>&1; r=$?
  echo "RUN $f $opt rc=$r $(tail -1 "$OUT/$f.run$opt.log")"; grep FAIL "$OUT/$f.run$opt.log" | head -20
  [ $r -eq 0 ] || rc=1
done; done
exit $rc
