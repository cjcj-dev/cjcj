# 测试索引

从仓库根目录执行 `python3 tests/run.py --list`，第一列是套件名，第二列是实际入口。
`python3 tests/run.py 套件名 参数…` 将参数原样传给对应程序，返回失败状态。
相对路径以仓库根目录为准。用独立输出目录保留每次运行的日志与中间产物。

## 常用入口

| 命令 | 输入与覆盖 |
|---|---|
| `python3 tests/run.py sdk_build` | 等价于 `node --test tests/sdk_build/*.test.mjs`，覆盖构建、缓存、打包与工作流 |
| `python3 tests/plugins/run.py` | `tests/plugins` 使用当前 SDK 验证原生、Wasm 编译插件、跨包降级及旧版 ABI |
| `python3 tests/run.py host` | Linux 上运行 SDK、runtime_shim、脚本自测与写屏障检查器，需 Node.js、Python 3、C/C++ 工具链、MinGW 头文件和 zx 8 |
| `python3 tests/run.py codegen "$SDK" "$OUT"` | Linux x64 开发 SDK，需 LLVM 头文件、共享库、llvm-dis、llvm-objdump、opt、FileCheck 和 C++ 编译器。逐套件输出到独立子目录 |
| `python3 tests/run.py primitive_loop_codegen "$SDK" "$OUT"` | 单独验证外部与进程内后端、前端 IR 一致性和 LLVM 断言 |
| `CJC="$SDK/bin/cjc" python3 tests/run.py diffopt` | 用同一源文件验证 `--diff-opt` 的一致结果和两次执行的首个输出差异 |
| `python3 tests/run.py test_parity_gates.py -v` | 用临时编译器和反汇编器验证位码与类型别名门禁的正反例，需本机安装 zx 8 |
| `python3 tests/run.py generic_tuple_payload "$SDK" "$OUT"` | `tests/generic_tuple_payload` 在 Linux x64 用当前源码构建的 stage2 SDK（含重建的 `std.collection`）验证泛型元组回调和跨库 TreeMap entry。CI 在 build-and-smoke 执行。 |
| `python3 tests/run.py abi_csr_preservation "$SDK" "$OUT"` | 按 O0 和 O2 从 C 调用仓颉函数，检查被调用者保存寄存器和栈指针不变，并先自测检查器能报告每个被改写的寄存器 |
| `python3 tests/run.py native_programs "$SDK" "$OUT"` | Linux x64，按 O0 和 O2 执行 catch、finally、赋值和构造器断言，并汇总失败 |
| `python3 tests/run.py gc_opt_differential --sdk "$SDK" --out "$OUT"` | Linux x64，以 O0 的输出为基准，对比 O2、O2 -g、O3 与 ThinLTO，并在小堆下重复运行手写用例与随机生成的程序。`--self-test` 验证植入的错误能被发现 |
| `python3 tests/run.py llvm_opt_inference "$SDK" "$OUT"` | Linux x64，在 O0、O2、Os、Oz 的进程内和外部后端上比较输出，并检查数组长度 range、GC leaf 推断和同体函数合并；另用固定 IR 检查屏障、库调用和混淆会阻止 GC leaf 推断，布局不同的函数不会合并 |
| `python3 tests/run.py chir_import_dispatch "$SDK/bin/cjc" "$OUT"` | 在 O0 和 O2 下验证泛型复合赋值的虚调用，以及跨包读写属性时对内部函数的按需导入。输出目录须不存在。 |
| `python3 tests/run.py chir_opt_semantics "$SDK/bin/cjc" "$OUT"` | 在 O0 和 O2 下验证累加尾递归、泛型函数内的 `TypeInfo.of<T>()`，以及 `try` 内构造的数组的编译期越界诊断。输出目录须不存在。 |
| `python3 tests/run.py opt_remarks "$SDK/bin/cjc"` | 验证 CHIR 优化诊断的 JSON 内容、并行输出顺序、标准错误流及默认关闭行为。 |
| `python3 tests/run.py objc_ast cpointer "$SDK/bin/cjc" "$OUT"` | ObjC 声明桩与 AST，另可选 `init_nil` 或 `regcomp`。先激活匹配的 SDK |
| `python3 tests/run.py bchir_constant --sdk "$SDK" --arm candidate="$SDK/bin/cjc" --out "$OUT" --verify` | 标量、枚举、嵌套元组与常量折叠，声明检查见[套件说明](bchir_constant/README.md) |

