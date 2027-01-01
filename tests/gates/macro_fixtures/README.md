# Macro-focused gate fixtures

Fixtures backing `tests/gates/macro_gate.mjs`, the focused golden gate for macro package
compilation, import, expansion, and usage accounting.

## Why this exists

The flat 114-file difftest/bcgate corpus contains **no real macro samples** (only
`131_when_local_decl.cj`, which uses `@When` conditional compilation and does not
go through the macro pipeline). These fixtures provide a reference-anchored macro
gate. The separate 18-case structural corpus also contains three macro-package cases,
but it does not replace the detailed normalized transcripts stored here.

## Fixtures

Each fixture is a directory with a macro-definition package (`mdef/`) and a user
package (`use/`) that triggers expansion. `golden/<fixture>.golden` records the
reference compiler's behavior (exit codes + normalized diagnostics + run result).

| Fixture | C++ path exercised | Reference behavior |
|---|---|---|
| `decl_identity` | Collect→Evaluate→ReplaceAST, single call/single decl | compiles; app returns 42 |
| `multi_decl` | `ReplaceDecls`/decl-vector splice (one call → many decls) | compiles; app returns 3 |
| `nested` | nested expansion / `ReEvalAfterEvalMacroCalls` | compiles; app returns 7 |
| `attr_macro` | attribute macro `(attr, input)` / `CheckAttrTokens` | compiles; app returns 5 |
| `unused_import` | `SaveUsedMacros`→`AddUsedMacroDecls`→CheckUnusedImport | positive: no unused-import warning, app returns 3; control: genuinely-unused `import std.collection.*` still warns |

`unused_import` includes a `control/` case proving the positive suppression is real
macro-usage accounting, not a blanket disable of the unused-import check.

## Usage

```sh
npx --yes zx@8 tests/gates/macro_gate.mjs                       # establish/refresh golden (reference cjc)
npx --yes zx@8 tests/gates/macro_gate.mjs --check               # re-run reference, diff vs golden (determinism)
npx --yes zx@8 tests/gates/macro_gate.mjs --self <path-to-cjc>  # run selfhost cjc, diff vs golden
```

Set `CANGJIE_HOME` to the SDK root. `REF_CJC` defaults to
`$CANGJIE_HOME/bin/cjc`. The selfhost compiler is assumed to
reuse the reference `CANGJIE_HOME` std/runtime; only the `cjc` frontend differs.

Fixtures build in throwaway temp dirs, so this tree is never polluted with
`.cjo`/`.so`/binaries. Only sources and `golden/` are committed.
