# gc_opt_differential

Each program is built at `-O0`, and its exit code, stdout and stderr are the reference for every other configuration.
Linux x64 only. The runner needs Python 3 and an SDK, nothing else.

```
python3 tests/run.py gc_opt_differential --sdk "$SDK" --out "$OUT"
python3 tests/gc_opt_differential/run.py --sdk "$SDK" --case fuzz_7      # one program
python3 tests/gc_opt_differential/run.py --sdk "$SDK" --fuzz 200 --seed 1000
python3 tests/gc_opt_differential/run.py --sdk "$SDK" --self-test
```

| Configuration | Flags |
| --- | --- |
| `O0` | `-O0`, built and run again against its own first run |
| `O2`, `O2-g`, `O3` | `-O2`, `-O2 -g`, `-O3` |
| `thinlto` | `-O2 --lto=thin --dy-std`, so only the program itself goes through LTO |
| `thinlto-static` | `-O2 --lto=thin --static-std`, which also links the standard library's bitcode |

Every binary runs with the default heap and with `cjHeapSize=8MB`, twice each. The programs also call `gc()` while
references are live.

A configuration that cannot build or run hello world is printed as `BLOCKED` and left out of the table.
Exit status 1 means a divergence. Status 2 means no divergence, but something was blocked.

For a red program, `OUT/failures/NAME/` holds the source, commands, outputs, saved intermediates, and a diff
between the `-O0` IR and the failing configuration's IR. Binaries of passing programs are deleted unless `--keep` is given.

- `cases/`: hand-written programs. They must print the same text on every run, exit with 0 and leave stderr empty,
  so catch exceptions and join threads in a fixed order.
- `generate.py`: seeded generator. The same seed always gives the same program.
- `control/planted.cj`: misbehaves only in the configuration chosen by `--self-test`, which checks that wrong
  stdout, stderr, exit codes, uncaught exceptions, hangs and build errors are each reported.

The comparison cannot see a bug that affects `-O0` in the same way.