zx 脚本优先使用本机 zx 8，也可通过 npx 获取。超时自测使用离线模式，需预装 zx 8 或预热 npm 缓存。
专项检查的输入包括独立编译器、已编译工作区、目标 SDK、先前生成的 IR 或对照构建。
按 `--list` 所示路径查看各自的 README、参数解析或 usage。平台专用入口需匹配该目标的工具链。

## CI 与发布

- [CI](../.github/workflows/ci.yml) 运行 `tests/sdk_build`、`runtime_shim/tests` 的 Node 测试，并检查 Python 入口。
- `build/test-sdk.mjs --mode smoke` 在 Linux x64 调用 `tests/integration/primitive_loop_codegen` 和 `tests/fresh_array_fill`，并在各主机运行 `tests/integration/store_strength/test_checker.py` 和堆参数检查。接口样例来自 `tests/bchir_constant/ordinary`。
- `build/test-sdk.mjs --mode packages` 通过 `tests/gates/objc_preamble_unit.py` 准备 `tests/objc_ast/stubs` 声明桩，再运行 cjpm 工作区测试。`tests/fixtures/` 下的 `ConditionalCompilation`、`Driver`、`Parse`、`Utils` 是包测试的路径和数据夹具，运行目录见[夹具说明](fixtures/README.md)。
- [Prepare](../.github/workflows/prepare.yml) 验证 CI SDK，[Release](../.github/workflows/release.yml) 的安装验证使用 `build/test-sdk.mjs --mode installed`，包括 `tests/integration/macro_same_runtime` 和 Windows 专用的 `tests/windows_linker_response`。各模式均需传入 `--sdk`。

## 目录

| 目录 | 内容 |
|---|---|
| `tests/<套件名>/` | 自带入口和语料的回归套件 |
| `tests/sdk_build` | 构建、打包与工作流的 Node 测试 |
| `tests/integration` | 需要已构建编译器或 SDK 的集成套件 |
| `tests/gates` | 差分工具、单项门禁脚本及其夹具 |
| `tests/fixtures` | 包测试读取的共享夹具 |
| `tests/soundness` | 源码不变量检查 `check_invariants.py` 与差分模糊测试 `cj_difffuzz.py`，后者使用 `difffuzz_gen.py` 和 `wasi_run.mjs` |

## 独立套件

下表按实际目录列出可单独启动的入口。每个套件目录内的辅助脚本、语料、对照数据与该套件一起维护。

