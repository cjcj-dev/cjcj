### 纯仓颉 `std.ast`、WebAssembly 支持与 macOS 进程启动

- `std.ast` 的词法分析、语法分析与词法单元渲染全部改由纯仓颉实现并配合轻量 C11 主机桥接，移除 `flatbuffers` 与 `libstdc++` 依赖，并在 `wasm32-wasi` 与 `wasm32-js` 目标上正式启用 `std.ast`。
- 加固 `std.ast` 词法边界校验：将 Unicode 转义十六进制位数上限限制为 8 位，并限制原始字符串定界符长度不超过 `UInt16.Max`，防止整数或窄类型转换溢出。
- macOS 下 `std.process` 改用 `posix_spawn`（结合 `POSIX_SPAWN_CLOEXEC_DEFAULT` 与信号掩码重置）替代 `fork`/`execvp`，避免多线程进程创建子进程时的状态风险（#966）；同时减少集合、缓冲区与定时器中的冗余拷贝。
