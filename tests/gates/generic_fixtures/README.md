# Generic-call resolution gate fixtures

These fixtures back `tests/gates/generic_gate.mjs`, a focused golden gate for generic-call
mapping, overload resolution, and related diagnostics. The main 114-case difftest corpus
exercises generic code, but does not isolate every multi-mapping and overload-conflict path.

## Fixtures

- **constraint**: generic function with an interface upper bound (`where T <: Shape`).
- **nested**: nested generic instantiation (`unwrap(wrap(42))`).
- **overload**: generic versus fixed overload resolution.
- **twoparam**: two type parameters with return-target-driven inference.
- **ambiguous**: a type implementing two interfaces is passed to two constrained
  overloads; the golden records the complete ambiguity diagnostic and notes.
- **overload_conflict**: two declarations differ only in generic constraints; constraints
  do not form an overload distinction, so the golden records the declaration conflict.

## Usage

```sh
npx --yes zx@8 tests/gates/generic_gate.mjs --check
npx --yes zx@8 tests/gates/generic_gate.mjs --self <path-to-cjc>
```

`--check` recompiles all six fixtures with the configured reference compiler and compares
their normalized compile/run transcripts with `golden/`. `--self` applies the same comparison
to the selected cjcj compiler.

Set `CANGJIE_HOME` to select the SDK and `REF_CJC` to override its reference `cjc`. The gate
creates throwaway build directories and removes generated binaries after each case. Current
selfhost pass counts are intentionally not stored here: they must come from a run against the
same compiler HEAD being evaluated.
