Linux x64 和 Wasm 的 `stdx` 现可用 `cjpm build` 和 `build.cj` 构建，无需 Python 或 CMake。交叉构建按目标隔离静态库，修复了 Darwin、Windows 和 Wasm 的链接问题。Wasm 构建只编译目标支持的包。

`JsonTape` 和配套读取器的可见性收紧为 `internal`，保持与官方公开 API 一致。另修复了效应（effect）转换元数据的导出，并简化了 TLS 的延迟初始化逻辑。
