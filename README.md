# cjcj

[![Release](https://img.shields.io/github/v/release/cjcj-dev/cjcj?style=flat-square)](https://github.com/cjcj-dev/cjcj/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/cjcj-dev/cjcj/ci.yml?branch=master&style=flat-square&label=CI)](https://github.com/cjcj-dev/cjcj/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-Apache--2.0%20with%20Runtime--Exception-blue?style=flat-square)](https://cangjie-lang.cn/pages/LICENSE)

**cjcj** 是一套用仓颉语言从零自举实现的高性能仓颉编译器与分代低延迟 ZGC 工具链。

它提供与官方兼容的 `cjc` / `cjpm` / `cjfmt` / `cjlint` / `cjcov` / `LSPServer` 完整开发体验，内置 **Pure-Arena CHIR 中端**、**进程内 LLVM 代码生成** 与 **分代并发 ZGC 运行时**，并针对运行性能、尾延迟、编译速度与产物体积进行了全栈协同优化。

---

## 核心特性

- **全自举编译器架构**：编译器本体由 20 个仓颉包构成（`lex` → `parse` → `sema` → `chir` → `codegen` → `driver`），采用 100% Pure-Arena 内存管理、进程内 LLVM 并行降级与 Fuel 预算优化管线，在大文件与多包工程上大幅反超官方 C++ 编译器。
- **全栈性能优化**：CHIR + LLVM 双层部分逃逸分析（PEA）与栈分配、全局/局部去虚化与预特化 `TypeInfo`、`Option<Ref>` Niche 压缩、循环向量化、PCRE2 JIT 与零拷贝字符串快路径。
- **分代低延迟 ZGC**：支持年轻代 / 老年代并发回收、缓存行对齐 `cjthread` 调度与无虚派发写屏障，高分配压力下最大 STW 停顿低于 **`0.09 ms`**（P50 约 `24–30 µs`）。
- **轻量可重定位分发**：默认 LLD + `--gc-sections` 死代码裁剪，完整保留反射与异常调用栈；全面移除 `libboundscheck` 外部依赖，默认二进制体积比官方小 **20%**，运行时本体缩小 **55%**。
- **现代开发体验**：支持 `.cjo` 接口/实现体哈希分离增量编译、Chrome Tracing 格式 `--time-trace` 性能剖析与全套仓颉开发者工具。

---

## 性能速览（`v0.0.2` vs 官方 Nightly 1.3.0）

| 维度 | 实测指标 | 说明 |
|---|---|---|
| **运行性能（HLT 319 项）** | **`2.31×`**（12/12 套件全胜） | 胜率 **95.3%**，候选独有失败 `0 / 426` |
| **综合与社区负载（正式包）** | **`3.04×`** 总耗时 · `ahash` **`+23.3%`** | 25 项代表负载 `20.6 s` vs `62.6 s`，校验和逐位一致 |
| **GC 停顿（分代 ZGC）** | **Max `< 0.09 ms`**（P50 `24–30 µs`） | `splay-latency` 尾延迟得分 **`3.01×`** |
| **编译速度（`-O2`）** | **`3.35×`** 总耗时 · `gbemu` **`14.8×`** | 25 项总编译 `187.8 s` vs `629.2 s`；全仓自举 **`3.95×`–`9.37×`** |
| **体积与内存** | 二进制 **`-20%`** · 运行时 **`-55%`** | `libcangjie-runtime.so` 仅 `1.91 MB`；重度应用 RSS 降 **82%–96.5%** |

---

## 支持平台

每次发布均提供可重定位完整 SDK、交叉编译整合包以及独立 `stdx` 扩展库：

| 主机平台 | 主机 SDK | 交叉编译目标变体 | 独立 `stdx` |
|---|---|---|---|
| **Linux x64** | `cjcj-<ver>-linux-x64.tar.gz` | `-android` · `-ohos` · `-wasm` | `cjcj-stdx-<ver>-linux-x64.zip` |
| **Linux aarch64** | `cjcj-<ver>-linux-aarch64.tar.gz` | — | `cjcj-stdx-<ver>-linux-aarch64.zip` |
| **macOS Apple Silicon** | `cjcj-<ver>-darwin-arm64.tar.gz` | `-ios` · `-android` · `-ohos` · `-wasm` | `cjcj-stdx-<ver>-darwin-arm64.zip` |
| **macOS Intel** | `cjcj-<ver>-darwin-x64.tar.gz` | — | `cjcj-stdx-<ver>-darwin-x64.zip` |
| **Windows x64** | `cjcj-<ver>-windows-x64.zip` | `-android` · `-ohos` · `-wasm` | `cjcj-stdx-<ver>-windows-x64.zip` |

所有 `-wasm` 变体共用同一个静态 `stdx` 包 `cjcj-stdx-<ver>-wasm.zip`，内含 `wasm32-wasi` 与 `wasm32-js` 两个目标。

### Wasm 功能开关与浏览器加载

以下选项仅适用于 Wasm 目标，默认关闭。JSPI 的宿主检查和适配器仅用于 `wasm32-js`。

| 选项 | 用途 |
|---|---|
| `--wasm-jspi` | 即使没有 `@JS[async: true]` 也启用原生 JSPI。宿主必须提供 `WebAssembly.Suspending` 和 `WebAssembly.promising`。异步声明仍会自动启用 JSPI。 |
| `--experimental --wasm-stack-switching` | **实验性、不稳定**。启用 `@When[wasm_stack_switching]` 和多栈运行时链接，JS 产物同时启用 JSPI。重叠挂起需要配套运行时和使用 `cjw_jspi_entry`、`cjw_jspi_fiber_call` 的入口与调用桩。 |
| `--wasm-wide-arithmetic` | 启用 LLVM 的 `+wide-arithmetic`。 |
| `--wasm-fp16` | 启用 LLVM 的 `+fp16`。 |

```sh
cjc --target=wasm32-js --output-type=dylib demo.cj -o demo.wasm
```

用 HTTP 服务发布同目录的 `demo.mjs`、`demo.wasm` 和生成的 `demo.providers/`。在页面的 `<script type="module">` 或模块 Worker 中可直接加载。

```js
import { load } from './demo.mjs'
const api = await load()
```

默认二进制和相对路径以适配器 URL 为基准。也可传入 URL、字符串、`Response`、`fetch()` 的返回值、`ArrayBuffer`、缓冲区视图或预编译模块。服务端使用 `application/wasm` 可启用流式编译。打包时请保留 ES 模块和顶层 `await` 支持，并确保部署了对应的 Wasm 文件。

浏览器线程需要跨源隔离和 `SharedArrayBuffer`。同时启用 `--wasm-threads` 与 JSPI 时，导出函数和类方法返回 Promise，主线程可在等待 Worker 时继续处理事件。同步构造器和属性访问器应避免等待 Worker。

---

## 快速安装

从 [GitHub Releases](https://github.com/cjcj-dev/cjcj/releases/latest) 下载对应平台的归档与 `.sha256` 校验文件：

### Linux / macOS

```bash
curl -fLO https://github.com/cjcj-dev/cjcj/releases/download/v0.0.2/cjcj-0.0.2-linux-x64.tar.gz
curl -fLO https://github.com/cjcj-dev/cjcj/releases/download/v0.0.2/cjcj-0.0.2-linux-x64.tar.gz.sha256
sha256sum -c cjcj-0.0.2-linux-x64.tar.gz.sha256

tar -xzf cjcj-0.0.2-linux-x64.tar.gz
source cangjie/envsetup.sh
cjc -v
```

### Windows

解压 `cjcj-0.0.2-windows-x64.zip` 后，在 SDK 根目录激活环境：

```powershell
# PowerShell
. .\envsetup.ps1
cjc -v
```

```cmd
:: Command Prompt
call envsetup.bat
cjc -v
```

---

## 仓库结构

```text
packages/          仓颉自举编译器 20 个核心包（lex / parse / sema / chir / codegen / driver / cjc）
runtime_shim/      编译器 C/C++ LLVM 桥接与运行时配置（版本号 / commit 注入）
build/             跨平台全自动构建、打包、PGO 训练与发布编排脚本（Node.js）
tests/             SDK 构建合约、回归套件与差分测试（见 tests/README.md）
docs/              架构设计、路线图与模块状态文档
.github/workflows/ Prepare / CI / Release 全平台流水线
```

### 相关仓库

`cjcj` 工具链由以下组件协同构建（版本锁定见 [build/pins.json](build/pins.json)）：

- **[cjcj-dev/cjcj](https://github.com/cjcj-dev/cjcj)** — 仓颉自举编译器与发布编排（本仓库）
- **[cjcj-dev/cjcj-llvm](https://github.com/cjcj-dev/cjcj-llvm)** — 定制 LLVM 15 后端（仓颉 GC 屏障、逃逸分析、安全点与托管函数表）
- **[cjcj-dev/cangjie-runtime](https://github.com/cjcj-dev/cangjie-runtime)** — 分代低延迟 ZGC 运行时与标准库
- **[cjcj-dev/cangjie-stdx](https://github.com/cjcj-dev/cangjie-stdx)** — `stdx` 扩展库（HTTP / TLS / JSON / Crypto / Fuzz 等）
- **[cjcj-dev/cjcj-tools](https://github.com/cjcj-dev/cjcj-tools)** — `cjpm`、`cjfmt`、`cjlint`、`cjcov`、`cjprof`、`LSPServer`、`hle` 等工具集

---

## 从源码构建与测试

### 使用已发布 SDK 增量构建编译器

```bash
# 1. 准备基础依赖（以 Linux x64 为例）
node build/setup.mjs deps --platform linux-x64 --mode full

# 2. 基于已下载并解压的 cjcj SDK 构建新版本编译器
node build/build-compiler.mjs --stage installed --sdk /path/to/cangjie --out ../current

# 3. 运行工作区包测试
node build/test-sdk.mjs --sdk ../current --mode packages
```

### 运行测试套件

```bash
# 查看全部回归套件
python3 tests/run.py --list

# 运行全部 SDK 构建与发布编排合约测试
node --test tests/sdk_build/*.test.mjs
```

### Stage 3 PGO 构建（可选）

准备好同一版本的 `stage2` SDK、`final-std` 与 `native` 构件后，可执行两阶段 PGO 训练构建：

```bash
node build/build-compiler.mjs --stage stage3 --sdk stage2 --std final-std --native native \
  --host-sdk host --out stage3-pgo-gen --pgo-generate pgo/raw
node build/ci.mjs pgo-train --sdk stage3-pgo-gen --profraw-dir pgo/raw --out pgo/compiler.profdata
node build/build-compiler.mjs --stage stage3 --sdk stage2 --std final-std --native native \
  --host-sdk host --out stage3 --pgo-profile pgo/compiler.profdata
```

---

## 文档与许可

- [docs/ROADMAP.md](docs/ROADMAP.md) — 研发路线图
- [docs/STATUS.md](docs/STATUS.md) — 各模块实现状态
- [tests/README.md](tests/README.md) — 测试索引与夹具说明

本项目基于 **Apache-2.0 with Runtime Library Exception** 开源。
