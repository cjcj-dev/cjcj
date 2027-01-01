# 测试索引

在仓库根目录运行 `python3 tests/run.py --list` 查看套件名和入口文件。
`python3 tests/run.py 套件名 --help` 显示用法。相对路径以仓库根目录为准。

## 独立套件

| 套件 | 输入与覆盖 |
|---|---|
| `generic_tuple_payload` | `SDK OUT`，验证泛型元组回调和跨库 TreeMap 条目 |
| `primitive_loop_codegen`、`fresh_array_fill`、`llvm_cross_matrix` | Linux x64 开发环境，分别用 `SDK OUT` 检查循环、数组填充和 LLVM 跨目标代码生成。每套使用独立输出目录 |
| `store_strength_checker` | 无需 SDK，运行 `tests/integration/store_strength/test_checker.py` 的 IR 检查器自测 |
| `store_strength`、`store_strength_aggregate` | 按[环境配置](integration/store_strength/README.md)检查引用和聚合类型的写屏障 |
| `objc_preamble_unit.py` | `--build-tree TREE --sdk SDK --out OUT`，检查 ObjC 文件头；`--prepare-only` 仅构建声明桩 |
| `matrix_differential` | 设置 `CJC`，比较 `tests/integration/wasm_js_interop` 中不同优化级别的 JS 互操作结果 |
| `plugins` | 激活 SDK 后验证[编译插件](plugins/README.md)，安装 Wasmtime 和 wasm-tools 后同时检查 WIT 与 WASI 命令 |
| `wasip3` | 使用支持 WASI 0.3 的 SDK 和 Wasmtime，见[组件说明](../docs/WASIP3.md) |
| `windows_linker_response` | 传入编译器和新工作目录的绝对路径，检查链接器响应文件 |

## CI 与夹具

- `tests/sdk_build` 和运行时检查：`node --test tests/sdk_build/*.test.mjs runtime_shim/tests/*.test.mjs`。
- `tests/browser_sdk` 由[浏览器工作流](../.github/workflows/browser-wasm-sdk.yml)运行。构建入口为 `scripts/build_browser_cjc.sh` 和 `scripts/build_browser_wasm_sdk.sh`。
- `tests/fixtures` 下的 `ConditionalCompilation`、`Driver`、`Parse`、`Utils` 供[包测试](fixtures/README.md)使用。`tests/gates` 中的 `objc_preamble_unit.py` 使用 `llvm_library.py` 定位 LLVM，并编译 `tests/fixtures/ObjC` 声明桩。
- `tests/integration` 下的 `macro_same_runtime` 提供宏定义和调用样例。`build/test-sdk.mjs` 还读取 `tests/bchir_constant` 下的 `ordinary/04_iface_enum.cj` 和 `tests/native_programs` 下的 `stack_overflow_alignment.cj`。
