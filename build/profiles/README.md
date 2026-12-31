# Self-host compiler profile

Stage 3 uses `cjc-selfhost.profdata` by default. A platform-specific
`cjc-selfhost-<platform>.profdata` takes precedence. Use `--no-pgo-profile`
for a baseline or `--pgo-profile <file>` to evaluate a replacement.
`CJCJ_PGO_PROFILE` overrides discovery when no explicit option is given.
Generating counters disables profile use.

The checked-in profile was collected on Linux x86-64 from compiler sources
at `2dc66c2cce` using LLVM 23.1.8 and the three workloads below. It contains
15,720 functions with executed counters and occupies 4,273,776 bytes.

## Refreshing the profile

Run from the checkout root with a runnable stage 2 SDK, the native build
inputs (including LLVM headers and the pass archive), and the final standard
library. Use the same inputs as for a normal stage 3 build.

```sh
mkdir -p tmp/pgo
node --input-type=module -e '
  import { STAGE3_PROBE_SOURCE } from "./build/ci/smoke.mjs"
  process.stdout.write(STAGE3_PROBE_SOURCE)
' > tmp/pgo/probe.cj

node build/train-pgo-profile.mjs \
  --workload '"{cjc}" -O2 tmp/pgo/probe.cj -o tmp/pgo/probe && tmp/pgo/probe' \
  --workload '"{cjc}" -O2 --package packages/option/src --import-path "$CANGJIE_HOME/share/cjcj/cjo" --output-type=staticlib -o tmp/pgo/liboption.a' \
  --workload '"{cjc}" -O0 --package packages/parse/src --import-path "$CANGJIE_HOME/share/cjcj/cjo" --output-type=staticlib -o tmp/pgo/libparse.a' \
  -- --sdk "$STAGE2" --native "$NATIVE" --std "$FINAL_STD"
```

The trainer builds one instrumented compiler and runs all workloads with
its SDK environment. To reuse an existing instrumented SDK, replace the
final `--` and build arguments with `--cjc "$INSTRUMENTED/bin/cjc"`.
Use `--output tmp/pgo/candidate.profdata` to keep the current profile in
place while evaluating a new one.

LLVM 23 merges the raw profiles with `--sparse` to omit unexecuted functions.
The trainer checks the indexed format, IR instrumentation level and nonzero
counts before replacing the output. A subsequent stage 3 build reads the
profile and includes its digest in the incremental build fingerprint.

## Optional ThinLTO

On Linux, pass `--thinlto` to `build/build-compiler.mjs --stage stage3`.
It passes `--lto=thin` to every package. ThinLTO changes module boundaries
and the pre-link pipeline, so the ordinary static profile can produce LLVM
control-flow hash mismatches. This mode skips automatic profile discovery.
To combine the two optimizations, train with `--thinlto` after the trainer's
`--`, save the result to a separate `--output`, and select that file with
`--pgo-profile` or `CJCJ_PGO_PROFILE` on the ThinLTO build.

## Comparing compilers

Build the same revision twice with the same SDK inputs, once with
`--no-pgo-profile` and once with the default options. For each compiler set
`CANGJIE_HOME` and the runtime library path to its SDK. Give each timed run
a fresh empty directory in `OUT`. Compile the following dependency chain
from the checkout root, timing the entire loop.

```sh
for name in basic utils lex; do
  "$CANGJIE_HOME/bin/cjc" -O0 --jobs 4 --package "$PWD/packages/$name/src" \
    --import-path "$OUT" --output-type=staticlib -o "$OUT/lib$name.a" || exit 1
done
```

Compare the three interface files and three archives across runs and run
`node build/ci.mjs stage3-smoke --sdk "$CANGJIE_HOME" --require-run` on each
native SDK. Exclude the warm-up and the correctness checks from timings.

On the Linux x86-64 training host, one warm-up per compiler preceded each
comparison. The table shows median compile times for the loop above.

| Run | Pairs | Baseline | Static PGO |
| --- | ---: | ---: | ---: |
| Alternating order during other builds | 6 | 26.064 s | 35.910 s |
| Simultaneous, swapping disjoint CPU sets | 8 | 13.508 s | 13.358 s |
| Alternating order after load subsided | 6 | 10.173 s | 9.621 s |

The first run ranged from 10.57 to 148.44 seconds and was sensitive to
other builds. PGO won 7 of 8 simultaneous pairs and 5 of 6 quieter pairs.
All six outputs matched byte for byte. The stripped Linux compiler grew
from 87,253,264 to 89,943,440 bytes.
