Windows 测试进程改由持有句柄的一方负责终止，避免按进程号误操作。基准测试保留 `NaN` 等非有限基线值。堆栈跟踪、浮点处理和 `derive` 检查也改用更直接的实现。

标准库构建支持用 `--packages` 分片编译指定包及其依赖。也可选用 `stdlib/cjpm.toml` 和 `build.cj`，在 `stdlib` 目录运行 `cjpm build`。
