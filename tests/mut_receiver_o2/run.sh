#!/usr/bin/env bash
# Usage: python3 tests/run.py mut_receiver_o2 SDK OUT
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
CANGJIE_HOME=$(cd "$1" && pwd)
export CANGJIE_HOME
llvm=$CANGJIE_HOME/third_party/llvm
export LD_LIBRARY_PATH="$CANGJIE_HOME/runtime/lib/linux_x86_64_cjnative:$CANGJIE_HOME/tools/lib:$llvm/lib:${LD_LIBRARY_PATH:-}"
mkdir -p "$2"
cd "$2"

cat > expected <<'EOF'
global write: 7
global read: 9
global value: 9
field write: 7
field read: 9
field value: 9
EOF
failed=0
for opt in -O0 -O2; do
    "$CANGJIE_HOME/bin/cjc" "$here/main.cj" "$opt" -o "run$opt"
    "./run$opt" > "actual$opt"
    diff -u expected "actual$opt" && echo "$opt: ok" || failed=1
done
exit "$failed"
