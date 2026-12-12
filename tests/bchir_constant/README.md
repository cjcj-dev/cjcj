# Constant literal emission through the real compiler

Run each source with the product stage1 compiler, `--no-prelude --emit-chir=opt
--dump-chir --output-type=staticlib --jobs 1`. The final CHIR of the `pair`
initializer must reconstruct its elements from evaluated constants. `enum.cj`
requires selector 1 and no remaining `Load(chosen)`; the literal tuples require
all the source values, while `load_control.cj` supplies a positive control that
already evaluates without local Constant emission.

Use the same sources, SDK and compiler recipe for baseline, candidate, isolated
product cuts and restored builds. A compiler launch/build error is not a target
assertion failure. Record the compiler rc separately from the final CHIR checks.

The scalar and nested tuple cases share this runner with the enum and literal
fixtures. The verifier follows the stored tuple operands in the arena CHIR dump.
The smoke suite shares the interface fixture under `ordinary/`.

```sh
python3 tests/run.py bchir_constant --sdk "$SDK" --arm candidate="$SDK/bin/cjc" \
  --out "$OUT" --ordinary-dir tests/bchir_constant/ordinary --verify
python3 tests/bchir_constant/verify_declarations.py "$OUT/candidate"
```

The second command checks the paired Package declaration fix.
It independently observes the abstract `Shape.area` declaration and concrete
`Circle.area` implementation. Restoring the old Package filtering must fail
that target while the enum literal assertion still passes.
