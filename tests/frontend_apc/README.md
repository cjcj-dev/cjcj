# Frontend APC output contract

Compile `arrays.cj` as a static library with a paired compiler and LLVM tools.
Use a single module as the definition-set reference. Compare every bitcode
partition from explicit file, directory and omitted outputs under APC,
including incremental cold and warm runs. Record warnings separately from
missing or extra definitions. The driver resolves opt and llc under the SDK's
`third_party/llvm/bin`.

The standalone default-APC differential gate runs the bitcode corpus with
the candidate and reference compilers. Supply their absolute paths, a CPU
list for taskset, and an output directory.

```sh
python3 tests/run.py apcdefault_gate.sh "$CANDIDATE" "$REFERENCE" "$CPUS" "$OUT"
```
