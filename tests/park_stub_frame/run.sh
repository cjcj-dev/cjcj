#!/usr/bin/env bash
# Usage: python3 tests/run.py park_stub_frame SDK OUT
# Parking calls must enter the runtime through its callee-saved stubs. A direct
# call to a syncLive* parking body aborts the GC with "register rbx is not
# recorded" while the caller is parked.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
CANGJIE_HOME=$(cd "$1" && pwd)
export CANGJIE_HOME
cjc=$CANGJIE_HOME/bin/cjc
work=$2
mkdir -p "$work"
lib=$(echo "$CANGJIE_HOME"/runtime/lib/linux_*_cjnative)
export LD_LIBRARY_PATH="$lib:$CANGJIE_HOME/third_party/llvm/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
nm=$CANGJIE_HOME/third_party/llvm/bin/llvm-nm
status=0
for opt in -O0 -O2; do
    (cd "$work" && "$cjc" "$opt" "$here/main.cj" -o "main$opt")
    imports=$("$nm" -D --undefined-only "$work/main$opt")
    for symbol in syncLiveSleep syncLiveMutexLock syncLiveMutexLockSlowPath \
                  syncLiveFutureWait syncLiveMonitorWait syncLiveMultiConditionMonitorWait; do
        if grep -E "_CN7rt_sync[0-9]+${symbol}(@|$)" <<<"$imports"; then
            echo "FAIL $opt: ${symbol} bypasses its callee-saved stub"
            status=1
        fi
    done
    for symbol in CJ_MRT_Sleep CJ_MCC_MutexLock CJ_MCC_MutexLockSlowPath \
                  CJ_MCC_FutureWait CJ_MCC_MonitorWait; do
        grep -q "$symbol" <<<"$imports" || {
            echo "FAIL $opt: ${symbol} is not imported"
            status=1
        }
    done
    if ! output=$(timeout 60 "$work/main$opt" 2>&1) || [[ $output != *"park_stub_frame ok"* ]]; then
        echo "FAIL $opt: program failed"
        head -n 3 <<<"$output"
        status=1
    fi
done
[[ $status == 0 ]] && echo PASS
exit $status