| 根目录 | 主题 | 套件名 |
|---|---|---|
| `tests/` | 前端、诊断与语义 | `canonical_upstream_cli`、`chir_warning_regressions`、`common_builtin_reuse`、`fountain_regressions`、`frontend_import_backports`、`generic_substitution_cli`、`invisible_extend_member`、`property_annotation`、`sealed_hierarchy`、`sema_type_alias_and_mock`、`warning_group` |
| `tests/` | CHIR 与常量 | `bchir_constant`、`check_expression_dispatch`、`check_other_expression_dispatch`、`check_terminator_dispatch`、`chir_builder`、`chir_guarded_calls`、`chir_iflet_enum_table`、`chir_import_dispatch`、`chir_opt_semantics`、`compiler_chir_and_cjmp`、`const_desugared_call`、`const_switch`、`dynamic_dispatch_uses`、`enum_const_cast`、`expression_families`、`memory_expression_dispatch` |
| `tests/` | 泛型、模式与符号 | `inherit_member_parity`、`instantiate_value`、`mangle_direct_ast`、`mangle_task_ownership`、`modal_cjo`、`modal_default_compat`、`modal_iface_diamond`、`modal_inst_parent`、`modal_native`、`modal_prop_inherit`、`modal_sema_parity`、`modal_std_collection`、`modal_this_return_overload`、`modal_write_owner` |
| `tests/` | 代码生成与运行 | `abi_csr_preservation`、`closure_adapter_fastpath`、`debug_aggregate_copy`、`devirtualization`、`devirtualize_iterator`、`fresh_array_fill`、`gc_opt_differential`、`generic_tlab`、`generic_tuple_payload`、`import_default_param_o2`、`import_generic_default_arg_o2`、`llvm_cross_matrix`、`llvm_leaf_queries`、`llvm_lifetime`、`llvm_opt_inference`、`lto_postlink_summary`、`lto_reflection`、`mut_receiver_o2`、`native_programs`、`nested_array_heap`、`optimizer_soundness`、`option_generic_return`、`park_stub_frame`、`rawarray_debug`、`reflection_metadata`、`signed_min_remainder`、`sret_dse`、`sret_reuse`、`stage1_memory`、`string_codegen`、`trivial_statics`、`typed_native_copy`、`typeinfo_fused_lookup`、`varray_location`、`vtable_attributes` |
| `tests/` | 构建、打包与持续集成 | `browser_sdk`、`sdk_build` |
| `tests/` | 驱动与平台 | `android_api`、`driver_hash_style`、`jobserver_protocol`、`opt_remarks`、`partial_link_output`、`removed_path_option`、`temp_file_signal_safe`、`wasip2`、`wasip3`、`windows_linker_response` |
| `tests/` | 宏与互操作 | `cpointer_stride`、`ffi_common_specific`、`java_aftertypecheck`、`java_javagen`、`macro_expansion`、`macro_host_runtime`、`macro_runtime_path`、`objc_ast`、`objc_builtin_construction`、`objcmirror_inline` |
| `tests/integration/` | 代码生成组合（codegen 另含 fresh_array_fill 和 sret_dse） | `cross_package_inline`、`primitive_loop_codegen`、`short_string_equality`、`startup_section_codegen`、`aggregate_and_literal_codegen`、`cross_package_inline_safety` |
| `tests/integration/` | 布局与运行时 | `array_copy_size`、`extern_runtime`、`fast_math_ir`、`get_type_by_mangled_name`、`heap_string_literals`、`lambda_alias_cache`、`opaque_pointers`、`runtime_param_layout`、`soft_heap_config`、`store_strength` |
| `tests/integration/` | 前端、类型与诊断 | `cjoffi_probe`、`condition_binding_lifetime`、`deprecated_diagnostic`、`does_not_throw`、`extension_def_type`、`generic_this_copyback`、`generic_this_payload`、`macro_local_mode`、`mermaid_macro_blowup`、`named_struct_factory`、`reduce_multi_type_subst`、`reference_producer`、`unreachable_diag`、`unreachable_successors` |
| `tests/integration/` | ABI 与跨平台 | `ffi_abi`、`ios_lto_gate`、`macho_lto_staticlib`、`wasm_js_interop`、`wasm_roots` |
| `tests/gates/` | 结构化差分与独立语料 | `difftestx_corpus`、`septest`、`vfe_fixtures` |

## 夹具与手工验证

- `tests/` 下的 `calign` 由 `calign_gate.mjs` 驱动，`constructor_receiver` 由 `native_programs` 运行。构造器迁移观测要求见该目录说明。
- `tests/` 的独立编译输入包括 `atomic_option_reference`、`interop_generic_lift`、`modal_eager_instantiation`、`ref_struct_owner`、`withoutti_receiver`、`withti_body`。按库和消费者分开编译。
- `tests/` 的工作区或原生探针包括 `macro_binding_paths`、`macro_namespace_adapter`、`temp_file_ownership`。需分别提供编译器库、动态加载环境或文件竞争条件。
- `tests/` 的 IR、布局和调度观测输入为 `frontend_apc`、`package_reset_phase`、`parallel_lowering`、`runtime_layout`。断言和运行条件见各自 README。
- `tests/integration/` 的独立 cjpm 项目为 `cjo_frontend_query`、`cjo_version_query`。进入对应目录，按清单配置链接对象后用 cjpm 构建。另有 `generic_payload_provenance` 手工 IR 夹具、`macro_same_runtime` 安装夹具与 `std_concurrent` 注册检查输入。`runtime_param_layout/stack` 可用 `macro_stack` 单独验证。

## 脚本与语料

