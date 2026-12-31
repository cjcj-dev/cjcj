# Schemas

`cjcj-plugin.wit` defines the WebAssembly compiler plugin interface. `tests/plugins/run.py` validates it with `wasm-tools`.

`MacroMsgFormat.fbs` mirrors `cangjie_compiler/schema/MacroMsgFormat.fbs` verbatim. After updating the reference checkout, verify synchronization with `cmp -s schema/MacroMsgFormat.fbs /root/cj_build/cangjie_compiler/schema/MacroMsgFormat.fbs`.
