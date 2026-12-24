# WASI 0.2 组件

`wasm32-wasip2` 和 `wasm32-unknown-wasip2` 共用 LLVM triple `wasm32-unknown-wasip2`。
命令和 reactor 的最终产物都是组件，后缀为 `.wasm`。目标库、模块和运行时使用独立目录
`wasm32_wasip2_cjnative`。现有 `wasm32-wasi`、`wasm32-wasip1` 和 `wasm32-js` 仍然生成 core module。

## 在 Linux x64 准备交叉工具

使用包含 LLVM 23 的宿主 SDK。在仓库根目录运行以下命令，给 P2 使用单独的输出目录。

```sh
P2="$PWD/../cross-wasip2"
node build/setup.mjs cross-sdk --kind wasip2 --sdk "$CANGJIE_HOME" --out "$P2"
export CJCJ_WASI_SYSROOT="$P2/wasi-sysroot"
export PATH="$P2/bin:$PATH"
```

`build/pins.json` 固定 wasi-sysroot 25、Wasmtime 25.0.1 的两种适配器、wasm-tools 1.217.0、
wit-bindgen 0.32.0 和 wasi-http 0.2.1 的 WIT 包及依赖。安装脚本生成以下目标文件。

- `include/wasm32-wasip2/cjcj_network.h` 提供 C guest 接口。
- `lib/wasm32-wasip2/libcjcj-network.a` 包含按需提取的实现和组件类型元数据。
- `share/wasm32-wasip2/wit` 提供 `cjcj:guest@0.1.0` 的 `cjcj-network` world，包含 sockets 和 HTTP outgoing-handler。
- `lib/wasm32-wasip2/wasi_snapshot_preview1.{command,reactor}.wasm` 适配 libc 仍然使用的 Preview 1 调用。

此步骤只准备工具和 sysroot。编译仓颉程序还需要支持 P2 的运行时和标准库。配套仓库接入后，
分别用 `build/build-runtime.mjs` 和 `build/build-stdlib.mjs` 的 `--cross wasm32-wasip2`，
以及 `build/build-extras.mjs --only stdx --target wasm32-wasip2` 构建。
运行时 CMake 接收 `CJW_WASIP2=ON`，标准库 CMake 接收 `TRIPLE=wasm32-wasip2`。
运行时和编译器需要统一使用标准 Wasm EH，包括汇编的 `try_table`。
使用 `build/package-sdk.mjs` 的 `--cross-dir` 自动发现模式叠加 P2 目录，保留原有 P1 sysroot。
当前发布矩阵尚未启用 P2。宿主端的 wasm-tools 和 Wasmtime 需要另行放入 PATH。

## 使用带 P2 库的 SDK

```sh
cjc --target=wasm32-wasip2 hello.cj -o hello.wasm
wasm-tools component wit hello.wasm
wasmtime run -W exceptions=y hello.wasm
```

- 条件编译使用 `@When[wasm32_wasip2]`。两代 WASI 共用 `wasm32_wasi`、`wasm`、`arch == "wasm32"` 和 `os == "WASI"`。仅 P1 的代码可用 `@When[wasm32_wasi && !wasm32_wasip2]`。
- 默认从 SDK 的 `third_party/wasi-sysroot` 取目标文件。用 `--sysroot` 可指定另一棵 sysroot，`--wasm-adapter <file>` 可替换当前输出类型的适配器。wasm-tools 依次从 `-B`、SDK 的 `tools/wasm`、PATH 查找。
- `--output-type=dylib` 选择 reactor。`--wasm-wit <文件或目录>` 和可选的 `--wasm-world <名称>` 声明额外接口。导出需要与 WIT 一致的 canonical ABI 实现。可用 wit-bindgen 生成 C 桥接，再通过仓颉 foreign 调用。编译器不会从 WIT 自动生成仓颉函数。
- 仅最终链接使用适配器和 wasm-tools。静态库与对象文件可独立编译。P2 暂不支持 `--wasm-threads`。链接、嵌入、编码和验证均成功后才替换输出文件。
- P2 libc 的描述符管理可能引用 `wasi:sockets/tcp` 和 `udp`。普通命令无需开放网络。网络程序由宿主显式授予相应权限。

## 本机验证

使用已验证的 Wasmtime 39.0.1，开启标准异常支持。Wasmtime 25.0.1 的 CLI 不识别该异常开关。
在可信测试环境运行以下命令，测试会给被测组件开放网络并启动临时回环服务。

```sh
node tests/wasip2/run.mjs "$CANGJIE_HOME"
CJCJ_INPROCESS_BACKEND=0 node tests/wasip2/run.mjs "$CANGJIE_HOME"
```

测试覆盖仓颉调用 C 绑定、创建和释放 TCP 资源、wasi-libc TCP 收发、HTTP GET 与 204 响应、
reactor 的 `ping()`、无自定义 WIT 的异常捕获，以及错误 world 对已有输出的保护。
网络示例在 `tests/wasip2/network.c`，使用生成的 C ABI。它不依赖上层 `std.net` 或 `stdx.net.http`。
