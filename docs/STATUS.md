# cjcj 当前状态

性能和发布数据基于 2026-07-25 的记录。仓库为 `cjcj-dev/cjcj`，模块名 `cjcj`，主分支 `master`；
编译器发布产物名为 `cjc`。

## 摘要

cjcj 是仓颉编写的仓颉编译器，忠实复刻官方 C++ 编译器的 parse、sema、CHIR、codegen
与 driver 管线。编译器主线复刻已经完工，自举闭环已经达成；当前工作重心是发布质量、
平台矩阵、测试深度与性能，而不是继续维护早期 facade 或局部兼容实现。

| 维度 | 当前状态 |
|---|---|
| 自举 | 已能通过真实编译管线编译自身源码，自举闭环达成 |
| 默认输出一致性 | bcgate 共享函数 **2490/2490** 字节一致，differing=0 |
| 单文件差分 | difftest **114/114** |
| 多包/宏/增量差分 | 18 个结构化 case 已入库：12 个多包/import、3 个 macro、3 个 incremental |
| 公开发布 | **v0.0.1 pre-release**，5 平台的 SDK 包及 SHA-256，共 10 个发布产物 |
| 下一发布 | **v0.0.2 正在准备** |
| 性能 | Goal-2 当前权威比值 **4.28x**（旗开）/4.29x（旗关），同箱同窗 N=5 中位数 |
| 构建编排 | `build/` 与 CI 直接使用 Node.js，部分独立测试依赖 zx 8 |

自举完成前的部分一致性计数、stage2 崩溃状态和旧性能口径均已过时，不能用于描述当前
master。

## 发布与平台

v0.0.1 已由 GitHub Releases 公开为预发布。release workflow 当前覆盖：

- Linux x64
- Linux aarch64
- macOS x64
- macOS arm64
- Windows x64

每个平台发布一个可重定位 SDK 压缩包和一个同名 `.sha256`。SDK 中的编译器入口是
`bin/cjc`，Windows 为 `bin/cjc.exe`。工作流定义见 `.github/workflows/release.yml` 与
`.github/workflows/prepare.yml`；v0.0.2 的发布准备继续沿用这五个平台。

## 一致性与测试

[测试索引](../tests/README.md) 列出 CI 入口、独立回归、专用夹具和差分语料。
从仓库根目录执行 `python3 tests/run.py --list` 可查看各套件的实际入口。
CI 通过 `build/test-sdk.mjs` 的 `smoke` 与 `packages` 模式验证编译器与工作区包。
发布打包阶段通过 `installed` 模式验证重定位后的 SDK。历史差分计数见上表。

## 构建体系

- `.github/workflows/prepare.yml` 调用 `build/setup.mjs`、`build/build-runtime.mjs` 与
  `build/build-llvm.mjs` 准备原生依赖。Linux x64 和 arm64 各自执行以下构建：
  官方 SDK → stage 1 编译器 → 引导标准库 → stage 2 编译器 → 最终标准库 → stage 3 自举编译器。
  最终标准库先构建共享依赖，再由三个运行器并行生成 LTO bitcode。命中最终标准库缓存时直接组装 CI SDK。
- `.github/workflows/ci.yml` 调用 `build/build-compiler.mjs` 与 `build/build-stdlib.mjs`
  交替构建编译器和标准库。编译器阶段自行设置 trimpath。
- `.github/workflows/release.yml` 使用 `build/build-extras.mjs` 构建 stdx、工具与互操作库，
  通过 `build/package-sdk.mjs` 打包。源码版本固定在 `build/pins.json`。

### 仓内输入和外部依赖

`build/lib/sdk-install.mjs` 从 `build/templates/` 生成可重定位的 Bash、zsh、sh、cmd
和 PowerShell 环境脚本。目标架构取自 SDK 平台。Windows 构建目录包含 stdx 动态库路径，
打包时移除该路径，stdx 单独发布。旧调用传入的编译器路径只用于兼容调用签名。

前端调用 `packages/flatbuffers/src/CjoVerifier.cj` 中的 `VerifyCjoPackage`，用纯仓颉
代码校验 CJO 的 FlatBuffers 结构。修改 `schema/CjoFormat.fbs` 时需检查 CJO 版本兼容性、
字段布局和校验逻辑。单独修改该文件不会使 Prepare 的 LLVM 原生基础构件缓存失效。

