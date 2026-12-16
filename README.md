# cjcj

用仓颉语言重写的仓颉编译器。产物名为 `cjc`，命令行与官方编译器保持一致。

## 状态

v0.0.1（预发布）。编译器已能编译自身源码。CI 执行构建、SDK 冒烟测试与工作区包测试。

支持平台：Linux x64、Linux aarch64、macOS x64、macOS arm64、Windows x64。

## 安装

从 [Releases](https://github.com/cjcj-dev/cjcj/releases) 下载对应平台的压缩包，用同名 `.sha256`
校验后解压。压缩包是一套可重定位的完整 SDK，自带运行时与标准库：

```sh
mkdir -p cangjie
tar xf cjcj-0.0.1-linux-x64.tar.gz --strip-components=1 -C cangjie
source cangjie/envsetup.sh
cjc hello.cj -o hello
```

Windows 解压后在 SDK 根目录用 cmd 运行 `call envsetup.bat`，或在 PowerShell 中运行
`. .\envsetup.ps1`，再执行 `cjc --version`。

## 从源码构建

在 Linux x64 上，下载 Prepare 工作流的 `ci-sdk-linux-x64` 构件并将其中的
`ci-sdk.tar.gz` 放到仓库上一级目录。在仓库根目录使用 Node.js 执行与 CI 包测试相同的步骤。
输出目录 `../current` 需为空。

```sh
node build/setup.mjs deps --platform linux-x64 --mode full
mkdir -p ../prepared
node build/setup.mjs unpack --archive ../ci-sdk.tar.gz --dir ../prepared
node build/build-compiler.mjs --stage installed --sdk ../prepared/cangjie --out ../current
node build/test-sdk.mjs --sdk ../current --mode packages
```

五平台原生工具链与引导 SDK 的构建见 [Prepare](.github/workflows/prepare.yml)，
编译器分阶段自举和冒烟测试见 [CI](.github/workflows/ci.yml)。

### Stage3 PGO

准备好同一版本的 stage2 SDK、final-std 和 native 构件后，可在目标平台上执行以下命令。
三步均使用 LLVM 15 的 `llvm-profdata`，也可通过 `--llvm-profdata <path>` 指定。

```sh
node build/build-compiler.mjs --stage stage3 --sdk stage2 --std final-std --native native \
  --host-sdk host --out stage3-pgo-gen --pgo-generate pgo/raw
node build/ci.mjs pgo-train --sdk stage3-pgo-gen --profraw-dir pgo/raw --out pgo/compiler.profdata
node build/build-compiler.mjs --stage stage3 --sdk stage2 --std final-std --native native \
  --host-sdk host --out stage3 --pgo-profile pgo/compiler.profdata
```

训练会编译并运行 stage3 冒烟探针，再以 `-O2` 编译 `packages/chir`。两次构建需使用相同源码和版本，
训练时可通过 `--source <path>` 选择该源码树。使用 profile 的构建会禁用编译器 launcher，并要求全量构建。

## 测试

从仓库根目录列出测试套件，并运行 SDK 构建测试：

```sh
python3 tests/run.py --list
node --test tests/sdk_build/*.test.mjs
```

也可用 `python3 tests/run.py sdk_build` 运行同一组 Node.js 测试。
独立回归、差分语料、平台要求与夹具对应关系见[测试索引](tests/README.md)。

## 文档

- [docs/ROADMAP.md](docs/ROADMAP.md) — 路线图
- [docs/STATUS.md](docs/STATUS.md) — 各模块状态