下表中的脚本和数据均位于 `tests/gates/`，浏览器 SDK 的两个构建脚本位于 `scripts/`。独立脚本以含扩展名的文件名启动。差分示例使用两个已安装的 SDK。

```sh
DIFFTEST_TC="$REF" DIFFTEST_REF="$REF/bin/cjc" DIFFTEST_SELF="$SDK/bin/cjc" python3 tests/run.py difftest.mjs -j 4
CANGJIE_HOME="$REF" python3 tests/run.py bcgate.py --self "$SDK/bin/cjc" -j 4
OFFICIAL_TC="$REF" SELFHOST_TC="$SDK" SELFHOST_CJC="$SDK/bin/cjc" python3 tests/run.py difftestx_corpus
```

| 用途 | 脚本 | 夹具或辅助模块 |
|---|---|---|
| 差分与字节比较 | `difftest.mjs`、`bcgate.py`、`apcdefault_gate.sh` | `difftest_corpus`、`difftest_corpus_hardening` |
| 差分工具自测 | `difftest-timeout.test.mjs`、`test_difftest_timeout.mjs` | `difftest-loader-fixtures.mjs`、`difftest-summary.mjs` |
| IR 和包差异分析 | `cmpir.py`、`pkgirdiff.py`、`sc_bcgate.py`、`sc_diff_clusters.py`、`whydiff.py` | — |
| 独立产物和增量编译 | `raw_elf_gate.mjs`、`perfincr_cycle_smoke.sh` | — |
| 类型别名 | `typedefgate.mjs` | `typedefgate_corpus`、`typedefgate_meta` |
| C 布局和内存 | `calign_gate.mjs`、`test_array_clone_metadata_unit.py` | — |
| CJO 版本和依赖 | `cjo_version_gate.py`、`cjo_validation_diagnostic_test.py`、`test_cjo_dependencies.py` | `cjo_version_fixtures` |
| 工作区和库 | `class_recovery_unit.py`、`bchir_linker_test.sh`、`std_concurrent_gate.py` | `llvm_library.py` |
| ObjC | `objc_preamble_unit.py`、`objc_registry_before_gate.py`、`objc_interop_gate.sh` | `objc_registry_fixtures`、`objc_interop_fixtures` |
| 继承和覆盖 | `abstract_redeclaration_gate.py`、`override_extend_gate.sh`、`override_extend_unit.py`、`override_resolver_gate.mjs`、`override_resolver_unit.py`、`override_top_gate.sh` | `abstract_redeclaration_fixtures`、`override_extend_fixtures`、`override_resolver_fixtures`、`override_top_fixtures` |
| 注解、宏与诊断 | `anno_gate.mjs`、`calldiag_gate.mjs`、`generic_gate.mjs`、`macro_gate.mjs`、`test_gate.mjs`、`runtime_annotation_gate.mjs` | `anno_fixtures`、`calldiag_fixtures`、`generic_fixtures`、`macro_fixtures`、`test_fixtures`、`runtime_annotation_fixtures`、`zx_gate_lib.mjs` |
| 枚举和数组 | `enum_zero_offsets_gate.py`、`varray_source_diag_gate.py` | `enum_zero_offsets_fixtures`、`varray_source_diag_fixtures` |
| 动态载荷 | `erased_dynpayload_gate.mjs`、`erased_dynpayload_gate.test.mjs` | `erased_dynpayload_fixtures` |
| 聚合类型 | `cjcjcg_aggregate_ctype_gate.py`、`cjcjcg_aggregate_ctype_report_gate.py`、`cjcjcg_aggregate_ctype_gate.test.mjs` | `cjcjcg_aggregate_ctype_fixtures` |
| 浏览器编译器 SDK 打包与自测 | `build_browser_cjc.sh`、`build_browser_wasm_sdk.sh` | `browser_sdk`、`lltext_wasm_js` |
| 堆聚合与拷贝 | `cjcjcg_heapagg_gate.py`、`cjcjcg_heapagg_report_gate.py`、`cjcjcg_zero_layout_copy_gate.py`、`cjcjcg_cpointer_payload_gate.py` | `cjcjcg_heapagg_fixtures`、`cjcjcg_zero_layout_copy_fixtures`、`cjcjcg_cpointer_payload_fixtures` |
