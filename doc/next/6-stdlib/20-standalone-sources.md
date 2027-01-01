从源码构建 SDK 时，`std` 和 `stdx` 分别取自 `cjcj-dev/cjcj-std` 和 `cjcj-dev/cjcj-stdx`。手动准备源码时，请将两个仓库分别检出到 `--sources` 下的 `std/` 和 `stdx/`，让 `std/cjpm.toml` 和 `std/build.py` 直接位于标准库项目根目录。
