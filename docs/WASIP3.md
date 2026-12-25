# WASI 0.3 组件

`wasm32-wasip3` 和 `wasm32-unknown-wasip3` 生成使用 Component Model async 的 WASI 0.3 组件，后缀为 `.wasm`。
目标库、模块和运行时使用独立目录 `wasm32_wasip3_cjnative`。条件编译变量为 `wasm32_wasip3`，
`wasm32_wasi`、`wasm`、`arch == "wasm32"` 和 `os == "WASI"` 同时成立。

传给 LLVM 的 triple 是 `wasm32-unknown-wasip2`。LLVM 23 会为 wasip3 triple 生成协作线程的栈指针调用
`__wasm_get_stack_pointer`，wasi-sdk 25 的 libc 没有这些函数。链接到 P3 程序的 C 目标文件也要用
`--target=wasm32-wasip2` 编译。

## 准备工具

工具和 sysroot 与 [WASI 0.2](WASIP2.md) 相同，由 `node build/setup.mjs cross-sdk --kind wasip2` 安装。
`lib/wasm32-wasip3/libc.a` 存在时，驱动优先使用该目录，否则使用 `lib/wasm32-wasip2`。
运行时、标准库和 stdx 分别用 `build/build-runtime.mjs --cross wasm32-wasip3`、
`build/build-stdlib.mjs --cross wasm32-wasip3` 和 `build/build-extras.mjs --only stdx --target wasm32-wasip3` 构建。
运行时 CMake 接收 `CJW_WASIP3=ON`，不构建线程版本。配套仓库需要先支持该目标。

## 编译和运行

```sh
cjc --target=wasm32-wasip3 main.cj -o app.wasm
wasmtime run -W exceptions=y -W component-model-async=y -S p3=y app.wasm
```

该目标默认启用 `--wasm-async`，显式指定也有效，其他目标会报错。该目标不支持 `--wasm-threads`。
`--output-type=dylib` 生成 reactor。`--wasm-wit`、`--wasm-world` 和 `--wasm-adapter` 的含义与 P2 相同。

不含 async 的 WIT 交给 wasm-tools 处理。wasm-tools 1.217 不能解析 `async func`、`stream<T>` 和 `future<T>`，
因此驱动自行编码含 async 的 WIT。这类 world 只能包含参数和结果为标量的函数导出，其他内容会报错。
对应的 core 导出名与 WIT 函数名相同，使用同步 ABI，调用期间不会挂起，每个函数最多 16 个参数。
重复的 world、导出和参数名，以及未闭合的块注释都会报错。名称比较不区分大小写。

## 编码过程

1. wasm-ld 链接 core module。
2. wasm-tools 用 reactor 适配器和 `cjcj:wasip3/async` 的占位模块生成 WASI 0.2 组件，并校验。
   wasi-libc 的 stdio、文件和 sockets 仍使用 0.2 接口。
3. `packages/driver/src/WasmP3Component.cj` 把占位模块换成跳板表，追加 0.3 导入、async 内建函数和
   `wasi:cli/run@0.3.0` 导出。
4. 驱动检查最终组件的结构。所用的 wasm-tools 能校验 0.3 组件时，再运行 `wasm-tools validate --features all`。
   两项都通过后才原子写入输出，任何失败都保留原有文件。1.217 不支持 0.3，只做结构检查。

显式的 `--wasm-adapter` 需要自行导出 `wasi:cli/run`，驱动保留该导出，不再生成 0.3 入口。

## 运行时接口

运行时从模块 `cjcj:wasip3/async` 导入以下函数。签名为 core Wasm 类型，未使用的函数不产生组件导入。

| 函数 | 签名 |
| --- | --- |
| `waitable-set-new` | `() -> i32` |
| `waitable-set-wait`、`waitable-set-poll` | `(set i32, payload i32) -> i32` |
| `waitable-set-drop`、`subtask-drop` | `(i32)` |
| `waitable-join` | `(waitable i32, set i32)` |
| `subtask-cancel` | `(i32) -> i32` |
| `task-return-run` | `(failed i32)` |
| `monotonic-now` | `() -> i64` |
| `monotonic-wait-for` | `(nanoseconds i64) -> i32` |
| `stream-u8-new`、`future-u32-new` | `() -> i64`，低 32 位为读端，高 32 位为写端 |
| `stream-u8-read`、`stream-u8-write` | `(end i32, pointer i32, length i32) -> i32` |
| `future-u32-read`、`future-u32-write` | `(end i32, pointer i32) -> i32` |
| `stream-u8-cancel-read`、`stream-u8-cancel-write` | `(end i32) -> i32` |
| `future-u32-cancel-read`、`future-u32-cancel-write` | `(end i32) -> i32` |
| `stream-u8-drop-readable`、`stream-u8-drop-writable` | `(i32)` |
| `future-u32-drop-readable`、`future-u32-drop-writable` | `(i32)` |

运行时可以导出 `cjw_wasip3_run: () -> i32` 和 `cjw_wasip3_callback: (i32, i32, i32) -> i32`，
返回值遵循 Component Model 的 callback ABI。缺少 `cjw_wasip3_run` 时，驱动生成调用 `_start` 的入口。
跳板表在 core module 实例化之后填充，因此构造函数和 `_initialize` 不能调用上述函数。

`build/wasip3/network.wit` 声明原生 async 网络绑定要使用的 0.3 接口。当前仍链接 P2 的 `libcjcj-network.a`，
sysroot 提供 `libcjcj-wasip3-network.a` 时优先使用后者。

## 测试

```sh
node tests/wasip3/run.mjs "$CANGJIE_HOME"
```

测试需要支持 WASI 0.3 的 Wasmtime，已用 51.0.2 验证。第二个参数起的内容会传给 `cjc`。
