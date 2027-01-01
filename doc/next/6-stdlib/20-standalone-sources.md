### 独立源码仓库

从源码构建 SDK 时，`std` 和 `stdx` 分别取自 [cjcj-dev/cjcj-std](https://github.com/cjcj-dev/cjcj-std) 和 [cjcj-dev/cjcj-stdx](https://github.com/cjcj-dev/cjcj-stdx)。手动准备源码时，请将两个仓库分别检出到 `--sources` 指定目录下的 `std/` 和 `stdx/`，不再从运行时仓库的 `stdlib/` 子目录读取标准库。
