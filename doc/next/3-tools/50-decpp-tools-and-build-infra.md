### 纯仓颉工具链、独立调试器与构建加速

- `cjcj-tools` 全部工具在链接阶段不再依赖编译器后端或 C++ 运行时库；`cjprof` 以纯仓颉实现常见 Itanium 函数名还原。
- 独立 `lldb`（`cjdb`）直接从 `cjcj-llvm` 构建，彻底解耦旧版 C++ 编译器、FlatBuffers 与 boundscheck 依赖；SDK 构建配置移除 `repos.compiler`、`repos.flatbuffers`、`repos.bounds`、`repos.runtime` 固定项与 `cross-ast.mjs`。
- 集成 `sccache` 仓颉编译缓存以加速跨平台 SDK 与持续集成构建。
- 修复 Darwin 交叉构建中 `hle` 的静态 `stdx` 链接闭包，并为 `cjtrace-recover` 补齐 `--cjpm-sdk` 透传、`CJCJ_DARWIN_TOOL_TARGET` 交叉构建支持以及 macOS 运行时 `@loader_path` 搜索路径。