`build/build-llvm.mjs` 直接用 LLVM 源码和构建目录中的头文件编译
`runtime_shim/cjselfhost_llvmshim.cpp`。这一步无需 `schema/CjoFormat.fbs`、FlatBuffers、
`flatc` 或 `CANGJIE_CPP_SRC`。SDK 构建通过 `CJCJ_LLVM_SHIM_O` 传递预编译的 shim。
手动运行 `runtime_shim/build_shim.mjs` 时，可通过 `CJCJ_LLVM_INCLUDE_DIR` 或
`CANGJIE_HOME` 指定 LLVM 头文件的位置。浮点数解析和 Linux 宏运行时绑定检查等
非 LLVM 辅助函数独立放在 `runtime_shim/cjselfhost_support.c` 中。

完整原生构建仍使用固定版本的 C++ 工程提供 CMake、平台工具链、LLDB、调试器前端、
`cangjie-ast-support`、FlatBuffers 工具和头文件。交叉标准库的 AST 支持同样使用该工程。
SDK 提供的 `flatc` 用于处理 `schema/StdxChirFormat.fbs` 等下游输入，因此 Prepare 的
LLVM 指纹仍包含 FlatBuffers 源码版本。`cjcj-tools` 所需的构建与安装逻辑已直接合入上游仓。

## 性能

Goal-2 使用同箱同窗、fresh target、相同 workload 与固定核域比较 selfhost 和官方 C++
`cjc`。2026-07-25 的 N=5 中位数为：

| 构型 | 中位 wall | selfhost/official |
|---|---:|---:|
| 官方 C++ | 10.71 s | 1.00x |
| selfhost + 当时的可选优化 | 45.87 s | **4.28x** |
| selfhost 默认模式 | 45.95 s | **4.29x** |

旗开与旗关只差 0.17%，该轮不把差异解释为稳定收益。当前性能优化继续沿两条合法路径：
旗控 codegen 优化，以及保持语义的 runtime/GC 优化。默认模式的 bcgate 2490/2490
不因性能目标放宽。

## 包与官方组件对应

`packages/<name>` 与官方 `cangjie_compiler/src/<Name>` 及其公开头文件按组件对应：

| cjcj package | 官方组件 | 主要职责 |
|---|---|---|
| `basic` | `Basic` | source、position、diagnostic |
| `utils` | `Utils` | file/path、hash、Unicode、platform FFI |
| `flatbuffers` | FlatBuffers | 缓冲区读写与 CJO 结构校验 |
| `option` | `Option` | compiler options 与 target 配置 |
| `lex` | `Lex` | token 与 lexer |
| `parse` | `Parse` | parser |
| `ast` | `AST` | 共享 AST、Ty 与 walker |
| `sema` | `Sema` | 类型检查、推断、继承与诊断 |
| `chir` | `CHIR` | IR、AST2CHIR、analysis、transform、serialize |
| `codegen` | `CodeGen` | LLVM IR 与对象生成 |
| `mangle` | `Mangle` | 符号改名 |
| `macro` | `Macro` | macro 编译与求值 |
| `meta_transformation` | `MetaTransformation` | 元变换 |
| `modules` | `Modules` | import、package graph、CJO |
| `conditional_compilation` | `ConditionalCompilation` | `@When` 条件编译 |
| `incremental_compilation` | `IncrementalCompilation` | 增量依赖与缓存 |
| `driver` | `Driver` | 工具链与任务编排 |
| `frontend` | `Frontend` | `CompilerInstance` 与 pipeline |
| `frontend_tool` | `FrontendTool` | frontend 工具入口 |
| `cjc` | `main.cpp` / driver entry | 编译器可执行目标 |
| `compiler_unittest` | C++ unittests | 仓颉 `std.unittest` 移植 |

LLVM、runtime、libffi、boundscheck 与平台 linker 等原生依赖通过 C FFI 或薄
adapter 使用，不在仓颉中重新实现。

## 当前工作面

- 完成 v0.0.2 的多平台构建、打包、解包 smoke 与来源固定。
- 把结构化差分资产稳定接入 CI，并继续补齐 bcgate 的 import、增量、诊断和平台盲区。
- 在默认字节一致的前提下，将 Goal-2 从 4.28x 继续降到 2.0x 以内，长期目标是超过官方。
- 持续跟随官方 C++ 源码，清理新发现的忠实度与平台债。

WebAssembly 目前仅完成技术调研，未立项；结论与工作量见
[WASM_PORTING.md](WASM_PORTING.md)。后续计划见 [ROADMAP.md](ROADMAP.md)。
