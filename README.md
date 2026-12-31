# cjcj

[![Release](https://img.shields.io/github/v/release/cjcj-dev/cjcj?style=flat-square)](https://github.com/cjcj-dev/cjcj/releases/latest)
[![CI](https://img.shields.io/github/actions/workflow/status/cjcj-dev/cjcj/ci.yml?branch=master&style=flat-square&label=CI)](https://github.com/cjcj-dev/cjcj/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-Apache--2.0%20with%20Runtime%20Library%20Exception-blue?style=flat-square)](https://cangjie-lang.cn/pages/LICENSE)

cjcj 是用仓颉语言编写的仓颉编译器，能够编译自身。它与官方工具链的命令行和语言语义保持兼容，使用基于 LLVM 23 的后端和分代 ZGC 运行时。

本仓库包含编译器源码、LLVM pass、运行时适配层，以及组装完整 SDK 的构建脚本。

## 安装

使用 [cjv](https://cjv.zxilly.com) 安装最新版本。Linux 和 macOS：

```sh
curl -sSf https://cjv.zxilly.com/install.sh | sh -s -- --default-toolchain cjcj
```

Windows PowerShell：

```powershell
& ([scriptblock]::Create((irm https://cjv.zxilly.com/install.ps1))) -DefaultToolchain cjcj
```

各平台的 SDK 压缩包、校验和与版本说明见 [GitHub Releases](https://github.com/cjcj-dev/cjcj/releases)。

## 文档

- [cjcj.zxilly.com](https://cjcj.zxilly.com)：用户文档，源码在 [cjcj-docs](https://github.com/cjcj-dev/cjcj-docs)
- [docs/](docs/)：WebAssembly、WASI 与编译器设计文档
- [tests/README.md](tests/README.md)：测试索引

## 相关仓库

构建所用的各组件提交固定在 [build/pins.json](build/pins.json)。

| 仓库 | 内容 |
|---|---|
| [cjcj-llvm](https://github.com/cjcj-dev/cjcj-llvm) | 基于 LLVM 23 的后端 |
| [cjcj-runtime](https://github.com/cjcj-dev/cjcj-runtime) | 运行时与垃圾回收器 |
| [cangjie-runtime](https://github.com/cjcj-dev/cangjie-runtime) | 标准库 |
| [cangjie-stdx](https://github.com/cjcj-dev/cangjie-stdx) | 扩展库 |
| [cjcj-tools](https://github.com/cjcj-dev/cjcj-tools) | `cjpm`、`cjfmt`、`cjlint`、`LSPServer` 等工具 |
| [cjcj-formal](https://github.com/cjcj-dev/cjcj-formal) | 形式化验证 |

## 从源码构建

需要 Node.js、Python 3、C/C++ 工具链，以及一份已安装的 cjcj SDK。以 Linux x64 为例：

```sh
# 准备依赖
node build/setup.mjs deps --platform linux-x64 --mode full

# 用现有 SDK 构建编译器，输出到 ../current
node build/build-compiler.mjs --stage installed --sdk /path/to/cangjie --out ../current
```

## 运行测试

```sh
# 编译器各包的测试
node build/test-sdk.mjs --sdk ../current --mode packages

# 构建脚本与发布流程的测试
node --test tests/sdk_build/*.test.mjs

# 列出回归套件，再按名称运行
python3 tests/run.py --list
python3 tests/run.py <套件名> [参数...]
```

## 目录结构

| 目录 | 内容 |
|---|---|
| `packages/` | 编译器源码，按词法、语法、语义、CHIR、代码生成和驱动等分包 |
| `llvm_passes/` | 仓颉专用的 LLVM pass |
| `runtime_shim/` | 编译器与 LLVM、运行时之间的 C/C++ 适配层 |
| `schema/` | FlatBuffers 格式定义与编译器插件的 WIT 接口 |
| `build/` | 构建、打包、发布脚本与依赖版本 |
| `scripts/` | 浏览器版编译器的构建脚本 |
| `sdk/` | 浏览器版编译器 SDK |
| `tests/` | 回归套件、集成测试、门禁脚本与共享夹具 |
| `docs/` | 设计与移植文档 |
| `.github/` | CI 与发布工作流 |

## 许可证

本项目以 [Apache-2.0 with Runtime Library Exception](https://cangjie-lang.cn/pages/LICENSE) 许可证发布。
