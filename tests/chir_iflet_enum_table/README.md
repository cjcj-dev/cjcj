# if-let / while-let over enum selectors (SWITCH_OPT table lowering)

Regression for `packages/chir/src/Translator.cj` `TranslateLetPatternAsTable` /
`TranslateEnumPatternMatchAsTable`, reference
`cangjie_compiler/src/CHIR/AST2CHIR/TranslateASTNode/TranslateIfExpr.cpp:207-288`.

```sh
bash tests/chir_iflet_enum_table/run.sh /path/to/sdk /fresh/output/dir
```

`run.sh` compiles both fixtures with `SDK/bin/cjc` at `-O0` and `-O2` (O2 enables
SWITCH_OPT, which routes eligible `if (let ...)` / `while (let ...)` through the
table path) and runs the products; each program exits non-zero and prints
`FAIL name: got X want Y` on a wrong branch. The script exits 0 only if all four
compiles and runs pass.

- `iflet_enum.cj` (45 checks): payload enum `Lst { Cons(Int64, Lst) | Nil }` with
  `let Nil`, `let Cons(1, _)`, `while (let Cons(_, t))`, `while (let Cons(1, t))`,
  `while (let Cons(h, t))`, `let Nil | Cons(_, _)`, `let Nil | Cons(1, _)`; a
  three-constructor payload enum; nullary enums (`let Red`, `let Red | Blue`,
  exhaustive `let A | B`); Option-like selectors (`?Int64`, `?Box`, a user
  `Has(Int64) | Absent`); `Int64` and `Rune` selectors.
- `iflet_runtime.cj` (39 checks): the same cases minus the four that bind
  payload variables, so a compiler that crashes on bindings still reaches the
  runtime checks.

Routing at -O2: Option-like enums (Bool selector) and patterns whose first
payload sub-pattern is a variable are not table-optimizable
(`CanOptimizeLetPatternToSwitch`, `IsOptimizableEnumTy`) and serve as controls.

Historical results (2026-12-06):

| SDK | iflet_enum -O0 | iflet_enum -O2 | iflet_runtime -O0 | iflet_runtime -O2 |
|---|---|---|---|---|
| official-nightly-1.3.0 | 45/45 | 45/45 | 39/39 | 39/39 |
| cjcj 8187f6e661 (before fix) | 45/45 | compile crash: `AST2CHIRNodeMap miss: var_decl` | 39/39 | 7 failures |
| cjcj with this fix | 45/45 | 45/45 | 39/39 | 39/39 |

The seven failures before the fix are `isNil(Nil)`, `headIsOne(l2)`,
`headIsOne(Nil)`, `nilOrOne(l2)`, `isSquare2(sq2)`, `isEmpty(em)` and
`circleOrEmpty(sq2)`: the enum selector was lowered through a `ClassStaticCast` to
`UInt32` rather than its constructor id (`Field[0]`), and no payload switch was
emitted. With the fix, `isNil` in the `-O2 --dump-chir` `0_AST_CHIR` dump reads
`%4: UInt32 = Field[0] %0` followed by `MultiBranch %4`; before it was
`%4: UInt32 = ClassStaticCast %0`.

Case 3 and countOfPatterns in the same dump (fixed): `headIsOne` has
`MultiBranch` on `Field[0]` then `Field[1]` of the `Cons` tuple (payload switch);
the exhaustive `isAOrB` table uses case label `#4` as its default
(`MultiBranch %4 -> #4, 0: #3, 1: #4`), where the base compiler kept a separate
default block (`-> #5`).
